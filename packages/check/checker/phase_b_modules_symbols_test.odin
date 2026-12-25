#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_pb1_check_single :: proc(
	src: string,
	path: string = "/app/pb1_test.ts",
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
_pb1_check_multi :: proc(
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
_pb1_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_pb1_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("unexpected diag: code=%d tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found)
	}
	testing.expect_value(t, len(res.diags.items), 0)
}

// =============================================================================
// 1. TS1194: Export declarations not permitted in a non-ambient namespace
// =============================================================================

@(test)
test_pb1_ts1194_export_decl_in_namespace :: proc(t: ^testing.T) {
	// Negative: `export { ... }` in a non-ambient namespace must error.
	{
		res := _pb1_check_single(`
			export namespace M {
				export const a = 1;
				export { a as b };
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_IMPORT_EXPORT), "export { } in non-ambient namespace must error")
	}

	// Positive: `export { ... }` inside an ambient `declare namespace` is valid and resolves outer types.
	{
		res := _pb1_check_single(`
			type A = string;
			declare namespace NS {
				export { A };
			}
			export const x: NS.A = "ok";
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 2. TS2669 / TS2670: `declare global` context & `import.meta` module detection
// =============================================================================

@(test)
test_pb1_ts2669_ts2670_global_augmentation_context :: proc(t: ^testing.T) {
	// Negative: `declare global` in a script file.
	{
		res := _pb1_check_single(`
			declare global {
				interface MyGlobal { x: number; }
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT), "declare global in script must error")
	}

	// Negative: `declare global` nested inside a namespace even in an external module.
	{
		res := _pb1_check_single(`
			namespace A {
				declare global {
					interface MyGlobal { x: number; }
				}
			}
			export {};
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT), "declare global inside namespace must error")
	}

	// Positive: `declare global` at top-level of an external module and `import.meta` module.
	{
		res := _pb1_check_single(`
			declare global {
				interface ImportMeta { customFlag?: boolean; }
			}
			if (import.meta.customFlag) {
				const ok: boolean = import.meta.customFlag;
				void ok;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 3. TS2661: `export { X }` can only export local module declarations
// =============================================================================

@(test)
test_pb1_ts2661_export_non_local_declaration :: proc(t: ^testing.T) {
	// Negative: exporting a global class declared in another `.d.ts` file.
	{
		files := [2]program.Memory_File{
			{path = "/app/a.d.ts", content = `declare class GlobalX { v: number; }`},
			{path = "/app/b.ts", content = `export { GlobalX };`},
		}
		roots := [2]string{"/app/a.d.ts", "/app/b.ts"}
		res := _pb1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_IMPORT_EXPORT), "export { GlobalX } must emit TS2661")
	}

	// Negative: exporting an outer declaration from inside `declare module "m"`.
	{
		res := _pb1_check_single(`
			declare namespace OuterNS { export interface Foo { a: number; } }
			declare module "m" {
				export { OuterNS };
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_IMPORT_EXPORT), "export { OuterNS } inside declare module must emit TS2661")
	}

	// Positive: exporting a local declaration succeeds.
	{
		res := _pb1_check_single(`
			class LocalX { v = 1; }
			export { LocalX };
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 4. TS2440 & TS2395: Import vs exported local conflicts & namespace export spaces
// =============================================================================

@(test)
test_pb1_ts2440_ts2395_import_and_namespace_merge_conflicts :: proc(t: ^testing.T) {
	// Negative (TS2440): `import { f }` conflicting with `export function f()`.
	{
		files := [2]program.Memory_File{
			{path = "/app/f1.ts", content = `export function f(): void {}`},
			{path = "/app/f2.ts", content = `import { f } from "./f1"; export function f(): void {}`},
		}
		roots := [2]string{"/app/f1.ts", "/app/f2.ts"}
		res := _pb1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_DUPLICATE_IDENTIFIER), "import conflicting with export function must error")
	}

	// Negative (TS2395): same namespace block with both `export var b2` and `var b2`.
	{
		res := _pb1_check_single(`
			namespace M {
				export var b2: number = 10;
				var b2: number;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_S_DUPLICATE_EXPORT), "same-block export var + var must emit TS2395")
	}

	// Positive: separate namespace blocks may shadow an exported var with a local var.
	{
		res := _pb1_check_single(`
			namespace M {
				export var x = 2;
			}
			namespace M {
				var x = 3;
				const y: number = x;
				void y;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 5. TS2384: Overload ambient agreement
// =============================================================================

@(test)
test_pb1_ts2384_overload_ambient_agreement :: proc(t: ^testing.T) {
	// Negative: ambient overload + non-ambient implementation.
	{
		res := _pb1_check_single(`
			declare function f(x: number): number;
			function f(x: number): number { return x; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), "mixed ambient/non-ambient function overloads must error")
	}

	// Positive: all non-ambient overloads with implementation.
	{
		res := _pb1_check_single(`
			function f(x: number): number;
			function f(x: string): string;
			function f(x: number | string): number | string { return x; }
			const n: number = f(1);
			void n;
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 6. TS2307 / TS2664 / TS2666 / TS2667: Augmentations & empty module specifier
// =============================================================================

@(test)
test_pb1_ts2307_ts2664_ts2666_ts2667_augmentation_and_empty_spec :: proc(t: ^testing.T) {
	// Negative: `declare module "ext"` inside an external `.ts` module does not register a new ambient module.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		opts.module_resolution = .Node10
		res := _pb1_check_single(`
			class D {}
			export = D;
			declare module "ext" {
				export class C {}
			}
			import ext = require("ext");
			void ext;
		`, "/app/a.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_CANNOT_FIND_MODULE), "unresolved declare module in external .ts must not register ambient module")
	}

	// Negative: empty module specifier `import * as A from ""`.
	{
		res := _pb1_check_single(`import * as A from ""; void A;`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_CANNOT_FIND_MODULE), "empty module specifier must emit TS2307")
	}

	// Negative: `import` inside an applied module augmentation (TS2667).
	{
		files := [3]program.Memory_File{
			{path = "/app/f1.ts", content = `export class A {}`},
			{path = "/app/f2.ts", content = `export class B {}`},
			{path = "/app/f3.ts", content = `
				import { A } from "./f1";
				declare module "./f1" {
					import { B } from "./f2";
					interface A { b(): B; }
				}
				void A;
			`},
		}
		roots := [3]string{"/app/f1.ts", "/app/f2.ts", "/app/f3.ts"}
		res := _pb1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT), "import inside module augmentation must emit TS2667")
	}
}

// =============================================================================
// 7. TS2304: Scope visibility (`default`, statics, enum members, fn param/body scope)
// =============================================================================

@(test)
test_pb1_ts2304_scope_visibility_rules :: proc(t: ^testing.T) {
	// Negative: `typeof default` cannot see `export default`.
	{
		res := _pb1_check_single(`
			export default function () { return true; }
			export type X = typeof default;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_CANNOT_FIND_NAME), "default export must not be visible in local scope")
	}

	// Negative: class static member is not in scope inside merged namespace.
	{
		res := _pb1_check_single(`
			class Clod { static x = 10; }
			namespace Clod { var p = x; void p; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_CANNOT_FIND_NAME), "class static must not be in scope in clodule")
	}

	// Negative: enum member is not in scope inside merged namespace, and namespace export is not in scope inside merged enum.
	{
		res1 := _pb1_check_single(`
			enum Foo { b }
			namespace Foo { export var x = b; }
		`)
		defer check_memory_result_destroy(&res1)
		testing.expect(t, _pb1_has_code(&res1, diag.DIAG_T_CANNOT_FIND_NAME), "enum member must not be in scope in merged namespace")

		res2 := _pb1_check_single(`
			namespace x { export let y = 123; }
			enum x { z = y }
		`)
		defer check_memory_result_destroy(&res2)
		testing.expect(t, _pb1_has_code(&res2, diag.DIAG_T_CANNOT_FIND_NAME), "namespace export must not be in scope in merged enum")
	}

	// Negative: function body locals are not visible in parameter initializers or return type annotations.
	{
		res1 := _pb1_check_single(`
			export function bar(fn = () => foo) {
				let foo = "in";
				return fn;
			}
		`)
		defer check_memory_result_destroy(&res1)
		testing.expect(t, _pb1_has_code(&res1, diag.DIAG_T_CANNOT_FIND_NAME), "body let must not be visible in param initializer")

		res2 := _pb1_check_single(`
			function bar(): typeof b {
				var b = 1;
				return b;
			}
			void bar;
		`)
		defer check_memory_result_destroy(&res2)
		testing.expect(t, _pb1_has_code(&res2, diag.DIAG_T_CANNOT_FIND_NAME), "body var must not be visible in return type annotation")
	}

	// Positive: parameter IS visible in return type annotation and subsequent param initializer.
	{
		res := _pb1_check_single(`
			export function ok(a: number, b = a): typeof a {
				return b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 8. TS2397, TS2303, TS2436, TS1280: Global conflicts, circular alias, relative ambient, isolatedModules
// =============================================================================

@(test)
test_pb1_ts2397_ts2303_ts2436_ts1280_module_validation :: proc(t: ^testing.T) {
	// TS2397: script `namespace globalThis` and `var undefined`.
	{
		res := _pb1_check_single(`
			namespace globalThis { export const x = 1; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_DUPLICATE_IDENTIFIER), "script namespace globalThis must emit TS2397")
	}

	// TS2303: circular `import self = require("./c"); export = self;`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		opts.module_resolution = .Node10
		files := [1]program.Memory_File{
			{path = "/app/c.ts", content = `import self = require("./c"); export = self;`},
		}
		roots := [1]string{"/app/c.ts"}
		res := _pb1_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_CIRCULAR_TYPE), "circular export= alias must emit TS2303")
	}

	// TS2436: relative ambient module in script errors; URI scheme `b:block` succeeds.
	{
		res_bad := _pb1_check_single(`declare module "./rel" { var x: string; }`)
		defer check_memory_result_destroy(&res_bad)
		testing.expect(t, _pb1_has_code(&res_bad, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT), "relative ambient module in script must emit TS2436")

		res_ok := _pb1_check_single(`declare module "b:block" { export const x: number; }`)
		defer check_memory_result_destroy(&res_ok)
		_pb1_expect_no_errors(t, &res_ok)
	}

	// TS1280: instantiated namespace in script under `isolatedModules`.
	{
		opts := tsconfig.default_compiler_options()
		opts.isolated_modules = true
		res_bad := _pb1_check_single(`namespace Inst { export const x = 1; }`, "/app/s.ts", &opts)
		defer check_memory_result_destroy(&res_bad)
		testing.expect(t, _pb1_has_code(&res_bad, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT), "script instantiated namespace under isolatedModules must error")

		res_ok := _pb1_check_single(`namespace Uninst { export type T = number; }`, "/app/u.ts", &opts)
		defer check_memory_result_destroy(&res_ok)
		_pb1_expect_no_errors(t, &res_ok)
	}
}

// =============================================================================
// 9. Synthetic default imports, `esModuleInterop`, and NodeNext CJS interop
// =============================================================================

@(test)
test_pb1_synthetic_default_and_nodenext_cjs_interop :: proc(t: ^testing.T) {
	// `import { default as Foo } from "./b"` under `allowSyntheticDefaultImports: true`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		opts.module_resolution = .Node10
		opts.allow_synthetic_default_imports = true
		files := [2]program.Memory_File{
			{path = "/app/b.d.ts", content = `export function foo(): number; export function bar(): string;`},
			{path = "/app/a.ts", content = `import { default as Foo } from "./b"; const x: number = Foo.foo(); const y: string = Foo.bar(); void x; void y;`},
		}
		roots := [2]string{"/app/b.d.ts", "/app/a.ts"}
		res := _pb1_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}

	// `import * as foo from "./foo"; foo.default;` + `import * as mod from "./mod"; mod.a; mod.b;` under `esModuleInterop`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		opts.module_resolution = .Node10
		opts.es_module_interop = true
		opts.allow_synthetic_default_imports = true
		files := [3]program.Memory_File{
			{path = "/app/foo.d.ts", content = `declare function foo(): void; declare namespace foo {} export = foo;`},
			{path = "/app/mod.d.ts", content = `
				export = modObj;
				declare const modObj: modObj.A & modObj.B;
				declare namespace modObj {
					interface A { a: string; }
					interface B { b: number; }
				}
			`},
			{path = "/app/index.ts", content = `
				import * as foo from "./foo";
				import * as mod from "./mod";
				foo.default();
				const s: string = mod.a;
				const n: number = mod.b;
				void s; void n;
			`},
		}
		roots := [3]string{"/app/foo.d.ts", "/app/mod.d.ts", "/app/index.ts"}
		res := _pb1_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}

	// NodeNext ESM (`.mts`) importing CJS (`.cts`) with `export default 'string'` + `export const a = 1`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .NodeNext
		opts.module_resolution = .NodeNext
		opts.es_module_interop = true
		opts.allow_synthetic_default_imports = true
		files := [2]program.Memory_File{
			{path = "/app/a.cts", content = `export const a: number = 1; export default "string";`},
			{path = "/app/foo.mts", content = `
				import d, { a } from "./a.cjs";
				import * as ns from "./a.cjs";
				const x: number = d.a + a + ns.default.a;
				void x;
			`},
		}
		roots := [2]string{"/app/a.cts", "/app/foo.mts"}
		res := _pb1_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 10. Entity-name `export default A.B` / `export = A.B` & `export = class {}`
// =============================================================================

@(test)
test_pb1_entity_export_default_and_export_equals_class_expr :: proc(t: ^testing.T) {
	opts := tsconfig.default_compiler_options()
	opts.module = .CommonJS
	opts.module_resolution = .Node10
	files := [5]program.Memory_File{
		{path = "/app/cls.ts", content = `export = class { chunk = 1; };`},
		{path = "/app/prop_def.ts", content = `
			class C { static B: number = 1; }
			namespace C { export interface B { c: number; } }
			export default C.B;
		`},
		{path = "/app/prop_eq.ts", content = `
			namespace A {
				export class B { constructor(public b: number) {} }
				export namespace B { export const b: number = 0; }
			}
			export = A.B;
		`},
		{path = "/app/comp.ts", content = `
			interface MyFn { msg: string; }
			export const MyFn = (p: MyFn): string => p.msg;
			export default MyFn;
		`},
		{path = "/app/use.ts", content = `
			import Chunk = require("./cls");
			import BDef from "./prop_def";
			import BEq = require("./prop_eq");
			import MyFn from "./comp";
			declare var c: Chunk;
			const n1: number = c.chunk;
			const x: BDef = { c: BDef };
			const b: BEq = new BEq(BEq.b);
			const s: string = MyFn({ msg: "hi" });
			void n1; void x; void b; void s;
		`},
	}
	roots := [5]string{"/app/cls.ts", "/app/prop_def.ts", "/app/prop_eq.ts", "/app/comp.ts", "/app/use.ts"}
	res := _pb1_check_multi(files[:], roots[:], &opts)
	defer check_memory_result_destroy(&res)
	_pb1_expect_no_errors(t, &res)
}

// =============================================================================
// 11. `export =` augmentation, re-export augmentation, and value-over-type augmentation
// =============================================================================

@(test)
test_pb1_augment_export_equals_and_reexport_merge :: proc(t: ^testing.T) {
	// Augmenting `export = foo` (fn+namespace) works for both `require` and `import *`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		opts.module_resolution = .Node10
		files := [3]program.Memory_File{
			{path = "/app/file1.ts", content = `
				function foo() {}
				namespace foo { export var v = 1; }
				export = foo;
			`},
			{path = "/app/file2.ts", content = `
				import x = require("./file1");
				x.b = 1;
				declare module "./file1" {
					interface A { a: string; }
					let b: number;
				}
			`},
			{path = "/app/file3.ts", content = `
				import * as x from "./file1";
				import "./file2";
				const a: x.A = { a: "ok" };
				const b: number = x.b;
				void a; void b;
			`},
		}
		roots := [3]string{"/app/file1.ts", "/app/file2.ts", "/app/file3.ts"}
		res := _pb1_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}

	// Augmenting a `export *` re-exported interface and self-referencing it inside the augmentation.
	{
		files := [3]program.Memory_File{
			{path = "/app/file.ts", content = `export interface Foo { x: number; }`},
			{path = "/app/reexport.ts", content = `export * from "./file";`},
			{path = "/app/augment.ts", content = `
				import * as ns from "./reexport";
				declare module "./reexport" {
					export interface Foo { self: Foo; }
				}
				declare const f: ns.Foo;
				const n: number = f.self.x;
				void n;
			`},
		}
		roots := [3]string{"/app/file.ts", "/app/reexport.ts", "/app/augment.ts"}
		res := _pb1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}

	// Augmenting a `export type { Row }` re-export slot with a runtime value `const Row`.
	{
		files := [4]program.Memory_File{
			{path = "/app/common.d.ts", content = `export declare function Row(): void;`},
			{path = "/app/index.d.ts", content = `export type { Row } from "./common";`},
			{path = "/app/a.d.ts", content = `import "./index"; declare module "./index" { const Row: () => void; }`},
			{path = "/app/main.ts", content = `import { Row } from "./index"; Row();`},
		}
		roots := [4]string{"/app/common.d.ts", "/app/index.d.ts", "/app/a.d.ts", "/app/main.ts"}
		res := _pb1_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 12. Class+Function merging, clodule heritage self-ref, recursive static method, & namespace/type shadowing
// =============================================================================

@(test)
test_pb1_class_function_clodule_and_type_namespace_resolution :: proc(t: ^testing.T) {
	res := _pb1_check_single(`
		declare function Foo(x: number): Foo.Inst;
		declare class Foo { constructor(x: string); }
		declare namespace Foo { export type Inst = number; }
		const a: Foo = new Foo("");
		const b: number = Foo(12);

		class ServiceBase<T> { field!: T; }
		class Service extends ServiceBase<typeof Service.Base> {}
		namespace Service { export const Base = { name: "1", value: 5 }; }

		class Rec { static g(t: typeof Rec.g): void { void t; } }

		namespace OuterC { export interface type { v: number; } }
		const clsExpr = class OuterC { prop!: OuterC.type; };

		namespace A {
			export interface B { name: string; }
			namespace B {
				export function createB(): B { return { name: "ok" }; }
			}
		}
		const ab: A.B = { name: "hi" };
		void a; void b; void Service; void Rec; void clsExpr; void ab;
	`)
	defer check_memory_result_destroy(&res)
	_pb1_expect_no_errors(t, &res)
}

// =============================================================================
// 13. Self-referential functions, nested namespace init, & const enums
// =============================================================================

@(test)
test_pb1_self_referential_functions_and_const_enums :: proc(t: ^testing.T) {
	// Positive: self-referential generic functions, fundule, nested namespace, and const enums.
	{
		res := _pb1_check_single(`
			declare function foo<T>(t: T): typeof foo<T>;
			const f1 = foo("");

			function point(x: number, y: number) { return { x, y }; }
			namespace point { export const origin = point(0, 0); }

			function fn() { return fn.n; }
			namespace fn { export const n = 1; }

			namespace X.Y.base { export function f() {} }
			namespace X.Y.base.Z { export const f = X.Y.base.f; }

			const enum Enum1 { A0 = 100 }
			const enum Enum1 {
				A,
				B,
				V = 10 | A,
				W = Enum1.V,
				W1 = Enum1["A0"],
				W2 = Enum1[` + "`V`" + `],
			}
			namespace N1.N2 { export const enum E { V1 = 10, V2 = N1.N2.E.V1 | 100 } }
			import AliasN2 = N1.N2;
			const ev: AliasN2.E = AliasN2.E.V2;
			void f1; void point.origin; void fn(); void X.Y.base.Z.f; void Enum1.W2; void ev;
		`)
		defer check_memory_result_destroy(&res)
		_pb1_expect_no_errors(t, &res)
	}

	// Negative: forward/self reference in enum initializer must error.
	{
		res := _pb1_check_single(`
			enum Bad {
				A = A,
				B = Bad.C,
				C = 1,
			}
			void Bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb1_has_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), "self/forward enum member ref must error")
	}
}
