#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wp1_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wp1_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_wp1_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_wp1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _wp1_error_count(res)
	if errs != 0 {
		_wp1_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_wp1_expect_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result, expected_min: int = 1) {
	errs := _wp1_error_count(res)
	if errs < expected_min {
		_wp1_log_diags(res)
	}
	testing.expect(t, errs >= expected_min, "expected at least one type error")
}

// =============================================================================
// 1. tsgo-Exact Variance Fast-Path (.Unmeasurable Identity, .Unreliable, Fast-Fail, .Comparable)
// =============================================================================

@(test)
test_wave_p1_variance_unmeasurable_identity_and_fallback :: proc(t: ^testing.T) {
	// Positive: `.Unmeasurable` parameter succeeds in O(1) when args are structurally identical
	// (distinct anonymous object Type_Ids) AND falls back structurally when args differ!
	res := _wp1_check(`
type CondTag<T> = T extends string ? number : boolean;
interface Heavy<T> {
	tag: CondTag<T>;
	self(): Heavy<T>;
}

declare let h1: Heavy<{ a: number; b: string }>;
declare let h2: Heavy<{ a: number; b: string }>;
h2 = h1;

// Structural fallback when .Unmeasurable identity fails:
// ConstBox<number> has val: string, ConstBox<boolean> also has val: string!
type AlwaysStr<T> = T extends number ? string : string;
interface ConstBox<T> {
	val: AlwaysStr<T>;
}
declare let cbNum: ConstBox<number>;
declare let cbBool: ConstBox<boolean>;
cbBool = cbNum;

// Covariant void target still allows structural fallback!
interface Producer<T> {
	run: () => T;
}
declare let pNum: Producer<number>;
declare let pVoid: Producer<void>;
pVoid = pNum;

// Nested .Comparable short-circuit (must not blow up exponentially).
interface Wrap<T> {
	inner: T;
	next(): Wrap<T>;
}
type Deep<T> = Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<T>>>>>>;
declare let d1: Deep<string | number>;
const d2 = d1 as Deep<string>;
void [h2, cbBool, pVoid, d2];
`)
	defer check_memory_result_destroy(&res)
	_wp1_expect_ok(t, &res)

	// Negative: reliable variance fast-fail on mismatched covariant/contravariant/comparable generics!
	bad_cov := _wp1_check(`
interface Box<T> { value: T; }
declare let bs: Box<string>;
const bn: Box<number> = bs;
void bn;
`)
	defer check_memory_result_destroy(&bad_cov)
	_wp1_expect_errors(t, &bad_cov)

	bad_comp := _wp1_check(`
interface Box<T> { value: T; }
declare let bs: Box<string>;
const bn = bs as Box<number>;
void bn;
`)
	defer check_memory_result_destroy(&bad_comp)
	_wp1_expect_errors(t, &bad_comp)
}

// =============================================================================
// 2. Sibling Empty-Interface Shared-Generic-Base Fast Path
// =============================================================================

@(test)
test_wave_p1_sibling_empty_interfaces_shared_generic_base :: proc(t: ^testing.T) {
	// Positive: distinct empty interfaces extending the same generic base relate via base variance.
	ok := _wp1_check(`
interface Builder<T> {
	value: T;
	clone(): this;
	step1(): this;
	step2(): this;
}
interface SibStr extends Builder<string> {}
interface SibUnion extends Builder<string | number> {}
declare let sStr: SibStr;
const sUnion: SibUnion = sStr;

// Generic empty sibling interfaces:
interface GenA<T> extends Builder<T> {}
interface GenB<U> extends Builder<U> {}
declare let ga: GenA<number>;
const gb: GenB<number | boolean> = ga;

// Recursive sibling empty interfaces (must terminate via coinductive stack):
interface RecA extends Builder<RecA> {}
interface RecB extends Builder<RecB> {}
declare let ra: RecA;
const rb: RecB = ra;
void [sUnion, gb, rb];
`)
	defer check_memory_result_destroy(&ok)
	_wp1_expect_ok(t, &ok)

	// Negative: incompatible base type args fail.
	bad_args := _wp1_check(`
interface Builder<T> { value: T; clone(): this; }
interface SibStr extends Builder<string> {}
interface SibNum extends Builder<number> {}
declare let sStr: SibStr;
const sNum: SibNum = sStr;
void sNum;
`)
	defer check_memory_result_destroy(&bad_args)
	_wp1_expect_errors(t, &bad_args)

	// Negative: non-empty sibling target MUST NOT use empty-interface fast path.
	bad_non_empty := _wp1_check(`
interface Builder<T> { value: T; }
interface EmptySib extends Builder<string> {}
interface NonEmptySib extends Builder<string> { extra: number; }
declare let e: EmptySib;
const ne: NonEmptySib = e;
void ne;
`)
	defer check_memory_result_destroy(&bad_non_empty)
	_wp1_expect_errors(t, &bad_non_empty)
}

