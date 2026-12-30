#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w7_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w7_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w7_expect_has_error :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			errs += 1
		}
	}
	if errs == 0 {
		log.errorf("[%s] expected at least 1 error diagnostic, got 0", label)
	}
	testing.expect(t, errs > 0, label)
}

@(private = "file")
_w7_expect_no_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			log.errorf(
				"[%s] unexpected diag code=%d tag=%s exp=%q found=%q hint=%q",
				label,
				int(d.code),
				d.tag,
				d.expected,
				d.found,
				d.hint,
			)
			testing.expect(t, false, label)
			return
		}
	}
}

@(private = "file", require_results)
_w7_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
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
// Task 1: `_bump_instantiation_budget` increments `instantiation_limit_hits` on
// every `return false` path so aborted evaluations never poison steady caches.
// =============================================================================

@(test)
test_w7_bump_instantiation_budget_marks_limit_hits :: proc(t: ^testing.T) {
	res := _w7_check(`
		type Cond<T extends string | number> = T extends string ? 1 : 2;
		declare const x: Cond<string>;
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7_budget_init")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	// 1. Per-check instantiation count budget hit.
	saved_ic := c.instantiation_count
	saved_fic := c.file_instantiation_count
	saved_hits := c.instantiation_limit_hits
	saved_aborted := c.file_aborted
	saved_oom := c.oom

	c.instantiation_count = INSTANTIATION_COUNT_BUDGET
	c.file_instantiation_count = 0
	hits_before := c.instantiation_limit_hits
	testing.expect(t, !_bump_instantiation_budget(c), "must fail when instantiation_count exceeds budget")
	testing.expect(t, c.instantiation_limit_hits > hits_before, "instantiation_limit_hits must increment on instantiation budget failure")
	testing.expect(t, !_can_steady_cache(c, hits_before), "_can_steady_cache must reject caching after budget failure")

	// 2. Per-file instantiation budget hit.
	c.instantiation_count = 0
	c.file_instantiation_count = FILE_INSTANTIATION_BUDGET
	c.file_aborted = false
	hits_before = c.instantiation_limit_hits
	testing.expect(t, !_bump_instantiation_budget(c), "must fail when file_instantiation_count exceeds budget")
	testing.expect(t, c.instantiation_limit_hits > hits_before, "instantiation_limit_hits must increment on file budget failure")
	testing.expect(t, c.file_aborted, "file_aborted should be set")

	// 3. Already-aborted / OOM early exit.
	hits_before = c.instantiation_limit_hits
	testing.expect(t, !_bump_instantiation_budget(c), "must fail when file_aborted is true")
	testing.expect(t, c.instantiation_limit_hits > hits_before, "instantiation_limit_hits must increment on aborted early exit")

	c.file_aborted = false
	c.oom = true
	hits_before = c.instantiation_limit_hits
	testing.expect(t, !_bump_instantiation_budget(c), "must fail when oom is true")
	testing.expect(t, c.instantiation_limit_hits > hits_before, "instantiation_limit_hits must increment on oom early exit")

	// Restore checker state.
	c.instantiation_count = saved_ic
	c.file_instantiation_count = saved_fic
	c.instantiation_limit_hits = saved_hits
	c.file_aborted = saved_aborted
	c.oom = saved_oom
}

// =============================================================================
// Task 2: O(1) Array / ReadonlyArray indexing resolves BEFORE the
// `resolving_type_alias_depth > 0` deferral (`xstate/graph` gap 2a).
// =============================================================================

@(test)
test_w7_array_indexing_resolves_inside_type_alias :: proc(t: ^testing.T) {
	res := _w7_check(`
		type ElemOf<T> = T[][number];
		type ReadonlyElemOf<T> = (readonly T[])[number];
		type ArrayLen<T> = T[]["length"];
		type Step<T> = { item: ElemOf<T>; roItem: ReadonlyElemOf<T>; len: ArrayLen<T> };

		function check<T>(v: T, s: Step<T>): T {
			const a: ElemOf<T> = v;
			const b: ReadonlyElemOf<T> = v;
			const c: T = s.item;
			const d: T = s.roItem;
			const n: number = s.len;
			void a; void b; void c; void n;
			return d;
		}
		void check;
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7_array_indexing_in_alias")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Directly verify `eval_indexed_access_type` resolves `Array<T>[number]` -> `T`
	// even while `resolving_type_alias_depth > 0` (before `Array<T>` members are resolved).
	tp, _ := ct.make_type_param(&c.store)
	arr_t := make_array_type(c, tp, false)
	ro_arr_t := make_array_type(c, tp, true)

	saved_depth := c.resolving_type_alias_depth
	c.resolving_type_alias_depth = 1
	defer c.resolving_type_alias_depth = saved_depth

	testing.expect_value(t, eval_indexed_access_type(c, arr_t, ct.TYPE_NUMBER), tp)
	testing.expect_value(t, eval_indexed_access_type(c, ro_arr_t, ct.TYPE_NUMBER), tp)
	len_lit, _ := ct.make_string_literal(&c.store, c.atom_length, "length")
	testing.expect_value(t, eval_indexed_access_type(c, arr_t, len_lit), ct.TYPE_NUMBER)
}

// =============================================================================
// Task 3: `Exclude<T, T>` yields `never` for unconstrained `T` while keeping
// `Exclude<T, U>`, `Exclude<T, string>`, and `valibot/omit.ts:478` sound.
// =============================================================================

@(test)
test_w7_exclude_unconstrained_self_yields_never_and_keeps_soundness :: proc(t: ^testing.T) {
	// Positive: `Exclude<T, T>` for unconstrained `T` is assignable to `never` and `string`.
	res_ok := _w7_check(`
		type MyExclude<T, U> = T extends U ? never : T;
		function acceptNever<T>(x: MyExclude<T, T>): never {
			const s: string = x;
			void s;
			return x;
		}
		void acceptNever;
	`)
	defer check_memory_result_destroy(&res_ok)
	_w7_expect_ok(t, &res_ok, "w7_exclude_t_t_unconstrained")

	// Negative / soundness: `Exclude<T, U>` for unconstrained `T, U` MUST NOT collapse to `never`.
	res_tu := _w7_check(`
		type MyExclude<T, U> = T extends U ? never : T;
		function badExcludeTU<T, U>(x: MyExclude<T, U>): never {
			return x;
		}
		void badExcludeTU;
	`)
	defer check_memory_result_destroy(&res_tu)
	_w7_expect_has_error(t, &res_tu, "w7_exclude_t_u_must_not_be_never")

	// Negative / soundness: `Exclude<T, string>` for unconstrained `T` MUST NOT collapse to `never`.
	res_str := _w7_check(`
		type MyExclude<T, U> = T extends U ? never : T;
		function badExcludeStr<T>(x: MyExclude<T, string>): never {
			return x;
		}
		void badExcludeStr;
	`)
	defer check_memory_result_destroy(&res_str)
	_w7_expect_has_error(t, &res_str, "w7_exclude_t_string_must_not_be_never")

	// Negative / soundness (`valibot/omit.ts:478`): `Omit<TSchema['entries'], TKeys[number]>`
	// MUST NOT collapse `Exclude<keyof TSchema['entries'], TKeys[number]>` to `never`.
	res_valibot := _w7_check(`
		interface ObjectSchema<TEntries extends Record<string, any>> {
			entries: TEntries;
		}
		export function badOmit<
			const TSchema extends ObjectSchema<Record<string, any>>,
			const TKeys extends readonly (keyof TSchema['entries'])[],
		>(schema: TSchema, _keys: TKeys): Omit<TSchema['entries'], TKeys[number]> {
			return { ...schema.entries };
		}
	`)
	defer check_memory_result_destroy(&res_valibot)
	_w7_expect_has_error(t, &res_valibot, "w7_valibot_omit_soundness")
}

// =============================================================================
// Task 4a: Gap 2b — one-step `substitute_indexed_mapped_type` relates
// `{ [P in K]: F<P> }[I]` directly against `F<I>` even when `base_ia` widens `F<I>`.
// =============================================================================

@(test)
test_w7_gap2b_indexed_mapped_one_step_substitution :: proc(t: ^testing.T) {
	res_ok := _w7_check(`
		type Payload<K extends string> = K extends "a"
			? { type: "a"; count: number }
			: { type: K; raw: string };

		type MappedPayloads<Keys extends string> = {
			[K in Keys]: Payload<K>;
		};

		function forward<Keys extends string, K extends Keys>(
			map: MappedPayloads<Keys>,
			key: K,
		): Payload<K> {
			return map[key];
		}
		void forward;
	`)
	defer check_memory_result_destroy(&res_ok)
	_w7_expect_ok(t, &res_ok, "w7_gap2b_mapped_indexed_one_step")

	// Negative: incompatible target template must still be rejected.
	res_bad := _w7_check(`
		type Payload<K extends string> = K extends "a"
			? { type: "a"; count: number }
			: { type: K; raw: string };

		type MappedPayloads<Keys extends string> = {
			[K in Keys]: Payload<K>;
		};

		function badForward<Keys extends string, K extends Keys>(
			map: MappedPayloads<Keys>,
			key: K,
		): { unrelated: boolean } {
			return map[key];
		}
		void badForward;
	`)
	defer check_memory_result_destroy(&res_bad)
	_w7_expect_has_error(t, &res_bad, "w7_gap2b_mapped_indexed_incompatible_must_error")
}

// =============================================================================
// Task 4b: Gap 2c — `skipFalse` for non-distributive `target` conditionals
// (`[Exclude<T, T>] extends [never] ? X : Y` and `[T] extends [unknown] ? X : Y`).
// =============================================================================

@(test)
test_w7_gap2c_non_distributive_target_conditional_skip_false :: proc(t: ^testing.T) {
	// Positive 1: `[Exclude<T, T>] extends [never]` -> unreachable false branch skipped.
	res_never := _w7_check(`
		type MyExclude<T, U> = T extends U ? never : T;
		type PickWhenEmpty<T> = [MyExclude<T, T>] extends [never] ? { ok: true } : { unreachable: number };

		function f<T>(v: { ok: true }): PickWhenEmpty<T> {
			return v;
		}
		void f;
	`)
	defer check_memory_result_destroy(&res_never)
	_w7_expect_ok(t, &res_never, "w7_gap2c_skip_false_tuple_never")

	// Positive 2: non-distributive `extends unknown` -> unreachable false branch skipped.
	res_unk := _w7_check(`
		type Wrap<T> = { v: T };
		type AlwaysTrue<T> = Wrap<T> extends unknown ? { ok: true } : { unreachable: number };

		function g<T>(v: { ok: true }): AlwaysTrue<T> {
			return v;
		}
		void g;
	`)
	defer check_memory_result_destroy(&res_unk)
	_w7_expect_ok(t, &res_unk, "w7_gap2c_skip_false_unknown")

	// Negative / soundness: `[T] extends [never]` for unconstrained `T` MUST NOT skip false branch!
	res_bad := _w7_check(`
		type MaybeNever<T> = [T] extends [never] ? { ok: true } : { other: number };

		function h<T>(v: { ok: true }): MaybeNever<T> {
			return v;
		}
		void h;
	`)
	defer check_memory_result_destroy(&res_bad)
	_w7_expect_has_error(t, &res_bad, "w7_gap2c_unconstrained_tp_must_not_skip_false")
}

// =============================================================================
// Task 4c: Mapped nesting depth-6 unilateral cutoff prevents runaway recursion
// on self-referential generic mapped types.
// =============================================================================

@(test)
test_w7_mapped_nesting_depth_cutoff :: proc(t: ^testing.T) {
	res := _w7_check(`
		type DeepMap<T> = {
			[K in keyof T]: {
				self: DeepMap<T>;
				nested: DeepMap<{ inner: T[K] }>;
			};
		};

		function relateDeep<A, B extends A>(a: DeepMap<A>, b: DeepMap<B>): void {
			const x: DeepMap<A> = b;
			void a;
			void x;
		}
		void relateDeep;
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_no_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "w7_mapped_nesting_no_complexity_limit")
}

// =============================================================================
// Task 5a: Non-array rest param mentioning `target_tp` marks variance `.Unreliable`
// (`zod-v4` `2x T3175` fix), while plain array rest param stays strictly Contravariant.
// =============================================================================

@(test)
test_w7_variance_non_array_rest_param_unreliable :: proc(t: ^testing.T) {
	res := _w7_check(`
		interface ZodLikeFn<T> {
			call(...args: T extends void ? [] : [input: T]): void;
		}
		interface PlainRestFn<T> {
			call(...args: T[]): void;
		}

		// Structurally compatible instantiations of non-array rest param interface
		// must fall back structurally when variance is unreliable (zero false T3175!).
		declare let fnVoid: ZodLikeFn<void>;
		declare let fnNever: ZodLikeFn<never>;
		// (...args: []) => void is assignable to (...args: [input: never]) => void
		// because a 0-arg function is assignable to any 1-arg function!
		fnNever = fnVoid;
		void fnNever;
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7_non_array_rest_param_structural_fallback")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	zod_sym := _w7_find_global_sym(c, "ZodLikeFn")
	testing.expect(t, zod_sym != binder.SYMBOL_ID_NONE, "ZodLikeFn symbol should exist")
	if zod_sym != binder.SYMBOL_ID_NONE {
		vs := get_type_param_variances(c, zod_sym)
		testing.expect(t, len(vs) == 1, "ZodLikeFn should have 1 type param")
		if len(vs) == 1 {
			testing.expect(t, .Unreliable in vs[0], "non-array rest param mentioning T must set .Unreliable")
		}
	}

	plain_sym := _w7_find_global_sym(c, "PlainRestFn")
	testing.expect(t, plain_sym != binder.SYMBOL_ID_NONE, "PlainRestFn symbol should exist")
	if plain_sym != binder.SYMBOL_ID_NONE {
		vs := get_type_param_variances(c, plain_sym)
		testing.expect(t, len(vs) == 1, "PlainRestFn should have 1 type param")
		if len(vs) == 1 {
			testing.expect(t, .Unreliable not_in vs[0], "plain T[] rest param must NOT set .Unreliable")
		}
	}
}

// =============================================================================
// Task 5b: Root `_get_type_param_variances_ex` isolates `c.diags` and
// `c.relater.relation_count` across variance measurement.
// =============================================================================

@(test)
test_w7_variance_root_isolates_diags_and_relation_count :: proc(t: ^testing.T) {
	res := _w7_check(`
		interface Box<T> {
			readonly value: T;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7_variance_isolation_init")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	box_sym := _w7_find_global_sym(c, "Box")
	testing.expect(t, box_sym != binder.SYMBOL_ID_NONE, "Box symbol should exist")
	if box_sym == binder.SYMBOL_ID_NONE {
		return
	}

	diags_before := c.diags
	c.relater.relation_count = 777
	vs, _ := _get_type_param_variances_ex(c, box_sym)
	testing.expect_value(t, len(vs), 1)
	if len(vs) == 1 {
		testing.expect_value(t, vs[0], ct.Variance_Flags{.Covariant})
	}
	testing.expect_value(t, c.relater.relation_count, 777)
	testing.expect(t, c.diags == diags_before, "c.diags must be restored on exit")
}

// =============================================================================
// Task 5c: `_tp_under_mapper_mentions_target_tp` walks `.Simple`/`.Array`/
// `.Merged`/`.Composite` mappers read-only with ZERO `instantiate_type` calls.
// =============================================================================

@(test)
test_w7_tp_under_mapper_mentions_zero_instantiations :: proc(t: ^testing.T) {
	res := _w7_check(`
		interface Wrapper<X> {
			readonly x: X;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7_mapper_walk_init")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	wrap_sym := _w7_find_global_sym(c, "Wrapper")
	testing.expect(t, wrap_sym != binder.SYMBOL_ID_NONE, "Wrapper symbol should exist")
	if wrap_sym == binder.SYMBOL_ID_NONE {
		return
	}
	wrap_decl := get_declared_type_of_symbol(c, wrap_sym)

	tp_t, _ := ct.make_type_param(&c.store)
	tp_u, _ := ct.make_type_param(&c.store)
	tp_target, _ := ct.make_type_param(&c.store)

	// Build `Wrapper<U>` and `Wrapper<target>` ahead of time.
	wrap_u, _ := ct.make_type_reference(&c.store, wrap_decl, []ct.Type_Id{tp_u})
	wrap_target, _ := ct.make_type_reference(&c.store, wrap_decl, []ct.Type_Id{tp_target})

	// 1. Simple mapper: `T -> Wrapper<target>` mentions `target`; `target -> string` shadows `target`.
	m_simple_hit, _ := ct.make_simple_mapper(&c.store, tp_t, wrap_target)
	m_simple_shadow, _ := ct.make_simple_mapper(&c.store, tp_target, ct.TYPE_STRING)
	m_simple_unrelated, _ := ct.make_simple_mapper(&c.store, tp_u, ct.TYPE_NUMBER)

	// 2. Array mapper: `[T, U] -> [number, Wrapper<target>]`.
	m_arr, _ := ct.make_array_mapper(&c.store, []ct.Type_Id{tp_t, tp_u}, []ct.Type_Id{ct.TYPE_NUMBER, wrap_target})

	// 3. Composite mapper: `T -> Wrapper<U>` followed by `U -> target` (chaining MUST see `target`).
	m_t_to_wrap_u, _ := ct.make_simple_mapper(&c.store, tp_t, wrap_u)
	m_u_to_target, _ := ct.make_simple_mapper(&c.store, tp_u, tp_target)
	m_comp_hit, _ := ct.combine_mappers(&c.store, m_t_to_wrap_u, m_u_to_target)

	// 4. Composite shadowing: `target -> target` followed by `target -> string` (MUST NOT mention `target`).
	m_shadow_id, _ := ct.make_shadow_simple_mapper(&c.store, tp_target, tp_target)
	m_comp_shadow, _ := ct.combine_mappers(&c.store, m_shadow_id, m_simple_shadow)

	// 5. Merged mapper: `T -> U` merged with `U -> target` (Merged does NOT chain `m2` onto `m1`!).
	m_t_to_u, _ := ct.make_simple_mapper(&c.store, tp_t, tp_u)
	m_merged_no_chain, _ := ct.merge_mappers(&c.store, m_t_to_u, m_u_to_target)

	// Snapshot instantiation count & type store count — ALL checks below must do ZERO instantiations!
	inst_before := c.instantiation_count
	types_before := ct.store_type_count(&c.store)

	m1, b1 := _tp_under_mapper_mentions_target_tp(c, tp_t, tp_target, m_simple_hit, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, m1 && b1, "Simple(T -> Wrapper<target>) binds T and mentions target")

	m2, b2 := _tp_under_mapper_mentions_target_tp(c, tp_target, tp_target, m_simple_shadow, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !m2 && b2, "Simple(target -> string) binds and shadows target")

	m3, b3 := _tp_under_mapper_mentions_target_tp(c, tp_target, tp_target, m_simple_unrelated, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !m3 && !b3, "Unbound target reports bound=false so caller preserves target")

	m4, b4 := _tp_under_mapper_mentions_target_tp(c, tp_t, tp_target, m_arr, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !m4 && b4, "Array[T -> number] binds T and does not mention target")

	m5, b5 := _tp_under_mapper_mentions_target_tp(c, tp_u, tp_target, m_arr, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, m5 && b5, "Array[U -> Wrapper<target>] binds U and mentions target")

	m6, b6 := _tp_under_mapper_mentions_target_tp(c, tp_t, tp_target, m_comp_hit, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, m6 && b6, "Composite(T -> Wrapper<U>, U -> target) binds T and mentions target")

	m7, b7 := _tp_under_mapper_mentions_target_tp(c, tp_target, tp_target, m_comp_shadow, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !m7 && b7, "Composite(target -> target, target -> string) binds and shadows target")

	m8, b8 := _tp_under_mapper_mentions_target_tp(c, tp_t, tp_target, m_merged_no_chain, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !m8 && b8, "Merged(T -> U, U -> target) must NOT chain m2 onto T's output U")

	m9, b9 := _tp_under_mapper_mentions_target_tp(c, tp_u, tp_target, m_merged_no_chain, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, m9 && b9, "Merged(T -> U, U -> target) maps U to target")

	testing.expect_value(t, c.instantiation_count, inst_before)
	testing.expect_value(t, ct.store_type_count(&c.store), types_before)
}

// =============================================================================
// W7b: Polymorphic-`this` indexed access inside a deferred `infer` conditional
// (e.g. `ReturnType<this['prepare']>` on Drizzle `SingleStoreUpdateBase`) must
// substitute `this -> root_obj` so the conditional evaluates cleanly without
// poisoning variance with `.Unreliable` and suppressing `T3149` (`TS2416`).
// =============================================================================

@(test)
test_w7b_poly_this_return_type_conditional_preserves_reliable_variance :: proc(t: ^testing.T) {
	res := _w7_check(`
		type Assume<T, U> = T extends U ? T : U;
		type MyReturnType<T extends (...args: any) => any> = T extends (...args: any) => infer R ? R : any;

		interface ResultHKT {
			readonly type: unknown;
		}
		interface DriverResultHKT extends ResultHKT {
			readonly type: string[];
		}

		interface PreparedConfig {
			execute: unknown;
		}
		interface PreparedHKT {
			readonly config: unknown;
			readonly type: unknown;
		}
		class Prepared<C extends PreparedConfig> {
			execute(): C['execute'] {
				return null as any;
			}
		}
		interface DriverPreparedHKT extends PreparedHKT {
			readonly type: Prepared<Assume<this['config'], PreparedConfig>>;
		}

		type ResultKind<TKind extends ResultHKT, TRow> = (TKind & { readonly row: TRow })['type'];

		type PreparedKind<TKind extends PreparedHKT, TConfig extends PreparedConfig> =
			Assume<(TKind & { readonly config: TConfig })['type'], Prepared<TConfig>>;

		type UpdatePrepare<T extends { readonly _: { readonly result: ResultHKT; readonly prepared: PreparedHKT } }> = PreparedKind<
			T['_']['prepared'],
			PreparedConfig & { execute: ResultKind<T['_']['result'], never> }
		>;

		interface UpdateBase<TResult extends ResultHKT, TPrepared extends PreparedHKT> {
			readonly _: {
				readonly result: TResult;
				readonly prepared: TPrepared;
			};
		}

		class UpdateBase<TResult extends ResultHKT, TPrepared extends PreparedHKT> {
			execute: MyReturnType<this['prepare']>['execute'] = () => {
				return this.prepare().execute();
			};

			prepare(): UpdatePrepare<this> {
				return null as any;
			}
		}

		class Tx<TResult extends ResultHKT, TPrepared extends PreparedHKT> {
			update(): UpdateBase<TResult, TPrepared> {
				return null as any;
			}
		}

		class DriverTx extends Tx<DriverResultHKT, DriverPreparedHKT> {}

		abstract class Session<TResult extends ResultHKT, TPrepared extends PreparedHKT> {
			abstract transaction<T>(cb: (tx: Tx<TResult, TPrepared>) => T): T;
		}

		// Bad override: base Session uses ResultHKT while DriverTx uses DriverResultHKT.
		class BadDriverSession extends Session<ResultHKT, DriverPreparedHKT> {
			override transaction<T>(cb: (tx: DriverTx) => T): T {
				return null as any;
			}
		}

		// Good override: matching DriverResultHKT.
		class GoodDriverSession extends Session<DriverResultHKT, DriverPreparedHKT> {
			override transaction<T>(cb: (tx: DriverTx) => T): T {
				return null as any;
			}
		}
	`)
	defer check_memory_result_destroy(&res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	upd_sym := _w7_find_global_sym(c, "UpdateBase")
	tx_sym := _w7_find_global_sym(c, "Tx")
	testing.expect(t, upd_sym != binder.SYMBOL_ID_NONE, "UpdateBase symbol should exist")
	testing.expect(t, tx_sym != binder.SYMBOL_ID_NONE, "Tx symbol should exist")
	if upd_sym != binder.SYMBOL_ID_NONE {
		vs, _ := _get_type_param_variances_ex(c, upd_sym)
		testing.expect(t, len(vs) == 2, "UpdateBase should have 2 variance entries")
		if len(vs) >= 1 {
			testing.expect(t, .Covariant in vs[0] && .Contravariant in vs[0], "UpdateBase<TResult> must be invariant")
			testing.expect(t, .Unreliable not_in vs[0], "UpdateBase<TResult> must stay reliable (no spurious .Unreliable from ReturnType<this['prepare']>)")
		}
	}
	if tx_sym != binder.SYMBOL_ID_NONE {
		vs, _ := _get_type_param_variances_ex(c, tx_sym)
		testing.expect(t, len(vs) == 2, "Tx should have 2 variance entries")
		if len(vs) >= 1 {
			testing.expect(t, .Covariant in vs[0] && .Contravariant in vs[0], "Tx<TResult> must be invariant")
			testing.expect(t, .Unreliable not_in vs[0], "Tx<TResult> must stay reliable")
		}
	}

	// Exactly 1 error: BadDriverSession.transaction T3149 (TS2416); GoodDriverSession has 0 errors.
	override_errs := 0
	total_errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			total_errs += 1
			if d.code == diag.DIAG_T_CLASS_IMPLEMENTS && d.tag == "incompatible_override" {
				override_errs += 1
			} else {
				log.errorf("[w7b_poly_this] unexpected diag code=%d tag=%s exp=%q found=%q", int(d.code), d.tag, d.expected, d.found)
			}
		}
	}
	testing.expect_value(t, override_errs, 1)
	testing.expect_value(t, total_errs, 1)
}

@(test)
test_w7b_mentions_target_tp_composes_conditional_and_mapped_mappers :: proc(t: ^testing.T) {
	res := _w7_check(`
		type Cond<P> = P extends string ? P : never;
		type Mapped<P> = { [K in keyof P]: P[K] };
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "w7b_compose_init")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	tp_p, _ := ct.make_type_param(&c.store)
	tp_u, _ := ct.make_type_param(&c.store)
	tp_target, _ := ct.make_type_param(&c.store)

	// Build deferred Conditional `P extends string ? P : never` with inner mapper `P -> U`.
	m_p_to_u, _ := ct.make_simple_mapper(&c.store, tp_p, tp_u)
	m_u_to_target, _ := ct.make_simple_mapper(&c.store, tp_u, tp_target)
	m_p_to_target, _ := ct.make_simple_mapper(&c.store, tp_p, tp_target)
	m_target_to_str, _ := ct.make_simple_mapper(&c.store, tp_target, ct.TYPE_STRING)

	cond_chain, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		check_type   = tp_p,
		extends_type = ct.TYPE_STRING,
		true_type    = tp_p,
		false_type   = ct.TYPE_NEVER,
		mapper       = m_p_to_u,
	})
	cond_shadow, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		check_type   = tp_p,
		extends_type = ct.TYPE_STRING,
		true_type    = tp_p,
		false_type   = ct.TYPE_NEVER,
		mapper       = m_p_to_target,
	})

	mapped_chain, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		type_param      = tp_p,
		constraint_type = tp_p,
		template_type   = tp_p,
		mapper          = m_p_to_u,
	})
	mapped_shadow, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		type_param      = tp_p,
		constraint_type = tp_p,
		template_type   = tp_p,
		mapper          = m_p_to_target,
	})

	tp_x, _ := ct.make_type_param(&c.store)
	m_x_to_cond_chain, _ := ct.make_simple_mapper(&c.store, tp_x, cond_chain)
	m_x_to_mapped_chain, _ := ct.make_simple_mapper(&c.store, tp_x, mapped_chain)
	m_x_to_cond_shadow, _ := ct.make_simple_mapper(&c.store, tp_x, cond_shadow)
	m_x_to_mapped_shadow, _ := ct.make_simple_mapper(&c.store, tp_x, mapped_shadow)

	m_comp_cond_chain, _ := ct.combine_mappers(&c.store, m_x_to_cond_chain, m_u_to_target)
	m_comp_mapped_chain, _ := ct.combine_mappers(&c.store, m_x_to_mapped_chain, m_u_to_target)
	m_comp_cond_shadow, _ := ct.combine_mappers(&c.store, m_x_to_cond_shadow, m_target_to_str)
	m_comp_mapped_shadow, _ := ct.combine_mappers(&c.store, m_x_to_mapped_shadow, m_target_to_str)

	// Chaining inner `P -> U` with outer `U -> target` MUST report true (not drop inner mapper!).
	mc1, bc1 := _tp_under_mapper_mentions_target_tp(c, tp_x, tp_target, m_comp_cond_chain, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, mc1 && bc1, "Conditional(inner P->U) under outer (U->target) must mention target")

	mm1, bm1 := _tp_under_mapper_mentions_target_tp(c, tp_x, tp_target, m_comp_mapped_chain, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, mm1 && bm1, "Mapped(inner P->U) under outer (U->target) must mention target")

	// Shadowing inner `P -> target` with outer `target -> string` MUST report false.
	mc2, bc2 := _tp_under_mapper_mentions_target_tp(c, tp_x, tp_target, m_comp_cond_shadow, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !mc2 && bc2, "Conditional(inner P->target) under outer (target->string) must be shadowed")

	mm2, bm2 := _tp_under_mapper_mentions_target_tp(c, tp_x, tp_target, m_comp_mapped_shadow, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, nil)
	testing.expect(t, !mm2 && bm2, "Mapped(inner P->target) under outer (target->string) must be shadowed")
}
