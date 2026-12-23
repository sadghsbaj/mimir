#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wd1_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wd1_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_wd1_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_wd1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _wd1_error_count(res)
	if errs != 0 {
		_wd1_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file", require_results)
_wd1_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	sid := _lookup_global_symbol(c, name)
	if sid == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sid)
}

// =============================================================================
// 1. Pure Structural Variance Engine (Composition, Callbacks, Giant Builders)
// =============================================================================

@(test)
test_wave_d1_structural_variance_composition_and_callbacks :: proc(t: ^testing.T) {
	res := _wd1_check(`
interface Box<T> { value: T; }
interface Consumer<T> { run: (x: T) => void; }
interface DoubleContra<T> { nested: Consumer<Consumer<T>>; }
interface ContraBox<T> { nested: Consumer<Box<T>>; }
interface MethodBiv<T> { handle(x: T): void; }
interface CallbackPromise<T> { then<R>(cb: (value: T) => R): CallbackPromise<R>; }
interface KeyofContra<T> { k: keyof T; }
interface ExcludeCov<T> { v: T extends undefined ? never : T; }
interface Phantom<T> { tag: string; }
interface AccessorInv<T> { get x(): T; set x(v: T); }

declare const pNum: CallbackPromise<number>;
declare let pUnion: CallbackPromise<number | string>;
pUnion = pNum;

declare const dcNum: DoubleContra<number>;
declare let dcUnion: DoubleContra<number | string>;
dcUnion = dcNum;

declare const cbUnion: ContraBox<number | string>;
declare let cbNum: ContraBox<number>;
cbNum = cbUnion;
`)
	defer check_memory_result_destroy(&res)
	_wd1_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	dc_v := get_type_param_variances(c, _wd1_find_global_sym(c, "DoubleContra"))
	testing.expect(t, len(dc_v) == 1 && dc_v[0] == {.Covariant}, "Consumer<Consumer<T>> must compose to Covariant")

	cb_v := get_type_param_variances(c, _wd1_find_global_sym(c, "ContraBox"))
	testing.expect(t, len(cb_v) == 1 && cb_v[0] == {.Contravariant}, "Consumer<Box<T>> must compose to Contravariant")

	mb_v := get_type_param_variances(c, _wd1_find_global_sym(c, "MethodBiv"))
	testing.expect(t, len(mb_v) == 1 && mb_v[0] == {}, "MethodBiv<T> must be Bivariant")

	cp_v := get_type_param_variances(c, _wd1_find_global_sym(c, "CallbackPromise"))
	testing.expect(t, len(cp_v) == 1 && cp_v[0] == {.Covariant}, "CallbackPromise<T> with callback param must be Covariant (not Bivariant!)")

	kc_v := get_type_param_variances(c, _wd1_find_global_sym(c, "KeyofContra"))
	testing.expect(t, len(kc_v) == 1 && kc_v[0] == {.Contravariant}, "KeyofContra<T> must be Contravariant")

	ec_v := get_type_param_variances(c, _wd1_find_global_sym(c, "ExcludeCov"))
	testing.expect(t, len(ec_v) == 1 && ec_v[0] == {.Covariant}, "ExcludeCov<T> (`T extends undefined ? never : T`) must be Covariant")

	ph_v := get_type_param_variances(c, _wd1_find_global_sym(c, "Phantom"))
	testing.expect(t, len(ph_v) == 1 && ph_v[0] == {.Independent}, "Phantom<T> must be Independent")

	// Negative check: Consumer<number> MUST NOT assign to Consumer<number | string> and
	// DoubleContra<number | string> MUST NOT assign to DoubleContra<number>!
	res_neg := _wd1_check(`
interface Consumer<T> { run: (x: T) => void; }
interface DoubleContra<T> { nested: Consumer<Consumer<T>>; }
declare const dcUnion: DoubleContra<number | string>;
const bad: DoubleContra<number> = dcUnion;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wd1_error_count(&res_neg) >= 1, "DoubleContra<number | string> must not assign to DoubleContra<number>")
}

@(test)
test_wave_d1_structural_variance_giant_80_method_50_overload_builder :: proc(t: ^testing.T) {
	// Self-recursive 80-method + 50-overload generic builder (models SelectQueryBuilder & ZodObject
	// without mutual-cycle poisoning): pure structural variance MUST compute exact measurable
	// variances in single-digit ms (NO 64-prop / 8-overload cap!) with ZERO `<marker:` leaks!
	sb, _ := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "interface HugeBuilder<Out, In, Tag extends string> {\n")
	strings.write_string(&sb, "\treadonly output: Out;\n")
	strings.write_string(&sb, "\treadonly consume: (x: In) => void;\n")
	strings.write_string(&sb, "\treadonly tag: Tag;\n")
	for i in 0 ..< 50 {
		strings.write_string(&sb, "\t(arg")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": In): HugeBuilder<Out, In, Tag>;\n")
	}
	for i in 0 ..< 80 {
		strings.write_string(&sb, "\tchain")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "<Extra>(extra: Extra): HugeBuilder<Out & Extra, In, Tag>;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, `
declare let bSub: HugeBuilder<"a", string | number, "v1">;
declare let bSup: HugeBuilder<string, string, string>;
bSup = bSub;

declare let bBad: HugeBuilder<"a", number, "v2">;
bBad = bSub;
`)

	start := time.now()
	res := _wd1_check(strings.to_string(sb))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res)

	// Catch real mismatch (`bBad = bSub`) with ZERO `<marker:` diagnostic leakage!
	testing.expect(t, _wd1_error_count(&res) >= 1, "bBad = bSub must report a real type mismatch")
	for d in res.diags.items {
		testing.expect(t, !strings.contains(d.expected, "marker:"), "no variance marker in expected diag")
		testing.expect(t, !strings.contains(d.found, "marker:"), "no variance marker in found diag")
		testing.expect(t, !strings.contains(d.hint, "marker:"), "no variance marker in hint diag")
	}

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c != nil {
		v := get_type_param_variances(c, _wd1_find_global_sym(c, "HugeBuilder"))
		testing.expect_value(t, len(v), 3)
		testing.expect_value(t, v[0], ct.Variance_Flags{.Covariant})
		testing.expect_value(t, v[1], ct.Variance_Flags{.Contravariant})
		testing.expect_value(t, v[2], ct.Variance_Flags{.Covariant})
	}

	testing.expectf(t, elapsed_ms < 250.0, "80-method + 50-overload builder must check fast, got %.2fms", elapsed_ms)
}

@(test)
test_wave_d1_structural_explicit_variance_validation_no_marker_leak :: proc(t: ^testing.T) {
	res := _wd1_check(`
export interface BadOut<out T> {
	consume: (x: T) => void;
}
export interface BadIn<in T> {
	produce: () => T;
}
export interface GoodOut<out T> {
	readonly value: T;
	map<U>(fn: (x: T) => U): GoodOut<U>;
}
export interface GoodIn<in T> {
	consume: (x: T) => void;
}
`)
	defer check_memory_result_destroy(&res)

	invalid_count := 0
	for d in res.diags.items {
		testing.expect(t, !strings.contains(d.expected, "marker:"), "no marker leak in expected")
		testing.expect(t, !strings.contains(d.found, "marker:"), "no marker leak in found")
		if d.code == diag.DIAG_T_INVALID_TYPE_PARAM {
			invalid_count += 1
		}
	}
	testing.expect_value(t, invalid_count, 2)
}

// =============================================================================
// 2. Polymorphic `this` in Deferred Conditionals/Mapped Types & Constraint Checks
// =============================================================================

@(test)
test_wave_d1_polymorphic_this_in_deferred_conditional_and_mapped_hierarchy :: proc(t: ^testing.T) {
	// Models Zod v4's `$ZodType` -> `ZodType` -> `ZodString` -> `ZodUUID` hierarchy where
	// `"~standard"` uses a deferred conditional (`InputOf<this>`, `OutputOf<this>`) and a
	// deferred mapped type (`WrappedProps<this>`):
	//   - Override check on `ZodType extends $ZodType` must bind `$ZodType.this` -> `ZodType.this`
	//     (ZERO `incompatible_override` errors!)
	//   - Accessing `"~standard"` on non-generic subclass `ZodUUID` must resolve `this` inside
	//     the deferred conditional/mapped mapper to `ZodUUID`, yielding concrete `string`!
	res := _wd1_check(`
type InputOf<T> = T extends { _zod: { input: any } } ? T["_zod"]["input"] : unknown;
type OutputOf<T> = T extends { _zod: { output: any } } ? T["_zod"]["output"] : unknown;
type MappedMeta<T> = { readonly [K in "in" | "out"]: K extends "in" ? InputOf<T> : OutputOf<T> };

interface BaseProps<In, Out> {
	readonly input: In;
	readonly output: Out;
}
interface ExtendedProps<In, Out> extends BaseProps<In, Out> {
	readonly json: boolean;
}

interface CoreSchema<O = unknown, I = unknown, Internals extends { input: I; output: O } = { input: I; output: O }> {
	_zod: Internals;
	"~standard": BaseProps<InputOf<this>, OutputOf<this>>;
	meta: MappedMeta<this>;
}

interface ClassicSchema<O = unknown, I = unknown, Internals extends { input: I; output: O } = { input: I; output: O }>
	extends CoreSchema<O, I, Internals> {
	"~standard": ExtendedProps<InputOf<this>, OutputOf<this>>;
	clone(): this;
}

interface StringSchema extends ClassicSchema<string, string, { input: string; output: string }> {
	min(n: number): this;
}

interface UuidSchema extends StringSchema {
	format: "uuid";
}

declare const uuid: UuidSchema;
const stdIn: string = uuid["~standard"].input;
const stdOut: string = uuid["~standard"].output;
const metaIn: string = uuid.meta.in;
const metaOut: string = uuid.meta.out;
const cloned: UuidSchema = uuid.clone().min(5);
`)
	defer check_memory_result_destroy(&res)
	_wd1_expect_ok(t, &res)

	// Negative test: `uuid["~standard"].input` is `string`, NOT `number` (proves it resolved concretely, not `any`!).
	res_neg := _wd1_check(`
type InputOf<T> = T extends { _zod: { input: any } } ? T["_zod"]["input"] : unknown;
interface BaseProps<In> { readonly input: In; }
interface CoreSchema<I = unknown> {
	_zod: { input: I };
	"~standard": BaseProps<InputOf<this>>;
}
interface StringSchema extends CoreSchema<string> {}
interface UuidSchema extends StringSchema { format: "uuid"; }
declare const uuid: UuidSchema;
const bad: number = uuid["~standard"].input;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wd1_error_count(&res_neg) >= 1, "uuid['~standard'].input must be string, rejecting number")
}

