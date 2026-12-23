#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Final Polish Track F3 Test Helpers
// =============================================================================

@(private = "file")
_f3_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_f3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_f3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s span=%v..%v expected=%q found=%q hint=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_f3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_f3_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _f3_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Deferred Conditional Property Lookup via Base Constraint (`symbols.odin`)
// =============================================================================

@(test)
test_f3_deferred_conditional_property_lookup :: proc(t: ^testing.T) {
	// 1A. InstanceType<T>, InstanceType<TConfig['EventSource']>, ReturnType<F> — positive cases.
	{
		res := _f3_check(`
			interface EventSourceLike {
				addEventListener(type: string, fn: () => void): void;
				close(): void;
				readonly readyState: number;
			}

			function useInstance<T extends new (...args: any[]) => EventSourceLike>(
				es: InstanceType<T>,
			) {
				es.addEventListener("message", () => {});
				es.close();
				const st: number = es.readyState;
				void st;
			}

			function useConfigEventSource<
				TConfig extends { EventSource: new (...args: any[]) => EventSourceLike }
			>(es: InstanceType<TConfig["EventSource"]>) {
				es.addEventListener("open", () => {});
				es.close();
				const st: number = es.readyState;
				void st;
			}

			function useReturnType<F extends (...args: any[]) => { count: number; label: string }>(
				r: ReturnType<F>,
			) {
				const n: number = r.count;
				const s: string = r.label;
				void n;
				void s;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}

	// 1B. Negative cases: missing properties on InstanceType / ReturnType still report T3137.
	{
		res := _f3_check(`
			interface EventSourceLike {
				close(): void;
			}
			function badInstance<TConfig extends { EventSource: new (...args: any[]) => EventSourceLike }>(
				es: InstanceType<TConfig["EventSource"]>,
			) {
				es.nonExistentProp();
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			function badReturn<F extends (...args: any[]) => { count: number }>(r: ReturnType<F>) {
				return r.missingProp;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			function badReturnType<F extends (...args: any[]) => { count: number }>(r: ReturnType<F>) {
				const wrong: string = r.count;
				return wrong;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 1C. Generic conditional branches sharing a property — standalone, in union, in intersection,
	//     ValidateShape-style conditional, and `any`-branch elision.
	{
		res := _f3_check(`
			type CondObj<T> = T extends string
				? { a: number; onlyTrue: string }
				: { a: boolean; onlyFalse: number };

			type ValidateShape<TActual, TExpected> = TActual extends TExpected ? TActual : never;
			interface RuntimeConfig {
				baseUrl: string;
				retries: number;
			}

			function checkShared<T, TOpts extends RuntimeConfig>(
				x: CondObj<T>,
				u: CondObj<T> | { a: string },
				inter: { tag: string } & CondObj<T>,
				cfg: ValidateShape<TOpts, RuntimeConfig>,
				elidedAny: T extends string ? { flag: boolean } : any,
			) {
				const a1: number | boolean = x.a;
				const a2: number | boolean | string = u.a;
				const a3: number | boolean = inter.a;
				const tag: string = inter.tag;
				const url: string = cfg.baseUrl;
				const ret: number = cfg.retries;
				const fl: boolean = elidedAny.flag;
				const { a } = x;
				const a4: number | boolean = a;
				void a1; void a2; void a3; void tag; void url; void ret; void fl; void a4;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}

	// 1D. Negative cases: branch-only property, union missing property, intersection missing property,
	//     unknown false branch, and elided-any missing property MUST all emit T3137!
	{
		res := _f3_check(`
			type CondObj<T> = T extends string
				? { a: number; onlyTrue: string }
				: { a: boolean; onlyFalse: number };
			function bad<T>(x: CondObj<T>) {
				return x.onlyTrue;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			type CondObj<T> = T extends string ? { a: number } : { a: boolean };
			function badUnion<T>(u: CondObj<T> | { a: string }) {
				return u.missing;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			type CondObj<T> = T extends string ? { a: number } : { a: boolean };
			function badInter<T>(v: { x: number } & CondObj<T>) {
				return v.missing;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			function badUnknownBranch<T>(x: T extends string ? { a: number } : unknown) {
				return x.a;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _f3_check(`
			function badAnyElision<T>(x: T extends string ? { a: number } : any) {
				return x.nonExistent;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 1E. Recursive conditional type (real zustand `Mutate`-style) — cycle-safe property lookup + negative check.
	{
		res := _f3_check(`
			interface StoreApi<T> {
				getState(): T;
				setState(next: T): void;
			}
			type Mutate<S, Ms> =
				number extends Ms["length" & keyof Ms] ? S :
				Ms extends [] ? S :
				Ms extends readonly [infer _Head, ...infer Tail] ? Mutate<S, Tail> :
				never;

			function useStore<T, Ms extends readonly unknown[]>(store: Mutate<StoreApi<T>, Ms>): T {
				return store.getState();
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}
	{
		res := _f3_check(`
			interface StoreApi<T> {
				getState(): T;
			}
			type Mutate<S, Ms> =
				number extends Ms["length" & keyof Ms] ? S :
				Ms extends [] ? S :
				Ms extends readonly [infer _Head, ...infer Tail] ? Mutate<S, Tail> :
				never;

			function badStore<T, Ms extends readonly unknown[]>(store: Mutate<StoreApi<T>, Ms>) {
				return store.doesNotExist();
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 2. Deferred Conditional Index Lookup & Narrowed Substitution (`symbols.odin`)
// =============================================================================

@(test)
test_f3_deferred_conditional_index_lookup_and_substitution :: proc(t: ^testing.T) {
	// 2A. Index signature lookup on deferred conditional (standalone, union, intersection).
	{
		res := _f3_check(`
			type CondRec<T> = T extends string ? Record<string, number> : Record<string, boolean>;

			function checkIndex<T>(
				r: CondRec<T>,
				u: CondRec<T> | Record<string, bigint>,
				inter: { tag: string } & CondRec<T>,
				k: string,
			) {
				const v1: number | boolean = r[k];
				const v2: number | boolean = r.dynamicKey;
				const v3: number | boolean | bigint = u[k];
				const v4: number | boolean = inter[k];
				const tg: string = inter.tag;
				void v1; void v2; void v3; void v4; void tg;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}

	// 2B. Negative index lookup: wrong assigned type AND missing index sig on one branch.
	{
		res := _f3_check(`
			type CondRec<T> = T extends string ? Record<string, number> : Record<string, boolean>;
			function badAssign<T>(r: CondRec<T>, k: string) {
				const wrong: string = r[k];
				return wrong;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _f3_check(`
			type PartialRec<T> = T extends string ? Record<string, number> : { a: number };
			function badIndex<T>(r: PartialRec<T>, k: string) {
				return r[k];
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}

	// 2C. Type parameter constrained to a deferred conditional resolves properties via get_apparent_type.
	{
		res := _f3_check(`
			type Boxed<T> = T extends string ? { a: number; b: string } : { a: number; b: boolean };
			function checkConstrained<T, U extends Boxed<T>>(x: U) {
				const a: number = x.a;
				const b: string | boolean = x.b;
				void a;
				void b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}
	{
		res := _f3_check(`
			type Boxed<T> = T extends string ? { a: number; b: string } : { a: number; b: boolean };
			function badConstrained<T, U extends Boxed<T>>(x: U) {
				return x.c;
			}
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 3. Built-In Prelude ES2025 Iterators, Generators & AsyncGenerators (`prelude.odin`)
// =============================================================================

@(test)
test_f3_prelude_es2025_iterators_and_generators :: proc(t: ^testing.T) {
	// 3A. Positive parity checks: AsyncGenerator, AsyncIterable (3 type args), SetIterator.next(),
	//     MapIterator, ArrayIterator, IteratorObject helpers, Generator (3 type args), Iterable (3 type args).
	{
		res := _f3_check(`
			async function testAsync(
				gen1: AsyncGenerator<number>,
				gen2: AsyncGenerator<string, void, boolean>,
				iter: AsyncIterable<string, void, undefined>,
				iterIt: AsyncIterableIterator<number, void, unknown>,
				iterObj: AsyncIteratorObject<number, undefined, unknown>,
			) {
				const r1 = await gen1.next();
				if (!r1.done) {
					const n: number = r1.value;
					void n;
				}
				const r2 = await gen2.next(true);
				if (r2.done) {
					const v: void = r2.value;
					void v;
				}
				await gen2.return(undefined);
				await gen2.throw(new Error("boom"));

				for await (const s of iter) {
					const strVal: string = s;
					void strVal;
				}
				for await (const n of iterIt) {
					const numVal: number = n;
					void numVal;
				}
				const objStep = await iterObj.next();
				void objStep;
			}

			function testSync(
				gen: Generator<string, number, boolean>,
				it3: Iterable<string, void, undefined>,
				ii3: IterableIterator<number, void, boolean>,
			) {
				const gStep = gen.next(false);
				if (gStep.done) {
					const ret: number = gStep.value;
					void ret;
				} else {
					const yielded: string = gStep.value;
					void yielded;
				}
				const gRet = gen.return(42);
				void gRet;

				const set = new Set<number>([1, 2, 3]);
				const setIt: SetIterator<number> = set.values();
				const step = setIt.next();
				const maybeNum: number | undefined = step.value;
				const asLegacy: IterableIterator<number> = set.values();
				const asObj: IteratorObject<number, undefined, unknown> = set.values();
				const asUnknownSet: Set<unknown> = set;
				const asReadonlyUnknownSet: ReadonlySet<unknown> = set;
				const spreadSet: number[] = [...set.values()];

				const map = new Map<string, number>([["a", 1]]);
				const mapIt: MapIterator<[string, number]> = map.entries();
				const mapStep = mapIt.next();
				const mapKeysIt: MapIterator<string> = map.keys();
				const mapKeyStep = mapKeysIt.next();

				const arrIt: ArrayIterator<string> = ["x", "y"].values();
				const arrStep = arrIt.next();
				const strIt: StringIterator<string> = "hi"[Symbol.iterator]();
				const strStep = strIt.next();

				for (const s of it3) {
					const s2: string = s;
					void s2;
				}
				const iiStep = ii3.next(true);

				void maybeNum; void asLegacy; void asObj; void asUnknownSet; void asReadonlyUnknownSet; void spreadSet;
				void mapStep; void mapKeyStep; void arrStep; void strStep; void iiStep;
			}

			void testAsync;
			void testSync;
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}

	// 3B. Built-in prelude itself checks with `skip_lib_check = false` and 0 errors!
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.skip_lib_check = false
		res := _f3_check(`
			const s = new Set<string>(["a"]);
			const v: string | undefined = s.values().next().value;
			void v;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_f3_expect_ok(t, &res)
	}

	// 3C. Negative checks: strict BuiltinIteratorReturn = undefined, wrong TNext arg, and excess arity.
	{
		res := _f3_check(`
			const s = new Set<number>([1, 2]);
			const bad: number = s.values().next().value;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _f3_check(`
			function badNext(gen: Generator<string, number, boolean>) {
				gen.next(123);
			}
			void badNext;
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
	}
	{
		res := _f3_check(`
			type TooMany = AsyncIterable<string, void, undefined, number>;
			declare const x: TooMany;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_f3_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_COUNT)
	}
}
