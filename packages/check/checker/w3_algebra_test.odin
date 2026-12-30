#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

@(private = "file")
_w3a_strict_cfg :: proc(no_unchecked_indexed_access: bool = false) -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	opts.no_unchecked_indexed_access = no_unchecked_indexed_access
	cfg.options = opts
	return cfg
}

@(private = "file")
_w3a_check :: proc(src: string, no_unchecked_indexed_access: bool = false) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w3a_strict_cfg(no_unchecked_indexed_access), context.allocator)
}

@(private = "file")
_w3a_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w3a_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

// =============================================================================
// Perf-1 + Perf-2: `_ext_has_strict_unit_subtype` O(1) unit pre-check &
// `c.active_cond_base` re-entrant cycle inheritance
// =============================================================================

@(test)
test_w3_perf1_perf2_cond_base_active_reentrancy :: proc(t: ^testing.T) {
	res := _w3a_check(`
		interface Table { readonly _: { name: string }; }
		interface Wrapper { getSQL(): string; }
		type ExtractName<T> = T extends Table ? T["_"]["name"] : T extends Wrapper ? string : never;
		type DeepRec<T> = T extends { next: infer N } ? DeepRec<N> : ExtractName<T>;
		type MutualA<T> = T extends { a: infer X } ? MutualB<X> : string;
		type MutualB<T> = T extends { b: infer Y } ? MutualA<Y> : { k: MutualA<T> }["k"];

		function f<T extends Table>(x: ExtractName<T>, y: MutualA<T>): string {
			const a: string = x;
			const b: string = y;
			return a + b;
		}
		void f;
	`)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "perf1_perf2_reentrant_cond_ia_cycles")
}

// =============================================================================
// Perf-6: `_is_instantiable_type` bitflag caching + fresh-object flag stripping
// =============================================================================

@(test)
test_w3_perf6_instantiable_flag_cache :: proc(t: ^testing.T) {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = `
		interface Box<T> { value: T; }
		type ConcreteBox = Box<number>;
		type GenericBox<T> = Box<T>;
		declare const cb: ConcreteBox;
		void cb;
	`}}
	roots := [1]string{"/app/main.ts"}
	res := check_memory_files(files[:], roots[:], _w3a_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "perf6_smoke")

	// Direct store/checker unit test for flag caching and make_object_type stripping.
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	tp_id, tp_err := ct.make_type_param(&c.store, name = intern_str(c, "T"))
	testing.expect_value(t, tp_err, nil)

	union_inst, _ := ct.make_union2(&c.store, ct.TYPE_STRING, tp_id)
	union_conc, _ := ct.make_union2(&c.store, ct.TYPE_STRING, ct.TYPE_NUMBER)

	testing.expect(t, _is_instantiable_type(c, union_inst), "string | T is instantiable")
	testing.expect(t, !_is_instantiable_type(c, union_conc), "string | number is not instantiable")

	h_inst := ct.store_header(&c.store, union_inst)
	h_conc := ct.store_header(&c.store, union_conc)
	testing.expect(t, h_inst != nil && (.Instantiable_Checked in h_inst.object_flags) && (.Is_Instantiable in h_inst.object_flags), "instantiable union cached")
	testing.expect(t, h_conc != nil && (.Instantiable_Checked in h_conc.object_flags) && (.Is_Instantiable not_in h_conc.object_flags), "concrete union cached")

	// Ensure `make_object_type` strips any copied Instantiable_Checked / Is_Instantiable flags.
	fresh_obj, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Instantiable_Checked, .Is_Instantiable})
	testing.expect_value(t, o_err, nil)
	h_fresh := ct.store_header(&c.store, fresh_obj)
	testing.expect(t, h_fresh != nil && (.Instantiable_Checked not_in h_fresh.object_flags) && (.Is_Instantiable not_in h_fresh.object_flags), "make_object_type strips cached instantiable bits")
}

// =============================================================================
// D-1: `never` is NOT a unit type in object intersection reduction
// =============================================================================

