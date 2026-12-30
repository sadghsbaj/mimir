#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_w2_strict_cfg :: proc() -> program.Load_Config {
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
_w2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w2_strict_cfg(), context.allocator)
}

@(private = "file")
_w2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	if !_w2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, _w2_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_w2_lookup_global_type :: proc(c: ^Checker, name: string) -> ct.Type_Id {
	if c == nil || c.pb == nil {
		return ct.TYPE_NONE
	}
	atom, ok := lookup_pb_atom(c, name)
	if !ok {
		return ct.TYPE_NONE
	}
	sid, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom)
	if !found || sid == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	return get_declared_type_of_symbol(c, sid)
}

// =============================================================================
// 1. Red-Team M8: Branded vs Empty-Object Intersection Mapped Keys
// =============================================================================

@(test)
test_w2_m8_mapped_key_index_signature_soundness :: proc(t: ^testing.T) {
	// Positive: `string & {}` and `string & NonNullable<unknown>` produce `{ [key: string]: number }`,
	// while branded `string & { a: number }` accepts `{}` and branded indexing `m[bk]`.
	{
		res := _w2_check(`
			type OpenStr = { [K in string & {}]: number };
			type OpenNN = { [K in string & NonNullable<unknown>]: number };
			const a: OpenStr = { foo: 1, bar: 2 };
			const b: OpenNN = { baz: 3 };
			const v1: number = a["anything"];
			const v2: number = b["anything"];

			type BrandedKey = string & { a: number };
			type BrandedMap = { [K in BrandedKey]: number };
			declare const bk: BrandedKey;
			const empty: BrandedMap = {};
			const v3: number = empty[bk];
			void v1; void v2; void v3;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m8_empty_and_branded_positive")
	}

	// Negative 1 (M8 soundness): `{ [K in string & { a: number }]: number }` MUST reject `{ foo: 1 }`!
	{
		res := _w2_check(`
			type BrandedMap = { [K in string & { a: number }]: number };
			const bad: BrandedMap = { foo: 1 };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY, "m8_branded_rejects_foo_literal")
	}

	// Negative 2 (M8 soundness): plain string key MUST NOT index `{ [K in string & { a: number }]: number }`!
	{
		res := _w2_check(`
			type BrandedMap = { [K in string & { a: number }]: number };
			declare const m: BrandedMap;
			const bad = m["plain"];
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "m8_branded_rejects_plain_index")
	}

	// Negative 3 (M8 soundness): assigning a wrong value type to `{ [K in string & {}]: number }` MUST fail!
	{
		res := _w2_check(`
			type OpenStr = { [K in string & {}]: number };
			const bad: OpenStr = { foo: "nope" };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m8_open_str_rejects_wrong_val")
	}
}

// =============================================================================
// 2. Red-Team M6 Companion: `get_mapped_base_constraint` Cache Guard
// =============================================================================

@(test)
test_w2_m6_mapped_base_constraint_cache_guard :: proc(t: ^testing.T) {
	// Positive: nested type aliases referencing deferred mapped types resolve cleanly
	// without poisoning `cond_base_constraint_memo` with partial alias results.
	{
		res := _w2_check(`
			type Base = { id: string; count: number; extra?: boolean };
			type Mut<T extends Base, K extends keyof T> = Pick<T, K> & Partial<Omit<T, K>>;
			type Wrapped<T extends Base, K extends keyof T> = { inner: Mut<T, K>; req: Required<T> };

			function inspect<T extends Base, K extends keyof T>(w: Wrapped<T, K>): [string, number] {
				const id: string = w.req.id;
				const cnt: number = w.req.count;
				return [id, cnt];
			}
			void inspect;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m6_mapped_base_constraint_positive")
	}

	// Direct guard verification: `get_mapped_base_constraint` MUST NOT write to
	// `cond_base_constraint_memo` while `resolving_type_alias_depth > 0`, and MUST
	// cache normally once `resolving_type_alias_depth == 0`.
	{
		res := _w2_check(`
			type Base = { id: string; count: number };
			type DeferredPartial<T extends Base> = { [K in keyof T]?: T[K] };
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m6_direct_cache_guard_setup")
		c := res.checker
		mapped_t := _w2_lookup_global_type(c, "DeferredPartial")
		testing.expect(t, mapped_t != ct.TYPE_NONE && ct.store_kind(&c.store, mapped_t) == .Mapped, "DeferredPartial must be a deferred .Mapped type")

		// Ensure not already cached, then probe while `resolving_type_alias_depth > 0`.
		_steady_type_map_destroy(&c.cond_base_constraint_memo)
		c.cond_base_constraint_memo = {}
		c.cond_base_constraint_memo.alloc = c.heap_alloc
		c.resolving_type_alias_depth += 1
		partial_bc := get_mapped_base_constraint(c, mapped_t)
		c.resolving_type_alias_depth -= 1
		testing.expect(t, partial_bc != ct.TYPE_NONE, "base constraint must still compute during alias resolution")
		_, cached_during_alias := _steady_type_map_get(&c.cond_base_constraint_memo, mapped_t)
		testing.expect(t, !cached_during_alias, "M6: get_mapped_base_constraint must NOT cache when resolving_type_alias_depth > 0")

		steady_bc := get_mapped_base_constraint(c, mapped_t)
		testing.expect(t, steady_bc != ct.TYPE_NONE && steady_bc != mapped_t, "base constraint must resolve in steady state")
		_, cached_steady := _steady_type_map_get(&c.cond_base_constraint_memo, mapped_t)
		testing.expect(t, cached_steady, "M6: get_mapped_base_constraint must cache when steady and resolving_type_alias_depth == 0")
	}

	// Negative: mismatched type on deferred mapped base constraint MUST fail.
	{
		res := _w2_check(`
			type Base = { id: string; count: number };
			type Wrapped<T extends Base> = { req: Required<T> };
			function bad<T extends Base>(w: Wrapped<T>): number {
				return w.req.id;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m6_mapped_base_constraint_negative")
	}
}

// =============================================================================
// 3. Pool D1: Concrete Lazy `.Mapped` (> 8 Keys) in Intersections & `keyof`
// =============================================================================

@(test)
test_w2_d1_concrete_lazy_mapped_gt8_keys :: proc(t: ^testing.T) {
	// Positive: >8-key concrete lazy mapped type intersected with `{ notNull: true }`
	// resolves property indexing immediately (NOT deferred `.Indexed_Access`) and
	// `keyof (LAZY_MAPPED & { notNull: true })` is non-instantiable!
	{
		res := _w2_check(`
			interface WideColumnCfg {
				data: string;
				k01: number;
				k02: boolean;
				k03: string;
				k04: number;
				k05: boolean;
				k06: string;
				k07: number;
				k08: boolean;
				k09: string;
				k10: number;
				notNull: false;
			}
			type LazyWide = { [K in keyof WideColumnCfg]: WideColumnCfg[K] };
			type InterWide = LazyWide & { notNull: true };
			type DataField = InterWide["data"];
			type RemappedInter = { [K in keyof InterWide]: InterWide[K] };

			const d: DataField = "hello";
			const k01Val: RemappedInter["k01"] = 42;
			const dataVal: RemappedInter["data"] = "world";
			void d; void k01Val; void dataVal;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d1_lazy_mapped_gt8_positive")

		data_t := _w2_lookup_global_type(res.checker, "DataField")
		testing.expect(t, data_t != ct.TYPE_NONE, "DataField must resolve")
		testing.expect_value(t, ct.store_kind(&res.checker.store, data_t), ct.Type_Kind.Intrinsic)
		testing.expect_value(t, data_t, ct.TYPE_STRING)

		remapped_t := _w2_lookup_global_type(res.checker, "RemappedInter")
		testing.expect(t, remapped_t != ct.TYPE_NONE, "RemappedInter must resolve")
		testing.expect(t, !_is_instantiable_type(res.checker, remapped_t), "concrete >8-key mapped over intersection must not be instantiable")
	}

	// Negative 1: wrong value type for `(LAZY_MAPPED & { notNull: true })["data"]` MUST fail.
	{
		res := _w2_check(`
			interface WideColumnCfg {
				data: string;
				k01: number; k02: boolean; k03: string; k04: number; k05: boolean;
				k06: string; k07: number; k08: boolean; k09: string; k10: number;
			}
			type LazyWide = { [K in keyof WideColumnCfg]: WideColumnCfg[K] };
			type DataField = (LazyWide & { notNull: true })["data"];
			const bad: DataField = 123;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d1_lazy_mapped_gt8_wrong_type")
	}

	// Negative 2: nonexistent key on concrete lazy `.Mapped` or `(LAZY_MAPPED & { notNull: true })` MUST error!
	{
		res := _w2_check(`
			interface WideColumnCfg {
				data: string;
				k01: number; k02: boolean; k03: string; k04: number; k05: boolean;
				k06: string; k07: number; k08: boolean; k09: string; k10: number;
			}
			type LazyWide = { [K in keyof WideColumnCfg]: WideColumnCfg[K] };
			type BadKey = LazyWide["missing"];
			declare const x: LazyWide & { notNull: true };
			const badProp = x.missing;
			declare const bk: BadKey;
			void badProp; void bk;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "d1_lazy_mapped_gt8_missing_key")
		_w2_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "d1_lazy_mapped_inter_missing_prop")
	}
}

// =============================================================================
// 4. Pool D3b: `Equal<X, Y>` + Distributive `Assume<Cfg & { execute: T }, Cfg>`
// =============================================================================

@(test)
test_w2_d3b_equal_and_distributive_assume :: proc(t: ^testing.T) {
	// Positive: `Equal<X, Y>` stays deferred at declaration time and resolves accurately
	// on concrete instantiations; distributive `Assume<Cfg & { execute: T }, Cfg>` evaluates
	// to `Cfg & { execute: T }` eagerly!
	{
		res := _w2_check(`
			type Equal<X, Y> =
				(<T>() => T extends X ? 1 : 2) extends (<T>() => T extends Y ? 1 : 2)
					? true
					: false;

			const eqTrue: Equal<true, true> = true;
			const eqStr: Equal<string, string> = true;
			const eqDiff: Equal<string, number> = false;
			const eqObj: Equal<{ a: number }, { a: number }> = true;
			const eqOpt: Equal<{ a: number }, { a?: number }> = false;

			interface Cfg {
				name: string;
				table: string;
			}
			type Assume<T, U> = T extends U ? T : U;

			function run<T>(x: Assume<Cfg & { execute: T }, Cfg>): [string, T] {
				const n: string = x.name;
				const ex: T = x.execute;
				return [n, ex];
			}
			void eqTrue; void eqStr; void eqDiff; void eqObj; void eqOpt; void run;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d3b_equal_and_assume_positive")
	}

	// Negative 1: `Equal<true, true>` MUST NOT accept `false`!
	{
		res := _w2_check(`
			type Equal<X, Y> =
				(<T>() => T extends X ? 1 : 2) extends (<T>() => T extends Y ? 1 : 2)
					? true
					: false;
			const bad: Equal<true, true> = false;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d3b_equal_true_rejects_false")
	}

	// Negative 2: `Equal<string, number>` MUST NOT accept `true`!
	{
		res := _w2_check(`
			type Equal<X, Y> =
				(<T>() => T extends X ? 1 : 2) extends (<T>() => T extends Y ? 1 : 2)
					? true
					: false;
			const bad: Equal<string, number> = true;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d3b_equal_diff_rejects_true")
	}

	// Negative 3 (soundness): `Assume<{ execute: T }, Cfg>` where `{ execute: T }` lacks `Cfg`
	// MUST NOT evaluate to `{ execute: T }` (it cannot provide `execute` when assuming `Cfg`).
	{
		res := _w2_check(`
			interface Cfg { name: string }
			type Assume<T, U> = T extends U ? T : U;
			function bad<T>(x: Assume<{ execute: T }, Cfg>): T {
				return x.execute;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "Assume<{ execute: T }, Cfg> must reject x.execute")
	}
}

// =============================================================================
// 5. Pool D5: Conditional True-Branch Narrowing for `.Indexed_Access` Check Types
// =============================================================================

@(test)
test_w2_d5_conditional_indexed_access_true_branch_narrowing :: proc(t: ^testing.T) {
	// Positive: `TSchema[K] extends TableLike ? { dbName: TSchema[K]['_']['name']; box: Box<TSchema[K]['_']['name']> } : never`
	// narrows structurally matching `TSchema[K]` occurrences inside the true branch to `Substitution(TSchema[K], TableLike)`.
	{
		res := _w2_check(`
			interface TableLike {
				_: {
					name: string;
					schema: string | undefined;
				};
			}
			interface Box<T> {
				value: T;
			}
			type ExtractTable<TSchema extends Record<string, unknown>, K extends keyof TSchema> =
				TSchema[K] extends TableLike
					? {
						dbName: TSchema[K]["_"]["name"];
						box: Box<TSchema[K]["_"]["name"]>;
						raw: TSchema[K];
					}
					: never;

			function useTable<TSchema extends Record<string, unknown>, K extends keyof TSchema>(
				entry: ExtractTable<TSchema, K>,
			): [string, string, TableLike] {
				const n1: string = entry.dbName;
				const n2: string = entry.box.value;
				const tbl: TableLike = entry.raw;
				return [n1, n2, tbl];
			}
			void useTable;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d5_indexed_access_true_narrow_positive")
	}

	// Negative (soundness): narrowed `entry.dbName` (`string`) MUST NOT be assignable to `number`!
	{
		res := _w2_check(`
			interface TableLike {
				_: { name: string };
			}
			type ExtractTable<TSchema extends Record<string, unknown>, K extends keyof TSchema> =
				TSchema[K] extends TableLike
					? { dbName: TSchema[K]["_"]["name"] }
					: never;

			function bad<TSchema extends Record<string, unknown>, K extends keyof TSchema>(
				entry: ExtractTable<TSchema, K>,
			): number {
				return entry.dbName;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d5_indexed_access_true_narrow_negative")
	}
}

// =============================================================================
// 6. Pool P1 Mapped: Short-Circuit `TYPE_ERROR` in Mapped Evaluation
// =============================================================================

@(test)
test_w2_p1_mapped_short_circuit_type_error :: proc(t: ^testing.T) {
	// `Partial<MissingType>` and `Record<MissingKey, number>` report the missing name
	// and short-circuit to `TYPE_ERROR` without cascading into `{ [P in error]?: T[P] }` errors.
	{
		res := _w2_check(`
			type P = Partial<MissingType>;
			type R = Record<MissingKey, number>;
			const p: P = { a: 1 };
			const r: R = { b: 2 };
			void p; void r;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME, "p1_missing_type_reported")
		testing.expect(t, !_w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "TYPE_ERROR mapped type must not cascade into type_not_assignable")
		testing.expect(t, !_w2_has_code(&res, diag.DIAG_T_EXCESS_PROPERTY), "TYPE_ERROR mapped type must not cascade into excess_property")

		p_t := _w2_lookup_global_type(res.checker, "P")
		r_t := _w2_lookup_global_type(res.checker, "R")
		testing.expect_value(t, p_t, ct.TYPE_ERROR)
		// Per tsgo spec (`errorType` has `TypeFlags.Any`), `Record<MissingKey, number>`
		// materializes `{ [x: string]: number; [x: number]: number; [x: symbol]: number }`.
		testing.expect_value(t, ct.store_kind(&res.checker.store, r_t), ct.Type_Kind.Object)
		idx_v, idx_ok := get_index_value_of_type(res.checker, r_t, ct.TYPE_STRING)
		testing.expect(t, idx_ok, "Record<MissingKey, number> has string index signature")
		testing.expect_value(t, idx_v, ct.TYPE_NUMBER)
	}
}

// =============================================================================
// 7. Pool P2: Conditional `infer` Implied Target Constraints + Overloaded Callables
// =============================================================================

@(test)
test_w2_p2_infer_implied_constraints_and_overloaded_callables :: proc(t: ^testing.T) {
	// Positive 7a: implied enclosing generic `Type_Reference` constraints when `AnyLogic`
	// has `scope: any` leaving `infer Sys` / `infer Em` with zero candidates!
	{
		res := _w2_check(`
			interface EventObject {
				type: string;
			}
			interface ActorSystem<T> {
				get(id: string): T;
			}
			interface Logic<
				TSnapshot,
				TEvent extends EventObject,
				TInput = any,
				TSystem extends ActorSystem<any> = ActorSystem<any>,
				TEmitted extends EventObject = EventObject,
			> {
				transition(
					state: TSnapshot,
					event: TEvent,
					scope: { system: TSystem; emit: (e: TEmitted) => void },
				): TSnapshot;
				getInitialSnapshot(input: TInput): TSnapshot;
			}
			type AnyLogic = {
				transition(state: any, event: any, scope: any): any;
				getInitialSnapshot(input: any): any;
			};
			type EmittedFrom<L> = L extends Logic<infer _S, infer _E, infer _I, infer _Sys, infer Em> ? Em : never;
			type SystemFrom<L> = L extends Logic<infer _S, infer _E, infer _I, infer Sys, infer _Em> ? Sys : never;

			declare const em: EmittedFrom<AnyLogic>;
			declare const sys: SystemFrom<AnyLogic>;
			const okEm: EventObject = em;
			const okSys: ActorSystem<any> = sys;
			void okEm; void okSys;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p2_implied_target_constraints_positive")
	}

	// Negative 7a (soundness): implied `EventObject` MUST NOT be assignable to `number`!
	{
		res := _w2_check(`
			interface EventObject { type: string }
			interface Logic<TSnapshot, TEmitted extends EventObject = EventObject> {
				transition(state: TSnapshot, scope: { emit: (e: TEmitted) => void }): TSnapshot;
			}
			type AnyLogic = { transition(state: any, scope: any): any };
			type EmittedFrom<L> = L extends Logic<infer _S, infer Em> ? Em : never;
			declare const em: EmittedFrom<AnyLogic>;
			const bad: number = em;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p2_implied_target_constraints_negative")
	}

	// Positive 7b: overloaded callable source (both top-level and nested property) matches
	// compatible overload instead of failing when the last overload returns a non-tuple!
	{
		res := _w2_check(`
			interface MyState { count: number }
			type StepTransition<S> = {
				(state: S, event: { type: "step" }): [S, any[]];
				(state: S, event: { type: "done" }): S;
			};
			type ExtractTupleState<F> = F extends (...args: any[]) => [infer S, any[]] ? S : never;
			type ExtractNestedState<O> = O extends { transition: (...args: any[]) => [infer S, any[]] } ? S : never;

			type S1 = ExtractTupleState<StepTransition<MyState>>;
			type S2 = ExtractNestedState<{ transition: StepTransition<MyState> }>;

			const ok1: S1 = { count: 1 };
			const ok2: S2 = { count: 2 };
			const n1: number = ok1.count;
			const n2: number = ok2.count;
			void n1; void n2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p2_overloaded_callable_infer_positive")
	}

	// Negative 7b (soundness): overloaded callable where NO overload is assignable to target
	// MUST take the false branch (`never`) and reject `string`!
	{
		res := _w2_check(`
			type Overloaded = {
				(x: number): string;
				(x: boolean): number;
			};
			type MatchStr<F> = F extends (x: string) => infer R ? R : never;
			const bad: MatchStr<Overloaded> = "oops";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p2_overloaded_callable_infer_negative")
	}
}

// =============================================================================
// 8. Pool P3: Homomorphic Union `as`-Remapping + Recursive Cond & `U2I` Base Constraints
// =============================================================================

@(test)
test_w2_p3_homomorphic_as_union_and_cond_u2i_base_constraints :: proc(t: ^testing.T) {
	// Positive 8a: homomorphic `as`-remapping distributes over unions (`EvA | EvB`).
	{
		res := _w2_check(`
			type HomomorphicOmit<T, K extends keyof any> = {
				[P in keyof T as Exclude<P, K>]: T[P];
			};
			type EvA = { type: "A"; a: number; meta: string };
			type EvB = { type: "B"; b: boolean; meta: string };
			type CleanEv = HomomorphicOmit<EvA | EvB, "meta">;

			const e1: CleanEv = { type: "A", a: 42 };
			const e2: CleanEv = { type: "B", b: true };
			function handle(ev: CleanEv): number | boolean {
				if (ev.type === "A") {
					return ev.a;
				}
				return ev.b;
			}
			void e1; void e2; void handle;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p3_homomorphic_as_union_positive")
	}

	// Negative 8a: omitted key `"meta"` MUST be rejected on distributed `HomomorphicOmit<EvA | EvB, "meta">`.
	{
		res := _w2_check(`
			type HomomorphicOmit<T, K extends keyof any> = {
				[P in keyof T as Exclude<P, K>]: T[P];
			};
			type EvA = { type: "A"; a: number; meta: string };
			type EvB = { type: "B"; b: boolean; meta: string };
			type CleanEv = HomomorphicOmit<EvA | EvB, "meta">;
			const bad: CleanEv = { type: "A", a: 1, meta: "nope" };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "omitted key must be rejected on HomomorphicOmit union")
	}

	// Positive 8b: `Extract<RecCond, PropertyKey>` and `Static extends unknown[] ? Static : []`
	// cap true branch at `inst_ext` even when `check_type` hits recursive depth/cycle cutoff!
	{
		res := _w2_check(`
			type DeepRec<T> = T extends { next: infer N } ? DeepRec<N> : T;
			type KeyBounded<T> = Extract<DeepRec<T>, PropertyKey>;
			type ArrBounded<T> = DeepRec<T> extends unknown[] ? DeepRec<T> : [];

			function checkBounded<T>(k: KeyBounded<T>, arr: ArrBounded<T>): [PropertyKey, unknown[]] {
				const pk: PropertyKey = k;
				const list: unknown[] = arr;
				return [pk, list];
			}
			void checkBounded;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p3_recursive_true_branch_cap_positive")
	}

	// Negative 8b: `KeyBounded<T>` (`PropertyKey`) MUST NOT be assignable to `boolean`!
	{
		res := _w2_check(`
			type DeepRec<T> = T extends { next: infer N } ? DeepRec<N> : T;
			type KeyBounded<T> = Extract<DeepRec<T>, PropertyKey>;
			function bad<T>(k: KeyBounded<T>): boolean {
				return k;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3_recursive_true_branch_cap_negative")
	}

	// Positive 8c: `U2I` contravariant `infer` base-constraint inference gives
	// `Partial<ExtractFM<TF, StateMap>>` a meaningful base constraint (NOT `unknown`)!
	{
		res := _w2_check(`
			type U2I<U> =
				(U extends any ? (k: U) => void : never) extends (k: infer I) => void
					? I
					: never;

			interface StateA { a: number }
			interface StateB { b: string }
			type ExtractFM<T extends StateA | StateB> = U2I<T>;

			function useFM<T extends StateA | StateB>(x: Partial<ExtractFM<T>>): [number | undefined, string | undefined] {
				const a: number | undefined = x.a;
				const b: string | undefined = x.b;
				return [a, b];
			}
			void useFM;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p3_u2i_base_constraint_positive")
	}

	// Negative 8c: `U2I<T>` base constraint MUST NOT be assignable to `boolean`!
	{
		res := _w2_check(`
			type U2I<U> =
				(U extends any ? (k: U) => void : never) extends (k: infer I) => void
					? I
					: never;
			interface StateA { a: number }
			interface StateB { b: string }
			function bad<T extends StateA | StateB>(x: U2I<T>): boolean {
				return x;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3_u2i_base_constraint_negative")
	}
}

// =============================================================================
// 9. Pool P6b: `keyof Record<any, any>` Evaluates to `any`
// =============================================================================

@(test)
test_w2_p6b_keyof_record_any_any :: proc(t: ^testing.T) {
	// Positive: `keyof Record<any, any>` is `any` (assignable to `boolean`, `string`, `object`),
	// while `keyof { [k: string]: any }` stays `string | number` and `keyof Record<PropertyKey, any>`
	// stays `string | number | symbol`.
	{
		res := _w2_check(`
			type KRecAny = keyof Record<any, any>;
			type KRoRecAny = keyof Readonly<Record<any, any>>;
			type KStrIdx = keyof { [k: string]: any };
			type KPropKey = keyof Record<PropertyKey, any>;

			declare const kAny: KRecAny;
			declare const kRoAny: KRoRecAny;
			const asBool1: boolean = kAny;
			const asBool2: boolean = kRoAny;
			const asStr: string = kAny;

			const s1: KStrIdx = "hello";
			const s2: KStrIdx = 123;
			const p1: KPropKey = "x";
			const p2: KPropKey = 1;
			const p3: KPropKey = Symbol();
			void asBool1; void asBool2; void asStr; void s1; void s2; void p1; void p2; void p3;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p6b_keyof_record_any_positive")

		k_rec_any := _w2_lookup_global_type(res.checker, "KRecAny")
		k_ro_any := _w2_lookup_global_type(res.checker, "KRoRecAny")
		k_str_idx := _w2_lookup_global_type(res.checker, "KStrIdx")
		k_prop_key := _w2_lookup_global_type(res.checker, "KPropKey")
		testing.expect_value(t, k_rec_any, ct.TYPE_ANY)
		testing.expect_value(t, k_ro_any, ct.TYPE_ANY)
		testing.expect(t, k_str_idx != ct.TYPE_ANY, "keyof { [k: string]: any } must NOT be any")
		testing.expect(t, k_prop_key != ct.TYPE_ANY, "keyof Record<PropertyKey, any> must NOT be any")
	}

	// Negative 1: `keyof { [k: string]: any }` (`string | number`) MUST NOT be assignable to `boolean`!
	{
		res := _w2_check(`
			type KStrIdx = keyof { [k: string]: any };
			declare const k: KStrIdx;
			const bad: boolean = k;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p6b_keyof_str_idx_not_any")
	}

	// Negative 2: `keyof Record<PropertyKey, any>` (`string | number | symbol`) MUST NOT be assignable to `boolean`!
	{
		res := _w2_check(`
			type KPropKey = keyof Record<PropertyKey, any>;
			declare const k: KPropKey;
			const bad: boolean = k;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p6b_keyof_propkey_not_any")
	}
}
