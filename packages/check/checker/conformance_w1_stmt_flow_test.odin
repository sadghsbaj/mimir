#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_w1_check_single :: proc(
	src: string,
	path: string = "/app/w1_test.ts",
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
_w1_check_multi :: proc(
	files: []program.Memory_File,
	roots: []string,
	opts: ^tsconfig.Compiler_Options = nil,
) -> Check_Memory_Result {
	cfg := program.default_load_config()
	if opts != nil {
		cfg.options = opts^
	}
	return check_memory_files(files, roots, cfg, context.allocator)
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
_w1_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("unexpected diag: code=%d tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found)
	}
	testing.expect_value(t, len(res.diags.items), 0)
}

@(test)
test_w1_cfg_self_loop_no_timeout :: proc(t: ^testing.T) {
	res := _w1_check_single(`
		class C { x = 1; }
		function f() {
			while (true) {}
			while (null) {}
			while (null) {}
			while (null) {}
			while (null) {}
			if (new C()) {}
		}
	`)
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.ok, "CFG self-loop must terminate cleanly without hanging")
}

@(test)
test_w1_cfa_instanceof_primitives_and_template_literals :: proc(t: ^testing.T) {
	opts := tsconfig.default_compiler_options()
	opts.strict_null_checks = true

	// 1. `instanceof Object` eliminates primitives on true branch and preserves them on false branch.
	{
		res := _w1_check_single(`
			interface MyDate { getFullYear(): number; }
			function distinguish(thing: string | number | MyDate) {
				if (thing instanceof Object) {
					const y: number = thing.getFullYear();
					void y;
				} else if (typeof thing === "string") {
					const n: number = thing.length;
					void n;
				} else {
					const s: string = thing.toFixed(2);
					void s;
				}
			}
		`, "/app/w1_instanceof.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 2. No-substitution template literals in `typeof` and `in` guards.
	{
		res := _w1_check_single(
			"declare const envVar: string | undefined;\n" +
			"if (typeof envVar === `string`) {\n" +
			"  envVar.slice(0);\n" +
			"}\n" +
			"declare const obj: { test: string } | {};\n" +
			"if (`test` in obj) {\n" +
			"  obj.test.slice(0);\n" +
			"}\n",
			"/app/w1_tpl_guard.ts",
			&opts,
		)
		defer check_memory_result_destroy(&res)
		_w1_expect_no_errors(t, &res)
	}
}

@(test)
test_w1_cfa_paren_aliasing_and_for_of :: proc(t: ^testing.T) {
	opts := tsconfig.default_compiler_options()
	opts.strict_null_checks = true

	// 1. Parenthesized `this` property alias and destructuring alias narrowing.
	{
		res := _w1_check_single(`
			type Test = { type: "a"; name: string } | { type: "b"; value: number };
			function _tcb(this: { test: Test }) {
				const _t1 = (((((this).test)).type));
				if (_t1 === "a") {
					const s: string = (((((this).test)).name));
					void s;
				}
				const { type: _t2 } = (((((this).test))));
				if (_t2 === "a") {
					const s2: string = (((((this).test)).name));
					void s2;
				}
			}
			function checkParenConst(x: string | number) {
				const isStr = (typeof x === "string");
				if (isStr) {
					const u: string = x.toUpperCase();
					void u;
				}
			}
		`, "/app/w1_alias.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 2. `for..of` LHS assignment narrowing.
	{
		res := _w1_check_single(`
			let nums: number[] = [1, 2];
			let x: string | number | boolean;
			function run() {
				x = true;
				for (x of nums) {
					x = x.toFixed(1);
				}
			}
		`, "/app/w1_for_of_cfa.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}
}

@(test)
test_w1_getter_return_param_init_and_method_overloads :: proc(t: ^testing.T) {
	// 1. Non-ambient concrete getter without return emits TS2378 (`DIAG_T_RETURN_MISSING`).
	{
		res := _w1_check_single(`
			class Bad {
				get x() {}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_RETURN_MISSING), "empty getter must emit missing return")
	}

	// 2. Ambient, abstract, and returning getters produce 0 errors.
	{
		res := _w1_check_single(`
			declare class Amb { get x(): number; }
			abstract class Abs { abstract get y(): number; }
			class Good { get z() { return 42; } }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 3. Bodyless overload with parameter initializer emits TS2371 (`DIAG_T_INVALID_PARAM_PROPERTY`).
	{
		res := _w1_check_single(`
			function f(a = 1): void;
			function f(a?: number) { void a; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_INVALID_PARAM_PROPERTY), "param initializer without body must error")
	}

	// 4. Incompatible class constructor overload emits TS2394 (`DIAG_T_OVERLOAD_INCOMPATIBLE`).
	{
		res := _w1_check_single(`
			class C {
				constructor();
				constructor(a: number) { void a; }
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "incompatible constructor overload must error")
	}
}

@(test)
test_w1_class_extends_accessor_private_and_static_compat :: proc(t: ^testing.T) {
	// TS2610: Property overriding accessor (and auto-accessor).
	{
		res := _w1_check_single(`
			class A { get p() { return "a"; } }
			class B extends A { p = "b"; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "property overriding accessor must error")
	}
	{
		res := _w1_check_single(`
			class A { accessor a = 1; }
			class B extends A { a = 2; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "property overriding auto-accessor must error")
	}

	// TS2611: Accessor overriding concrete class property.
	{
		res := _w1_check_single(`
			class A { p = 1; }
			class B extends A { get p() { return 2; } }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "accessor overriding property must error")
	}

	// TS2423: Accessor overriding method.
	{
		res := _w1_check_single(`
			class A { m() {} }
			class B extends A { get m() { return () => {}; } }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "accessor overriding method must error")
	}

	// TS2415: Redeclaring base private member.
	{
		res := _w1_check_single(`
			class Base { private x: number = 1; }
			class Derived extends Base { private x: number = 2; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "redeclaring base private member must error")
	}

	// TS2417: Static side compatibility (private static & protected->private static).
	{
		res := _w1_check_single(`
			class Base { protected static y: number = 1; }
			class Derived extends Base { private static y: number = 2; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "narrowing static visibility must error")
	}
}

@(test)
test_w1_param_initializer_self_and_forward_ref :: proc(t: ^testing.T) {
	// TS2372: self-reference.
	{
		res := _w1_check_single(`function f(a = a) { return a; }`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), "param self-ref must error")
	}

	// TS2373: forward-reference.
	{
		res := _w1_check_single(`function g(a = b, b = 1) { return a + b; }`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), "param forward-ref must error")
	}

	// Valid deferred closure reference to later parameter.
	{
		res := _w1_check_single(`function ok(a = () => b, b = 1) { return a() + b; }`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}
}

@(test)
test_w1_subsequent_var_decl_identity :: proc(t: ^testing.T) {
	// TS2403: conflicting types.
	{
		res := _w1_check_single(`
			var x: number = 1;
			var x: string = "bad";
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "conflicting var redecl must error")
	}

	// Valid identical types & bare redeclaration.
	{
		res := _w1_check_single(`
			interface Point { x: number; y: number; }
			var p: Point;
			var p = { x: 1, y: 2 };
			var p;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}
}

@(test)
test_w1_destructuring_for_in_for_of_and_structural_iterator :: proc(t: ^testing.T) {
	// 1. TS2491: `for..in` destructuring forbidden.
	{
		res := _w1_check_single(`
			declare const obj: Record<string, number>;
			for (var { a } in obj) { void a; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_INVALID_OPERATOR), "for..in destructuring must error")
	}

	// 2. `for (var of in of) {}`, numeric indexer destructuring, default on `{}`, nested tuple hint, sibling default on tuple, intersection iterable.
	{
		res := _w1_check_single(`
			for (var of in of) {}
			interface F { [idx: number]: boolean; }
			declare function foo(): F;
			var { 1: c0 } = foo();
			const { a1, b1 = a1 } = { a1: 1 };
			const [t1, t2 = t1] = [1];
			let { x = 1 } = {};
			var { f: [f1, f2, { f3, f5 }] } = { f: [1, 2, { f3: 4, f5: 0 }] };
			declare const both: { x: number }[] & { y: string }[];
			for (const item of both) { const n: number = item.x; const s: string = item.y; void n; void s; }
			void c0; void a1; void b1; void t1; void t2; void x; void f1; void f2; void f3; void f5;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_no_errors(t, &res)
	}

	// 3. `for..in` on generic `T` types key as `Extract<keyof T, string>`.
	{
		res := _w1_check_single(`
			function readAll<T extends { a: number }>(o: T) {
				for (const k in o) {
					const v = o[k];
					void v;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_no_errors(t, &res)
	}

	// 4. `for..of` destructuring assignment target type mismatch.
	{
		res := _w1_check_single(`
			let a: number = 0;
			let b: number = 0;
			for ([a, b] of [["bad", "bad"]]) {
				void a; void b;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "for..of destructuring mismatch must error")
	}
}

@(test)
test_w1_interface_multi_base_and_index_sig_compat :: proc(t: ^testing.T) {
	// TS2320: Multi-base interface conflict.
	{
		res := _w1_check_single(`
			interface A { x: string; }
			interface B { x: number; }
			interface C extends A, B {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "multi-base conflict must error")
	}

	// TS2411: Symbol index signature compatibility.
	{
		res := _w1_check_single(`
			declare const sym: unique symbol;
			interface I {
				[s: symbol]: number;
				[sym]: string;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "symbol index signature conflict must error")
	}
}

@(test)
test_w1_modules_export_eq_async_shorthand_and_import_eq :: proc(t: ^testing.T) {
	// 1. `export = Interface` does not error with type_only_as_value.
	{
		res := _w1_check_single(`
			interface Point { x: number; y: number; }
			export = Point;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 2. `async` function with `PromiseLike<number>` return type.
	{
		res := _w1_check_single(`
			async function f(): PromiseLike<number> {
				return 1;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 3. Shorthand ambient module (`declare module "jquery";`).
	{
		files := [2]program.Memory_File{
			{path = "/app/ambient.d.ts", content = `declare module "jquery";`},
			{path = "/app/user.ts", content = `import $, { ajax } from "jquery"; void $; void ajax;`},
		}
		roots := [2]string{"/app/ambient.d.ts", "/app/user.ts"}
		res := _w1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 4. `import x = Missing.Member` emits TS2503 (`DIAG_T_CANNOT_FIND_NAMESPACE`).
	{
		res := _w1_check_single(`import x = Missing.Member; void x;`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_CANNOT_FIND_NAMESPACE), "missing import = entity must error")
	}

	// 5. `export class Object {}` under CommonJS emits TS2725 (`DIAG_T_INVALID_IMPORT_EXPORT`).
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		res := _w1_check_single(`export class Object {}`, "/app/cjs_obj.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w1_has_code(&res, diag.DIAG_T_INVALID_IMPORT_EXPORT), "exported class Object in CJS must error")
	}

	// 6. Verify binder import used without unused warning.
	_ = binder.FILE_ID_NONE
}
