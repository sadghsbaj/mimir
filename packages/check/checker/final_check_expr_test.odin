#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// FC-5 Test Helpers (P0-1 Hang Elimination, P2-1 Frame Safety, Expr/Overloads/JSX)
// =============================================================================

@(private = "file")
_fc5_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
	path: string = "/app/main.ts",
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = path, content = src}}
	roots := [1]string{path}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_fc5_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_fc5_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "expected 0 typechecker errors")
}

@(private = "file")
_fc5_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_fc5_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _fc5_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. P0-1 Hang Elimination: Nested Generic Calls & Generic JSX (< 50 ms!)
// =============================================================================

@(test)
test_fc5_p0_1_nested_single_generic_depth_30_fast :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, 0, 1024, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "declare function id<T>(x: T): T;\nconst r: number = ")
	for _ in 0 ..< 30 {
		strings.write_string(&b, "id(")
	}
	strings.write_string(&b, "1")
	for _ in 0 ..< 30 {
		strings.write_byte(&b, ')')
	}
	strings.write_string(&b, ";\nvoid r;\n")

	start := time.now()
	res := _fc5_check(strings.to_string(b))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res)

	_fc5_expect_ok(t, &res)
	testing.expectf(t, elapsed_ms < 50.0, "nested single-generic depth 30 took %.2fms (expected < 50ms)", elapsed_ms)
}

@(test)
test_fc5_p0_1_nested_overloaded_generic_depth_10_fast :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, 0, 2048, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, `
		declare function wrap<T extends string>(x: T): T;
		declare function wrap<T extends boolean>(x: T): T;
		declare function wrap<T extends { a: number }>(x: T): T;
		declare function wrap<T extends { b: string }>(x: T): T;
		declare function wrap<T extends { c: boolean }>(x: T): T;
		declare function wrap<T extends string[]>(x: T): T;
		declare function wrap<T extends boolean[]>(x: T): T;
		declare function wrap<T extends symbol>(x: T): T;
		declare function wrap<T extends bigint>(x: T): T;
		declare function wrap<T extends null>(x: T): T;
		declare function wrap<T extends undefined>(x: T): T;
		declare function wrap<T>(x: T): T;
		const r: number = `)
	for _ in 0 ..< 10 {
		strings.write_string(&b, "wrap(")
	}
	strings.write_string(&b, "42")
	for _ in 0 ..< 10 {
		strings.write_byte(&b, ')')
	}
	strings.write_string(&b, ";\nvoid r;\n")

	start := time.now()
	res := _fc5_check(strings.to_string(b))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res)

	_fc5_expect_ok(t, &res)
	testing.expectf(t, elapsed_ms < 50.0, "nested 12-overload generic depth 10 took %.2fms (expected < 50ms)", elapsed_ms)
}

@(test)
test_fc5_p0_1_nested_generic_jsx_depth_25_fast :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, 0, 2048, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, `
		declare namespace JSX {
			interface Element { _jsx: true }
			interface ElementChildrenAttribute { children: {} }
			interface IntrinsicElements { span: { children?: any } }
		}
		declare function Box<T = any>(props: { value?: T; children?: any }): JSX.Element;
		const el: JSX.Element = `)
	for _ in 0 ..< 25 {
		strings.write_string(&b, "<Box value={1}>")
	}
	strings.write_string(&b, "<span>leaf</span>")
	for _ in 0 ..< 25 {
		strings.write_string(&b, "</Box>")
	}
	strings.write_string(&b, ";\nvoid el;\n")

	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.jsx = tsconfig.Jsx_Mode.Preserve
	start := time.now()
	res := _fc5_check(strings.to_string(b), cfg, "/app/main.tsx")
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res)

	_fc5_expect_ok(t, &res)
	testing.expectf(t, elapsed_ms < 50.0, "nested generic JSX depth 25 took %.2fms (expected < 50ms)", elapsed_ms)
}

@(test)
test_fc5_p0_1_diagnostic_soundness_preserved :: proc(t: ^testing.T) {
	// Inner diagnostics inside nested generic calls and contextual callbacks must NOT be lost!
	res := _fc5_check(`
		declare function id<T>(x: T): T;
		declare function bad(n: number): number;
		const r = id(id(bad("not-a-number")));
		void r;
	`)
	defer check_memory_result_destroy(&res)
	_fc5_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
}

