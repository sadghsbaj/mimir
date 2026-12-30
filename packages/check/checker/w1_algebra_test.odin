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
_w1_strict_cfg :: proc() -> program.Load_Config {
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
_w1_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w1_strict_cfg(), context.allocator)
}

@(private = "file")
_w1_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w1_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	if !_w1_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, _w1_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Perf Opt 1b: Memoize `get_indexed_access_base_constraint` & Depth/Cycle Guard
// =============================================================================

@(test)
test_w1_perf_1b_indexed_access_base_constraint_memo_and_cycles :: proc(t: ^testing.T) {
	// Positive: nested generic indexed accesses populate `base_constraint_memo` and
	// preserve homomorphic array/tuple element constraints while short-circuiting objects.
	{
		res := _w1_check(`
			interface NodeMap {
				[k: string]: { meta: { tag: string }; items: number[] };
			}
			function readDeep<
				M extends NodeMap,
				K extends keyof M,
				A extends string[][],
				I extends keyof A,
			>(m: M, k: K, a: A, i: I): [string, string[]] {
				const tag1: string = m[k]["meta"]["tag"];
				const tag2: string = m[k]["meta"]["tag"];
				const chunk: string[] = a[i];
				void tag2;
				return [tag1, chunk];
			}
			void readDeep;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "perf_1b_nested_and_array_positive")
		testing.expect(t, res.checker.base_constraint_memo.count > 0, "expected base_constraint_memo to cache steady indexed access constraints")
		testing.expect_value(t, res.checker.base_constraint_active_len, 0)
	}

	// Positive: cyclic/self-referential indexed access constraints terminate cleanly
	// without exponential blowup or corrupting `base_constraint_active_len`.
	{
		res := _w1_check(`
			interface Rec<T extends Record<string, any>> {
				self: Rec<T>;
				val: T[keyof T];
			}
			function cyc<T extends { a: Rec<T>; b: number }, K extends keyof T>(x: T, k: K) {
				const v = x[k];
				return v;
			}
			void cyc;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "perf_1b_cyclic_indexed_access")
		testing.expect_value(t, res.checker.base_constraint_active_len, 0)
	}

	// Negative (soundness): mismatched element type on homomorphic array index must fail.
	{
		res := _w1_check(`
			function badChunk<A extends string[][], I extends keyof A>(a: A, i: I): number[] {
				return a[i];
			}
			void badChunk;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "perf_1b_array_negative")
	}
}

// =============================================================================
// 2. Perf Opt 3a: `INSTANTIATION_DEPTH_LIMIT == 50` (Non-Tail Cap vs Tail-Rec Loop)
// =============================================================================

@(test)
test_w1_perf_3a_instantiation_depth_limit_50 :: proc(t: ^testing.T) {
	testing.expect_value(t, INSTANTIATION_DEPTH_LIMIT, 50)

	// Positive: tail-recursive conditional runs iteratively in `_eval_conditional_loop`
	// and exceeds 50 iterations (length 60) cleanly without hitting non-tail depth limit!
	{
		res := _w1_check(`
			type BuildTuple<N extends number, Acc extends unknown[] = []> =
				Acc["length"] extends N ? Acc : BuildTuple<N, [...Acc, unknown]>;
			type T60 = BuildTuple<60>;
			const len: 60 = (null as unknown as T60).length;
			void len;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "perf_3a_tail_recursive_60")
	}

	// Negative: genuinely infinite non-tail generic recursion terminates at depth 50 with complexity limit.
	{
		res := _w1_check(`
			type DeepWrap<T> = T extends { x: infer U } ? DeepWrap<{ x: { x: U } }> : never;
			type Box<T> = { v: Box<{ v: T }> };
			declare const b: Box<number>;
			const n: number = b;
			void n;
		`)
		defer check_memory_result_destroy(&res)
		// Comparing incompatible recursive `Box<number>` to `number` must report an error cleanly (no hang).
		testing.expect(t, res.has_errors, "expected error for incompatible recursive Box<number>")
	}
}

