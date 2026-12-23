package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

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
_w1_check_ts :: proc(src: string, strict: bool = true) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.strict = strict
	cfg.options.strict_null_checks = strict
	cfg.options.no_implicit_any = strict
	cfg.options.strict_function_types = strict
	cfg.options.strict_property_initialization = strict
	cfg.options.no_implicit_this = strict
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any}
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_w1_check_tsx :: proc(src: string, mode: tsconfig.Jsx_Mode, strict: bool = true) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.jsx = mode
	cfg.options.strict = strict
	cfg.options.strict_null_checks = strict
	cfg.options.no_implicit_any = strict
	cfg.options.present += {.Jsx, .Strict, .Strict_Null_Checks, .No_Implicit_Any}
	files := [1]program.Memory_File{{path = "/app/main.tsx", content = src}}
	roots := [1]string{"/app/main.tsx"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(test)
test_w1_static_setters_two_pass_init_and_static_index_signatures :: proc(t: ^testing.T) {
	// 1. Static getter/setter pair (public, private, and #private) + write-only static setter.
	{
		res := _w1_check_ts(`
			class A {
				static #_quux: number = 0;
				static get #quux(): number { return this.#_quux; }
				static set #quux(val: number) { this.#_quux = val; }
				static set onlyWrite(v: string) {}
				static test() {
					A.#quux = A.#quux + 1;
					A.#quux++;
					A.onlyWrite = "ok";
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "static getters/setters and compound ops must succeed")
	}

	// 2. Static write-only setter still type-checks assigned value.
	{
		res := _w1_check_ts(`
			class A {
				static set onlyWrite(v: string) {}
			}
			A.onlyWrite = 123;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "assigning number to string static setter must fail")
	}

	// 3. 2-pass static init: forward static method call, forward #private field in static getter,
	//    and forward #private field inside nested class expression constructor.
	{
		res := _w1_check_ts(`
			class C {
				static s = C.#method();
				static #method() { return 42; }
			}
			const n: number = C.s;

			class B {
				static #foo = class {
					constructor() { new B.#foo2(); }
				};
				static #foo2 = class {};
			}

			class A {
				static get #fn() { return () => { A.#x = 10; }; }
				static #x = 1;
				static run() { this.#fn(); }
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "2-pass static member resolution must support forward refs")
	}

	// 4. Synchronous static field use-before-init reports TS2729 (`DIAG_T_DEFINITE_ASSIGNMENT`).
	{
		res := _w1_check_ts(`
			class A {
				static bar = A.foo + 1;
				static foo = 1;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), "synchronous forward static field read must error")
	}

	// 5. Static index signatures on class expression + TS2413 / TS2411 validation.
	{
		res := _w1_check_ts(`
			function makeCls() {
				return class<T> {
					static [s: string]: number;
					static [s: number]: 42;
					foo(v: T) { return v; }
				};
			}
			const C = makeCls();
			const a: number = C.a;
			C.a = 1;
			const b: 42 = C[2];
			C[2] = 42;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "static index signatures must work on class expressions")
	}
	{
		res := _w1_check_ts(`
			class Base {
				static readonly [s: string]: number;
				static readonly [s: number]: 42;
			}
			class Bad extends Base {
				static readonly [s: string]: boolean;
				static readonly [s: number]: 1;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "incompatible static number/string index signatures must emit TS2413")
	}
	{
		res := _w1_check_ts(`
			class Bad {
				static [s: string]: string;
				static x: number = 1;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "static property violating static index signature must emit TS2411")
	}

	// 6. Derived class static #private method shadows base static #private method in same file.
	{
		res := _w1_check_ts(`
			class A {
				static #foo(a: number) {}
			}
			class B extends A {
				static #foo(a: string) {}
				constructor() {
					super();
					B.#foo("ok");
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "derived static #private method must shadow base #private method")
	}
}

@(test)
test_w1_recursive_type_param_shells_before_constraints :: proc(t: ^testing.T) {
	res := _w1_check_ts(`
		interface BoxOfFoo<T extends Foo<T>> {
			item: T;
		}
		interface Foo<T extends Foo<T>> {
			self: T;
		}
		interface Bar<T extends Bar<T>> extends Foo<T> {
			other: BoxOfFoo<T>;
		}
		class C<T extends C<T>> {
			constructor(public x: T) {}
		}
	`)
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.ok && len(res.diags.items) == 0, "recursive self-referential generic constraints must resolve cleanly")
}

@(test)
test_w1_mutable_namespace_exports_and_shorthand_ambient_modules :: proc(t: ^testing.T) {
	// 1. Mutable `export var`/`export let` inside namespace are writable; `export const` is readonly.
	{
		res := _w1_check_ts(`
			namespace M {
				export var n = 1;
				export let m = 2;
				export const c = 3;
			}
			M.n = 10;
			--M.n;
			M.m = 20;
			++M.m;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "namespace export var/let must be writable")
	}
	{
		res := _w1_check_ts(`
			namespace M {
				export const c = 3;
			}
			M.c = 4;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_READONLY_ASSIGN), "namespace export const must remain readonly")
	}

	// 2. Shorthand ambient module `declare module "fs";` resolves namespace type to `any`.
	{
		cfg := program.default_load_config()
		cfg.options.strict = true
		cfg.options.module = .CommonJS
		cfg.options.present += {.Strict, .Module}
		files := [2]program.Memory_File{
			{
				path = "/app/types.d.ts",
				content = `declare module "fs";`,
			},
			{
				path = "/app/main.ts",
				content = `
					import fs = require("fs");
					const r = fs.readFile("a.txt");
				`,
			},
		}
		roots := [2]string{"/app/types.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "shorthand ambient module must type as any")
	}
}

@(test)
test_w1_mixin_heritage_and_non_constructable_base :: proc(t: ^testing.T) {
	// 1. Intersection mixin constructor preserves all base and mixin members.
	{
		res := _w1_check_ts(`
			interface Mixin {
				mixinMethod(): void;
			}
			function withMixin<TBase extends abstract new (...args: any) => any>(
				baseClass: TBase,
			): TBase & (abstract new (...args: any) => Mixin) {
				abstract class M extends baseClass implements Mixin {
					mixinMethod() {}
				}
				return M;
			}
			class ConcreteBase {
				baseMethod() {}
			}
			class Derived extends withMixin(ConcreteBase) {}
			const inst = new Derived();
			inst.baseMethod();
			inst.mixinMethod();
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "derived class from intersection mixin must preserve both base and mixin methods")
	}

	// 2. Extending non-constructable expression emits TS2507 (`DIAG_T_NOT_CONSTRUCTABLE`).
	{
		res := _w1_check_ts(`
			const x = 42;
			class Bad1 extends x {}
			class Bad2 extends undefined {}
			function fn() {}
			class Bad3 extends fn {}
		`, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_NOT_CONSTRUCTABLE), "extending non-constructor must emit DIAG_T_NOT_CONSTRUCTABLE")
	}

	// 3. Extending `null` or `any` is valid.
	{
		res := _w1_check_ts(`
			declare const dyn: any;
			class OkNull extends null {}
			class OkAny extends dyn {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "extending null or any must be allowed")
	}
}

@(test)
test_w1_const_enum_enums_and_circular_implicit_any :: proc(t: ^testing.T) {
	// 1. `const enum` must NOT inherit `Object.prototype` members.
	{
		res := _w1_check_ts(`
			const enum Bebra {}
			const x = Bebra.constructor;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), "const enum must not expose Object.prototype.constructor")
	}

	// 2. Non-finite `const enum` member emits `DIAG_T_INVALID_ENUM`; string concat & ref fold cleanly.
	{
		res := _w1_check_ts(`
			const enum Bad {
				A = 1 / 0,
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_INVALID_ENUM), "non-finite const enum member must error")
	}
	{
		res := _w1_check_ts(`
			enum StrEnum {
				A = "1",
				B = "1" + "2",
				C = A,
			}
			var s = StrEnum.A;
			s = StrEnum.B;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "constant string concat, member ref, and mutable enum widening must succeed")
	}

	// 3. Circular unannotated class fields & ambient unannotated #private field under `noImplicitAny`.
	{
		res := _w1_check_ts(`
			class A {
				#foo = this.#bar;
				#bar = this.#foo;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "circular unannotated class fields must emit DIAG_T_IMPLICIT_ANY")
	}
	{
		res := _w1_check_ts(`
			declare class A {
				#prop;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "ambient unannotated #prop must emit DIAG_T_IMPLICIT_ANY")
	}
	{
		res := _w1_check_ts(`
			for (var v of v) {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "circular for-of loop variable must emit DIAG_T_IMPLICIT_ANY")
	}
}

@(test)
test_w1_jsx_structural_fixes :: proc(t: ^testing.T) {
	// 1. Preserve mode WITHOUT `JSX.ElementChildrenAttribute` must NOT synthesize excess `children` prop.
	{
		res := _w1_check_tsx(`
			declare namespace JSX {
				interface Element {}
				interface ElementAttributesProperty { props: {}; }
				interface IntrinsicElements {
					div: { text?: string };
					h2: any;
				}
			}
			class Button {
				props: {} = {};
			}
			const k1 = <div>{() => <div text="wat" />}</div>;
			const k2 = <Button><h2>Hello</h2></Button>;
		`, .Preserve)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "classic/preserve JSX without ElementChildrenAttribute must not synthesize children prop")
	}

	// 2. Missing `JSX.Element` when `JSX.IntrinsicElements` exists must NOT emit TS7026 under strict mode.
	{
		res := _w1_check_tsx(`
			declare const React: any;
			declare namespace JSX {
				interface IntrinsicElements { [k: string]: any; }
			}
			const a = <public-foo></public-foo>;
		`, .React)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "JSX with IntrinsicElements but no Element must not emit missing element type")
	}

	// 3. Missing JSX namespace entirely falls back to `unknown` props for class components (no excess prop FP).
	{
		res := _w1_check_tsx(`
			class MyClass {
				props: { reqd: boolean } = { reqd: true };
			}
			const b1 = <MyClass reqd={true} />;
		`, .Preserve, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "missing JSX namespace must not reject attributes on class component")
	}

	// 4. Classic `.React` mode requires `React` in scope (TS2874), rejects uppercase namespaced tags (TS2639),
	//    rejects class component missing `props` with attributes (TS2607), and contextually types spread object literal.
	{
		res := _w1_check_tsx(`
			declare namespace JSX {
				interface Element {}
				interface IntrinsicElements { [k: string]: any; }
			}
			const a = <div />;
		`, .React, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CANNOT_FIND_NAME), "classic React mode without React in scope must emit TS2874")
	}
	{
		res := _w1_check_tsx(`
			declare const React: any;
			declare namespace JSX {
				interface IntrinsicElements { [k: string]: any; }
			}
			const c = <A:foo></A:foo>;
		`, .React, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_JSX_INVALID_COMPONENT), "uppercase JSX namespaced tag in React mode must emit TS2639")
	}
	{
		res := _w1_check_tsx(`
			declare namespace JSX {
				interface Element {}
				interface ElementAttributesProperty { props: {}; }
			}
			class NoProps {}
			const el = <NoProps a={1} />;
		`, .Preserve)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_JSX_INVALID_COMPONENT), "class without props property given attributes must emit TS2607")
	}
	{
		res := _w1_check_tsx(`
			declare namespace JSX {
				interface Element {}
				interface IntrinsicElements {
					test1: { x(n: string): void };
				}
			}
			const bad = <test1 {...{ x: (n) => n.len }} />;
		`, .Preserve, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), "spread object literal in JSX must receive contextual typing")
	}
}