@(test)
test_wave_d1_get_type_with_this_argument_on_generic_constraints :: proc(t: ^testing.T) {
	// Generic constraint `F extends Fluent<any>` where `Fluent` uses polymorphic `this`
	// contravariantly (`merge: (other: this) => this`): checking `SubFluent` against `Fluent<any>`
	// MUST bind `Fluent`'s `this` to `SubFluent` (via `get_type_with_this_argument`), matching `tsgo`!
	res := _wd1_check(`
interface Fluent<T> {
	readonly value: T;
	merge: (other: this) => this;
	clone(): this;
}

interface SubFluent extends Fluent<string> {
	extra: number;
}

type RequireFluent<F extends Fluent<any>> = F;
type DefaultedFluent<F extends Fluent<any> = SubFluent> = F;

type ValidSub = RequireFluent<SubFluent>;
type ValidDef = DefaultedFluent;

class SelfFluent<T> implements Fluent<T> {
	readonly value!: T;
	merge!: (other: this) => this;
	clone(): this { return this; }
	wrap(): RequireFluent<this> { return this; }
}
`)
	defer check_memory_result_destroy(&res)
	_wd1_expect_ok(t, &res)

	// Negative test: a type missing `merge`/`clone` MUST still fail the `Fluent<any>` constraint!
	res_bad := _wd1_check(`
interface Fluent<T> {
	readonly value: T;
	merge: (other: this) => this;
}
type RequireFluent<F extends Fluent<any>> = F;
type Bad = RequireFluent<{ readonly value: string }>;
`)
	defer check_memory_result_destroy(&res_bad)
	testing.expect(t, _wd1_error_count(&res_bad) >= 1, "missing merge must still fail Fluent<any> constraint")

	// Negative test: overriding `clone(): this` with `clone(): Base` in subclass MUST still fail!
	res_bad_override := _wd1_check(`
interface Base {
	clone(): this;
}
interface BadSub extends Base {
	extra: number;
	clone(): Base;
}
`)
	defer check_memory_result_destroy(&res_bad_override)
	testing.expect(t, _wd1_error_count(&res_bad_override) >= 1, "overriding clone(): this with clone(): Base must fail")
}

