#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_wd2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wd2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%d tag=%s exp=%q got=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, !res.has_errors, "expected zero type errors")
}

@(private = "file")
_wd2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Deferred Conditional, Mapped & Template Base Constraints
// =============================================================================

@(test)
test_wave_d2_distributive_and_nested_conditional_base_constraints :: proc(t: ^testing.T) {
	// Positive: distributive conditional base constraint, Substitution narrowing on both
	// naked T and general Expr check types, and recursive nested conditional least-fixed-point!
	res := _wd2_check(`
		function fDist<T extends string>(x: T extends string ? number : boolean) {
			const n: number = x;
			return n;
		}
		function fSub<T>(x: T extends string ? T : never) {
			const s: string = x;
			const same: T = x;
			const len: number = x.length;
			return [s, same, len];
		}
		function fSubConstrained<T extends string | number>(x: T extends string ? T : never) {
			const s: string = x;
			const same: T = x;
			return [s, same];
		}
		function fExprCheck<T extends { k: string | number }>(x: T["k"] extends string ? T["k"] : never) {
			const s: string = x;
			const k: T["k"] = x;
			return [s, k];
		}
		type PopUntil<S extends string[], Target extends S[number]> =
			S extends [...infer L, infer R]
				? R extends Target
					? L
					: PopUntil<L extends string[] ? L : never, Target>
				: never;
		type RequireStrings<X extends string[]> = X;
		type CheckedPop<S extends string[], Target extends S[number]> = RequireStrings<PopUntil<S, Target>>;
		export type TestPop = CheckedPop<["a", "b", "c"], "b">;
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: `T extends string ? T : never` MUST NOT be assignable to `number`!
	neg1 := _wd2_check(`
		function fBad<T>(x: T extends string ? T : never) {
			const n: number = x;
			return n;
		}
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "T extends string ? T : never must not be assignable to number")

	// Negative 2: pure infinite cyclic conditional must NOT collapse unsoundly to `never`!
	neg2 := _wd2_check(`
		type Inf<T> = T extends string ? Inf<T> : Inf<T>;
		function fInf<T>(x: Inf<T>) {
			const n: number = x;
			return n;
		}
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "divergent cyclic conditional must not collapse unsoundly to never")
}

@(test)
test_wave_d2_substitute_indexed_mapped_and_template_base_constraints :: proc(t: ^testing.T) {
	// Positive: `{ [P in K]: Box<P> }[I]`, homomorphic array mapped index `Chunks[Index]`,
	// and deferred `Template_Literal` / `String_Mapping` base constraints!
	res := _wd2_check(`
		interface Box<V> { value: V }
		function fMappedIdx<K extends string, I extends K>(x: { [P in K]: Box<P> }[I]) {
			const b: Box<I> = x;
			const v: string = b.value;
			return v;
		}
		type TakeArr<A extends readonly unknown[]> = A;
		type MapChunks<Chunks extends readonly (readonly unknown[])[]> = {
			[Index in keyof Chunks]: TakeArr<Chunks[Index]>;
		};
		export type MappedRes = MapChunks<[string[], number[]]>;

		function fTplLit<T extends "a" | "b">(x: ` + "`pre_${T}`" + `) {
			const u: "pre_a" | "pre_b" = x;
			const w: ` + "`pre_${string}`" + ` = x;
			const s: string = x;
			return [u, w, s];
		}
		function fTplNum<T extends number>(x: ` + "`id_${T}`" + `) {
			const n: ` + "`id_${number}`" + ` = x;
			const s: string = x;
			return [n, s];
		}
		function fUpper<T extends "a" | "b">(x: Uppercase<T>) {
			const u: "A" | "B" = x;
			return u;
		}
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: `` `pre_${T}` `` with `T extends "a" | "b"` must NOT be assignable to `"pre_c"`.
	neg1 := _wd2_check(`
		function fBad<T extends "a" | "b">(x: ` + "`pre_${T}`" + `) {
			const c: "pre_c" = x;
			return c;
		}
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "template literal constraint pre_a | pre_b must reject pre_c")

	// Negative 2: `` `id_${T}` `` with `T extends number` must NOT be assignable to `` `other_${number}` ``.
	neg2 := _wd2_check(`
		function fBad<T extends number>(x: ` + "`id_${T}`" + `) {
			const c: ` + "`other_${number}`" + ` = x;
			return c;
		}
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "id_${number} must reject other_${number}")
}

// =============================================================================
// 2. Concrete-Key `T["k"]` Constraint Evaluation & Generic Intersections
// =============================================================================

@(test)
test_wave_d2_concrete_key_indexed_access_and_intersections :: proc(t: ^testing.T) {
	// Positive: concrete-key `T["k"]`, chained `T["_zod"]["def"]`, `NonNullable<T["issc"]>`,
	// and generic intersection `(T & { b: string })["b"]` / `(T & { b: string })["a"]`!
	res := _wd2_check(`
		interface IssueBase { code: string }
		interface Def { type: "string"; coerce?: boolean }
		interface Schema { _zod: { def: Def; issc?: IssueBase } }
		type SchemaClass<T extends Schema> = { new (def: T["_zod"]["def"]): T };
		type RequireIssue<I extends IssueBase> = I;

		export type CheckNonNull<T extends Schema> = RequireIssue<NonNullable<T["_zod"]["issc"]>>;

		export function makeSchema<T extends Schema>(Class: SchemaClass<T>): T {
			return new Class({ type: "string" as const });
		}
		export function makeSchemaFromDef<T extends Schema>(Class: SchemaClass<T>, def: Def): T {
			return new Class(def);
		}
		export function readChain<T extends Schema>(d: T["_zod"]["def"]) {
			const ty: "string" = d.type;
			const obj: Def = d;
			return [ty, obj];
		}

		// Deferred intersection keeps T["a"] narrow on concrete instantiation:
		type GetA<T extends { a: number }> = (T & { b: string })["a"];
		type NarrowA = GetA<{ a: 42 }>;
		export const exact42: NarrowA = 42;

		// Concrete member of generic intersection resolves directly:
		export function readConcreteInter<T extends { a: number }>(x: (T & { b: string })["b"]) {
			const s: string = x;
			return s;
		}
		export function writeConcreteInter<T extends { a: number }>(): (T & { b: string })["a"] {
			return 1;
		}
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: incompatible value assigned to `T["a"]` MUST error!
	neg1 := _wd2_check(`
		function bad<T extends { a: number }>(): T["a"] {
			return "wrong";
		}
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "string must not be assignable to T['a'] where T extends { a: number }")

	// Negative 2: index-signature constraint `T extends Record<string, number>` MUST NOT allow `1` -> `T["a"]`!
	neg2 := _wd2_check(`
		function bad<T extends Record<string, number>>(): T["a"] {
			return 1;
		}
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "Record<string, number> index signature must not unwrap T['a'] target")

	// Negative 3: generic union key `T[K]` (`K extends "a" | "b"`) MUST NOT allow `string | number` -> `T[K]`!
	neg3 := _wd2_check(`
		function bad<T extends { a: number; b: string }, K extends "a" | "b">(v: number | string): T[K] {
			return v;
		}
	`)
	defer check_memory_result_destroy(&neg3)
	testing.expect(t, neg3.has_errors, "generic union key T[K] must reject unconstrained union assignment")

	// Negative 4: `GetA<{ a: 42 }>` must stay literal `42`, rejecting `43`!
	neg4 := _wd2_check(`
		type GetA<T extends { a: number }> = (T & { b: string })["a"];
		const wrong: GetA<{ a: 42 }> = 43;
	`)
	defer check_memory_result_destroy(&neg4)
	testing.expect(t, neg4.has_errors, "(T & { b: string })['a'] instantiated with { a: 42 } must stay 42")
}

// =============================================================================
// 3. `{ [T in any]: V }[any]` Evaluation (Kysely Pattern)
// =============================================================================

@(test)
test_wave_d2_mapped_over_any_indexed_by_any :: proc(t: ^testing.T) {
	// Positive: `{ [P in any]: V }[any]`, Kysely `StringRef<any, any>` & `ColRef<any, any>`,
	// and standalone `{ [P in any]: number }`!
	res := _wd2_check(`
		type AnyMap<V> = { [P in any]: V }[any];
		export const a1: AnyMap<string> = "hello";

		type StringRef<DB, TB extends keyof DB> = {
			[T in TB]: ` + "`${T & string}.${keyof DB[T] & string}`" + `
		}[TB];
		type ColRef<DB, TB extends keyof DB> = {
			[T in TB]: keyof DB[T]
		}[TB] & string;

		export const s1: StringRef<any, any> = "users.id";
		export const s2: ColRef<any, any> = "any_column";

		type AnyObj = { [P in any]: number };
		export const obj: AnyObj = { foo: 1, bar: 2 };
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: `{ [P in any]: string }[any]` must reject `number`!
	neg1 := _wd2_check(`
		type AnyMap<V> = { [P in any]: V }[any];
		const bad: AnyMap<string> = 123;
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "{ [P in any]: string }[any] must reject number")

	// Negative 2: `StringRef<any, any>` (`${any}.${string}`) must reject `"no_dot"`!
	neg2 := _wd2_check(`
		type StringRef<DB, TB extends keyof DB> = {
			[T in TB]: ` + "`${T & string}.${keyof DB[T] & string}`" + `
		}[TB];
		const bad: StringRef<any, any> = "no_dot";
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "StringRef<any, any> must reject string without dot")

	// Negative 3: standalone `{ [P in any]: number }` must reject string property value!
	neg3 := _wd2_check(`
		type AnyObj = { [P in any]: number };
		const bad: AnyObj = { foo: "bad" };
	`)
	defer check_memory_result_destroy(&neg3)
	testing.expect(t, neg3.has_errors, "{ [P in any]: number } must reject string property")
}

// =============================================================================
// 4. Homomorphic `Flatten<A & Record<string, unknown>>` Preserves Named Props
// =============================================================================

@(test)
test_wave_d2_homomorphic_flatten_preserves_named_props :: proc(t: ^testing.T) {
	// Positive: named properties, optionality, readonly, AND index signature are all preserved!
	res := _wd2_check(`
		type Flatten<T> = { [K in keyof T]: T[K] };
		interface Base {
			a: string;
			b?: number;
			readonly c: boolean;
		}
		type Flat = Flatten<Base & Record<string, unknown>>;
		declare const x: Flat;
		export const a: string = x.a;
		export const b: number | undefined = x.b;
		export const c: boolean = x.c;
		export const other: unknown = x.anything;

		// Single object with both named property and string index signature:
		type PartWithIdx = Partial<{ a: string; [k: string]: unknown }>;
		declare const p: PartWithIdx;
		export const pa: string | undefined = p.a;
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: `a` must remain `string` (NOT wiped out to `unknown`)!
	neg1 := _wd2_check(`
		type Flatten<T> = { [K in keyof T]: T[K] };
		type Flat = Flatten<{ a: string } & Record<string, unknown>>;
		const bad: Flat = { a: 123 };
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "Flatten<A & Record<string, unknown>> must enforce named property types")

	// Negative 2: `readonly c` must remain readonly!
	neg2 := _wd2_check(`
		type Flatten<T> = { [K in keyof T]: T[K] };
		type Flat = Flatten<{ readonly c: boolean } & Record<string, unknown>>;
		declare const x: Flat;
		x.c = false;
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "Flatten<A & Record<string, unknown>> must preserve readonly modifier")
}

// =============================================================================
// 5. Discriminated Union Splitting, Colliding `as` Remap, Excess-Prop Propagation
//    & Non-Homomorphic `Record<Key, V>` Coordination
// =============================================================================

@(test)
test_wave_d2_discriminated_union_splitting :: proc(t: ^testing.T) {
	// Positive: single-discriminant (Zod parseUtil pattern) and multi-discriminant splitting!
	res := _wd2_check(`
		type SyncParseReturn =
			| { status: "aborted" }
			| { status: "dirty"; value: number }
			| { status: "valid"; value: number };

		export function ok1(src: { status: "aborted" | "dirty" | "valid"; value: number }): SyncParseReturn {
			return src;
		}

		type Grid =
			| { a: true; b: 1; x: string }
			| { a: true; b: 2; x: string }
			| { a: false; b: 1; x: string }
			| { a: false; b: 2; x: string };

		export function ok2(src: { a: boolean; b: 1 | 2; x: string }): Grid {
			return src;
		}
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative: if one split branch fails its payload check, relation MUST fail!
	neg := _wd2_check(`
		type SyncParseReturn =
			| { status: "aborted" }
			| { status: "dirty"; value: number };

		export function bad(src: { status: "aborted" | "dirty"; value: string }): SyncParseReturn {
			return src;
		}
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, neg.has_errors, "discriminated union split must fail when a branch payload is incompatible")
}

@(test)
test_wave_d2_colliding_as_remap_excess_props_and_record :: proc(t: ^testing.T) {
	// Positive: colliding `as`-remapped keys union their value types & OR optional/readonly,
	// and `Record<K, V>` where `K extends keyof Foo` does NOT inherit Foo's optional/readonly!
	res := _wd2_check(`
		type Src = { a: number; b: string };
		type Collide = { [K in keyof Src as "x"]: Src[K] };
		export const c1: Collide = { x: 1 };
		export const c2: Collide = { x: "hi" };

		type SrcOpt = { a?: number; b: string };
		type CollideOpt = { [K in keyof SrcOpt as "x"]: SrcOpt[K] };
		export const c3: CollideOpt = {};

		interface Foo {
			a?: number;
			readonly b: string;
		}
		type RecFromKey<K extends keyof Foo> = Record<K, boolean>;
		declare const rec: RecFromKey<"a" | "b">;
		rec.b = false;
		export const ra: boolean = rec.a;

		// Valid fresh object literal assigned to >8-key lazy Partial<Big10>
		interface Big10 {
			p0: number; p1: number; p2: number; p3: number; p4: number;
			p5: number; p6: number; p7: number; p8: number; p9: string;
		}
		export const goodLazy: Partial<Big10> = { p0: 1, p9: "ok" };
	`)
	defer check_memory_result_destroy(&res)
	_wd2_expect_ok(t, &res)

	// Negative 1: colliding `as`-remapped key still rejects types outside the union (`boolean`).
	neg1 := _wd2_check(`
		type Src = { a: number; b: string };
		type Collide = { [K in keyof Src as "x"]: Src[K] };
		const bad: Collide = { x: true };
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "colliding as-remapped key must reject types outside the union")

	// Negative 2: colliding `as`-remapped key preserves `readonly` when any colliding key is readonly!
	neg2 := _wd2_check(`
		type Src = { readonly a: number; b: string };
		type Collide = { [K in keyof Src as "x"]: Src[K] };
		declare const r: Collide;
		r.x = 1;
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "colliding as-remapped key must preserve readonly modifier")

	// Negative 3: excess property check MUST propagate when unwrapping `> 8`-key lazy `.Mapped` targets!
	neg3 := _wd2_check(`
		interface Big10 {
			p0: number; p1: number; p2: number; p3: number; p4: number;
			p5: number; p6: number; p7: number; p8: number; p9: string;
		}
		export const badLazy: Partial<Big10> = { p0: 1, bogus: 2 };
	`)
	defer check_memory_result_destroy(&neg3)
	testing.expect(t, _wd2_has_code(&neg3, diag.DIAG_T_EXCESS_PROPERTY), "lazy >8-key Partial<Big10> must report DIAG_T_EXCESS_PROPERTY on bogus prop")

	// Negative 4: `Record<K, boolean>` with `K extends keyof Foo` must NOT inherit `a?` optionality!
	neg4 := _wd2_check(`
		interface Foo { a?: number; readonly b: string }
		type RecFromKey<K extends keyof Foo> = Record<K, boolean>;
		const missing: RecFromKey<"a" | "b"> = { b: true };
	`)
	defer check_memory_result_destroy(&neg4)
	testing.expect(t, neg4.has_errors, "Record<K, boolean> must NOT inherit optional modifier from Foo")
}
