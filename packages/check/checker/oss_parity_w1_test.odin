package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file")
_oss_w1_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_oss_w1_check :: proc(src: string, strict: bool = true, no_implicit_any: bool = true) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.strict = strict
	cfg.options.strict_null_checks = strict
	cfg.options.no_implicit_any = no_implicit_any
	cfg.options.strict_function_types = strict
	cfg.options.strict_property_initialization = strict
	cfg.options.no_implicit_this = strict
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any}
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(test)
test_oss_w1_void_intersect_object_preserved :: proc(t: ^testing.T) {
	// 1. `void & ObjectType` must NOT collapse to `never` (e.g. `PropsWithChildren<void>`).
	{
		res := _oss_w1_check(`
			type PropsWithChildren<P = unknown> = P & { children?: string };
			type IsNever<T> = [T] extends [never] ? true : false;
			const notNever: IsNever<PropsWithChildren<void>> = false;
			type VoidAndNonPrim = IsNever<void & object>;
			const isNeverNonPrim: VoidAndNonPrim = true;
			type VoidAndString = IsNever<void & string>;
			const isNeverString: VoidAndString = true;
			type VoidAndNull = IsNever<void & null>;
			const isNeverNull: VoidAndNull = true;
			type NullAndObj = IsNever<null & { a: number }>;
			const isNeverNullObj: NullAndObj = true;
			type UndefAndObj = IsNever<undefined & { a: number }>;
			const isNeverUndefObj: UndefAndObj = true;
			export { notNever, isNeverNonPrim, isNeverString, isNeverNull, isNeverNullObj, isNeverUndefObj };
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "void & ObjectType must stay non-never while void & object/string/null and null/undefined & Object collapse to never")
	}

	// 2. Regression: `PropsWithChildren<void>` must NOT be assignable to `never`.
	{
		res := _oss_w1_check(`
			type PropsWithChildren<P = unknown> = P & { children?: string };
			declare const p: PropsWithChildren<void>;
			export const bad: never = p;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_oss_w1_intersection_index_signatures :: proc(t: ^testing.T) {
	// 1. Intersection numeric index signature collects & intersects across ALL constituents,
	//    preferring explicit numeric index signatures over string fallbacks.
	{
		res := _oss_w1_check(`
			interface LooseIndices {
				[n: number]: [number, number] | undefined;
			}
			declare const indices: LooseIndices & [number, number][];
			export const pair: [number, number] = indices[0];

			declare const mixed: { [k: string]: string | number } & { [n: number]: number };
			export const numVal: number = mixed[0];

			declare const bothStr: { [k: string]: { a: number } } & { [k: string]: { b: string } };
			export const merged: { a: number; b: string } = bothStr["k"];

			declare const dual: { [k: string]: string | number; [n: number]: number };
			declare const anyKey: any;
			export const dualAny: string | number = dual[anyKey];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "intersection index signatures must intersect across all constituents")
	}
}

@(test)
test_oss_w1_global_this_lazy_relation_inference_algebra :: proc(t: ^testing.T) {
	// 1. Conditional check, structural assignability, weak-type overlap, inference (>8 target props),
	//    and mapped-type property lookup on `typeof globalThis`.
	{
		cfg := program.default_load_config()
		cfg.options.strict = true
		cfg.options.strict_null_checks = true
		cfg.options.no_implicit_any = true
		cfg.options.strict_function_types = true
		cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any}
		files := [2]program.Memory_File{
			{
				path = "/app/globals.d.ts",
				content = `
					declare var customGlobalFlag: number;
					declare var onmessage: ((ev: string) => void) | null;
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					type HasOnMessage = typeof globalThis extends { onmessage: any } ? true : false;
					export const hasOnMessage: HasOnMessage = true;

					type HasMissing = typeof globalThis extends { __definitely_missing_xyz__: any } ? true : false;
					export const hasMissing: HasMissing = false;

					export const asReq: { customGlobalFlag: number } = globalThis;
					export const asWeak: { customGlobalFlag?: number } = globalThis;
					export const asWeakInter: { customGlobalFlag?: number } & { otherOpt?: string } = globalThis;

					declare function inferFlag<T>(obj: {
						p1?: 1; p2?: 2; p3?: 3; p4?: 4; p5?: 5; p6?: 6; p7?: 7; p8?: 8; p9?: 9;
						customGlobalFlag: T;
					}): T;
					export const inferred: number = inferFlag(globalThis);

					type DeepPartial<T> = { [P in keyof T]?: T[P] extends object ? DeepPartial<T[P]> : T[P] };
					declare const dpGlobal: DeepPartial<typeof globalThis>;
					export const dpFlag: number | undefined = dpGlobal.customGlobalFlag;
				`,
			},
		}
		roots := [2]string{"/app/globals.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "typeof globalThis must resolve globals lazily across relater, inference, and algebra")
	}

	// 2. Missing global property still fails required (`DIAG_T_TYPE_NOT_ASSIGNABLE`) & weak-type (`DIAG_T_WEAK_TYPE`).
	{
		res := _oss_w1_check(`
			export const badReq: { __not_a_global__: number } = globalThis;
			export const badWeak: { __not_a_global__?: number } = globalThis;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_WEAK_TYPE), 1)
	}
}

@(test)
test_oss_w1_target_indexed_access_any_index :: proc(t: ^testing.T) {
	// 1. Non-generic base object indexed by `any`-constrained key accepts assignment.
	{
		res := _oss_w1_check(`
			type Env = { Variables: Record<string, any> };
			export function getVar<K extends any>(v: unknown): Env["Variables"][K] {
				return v;
			}
			export function getFixed<K extends any>(v: string): { a: number; b: boolean }[K] {
				return v;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "non-generic base object indexed by any-constrained key must accept value")
	}

	// 2. Unconstrained generic base object `T[any]` MUST still reject arbitrary `unknown`.
	{
		res := _oss_w1_check(`
			export function bad<T>(x: unknown): T[any] {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_oss_w1_distributive_conditional_target_soundness :: proc(t: ^testing.T) {
	// 1. Distributive conditional with `extends unknown` still accepts `T -> DistNoInfer<T>`.
	{
		res := _oss_w1_check(`
			type DistSelf<T> = T extends unknown ? T : never;
			export function ok<T>(x: T): DistSelf<T> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "distributive conditional with extends unknown must remain assignable")
	}

	// 2. Distributive conditional with non-top `extends` must NOT unsoundly accept `source`
	//    solely because `base(check) <: extends` (Valibot `_addIssue.ts:119` pattern).
	{
		res := _oss_w1_check(`
			interface BaseIssue { readonly message: string }
			type NarrowBranch<T extends BaseIssue> = T extends BaseIssue ? T : never;
			export function bad<T extends BaseIssue>(x: T): NarrowBranch<T> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_oss_w1_deferred_conditional_infer_and_bidirectional_check :: proc(t: ^testing.T) {
	// 1. Two deferred conditionals with distinct `infer` type params and equivalent patterns relate cleanly.
	{
		res := _oss_w1_check(`
			interface Expression<T> { readonly __expr: T }
			type ExtractA<E> = E extends Expression<infer U> ? U : never;
			type ExtractB<E> = E extends Expression<infer V> ? V : never;

			export function forward<E>(x: ExtractA<E>): ExtractB<E> {
				return x;
			}

			type ExtractStrA<E> = E extends Expression<infer U extends string> ? U : never;
			type ExtractStrB<E> = E extends Expression<infer V extends string> ? V : never;
			export function forwardConstrained<E>(x: ExtractStrA<E>): ExtractStrB<E> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "deferred conditionals with infer params must relate via inferred mapper")
	}

	// 2. Incompatible `infer` constraint must still be rejected.
	{
		res := _oss_w1_check(`
			interface Expression<T> { readonly __expr: T }
			type ExtractStr<E> = E extends Expression<infer U extends string> ? U : never;
			type ExtractNum<E> = E extends Expression<infer V extends number> ? V : never;

			export function bad<E>(x: ExtractStr<E>): ExtractNum<E> {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_oss_w1_strict_required_props_and_single_overload_diag :: proc(t: ^testing.T) {
	// 1. String index signature MUST NOT satisfy missing required named properties (TS2322),
	//    while optional target properties are allowed.
	{
		res := _oss_w1_check(`
			declare const rec: Record<string, any>;
			export const okOpt: { a?: number; b?: string } = rec;
			export const badReq: { a: number } = rec;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 2. Multiple incompatible overloads emit only ONE TS2394 (break after first incompatible overload).
	{
		res := _oss_w1_check(`
			function fn(a: string): string;
			function fn(a: boolean): boolean;
			function fn(a: number): number {
				return a;
			}

			class C {
				m(a: string): string;
				m(a: boolean): boolean;
				m(a: number): number {
					return a;
				}
			}
			export { fn, C };
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), 2)
	}
}

@(test)
test_oss_w1_element_access_any_index_and_deferred_generic_ts2536 :: proc(t: ^testing.T) {
	// 1. `obj[any]` with `noImplicitAny: true`: errors on plain object without index signature (TS7053),
	//    but succeeds on arrays, tuples, string/number index signatures, and Record<string, V>.
	{
		res := _oss_w1_check(`
			declare const k: any;
			declare const arr: string[];
			declare const tup: [string, number];
			declare const rec: Record<string, number>;
			declare const numMap: { [n: number]: boolean };
			const plain = { a: 1, b: 2 } as const;

			export const v1: string = arr[k];
			export const v2: string | number = tup[k];
			export const v3: number = rec[k];
			export const v4: boolean = numMap[k];
			export const bad = plain[k];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_INVALID_INDEX), 1)
	}

	// 2. `const enum` indexed by `any` MUST emit TS2476 even when `noImplicitAny: false`,
	//    while string literal indexing `E["A"]` succeeds.
	{
		res := _oss_w1_check(`
			const enum E { A = 1, B = 2 }
			declare const k: any;
			const plain = { a: 1 };
			export const okLit: E = E["A"];
			export const okPlain = plain[k];
			export const badConstEnum = E[k];
		`, true, false)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_INVALID_INDEX), 1)
	}

	// 3. Deferred generic indexed access validation (TS2536):
	//    valid `T[K]` (K extends keyof T) and `Arr[I]` (I extends number) succeed,
	//    while invalid `T[K]` where K is not assignable to `keyof T` emits `DIAG_T_INVALID_INDEX`.
	{
		res := _oss_w1_check(`
			export function okKeyof<T, K extends keyof T>(obj: T, key: K): T[K] {
				return obj[key];
			}
			export function okNum<T extends readonly string[], I extends number>(arr: T, i: I): T[I] {
				return arr[i];
			}
			export function badGeneric<T, K>(obj: T, key: K) {
				return obj[key];
			}
			export function badEntries<
				TSchema extends { entries: Record<string, unknown> },
				TKeys extends readonly (string | number | symbol)[],
			>(schema: TSchema, key: TKeys[number]) {
				return schema.entries[key];
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _oss_w1_count_code(&res, diag.DIAG_T_INVALID_INDEX), 2)
	}
}
