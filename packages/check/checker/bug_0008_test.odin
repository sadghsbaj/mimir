#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_b8_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/bug0008.test.ts", content = src}}
	roots := [1]string{"/app/bug0008.test.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file", require_results)
_b8_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_b8_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_b8_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_b8_has_code(res, code) {
		log.errorf("[%s] expected diag code=%v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _b8_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_B8_VITEST_PRELUDE :: `
type Awaitable<T> = PromiseLike<T> | T;
interface TestOptions { concurrent?: boolean; only?: boolean; skip?: boolean; todo?: boolean; fails?: boolean; timeout?: number; shuffle?: boolean; }
interface SuiteOptions { concurrent?: boolean; only?: boolean; skip?: boolean; todo?: boolean; shuffle?: boolean; }
interface TestContext { readonly task: { readonly name: string }; }
type TestCollectorOptions = Omit<TestOptions, "shuffle">;

type TypedChainableFunction<
	T,
	F extends (...args: any) => any,
	C = object
> = F & { [x in keyof T]: TypedChainableFunction<T, F, C> } & {
	fn: (this: Record<keyof T, any>, ...args: Parameters<F>) => ReturnType<F>;
} & C;

type ExtractEachCallbackArgs<T extends ReadonlyArray<any>> = {
	1: [T[0]];
	2: [T[0], T[1]];
	3: [T[0], T[1], T[2]];
	fallback: Array<T extends ReadonlyArray<infer U> ? U : any>;
}[T extends Readonly<[any]> ? 1 : T extends Readonly<[any, any]> ? 2 : T extends Readonly<[any, any, any]> ? 3 : "fallback"];

interface EachFunctionReturn<T extends any[]> {
	(name: string | Function, fn: (...args: T) => Awaitable<void>, options?: number): void;
	(name: string | Function, options: TestCollectorOptions, fn: (...args: T) => Awaitable<void>): void;
}
interface TestEachFunction {
	<T extends any[] | [any]>(cases: ReadonlyArray<T>): EachFunctionReturn<T>;
	<T extends ReadonlyArray<any>>(cases: ReadonlyArray<T>): EachFunctionReturn<ExtractEachCallbackArgs<T>>;
	<T>(cases: ReadonlyArray<T>): EachFunctionReturn<T[]>;
	(...args: [TemplateStringsArray, ...any]): EachFunctionReturn<any[]>;
}
type TestFunction<ExtraContext = object> = (context: TestContext & ExtraContext) => Awaitable<any> | void;
interface TestCollectorCallable<C = object> {
	<ExtraContext extends C>(name: string | Function, fn?: TestFunction<ExtraContext>, options?: number): void;
	<ExtraContext extends C>(name: string | Function, options: TestCollectorOptions, fn?: TestFunction<ExtraContext>): void;
}
type ChainableTestContextMap = Pick<Required<TestOptions>, "concurrent" | "only" | "skip" | "todo" | "fails">;
type ChainableTestAPI<ExtraContext = object> = TypedChainableFunction<ChainableTestContextMap, TestCollectorCallable<ExtraContext>, {
	each: TestEachFunction;
}>;
interface ExtendedAPI<ExtraContext> {
	skipIf: (condition: any) => ChainableTestAPI<ExtraContext>;
	runIf: (condition: any) => ChainableTestAPI<ExtraContext>;
}
type ExtractBuilderWorker<C> = C extends { readonly $__worker?: infer W } ? W : object;
type ExtractBuilderFile<C> = C extends { readonly $__file?: infer F } ? F : object;
type ExtractSuiteContext<C> = C extends { $__worker?: any } | { $__file?: any } | { $__test?: any } ? ExtractBuilderWorker<C> & ExtractBuilderFile<C> : C;
type AddBuilderWorker<C, K extends string, V> = Omit<C, "$__worker"> & Record<K, V> & { readonly $__worker?: ExtractBuilderWorker<C> & Record<K, V>; readonly $__file?: ExtractBuilderFile<C>; };
type AddBuilderFile<C, K extends string, V> = Omit<C, "$__file"> & Record<K, V> & { readonly $__worker?: ExtractBuilderWorker<C>; readonly $__file?: ExtractBuilderFile<C> & Record<K, V>; };
type AddBuilderTest<C, K extends string, V> = Omit<C, "$__test"> & Record<K, V> & { readonly $__worker?: ExtractBuilderWorker<C>; readonly $__file?: ExtractBuilderFile<C>; };
type WorkerScopeContext<C> = ExtractBuilderWorker<C>;
type FileScopeContext<C> = ExtractBuilderWorker<C> & ExtractBuilderFile<C>;
type TestScopeContext<C> = C & TestContext;
type BuilderFixtureFn<T, C> = (ctx: C) => Awaitable<T>;
interface FixtureOptions { auto?: boolean; scope?: "test" | "worker" | "file"; }
interface TestScopeFixtureOptions extends Omit<FixtureOptions, "scope"> { scope?: "test"; }
interface FileScopeFixtureOptions extends Omit<FixtureOptions, "scope"> { scope: "file"; }
interface WorkerScopeFixtureOptions extends Omit<FixtureOptions, "scope"> { scope: "worker"; }
interface ScopedFixturesDef { $test?: Record<string, any>; $file?: Record<string, any>; $worker?: Record<string, any>; }
type ExtractScopedFixtures<T extends ScopedFixturesDef> = object;
type ScopedFixturesObject<T extends ScopedFixturesDef, ExtraContext = object> = object;
type Fixtures<T extends Record<string, any> = object, C = object> = { [K in keyof T]: T[K] };
declare function beforeAll<ExtraContext = object>(this: unknown, fn: (ctx: ExtraContext) => Awaitable<unknown>, timeout?: number): void;
declare function beforeEach<ExtraContext = object>(fn: (ctx: TestContext & ExtraContext) => Awaitable<unknown>, timeout?: number): void;
interface Hooks<ExtraContext> {
	beforeAll: typeof beforeAll<ExtractSuiteContext<ExtraContext>>;
	beforeEach: typeof beforeEach<ExtraContext>;
}
interface SuiteCollectorCallable<ExtraContext = object> {
	<OverrideExtraContext extends ExtraContext = ExtraContext>(name: string | Function, fn?: SuiteFactory<OverrideExtraContext>, options?: number): SuiteCollector<OverrideExtraContext>;
}
type ChainableSuiteContextMap = Pick<Required<SuiteOptions>, "concurrent" | "only" | "skip" | "todo" | "shuffle">;
type ChainableSuiteAPI<ExtraContext = object> = TypedChainableFunction<ChainableSuiteContextMap, SuiteCollectorCallable<ExtraContext>, {
	each: TestEachFunction;
}>;
type SuiteAPI<ExtraContext = object> = ChainableSuiteAPI<ExtraContext> & {
	skipIf: (condition: any) => ChainableSuiteAPI<ExtraContext>;
	runIf: (condition: any) => ChainableSuiteAPI<ExtraContext>;
};
interface SuiteCollector<ExtraContext = object> {
	test: TestAPI<ExtraContext>;
}
type SuiteFactory<ExtraContext = object> = (test: TestAPI<ExtraContext>) => Awaitable<void>;
type TestAPI<ExtraContext = object> = ChainableTestAPI<ExtraContext> & ExtendedAPI<ExtraContext> & Hooks<ExtraContext> & {
	extend: {
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: WorkerScopeFixtureOptions, fn: BuilderFixtureFn<T, WorkerScopeContext<ExtraContext>>): TestAPI<AddBuilderWorker<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: FileScopeFixtureOptions, fn: BuilderFixtureFn<T, FileScopeContext<ExtraContext>>): TestAPI<AddBuilderFile<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: TestScopeFixtureOptions, fn: BuilderFixtureFn<T, TestScopeContext<ExtraContext>>): TestAPI<AddBuilderTest<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, fn: BuilderFixtureFn<T, TestScopeContext<ExtraContext>>): TestAPI<AddBuilderTest<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: WorkerScopeFixtureOptions, value: T extends (...args: any[]) => any ? never : T): TestAPI<AddBuilderWorker<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: FileScopeFixtureOptions, value: T extends (...args: any[]) => any ? never : T): TestAPI<AddBuilderFile<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, options: TestScopeFixtureOptions, value: T extends (...args: any[]) => any ? never : T): TestAPI<AddBuilderTest<ExtraContext, K, T>>;
		<K extends string, T extends (K extends keyof ExtraContext ? ExtraContext[K] : unknown)>(name: K, value: T extends (...args: any[]) => any ? never : T): TestAPI<AddBuilderTest<ExtraContext, K, T>>;
		<T extends ScopedFixturesDef>(fixtures: ScopedFixturesObject<T, ExtraContext>): TestAPI<ExtractScopedFixtures<T> & ExtraContext>;
		<T extends Record<string, any> = object>(fixtures: Fixtures<T, ExtraContext>): TestAPI<{ [K in keyof T | keyof ExtraContext]: K extends keyof T ? T[K] : K extends keyof ExtraContext ? ExtraContext[K] : never }>;
	};
	override: {
		<K extends keyof ExtraContext>(name: K, options: FixtureOptions, fn: BuilderFixtureFn<ExtraContext[K], ExtraContext & TestContext>): TestAPI<ExtraContext>;
		<K extends keyof ExtraContext>(name: K, fn: BuilderFixtureFn<ExtraContext[K], ExtraContext & TestContext>): TestAPI<ExtraContext>;
		<K extends keyof ExtraContext>(name: K, options: FixtureOptions, value: ExtraContext[K] extends (...args: any[]) => any ? never : ExtraContext[K]): TestAPI<ExtraContext>;
		<K extends keyof ExtraContext>(name: K, value: ExtraContext[K] extends (...args: any[]) => any ? never : ExtraContext[K]): TestAPI<ExtraContext>;
		(fixtures: Partial<Fixtures<Record<string, any>>>): TestAPI<ExtraContext>;
	};
	scoped: (fixtures: Partial<Fixtures<Record<string, any>>>) => TestAPI<ExtraContext>;
	describe: SuiteAPI<ExtraContext>;
	suite: SuiteAPI<ExtraContext>;
};
declare const test: TestAPI;
declare const describe: SuiteAPI;
`

// =============================================================================
// Bug #0008: Vitest `test.each` / `describe.each` & Lazy Instantiated Anonymous Objects
// =============================================================================

@(test)
test_bug_0008_vitest_test_each_and_recursive_generic_alias :: proc(t: ^testing.T) {
	// 1. Positive: scalar, tuple, object, chained `.skip.each`, `describe.each`, and `.extend().each`
	//    all resolve `TestAPI` / `SuiteAPI` lazily without exponential blowup or `implicit_any_param`.
	{
		res := _b8_check(_B8_VITEST_PRELUDE + `