@(test)
test_w3_d1_object_intersection_never_not_unit :: proc(t: ^testing.T) {
	// Positive: intersecting `{ row: unknown; type: unknown } & { row: never }` must NOT collapse to `never`.
	{
		res := _w3a_check(`
			interface QueryHKT { readonly row: unknown; readonly type: unknown; }
			interface UpdateHKT { readonly excludedMethods: string; readonly _type: unknown; }
			type Kind<H extends QueryHKT> = (H & { readonly row: never })["type"];
			type Dynamic<H extends UpdateHKT> = (H & { readonly excludedMethods: never })["_type"];

			function f<H extends QueryHKT>(q: { execute: Kind<H> }): { execute: unknown } {
				return q;
			}
			function g<H extends UpdateHKT>(u: { run: Dynamic<H> }): { run: unknown } {
				return u;
			}
			// Non-never intersection should NOT allow assigning to never!
			type Concrete = { row: unknown; type: number } & { row: never };
			function readType(c: Concrete): number {
				return c.type;
			}
			void f; void g; void readType;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "d1_never_not_unit_positive")
	}

	// Soundness: genuine disjoint unit literals STILL collapse to `never`, while `{ row: never }` does NOT!
	{
		res := _w3a_check(`
			type Disjoint = { kind: "a"; v: number } & { kind: "b"; v: number };
			function okNever(d: Disjoint): never { return d; }

			type NonDisjoint = { row: string; v: number } & { row: never };
			function badNever(x: NonDisjoint): never { return x; }
			void okNever; void badNever;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) == 1, "only NonDisjoint -> never should error")
	}
}

// =============================================================================
// D-2 + X-7: Intersection indexed-access polymorphic `this` & unresolved IA filter
// =============================================================================

@(test)
test_w3_d2_x7_intersection_ia_polymorphic_this_and_filtering :: proc(t: ^testing.T) {
	// D-2: Full intersection receiver binds polymorphic `this` on `PQHKTBase`.
	{
		res := _w3a_check(`
			interface PQConfig { execute: unknown; iterator: unknown; }
			abstract class PQ<T extends PQConfig> {
				abstract execute(): Promise<T["execute"]>;
				abstract iterator(): T["iterator"];
			}
			interface PQHKTBase {
				readonly config: unknown;
				readonly type: PQ<this["config"] extends PQConfig ? this["config"] : never>;
			}
			type PQKind<K extends PQHKTBase, C extends PQConfig> = (K & { readonly config: C })["type"];

			function run<K extends PQHKTBase, R>(q: PQKind<K, { execute: R; iterator: never }>): Promise<R> {
				return q.execute();
			}
			function iter<K extends PQHKTBase, R>(q: PQKind<K, { execute: R; iterator: never }>): never {
				return q.iterator();
			}
			void run; void iter;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "d2_polymorphic_this_intersection_ia")
	}

	// X-7: Filter unresolved `.Indexed_Access` members on intersection base constraints.
	{
		res := _w3a_check(`
			type CtxCfg<C extends Record<string, any>> =
				string extends keyof C ? { context?: C } : { context: C };
			type Config<C extends Record<string, any>, S extends Record<string, unknown>> =
				{ id?: string; states: S } & CtxCfg<C>;
			function create<C extends Record<string, any>, S extends Record<string, unknown>>(
				config: Config<C, S>,
			): C {
				return config.context ?? ({} as C);
			}
			void create;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "x7_filter_unresolved_ia_member")
	}
}

// =============================================================================
// X-2 parts 1-2: Symmetric optional `| undefined` in conditional `infer` matching
// =============================================================================

