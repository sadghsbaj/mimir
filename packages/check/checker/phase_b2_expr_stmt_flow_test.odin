#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import program "mimir_check:program"

@(private = "file")
_pb2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_pb2_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = false
	cfg.options.strict_null_checks = false
	cfg.options.no_implicit_any = false
	cfg.options.no_implicit_this = false
	cfg.options.no_implicit_returns = false
	cfg.options.strict_function_types = false
	cfg.options.strict_property_initialization = false
	cfg.options.use_unknown_in_catch_variables = false
	cfg.options.target = .ES2015
	cfg.options.present += {
		.Strict, .Strict_Null_Checks, .No_Implicit_Any, .No_Implicit_This,
		.No_Implicit_Returns, .Strict_Function_Types, .Strict_Property_Initialization,
		.Use_Unknown_In_Catch_Variables, .Target,
	}
	return cfg
}

@(private = "file")
_pb2_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_pb2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_pb2_expect_tag :: proc(t: ^testing.T, res: ^Check_Memory_Result, tag: string) {
	if !_pb2_has_tag(res, tag) {
		log.errorf("expected diag tag %q, got %d diagnostics:", tag, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _pb2_has_tag(res, tag), "expected specific diagnostic tag")
}

// =============================================================================
// 1. Optional Chaining, NonNullable Intersections & Member Access
// =============================================================================

@(test)
test_phase_b2_optional_chain_generic_and_non_null_intersections :: proc(t: ^testing.T) {
	// `U?.id` on `U extends { id: number } | undefined` must not emit false `property_not_exist`.
	{
		res := _pb2_check(`
			function getId<U extends { id: number } | undefined>(u: U): number | undefined {
				return u?.id;
			}
			function f4<T extends { x: string } | undefined>(obj: T) {
				if (obj?.x === "hello") {
					return obj.x;
				}
				return "";
			}
			void getId;
			void f4;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Negative: non-optional `u.id` on `U extends { id: number } | undefined` still rejects missing property / nullish.
	{
		res := _pb2_check(`
			function bad<U extends { id: number } | undefined>(u: U): number {
				return u.id;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "non-optional u.id on nullable type parameter must error")
	}
	// Conditional nullable optional call (`Transform1<T>`) and `T["params"]!.name` + default destructuring on `Readonly<P>`.
	{
		res := _pb2_check(`
			type Transform1<T> = ((value: string) => T) | (string extends T ? undefined : never);
			function run<T>(f1: Transform1<T>) {
				f1?.("hello");
			}
			interface A { params?: { name: string } }
			class Test<T extends A> {
				attrs!: Readonly<T>;
				m() { return this.attrs.params!.name; }
			}
			interface Foo { foo?: number }
			class FooClass<P extends Foo = Foo> {
				properties!: Readonly<P>;
				foo(): number {
					const { foo = 42 } = this.properties;
					return foo;
				}
			}
			void run; void Test; void FooClass;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Union of nullable type parameter non-null assertion `(T | U)!` distributes `& {}`.
	{
		res := _pb2_check(`
			declare function takeStr(p: string): void;
			function fn<T extends string | undefined, U extends string>(one: T, two: U, cond: boolean) {
				const three = cond ? one : two;
				takeStr(three!);
			}
			void fn;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Optional chain with instantiation expression (`a<b>?.()`).
	{
		res := _pb2_check(`
			interface A { <T>(): T; }
			declare const a: A | undefined;
			const r1 = a?.<string>();
			const r2 = a<string>?.();
			void r1; void r2;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
}

// =============================================================================
// 2. CFA Loops, Type Predicates, Discriminant Generic Narrowing, Class Field Boundary
// =============================================================================

@(test)
test_phase_b2_cfa_loops_predicates_and_class_field_boundary :: proc(t: ^testing.T) {
	// Loop with incomplete types: `x` is never assigned `boolean`, so `else` branch narrows to `string`.
	{
		res := _pb2_check(`
			declare var cond: boolean;
			function foo2() {
				let x: string | number | boolean = 0;
				while (cond) {
					if (typeof x === "number") {
						x = "abc";
					} else {
						x = x.slice();
					}
				}
			}
			void foo2;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Favor non-empty asserted type over `{}` in type predicates, while preserving `Record` over `{}`.
	{
		res := _pb2_check(`
			type Obj = {} | undefined;
			type PartialUser = { email?: string; name?: string };
			declare function isUser(obj: Obj): obj is PartialUser;
			declare function isRec(v: unknown): v is Record<string, unknown>;
			declare function isEmptyObj(v: unknown): v is {};
			function test(obj: Obj, r: Record<string, unknown>) {
				if (isUser(obj)) {
					const n: string | undefined = obj.name;
					void n;
				}
				const o1: {} = {};
				if (isRec(o1)) {
					void o1["attr"];
				}
				if (isEmptyObj(r)) {
					void r["attr"];
				}
			}
			void test;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Discriminant narrowing on generic `T extends Union`.
	{
		res := _pb2_check(`
			type X = { kind: "a"; a: string } | { kind: "b"; b: number };
			function f<T extends X>(value: T) {
				if (value.kind === "a") {
					const s: string = value.a;
					const { a } = value;
					void s; void a;
				} else {
					const n: number = value.b;
					void n;
				}
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Class property initializer must infer broader declared type `AB`, not narrowed `"A"`.
	{
		res := _pb2_check(`
			type AB = "A" | "B";
			const DEFAULT: AB = "A";
			class C {
				D = DEFAULT;
				method() {
					switch (this.D) {
						case "A": break;
						case "B": break;
					}
					this.D = "B";
				}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
}

// =============================================================================
// 3. Divergent Accessors, Spread/Rest Readonly Removal, Computed Prop Init
// =============================================================================

@(test)
test_phase_b2_divergent_accessors_spread_readonly_and_computed_init :: proc(t: ^testing.T) {
	// Divergent getter/setter on union & bracket access `a['value'] = ...`.
	{
		res := _pb2_check(`
			class One {
				get prop(): string { return ""; }
				set prop(s: string | number) {}
			}
			class Two {
				get prop(): string { return ""; }
				set prop(s: string) {}
			}
			declare const u: One | Two;
			u.prop = 42;
			u.prop = "ok";

			class Box<S> {
				get value(): string { return ""; }
				set value(v: string | ((item: S) => string)) {}
			}
			const b = new Box<{ property: string }>();
			b.value = (item) => item.property;
			b["value"] = (item) => item.property;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Object spread & object rest remove `readonly`.
	{
		res := _pb2_check(`
			interface RO { readonly value: string; readonly other?: number; }
			const data: RO = { value: "foo", other: 1 };
			const clone = { ...data };
			clone.value = "bar";
			const { value, ...rest } = data;
			delete rest.other;
			void value;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Computed symbol/string property assigned in constructor satisfies `strictPropertyInitialization`.
	{
		res := _pb2_check(`
			namespace Foo { export const key = Symbol(); }
			class C {
				[Foo.key]: string;
				constructor() { this[Foo.key] = "hello"; }
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Explicit `this` parameter in method applies to default parameter initializers.
	{
		res := _pb2_check(`
			class Example { getNumber(): number { return 1; } }
			class Weird {
				doSomething(this: Example, a = this.getNumber()) { return a; }
			}
			void Weird;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
}

// =============================================================================
// 4. Classes: Abstract, Protected/Private Ctors, Setters, Override, Visibility, TS2320
// =============================================================================

@(test)
test_phase_b2_classes_abstract_ctors_setters_and_ts2320 :: proc(t: ^testing.T) {
	// Sub-subclass can construct protected constructor; unrelated class cannot construct inherited protected ctor.
	{
		res := _pb2_check(`
			class Base { protected constructor() {} }
			class Sub extends Base {}
			class SubSub extends Sub {
				a = new Base();
				b = new Sub();
				c = new SubSub();
			}
			void SubSub;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	{
		res := _pb2_check(`
			class Base { protected constructor() {} }
			class Sub extends Base {}
			class Other { m() { return new Sub(); } }
			void Other;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "protected_constructor_access")
	}
	// Cannot extend a class with a private constructor (TS2675).
	{
		res := _pb2_check(`
			class Priv { private constructor() {} }
			class Bad extends Priv {}
			void Bad;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "cannot_extend_private_constructor")
	}
	// Abstract class union instantiation (TS2511) & abstract property accessed in constructor (TS2715).
	{
		res := _pb2_check(`
			class Concrete {}
			abstract class Abs { abstract x: number; }
			declare const cls: typeof Concrete | typeof Abs;
			new cls();
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "abstract_class_new")
	}
	{
		res := _pb2_check(`
			abstract class Abs {
				abstract prop: string;
				constructor() { void this.prop; }
			}
			void Abs;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "abstract_property_in_constructor")
	}
	// Concrete property overriding abstract accessor is allowed; concrete method overriding concrete property is TS2425.
	{
		res := _pb2_check(`
			abstract class B {
				abstract get p(): string;
				abstract set p(v: string);
			}
			class C extends B { p!: string; }
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	{
		res := _pb2_check(`
			class A { x: () => string = () => ""; }
			class B extends A { x() { return "hi"; } }
			void B;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "method_overrides_property")
	}
	// Setter returning a value (TS2408) and getter less accessible than setter (TS2808).
	{
		res := _pb2_check(`
			class C { set x(v: number) { return v; } }
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "setter_return_value")
	}
	{
		res := _pb2_check(`
			class C {
				private get x(): number { return 0; }
				public set x(v: number) {}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "getter_less_accessible_than_setter")
	}
	// Base class expression referencing class type param (TS2562) & non-generic base class with type args (TS2315).
	{
		res := _pb2_check(`
			declare function mkBase<T>(): { new(): {} };
			class Gen<T> extends mkBase<T>() {}
			void Gen;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "base_expr_class_tparam")
	}
	{
		res := _pb2_check(`
			class A {}
			class B extends A<number> {}
			void B;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "type_not_generic")
	}
	// TS2320: Multi-base interface conflicts (optionality + generic vs non-generic signatures).
	{
		res := _pb2_check(`
			interface C1 { x?: number; }
			interface C2 { x: number; }
			interface A extends C1, C2 {}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "interface_base_conflict")
	}
	{
		res := _pb2_check(`
			interface Foo { f(x: any): any; }
			interface Bar { f<T>(x: T): T; }
			interface Hello extends Foo, Bar {}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "interface_base_conflict")
	}
}

// =============================================================================
// 5. Implicit Any (TS7006/TS7019/TS7008/TS7010/TS7011), Destructuring & Operators
// =============================================================================

@(test)
test_phase_b2_implicit_any_destructuring_and_operators :: proc(t: ^testing.T) {
	// TS7006 + TS7019 in ambient classes/functions under `noImplicitAny`.
	{
		res := _pb2_check(`
			declare class D { m(x, ...r): void; }
			void D;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "implicit_any_param")
		_pb2_expect_tag(t, &res, "implicit_any_rest_param")
	}
	// TS7008: unannotated static auto-accessor without initializer or static block assignment.
	{
		res := _pb2_check(`
			class E { static accessor value; }
			void E;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "implicit_any_member")
	}
	// TS7010/TS7011: non-strict + noImplicitAny returning null/undefined widens to any.
	{
		cfg := _pb2_non_strict_cfg()
		cfg.options.no_implicit_any = true
		res := _pb2_check(`
			function f() { return null; }
			const g = () => undefined;
			void f; void g;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "implicit_any_return")
	}
	// TS2537 (computed prop destructuring on non-indexable), TS2493 (`let [a] = []` vs `let [a = 1] = []`), TS2700 (rest on primitive vs generic).
	{
		res := _pb2_check(`
			const k = () => "a";
			const { [k()]: v } = {};
			void v;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "no_matching_index_signature")
	}
	{
		res := _pb2_check(`let [a] = []; void a;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "tuple_destructure_oob")
	}
	{
		res := _pb2_check(`let [a = 1] = []; void a;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	{
		res := _pb2_check(`const n = 1; const { ...r } = n; void r;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "invalid_rest_type")
	}
	{
		res := _pb2_check(`
			function ok<T extends { a: string }>(obj: T) {
				const { a, ...rest } = obj;
				void a; return rest;
			}
			declare const u: { n: number } | undefined;
			const { ...r } = u;
			void ok; void r;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Operators: NaN equality, fresh literal equality, symbol-to-string, instanceof instantiation, delete readonly, const!, assign fn, empty if, for-in ann, with, definite ann.
	{
		res := _pb2_check(`declare const x: number; if (x === NaN) {}`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "equality_with_nan")
	}
	{
		res := _pb2_check(`if ({ a: 1 } === { a: 1 }) {}`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "object_literal_equality")
	}
	{
		res := _pb2_check(`declare const s: symbol; const x = "" + s; void x;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "symbol_to_string_coercion")
	}
	{
		res := _pb2_check(`declare class Box<T> { v: T } declare const u: unknown; void (u instanceof Box<number>);`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "instanceof_instantiation_expr")
	}
	{
		res := _pb2_check(`const o: { readonly a?: number } = {}; delete o.a;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "delete_readonly_property")
	}
	{
		res := _pb2_check(`declare const x: number | undefined; x!++;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "assign_to_const")
	}
	{
		res := _pb2_check(`function fn() {} fn = () => {};`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "assign_to_function")
	}
	{
		res := _pb2_check(`if (1);`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "empty_if_body")
	}
	{
		res := _pb2_check(`for (var a: number in {}) {}`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "for_in_type_annotation")
	}
	{
		res := _pb2_check(`class C { p!; } void C;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "definite_assignment_needs_type_annotation")
	}
	{
		res := _pb2_check(`function* b(): IterableIterator<number> { yield; yield 0; } void b;`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "type_not_assignable")
	}
	{
		res := _pb2_check(`
			type P = { a: string; b?: number } | { a: string; c: boolean };
			declare const p: P;
			const o = { a: "x", ...p };
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "spread_overwrites_property")
	}
	// Positive: `interface arguments` shadowed inside function, `void a, b, c;` comma idiom, `unknown` -> `typeof === "object"` -> `in`.
	{
		res := _pb2_check(`
			interface arguments {}
			function f() { return arguments as arguments; }
			const a = 1, b = 2;
			void a, b, f;
			function hasTag(x: unknown): boolean {
				return !!(x && typeof x === "object" && "tag" in x);
			}
			void hasTag;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_ok(t, &res)
	}
	// Negative: `unknown` narrowed only by truthiness (`{}`) still rejects `in` (TS2638).
	{
		res := _pb2_check(`
			function badIn(y: unknown) {
				if (!y) return;
				if (!("a" in y)) return;
			}
			void badIn;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_tag(t, &res, "invalid_in_rhs")
	}
}
