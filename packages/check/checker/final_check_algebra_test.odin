#+vet explicit-allocators
package checker

import "core:fmt"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_fc3_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = true
	cfg.options.strict_null_checks = true
	cfg.options.strict_function_types = true
	cfg.options.no_implicit_any = true
	return cfg
}

@(private = "file", require_results)
_fc3_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{
		{path = "/index.ts", content = src},
	}
	roots := [1]string{"/index.ts"}
	return check_memory_files(files[:], roots[:], _fc3_strict_cfg(), context.allocator)
}

@(private = "file")
_fc3_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_fc3_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_fc3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_fc3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := _fc3_error_count(res)
	if errs != 0 {
		for d in res.diags.items {
			if d.severity == .Error {
				log.errorf("[%s] unexpected diag code=%v tag=%s exp=%q got=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
			}
		}
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_fc3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	if !_fc3_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s exp=%q got=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, _fc3_has_code(res, code), "expected diagnostic code")
}

// =============================================================================
// 1. P0-2: Tuple & Template Doubling Byte/Element Caps
// =============================================================================

@(test)
test_fc3_tuple_and_template_doubling_caps :: proc(t: ^testing.T) {
	// Tuple doubling bomb: 2^28 elements in 28 instantiations MUST abort cleanly at 10,000 elements.
	{
		start := time.now()
		res := _fc3_check(`
			type DblT<T extends unknown[]> = [...T, ...T];
			type GrowT<N extends unknown[], T extends unknown[] = [1]> =
				N["length"] extends 28 ? T : GrowT<[...N, 1], DblT<T>>;
			type BoomT = GrowT<[]>;
		`)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "tuple_doubling_cap")
		testing.expect(t, elapsed_ms < 1000.0, "tuple doubling must abort in < 1s")
		testing.expect(t, checker_estimated_bytes(res.checker) < uint(64 * mem.Megabyte), "tuple doubling must stay < 64 MiB")
	}

	// Single-string template doubling bomb: 2^30 bytes in 30 instantiations MUST abort cleanly at 256 KiB.
	{
		start := time.now()
		res := _fc3_check(`
			type DblS<S extends string> = ` + "`${S}${S}`" + `;
			type GrowS<N extends unknown[], S extends string = "a"> =
				N["length"] extends 30 ? S : GrowS<[...N, 1], DblS<S>>;
			type BoomS = GrowS<[]>;
		`)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "template_doubling_cap")
		testing.expect(t, elapsed_ms < 1000.0, "template doubling must abort in < 1s")
		testing.expect(t, checker_estimated_bytes(res.checker) < uint(64 * mem.Megabyte), "template doubling must stay < 64 MiB")
	}
}

// =============================================================================
// 2. P0-3: Depth-Limit Fast-Unwind & All 4 #0001 Mapped-Recursion Bypasses
// =============================================================================

@(test)
test_fc3_depth_limit_fast_unwind_and_mapped_recursion_bypasses :: proc(t: ^testing.T) {
	// Branching depth-100 bomb (would be 2^100 work without fast-unwind).
	{
		start := time.now()
		res := _fc3_check(`
			type BranchObj<T> = { a: BranchObj<[T]>; b: BranchObj<[T]> };
			declare const x: BranchObj<number>;
			const y: BranchObj<string> = x;
			void y;

			type BranchCond<T> = T extends [string] ? never : [BranchCond<[T]>, BranchCond<[T]>][0];
			type Boom = BranchCond<number>;
		`)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "branch_2_pow_100")
		testing.expect(t, elapsed_ms < 1000.0, "branching depth-100 bomb must fast-unwind in < 1s")
		testing.expect(t, checker_estimated_bytes(res.checker) < uint(64 * mem.Megabyte), "branching bomb must stay < 64 MiB")
	}

	// All 4 #0001 mapped-recursion bypasses: mutual generic, function-wrapped, as-remapped, tuple-doubling.
	{
		start := time.now()
		res := _fc3_check(`
			interface Six<T> { a: T; b: T; c: T; d: T; e: T; f: T }
			type MutA<T> = { [K in keyof T]: MutB<Six<T>> };
			type MutB<T> = { inner: MutA<T> };
			type Y0 = MutA<Six<number>>;

			type SelfFn<T> = { [K in keyof T]: () => SelfFn<Six<T>> };
			type Y1 = SelfFn<Six<number>>;

			type RemapRec<T> = { [K in keyof T as K]: RemapRec<Six<T>> };
			type Y2 = RemapRec<Six<number>>;

			type TupRec<T> = { [K in keyof T]: TupRec<[T[K], T[K]]> };
			type Y3 = TupRec<[1, 2]>;
		`)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		testing.expect(t, elapsed_ms < 1000.0, "all 4 mapped-recursion bypasses must terminate in < 1s")
		testing.expect(t, checker_estimated_bytes(res.checker) < uint(64 * mem.Megabyte), "mapped recursion must stay < 64 MiB")
	}
}

// =============================================================================
// 3. P1-1 & P1-2: Cross-File Cache-Poisoning Immunity
// =============================================================================

@(test)
test_fc3_no_cross_file_cache_poisoning :: proc(t: ^testing.T) {
	files := [3]program.Memory_File{
		{
			path = "/lib.ts",
			content = `
				export type Box<T> = { value: T };
				export type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
				export interface User { id: number; name: string }
			`,
		},
		{
			path = "/bomb.ts",
			content = `
				type BranchCond<T> = T extends [string] ? never : [BranchCond<[T]>, BranchCond<[T]>][0];
				export type Boom = BranchCond<number>;
			`,
		},
		{
			path = "/clean.ts",
			content = `
				import type { MyPick, User } from "./lib";
				export const ok: MyPick<User, "id"> = { id: 1 };
				export const bad: MyPick<User, "id"> = { id: "wrong" };
			`,
		},
	}
	roots := [3]string{"/lib.ts", "/bomb.ts", "/clean.ts"}
	res := check_memory_files(files[:], roots[:], _fc3_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res)
	_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "bomb_limit")
	_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "clean_still_catches_real_error")
}

