#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// W1 Inference, Relater & Flow Narrowing Test Helpers
// =============================================================================

@(private = "file")
_w1_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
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
_w1_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w1_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w1_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w1_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Pool T1 (`tanstack-table`): Deferred Generic Fn Args + Empty Variadic Rest
//    + No Erased Contravariant Pollution
// =============================================================================

@(test)
test_w1_t1_generic_fn_arg_and_empty_variadic_rest :: proc(t: ^testing.T) {
	// Positive: both `call(b, f)` and `callRev(f, b)` infer `TObj = Table<User>`, `TArgs = []`,
	// and instantiate generic `f<TData>` against `(table: Table<User>) => RowModel<User>`,
	// plus non-empty variadic rest `call(b, fWithArg, "k")`!
	{
		res := _w1_check(`
			interface User { id: number; name: string; }
			interface Table<TData> { data: TData[]; }
			interface RowModel<TData> { rows: TData[]; }

			declare function call<TObj, TArgs extends any[], TRet>(
				obj: TObj,
				fn: (obj: TObj, ...args: TArgs) => TRet,
				...args: TArgs
			): TRet;

			declare function callRev<TObj, TArgs extends any[], TRet>(
				fn: (obj: TObj, ...args: TArgs) => TRet,
				obj: TObj,
				...args: TArgs
			): TRet;

			declare function getCoreRowModel<TData>(table: Table<TData>): RowModel<TData>;
			declare function getFilteredRowModel<TData, TKey extends string>(
				table: Table<TData>,
				key: TKey
			): { rows: TData[]; key: TKey };

			declare const userTable: Table<User>;
			const m1 = call(userTable, getCoreRowModel);
			const m2 = callRev(getCoreRowModel, userTable);
			const r1: User[] = m1.rows;
			const r2: User[] = m2.rows;

			const m3 = call(userTable, getFilteredRowModel, "name");
			const r3: User[] = m3.rows;
			const k3: string = m3.key;

			// Uninstantiated generic fn must NOT pollute outer type param with erased contravariant unknown.
			declare function pairWithGen<T>(val: T, fn: (x: T) => void): T;
			declare function genConsumer<U>(x: U): void;
			const kept: number = pairWithGen(42, genConsumer);

			void [r1, r2, r3, k3, kept];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "t1_positive")
	}

	// Negative: inferred `RowModel<User>` must NOT be assignable to `RowModel<string>`.
	{
		res := _w1_check(`
			interface User { id: number; }
			interface Table<TData> { data: TData[]; }
			interface RowModel<TData> { rows: TData[]; }

			declare function callRev<TObj, TArgs extends any[], TRet>(
				fn: (obj: TObj, ...args: TArgs) => TRet,
				obj: TObj,
				...args: TArgs
			): TRet;
			declare function getCoreRowModel<TData>(table: Table<TData>): RowModel<TData>;
			declare const userTable: Table<User>;

			const m = callRev(getCoreRowModel, userTable);
			const bad: RowModel<string> = m;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "t1_negative")
	}
}

// =============================================================================
// 2. Pool P5 (`neverthrow`): Nominal Union Inference + Aligned Generic Methods
// =============================================================================

