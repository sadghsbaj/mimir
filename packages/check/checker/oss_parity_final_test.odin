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

// =============================================================================
// 6. @types/node skipLibCheck:false Parity — 4 General TypeScript Semantics Fixes
// =============================================================================

@(test)
test_node_types_polymorphic_this_tparam_and_deferred_conditional_constraint :: proc(t: ^testing.T) {
	// Positive: `Type_Parameter` and deferred `Conditional` (`InstanceType<Request>`) satisfying
	// generic constraints whose base class uses polymorphic `this` (`on(): this`), matching tsgo
	// `relater.go:3709` (`getTypeWithThisArgument(constraint, source)` fallback).
	{
		res := _fp_check(`
			declare class EventEmitter { on(ev: string): this; }
			declare class IncomingMessage extends EventEmitter { url?: string; }
			declare class OutgoingMessage<Request extends IncomingMessage = IncomingMessage> extends EventEmitter {
				readonly req: Request;
			}
			declare class ServerResponse<Request extends IncomingMessage = IncomingMessage> extends OutgoingMessage<Request> {
				statusCode: number;
			}
			export interface ServerOptions<
				Request extends typeof IncomingMessage = typeof IncomingMessage,
				Response extends typeof ServerResponse<InstanceType<Request>> = typeof ServerResponse,
			> {
				IncomingMessage?: Request;
				ServerResponse?: Response;
			}
			declare class Stream extends EventEmitter { pipe(): void; }
			declare class Readable extends Stream { readable: boolean; }
			export interface StreamOptions<T extends Stream> { self?: T; }
			export interface ReadableOptions<T extends Readable = Readable> extends StreamOptions<T> { enc?: string; }
		`)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "polymorphic_this_tparam_and_instancetype_ok")
	}

	// Negative: incompatible constructor `InstanceType<Other>` must STILL emit T3144.
	{
		res := _fp_check(`
			declare class EventEmitter { on(ev: string): this; }
			declare class IncomingMessage extends EventEmitter { url?: string; }
			declare class Unrelated { id: number; }
			declare class ServerResponse<Request extends IncomingMessage = IncomingMessage> {
				readonly req: Request;
			}
			export interface BadServerOptions<
				Request extends typeof Unrelated = typeof Unrelated,
				Response extends typeof ServerResponse<InstanceType<Request>> = typeof ServerResponse,
			> {
				req?: Request;
				res?: Response;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT) >= 1, "incompatible InstanceType<Unrelated> must emit T3144")
	}
}

@(test)
test_node_types_globalthis_import_equals_and_declare_global_heritage :: proc(t: ^testing.T) {
	// Positive: `import x = globalThis.x` resolves global symbols cleanly, and `interface Console extends console.Console`
	// inside `declare global` with `var console: Console` resolves `console` via namespace meaning (`import * as console`).
	{
		files := [2]program.Memory_File{
			{
				path = "/app/defs.d.ts",
				content = `
declare function globalAtob(data: string): string;
declare module "mod:buffer" {
	export import atob = globalThis.globalAtob;
}
declare module "mod:console" {
	namespace console {
		interface Console { log(msg: string): void; }
	}
	var console: console.Console;
	export = console;
}
`,
			},
			{
				path = "/app/main.d.ts",
				content = `
export {};
import * as console from "mod:console";
import { atob } from "mod:buffer";
declare global {
	interface Console extends console.Console {}
	var console: Console;
}
export declare const decoded: ReturnType<typeof atob>;
`,
			},
		}
		roots := [2]string{"/app/defs.d.ts", "/app/main.d.ts"}
		cfg := _fp_strict_cfg()
		cfg.options.skip_lib_check = false
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "globalthis_import_equals_and_console_merge_ok")
	}

	// Negative: `import missing = globalThis.DoesNotExist` must still emit T3122.
	{
		res := _fp_check(`
			import missing = globalThis.DefinitelyDoesNotExist;
			void missing;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_CANNOT_FIND_NAMESPACE), 1)
	}
}

