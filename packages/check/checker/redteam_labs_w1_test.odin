package checker

import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file", require_results)
_w1_check :: proc(t: ^testing.T, src: string, cfg: program.Load_Config = {}) -> Check_Memory_Result {
	use_cfg := cfg
	if use_cfg.options.present == {} && !use_cfg.use_builtin_prelude && len(use_cfg.base_dir) == 0 {
		use_cfg = program.default_load_config()
	}
	files := [1]program.Memory_File{{path = "/w1.ts", content = src}}
	roots := [1]string{"/w1.ts"}
	res := check_memory_files(files[:], roots[:], use_cfg)
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed")
	return res
}

@(private = "file")
_w1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "", loc := #caller_location) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag: code=%v tag=%s exp=%q got=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, !res.has_errors, "[%s] expected 0 errors, got %d", label, len(res.diags.items), loc = loc)
}

@(private = "file")
_w1_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "", loc := #caller_location) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	for d in res.diags.items {
		log.errorf("[%s] got diag: code=%v tag=%s exp=%q got=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
	}
	testing.expectf(t, false, "[%s] expected diag code %v, got %d diags", label, code, len(res.diags.items), loc = loc)
}

// =============================================================================
// Bug 1 (P1): Contextual typing for `new Set([...])` and lazy `() => new Set()`
// =============================================================================

@(test)
test_w1_bug1_set_contextual_typing_and_lazy_init :: proc(t: ^testing.T) {
	// Include realistic ES2015 Iterable + Collection SetConstructor overloads.
	res := _w1_check(t, `
		interface MyIter<T> {
			[Symbol.iterator](): { next(): { done: false; value: T } | { done: true; value: undefined } };
		}
		interface MyReadonlySet<T> extends MyIter<T> {
			readonly size: number;
			has(value: T): boolean;
			forEach(cb: (value: T, value2: T, set: MyReadonlySet<T>) => void): void;
		}
		interface MySet<T> extends MyIter<T> {
			readonly size: number;
			add(value: T): this;
			has(value: T): boolean;
			forEach(cb: (value: T, value2: T, set: MySet<T>) => void): void;
		}
		interface MySetConstructor {
			new <T>(iterable?: MyIter<T> | null): MySet<T>;
			new <T = any>(values?: readonly T[] | null): MySet<T>;
		}
		declare var MySet: MySetConstructor;

		type Role = "admin" | "viewer";

		export const s1: MySet<Role> = new MySet(["admin", "viewer"]);
		export const s2: MyReadonlySet<Role> = new MySet(["admin", "viewer"]);
		export const s3: Set<Role> = new Set(["admin", "viewer"]);
		export const s4: ReadonlySet<Role> = new Set(["admin", "viewer"]);

		function useState<T>(init: T | (() => T)): T {
			return typeof init === "function" ? (init as () => T)() : init;
		}
		export const l1 = useState<MySet<string>>(() => new MySet());
		export const l2 = useState<MyReadonlySet<string>>(() => new MySet());
		export const l3 = useState<Set<string>>(() => new Set());
		export const l4 = useState<ReadonlySet<string>>(() => new Set());
	`)
	defer check_memory_result_destroy(&res)
	_w1_expect_ok(t, &res, "set_contextual_and_lazy")

	// Negative: invalid literal element still fails contextual Set<Role>.
	bad := _w1_check(t, `
		type Role = "admin" | "viewer";
		export const badSet: Set<Role> = new Set(["admin", "guest"]);
	`)
	defer check_memory_result_destroy(&bad)
	_w1_expect_code(t, &bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "set_bad_role")
}

// =============================================================================
// Bug 2 (P1): Excess property check on discriminated unions (plain TS & JSX)
// =============================================================================

