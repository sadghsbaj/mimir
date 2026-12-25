#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_pb3_cfg :: proc(strict: bool = true) -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = strict
	opts.strict_null_checks = strict
	opts.no_implicit_any = strict
	opts.strict_function_types = strict
	cfg.options = opts
	return cfg
}

@(private = "file")
_pb3_check :: proc(src: string, strict: bool = true) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _pb3_cfg(strict), context.allocator)
}

@(private = "file")
_pb3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_pb3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Conditional Types: Parenthesized Infer, Flow Substitutions, Trivial Simplification & Mapped Infer
// =============================================================================

@(test)
test_phase_b_w3_conditional_infer_and_simplification :: proc(t: ^testing.T) {
	// Positive: parenthesized `infer N`, instantiable non-TP flow substitutions (`[A, B]`, `Box<A>`),
	// variance-aware concrete check substitution (`Q<T>` vs `Q2<T>`), trivial `Exclude`/`Extract`,
	// and mapped-type `infer` constraint derivation.
	{
		res := _pb3_check(`
			type IsNumber<T extends number> = T;
			type T1<T> = T extends IsNumber<(infer N)> ? true : false;
			type T2<T> = T extends IsNumber<((infer N))> ? true : false;

			type Bar1<T extends unknown[][]> = T;
			type Foo1<A, B> = [A, B] extends unknown[][] ? Bar1<[A, B]> : "else";
			interface Box<T> { value: T }
			type Bar2<T extends Box<unknown[]>> = T;
			type Foo2<A> = Box<A> extends Box<unknown[]> ? Bar2<Box<A>> : "else";

			type Q<T> = number extends T ? (n: number) => void : never;
			function fn1<T>(arg: Q<T>) { arg(10); }
			type Q2<T> = number extends T ? (cb: (n: number) => void) => void : never;
			function fn2<T>(arg: Q2<T>) {
				function useT(_a: T): void {}
				arg(a => useT(a));
			}

			type MyExclude<T, U> = T extends U ? never : T;
			type MyExtract<T, U> = T extends U ? T : never;
			type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
			const p1 = <Params>(params: MyPick<Params, MyExclude<keyof Params, never>>): Params => params;
			const p2 = <Params>(params: MyPick<Params, MyExtract<keyof Params, keyof Params>>): Params => params;
			function fEx<T>(x: MyExclude<T, never>) { let y: T = x; x = y; return x; }

			type KeysWithoutStringIndex<T> =
				{ [K in keyof T]: string extends K ? never : K } extends { [_ in keyof T]: infer U } ? U : never;
			type RemoveIdxSgn<T> = MyPick<T, KeysWithoutStringIndex<T>>;

			export type Keep = T1<number> | T2<number> | Foo1<number[], string[]> | Foo2<number[]> | RemoveIdxSgn<{ a: number }>;
			void fn1; void fn2; void p1; void p2; void fEx;
		`)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "conditional_infer_and_simplification_positive")
	}

	// Negative: concrete non-instantiable conditional branch error must STILL be reported!
	{
		res := _pb3_check(`
			type MustNum<T extends number> = T;
			type Bad = string extends number ? MustNum<string> : number;
			declare const bad: Bad;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), "concrete invalid type arg in conditional branch must still emit T3144")
	}
}

// =============================================================================
// 2. Type-Parameter Constraint Cycles, Two-Pass Defaults & Mapped/Indexed Algebra
// =============================================================================

@(test)
test_phase_b_w3_tparam_bounds_and_mapped_algebra :: proc(t: ^testing.T) {
	// Positive: self-referential constraint (`T extends { x: Map<T["x"]> }`), two-pass constraint
	// before default (`QueryHandler`), filtering key-remapping `Values<M>`, intersection of mapped
	// indexed access, `U <: { [P in keyof U]: U[keyof U] }`, partial non-homomorphic mapped target,
	// and finite-union-key indexed-access writing.
	{
		res := _pb3_check(`
			type Fns = Record<string, (...params: unknown[]) => unknown>;
			type M<T extends Fns> = { [K in keyof T]: T[K] };
			function fnSelf<T extends { x: M<T["x"]> }>(v: T): T["x"] { return v.x; }

			type Ordering<TOrderBy extends string> = { orderBy: TOrderBy };
			type Query<TOrderBy extends string> = { order?: Ordering<TOrderBy> };
			type QueryHandler<
				TQuery extends Query<TOrderBy>,
				TOrderBy extends string = NonNullable<TQuery["order"]>["orderBy"]
			> = { q: TQuery; o: TOrderBy };

			type Values<T> = T[keyof T];
			type ProvidedActor = { src: string; logic: unknown };
			interface StateMachineConfig<TActors extends ProvidedActor> { invoke: { src: TActors["src"] } }
			declare function setup<TActors extends Record<string, unknown>>(): StateMachineConfig<
				Values<{ [K in keyof TActors as K & string]: { src: K; logic: TActors[K] } }>
			>;

			type ExtSvc<T> = { [K in keyof T]: T[K] & { __mode?: string } };
			type Svc<T> = { [K in keyof T]: T[K] & { id?: string } };
			function useSvc<T>(s: ExtSvc<T> & Svc<T>, k: keyof T) {
				const m = s[k];
				const a = m.__mode;
				const b = m.id;
				return [a, b];
			}

			type MyMap<T> = { [P in keyof T]: T[keyof T] };
			function toMyMap<U>(arg: U): MyMap<U> { return arg; }

			type Errors<D> = { readonly [K in keyof D | "base"]?: string[] };
			function getErrors<D>(): Errors<D> { return { base: ["err"] }; }

			function writeUnionIdx<K extends "a" | "b">(x: ({ a: string } & { b: string })[K], y: string) {
				x = y;
				return x;
			}

			export type Keep = QueryHandler<Query<"asc">>;
			void fnSelf; void setup; void useSvc; void toMyMap; void getErrors; void writeUnionIdx;
		`)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "tparam_bounds_and_mapped_algebra_positive")
	}

	// Negative: invalid write to finite-union-key indexed access (`number` to `({ a: string } & { b: string })[K]`)
	// and invalid extra key on partial non-homomorphic mapped type MUST still error!
	{
		res := _pb3_check(`
			function writeBad<K extends "a" | "b">(x: ({ a: string } & { b: string })[K], y: number) {
				x = y;
				return x;
			}
			void writeBad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "incompatible write to union-key indexed access must error")
	}
	{
		res := _pb3_check(`
			type Errors<D> = { readonly [K in keyof D | "base"]?: string[] };
			function badErrors<D>(): Errors<D> { return { base: [123] }; }
			void badErrors;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "incompatible value on partial non-homomorphic mapped type must error")
	}
}

// =============================================================================
// 3. Relater: Generic Constraints, Never Rest, ArrayLike, Optional Indexers, Excess & Unions
// =============================================================================

@(test)
test_phase_b_w3_relater_signatures_indexers_and_unions :: proc(t: ^testing.T) {
	// Negative 1: generic signature with stricter type-parameter constraint MUST NOT assign to looser target!
	{
		res := _pb3_check(`
			let f = function <T, S extends T>(x: T, y: S): void { x = y; };
			let g = function <T, S>(x: T, y: S): void {};
			g = f;
			void g;
		`, strict = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "stricter generic constraint must reject assignment")
	}

	// Negative 2: `(...args: never) => void` rest element is `never`, NOT `any`!
	{
		res := _pb3_check(`
			function test<T extends any[]>() {
				const fn1: (cb: (x: string, ...rest: T) => void) => void = (_cb) => {};
				const fn2: (cb: (...args: never) => void) => void = fn1;
				void fn2;
			}
			void test;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "never rest param must reject contravariant string param")
	}

	// Negative 3: callable function `() => void` MUST NOT assign to numeric-indexed `ArrayLike<any>`!
	{
		res := _pb3_check(`
			interface MyArrayLike<T> { readonly length: number; readonly [n: number]: T; }
			function func() {}
			const arr: MyArrayLike<any> = func;
			void arr;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "function must not assign to ArrayLike<any>")
	}

	// Positive: clamping return-only generic `<T extends string>() => T` <: `() => unknown`,
	// optional property against string index signature, excess prop with conditional intersection,
	// discriminated union split on `{ foo?: number | undefined }`, method bivariant callback,
	// and `Partial<T>` mutual assignability under non-strict mode!
	{
		res := _pb3_check(`
			declare const retGen: <T extends string>() => T;
			const retUnknown: () => unknown = retGen;

			interface RecOfRec { [k: string]: RecOfRec }
			declare const maybeObj: { foo?: RecOfRec };
			const r: RecOfRec = maybeObj;

			type CondObj<K> = K extends unknown ? { a: number } : unknown;
			const makeDef = <K,>(x: K): CondObj<K> & { x: K } => ({ a: 1, x });

			const uItem: { foo?: undefined } | { foo: number } = null as any as { foo?: number | undefined };

			interface ReduceSrc { reduce(cb: (p: number, c: number) => number): number }
			interface ReduceTgt { reduce(cb: (p: unknown, c: unknown) => unknown): unknown }
			declare const rSrc: ReduceSrc;
			const rTgt: ReduceTgt = rSrc;

			void retUnknown; void r; void makeDef; void uItem; void rTgt;
		`)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "relater_positive_suite")
	}
	{
		res := _pb3_check(`
			interface Foo { a: number; b: number; bar: string }
			interface ObjContaining<T> { new (sample: Partial<T>): Partial<T> }
			declare let cafoo: ObjContaining<{ a: number; foo: number }>;
			declare let cfoo: ObjContaining<Foo>;
			cfoo = cafoo;
			cafoo = cfoo;
			void cfoo; void cafoo;
		`, strict = false)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "partial_variance_structural_fallback")
	}
}

// =============================================================================
// 4. Generic Inference, Capture-Avoiding Signatures & Variadic Rest Spreads
// =============================================================================

@(test)
test_phase_b_w3_inference_and_overloads :: proc(t: ^testing.T) {
	// Positive: co/contravariant candidate resolution (`cast(b, isC)`, `every(modifiers, isModifier)`),
	// nullable object common supertype, same-enum union literal combining, non-excess constraint clamping,
	// primitive vs `Array<T>` literal preservation, higher-order `A[B]` vs `T[K]`, outer TP in homomorphic
	// mapped type (`Funcs<A, B>`), capture-avoiding `Cons<U>.map<U>`, deferred Pass 2 fixing, and variadic spread!
	{
		res := _pb3_check(`
			interface A { a: string }
			interface B extends A { b: string }
			interface C extends A { c: string }
			declare function cast<T, U extends T>(x: T, test: (x: T) => x is U): U;
			declare function isC(x: A): x is C;
			declare const bVal: B;
			const cRes: C = cast(bVal, isC);

			declare function every<T, U extends T>(arr: readonly T[], cb: (el: T) => el is U): arr is readonly U[];
			declare const bcArr: readonly B[] | readonly C[];
			every(bcArr, isC);

			function equal<T>(_a: T, _b: T) {}
			type Base = { foo: string };
			type Der = { foo: string; bar: number };
			declare const v: any;
			equal(v as undefined | Der, v as Base);

			enum E { A, B, C }
			interface BoxE<T extends E> { type: T }
			function takeE<T extends E>(_x: BoxE<T>) {}
			declare const eUnion: BoxE<E.A | E.B> | BoxE<E.C>;
			takeE(eUnion);

			interface Item { name: string }
			declare function pickItem<T extends Item>(x?: T, y?: T): T;
			const z6 = pickItem({ name: "abc", a: 5 }, { name: "def", b: 5 });

			declare function nestedUnion<K extends string>(a: { fields: K | K[] }): Record<K, string>;
			declare function hasZ(arg: { z: string }): void;
			hasZ(nestedUnion({ fields: "z" }));
			hasZ(nestedUnion({ fields: ["z", "y"] }));

			declare function getProp<U, Y extends keyof U>(x: U, y: Y): U[Y];
			declare function findProp<T, K extends keyof T>(o: T[K]): [T, K];
			function impl<Obj, Key extends keyof Obj>(o: Obj, k: Key) {
				return findProp(getProp(o, k));
			}

			type Funcs<P, Q extends Record<string, unknown>> = {
				[K in keyof Q]: { fn: (a: P, b: Q) => void; thing: Q[K] }
			};
			declare function makeFuncs<P, Q extends Record<string, unknown>>(fns: Funcs<P, Q>): [P, Q];
			const mf = makeFuncs({ bar: { fn: (_a: string) => {}, thing: "asd" } });

			interface IList<X> { map<Y>(f: (t: X) => Y): IList<Y> }
			class Nil<X> implements IList<X> {
				map<Y>(_f: (t: X) => Y): IList<Y> { return null as any; }
			}
			class Cons<T> implements IList<T> {
				map<U>(_f: (t: T) => U): IList<U> {
					return this.foldRight(new Nil<U>(), (_t, _acc) => new Cons<U>());
				}
				foldRight<Acc>(_z: Acc, _f: (t: T, acc: Acc) => Acc): Acc { return null as any; }
			}

			declare function usePriv<T extends unknown[]>(...args: T): T;
			const fwd = <T extends unknown[]>(...args: T) => usePriv(...args);

			declare function fSelfCon<T>(cb: <S extends Array<S>>(x: S) => T): T;
			const xSelfCon: any[] = fSelfCon(x => x);

			void cRes; void z6; void impl; void mf; void Cons; void fwd; void xSelfCon;
		`)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "inference_and_overloads_positive")
	}

	// Positive: deferred Pass 2 fixing (`pf1` contributes `any` to `T` before `pf2` reads `T`).
	{
		res := _pb3_check(`
			function f<T, U>(t1: T, _u1: U, _pf1: (u2: U) => T, pf2: (t2: T) => U): [T, U] { return [t1, pf2(t1)]; }
			interface A { a: A }
			interface B extends A { b: any }
			declare const a: A;
			declare const b: B;
			const d = f(a, b, u2 => u2.b, t2 => t2);
			void d;
		`, strict = false)
		defer check_memory_result_destroy(&res)
		_pb3_expect_ok(t, &res, "deferred_pass2_fixing")
	}

	// Negative: widened conflicting primitive literal candidates (`bar(1, "")`, `g("", 3, a => a)`) MUST error!
	{
		res := _pb3_check(`
			function bar<T>(_a: T, _b: T) {}
			bar(1, "");
		`, strict = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "bar(1, \"\") must emit TS2345")
	}
	{
		res := _pb3_check(`
			declare function g<T>(a: T, b: T, c: (t: T) => T): T;
			g("", 3, a => a);
		`, strict = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb3_has_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "g(\"\", 3, a => a) must emit TS2345")
	}
}
