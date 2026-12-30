#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w6_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w6_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			errs += 1
			log.errorf(
				"[%s] unexpected diag code=%d tag=%s exp=%q found=%q hint=%q span=%d..%d",
				label,
				int(d.code),
				d.tag,
				d.expected,
				d.found,
				d.hint,
				d.span.start,
				d.span.end,
			)
		}
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_w6_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	found := false
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			found = true
			break
		}
	}
	if !found {
		for d in res.diags.items {
			log.errorf(
				"[%s] got diag code=%d tag=%s exp=%q found=%q hint=%q",
				label,
				int(d.code),
				d.tag,
				d.expected,
				d.found,
				d.hint,
			)
		}
		log.errorf("[%s] expected diag code=%d", label, int(code))
	}
	testing.expect(t, found, label)
}

@(private = "file", require_results)
_w6_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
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
// Task 1d: `SingleStoreUpdateBase` with `Assume<T, U>` measures `TQueryResult`
// as strict Invariant (`{.Covariant, .Contravariant}` — NO `.Unreliable`), so
// `SingleStoreDriverSession.transaction` authoritatively emits TS2416!
// =============================================================================

@(test)
test_w6_task1d_singlestore_assume_strict_invariant_ts2416 :: proc(t: ^testing.T) {
	res := _w6_check(`
		type Assume<T, U> = T extends U ? T : U;

		interface PreparedQueryConfig {
			execute: unknown;
		}
		abstract class SingleStorePreparedQuery<T extends PreparedQueryConfig> {
			abstract execute(): Promise<T['execute']>;
		}
		interface SingleStorePreparedQueryHKTBase {
			readonly config: PreparedQueryConfig;
			readonly type: unknown;
		}
		interface SingleStoreDriverPreparedQueryHKT extends SingleStorePreparedQueryHKTBase {
			readonly type: SingleStorePreparedQuery<this['config']>;
		}

		interface SingleStoreQueryResultHKT {
			readonly $brand: 'SingleStoreQueryResultHKT';
			readonly row: unknown;
			readonly type: unknown;
		}
		interface SingleStoreDriverQueryResultHKT extends SingleStoreQueryResultHKT {
			readonly type: [string[], number[]];
		}
		type SingleStoreQueryResultKind<TKind extends SingleStoreQueryResultHKT, TRow> =
			(TKind & { readonly row: TRow })['type'];

		type SingleStoreUpdateWithout<
			T extends { readonly _: { readonly queryResult: any; readonly preparedQueryHKT: SingleStorePreparedQueryHKTBase } },
			TDynamic extends boolean,
			K extends string,
		> = TDynamic extends true ? T : Omit<T, K>;

		type SingleStoreUpdatePrepare<
			T extends { readonly _: { readonly queryResult: any; readonly preparedQueryHKT: SingleStorePreparedQueryHKTBase } },
		> = Assume<
			(T['_']['preparedQueryHKT'] & {
				readonly config: {
					execute: SingleStoreQueryResultKind<T['_']['queryResult'], never>;
				};
			})['type'],
			SingleStorePreparedQuery<{
				execute: SingleStoreQueryResultKind<T['_']['queryResult'], never>;
			}>
		>;

		class SingleStoreUpdateBase<
			TTable,
			TQueryResult extends SingleStoreQueryResultHKT,
			TPreparedQueryHKT extends SingleStorePreparedQueryHKTBase,
			TDynamic extends boolean = false,
			TExcludedMethods extends string = never,
		> {
			declare readonly _: {
				readonly table: TTable;
				readonly queryResult: TQueryResult;
				readonly preparedQueryHKT: TPreparedQueryHKT;
				readonly dynamic: TDynamic;
				readonly excludedMethods: TExcludedMethods;
			};
			where(cond: string): SingleStoreUpdateWithout<this, TDynamic, 'where'> {
				void cond;
				return null as any;
			}
			prepare(): SingleStoreUpdatePrepare<this> {
				return null as any;
			}
			execute(): Promise<SingleStoreQueryResultKind<TQueryResult, never>> {
				return null as any;
			}
		}

		class SingleStoreTransaction<
			TQueryResult extends SingleStoreQueryResultHKT,
			TPreparedQueryHKT extends SingleStorePreparedQueryHKTBase,
		> {
			update<TTable>(t: TTable): SingleStoreUpdateBase<TTable, TQueryResult, TPreparedQueryHKT> {
				void t;
				return null as any;
			}
		}

		class SingleStoreDriverTransaction extends SingleStoreTransaction<
			SingleStoreDriverQueryResultHKT,
			SingleStoreDriverPreparedQueryHKT
		> {}

		abstract class SingleStoreSession<
			TQueryResult extends SingleStoreQueryResultHKT = SingleStoreQueryResultHKT,
			TPreparedQueryHKT extends SingleStorePreparedQueryHKTBase = SingleStorePreparedQueryHKTBase,
		> {
			abstract transaction<T>(
				transaction: (tx: SingleStoreTransaction<TQueryResult, TPreparedQueryHKT>) => Promise<T>,
			): Promise<T>;
		}

		class SingleStoreDriverSession extends SingleStoreSession {
			override transaction<T>(
				transaction: (tx: SingleStoreDriverTransaction) => Promise<T>,
			): Promise<T> {
				void transaction;
				return null as any;
			}
		}
		void SingleStoreDriverSession;
	`)
	defer check_memory_result_destroy(&res)

	c := res.checker
	testing.expect(t, c != nil, "checker must be live")
	if c != nil {
		upd_sym := _w6_find_global_sym(c, "SingleStoreUpdateBase")
		testing.expect(t, upd_sym != binder.SYMBOL_ID_NONE, "SingleStoreUpdateBase symbol must exist")
		uv := get_type_param_variances(c, upd_sym)
		testing.expect_value(t, len(uv), 5)
		// `TQueryResult` (param 1) appears in `extends_type` of `Assume<T, U>` (no `infer` params),
		// so it MUST measure as strict Invariant `{.Covariant, .Contravariant}` with NO `.Unreliable`!
		testing.expect_value(t, uv[1], ct.Variance_Flags{.Covariant, .Contravariant})
	}
	// Because `TQueryResult` is strict Invariant (no `.Unreliable`), even though
	// `SingleStoreDriverQueryResultHKT <: SingleStoreQueryResultHKT` holds covariantly,
	// `SingleStoreUpdateBase<..., SingleStoreDriverQueryResultHKT, ...>` is authoritatively NOT
	// assignable to `SingleStoreUpdateBase<..., SingleStoreQueryResultHKT, ...>`, emitting TS2416!
	_w6_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS, "singlestore_driver_session_transaction_ts2416")
	testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
}

