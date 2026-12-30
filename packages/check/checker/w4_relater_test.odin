#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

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
_w4_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w4_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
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
// Task 1: Recursive conditional + indexed-access depth-10 cutoff & lazy target branch
// =============================================================================

@(test)
test_w4_task1_recursive_conditional_and_indexed_access_cutoff :: proc(t: ^testing.T) {
	// 1a. Mutually recursive conditional with `infer` params (ts-pattern `InvertPattern` shape):
	// must NOT explode instantiations or emit T3156 when relating against a deferred conditional target.
	{
		res := _w4_check(`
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
			export function wrap<A, B>(a: Invert<A>, b: Invert<B>): Invert<A> | Invert<B> {
				return Math.random() > 0.5 ? a : b;
			}
			export function checkTarget<T>(x: Box<T>): Invert<T> | Box<T> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task1_recursive_infer_conditional_no_explosion")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}

	// 1b. Same conditional decl on both source and target: must NOT expand target branches exponentially.
	{
		res := _w4_check(`
			type DeepWrap<T> = T extends { next: any } ? { next: DeepWrap<T['next']> } : { leaf: T };
			export function f<A, B>(x: DeepWrap<A>): DeepWrap<B> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1_same_cond_decl_rejected_cleanly")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}

	// 1c. Positive: non-infer deferred conditional target still checks BOTH branches when assignable.
	{
		res := _w4_check(`
			type BranchBoth<T> = T extends string ? string | number : string | boolean;
			export function ok<T>(x: string): BranchBoth<T> {
				return x;
			}
			export function bad<T>(x: number): BranchBoth<T> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1_non_infer_cond_target_rejects_one_branch")
		// Exactly 1 error (on `bad`, NOT on `ok`).
		err_count := 0
		for d in res.diags.items {
			if d.severity == .Error {
				err_count += 1
			}
		}
		testing.expect_value(t, err_count, 1)
	}

	// 1d. Unilateral depth-10 `Indexed_Access` cutoff unit test: pushing 10 nested `IA(Cond)`
	// frames on `source_stack` or `target_stack` causes `_relate_type_level_deferred` to cut off with `.Maybe`.
	{
		res := _w4_check(`
			type Rec<T> = T extends string ? { k: Rec<T> } : { k: number };
			export type Keep<T> = Rec<T>['k'];
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task1_ia_cutoff_setup")
		c := res.checker
		// Construct 11 distinct `Indexed_Access(Cond_i, "k")` types sharing the same conditional decl.
		cond_ref := binder.Node_Ref{file = binder.File_Id(1), node = 42}
		k_atom := intern_str(c, "k")
		k_lit, _ := ct.make_string_literal(&c.store, k_atom, "k")
		stack: [11]ct.Type_Id
		for i in 0 ..< 11 {
			m_id, _ := ct.make_simple_mapper(&c.store, ct.TYPE_NUMBER, ct.Type_Id(int(ct.TYPE_FIRST_DYNAMIC) + i))
			cond_t, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
				check_type   = ct.TYPE_STRING,
				extends_type = ct.TYPE_STRING,
				true_type    = ct.TYPE_NUMBER,
				false_type   = ct.TYPE_BOOLEAN,
				mapper       = m_id,
				decl         = cond_ref,
			})
			ia_t, _ := ct.make_indexed_access_type(&c.store, cond_t, k_lit)
			stack[i] = ia_t
		}
		testing.expect_value(t, is_deeply_nested_type(c, stack[10], stack[:], 10), true)
		testing.expect_value(t, is_deeply_nested_type(c, stack[5], stack[:6], 10), false)
	}
}

// =============================================================================
// Task 2: `tk == .Index` (`keyof T`) must NOT vacuously accept `TYPE_ERROR` keys
// =============================================================================

@(test)
test_w4_task2_keyof_target_error_guard :: proc(t: ^testing.T) {
	// When `T extends MissingType`, `eval_keyof_type(TYPE_ERROR)` returns `TYPE_ERROR`.
	// Assigning `string` to `keyof T` MUST fail with T3131, NOT vacuously succeed!
	res := _w4_check(`
		export function f<T extends MissingConstraint>(k: string): keyof T {
			return k;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2_keyof_error_constraint_rejected")
}

// =============================================================================
// Task 3: Non-array rest source `(...args: Parameters<F>) => R` <: `(...args: any[]) => R`
// =============================================================================

@(test)
test_w4_task3_non_array_rest_to_any_rest_sig :: proc(t: ^testing.T) {
	// 3a. Positive (`es-toolkit/function/ary.ts:20`): `(...args: Parameters<F>) => ReturnType<F>`
	// is assignable to `(...args: any[]) => ReturnType<F>`.
	{
		res := _w4_check(`
			type Params<F extends (...args: any[]) => any> = F extends (...args: infer P) => any ? P : never;
			type Ret<F extends (...args: any[]) => any> = F extends (...args: any[]) => infer R ? R : any;
			export function ary<F extends (...args: any[]) => any>(
				func: F,
				n: number,
			): (...args: any[]) => Ret<F> {
				return function (...args: Params<F>): Ret<F> {
					void n;
					return func(...args);
				};
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task3_ary_params_to_any_rest_ok")
	}

	// 3b. Negative: `(...args: unknown[]) => R` MUST STILL be rejected!
	{
		res := _w4_check(`
			type Params<F extends (...args: any[]) => any> = F extends (...args: infer P) => any ? P : never;
			export function badUnknown<F extends (...args: any[]) => any>(
				fn: (...args: Params<F>) => number,
			): (...args: unknown[]) => number {
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_unknown_rest_rejected")
	}

	// 3c. Negative: `(x: number, ...args: any[]) => R` MUST STILL be rejected!
	{
		res := _w4_check(`
			type Params<F extends (...args: any[]) => any> = F extends (...args: infer P) => any ? P : never;
			export function badFixedLead<F extends (...args: any[]) => any>(
				fn: (...args: Params<F>) => number,
			): (x: number, ...args: any[]) => number {
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_fixed_lead_any_rest_rejected")
	}

	// 3d. Negative: incompatible return type MUST STILL be rejected!
	{
		res := _w4_check(`
			type Params<F extends (...args: any[]) => any> = F extends (...args: infer P) => any ? P : never;
			export function badRet<F extends (...args: any[]) => any>(
				fn: (...args: Params<F>) => number,
			): (...args: any[]) => string {
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_return_type_still_checked")
	}

	// 3e. Negative: incompatible `this` parameter MUST STILL be rejected!
	{
		res := _w4_check(`
			type Params<F extends (...args: any[]) => any> = F extends (...args: infer P) => any ? P : never;
			export function badThis<F extends (...args: any[]) => any>(
				fn: (this: { a: number }, ...args: Params<F>) => number,
			): (this: { b: string }, ...args: any[]) => number {
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_this_param_still_checked")
	}
}

// =============================================================================
// Task 4: `_relate_mapped_origin_to_generic_target` gated on `kind == .Assignable`
// =============================================================================

@(test)
test_w4_task4_mapped_origin_assignable_not_subtype :: proc(t: ^testing.T) {
	// 4a. `Record<any, any>` is assignable to `T extends Record<PropertyKey, any>`,
	//     but MUST NOT be a subtype of `T` (so `T | Record<any, any>` and `T & Record<any, any>`
	//     preserve `T` instead of collapsing!).
	res := _w4_check(`
		declare const isObject: (val: unknown) => val is Record<any, any>;
		export function keepT<T extends Record<PropertyKey, any>>(v: T): T {
			const r: Record<any, any> = {};
			if (isObject(v)) {
				const ok: T = v;
				void ok;
			}
			return r;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w4_expect_ok(t, &res, "task4_assignable_still_ok")

	// Direct relation check: `Record<any, any>` vs unconstrained `T` (`Type_Parameter`):
	// Assignable == true (for `Record<any, any>` -> `T`), Subtype == false!
	c := res.checker
	t_atom := intern_str(c, "T")
	k_atom := intern_str(c, "K")
	tp_t, _ := ct.make_type_param(&c.store, name = t_atom)
	tp_k, _ := ct.make_type_param(&c.store, name = k_atom, constraint = ct.TYPE_ANY)
	mapped_any, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		type_param      = tp_k,
		constraint_type = ct.TYPE_ANY,
		template_type   = ct.TYPE_ANY,
	})
	mat_obj := resolve_mapped_type(c, mapped_any)
	testing.expect(t, mat_obj != ct.TYPE_NONE && ct.store_kind(&c.store, mat_obj) == .Object, "task4_record_any_materialized")
	testing.expect_value(t, is_type_assignable_to(c, mat_obj, tp_t), true)
	testing.expect_value(t, is_type_subtype_of(c, mat_obj, tp_t), false)
	testing.expect_value(t, _relate_types(c, mat_obj, tp_t, .Strict_Subtype, false) == .False, true)
}

// =============================================================================
// Task 5: `_try_relate_via_base_type` with explicit `this_type == source`
// =============================================================================

@(test)
test_w4_task5_base_shortcut_with_same_this_argument :: proc(t: ^testing.T) {
	// 5a. Positive (`drizzle-orm` `*SelectBase <: *SelectQueryBuilderBase<any, ...>`):
	// constraint check instantiates target with `get_type_with_this_argument(..., source)`.
	// Even when the base class has fluent `this`-returning AND contravariant-`this` methods,
	// identical effective `this == source` lets the base-type shortcut succeed cleanly!
	{
		res := _w4_check(`
			interface SelectHKTBase {
				readonly selection: unknown;
				readonly result: unknown;
			}
			interface PgSelectHKT extends SelectHKTBase {
				readonly result: this['selection'];
			}
			class PgSelectQueryBuilderBase<THKT extends SelectHKTBase, TTable extends string, TSelection> {
				where(cond: string): this { void cond; return this; }
				orderBy(col: string): this { void col; return this; }
				tap: (fn: (self: this) => void) => this = (fn) => { fn(this); return this; };
				execute(): (THKT & { readonly selection: TSelection })['result'] {
					return null as any;
				}
			}
			class PgSelectBase<TTable extends string, TSelection>
				extends PgSelectQueryBuilderBase<PgSelectHKT, TTable, TSelection> {
				readonly _selectBrand = true;
			}
			type AnyPgSelect = PgSelectQueryBuilderBase<any, any, any>;
			type RequireSelect<T extends AnyPgSelect> = T;
			export type OK1<TTable extends string, TSel> = RequireSelect<PgSelectBase<TTable, TSel>>;
			export type OK2 = RequireSelect<PgSelectBase<'users', { id: number }>>;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task5_select_base_constraint_ok")
	}

	// 5b. Negative: WITHOUT explicit matching `this_type`, assigning `Sub` to `Base` when `Base`
	// has a contravariant `this` property MUST STILL be rejected!
	{
		res := _w4_check(`
			class BadBase {
				accept: (x: this) => void = () => {};
			}
			class BadSub extends BadBase {
				extra = 1;
			}
			declare const sub: BadSub;
			export const bad: BadBase = sub;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task5_contravariant_this_still_rejected")
	}
}

// =============================================================================
// Task 6: Polymorphic `this['_']['queryResult']` resolved during variance measurement
// =============================================================================

@(test)
test_w4_task6_variance_resolves_this_indexed_access :: proc(t: ^testing.T) {
	// 6a. Negative (`drizzle-orm/singlestore/session.ts:277` TS2416):
	// `TQueryResult` enters `Assume`'s `extends_type` indirectly via `this['_']['queryResult']`.
	// Variance MUST detect `TQueryResult` as non-covariant/unreliable so incompatible class
	// method override reports `DIAG_T_CLASS_MEMBER_INCOMPATIBLE` (TS2416)!
	{
		res := _w4_check(`
			type Assume<T, U> = T extends U ? T : U;
			interface PQConfig { execute: unknown; }
			interface PQ<T extends PQConfig> {
				execute(): Promise<T['execute']>;
			}
			interface PQHKT {
				readonly config: PQConfig;
				readonly type: unknown;
			}
			type QueryResultKind<TKind, TResult> = TKind extends 'a' ? TResult[] : { rows: TResult[] };

			class UpdateBase<TTable, TQueryResult, TPQHKT extends PQHKT> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
					readonly preparedQueryHKT: TPQHKT;
				};
				prepare(): Assume<
					(this['_']['preparedQueryHKT'] & { readonly config: { execute: QueryResultKind<this['_']['queryResult'], never> } })['type'],
					PQ<{ execute: QueryResultKind<this['_']['queryResult'], never> }>
				> {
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
		_w4_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS, "task6_singlestore_override_ts2416_caught")
	}

	// 6b. Negative: direct contravariant `this['_']['queryResult']` in method parameter
	// prevents `Box<string>` from being assigned to `Box<unknown>`!
	{
		res := _w4_check(`
			class ThisContra<TTable, TQueryResult> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
				};
				consume: (x: this['_']['queryResult']) => void = () => {};
			}
			declare const s: ThisContra<string, string>;
			export const bad: ThisContra<unknown, unknown> = s;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task6_this_ia_contravariant_rejected")
	}

	// 6c. Positive: sibling covariant parameter `TTable` in the SAME class is NOT poisoned by
	// `this['_']['queryResult']` (since `_resolve_this_indexed_access` resolves the exact key `'queryResult'`)!
	{
		res := _w4_check(`
			class ThisSplit<TTable, TQueryResult> {
				declare readonly _: {
					readonly table: TTable;
					readonly queryResult: TQueryResult;
				};
				consume: (x: this['_']['queryResult']) => void = () => {};
			}
			declare const s: ThisSplit<string, number>;
			export const ok: ThisSplit<unknown, number> = s;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task6_sibling_covariant_param_preserved")
	}

	// 6d. Cycle-safety: recursive `this['meta']` property terminates cleanly with zero leaks.
	{
		res := _w4_check(`
			class SelfIdx<T> {
				declare readonly meta: { readonly next: this['meta']; readonly val: T };
				getMeta(): this['meta'] { return null as any; }
			}
			declare const a: SelfIdx<string>;
			export const b: SelfIdx<unknown> = a;
		`)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "task6_cyclic_this_indexed_access_safe")
	}
}
