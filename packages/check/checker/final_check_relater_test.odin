#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

@(private = "file")
_fc2_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_fc2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _fc2_strict_cfg(), context.allocator)
}

@(private = "file")
_fc2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			if d.severity == .Error {
				testing.expectf(
					t,
					false,
					"[%s] unexpected error code=%v tag=%s exp=%q got=%q hint=%q",
					label,
					d.code,
					d.tag,
					d.expected,
					d.found,
					d.hint,
				)
			}
		}
	}
	testing.expectf(t, !res.has_errors, "[%s] expected 0 errors", label)
}

@(private = "file")
_fc2_expect_err :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	testing.expectf(t, res.has_errors, "[%s] expected at least 1 type error", label)
}

@(test)
test_fc2_cache_poisoning_guards :: proc(t: ^testing.T) {
	res := _fc2_check(`
		export interface A { x: number; }
		export interface B { x: string; }
		export declare const a: A;
		export declare const b: B;
	`)
	defer check_memory_result_destroy(&res)
	_fc2_expect_ok(t, &res, "cache_guard_setup")

	c := res.checker
	testing.expect(t, c != nil, "checker non-nil")
	if c == nil {
		return
	}

	// Verify `_can_cache_relation` rejects caching on every safety condition.
	base_hits := c.instantiation_limit_hits
	testing.expect(t, _can_cache_relation(c, base_hits), "clean state must allow caching")

	c.instantiation_limit_hits = base_hits + 1
	testing.expect(t, !_can_cache_relation(c, base_hits), "depth limit hit delta must block caching")
	c.instantiation_limit_hits = base_hits

	saved_count := c.instantiation_count
	c.instantiation_count = INSTANTIATION_COUNT_BUDGET + 1
	testing.expect(t, !_can_cache_relation(c, base_hits), "budget overflow must block caching")
	c.instantiation_count = saved_count

	c.oom = true
	testing.expect(t, !_can_cache_relation(c, base_hits), "oom flag must block caching")
	c.oom = false

	c.relater.probe_inst_limit = 100
	testing.expect(t, !_can_cache_relation(c, base_hits), "active variance probe must block caching")
	c.relater.probe_inst_limit = 0
}

@(test)
test_fc2_multi_sig_erasure_to_any :: proc(t: ^testing.T) {
	// Positive: overloaded generic interface implemented by single non-generic implementation (kysely/hono pattern).
	{
		res := _fc2_check(`
			interface Builder<O> {
				as<A extends string>(alias: A): { out: O; alias: A };
				as<A extends string>(alias: { expr: any }): { out: O; alias: A };
			}
			class BuilderImpl<O> implements Builder<O> {
				as(alias: string | { expr: unknown }): { out: O; alias: string } {
					return null as any;
				}
			}
			const b: Builder<number> = new BuilderImpl<number>();
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "multi_sig_impl_erasure")
	}

	// Positive: same-owner generic overloaded interface pairwise comparison (Hono HandlerInterface pattern).
	{
		res := _fc2_check(`
			interface Handler<E> {
				<P extends string>(path: P, cb: (env: E) => void): Handler<E>;
				<P extends string, M extends number>(path: P, mode: M, cb: (env: E) => void): Handler<E>;
			}
			declare const h1: Handler<{ a: string; b: number }>;
			const h2: Handler<{ a: string }> = h1;
			void h2;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "same_owner_overloaded_erasure")
	}

	// Positive: intersection source with overloaded generic call signatures (Kysely ExpressionBuilder pattern).
	{
		res := _fc2_check(`
			interface FnA {
				<T extends string>(x: T): T;
				<T extends number>(x: T, y: T): T;
			}
			interface Extra { tag: string; }
			interface Target {
				(x: string | number, y?: number): string | number;
				tag: string;
			}
			declare const src: FnA & Extra;
			const dst: Target = src;
			void dst;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "intersection_overloaded_erasure")
	}

	// Negative: single-signature generic constraint mismatch is still rejected when not overloaded.
	{
		res := _fc2_check(`
			type Narrow = <T extends string>(x: T) => T;
			type Wide = <U>(x: U) => U;
			declare const n: Narrow;
			const w: Wide = n;
			void w;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "single_sig_constraint_still_checked")
	}
}

