#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_fp_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_fp_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _fp_strict_cfg(), context.allocator)
}

@(private = "file")
_fp_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_fp_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

// =============================================================================
// 1. Gap T1: Variadic tuple rest unwrapping via base constraints & unions +
//    `keyof` preserving narrowing `Substitution` constraints
// =============================================================================

@(test)
test_oss_final_variadic_tuple_base_constraint_and_keyof_sub :: proc(t: ^testing.T) {
	// Positive: variadic tuple with Conditional, Indexed_Access, Substitution, and Union-of-arrays/tuples.
	{
		res := _fp_check(`
			type AcceptNums<T extends readonly number[]> = T;
			type AcceptStrs<T extends string[]> = T;
			type CondArr<B extends boolean> = B extends true ? [string] : string[];
			type UnionArr = [number] | number[];

			export type OkCond<B extends boolean> = AcceptStrs<[...CondArr<B>, string]>;
			export type OkUnion<U extends UnionArr> = AcceptNums<[...U, 1]>;
			export type OkIdx<M extends { items: readonly number[] }> = AcceptNums<[...M["items"], 2]>;
			export type OkSub<T> = T extends readonly number[] ? AcceptNums<[...T, T["length"]]> : never;

			// Narrowed Substitution preserved inside keyof mapped type (Valibot KeyOf / LazyPath pattern).
			type Path = readonly (string | number)[];
			type KeyOf<TValue> =
				TValue extends readonly unknown[]
					? number extends TValue["length"]
						? "$"
						: { [TKey in keyof TValue]: TKey extends ` + "`${infer TIndex extends number}`" + ` ? TIndex : never }[number]
					: TValue extends Record<string, unknown>
						? keyof TValue & (string | number)
						: never;
			type AcceptPath<P extends Path> = P;
			export type OkPath<TValue, TPath extends Path, TValid extends Path> =
				TPath extends readonly [infer TFirstKey extends KeyOf<TValue>, ...infer _Rest extends Path]
					? AcceptPath<readonly [...TValid, TFirstKey]>
					: TValid;
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "variadic_tuple_base_constraint_ok")
	}

	// Negative: variadic tuple with incompatible element type must still be rejected.
	{
		res := _fp_check(`
			type AcceptNums<T extends readonly number[]> = T;
			type CondBad<B extends boolean> = B extends true ? [string] : number[];
			export type Bad<B extends boolean> = AcceptNums<[...CondBad<B>, 1]>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}
}

// =============================================================================
// 2. Gap T2: `in_target_intersection` propagation through Type_Parameter / Substitution
// =============================================================================

@(test)
test_oss_final_tparam_weak_type_in_target_intersection :: proc(t: ^testing.T) {
	// Positive: constrained Type_Parameter satisfying an intersection of two weak types.
	{
		res := _fp_check(`
			type WeakA = { splitOnNumbers?: boolean; splitOnPunctuation?: boolean };
			type WeakB = { preserveConsecutiveUppercase?: boolean; preserveLeadingUnderscores?: boolean };
			type Combined = WeakA & WeakB;
			type UseCombined<O extends Combined> = O;
			export type Forward<Options extends Combined> = UseCombined<Options>;
			export type Narrowed<Options> = Options extends Combined ? UseCombined<Options> : never;
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "tparam_in_target_intersection_ok")
	}

	// Negative: unrelated non-empty constraint against standalone weak type must still emit weak-type error.
	{
		res := _fp_check(`
			type WeakB = { preserveConsecutiveUppercase?: boolean };
			type UseWeakB<O extends WeakB> = O;
			export type Bad<Options extends { unrelated: string }> = UseWeakB<Options>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "expected error for unrelated constraint against weak target")
	}
}

// =============================================================================
// 3. Gap K1: `keyof` of deferred conditional target (Kysely ShadowTableWith pattern)
// =============================================================================

@(test)
test_oss_final_keyof_deferred_conditional_target :: proc(t: ^testing.T) {
	// Positive: A, TB | A, and Substitution(TE, keyof DB) satisfy keyof ShadowTableWith<DB, ..., R>.
	{
		res := _fp_check(`
			type ShadowMapped<DB, A extends keyof any, R> = {
				[C in keyof DB | A]: C extends A ? R : C extends keyof DB ? DB[C] : never;
			};
			type ShadowTableWith<DB, A extends keyof any, R> =
				string extends A | keyof DB
					? DB & { [C in A]: R }
					: ShadowMapped<DB, A, R>;
			type QB<DB, TB extends keyof DB> = { db: DB; tb: TB };

			export type JoinAlias<DB, TB extends keyof DB, A extends string, R> =
				QB<ShadowTableWith<DB, A, R>, TB | A>;
			export type JoinSelf<DB, TB extends keyof DB, TE> =
				TE extends keyof DB
					? QB<ShadowTableWith<DB, TE, DB[TE]>, TB | TE>
					: never;
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "keyof_deferred_conditional_ok")
	}

	// Negative: unrelated key or circular constraint must still fail.
	{
		res := _fp_check(`
			type ShadowMapped<DB, A extends keyof any, R> = {
				[C in keyof DB | A]: C extends A ? R : C extends keyof DB ? DB[C] : never;
			};
			type ShadowTableWith<DB, A extends keyof any, R> =
				string extends A | keyof DB
					? DB & { [C in A]: R }
					: ShadowMapped<DB, A, R>;
			type QB<DB, TB extends keyof DB> = { db: DB; tb: TB };

			export type Bad<DB, A extends string, U extends string, R> =
				QB<ShadowTableWith<DB, A, R>, U>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}
}

// =============================================================================
// 4. Gap V1: Multiple `infer` occurrences intersect implied constraints (tsgo parity)
// =============================================================================

@(test)
test_oss_final_infer_multi_occurrence_intersection_constraint :: proc(t: ^testing.T) {
	// Positive: Valibot MapSchema<infer TKey> | RecordSchema<infer TKey> intersects TKey constraints.
	{
		res := _fp_check(`
			interface BaseSchema<TInput> {
				readonly "~types"?: { readonly input: TInput } | undefined;
			}
			interface MapSchema<TKey extends BaseSchema<unknown>> {
				readonly kind: "map";
				readonly key: TKey;
			}
			interface RecordSchema<TKey extends BaseSchema<string>> {
				readonly kind: "record";
				readonly key: TKey;
			}
			type InferInput<T extends BaseSchema<unknown>> = NonNullable<T["~types"]>["input"];
			type DotPath<TKey extends string | number | symbol> = TKey;

			export type IssuePath<TSchema> =
				TSchema extends MapSchema<infer TKey> | RecordSchema<infer TKey>
					? DotPath<InferInput<TKey>>
					: never;
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "infer_intersection_constraint_ok")
	}

	// Negative: when neither branch constrains input to PropertyKey, constraint check must fail.
	{
		res := _fp_check(`
			interface BaseSchema<TInput> {
				readonly "~types"?: { readonly input: TInput } | undefined;
			}
			interface MapSchema<TKey extends BaseSchema<unknown>> {
				readonly kind: "map";
				readonly key: TKey;
			}
			type InferInput<T extends BaseSchema<unknown>> = NonNullable<T["~types"]>["input"];
			type DotPath<TKey extends string | number | symbol> = TKey;

			export type BadPath<TSchema> =
				TSchema extends MapSchema<infer TKey>
					? DotPath<InferInput<TKey>>
					: never;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}
}

// =============================================================================
// 5. Gap V2: Mapped value keys against `keyof TObject` & target Substitution -> base
// =============================================================================

@(test)
test_oss_final_mapped_value_keys_and_target_substitution :: proc(t: ^testing.T) {
	// Positive: OptionalInputKeys<TEntries> <: keyof TObject + keyof Substitution(O, object) <: keyof O.
	{
		res := _fp_check(`
			interface Entry { readonly kind: string; }
			interface OptEntry extends Entry { readonly opt: true; readonly def: unknown; }
			type Entries = Record<string, Entry>;
			type InferEntries<TEntries extends Entries> = { -readonly [K in keyof TEntries]: TEntries[K] };
			type OptionalKeys<TEntries extends Entries> = {
				[K in keyof TEntries]: TEntries[K] extends OptEntry ? K : never;
			}[keyof TEntries];
			type MarkOptional<TObject, TKeys extends keyof TObject> = Omit<TObject, TKeys>;

			export type WithQ<
				TEntries extends Entries,
				TObject extends InferEntries<TEntries>,
			> = MarkOptional<TObject, OptionalKeys<TEntries>>;

			type Lookup<O, K extends keyof O> = O[K];
			export type JsonKey<
				O,
				K extends (O extends object ? keyof NonNullable<O> & string : never),
			> = Lookup<O, K>;

			type KeysExcept<T, K> = T extends readonly unknown[] ? Exclude<keyof T, K> & ` + "`${number}`" + ` : Exclude<keyof T, K>;
			type UseKeys<T, K extends keyof T> = K;
			export type ExceptOk<Base, Keys> = Base extends unknown ? UseKeys<Base, KeysExcept<Base, Keys>> : never;
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "mapped_keys_and_target_substitution_ok")
	}

	// Negative: mapped value producing non-key type must still fail keyof TObject.
	{
		res := _fp_check(`
			type Entries = Record<string, { kind: string }>;
			type InferEntries<TEntries extends Entries> = { [K in keyof TEntries]: TEntries[K] };
			type BadKeys<TEntries extends Entries> = { [K in keyof TEntries]: boolean }[keyof TEntries];
			type MarkOptional<TObject, TKeys extends keyof TObject> = Omit<TObject, TKeys>;

			export type Bad<
				TEntries extends Entries,
				TObject extends InferEntries<TEntries>,
			> = MarkOptional<TObject, BadKeys<TEntries>>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}
}

// =============================================================================
// 6. Gap V3: Intersection source unmatched required-property check (`Omit<any, K> & {...}`)
//    -> `TS2394` overload incompatibility on Valibot `required()` / `requiredAsync()`
// =============================================================================

@(test)
test_oss_final_omit_any_intersection_and_overload_compat :: proc(t: ^testing.T) {
	// Negative: Omit<any, 'entries'> & { entries: ... } is missing required properties of Omit<ObjA, 'entries'>
	// -> overload 0 MUST emit DIAG_T_OVERLOAD_INCOMPATIBLE (and break before overload 1).
	{
		res := _fp_check(`
			interface ObjA { readonly type: "a"; readonly entries: Record<string, string>; readonly extra: number; }
			interface ObjB { readonly type: "b"; readonly entries: Record<string, string>; readonly extra: number; }
			type Schema = (ObjA | ObjB) & { pipe?: never };
			type WithReq<TSchema extends Schema, TMsg extends string | undefined> =
				TSchema extends { readonly type: "a"; readonly entries: infer E extends Record<string, string> }
					? Omit<TSchema, "entries"> & { readonly entries: { [K in keyof E]: TMsg } }
					: TSchema extends { readonly type: "b"; readonly entries: infer E extends Record<string, string> }
						? Omit<TSchema, "entries"> & { readonly entries: { [K in keyof E]: TMsg } }
						: never;

			export function required<const TSchema extends Schema>(s: TSchema): WithReq<TSchema, undefined>;
			export function required<const TSchema extends Schema, const TMsg extends string | undefined>(s: TSchema, m: TMsg): WithReq<TSchema, TMsg>;
			export function required(s: Schema, m?: string): WithReq<Schema, string | undefined> {
				return s as any;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), 1)
	}

	// Positive: `@ts-expect-error` on overload 0 is cleanly satisfied (zero unused_ts_expect_error)!
	{
		res := _fp_check(`
			interface ObjA { readonly type: "a"; readonly entries: Record<string, string>; readonly extra: number; }
			interface ObjB { readonly type: "b"; readonly entries: Record<string, string>; readonly extra: number; }
			type Schema = (ObjA | ObjB) & { pipe?: never };
			type WithReq<TSchema extends Schema, TMsg extends string | undefined> =
				TSchema extends { readonly type: "a"; readonly entries: infer E extends Record<string, string> }
					? Omit<TSchema, "entries"> & { readonly entries: { [K in keyof E]: TMsg } }
					: TSchema extends { readonly type: "b"; readonly entries: infer E extends Record<string, string> }
						? Omit<TSchema, "entries"> & { readonly entries: { [K in keyof E]: TMsg } }
						: never;

			// @ts-expect-error overload 0 incompatible with impl
			export function required<const TSchema extends Schema>(s: TSchema): WithReq<TSchema, undefined>;
			export function required<const TSchema extends Schema, const TMsg extends string | undefined>(s: TSchema, m: TMsg): WithReq<TSchema, TMsg>;
			export function required(s: Schema, m?: string): WithReq<Schema, string | undefined> {
				return s as any;
			}
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "required_ts_expect_error_satisfied")
	}

	// Direct intersection vs concrete Omit check (matching tsc TS2739).
	{
		res := _fp_check(`
			interface ObjA { readonly type: "a"; readonly entries: Record<string, string>; readonly extra: number; }
			declare const oai: Omit<any, "entries"> & { readonly entries: { [x: string]: undefined } };
			export const bad: Omit<ObjA, "entries"> = oai;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}