// =============================================================================
// 4. RC-5: Unique Symbol Identity Across Declarations & Uses
// =============================================================================

@(test)
test_fc3_unique_symbol_identity :: proc(t: ^testing.T) {
	files := [2]program.Memory_File{
		{
			path = "/sym.ts",
			content = `
				export const SYM: unique symbol = Symbol();
				export interface Tagged {
					[SYM](): number;
				}
			`,
		},
		{
			path = "/use.ts",
			content = `
				import { SYM, type Tagged } from "./sym";
				class Impl implements Tagged {
					[SYM]() { return 42; }
				}
				export function run(x: Impl): number {
					return x[SYM]();
				}
			`,
		},
	}
	roots := [2]string{"/sym.ts", "/use.ts"}
	res := check_memory_files(files[:], roots[:], _fc3_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res)
	_fc3_expect_ok(t, &res, "unique_symbol_identity")
}

// =============================================================================
// 5. RC-1 / RC-7 / RC-8 / RC-9 / RC-12 / RC-13: Structural Type Algebra Parity
// =============================================================================

@(test)
test_fc3_mapped_conditional_indexed_access_parity :: proc(t: ^testing.T) {
	// RC-1: Exclude<keyof T, symbol> <: string | number, keyof remapped, Record<K, number>[K],
	// Boxified<T>[keyof T].value, intersection with number in indexed access.
	{
		res := _fc3_check(`
			type ToEnum<T extends string | number> = { [k in T]: k };
			type KeysEnum<T extends object> = ToEnum<Exclude<keyof T, symbol>>;

			type OmitIdx<T> = { [K in keyof T as string extends K ? never : K]: T[K] };
			type SpreadKeys<T extends object, K extends keyof T = Exclude<keyof OmitIdx<T>, never>> = K;

			function sum<T extends Record<K, number>, K extends string>(n: number, v: T, k: K): number {
				return n + v[k];
			}

			type Box<T> = { value: T };
			type Boxified<T> = { [P in keyof T]: Box<T[P]> };
			function readBoxified<T>(obj: Boxified<T>, k: keyof T): T[keyof T] {
				return obj[k].value;
			}

			type ArrElem<A extends readonly object[]> = A[keyof A & number];
			function checkArrElem<A extends readonly object[]>(x: ArrElem<A>): object {
				return x;
			}
			void sum; void readBoxified; void checkArrElem;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "rc1_mapped_and_ia")
	}

	// RC-7: Duplicate bare `infer U` across union in conditional `extends` + tail conditional diag suppression.
	// Per `tsgo` `getInferredTypeParameterConstraint`, multiple `infer U` occurrences intersect their
	// implied constraints (`number[] & [number, ...number[]]`), so `A<[number, ...number[]]>` matches
	// while `A<number[]>` evaluates to `never` without emitting any T3144 on `ExtractT`.
	{
		res := _fc3_check(`
			type A<T extends number[]> = { a: T };
			type B<T extends [number, ...number[]]> = { b: T };
			type ExtractT<X> = X extends A<infer U> | B<infer U> ? U : never;
			const v1: ExtractT<A<[number, ...number[]]>> = [1, 2];
			const v1Never: ExtractT<A<number[]>> = null as never;

			type IsStrLit<S> = S extends string ? ({} extends Record<S, never> ? false : true) : false;
			const v2: IsStrLit<"hi"> = true;
			const v3: IsStrLit<string> = false;
			void v1; void v1Never; void v2; void v3;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "rc7_bare_infer_and_tail_diags")
	}

	// RC-8 & RC-9: Adjacent variadic array spread flattening + keyof Readonly<Record<string, V>> == string.
	{
		res := _fc3_check(`
			type Loose<T extends readonly unknown[]> = [...T, ...unknown[]];
			const u: Loose<unknown[]> = [1, "a", true];

			type EnumLike = Readonly<Record<string, string | number>>;
			function checkKey(k: keyof EnumLike, s: Set<string>): boolean {
				return s.has(k);
			}
			void u; void checkKey;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "rc8_rc9_tuple_and_keyof_record")
	}

	// RC-3 #4, RC-12 (#1, #2, typeof fn<A, B>), RC-13 ([X] extends [C], RollbackToSavepoint).
	{
		res := _fc3_check(`
			// Concrete unit key on deferred mapped union:
			type DB = { tables: { id: number } };
			type RefMap<T extends string> = { [K in "tables" | T]: K };
			function f<T extends string>(x: RefMap<T>["tables"]): "tables" {
				return x;
			}

			// Homomorphic Omit optionality preservation:
			interface Params { offset?: boolean; local?: boolean; error?: string }
			type Kept = { [k in keyof Omit<Params, "error">]: Params[k] };
			const kept: Kept = { offset: true };

			// Instantiation type query typeof fn<A, B>:
			declare function match<R, T>(this: R, m: string): T[];
			class MyRouter<T> {
				match: typeof match<MyRouter<T>, T> = match;
			}
			const r = new MyRouter<number>();
			const out: number[] = r.match("GET");

			// 1-tuple [X] extends [C] narrowing:
			type Check1<T> = [T] extends [Record<string, number>] ? T["a"] : never;
			function useCheck1<T>(x: Check1<T>): number {
				return x;
			}

			// Self-recursive conditional base constraint (RollbackToSavepoint):
			type Rollback<S extends string[], SN extends S[number]> =
				S extends [...infer L, infer R]
					? R extends SN
						? S
						: Rollback<L extends string[] ? L : never, SN>
					: never;
			type BoxStrArr<S extends string[]> = { s: S };
			type UseRollback<S extends string[], SN extends S[number]> = BoxStrArr<Rollback<S, SN>>;

			// Generic signature erasure in conditional infer:
			interface Brandable {
				brand<T extends PropertyKey = PropertyKey>(): PropertyKey extends T ? this : { __brand: T };
			}
			type UnwrapRet<F> = F extends (...args: infer A) => infer R ? (...args: A) => R : never;
			type BrandFn = UnwrapRet<Brandable["brand"]>;
			declare const bfn: BrandFn;
			const br: Brandable = bfn();

			void f; void kept; void out; void useCheck1; void br;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "rc3_rc12_rc13_parity")
	}
}