@(test)
test_w6_task1d_infer_and_top_extends_stay_unreliable_or_covariant :: proc(t: ^testing.T) {
	// Guardrail: conditionals with `infer` params or `extends unknown`/`any` MUST NOT
	// falsely become strict Invariant (no `.Unreliable`) during the structural walk!
	sb, _ := strings.builder_make(0, 2048, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `
		type ExtractBox<T, U> = T extends { inner: infer V; tag: U } ? V : never;
		type AlwaysTrueExt<T> = T extends unknown ? T : never;
		interface WithInferExt<T, U> {
			x: ExtractBox<T, U>;
	`)
	for i in 0 ..< 50 {
		strings.write_string(&sb, "\t\t\tp")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": number;\n")
	}
	strings.write_string(&sb, `
		}
		interface WithTopExt<T> {
			x: AlwaysTrueExt<T>;
		}
		declare const _keep: [WithInferExt<unknown, string>, WithTopExt<string>];
		void _keep;
	`)

	res := _w6_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	_w6_expect_ok(t, &res, "task1d_infer_and_top_ext_ok")

	c := res.checker
	inf_v := get_type_param_variances(c, _w6_find_global_sym(c, "WithInferExt"))
	testing.expect_value(t, len(inf_v), 2)
	testing.expect(t, .Unreliable in inf_v[1], "infer-bearing conditional extends must stay .Unreliable")

	top_v := get_type_param_variances(c, _w6_find_global_sym(c, "WithTopExt"))
	testing.expect_value(t, len(top_v), 1)
	testing.expect_value(t, top_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
}

// =============================================================================
// Task 1a/1b/1c: Saturated Invariant Early-Exit, No False `hit_depth` Mention,
// and Bounded Polymorphic-`this` Fluent Builder Variance (Zero T3156 Blowup)
// =============================================================================

@(test)
test_w6_task1abc_fluent_builder_variance_no_t3156_and_no_false_hit_depth :: proc(t: ^testing.T) {
	sb, _ := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, `
		type Nest<T, D extends any[] = []> = D['length'] extends 18 ? T : { readonly inner: Nest<T, [0, ...D]> };
		type DeepCond<A, B> = A extends { readonly inner: any } ? B : B;
		type BuilderWithout<
			T extends { readonly _: { readonly a: any; readonly b: any } },
			TDynamic extends boolean,
			K extends string,
		> = TDynamic extends true ? T : Omit<T, K>;

		interface DeepUnrelated<A, B, C> {
			// A deeply nested conditional on A (depth > 16) that does NOT mention B or C.
			deep: DeepCond<Nest<A>, A>;
			b: B;
			c: (v: C) => void;
		}

		class FluentBuilder<P0, P1, P2, P3, P4, P5, TDynamic extends boolean = false, TExcl extends string = never> {
			declare readonly _: {
				readonly a: P0;
				readonly b: P1;
				readonly c: P2;
				readonly d: P3;
				readonly e: P4;
				readonly f: P5;
				readonly dyn: TDynamic;
				readonly excl: TExcl;
			};
			// Saturates P0 early via contravariant this / index key, then 30 fluent poly_this methods:
			consumeThis(cb: (self: this) => void): void { void cb; }
	`)
	for i in 0 ..< 30 {
		strings.write_string(&sb, "\t\t\tm")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "(x: P0, y: P1): BuilderWithout<this, TDynamic, 'm")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "'> { void x; void y; return null as any; }\n")
	}
	strings.write_string(&sb, `
		}

		function toAny<P0, P1, P2, P3, P4, P5>(
			b: FluentBuilder<P0, P1, P2, P3, P4, P5>,
		): FluentBuilder<any, any, any, any, any, any, any, any> {
			return b;
		}
		function widenDeepB(x: DeepUnrelated<string, 'hi', string>): DeepUnrelated<string, string, string> {
			return x;
		}
		void [toAny, widenDeepB];
	`)

	res := _w6_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	_w6_expect_ok(t, &res, "task1abc_fluent_builder_no_t3156")
	testing.expect_value(t, res.checker.instantiation_limit_hits, 0)

	c := res.checker
	// `DeepUnrelated<A, B, C>`: `hit_depth` on `Nest<A>` MUST NOT poison unrelated `B` (covariant) or `C` (contravariant)!
	dv := get_type_param_variances(c, _w6_find_global_sym(c, "DeepUnrelated"))
	testing.expect_value(t, len(dv), 3)
	testing.expect_value(t, dv[1], ct.Variance_Flags{.Covariant})
	testing.expect_value(t, dv[2], ct.Variance_Flags{.Contravariant})
}

