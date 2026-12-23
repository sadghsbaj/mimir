#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Wave D3 Test Helpers
// =============================================================================

@(private = "file")
_d3_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_d3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_d3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_d3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_d3_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _d3_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Block-Bodied Functions/Methods Honor `expected_ret` & Preserve Literals
// =============================================================================

@(test)
test_wave_d3_block_bodied_contextual_returns :: proc(t: ^testing.T) {
	// Positive: block-bodied arrows, async functions, and methods honor contextual return types
	// and preserve literal/tuple/callback types without force-widening.
	{
		res := _d3_check(`
			type Res = { kind: "ok"; value: number } | { kind: "err"; msg: string };

			const makeRes: (ok: boolean) => Res = (ok) => {
				if (ok) {
					return { kind: "ok", value: 1 };
				}
				return { kind: "err", msg: "fail" };
			};

			const getStatus: () => "ok" | "err" = () => {
				return "ok";
			};

			const getAsyncRes: () => Promise<Res> = async () => {
				return { kind: "ok", value: 42 };
			};

			const getAsyncStatus: () => Promise<"ok" | "err"> = async () => {
				return "ok";
			};

			const getPair: () => [string, number] = () => {
				return ["hello", 123];
			};

			const makeAdder: () => (x: number) => number = () => {
				return x => x + 1;
			};

			interface Builder {
				build(): { tag: "a" | "b" };
			}
			const b: Builder = {
				build() {
					return { tag: "a" };
				},
			};

			void [makeRes, getStatus, getAsyncRes, getAsyncStatus, getPair, makeAdder, b];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: wrong literal returned from block-bodied arrow MUST fail.
	{
		res := _d3_check(`
			type Res = { kind: "ok" } | { kind: "err" };
			const bad: () => Res = () => {
				return { kind: "unknown" };
			};
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 2: wrong literal returned from async block-bodied arrow MUST fail.
	{
		res := _d3_check(`
			const bad: () => Promise<"ok" | "err"> = async () => {
				return "nope";
			};
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. Overload Resolution Soundness, Fallback Instantiation & Syntactic Literals
// =============================================================================

@(test)
test_wave_d3_overload_resolution_and_fallback :: proc(t: ^testing.T) {
	// Positive (a): Valibot-style `@ts-expect-error` inside a winning overloaded callback
	// MUST be satisfied without rejecting the overload or emitting `unused_ts_expect_error`!
	{
		res := _d3_check(`
			declare function check<T>(fn: (x: T) => boolean): T;
			declare function check<T>(fn: (x: T) => boolean, msg: string): T;

			declare function withStr(cb: (s: string) => boolean): number;
			declare function withStr(cb: (s: string) => boolean, tag: string): string;

			const r: number = withStr((s) => {
				// @ts-expect-error s is string, not number
				const bad: number = s;
				return s.length > 0;
			});
			void [check, r];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative (a): real inner error inside winning overloaded callback MUST report the
	// inner error (not `no_overload_matches`)!
	{
		res := _d3_check(`
			declare function withStr(cb: (s: string) => void): number;
			declare function withStr(cb: (s: string) => void, tag: string): string;

			withStr((s) => {
				const bad: number = s;
				void bad;
			});
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		testing.expect(t, !_d3_has_code(&res, diag.DIAG_T_NO_OVERLOAD_MATCHES), "must not emit no_overload_matches when overload matched")
	}

	// Positive/Negative (b): when ALL overloads fail on a generic overloaded function,
	// emit `no_overload_matches` AND instantiate the fallback return type (no raw `T` leak!).
	{
		res := _d3_check(`
			interface Box<T> { value: T }
			declare function wrap<T>(x: T, mode: "a"): Box<T>;
			declare function wrap<T>(x: T, mode: "b"): Box<T>;

			const b = wrap("hello", "bad");
			const s: string = b.value;
			void s;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
		testing.expect(t, !_d3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "fallback Box<T> must instantiate T=string without cascading errors")
	}

	// Positive (c): syntactic-only `SignatureFlagsHasLiteralTypes` — type alias `Mode` is
	// NOT promoted ahead of declaration order, whereas syntactic literal `"a"` IS promoted.
	{
		res := _d3_check(`
			type Mode = "a" | "b";
			declare function pick(x: Mode): number;
			declare function pick(x: "a"): string;
			const p1: string = pick("a");
			const p2: number = pick("b");

			declare function keepOrder(x: string): number;
			declare function keepOrder(x: Mode): string;
			const k1: number = keepOrder("a");

			void [p1, p2, k1];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}
}

// =============================================================================
// 3. Contextual Template Literals
// =============================================================================

@(test)
test_wave_d3_contextual_template_literals :: proc(t: ^testing.T) {
	// Positive: contextual template literals preserve exact string/template literal types.
	{
		res := _d3_check(`
			declare const s: string;
			declare const k: "x" | "y";

			const noSub: "foo" | "bar" = ` + "`foo`" + `;
			const prefixed: ` + "`pre_${string}`" + ` = ` + "`pre_${s}`" + `;
			const finite: "a_x" | "a_y" = ` + "`a_${k}`" + `;

			function keepStr<T extends string>(v: T): T { return v; }
			const kept: ` + "`id_${string}`" + ` = keepStr(` + "`id_${s}`" + `);

			const map = { k_x: 1, k_y: "hi" };
			const v: number | string = map[` + "`k_${k}`" + `];

			void [noSub, prefixed, finite, kept, v];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: mismatched contextual template literal MUST fail.
	{
		res := _d3_check(`
			declare const s: string;
			const bad: ` + "`pre_${string}`" + ` = ` + "`other_${s}`" + `;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 2: uncontextualized template expression widens to `string`.
	{
		res := _d3_check(`
			declare const s: string;
			const widened = ` + "`pre_${s}`" + `;
			const bad: ` + "`pre_${string}`" + ` = widened;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. Union-of-Tuples Out-of-Bounds & Indexing by `never`
// =============================================================================

@(test)
test_wave_d3_union_of_tuples_and_never_index :: proc(t: ^testing.T) {
	// Positive: union-of-tuples partial OOB yields `T | undefined`; indexing by `never` yields `never`.
	{
		res := _d3_check(`
			declare const a: [string] | [string, number];
			const x: number | undefined = a[1];

			declare const b: [] | [string, ...number[]];
			const y: number | undefined = b[1];

			declare const d: [string] | string[];
			const w: string | undefined = d[1];

			declare const obj: { foo: number };
			declare const n: never;
			const nv: never = obj[n];
			const asStr: string = obj[n];

			void [x, y, w, nv, asStr];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: out of bounds for ALL tuple constituents MUST emit `DIAG_T_INVALID_INDEX`.
	{
		res := _d3_check(`
			declare const c: [string] | [number];
			const z = c[1];
			void z;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}

	// Negative 2: `([string] | [string, number])[1]` includes `undefined` and is NOT assignable to `number`.
	{
		res := _d3_check(`
			declare const a: [string] | [string, number];
			const bad: number = a[1];
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 5. Equality vs `null` / `undefined` Never Emits TS2367
// =============================================================================

@(test)
test_wave_d3_equality_vs_null_undefined :: proc(t: ^testing.T) {
	// Positive: `==`/`!=`/`===`/`!==` against `null` or `undefined` is always valid.
	{
		res := _d3_check(`
			declare const s: string;
			declare const n: number;
			const c1: boolean = s === null;
			const c2: boolean = s !== undefined;
			const c3: boolean = null == n;
			const c4: boolean = undefined != s;
			void [c1, c2, c3, c4];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: disjoint non-nullable types MUST still emit `DIAG_T_INVALID_OPERATOR`.
	{
		res := _d3_check(`
			declare const s: string;
			declare const n: number;
			const bad = s === n;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// Negative 2: union `number | null` vs `string` MUST still emit `DIAG_T_INVALID_OPERATOR`.
	{
		res := _d3_check(`
			declare const s: string;
			declare const nn: number | null;
			const bad = s === nn;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
}

// =============================================================================
// 6. Union Signatures: Generic Union Methods & `TYPE_UNKNOWN` Padding
// =============================================================================

@(test)
test_wave_d3_union_signatures_generic_and_unknown_padding :: proc(t: ^testing.T) {
	// Positive: shorter-arity union members pad with `unknown`; generic union methods synthesize cleanly.
	{
		res := _d3_check(`
			declare const f1: (() => number) | ((a: string) => string);
			const r1: number | string = f1("hi");

			declare const f2: ((a: string) => void) | ((a: string, b?: number) => void);
			f2("hi");
			f2("hi", 42);

			declare const f3: (<T>(x: T) => T) | (<U>(x: U) => U[]);
			const r3: string | string[] = f3("hi");

			declare const f4: (<T>(x: T) => T) | ((x: string) => number);
			const r4: "hi" | number = f4("hi");

			interface ElA {
				addEventListener<K extends "click">(type: K, fn: (ev: number) => void): void;
				addEventListener(type: string, fn: (ev: unknown) => void): void;
			}
			interface ElB {
				addEventListener<K extends "keydown">(type: K, fn: (ev: string) => void): void;
				addEventListener(type: string, fn: (ev: unknown) => void): void;
			}
			declare const el: ElA | ElB;
			el.addEventListener("custom", (_ev) => {});

			void [r1, r3, r4];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: `TYPE_UNKNOWN` padding keeps `unknown & string = string` (NOT `any`!), so `123` MUST fail!
	{
		res := _d3_check(`
			declare const f1: (() => number) | ((a: string) => string);
			f1(123);
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// Negative 2: missing required arg (`min_arg_count = max(0, 1) = 1`) MUST fail!
	{
		res := _d3_check(`
			declare const f1: (() => number) | ((a: string) => string);
			f1();
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_ARG_COUNT_MISMATCH)
	}
}

// =============================================================================
// 7. Object Literal Methods Bind `cur_this_type = NonNullable<effective_ctx>`
// =============================================================================

@(test)
test_wave_d3_object_literal_method_this_binding :: proc(t: ^testing.T) {
	// Positive: contextual type (including optional `T | undefined`) types `this` in methods & getters,
	// and Valibot-style `@ts-expect-error` on invalid `this.missing` is accurately satisfied!
	{
		res := _d3_check(`
			interface Schema {
				kind: "schema";
				type: "string";
				run(): string;
				get label(): string;
			}

			function createSchema(): Schema {
				return {
					kind: "schema",
					type: "string",
					run() {
						const k: "schema" = this.kind;
						// @ts-expect-error nonexistent property on Schema
						void this.nonExistent;
						return this.type + k;
					},
					get label() {
						return this.type;
					},
				};
			}

			const maybeSchema: { x: number; getX(): number } | undefined = {
				x: 10,
				getX() {
					return this.x;
				},
			};

			void [createSchema, maybeSchema];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative 1: invalid `this.missing` inside contextual object literal method MUST emit `property_not_exist`.
	{
		res := _d3_check(`
			const obj: { a: number; m(): number } = {
				a: 1,
				m() {
					return this.missing;
				},
			};
			void obj;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative 2: object literal inside a class method MUST bind `this` to the object's contextual type, NOT the class!
	{
		res := _d3_check(`
			class Outer {
				outerProp = 1;
				make() {
					const inner: { a: number; m(): number } = {
						a: 2,
						m() {
							return this.outerProp;
						},
					};
					return inner;
				}
			}
			void Outer;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 8. Overloaded Contextual Sig, Union Spread, `<const T>`, `+=`, `inferFromSignatures`
// =============================================================================

@(test)
test_wave_d3_additional_general_ts_parity :: proc(t: ^testing.T) {
	// Positive: all 5 additional general TS rules.
	{
		res := _d3_check(`
			// 8a. Intersected contextual signature for overloaded callable target (Hono SetHeaders pattern)
			type SetHeaders = {
				(name: "Content-Type", value: string): void;
				(name: string, value: string): void;
			};
			const setHeader: SetHeaders = (name, value) => {
				const isAuth: boolean = name === "Authorization";
				const len: number = value.length;
				void [isAuth, len];
			};

			type OverloadedHandler = {
				(a: string): void;
				(a: string, b: number): void;
			};
			const handler: OverloadedHandler = (a, b?) => {
				const s: string = a;
				const n: number = b ?? 0;
				void [s, n];
			};

			// 8b. Object spread over union object types & conditional spread
			declare const u: { kind: "a"; x: number } | { kind: "b"; y: string };
			const spreadU = { base: true, ...u };
			const checkU: ({ base: boolean; kind: "a"; x: number } | { base: boolean; kind: "b"; y: string }) = spreadU;

			declare const flag: boolean;
			const condSpread = { a: 1, ...(flag && { b: "hi" }) };
			const aNum: number = condSpread.a;
			const bOpt: string | undefined = condSpread.b;

			// 8c. const T does NOT over-propagate readonly to sibling mutable arrays or nested calls
			function define<const T>(opts: { tag: T; items: number[] }): T {
				return opts.tag;
			}
			const tagVal: readonly ["x", "y"] = define({ tag: ["x", "y"], items: [1, 2, 3] });

			function keep<const T>(x: T): T { return x; }
			function sum(xs: number[]): number { return xs.length; }
			const kept = keep({ n: sum([1, 2, 3]) });

			// 8d. += with string RHS
			let sOpt: string | undefined;
			sOpt += "hello";
			let uVal: unknown = 1;
			uVal += "world";

			// 8e. Bottom-up inferFromSignatures erases generic source signature to base constraint
			type ReturnOf<F> = F extends (x: any) => infer R ? R : "FAILED";
			type GenRet = ReturnOf<<T extends string>(x: T) => T[]>;
			declare const gr: GenRet;
			const grCheck: string[] = gr;

			declare function extractGenRet<R>(fn: <U extends string>(x: U) => R): R;
			const extRet = extractGenRet(<T extends string>(x: T): T[] => [x]);
			const extCheck: string[] = extRet;

			void [setHeader, handler, checkU, aNum, bOpt, tagVal, kept, sOpt, uVal, grCheck, extCheck];
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_ok(t, &res)
	}

	// Negative (8d): `number += "bad"` MUST fail with `DIAG_T_TYPE_NOT_ASSIGNABLE`.
	{
		res := _d3_check(`
			let n: number = 1;
			n += "bad";
			void n;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative (8e): erased generic signature return is `string[]`, NOT `number[]`.
	{
		res := _d3_check(`
			declare function extractGenRet<R>(fn: <U extends string>(x: U) => R): R;
			const extRet = extractGenRet(<T extends string>(x: T): T[] => [x]);
			const bad: number[] = extRet;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_d3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}