// =============================================================================
// 6. Official TS Conformance Parity (Team 3 Clusters 2, 3, 4, 5, 6, 10)
// =============================================================================

@(test)
test_fc3_official_ts_conformance_parity :: proc(t: ^testing.T) {
	// Scientific notation in `${number}` (intlNumberFormatES2023.ts).
	{
		res := _fc3_check(`
			type NumStr = ` + "`${number}`" + `;
			const a: NumStr = "-12.3E-4";
			const b: NumStr = "123E-4";
			const c: NumStr = "567E8";
			const d: NumStr = "123.4";
			void a; void b; void c; void d;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "sci_notation_valid")

		neg := _fc3_check(`
			type NumStr = ` + "`${number}`" + `;
			const bad1: NumStr = "1_000";
			const bad2: NumStr = "Infinity";
			void bad1; void bad2;
		`)
		defer check_memory_result_destroy(&neg)
		_fc3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "sci_notation_rejects_invalid")
	}

	// Flow narrowing in `typeof x.p` (controlFlowIfStatement.ts).
	{
		res := _fc3_check(`
			interface I<T> { p: T }
			function e(x: I<"A" | "B">) {
				if (x.p === "A") {
					const a: "A" = (null as unknown as typeof x.p);
					void a;
				}
			}
			void e;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "typeof_member_flow_narrow")
	}

	// TS2708 on uninstantiated namespace `typeof a` (importStatementsInterfaces.ts).
	{
		res := _fc3_check(`
			namespace A {
				export interface Point { x: number; y: number; }
			}
			namespace C {
				import a = A;
				var m: typeof a;
				void m;
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_ONLY_VALUE, "typeof_uninstantiated_namespace")
	}

	// TS2842 for `{ a: b }` rename in function type (destructuringInFunctionType.ts).
	{
		res := _fc3_check(`
			type F3 = ([{ a: b }, { b: a }]) => void;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_UNUSED_BINDING, "destructuring_fn_type_ts2842")
	}

	// Generic signature TP constraint `<TProp extends T>` instantiated via `instantiate_signature`.
	{
		res := _fc3_check(`
			interface Box<T> {
				check<TProp extends T>(prop: TProp): TProp;
			}
			declare const b: Box<number>;
			const ok: number = b.check(42);
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "generic_sig_tp_constraint_instantiated")

		neg := _fc3_check(`
			interface Box<T> {
				check<TProp extends T>(prop: TProp): TProp;
			}
			declare const b: Box<number>;
			const bad = b.check("nope");
			void bad;
		`)
		defer check_memory_result_destroy(&neg)
		_fc3_expect_code(t, &neg, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "generic_sig_tp_constraint_rejects_bad")
	}

	// Deferred mapped indexed access validation (mappedTypeErrors2.ts).
	{
		res := _fc3_check(`
			type AB = { a: "a"; b: "a" };
			type T1<K extends keyof AB> = { [key in AB[K]]: true };
			type T2<K extends "a" | "b"> = T1<K>[K];
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "mapped_type_errors2_invalid")

		ok_res := _fc3_check(`
			type AB = { a: "a"; b: "a" };
			type T7<S extends "a" | "b", L extends "a"> = { [key in AB[S]]: true }[L];
		`)
		defer check_memory_result_destroy(&ok_res)
		_fc3_expect_ok(t, &ok_res, "mapped_type_errors2_valid_t7")
	}

	// `import type tag` as computed unique symbol property key in type literal (tagged.d.ts).
	{
		files := [2]program.Memory_File{
			{
				path = "/tag.d.ts",
				content = `
					declare const tag: unique symbol;
					export default tag;
				`,
			},
			{
				path = "/index.ts",
				content = `
					import type tag from "./tag";
					export type TagContainer<Token> = {
						readonly [tag]: Token;
					};
				`,
			},
		}
		roots := [2]string{"/tag.d.ts", "/index.ts"}
		res := check_memory_files(files[:], roots[:], _fc3_strict_cfg(), context.allocator)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "import_type_unique_symbol_key")
	}
}

// =============================================================================
// 7. R2-A: Perf Hardening & Structural Parity (A1-A7 + Depth Separation)
// =============================================================================

