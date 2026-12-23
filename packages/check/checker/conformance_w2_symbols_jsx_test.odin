package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file")
_w2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w2_check_ts :: proc(src: string, strict: bool = true, no_implicit_any: bool = true) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.strict = strict
	cfg.options.strict_null_checks = strict
	cfg.options.no_implicit_any = strict || no_implicit_any
	cfg.options.strict_function_types = strict
	cfg.options.strict_property_initialization = strict
	cfg.options.no_implicit_this = strict
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any}
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(test)
test_w2_generic_class_expression_outer_type_params :: proc(t: ^testing.T) {
	// 1. Class expressions inside generic functions and generic classes capture outer type params.
	{
		res := _w2_check_ts(`
			class A<T> {
				genericVar!: T;
			}
			function B1<U>() {
				return class extends A<U> {};
			}
			class B2<V> {
				anon = class extends A<V> {};
			}
			function B3<W>() {
				return class Inner<TInner> extends A<W> {
					extra!: TInner;
				};
			}
			class K extends B1<number>() { namae!: string; }
			class C extends (new B2<number>().anon) { name!: string; }
			const b3Num = B3<number>();
			class S extends b3Num<string> { nom!: string; }
			const c = new C();
			const k = new K();
			const s = new S();
			c.genericVar = 12;
			k.genericVar = 12;
			s.genericVar = 12;
			s.extra = "ok";
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "generic class expressions must instantiate captured outer type params")
	}

	// 2. Negative: assigning wrong type to instantiated outer generic field must fail.
	{
		res := _w2_check_ts(`
			class A<T> {
				genericVar!: T;
			}
			class B2<V> {
				anon = class extends A<V> {};
			}
			class C extends (new B2<number>().anon) {}
			const c = new C();
			c.genericVar = "bad";
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "wrong type assigned to instantiated class expression field must error")
	}
}