// =============================================================================
// 3. Deferred Non-Homomorphic Mapped -> Index Signature & Homomorphic Tuple Base
// =============================================================================

@(test)
test_wave_p1_deferred_mapped_index_and_tuple_base_constraint :: proc(t: ^testing.T) {
	// Positive: non-homomorphic deferred mapped types assignable to index-signature targets
	// and homomorphic mapped types over array/tuple-constrained sources assignable to `readonly unknown[]`.
	ok := _wp1_check(`
type AllKeys<T> = T extends any ? keyof T : never;
function optMappedToIndex<T>(x: { [P in AllKeys<T>]?: string[] }): { [k: string]: string[] | undefined } {
	return x;
}
function optMappedToMultiIndex<T>(x: { [P in AllKeys<T>]?: string[] }): { [P in AllKeys<any>]?: string[] } {
	return x;
}
function keyMappedToReadonlyRecord<S>(x: { [k in keyof S & string]: k }): Readonly<Record<string, string | number>> {
	return x;
}

type NeedsROArr<A extends readonly unknown[]> = A;
type MapTP<T extends readonly unknown[]> = NeedsROArr<{ [K in keyof T]: [T[K]] }>;
type MapIA<Chunks extends readonly (readonly unknown[])[], I extends keyof Chunks> = NeedsROArr<{ [K in keyof Chunks[I]]: string }>;
type MapCond<T extends readonly unknown[], Flag extends boolean> = NeedsROArr<{ [K in keyof (Flag extends true ? T : readonly number[])]: string }>;

declare const _ok1: MapTP<[number, string]>;
declare const _ok2: MapIA<[[1, 2]], 0>;
declare const _ok3: MapCond<[string], true>;
void [optMappedToIndex, optMappedToMultiIndex, keyMappedToReadonlyRecord, _ok1, _ok2, _ok3];
`)
	defer check_memory_result_destroy(&ok)
	_wp1_expect_ok(t, &ok)

	// Negative 1: value type mismatch against index signature.
	bad_val := _wp1_check(`
function badVal<T>(x: { [P in keyof T]: number }): { [k: string]: string } {
	return x;
}
void badVal;
`)
	defer check_memory_result_destroy(&bad_val)
	_wp1_expect_errors(t, &bad_val)

	// Negative 2: optional mapped type (`| undefined`) not assignable to non-optional index value.
	bad_opt := _wp1_check(`
function badOpt<T>(x: { [P in keyof T]?: string }): { [k: string]: string } {
	return x;
}
void badOpt;
`)
	defer check_memory_result_destroy(&bad_opt)
	_wp1_expect_errors(t, &bad_opt)

	// Negative 3: target with concrete required property cannot be satisfied by deferred mapped type.
	bad_req := _wp1_check(`
function badReq<T>(x: { [P in keyof T]: string }): { [k: string]: string; mustExist: string } {
	return x;
}
void badReq;
`)
	defer check_memory_result_destroy(&bad_req)
	_wp1_expect_errors(t, &bad_req)

	// Negative 4: readonly homomorphic tuple mapped type NOT assignable to mutable `unknown[]`.
	bad_ro := _wp1_check(`
type NeedsMutArr<A extends unknown[]> = A;
type BadMut<T extends readonly unknown[]> = NeedsMutArr<{ [K in keyof T]: string }>;
declare const _b: BadMut<readonly [1]>;
void _b;
`)
	defer check_memory_result_destroy(&bad_ro)
	_wp1_expect_errors(t, &bad_ro)
}

// =============================================================================
// 4. Primitives Are NEVER Implicitly Indexable Against String/Symbol Index Signatures
// =============================================================================

