#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_pb2_check_single :: proc(
	src: string,
	path: string = "/app/pb2_test.ts",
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
_pb2_check_multi :: proc(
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
_pb2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_pb2_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("unexpected diag: code=%d tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found)
	}
	testing.expect_value(t, len(res.diags.items), 0)
}

// =============================================================================
// 1. Lexer U+0085 (NEL) single-line whitespace in TypeScript
// =============================================================================

@(test)
test_pb2_ts_next_line_whitespace :: proc(t: ^testing.T) {
	// Positive: U+0085 (NEL, UTF-8 \xc2\x85) is treated as single-line whitespace in TS.
	{
		res := _pb2_check_single("export const v =\u00850;\nexport function f(): number { return\u008542; }\n")
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: unrelated invalid Unicode character still emits L0001.
	{
		res := _pb2_check_single("export const v = \u0007 1;\n")
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_L_UNEXPECTED_CHAR), "invalid unicode char must emit L0001")
	}
}

// =============================================================================
// 2. Consecutive arrow functions (ASI) & single-stmt enum / definite assignment
// =============================================================================

@(test)
test_pb2_arrow_asi_single_stmt_enum_and_definite_prop :: proc(t: ^testing.T) {
	// Positive: consecutive arrow functions separated by newline trigger ASI instead of call parse.
	{
		res := _pb2_check_single(`
			() => {
				// comment
				return 0;
			}

			() => {
				/* multi-line */
				return 1;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Positive: `const enum` and `enum` are allowed in single-statement context.
	{
		res := _pb2_check_single(`
			if (true)
				const enum A { X = 1 }
			while (false)
				enum B { Y = 2 }
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: `interface` in single-statement context still emits P1025.
	{
		res := _pb2_check_single(`
			if (true)
				interface Bad {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_P_INVALID_DECL_CONTEXT), "interface in single-stmt must error")
	}

	// Negative: class property definite assignment `!` without type annotation emits T3014 (TS1264).
	{
		res := _pb2_check_single(`
			export class C {
				p!;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE), "p!; without type must emit TS1264")
	}

	// Positive: class property definite assignment `!` with type annotation passes.
	{
		res := _pb2_check_single(`
			export class C {
				p!: number;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 3. JSDoc type syntax disallowed in TS, `with` statement, & strict `arguments`
// =============================================================================

@(test)
test_pb2_jsdoc_types_with_stmt_and_strict_arguments :: proc(t: ^testing.T) {
	// Negative: JSDoc `?` / `string?` / `?string` type syntax in `.ts` emits T3603.
	{
		res := _pb2_check_single(`
			function foo<T>(x: T): T { return x; }
			export const a = foo<?>;
			export const b = foo<string?>;
			export const c = foo<?string>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_JSDOC_TYPE_SYNTAX), "JSDoc type syntax in .ts must error")
	}

	// Negative: `with` statement is disallowed in TypeScript (TS1101/TS2410).
	{
		opts := tsconfig.default_compiler_options()
		opts.strict = false
		opts.always_strict = false
		res := _pb2_check_single(`
			declare var x: any, y: any;
			function f() {
				with (x) { y; }
			}
		`, "/app/with_bad.ts", &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_S_STRICT_MODE_ASSIGN), "with statement must error in TS")
	}

	// Positive: `// @ts-ignore` suppresses `with` diagnostic.
	{
		res := _pb2_check_single(`
			declare var x: any;
			// @ts-ignore
			with (x) {}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: `arguments` parameter in non-ambient function/interface signature under strict mode (TS1100).
	{
		res := _pb2_check_single(`
			export type Fn = (i: number, ...arguments: any[]) => void;
			export interface I { (i: number, ...arguments: any[]): void; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_S_STRICT_MODE_ASSIGN), "arguments in non-ambient type signature must emit TS1100")
	}

	// Positive: ambient declaration signature may name a parameter `arguments`.
	{
		res := _pb2_check_single(`
			export declare function ok(arguments: number): void;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 4. Class+Function merge (TS2813/TS2814), Export =, & Default Export Merge
// =============================================================================

@(test)
test_pb2_class_fn_merge_export_eq_and_default_merge :: proc(t: ^testing.T) {
	// Negative: non-ambient class + function merge emits duplicate identifier (TS2813/TS2814).
	{
		res := _pb2_check_single(`
			class Foo {}
			function Foo() {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_DUPLICATE_IDENTIFIER), "non-ambient class + function merge must error")
	}

	// Positive: ambient `declare class` + `declare function` merge passes cleanly.
	{
		res := _pb2_check_single(`
			export declare function Bar(): void;
			export declare class Bar {}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Positive: `export =` coexists with `export interface` and ambient `export import` of a type.
	{
		res := _pb2_check_single(`
			declare module "m1" {
				export interface X { a: string; }
				interface Y { a: number; }
				export = Y;
			}
			declare module "m2" {
				namespace x {
					interface c {}
				}
				export import a = x.c;
				export = x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: `export =` still conflicts with exported value declarations (TS2309).
	{
		res := _pb2_check_single(`
			export const a = 1;
			export = a;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_EXPORT_ASSIGNMENT_CONFLICT), "export = with export const must emit T3611")
	}

	// Positive: `export default function` overloads + `export default interface` merge cleanly.
	{
		res := _pb2_check_single(`
			export default function foo(v: number): number;
			export default function foo(v: string): string;
			export default function foo(v: string | number): string | number { return v; }
			export default interface Foo { x: number; }
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: two value default exports still emit S2002.
	{
		res := _pb2_check_single(`
			export default function a() {}
			export default function b() {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_S_DUPLICATE_EXPORT), "two value default exports must emit S2002")
	}
}

// =============================================================================
// 5. Modules: CommonJS interop, .d.mts export=, globalThis, augment & export *
// =============================================================================

@(test)
test_pb2_modules_interop_globalthis_augment_and_star_conflict :: proc(t: ^testing.T) {
	// Positive: default import of CommonJS `export =` works with TS 6/7 default interop.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		files := [2]program.Memory_File{
			{path = "/app/a.ts", content = "const x = 10; export = x;\n"},
			{path = "/app/b.ts", content = "import def from './a'; export const y: number = def;\n"},
		}
		roots := [2]string{"/app/a.ts", "/app/b.ts"}
		res := _pb2_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: explicit `.d.mts` with `export =` does NOT synthesize default export (TS1192).
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .NodeNext
		opts.module_resolution = .NodeNext
		opts.allow_synthetic_default_imports = true
		files := [2]program.Memory_File{
			{path = "/app/other.d.mts", content = "declare function example(): 5; export = example;\n"},
			{path = "/app/main.mts", content = "import example from './other.mjs'; example();\n"},
		}
		roots := [1]string{"/app/main.mts"}
		res := _pb2_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_MODULE_NO_EXPORT), ".d.mts export = must not synthesize default")
	}

	// Positive: `import mod = globalThis;` resolves cleanly even under target ES2015.
	{
		opts := tsconfig.default_compiler_options()
		opts.target = .ES2015
		res := _pb2_check_single(`
			import mod = globalThis;
			export { mod as variable };
		`, "/app/gt.ts", &opts)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Positive: re-exported `export type { Row2 }` augmented by generic `type Row2<T>` resolves cleanly.
	{
		files := [4]program.Memory_File{
			{path = "/app/common.d.ts", content = "export interface Row2 {}\n"},
			{path = "/app/index.d.ts", content = "export type { Row2 } from './common';\n"},
			{path = "/app/a.d.ts", content = "import '.';\ndeclare module '.' { type Row2<T> = { v: T }; type C = { s: string }; }\n"},
			{path = "/app/main.ts", content = "import { Row2, C } from '.';\nexport const x: Row2<string> = { v: 'ok' };\nexport const y: C = { s: '' };\n"},
		}
		roots := [4]string{"/app/common.d.ts", "/app/index.d.ts", "/app/a.d.ts", "/app/main.ts"}
		res := _pb2_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Positive: `export namespace X { interface I {} }` merged with `export { Y as X }` preserves `X.I`.
	{
		res := _pb2_check_single(`
			declare module "m2" {
				export namespace X {
					interface I { v: number; }
				}
				function Y(): void;
				export { Y as X };
				function Z(): X.I;
			}
			declare module "m2" {
				function Z2(): X.I;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: eager `export *` ambiguity detection emits T3121 (TS2308) even without consumers.
	{
		files := [3]program.Memory_File{
			{path = "/app/b.ts", content = "export function __foo(): number { return 1; }\n"},
			{path = "/app/c.ts", content = "export function __foo(): string { return 'a'; }\n"},
			{path = "/app/index.ts", content = "export * from './b';\nexport * from './c';\n"},
		}
		roots := [3]string{"/app/b.ts", "/app/c.ts", "/app/index.ts"}
		res := _pb2_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_AMBIGUOUS_EXPORT_STAR), "conflicting export * must emit T3121")
	}
}

// =============================================================================
// 6. Clodules (TS2417 / TS2300), SymbolConstructor, Ambient Enum, & Module KW
// =============================================================================

@(test)
test_pb2_clodules_symbol_constructor_ambient_enum_and_program_checks :: proc(t: ^testing.T) {
	// Negative: incompatible clodule static override emits T3149 (TS2417).
	{
		res := _pb2_check_single(`
			class Shape { id = 0; }
			namespace Shape.Utils { export function convert(): Shape { return new Shape(); } }
			class Path extends Shape { name = ""; }
			namespace Path.Utils { export function convert2(): Path { return new Path(); } }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), "incompatible clodule static override must emit TS2417")
	}

	// Negative: merged namespace exporting `prototype` on a class emits T3118 (TS2300).
	{
		res := _pb2_check_single(`
			declare namespace M {
				var f: number;
				var prototype: any;
			}
			declare class M {}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_DUPLICATE_IDENTIFIER), "clodule prototype export must emit TS2300")
	}

	// Positive: `SymbolConstructor` allows merging `readonly symbol` with `readonly unique symbol`.
	{
		res := _pb2_check_single(`
			interface SymbolConstructor { readonly observer: symbol; }
			interface SymbolConstructor { readonly observer: unique symbol; }
			const x: symbol = Symbol.observer;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Negative: non-SymbolConstructor interface with `symbol` vs `unique symbol` still emits T3008.
	{
		res := _pb2_check_single(`
			interface MySym { readonly observer: symbol; }
			interface MySym { readonly observer: unique symbol; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_INVALID_INTERFACE), "non-SymbolConstructor symbol/unique symbol conflict must error")
	}

	// Negative: ambient enum with non-constant initializer emits T3607 (TS1066).
	{
		res := _pb2_check_single(`
			declare enum E2 { x = "foo".length }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_ENUM_MEMBER_INITIALIZER), "ambient enum non-constant init must emit TS1066")
	}

	// Negative: deprecated `module Foo {}` keyword emits T3010 (TS1540).
	{
		res := _pb2_check_single(`
			module DeprecatedNs { export const a = 1; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _pb2_has_code(&res, diag.DIAG_T_INVALID_NAMESPACE), "module keyword for namespace must emit TS1540")
	}

	// Negative: self-referencing triple-slash path emits TS1006 (T3105) & malformed reference emits TS1084 (T3011).
	{
		res1 := _pb2_check_single("/// <reference path=\"./self.ts\" />\nexport const a = 1;\n", "/app/self.ts")
		defer check_memory_result_destroy(&res1)
		testing.expect(t, _pb2_has_code(&res1, diag.DIAG_T_CIRCULAR_BASE), "self-referencing triple-slash path must emit TS1006")

		res2 := _pb2_check_single("/// <reference path=\"missing.ts />\nexport const a = 1;\n", "/app/bad_ref.ts")
		defer check_memory_result_destroy(&res2)
		testing.expect(t, _pb2_has_code(&res2, diag.DIAG_T_INVALID_IMPORT_EXPORT), "malformed triple-slash must emit TS1084")
	}

	// Positive: `// @ts-ignore` suppresses `program.cannot_find_module`.
	{
		res := _pb2_check_single(`
			// @ts-ignore
			import missing from "nonexistent-pkg";
			export const x = missing;
		`)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}

	// Positive: package self-reference through `outDir`/`declarationDir` resolves to source `.ts`.
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .NodeNext
		opts.module_resolution = .NodeNext
		opts.out_dir = "/pkg/dist"
		opts.declaration_dir = "/pkg/types"
		files := [3]program.Memory_File{
			{path = "/pkg/package.json", content = `{"name":"@this/pkg","type":"module","exports":{".":{"default":"./dist/index.js","types":"./types/index.d.ts"}}}`},
			{path = "/pkg/index.ts", content = "export function thing(): number { return 1; }\n"},
			{path = "/pkg/src/use.ts", content = "import * as me from '@this/pkg'; export const n: number = me.thing();\n"},
		}
		roots := [2]string{"/pkg/index.ts", "/pkg/src/use.ts"}
		res := _pb2_check_multi(files[:], roots[:], &opts)
		defer check_memory_result_destroy(&res)
		_pb2_expect_no_errors(t, &res)
	}
}