@(test)
test_node_types_namespace_type_only_export_class_merge_and_compose :: proc(t: ^testing.T) {
	// Positive 1: `var process` + type-only `namespace process { export { ProcessEventMap }; }` merges without T3118.
	// Positive 2: bottom-up class+merged-namespace constructor resolution (`Hash extends Stream.Transform`
	//             checked before `class Stream; namespace Stream { class Duplex extends Stream; class Transform extends Duplex; }`)
	//             produces zero false T3157 circular_type diagnostics.
	// Positive 3: mutually recursive generic conditional alias constraints (`ComposeTransform` <-> `ComposeTransformSource`)
	//             and contravariant `infer I` default constraint in `compose<S, T, D>` pass cleanly.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/a_consumer.d.ts",
				content = `
import { Transform } from "mod:stream";
export class Hash extends Transform { digest(): string; }
`,
			},
			{
				path = "/app/b_stream_and_process.d.ts",
				content = `
declare module "mod:process" {
	interface ProcessEventMap { exit: [code: number]; }
	global {
		var myProcess: { pid: number };
		namespace myProcess {
			export { ProcessEventMap };
		}
	}
}
declare module "mod:stream" {
	interface ReadableStream<R = any> { r: R; }
	interface WritableStream<W = any> { w(x: W): void; }
	interface TransformStream<I = any, O = any> {
		readonly readable: ReadableStream<O>;
		readonly writable: WritableStream<I>;
	}
	interface NodeReadable {
		read(): string | Uint8Array;
		[Symbol.asyncIterator](): AsyncIterableIterator<string | Uint8Array>;
	}
	interface NodeRW extends NodeReadable { write(x: any): void; }

	class Stream { pipe(): void; }
	namespace Stream {
		export { Stream };
	}
	namespace Stream {
		class Readable extends Stream { readable: boolean; }
		class Writable extends Stream { writable: boolean; }
		class Duplex extends Stream { constructor(opts?: { x?: Duplex }); }
		interface Duplex extends Readable, Writable {}
		class Transform extends Duplex { constructor(opts?: { y?: Transform }); }

		type ComposeSource<O> = NodeReadable | ReadableStream<O> | Iterable<O> | AsyncIterable<O> | (() => AsyncIterable<O>);
		type ComposeTransformStreams<I, O> = NodeRW | TransformStream<I, O>;
		type ComposeTransformGenerator<I, O> = (source: AsyncIterable<I>) => AsyncIterable<O>;
		type ComposeTransform<S extends ComposeTransformSource<any>, O> = S extends
			ComposeSource<infer I> | ComposeTransformStreams<any, infer I> | ComposeTransformGenerator<any, infer I>
			? ComposeTransformStreams<I, O> | ComposeTransformGenerator<I, O>
			: never;
		type ComposeTransformSource<O> = ComposeSource<O> | ComposeTransform<any, O>;
		type ComposeDestination<S extends ComposeTransformSource<any>> = S extends ComposeTransformSource<infer I>
			? ((source: AsyncIterable<I>) => void)
			: never;

		function compose<
			S extends ComposeSource<any> | ComposeTransform<any, any>,
			T extends ComposeTransform<S, any>,
			D extends ComposeTransform<T, any> | ComposeDestination<T>,
		>(source: S, transform: T, destination: D): Duplex;
	}
	export = Stream;
}
`,
			},
		}
		roots := [2]string{"/app/a_consumer.d.ts", "/app/b_stream_and_process.d.ts"}
		cfg := _fp_strict_cfg()
		cfg.options.skip_lib_check = false
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "stream_namespace_merge_and_compose_ok")
	}

	// Negative 1: `var` merged with an instantiated namespace (exporting a value) MUST still emit T3118.
	{
		res := _fp_check(`
			declare var valNs: number;
			declare namespace valNs {
				export const x: number;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_DUPLICATE_IDENTIFIER), 1)
	}

	// Negative 2: invalid concrete type arg to `ComposeTransform<number, any>` MUST still emit T3144.
	{
		res := _fp_check(`
			type ComposeSource<O> = Iterable<O>;
			type ComposeTransform<S extends ComposeTransformSource<any>, O> = S extends ComposeSource<infer I>
				? (src: AsyncIterable<I>) => AsyncIterable<O>
				: never;
			type ComposeTransformSource<O> = ComposeSource<O> | ComposeTransform<any, O>;
			export type Bad = ComposeTransform<number, any>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}
}