@(test)
test_wave_p1_primitives_not_implicitly_indexable :: proc(t: ^testing.T) {
	// Positive: conditional checks evaluate `primitive extends Record<any, any>` to `false`,
	// `string` still satisfies `{ [k: number]: string }` and `{ length: number }`,
	// and boxed `String` object interface STILL satisfies `Record<string, any>` in BOTH orders!
	ok := _wp1_check(`
type IsStrRecAny = string extends Record<any, any> ? true : false;
type IsStrRecStr = string extends Record<string, any> ? true : false;
type IsNumRecAny = number extends Record<any, any> ? true : false;
type IsBoolRecAny = boolean extends Record<any, any> ? true : false;
type IsSymRecAny = symbol extends Record<any, any> ? true : false;
type IsLitRecAny = "abc" extends Record<any, any> ? true : false;
type IsTplRecAny = ` + "`pre_${string}`" + ` extends Record<any, any> ? true : false;

const c1: false = (null as unknown as IsStrRecAny);
const c2: false = (null as unknown as IsStrRecStr);
const c3: false = (null as unknown as IsNumRecAny);
const c4: false = (null as unknown as IsBoolRecAny);
const c5: false = (null as unknown as IsSymRecAny);
const c6: false = (null as unknown as IsLitRecAny);
const c7: false = (null as unknown as IsTplRecAny);

// String satisfies numeric index signature & { length: number }:
const sNumIdx: { [k: number]: string } = "hello";
const sAnyNumIdx: { [k: number]: any } = "hello";
const sLen: { length: number } = "hello";

// Cache isolation check: boxed String (non-primitive) IS assignable to Record<string, any>
// even AFTER checking primitive string against Record<string, any>!
declare const boxedStr: String;
const recFromBoxed: Record<string, any> = boxedStr;
void [c1, c2, c3, c4, c5, c6, c7, sNumIdx, sAnyNumIdx, sLen, recFromBoxed];
`)
	defer check_memory_result_destroy(&ok)
	_wp1_expect_ok(t, &ok)

	// Reverse cache isolation check: boxed `String` checked FIRST must NOT poison primitive `string`!
	bad_after_boxed := _wp1_check(`
declare const boxedStr: String;
const okBoxed: Record<string, any> = boxedStr;
const badPrim: Record<string, any> = "hello";
void [okBoxed, badPrim];
`)
	defer check_memory_result_destroy(&bad_after_boxed)
	_wp1_expect_errors(t, &bad_after_boxed)

	// Negative: number is NOT assignable to numeric index signature `{ [k: number]: any }`!
	bad_num_idx := _wp1_check(`
const badNum: { [k: number]: any } = 42;
void badNum;
`)
	defer check_memory_result_destroy(&bad_num_idx)
	_wp1_expect_errors(t, &bad_num_idx)
}

// =============================================================================
// 5. `_type_mentions_this_type` Traverses `cond.mapper` and `md.mapper`
// =============================================================================

@(test)
test_wave_p1_type_mentions_this_in_conditional_and_mapped_mappers :: proc(t: ^testing.T) {
	// Direct unit check on `_type_mentions_this_type` for `.Conditional` and `.Mapped` whose
	// `this` type parameter lives exclusively inside `.mapper` (not the uninstantiated AST body)!
	res := _wp1_check(`
class Base {
	x = 1;
}
`)
	defer check_memory_result_destroy(&res)
	_wp1_expect_ok(t, &res)

	c := res.checker
	this_tp, _ := ct.make_type_param(&c.store, name = intern_str(c, "this"), is_this_type = true)
	other_tp, _ := ct.make_type_param(&c.store, name = intern_str(c, "X"))
	m_this, _ := ct.make_simple_mapper(&c.store, other_tp, this_tp)
	m_num, _ := ct.make_simple_mapper(&c.store, other_tp, ct.TYPE_NUMBER)

	cond_with_this, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		check_type   = other_tp,
		extends_type = ct.TYPE_STRING,
		true_type    = ct.TYPE_NUMBER,
		false_type   = ct.TYPE_BOOLEAN,
		mapper       = m_this,
	})
	cond_without_this, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		check_type   = other_tp,
		extends_type = ct.TYPE_STRING,
		true_type    = ct.TYPE_NUMBER,
		false_type   = ct.TYPE_BOOLEAN,
		mapper       = m_num,
	})
	testing.expect(t, _type_mentions_this_type(c, cond_with_this, this_tp, 0), "conditional mapper targeting this_tp must be detected")
	testing.expect(t, _type_mentions_this_type(c, cond_with_this, ct.TYPE_NONE, 0), "conditional mapper targeting any this_type must be detected")
	testing.expect(t, !_type_mentions_this_type(c, cond_without_this, this_tp, 0), "conditional mapper targeting number must not mention this_tp")

	map_tp, _ := ct.make_type_param(&c.store, name = intern_str(c, "K"))
	mapped_with_this, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		type_param      = map_tp,
		constraint_type = other_tp,
		template_type   = ct.TYPE_STRING,
		mapper          = m_this,
	})
	mapped_without_this, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		type_param      = map_tp,
		constraint_type = other_tp,
		template_type   = ct.TYPE_STRING,
		mapper          = m_num,
	})
	testing.expect(t, _type_mentions_this_type(c, mapped_with_this, this_tp, 0), "mapped mapper targeting this_tp must be detected")
	testing.expect(t, _type_mentions_this_type(c, mapped_with_this, ct.TYPE_NONE, 0), "mapped mapper targeting any this_type must be detected")
	testing.expect(t, !_type_mentions_this_type(c, mapped_without_this, this_tp, 0), "mapped mapper targeting number must not mention this_tp")

	// End-to-end: covariant generic property referencing conditional-mapped `this` (like Zod v4's
	// `"~standard": StandardProps<ExtractInput<this>, ExtractOutput<this>>`) still allows `Derived <: Base`,
	// while contravariant generic property referencing conditional-mapped `this` blocks `Derived <: Base`!
	cov_ok := _wp1_check(`
type ExtractOut<T> = T extends { _out: infer O } ? O : never;
interface StandardProps<O> { readonly validate: (v: unknown) => O; }
interface BaseSchema<out O = unknown> {
	_out: O;
	props: StandardProps<ExtractOut<this>>;
}
interface StrSchema extends BaseSchema<string> {
	extra: number;
}
declare const s: StrSchema;
const b: BaseSchema<unknown> = s;
void b;
`)
	defer check_memory_result_destroy(&cov_ok)
	_wp1_expect_ok(t, &cov_ok)

	contra_bad := _wp1_check(`
type WrapThis<T> = T extends object ? T : never;
interface Consumer<T> { accept: (v: T) => void; }
class BaseContra {
	consumer!: Consumer<WrapThis<this>>;
}
class DerivedContra extends BaseContra {
	extra = 1;
}
declare const d: DerivedContra;
const b: BaseContra = d;
void b;
`)
	defer check_memory_result_destroy(&contra_bad)
	_wp1_expect_errors(t, &contra_bad)
}