@(test)
test_w3_x2_infer_optional_param_and_prop_symmetry :: proc(t: ^testing.T) {
	{
		res := _w3a_check(`
			interface Logic<S, E, I> {
				transition: (s: S, e: E) => [S, unknown[]];
				initialTransition: (i: I) => [S, unknown[]];
				start?: (s: S, options?: { restored: boolean }) => void;
				restoreSnapshot?: (p: unknown) => S;
			}
			interface AnyLogic {
				transition(s: any, e: any): [any, unknown[]];
				initialTransition(i: any): [any, unknown[]];
				start?(s: any, options?: { restored: boolean }): void;
				restoreSnapshot?(p: unknown): any;
			}
			type EventOf<T> = T extends Logic<infer _S, infer E, infer _I> ? E : never;
			type StepLogic<S, E, I> = Omit<Logic<S, E, I>, "transition"> & {
				transition: { (s: S, e: E): [S, unknown[]]; (s: S, e: E): S };
			};

			type E1 = EventOf<AnyLogic>;
			type E2 = EventOf<StepLogic<number, { type: "a" }, void>>;

			const ok1: E1 = { anything: 123 };
			const ok2: E2 = { type: "a" };
			const check2: { type: "a" } = ok2;
			void ok1; void check2;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "x2_optional_param_and_prop_symmetry_positive")
	}

	// Soundness: incompatible optional param type MUST still fail `infer` match!
	{
		res := _w3a_check(`
			interface Target<E> {
				run?: (x: E, opts?: { flag: boolean }) => void;
			}
			interface BadSource {
				run?(x: number, opts?: { flag: string }): void;
			}
			type ExtractE<T> = T extends Target<infer E> ? E : "no_match";
			const check: "no_match" = null as unknown as ExtractE<BadSource>;
			const bad: number = null as unknown as ExtractE<BadSource>;
			void check; void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) == 1, "mismatched optional param must yield no_match")
	}
}

// =============================================================================
// X-5: False-branch constraint narrowing accepts `.Substitution` & cycle narrows
// =============================================================================

@(test)
test_w3_x5_false_branch_substitution_and_cycle_narrowing :: proc(t: ^testing.T) {
	res := _w3a_check(`
		type StateValue = string | StateValueMap;
		interface StateValueMap { [key: string]: StateValue; }
		type StateValuePath<T extends StateValue> =
			T extends StateValueMap
				? {
					[K in keyof T & string]:
						| K
						| (NonNullable<T[K]> extends infer C extends StateValue
							? ` + "`${K}.${StateValuePath<C>}`" + `
							: never);
				}[keyof T & string]
				: T;

		type P = StateValuePath<{ idle: string; active: { running: string } }>;
		const p: P = "active.running";
		void p;
	`)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "x5_substitution_and_cycle_narrowing")
}

// =============================================================================
// P3: `keyof` emits number literal when `Prop_Flag.Numeric_Key` is set
// =============================================================================

@(test)
test_w3_p3_keyof_numeric_property_flag :: proc(t: ^testing.T) {
	res := _w3a_check(`const x = 1; void x;`)
	defer check_memory_result_destroy(&res)
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, o_err, nil)
	_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
		name    = intern_str(c, "0"),
		type_id = ct.TYPE_STRING,
		flags   = {.Numeric_Key},
	})
	_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
		name    = intern_str(c, "10"),
		type_id = ct.TYPE_STRING,
		flags   = {.Numeric_Key},
	})
	_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
		name    = intern_str(c, "a"),
		type_id = ct.TYPE_STRING,
		flags   = {},
	})

	keys_t := eval_keyof_type(c, obj_id)
	lit_0, _ := ct.make_number_literal(&c.store, 0)
	lit_10, _ := ct.make_number_literal(&c.store, 10)
	lit_a, _ := ct.make_string_literal(&c.store, intern_str(c, "a"), "a")
	lit_str0, _ := ct.make_string_literal(&c.store, intern_str(c, "0"), "0")

	testing.expect(t, is_type_assignable_to(c, lit_0, keys_t), "0 literal must be in keyof")
	testing.expect(t, is_type_assignable_to(c, lit_10, keys_t), "10 literal must be in keyof")
	testing.expect(t, is_type_assignable_to(c, lit_a, keys_t), "'a' literal must be in keyof")
	testing.expect(t, !is_type_assignable_to(c, lit_str0, keys_t), "'0' string literal must NOT be in keyof of numeric-key prop")
}

// =============================================================================
// P3-B: Concrete missing indexed access error recovery (`TYPE_ERROR`)
// =============================================================================