@(test)
test_w2_enums_sibling_refs_and_shadowed_infinity_nan :: proc(t: ^testing.T) {
	// 1. Computed enum member referencing earlier computed sibling member must succeed.
	{
		res := _w2_check_ts(`
			enum E20 {
				A = "foo".length,
				B = A + 1,
				C = +"123",
			}
			const v: number = E20.B;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "computed enum member referencing sibling member must resolve cleanly")
	}

	// 2. Locally shadowed `Infinity` and `NaN` in enum initializers are NOT numeric constants (TS18033).
	{
		res := _w2_check_ts(`
			{
				let Infinity = {};
				enum En {
					X = Infinity,
				}
			}
		`, false, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "shadowed Infinity in enum initializer must emit TS18033")
	}
	{
		res := _w2_check_ts(`
			{
				let NaN = {};
				enum En {
					X = NaN,
				}
			}
		`, false, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "shadowed NaN in enum initializer must emit TS18033")
	}
}

@(test)
test_w2_globalthis_lazy_typed_properties :: proc(t: ^testing.T) {
	// Embedded prelude declares `globalThis`: `globalThis.globalThis` and `const` globals are readonly, `var` globals are mutable.
	{
		res := _w2_check_ts(`
			var gx = 1;
			globalThis.gx = 2;
		`, false, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "globalThis mutable var assignment must succeed")
	}
	{
		res := _w2_check_ts(`
			globalThis.globalThis = 1 as any;
		`, false, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_READONLY_ASSIGN), "assigning to globalThis.globalThis must emit readonly error")
	}
	{
		res := _w2_check_ts(`
			const gy = 2;
			globalThis.gy = 3;
		`, false, false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_READONLY_ASSIGN), "assigning to globalThis const property must emit readonly error")
	}
}

@(test)
test_w2_circular_iterator_and_implicit_any_return :: proc(t: ^testing.T) {
	// 1. TS7023: circular `[Symbol.iterator]` and `next` return types under `noImplicitAny`.
	{
		res := _w2_check_ts(`
			class MyIter {
				[Symbol.iterator]() {
					return v;
				}
			}
			for (var v of new MyIter()) {}
		`, false, true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "circular [Symbol.iterator] return must emit DIAG_T_IMPLICIT_ANY")
	}
	{
		res := _w2_check_ts(`
			class MyIter {
				next() {
					return { done: true, value: v };
				}
				[Symbol.iterator]() {
					return this;
				}
			}
			for (var v of new MyIter()) {}
		`, false, true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "circular next() return must emit DIAG_T_IMPLICIT_ANY")
	}

	// 2. TS7010: interface method lacking return type annotation under `noImplicitAny`.
	{
		res := _w2_check_ts(`
			interface SimpleInterface {
				foo(n: string);
				bar(): number;
			}
		`, false, true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "unannotated interface method signature must emit TS7010 under noImplicitAny")
	}

	// 3. TS7010: widening tuple `[undefined]` -> `[any]` return under `noImplicitAny` with `strictNullChecks: false`.
	{
		res := _w2_check_ts(`
			class C {
				bar() {
					let intermediate: [string];
					return intermediate = [undefined];
				}
			}
		`, false, true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_IMPLICIT_ANY), "widened [undefined] tuple return must emit TS7010 under noImplicitAny")
	}
}

@(test)
test_w2_class_interface_signature_and_accessor_checks :: proc(t: ^testing.T) {
	// 1. TS2687: class + interface merged member modifier conflicts (`private`/`protected` vs `public`).
	{
		res := _w2_check_ts(`
			declare class C1 { public x: number; }
			interface C1 { x: number; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "public class member merged with interface must succeed")
	}
	{
		res := _w2_check_ts(`
			declare class C2 { protected x: number; }
			interface C2 { x: number; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_MODIFIER), "protected class member merged with interface must emit TS2687")
	}

	// 2. TS2385: constructor overload accessibility mismatch.
	{
		res := _w2_check_ts(`
			class A {
				protected constructor(a: number);
				constructor(a: string);
				constructor() {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "mismatched constructor overload accessibility must emit TS2385")
	}

	// 3. Built-in class `prototype` property typing (base, derived, generic).
	{
		res := _w2_check_ts(`
			class Base { foo!: string; }
			class Derived extends Base { bar!: string; }
			const r1 = Base.prototype;
			const f: string = r1.foo;
			const r2 = Derived.prototype;
			const b: string = r2.bar;
			class Gen<T> { val!: T; }
			const g = Gen.prototype;
			const gv: any = g.val;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "derived and generic class prototype properties must resolve cleanly")
	}
	{
		res := _w2_check_ts(`
			class C {
				bar(x: number): number {
					C.prototype.bar = () => {};
					return 1;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "assigning incompatible function to C.prototype.bar must error")
	}
	{
		res := _w2_check_ts(`
			const CONST = 9000 % 2;
			const enum D {
				d = 10,
				g = CONST,
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_ENUM), "non-constant const enum member initializer must emit TS2474")
	}

	// 4. Unannotated getter validated against explicitly typed setter.
	{
		res := _w2_check_ts(`
			class C {
				set X(x: number) {}
				get X() {
					return "string";
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "unannotated getter returning type incompatible with annotated setter must error")
	}

	// 5. TS2411: dynamic computed class getter checked against index signature.
	{
		res := _w2_check_ts(`
			class Foo { x = 1; }
			class Foo2 { x = 1; y = 2; }
			class C {
				[s: string]: Foo2;
				get [1 << 6]() { return new Foo(); }
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "dynamic computed getter incompatible with string index signature must emit TS2411")
	}

	// 6. TS2386 (method signature optionality mismatch) & TS2371 (param initializer in signature).
	{
		res := _w2_check_ts(`
			interface MismatchedOpt {
				func4?(x: number): number;
				func4(s: string): string;
			}
			declare const mo: MismatchedOpt;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "mismatched method signature optionality must emit TS2386")
	}
	{
		res := _w2_check_ts(`
			interface I {
				foo(x: number, y = 1): void;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_TYPE_ANNOTATION), "parameter initializer in interface method must emit TS2371")
	}

	// 7. TS1221 / TS1222 / TS2505 / TS1040 / TS1064 (generator & async declaration rules).
	{
		res := _w2_check_ts(`declare class C { *gen(): any; }`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_AMBIENT_CONTEXT), "ambient generator must emit TS1221")
	}
	{
		res := _w2_check_ts(`
			class C {
				*f(s: string): Iterable<any>;
				*f(s: any): Iterable<any> {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "generator overload signature must emit TS1222")
	}
	{
		res := _w2_check_ts(`
			class C {
				*g(): void {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "generator method returning void must emit TS2505")
	}
	{
		res := _w2_check_ts(`
			declare class C {
				async foo(): Promise<void>;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_AMBIENT_CONTEXT), "ambient async method must emit TS1040")
	}
	{
		res := _w2_check_ts(`
			namespace X {
				export class MyPromise<T> extends Promise<T> {}
			}
			class C {
				async f(): X.MyPromise<void> {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE), "async method returning custom Promise subclass must emit TS1064")
	}

	// 8. TS2465/TS2466/TS2449/TS2302 in class computed keys & static bodies.
	{
		res := _w2_check_ts(`
			class C {
				bar() { return 0; }
				[{ [this.bar()]: 1 }[0]]() {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_TYPE_ANNOTATION), "nested this in class computed key must emit TS2465")
	}
	{
		res := _w2_check_ts(`
			class C1 {
				static staticProp = 10;
				get [C1.staticProp]() { return "hello"; }
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), "self-class ref in computed member key must emit TS2449")
	}
	{
		res := _w2_check_ts(`
			function foo<T>() { return ""; }
			class C<T> {
				static bar() {
					const obj = { [foo<T>()]() {} };
					return 0;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_TYPE_PARAM), "static method body referencing class type parameter must emit TS2302")
	}
}

@(test)
test_w2_jsx_export_default_local_factory_and_intersection_props :: proc(t: ^testing.T) {
	// 1. Multi-file `export default <h></h>` with `@jsx predom` preserves `predom.JSX.Element` brand!
	{
		cfg := program.default_load_config()
		cfg.options.jsx = .React
		cfg.options.module = .CommonJS
		cfg.options.strict = false
		cfg.options.present += {.Jsx, .Module, .Strict}
		files := [4]program.Memory_File{
			{
				path = "/app/renderer.d.ts",
				content = `
					declare global {
						namespace JSX {
							interface IntrinsicElements { [e: string]: {}; }
							interface Element { __domBrand: void; children: Element[]; props: {}; }
							interface ElementAttributesProperty { props: any; }
							interface ElementChildrenAttribute { children: any; }
						}
					}
					export function dom(): JSX.Element;
				`,
			},
			{
				path = "/app/renderer2.d.ts",
				content = `
					export namespace predom {
						namespace JSX {
							interface IntrinsicElements { [e: string]: {}; }
							interface Element { __predomBrand: void; children: Element[]; props: {}; }
							interface ElementAttributesProperty { props: any; }
							interface ElementChildrenAttribute { children: any; }
						}
					}
					export function predom(): predom.JSX.Element;
				`,
			},
			{
				path = "/app/component.tsx",
				content = `
					/** @jsx predom */
					import { predom } from "./renderer2";
					export default <h></h>;
				`,
			},
			{
				path = "/app/index.tsx",
				content = `
					/** @jsx dom */
					import { dom } from "./renderer";
					import prerendered from "./component";
					let elem = prerendered;
					elem = <h></h>;
				`,
			},
		}
		roots := [4]string{"/app/renderer.d.ts", "/app/renderer2.d.ts", "/app/component.tsx", "/app/index.tsx"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "local JSX factory export default brand mismatch must emit assignability error")
	}

	// 2. JSX generic intersection props `Readonly<{ x?: boolean } & T>` unwraps via `md.origin`!
	{
		cfg := program.default_load_config()
		cfg.options.jsx = .Preserve
		cfg.options.strict = true
		cfg.options.strict_null_checks = true
		cfg.options.no_implicit_any = true
		cfg.options.present += {.Jsx, .Strict, .Strict_Null_Checks, .No_Implicit_Any}
		files := [1]program.Memory_File{{
			path = "/app/main.tsx",
			content = `
				declare namespace JSX {
					interface ElementAttributesProperty { props: {}; }
				}
				declare class Component<P> {
					constructor(props: Readonly<P>);
					readonly props: Readonly<P>;
				}
				class C<T> extends Component<{ x?: boolean; } & T> {}
				const x = <C foobar="example" />;
			`,
		}}
		roots := [1]string{"/app/main.tsx"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "JSX element with Readonly<{ x?: boolean } & T> props must infer T without excess property FP")
	}
}
