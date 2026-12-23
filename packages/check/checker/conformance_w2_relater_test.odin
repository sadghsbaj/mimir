package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Local Test Helpers
// =============================================================================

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
_w2_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_w2_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = false
	opts.strict_null_checks = false
	opts.no_implicit_any = false
	opts.strict_function_types = false
	cfg.options = opts
	return cfg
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
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Targeted Multi-Hop Class Override Check (`_try_relate_via_base_type`)
// =============================================================================

@(test)
test_w2_multihop_class_override_transitivity_and_coinduction :: proc(t: ^testing.T) {
	// Valid 2-hop generic class hierarchy with coinductive self-returning override (Kysely pattern).
	{
		res := _w2_check(`
			class Kysely<DB> {
				selectFrom<K extends keyof DB>(t: K): DB[K] { return undefined as any; }
				withSelf(): Kysely<DB> { return this; }
				isTransaction(): boolean { return false; }
			}
			class Transaction<DB> extends Kysely<DB> {
				isTransaction(): boolean { return true; }
			}
			class ControlledTransaction<DB> extends Transaction<DB> {
				withSelf(): ControlledTransaction<DB> { return this; }
			}
			interface Schema { users: { id: number } }
			declare const ct: ControlledTransaction<Schema>;
			const k: Kysely<Schema> = ct;
			void k;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "kysely_coinductive_2hop")
	}

	// Non-transitive method override across 2 hops MUST fail (`derivedClassTransitivity3`).
	{
		res := _w2_check(`
			class C<T> { foo(x: T, y: T) {} }
			class D<T> extends C<T> { foo(x: T) {} }
			class E<T> extends D<T> { foo(x: T, y?: number) {} }
			declare var c: C<string>;
			declare var e: E<string>;
			c = e;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "derivedClassTransitivity3")
	}

	// Intermediate `any` property breaks transitivity (`derivedClassWithAny`).
	{
		res := _w2_check(`
			class C { x: number = 1; }
			class D extends C { x: any = 1; }
			class E extends D { x: string = ""; }
			declare var c: C;
			declare var e: E;
			c = e;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "derivedClassWithAny")
	}
}

// =============================================================================
// 2. Comparable Intersections, Optional Properties & `typeof undefined`
// =============================================================================

@(test)
test_w2_comparable_intersections_and_optional_properties :: proc(t: ^testing.T) {
	// Target intersection under `.Comparable` requires EVERY constituent (`equalityWithIntersectionTypes01`).
	{
		res := _w2_check(`
			interface I1 { p1: number; }
			interface I2 extends I1 { p2: number; }
			interface I3 { p3: number; }
			declare var y: I1 & I3;
			declare var z: I2;
			const eq = y === z;
			void eq;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR, "equalityWithIntersectionTypes01")
	}

	// Source intersection with instantiable constituent hoists constraints against primitive (`intersectionNarrowing`).
	{
		res := _w2_check(`
			function f5<T extends string | number>(x: T & number) {
				const t1 = x === "hello";
				void t1;
			}
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR, "intersectionNarrowing")
	}

	// Optional property comparability (`optionalProperties02`): `<Foo>{ a: undefined }` is valid.
	{
		res := _w2_check(`
			interface Foo {
				a?: string;
				b: string;
			}
			const x = <Foo>{ a: undefined };
			void x;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "optionalProperties02")
	}

	// `typeof undefined` widens to `any` under `!strictNullChecks`, stays `undefined` under `strictNullChecks`.
	{
		res := _w2_check(`
			var x: typeof undefined;
			x = 1;
			class Base { foo: typeof undefined; }
			class D1 extends Base { foo: string; }
			void x;
			void D1;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "typeof_undefined_non_strict")
	}
}

// =============================================================================
// 3. Computed Property Keys, Numeric Canonicalization & Forward Type Params
// =============================================================================

@(test)
test_w2_computed_keys_numeric_names_and_forward_tparams :: proc(t: ^testing.T) {
	// Entity-name computed key in type literal is allowed (`symbolProperty61` pattern).
	{
		res := _w2_check(`
			declare const Sym: { readonly obs: symbol };
			type Interop<T> = { [Sym.obs]: () => T };
			declare const x: Interop<number>;
			void x;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "symbolProperty61_entity_name")
	}

	// Nested object literal computed key in class referencing `this` (TS2465) and `super` (TS2466).
	{
		res := _w2_check(`
			class C {
				bar() { return 0; }
				[{ [this.bar()]: 1 }[0]]() {}
			}
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "computedPropertyNames23")
	}
	{
		res := _w2_check(`
			class Base { bar() { return 0; } }
			class C extends Base {
				[{ [super.bar()]: 1 }[0]]() {}
			}
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT, "computedPropertyNames26")
	}

	// Object literal computed key inside static method referencing class type param (TS2302).
	{
		res := _w2_check(`
			function foo<T>() { return ""; }
			class C<T> {
				static bar() {
					var obj = { [foo<T>()]() {} };
					return obj;
				}
			}
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM, "computedPropertyNames34")
	}

	// Exact integer numeric property canonicalization (`1` == `1.` == `1.0`) while preserving `1.1`.
	{
		res := _w2_check(`
			class S { 1: string = ""; 1.1: number = 0; }
			class T { 1.: string = ""; 1.1: number = 0; }
			interface U { 1.0: string; 1.1: number; }
			declare var s: S;
			declare var t: T;
			declare var u: U;
			s = t;
			t = s;
			s = u;
			const v1: number = s[1.1];
			void v1;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "numeric_prop_names")
	}

	// Forward-referenced type parameter constraint (`<T extends Record<K, number>, K extends string>`).
	{
		res := _w2_check(`
			type MyRecord<K extends string | number | symbol, V> = { [P in K]: V };
			function sum<T extends MyRecord<K, number>, K extends string>(v: T, k: K): number {
				return v[k];
			}
			void sum;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "forward_tparam_constraint")
	}
}

// =============================================================================
// 4. Generic Call Signatures, `infer extends` Validation & Covariant Supertype
// =============================================================================

@(test)
test_w2_generic_signatures_infer_extends_and_common_supertype :: proc(t: ^testing.T) {
	// Generic call signatures with structural parameter shapes (`assignmentCompatWithGenericCallSignatures`).
	{
		res := _w2_check(`
			declare var f: <S extends { p: string }[]>(x: S) => void;
			declare var g: <T extends { p: string }>(x: T[]) => void;
			f = g;
			g = f;
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "assignmentCompatWithGenericCallSignatures")
	}

	// Narrower source constraint must fail against wider target constraint (`templateLiteralTypes7`).
	{
		res := _w2_check(`
			interface NMap { 1: "A"; 2: "B"; 3: "C"; 4: "D"; }
			declare const g: <T extends 1 | 2 | 3>(x: ` + "`${T}`" + `) => NMap[T];
			type G1 = <T extends 1 | 2 | 3>(x: ` + "`${T}`" + `) => NMap[T];
			type G2 = <T extends 1 | 2 | 3 | 4>(x: ` + "`${T}`" + `) => NMap[T];
			type G3 = <T extends 1 | 2>(x: ` + "`${T}`" + `) => NMap[T];
			const g1: G1 = g;
			const g3: G3 = g;
			const g2: G2 = g;
			void g1; void g2; void g3;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "templateLiteralTypes7")
	}

	// Conflicting `infer U extends ...` constraints (TS2838) and sibling `infer V extends U`.
	{
		res := _w2_check(`
			type X1<T> = T extends { a: infer U extends string; b: infer U extends number } ? U : never;
			type X2<T> = T extends { a: infer U; b: infer V extends U } ? [U, V] : never;
			declare const x1: X1<{ a: string; b: number }>;
			declare const x2: X2<{ a: string; b: string }>;
			void x1; void x2;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM, "inferTypesWithExtends2")
	}

	// Covariant `getCommonSupertype` rejects unrelated candidates (`genericCallWithObjectLiteralArgs`),
	// while discriminated union inference skips disjoint branches (`discriminatedUnionInference`).
	{
		res := _w2_check(`
			function foo<T>(x: { bar: T; baz: T }) { return x; }
			var r = foo({ bar: 1, baz: "" });
			void r;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "genericCallWithObjectLiteralArgs")
	}
	{
		res := _w2_check(`
			type Item<T> = { kind: "a"; data: T } | { kind: "b"; data: T[] };
			declare function foo<T>(item: Item<T>): T;
			const x1: number = foo({ kind: "a", data: 42 });
			const x2: number = foo({ kind: "b", data: [1, 2] });
			void x1; void x2;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "discriminatedUnionInference")
	}
}

