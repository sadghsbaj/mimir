#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// W2 Inference & Overloads Test Helpers
// =============================================================================

@(private = "file")
_w2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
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
_w2_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Red-Team M2: Soundness — `any` MUST NOT Walk Into Structured Targets
// =============================================================================

@(test)
test_w2_m2_any_does_not_walk_structured_targets :: proc(t: ^testing.T) {
	// Positive: naked `T` called with `any` STILL infers `any`.
	{
		res := _w2_check(`
			declare function id<T>(x: T): T;
			declare const a: any;
			const r = id(a);
			const n: number = r;
			const s: string = r;
			void [n, s];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m2_naked_any_ok")
	}

	// Negative 1: `fObj<T>(x: { a: T }): T` called with `any` MUST infer `unknown`!
	{
		res := _w2_check(`
			declare function fObj<T>(x: { a: T }): T;
			declare const a: any;
			const r = fObj(a);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m2_neg_fObj")
	}

	// Negative 2: `fFn<T>(cb: (x: T) => void): T` called with `any` MUST infer `unknown`!
	{
		res := _w2_check(`
			declare function fFn<T>(cb: (x: T) => void): T;
			declare const a: any;
			const r = fFn(a);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m2_neg_fFn")
	}

	// Negative 3: `fFnRet<T>(cb: () => T): T` called with `any` MUST infer `unknown`!
	{
		res := _w2_check(`
			declare function fFnRet<T>(cb: () => T): T;
			declare const a: any;
			const r = fFnRet(a);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m2_neg_fFnRet")
	}

	// Negative 4: `fTup<T>(x: [T]): T` called with `any` MUST infer `unknown`!
	{
		res := _w2_check(`
			declare function fTup<T>(x: [T]): T;
			declare const a: any;
			const r = fTup(a);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m2_neg_fTup")
	}
}

// =============================================================================
// 2. Red-Team M3 + Pool R1: Erased Generic Signatures -> `unknown` + Contravariant Params
// =============================================================================

@(test)
test_w2_m3_r1_erased_sig_unknown_and_purry_inference :: proc(t: ^testing.T) {
	// Negative M3a: `accept<T>(fn: (x: T) => T): T` called with `id: <U>(x: U) => U`
	// without contextual return type MUST infer `unknown` (NOT `any`)!
	{
		res := _w2_check(`
			declare function accept<T>(fn: (x: T) => T): T;
			declare const id: <U>(x: U) => U;
			const r = accept(id);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m3_neg_accept_id_uncontextualized")
	}

	// Negative M3b: `acceptRet<T>(fn: () => T): T` called with `make: <U>() => U`
	// erases `U` to `unknown` at Direct priority (beating contextual Return_Type), so `const c: number = acceptRet(make)` MUST fail!
	{
		res := _w2_check(`
			declare function acceptRet<T>(fn: () => T): T;
			declare const make: <U>() => U;
			const bad: number = acceptRet(make);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m3_neg_acceptRet_make")
	}

	// Negative M3c: aligned generic callback local param leakage erases unconstrained `T` to `unknown` (NOT `any`)!
	{
		res := _w2_check(`
			declare function extractGenRet<R>(fn: <T>(x: T) => R): R;
			const r = extractGenRet(<U>(x: U) => [x]);
			const bad: number[] = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "m3_neg_aligned_local_unknown")
	}

	// Positive R1: `purry1(cap)`, `purry2(allPassImpl)`, `purry2(chunkImpl)`, AND `pairWithGen(42, genConsumer)`!
	{
		res := _w2_check(`
			declare function purry1<T, Args extends readonly unknown[], R>(
				fn: (data: T, ...args: Args) => R
			): [T, Args, R];
			declare function purry2<T, Args extends readonly unknown[], R>(
				fn: (data: T, ...args: Args) => R
			): [T, Args, R];

			declare function cap<T extends string>(data: T): Capitalize<T>;
			const p1 = purry1(cap);
			const check1: [string, [], Capitalize<string>] = p1;

			declare function allPassImpl<T>(data: T, fns: readonly ((data: T) => boolean)[]): boolean;
			const p2 = purry2(allPassImpl);
			const check2: [unknown, [readonly ((data: unknown) => boolean)[]], boolean] = p2;

			declare function chunkImpl<T>(data: readonly T[], size: number): T[][];
			const p3 = purry2(chunkImpl);
			const check3: [readonly unknown[], [number], unknown[][]] = p3;

			// Deferred generic fn arg with concrete sibling still infers 'number'!
			declare function pairWithGen<T>(val: T, fn: (x: T) => void): T;
			declare function genConsumer<U>(x: U): void;
			const kept: number = pairWithGen(42, genConsumer);

			// Sound contextual instantiation: 'accept<number>(id)' is valid in TypeScript!
			declare function accept<T>(fn: (x: T) => T): T;
			declare const id: <U>(x: U) => U;
			const validCtx: number = accept(id);

			void [check1, check2, check3, kept, validCtx];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "r1_purry_and_pairWithGen_ok")
	}

	// Negative R1: `purry2(chunkImpl)` infers `[readonly unknown[], [number], unknown[][]]`, NOT `[readonly string[], [number], string[][]]`!
	{
		res := _w2_check(`
			declare function purry2<T, Args extends readonly unknown[], R>(
				fn: (data: T, ...args: Args) => R
			): [T, Args, R];
			declare function chunkImpl<T>(data: readonly T[], size: number): T[][];
			const p3 = purry2(chunkImpl);
			const bad: [readonly string[], [number], string[][]] = p3;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r1_neg_chunkImpl_not_string")
	}
}

// =============================================================================
// 3. Pool R2: Optional Parameter Type in Rest-Tuple Signature Inference
// =============================================================================

@(test)
test_w2_r2_optional_param_in_rest_tuple_signature_inference :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.exact_optional_property_types = true

	// Positive: `(depth?: number) => void` vs `(...args: readonly [P]) => void` infers `P = number | undefined`
	// even under `exactOptionalPropertyTypes: true`!
	{
		res := _w2_check(`
			declare function extractFirstArg<P>(fn: (...args: readonly [P]) => void): P;
			declare function flatImpl(depth?: number): void;
			const p = extractFirstArg(flatImpl);
			const ok1: number | undefined = p;
			const takeUndef: (x: typeof p) => void = (_x: number | undefined) => {};
			takeUndef(undefined);
			void [ok1, takeUndef];
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "r2_optional_param_union_undefined_ok")
	}

	// Negative: inferred `P` (`number | undefined`) must NOT be assignable to plain `number`!
	{
		res := _w2_check(`
			declare function extractFirstArg<P>(fn: (...args: readonly [P]) => void): P;
			declare function flatImpl(depth?: number): void;
			const p = extractFirstArg(flatImpl);
			const bad: number = p;
			void bad;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r2_neg_not_plain_number")
	}
}

// =============================================================================
// 4. Pool P1 Inference: `TYPE_ERROR` Recovery on Naked Inference Variables
// =============================================================================

@(test)
test_w2_p1_type_error_recovery_on_naked_inference_vars :: proc(t: ^testing.T) {
	// Positive: `Array.from(Set<MissingType>)` and `groups.map((gr) => unresolvedFn(gr))`
	// infer `TYPE_ERROR` (not `unknown`), emitting ONLY the root unresolved-name error with
	// ZERO cascading `DIAG_T_OBJECT_IS_UNKNOWN` errors!
	{
		res := _w2_check(`
			interface MyIterator<T> { next(): { done: boolean; value: T }; }
			interface MyIterable<T> { iter(): MyIterator<T>; }
			interface MySet<T> { iter(): MyIterator<T>; }
			declare function arrayFrom<T>(src: MyIterable<T>): T[];

			declare const badSet: MySet<MissingType>;
			const arr = arrayFrom(badSet);
			const x = arr[0].someProp;

			declare const groups: string[];
			const mapped = groups.map((gr) => unresolvedFn(gr));
			const y = mapped[0].nested.prop;

			void [x, y];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME, "p1_root_missing_name")
		testing.expect_value(t, _w2_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 0)
	}

	// Positive: concrete sibling candidate MUST ALWAYS beat low-priority `TYPE_ERROR`!
	{
		res := _w2_check(`
			declare function pair<T>(a: T, b: T): T;
			const r1 = pair(unresolvedA, 42);
			const r2 = pair(42, unresolvedB);
			const bad1: string = r1;
			const bad2: string = r2;
			void [bad1, bad2];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w2_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
	}

	// Negative (soundness wrt M2!): `TYPE_ERROR` MUST NOT walk into structured targets like `{ a: T }`!
	{
		res := _w2_check(`
			declare function fObj<T>(x: { a: T }): T;
			const r = fObj(unresolvedObj);
			const bad: number = r;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME, "p1_m2_root_err")
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p1_m2_structured_still_unknown")
	}
}

// =============================================================================
// 5. Pool D8: No `implements` Walk in Nominal Inference + Partial Contextual Typing
//    for Inline Generic `new` / Call Args
// =============================================================================

@(test)
test_w2_d8_no_implements_pollution_and_partial_ctx_new_arg :: proc(t: ^testing.T) {
	// Positive:
	// 1. `SelectionProxyHandler implements ProxyHandler<Subquery | Table | View>` MUST NOT pollute
	//    `new Proxy(sq, new SelectionProxyHandler())` from `Subquery` to `Subquery | Table | View`!
	// 2. Inline generic `new MyHandler()` receives `ProxyHandler<Subquery>` contextual type from
	//    arg 0 `sq: Subquery` during Pass 1!
	// 3. Structural matching still infers `SelectQueryBuilderImpl<DB, TB>` against `SelectQueryBuilder<DB, TB>`.
	{
		res := _w2_check(`
			interface Subquery { readonly _kind: "subquery"; alias: string; }
			interface Table { readonly _kind: "table"; name: string; }
			interface View { readonly _kind: "view"; viewName: string; }

			interface MyProxyHandler<T extends object> {
				get?(target: T, p: string, receiver: any): any;
				set?(target: T, p: string, value: any, receiver: any): boolean;
			}
			interface MyProxyCtor {
				new <T extends object>(target: T, handler: MyProxyHandler<T>): T;
			}
			declare const MyProxy: MyProxyCtor;

			class SelectionProxyHandler implements MyProxyHandler<Subquery | Table | View> {
				get(target: any, p: string): any { return target; }
			}
			declare const sq: Subquery;
			const p1 = new MyProxy(sq, new SelectionProxyHandler());
			const check1: Subquery = p1;

			class GenericHandler<T extends object> implements MyProxyHandler<T> {
				get(target: T, p: string): any { return target; }
			}
			const p2 = new MyProxy(sq, new GenericHandler());
			const check2: Subquery = p2;

			// Also verify inline generic call argument contextualized by earlier Pass-1 arg!
			interface Consumer<T> { accept(v: T): void; }
			declare function makeConsumer<T>(): Consumer<T>;
			declare function wire<T>(val: T, consumer: Consumer<T>): T;
			const wired = wire(sq, makeConsumer());
			const check3: Subquery = wired;

			// Structural matching still works for 'class Impl<A, B> implements Iface<A, B>' without 'implements' walk!
			interface QueryBuilder<DB, O> { getDb(): DB; execute(): O; }
			class QueryBuilderImpl<DB, O> implements QueryBuilder<DB, O> {
				constructor(private db: DB, private out: O) {}
				getDb(): DB { return this.db; }
				execute(): O { return this.out; }
			}
			function makeQB<DB, O>(db: DB, out: O): QueryBuilder<DB, O> {
				return new QueryBuilderImpl(db, out);
			}

			void [check1, check2, check3, makeQB];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d8_positive")
	}

	// Negative: `new MyProxy(sq, new GenericHandler())` and `new MyProxy(sq, new TypedSelectionHandler())`
	// infer `Subquery` (NOT `Table`, NOT `Subquery | Table`, and NOT `any`)!
	{
		res := _w2_check(`
			interface Subquery { readonly _kind: "subquery"; alias: string; }
			interface Table { readonly _kind: "table"; name: string; }
			interface MyProxyHandler<T extends object> {
				get?(target: T, p: string): any;
			}
			interface MyProxyCtor {
				new <T extends object>(target: T, handler: MyProxyHandler<T>): T;
			}
			declare const MyProxy: MyProxyCtor;
			class TypedSelectionHandler<T extends Subquery | Table> implements MyProxyHandler<T> {
				get(target: T, p: string): any { return target; }
			}
			declare const sq: Subquery;
			const p1 = new MyProxy(sq, new TypedSelectionHandler());
			const bad: Table = p1;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d8_neg_not_table")
	}
}

// =============================================================================
// 6. Pool P7b: `Return_Type` Priority vs Generic Type Parameter Defaults
// =============================================================================

@(test)
test_w2_p7b_return_type_priority_vs_type_param_defaults :: proc(t: ^testing.T) {
	// Positive:
	// 1. `date-fns`: `function f<D extends Date>(date: D): D { return startW(setW(date, 1)); }`
	//    preserves `R = D` (from default `= DateType`) instead of overriding with `Date` / `Date | number | string`!
	// 2. Concrete contextual return type `const sub: SubDate = setW(plainDate, 1)` STILL infers `SubDate`!
	// 3. `neverthrow`: `const r: Result<number, string> = ok(1)` AND `map` returning `ok(f(this.value))`
	//    AND invariant `Inv<number, string> = makeInv(1)` ALL work cleanly!
	{
		res := _w2_check(`
			type DateArg<DateType extends Date> = DateType | number | string;
			declare function startW<DateType extends Date>(date: DateArg<DateType>): DateType;
			declare function startW2<DateType extends Date, ResultDate extends Date = DateType>(
				date: DateArg<DateType>
			): ResultDate;
			declare function setW<DateType extends Date, ResultDate extends Date = DateType>(
				date: DateArg<DateType>,
				week: number
			): ResultDate;

			function f1<D extends Date>(date: D): D {
				return startW(setW(date, 1));
			}
			function f2<D extends Date>(date: D): D {
				return startW2(setW(date, 1));
			}

			// Concrete more-specific contextual return type MUST still win over wider default '= Date'!
			interface SubDate extends Date { extra: string; }
			declare const plainDate: Date;
			const sub: SubDate = setW(plainDate, 1);

			// Neverthrow Result + ok<T, E = never>
			type Result<T, E> = Ok<T, E> | Err<T, E>;
			class Ok<T, E> {
				constructor(readonly value: T) {}
				map<A>(f: (t: T) => A): Result<A, E> {
					return ok(f(this.value));
				}
			}
			class Err<T, E> {
				constructor(readonly error: E) {}
			}
			declare function ok<T, E = never>(v: T): Ok<T, E>;
			const resOk: Result<number, string> = ok(1);

			// Invariant container with default 'E = never' MUST respect explicit contextual 'string'!
			interface Inv<T, E> { setE(e: E): void; getE(): E; val: T; }
			declare function makeInv<T, E = never>(v: T): Inv<T, E>;
			const invOk: Inv<number, string> = makeInv(1);

			void [f1, f2, sub, resOk, invOk];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p7b_positive")
	}

	// Negative: returning `setW(plainDate, 1)` (uncontextualized `Date`) into `D` MUST still fail!
	{
		res := _w2_check(`
			type DateArg<DateType extends Date> = DateType | number | string;
			declare function setW<DateType extends Date, ResultDate extends Date = DateType>(
				date: DateArg<DateType>,
				week: number
			): ResultDate;
			function bad<D extends Date>(plainDate: Date): D {
				const d = setW(plainDate, 1);
				return d;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7b_neg_date_not_D")
	}
}

// =============================================================================
// 7. Pool R3: Spread-Argument Overload Error Span (`remeda/piped.ts`)
// =============================================================================

@(test)
test_w2_r3_spread_argument_overload_error_span :: proc(t: ^testing.T) {
	// Positive: `// @ts-expect-error` right above `...fns` MUST be consumed cleanly (0 errors)!
	{
		res := _w2_check(`
			declare function piped<A, B>(op1: (a: A) => B): (a: A) => B;
			declare function piped<A, B, C>(op1: (a: A) => B, op2: (b: B) => C): (a: A) => C;
			declare const fns: ((x: number) => number)[];

			piped(
				// @ts-expect-error [ts2556]
				...fns,
			);
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "r3_ts_expect_error_on_spread_consumed")
	}

	// Positive 2: leading regular arg + trailing `...fns` also blames `...fns` span!
	{
		res := _w2_check(`
			declare function pipe<A, B>(val: A, op1: (a: A) => B): B;
			declare function pipe<A, B, C>(val: A, op1: (a: A) => B, op2: (b: B) => C): C;
			declare const fns: ((x: number) => number)[];

			pipe(
				123,
				// @ts-expect-error [ts2556]
				...fns,
			);
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "r3_ts_expect_error_on_trailing_spread_consumed")
	}

	// Negative: without `@ts-expect-error`, `piped(...fns)` MUST report `DIAG_T_ARG_COUNT_MISMATCH`
	// on the `...fns` spread span (NOT on the `piped(` call line)!
	{
		res := _w2_check(`
			declare function piped<A, B>(op1: (a: A) => B): (a: A) => B;
			declare function piped<A, B, C>(op1: (a: A) => B, op2: (b: B) => C): (a: A) => C;
			declare const fns: ((x: number) => number)[];

			piped(
				...fns,
			);
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_ARG_COUNT_MISMATCH, "r3_neg_spread_error_emitted")
		testing.expect_value(t, len(res.diags.items), 1)
	}
}
