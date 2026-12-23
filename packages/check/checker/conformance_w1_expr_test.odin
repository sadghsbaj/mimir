package checker

import "core:testing"
import program "mimir_check:program"

@(private = "file")
_w1_check :: proc(
	src: string,
	strict: bool = true,
	strict_null_checks: bool = true,
	no_implicit_any: bool = true,
) -> Check_Memory_Result {
	cfg := program.default_load_config()
	cfg.options.strict = strict
	cfg.options.strict_null_checks = strict_null_checks
	cfg.options.no_implicit_any = no_implicit_any
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any}
	files := [1]program.Memory_File{
		{path = "/app/test.ts", content = src},
	}
	roots := [1]string{"/app/test.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_w1_total_errors :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	if res.prog != nil {
		for d in res.prog.diags.items {
			if d.severity == .Error {
				n += 1
			}
		}
	}
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w1_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(test)
test_w1_rc2_element_access_no_implicit_any_gate :: proc(t: ^testing.T) {
	// With noImplicitAny: false, valid string/number/symbol indexing onto plain objects returns `any` with 0 errors.
	{
		res := _w1_check(`
			const o = { a: 1 };
			declare const k: string;
			const v1 = o[k];
			const v2 = ({})["missing"];
			void v1; void v2;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
	// With noImplicitAny: true, element access missing on object emits TS7053 (`invalid_index_access`).
	{
		res := _w1_check(`
			const o = { a: 1 };
			declare const k: string;
			const v1 = o[k];
			void v1;
		`, strict = true, strict_null_checks = true, no_implicit_any = true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "invalid_index_access"))
	}
	// Invalid index key type (e.g. boolean / object) ALWAYS errors (TS2538) even when noImplicitAny: false.
	{
		res := _w1_check(`
			const o = { a: 1 };
			const bad = o[true];
			void bad;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "invalid_index_access"))
	}
}

@(test)
test_w1_rc12_new_void_function_no_implicit_any_gate :: proc(t: ^testing.T) {
	// With noImplicitAny: false, `new voidFn()` is allowed and yields `any`.
	{
		res := _w1_check(`
			function f(x: number): void { void x; }
			const inst = new f(1);
			void inst;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
	// With noImplicitAny: true, `new voidFn()` emits `not_constructable` (TS7009).
	{
		res := _w1_check(`
			function f(x: number): void { void x; }
			const inst = new f(1);
			void inst;
		`, strict = true, strict_null_checks = true, no_implicit_any = true)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "not_constructable"))
	}
	// Non-void returning function is NEVER constructable even when noImplicitAny: false (TS2350).
	{
		res := _w1_check(`
			function g(): number { return 1; }
			const bad = new g();
			void bad;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "not_constructable"))
	}
}