@(test)
test_w3_p3b_concrete_missing_indexed_access_recovery :: proc(t: ^testing.T) {
	res := _w3a_check(`
		interface Win { location: string; }
		interface Global { globalThis: Win; }
		declare const w: Win & Global;
		type Ext = (typeof w)["__NONEXISTENT__"];
		function f(ext: NonNullable<Ext>) {
			ext.connect();
		}
		function g() {
			let x: Ext | false;
			try { x = false; } catch {}
			if (!x) return;
			f(x);
		}
		void g;
	`)
	defer check_memory_result_destroy(&res)
	// Exactly 1 T3137 (`property_not_exist`) on `["__NONEXISTENT__"]`, with ZERO cascades
	// (`ext.connect()`, `used_before_assigned`, or T3132 `arg_not_assignable`)!
	testing.expect_value(t, _w3a_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	testing.expect_value(t, _w3a_count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 0)
	for d in res.diags.items {
		testing.expectf(t, d.tag != "used_before_assigned", "unexpected used_before_assigned cascade")
	}
}

// =============================================================================
// P3-G: Variadic generic tuple `[...T][0]` under `noUncheckedIndexedAccess`
// =============================================================================

@(test)
test_w3_p3g_variadic_generic_tuple_index_no_unchecked :: proc(t: ^testing.T) {
	// Positive: `[...TRouters][0]` is `TRouters[number]` (NO `| undefined`).
	{
		res := _w3a_check(`
			interface Cfg { $types: any; isDev: boolean; }
			interface Router { _def: { _config: Cfg }; }
			declare function make(cfg: Cfg): void;
			function merge<TRouters extends Router[]>(...list: [...TRouters]) {
				make({ ...list[0]?._def._config, isDev: true });
			}
			void merge;
		`, no_unchecked_indexed_access = true)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p3g_variadic_generic_tuple_no_unchecked")
	}

	// Soundness: concrete rest `[...Router[]][0]` STILL yields `Router | undefined` under `noUncheckedIndexedAccess`!
	{
		res := _w3a_check(`
			interface Router { id: string; }
			function f(...list: [...Router[]]): Router {
				return list[0];
			}
			void f;
		`, no_unchecked_indexed_access = true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "concrete rest tuple must still add undefined")
	}
}

// =============================================================================
// P3-H: Early definite-false conditional eval on anonymous generic objects
// =============================================================================

@(test)
test_w3_p3h_anon_generic_object_definite_false :: proc(t: ^testing.T) {
	// Positive: `Exclude<Res<T>, { status: 'return' }>` folds `{ status: 'yield'; value: T }`!
	{
		res := _w3a_check(`
			type Res<T> = { status: "yield"; value: T } | { status: "return"; value: void };
			function f<T>(r: Res<T>) {
				const buf: Array<Exclude<Res<T>, { status: "return" }>> = [];
				if (r.status === "yield") {
					buf.push(r);
				}
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p3h_anon_generic_object_exclude")
	}

	// Soundness: when discriminant itself is a generic type param `S`, must NOT fold to false!
	{
		res := _w3a_check(`
			type MaybeYield<S extends string, T> = Exclude<{ status: S; value: T }, { status: "return" }>;
			function f<S extends string, T>(x: { status: S; value: T }): MaybeYield<S, T> {
				return x;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "generic status must remain deferred")
	}
}

// =============================================================================
// P3-I: Preserve `keyof MappedWithAs` inside conditional/IA base constraint
// =============================================================================

@(test)
test_w3_p3i_keyof_mapped_with_as_preserved :: proc(t: ^testing.T) {
	res := _w3a_check(`
		type WithoutIndexSignature<TObj> = {
			[K in keyof TObj as string extends K ? never : number extends K ? never : K]: TObj[K];
		};
		type Inner<T extends object> = { [K in keyof T]: undefined extends T[K] ? never : K }[keyof T];
		type Test<T extends object> = Pick<WithoutIndexSignature<T>, Inner<WithoutIndexSignature<T>>>;
		declare const x: Test<{ a: number; b?: string; [k: string]: unknown }>;
		void x;
	`)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "p3i_pick_without_index_signature")
}

// =============================================================================
// P7: Mapped property lookup over instantiable `.Intersection`
// =============================================================================

@(test)
test_w3_p7_mapped_instantiable_intersection_prop_lookup :: proc(t: ^testing.T) {
	res := _w3a_check(`
		interface Base<F, D> {
			debugAll?: boolean;
			data: D;
			features: F;
		}
		type Cond<F> = [keyof F] extends [never] ? unknown : { extra?: string };
		type AllOpts<F, D> = Partial<Base<F, D> & Cond<F>>;

		function readOpts<F, D>(o: AllOpts<F, D>) {
			const d: D | undefined = o.data;
			const b: boolean | undefined = o.debugAll;
			void d; void b;
		}
		void readOpts;
	`)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "p7_partial_base_and_cond_intersection")
}

