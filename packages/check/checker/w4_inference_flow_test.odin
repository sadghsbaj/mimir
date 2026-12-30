#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// W4 Inference, Union Calls, Contextual Rest, Elaboration & Narrowing Tests
// =============================================================================

@(private = "file")
_w4_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w4_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w4_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w4_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w4_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w4_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Return_Type Priority vs Default: Strict Subtype Preserves Indexed Access
//    (`hono-src/src/context.ts:420-421`)
// =============================================================================

@(test)
test_w4_return_type_default_preserves_indexed_access :: proc(t: ^testing.T) {
	// `HonoRequest<P, I['out']>` contextual return type must NOT be clobbered to
	// `HonoRequest<P, {}>` by default `T extends Input['out'] = {}` because `{}` is NOT
	// a strict subtype of deferred indexed access `I['out']`.
	{
		res := _w4_check(`
			type Input = { in?: Record<string, unknown>; out?: Record<string, unknown> };
			class HonoRequest<P extends string = '/', T extends Input['out'] = {}> {
				path: P;
				private _marker!: (x: T) => T;
				constructor(raw: string, path: P = '/' as P) {
					this.path = path;
					void raw;
				}
				getData(): T {
					return this._marker(undefined as any);
				}
			}
			class Context<P extends string = any, I extends Input = {}> {
				#raw: string;
				#path: P;
				#req?: HonoRequest<P, I['out']>;
				constructor(raw: string, path: P) {
					this.#raw = raw;
					this.#path = path;
				}
				get req(): HonoRequest<P, I['out']> {
					this.#req ??= new HonoRequest(this.#raw, this.#path);
					return this.#req;
				}
			}
			void Context;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "hono_context_req_indexed_access_preserved")
	}

	// Negative soundness check: explicit `new HonoRequest<P, {}>(...)` MUST still fail
	// assignability to invariant `HonoRequest<P, I['out']>`.
	{
		res := _w4_check(`
			type Input = { out?: Record<string, unknown> };
			class HonoRequest<P extends string = '/', T extends Input['out'] = {}> {
				path: P;
				private _marker!: (x: T) => T;
				constructor(raw: string, path: P = '/' as P) {
					this.path = path;
					void raw;
				}
				getData(): T {
					return this._marker(undefined as any);
				}
			}
			function bad<P extends string, I extends Input>(raw: string, path: P): HonoRequest<P, I['out']> {
				return new HonoRequest<P, {}>(raw, path);
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "hono_explicit_empty_obj_still_fails")
	}
}

// =============================================================================
// 2. Union Signatures: Deferred Structural Dedup Avoids Return-Type Explosion
//    (`hono-src/src/hono-base.ts` T3156 + `jotai` P3-N)
// =============================================================================

@(test)
test_w4_union_signatures_deferred_dedup :: proc(t: ^testing.T) {
	// Pass 1 matches identical params across overloaded generic router union WITHOUT
	// eager O(N^2 * overloads) return-type `.Identity` instantiations.
	{
		res := _w4_check(`
			type MergeSchema<S, P extends string, R> = S & { [K in P]: R };
			interface Router<S> {
				get<P extends string, R>(path: P, h: () => R): Router<MergeSchema<S, P, R>>;
				get<P extends string, R1, R2>(path: P, h1: () => R1, h2: () => R2): Router<MergeSchema<S, P, R1 | R2>>;
				get<P extends string, R1, R2, R3>(path: P, h1: () => R1, h2: () => R2, h3: () => R3): Router<MergeSchema<S, P, R1 | R2 | R3>>;
			}
			type BigUnion =
				| Router<{ a: 1 }>
				| Router<{ b: 2 }>
				| Router<{ c: 3 }>
				| Router<{ d: 4 }>
				| Router<{ e: 5 }>
				| Router<{ f: 6 }>
				| Router<{ g: 7 }>
				| Router<{ h: 8 }>;
			declare const r: BigUnion;
			const next = r.get("/users", () => ({ id: 1 }));
			void next;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "hono_overloaded_router_union_no_explosion")
	}

	// Post-Pass-1 dedup: two structurally identical overloaded constituents with DISTINCT
	// `Sig_Id`s (separate anonymous object types) mixed with a single-sig constituent still
	// deduplicate so Pass 2 succeeds (`jotai` P3-N invariant).
	{
		res := _w4_check(`
			type Obs<T> = { next(v: T): void; error(e: unknown): void };
			type Single<T> = { subscribe(o: Obs<T>): void };
			type MultiA<T> = {
				subscribe(o: Partial<Obs<T>>): void;
				subscribe(next: (v: T) => void): void;
			};
			type MultiB<T> = {
				subscribe(o: Partial<Obs<T>>): void;
				subscribe(next: (v: T) => void): void;
			};
			declare const u: Single<number> | MultiA<number> | MultiB<number>;
			u.subscribe({ next(v) { void v; }, error(e) { void e; } });
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "post_pass1_dedup_distinct_sig_ids")
	}
}

// =============================================================================
// 3. Union Signature Return Reduction: Preserve `Promise | PromiseLike`,
//    Absorb Empty Array `never[]` (`trpc/unpromise.ts:111` + `remeda/splice.ts`)
// =============================================================================

@(test)
test_w4_union_signature_return_preserves_promise_and_reduces_never_array :: proc(t: ^testing.T) {
	// `trpc/vendor/unpromise/unpromise.ts:111`: calling `.then(...)` on
	// `Promise<void> | PromiseLike<void>` MUST preserve `Promise<void> | PromiseLike<void>`
	// so `"catch" in thenReturn` narrows cleanly to `Promise<void>`.
	{
		res := _w4_check(`
			function attach(p: Promise<void> | PromiseLike<void>) {
				const thenReturn = p.then(() => {}, () => {});
				if (typeof thenReturn === "object" && thenReturn !== null && "catch" in thenReturn) {
					const asPromise: Promise<void> = thenReturn;
					thenReturn.catch(() => {});
					void asPromise;
				}
			}
			void attach;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "trpc_unpromise_promise_union_preserved")
	}

	// Negative soundness check: calling `thenReturn.catch(...)` WITHOUT `"catch" in thenReturn`
	// MUST fail because `PromiseLike<void>` has no `.catch`.
	{
		res := _w4_check(`
			function attachBad(p: Promise<void> | PromiseLike<void>) {
				const thenReturn = p.then(() => {}, () => {});
				thenReturn.catch(() => {});
			}
			void attachBad;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "trpc_unpromise_unguarded_catch_errors")
	}

	// `remeda/src/splice.ts` P15b: `(readonly unknown[] | readonly []).concat()` MUST STILL
	// reduce `unknown[] | never[]` -> `unknown[]` so `.splice(...)` works.
	{
		res := _w4_check(`
			type IC = readonly unknown[] | readonly [];
			function sp<T extends IC>(data: T, repl: readonly T[number][] = []): T[number][] {
				const result = data.concat();
				result.splice(0, 1, ...repl);
				return result;
			}
			void sp;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "remeda_splice_never_array_still_reduced")
	}

	// Soundness: `readonly never[] | string[]` must NOT drop `readonly never[]` into mutable `string[]`.
	{
		res := _w4_check(`
			declare const f: (() => readonly never[]) | (() => string[]);
			const bad: string[] = f();
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "readonly_never_array_not_collapsed_to_mutable")
	}
}

// =============================================================================
// 4. Concise Arrow & Conditional Expression Assignability Elaboration
//    (`remeda/internal/purryByArity.ts:38,45`)
// =============================================================================

@(test)
test_w4_concise_arrow_conditional_elaboration :: proc(t: ^testing.T) {
	// Concise arrow returning a multi-line conditional elaborates onto the failing branch's
	// span so `// @ts-expect-error` directly above the failing branch consumes it cleanly!
	{
		res := _w4_check(`
			const pick = (flag: boolean): number =>
				flag
					? 42
					: // @ts-expect-error
					  "not-a-number";
			void pick;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "concise_arrow_conditional_alternate_elaboration")
	}

	// Nested multi-line conditional elaborates recursively to the exact failing leaf branch.
	{
		res := _w4_check(`
			const pickNested = (a: boolean, b: boolean): number =>
				a
					? 1
					: b
						? 2
						: // @ts-expect-error
						  "bad-leaf";
			void pickNested;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "concise_arrow_nested_conditional_elaboration")
	}

	// Async concise arrow unwraps `Promise<T>` on branch types during conditional elaboration.
	{
		res := _w4_check(`
			const pickAsync = async (flag: boolean): Promise<number> =>
				flag
					? Promise.resolve(1)
					: // @ts-expect-error
					  Promise.resolve("bad-async");
			void pickAsync;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "concise_async_arrow_conditional_elaboration")
	}

	// Concise arrow returning an object literal also elaborates to the failing property span.
	{
		res := _w4_check(`
			const makeObj = (): { a: number; b: string } => ({
				a: 1,
				// @ts-expect-error
				b: 999,
			});
			void makeObj;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "concise_arrow_object_literal_elaboration")
	}

	// Negative check: without `@ts-expect-error`, the failing branch still reports an error.
	{
		res := _w4_check(`
			const pickBad = (flag: boolean): number =>
				flag
					? 42
					: "still-an-error";
			void pickBad;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "concise_arrow_conditional_still_errors")
	}
}

// =============================================================================
// 5. Contextual Rest Parameter Base-Constraint Unwrapping
//    (`radashi/curry/flip.ts:20`)
// =============================================================================

@(test)
test_w4_contextual_rest_param_base_constraint :: proc(t: ^testing.T) {
	// `radashi/curry/flip.ts:20`: `(...args: Flip<TArgs>) => TResult` unwraps the base
	// constraint of `Flip<TArgs>` so `(arg2, arg1, ...args)` does NOT emit TS7019!
	{
		res := _w4_check(`
			type Flip<TArgs extends any[]> = TArgs extends [infer A, infer B, ...infer Rest]
				? [B, A, ...Rest]
				: TArgs;
			function flip<TArgs extends [any, any, ...any[]], TResult>(
				fn: (...args: TArgs) => TResult,
			): (...args: Flip<TArgs>) => TResult {
				return (arg2, arg1, ...args) => fn(...([arg1, arg2, ...args] as unknown as TArgs));
			}
			void flip;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "radashi_flip_contextual_rest_no_ts7019")
	}

	// Constrained type parameter tuple `T extends [string, number, ...boolean[]]` contextually
	// types `...rest` as `boolean[]` (not `any[]`).
	{
		res := _w4_check(`
			function wrap<T extends [string, number, ...boolean[]]>(
				cb: (...args: T) => void,
			): (...args: T) => void {
				return (a, b, ...rest) => {
					const s: string = a;
					const n: number = b;
					const bs: boolean[] = rest;
					void [s, n, bs, cb];
				};
			}
			void wrap;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "constrained_tuple_rest_param_typed")
	}

	// Soundness check: `rest` in `T extends [string, number, ...boolean[]]` is `boolean[]`, NOT `any[]`.
	{
		res := _w4_check(`
			function wrapBad<T extends [string, number, ...boolean[]]>(): (...args: T) => void {
				return (a, b, ...rest) => {
					const bad: string[] = rest;
					void [a, b, bad];
				};
			}
			void wrapBad;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "constrained_tuple_rest_soundness")
	}

	// Negative check: genuinely uncontextualized `(...args) => ...` still emits implicit-any error.
	{
		res := _w4_check(`
			const f = (...args) => args;
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY, "uncontextualized_rest_still_implicit_any")
	}
}

// =============================================================================
// 6. Type Predicate Narrowing Preserves `Type_Parameter` via Intersection
//    (`vue-reactivity/reactive.ts:452`)
// =============================================================================

@(test)
test_w4_type_predicate_narrowing_preserves_type_parameter :: proc(t: ^testing.T) {
	// `vue-reactivity/reactive.ts:452`: `isObject(value)` (`val is Record<any, any>`)
	// MUST narrow `T` to `T & Record<any, any>` instead of replacing `T` with `Record<any, any>`.
	{
		res := _w4_check(`
			const isObject = (val: unknown): val is Record<any, any> =>
				val !== null && typeof val === "object";
			declare function reactive<T extends object>(target: T): T;
			export const toReactive = <T extends unknown>(value: T): T =>
				isObject(value) ? reactive(value) : value;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "vue_reactivity_to_reactive_preserves_T")
	}

	// Inside `if (isObject(value))`, `value` is assignable to BOTH `T` AND `Record<any, any>` / `object`.
	{
		res := _w4_check(`
			const isObject = (val: unknown): val is Record<any, any> =>
				val !== null && typeof val === "object";
			function inspect<T>(value: T): T {
				if (isObject(value)) {
					const asObj: object = value;
					const asRec: Record<any, any> = value;
					const asT: T = value;
					void [asObj, asRec];
					return asT;
				}
				return value;
			}
			void inspect;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "narrowed_tp_retains_both_T_and_record")
	}

	// Negative soundness check: outside `isObject(value)`, unconstrained `T` is NOT assignable to `object`.
	{
		res := _w4_check(`
			declare function reactive<T extends object>(target: T): T;
			export const badReactive = <T extends unknown>(value: T): T =>
				reactive(value);
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "unnarrowed_T_not_assignable_to_object")
	}
}