@(test)
test_fc2_method_callback_return_variance :: proc(t: ^testing.T) {
	// Positive: ZodType-style class with method callbacks returning Input/Output stays covariant.
	{
		res := _fc2_check(`
			class Box<Output, Input = Output> {
				readonly _out!: Output;
				readonly _in!: Input;
				default(fn: () => Input): Box<Output, Input> { return this; }
				catch(fn: () => Output): Box<Output, Input> { return this; }
			}
			class StrBox extends Box<string, string> {}
			class NeverBox extends Box<never, never> {}
			const a: Box<string | number, any> = new StrBox();
			const b: Box<any, any> = new NeverBox();
			void a; void b;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "method_callback_return_covariant")
	}

	// Negative: PromiseLike<T>.then(cb: (v: T) => R) remains strictly covariant (NOT bivariant).
	{
		res := _fc2_check(`
			interface MyPromise<T> {
				then<R>(cb: (v: T) => R): MyPromise<R>;
			}
			declare const pWide: MyPromise<string | number>;
			const pNarrow: MyPromise<string> = pWide;
			void pNarrow;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "promise_callback_param_still_covariant")
	}

	// Negative: non-method function property `(cb: () => T) => void` stays contravariant under strictFunctionTypes.
	{
		res := _fc2_check(`
			interface StrictHolder<T> {
				fn: (cb: () => T) => void;
			}
			declare const sSub: StrictHolder<string>;
			const sSup: StrictHolder<string | number> = sSub;
			void sSup;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "non_method_callback_prop_still_contravariant")
	}
}

@(test)
test_fc2_weak_type_subtype_and_narrowing :: proc(t: ^testing.T) {
	// Positive: typeof x === 'function' narrows away weak Opts because Function is NOT a subtype of Opts.
	{
		res := _fc2_check(`
			interface Opts { errorConstructor?: () => Error; }
			function f(x?: Opts | (() => Error)): Opts {
				if (typeof x === 'function') {
					return { errorConstructor: x };
				}
				return x ?? {};
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "weak_type_typeof_function_narrowing")
	}

	// Positive: intersection target containing a weak constituent still accepts matching non-weak props.
	{
		res := _fc2_check(`
			interface Weak { opt?: string; }
			interface Req { id: number; }
			const v: Weak & Req = { id: 1 };
			void v;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "weak_type_in_target_intersection")
	}

	// Negative: disjoint object rejected against weak type even via type constraint / subtype.
	{
		res := _fc2_check(`
			interface Weak { a?: number; }
			declare function f<T extends Weak>(x: T): void;
			f({ b: 1 });
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "weak_type_disjoint_rejected")
	}
}

@(test)
test_fc2_string_enum_literal_assignability :: proc(t: ^testing.T) {
	// Positive: string enum literal assignable to matching plain string literal & discriminated union.
	{
		res := _fc2_check(`
			enum Alg { HS256 = 'HS256', HS384 = 'HS384' }
			const arr: ('HS256' | 'HS384')[] = [Alg.HS256, Alg.HS384];
			const single: 'HS256' = Alg.HS256;
			void arr; void single;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "string_enum_lit_to_string_lit")
	}

	// Negative: plain string literal NOT assignable to string enum literal.
	{
		res := _fc2_check(`
			enum Alg { HS256 = 'HS256' }
			const bad: Alg.HS256 = 'HS256';
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "string_lit_not_assignable_to_enum_lit")
	}

	// Negative: distinct string enum literals with same string value are NOT mutually assignable.
	{
		res := _fc2_check(`
			enum Alg1 { HS256 = 'HS256' }
			enum Alg2 { HS256 = 'HS256' }
			const bad: Alg2.HS256 = Alg1.HS256;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "distinct_string_enums_incompatible")
	}
}

@(test)
test_fc2_trailing_void_params_optional :: proc(t: ^testing.T) {
	// Positive: trailing void-including params can be omitted at call sites.
	{
		res := _fc2_check(`
			declare const resolve: (value: void | PromiseLike<void>) => void;
			resolve();
			declare function pair(a: number, b: void): void;
			pair(42);
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "trailing_void_params_omitted")
	}

	// Negative: non-void required trailing param cannot be omitted.
	{
		res := _fc2_check(`
			declare function pair(a: number, b: string): void;
			pair(42);
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "trailing_non_void_param_required")
	}
}

@(test)
test_fc2_deferred_mapped_intersection_and_indexed_access :: proc(t: ^testing.T) {
	// Positive: keyof A & keyof B <: PropertyKey; S <: { [K in keyof S]: unknown };
	// S <: Omit<T, K>; Simplify<ER> <: ER; O & O2 <: O & Partial<Omit<O2, keyof O>>;
	// Readonly<T> <: T; mapped IA target instantiation; intersection property distribution.
	{
		res := _fc2_check(`
			type KeyInter<A, B> = Record<keyof A & keyof B, number>;
			type PartialOnUndef<S, V extends { [K in keyof S]: unknown } = S> = V;
			type Simplify<T> = { [K in keyof T]: T[K] } & {};

			function f1<ER extends Record<string, any>>(x: Simplify<ER>): ER {
				return x;
			}
			function f2<O, O2>(x: O & O2): O & Partial<Omit<O2, keyof O>> {
				return x;
			}
			function f3<T extends { a: number; b: string }>(s: T): Omit<T, 'b'> {
				return s;
			}
			function f4<T>(x: Readonly<T>): T {
				return x;
			}
			function f5<TList extends readonly string[], T>(
				entries: { [P in TList[number]]: T },
				key: TList[number],
				val: T,
			) {
				entries[key] = val;
			}
			declare const x: { checks?: readonly number[] } & { checks?: number[] };
			const y: { checks?: number[] } = x;
			declare const a: { async: boolean } & { async: true };
			const b: { readonly async: true } = a;

			type Base = { kind: string };
			type ShapeBase = Readonly<{ [k: string]: Base }>;
			type Picked<S extends ShapeBase, M extends { [k in keyof S]?: true }> =
				Pick<S, Extract<keyof S, keyof M>>;
			type CheckPicked<S extends ShapeBase, M extends { [k in keyof S]?: true }> =
				Picked<S, M> extends ShapeBase ? true : false;
			const okPicked: CheckPicked<{ a: Base }, { a: true }> = true;

			void f1; void f2; void f3; void f4; void f5; void y; void b; void okPicked;
			type _Use1 = KeyInter<{ a: 1 }, { a: 2 }>;
			type _Use2 = PartialOnUndef<{ a: number }>;
			const _u1: _Use1 = { a: 1 };
			const _u2: _Use2 = { a: 1 };
			void _u1; void _u2;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "deferred_mapped_intersection_ia_positive")
	}

	// Positive: typeof x === 'function' does NOT unwrap generic target Inner["_input"] in Subtype.
	{
		res := _fc2_check(`
			interface Wrap<Out, In> { _output: Out; _input: In; }
			function getDef<Inner extends Wrap<any, any>>(v: Inner["_input"] | (() => Inner["_input"])): Inner["_input"] {
				if (typeof v === "function") {
					return (v as () => Inner["_input"])();
				}
				return v;
			}
			void getDef;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "generic_indexed_access_not_unwrapped_in_subtype")
	}
}

@(test)
test_fc2_official_ts_spec_alignment :: proc(t: ^testing.T) {
	// 1. `any` is NOT a subtype of `number`, so `foo(a: any)` picks `any` overload over `number` overload.
	{
		res := _fc2_check(`
			declare function foo(x: number): number;
			declare function foo(x: any): string;
			declare const a: any;
			const r: string = foo(a);
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "any_subtype_overload_selection")

		c := res.checker
		testing.expect(t, !is_type_subtype_of(c, ct.TYPE_ANY, ct.TYPE_NUMBER), "any must NOT be subtype of number")
		testing.expect(t, is_type_subtype_of(c, ct.TYPE_ANY, ct.TYPE_ANY), "any must be subtype of any")
		testing.expect(t, is_type_subtype_of(c, ct.TYPE_ANY, ct.TYPE_UNKNOWN), "any must be subtype of unknown")
		testing.expect(t, is_type_assignable_to(c, ct.TYPE_ANY, ct.TYPE_NUMBER), "any must remain assignable to number")
	}

	// 2. Comparable variance respects covariance: C4 (extends C3<T1>) is NOT comparable to C3<T2>.
	{
		res := _fc2_check(`
			interface T1 {}
			interface T2 { z: number; }
			class C3<T> { private x!: T; }
			class C4 extends C3<T1> { y!: number; }
			declare const c3: C3<T2>;
			declare const c4: C4;
			void c3; void c4;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "comparable_privates_setup")
		c := res.checker
		c3_sym := _lookup_global_symbol(c, "c3")
		c4_sym := _lookup_global_symbol(c, "c4")
		c3_t := get_type_of_symbol(c, c3_sym)
		c4_t := get_type_of_symbol(c, c4_sym)
		testing.expect(t, !is_type_comparable_to(c, c4_t, c3_t), "C4 must NOT be comparable to C3<T2>")
		testing.expect(t, !is_type_comparable_to(c, c3_t, c4_t), "C3<T2> must NOT be comparable to C4")
	}

	// 3. `async function f<T>(): Promise<T>` accepts returning `Awaited<T>`,
	//    while non-async `function g<T>(x: Awaited<T>): T` still rejects it.
	{
		res := _fc2_check(`
			async function waitOrAbort<T>(p: Promise<T>): Promise<T> {
				const r = await p;
				return r;
			}
			void waitOrAbort;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "async_return_awaited_t")
	}
	{
		res := _fc2_check(`
			function nonAsync<T extends Promise<number>>(x: Awaited<T>): T {
				return x;
			}
			void nonAsync;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "non_async_rejects_awaited_t")
	}
}

@(test)
test_fc2_r2_compound_cache_and_erased_ref_sigs :: proc(t: ^testing.T) {
	// 1. Compound cache isolation for `in_target_intersection`:
	//    Assigning `{ a: 1 }` to `{ a: number } & { b?: string }` must succeed, while
	//    assigning `{ a: 1 }` to standalone `{ b?: string }` must STILL fail (weak type) in both orders.
	{
		res := _fc2_check(`
			interface Weak { b?: string; }
			interface HasA { a: number; }
			declare const v: { a: number };
			const ok: HasA & Weak = v;
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "weak_in_target_intersection_ok")
	}
	{
		res := _fc2_check(`
			interface Weak { b?: string; }
			interface HasA { a: number; }
			declare const v: { a: number };
			const ok: HasA & Weak = v;
			const bad: Weak = v;
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "weak_standalone_not_poisoned_by_intersection")
	}

	// 2. Lazy erased-ref same-owner overloaded generic interface with outer-dependent type-param constraints
	//    (Hono HandlerInterface pattern): positive assignability + negative return-type mismatch.
	{
		res := _fc2_check(`
			type MergePath<A extends string, B extends string> = A extends "/" ? B : A;
			interface Router<E, BasePath extends string = "/"> {
				<P extends string, MP extends MergePath<BasePath, P>>(path: P, h: (c: E, p: MP) => void): Router<E, BasePath>;
				<P extends string, MP extends MergePath<BasePath, P>>(path: P, h1: (c: E, p: MP) => void, h2: (c: E, p: MP) => void): Router<E, BasePath>;
			}
			declare const r1: Router<{ a: string; b: number }, "/api">;
			const r2: Router<{ a: string }, "/api"> = r1;
			void r2;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "erased_ref_same_owner_overloads_ok")
	}
	{
		res := _fc2_check(`
			interface Overloaded<R> {
				<T extends string>(x: T): R;
				<T extends number>(x: T, y: T): R;
			}
			declare const s: Overloaded<string>;
			const bad: Overloaded<number> = s;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "erased_ref_return_mismatch_still_rejected")
	}
}

@(test)
test_fc2_r2_exact_index_signature_preference :: proc(t: ^testing.T) {
	// B1: Prefer exact numeric index signature over string index fallback (TS getApplicableIndexInfo).
	{
		res := _fc2_check(`
			interface Base { a: number; }
			interface Derived extends Base { b: string; }
			interface DualIndex {
				[x: string]: Base;
				[x: number]: Derived;
			}
			interface NumOnly {
				[x: number]: Derived;
			}
			declare const d: DualIndex;
			const ok: NumOnly = d;
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "exact_number_index_beats_string_fallback")
	}
	// Negative: without an exact number index signature, string index fallback still rejects Base -> Derived.
	{
		res := _fc2_check(`
			interface Base { a: number; }
			interface Derived extends Base { b: string; }
			interface StrOnly { [x: string]: Base; }
			interface NumOnly { [x: number]: Derived; }
			declare const s: StrOnly;
			const bad: NumOnly = s;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "string_fallback_rejects_incompatible_value")
	}
	// Negative: exact number index signature with incompatible value is rejected even if string index matches.
	{
		res := _fc2_check(`
			interface Base { a: number; }
			interface Derived extends Base { b: string; }
			interface BadDual {
				[x: string]: Derived;
				[x: number]: Base;
			}
			interface NumOnly { [x: number]: Derived; }
			declare const d: BadDual;
			const bad: NumOnly = d;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "exact_number_index_incompatible_rejected")
	}
}

@(test)
test_fc2_r2_omit_complement_and_omitted_intersection :: proc(t: ^testing.T) {
	// B2-a: Omit<X, K> & { k1: ...; k2: ... } assignable to X (Valibot expectActionIssue pattern).
	{
		res := _fc2_check(`
			interface BaseIssue<TInput> {
				readonly kind: string;
				readonly input: TInput;
				readonly received: string;
			}
			interface Action<TInput, TIssue extends BaseIssue<unknown>> {
				readonly "~types"?: { readonly input: TInput; readonly issue: TIssue };
			}
			type InferInput<T extends Action<any, any>> = NonNullable<T["~types"]>["input"];
			type InferIssue<T extends Action<any, any>> = NonNullable<T["~types"]>["issue"];
			function checkIssue<TAction extends Action<any, BaseIssue<unknown>>>(
				baseIssue: Omit<InferIssue<TAction>, "input" | "received">,
				value: InferInput<TAction>,
			): InferIssue<TAction> {
				return {
					input: value,
					received: "str",
					...baseIssue,
				};
			}
			void checkIssue;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "omit_complement_intersection_positive")
	}
	// Negative: missing one omitted key must still be rejected.
	{
		res := _fc2_check(`
			interface BaseIssue { kind: string; input: unknown; received: string; }
			function bad<T extends BaseIssue>(base: Omit<T, "input" | "received">): T {
				return { input: 1, ...base };
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "omit_complement_missing_key_rejected")
	}
	// Negative: wrong type for an omitted key must still be rejected.
	{
		res := _fc2_check(`
			interface BaseIssue { kind: string; received: string; }
			function bad<T extends BaseIssue>(base: Omit<T, "received">): T {
				return { received: 123, ...base };
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "omit_complement_wrong_prop_type_rejected")
	}
	// B2-b: Intersection source assignable to Omit<Intersection, K> (Valibot fallback & pipe patterns).
	{
		res := _fc2_check(`
			interface Schema { readonly kind: "schema"; readonly std: { version: 1 }; readonly run: (x: unknown) => unknown; }
			declare function wrap<T extends Schema>(s: Omit<T, "std"> & ThisType<T>): T;
			function withFallback<const S extends Schema, const F>(schema: S, fallback: F): S & { readonly fallback: F } {
				return wrap({
					...schema,
					fallback,
					run(x: unknown) { return schema.run(x); },
				});
			}
			type LastItem<TTuple extends readonly [unknown, ...unknown[]]> =
				TTuple[TTuple extends readonly [unknown, ...infer TRest] ? TRest["length"] : never];
			interface SchemaWithMeta { readonly "~types"?: { readonly output: unknown }; readonly std: { tag: string }; readonly run: () => unknown; }
			type Piped<TPipe extends readonly [SchemaWithMeta, ...SchemaWithMeta[]]> =
				Omit<TPipe[0], "pipe" | "std" | "run"> & {
					readonly pipe: TPipe;
					readonly std: { tag: "special" };
					readonly run: () => NonNullable<LastItem<TPipe>["~types"]>["output"];
				};
			declare function wrapMeta<T extends SchemaWithMeta>(s: Omit<T, "std">): T;
			function makePipe<const S extends SchemaWithMeta, const Items extends readonly SchemaWithMeta[]>(
				...pipe: [S, ...Items]
			): Piped<readonly [S, ...Items]> {
				return wrapMeta({
					...pipe[0],
					pipe,
					run() { return 0 as unknown; },
				});
			}
			void withFallback; void makePipe;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "intersection_to_omit_intersection_positive")
	}
}

@(test)
test_fc2_r2_tuple_param_to_array_and_iterable :: proc(t: ^testing.T) {
	// B3: Tuple-constrained T assignable to readonly T[number][] / T[number][] / Iterable<T[number]>.
	{
		res := _fc2_check(`
			function useTuple<T extends [string, ...string[]]>(vals: T) {
				const ro: readonly T[number][] = vals;
				const mut: T[number][] = vals;
				const it: Iterable<T[number]> = vals;
				const s = new Set<T[number]>(vals);
				void ro; void mut; void it; void s;
			}
			function useRoTuple<T extends readonly [string, ...string[]]>(vals: T) {
				const ro: readonly T[number][] = vals;
				const it: Iterable<T[number]> = vals;
				void ro; void it;
			}
			void useTuple; void useRoTuple;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "tuple_param_to_array_and_iterable_ok")
	}
	// Negative: readonly tuple-constrained T must NOT be assignable to mutable T[number][].
	{
		res := _fc2_check(`
			function bad<T extends readonly [string, ...string[]]>(vals: T) {
				const mut: T[number][] = vals;
				void mut;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "readonly_tuple_param_rejected_for_mutable_array")
	}
	// Negative: string tuple-constrained T must NOT be assignable to readonly number[].
	{
		res := _fc2_check(`
			function bad<T extends [string, ...string[]]>(vals: T) {
				const nums: readonly number[] = vals;
				void nums;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "string_tuple_param_rejected_for_number_array")
	}
}

@(test)
test_fc2_r2_variance_hono_and_zod :: proc(t: ^testing.T) {
	// B4-1: Hono Set<E> with generic signature constraint `<Key extends keyof E['Variables']>`.
	{
		res := _fc2_check(`
			type Env = { Variables?: Record<string, any> };
			interface VarMap {}
			type IsAny<T> = boolean extends (T extends never ? true : false) ? true : false;
			interface VarSet<E extends Env> {
				<Key extends keyof E["Variables"]>(key: Key, value: E["Variables"][Key]): void;
				<Key extends keyof VarMap>(key: Key, value: VarMap[Key]): void;
			}
			class Ctx<E extends Env = any> {
				get set(): VarSet<IsAny<E> extends true ? { Variables: VarMap & Record<PropertyKey, any> } : E> {
					return (() => {}) as any;
				}
			}
			function toGeneric<E extends Env>(c: Ctx<any>): Ctx<E> {
				return c;
			}
			function toAny<E extends Env>(c: Ctx<E>): Ctx<any> {
				return c;
			}
			void toGeneric; void toAny;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "hono_set_variance_unreliable_structural_fallback")
	}

	// B4-2: Zod v3 ZodError (recursive mapped conditional), ZodType (ZodNever/ZodUnknown <: ZodType<any, any, any>),
	//       and ZodTuple (AssertArray + distributive nullable Rest conditional).
	{
		res := _fc2_check(`
			type RecFmt<T> = T extends [any, ...any[]]
				? { [K in keyof T]?: FmtErr<T[K]> }
				: T extends any[]
					? { [k: number]: FmtErr<T[number]> }
					: T extends object
						? { [K in keyof T]?: FmtErr<T[K]> }
						: unknown;
			type FmtErr<T> = { _errors: string[] } & RecFmt<NonNullable<T>>;
			class ZErr<T = any> {
				format(): FmtErr<T> { return null as any; }
			}
			class ZType<Out = any, Def = any, In = Out> {
				readonly _output!: Out;
				readonly _input!: In;
				readonly _def!: Def;
				safeParse(): { ok: true; data: Out } | { ok: false; error: ZErr<In> } { return null as any; }
			}
			type ZAny = ZType<any, any, any>;
			class ZNever extends ZType<never, { kind: "never" }, never> {}
			class ZUnknown extends ZType<unknown, { kind: "unknown" }, unknown> {}

			type TupleItems = [ZAny, ...ZAny[]];
			type AssertArr<T> = T extends any[] ? T : never;
			type TupleOut<T extends TupleItems | []> = AssertArr<{
				[K in keyof T]: T[K] extends ZType<any, any, any> ? T[K]["_output"] : never;
			}>;
			type TupleOutRest<T extends TupleItems | [], Rest extends ZAny | null = null> =
				Rest extends ZAny ? [...TupleOut<T>, ...Rest["_output"][]] : TupleOut<T>;
			class ZTuple<T extends TupleItems | [] = TupleItems, Rest extends ZAny | null = null>
				extends ZType<TupleOutRest<T, Rest>, { items: T; rest: Rest }, TupleOutRest<T, Rest>> {
				get items(): T { return this._def.items; }
			}
			type AnyZTuple = ZTuple<TupleItems | [], ZAny | null>;

			const a: ZAny = new ZNever();
			const b: ZAny = new ZUnknown();
			const c: AnyZTuple = new ZTuple<[], ZUnknown>();
			void a; void b; void c;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "zod_v3_error_type_tuple_covariance")
	}

	// Negative: genuinely invariant class STILL rejects `Inv<never>` -> `Inv<any>`.
	{
		res := _fc2_check(`
			class Inv<T> {
				val!: T;
				consume!: (x: T) => void;
			}
			declare const n: Inv<never>;
			const bad: Inv<any> = n;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "invariant_class_rejects_never_to_any")
	}

	// B4-3: Zod v4 ZodPreprocess <: ZodPipe (contravariant indexed-access projection falls back structurally).
	{
		res := _fc2_check(`
			interface Internals<out O = unknown, out I = unknown> { output: O; input: I; }
			interface ZBase<O = unknown, I = unknown, Int extends Internals<O, I> = Internals<O, I>> { _zod: Int; }
			interface ZTransform<O = unknown, I = unknown> extends ZBase<O, I> { kind: "transform"; }
			interface PipeDef<A extends ZBase = ZBase, B extends ZBase = ZBase> {
				in: A;
				out: B;
				transform?: (v: A["_zod"]["output"]) => B["_zod"]["input"];
			}
			interface ZPipe<A extends ZBase = ZBase, B extends ZBase = ZBase> {
				def: PipeDef<A, B>;
				in: A;
				out: B;
			}
			interface ZPreprocess<B extends ZBase = ZBase, I = unknown> extends ZPipe<ZTransform<unknown, I>, B> {}
			declare const pre: ZPreprocess<ZBase<unknown, unknown>, unknown>;
			const pipe: ZPipe<ZBase<unknown, unknown>, ZBase<unknown, unknown>> = pre;
			void pipe;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "zod_v4_preprocess_assignable_to_pipe")
	}
}

@(test)
test_r3a_relater_and_prelude_regressions :: proc(t: ^testing.T) {
	// 1. ReadableStreamDefaultReader.closed must be `readonly closed: Promise<void>`.
	{
		res := _fc2_check(`
			declare const reader: ReadableStreamDefaultReader<Uint8Array>;
			const closed: Promise<void> = reader.closed;
			const wrapped: Promise<void> = reader.closed.then(() => undefined);
			void closed; void wrapped;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "r3a_readable_stream_default_reader_closed_promise_void")
	}
	{
		res := _fc2_check(`
			declare const reader: ReadableStreamDefaultReader<Uint8Array>;
			reader.closed = Promise.resolve();
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "r3a_readable_stream_default_reader_closed_is_readonly")
	}

	// 2. Concrete key indexed access on index-signature-only constrained T must NOT unwrap.
	{
		res := _fc2_check(`
			function bad<T extends Record<string, number>>(): T["a"] {
				return 1;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "r3a_record_index_sig_no_concrete_key_unwrap")
	}

	// 3. Overloaded BCT in `.Subtype`: `(x: string) => string <: (x: any) => any` picks `c`.
	{
		res := _fc2_check(`
			declare const a: { (x: number): number; (x: string): string };
			declare const b: { (x: number): number; (x: string): string };
			declare const c: { (x: number): number; (x: any): any };
			const z = [a, b, c];
			const r1: number = z[0](1);
			const r2 = z[0]("");
			void r1; void r2;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "r3a_overload_bct_subtype_any_param")
	}

	// 4. `.Comparable` (`as`) against deferred conditional succeeds when comparable to EITHER branch,
	//    while plain assignment still requires BOTH branches.
	{
		res := _fc2_check(`
			class Builder<A, B> {
				readonly a!: A;
				readonly b!: B;
			}
			type Choose<T, K> = [K] extends [keyof T] ? Builder<T, K> : Builder<T, string>;
			function make<T, K>(b: Builder<T, K>): Choose<T, K> {
				return b as Choose<T, K>;
			}
			void make;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "r3a_comparable_deferred_conditional_either_branch")
	}
	{
		res := _fc2_check(`
			type Choose<T> = T extends string ? { a: number } : { b: boolean };
			function bad<T>(x: { a: number }): Choose<T> {
				return x;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "r3a_assignable_deferred_conditional_requires_both_branches")
	}
}

@(test)
test_bha_prelude_and_relater_structural_fixes :: proc(t: ^testing.T) {
	// 1. ProxyHandler<T> method signatures are bivariant (lib.es2015.proxy.d.ts).
	{
		res := _fc2_check(`
			interface State { kind: number; }
			declare const objTraps: ProxyHandler<State>;
			declare const arrTraps: ProxyHandler<[State]>;
			let traps: ProxyHandler<object | Array<any>> = objTraps;
			traps = arrTraps;
			void traps;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "bha_proxy_handler_bivariant_methods")
	}

	// 2. FlatArray<Arr, Depth> ES2019 semantics + global `self`.
	{
		res := _fc2_check(`
			type F0 = FlatArray<number[][], 0>;
			type F1 = FlatArray<number[][], 1>;
			type F2 = FlatArray<readonly (readonly string[])[], 1>;
			const a0: F0 = [1, 2];
			const a1: F1 = 42;
			const a2: F2 = "ok";
			const fl0: number[][] = [[1]].flat(0);
			const fl1: number[] = [[1]].flat();
			const fl2: number[] = [[[1]]].flat(2);
			const g: typeof globalThis = self;
			const w: Window = self;
			void a0; void a1; void a2; void fl0; void fl1; void fl2; void g; void w;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "bha_flat_array_and_global_self")
	}

	// 3. Generic type-alias variance (`QueryFunction` contravariant `TPageParam` + `QueryPersister` structural fallback).
	{
		res := _fc2_check(`
			type QCtx<TKey, TPageParam = never> = [TPageParam] extends [never]
				? { queryKey: TKey; pageParam?: unknown }
				: { queryKey: TKey; pageParam: TPageParam };
			type QFn<T, TKey, TPageParam = never> = (ctx: QCtx<TKey, TPageParam>) => T | Promise<T>;
			type QPersister<T, TKey, TPageParam = never> = [TPageParam] extends [never]
				? (fn: QFn<T, TKey, never>) => T | Promise<T>
				: (fn: QFn<T, TKey, TPageParam>) => T | Promise<T>;
			interface QOpts<T, TKey, TPageParam = never> {
				queryFn?: QFn<T, TKey, TPageParam>;
				persister?: QPersister<T, TKey, TPageParam>;
			}
			function pass<T, TKey, TPageParam>(opts: QOpts<T, TKey, TPageParam>): QOpts<T, TKey, never> {
				return opts;
			}
			void pass;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "bha_generic_alias_variance_and_cond_fallback")
	}
	{
		// Negative: incompatible return type in generic alias MUST still be rejected!
		res := _fc2_check(`
			type QFn<T, TPageParam = never> = (p: TPageParam) => T;
			function bad<TPageParam>(fn: QFn<string, TPageParam>): QFn<number, never> {
				return fn;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "bha_generic_alias_variance_rejects_bad_return")
	}

	// 4. Deferred distributive conditional target with nested `NoInfer` (`DistributiveNoInfer<T>`).
	{
		res := _fc2_check(`
			type DistributiveNoInfer<T> = T extends unknown ? NoInfer<T> : never;
			type Updater<TInput, TOutput> = TOutput | ((input: TInput) => TOutput);
			declare function setData<T>(updater: Updater<NoInfer<T> | undefined, DistributiveNoInfer<T> | undefined>): void;
			function run<TData>(val: TData, up: Updater<NoInfer<TData> | undefined, NoInfer<TData> | undefined>) {
				setData<TData>(val);
				setData<TData>((prev) => (prev === undefined ? val : prev));
				setData<TData>(up);
			}
			void run;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "bha_distributive_no_infer_target")
	}
	{
		// Negative: unrelated concrete `string` must NOT be assignable to `DistributiveNoInfer<TData>`!
		res := _fc2_check(`
			type DistributiveNoInfer<T> = T extends unknown ? NoInfer<T> : never;
			declare function setData<T>(v: DistributiveNoInfer<T>): void;
			function bad<TData>() {
				setData<TData>("wrong");
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "bha_distributive_no_infer_rejects_unrelated")
	}

	// 5. `Array<S> <: [...T]` (1-element rest tuple) and `Parameters<F> <: [...Parameters<F>]`.
	{
		res := _fc2_check(`
			function callApply<F extends (...args: any[]) => any>(fn: F, ...args: Parameters<F>) {
				return fn.apply(null, args);
			}
			function callAny(fn: (...args: any[]) => any, ...args: any[]) {
				return fn.apply(null, args);
			}
			function spreadArr<T>(xs: T[]): [...T[]] {
				return xs;
			}
			void callApply; void callAny; void spreadArr;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_ok(t, &res, "bha_array_and_parameters_to_rest_tuple")
	}
	{
		// Negative: `readonly T[]` is NOT assignable to mutable `[...T[]]`.
		res := _fc2_check(`
			function bad<T>(xs: readonly T[]): [...T[]] {
				return xs;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc2_expect_err(t, &res, "bha_readonly_array_rejected_for_mutable_rest_tuple")
	}
}

@(test)
test_rt1_alias_variance_soundness_and_no_singleton_poisoning :: proc(t: ^testing.T) {
	has_assign_err :: proc(res: ^Check_Memory_Result) -> bool {
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				return true
			}
		}
		return false
	}

	// 1. Conditional alias `Branch<T>` returning interned tuples MUST reject `Branch<1>` -> `Branch<boolean>`.
	{
		res := _fc2_check(`
			type Branch<T> = T extends number ? [string] : [number];
			declare const a: Branch<1>;
			declare let b: Branch<boolean>;
			b = a;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, has_assign_err(&res), "Branch<1> -> Branch<boolean> must fail with TS2322")
	}

	// 2. Conditional alias `Flip<T>` flipping variance MUST reject `Flip<1>` -> `Flip<number>`.
	{
		res := _fc2_check(`
			type Flip<T> = T extends number ? { f: (x: T) => void } : { f: T };
			declare const f1: Flip<1>;
			declare let fn: Flip<number>;
			fn = f1;
			void fn;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, has_assign_err(&res), "Flip<1> -> Flip<number> must fail with TS2322")
	}

	// 3. Cross-file singleton poisoning immunity: `[string]` -> `[number]` MUST fail after `Branch<1>` & `Branch<boolean>`.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/a.ts",
				content = `
					export type Branch<T> = T extends number ? [string] : [number];
					export declare const a: Branch<1>;
					export declare const b: Branch<boolean>;
				`,
			},
			{
				path = "/app/b.ts",
				content = `
					import { a, b } from "./a";
					void a; void b;
					const x: [string] = ["hi"];
					const y: [number] = x;
					void y;
				`,
			},
		}
		roots := [2]string{"/app/a.ts", "/app/b.ts"}
		res := check_memory_files(files[:], roots[:], _fc2_strict_cfg(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, has_assign_err(&res), "cross-file [string] -> [number] must fail with TS2322")
	}

	// 4. `.Unreliable` `.Independent` distributive conditional MUST NOT skip structural check.
	{
		res := _fc2_check(`
			type EvilDist<T> = T extends unknown ? { a: number } : { a: string };
			declare const x: EvilDist<string>;
			declare let y: EvilDist<never>;
			y = x;
			void y;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, has_assign_err(&res), "EvilDist<string> -> EvilDist<never> must fail with TS2322")
	}

	// 5. Hoisted `new_tp_stack` in `instantiate_signature` (exercised with cloned constrained method type params).
	{
		res := _fc2_check(`
			interface Box<T> {
				pick<U extends T>(x: U): U;
			}
			declare const bn: Box<number>;
			const ok: number = bn.pick(42);
			const bad: string = bn.pick(42);
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, has_assign_err(&res), "cloned constrained signature type param must preserve return type and reject bad assign")
	}
}