// =============================================================================
// 6. Distinct Unconstrained Type_Parameters Are NOT `.Comparable`
// =============================================================================

@(test)
test_wave_p1_distinct_type_params_not_comparable :: proc(t: ^testing.T) {
	// Positive: same type param, `T extends U` (both directions), unconstrained `T` vs concrete types,
	// and `T` vs `any`/`unknown` ARE comparable.
	ok := _wp1_check(`
function related<U, T extends U>(x: T, y: U) {
	const a = x as U;
	const b = y as T;
	return [a, b];
}
function concrete<T>(x: T, obj: { a: number }) {
	const a = x as T;
	const b = x as { a: number };
	const c = obj as T;
	const d = x as unknown;
	const e = x as any;
	return [a, b, c, d, e];
}
void [related, concrete];
`)
	defer check_memory_result_destroy(&ok)
	_wp1_expect_ok(t, &ok)

	// Negative 1: distinct unconstrained type params `TInput as TOutput`.
	bad_direct := _wp1_check(`
function badCast<TInput, TOutput>(x: TInput) {
	return x as TOutput;
}
void badCast;
`)
	defer check_memory_result_destroy(&bad_direct)
	_wp1_expect_errors(t, &bad_direct)

	// Negative 2: Valibot `rawTransform` pattern (`SuccessDataset<TInput> as SuccessDataset<TOutput>`).
	bad_valibot := _wp1_check(`
interface SuccessDataset<T> {
	typed: true;
	value: T;
}
function rawTransformLike<TInput, TOutput>(dataset: SuccessDataset<TInput>) {
	return dataset as SuccessDataset<TOutput>;
}
void rawTransformLike;
`)
	defer check_memory_result_destroy(&bad_valibot)
	_wp1_expect_errors(t, &bad_valibot)

	// Negative 3: distinct type params with purely concrete constraints (`T extends string`, `U extends string`).
	bad_concrete_con := _wp1_check(`
function badConstrained<T extends string, U extends string>(x: T) {
	return x as U;
}
void badConstrained;
`)
	defer check_memory_result_destroy(&bad_concrete_con)
	_wp1_expect_errors(t, &bad_concrete_con)
}

// =============================================================================
// 7. Hot-Path Guards Preserve Instantiable Conditional & Discriminated Union Semantics
// =============================================================================

@(test)
test_wave_p1_hot_path_guards_semantics :: proc(t: ^testing.T) {
	// Positive: instantiable union `T | number` still triggers default conditional constraint,
	// and discriminated union splitting still succeeds on multi-object discriminated unions.
	ok := _wp1_check(`
function condToInstUnion<T>(x: T extends string ? T : number): T | number {
	return x;
}

type SplitTarget =
	| { status: "aborted" }
	| { status: "valid"; value: number };
declare const src: { status: "aborted" | "valid"; value: number };
const splitOk: SplitTarget = src;
void [condToInstUnion, splitOk];
`)
	defer check_memory_result_destroy(&ok)
	_wp1_expect_ok(t, &ok)

	// Negative: invalid discriminated union value still fails.
	bad := _wp1_check(`
type SplitTarget =
	| { status: "aborted" }
	| { status: "valid"; value: number };
declare const badSrc: { status: "aborted" | "valid"; value: string };
const splitBad: SplitTarget = badSrc;
void splitBad;
`)
	defer check_memory_result_destroy(&bad)
	_wp1_expect_errors(t, &bad)
}