test.each([false, true])("flip=%s", (flip) => {
	const b: boolean = flip;
	void b;
});

test.each([[1, "a"], [2, "b"]] as const)("tuple=%s", (n, s) => {
	const num: 1 | 2 = n;
	const str: "a" | "b" = s;
	void num; void str;
});

test.each([[1, "a"] as [number, string], [2, "b"] as [number, string]])("mut-tuple=%s", (n, s) => {
	const num: number = n;
	const str: string = s;
	void num; void str;
});

test.each([{ a: 1 }, { a: 2 }])("obj=%s", (row) => {
	const n: number = row.a;
	void n;
});

test.skip.each([false, true])("skip-flip=%s", (flip) => {
	const b: boolean = flip;
	void b;
});

describe.each([false, true])("suite-flip=%s", (flip) => {
	const b: boolean = flip;
	void b;
});

const extended = test.extend("port", 3000);
extended.each([false, true])("ext-flip=%s", (flip) => {
	const b: boolean = flip;
	void b;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_ok(t, &res, "vitest_test_each_positive")
	}

	// 2. Negative: `flip` MUST have exact contextual type `boolean` (NOT `any` or `error`!),
	//    so assigning `flip` to `number` MUST fail with `T3131` (and NOT `T3145`).
	{
		res := _b8_check(_B8_VITEST_PRELUDE + `
test.each([false, true])("flip=%s", (flip) => {
	const wrong: number = flip;
	void wrong;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "vitest_test_each_wrong_type")
		testing.expect(t, !_b8_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "must not emit implicit_any_param on flip")
	}

	// 3. Negative: tuple element type mismatch caught accurately!
	{
		res := _b8_check(_B8_VITEST_PRELUDE + `
test.each([[1, "a"] as [number, string]])("pair=%s", (n, s) => {
	const wrongN: string = n;
	const wrongS: number = s;
	void wrongN; void wrongS;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "vitest_test_each_tuple_mismatch")
		testing.expect(t, !_b8_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "must not emit implicit_any_param on tuple params")
	}
}

@(test)
test_bug_0008_recursive_alias_generic_method_and_rest_contextual_callbacks :: proc(t: ^testing.T) {
	// 1. Minimal regression: recursive generic alias whose generic method's constraint
	//    references the outer type parameter (`<K extends keyof C>(...): Api<C>` AND
	//    `<K extends string, T>(...): Api<C & Record<K, T>>`) must neither spin infinitely
	//    nor collapse the alias to `error`.
	{
		res := _b8_check(`
interface Ctx { readonly id: number; }
type Fn<T, C> = (ctx: C) => T;
type Api<C = object> = { run: (cb: (...args: boolean[]) => void) => void } & {
	override: {
		<K extends keyof C>(name: K, fn: Fn<C[K], C & Ctx>): Api<C>;
		(fixtures: C): Api<C>;
	};
	extend: {
		<K extends string, T extends (K extends keyof C ? C[K] : unknown)>(k: K, v: T): Api<C & Record<K, T>>;
		<K extends string, T extends (K extends keyof C ? C[K] : unknown)>(k: K, opt: number, v: T): Api<C & Record<K, T>>;
		<K extends string, T extends (K extends keyof C ? C[K] : unknown)>(k: K, opt: boolean, v: T): Api<C & Record<K, T>>;
	};
};
declare const api: Api;
api.run((a, b) => {
	const x: boolean = a;
	const y: boolean = b;
	void x; void y;
});
api.extend("k", 123).run((flag) => {
	const ok: boolean = flag;
	void ok;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_ok(t, &res, "recursive_alias_generic_methods")
	}

	// 2. Plain rest-parameter contextual callbacks (both array rest `T[]` and tuple rest `[number, string]`).
	{
		res := _b8_check(`
declare function withRestArray<T>(vals: readonly T[], cb: (...args: T[]) => void): void;
declare function withRestTuple<T extends any[]>(cb: (...args: T) => void): void;

withRestArray([false, true], (a, b) => {
	const x: boolean = a;
	const y: boolean = b;
	void x; void y;
});

withRestTuple<[number, string]>((n, s) => {
	const a: number = n;
	const b: string = s;
	void a; void b;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_ok(t, &res, "rest_param_contextual_callbacks")
	}

	// 3. Negative: assigning wrong type to rest-contextual callback parameter must fail!
	{
		res := _b8_check(`
declare function withRestArray<T>(vals: readonly T[], cb: (...args: T[]) => void): void;
withRestArray([false, true], (a) => {
	const wrong: string = a;
	void wrong;
});
`)
		defer check_memory_result_destroy(&res)
		_b8_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rest_param_mismatch")
		testing.expect(t, !_b8_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "must not emit implicit_any_param")
	}
}