@(test)
test_r2a_depth_separation_and_no_global_clamp :: proc(t: ^testing.T) {
	// Isolated generative depth hit in one declaration must NOT clamp unrelated subsequent types
	// in the same file to depth 4, while P0-3 2^100 branching still fast-unwinds in < 1s.
	{
		start := time.now()
		res := _fc3_check(`
			type BranchCond<T> = T extends [string] ? never : [BranchCond<[T]>, BranchCond<[T]>][0];
			export type Boom = BranchCond<number>;

			type Wrap1<T> = { v1: T };
			type Wrap2<T> = { v2: Wrap1<T> };
			type Wrap3<T> = { v3: Wrap2<T> };
			type Wrap4<T> = { v4: Wrap3<T> };
			type Wrap5<T> = { v5: Wrap4<T> };
			type Wrap6<T> = { v6: Wrap5<T> };
			export const deepOk: Wrap6<number> = { v6: { v5: { v4: { v3: { v2: { v1: 42 } } } } } };
			export const deepBad: Wrap6<number> = { v6: { v5: { v4: { v3: { v2: { v1: "wrong" } } } } } };
		`)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "r2a_branch_bomb_limit")
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "r2a_unrelated_subsequent_type_not_clamped")
		testing.expect(t, elapsed_ms < 1000.0, "2^100 branching bomb must fast-unwind in < 1s")
	}
}

