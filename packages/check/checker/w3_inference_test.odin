#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// W3 Inference, Calls & Overloads Regression Test Helpers
// =============================================================================

@(private = "file")
_w3_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w3_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w3_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. X-3: Branded / Template String Indexer Inference (incl. Named Interfaces)
// =============================================================================

@(test)
test_w3_x3_branded_and_template_string_indexer_inference :: proc(t: ^testing.T) {
	// Named interface with branded string indexer (`xstate` AdjacencyMap / EdgeMap pattern).
	{
		res := _w3_check(`
			type Brand<T, Tag extends string> = T & { __tag: Tag };
			type EventKey = Brand<string, "event">;
			interface EdgeMap {
				[k: EventKey]: { event: string; state: number };
			}
			function f(m: EdgeMap): string {
				let out = "";
				for (const v of Object.values(m)) {
					out += v.event;
					const n: number = v.state;
					void n;
				}
				return out;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x3_named_interface_branded_indexer")
	}

	// Mapped/Record type alias with branded string key (`xstate` ScheduledTimerId pattern).
	{
		res := _w3_check(`
			type ScheduledTimerId = string & { __scheduledTimerId: never };
			interface Timer { id: string; delay: number; }
			type TimerMap = Record<ScheduledTimerId, Timer>;
			function drain(timers: TimerMap): number {
				let sum = 0;
				for (const t of Object.values(timers)) {
					sum += t.delay;
					const id: string = t.id;
					void id;
				}
				return sum;
			}
			void drain;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x3_record_branded_indexer")
	}

	// Generic named interface (lazy Type_Reference) with template-literal indexer.
	{
		res := _w3_check(`
			interface HandlerMap<V> {
				[k: ` + "`on_${string}`" + `]: (val: V) => number;
			}
			function run(h: HandlerMap<string>): number {
				const fns = Object.values(h);
				return fns[0]("ok");
			}
			void run;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x3_generic_template_indexer")
	}

	// Anonymous object combining regular property + branded string indexer.
	{
		res := _w3_check(`
			type Key = string & { __k: 1 };
			declare function vals<T>(o: { [s: string]: T }): T[];
			declare const obj: { [k: Key]: number; extra: string };
			const out = vals(obj);
			const check: (number | string)[] = out;
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x3_anon_props_plus_branded_indexer")
	}

	// Soundness negative: named interface with `number` indexer + `length: number` MUST NOT
	// leak `length` or `number`-only indexer into `{ [s: string]: T }`.
	{
		res := _w3_check(`
			interface OnlyNum {
				length: number;
				[n: number]: string;
			}
			declare function strVals<T>(o: { [s: string]: T }): T;
			declare const x: OnlyNum;
			const r = strVals(x);
			const bad: string = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "x3_soundness_no_number_indexer_leak")
	}
}

// =============================================================================
// 2. P3-M: Union-Source Nominal Disjointness in Contextual Return Inference
// =============================================================================

@(test)
test_w3_p3m_union_source_nominal_disjointness :: proc(t: ^testing.T) {
	// `neverthrow` Ok/Err sibling class union return inference: `Err<A, E>` must not
	// structurally match `Ok<T, E>` when `Ok<A, E>` already nominally matches `Ok<T, E>`.
	{
		res := _w3_check(`
			class Ok<T, E> {
				constructor(readonly value: T) {}
				andThen<R extends Result<unknown, unknown>>(f: (t: T) => R): Result<unknown, R | E> {
					void f;
					return null as any;
				}
			}
			class Err<T, E> {
				constructor(readonly error: E) {}
				andThen<R extends Result<unknown, unknown>>(f: (t: T) => R): Result<unknown, R | E> {
					void f;
					return null as any;
				}
			}
			type Result<T, E> = Ok<T, E> | Err<T, E>;
			declare function ok<T, E = never>(value: T): Ok<T, E>;
			function map<A, E>(a: A): Result<A, E> {
				return ok(a);
			}
			void map;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3m_neverthrow_ok_err_disjoint")
	}

	// Derived subclass in union source MUST still contribute alongside base class
	// (if `Sub<Animal>` were skipped, `T` would infer `Dog` and reject `Sub<Animal>`!).
	{
		res := _w3_check(`
			class Animal { a!: 1; }
			class Dog extends Animal { d!: 2; }
			class Base<T> {
				val!: T;
			}
			class Sub<T> extends Base<T> {
				extra!: boolean;
			}
			declare function unwrap<T>(x: Base<T>): T;
			declare const u: Base<Dog> | Sub<Animal>;
			const res = unwrap(u);
			const okCheck: Animal = res;
			void okCheck;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3m_subclass_preserved_in_union")
	}

	// Negative soundness check: genuine mismatch in `Ok<A, E>` still errors.
	{
		res := _w3_check(`
			class Ok<T, E> {
				constructor(readonly value: T) {}
			}
			class Err<T, E> {
				constructor(readonly error: E) {}
			}
			type Result<T, E> = Ok<T, E> | Err<T, E>;
			declare function ok<T, E = never>(value: T): Ok<T, E>;
			function bad<E>(s: string): Result<number, E> {
				return ok(s);
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3m_genuine_mismatch_errors")
	}
}

// =============================================================================
// 3. P14: Object-Prop Tuple Context Propagation & Erased Generic Callback Priority
// =============================================================================

@(test)
test_w3_p14a_object_prop_tuple_context_propagation :: proc(t: ^testing.T) {
	// `tanstack-table` `createFacetedRowModel` pattern: `memoDeps: () => [...]`
	// against `memoDeps?: () => [...TDeps] | undefined` preserves tuple shape.
	{
		res := _w3_check(`
			interface MO<TDeps extends ReadonlyArray<any>, R> {
				memoDeps?: () => [...TDeps] | undefined;
				fn: (...args: NoInfer<TDeps>) => R;
			}
			declare function tm<TDeps extends ReadonlyArray<any>, R>(o: MO<TDeps, R>): R;
			const out = tm({
				memoDeps: () => [1 as number, "hi" as string, true as boolean],
				fn: (a, b, c) => {
					const x: number = a;
					const y: string = b;
					const z: boolean = c;
					void [x, y, z];
					return 42;
				},
			});
			const check: number = out;
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p14a_object_prop_variadic_tuple_return")
	}

	// Soundness check: `a` is genuinely `number`, not `any`.
	{
		res := _w3_check(`
			interface MO<TDeps extends ReadonlyArray<any>, R> {
				memoDeps?: () => [...TDeps] | undefined;
				fn: (...args: NoInfer<TDeps>) => R;
			}
			declare function tm<TDeps extends ReadonlyArray<any>, R>(o: MO<TDeps, R>): R;
			tm({
				memoDeps: () => [1 as number, "hi" as string],
				fn: (a, b) => {
					const bad: string = a;
					void [bad, b];
					return 0;
				},
			});
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p14a_tuple_elem_not_any")
	}

	// Top-level callable argument returning variadic tuple also preserves tuple shape.
	{
		res := _w3_check(`
			declare function runTuple<T extends ReadonlyArray<any>>(cb: () => [...T]): T;
			const tup = runTuple(() => [1 as number, "ok" as string]);
			const first: number = tup[0];
			const second: string = tup[1];
			void [first, second];
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p14a_top_level_callable_tuple_return")
	}
}

@(test)
test_w3_p14b_erased_generic_callback_does_not_override_covariant :: proc(t: ^testing.T) {
	// `tanstack-table` `columnVisibilityFeature` pattern: erased generic callback `getVis`
	// must NOT hijack `TObj` away from concrete covariant argument `child`.
	{
		res := _w3_check(`
			interface ColCore<in out F, in out D, V> {
				id: string;
				v: V;
				cols: ColCore<F, D, V>[];
			}
			interface ColInt<in out F, in out D, V> extends ColCore<F, D, V> {
				extra?: number;
			}
			declare function callMemo<TObj extends Record<string, any>, TArgs extends any[], TRet>(
				obj: TObj,
				k: string,
				fn: (obj: TObj, ...args: TArgs) => TRet,
				...args: TArgs
			): TRet;
			export function getVis<F extends object, D extends object, V = unknown>(col: ColInt<F, D, V>): boolean {
				return col.cols.some((child) => callMemo(child, "getVis", getVis));
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p14b_erased_generic_cb_preserves_covariant")
	}

	// Reversed argument order (generic callback BEFORE concrete covariant argument) also works!
	{
		res := _w3_check(`
			interface ColCore<in out F, in out D, V> {
				id: string;
				v: V;
				cols: ColCore<F, D, V>[];
			}
			interface ColInt<in out F, in out D, V> extends ColCore<F, D, V> {
				extra?: number;
			}
			declare function callMemoRev<TObj extends Record<string, any>, TRet>(
				fn: (obj: TObj) => TRet,
				obj: TObj
			): TRet;
			export function getVis<F extends object, D extends object, V = unknown>(col: ColInt<F, D, V>): boolean {
				return col.cols.some((child) => callMemoRev(getVis, child));
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p14b_erased_generic_cb_reversed_arg_order")
	}

	// Fallback when ONLY the generic callback provides an inference site for `TObj`.
	{
		res := _w3_check(`
			interface Box<T extends string> { tag: T }
			declare function inspect<T extends string>(b: Box<T>): boolean;
			declare function onlyCb<X>(fn: (x: X) => boolean): X;
			const r = onlyCb(inspect);
			const tag: string = r.tag;
			void tag;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p14b_erased_generic_cb_fallback_when_sole_site")
	}
}

// =============================================================================
// 4. P3-N & P15b: Union Call Signatures Dedup/Combine + Return Subtype Reduction
// =============================================================================

@(test)
test_w3_p3n_union_call_signature_dedup_and_combine :: proc(t: ^testing.T) {
	// `jotai` `atomWithObservable` pattern: duplicated overloaded union constituents
	// deduplicate so Pass 2 synthesizes both overloads instead of intersecting them!
	{
		res := _w3_check(`
			type Observer<T> = { next(v: T): void; error(e: unknown): void };
			type Sub1<T> = { subscribe(o: Observer<T>): void };
			type Sub2<T> = {
				subscribe(o: Partial<Observer<T>>): void;
				subscribe(next: (v: T) => void): void;
			};
			type Combined<T> = Sub1<T> | Sub2<T> | Sub1<T> | Sub2<T>;
			declare const u: Combined<number>;
			u.subscribe({ next(v) { void v; }, error(e) { void e; } });
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3n_jotai_dedup_overloaded_union")
	}

	// Genuinely distinct multi-overload union constituents mixed with single-sig constituent.
	{
		res := _w3_check(`
			type A = { sub(o: { a: number; b?: number }): string; sub(n: (v: number) => void): number };
			type B = { sub(o: { a: number; c?: string }): boolean; sub(n: (v: number) => void): number };
			type C = { sub(o: { a: number; b: number; c: string }): void };
			declare const u: A | B | C;
			const r = u.sub({ a: 1, b: 2, c: "ok" });
			const check: string | boolean | void = r;
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3n_distinct_multi_overload_with_single")
	}

	// Negative check: invalid argument against combined union overloads still fails.
	{
		res := _w3_check(`
			type A = { sub(o: { a: number }): void; sub(n: (v: number) => void): void };
			type B = { sub(o: { a: number; b: string }): void };
			declare const u: A | B;
			u.sub(123);
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "invalid call arg to union overloads must fail")
	}
}

@(test)
test_w3_p15b_union_call_return_subtype_reduction :: proc(t: ^testing.T) {
	// `remeda` `splice.ts` pattern: `(readonly unknown[] | readonly []).concat()`
	// subtype-reduces `unknown[] | never[]` -> `unknown[]` so `.splice(...)` succeeds!
	{
		res := _w3_check(`
			type IC = readonly unknown[] | readonly [];
			function sp<T extends IC>(data: T, repl: readonly T[number][] = []): T[number][] {
				const result = data.concat();
				result.splice(0, 1, ...repl);
				return result;
			}
			void sp;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p15b_remeda_splice_concat_subtype_reduce")
	}

	// Direct check: `unknown[] | never[]` reduces to `unknown[]` allowing `.push(1)`.
	{
		res := _w3_check(`
			declare const u: readonly unknown[] | readonly [];
			const arr = u.concat();
			arr.push(1);
			const check: unknown[] = arr;
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p15b_concat_allows_push")
	}

	// Negative check: unrelated return types `string | number` are NOT reduced.
	{
		res := _w3_check(`
			declare const f: (() => string) | (() => number);
			const bad: string = f();
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p15b_unrelated_union_not_reduced")
	}
}

// =============================================================================
// 5. P1 & P11: Tuple-Literal Element Elaboration & Package-Visible Rest Helper
// =============================================================================

@(test)
test_w3_p1_tuple_literal_element_elaboration :: proc(t: ^testing.T) {
	// Failing element 0 in tuple literal attaches error to element 0's line (not `[` line).
	{
		res := _w3_check(`
			declare function takeTuple(arg: readonly [fn: (x: number) => void, n: number]): void;
			declare const badFn: (x: string) => void;
			takeTuple([
				// @ts-expect-error
				badFn,
				1,
			]);
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p1_tuple_elem0_elaboration")
	}

	// Failing element 1 in tuple literal attaches error to element 1's line.
	{
		res := _w3_check(`
			declare function takeTuple(arg: readonly [fn: (x: number) => void, n: number]): void;
			declare const goodFn: (x: number) => void;
			takeTuple([
				goodFn,
				// @ts-expect-error
				"not-a-number",
			]);
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p1_tuple_elem1_elaboration")
	}

	// `NoInfer<readonly [...]>` unwraps cleanly during tuple-literal elaboration (`remeda` pattern).
	{
		res := _w3_check(`
			declare function withLazy<P>(lazy: (arg: P) => void, arg: NoInfer<P>): void;
			declare const lazy1: (arg: readonly [fn: (x: number) => void, n: number]) => void;
			declare const badFn: (x: string) => void;
			withLazy(lazy1, [
				// @ts-expect-error
				badFn,
				1,
			]);
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p1_no_infer_tuple_elem_elaboration")
	}

	// Tuple length mismatch attaches to `[` (whole array literal), NOT an inner element.
	{
		res := _w3_check(`
			declare function takePair(arg: readonly [number, string]): void;
			// @ts-expect-error
			takePair([
				1,
			]);
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p1_tuple_arity_mismatch_on_bracket")
	}
}

@(test)
test_w3_p11_non_array_rest_helper_package_visibility :: proc(t: ^testing.T) {
	// Verify `_get_non_array_rest_type` is package-visible (`private = "package"`)
	// for Track W3-3 (`relater_sig.odin`) and handles non-rest signatures cleanly.
	res := _w3_check(`export const x = 1;`)
	defer check_memory_result_destroy(&res)
	_w3_expect_ok(t, &res, "p11_smoke")

	empty_sig: ct.Signature
	rest_t, fixed := _get_non_array_rest_type(nil, &empty_sig)
	testing.expect_value(t, rest_t, ct.TYPE_NONE)
	testing.expect_value(t, fixed, 0)
}
