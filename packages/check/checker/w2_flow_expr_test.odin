#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Wave-2 Flow / Expr / Stmt Test Helpers
// =============================================================================

@(private = "file")
_w2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
	path: string = "/app/main.ts",
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = path, content = src}}
	roots := [1]string{path}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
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
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, res.ok && !res.has_errors, "%s: expected 0 typechecker errors", label)
}

@(private = "file")
_w2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, _w2_has_code(res, code), "%s: expected diagnostic code %v", label, code)
}

// =============================================================================
// 1. Red-Team M4: `<T extends any>` Property Access Soundness (T3137 / TS2339)
// =============================================================================

@(test)
test_w2_m4_type_param_extends_any_property_soundness :: proc(t: ^testing.T) {
	// Negative: `<T extends any>(x: T) => x.nonExistent` MUST report T3137 (TS2339)!
	neg := _w2_check(`
		function f<T extends any>(x: T) {
			return x.nonExistent;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_PROPERTY_NOT_EXIST, "m4_t_extends_any_missing_prop")

	// Positive: direct `any`, constrained object, and string index signature still allow property access.
	pos := _w2_check(`
		function okAny(x: any) {
			return x.nonExistent;
		}
		function okObj<T extends { a: number }>(x: T): number {
			return x.a;
		}
		function okIdx<T extends Record<string, number>>(x: T): number {
			return x.foo;
		}
		void [okAny, okObj, okIdx];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "m4_positive_property_access")
}

// =============================================================================
// 2. Pool P5 + D7: `Array.isArray` & Weak-Object / Generic Type Predicate Narrowing
// =============================================================================