@(test)
test_r2a_a1_distributive_any_infer_and_a4_small_union_tp :: proc(t: ^testing.T) {
	// A1: Distributive `any extends ... infer U` binds `U -> any` (eliminates Kysely FPs)
	// and recursive `any` conditionals terminate cleanly without emitting T3156.
	{
		res := _fc3_check(`
			type SelectType<T> = T extends { readonly __select__: infer S } ? S : T;
			declare const a: SelectType<any>;
			export const ok1: number = a;
			export const ok2: string = a;

			type RecInf<T> = T extends { inner: infer U } ? RecInf<U> : T;
			declare const r: RecInf<any>;
			export const ok3: boolean = r;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a1_distributive_any_infer")
	}

	// A4: Distributive conditional over small unions containing a bare Type_Parameter
	// (e.g. `Unwrap<T | typeof ABORTED>` -> `Unwrap<T> | typeof ABORTED`).
	{
		res := _fc3_check(`
			declare const ABORTED: unique symbol;
			type Unwrap<T> = T extends { value: infer V } ? V : T;
			export function testSmallUnion<T>(x: Unwrap<T | typeof ABORTED>): Unwrap<T> | undefined {
				if (x !== ABORTED) {
					return x;
				}
				return undefined;
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a4_small_union_bare_tp")
	}
}

@(test)
test_r2a_a2_array_pattern_with_init_type :: proc(t: ^testing.T) {
	// A2: `[x = 0, y = 0] = []` synthesizes `[number?, number?]` instead of `never[]`.
	{
		cfg := _fc3_strict_cfg()
		cfg.options.strict = false
		cfg.options.no_implicit_any = false
		cfg.options.strict_null_checks = false
		files := [1]program.Memory_File{
			{
				path = "/index.ts",
				content = `
					function g3([x, y] = [0, 0]) { void x; void y; }
					g3();
					g3([1, 1]);

					function g4([x, y = 0] = [0]) { void x; void y; }
					g4();
					g4([1]);
					g4([1, 1]);

					function g5([x = 0, y = 0] = []) { void x; void y; }
					g5();
					g5([]);
					g5([1, 1]);
				`,
			},
		}
		roots := [1]string{"/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a2_array_pattern_defaults")
	}

	// Non-array custom iterable initializer preserves custom class type (`iterableArrayPattern11/12.ts`).
	{
		cfg := _fc3_strict_cfg()
		cfg.options.strict = false
		cfg.options.no_implicit_any = false
		cfg.options.strict_null_checks = false
		files := [1]program.Memory_File{
			{
				path = "/index.ts",
				content = `
					class FooIterator {
						next() { return { value: 1, done: false }; }
						[Symbol.iterator]() { return this; }
					}
					function fun([a, b] = new FooIterator()) { void a; void b; }
					fun(new FooIterator());
					function funRest([a, ...b] = new FooIterator()) { void a; void b; }
					funRest(new FooIterator());
				`,
			},
		}
		roots := [1]string{"/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a2_array_pattern_custom_iterable")
	}

	// Negative check: wrong element type is still rejected!
	{
		res := _fc3_check(`
			function g5([x = 0, y = 0] = []) { void x; void y; }
			g5(["bad", "bad"]);
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "r2a_a2_array_pattern_rejects_wrong_type")
	}
}

@(test)
test_r2a_a3_conditional_narrowing_and_homomorphic_optionality :: proc(t: ^testing.T) {
	// A3a: Generic `Flatten<Partial<EmptyToNever<Omit<Def, K> & ...>>>` preserves `.Optional`
	// modifiers from `Partial<...>` (Zod Params / Normalize).
	{
		res := _fc3_check(`
			type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
			type MyExclude<T, U> = T extends U ? never : T;
			type MyOmit<T, K extends keyof any> = MyPick<T, MyExclude<keyof T, K>>;
			type MyPartial<T> = { [P in keyof T]?: T[P] };
			type Identity<T> = T;
			type Flatten<T> = Identity<{ [k in keyof T]: T[k] }>;
			type EmptyToNever<T> = keyof T extends never ? never : T;
			type StrictOmit<T, K extends keyof T> = MyPick<T, MyExclude<keyof T, K>>;

			interface Def {
				type: "string";
				abort?: boolean;
				local: boolean;
				offset: boolean;
				precision: number | null;
			}

			type Params<T extends { def: any }, OmitKeys extends keyof T["def"] = never> = Flatten<
				MyPartial<EmptyToNever<MyOmit<T["def"], OmitKeys> & { error?: string; message?: string }>>
			>;
			type P = Params<{ def: Def }, "type">;
			export const ok: P = { offset: true };

			// T extends Record<any, any> narrows T so StrictOmit<T, "error"> sees keyof T.
			type Norm<T> = T extends { [k: string]: any }
				? Flatten<{ [k in keyof StrictOmit<T, "error">]: T[k] }>
				: never;
			export const okNorm: Norm<P> = { offset: true };
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a3_zod_params_and_normalize")
	}

	// A3b: Hono `MergeSchemaPath` `[OrigSchema[P]] extends [Record<string, Endpoint>]` + template index signature.
	{
		res := _fc3_check(`
			type Endpoint = { input: any; output: any; status: number };
			type Schema = { [Path: string]: { [Method: ` + "`$${Lowercase<string>}`" + `]: Endpoint } };
			type MergePath<A extends string, B extends string> = ` + "`${A}${B}`" + `;
			type MergeEndpoint<T extends Endpoint, SubPath extends string> = T extends unknown
				? { input: T["input"]; output: T["output"]; status: T["status"] }
				: never;
			type MergeSchemaPath<OrigSchema extends Schema, SubPath extends string> = {
				[P in keyof OrigSchema as MergePath<SubPath, P & string>]: [OrigSchema[P]] extends [{ [k: string]: Endpoint }]
					? { [M in keyof OrigSchema[P]]: MergeEndpoint<OrigSchema[P][M], SubPath> }
					: never;
			};
			interface Hono<S extends Schema> { s: S }
			export function route<SubSchema extends Schema, SubPath extends string, S extends Schema>(
				x: Hono<MergeSchemaPath<SubSchema, SubPath> | S>
			) {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a3_hono_merge_schema_path")
	}

	// A3c: Concrete `check_type` extending instantiable `keyof ObjectType` (`MatchingKeyOf` pattern).
	{
		res := _fc3_check(`
			type KeyToString<Key> = Key extends string | number ? ` + "`${Key}`" + ` : never;
			type MatchingKey<ObjectType extends object, Key extends string | number | symbol> =
				Key extends keyof ObjectType
					? Key
					: KeyToString<Key> extends keyof ObjectType
						? KeyToString<Key>
						: Key extends ` + "`${infer NumberKey extends number}`" + `
							? NumberKey extends keyof ObjectType
								? NumberKey
								: never
							: never;
			type UseKey<O extends object, K extends keyof O> = O[K];
			export type Checked<O extends object, K extends string | number> = UseKey<O, MatchingKey<O, K>>;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a3_matching_key_constraint")
	}
}

@(test)
test_r2a_a5_cyclic_conditional_base_constraint :: proc(t: ^testing.T) {
	// A5: Self-recursive distributive conditional (`ValidPath` / `LazyPath`) must yield an iterable
	// tuple/array base constraint instead of collapsing to `never` or `unknown`.
	{
		res := _fc3_check(`
			type Path = readonly (string | number)[];
			type RequiredPath = readonly [string | number, ...Path];
			type LazyPath<TValue, TPathToCheck extends Path, TValidPath extends Path = readonly []> =
				TPathToCheck extends readonly []
					? TValidPath
					: TPathToCheck extends readonly [infer H extends string | number, ...infer R extends Path]
						? LazyPath<TValue, R, readonly [...TValidPath, H]>
						: TValidPath;
			type ValidPath<TValue, TPath extends RequiredPath> =
				TPath extends LazyPath<TValue, TPath> ? TPath : LazyPath<TValue, TPath>;

			export function forward<TInput, TPath extends RequiredPath>(path: ValidPath<TInput, TPath>): (string | number)[] {
				const out: (string | number)[] = [];
				for (const key of path) {
					out.push(key);
				}
				return out;
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a5_valid_path_iterable")
	}
}

@(test)
test_r2a_a6_literal_empty_obj_and_disjoint_object_intersection :: proc(t: ^testing.T) {
	// A6a: Non-null/undefined `.Literal` (including `.Enum_Literal`) `& {}` simplifies to `.Literal`,
	// while `string & {}` remains preserved.
	{
		res := _fc3_check(`
			enum E { A, B }
			type NonNull<T> = T & {};
			type EA = NonNull<E.A>;
			export const a: EA = E.A;
			export const b: E.A = a;

			type Lit = NonNull<"hello">;
			export const s: "hello" = "hello" as Lit;

			type Loose = "a" | "b" | (string & {});
			export const l: Loose = "anything";
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a6_literal_and_empty_obj")
	}

	// A6b: Concrete non-generic object intersection with disjoint required property reduces to `never`.
	{
		res := _fc3_check(`
			interface I { global: string; }
			interface FakeRegExp { readonly global: boolean; source: string; }
			type Impossible = I & FakeRegExp;
			declare const x: Impossible;
			export const g = x.global;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "r2a_a6_disjoint_obj_intersection_never")
	}
}

@(test)
test_r2a_a7_circular_indexed_access_diagnostics :: proc(t: ^testing.T) {
	// Direct alias property cycle: `type T1 = { x: T1["x"] }`
	{
		res := _fc3_check(`type T1 = { x: T1["x"] };`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "r2a_a7_t1_direct")
	}

	// Generic alias property cycle: `type T2<K extends "x" | "y"> = { x: T2<K>[K]; y: number }`
	{
		res := _fc3_check(`type T2<K extends "x" | "y"> = { x: T2<K>[K]; y: number };`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "r2a_a7_t2_generic_union")
	}

	// Direct class property cycle: `class C1 { x!: C1["x"] }`
	{
		res := _fc3_check(`class C1 { x!: C1["x"]; }`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "r2a_a7_c1_class")
	}

	// Indirect 3-hop `this[...]` cycle: `class C2 { x!: this["y"]; y!: this["z"]; z!: this["x"] }`
	{
		res := _fc3_check(`
			class C2 {
				x!: this["y"];
				y!: this["z"];
				z!: this["x"];
			}
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "r2a_a7_c2_indirect_this_cycle")
	}

	// Circular type parameter constraint through indexed access: `function foo<T extends Foo | T["hello"]>()`
	{
		res := _fc3_check(`
			interface Foo { hello: boolean; }
			function foo<T extends Foo | T["hello"]>() { void 0; }
			void foo;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "r2a_a7_tp_constraint_indexed_access")
	}

	// Non-circular & valid recursive types MUST NOT false-positive!
	{
		res := _fc3_check(`
			interface Node { value: number; next?: Node; }
			type Json = string | number | boolean | null | Json[] | { [k: string]: Json };
			interface T3<T extends T3<T>> { x: T["x"]; }
			class NonCyclic {
				a: number = 1;
				b: this["a"] = 2;
				fn: () => this["fn"] = () => this.fn;
			}
			export type OkAll = Node | Json | NonCyclic;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r2a_a7_valid_recursive_no_fp")
	}
}

@(test)
test_r3a_conditional_base_constraint_and_intrinsic_check :: proc(t: ^testing.T) {
	// Deep recursive conditional alias must terminate cleanly without false positives.
	{
		res := _fc3_check(
			"type DeepPick<T, Path extends string> = Path extends `${infer Head}.${infer Rest}`\n" +
			"  ? Head extends keyof T ? { [K in Head]: DeepPick<T[K], Rest> } : never\n" +
			"  : Path extends keyof T ? { [K in Path]: T[K] } : never;\n" +
			"type Sample = { a: { b: { c: number } } };\n" +
			"const ok: DeepPick<Sample, 'a.b.c'> = { a: { b: { c: 42 } } };\n" +
			"void ok;\n",
		)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r3a_recursive_deep_pick_ok")
	}

	// Intrinsic check type `string extends A | keyof DB` must not corrupt `string` substitution
	// while inferred numeric key constraints (`infer N extends number`) remain sound.
	{
		res := _fc3_check(
			"type Shadow<DB, A extends keyof any, R> = string extends A | keyof DB\n" +
			"  ? DB & { [C in A]: R }\n" +
			"  : { [C in keyof DB | A]: C extends A ? R : C extends keyof DB ? DB[C] : never };\n" +
			"type DB1 = { users: { id: number } };\n" +
			"const row: Shadow<DB1, 'u', { name: string }>['u'] = { name: 'ok' };\n" +
			"type NumKeys<O> = { [K in keyof O]: K extends `${infer N extends number}` ? N : never }[keyof O];\n" +
			"const nk: NumKeys<{ '0': string; '1': number; a: boolean }> = 0;\n" +
			"const litKey: keyof { 0: string; 1: number; a: boolean } = 0;\n" +
			"void row; void nk; void litKey;\n",
		)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "r3a_intrinsic_check_and_inferred_num_keys_ok")
	}
}

@(test)
test_bha_algebra_homomorphic_infer_and_mapped_fixes :: proc(t: ^testing.T) {
	// 1. `WithRequired<T, K>` = `T & { [_ in K]: {} }` must NOT inherit `?` optionality,
	//    while direct `Pick<T, K>` stays homomorphic and preserves `?`.
	{
		res := _fc3_check(`
			type WithRequired<T, K extends keyof T> = T & { [_ in K]: {} };
			interface Opts {
				queryHash?: string;
				retry?: number;
			}
			declare const reqOpts: WithRequired<Opts, "queryHash">;
			const h: string = reqOpts.queryHash;
			const picked: Pick<Opts, "queryHash"> = {};
			void h; void picked;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_with_required_non_homomorphic_and_pick_homomorphic")
	}
	{
		// Negative: `WithRequired<Opts, "queryHash">` MUST reject missing `queryHash`.
		res := _fc3_check(`
			type WithRequired<T, K extends keyof T> = T & { [_ in K]: {} };
			interface Opts { queryHash?: string; }
			const bad: WithRequired<Opts, "queryHash"> = {};
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "bha_with_required_rejects_missing_prop")
	}

	// 2. Rest-`infer` conditional base constraint (`Parameters<T>` where `T extends (...args: any) => any`).
	{
		res := _fc3_check(`
			function wrap<T extends (...args: any) => any>(fn: T, resolver?: (...args: Parameters<T>) => any) {
				return function (this: unknown, ...args: Parameters<T>) {
					const k = resolver ? resolver.apply(this, args) : args[0];
					void k;
					return fn.apply(this, args);
				};
			}
			void wrap;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_rest_infer_parameters_base_constraint")
	}

	// 3. Early `infer` on generic `.Reference` with default type args (`Iterator<T>` vs `Iterator<infer V>`).
	{
		res := _fc3_check(`
			type IteratorValue<T> = T extends Iterator<infer V> ? V : never;
			declare function zipIter<T extends Array<Iterator<unknown>>>(
				...sources: T
			): IteratorObject<{ [K in keyof T]: IteratorValue<T[K]> }, undefined>;
			function pair<T, U>(a: Iterator<T>, b: Iterator<U>): IteratorObject<[T, U], undefined> {
				return zipIter(a, b);
			}
			void pair;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_early_infer_reference_default_args")
	}

	// 4. Homomorphic tuple-mapped `number` indexing + single-spread collapse + cross-alias structural equality.
	{
		res := _fc3_check(`
			type UnzipA<K extends unknown[]> = { [I in keyof K]: Array<K[I]> };
			type UnzipB<K extends unknown[]> = { [I in keyof K]: Array<K[I]> };
			function unzipImpl<T extends unknown[]>(zipped: ReadonlyArray<[...T]>): UnzipA<T> {
				const out = new Array(0) as UnzipA<T>;
				for (let i = 0; i < 1; i++) {
					out[i] = new Array(zipped.length);
					for (let j = 0; j < zipped.length; j++) {
						out[i][j] = zipped[j][i];
					}
				}
				return out;
			}
			function unzipFp<T extends unknown[]>(zipped: ReadonlyArray<[...T]>): UnzipB<T> {
				return unzipImpl(zipped);
			}
			void unzipFp;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_tuple_mapped_number_index_and_spread_collapse")
	}

	// 5. `keyof (A | B)` absorption (`keyof ((T & object) | (T & object & any[]))` -> `keyof T`).
	{
		res := _fc3_check(`
			function access<T>(obj: (T & object) | (T & object & any[]), k: keyof typeof obj) {
				return obj[k];
			}
			void access;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_keyof_union_absorption")
	}

	// 6. Distributive conditional mapped indexed access (`{ [K in keyof T]: Awaited<T[K]> }[keyof T]`).
	{
		res := _fc3_check(`
			function fill<T extends Record<string, unknown>>(keys: Array<keyof T>, vals: unknown[]) {
				const result = {} as { [K in keyof T]: Awaited<T[K]> };
				for (let i = 0; i < keys.length; i++) {
					result[keys[i]] = vals[i] as Awaited<T[(typeof keys)[number]]>;
				}
				return result;
			}
			void fill;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "bha_distributive_cond_mapped_indexed_access")
	}
}

// =============================================================================
// RT-1 Red-Team Regression Tests: OOM, Exponential DAG Hang, O(N^2) Mapped Keys
// =============================================================================

@(test)
test_rt1_template_placeholder_doubling_oom_guard :: proc(t: ^testing.T) {
	// 26-line `${number}${bigint}` doubling attack (S0..S25 = 2^26 placeholders without cap).
	start := time.now()
	res := _fc3_check(`
		type S0 = ` + "`${number}${bigint}`" + `;
		type S1 = ` + "`${S0}${S0}`" + `;
		type S2 = ` + "`${S1}${S1}`" + `;
		type S3 = ` + "`${S2}${S2}`" + `;
		type S4 = ` + "`${S3}${S3}`" + `;
		type S5 = ` + "`${S4}${S4}`" + `;
		type S6 = ` + "`${S5}${S5}`" + `;
		type S7 = ` + "`${S6}${S6}`" + `;
		type S8 = ` + "`${S7}${S7}`" + `;
		type S9 = ` + "`${S8}${S8}`" + `;
		type S10 = ` + "`${S9}${S9}`" + `;
		type S11 = ` + "`${S10}${S10}`" + `;
		type S12 = ` + "`${S11}${S11}`" + `;
		type S13 = ` + "`${S12}${S12}`" + `;
		type S14 = ` + "`${S13}${S13}`" + `;
		type S15 = ` + "`${S14}${S14}`" + `;
		type S16 = ` + "`${S15}${S15}`" + `;
		type S17 = ` + "`${S16}${S16}`" + `;
		type S18 = ` + "`${S17}${S17}`" + `;
		type S19 = ` + "`${S18}${S18}`" + `;
		type S20 = ` + "`${S19}${S19}`" + `;
		type S21 = ` + "`${S20}${S20}`" + `;
		type S22 = ` + "`${S21}${S21}`" + `;
		type S23 = ` + "`${S22}${S22}`" + `;
		type S24 = ` + "`${S23}${S23}`" + `;
		type S25 = ` + "`${S24}${S24}`" + `;
		declare const x: S25;
		void x;
	`)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(start))
	_fc3_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "rt1_template_placeholder_doubling")
	testing.expectf(t, elapsed_ms < 500.0, "template placeholder doubling took %.2f ms (expected < 500 ms)", elapsed_ms)
	testing.expect(t, checker_estimated_bytes(res.checker) < uint(16 * mem.Megabyte), "template placeholder doubling must stay < 16 MiB")
}

@(test)
test_rt1_constraint_reaches_tp_dag_hang_guard :: proc(t: ^testing.T) {
	// 35-level diamond DAG in indexed-access constraint (2^35 paths without memoization).
	sb, _ := strings.builder_make(0, 2048, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "type I0<T> = T[T];\n")
	for i in 1 ..= 35 {
		fmt.sbprintf(&sb, "type I%d<T> = I%d<T>[I%d<T>];\n", i, i - 1, i - 1)
	}
	strings.write_string(&sb, "function f<T, U extends I35<T>>(u: U) { return u; }\nvoid f;\n")

	start := time.now()
	res := _fc3_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(start))
	testing.expectf(t, elapsed_ms < 500.0, "I35<T> constraint DAG took %.2f ms (expected < 500 ms)", elapsed_ms)
}

@(test)
test_rt1_large_mapped_key_union_linear_time :: proc(t: ^testing.T) {
	// Large mapped key union exercising:
	// 1. plain string literal keys (O(N) pre-scan skip + O(1) push),
	// 2. number + string literal overlapping keys (O(N) hash-map merge for n > 32),
	// 3. `as NameType` key remapping with > 32 keys (O(1) remapped_prop_idx lookup).
	N :: 2048
	sb, _ := strings.builder_make(0, 65536, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "type StrKeys = ")
	for i in 0 ..< N {
		if i > 0 {
			strings.write_string(&sb, " | ")
		}
		fmt.sbprintf(&sb, "\"k%d\"", i)
	}
	strings.write_string(&sb, ";\n")

	strings.write_string(&sb, "type NumKeys = ")
	for i in 0 ..< 512 {
		if i > 0 {
			strings.write_string(&sb, " | ")
		}
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_string(&sb, " | \"0\" | \"1\";\n")

	strings.write_string(&sb, `
		type PlainMapped = { [K in StrKeys]: number };
		type OverlapMapped = { [K in NumKeys]: K extends number ? number : string };
		type Remapped = { [K in StrKeys as ` + "`p_${K}`" + `]: number };
		declare const a: PlainMapped;
		declare const b: OverlapMapped;
		declare const c: Remapped;
		const v1: number = a.k0;
		const v2: number = a.k2047;
		const v3: number | string = b["0"];
		const v4: number = c.p_k0;
		const v5: number = c.p_k2047;
		void v1; void v2; void v3; void v4; void v5;
	`)

	start := time.now()
	res := _fc3_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(start))
	_fc3_expect_ok(t, &res, "rt1_large_mapped_key_union")
	testing.expectf(t, elapsed_ms < 2000.0, "large mapped key union took %.2f ms (expected < 2000 ms)", elapsed_ms)
}

@(test)
test_unused_binding_rename_ts2842_body_vs_bodyless_signatures :: proc(t: ^testing.T) {
	// Positive: functions, arrows, function expressions, class methods, constructors,
	// static methods, nested/array/rest/default destructuring with implementation bodies
	// MUST NEVER emit TS2842 (`unused_binding_rename`), even when called!
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			interface Deep { a: { b: number } }
			interface OptPair { velocity?: number }

			function read({ velocity: v }: Pair): number {
				return v;
			}
			export function run(ball: Pair): number {
				return read(ball);
			}

			function deep({ a: { b: c } }: Deep): number {
				return c;
			}
			const arrow = ({ velocity: v }: Pair): number => v;
			const fnExpr = function ({ velocity: v }: Pair): number {
				return v;
			};
			function withDef({ velocity: v = 1 }: OptPair): number {
				return v;
			}
			function arrObj([{ velocity: v }]: Pair[]): number {
				return v;
			}
			function restObj(...[{ velocity: v }]: Pair[]): number {
				return v;
			}

			class Cls {
				val: number;
				constructor({ velocity: v }: Pair) {
					this.val = v;
				}
				m({ velocity: v }: Pair): number {
					return v + this.val;
				}
				static sm({ velocity: v }: Pair): number {
					return v;
				}
				fieldFn = ({ velocity: v }: Pair): number => v;
			}

			function ov(p: Pair): number;
			function ov({ velocity: v }: Pair): number {
				return v;
			}

			// Body-less signatures where the renamed binding IS referenced via typeof, or shorthand:
			type FRef = ({ velocity: v }: Pair) => typeof v;
			type FShorthand = ({ velocity }: Pair) => number;
			declare function dfRef({ velocity: v }: Pair, other: typeof v): number;

			declare const p: Pair;
			declare const d: Deep;
			const inst = new Cls(p);
			const total: number =
				run(p) +
				deep(d) +
				arrow(p) +
				fnExpr(p) +
				withDef({}) +
				arrObj([p]) +
				restObj(p) +
				inst.m(p) +
				Cls.sm(p) +
				inst.fieldFn(p) +
				ov(p) +
				dfRef(p, 1);
			void total;
			type _Keep = FRef | FShorthand;
		`)
		defer check_memory_result_destroy(&res)
		_fc3_expect_ok(t, &res, "ts2842_impl_bodies_and_referenced_renames")
	}

	// Negative 1: Ts_Function_Type & Ts_Constructor_Type.
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			type F = ({ velocity: v }: Pair) => number;
			type C = new ({ velocity: v }: Pair) => Pair;
			type _Keep = F | C;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fc3_count_code(&res, diag.DIAG_T_UNUSED_BINDING), 2)
	}

	// Negative 2: Interface call / construct / method signatures.
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			interface I {
				({ velocity: v }: Pair): number;
				new ({ velocity: v }: Pair): Pair;
				m({ velocity: v }: Pair): number;
			}
			type _Keep = I;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fc3_count_code(&res, diag.DIAG_T_UNUSED_BINDING), 3)
	}

	// Negative 3: declare function (uncalled and called) and overload signature (only overload errors, NOT impl!).
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			declare function dfUncalled({ velocity: v }: Pair): number;
			declare function dfCalled({ velocity: v }: Pair): number;
			function ov({ velocity: v }: Pair): number;
			function ov({ velocity: v }: Pair): number {
				return v;
			}
			declare const p: Pair;
			const x = dfCalled(p) + ov(p);
			void x;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fc3_count_code(&res, diag.DIAG_T_UNUSED_BINDING), 3)
	}

	// Negative 4: abstract method & declare class constructor/method.
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			abstract class Abs {
				abstract am({ velocity: v }: Pair): number;
			}
			declare class DCls {
				constructor({ velocity: v }: Pair);
				dm({ velocity: v }: Pair): number;
			}
			type _Keep = Abs | DCls;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fc3_count_code(&res, diag.DIAG_T_UNUSED_BINDING), 3)
	}

	// Negative 5: nested destructuring, rest destructuring, and default value in body-less function types.
	{
		res := _fc3_check(`
			interface Pair { velocity: number }
			interface Deep { a: { b: number } }
			type FNested = ({ a: { b: c } }: Deep) => number;
			type FRest = (...[{ velocity: v }]: Pair[]) => number;
			type FDef = ({ velocity: v = 1 }: Pair) => number;
			type _Keep = FNested | FRest | FDef;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fc3_count_code(&res, diag.DIAG_T_UNUSED_BINDING), 3)
	}
}
