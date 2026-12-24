#+vet explicit-allocators
package checker

import "core:log"
import "core:mem"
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
	{
		res := _fc3_check(`
			type A<T extends number[]> = { a: T };
			type B<T extends [number, ...number[]]> = { b: T };
			type ExtractT<X> = X extends A<infer U> | B<infer U> ? U : never;
			const v1: ExtractT<A<number[]>> = [1, 2];

			type IsStrLit<S> = S extends string ? ({} extends Record<S, never> ? false : true) : false;
			const v2: IsStrLit<"hi"> = true;
			const v3: IsStrLit<string> = false;
			void v1; void v2; void v3;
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