// =============================================================================
// 5. Mapped Types, String Mapping Narrowing & Anonymous Class Inference
// =============================================================================

@(test)
test_w2_mapped_types_string_mapping_and_class_expr_inference :: proc(t: ^testing.T) {
	// Homomorphic mapped type over array-constrained T constrains K to `number | `${number}`` (`numericStringLiteralTypes`).
	{
		res := _w2_check(`
			type T20<T extends number | ` + "`${number}`" + `> = T;
			type T21<T extends unknown[]> = { [K in keyof T]: T20<K> };
			declare const x: T21<[string, number]>;
			void x;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "numericStringLiteralTypes")
	}

	// Overlapping string enum keys in mapped type merge into a single union key (`mappedTypeOverlappingStringEnumKeys`).
	{
		res := _w2_check(`
			type MyExtract<T, U> = T extends U ? T : never;
			enum E1 { CAT = "cat", DOG = "dog" }
			enum E2 { CAT = "cat" }
			type All = E1 | E2;
			interface C1 { type: E1.CAT; a: string; }
			interface C2 { type: E2.CAT; b: string; }
			type Cats = C1 | C2;
			type CatMap = { [V in All]: MyExtract<Cats, { type: V }>[] };
			const m: CatMap = {
				cat: [{ type: E1.CAT, a: "" }, { type: E2.CAT, b: "" }],
				dog: [] as never[],
			};
			void m;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "mappedTypeOverlappingStringEnumKeys")
	}

	// Deferred mapped type indexed access target (`isomorphicMappedTypeInference`) & Pick<T, Extract<...>> (`mappedTypeConstraints`).
	{
		res := _w2_check(`
			type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
			type MyExtract<T, U> = T extends U ? T : never;
			type Box<T> = { value: T };
			type Boxified<T> = { [P in keyof T]: Box<T[P]> };
			function box<T>(x: T): Box<T> { return { value: x }; }
			function boxify<T>(obj: T): Boxified<T> {
				let result = {} as Boxified<T>;
				for (let k in obj) {
					result[k] = box(obj[k]);
				}
				return result;
			}
			function f0<T extends { a: string; b: string }>(obj: MyPick<T, MyExtract<keyof T, "b">>) {
				const s: string = obj.b;
				void s;
			}
			void boxify; void f0;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "mapped_constraints_and_isomorphic")
	}

	// `String_Mapping` true-branch substitution (`stringMappingReduction`).
	{
		res := _w2_check(`
			type EMap = { event: {} };
			type Keys = keyof EMap;
			type EPlusFallback<C> = C extends Keys ? EMap[C] : "unrecognised event";
			type VirtualEvent<T extends string> = { bivarianceHack(event: EPlusFallback<Lowercase<T>>): any }["bivarianceHack"];
			declare const _virtualOn: (eventQrl: VirtualEvent<Keys>) => void;
			export const virtualOn = <T extends string>(eventQrl: VirtualEvent<T>) => {
				_virtualOn(eventQrl);
			};
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "stringMappingReduction")
	}

	// Anonymous class expression generic inference (`typeArgumentInferenceWithClassExpression3`).
	{
		res := _w2_check(`
			function foo<T>(x = class { prop!: T }): T {
				return undefined as any;
			}
			const n: string = foo(class { prop = "hello" });
			void n;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "typeArgumentInferenceWithClassExpression3")
	}
}

// =============================================================================
// 6. Cross-File Order Independence & Deferred Homomorphic Mapped Types
// =============================================================================

@(test)
test_w2_cross_file_order_independence_and_deferred_mapped :: proc(t: ^testing.T) {
	// Order independence across files in the same `Checker`: checking a vitest-style
	// module-augmenting consumer before `vite.config.ts` vs after must yield identical
	// zero-error results on `defineConfig({ build: {} })` (regression for Wave-1 cross-file
	// intersection reduction & deferred mapped template poisoning).
	vite_dts := `
		export type MyExclude<T, U> = T extends U ? never : T;
		export type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
		export type MyOmit<T, K extends keyof any> = MyPick<T, MyExclude<keyof T, K>>;
		export interface BuildOptions {
			outDir?: string;
			minify?: boolean;
			sourcemap?: boolean;
		}
		export interface Plugin {
			name: string;
			config?: (config: UserConfig) => UserConfig | null | void;
		}
		export type PluginOption = Plugin | PluginOption[] | false | null | undefined;
		export interface UserConfig {
			root?: string;
			base?: string;
			build?: BuildOptions;
			plugins?: PluginOption[];
		}
		export type RecursiveConfig = { [K in keyof UserConfig]: UserConfig[K] | RecursiveConfig };
		export type InlineConfig = UserConfig & { configFile?: string | false };
		export type ResolvedConfig = Readonly<MyOmit<UserConfig, "plugins"> & { plugins: readonly Plugin[] }>;
		export declare function defineConfig(config: UserConfig): UserConfig;
	`
	vitest_dts := `
		import type { UserConfig, InlineConfig, ResolvedConfig } from "./vite";
		export interface TestOptions {
			include?: string[];
			environment?: "node" | "jsdom";
		}
		declare module "./vite" {
			interface UserConfig {
				test?: TestOptions;
			}
		}
		export type VitestInline = InlineConfig & { test?: TestOptions };
		export type VitestResolved = ResolvedConfig & { test?: TestOptions };
		export declare function runTests(cfg: VitestInline, res: VitestResolved): UserConfig;
	`
	vitest_consumer := `
		import type { VitestInline, VitestResolved } from "./vitest";
		import { runTests } from "./vitest";
		declare const ic: VitestInline;
		declare const rc: VitestResolved;
		const cfg = runTests(ic, rc);
		void cfg;
	`
	vite_config := `
		import { defineConfig } from "./vite";
		export default defineConfig({
			build: {},
		});
	`
	files := [4]program.Memory_File{
		{path = "/app/vite.d.ts", content = vite_dts},
		{path = "/app/vitest.d.ts", content = vitest_dts},
		{path = "/app/vitest.consumer.ts", content = vitest_consumer},
		{path = "/app/vite.config.ts", content = vite_config},
	}

	// Order 1: vitest consumer checked BEFORE vite.config.ts.
	{
		roots := [2]string{"/app/vitest.consumer.ts", "/app/vite.config.ts"}
		res := check_memory_files(files[:], roots[:], _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "order_vitest_before_vite")
	}

	// Order 2: vite.config.ts checked BEFORE vitest consumer.
	{
		roots := [2]string{"/app/vite.config.ts", "/app/vitest.consumer.ts"}
		res := check_memory_files(files[:], roots[:], _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "order_vite_before_vitest")
	}

	// Deferred homomorphic `Pick` / `Omit` inside recursive alias preserves optional properties
	// and never poisons `mapped_inst_cache` with `any`.
	{
		res := _w2_check(`
			type MyExclude<T, U> = T extends U ? never : T;
			type MyPick<T, K extends keyof T> = { [P in K]: T[P] };
			type MyOmit<T, K extends keyof any> = MyPick<T, MyExclude<keyof T, K>>;
			interface Base {
				id: string;
				outDir?: string;
				minify?: boolean;
				nested?: Base;
			}
			type CleanBase = MyOmit<Base, "id">;
			type DeepClean<T> = { [K in keyof T]: T[K] extends object ? DeepClean<T[K]> : T[K] };
			const a: CleanBase = {};
			const b: DeepClean<CleanBase> = { outDir: "dist" };
			const c: DeepClean<Base> = { id: "x" };
			void a; void b; void c;
		`, _w2_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "deferred_homomorphic_pick_omit_optional_preserved")
	}
}