// =============================================================================
// 2. P2-1 Frame Safety + RC-4 / RC-9 Object Spread & Discriminated Union Context
// =============================================================================

@(test)
test_fc5_p2_1_and_object_spread_semantics :: proc(t: ^testing.T) {
	res := _fc5_check(`
		// Multi-union spread chunk flushing (P2-1 member_builder_reset_frame)
		declare const u1: { a: number } | { b: string };
		declare const u2: { c: boolean } | { d: number };
		const combined = { head: 1, ...u1, mid: "x", ...u2, tail: true };
		const h: number = combined.head;
		const m: string = combined.mid;
		const tl: boolean = combined.tail;

		// Spread preserves index signatures (Record<string, string>)
		declare const rec: Record<string, string>;
		const copy = { ...rec };
		copy["k"] = "v";

		// Optional spread over required property preserves requiredness & strips undefined
		declare const baseNode: { readonly cols: string[] };
		declare const patchNode: { readonly cols?: string[] };
		const mergedNode: { readonly cols: string[] } = { ...baseNode, ...patchNode };

		// Optional-over-required union (objectSpread.ts)
		declare const defStr: { sn: string };
		declare const optNum: { sn?: number };
		const spreadOpt: { sn: string | number } = { ...defStr, ...optNum };

		// Nullable mapped union spread never leaks undefined
		declare const maybeHeaders: { [P in "a" | "b"]: string } | undefined;
		const hdrs: Record<string, string | undefined> = { ...maybeHeaders };

		// Spread contextual typing (ternary branches & callback parameters)
		type Issue =
			| { code: "too_big"; maximum: number; errorMap?: (issue: number, ctx: string) => string }
			| { code: "too_small"; minimum: number; errorMap?: (issue: number, ctx: string) => string };
		declare function pushIssue(i: Issue): void;
		declare const tooBig: boolean;
		pushIssue({
			...(tooBig
				? { code: "too_big", maximum: 10, errorMap: (issue, ctx) => ctx + issue.toFixed() }
				: { code: "too_small", minimum: 1 }),
		});

		// Discriminated-union contextual typing via enum/const member discriminant
		const Codes = { invalid_type: "invalid_type", custom: "custom" } as const;
		type ZIssue =
			| { code: "invalid_type"; expected: "integer" | "float" }
			| { code: "custom"; expected: unknown };
		declare function addIssue(i: ZIssue): void;
		addIssue({ code: Codes.invalid_type, expected: "integer" });

		// Computed literal-union property emits optional properties (no conflicting string indexer)
		type AggNode = { readonly kind: "Agg"; readonly distinct?: boolean; readonly withinGroup?: number; readonly orderBy?: number };
		declare const agg: AggNode;
		declare const prop: "withinGroup" | "orderBy";
		const updatedAgg: AggNode = { ...agg, [prop]: 42 };

		void [h, m, tl, copy, mergedNode, spreadOpt, hdrs, updatedAgg];
	`)
	defer check_memory_result_destroy(&res)
	_fc5_expect_ok(t, &res)
}

// =============================================================================
// 3. RC-5 Logical `||`, Non-Nullish `?.`, Conditional `?:` Subtype Reduction
// =============================================================================