@(test)
test_node_types_builtin_iterator_return_intrinsic :: proc(t: ^testing.T) {
	// Positive: 0-arg `type BuiltinIteratorReturn = intrinsic;` (from embedded `lib.es2015.iterable.d.ts`)
	// resolves cleanly to `undefined` under strict mode with 0 T3143 errors.
	{
		files := [1]program.Memory_File{
			{
				path = "/app/main.ts",
				content = `
					export const ok: BuiltinIteratorReturn = undefined;
					export interface CustomIter<T> extends Iterator<T, BuiltinIteratorReturn, unknown> {}
				`,
			},
		}
		roots := [1]string{"/app/main.ts"}
		cfg := _fp_strict_cfg()
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		cfg.options.skip_lib_check = false
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "builtin_iterator_return_intrinsic_ok")
	}

	// Negative: passing type arguments to `BuiltinIteratorReturn<string>` must emit T3143,
	// and assigning a non-undefined value under strict mode must fail assignability.
	{
		files := [1]program.Memory_File{
			{
				path = "/app/main.ts",
				content = `
					export type BadArity = BuiltinIteratorReturn<string>;
					export const badVal: BuiltinIteratorReturn = 123;
				`,
			},
		}
		roots := [1]string{"/app/main.ts"}
		cfg := _fp_strict_cfg()
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_ARG_COUNT), 1)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_node_types_ctor_default_and_forward_nested_namespace :: proc(t: ^testing.T) {
	// Positive:
	//  1. Non-local class constructor with self-referential static member + mapped generic static constraint
	//     (`typeof EventEmitter` / `typeof IncomingMessage`) MUST NOT trigger `T3156` / `T3144` when used
	//     as `Request extends typeof IncomingMessage = typeof IncomingMessage`.
	//  2. Forward reference to a nested ambient namespace member (`typeof constants.DONT_CONTEXTIFY`)
	//     declared later inside `declare module` MUST resolve on demand without `T3137 exp="{}"`.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/vm.d.ts",
				content = `
					declare module "my-vm" {
						interface Context { [k: string]: unknown }
						function createContext(ctx?: Context | typeof constants.DONT_CONTEXTIFY): Context;
						namespace constants {
							const DONT_CONTEXTIFY: number;
						}
					}
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					import { createContext, constants } from "my-vm";
					type EventMap<T> = { [K in keyof T]: unknown[] };
					declare class EventEmitter {
						static readonly EventEmitter: typeof EventEmitter;
						static on<E extends EventMap<E>>(emitter: EventEmitter, map?: E): void;
						on(event: string): this;
					}
					declare class IncomingMessage extends EventEmitter {
						url?: string;
					}
					export interface ServerOptions<
						Request extends typeof IncomingMessage = typeof IncomingMessage,
					> {
						IncomingMessage?: Request;
					}
					export const ctx = createContext(constants.DONT_CONTEXTIFY);
				`,
			},
		}
		roots := [2]string{"/app/vm.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _fp_strict_cfg(), context.allocator)
		defer check_memory_result_destroy(&res)
		_fp_expect_ok(t, &res, "node_ctor_default_and_forward_nested_ns_ok")
	}

	// Negative: non-existent member on forward nested namespace MUST still emit T3137.
	{
		files := [1]program.Memory_File{
			{
				path = "/app/vm_bad.d.ts",
				content = `
					declare module "my-vm-bad" {
						function run(x?: typeof constants.MISSING_CONST): void;
						namespace constants {
							const DONT_CONTEXTIFY: number;
						}
					}
				`,
			},
		}
		roots := [1]string{"/app/vm_bad.d.ts"}
		res := check_memory_files(files[:], roots[:], _fp_strict_cfg(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _fp_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}
}
