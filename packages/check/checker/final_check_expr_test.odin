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

		void [eff2, tOr2, C, chk, maybeA];
	`)
	defer check_memory_result_destroy(&res)
	_fc5_expect_ok(t, &res)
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
