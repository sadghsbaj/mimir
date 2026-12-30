#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w5_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w5_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w5_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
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

@(private = "file", require_results)
_w5_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	sid := _lookup_global_symbol(c, name)
	if sid == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sid)
}

// =============================================================================
// Task 1 (Cluster X-E2): Shallow intersection base constraint preserves bare TPs
// =============================================================================

@(test)
test_w5_task1_shallow_intersection_base_constraint :: proc(t: ^testing.T) {
	// 1a. Positive (`xstate/src/fsm.ts:514`):
	// `NonNullable<TConfig['context']>` = `TConfig['context'] & {}` reduces shallowly to
	// `(TContext | undefined) & {}` -> `TContext & {}` without widening `TContext` to `Record<string, any>`!
	{
		res := _w5_check(`
			type MachineContext = Record<string, any>;
			interface MachineConfig<TContext extends MachineContext> {
				context?: TContext;
			}
			export function getCtx<
				TContext extends MachineContext,
				TConfig extends MachineConfig<TContext>,
			>(cfg: TConfig): TContext {
				const ctx: NonNullable<TConfig['context']> = cfg.context!;
				return ctx;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task1_nonnullable_indexed_access_preserves_tp")
	}

	// 1b. Negative: unrelated property (`other?: number`) MUST NOT be assignable to `TContext`!
	{
		res := _w5_check(`
			type MachineContext = Record<string, any>;
			interface MachineConfig<TContext extends MachineContext> {
				context?: TContext;
				other?: number;
			}
			export function badCtx<
				TContext extends MachineContext,
				TConfig extends MachineConfig<TContext>,
			>(cfg: TConfig): TContext {
				const n: NonNullable<TConfig['other']> = cfg.other!;
				return n;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1_unrelated_prop_still_rejected")
	}

	// 1c. Negative: nullable intersection preserving `null` MUST NOT satisfy non-null `TContext`!
	{
		res := _w5_check(`
			type MachineContext = Record<string, any>;
			interface MachineConfig<TContext extends MachineContext> {
				context?: TContext | null;
			}
			export function badNull<
				TContext extends MachineContext,
				TConfig extends MachineConfig<TContext>,
			>(x: TConfig['context'] & ({} | null)): TContext {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1_nullable_still_rejected")
	}
}

// =============================================================================
// Task 2 (Cluster X-E3): Deferred mapped constituents in intersections are
// implicitly indexable (matching tsgo `indexSignaturesRelatedTo`)
// =============================================================================

@(test)
test_w5_task2_intersection_deferred_mapped_implicit_indexable :: proc(t: ^testing.T) {
	// 2a. Positive (`xstate/src/setup.ts:6322`):
	// Intersection of deferred mapped types + anonymous object is implicitly indexable
	// against `{ [k: string]: V }` when all concrete merged props satisfy `V`.
	{
		res := _w5_check(`
			type MappedA<K extends string> = { [P in K]?: { kind: 'a' } };
			type MappedB<K extends string> = { [P in K]: { kind: 'a' } };
			export function ok<K extends string>(
				x: MappedA<K> & MappedB<K> & { extra: { kind: 'a' } },
			): Record<string, { kind: 'a' }> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task2_intersection_deferred_mapped_ok")
	}

	// 2b. Negative: concrete merged property incompatible with index signature MUST still fail!
	{
		res := _w5_check(`
			type MappedA<T> = { [P in keyof T]?: { kind: 'a' } };
			export function badProp<T>(
				x: MappedA<T> & { extra: number },
			): Record<string, { kind: 'a' } | undefined> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2_concrete_prop_conflict_rejected")
	}

	// 2c. Negative: single deferred optional mapped source (not an intersection) STILL fails non-optional Record!
	{
		res := _w5_check(`
			export function badSingle<K extends string>(
				x: { [P in K]?: { kind: 'a' } },
			): Record<string, { kind: 'a' }> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2_single_opt_mapped_still_rejected")
	}
}

// =============================================================================
// Task 3 (Cluster X-B1): `() => R` is comparable (`as`) to `() => void`
// =============================================================================

@(test)
test_w5_task3_void_return_comparable :: proc(t: ^testing.T) {
	// 3a. Positive (`xstate` 5x T3152): `() => this` and `() => number` are comparable to `() => void`.
	{
		res := _w5_check(`
			class Actor {
				stop(): this { return this; }
			}
			interface Stoppable {
				stop(): void;
			}
			export function castActor(a: Actor): Stoppable {
				return a as Stoppable;
			}
			export function castFn(f: () => number): () => void {
				return f as () => void;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task3_void_return_comparable_ok")
	}

	// 3b. Negative: incompatible parameter types MUST still be rejected in `as` casts!
	{
		res := _w5_check(`
			export function badCast(f: (x: string) => number): (x: number) => void {
				return f as (x: number) => void;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION, "task3_incompatible_param_cast_rejected")
	}
}

// =============================================================================
// Task 4 (Cluster X-C part 2): `get_mapped_base_constraint` fallback on `sk == .Mapped`
// =============================================================================

@(test)
test_w5_task4_mapped_base_constraint_source :: proc(t: ^testing.T) {
	// 4a. Positive (`xstate/createActor.ts:1323-1324`):
	// Non-direct-`keyof` deferred mapped type (e.g. `Omit<T, 'id'>`) whose `get_mapped_base_constraint`
	// resolves to a concrete base object satisfies targets accepted by that base object!
	{
		res := _w5_check(`
			interface BaseOpts {
				id: string;
				input: number;
				systemId?: string;
			}
			export function passOmit<T extends BaseOpts>(opts: Omit<T, 'id'>): { input: number } {
				return opts;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task4_omit_mapped_base_constraint_ok")
	}

	// 4b. Negative: omitted property MUST NOT be considered present via base constraint!
	{
		res := _w5_check(`
			interface BaseOpts {
				id: string;
				input: number;
			}
			export function badOmit<T extends BaseOpts>(opts: Omit<T, 'id'>): { id: string } {
				return opts;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task4_omitted_prop_still_rejected")
	}

	// 4c. Soundness negative: `-?` (`Required<P>`) MUST NOT widen `P extends Partial<Base>` to `Base`!
	{
		res := _w5_check(`
			interface Base { a: string; b: number; }
			export function badReq<P extends Partial<Base>>(x: Required<P>): Base {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task4_required_partial_still_rejected")
	}
}

// =============================================================================
// Task 5 (Cluster X-D part 2): `never`-constrained mapped target reduces to `{}`
// =============================================================================

@(test)
test_w5_task5_never_key_domain_mapped_target :: proc(t: ^testing.T) {
	// 5a. Positive (`xstate/shortestPaths,simplePaths`):
	// Deferred mapped target whose key domain has base constraint `never` accepts any `{}`-assignable source.
	{
		res := _w5_check(`
			export function okNeverParam<K extends never>(x: { a: number }): { [P in K]: string } {
				return x;
			}
			export function okRemapNever<K extends string, N extends never>(
				x: { a: number },
			): { [P in K as N]: number } {
				return x;
			}
			export function okRequiredNever<K extends never>(x: { a: number }): { [P in K]-?: string } {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task5_never_key_mapped_target_ok")
	}

	// 5b. Negative: `undefined` and `null` MUST STILL be rejected against `{}`-equivalent mapped target!
	{
		res := _w5_check(`
			export function badUndef<K extends never>(x: undefined): { [P in K]: string } {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task5_undefined_rejected")
	}

	// 5c. Negative: non-`never` key domain `K extends string` MUST STILL reject missing keys!
	{
		res := _w5_check(`
			export function badStringKey<K extends string>(x: { a: number }): { [P in K]: string } {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task5_non_never_key_still_rejected")
	}
}

// =============================================================================
// Task 6: Non-recursive `infer` conditional target (`kysely` + `radashi`) while
// keeping recursive `infer` conditional (`ts-pattern` `InvertPattern`) fast & 0e
// =============================================================================

@(test)
test_w5_task6_infer_conditional_target_and_unknown_base_c :: proc(t: ^testing.T) {
	// 6a. Positive (`kysely-src/query-creator.ts:687` shape):
	// `{ [key: string]: any } <: ExtractRow<N>` where `ExtractRow` is a non-recursive
	// conditional with an `infer` param whose true and false branches both accept `{ [key: string]: any }`.
	{
		res := _w5_check(`
			interface Box<O> { readonly _o: O; }
			type ExtractRow<N> =
				N extends Box<infer O>
					? (O extends Record<string, any> ? Record<string, any> : Record<string, any>)
					: { [key: string]: any };
			export function okKysely<N>(row: { [key: string]: any }): ExtractRow<N> {
				return row;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task6_kysely_infer_cond_target_ok")
	}

	// 6b. Positive (`radashi/castMapping.ts:30,32` shape):
	// Source conditional with `base_c == unknown` assignable to deferred `infer` conditional
	// target whose branches both accept `unknown` (Step 5a relates `unknown <: target` in O(1))!
	{
		res := _w5_check(`
			type SrcCond<A> = A extends { tag: infer T } ? (T extends string ? unknown : unknown) : unknown;
			type MappedOutput<M, I> =
				M extends (x: I) => infer _Out
					? unknown
					: unknown;
			export function okRadashi<A, M, I>(x: SrcCond<A>): MappedOutput<M, I> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task6_radashi_unknown_base_c_to_infer_cond_ok")
	}

	// 6c. Negative: `unknown` MUST NOT assign to `infer` conditional when a branch rejects `unknown`!
	{
		res := _w5_check(`
			type StrictOut<M, I> = M extends (x: I) => infer Out ? Out : string;
			export function badRadashi<M, I>(x: unknown): StrictOut<M, I> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task6_unknown_rejected_when_branch_strict")
	}

	// 6d. Perf/termination guard (`ts-pattern` `InvertPattern` shape):
	// Recursive conditional with `infer` params MUST skip recursive re-expansion with 0 limit hits!
	{
		res := _w5_check(`
			type Box<T> = { readonly v: T };
			type Invert<P> =
				P extends Box<infer U>
					? Box<Invert<U>>
					: P extends readonly [infer H, ...infer Rest]
						? [Invert<H>, ...InvertTuple<Rest>]
						: P;
			type InvertTuple<T> =
				T extends readonly [infer H, ...infer Rest]
					? [Invert<H>, ...InvertTuple<Rest>]
					: [];
			export function checkTarget<T>(x: Box<T>): Invert<T> | Box<T> {
				return x;
			}
			export function badRec<T>(x: Box<Box<T>>): Invert<T> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task6_recursive_infer_rejected_fast")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}
}

// =============================================================================
// Task 7 Part A: Depth/nested cutoffs yield Invariant | Unreliable (NOT .Unmeasurable)
// Task 7 Part B: Lazy Conditional & Mapped with `this` in mapper resolve `this['_'][...]`
// =============================================================================

@(test)
test_w5_task7a_variance_cutoffs_invariant_unreliable_not_unmeasurable :: proc(t: ^testing.T) {
	// 7a-1. Nested `.Unmeasurable` (from `-?` Required<U> on an inner type) + contravariant `this`
	// + deep nesting (> VARIANCE_WALK_MAX_DEPTH) produce `Invariant | Unreliable` (NEVER `.Unmeasurable`)
	// on outer builders, so `Outer<T> <: Outer<any>` succeeds in O(1) without structural blowup!
	res := _w5_check(`
		type MyReq<U> = { [K in keyof U]-?: U[K] };
		interface InnerReq<U> {
			req: MyReq<U>;
		}
		interface OuterWithInnerReq<T> {
			inner: InnerReq<T>;
			value: T;
		}
		interface ContraThisBox<T> {
			val: T;
			accept: (self: this) => void;
		}
		// Depth > 24 wrapper chain:
		interface W0<T> { v: T; }
		interface DeepChain<T> {
			v: W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<W0<T>>>>>>>>>>>>>>>>>>>>>>>>>>;
		}

		function toAny1<T>(x: OuterWithInnerReq<T>): OuterWithInnerReq<any> { return x; }
		function toAny2<T>(x: ContraThisBox<T>): ContraThisBox<any> { return x; }
		function toAny3<T>(x: DeepChain<T>): DeepChain<any> { return x; }
		void [toAny1, toAny2, toAny3];
	`)
	defer check_memory_result_destroy(&res)
	_w5_expect_ok(t, &res, "task7a_to_any_o1_via_variance")
	testing.expect_value(t, res.checker.instantiation_limit_hits, 0)

	c := res.checker
	// Direct `-?` owner (`InnerReq`) stays `.Unmeasurable` (tsgo parity).
	inner_v := get_type_param_variances(c, _w5_find_global_sym(c, "InnerReq"))
	testing.expect_value(t, len(inner_v), 1)
	testing.expect(t, .Unmeasurable in inner_v[0], "direct -? mapped owner must stay .Unmeasurable")

	// Outer referencing `InnerReq` degrades to `Invariant | Unreliable`, NOT `.Unmeasurable`.
	outer_v := get_type_param_variances(c, _w5_find_global_sym(c, "OuterWithInnerReq"))
	testing.expect_value(t, len(outer_v), 1)
	testing.expect(t, .Unmeasurable not_in outer_v[0], "outer must not inherit .Unmeasurable")
	testing.expect_value(t, outer_v[0], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	// Contravariant `this` produces `Invariant | Unreliable`, NOT `.Unmeasurable`.
	ct_v := get_type_param_variances(c, _w5_find_global_sym(c, "ContraThisBox"))
	testing.expect_value(t, len(ct_v), 1)
	testing.expect(t, .Unmeasurable not_in ct_v[0], "contravariant this must not be .Unmeasurable")
	testing.expect_value(t, ct_v[0], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	// Depth > 24 cutoff produces `Invariant | Unreliable`, NOT `.Unmeasurable`.
	deep_v := get_type_param_variances(c, _w5_find_global_sym(c, "DeepChain"))
	testing.expect_value(t, len(deep_v), 1)
	testing.expect(t, .Unmeasurable not_in deep_v[0], "depth cutoff must not be .Unmeasurable")
	testing.expect_value(t, deep_v[0], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	// 7a-2. Negative soundness: `ContraThisBox<string>` MUST STILL be rejected for `ContraThisBox<unknown>`!
	{
		res_neg := _w5_check(`
			interface ContraThisBox<T> {
				val: T;
				accept: (self: this) => void;
			}
			declare const s: ContraThisBox<string>;
			export const bad: ContraThisBox<unknown> = s;
		`)
		defer check_memory_result_destroy(&res_neg)
		_w5_expect_code(t, &res_neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task7a_contra_this_still_rejects_widen")
	}
}

@(test)
test_w5_task7b_lazy_cond_and_mapped_poly_this_variance :: proc(t: ^testing.T) {
	// 7b-1. Negative (`drizzle-orm/singlestore/session.ts:277` TS2416):
	// `UpdateWithout<this, TDynamic, 'where'>` is a lazy conditional whose mapper binds `T -> this`.
	// Resolving its lazy branches discovers `this['_']['queryResult']` -> `TQueryResult` Invariant,
	// so overriding with an incompatible `TQueryResult` reports `DIAG_T_CLASS_IMPLEMENTS` (TS2416)!
	{
		res := _w5_check(`
			type Assume<T, U> = T extends U ? T : U;
			interface PQConfig { execute: unknown; }
			interface PQ<T extends PQConfig> { execute(): Promise<T['execute']>; }
			interface PQHKT { readonly config: PQConfig; readonly type: unknown; }
			type QueryResultKind<TKind, TResult> = TKind extends 'a' ? TResult[] : { rows: TResult[] };

			type UpdateWithout<
				T extends { readonly _: { readonly queryResult: any; readonly preparedQueryHKT: PQHKT } },
				TDynamic extends boolean,
				K extends string,
			> = TDynamic extends true
				? T
				: {
						readonly _excluded: K;
						prepare(): Assume<
							(T['_']['preparedQueryHKT'] & { readonly config: { execute: QueryResultKind<T['_']['queryResult'], never> } })['type'],
							PQ<{ execute: QueryResultKind<T['_']['queryResult'], never> }>
						>;
					};

			class UpdateBase<TTable, TQueryResult, TPQHKT extends PQHKT, TDynamic extends boolean = false> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
					readonly preparedQueryHKT: TPQHKT;
				};
				where(cond: string): UpdateWithout<this, TDynamic, 'where'> {
					void cond;
					return null as any;
				}
			}

			interface MyHKT extends PQHKT {
				readonly type: PQ<this['config']>;
			}

			class BaseSession {
				update<TTable>(t: TTable): UpdateBase<TTable, 'a', MyHKT> {
					void t;
					return null as any;
				}
			}
			class BadSubSession extends BaseSession {
				override update<TTable>(t: TTable): UpdateBase<TTable, 'b', MyHKT> {
					void t;
					return null as any;
				}
			}
			void BadSubSession;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS, "task7b_update_without_lazy_cond_ts2416")
	}

	// 7b-2. Negative: lazy `.Mapped` type whose mapper binds `T -> this` resolves `this['_']['queryResult']`
	// in contravariant position, preventing `MappedThisBox<string, string>` <: `MappedThisBox<unknown, unknown>`!
	{
		res := _w5_check(`
			type WrapMapped<T extends { readonly _: { readonly queryResult: any } }> = {
				[K in 'consume']: (x: T['_']['queryResult']) => void;
			};
			class MappedThisBox<TTable, TQueryResult> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
				};
				getWrapper(): WrapMapped<this> { return null as any; }
			}
			declare const s: MappedThisBox<string, string>;
			export const bad: MappedThisBox<unknown, unknown> = s;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task7b_lazy_mapped_poly_this_contra_rejected")
	}

	// 7b-3. Positive: sibling covariant parameter `TTable` in `MappedThisBox` is NOT poisoned!
	{
		res := _w5_check(`
			type WrapMapped<T extends { readonly _: { readonly queryResult: any } }> = {
				[K in 'consume']: (x: T['_']['queryResult']) => void;
			};
			class MappedThisBox<TTable, TQueryResult> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
				};
				getWrapper(): WrapMapped<this> { return null as any; }
			}
			declare const s: MappedThisBox<string, number>;
			export const ok: MappedThisBox<unknown, number> = s;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "task7b_sibling_covariant_param_not_poisoned")
	}
}