@(test)
test_fc5_rc5_logical_optional_conditional :: proc(t: ^testing.T) {
	res := _fc5_check(`
		// Non-falsy LHS on || returns LHS directly
		declare const eff: { type: "a" } | { type: "b" };
		const eff2: { type: "a" } | { type: "b" } = eff || null;

		// Falsy literal stripped from LHS on ||
		declare const flag: boolean;
		const tOr2: true | 2 = flag || 2;

		// Falsy part of LHS preserved on && under strictNullChecks
		declare const numVal: number;
		declare const strVal: string;
		declare const objVal: { x: number };
		const bAndObj: false | { x: number } = flag && objVal;
		const nAndObj: 0 | { x: number } = numVal && objVal;
		const sAndObj: "" | { x: number } = strVal && objVal;
		const bAndTrue: boolean = flag && true;

		// Non-nullish ?. does not add undefined
		class C {
			m(): number { return 1; }
			get alias(): () => number { return this?.m; }
		}

		// Conditional ?: subtype reduction
		declare const unkArr: unknown[];
		declare const primArr: (string | number | boolean)[];
		const chosen = flag ? unkArr : primArr;
		const chk: unknown[] = chosen;

		// Conditional ?: preserves { a: 1 } | {} without collapsing into {}
		const maybeObj = flag ? { a: 1 } : {};
		const maybeA: number | undefined = maybeObj.a;

		void [eff2, tOr2, bAndObj, nAndObj, sAndObj, bAndTrue, C, chk, maybeA];
	`)
	defer check_memory_result_destroy(&res)
	_fc5_expect_ok(t, &res)

	// Negative check: `boolean && { x: number }` is `false | { x: number }`, NOT `{ x: number }`.
	bad_and := _fc5_check(`
		declare const flag: boolean;
		declare const objVal: { x: number };
		const bad: { x: number } = flag && objVal;
		void bad;
	`)
	defer check_memory_result_destroy(&bad_and)
	testing.expect(t, !bad_and.ok, "boolean && obj must not be assignable to obj under strictNullChecks")
}

// =============================================================================
// 4. RC-10 Array & Tuple Contextual Typing + BCT + Excess Properties
// =============================================================================