@(test)
test_w2_p5_array_is_array_narrowing :: proc(t: ^testing.T) {
	// Positive: `T[number]` in `for..of`, non-union `Record`, nullable `Record`,
	// union `{ a: 1 } | string[]`, and generic `T extends { a: number } | { a: number }[]` false branch.
	pos := _w2_check(`
		function inspectTuple<T extends readonly [any, any, ...any[]]>(vals: T): number {
			let total = 0;
			for (const v of vals) {
				if (Array.isArray(v)) {
					total += v.length;
					const first = v[0];
					void first;
				}
			}
			return total;
		}

		function inspectRecord(rec: Record<string, unknown>): number {
			if (Array.isArray(rec)) {
				const len: number = rec.length;
				const a: unknown = rec["a"];
				void a;
				return len;
			}
			return 0;
		}

		function inspectTypedRecord(rec: Record<string, { a: number }>): number {
			if (Array.isArray(rec)) {
				return rec.length;
			}
			return 0;
		}

		function inspectNullableRecord(rec: Record<string, unknown> | undefined): number {
			if (Array.isArray(rec)) {
				return rec.length;
			}
			return 0;
		}

		function inspectUnion(x: { a: 1 } | string[]): string {
			if (Array.isArray(x)) {
				return x[0];
			}
			return String(x.a);
		}

		function inspectGenericFalseBranch<T extends { a: number } | { a: number }[]>(x: T): number {
			if (Array.isArray(x)) {
				return x[0].a;
			}
			const keep: T = x;
			void keep;
			return x.a;
		}

		function checkPrimitivesNever(s: string, n: number, u: null | undefined) {
			if (Array.isArray(s)) {
				const n1: never = s;
				void n1;
			}
			if (Array.isArray(n)) {
				const n2: never = n;
				void n2;
			}
			if (Array.isArray(u)) {
				const n3: never = u;
				void n3;
			}
		}

		void [inspectTuple, inspectRecord, inspectTypedRecord, inspectNullableRecord, inspectUnion, inspectGenericFalseBranch, checkPrimitivesNever];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p5_array_is_array_positive")

	// Negative (soundness): in `{ a: 1 } | string[]`, `Array.isArray(x)` MUST drop `{ a: 1 }` so `x.a` fails!
	neg_union := _w2_check(`
		function badUnion(x: { a: 1 } | string[]) {
			if (Array.isArray(x)) {
				return x.a;
			}
			return 0;
		}
	`)
	defer check_memory_result_destroy(&neg_union)
	_w2_expect_code(t, &neg_union, diag.DIAG_T_PROPERTY_NOT_EXIST, "p5_array_is_array_union_soundness")

	// Negative (soundness): plain object `{ a: number }` in `else` is NOT an array so `.push` must fail!
	neg_else := _w2_check(`
		function badElse(obj: { a: number }) {
			if (Array.isArray(obj)) {
				return obj.length;
			}
			return obj.push(1);
		}
	`)
	defer check_memory_result_destroy(&neg_else)
	_w2_expect_code(t, &neg_else, diag.DIAG_T_PROPERTY_NOT_EXIST, "p5_array_is_array_obj_else_soundness")

	// Also `Record<string, unknown>` in `else` is NOT an array so calling `rec.push(1)` fails (`unknown` is not callable).
	neg_rec_else := _w2_check(`
		function badRecElse(rec: Record<string, unknown>) {
			if (Array.isArray(rec)) {
				return rec.length;
			}
			return rec.push(1);
		}
	`)
	defer check_memory_result_destroy(&neg_rec_else)
	testing.expect(t, neg_rec_else.has_errors, "p5_array_is_array_record_else_soundness: expected error calling unknown push")
}

@(test)
test_w2_d7_weak_object_and_generic_ref_predicates :: proc(t: ^testing.T) {
	// Positive: weak all-optional predicate on `object` (`xstate/serialize.ts:78`)
	// AND false-branch generic predicate `isRef(ref) ? ref.value : ref` (`vue-reactivity/ref.ts:231`).
	pos := _w2_check(`
		declare function isSerializableActor(x: unknown): x is { id?: string; sessionId?: string };

		function serializeObj(x: object): string | undefined {
			if (isSerializableActor(x)) {
				const id: string | undefined = x.id;
				const sid: string | undefined = x.sessionId;
				return id ?? sid;
			}
			const stillObj: object = x;
			void stillObj;
			return undefined;
		}

		function serializeUnion(x: object | null): string | undefined {
			if (isSerializableActor(x)) {
				return x.id;
			}
			return undefined;
		}

		declare const RefSymbol: unique symbol;
		interface Ref<T = any> {
			value: T;
			readonly [RefSymbol]: true;
		}
		interface ComputedRef<T = any> extends Ref<T> {
			readonly value: T;
		}
		type MaybeRef<T = any> = T | Ref<T>;

		declare function isRef<T>(r: Ref<T> | unknown): r is Ref<T>;
		declare function isRef(r: any): r is Ref;

		function unref<T>(ref: MaybeRef<T> | ComputedRef<T>): T {
			return isRef(ref) ? ref.value : ref;
		}

		void [serializeObj, serializeUnion, unref];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "d7_weak_object_and_unref_positive")

	// Negative (soundness): weak predicate on `object` still rejects nonexistent properties and wrong property types.
	neg_prop := _w2_check(`
		declare function isWeak(x: unknown): x is { id?: string };
		function badProp(x: object) {
			if (isWeak(x)) {
				return x.nonExistent;
			}
			return undefined;
		}
	`)
	defer check_memory_result_destroy(&neg_prop)
	_w2_expect_code(t, &neg_prop, diag.DIAG_T_PROPERTY_NOT_EXIST, "d7_weak_object_missing_prop")

	neg_type := _w2_check(`
		declare function isWeak(x: unknown): x is { id?: string };
		function badType(x: object): number {
			if (isWeak(x)) {
				return x.id;
			}
			return 0;
		}
	`)
	defer check_memory_result_destroy(&neg_type)
	_w2_expect_code(t, &neg_type, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d7_weak_object_wrong_type")
}

// =============================================================================
// 3. Pool P6a: Generic Intersection Element Access (`(TType & {})[idx]` in `yup`)
// =============================================================================

@(test)
test_w2_p6a_generic_intersection_element_access :: proc(t: ^testing.T) {
	pos := _w2_check(`
		declare function isPresent<T>(v: T): v is NonNullable<T>;

		function indexTuple<TType extends [any, ...any[]] | null | undefined>(v: TType, idx: number) {
			if (isPresent(v)) {
				const el = v[idx];
				return el;
			}
			return undefined;
		}

		function indexTypedTuple<TType extends [string, ...number[]] | null | undefined>(v: TType, idx: number): string | number | undefined {
			if (isPresent(v)) {
				const first: string = v[0];
				const nth: string | number = v[idx];
				void first;
				return nth;
			}
			return undefined;
		}

		void [indexTuple, indexTypedTuple];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p6a_generic_intersection_element_access_positive")

	// Negative (soundness): indexing `(T & {})[idx]` where `T extends { a: number } | undefined` MUST still fail!
	neg := _w2_check(`
		declare function isPresent<T>(v: T): v is NonNullable<T>;
		function badIndex<T extends { a: number } | undefined>(v: T, idx: number) {
			if (isPresent(v)) {
				return v[idx];
			}
			return undefined;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_INVALID_INDEX, "p6a_generic_intersection_invalid_index")
}

// =============================================================================
// 4. Pool D9: Contextual Generic Signature Extraction Through Deferred Indexed_Access
// =============================================================================

@(test)
test_w2_d9_contextual_generic_sig_through_indexed_access :: proc(t: ^testing.T) {
	pos := _w2_check(`
		interface DBResult<K extends string, R> {
			kind: K;
			rows: R;
		}
		interface DB<K extends string> {
			all<T = unknown>(q: string): DBResult<K, T[]>;
			optAll?: <T = unknown>(q: string) => DBResult<K, T[]>;
		}

		function wrapDb<K extends string, Q extends DB<K>>(primary: Q) {
			const all: Q["all"] = (...args: [any]) => primary.all(...args);
			const allBlock: Q["all"] = (...args: [any]) => {
				return primary.all(...args);
			};
			const optAll: Q["optAll"] = (...args: [any]) => primary.all(...args);
			return { all, allBlock, optAll };
		}

		void wrapDb;
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "d9_indexed_access_generic_ctx_sig_positive")

	// Negative (soundness): incompatible return type against `Q["all"]` MUST fail!
	neg := _w2_check(`
		interface DBResult<K extends string, R> {
			kind: K;
			rows: R;
		}
		interface DB<K extends string> {
			all<T = unknown>(q: string): DBResult<K, T[]>;
		}
		function badWrap<K extends string, Q extends DB<K>>(primary: Q) {
			void primary;
			const all: Q["all"] = (..._args: [any]) => 123;
			return all;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d9_indexed_access_generic_ctx_sig_soundness")
}

// =============================================================================
// 5. Pool P7c: Variadic Tuple Contextual Typing (`() => [...TDeps]` in `tanstack-table`)
// =============================================================================

@(test)
test_w2_p7c_variadic_tuple_contextual_typing :: proc(t: ^testing.T) {
	pos := _w2_check(`
		declare function memo<TDeps extends readonly any[], TResult>(
			getDeps: () => [...TDeps],
			fn: (...args: NoInfer<[...TDeps]>) => TResult,
		): () => TResult;

		interface RowModel { rows: number[]; }
		interface FilterState { query: string; }
		declare function getModel(): RowModel;
		declare function getFilters(): FilterState;

		const getSorted = memo(
			() => [getModel(), getFilters()],
			(model, filters) => {
				const r: number[] = model.rows;
				const q: string = filters.query;
				return r.length + q.length;
			},
		);
		const n: number = getSorted();
		void n;
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p7c_variadic_tuple_memo_positive")

	// Negative (soundness): mismatched tuple element usage in callback MUST fail!
	neg := _w2_check(`
		declare function memo<TDeps extends readonly any[], TResult>(
			getDeps: () => [...TDeps],
			fn: (...args: NoInfer<[...TDeps]>) => TResult,
		): () => TResult;

		interface RowModel { rows: number[]; }
		interface FilterState { query: string; }
		declare function getModel(): RowModel;
		declare function getFilters(): FilterState;

		const bad = memo(
			() => [getModel(), getFilters()],
			(model, _filters) => {
				const wrong: string = model.rows;
				return wrong;
			},
		);
		void bad;
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7c_variadic_tuple_memo_soundness")
}

// =============================================================================
// 6. Pool P8b & P8c: Computed Union Key With Spread & Unannotated `let` Compound Assign
// =============================================================================

@(test)
test_w2_p8b_computed_union_key_with_spread :: proc(t: ^testing.T) {
	pos := _w2_check(`
		interface ExtraParams {
			index?: number;
			label?: string;
			[key: string]: unknown;
		}
		function withField(extra: ExtraParams, key: "index" | "label", val: string): ExtraParams {
			return { ...extra, [key]: val };
		}

		// Non-spread computed union key still emits optional named properties.
		function noSpread(key: "a" | "b"): { a?: number; b?: number } {
			return { [key]: 1 };
		}

		void [withField, noSpread];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p8b_computed_union_key_with_spread_positive")
}

@(test)
test_w2_p8c_unannotated_let_compound_assignment_widening :: proc(t: ^testing.T) {
	pos := _w2_check(`
		function formatOrdinal(n: number): string {
			let ordinal;
			switch (n) {
				case 1:
					ordinal = "er";
					break;
				default:
					ordinal = "en";
			}
			ordinal += "a";
			return ordinal;
		}

		const ER = "er";
		const EN = "en";
		function formatOrdinalFromConsts(n: number): string {
			let ordinal;
			switch (n) {
				case 1:
					ordinal = ER;
					break;
				default:
					ordinal = EN;
			}
			ordinal += "a";
			const res: string = ordinal;
			return res;
		}

		function formatTypedString(n: number): string {
			let ordinal: string;
			switch (n) {
				case 1:
					ordinal = "er";
					break;
				default:
					ordinal = "en";
			}
			ordinal += "a";
			return ordinal;
		}

		void [formatOrdinal, formatOrdinalFromConsts, formatTypedString];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p8c_evolving_let_compound_assign_positive")

	// Negative (soundness): explicitly literal-union-annotated `let` MUST still reject `+= "a"`!
	neg := _w2_check(`
		function badLiteralUnion(): "en" | "er" {
			let ordinal: "en" | "er" = "en";
			ordinal += "a";
			return ordinal;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p8c_explicit_literal_union_soundness")
}

// =============================================================================
// 7. Pool P9a & P9c: Void Callback TS7022 Suppression & `for await` `Awaited<T>`
// =============================================================================

@(test)
test_w2_p9a_void_callback_circular_initializer :: proc(t: ^testing.T) {
	pos := _w2_check(`
		declare function subscribe<T>(cb: (v: T) => void): { unsubscribe(): void };
		declare function register<T>(cb: () => void, val: T): { stop(): void; val: T };
		declare function obsSubscribe<T>(observer: { next(v: T): void }): { unsubscribe(): void };

		const sub = subscribe((_v: number) => {
			sub.unsubscribe();
		});
		const reg = register(() => {
			reg.stop();
		}, 42);
		const regExpr = register(() => regExpr.stop(), 42);
		const subObj = obsSubscribe({
			next(_v: string) {
				subObj.unsubscribe();
			},
		});
		void [sub, reg, regExpr, subObj];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p9a_void_callback_no_ts7022")

	// Negative 1 (soundness): non-void callback returning self MUST emit TS7022!
	neg1 := _w2_check(`
		declare function fn1<T>(cb: () => T): T;
		const res1 = fn1(() => res1);
		void res1;
	`)
	defer check_memory_result_destroy(&neg1)
	_w2_expect_code(t, &neg1, diag.DIAG_T_IMPLICIT_ANY, "p9a_non_void_callback_ts7022")

	// Negative 2 (soundness): enclosing `function outer(): void` MUST NOT suppress TS7022 on `fn1(() => res2)`!
	neg2 := _w2_check(`
		declare function fn1<T>(cb: () => T): T;
		function outer(): void {
			const res2 = fn1(() => res2);
			void res2;
		}
		void outer;
	`)
	defer check_memory_result_destroy(&neg2)
	_w2_expect_code(t, &neg2, diag.DIAG_T_IMPLICIT_ANY, "p9a_outer_void_fn_does_not_suppress_ts7022")

	// Negative 3 (soundness): direct self-reference `fn1(res3)` inside `function outer(): void` MUST emit TS7022!
	neg3 := _w2_check(`
		declare function fn2<T>(x: T): T;
		function outer(): void {
			const res3 = fn2(res3);
			void res3;
		}
		void outer;
	`)
	defer check_memory_result_destroy(&neg3)
	_w2_expect_code(t, &neg3, diag.DIAG_T_IMPLICIT_ANY, "p9a_direct_self_ref_in_void_fn_ts7022")
}

@(test)
test_w2_p9c_for_await_generic_awaited :: proc(t: ^testing.T) {
	pos := _w2_check(`
		async function collect<T>(iter: AsyncIterable<T>): Promise<Awaited<T>[]> {
			const out: Awaited<T>[] = [];
			for await (const item of iter) {
				out.push(item);
			}
			return out;
		}

		async function collectConcrete(iter: AsyncIterable<Promise<number>>): Promise<number[]> {
			const out: number[] = [];
			for await (const item of iter) {
				out.push(item);
			}
			return out;
		}

		void [collect, collectConcrete];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p9c_for_await_awaited_positive")

	// Negative (soundness): `Awaited<T>` must NOT be assignable to unrelated `string`!
	neg := _w2_check(`
		async function badCollect<T>(iter: AsyncIterable<T>): Promise<string[]> {
			const out: string[] = [];
			for await (const item of iter) {
				out.push(item);
			}
			return out;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "p9c_for_await_awaited_soundness")
}

// =============================================================================
// 8. Pool P10b & P10d: Throwing Generator `TReturn = never` & Parenthesized Ctor Assign
// =============================================================================

@(test)
test_w2_p10b_throwing_generator_never_return :: proc(t: ^testing.T) {
	pos := _w2_check(`
		function makeGen<T>(ok: boolean, val: T): Generator<string, T> {
			if (ok) {
				return (function* () {
					yield "e";
					return val;
				})();
			}
			return (function* () {
				yield "e";
				throw new Error("boom");
			})();
		}

		const alwaysThrows: Generator<string, number> = (function* () {
			yield "err";
			throw new Error("fatal");
		})();

		void [makeGen, alwaysThrows];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p10b_throwing_generator_never_positive")

	// Negative (soundness): a generator that falls off the end returns `void`, NOT `never`!
	neg := _w2_check(`
		const badGen: Generator<string, number> = (function* () {
			yield "err";
		})();
		void badGen;
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p10b_non_throwing_generator_soundness")
}

@(test)
test_w2_p10d_parenthesized_ctor_var_assignment :: proc(t: ^testing.T) {
	pos := _w2_check(`
		class Dep {}

		class ComputedRefImpl {
			dep: Dep;
			other: Dep;
			constructor() {
				const dep = (this.dep = new Dep());
				const other = this.other = new Dep();
				void [dep, other];
			}
		}

		void ComputedRefImpl;
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "p10d_parenthesized_ctor_assignment_positive")

	// Negative (soundness): missing `this.dep = ...` MUST still report definite assignment error!
	neg := _w2_check(`
		class Dep {}
		class BadComputed {
			dep: Dep;
			constructor() {
				const dep = new Dep();
				void dep;
			}
		}
		void BadComputed;
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_DEFINITE_ASSIGNMENT, "p10d_missing_ctor_assignment_soundness")
}

// =============================================================================
// 9. Pool R4a: Nullish Coalescing `data ?? fallback` on Generic `T` (`remeda`)
// =============================================================================

@(test)
test_w2_r4a_nullish_coalescing_generic :: proc(t: ^testing.T) {
	pos := _w2_check(`
		function defaultTo<T, Fallback>(data: T, fallback: Fallback): (T & {}) | Fallback {
			return data ?? fallback;
		}

		function defaultToOpt<T, Fallback>(data: T | null | undefined, fallback: Fallback): NonNullable<T> | Fallback {
			return data ?? fallback;
		}

		function defaultToConstrained<T extends string | undefined, Fallback>(data: T, fallback: Fallback): (T & {}) | Fallback {
			return data ?? fallback;
		}

		function defaultToNonNull<T extends string>(data: T, fallback: number): T {
			return data ?? fallback;
		}

		void [defaultTo, defaultToOpt, defaultToConstrained, defaultToNonNull];
	`)
	defer check_memory_result_destroy(&pos)
	_w2_expect_ok(t, &pos, "r4a_nullish_coalescing_generic_positive")

	// Negative (soundness): `data ?? fallback` can return `Fallback`, so returning `T & {}` alone MUST fail!
	neg := _w2_check(`
		function badDefaultTo<T, Fallback>(data: T, fallback: Fallback): T & {} {
			return data ?? fallback;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w2_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r4a_nullish_coalescing_generic_soundness")
}