@(test)
test_w1_p5_neverthrow_result_union_and_generic_method_inference :: proc(t: ^testing.T) {
	// Positive: `Ok<number, string>` against `Result<T, E> = Ok<T, E> | Err<T, E>` matches
	// `Ok` nominally without structural pollution from `Err`, and aligned generic methods
	// (`andThen<U, F>(...): Result<U, E | F>`) cancel `F` cleanly!
	{
		res := _w1_check(`
			type Result<T, E> = Ok<T, E> | Err<T, E>;
			class Ok<T, E> {
				readonly value: T;
				constructor(v: T) { this.value = v; }
				isOk(): this is Ok<T, E> { return true; }
				map<A>(f: (t: T) => A): Result<A, E> { return new Ok(f(this.value)); }
				andThen<U, F>(f: (t: T) => Result<U, F>): Result<U, E | F> { return f(this.value); }
			}
			class Err<T, E> {
				readonly error: E;
				constructor(e: E) { this.error = e; }
				isOk(): this is Ok<T, E> { return false; }
				map<A>(_f: (t: T) => A): Result<A, E> { return new Err(this.error); }
				andThen<U, F>(_f: (t: T) => Result<U, F>): Result<U, E | F> { return new Err(this.error); }
			}

			declare function unwrapResult<T, E>(r: Result<T, E>): [T, E];
			declare const okVal: Ok<number, string>;
			declare const unionVal: Ok<number, string> | Err<boolean, Error>;

			const [t1, e1] = unwrapResult(okVal);
			const checkT1: number = t1;
			const checkE1: string = e1;

			const [t2, e2] = unwrapResult(unionVal);
			const checkT2: number | boolean = t2;
			const checkE2: string | Error = e2;

			// Direct generic method structural inference with matching type param counts (andThen<U, F>).
			interface HasAndThen<T, E> {
				andThen<U, F>(f: (t: T) => Result<U, F>): Result<U, E | F>;
			}
			declare function extractFromAndThen<T, E>(x: HasAndThen<T, E>): [T, E];
			const [t3, e3] = extractFromAndThen(okVal);
			const checkT3: number = t3;
			const checkE3: string = e3;

			void [checkT1, checkE1, checkT2, checkE2, checkT3, checkE3];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "p5_positive")
	}

	// Negative: inferred `E` is `string`, NOT `number`.
	{
		res := _w1_check(`
			type Result<T, E> = Ok<T, E> | Err<T, E>;
			class Ok<T, E> {
				readonly value: T;
				constructor(v: T) { this.value = v; }
				andThen<U, F>(f: (t: T) => Result<U, F>): Result<U, E | F> { return f(this.value); }
			}
			class Err<T, E> {
				readonly error: E;
				constructor(e: E) { this.error = e; }
				andThen<U, F>(_f: (t: T) => Result<U, F>): Result<U, E | F> { return new Err(this.error); }
			}
			declare function unwrapErr<T, E>(r: Result<T, E>): E;
			declare const okVal: Ok<number, string>;
			const bad: number = unwrapErr(okVal);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p5_negative")
	}
}

// =============================================================================
// 3. Pool P12 (`date-fns`) + Pool D8 (`drizzle-orm`): Source Type_Parameter
//    Constraint Unwrapping & Low-Priority `any` Inference
// =============================================================================

@(test)
test_w1_p12_d8_source_tparam_constraint_and_any_inference :: proc(t: ^testing.T) {
	// Positive: P12 source Type_Parameter constrained to `ContextFn<DateType>` infers `T = DateType`;
	// D8 `(...args: [any]) => primary.transaction(...args)` infers `any` (not `unknown`), while
	// concrete candidates STILL beat low-priority `any`!
	{
		res := _w1_check(`
			// P12: source Type_Parameter constraint unwrapping against Object target
			interface ContextFn<DateType extends Date> {
				(value: number): DateType;
			}
			declare function extractDate<T extends Date>(ctx: ContextFn<T>): T;
			function useCtx<D extends Date, C extends ContextFn<D>>(ctx: C): D {
				return extractDate(ctx);
			}

			// D8: (...args: [any]) => primary.transaction(...args) yields Promise<any>
			interface Tx { query(sql: string): void; }
			interface DB {
				transaction<T>(cb: (tx: Tx) => Promise<T>): Promise<T>;
			}
			declare const primary: DB;
			const wrapped = (...args: [any]) => primary.transaction(...args);
			async function checkWrapped() {
				const res = await wrapped(async () => 123);
				const asStr: string = res; // any is assignable to string (unknown would fail!)
				void asStr;
			}

			// Concrete candidate MUST still beat low-priority any!
			interface Box<T> { value: T; }
			declare function pick<T>(box: Box<T>, fallback: T): T;
			declare const anyVal: any;
			const numRes: number = pick(anyVal, 42);

			void [useCtx, checkWrapped, numRes];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "p12_d8_positive")
	}

	// Negative: concrete `42` beats low-priority `any` in `pick(anyVal, 42)`, so result is `number`, NOT `string`!
	{
		res := _w1_check(`
			interface Box<T> { value: T; }
			declare function pick<T>(box: Box<T>, fallback: T): T;
			declare const anyVal: any;
			const bad: string = pick(anyVal, 42);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d8_concrete_wins_negative")
	}
}

// =============================================================================
// 4. Pool R4 (`remeda`): Top Signature Check (`(...args: any[]) => any | unknown`)
// =============================================================================

@(test)
test_w1_r4_top_signature_check :: proc(t: ^testing.T) {
	// Positive: arbitrary generic / `this`-typed / predicate / `never`-param functions
	// are assignable to `(...args: any[]) => any` and `(...args: any[]) => unknown`.
	{
		res := _w1_check(`
			type AnyFn = (...args: any[]) => any;
			type UnknownFn = (...args: any[]) => unknown;

			declare function withThis(this: { id: number }, x: string): number;
			declare function genPred<T extends string>(x: T): x is T;
			declare function neverParam(x: never): boolean;

			const a1: AnyFn = withThis;
			const a2: AnyFn = genPred;
			const a3: AnyFn = neverParam;
			const u1: UnknownFn = withThis;
			const u2: UnknownFn = genPred;
			const u3: UnknownFn = neverParam;

			void [a1, a2, a3, u1, u2, u3];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "r4_positive")
	}

	// Negative 1: `(...args: any[]) => number` is NOT a top signature!
	{
		res := _w1_check(`
			const bad: (...args: any[]) => number = (): string => "nope";
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r4_neg_return_number")
	}

	// Negative 2: `(x: any, ...r: any[]) => any` is NOT a top signature (`(x: never) => number`
	// passes `(...args: any[]) => any` via top signature, but MUST fail `(x: any, ...r: any[]) => any`
	// and `(...args: any[]) => void` because `any` is not assignable to `never` contravariantly!).
	{
		res := _w1_check(`
			declare function neverParam(x: never): number;
			const bad: (x: any, ...r: any[]) => any = neverParam;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r4_neg_leading_param")
	}

	// Negative 2b: `(...args: any[]) => void` is NOT a top signature!
	{
		res := _w1_check(`
			declare function neverParam(x: never): number;
			const bad: (...args: any[]) => void = neverParam;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r4_neg_void_return")
	}

	// Negative 3: `abstract new () => Foo` must NOT be assignable to non-abstract `new (...args: any[]) => any`!
	{
		res := _w1_check(`
			abstract class Base { abstract run(): void; }
			const bad: new (...args: any[]) => any = Base;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r4_neg_abstract_ctor")
	}
}

// =============================================================================
// 5. Pool R5 (`remeda`): Single Arg Assignability Error Per Call
// =============================================================================

@(test)
test_w1_r5_single_arg_assignability_error_per_call :: proc(t: ^testing.T) {
	// Multiple bad args emit ONLY 1 `DIAG_T_ARG_NOT_ASSIGNABLE`, while still checking
	// nested property errors inside later argument expressions!
	{
		res := _w1_check(`
			declare function take3(a: number, b: string, c: boolean): void;
			declare const obj: { ok: number };
			take3("bad1", obj.missingProp, 123);
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 1)
		_w1_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "r5_nested_arg_still_checked")
	}

	// Also applies when a non-array tuple rest parameter follows an already-failed fixed arg.
	{
		res := _w1_check(`
			declare function takeRest(a: number, ...rest: [string, boolean]): void;
			takeRest("bad1", 999, "badRest");
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// 6. Pool P11 (`xstate`/`yup`/`radashi`): `unknown <: {} | null | undefined`
//    & `U !== undefined` / `U != null` Narrowing
// =============================================================================

@(test)
test_w1_p11_unknown_to_empty_obj_null_undef_and_tparam_narrowing :: proc(t: ^testing.T) {
	// Positive: `unknown` and unconstrained `T` <: `{} | null | undefined`;
	// `u !== undefined` -> `U & ({} | null)`; `u != null` -> `NonNullable<U>`;
	// sequential `u !== undefined` + `u !== null` -> `NonNullable<U>`.
	{
		res := _w1_check(`
			declare const unk: unknown;
			const a: {} | null | undefined = unk;

			function genericCheck<U>(u: U) {
				const all: {} | null | undefined = u;
				if (u !== undefined) {
					const notUndef: {} | null = u;
					const stillU: U = u;
					const inter: U & ({} | null) = u;
					if (u !== null) {
						const nonNull: NonNullable<U> = u;
						const emptyObj: {} = u;
						void [nonNull, emptyObj];
					}
					void [notUndef, stillU, inter];
				}
				if (u != null) {
					const nn: NonNullable<U> = u;
					const eo: {} = u;
					const stillU2: U = u;
					void [nn, eo, stillU2];
				}
				void all;
			}
			void [a, genericCheck];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "p11_positive")
	}

	// Negative 1: `unknown` is NOT assignable to `{} | null` (missing `undefined`).
	{
		res := _w1_check(`
			declare const unk: unknown;
			const bad: {} | null = unk;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p11_neg_missing_undef")
	}

	// Negative 2: `unknown` is NOT assignable to `string | null | undefined`.
	{
		res := _w1_check(`
			declare const unk: unknown;
			const bad: string | null | undefined = unk;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p11_neg_not_empty_obj")
	}

	// Negative 3: `u !== undefined` on unconstrained `U` is NOT assignable to `{}` (could still be `null`).
	{
		res := _w1_check(`
			function badCheck<U>(u: U) {
				if (u !== undefined) {
					const bad: {} = u;
					void bad;
				}
			}
			void badCheck;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p11_neg_still_nullable")
	}
}

// =============================================================================
// 7. Pool T3 (`tanstack-table` + Soundness): Intersection Index Signatures
// =============================================================================

@(test)
test_w1_t3_intersection_index_signature_checking :: proc(t: ^testing.T) {
	// Positive: implicitly indexable anonymous intersections, merged property narrowing,
	// and explicit index signature constituent.
	{
		res := _w1_check(`
			type NumPair = { a: number } & { b: number };
			declare const p: NumPair;
			const r1: Record<string, number> = p;
			const r2: { a: number; b: number; [k: string]: number } = p;

			// Merged property a is (number | string) & number = number!
			type NarrowedMerge = { a: number | string } & { a: number; b: number };
			declare const nm: NarrowedMerge;
			const r3: Record<string, number> = nm;

			// Explicit index signature constituent covers target index signature.
			declare const withIdx: Record<string, number> & { extra: number };
			const r4: Record<string, number> = withIdx;

			// Permissive { [k: string]: any } accepts interface intersections.
			interface IFoo { a: number; }
			declare const ifooInter: IFoo & { b: string };
			const r5: Record<string, any> = ifooInter;

			void [r1, r2, r3, r4, r5];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "t3_positive")
	}

	// Negative 1 (soundness!): `{ a: number } & { b: string }` must NOT pass `Record<string, number>`!
	{
		res := _w1_check(`
			declare const mixed: { a: number } & { b: string };
			const bad: Record<string, number> = mixed;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "t3_neg_mixed_prop_type")
	}

	// Negative 2 (soundness!): `interface` constituent lacks implicit index signature!
	{
		res := _w1_check(`
			interface IFoo { a: number; }
			declare const inter: IFoo & { b: number };
			const bad: Record<string, number> = inter;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "t3_neg_interface_not_implicit")
	}
}

// =============================================================================
// 8. Pool D5a (`drizzle-orm`) + Pool P14 (`xstate`): Key-Remapped `as` &
//    Conditional Mapped Templates vs Index Signatures
// =============================================================================

@(test)
test_w1_d5a_p14_remapped_and_conditional_mapped_index_sigs :: proc(t: ^testing.T) {
	// Positive: D5a key-remapped `as` filters (`T[K] extends Col ? K : never` and
	// `K extends string ? `col_${K}` : never`) + P14 `ProvidedSourceMap<TActorMap, TProvided>`.
	{
		res := _w1_check(`
			interface Col { colName: string; }
			type FilterCols<T extends Record<string, unknown>> = {
				[K in keyof T as T[K] extends Col ? K : never]: T[K];
			};
			type PrefixCols<T> = {
				[K in keyof T as K extends string ? ` + "`col_${K}`" + ` : never]: Col;
			};

			function checkD5a<T extends Record<string, unknown>>(
				filtered: FilterCols<T>,
				prefixed: PrefixCols<T>
			) {
				const a: Record<string, Col> = filtered;
				const b: { [k: ` + "`col_${string}`" + `]: Col } = prefixed;
				void [a, b];
			}

			// P14: XState ProvidedSourceMap<TActorMap, TProvided>
			interface ActorLogic { send(ev: string): void; }
			type ProvidedSourceMap<
				TActorMap extends Record<string, ActorLogic>,
				TProvided extends Record<string, ActorLogic>
			> = {
				[K in keyof TActorMap]: K extends keyof TProvided ? TProvided[K] : TActorMap[K];
			};
			function checkP14<
				TActorMap extends Record<string, ActorLogic>,
				TProvided extends Record<string, ActorLogic>
			>(m: ProvidedSourceMap<TActorMap, TProvided>) {
				const r: Record<string, ActorLogic> = m;
				void r;
			}
			void [checkD5a, checkP14];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "d5a_p14_positive")
	}

	// Negative 1 (soundness): filtered string values must NOT assign to `Record<string, number>`.
	{
		res := _w1_check(`
			type OnlyStrings<T extends Record<string, unknown>> = {
				[K in keyof T as T[K] extends string ? K : never]: T[K];
			};
			function badD5a<T extends Record<string, unknown>>(m: OnlyStrings<T>) {
				const bad: Record<string, number> = m;
				void bad;
			}
			void badD5a;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d5a_neg_value_mismatch")
	}

	// Negative 2 (soundness): remapped key `other_${K}` must NOT satisfy `{ [k: `col_${string}`]: number }`.
	{
		res := _w1_check(`
			type OtherKeys<T> = {
				[K in keyof T as K extends string ? ` + "`other_${K}`" + ` : never]: number;
			};
			function badKeys<T>(m: OtherKeys<T>) {
				const bad: { [k: ` + "`col_${string}`" + `]: number } = m;
				void bad;
			}
			void badKeys;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d5a_neg_key_mismatch")
	}
}

// =============================================================================
// 9. Pool D7 (`drizzle-orm`): Flow Narrowing of `.Conditional` (`typeof === 'object'`)
//    & Negated Type-Predicate on `Type_Parameter`
// =============================================================================

@(test)
test_w1_d7_conditional_typeof_and_negated_predicate_on_tparam :: proc(t: ^testing.T) {
	// Positive: `typeof x === 'object' && x !== null` on deferred `.Conditional`,
	// and false-branch negated type-predicate `if (isSQL(x)) return;` on `T extends Col | SQL`.
	{
		res := _w1_check(`
			interface Col { colName: string; }
			interface SQL { sqlText: string; }
			declare function isSQL(v: unknown): v is SQL;

			type MaybeCol<T> = T extends true ? Col : string | null;
			function narrowCond<T>(x: MaybeCol<T>) {
				if (typeof x === "object" && x !== null) {
					const name: string = x.colName;
					void name;
				}
			}

			function narrowTParam<T extends Col | SQL>(x: T): string {
				if (isSQL(x)) {
					return x.sqlText;
				}
				return x.colName;
			}

			void [narrowCond, narrowTParam];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "d7_positive")
	}

	// Negative: in the false branch of `if (isSQL(x))`, accessing `x.sqlText` MUST fail!
	{
		res := _w1_check(`
			interface Col { colName: string; }
			interface SQL { sqlText: string; }
			declare function isSQL(v: unknown): v is SQL;
			function badNegPred<T extends Col | SQL>(x: T): string {
				if (isSQL(x)) {
					return x.sqlText;
				}
				return x.sqlText;
			}
			void badNegPred;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "d7_neg_false_branch_excluded")
	}
}

// =============================================================================
// 10. Pool P16 (`xstate`) + Perf Opt 3c & 6c: Concrete `.Mapped` Spreads,
//     `could_contain_type_variables`, and `is_deeply_nested_type` Fast-Skip
// =============================================================================

@(test)
test_w1_p16_mapped_could_contain_type_vars_and_spread :: proc(t: ^testing.T) {
	// Positive: `Omit<Snapshot, 'output'>` is concrete (`could_contain_type_variables == false`),
	// so `{ ...s, status: 'done' }` preserves all concrete properties of `s`!
	{
		res := _w1_check(`
			interface Snapshot {
				status: string;
				value: number;
				context: { count: number };
				output: boolean;
			}
			type PublicSnapshot = Omit<Snapshot, "output">;
			declare const s: PublicSnapshot;
			const next = { ...s, status: "done" };
			const v: number = next.value;
			const cnt: number = next.context.count;
			const st: string = next.status;

			// Also verify optional/nullable union spread over concrete Omit!
			declare const maybeS: PublicSnapshot | undefined;
			const optNext = { ...maybeS, extra: 1 };
			const optV: number | undefined = optNext.value;

			// Generic Omit<T, "output"> MUST still contain type variables!
			function genOmit<T extends Snapshot>(g: Omit<T, "output">): Omit<T, "output"> {
				return g;
			}

			void [v, cnt, st, optV, genOmit];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "p16_positive")

		// Direct API verification of `could_contain_type_variables` on concrete vs generic `.Mapped`.
		c := res.checker
		if c != nil && c.pb != nil {
			for sym_id := 1; sym_id < len(c.pb.symbols); sym_id += 1 {
				sym := &c.pb.symbols[sym_id]
				if atom_str(c, sym.name) == "s" {
					s_t := get_type_of_symbol(c, binder.Symbol_Id(sym_id))
					testing.expect(t, !could_contain_type_variables(c, s_t), "concrete Omit<Snapshot, 'output'> must NOT contain type variables")
					break
				}
			}
		}
	}

	// Negative: omitted property `'output'` must NOT exist on `{ ...s, status: 'done' }`!
	{
		res := _w1_check(`
			interface Snapshot { status: string; value: number; output: boolean; }
			declare const s: Omit<Snapshot, "output">;
			const next = { ...s, status: "done" };
			const bad = next.output;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "p16_neg_omitted_prop")
	}

	// Opt 3c: `is_deeply_nested_type` fast-skips plain objects without `alias_symbol`
	// while still terminating recursive `.Mapped` / `.Conditional` aliases!
	{
		res := _w1_check(`
			interface Plain { a: number; b: string; }
			declare const p: Plain;

			type DeepMap<T> = { [K in keyof T]: DeepMap<{ inner: T[K] }> };
			declare const dm1: DeepMap<{ a: number }>;
			declare const dm2: DeepMap<{ a: string }>;
			const checkRec: DeepMap<{ a: number }> = dm1;
			void [p, dm2, checkRec];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "opt3c_recursive_mapped_ok")

		c := res.checker
		if c != nil && c.pb != nil {
			plain_t := ct.TYPE_NONE
			for sym_id := 1; sym_id < len(c.pb.symbols); sym_id += 1 {
				sym := &c.pb.symbols[sym_id]
				if atom_str(c, sym.name) == "p" {
					plain_t = get_type_of_symbol(c, binder.Symbol_Id(sym_id))
					break
				}
			}
			testing.expect(t, plain_t != ct.TYPE_NONE, "found plain type")
			if plain_t != ct.TYPE_NONE {
				stack := [4]ct.Type_Id{plain_t, plain_t, plain_t, plain_t}
				testing.expect(t, !is_deeply_nested_type(c, plain_t, stack[:], 3), "plain non-recursive interface must fast-skip")
			}
		}
	}
}