// =============================================================================
// 3. Non-Homomorphic `Record<Key, V>` Must NOT Be Hijacked as Homomorphic
// =============================================================================

@(test)
test_wave_d1_record_of_keyof_is_not_homomorphic :: proc(t: ^testing.T) {
	// `Record<K, V>` is NOT homomorphic: instantiating `Record<keyof PartialObj, string>`
	// or `Record<Key, T[Key]>` (where `Key extends keyof T`, Type-Fest's `RequiredKeysOf` pattern!)
	// MUST produce required, mutable properties — NEVER inheriting `?` or `readonly` from `PartialObj`!
	res := _wd1_check(`
interface PartialObj {
	a?: number;
	readonly b: string;
	readonly c?: boolean;
}

type RecDirect = Record<keyof PartialObj, string>;
type RecViaGeneric<T> = Record<keyof T, string>;
type RecInst = RecViaGeneric<PartialObj>;

// All keys of Record<keyof PartialObj, string> must be REQUIRED and MUTABLE:
declare let r1: RecDirect;
r1.a = "ok";
r1.b = "mutable";
r1.c = "also_mutable";
const reqA: string = r1.a;
const reqC: string = r1.c;

declare let r2: RecInst;
r2.a = "ok";
r2.b = "mutable";
r2.c = "also_mutable";
const reqA2: string = r2.a;

// Type-Fest's exact SelectKey / RequiredKeysOf idiom:
type SelectRequired<Type, Key extends keyof Type> =
	Type extends Record<Key, Type[Key]> ? Key : never;
type RequiredKeysOf<Type extends object> =
	keyof { [Key in keyof Type as SelectRequired<Type, Key>]: never };

type ReqKeys = RequiredKeysOf<PartialObj>;
const k1: ReqKeys = "b";

// Positive check: genuine homomorphic mapped types (Partial, Readonly, Pick, Omit, { [K in keyof T]: T[K] })
// MUST STILL preserve ? optional and readonly modifiers!
type HomoCopy<T> = { [K in keyof T]: T[K] };
type Copied = HomoCopy<PartialObj>;
const validCopy: Copied = { b: "only_b_required" };

type Picked = Pick<PartialObj, "a" | "b">;
const validPick: Picked = { b: "a_stays_optional" };

type Omitted = Omit<PartialObj, "c">;
const validOmit: Omitted = { b: "a_stays_optional" };

type TuplePartial = Partial<[string, number]>;
const validTuple: TuplePartial = [];
`)
	defer check_memory_result_destroy(&res)
	_wd1_expect_ok(t, &res)

	// Negative check 1: `{ b: "only" }` MUST NOT assign to `Record<keyof PartialObj, string>` (missing required `a` and `c`!).
	res_neg1 := _wd1_check(`
interface PartialObj { a?: number; readonly b: string; }
type RecViaGeneric<T> = Record<keyof T, string>;
const bad1: RecViaGeneric<PartialObj> = { b: "missing_a" };
`)
	defer check_memory_result_destroy(&res_neg1)
	testing.expect(t, _wd1_error_count(&res_neg1) >= 1, "Record<keyof PartialObj, string> must require optional key 'a'")

	// Negative check 2: `RequiredKeysOf<{ a?: number; b: string }>` MUST NOT include `"a"`!
	res_neg2 := _wd1_check(`
type SelectRequired<Type, Key extends keyof Type> =
	Type extends Record<Key, Type[Key]> ? Key : never;
type RequiredKeysOf<Type extends object> =
	keyof { [Key in keyof Type as SelectRequired<Type, Key>]: never };
type ReqKeys = RequiredKeysOf<{ a?: number; b: string }>;
const badKey: ReqKeys = "a";
`)
	defer check_memory_result_destroy(&res_neg2)
	testing.expect(t, _wd1_error_count(&res_neg2) >= 1, "RequiredKeysOf must exclude optional key 'a'")

	// Negative check 3: `Pick<PartialObj, "b">` MUST preserve `readonly` on `b` (rejecting mutation)!
	res_neg3 := _wd1_check(`
interface PartialObj { readonly b: string; a?: number; }
declare let p: Pick<PartialObj, "b">;
p.b = "mutate";
`)
	defer check_memory_result_destroy(&res_neg3)
	testing.expect(t, _wd1_error_count(&res_neg3) >= 1, "Pick must still preserve readonly modifier homomorphically")
}
