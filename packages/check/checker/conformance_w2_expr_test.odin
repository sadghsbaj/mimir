package checker

import "core:log"
import "core:testing"
import program "mimir_check:program"

@(private = "file")
_w2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_w2_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w2_expect_tag :: proc(t: ^testing.T, res: ^Check_Memory_Result, tag: string) {
	if !_w2_has_tag(res, tag) {
		log.errorf("expected diag tag %q, got %d diagnostics:", tag, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w2_has_tag(res, tag), "expected specific diagnostic tag")
}

// =============================================================================
// Part A: Object Literal Duplicate Detection (No-Spread Fast Path & Spread Path)
// =============================================================================

@(test)
test_w2_object_literal_duplicates_no_spread_and_spread :: proc(t: ^testing.T) {
	// Valid getter + setter pair (no spread).
	{
		res := _w2_check(`
			const o = {
				get x(): number { return 1; },
				set x(v: number) { void v; },
				y: 2,
			};
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Duplicate plain property (no spread -> L1 builder check).
	{
		res := _w2_check(`
			const o = { a: 1, b: 2, a: 3 };
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "duplicate_property")
	}
	// Duplicate getter (no spread -> L1 builder check).
	{
		res := _w2_check(`
			const o = {
				get x() { return 1; },
				get x() { return 2; },
			};
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "duplicate_property")
	}
	// Spread overwrites own property (TS2783).
	{
		res := _w2_check(`
			const base = { a: 1 };
			const o = { a: 2, ...base };
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "spread_overwrites_property")
	}
}

// =============================================================================
// Part B.1: High-ROI Conformance FP Fixes
// =============================================================================

@(test)
test_w2_as_const_satisfies_mutable_and_readonly_arrays :: proc(t: ^testing.T) {
	// `as const` inside `satisfies unknown[]` produces a mutable tuple; `satisfies readonly unknown[]` produces readonly.
	res := _w2_check(`
		const arr1 = [1, 2, 3] as const satisfies readonly unknown[];
		const arr2 = [1, 2, 3] as const satisfies unknown[];
		void [arr1, arr2];
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_tagged_template_untyped_function_tag :: proc(t: ^testing.T) {
	res := _w2_check(`
		declare var tag: Function;
		const r = tag` + "`Hello ${123} world!`;" + `
		void r;
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_union_contextual_function_signature :: proc(t: ^testing.T) {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = false
	cfg.options.no_implicit_any = false
	cfg.options.strict_null_checks = false
	cfg.options.present += {.Strict, .No_Implicit_Any, .Strict_Null_Checks}

	// Incompatible union function types produce NO contextual signature (not `never` intersection!).
	res := _w2_check(`
		var b6: ((s: string, w: boolean) => void) | ((n: number) => number);
		b6 = (k) => { k.toLowerCase(); };
		b6 = (i) => {
			i.toExponential();
			return i;
		};
		var b1: ((s: string, w: boolean) => void) | ((s: string, w: boolean) => string);
		b1 = (k, h) => { void [k.toUpperCase(), h === true]; };
	`, cfg)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_mixin_super_spread_and_middle_rest_tuple :: proc(t: ^testing.T) {
	res := _w2_check(`
		type Constructor<T = {}> = new (...args: any[]) => T;
		class ApiItem {
			get members(): ReadonlyArray<ApiItem> { return []; }
		}
		interface IApiItemConstructor extends Constructor<ApiItem> {}
		function ApiItemContainerMixin<TBase extends IApiItemConstructor>(baseClass: TBase) {
			abstract class MixedClass extends baseClass {
				constructor(...args: any[]) {
					super(...args);
				}
			}
			return MixedClass;
		}

		declare const t2: [string, ...boolean[]];
		declare const f20: <T extends unknown[]>(...args: T) => T;
		f20(42, "hello", ...t2, true);
		void ApiItemContainerMixin;
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_super_polymorphic_this_and_super_field_error :: proc(t: ^testing.T) {
	// Polymorphic `this` returned from `super.returnThis()` preserves derived `this`.
	{
		res := _w2_check(`
			class SomeBaseClass {
				returnThis() { return this; }
			}
			class SomeDerivedClass extends SomeBaseClass {
				fn() {}
				returnThis() { return super.returnThis(); }
			}
			const inst = new SomeDerivedClass();
			inst.returnThis().fn();
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// TS2855: Parent instance field is NOT accessible via `super.x`.
	{
		res := _w2_check(`
			class Base {
				protected x: string = "";
			}
			class Derived extends Base {
				m() { return super.x; }
			}
			void Derived;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "super_property_field_access")
	}
}

@(test)
test_w2_compound_assign_member_flow_narrowing :: proc(t: ^testing.T) {
	res := _w2_check(`
		type Point = {
			x: number;
			y: number;
			z?: number;
			moveBy(dx: number, dy: number, dz?: number): void;
		};
		let p1: Point = {
			x: 10,
			y: 20,
			moveBy(dx, dy, dz) {
				this.x += dx;
				this.y += dy;
				if (this.z && dz) {
					this.z += dz;
				}
			},
		};
		void p1;
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_generator_union_contextual_and_iife :: proc(t: ^testing.T) {
	res := _w2_check(`
		declare function f2<T, R, S>(gen: () => Generator<R, T, S> | AsyncGenerator<R, T, S>): void;
		f2<0, 0, 1>(async function* () {
			const a: 1 = yield 0;
			void a;
			return 0;
		});

		function* g3(): Generator<Generator<(x: string) => number>> {
			yield function* () {
				yield x => x.length;
			}();
		}
		void g3;
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

@(test)
test_w2_contextual_numeric_index_in_union :: proc(t: ^testing.T) {
	res := _w2_check(`
		interface NoNumIdx { 0: string; }
		interface HasNumIdx { [a: number]: (a: number) => number; }
		const x3: NoNumIdx | HasNumIdx = { 0: a => a };
		const x4: NoNumIdx | HasNumIdx = { 1: a => a };
		void [x3, x4];
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res)
}

// =============================================================================
// Part B.2: High-ROI Conformance FN Fixes
// =============================================================================

@(test)
test_w2_dynamic_import_invalid_module :: proc(t: ^testing.T) {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.module = .ES2015
	res := _w2_check(`const p = import("./foo"); void p;`, cfg)
	defer check_memory_result_destroy(&res)
	_w2_expect_tag(t, &res, "dynamic_import_invalid_module")
}

@(test)
test_w2_derived_ctor_this_and_super_before_super_call :: proc(t: ^testing.T) {
	// TS17009: `this` in constructor default parameter of derived class.
	{
		res := _w2_check(`
			class C { baseProp = 1; }
			class F extends C {
				constructor(y = this.baseProp) {
					super();
					void y;
				}
			}
			void F;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "this_before_super_call")
	}
	// TS17011: `super.x()` before `super()` and inside `super(super.x())`.
	{
		res := _w2_check(`
			class B {
				constructor(x?: string) { void x; }
				x(): string { return ""; }
			}
			class C1 extends B {
				constructor() {
					super.x();
					super();
				}
			}
			class C2 extends B {
				constructor() {
					super(super.x());
				}
			}
			void [C1, C2];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "super_prop_before_super_call")
	}
	// Positive: `this` in arrow before `super()`, and `this` after `super()`, are valid.
	{
		res := _w2_check(`
			class B { x = 1; }
			class D extends B {
				constructor() {
					const f = () => this.x;
					super();
					this.x = f();
				}
			}
			void D;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
}

@(test)
test_w2_private_protected_static_in_clodule :: proc(t: ^testing.T) {
	{
		res := _w2_check(`
			class C {
				private static bar: string = "";
			}
			namespace C {
				export var y = C.bar;
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "private_member_access")
	}
	{
		res := _w2_check(`
			class C {
				public static foo: string = "";
				protected static bar: string = "";
			}
			namespace C {
				export var f = C.foo;
				export var b = C.bar;
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "protected_member_access")
	}
}

@(test)
test_w2_this_in_namespace_and_computed_prop_names :: proc(t: ^testing.T) {
	// TS2331: `this` in namespace body.
	{
		res := _w2_check(`
			namespace M {
				export var obj = { [this.bar]: 0 };
			}
			void M;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "this_in_module_body")
	}
	// TS2465: `this` in class computed property name.
	{
		res := _w2_check(`
			class C {
				bar() { return 0; }
				[{ [this.bar()]: 1 }[0]]() {}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "this_in_computed_property_name")
	}
	// TS2466: `super` in class computed property name.
	{
		res := _w2_check(`
			class Base { bar() { return 0; } }
			class C extends Base {
				[{ [super.bar()]: 1 }[0]]() {}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "super_in_computed_property_name")
	}
}

@(test)
test_w2_relational_union_and_in_rhs :: proc(t: ^testing.T) {
	// TS2365: `(string | number) > 1` and `(number | Promise<number>) >= 0`.
	{
		res := _w2_check(`
			declare const x: string | number;
			const r1 = x > 1;
			void r1;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "invalid_relational_operands")
	}
	{
		res := _w2_check(`
			declare const t1: number | Promise<number>;
			const r2 = t1 >= 0;
			void r2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "invalid_relational_operands")
	}
	// Positive: comparable object call signatures (`() => void` vs `() => Base`).
	{
		res := _w2_check(`
			class Base { a = ""; }
			declare var a7: { fn(): void };
			declare var b7: { fn(): Base };
			const r = a7 < b7;
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// TS2322: unconstrained `T` is not valid RHS of `in`.
	{
		res := _w2_check(`
			function foo<T>(t: T) {
				return "a" in t;
			}
			void foo;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "invalid_in_rhs")
	}
	// Positive: `{}` and `X | Y` ARE valid RHS of `in`.
	{
		res := _w2_check(`
			declare var b1: {};
			declare var c1: { x: number } | { y: number };
			const r1 = "a" in b1;
			const r2 = "a" in c1;
			void [r1, r2];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
}

@(test)
test_w2_tdz_static_block_and_redeclared_property :: proc(t: ^testing.T) {
	// TS2448: static block referencing later `const`.
	{
		res := _w2_check(`
			class Baz {
				static {
					void FOO;
				}
			}
			const FOO = "FOO";
			void [Baz, FOO];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "var_used_before_declaration")
	}
	// TS2449: class computed property referencing own class.
	{
		res := _w2_check(`
			class C1 {
				static staticProp = 10;
				get [C1.staticProp]() { return "hello"; }
			}
			void C1;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "class_used_before_declaration")
	}
	// TS2729: uninitialized redeclared property under ES2022+.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.target = .ESNext
		res := _w2_check(`
			class Base { b = 1; }
			class Derived extends Base {
				b: number;
				d = this.b;
				constructor() {
					super();
					this.b = 2;
				}
			}
			void Derived;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "property_used_before_init")
	}
}

@(test)
test_w2_global_this_readonly_and_object_rest_computed :: proc(t: ^testing.T) {
	// TS2540: `globalThis.globalThis` and `globalThis.<const>` are readonly.
	{
		res := _w2_check(`
			globalThis.globalThis = 1 as any;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "readonly_property_assign")
	}
	// TS2537: dynamic computed key in assignment destructuring without index signature (even with strict: false).
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.strict = false
		cfg.options.no_implicit_any = false
		cfg.options.present += {.Strict, .No_Implicit_Any}
		res := _w2_check(`
			var o = { a: 1, b: "hi" };
			let k = "a";
			var x;
			({ [k]: x } = o);
			void x;
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "expected index error on dynamic computed assignment destructuring")
	}
}

@(test)
test_w2_round2_edge_cases :: proc(t: ^testing.T) {
	// Nested object literal inside `ThisType<T>` inherits `this` (`thisTypeInObjectLiterals2.ts`).
	{
		res := _w2_check(`
			type Point = { x: number; y: number };
			type PropDesc<T> = { value?: T; get?(): T; set?(v: T): void };
			type PropDescMap<T> = { [K in keyof T]: PropDesc<T[K]> };
			declare function defineProps<T, U>(obj: T, descs: PropDescMap<U> & ThisType<T>): T & U;
			declare const p1: Point;
			const p12 = defineProps(p1, {
				foo: { value: 42 },
				bar: {
					get(): number { return this.x; },
					set(value: number) { this.x = value; },
				},
			});
			void p12;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Static block initializing earlier uninitialized static field (`classStaticBlockUseBeforeDef1.ts`).
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.target = .ESNext
		res := _w2_check(`
			class C {
				static x: number;
				static {
					this.x = 1;
				}
				static y = this.x;
			}
			void C;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// `super()` inside object literal preceding `this` (`superCallBeforeThisAccessing8.ts`).
	{
		res := _w2_check(`
			class Base { constructor(c: any) { void c; } }
			class D extends Base {
				private _t = 1;
				constructor() {
					const x = { k: super(undefined), j: this._t };
					void x;
				}
			}
			void D;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// `any in T` still checks unconstrained `T` is not assignable to `object`.
	{
		res := _w2_check(`
			declare var x: any;
			function foo<T>(t: T) {
				return x in t;
			}
			void foo;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "invalid_in_rhs")
	}
	// `a7 == b7` where `() => Base` is assignable to `() => void`.
	{
		res := _w2_check(`
			class Base { a = ""; }
			declare var a7: { fn(): void };
			declare var b7: { fn(): Base };
			const r = a7 == b7;
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Under `strictNullChecks: false`, relational `undefined < number` is valid.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.strict = false
		cfg.options.strict_null_checks = false
		cfg.options.present += {.Strict, .Strict_Null_Checks}
		res := _w2_check(`
			declare var x: undefined;
			declare var b: number;
			const r = x < b;
			void r;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
}

@(test)
test_w2_round3_fixes :: proc(t: ^testing.T) {
	// TS2729: static block assigning static property declared AFTER the static block (`classStaticBlockUseBeforeDef2`).
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.target = .ESNext
		res := _w2_check(`
			class C {
				static {
					this.x = 1;
				}
				static x: number;
			}
			void C;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "property_used_before_init")
	}
	// TS17005: `super()` inside constructor of `class extends null`.
	{
		res := _w2_check(`
			class C extends null {
				constructor() {
					super();
				}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "super_call_extends_null")
	}
	// TS2869: syntactic non-nullish left operand of `??`.
	{
		res := _w2_check(`
			const x = false ?? true;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_tag(t, &res, "coalesce_left_never_nullish")
	}
	// Positive: identifier with literal type on left of `??` is NOT TS2869.
	{
		res := _w2_check(`
			const maybeBool = false;
			const x = maybeBool ?? true;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Assertion comparability of optional property with `undefined` (`optionalProperties02.ts`).
	{
		res := _w2_check(`
			interface Foo { a?: string; b: string; }
			const f = ({ a: undefined } as Foo);
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Method-local generic `this: ReadonlyArray<T>` (`bivariantInferences.ts`).
	{
		res := _w2_check(`
			interface MyArr<T> {
				equalsShallow<U>(this: ReadonlyArray<U>, other: ReadonlyArray<U>): boolean;
				[n: number]: T;
				length: number;
			}
			declare const a: (string | number)[] | null[];
			declare const b: (string | number)[] | null[];
			declare const fn: { equalsShallow<U>(this: ReadonlyArray<U>, other: ReadonlyArray<U>): boolean };
			const x = (a as typeof a & typeof fn).equalsShallow(b);
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
	// Computed property index signature unions all own properties (`computedPropertyNamesContextualType6/7`).
	{
		res := _w2_check(`
			interface I<T> { [s: string]: T; }
			interface N<T> { [n: number]: T; }
			declare function foo<T>(obj: I<T>): T;
			declare function bar<T>(obj: N<T>): T;
			foo({
				p: "",
				0: () => {},
				["hi" + "bye"]: true,
				[0 + 1]: 0,
				[+"hi"]: [0],
			});
			bar({
				0: () => {},
				[0 + 1]: 0,
				[+"hi"]: [0],
			});
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res)
	}
}