// =============================================================================
// P8d: Keep `T[never]` deferred when `T` is a `.Type_Parameter`
// =============================================================================

@(test)
test_w3_p8d_type_param_indexed_by_never_deferred :: proc(t: ^testing.T) {
	res := _w3a_check(`
		type IdxNever<T> = T[never];
		// Instantiating with any must yield any (NOT never)!
		const a: IdxNever<any> = 42;
		const aCheck: string = a;
		// Instantiating with a concrete object yields never.
		function fromObj(x: IdxNever<{ a: number }>): never { return x; }
		void aCheck; void fromObj;
	`)
	defer check_memory_result_destroy(&res)
	_w3a_expect_ok(t, &res, "p8d_type_param_never_deferred")

	// Direct check that `T[never]` stays `.Indexed_Access` (not collapsed to `never`).
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}
	tp_id, _ := ct.make_type_param(&c.store, name = intern_str(c, "T"))
	ia := eval_indexed_access_type(c, tp_id, ct.TYPE_NEVER)
	testing.expect_value(t, ct.store_kind(&c.store, ia), ct.Type_Kind.Indexed_Access)
	testing.expect_value(t, get_indexed_access_base_constraint(c, ia), ia)
}

// =============================================================================
// P9a/b: `any` in conditional base constraint, `[R][R extends unknown ? 0 : never]`,
// and recursive tail-conditional propagation through `Omit<M, keyof Rec> & Rec`
// =============================================================================

