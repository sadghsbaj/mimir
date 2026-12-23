#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_w2_check_single :: proc(
	src: string,
	path: string = "/app/w2_test.ts",
	opts: ^tsconfig.Compiler_Options = nil,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = path, content = src}}
	roots := [1]string{path}
	cfg := program.default_load_config()
	if opts != nil {
		cfg.options = opts^
	}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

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
_w2_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("unexpected diag: code=%d tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found)
	}
	testing.expect_value(t, len(res.diags.items), 0)
}

@(test)
test_w2_overload_compat_void_generic_and_catchall :: proc(t: ^testing.T) {
	// 1. Void overload return is always compatible with concrete implementation return (TS2394).
	{
		res := _w2_check_single(`
			function f(x: string): void;
			function f(x: string): number {
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 2. Generic readonly-tuple overload erased to `any` is compatible with mutable array impl (zod pattern).
	{
		res := _w2_check_single(`
			interface Box<T> { val: T; }
			function tuple<T extends readonly [number, ...number[]]>(items: T): Box<T>;
			function tuple(items: number[]): Box<any> {
				return { val: items };
			}
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 3. Class method catch-all `(...args: any[]): any` and adjacent overload scanning.
	{
		res := _w2_check_single(`
			class Query {
				select(a: string): Query;
				select(a: string, b: number): Query;
				select(...args: any[]): any {
					return this;
				}
				bad(a: string): string;
				bad(a: number): number {
					return a;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "incompatible class method overload must emit T3175")
	}
}

@(test)
test_w2_subsequent_var_decl_widening_and_rest_any :: proc(t: ^testing.T) {
	// 1. Destructuring rest from `any` produces `any`, matching `var x: any`.
	{
		opts := tsconfig.Compiler_Options{strict = false, present = {.Strict}}
		res := _w2_check_single(`
			declare const y: any;
			async function fn(x: any) {
				var [...x] = y;
			}
		`, "/app/rest_any.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 2. `var s: boolean = false; var n = s; var n: boolean;` widens fresh narrowed `false` to `boolean`.
	{
		res := _w2_check_single(`
			function fn() {
				var s: boolean = false;
				var n = s;
				var n: boolean;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 3. Under `!strictNullChecks`, `typeof x === "object"` does not union `null` and `[,,]` widens to `any[]`.
	{
		opts := tsconfig.Compiler_Options{strict = false, strict_null_checks = false, present = {.Strict, .Strict_Null_Checks}}
		res := _w2_check_single(`
			enum Color { R, G, B }
			function f(x: Color | string | string[]) {
				if (typeof x === "object") {
					var y = x;
					var y: string[];
				}
			}
			var a = [];
			var a = [,,];
			var a = [undefined, undefined];
		`, "/app/non_strict.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}
}

@(test)
test_w2_generator_and_async_return_checks :: proc(t: ^testing.T) {
	// 1. Generator returning `{}` does NOT require an explicit return statement.
	{
		res := _w2_check_single(`
			function* g1(): {} {}
			async function* g2(): {} { yield 1; }
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 2. Generator cannot have a `void` return type annotation (TS2505).
	{
		res := _w2_check_single(`function* g(): void {}`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "generator returning void must error")
	}

	// 3. Generator overload signatures & ambient async/generator declarations error (TS1040 / TS1221 / TS1222).
	{
		res := _w2_check_single(`
			declare async function af(): Promise<void>;
			function* gf(x: string): any;
			function* gf(x: any): any {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_AMBIENT_CONTEXT), "declare async must error")
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_MODIFIER), "generator overload must error")
	}

	// 4. Async function returning a non-global subclass of Promise errors (TS1064).
	{
		res := _w2_check_single(`
			namespace X {
				export class MyPromise<T> extends Promise<T> {}
			}
			async function f(): X.MyPromise<void> {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE), "qualified Promise subclass must emit TS1064")
	}

	// 5. Non-strict conditional return does not emit TS2366.
	{
		opts := tsconfig.Compiler_Options{strict = false, strict_null_checks = false, present = {.Strict, .Strict_Null_Checks}}
		res := _w2_check_single(`
			function f(cond: boolean): number {
				if (cond) {
					return 1;
				}
			}
		`, "/app/non_strict_ret.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}
}

@(test)
test_w2_override_switch_and_module_rules :: proc(t: ^testing.T) {
	// 1. Implementing abstract base method concretely or `declare` property does not require `override`;
	// re-declaring an abstract base method as `abstract` DOES require `override` (TS4116).
	{
		opts := tsconfig.Compiler_Options{strict = true, no_implicit_override = true, present = {.Strict, .No_Implicit_Override}}
		res := _w2_check_single(`
			abstract class Base {
				abstract bar(): void;
				prop = 1;
			}
			class Sub extends Base {
				bar() {}
				declare prop: number;
			}
		`, "/app/ov_ok.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)

		res_abs := _w2_check_single(`
			abstract class AB { abstract foo(v: string): void; }
			abstract class AD extends AB { abstract foo(v: ""): void; }
		`, "/app/ov_abs.ts", &opts)
		defer check_memory_result_destroy(&res_abs)
		testing.expect(t, _w2_has_code(&res_abs, diag.DIAG_T_OVERRIDE_ERROR), "abstract overriding abstract must require override")
	}

	// 2. `override` on dynamic computed property name errors (TS4127).
	{
		res := _w2_check_single(`
			let prop = "foo";
			class Base { [prop]() {} }
			class Derived extends Base { override [prop]() {} }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_OVERRIDE_ERROR), "override on dynamic name must error")
	}

	// 3. `case null:` / `case undefined:` are valid in switch even under strictNullChecks.
	{
		opts := tsconfig.Compiler_Options{strict = true, strict_null_checks = true}
		res := _w2_check_single(`
			function f(x: 0 | 1 | string) {
				switch (x) {
					case 0: break;
					case null: break;
					case undefined: break;
				}
			}
		`, "/app/switch_null.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 4. Constant template literal switch/case uncomparable emits TS2678.
	{
		res := _w2_check_single("switch (`abc${0}abc`) { case `abc`: break; }")
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_OPERATOR), "constant template switch mismatch must error")
	}

	// 5. `export =` and `import = require` under explicit ESNext emit TS1202/TS1203.
	{
		opts := tsconfig.Compiler_Options{module = .ESNext, present = {.Module}}
		res := _w2_check_single(`export = {};`, "/app/exp_eq.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_code(&res, diag.DIAG_T_INVALID_IMPORT_EXPORT), "export = in explicit ESNext must error")
	}
}

@(test)
test_w2_cfa_narrowing_and_tdz_fixes :: proc(t: ^testing.T) {
	// 1. Class static block synchronous definite assignment & TDZ.
	{
		opts := tsconfig.Compiler_Options{strict = true, strict_null_checks = true, present = {.Strict, .Strict_Null_Checks}}
		res_ok := _w2_check_single(`
			let foo: number;
			class C {
				static { foo = 1; }
			}
			const x: number = foo;
			void x;
		`, "/app/cfa_static_ok.ts", &opts)
		defer check_memory_result_destroy(&res_ok)
		_w2_expect_no_errors(t, &res_ok)

		res_tdz := _w2_check_single(`
			class Baz {
				static { void FOO; }
			}
			const FOO = "FOO";
		`, "/app/cfa_static_tdz.ts", &opts)
		defer check_memory_result_destroy(&res_tdz)
		testing.expect(t, _w2_has_code(&res_tdz, diag.DIAG_T_DEFINITE_ASSIGNMENT), "static block TDZ before const decl must error")
	}

	// 2. Unmutated `let` computed property key narrows `obj[key2]`.
	{
		opts := tsconfig.Compiler_Options{strict = true, strict_null_checks = true}
		res := _w2_check_single(`
			function f(obj: Record<string, string | undefined>, key: string) {
				let key2 = key + key;
				if (obj[key2] !== undefined) {
					const s: string = obj[key2];
					void s;
				}
			}
		`, "/app/cfa_computed.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 4. Constrained type variables `T extends C, U extends D` narrow nominally on `instanceof C`.
	{
		opts := tsconfig.Compiler_Options{strict = true, strict_null_checks = true}
		res := _w2_check_single(`
			class C {}
			class D {}
			function f<T extends C, U extends D>(v: T | U) {
				if (v instanceof C) {
					const x: T = v;
					void x;
				} else {
					const y: U = v;
					void y;
				}
			}
		class E { x: string | undefined; }
		function f3<T extends E>(v: T | { x: string }) {
			if (v instanceof E) {
				const x: T = v;
				void x;
			} else {
				const y: { x: string } = v;
				void y;
			}
		}
		`, "/app/cfa_instof.ts", &opts)
		defer check_memory_result_destroy(&res)
		_w2_expect_no_errors(t, &res)
	}

	// 5. `for (let v of v)` emits TDZ TS2448, parameter forward-ref to body `var` under ES2015 emits TS2373,
	// and backward-referencing `{ a = 0, b = a }` in a parameter binding pattern is valid.
	{
		res1 := _w2_check_single(`let v = [1]; for (let v of v) { void v; }`)
		defer check_memory_result_destroy(&res1)
		testing.expect(t, _w2_has_code(&res1, diag.DIAG_T_DEFINITE_ASSIGNMENT), "for-of TDZ must error")

		es2015_opts := tsconfig.Compiler_Options{target = .ES2015, present = {.Target}}
		res2 := _w2_check_single(`const a = () => "d"; ((b = a() ?? "d") => { var a; })();`, "/app/param_fwd.ts", &es2015_opts)
		defer check_memory_result_destroy(&res2)
		testing.expect(t, _w2_has_code(&res2, diag.DIAG_T_DEFINITE_ASSIGNMENT), "param initializer forward ref to body var must error under ES2015")

		res3 := _w2_check_single(`function test0({ a = 0, b = a } = {}) { return { a, b }; }`)
		defer check_memory_result_destroy(&res3)
		_w2_expect_no_errors(t, &res3)
	}

	// 6. Constructor returning incompatible value emits TS2322, and class indexer override emits TS2415.
	{
		res1 := _w2_check_single(`
			class D {
				x: number = 0;
				constructor() { return 1; }
			}
		`)
		defer check_memory_result_destroy(&res1)
		testing.expect(t, _w2_has_code(&res1, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "incompatible constructor return must error")

		res2 := _w2_check_single(`
			interface Base { foo: string; }
			interface Derived extends Base { bar: string; }
			class A<T extends Base> { [x: number]: T; }
			class B<T extends Base> extends A<T> { [x: number]: Derived; }
		`)
		defer check_memory_result_destroy(&res2)
		testing.expect(t, _w2_has_code(&res2, diag.DIAG_T_CLASS_IMPLEMENTS), "incompatible derived indexer must error")
	}
}