@(test)
test_w1_rc3_r5_super_static_and_validation :: proc(t: ^testing.T) {
	// `super` in static methods, static field initializers, and static blocks resolves to base constructor type.
	{
		res := _w1_check(`
			class Base {
				static s = 42;
				static greet(): string { return "hi"; }
				s = "instance";
			}
			class Derived extends Base {
				static a: number = super.s;
				static {
					const msg: string = super.greet();
					void msg;
				}
				static m(): number {
					return super.s;
				}
			}
			void Derived;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
	// `super` in non-derived class emits TS2335 (`super_only_in_derived_class`).
	{
		res := _w1_check(`
			class Plain {
				m() { return super.toString(); }
			}
			void Plain;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "super_only_in_derived_class"))
	}
	// `super()` outside constructor emits TS2337 (`super_call_outside_constructor`).
	{
		res := _w1_check(`
			class Base {}
			class Sub extends Base {
				m() { super(); }
			}
			void Sub;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "super_call_outside_constructor"))
	}
	// `super.abstractMethod()` emits TS2513 (`abstract_member_super_access`).
	{
		res := _w1_check(`
			abstract class Base {
				abstract work(): void;
			}
			class Sub extends Base {
				work() { super.work(); }
			}
			void Sub;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "abstract_member_super_access"))
	}
	// `super(...)` preserves base class heritage type arguments (RC18).
	{
		res := _w1_check(`
			class Box<T> {
				constructor(fn: (v: T) => void) { void fn; }
			}
			class NumBox extends Box<number> {
				constructor() {
					super(x => { const s: string = x.toFixed(2); void s; });
				}
			}
			void NumBox;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
}

@(test)
test_w1_rc4_object_literal_setter_dups_and_computed_index :: proc(t: ^testing.T) {
	// Valid get + set pair on object literal: setter does not overwrite getter with `(v) => void`.
	{
		res := _w1_check(`
			const obj = {
				_v: 1,
				get x(): number { return this._v; },
				set x(v: number) { this._v = v; },
			};
			const n: number = obj.x;
			obj.x = 2;
			void n;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
	// Duplicate object literal property (including normalized numeric keys 1 and 1.0) emits TS1117.
	{
		res := _w1_check(`
			const a = { x: 1, x: 2 };
			const b = { 1: "a", 1.0: "b" };
			void a; void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "duplicate_property"))
	}
	// Spread overwriting prior property under strictNullChecks emits TS2783, but NOT when strictNullChecks: false.
	{
		res_strict := _w1_check(`
			declare const src: { a: number };
			const o = { a: 1, ...src };
			void o;
		`, strict = true, strict_null_checks = true, no_implicit_any = true)
		defer check_memory_result_destroy(&res_strict)
		testing.expect(t, _w1_has_tag(&res_strict, "spread_overwrites_property"))

		res_loose := _w1_check(`
			declare const src: { a: number };
			const o = { a: 1, ...src };
			void o;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res_loose)
		testing.expect_value(t, _w1_total_errors(&res_loose), 0)
	}
	// Dynamic non-literal computed property key produces a synthetic index signature.
	{
		res := _w1_check(`
			declare const k: string;
			const ok: { [x: string]: number } = { [k]: 42 };
			const bad: { [x: string]: string } = { [k]: 42 };
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_total_errors(&res) == 1)
	}
}

@(test)
test_w1_cluster6_destructuring_assign_iterator_and_spread :: proc(t: ^testing.T) {
	// Valid array and object destructuring assignment (including tuple & default on empty array literal).
	{
		res := _w1_check(`
			let a = 0;
			let b = "";
			[a, b] = [1, "ok"];
			({ a, b } = { a: 2, b: "yes" });
			[a = 3] = [];
			void a; void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
	// Destructuring assignment type mismatch & non-iterable RHS must error.
	{
		res := _w1_check(`
			let a = 0;
			[a] = ["wrong"];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_total_errors(&res) > 0)
	}
	{
		res := _w1_check(`
			let a = 0;
			[a] = 123;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "destructure_not_iterable"))
	}
	// Non-iterable spread in call argument emits TS2488 (`spread_not_iterable`).
	{
		res := _w1_check(`
			function take(...xs: number[]) { void xs; }
			take(...123);
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "spread_not_iterable"))
	}
}

@(test)
test_w1_cluster7_8_9_truthiness_delete_instanceof_comma_and_type_args :: proc(t: ^testing.T) {
	// Always-truthy / always-falsy / void truthiness (TS2872, TS2873, TS1345) with zero FPs on valid idioms.
	{
		res_ok := _w1_check(`
			declare const flag: boolean;
			const a = true && flag;
			const b = false || flag;
			const c = flag && { ok: 1 };
			const d = !true;
			void a; void b; void c; void d;
		`)
		defer check_memory_result_destroy(&res_ok)
		testing.expect_value(t, _w1_total_errors(&res_ok), 0)

		res_truthy := _w1_check(`const x = {} && 1; void x;`)
		defer check_memory_result_destroy(&res_truthy)
		testing.expect(t, _w1_has_tag(&res_truthy, "always_truthy"))

		res_falsy := _w1_check(`const x = "" || 1; void x;`)
		defer check_memory_result_destroy(&res_falsy)
		testing.expect(t, _w1_has_tag(&res_falsy, "always_falsy"))

		res_void := _w1_check(`declare function v(): void; const x = v() ? 1 : 2; void x;`)
		defer check_memory_result_destroy(&res_void)
		testing.expect(t, _w1_has_tag(&res_void, "void_truthiness_test"))
	}
	// `delete` non-property (TS2703) even when strictNullChecks: false.
	{
		res := _w1_check(`
			let x = 1;
			delete x;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "invalid_delete_operand"))
	}
	// `instanceof` primitive LHS (TS2358).
	{
		res := _w1_check(`
			class A {}
			const b = "str" instanceof A;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "invalid_instanceof_lhs"))
	}
	// Comma operator unused LHS (TS2695) vs allowed indirect call idiom `(0, obj.fn)()`.
	{
		res_bad := _w1_check(`const x = (1, 2); void x;`)
		defer check_memory_result_destroy(&res_bad)
		testing.expect(t, _w1_has_tag(&res_bad, "comma_left_unused"))

		res_ok := _w1_check(`
			const obj = { fn() { return 1; } };
			const y = (0, obj.fn)();
			void y;
		`)
		defer check_memory_result_destroy(&res_ok)
		testing.expect_value(t, _w1_total_errors(&res_ok), 0)
	}
	// Untyped call with type arguments (TS2347).
	{
		res := _w1_check(`
			declare const fn: any;
			fn<number>(1);
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "untyped_call_type_args"))
	}
}

