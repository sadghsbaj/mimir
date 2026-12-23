#+vet explicit-allocators
package checker

import "core:testing"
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