@(test)
test_w1_bug2_discriminated_union_excess_property :: proc(t: ^testing.T) {
	// Plain TS discriminated union: rejects excess prop from OTHER union member.
	{
		bad := _w1_check(t, `
			type Action =
				| { variant: "button"; onClick?: () => void }
				| { variant: "link"; href: string };
			export const badObj: Action = { variant: "button", href: "/illegal" };
		`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_EXCESS_PROPERTY, "ts_disc_union_excess")
	}

	// Non-discriminated union still allows overlapping keys from union constituents (matching tsgo),
	// while rejecting unknown keys.
	{
		ok_res := _w1_check(t, `
			type U = { a: number } | { b: string };
			export const u1: U = { a: 1, b: "hi" };
			type D3 = { kind: "a"; x: number } | { kind: "a"; y: string } | { kind: "b"; z: boolean };
			export const d3a: D3 = { kind: "a", x: 1, y: "ok" };
		`)
		defer check_memory_result_destroy(&ok_res)
		_w1_expect_ok(t, &ok_res, "non_disc_and_multi_match_ok")

		bad_d3 := _w1_check(t, `
			type D3 = { kind: "a"; x: number } | { kind: "a"; y: string } | { kind: "b"; z: boolean };
			export const d3b: D3 = { kind: "a", x: 1, z: true };
		`)
		defer check_memory_result_destroy(&bad_d3)
		_w1_expect_code(t, &bad_d3, diag.DIAG_T_EXCESS_PROPERTY, "d3_excess_z")
	}

	// JSX discriminated union component props: rejects link-only `href` on `variant="button"`.
	{
		cfg := program.default_load_config()
		cfg.options.jsx = .Preserve
		cfg.options.present += {.Jsx}
		files := [2]program.Memory_File{
			{
				path = "/app/jsx.d.ts",
				content = `
					declare namespace JSX {
						interface Element { __el: true; }
						interface IntrinsicAttributes { key?: string | number; }
						interface IntrinsicElements { button: { children?: any }; }
					}
				`,
			},
			{
				path = "/app/main.tsx",
				content = `
					type ButtonProps =
						| { variant: "button"; onClick?: () => void; children?: string }
						| { variant: "link"; href: string; children?: string };
					function Button(props: ButtonProps): JSX.Element {
						return <button>{props.children}</button>;
					}
					export const okBtn = <Button variant="button">Click</Button>;
					export const okLink = <Button variant="link" href="/go">Go</Button>;
					export const badBtn = <Button variant="button" href="/illegal">Bad</Button>;
				`,
			},
		}
		res := check_memory_files(files[:], []string{"/app/jsx.d.ts", "/app/main.tsx"}, cfg)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY, "jsx_disc_union_excess")
		testing.expect_value(t, len(res.diags.items), 1)
	}
}

// =============================================================================
// Bug 3 (P1): Object destructuring default `= null` on optional nullable prop
// =============================================================================

@(test)
test_w1_bug3_destructuring_default_null_on_nullable :: proc(t: ^testing.T) {
	// Valid: `task?: { id: string } | null` strips ONLY `undefined`, leaving `{ id: string } | null`.
	{
		res := _w1_check(t, `
			interface Props {
				task?: { id: string } | null;
			}
			export function f(p: Props): { id: string } | null {
				let { task = null }: Props = p;
				return task;
			}
			export function g(p: Props): { id: string } | null {
				let task: { id: string } | null;
				({ task = null } = p);
				return task;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "destructure_default_null_ok")
	}

	// Negative: non-nullable optional prop `task?: { id: string }` MUST still reject `= null`.
	{
		bad := _w1_check(t, `
			interface Props {
				task?: { id: string };
			}
			export function f(p: Props) {
				let { task = null }: Props = p;
				return task;
			}
		`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "destructure_default_null_non_nullable")
	}
}

// =============================================================================
// Bug 4 (P1): `let x = CONST_LITERAL` widening fresh literal from `const`
// =============================================================================

@(test)
test_w1_bug4_const_fresh_literal_widening :: proc(t: ^testing.T) {
	// Unannotated `const` preserves fresh literal so `let`, arrays, and objects widen to base primitive.
	{
		res := _w1_check(t, `
			const FNV_OFFSET_BASIS = 0x811c9dc5;
			export function hashIt(): number {
				let hash = FNV_OFFSET_BASIS;
				hash = hash + 1;
				return hash;
			}
			const TAG = "alpha";
			let tagVar = TAG;
			tagVar = "beta";
			const arr = [FNV_OFFSET_BASIS];
			arr.push(42);
			const obj = { k: TAG };
			obj.k = "gamma";
			// Still assignable to exact literal type when read directly:
			const exact: "alpha" = TAG;
			void [tagVar, arr, obj, exact];
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "const_fresh_literal_widen_ok")
	}

	// Annotated `const C: 123 = 123` and `const C = 123 as const` are NON-fresh and MUST NOT widen!
	{
		bad1 := _w1_check(t, `
			const C: 123 = 123;
			let x = C;
			x = 456;
		`)
		defer check_memory_result_destroy(&bad1)
		_w1_expect_code(t, &bad1, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "annotated_const_no_widen")

		bad2 := _w1_check(t, `
			const C = 123 as const;
			let x = C;
			x = 456;
		`)
		defer check_memory_result_destroy(&bad2)
		_w1_expect_code(t, &bad2, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "as_const_no_widen")
	}
}

