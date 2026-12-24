package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_wf2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_wf2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wf2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_wf2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_wf2_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _wf2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Implicit `arguments: IArguments` in Non-Arrow Functions
// =============================================================================

@(test)
test_wave_f2_implicit_arguments :: proc(t: ^testing.T) {
	// Positive: non-arrow decl, expr, nested arrow inside non-arrow fn, methods, constructor, shadowing.
	{
		res := _wf2_check(`
			function declFn() {
				const len: number = arguments.length;
				const first: any = arguments[0];
				const callee: Function = arguments.callee;
				const inner = () => arguments.length + len;
				return [len, first, callee, inner()];
			}

			const exprFn = function() {
				return arguments.length;
			};

			class Box {
				constructor() {
					const n: number = arguments.length;
					void n;
				}
				method() {
					const getLen = () => arguments.length;
					return getLen();
				}
			}

			const obj = {
				shorthand() {
					return arguments.length;
				},
			};

			void [declFn, exprFn, Box, obj];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Positive: explicit `alwaysStrict: false` permits shadowing `arguments` parameter in non-strict scripts.
	{
		cfg := program.default_load_config()
		cfg.options.always_strict = false
		cfg.options.present += {.Always_Strict}
		res := _wf2_check(`
			function shadowed(arguments: string): string {
				return arguments.toUpperCase();
			}
			void shadowed;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: default TS 6/7 `alwaysStrict: true` rejects `arguments` as a parameter name in scripts.
	{
		res := _wf2_check(`
			function shadowed(arguments: string): string {
				return arguments.toUpperCase();
			}
			void shadowed;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_S_STRICT_MODE_ASSIGN)
	}

	// Positive: `noLib` fallback still resolves implicit `arguments` inside non-arrow functions.
	{
		cfg := program.default_load_config()
		cfg.options.no_lib = true
		cfg.use_builtin_prelude = false
		res := _wf2_check(`
			function noLibFn() {
				const n: number = arguments.length;
				return n;
			}
			void noLibFn;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: top-level script cannot reference `arguments`.
	{
		res := _wf2_check(`
			const n = arguments.length;
			void n;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
	}

	// Negative: top-level arrow function cannot reference `arguments`.
	{
		res := _wf2_check(`
			const f = () => arguments.length;
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
	}

	// Negative: class static block and class field initializer do NOT inherit enclosing `arguments`.
	{
		res := _wf2_check(`
			function outer() {
				class C {
					static {
						const x = arguments.length;
						void x;
					}
				}
				return C;
			}
			void outer;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
	}
	{
		res := _wf2_check(`
			function outer() {
				class C {
					prop = arguments.length;
				}
				return C;
			}
			void outer;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
	}
}

// =============================================================================
// 2. `async function*` & `function*` Inferred Return Types
// =============================================================================

@(test)
test_wave_f2_async_generator_inferred_return :: proc(t: ^testing.T) {
	// Positive: `async function*` decl, expr, object method, awaited yield, bare yield, yield*, empty, sync gen.
	{
		res := _wf2_check(`
			async function* declAsyncGen() {
				yield 1;
				yield Promise.resolve(2);
				return "done";
			}
			const g1: AsyncGenerator<number, string, unknown> = declAsyncGen();

			const exprAsyncGen = async function*() {
				yield "a";
				yield 42;
			};
			const g2: AsyncGenerator<string | number, void, unknown> = exprAsyncGen();

			const obj = {
				async *stream() {
					yield true;
					return 0;
				},
			};
			const g3: AsyncGenerator<boolean, number, unknown> = obj.stream();

			async function* emptyAsyncGen() {}
			const g4: AsyncGenerator<never, void, unknown> = emptyAsyncGen();

			async function* bareYieldAsyncGen() {
				yield;
			}
			const g5: AsyncGenerator<undefined, void, unknown> = bareYieldAsyncGen();

			async function* delegatingAsyncGen() {
				yield* declAsyncGen();
			}
			const g6: AsyncGenerator<number, void, unknown> = delegatingAsyncGen();

			function* syncGenDecl() {
				yield 10;
				return "ok";
			}
			const g7: Generator<number, string, unknown> = syncGenDecl();

			const syncGenExpr = function*() {
				yield "hi";
			};
			const g8: Generator<string, void, unknown> = syncGenExpr();

			void [g1, g2, g3, g4, g5, g6, g7, g8];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: yielded type mismatch on inferred `AsyncGenerator`.
	{
		res := _wf2_check(`
			async function* nums() {
				yield 1;
			}
			const bad: AsyncGenerator<string, void, unknown> = nums();
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: `async function*` expression must NOT collapse to `Promise<void>`.
	{
		res := _wf2_check(`
			const g = async function*() {
				yield 1;
			};
			const bad: Promise<void> = g();
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. Optional Call `?.()` Strips `void` Alongside `undefined | null`
// =============================================================================

@(test)
test_wave_f2_optional_call_strips_void :: proc(t: ^testing.T) {
	// Positive: `void | fn`, `void | null | undefined | fn`, chained optional call, optional prop on `void | obj`.
	{
		res := _wf2_check(`
			declare const cleanup: void | ((x: number) => string);
			const r1: string | undefined = cleanup?.(1);

			declare const maybeFn: void | null | undefined | (() => number);
			const r2: number | undefined = maybeFn?.();

			declare const holder: { dispose: void | (() => boolean) } | undefined;
			const r3: boolean | undefined = holder?.dispose?.();

			declare const maybeObj: void | { count: number };
			const r4: number | undefined = maybeObj?.count;

			void [r1, r2, r3, r4];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: non-optional call on `void | fn` MUST still fail as not callable.
	{
		res := _wf2_check(`
			declare const cleanup: void | ((x: number) => string);
			cleanup(1);
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_NOT_CALLABLE)
	}

	// Negative: pure `void` optional call (`never` after stripping) MUST still fail as not callable.
	{
		res := _wf2_check(`
			declare const nothing: void;
			nothing?.(1);
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_NOT_CALLABLE)
	}

	// Negative: return type of `cleanup?.(1)` includes `undefined` and is NOT assignable to bare `string`.
	{
		res := _wf2_check(`
			declare const cleanup: void | ((x: number) => string);
			const bad: string = cleanup?.(1);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. Branded Primitive Intersections in `++`/`--`, `in` LHS, and `obj[k]`
// =============================================================================

@(test)
test_wave_f2_branded_primitive_intersections :: proc(t: ^testing.T) {
	// Positive: `++`/`--`, `in` LHS, and `obj[k]` across branded number, bigint, string, literal, symbol.
	{
		res := _wf2_check(`
			type ChunkIndex = number & { readonly __brand: "ChunkIndex" };
			type BigCounter = bigint & { readonly __brand: "BigCounter" };
			type LazyKey = "lazy" & { readonly __brand: "lazy" };
			type BrandStr = string & { readonly __brand: "str" };
			type BrandSym = symbol & { readonly __brand: "sym" };
			type TupleIdx0 = 0 & { readonly __brand: "idx0" };

			declare let idx: ChunkIndex;
			const n1: number = idx++;
			const n2: number = ++idx;
			const n3: number = idx--;
			const n4: number = --idx;

			declare let big: BigCounter;
			const b1: bigint = ++big;
			const b2: bigint = big--;

			declare const lk: LazyKey;
			declare const bs: BrandStr;
			declare const bsym: BrandSym;
			declare const ti0: TupleIdx0;
			declare const target: object;

			const in1: boolean = lk in target;
			const in2: boolean = bs in target;
			const in3: boolean = idx in target;
			const in4: boolean = bsym in target;

			declare const arr: string[];
			declare const tup: [string, number];
			declare const rec: Record<string, number>;
			declare const lazyObj: { lazy: boolean };
			declare const symMap: { [k: symbol]: string };

			const v1: string = arr[idx];
			const v2: string = tup[ti0];
			const v3: string | number = tup[idx];
			const v4: number = rec[bs];
			const v5: number = rec[lk];
			const v6: boolean = lazyObj[lk];
			const v7: string = symMap[bsym];

			void [n1, n2, n3, n4, b1, b2, in1, in2, in3, in4, v1, v2, v3, v4, v5, v6, v7];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: `++` on branded `string` MUST fail.
	{
		res := _wf2_check(`
			type BrandStr = string & { readonly __brand: "str" };
			declare let s: BrandStr;
			s++;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// Negative: `in` LHS with branded `boolean` MUST fail.
	{
		res := _wf2_check(`
			type BrandBool = boolean & { readonly __brand: "bool" };
			declare const b: BrandBool;
			declare const o: object;
			const r = b in o;
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// Negative: element access with non-key object intersection MUST fail.
	{
		res := _wf2_check(`
			type Pair = { a: number } & { b: string };
			declare const k: Pair;
			declare const o: { a: number };
			const r = o[k];
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}
}

// =============================================================================
// 5. Captured Narrowed Vars Across Closures + `ident!` Definite Assignment
// =============================================================================

@(test)
test_wave_f2_closure_narrowing_and_ident_bang_da :: proc(t: ^testing.T) {
	// Positive: captured `const`, deferred single-assignment `let` (try/catch), single-default param, loop-local let.
	{
		res := _wf2_check(`
			interface StateStorage {
				getItem(name: string): string | null;
				setItem(name: string, value: string): void;
			}

			function constCapture(storage: StateStorage | undefined) {
				const s = storage;
				if (!s) return;
				return {
					getItem: (k: string) => s.getItem(k),
					nested: () => () => s.getItem("k"),
				};
			}

			function deferredTryCatch(getStorage: () => StateStorage) {
				let storage: StateStorage | undefined;
				try {
					storage = getStorage();
				} catch {
					return;
				}
				return {
					getItem: (name: string) => storage.getItem(name),
					setItem: (name: string, value: string) => storage.setItem(name, value),
					nested: () => () => storage.getItem("x"),
				};
			}

			function paramDefault(storage: StateStorage | undefined, fallback: StateStorage) {
				if (!storage) {
					storage = fallback;
				}
				return () => storage.getItem("k");
			}

			function loopLocalLet(getStorage: () => StateStorage) {
				const fns: (() => string | null)[] = [];
				for (let i = 0; i < 3; i++) {
					let s: StateStorage | undefined;
					s = getStorage();
					fns.push(() => s.getItem("k"));
				}
				return fns;
			}

			void [constCapture, deferredTryCatch, paramDefault, loopLocalLet];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: `let` reassigned AFTER closure MUST NOT retain narrowing inside closure.
	{
		res := _wf2_check(`
			interface S { get(): string }
			function bad(getS: () => S) {
				let s: S | undefined;
				s = getS();
				const fn = () => s.get();
				s = undefined;
				return fn;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Negative: `let` mutated in another closure MUST NOT retain narrowing.
	{
		res := _wf2_check(`
			interface S { get(): string }
			function bad(s: S | undefined) {
				if (!s) return;
				const reset = () => { s = undefined; };
				const use = () => s.get();
				return [reset, use];
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Negative: `let` declared OUTSIDE loop and assigned inside loop MUST NOT retain narrowing.
	{
		res := _wf2_check(`
			interface S { get(): string }
			function bad(getS: () => S) {
				let s: S | undefined;
				for (let i = 0; i < 3; i++) {
					s = getS();
					const fn = () => s.get();
					void fn;
				}
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Negative: `var` assigned before closure MUST NOT retain narrowing (matching tsgo).
	{
		res := _wf2_check(`
			interface S { get(): string }
			function bad(getS: () => S) {
				var s: S | undefined;
				s = getS();
				return () => s.get();
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Positive: `ident!` definite-assignment assertion suppresses T3147 `used_before_assigned`.
	{
		res := _wf2_check(`
			function deferredPromise<T>() {
				let resolve: (value: T) => void;
				let reject: (reason?: unknown) => void;
				const promise = new Promise<T>((res, rej) => {
					resolve = res;
					reject = rej;
				});
				return { promise, resolve: resolve!, reject: (reject)! };
			}

			function nonNullCallAndMember() {
				let cb: (x: number) => void;
				let obj: { count: number };
				new Promise<void>(() => {
					cb = () => {};
					obj = { count: 1 };
				});
				cb!(1);
				return obj!.count;
			}

			void [deferredPromise, nonNullCallAndMember];
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_ok(t, &res)
	}

	// Negative: unassigned `resolve` WITHOUT `!` MUST still emit T3147 `used_before_assigned`.
	{
		res := _wf2_check(`
			function bad<T>() {
				let resolve: (value: T) => void;
				new Promise<T>((res) => {
					resolve = res;
				});
				return { resolve };
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_DEFINITE_ASSIGNMENT)
	}

	// Negative: `obj.count!` (assertion on member, NOT on unassigned `obj`) MUST still emit T3147.
	{
		res := _wf2_check(`
			function bad() {
				let obj: { count?: number };
				new Promise<void>(() => {
					obj = { count: 1 };
				});
				return obj.count!;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_wf2_expect_code(t, &res, diag.DIAG_T_DEFINITE_ASSIGNMENT)
	}
}