@(test)
test_w3_p9_any_branch_static_noinfer_and_tassign :: proc(t: ^testing.T) {
	// P9a + `[R][R extends unknown ? 0 : never]`
	{
		res := _w3a_check(`
			interface TSchema { kind: string; }
			interface TAny extends TSchema { kind: "Any"; }
			interface TNum extends TSchema { kind: "Number"; }
			type StaticType<T extends TSchema> =
				T extends TAny ? any :
				T extends TNum ? number :
				unknown;
			type StaticNoInfer<T> = [T][T extends unknown ? 0 : never];
			type StaticEncode<T extends TSchema> = StaticNoInfer<StaticType<T>>;

			declare function createVal<T extends TSchema>(schema: T): StaticEncode<T>;
			class Validator<T extends TSchema, Encode extends unknown = StaticEncode<T>> {
				constructor(private s: T) {}
				create(): Encode {
					return createVal(this.s);
				}
			}
			void Validator;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p9a_static_noinfer_with_any_branch")
	}

	// P9b: `TAssign<M, Rec[0]>` satisfies `TProperties` while unsound `Record<string, string>` -> `Record<string, number>` stays rejected!
	{
		res := _w3a_check(`
			interface TSchema { kind: string; }
			type TProperties = Record<PropertyKey, TSchema>;
			type ObjectLike = Record<PropertyKey, any>;
			type TAssign<
				Left extends ObjectLike,
				Right extends ObjectLike,
				Assigned extends ObjectLike = Omit<Left, keyof Right> & Right,
			> = { [Key in keyof Assigned]: Assigned[Key] } & {};

			type TPropsReduce<
				List extends TProperties[],
				Result extends [TProperties, TProperties] = [{}, {}],
			> = List extends [infer L extends TProperties, ...infer R extends TProperties[]]
				? TPropsReduce<R, [TAssign<Result[0], L>, Result[1]]>
				: { [Key in keyof Result]: Result[Key] };

			type ExpectProps<P extends TProperties> = P;
			type ModMap<Input extends [unknown, unknown]> =
				Input extends [infer M extends TProperties, infer List extends TProperties[]]
					? ExpectProps<TAssign<M, TPropsReduce<List>[0]>>
					: never;
			declare const m: ModMap<[{ a: TSchema }, [{ b: TSchema }]]>;
			void m;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p9b_tassign_with_recursive_tail_conditional")
	}

	// Soundness: `Omit<A, keyof B>` where `A extends Record<string, string>` MUST NOT satisfy `Record<string, number>`.
	{
		res := _w3a_check(`
			type ExpectNumRec<R extends Record<string, number>> = R;
			type Bad<A extends Record<string, string>, B extends Record<string, string>> =
				ExpectNumRec<Omit<A, keyof B>>;
			declare const bad: Bad<{ a: string }, { b: string }>;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT) >= 1, "Omit<Record<string, string>, keyof B> must not satisfy Record<string, number>")
	}
}

// =============================================================================
// P10: `Lowercase<any>` / `Uppercase<any>` stay `.String_Mapping` (not `any`)
// =============================================================================

@(test)
test_w3_p10_string_mapping_any_preserved :: proc(t: ^testing.T) {
	// Positive: `"abc"` -> `Lowercase<any>`, `Lowercase<any>` -> `string`.
	{
		res := _w3a_check(`
			type L = Lowercase<any>;
			type U = Uppercase<any>;
			const ok1: L = "abc";
			const ok2: U = "ABC";
			const ok3: string = ok1;
			const ok4: string = ok2;
			void ok3; void ok4;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p10_string_mapping_any_positive")
	}

	// Negative: `string` is NOT assignable to `Lowercase<any>` (matches `tsgo`, uses `@ts-expect-error`)!
	{
		res := _w3a_check(`
			type Kebab<S extends string> = string extends S ? string : Lowercase<any>;
			const impl = <S extends string>(data: S): Kebab<S> =>
				// @ts-expect-error
				data.toLowerCase();
			void impl;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p10_string_mapping_any_ts_expect_error_used")
	}
}

// =============================================================================
// P15a + P15d: Permissive definite-false with `infer` params + TS2589 on `any` overflow
// =============================================================================

@(test)
test_w3_p15a_p15d_infer_permissive_false_and_any_ts2589 :: proc(t: ^testing.T) {
	// P15a: `GuardType<(x: In) => boolean, In>` folds cleanly to `In`.
	{
		res := _w3a_check(`
			type GuardType<T, Fallback = never> = T extends (x: any, ...rest: any) => x is infer U ? U : Fallback;
			type Case<In, Out, When extends (x: In) => boolean = (x: In) => boolean> =
				readonly [when: When, then: (x: GuardType<When, In> & In) => Out];
			function run<In, Out>(data: In, c: Case<In, Out>): Out {
				const [when, then] = c;
				if (when(data)) {
					return then(data);
				}
				throw new Error("no match");
			}
			void run;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p15a_guard_type_non_predicate_folds")
	}

	// P15d: `any extends true ? [...TimesArray<T, 46, Iteration>, ...T[]] : ...` emits TS2589,
	// while coinductive `DeepPartial<any>` stays 0 errors!
	{
		res := _w3a_check(`
			type MAX_SIZE = 46;
			type AnyPred<A, B> = any;
			type TimesArray<
				T,
				N extends number,
				Iteration extends readonly unknown[] = [],
			> = number extends N
				? T[]
				: AnyPred<N, MAX_SIZE> extends true
					? [...TimesArray<T, MAX_SIZE, Iteration>, ...T[]]
					: N extends Iteration["length"]
						? []
						: [T, ...TimesArray<T, N, [unknown, ...Iteration]>];
			declare const x: TimesArray<number, 10>;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3a_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT) >= 1, "expected TS2589 on infinite any-guarded variadic tuple recursion")
	}
	{
		res := _w3a_check(`
			type BoxRec<T> = T extends object ? { inner?: BoxRec<T> } : T;
			type X = BoxRec<any>;
			const ok: X = { inner: {} };
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_w3a_expect_ok(t, &res, "p15d_coinductive_object_any_no_false_ts2589")
	}
}
