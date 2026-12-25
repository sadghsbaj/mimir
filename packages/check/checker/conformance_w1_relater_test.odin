package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_w1_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_w1_strict_cfg :: proc() -> program.Load_Config {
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
_w1_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = false
	opts.strict_null_checks = false
	opts.no_implicit_any = false
	opts.strict_function_types = false
	cfg.options = opts
	return cfg
}

@(private = "file")
_w1_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w1_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w1_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w1_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. P0 Timeout #2 — 100k Union Complexity Caps (Template Literal & Variadic Tuple)
// =============================================================================

@(test)
test_w1_complexity_caps_100k_template_and_tuple :: proc(t: ^testing.T) {
	// Template literal cross-product == 100,000 must emit TS2590 (DIAG_T_TYPE_COMPLEXITY_LIMIT).
	{
		res := _w1_check(`
			type Digit = 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9;
			type D100000 = ` + "`${Digit}${Digit}${Digit}${Digit}${Digit}`" + `;
			declare const x: D100000;
			void x;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "template_100k")
	}

	// Variadic tuple cumulative cross-product == 100,000 must emit TS2590 without hanging.
	{
		res := _w1_check(`
			type TD = [0] | [1] | [2] | [3] | [4] | [5] | [6] | [7] | [8] | [9];
			type T100000 = [...TD, ...TD, ...TD, ...TD, ...TD];
			declare const y: T100000;
			void y;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "tuple_100k")
	}

	// Variadic tuple cumulative cross-product between 257 and 99,999 skips distribution safely.
	{
		res := _w1_check(`
			type TD = [0] | [1] | [2] | [3] | [4] | [5] | [6] | [7] | [8] | [9];
			type T1000 = [...TD, ...TD, ...TD];
			declare const z: T1000;
			void z;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "tuple_1000_safe")
	}
}

// =============================================================================
// 2. RC1 — Apparent Object / Function Prototype Fallback
// =============================================================================

@(test)
test_w1_apparent_object_and_function_proto_fallback :: proc(t: ^testing.T) {
	// Positive: classes, objects, arrays, primitives, and callables inherit Object/Function prototype members.
	{
		res := _w1_check(`
			class C { x = 1; }
			const o1: Object = new C();
			const o2: Object = "";
			const o3: Object = 42;
			const o4: Object = true;
			const o5: Object = {};
			const o6: Object = [1, 2];
			const o7: { toString(): string } = {};
			const o8: { toString(): string; valueOf(): Object } = new C();
			const fn1: { call: Function; apply: Function; bind: Function; length: number } = () => {};
			void o1; void o2; void o3; void o4; void o5; void o6; void o7; void o8; void fn1;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "rc1_positive")
	}

	// Negative: own conflicting property shadowing Object.toString must still fail!
	{
		res := _w1_check(`
			const bad: Object = { toString: 123 };
			void bad;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc1_shadow_conflict")
	}

	// Negative: prototype member type mismatch (`toString` is not `number`) must fail!
	{
		res := _w1_check(`
			const bad: { toString: number } = {};
			void bad;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc1_proto_type_mismatch")
	}

	// Negative: weak-type detection and excess-property check must remain intact!
	{
		res := _w1_check(`
			interface Opts { a?: number; b?: string; }
			const src = { c: 1 };
			const bad: Opts = src;
			void bad;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_WEAK_TYPE, "rc1_weak_preserved")
	}
}

// =============================================================================
// 3. RC18 — Non_Primitive (`object`), Object Weak-Type Exemption, & !strictNullChecks T
// =============================================================================

@(test)
test_w1_non_primitive_and_weak_type_exemption :: proc(t: ^testing.T) {
	// Positive: `object` satisfies `{ t?: string }`; `Object` is exempt from weak-type check.
	// Note: under ES2020+ libs (where `interface BigInt` exists), `bigint` fails weak-type
	// check against `{ t?: string }` with TS2559 just like `string`/`number`/`boolean`.
	{
		res := _w1_check(`
			declare function test<A, B extends A>(): void;
			test<{ t?: string }, object>();
			const o1: Object = ({} as object);
			const o2: Record<string, any> = ({} as object);
			interface Beast { wings?: boolean; legs?: number; }
			declare const obj: Object;
			const beast: Beast = obj;
			void o1; void o2; void beast;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "rc18_positive")
	}
	{
		res := _w1_check(`
			declare function test<A, B extends A>(): void;
			test<{ t?: string }, bigint>();
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "rc18_bigint_weak_es2020")
	}

	// Negative: `object` cannot satisfy required properties or non-any index signatures.
	{
		res := _w1_check(`
			declare const o: object;
			const bad1: { a: number } = o;
			void bad1;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc18_object_required")
	}
	{
		res := _w1_check(`
			declare const o: object;
			const bad2: { [k: string]: number } = o;
			void bad2;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc18_object_indexer")
	}

	// Unconstrained T -> `{ s?: number }` allowed under `!strictNullChecks`, rejected under `strictNullChecks`.
	{
		res := _w1_check(`
			function f<T>(a: T) {
				var b: { s?: number } = a;
				return b;
			}
			void f;
		`, _w1_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "rc18_unconstrained_t_nonstrict")
	}
	{
		res := _w1_check(`
			function f<T>(a: T) {
				var b: { s?: number } = a;
				return b;
			}
			void f;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc18_unconstrained_t_strict")
	}
}

// =============================================================================
// 4. Cluster 12 — Derived-Class Transitivity, Ctor Accessibility & Intersection Conflict
// =============================================================================

@(test)
test_w1_class_transitivity_ctor_accessibility_and_intersections :: proc(t: ^testing.T) {
	// Derived class transitivity: E extends D extends C where E.foo conflicts with C.foo.
	{
		res := _w1_check(`
			class C { foo(x: number) {} }
			class D extends C { foo() {} }
			class E extends D { foo(x?: string) {} }
			declare var c: C;
			declare var e: E;
			c = e;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "transitivity_method")
	}

	// Derived class transitivity with intermediate `any`: c = d ok, c = e error.
	{
		res := _w1_check(`
			class C { x: number = 1; }
			class D extends C { x: any = 1; }
			class E extends D { x: string = ""; }
			declare var c: C;
			declare var d: D;
			declare var e: E;
			c = d;
			c = e;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "transitivity_any")
	}

	// Constructor accessibility compatibility.
	{
		res := _w1_check(`
			class Foo { constructor(public x: number) {} }
			class Bar { public constructor(public x: number) {} }
			class Baz { protected constructor(public x: number) {} }
			class Qux { private constructor(public x: number) {} }
			let a = Foo; a = Bar;
			let b = Baz; b = Foo; b = Bar;
			let c = Qux; c = Foo; c = Bar; c = Baz;
			void a; void b; void c;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "ctor_accessibility_valid")
	}
	{
		res := _w1_check(`
			class Foo { constructor(public x: number) {} }
			class Baz { protected constructor(public x: number) {} }
			let a = Foo;
			a = Baz;
			void a;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "ctor_protected_to_public")
	}
	{
		res := _w1_check(`
			class Baz { protected constructor(public x: number) {} }
			class Qux { private constructor(public x: number) {} }
			let b = Baz;
			b = Qux;
			void b;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "ctor_private_to_protected")
	}

	// Intersection optional-property conflict (`commonTypeIntersection`).
	{
		res := _w1_check(`
			declare let x1: { __typename?: "TypeTwo" } & { a: boolean };
			let y1: { __typename?: "TypeOne" } & { a: boolean } = x1;
			void y1;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "intersection_opt_prop_conflict")
	}
}

// =============================================================================
// 5. Cluster 1 — Computed Property Key Validation
// =============================================================================

@(test)
test_w1_computed_property_key_validation :: proc(t: ^testing.T) {
	// Positive: valid literals, unique symbols, non-ambient class methods, object literals using `this`, method overloads.
	{
		res := _w1_check(`
			declare const sym: unique symbol;
			const lit = "ok";
			let dyn = "method";
			interface I {
				[sym]: number;
				[lit]: string;
				["literal"]: boolean;
			}
			type TL = { [sym]: number; [lit]: string };
			class Base { bar() { return 0; } }
			class C extends Base {
				[dyn](v: string): void;
				[dyn](): void;
				[dyn](v?: string) {}
				m() {
					const o = { [this.bar()]() {} };
					const fn = () => { const o2 = { [super.bar()]() {} }; return o2; };
					return [o, fn];
				}
			}
			declare const i: I;
			declare const tl: TL;
			void i; void tl; void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "computed_props_valid")
	}

	// Negative TS2464: boolean / null / undefined computed key.
	{
		res := _w1_check(`
			declare const b: boolean;
			class C { [b]() {} }
			void C;
		`, _w1_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "computed_prop_ts2464_bool")
	}
	{
		res := _w1_check(`
			class C { [null]() {} }
			void C;
		`, _w1_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "computed_prop_ts2464_null")
	}

	// Negative TS1169 / TS1170 / TS1166: non-literal in interface, type literal, non-entity class field.
	{
		res := _w1_check(`
			interface I { ["" + ""](): void; }
			declare const i: I;
			void i;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_INTERFACE, "computed_prop_ts1169")
	}
	{
		res := _w1_check(`
			declare const v: { ["" + ""](): void };
			void v;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "computed_prop_ts1170")
	}
	{
		res := _w1_check(`
			declare const f: any;
			class C { [f()] = 1; }
			void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "computed_prop_ts1166")
	}

	// Negative TS2465 (`this`), TS2466 (`super`), TS2467 (enclosing type param).
	{
		res := _w1_check(`
			class C { bar() { return 0; } [this.bar()]() {} }
			void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "computed_prop_ts2465")
	}
	{
		res := _w1_check(`
			class Base { bar() { return 0; } }
			class C extends Base { [super.bar()]() {} }
			void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "computed_prop_ts2466")
	}
	{
		res := _w1_check(`
			function foo<T>() { return ""; }
			class C<T> { [foo<T>()]() {} }
			void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM, "computed_prop_ts2467")
	}
}

// =============================================================================
// 6. Type-Node Validation Hygiene (TS2300, TS2374, TS2313, TS2526, Merged Export, DeepReadonly)
// =============================================================================

@(test)
test_w1_type_node_hygiene_and_recursive_mapped :: proc(t: ^testing.T) {
	// Duplicate type-literal property (TS2300) and duplicate index signature (TS2374).
	{
		res := _w1_check(`
			declare const a: { x: number; x: string };
			void a;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_DUPLICATE_IDENTIFIER, "dup_type_lit_prop")
	}
	{
		res := _w1_check(`
			declare const a: { [k: string]: number; [k2: string]: string };
			void a;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_DUPLICATE_IDENTIFIER, "dup_index_sig")
	}

	// Duplicate type parameter `<T, T>` (TS2300).
	{
		res := _w1_check(`
			interface I<T, T> { x: T; }
			declare const i: I<number, number>;
			void i;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_DUPLICATE_IDENTIFIER, "dup_type_param")
	}

	// Circular type-parameter constraints (TS2313), while F-bounded polymorphism stays valid.
	{
		res := _w1_check(`
			interface I<U extends T, T extends U> { x: T; y: U; }
			declare const i: I<any, any>;
			void i;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE, "circular_tp_constraint")
	}
	{
		res := _w1_check(`
			interface Comparable<T> { compareTo(other: T): number; }
			class Box<T extends Comparable<T>> { value!: T; }
			void Box;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "f_bounded_valid")
	}

	// Polymorphic `this` type validation (TS2526).
	{
		res := _w1_check(`
			function f(x: this): this { return x; }
			void f;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "this_type_standalone_fn")
	}
	{
		res := _w1_check(`
			class C { static x: this; }
			void C;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "this_type_static_member")
	}
	{
		res := _w1_check(`
			class C {
				x!: this;
				f(a: this): this { return a; }
				constructor() { const self: this = this; void self; }
			}
			interface I { a: { x: this }; }
			declare const i: I;
			void C; void i;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "this_type_valid_members")
	}

	// Recursive mapped type alias (`DeepReadonly<T>`) must NOT emit spurious `circular_type`.
	{
		res := _w1_check(`
			type DeepReadonly<T> = { readonly [P in keyof T]: DeepReadonly<T[P]> };
			interface Shape { name: string; nested: { x: number }; }
			declare const s: DeepReadonly<Shape>;
			const n: string = s.name;
			void n;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "deep_readonly_mapped")
	}

	// Merged `export type Drink` + `export * as Drink from "./constants"`.
	{
		files := [3]program.Memory_File{
			{path = "/app/constants.ts", content = "export const COFFEE = 0;\nexport const TEA = 1;\n"},
			{path = "/app/drink.ts", content = "export type Drink = 0 | 1;\nexport * as Drink from \"./constants\";\n"},
			{path = "/app/index.ts", content = "import { Drink } from \"./drink\";\nconst x: Drink = Drink.TEA;\nvoid x;\n"},
		}
		roots := [1]string{"/app/index.ts"}
		res := check_memory_files(files[:], roots[:], _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "merged_export_type_and_star_as")
	}
}

// =============================================================================
// 7. RC11 — Inference Fixes (keyof Literal, Intersection Mapped, !strictNullChecks, const Mapped)
// =============================================================================

@(test)
test_w1_inference_rc11_fixes :: proc(t: ^testing.T) {
	// `keyof T` literal inference + optional call chain + intersection reverse-mapped inference + const mapped.
	{
		res := _w1_check(`
			interface X { a: string; b: string; }
			declare function foo<T = X>(x: keyof T, y: keyof T): T;
			declare function bar<T>(x: keyof T, y: keyof T): T;
			const a = foo<X>("a", "b");
			const b = foo("a", "b");
			const c = bar("a", "b");

			interface Y { foo<T>(this: T, arg: keyof T): void; a: number; b: string; }
			declare const val: Y | undefined;
			val?.foo("a");

			declare function f2<T, Key extends keyof T>(obj: { [K in keyof T]: T[K] }, key: Key): T[Key];
			declare const obj: { a: string } & { b: number };
			const s: string = f2(obj, "a");
			const n: number = f2(obj, "b");

			const helper = <const ValidRoutes,>(route: {
				readonly [Route in keyof ValidRoutes]: {
					middleware: () => ValidRoutes[Route];
					onUpload: (response: { metadata: ValidRoutes[Route] }) => void;
				};
			}) => {};
			helper({
				example: {
					middleware: () => "someValue",
					onUpload: (response) => {
						const v: "someValue" = response.metadata;
						void v;
					},
				},
			});
			void a; void b; void c; void s; void n;
		`, _w1_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "rc11_strict_inference")
	}

	// Uninferred type parameter defaults to `{}` under `!strictNullChecks` (allows `.toString()`).
	{
		res := _w1_check(`
			declare var a: { <T>(): T };
			var r: string = a().toString();
			void r;
		`, _w1_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "rc11_nonstrict_empty_obj_default")
	}
}