// =============================================================================
// Task 2: Unilateral Deep-Nesting Cutoff in `_relate_objects`
// (`StateMachine.provide<...>()` expanding against stationary `AnyStateMachine`)
// =============================================================================

@(test)
test_w6_task2_unilateral_object_deep_nesting_cutoff :: proc(t: ^testing.T) {
	// 2a. Positive (`xstate/src/StateMachine.ts` shape):
	// Generic `StateMachine` expanding unilaterally via `provide<...>()` against stationary
	// `AnyStateMachine` terminates cleanly at depth 5 with 0 instantiation limit hits!
	{
		res := _w6_check(`
			interface Wrap<A, B> {
				readonly prev: A;
				readonly next: B;
			}
			interface StateMachine<TContext, TEvent, TProvided> {
				readonly context: TContext;
				readonly event: TEvent;
				provide<NewProvided>(
					impl: NewProvided,
				): StateMachine<Wrap<TContext, NewProvided>, TEvent, Wrap<TProvided, NewProvided>>;
			}
			interface AnyStateMachine {
				readonly context: any;
				readonly event: any;
				provide(impl: any): AnyStateMachine;
			}
			export function asAny<C, E, P>(m: StateMachine<C, E, P>): AnyStateMachine {
				return m;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task2_unilateral_state_machine_to_any_ok")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}

	// 2b. Negative soundness: incompatible concrete property MUST STILL be rejected!
	{
		res := _w6_check(`
			interface Wrap<A, B> {
				readonly prev: A;
				readonly next: B;
			}
			interface StateMachine<TContext, TProvided> {
				readonly context: TContext;
				provide<NewProvided>(
					impl: NewProvided,
				): StateMachine<Wrap<TContext, NewProvided>, Wrap<TProvided, NewProvided>>;
			}
			interface NumberStateMachine {
				readonly context: number;
				provide(impl: any): NumberStateMachine;
			}
			export function badMachine(m: StateMachine<string, unknown>): NumberStateMachine {
				return m;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2_incompatible_prop_still_rejected")
	}
}

// =============================================================================
// Task 3: Tightened Deferred `.Conditional`/`.Indexed_Access` Cutoffs &
// `infer_params` Target Stack Cap + Negative Deferred Caching
// =============================================================================

@(test)
test_w6_task3_deferred_cutoffs_and_negative_cache :: proc(t: ^testing.T) {
	// 3a. Negative deferred `(Assume<...>, Assume<...>)` pairs cache `.False` cleanly
	// and never blow up relation steps or hit instantiation limits.
	{
		res := _w6_check(`
			type Assume<T, U> = T extends U ? T : U;
			interface Box<T> { readonly v: T; }
			export function badAssume<A, B>(
				x: Assume<Box<A>, { readonly tag: 'a'; readonly v: A }>,
			): Assume<Box<B>, { readonly tag: 'b'; readonly v: B }> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_bad_assume_rejected")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}

	// 3b. Recursive deferred `.Conditional` + `.Indexed_Access` chain hits depth-6 cutoff cleanly
	// without hitting instantiation limits, while incompatible concrete targets are still rejected!
	{
		res := _w6_check(`
			type DeepCond<T> = T extends string ? { readonly next: DeepCond<T> } : { readonly next: number };
			export function checkDeep<T>(x: DeepCond<T>['next']): DeepCond<T>['next'] {
				return x;
			}
			export function badDeep<T>(x: DeepCond<T>['next']): string {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task3_bad_deep_ia_cond_rejected")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}

	// 3c. Non-recursive `infer` target (`kysely`/`radashi` shape) still succeeds under target_stack cap 4!
	{
		res := _w6_check(`
			interface Wrapper<O> { readonly _o: O; }
			type ExtractOut<N> = N extends Wrapper<infer O> ? (O extends object ? Record<string, any> : Record<string, any>) : Record<string, any>;
			export function okExtract<N>(r: { [k: string]: any }): ExtractOut<N> {
				return r;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task3_non_recursive_infer_target_still_ok")
		testing.expect_value(t, res.checker.instantiation_limit_hits, 0)
	}
}
