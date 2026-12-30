#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import ct "mimir_check:types"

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
_w3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			errs += 1
			log.errorf("[%s] unexpected diag code=%d tag=%s exp=%q found=%q hint=%q span=%d..%d",
				label, int(d.code), d.tag, d.expected, d.found, d.hint, d.span.start, d.span.end)
		}
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_w3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	found := false
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			found = true
			break
		}
	}
	if !found {
		for d in res.diags.items {
			log.errorf("[%s] got diag code=%d tag=%s exp=%q found=%q hint=%q",
				label, int(d.code), d.tag, d.expected, d.found, d.hint)
		}
		log.errorf("[%s] expected diag code=%d", label, int(code))
	}
	testing.expect(t, found, label)
}

// =============================================================================
// Task 5 (X-2 part 3): Weak-type detection for intersection sources
// =============================================================================

@(test)
test_w3_x2_weak_type_intersection_source :: proc(t: ^testing.T) {
	// Positive rejection: intersection of concrete objects with no common prop fails weak target.
	{
		res := _w3_check(`
			interface Logic<S, E> {
				transition: (s: S, e: E) => S;
				start?: (s: S) => void;
			}
			type StepLogic<S, E> = Omit<Logic<S, E>, 'transition'> & {
				id?: string;
				transition: (s: S, e: E) => S;
			};
			type SendCarrier<E> = { readonly '~send'?: E };
			type Res = StepLogic<number, { type: 'a' }> extends SendCarrier<infer E> ? E : never;
			const ok: Res = (null as never);
			const bad: Res = 123;
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		// Res MUST be `never` (so `bad: Res = 123` fails with T3131, NOT `unknown`!).
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "x2_weak_intersection_cond_never")
	}

	// Positive acceptance: intersection sharing a common optional prop still passes weak target.
	{
		res := _w3_check(`
			type Src = { a: number } & { '~send'?: string };
			type Carrier = { readonly '~send'?: string };
			declare const s: Src;
			const c: Carrier = s;
			void c;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x2_weak_intersection_common_prop")
	}
}

// =============================================================================
// Task 6 (X-4): Conditional complements in homomorphic mapped intersections &
// required + optional mapped intersection over same key constraint
// =============================================================================

@(test)
test_w3_x4_mapped_intersection_complements_and_optional_override :: proc(t: ^testing.T) {
	// Case A: Compute<Omit<A & B, 'rejections'> & ConditionalComplement> <: all-optional target.
	{
		res := _w3_check(`
			interface SetupSchemas {
				context?: unknown;
				rejections?: Record<string, unknown>;
			}
			type Compute<T> = { [K in keyof T]: T[K] } & {};
			type MergeRej<A extends SetupSchemas, B extends SetupSchemas> =
				'rejections' extends keyof B
					? Pick<B, 'rejections'>
					: Pick<A, Extract<'rejections', keyof A>>;
			type Merged<A extends SetupSchemas, B extends SetupSchemas> =
				Compute<Omit<A & B, 'rejections'> & MergeRej<A, B>>;
			type Check<S extends SetupSchemas> = S;
			type T1<A extends SetupSchemas, B extends SetupSchemas> = Check<Merged<A, B>>;
			export type Out = T1<{ context: number }, { rejections: { a: 1 } }>;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x4_case_a_cond_complement")
	}

	// Case B: Record<K, StateSchema> & { [P in K]?: StateSchema } <: Record<string, StateSchema>.
	{
		res := _w3_check(`
			interface StateSchema { id?: string; }
			function merge(x: Record<string, StateSchema> | undefined) { void x; }
			export function f<K extends string>(
				s: Record<K, StateSchema> & { [P in K]?: StateSchema }
			) {
				merge(s);
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x4_case_b_req_overrides_opt_mapped")
	}

	// Case B negative: optional-only mapped without covering required mapped still fails!
	{
		res := _w3_check(`
			interface StateSchema { id?: string; }
			function merge(x: Record<string, StateSchema>) { void x; }
			export function bad<K extends string>(s: { [P in K]?: StateSchema }) {
				merge(s);
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "x4_case_b_opt_only_fails")
	}
}

// =============================================================================
// Task 7 (X-8): Generic-to-generic signature relation probe
// =============================================================================

@(test)
test_w3_x8_generic_sig_enq_sendTo :: proc(t: ^testing.T) {
	// 1. Interface Enq<TChildren> (variance path).
	{
		res := _w3_check(`
			type DoNotInfer<T> = [T][T extends any ? 0 : any];
			type SendEvent<T> = T extends { send: (e: infer E) => void } ? E : never;
			interface Enq<TChildren extends Record<string, any>> {
				sendTo: <TTarget extends { send: (...a: any[]) => void } | (keyof TChildren & string)>(
					target: TTarget,
					event: SendEvent<DoNotInfer<TTarget extends keyof TChildren & string ? TChildren[TTarget] : TTarget>>
				) => void;
			}
			type Fn<TChildren extends Record<string, any>> = (enq: Enq<TChildren>) => void;
			const f: Fn<any> = null as any;
			const g: Fn<{}> = f;
			void g;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x8_enq_sendto_iface")
	}

	// 2. Direct signature-to-signature (anonymous object type alias, no interface variance!).
	{
		res := _w3_check(`
			type DoNotInfer<T> = [T][T extends any ? 0 : any];
			type SendEvent<T> = T extends { send: (e: infer E) => void } ? E : never;
			type Enq<TChildren extends Record<string, any>> = {
				sendTo: <TTarget extends { send: (...a: any[]) => void } | (keyof TChildren & string)>(
					target: TTarget,
					event: SendEvent<DoNotInfer<TTarget extends keyof TChildren & string ? TChildren[TTarget] : TTarget>>
				) => void;
			};
			declare const s: Enq<{}>['sendTo'];
			const t: Enq<any>['sendTo'] = s;
			void t;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "x8_enq_sendto_direct_sig")
	}

	// 3. Negative: generic-to-generic without `any` widening still rejects narrower source constraint.
	{
		res := _w3_check(`
			type Narrow = <T extends string>(x: T) => T;
			type Wide = <U>(x: U) => U;
			declare const n: Narrow;
			const w: Wide = n;
			void w;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "x8_narrow_to_wide_rejected")
	}

	// 4. Negative: generic-to-concrete incompatible constraint stays rejected.
	{
		res := _w3_check(`
			declare const fn: <T extends number>(x: T) => void;
			const bad: (x: string) => void = fn;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "x8_generic_to_concrete_rejected")
	}
}

// =============================================================================
// Task 8 (P3-J + P4 + P5): Mapped-type relation rules
// =============================================================================

@(test)
test_w3_p3j_p4_p5_mapped_relations :: proc(t: ^testing.T) {
	// P3-J: Homomorphic mapped over intersection with Record<any, any>.
	{
		res := _w3_check(`
			declare const isObject: (val: unknown) => val is Record<any, any>;
			type Unwrap<T> = T extends string ? T : T extends object ? { [P in keyof T]: P extends symbol ? T[P] : Unwrap<T[P]> } : T;
			declare function reactive<T extends object>(target: T): Unwrap<T>;
			export const toReactive = <T extends unknown>(value: T): T =>
				isObject(value) ? reactive(value) : value;

			type MAny<S> = { [P in keyof S]: any };
			export function g<T>(a: MAny<T & Record<any, any>>): T { return a; }
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3j_homomorphic_mapped_unwrap")
	}

	// P4: Deferred mapped source <: all-optional weak object target.
	{
		res := _w3_check(`
			type IsAny<T> = 0 extends 1 & T ? true : false;
			type U2I<U> = (U extends any ? (x: U) => void : never) extends (x: infer I) => void ? I : never;
			type ExtractFM<F, M extends object> =
				IsAny<F> extends true ? U2I<M[keyof M]> : ([M[Extract<keyof F, keyof M>]] extends [never] ? {} : U2I<M[Extract<keyof F, keyof M>]> & {});
			interface TF { a?: 1; b?: 2 }
			type S<F extends TF> = ExtractFM<F, { a: { x: number }; b: { y: string } }>;
			type SAll = { x?: number; y?: string };
			export function t1<F extends TF>(p: Partial<S<F>>): SAll { return p; }
			export function t2<F extends TF>(p: { [K in keyof S<F>]-?: any }): { [K in keyof S<F>]-?: any } & { [K in keyof SAll]?: any } { return p; }
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p4_deferred_mapped_weak_target")
	}

	// P5 Part A: { [P in K]: V } <: generic target (Record<keyof T, never>, Record<PropertyKey, any>).
	{
		res := _w3_check(`
			export function isEmpty<T extends object>(data: T): data is Record<keyof T, never> { void data; return false; }
			export function clone<V extends Record<PropertyKey, any>>(v: V): V {
				void v;
				const r: Record<PropertyKey, any> = {};
				return r;
			}
			export function merge<T extends Record<PropertyKey, any>, S extends Record<PropertyKey, any>>(t: T, s: S): T & S {
				void s;
				return t;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p5_part_a_mapped_to_generic_target")
	}

	// P5 Part A negative: plain index-signature object (not Record<PropertyKey, any>) MUST fail!
	{
		res := _w3_check(`
			export function cloneBad<V extends Record<PropertyKey, any>>(v: V): V {
				void v;
				const r: { [x: string]: any; [x: number]: any; [x: symbol]: any } = {};
				return r;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p5_part_a_plain_idx_obj_rejected")
	}

	// P5 Part B: plain index-signature object `{ [k]: v }` MUST NOT satisfy non-optional Record<K, T>.
	{
		res := _w3_check(`
			export const objOf = <T, K extends string>(v: T, k: K): Record<K, T> => ({ [k]: v });
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p5_part_b_plain_idx_to_record_k_rejected")
	}
}

// =============================================================================
// Task 9 (P9c): `T extends unknown ? Unresolved<T> : never` target not short-circuited
// =============================================================================

@(test)
test_w3_p9c_unresolved_cond_target :: proc(t: ^testing.T) {
	res := _w3_check(`
		type G<T> = T extends unknown ? UnresolvedMissing<T> : never;
		export function g<T extends readonly unknown[] | readonly []>(o: Record<any, T[number][]>): G<T> {
			return o;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p9c_unresolved_cond_target_rejects_record")
}

// =============================================================================
// Task 10 (P11): Generic non-array rest tuple parameter assignability
// =============================================================================

@(test)
test_w3_p11_non_array_rest_tuple_sig :: proc(t: ^testing.T) {
	// 11a: (data: T, ...args: P) => R (P extends readonly []) NOT assignable to (data: T) => R.
	{
		res := _w3_check(`
			type DataFirst<T, P extends readonly unknown[], R> = (data: T, ...args: P) => R;
			export const p1 = <T, P extends readonly [], R>(df: DataFirst<T, P, R>): ((data: T) => R) => df;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p11a_empty_generic_rest_rejected")
	}

	// 11b: (...args: P) => void (P extends readonly [unknown]) NOT assignable to (arg: LazyArg<P>) => void.
	{
		res := _w3_check(`
			type LazyArg<P extends readonly unknown[]> = P extends readonly [] ? undefined : P extends readonly [(infer S)?] ? S : P;
			export function l1<P extends readonly [unknown]>(lazy: (...args: P) => void) {
				const o: { lazy?: (arg: LazyArg<P>) => void } = {};
				o.lazy = lazy;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p11b_single_generic_rest_rejected")
	}

	// Positive: identical generic rest params remain assignable.
	{
		res := _w3_check(`
			export function ok<P extends readonly unknown[]>(fn: (...args: P) => void): (...args: P) => void {
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p11_same_generic_rest_ok")
	}
}

// =============================================================================
// Task 11 (P15c): `T extends object` transparent for implicit indexability
// =============================================================================

@(test)
test_w3_p15c_object_tp_intersection_implicit_indexable :: proc(t: ^testing.T) {
	// Positive: T & { [x: string]: T[keyof T] } <: Record<PropertyKey, unknown>.
	{
		res := _w3_check(`
			export const swap = <T extends object>(data: T, k1: keyof T, k2: keyof T): Record<PropertyKey, unknown> => ({
				...data,
				[k1]: data[k2],
				[k2]: data[k1],
			});
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p15c_swap_props_ok")
	}

	// Negative: T & { a: number } (no string index signature) MUST NOT satisfy Record<string, number>.
	{
		res := _w3_check(`
			export const bad = <T extends object>(data: T): Record<string, number> => ({
				...data,
				a: 1,
			});
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p15c_no_str_idx_rejected")
	}
}

// =============================================================================
// Task 12 (P3-K + P15g) + Task 3 (Perf-6): Variance & mentions_tp_memo
// =============================================================================

@(test)
test_w3_p3k_p15g_variance_and_mentions_memo :: proc(t: ^testing.T) {
	// P3-K: Accessor setter `write_type_id` must NOT flip variance to contravariant!
	{
		res := _w3_check(`
			declare const RefSymbol: unique symbol;
			interface Ref<T = any, S = T> {
				get value(): T;
				set value(_: S);
				[RefSymbol]: true;
			}
			export function test<U>(r: Ref<U>) {
				const x: Ref<unknown> = r;
				void x;
			}
			declare function isRef<T>(r: Ref<T> | unknown): r is Ref<T>;
			export function unref<T>(ref: T | Ref<T>): T {
				return isRef(ref) ? ref.value : ref;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p3k_accessor_setter_variance")
	}

	// P15g: Recursive interface with deferred conditional intersection runs marker probe -> Covariant in T,
	// while non-conditional recursive interface stays Invariant!
	{
		res := _w3_check(`
			type IsAny<T> = 0 extends 1 & T ? true : false;
			type WrapC<F, T> =
				| ({ cb?: (x: { a: C<F, T> }) => void } & (IsAny<F> extends true ? { m: 1 } : {}))
				| ({ cb?: (x: { a: C<F, T> }) => void; id: string } & (IsAny<F> extends true ? { m: 1 } : {}));
			interface C<in out F, T> {
				get(): T;
				w: WrapC<F, T>;
			}
			export function fc1<F, V>(x: C<F, V>): C<F, unknown> { return x; }
			export function fcConcrete(x: C<{}, string>): C<{}, unknown> { return x; }
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "p15g_cond_intersection_covariant")
	}

	// P15g negative 1: reverse direction C<F, unknown> -> C<F, V> still rejected!
	{
		res := _w3_check(`
			type IsAny<T> = 0 extends 1 & T ? true : false;
			type WrapC<F, T> =
				| ({ cb?: (x: { a: C<F, T> }) => void } & (IsAny<F> extends true ? { m: 1 } : {}))
				| ({ cb?: (x: { a: C<F, T> }) => void; id: string } & (IsAny<F> extends true ? { m: 1 } : {}));
			interface C<in out F, T> {
				get(): T;
				w: WrapC<F, T>;
			}
			export function fc2<F, V>(x: C<F, unknown>): C<F, V> { return x; }
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p15g_cond_intersection_reverse_rejected")
	}

	// P15g negative 2: WITHOUT conditional, recursive interface stays Invariant!
	{
		res := _w3_check(`
			type WrapE<F, T> =
				| { cb?: (x: { a: E<F, T> }) => void }
				| { cb?: (x: { a: E<F, T> }) => void; id: string };
			interface E<in out F, T> {
				get(): T;
				w: WrapE<F, T>;
			}
			export function fe1<F, V>(x: E<F, V>): E<F, unknown> { return x; }
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p15g_no_cond_stays_invariant")
	}

	// Perf-6: verify `c.mentions_tp_memo` is actually populated during variance measurement.
	{
		res := _w3_check(`
			interface Box<T> { get(): T; }
			interface Node<A, B> {
				x: Box<{ v: A }>;
				y: Box<{ v: B }>;
			}
			declare const n1: Node<string, number>;
			const n2: Node<unknown, unknown> = n1;
			void n2;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "perf6_mentions_memo_ok")
		testing.expect(t, res.checker.mentions_tp_memo.count > 0, "perf6_mentions_tp_memo_populated")
	}
}

// =============================================================================
// Task 1 (Perf-3) + Task 4 (D-4): Relation budget does NOT set file_had_complexity_error
// & same-arg Unmeasurable HKT param skips unnecessary structural expansion
// =============================================================================

@(test)
test_w3_perf3_d4_relation_budget_and_hkt_variance :: proc(t: ^testing.T) {
	// D-4: Same-arg Unmeasurable HKT parameter + covariant second parameter resolves cleanly via variance.
	{
		res := _w3_check(`
			interface HKT { readonly row: unknown; readonly out: unknown; }
			interface Builder<H extends HKT, T> {
				run(): (H & { readonly row: T })['out'];
				value(): T;
			}
			export function f<H extends HKT>(b: Builder<H, string>): Builder<H, unknown> {
				return b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "d4_same_arg_unmeasurable_hkt")
	}

	res := _w3_check(`
		interface A { x: number; }
		interface B { x: number; }
		declare const a: A;
		const b: B = a;
		void b;
	`)
	defer check_memory_result_destroy(&res)
	_w3_expect_ok(t, &res, "perf3_basic_ok")

	// Direct unit check on Checker: hitting relation_budget_limit must NOT set `file_had_complexity_error`.
	c := res.checker
	c.file_had_complexity_error = false
	c.complexity_limit_emitted = false
	saved_limit := c.relater.budget_limit
	saved_count := c.relater.relation_count
	c.relater.budget_limit = 0
	c.relater.relation_count = 1
	// Trigger a non-simple object relation to hit relation_budget_limit.
	a_obj, _ := ct.make_object_type(&c.store, {.Anonymous})
	b_obj, _ := ct.make_object_type(&c.store, {.Anonymous})
	_ = _relate_types(c, a_obj, b_obj, .Assignable, false)
	c.relater.budget_limit = saved_limit
	c.relater.relation_count = saved_count
	testing.expect_value(t, c.file_had_complexity_error, false)
}