@(test)
test_fc5_rc10_arrays_and_tuples :: proc(t: ^testing.T) {
	{
		res := _fc5_check(`
			// Empty [] against union of >= 2 array types stays never[]
			let arr: string[] | Promise<string[]>[] = [];

			// Tuple union arity filtering
			type Res = [[number][], string[]] | [[string][]];
			const r: Res = [[]];

			type Update = [] | [0 | 1 | 2, boolean];
			const u: Update = [0, false];

			// BCT on array of overloaded functions
			declare var a: { (x: number): number; (x: string): string };
			declare var b: { (x: number): number; (x: string): string };
			declare var c: { (x: number): number; (x: any): any };
			const z = [a, b, c];
			const r5 = z[0]("");

			void [arr, r, u, r5];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// Numeric-indexer array literal excess property check (TS2353)
	{
		res := _fc5_check(`
			const ctx: { [n: number]: { a: string; b: number } } = [{ a: "", b: 0, c: "" }];
			void ctx;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}
}

// =============================================================================
// 5. RC-7/8/10/11/15/17 Overloads, Void Params, Bind, Indexing, Union Sigs, Object
// =============================================================================

@(test)
test_fc5_overloads_bind_indexing_union_sigs :: proc(t: ^testing.T) {
	res := _fc5_check(`
		// RC-7: Trailing void-including required param is optional at call sites
		declare function resolveVoid(value: void | PromiseLike<void>): void;
		resolveVoid();

		// RC-8: Empty tuple / union with empty tuple indexed by number
		function idxTuple<T extends [number, ...number[]] | []>(xs: T, i: number) {
			const v = xs[i];
			return v;
		}

		// RC-17 #1: Fresh object literal indexed by string
		const encoded = "a_b".replace(/_|-/g, (m) => ({ _: "/", "-": "+" })[m] ?? m);

		// RC-10 #1: Callable deferred Indexed_Access
		function callIndexed<T extends { run: (x: number) => string }>(obj: T): string {
			const fn: T["run"] = obj["run"];
			return fn(1);
		}

		// RC-11 #1: Overloaded .bind(this) preserves all overloads
		class Overloaded {
			over(a: string): string;
			over(a: number): number;
			over(a: string | number): string | number { return a; }
			getBound() {
				const b = this.over.bind(this);
				const s: string = b("hi");
				const n: number = b(42);
				return [s, n];
			}
		}

		// RC-11 #2: no_overload_matches blames common failing argument span for @ts-expect-error
		declare function ov(a: string, b: number): void;
		declare function ov(a: string, b: boolean): void;
		ov(
			"ok",
			// @ts-expect-error failing arg 1 on all overloads
			{}
		);

		// RC-17 #7: Object literal property error elaboration for @ts-ignore
		declare function takeCfg(cfg: { a: number; validate: (x: number) => boolean }): void;
		takeCfg({
			a: 1,
			// @ts-ignore mismatched validate return type
			validate: (x) => "not-bool",
		});

		// RC-15 / Cluster 7 #2: Union of overloaded signatures with differing trailing optional/rest params
		interface UA { (x: number): number; (x: string, y?: string): boolean; }
		interface UB { (x: number): number; (x: string): string; }
		interface UC { (x: string, ...y: string[]): number; (x: number, s?: string): number; }
		declare const uf: UA | UB | UC;
		const un: number = uf(42);
		const us: boolean | string | number = uf("abc");

		// RC-17 #4: object property fallback to global Object
		function objToStr(v: object): string {
			return v.toString();
		}

		void [idxTuple, encoded, callIndexed, Overloaded, un, us, objToStr];
	`)
	defer check_memory_result_destroy(&res)
	_fc5_expect_ok(t, &res)
}

// =============================================================================
// 6. Official TS Conformance: Mixins, Explicit `never.prop`, Get/Set, Generators
// =============================================================================

@(test)
test_fc5_official_ts_mixins_never_accessors_generators :: proc(t: ^testing.T) {
	// Mixin constructor intersection synthesis + paired object-literal get/set
	{
		res := _fc5_check(`
			type Ctor<T> = new (...args: any[]) => T;
			class Base { constructor(public x: number) {} }
			interface Tagged { _tag: string }
			declare function Tagged<T extends Ctor<{}>>(s: T): Ctor<Tagged> & T;
			const Thing = Tagged(Base);
			const inst = new Thing(1);
			const x: number = inst.x;
			const tag: string = inst._tag;

			// Paired object-literal get/set cross-contextualization (both orders)
			const obj1 = {
				set n(v: (t: string) => void) {},
				get n() { return (t) => { const s: string = t; void s; }; },
			};
			const obj2 = {
				get n() { return (t) => { const s: string = t; void s; }; },
				set n(v: (t: string) => void) {},
			};
			const obj3 = {
				set v(x) { const s: string = x; void s; },
				get v() { return "hi"; },
			};
			void [x, tag, obj1, obj2, obj3];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// Explicit `never.prop` emits TS2339 (property_not_exist)
	{
		res := _fc5_check(`
			type A = { kind: "a"; foo: string };
			type B = { kind: "b"; foo: number };
			declare let ab: A & B;
			void ab.kind;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Generator TNext incompatibility on spread and yield*
	{
		res := _fc5_check(`
			declare const g1: Generator<number, void, string>;
			const arr = [...g1];
			void arr;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Yield_Expr TS7057 on uninstantiated type-parameter contextual type
	{
		res := _fc5_check(`
			declare function f2<T>(x: T): T;
			function* gen() {
				const x = f2(yield 1);
				return x;
			}
			void gen;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}
}

// =============================================================================
// 6. R2-C Parity Regressions (C1, C2, C3, C7, C8, C10, C11)
// =============================================================================

@(test)
test_r2c_terminating_fn_expr_never_and_async_ctx :: proc(t: ^testing.T) {
	// C1: Arrow / function expression with terminating body infers `never`;
	// async terminating arrow infers `Promise<never>`; object method stays `void`.
	{
		res := _fc5_check(`
			const fail = () => { throw new Error("boom"); };
			const r1: never = fail();
			const failFn = function () { throw new Error("boom"); };
			const r2: never = failFn();
			const failAsync = async () => { throw new Error("boom"); };
			const r3: Promise<never> = failAsync();
			const obj = { m() { throw new Error("boom"); } };
			const r4: void = obj.m();
			void [r1, r2, r3, r4];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// C8: Async contextual `void` return typing + `await` contextual `PromiseLike<T>`.
	{
		res := _fc5_check(`
			interface Obj { key: "value"; }
			async function fn4(): Promise<Obj> {
				return await new Promise((resolve) => {
					resolve({ key: "value" });
				});
			}
			type Func = (done: () => void) => void;
			type AsyncFunc = () => PromiseLike<any>;
			interface TestFn {
				(title: string, fn?: Func): void;
				(title: string, fn?: AsyncFunc): void;
			}
			declare const test: TestFn;
			test("async-void", async () => {
				return new Promise((resolve, reject) => {
					if (Math.random() > 0.5) {
						resolve();
					} else {
						reject(new Error("fail"));
					}
				});
			});
			void fn4;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
}

@(test)
test_r2c_c2_implicit_any_and_c3_private_assert_and_c7_array_widening :: proc(t: ^testing.T) {
	non_strict_nia := program.DEFAULT_LOAD_CONFIG
	non_strict_nia.options = tsconfig.Compiler_Options{
		strict_null_checks = false,
		no_implicit_any    = true,
		present            = {.Strict_Null_Checks, .No_Implicit_Any},
	}

	// C2a: wideningTuples7.ts (TS7010) emits implicit_any_return; wideningTuples2.ts (contextual return) does NOT.
	{
		res := _fc5_check(`
			var foo = function bar() {
				let intermediate: [string];
				return intermediate = [undefined];
			};
			void foo;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}
	{
		res := _fc5_check(`
			var foo: () => [any] = function bar() {
				let intermediate = bar();
				intermediate = [""];
				return [undefined];
			};
			void foo;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// C2b: generatorTypeCheck48.ts (TS7055): bare `yield;` emits; `yield undefined;` does NOT.
	{
		res := _fc5_check(`
			function* g() { yield; }
			void g;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}
	{
		res := _fc5_check(`
			function* h() { yield undefined; }
			void h;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// C2c: usingDeclarationsWithObjectLiterals2.ts (TS7018): uncontextualized `value: null` emits.
	{
		res := _fc5_check(`
			const o = { value: null };
			void o;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}

	// C3: Private property one-way assignability in type assertions (`objectTypesIdentityWithPrivates3.ts`).
	{
		res := _fc5_check(`
			interface T1 {}
			interface T2 { z: number }
			class C1<T> { private x: any; }
			class C2 extends C1<T1> { y: any; }
			declare var c1: C1<T2>;
			const okCast = <C2>c1;
			void okCast;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
	{
		res := _fc5_check(`
			interface T1 {}
			interface T2 { z: number }
			class C3<T> { private x!: T; }
			class C4 extends C3<T1> { y: any; }
			declare var c3: C3<T2>;
			const badCast = <C4>c3;
			void badCast;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
	}

	// C7: Nested array literal widening order under `!strictNullChecks` (`arrayLiteralWidened.ts`).
	{
		non_strict := program.DEFAULT_LOAD_CONFIG
		non_strict.options = tsconfig.Compiler_Options{
			strict_null_checks = false,
			no_implicit_any    = false,
			present            = {.Strict_Null_Checks, .No_Implicit_Any},
		}
		res := _fc5_check(`
			var a = [];
			var a = [null, null];
			var a = [undefined, undefined];
			var b = [[], [null, null]];
			var b = [[], []];
			var c = [[[]]];
			var c = [[[null]], [undefined]];
			void [a, b, c];
		`, non_strict)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
}

@(test)
test_r2c_c10_and_c11_oss_parity_fixes :: proc(t: ^testing.T) {
	// C10: Overloaded contextual signatures (generic + disjoint params), arity-filtered union
	// contextual signatures, and default-init contextual parameter `undefined` stripping.
	{
		res := _fc5_check(`
			// Generic overloaded contextual signature (Hono SSGParamsMiddleware)
			interface Env { Variables: Record<string, unknown> }
			interface Ctx<E extends Env = Env> { env: E }
			type MW<E extends Env = Env> = (c: Ctx<E>, next: () => Promise<void>) => Promise<void>;
			interface SSG {
				<E extends Env = Env>(gen: (c: Ctx<E>) => string[]): MW<E>;
				<E extends Env = Env>(params: string[]): MW<E>;
			}
			const ssg: SSG = (params) => async (c, next) => {
				const xs: string[] = Array.isArray(params) ? params : params(c);
				await next();
				void xs;
			};

			// Disjoint overloaded contextual signature (Kysely AddIndexNodeFactory)
			interface Node { kind: "N"; a?: number; b?: string }
			interface Factory {
				clone(n: Node, p: { a: number }): Node;
				clone(n: Node, p: { b: string }): Node;
			}
			const f: Factory = {
				clone(n, p) { return { ...n, ...p }; },
			};

			// Arity-filtered union contextual signature (Hono UpgradeWebSocket)
			type UpgradeResult = ((c: Ctx, next: () => Promise<void>) => Promise<void>) | (() => Promise<void>);
			function makeUpgrade(flag: boolean): UpgradeResult {
				if (flag) {
					return async function up(c, next) {
						await next();
						void c;
					};
				}
				return async () => {};
			}

			// Default-init contextual param strips 'undefined' (Kysely AggregateFunctionNode/MatchedNode)
			interface AggFactory {
				create(name: string, items?: readonly string[]): { name: string; items: readonly string[] };
			}
			const agg: AggFactory = {
				create(name, items = []) {
					return { name, items };
				},
			};

			void [ssg, f, makeUpgrade, agg];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// C11: Non-null assertion `!` on instantiable indexed access (`zod/v4/core/util.ts:1228`),
	// object-literal spread mismatch span (`kysely/mssql-driver.ts:66`), and union literal prop
	// preservation in overloaded generic call (`hono/ip-restriction/index.ts:233`).
	{
		res := _fc5_check(`
			// 1. Non-null assertion on instantiable mapped indexed access
			function derived<T>(computes: { [K in keyof T]?: (inst: T) => T[K] }, inst: T) {
				for (const key in computes) {
					const compute = computes[key]!;
					const v = compute(inst);
					void v;
				}
			}

			// 2. Object literal with spread elaborates mismatch onto failing property (for @ts-ignore)
			interface PoolOpts {
				min?: number;
				create: () => Promise<number>;
				validate: (n: number) => boolean;
			}
			declare class Pool { constructor(opts: PoolOpts); }
			declare const baseOpts: Partial<PoolOpts>;
			const pool = new Pool({
				...baseOpts,
				create: async () => 1,
				// @ts-ignore async validate intentionally returns Promise<boolean>
				validate: async (n) => n > 0,
			});

			// 3. Overloaded generic union literal prop preservation (Hono TextRespond)
			type Status = 200 | 403 | 404;
			interface Init<T extends Status = Status> { status?: T; }
			interface Resp { status: number; headers: Record<string, string>; }
			type RespOrInit<T extends Status = Status> = Init<T> | Resp;
			interface TextRespond {
				<T extends string, U extends Status = Status>(text: T, status?: U): Resp;
				<T extends string, U extends Status = Status>(text: T, init?: RespOrInit<U>): Resp;
			}
			declare const text: TextRespond;
			const resp: Resp = text("Forbidden", { status: 403 });

			void [derived, pool, resp];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
}

@(test)
test_r3b_official_ts_and_oss_expr_inference_fixes :: proc(t: ^testing.T) {
	// FP 1: `contextuallyTypeAsyncFunctionReturnType.ts:79` — `await Promise.all(xs.filter(...).map(async e => [e, await f(e)]))`
	// propagates tuple contextual return type through `PromiseLike` -> `Promise<{ -readonly [P in keyof T]: Awaited<T[P]> }>`!
	{
		non_strict_nia := program.DEFAULT_LOAD_CONFIG
		non_strict_nia.options = tsconfig.Compiler_Options{
			strict_null_checks = false,
			no_implicit_any    = true,
			present            = {.Strict_Null_Checks, .No_Implicit_Any},
		}
		res := _fc5_check(`
			interface ILocalExtension {
				isApplicationScoped: boolean;
				publisherId: string | null;
			}
			type Metadata = { updated: boolean };
			declare function scanMetadata(local: ILocalExtension): Promise<Metadata | undefined>;
			async function copyExtensions(fromExtensions: ILocalExtension[]): Promise<void> {
				const extensions: [ILocalExtension, Metadata | undefined][] =
					await Promise.all(
						fromExtensions
							.filter((e) => !e.isApplicationScoped)
							.map(async (e) => [e, await scanMetadata(e)])
					);
				void extensions;
			}
			void copyExtensions;
		`, non_strict_nia)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// FP 2 (`literalTypes2.ts:163`) & FP 3 (`unionAndIntersectionInference1.ts:16`):
	// Fixing Pass-1 type params for Pass 2 sets `is_fixed = true` BEFORE resolving (widening `1` -> `number`
	// in `g8(1, x => x + 1)`), while unfixed calls (`g1(1)`, `f(E.A)`) preserve literals and multi-callback
	// calls (`destructure(value, text => 'string', y => 'other one')`) do not prematurely lock return param `r`!
	{
		res := _fc5_check(`
			declare function g1<T>(x: T): T;
			declare function g8<T>(x: T, f: (p: T) => T): T;
			const x1: 1 = g1(1);
			const x10: number = g8(1, x => x);
			const x11: number = g8(1, x => x + 1);

			interface Y { marker: Y }
			declare var yVal: Y;
			function destructure<a, r>(
				something: a | Y,
				haveValue: (value: a) => r,
				haveY: (value: Y) => r
			): r {
				return something === yVal ? haveY(yVal) : haveValue(something as a);
			}
			declare var val: string | Y;
			const res = destructure(val, text => "string", y => "other one");
			const resStr: string = res;
			void [x1, x10, x11, resStr];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// FP 4 (`typeParameterAsTypeParameterConstraint.ts:19`):
	// Regularize inferred type argument before checking `U extends T` so `foo({ x: 1 }, { x: 2, y: 3 })`
	// succeeds without false excess-property clamping, while `foo({ x: 1 }, { y: 3 })` still fails!
	{
		res := _fc5_check(`
			function foo<T, U extends T>(x: T, y: U): U { return y; }
			const r3 = foo({ x: 1 }, { x: 2, y: 3 });
			const yNum: number = r3.y;
			void yNum;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)

		bad := _fc5_check(`
			function foo<T, U extends T>(x: T, y: U): U { return y; }
			const rBad = foo({ x: 1 }, { y: 3 });
			void rBad;
		`)
		defer check_memory_result_destroy(&bad)
		_fc5_expect_code(t, &bad, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Bonus OSS polish:
	// 1) Kysely `parse-json-results-plugin.ts:102`: logical `||` fallback arrow inside generic `freeze({...})`
	// 2) Zod `v3/types.ts:3451,3457`: narrowed `.Substitution` (`Rest` narrowed from `Schema | null`) property access
	{
		res := _fc5_check(`
			interface Opts {
				objectStrategy?: "in-place" | "create";
				reviver?: (key: string, value: unknown, context?: any) => unknown;
			}
			type ProcessedOpts = {
				readonly [K in keyof Opts]-?: K extends "skipKeys" ? Record<string, true> : Opts[K];
			};
			declare function freeze<T>(obj: T): Readonly<T>;
			function makeOpts(options: Opts = {}): ProcessedOpts {
				return freeze({
					objectStrategy: options.objectStrategy || "in-place",
					reviver: options.reviver || ((_, value) => value),
				});
			}

			interface Schema { _parse(input: string): { ok: boolean }; }
			class TupleSchema<T extends [Schema, ...Schema[]] | [], Rest extends Schema | null = null> {
				items!: T;
				rest!: Rest;
				parseAll(xs: string[]) {
					return xs.map((x, idx) => {
						const schema = this.items[idx] || this.rest;
						if (!schema) return null;
						return schema._parse(x);
					});
				}
			}
			void [makeOpts, TupleSchema];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
}

@(test)
test_bh_b_expr_overloads_inference_structural_fixes :: proc(t: ^testing.T) {
	// 1. `.apply()` with rest-only signature (`...args: any[]` and `...args: Parameters<F>`).
	{
		res := _fc5_check(`
			function callApply<F extends (...args: any[]) => any>(fn: F, thisArg: unknown, args: Parameters<F>): ReturnType<F> {
				return fn.apply(thisArg, args);
			}
			function callAny(fn: (...args: any[]) => any, args: any[]) {
				return fn.apply(null, args);
			}
			void [callApply, callAny];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// 2. Object method terminating with `never` + assignment RHS `Function_Node` contextual `this` + spread into all-optional params.
	{
		res := _fc5_check(`
			function die(code: number): never { throw new Error(String(code)); }
			interface Handler {
				defineProperty?: () => boolean;
				set?: (x: number) => boolean;
			}
			const h: Handler = {
				defineProperty() { die(11); },
			};
			h.set = function (x) {
				const self = this;
				return Boolean(self) && x > 0;
			};
			const dyn: any = {};
			dyn["m"] = function (a: any) { return this === a; };

			declare function optOnly(cmp?: (a: number, b: number) => number): number[];
			declare const anyArgs: any[];
			declare const numCmpArgs: Array<(a: number, b: number) => number>;
			optOnly(...anyArgs);
			optOnly(...numCmpArgs);
			void h;
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)

		// Negative: spread into required-parameter function still errors with TS2556.
		bad := _fc5_check(`
			declare function reqOne(x: number): void;
			declare const anyArgs: any[];
			reqOne(...anyArgs);
		`)
		defer check_memory_result_destroy(&bad)
		_fc5_expect_code(t, &bad, diag.DIAG_T_ARG_COUNT_MISMATCH)
	}

	// 3. Excess argument span anchored on first excess arg (allows `@ts-expect-error` before args).
	{
		res := _fc5_check(`
			export const strictArgs = (function () {
				return 1;
				// @ts-expect-error
			})(1, 2, 3);
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// 4. `export { local as exported }` alias is not a local TDZ binding + optional chaining on `unknown`.
	{
		res := _fc5_check(`
			const globalThis_: typeof globalThis =
				(typeof globalThis === "object" && globalThis) || ({} as typeof globalThis);
			export { globalThis_ as globalThis };

			export function toKey(value: unknown): string | symbol {
				if (typeof value === "string" || typeof value === "symbol") return value;
				if (Object.is(value?.valueOf?.(), -0)) return "-0";
				return String(value);
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)

		bad := _fc5_check(`
			export function badUnknown(v: unknown) {
				return v?.nonExistentProp;
			}
		`)
		defer check_memory_result_destroy(&bad)
		_fc5_expect_code(t, &bad, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 5. Member access & `new` on `.Index` (`keyof T`) and `.Indexed_Access` (`T[K]`) + object spread of intersection `A & B`.
	{
		res := _fc5_check(`
			function keysToStr<T>(keys: Array<keyof T>): string[] {
				return keys.map(k => k.toString());
			}
			function invokeKey<T extends Record<PropertyKey, any>, K extends keyof T>(obj: T, key: K, args: any[], asNew: boolean) {
				if (asNew) return new obj[key](...args);
				return obj[key].apply(obj, args);
			}
			interface Filters { exact?: boolean; queryKey?: readonly unknown[]; }
			type WithRequired<T, K extends keyof T> = T & { [_ in K]: {} };
			declare function matchQuery(f: Filters): boolean;
			function find(filters: WithRequired<Filters, "queryKey">): boolean {
				const defaulted = { exact: true, ...filters };
				return matchQuery(defaulted);
			}
			void [keysToStr, invokeKey, find];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}

	// 6. Inference: `ArrayLike<T>` -> `Record<number, T>`, `any` -> `Record<string, T>`, `[...T]` -> `[...U]`,
	//    unconstrained fresh literal widening in `Map` entries, `object` -> `Record<K, V>` (`K = never`),
	//    and contextual tuple return propagation through `batch(() => items.map(... => [a, b]))`.
	{
		res := _fc5_check(`
			declare function toArray<T>(value: Record<string, T> | Record<number, T> | null | undefined): T[];
			declare function toArray<T>(value: T): Array<T[keyof T]>;
			function useToArray<T>(arr: ArrayLike<T>, dyn: any): [T[], any[]] {
				const a: T[] = toArray(arr);
				const b: any[] = toArray(dyn);
				return [a, b];
			}

			type Unzip<K extends unknown[]> = { [I in keyof K]: Array<K[I]> };
			declare function unzipCore<T extends unknown[]>(zipped: ReadonlyArray<[...T]>): Unzip<T>;
			function unzipWrap<T extends unknown[]>(zipped: ReadonlyArray<[...T]>): Unzip<T> {
				return unzipCore(zipped);
			}

			declare function makeMap<K, V>(entries: readonly (readonly [K, V])[]): { get(k: K): V | undefined };
			const esc = makeMap([["a", "b"], ["c", "d"]]);
			function lookupEsc(k: string): string | undefined { return esc.get(k); }

			declare function invertCore<K extends PropertyKey, V extends PropertyKey>(obj: Record<K, V>): Record<V, K>;
			function invertObj(obj: object): Record<string, string> { return invertCore(obj); }

			declare function batch<T>(cb: () => T): T;
			function setAll<D>(items: Array<{ key: readonly unknown[] }>, getVal: (k: readonly unknown[]) => D | undefined): Array<[readonly unknown[], D | undefined]> {
				return batch(() => items.map(({ key }) => [key, getVal(key)]));
			}
			void [useToArray, unzipWrap, lookupEsc, invertObj, setAll];
		`)
		defer check_memory_result_destroy(&res)
		_fc5_expect_ok(t, &res)
	}
}