@(test)
test_w1_private_fields_tdz_init_order_yield_and_iife :: proc(t: ^testing.T) {
	// Lexical ES `#private` shadowing (TS18014) and write-only private setter read (TS2806).
	{
		res := _w1_check(`
			class Outer {
				#x = 1;
				test() {
					class Inner {
						#x = 2;
						read(o: Outer) { return o.#x; }
					}
					return Inner;
				}
			}
			void Outer;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "private_member_access"))
	}
	{
		res := _w1_check(`
			class C {
				set #onlyWrite(v: number) { void v; }
				read() { return this.#onlyWrite; }
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_tag(&res, "private_setter_no_getter"))
	}
	// TDZ (TS2448) vs valid sibling destructuring initializer.
	{
		res_bad := _w1_check(`
			const x = y;
			const y = 1;
			void x;
		`)
		defer check_memory_result_destroy(&res_bad)
		testing.expect(t, _w1_has_tag(&res_bad, "var_used_before_declaration"))

		res_ok := _w1_check(`
			const [a, b = a]: number[] = [1];
			void b;
		`)
		defer check_memory_result_destroy(&res_ok)
		testing.expect_value(t, _w1_total_errors(&res_ok), 0)
	}
	// TS2729: Class property used before initialization in field initializer and static block.
	{
		res_inst := _w1_check(`
			class C {
				a: number = this.b;
				b: number = 1;
			}
			void C;
		`)
		defer check_memory_result_destroy(&res_inst)
		testing.expect(t, _w1_has_tag(&res_inst, "property_used_before_init"))

		res_static := _w1_check(`
			class D {
				static {
					const v = D.b;
					void v;
				}
				static b = 1;
			}
			void D;
		`)
		defer check_memory_result_destroy(&res_static)
		testing.expect(t, _w1_has_tag(&res_static, "property_used_before_init"))
	}
	// RC18: IIFE untyped trailing params optional.
	{
		res := _w1_check(`
			const r = ((a, b) => a)(1);
			void r;
		`, strict = false, strict_null_checks = false, no_implicit_any = false)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w1_total_errors(&res), 0)
	}
}

@(test)
test_w1_dynamic_import_namespace_and_specifier :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	files := [2]program.Memory_File{
		{
			path    = "/app/mod.ts",
			content = `export const answer = 42;`,
		},
		{
			path    = "/app/main.ts",
			content = `
				async function ok() {
					const m = await import("./mod");
					const n: number = m.answer;
					void n;
				}
				void ok;
			`,
		},
	}
	roots := [1]string{"/app/main.ts"}
	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	testing.expect_value(t, _w1_total_errors(&res), 0)

	// Non-string dynamic import specifier emits TS7036 (`dynamic_import_specifier_not_string`).
	bad := _w1_check(`
		const p = import(123);
		void p;
	`)
	defer check_memory_result_destroy(&bad)
	testing.expect(t, _w1_has_tag(&bad, "dynamic_import_specifier_not_string"))
}