// =============================================================================
// Bug 5 (P1): Recursive discriminated union of generic interfaces (no T3157 FP)
// =============================================================================

@(test)
test_w1_bug5_recursive_schema_union_no_circular_fp :: proc(t: ^testing.T) {
	{
		res := _w1_check(t, `
			export interface StringSchema { readonly kind: "string"; }
			export interface ArraySchema<Item extends SchemaNode> { readonly kind: "array"; readonly item: Item; }
			export interface ObjectSchema<Shape extends Record<string, SchemaNode>> { readonly kind: "object"; readonly shape: Shape; }
			export interface OptionalSchema<Inner extends SchemaNode> { readonly kind: "optional"; readonly inner: Inner; }
			export type SchemaNode =
				| StringSchema
				| ArraySchema<SchemaNode>
				| ObjectSchema<Record<string, SchemaNode>>
				| OptionalSchema<SchemaNode>;

			export function objectOf<const Shape extends Record<string, SchemaNode>>(shape: Shape): ObjectSchema<Shape> {
				return { kind: "object", shape };
			}
			export function optionalOf<Inner extends SchemaNode>(inner: Inner): OptionalSchema<Inner> {
				return { kind: "optional", inner };
			}
			export const BUILTIN = {
				w: objectOf({ a: { kind: "string" }, b: optionalOf({ kind: "string" }) }),
			} as const satisfies Record<string, SchemaNode>;
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "recursive_schema_union_ok")
	}

	// Negative: true direct circular type alias MUST still emit T3157!
	{
		bad := _w1_check(t, `export type A = A | string;`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_CIRCULAR_TYPE, "true_circular_alias")
	}
}

// =============================================================================
// Bug 6 (P1): Default type parameters on generic recursive interfaces (no T3143)
// =============================================================================

@(test)
test_w1_bug6_default_type_param_recursive_interface :: proc(t: ^testing.T) {
	{
		res := _w1_check(t, `
			export interface Box<T = string> {
				readonly value: T;
			}
			export interface RecBox<T extends Node = Node> {
				readonly child: T;
			}
			export type Node = { readonly kind: "leaf" } | RecBox;
			export const b: Box = { value: "ok" };
			export const n: Node = { child: { kind: "leaf" } };
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "default_tparam_rec_interface")
	}

	// Also test reverse declaration order (type alias before interface).
	{
		res := _w1_check(t, `
			export type Node = { readonly kind: "leaf" } | RecBox;
			export interface RecBox<T extends Node = Node> {
				readonly child: T;
			}
			export const n: Node = { child: { kind: "leaf" } };
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "default_tparam_rec_interface_reverse")
	}
}

// =============================================================================
// Bug 7 (P1): `allowSyntheticDefaultImports` on named-only ambient & .d.ts modules
// =============================================================================

@(test)
test_w1_bug7_synthetic_default_imports_and_assert_narrowing :: proc(t: ^testing.T) {
	files := [3]program.Memory_File{
		{
			path = "/proj/builtins.d.ts",
			content = `
				declare module "node:assert/strict" {
					export function ok(value: unknown, message?: string): asserts value;
					export function equal<T>(actual: unknown, expected: T, message?: string): asserts actual is T;
				}
			`,
		},
		{
			path = "/proj/esm_named.ts",
			content = `export function helper(): number { return 1; }`,
		},
		{
			path = "/proj/main.ts",
			content = `
				import assert from "node:assert/strict";
				export function checkAssert(x: string | null, y: unknown): string {
					assert.ok(x);
					assert.equal(y, 1);
					const n: number = y;
					void n;
					return x;
				}
			`,
		},
	}

	// With moduleResolution: "bundler" (implies allowSyntheticDefaultImports: true): 0 errors + narrowing!
	{
		cfg := program.default_load_config()
		cfg.options.module = .ESNext
		cfg.options.module_resolution = .Bundler
		cfg.options.present += {.Module, .Module_Resolution}
		tsconfig.finalize_compiler_options(&cfg.options)
		res := check_memory_files(files[:], []string{"/proj/builtins.d.ts", "/proj/main.ts"}, cfg)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "synthetic_default_ambient_assert")
	}

	// Negative: default import from a named-only local `.ts` ES module MUST still fail!
	{
		bad_files := [2]program.Memory_File{
			files[1],
			{
				path = "/proj/bad_esm.ts",
				content = `import helper from "./esm_named"; void helper;`,
			},
		}
		cfg := program.default_load_config()
		cfg.options.module = .ESNext
		cfg.options.module_resolution = .Bundler
		cfg.options.present += {.Module, .Module_Resolution}
		tsconfig.finalize_compiler_options(&cfg.options)
		res := check_memory_files(bad_files[:], []string{"/proj/bad_esm.ts"}, cfg)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_MODULE_NO_EXPORT, "esm_named_only_still_errors")
	}
}

// =============================================================================
// Bug 8 (P1): Contextual generic type propagation across nested generic calls
// =============================================================================

@(test)
test_w1_bug8_nested_generic_contextual_propagation :: proc(t: ^testing.T) {
	{
		res := _w1_check(t, `
			interface FieldFilter<T extends object, K extends keyof T = keyof T> {
				readonly kind: "field";
				readonly field: K;
				readonly value: T[K];
			}
			interface NotFilter<T extends object> {
				readonly kind: "not";
				readonly clause: FilterExpr<T>;
			}
			interface AndFilter<T extends object> {
				readonly kind: "and";
				readonly clauses: readonly FilterExpr<T>[];
			}
			type FilterExpr<T extends object> = FieldFilter<T> | NotFilter<T> | AndFilter<T>;

			function fieldFilter<T extends object, K extends keyof T>(field: K, value: T[K]): FieldFilter<T, K> {
				return { kind: "field", field, value };
			}
			function notFilter<T extends object>(clause: FilterExpr<T>): NotFilter<T> {
				return { kind: "not", clause };
			}
			function andFilter<T extends object>(...clauses: readonly FilterExpr<T>[]): AndFilter<T> {
				return { kind: "and", clauses };
			}

			interface Row { readonly id: string; readonly count: number; }
			export const q = andFilter<Row>(notFilter(fieldFilter("id", "u1")));
			export const q2 = andFilter<Row>(notFilter(notFilter(fieldFilter("count", 42))));
		`)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "nested_generic_context_ok")
	}

	// Negative: invalid key or mismatched value type inside nested call still errors!
	{
		bad := _w1_check(t, `
			interface FieldFilter<T extends object, K extends keyof T = keyof T> {
				readonly kind: "field";
				readonly field: K;
				readonly value: T[K];
			}
			interface NotFilter<T extends object> {
				readonly kind: "not";
				readonly clause: FilterExpr<T>;
			}
			type FilterExpr<T extends object> = FieldFilter<T> | NotFilter<T>;
			function fieldFilter<T extends object, K extends keyof T>(field: K, value: T[K]): FieldFilter<T, K> {
				return { kind: "field", field, value };
			}
			function notFilter<T extends object>(clause: FilterExpr<T>): NotFilter<T> {
				return { kind: "not", clause };
			}
			function accept<T extends object>(clause: FilterExpr<T>): FilterExpr<T> { return clause; }
			interface Row { readonly id: string; }
			export const bad = accept<Row>(notFilter(fieldFilter("id", 123)));
		`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "nested_generic_bad_val")
	}
}

// =============================================================================
// Bug 9 (P1): TS2536 check on unconstrained generic indexed access `T[K]`
// =============================================================================

@(test)
test_w1_bug9_unconstrained_generic_indexed_access_ts2536 :: proc(t: ^testing.T) {
	{
		bad := _w1_check(t, `export type BadIndex<T, K> = T[K];`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_INVALID_INDEX, "bad_index_t_k")
	}

	{
		ok_res := _w1_check(t, `
			export type GoodIndex<T, K extends keyof T> = T[K];
			export type CondIndex<T, K> = K extends keyof T ? T[K] : never;
			export interface ArrConstraint<T extends readonly { _zod: number }[]> {
				item: T[number]["_zod"];
			}
			export type OmitSym<T> = { [K in keyof T as K extends symbol ? never : K]: T[K] };
			export type MappedIdx<T> = { [K in keyof OmitSym<T>]: T[K] };
			export class EnvBox<E extends { Bindings?: string }> {
				#dispatch(env: E["Bindings"]) {
					return env;
				}
				run(env: E["Bindings"]) {
					return this.#dispatch(env);
				}
			}
		`)
		defer check_memory_result_destroy(&ok_res)
		_w1_expect_ok(t, &ok_res, "good_and_cond_index")
	}
}

// =============================================================================
// Bug 10 (P1): `resolveJsonModule: true` structural typing of `.json` imports
// =============================================================================

@(test)
test_w1_bug10_resolve_json_module_structural_types :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.base_dir = "/proj"
	cfg.options.module = .ESNext
	cfg.options.module_resolution = .Bundler
	cfg.options.resolve_json_module = true
	cfg.options.present += {.Module, .Module_Resolution, .Resolve_Json_Module}
	tsconfig.finalize_compiler_options(&cfg.options)

	json_file := program.Memory_File{
		path    = "/proj/data.json",
		content = `{"version": 2, "name": "demo", "tags": ["a", 1], "flag": true, "empty": null, "nested": {"x": 1}}`,
	}

	// Positive: structural default + named JSON imports type-check cleanly.
	{
		files := [2]program.Memory_File{
			json_file,
			{
				path = "/proj/ok.ts",
				content = `
					import data from "./data.json";
					import { version, name } from "./data.json";
					export const v: number = data.version;
					export const n: string = data.name;
					export const f: boolean = data.flag;
					export const e: null = data.empty;
					export const x: number = data.nested.x;
					export const tags: (string | number)[] = data.tags;
					export const nv: number = version;
					export const nn: string = name;
				`,
			},
		}
		res := check_memory_files(files[:], []string{"/proj/ok.ts"}, cfg)
		defer check_memory_result_destroy(&res)
		_w1_expect_ok(t, &res, "json_structural_ok")
	}

	// Negative: unknown property and wrong type on JSON import MUST be caught!
	{
		files := [2]program.Memory_File{
			json_file,
			{
				path = "/proj/bad.ts",
				content = `
					import data from "./data.json";
					export const missing = data.nonExistent;
					export const wrongType: string = data.version;
				`,
			},
		}
		res := check_memory_files(files[:], []string{"/proj/bad.ts"}, cfg)
		defer check_memory_result_destroy(&res)
		_w1_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST, "json_missing_prop")
		_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "json_wrong_type")
	}
}

// =============================================================================
// Bug 11 (P2): Clean symbol display in diagnostics (zero `\x00__sym#NN` leaks)
// =============================================================================

@(test)
test_w1_bug11_clean_unique_symbol_diagnostic_display :: proc(t: ^testing.T) {
	res := _w1_check(t, `
		declare const BRAND_A: unique symbol;
		declare const BRAND_B: unique symbol;
		type IdA = string & { readonly [BRAND_A]: true };
		type IdB = string & { readonly [BRAND_B]: true };
		export function bad(a: IdA): IdB {
			return a;
		}
	`)
	defer check_memory_result_destroy(&res)
	_w1_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "unique_sym_mismatch")

	saw_brand_b := false
	for d in res.diags.items {
		testing.expect(t, !strings.contains(d.expected, "\x00__sym#"), "expected must not leak \\x00__sym#")
		testing.expect(t, !strings.contains(d.found, "\x00__sym#"), "found must not leak \\x00__sym#")
		testing.expect(t, !strings.contains(d.hint, "\x00__sym#"), "hint must not leak \\x00__sym#")
		if strings.contains(d.expected, "[BRAND_B]") || strings.contains(d.hint, "[BRAND_B]") {
			saw_brand_b = true
		}
	}
	testing.expect(t, saw_brand_b, "diagnostic must display readable [BRAND_B] name")
}

// =============================================================================
// Bug 12 (P2): Do NOT intersect `JSX.IntrinsicAttributes` onto intrinsic elements
// =============================================================================

@(test)
test_w1_bug12_jsx_intrinsic_attributes_not_on_intrinsics :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.jsx = .React_JSX
	cfg.options.jsx_import_source = "my-rt"
	cfg.options.present += {.Jsx, .Jsx_Import_Source}
	files := [2]program.Memory_File{
		{
			path = "/app/node_modules/my-rt/jsx-runtime.d.ts",
			content = `
				export namespace JSX {
					export interface Element { __node: true; }
					export interface IntrinsicAttributes { key?: string | number; }
					export interface IntrinsicElements {
						div: { id?: string };
					}
				}
			`,
		},
		{
			path = "/app/main.tsx",
			content = `
				function Comp(props: { id?: string }) {
					return <div id={props.id} />;
				}
				export const okComp = <Comp id="x" key="k" />;
				export const badDiv = <div id="x" key="k" />;
			`,
		},
	}
	res := check_memory_files(files[:], []string{"/app/main.tsx"}, cfg)
	defer check_memory_result_destroy(&res)
	// Value component `<Comp key="k" />` MUST succeed; intrinsic `<div key="k" />` MUST fail!
	_w1_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY, "intrinsic_key_rejected")
	if len(res.diags.items) != 1 {
		for d in res.diags.items {
			log.errorf("[bug12] diag: code=%v tag=%s exp=%q got=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect_value(t, len(res.diags.items), 1)
}

// =============================================================================
// Bug 13 (P2): Readonly array/tuple passed to mutable `any[]` (`fn.apply`)
// =============================================================================

@(test)
test_w1_bug13_readonly_args_passed_to_fn_apply :: proc(t: ^testing.T) {
	// Readonly generic tuple `Args extends readonly unknown[]` MUST fail `fn.apply(this, args)`.
	{
		bad := _w1_check(t, `
			export function wrap<This, Args extends readonly unknown[], R>(
				fn: (this: This, ...args: Args) => R,
			): (this: This, ...args: Args) => R {
				return function (this: This, ...args: Args): R {
					return fn.apply(this, args);
				};
			}
		`)
		defer check_memory_result_destroy(&bad)
		_w1_expect_code(t, &bad, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "readonly_apply_args_rejected")
	}

	// Mutable generic tuple `Args extends unknown[]` MUST still succeed!
	{
		ok_res := _w1_check(t, `
			export function wrap<This, Args extends unknown[], R>(
				fn: (this: This, ...args: Args) => R,
			): (this: This, ...args: Args) => R {
				return function (this: This, ...args: Args): R {
					return fn.apply(this, args);
				};
			}
		`)
		defer check_memory_result_destroy(&ok_res)
		_w1_expect_ok(t, &ok_res, "mutable_apply_args_ok")
	}
}