// =============================================================================
// 3. Pool D1: Mapped `-?` (`Required<T>`) Must Not Strip `| undefined` from Non-Optional Props
// =============================================================================

@(test)
test_w1_pool_d1_required_preserves_non_optional_undefined :: proc(t: ^testing.T) {
	// Positive: `Required<T>` strips `undefined` ONLY from originally-optional properties/elements,
	// preserving `| undefined` on non-optional properties, non-homomorphic mapped types, index
	// signatures, arrays, and tuple rest elements.
	{
		res := _w1_check(`
			type Src = {
				opt?: string;
				reqUndef: string | undefined;
				optUndef?: number | undefined;
			};
			type Req = Required<Src>;
			const ok: Req = { opt: "hi", reqUndef: undefined, optUndef: 42 };
			const okStr: string = ok.opt;
			const okNum: number = ok.optUndef;
			const okMaybe: string | undefined = ok.reqUndef;

			// Non-homomorphic -? must NOT strip undefined.
			type NonHomo = { [K in "a" | "b"]-?: string | undefined };
			const nh: NonHomo = { a: undefined, b: "ok" };

			// Index signature -? must NOT strip undefined.
			type DictReq = Required<{ [k: string]: string | undefined }>;
			const dict: DictReq = { x: undefined, y: "ok" };

			// Homomorphic tuple: non-optional elem 0 keeps undefined, optional elem 1 strips it, rest keeps undefined.
			type TupReq = Required<[string | undefined, number?, ...Array<boolean | undefined>]>;
			const tup: TupReq = [undefined, 1, undefined, true];

			// Homomorphic array: element is never optional, keeps undefined.
			type ArrReq = Required<(string | undefined)[]>;
			const arr: ArrReq = [undefined, "x"];

			void okStr; void okNum; void okMaybe; void nh; void dict; void tup; void arr;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_d1_required_positive")
	}

	// Negative (soundness 1): assigning `Req["reqUndef"]` (`string | undefined`) to `string` MUST fail!
	{
		res := _w1_check(`
			type Src = { reqUndef: string | undefined };
			type Req = Required<Src>;
			declare const r: Req;
			const bad: string = r.reqUndef;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d1_non_opt_undef_preserved_negative")
	}

	// Negative (soundness 2): assigning `undefined` to originally-optional `Req["opt"]` MUST fail!
	{
		res := _w1_check(`
			type Src = { opt?: string };
			type Req = Required<Src>;
			const bad: Req = { opt: undefined };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d1_opt_stripped_negative")
	}
}

// =============================================================================
// 4. Pool T2: Do Not Defer Intersection Indexed-Access on Concrete Generic Objects
// =============================================================================

@(test)
test_w1_pool_t2_intersection_indexed_access_concrete_generic_objects :: proc(t: ^testing.T) {
	// Positive: `(OptionsA<F, D> & OptionsB<F, D>)["onSort"]` resolves eagerly without deferring.
	{
		res := _w1_check(`
			interface OptionsA<F, D> {
				feature: F;
				data: D[];
			}
			interface OptionsB<F, D> {
				onSort: (rows: D[]) => F;
			}
			type Combined<F, D> = OptionsA<F, D> & OptionsB<F, D>;
			function runSort<F, D>(fn: Combined<F, D>["onSort"], rows: D[]): F {
				return fn(rows);
			}
			void runSort;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_t2_concrete_generic_intersection_positive")
	}

	// Negative (soundness): `(S & State<T>)["a"]` where `S` is a bare `.Type_Parameter`
	// MUST stay deferred so writing `T` into `(S & State<T>)["a"]` is rejected!
	{
		res := _w1_check(`
			interface State<T> { a: T }
			function writeBad<S, T>(obj: S & State<T>, val: T) {
				const target: (S & State<T>)["a"] = val;
				void obj; void target;
			}
			void writeBad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_t2_opaque_tp_intersection_negative")
	}
}

// =============================================================================
// 5. Pool P4: Distributive Conditional Early False-Check for Concrete `.Object`
// =============================================================================

@(test)
test_w1_pool_p4_distributive_conditional_early_false_object :: proc(t: ^testing.T) {
	// Positive: `ActorLogic<S>` (0 call sigs) in `T extends (...args: any[]) => any ? "fn" : "logic"`
	// resolves early to `"logic"` for both generic interfaces and anonymous object aliases!
	{
		res := _w1_check(`
			interface ActorLogic<S, I = any> {
				id: string;
				transition(state: S, input: I): S;
			}
			type ActorLogicAlias<S> = {
				id: string;
				transition(state: S): S;
			};
			type Classify<T> = T extends (...args: any[]) => any ? "fn" : "logic";
			function check<S>(
				a: Classify<ActorLogic<S>>,
				b: Classify<ActorLogicAlias<S>>,
			): ["logic", "logic"] {
				return [a, b];
			}
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p4_early_false_object_positive")
	}

	// Negative / Soundness: anonymous `{ a: S } extends { a: string }` and `Box<S> extends { x: number }`
	// MUST NOT collapse early to false — instantiating `S = string` / `S = number` MUST take the true branch!
	{
		res := _w1_check(`
			interface Box<S> { x: S }
			type IsStrA<T> = T extends { a: string } ? 1 : 2;
			type IsNumBox<T> = T extends { x: number } ? 1 : 2;
			type CheckAnon<S> = IsStrA<{ a: S }>;
			type CheckRef<S> = IsNumBox<Box<S>>;

			const v1: CheckAnon<string> = 1;
			const v2: CheckAnon<number> = 2;
			const v3: CheckRef<number> = 1;
			const v4: CheckRef<string> = 2;
			void v1; void v2; void v3; void v4;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p4_soundness_no_premature_collapse")
	}

	// Negative: assigning `"fn"` to `Classify<ActorLogic<S>>` (which resolved to `"logic"`) MUST fail.
	{
		res := _w1_check(`
			interface ActorLogic<S> { id: string; state: S }
			type Classify<T> = T extends (...args: any[]) => any ? "fn" : "logic";
			function bad<S>(): Classify<ActorLogic<S>> {
				return "fn";
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_p4_resolved_false_negative")
	}
}

// =============================================================================
// 6. Pool P6: `case .Conditional:` in `_substitute_expr_in_type`
// =============================================================================

@(test)
test_w1_pool_p6_substitute_expr_in_nested_conditional :: proc(t: ^testing.T) {
	// Positive: nested conditional inside outer expression-narrowing conditional preserves
	// `Substitution(TEntries[number], Versioned)` so the result satisfies `Versioned`!
	{
		res := _w1_check(`
			interface Versioned {
				version: number;
				payload: string;
			}
			type MatchVersion<TEntries extends readonly unknown[], TV> =
				TEntries[number] extends Versioned
					? (TEntries[number]["version"] extends TV ? TEntries[number] : never)
					: never;
			function useMatched<TEntries extends readonly unknown[], TV>(
				entry: MatchVersion<TEntries, TV>,
			): Versioned {
				return entry;
			}
			void useMatched;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p6_nested_conditional_subst_positive")
	}

	// Negative (soundness): assigning `MatchVersion<TEntries, TV>` to an unrelated type MUST fail.
	{
		res := _w1_check(`
			interface Versioned { version: number; payload: string }
			type MatchVersion<TEntries extends readonly unknown[], TV> =
				TEntries[number] extends Versioned
					? (TEntries[number]["version"] extends TV ? TEntries[number] : never)
					: never;
			function bad<TEntries extends readonly unknown[], TV>(
				entry: MatchVersion<TEntries, TV>,
			): { unrelated: boolean } {
				return entry;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_p6_nested_conditional_subst_negative")
	}
}

// =============================================================================
// 7. Pool P8: `_match_infer_object` / `_match_infer_tuple` / `_match_infer_template_literal` on `any`
// =============================================================================

@(test)
test_w1_pool_p8_match_infer_any_source :: proc(t: ^testing.T) {
	// Positive: `scope: any` matching `ActorScope<S, E, Sys>` (including constrained `infer`) must NOT abort matching and collapse to `never`.
	{
		res := _w1_check(`
			interface ActorSystem { id: string }
			interface ActorScope<S, E, Sys extends ActorSystem = ActorSystem> {
				snapshot: S;
				send(e: E): void;
				system: Sys;
			}
			interface ActorLogic<S, E, Sys extends ActorSystem = ActorSystem> {
				transition(snapshot: S, event: E, scope: ActorScope<S, E, Sys>): S;
			}
			interface AnyActorLogic {
				transition(snapshot: any, event: any, scope: any): any;
			}
			type EventFromLogic<T> = T extends ActorLogic<infer _S, infer E, infer _Sys extends ActorSystem> ? E : never;

			// Must NOT collapse to never!
			const ev: EventFromLogic<AnyActorLogic> = { type: "PING" };
			type TupAny = [any] extends [[infer A, infer B]] ? [A, B] : never;
			const tup: TupAny = [1, "x"];
			type TplAny = [any] extends [` + "`" + `pre_${infer X extends string}` + "`" + `] ? X : never;
			const tpl: TplAny = "anything";
			void ev; void tup; void tpl;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p8_match_infer_any_positive")
	}

	// Negative (soundness): genuinely non-matching concrete object MUST still evaluate to `never`.
	{
		res := _w1_check(`
			interface ActorLogic<S, E> {
				transition(snapshot: S, event: E): S;
			}
			type EventFromLogic<T> = T extends ActorLogic<infer _S, infer E> ? E : never;
			const bad: EventFromLogic<{ foo: number }> = "nope";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_p8_non_matching_negative")
	}
}

// =============================================================================
// 8. Pool R3: Non-Distributive `any` & Unresolved `TYPE_ERROR` Conditionals
// =============================================================================

@(test)
test_w1_pool_r3_non_distributive_any_conditionals :: proc(t: ^testing.T) {
	// Positive: non-distributive `any extends true ? never : [string, ...string[]]` evaluates
	// to `[string, ...string[]]` (true | false = never | [string, ...string[]]), while
	// `any extends unknown ? "yes" : "no"` evaluates strictly to `"yes"`.
	{
		res := _w1_check(`
			type NonEmpty = any extends true ? never : [string, ...string[]];
			const ne: NonEmpty = ["a", "b"];

			type Split = any extends number ? "a" : "b";
			const s1: Split = "a";
			const s2: Split = "b";

			type AlwaysTrue = any extends unknown ? "yes" : "no";
			const y: AlwaysTrue = "yes";

			void ne; void s1; void s2; void y;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_r3_non_distributive_any_positive")
	}

	// Negative (soundness): `any extends unknown ? "yes" : "no"` MUST NOT admit `"no"`.
	{
		res := _w1_check(`
			type AlwaysTrue = any extends unknown ? "yes" : "no";
			const bad: AlwaysTrue = "no";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_r3_any_extends_unknown_negative")
	}
}

// =============================================================================
// 9. Pool P10: Branded String/Number/Template Intersections in Mapped Keys (`Record<TimerId, V>`)
// =============================================================================

@(test)
test_w1_pool_p10_branded_mapped_index_keys :: proc(t: ^testing.T) {
	// Positive: `Record<TimerId, V>` evaluates to an index-signature object.
	{
		res := _w1_check(`
			type TimerId = string & { readonly __timerId: never };
			type NumId = number & { readonly __numId: true };
			type PathKey = ` + "`" + `/${string}` + "`" + ` & { readonly __path: true };

			type TimerMap = Record<TimerId, number>;
			type NumMap = Record<NumId, string>;
			type PathMap = Record<PathKey, boolean>;

			declare const tid: TimerId;
			declare const nid: NumId;
			declare const pid: PathKey;

			const tm: TimerMap = {};
			const n: number = tm[tid];
			const nm: NumMap = {};
			const s: string = nm[nid];
			const pm: PathMap = {};
			const b: boolean = pm[pid];
			void n; void s; void b;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p10_branded_record_positive")
	}

	// Negative (soundness): plain string property in `Record<TimerId, number>` MUST fail with excess property (TS2353)!
	{
		res := _w1_check(`
			type TimerId = string & { readonly __timerId: never };
			type TimerMap = Record<TimerId, number>;
			const bad: TimerMap = { a: "not-a-number" };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY, "pool_p10_branded_record_negative")
	}
}

// =============================================================================
// 10. Pools T4, D10, D4b, D5b, P15, D6b
// =============================================================================

@(test)
test_w1_pool_t4_d10_d4b_d5b_p15_d6b :: proc(t: ^testing.T) {
	// T4 Positive: `Exclude<keyof T | "a" | "b", "a">` distributes over mixed union so `"b"` is concrete.
	{
		res := _w1_check(`
			type Filtered<T> = Exclude<keyof T | "a" | "b", "a">;
			function acceptB<T>(): Filtered<T> {
				return "b";
			}
			const concrete: Filtered<{ c: number }> = "c";
			void acceptB; void concrete;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_t4_mixed_exclude_positive")
	}

	// T4 Negative: excluded key `"a"` MUST be rejected when `T` does not contain `"a"`.
	{
		res := _w1_check(`
			type Filtered<T> = Exclude<keyof T | "a" | "b", "a">;
			const bad: Filtered<{ c: number }> = "a";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_t4_mixed_exclude_negative")
	}

	// D10 Positive: false branch of `P extends undefined ? TableMeta : P` narrows `P` to exclude `undefined`.
	{
		res := _w1_check(`
			interface TableMeta { cols: string }
			type EnsureTable<P extends TableMeta | undefined> =
				P extends undefined ? TableMeta : P;
			function getMeta<P extends TableMeta | undefined>(c: EnsureTable<P>): TableMeta {
				return c;
			}
			void getMeta;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_d10_false_branch_narrow_positive")
	}

	// D10 Negative: `EnsureTable<P>` (`TableMeta`) MUST NOT be assignable to `number`.
	{
		res := _w1_check(`
			interface TableMeta { cols: string }
			type EnsureTable<P extends TableMeta | undefined> =
				P extends undefined ? TableMeta : P;
			function bad<P extends TableMeta | undefined>(c: EnsureTable<P>): number {
				return c;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d10_false_branch_narrow_negative")
	}

	// D4b Positive: `ReturnType<this["prepare"]>` and non-distributive `this["prepare"] extends (...) => infer R`
	// resolve their constraint from `get_base_constraint_type(c, this["prepare"])`.
	{
		res := _w1_check(`
			interface Prepared { run(): number }
			class Query {
				prepare(): Prepared {
					return { run: () => 42 };
				}
				exec(): ReturnType<this["prepare"]> {
					return this.prepare() as ReturnType<this["prepare"]>;
				}
				execNonDist(): this["prepare"] extends (...args: any[]) => infer R ? R : never {
					return this.prepare() as any;
				}
				testInside(): number {
					const a: number = this.exec().run();
					const b: number = this.execNonDist().run();
					return a + b;
				}
			}
			void Query;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_d4b_return_type_this_prepare_positive")
	}

	// D4b Negative: `this.exec().run()` (`number`) MUST NOT be assignable to `string`.
	{
		res := _w1_check(`
			interface Prepared { run(): number }
			class Query {
				prepare(): Prepared { return { run: () => 42 }; }
				exec(): ReturnType<this["prepare"]> { return this.prepare() as any; }
				bad(): string {
					return this.exec().run();
				}
			}
			void Query;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d4b_return_type_this_prepare_negative")
	}

	// D5b Positive: `Required<Update<Base, P>>` where `P extends Partial<Base>` resolves its base constraint
	// to `{ a: string; b: number }` (both via property access and directly via `get_mapped_base_constraint`).
	{
		res := _w1_check(`
			type Base = { a: string; b?: number };
			type Update<T, U extends Partial<T>> = Omit<T, keyof U> & U;
			function useUpdated<P extends Partial<Base>>(x: Required<Update<Base, P>>): [string, number] {
				const a: string = x.a;
				const b: number = x.b;
				return [a, b];
			}
			void useUpdated;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_d5b_required_update_base_constraint_positive")
	}

	// D5b Negative: `x.a` (`string`) MUST NOT be assignable to `number`, and `x.b` (`number`) not to `string`.
	{
		res := _w1_check(`
			type Base = { a: string; b?: number };
			type Update<T, U extends Partial<T>> = Omit<T, keyof U> & U;
			function bad<P extends Partial<Base>>(x: Required<Update<Base, P>>): number {
				return x.a;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d5b_required_update_base_constraint_negative")
	}

	// P15 Positive: `Record<any, any>[K]` base constraint is `any`, AND homomorphic mapped lazy index
	// projection strips `null | undefined` from `T extends Maybe<AnyObj>` before checking its string index.
	{
		res := _w1_check(`
			type Maybe<T> = T | null | undefined;
			type AnyObj = { [k: string]: number };

			function readRecordAny<T extends Record<any, any>, K extends keyof any>(obj: T, k: K): string {
				return obj[k];
			}
			function readMappedMaybe<T extends Maybe<AnyObj>>(
				m: { [K in keyof T]: string },
				k: string,
			): string {
				return m[k];
			}
			void readRecordAny; void readMappedMaybe;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p15_record_any_and_yup_mapped_positive")
	}

	// P15 Negative: `{ [K in keyof T]: string }[string]` (`string`) MUST NOT be assignable to `number`.
	{
		res := _w1_check(`
			type Maybe<T> = T | null | undefined;
			type AnyObj = { [k: string]: number };
			function bad<T extends Maybe<AnyObj>>(
				m: { [K in keyof T]: string },
				k: string,
			): number {
				return m[k];
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_p15_yup_mapped_negative")
	}

	// D6b Positive & Negative: `keyof Sub` evaluated while `Base -> Holder -> Sub extends Base` has pending
	// heritage merges MUST defer and NOT freeze a partial key union missing inherited `"b"`.
	{
		res := _w1_check(`
			interface Base {
				holder: Holder;
				b: string;
			}
			interface Holder {
				subKeys: keyof Sub;
			}
			interface Sub extends Base {
				a: number;
			}
			declare const h: Holder;
			const k1: keyof Sub = "a";
			const k2: keyof Sub = "b";
			const k3: typeof h.subKeys = "b";
			void k1; void k2; void k3;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_d6b_pending_heritage_keyof_positive")
	}

	{
		res := _w1_check(`
			interface Base {
				holder: Holder;
				b: string;
			}
			interface Holder {
				subKeys: keyof Sub;
			}
			interface Sub extends Base {
				a: number;
			}
			const bad: keyof Sub = "nonexistent";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "pool_d6b_pending_heritage_keyof_negative")
	}

	// Direct unit check for `Record<any, any>[K]` where `K` is an unconstrained Type_Parameter:
	// `get_indexed_access_base_constraint` must yield `TYPE_ANY`!
	{
		res := _w1_check(`type R = Record<any, any>;`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "pool_p15_direct_unit_setup")
		c := res.checker
		r_sym := _lookup_global_symbol(c, "R")
		testing.expect(t, r_sym != binder.SYMBOL_ID_NONE, "expected global type alias R")
		if r_sym != binder.SYMBOL_ID_NONE {
			r_t := get_declared_type_of_symbol(c, r_sym)
			tp_k, _ := ct.make_type_param(&c.store, name = intern_str(c, "K"))
			tp_t, _ := ct.make_type_param(&c.store, name = intern_str(c, "T"), constraint = r_t)
			ia, _ := ct.make_indexed_access_type(&c.store, tp_t, tp_k)
			base := get_indexed_access_base_constraint(c, ia)
			testing.expect_value(t, base, ct.TYPE_ANY)
		}
	}
}
