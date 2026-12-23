package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file")
_b13_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_b13_check_multi :: proc(
	files: []program.Memory_File,
	roots: []string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	return check_memory_files(files, roots, cfg)
}

@(private = "file")
_b13_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_b13_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_b13_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_b13_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_b13_has_code(res, code) {
		log.errorf("expected diag code=%v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _b13_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_b13_expect_tag :: proc(t: ^testing.T, res: ^Check_Memory_Result, tag: string) {
	if !_b13_has_tag(res, tag) {
		log.errorf("expected diag tag %q, got %d diagnostics:", tag, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _b13_has_tag(res, tag), "expected specific diagnostic tag")
}

// =============================================================================
// Bug #0002: `import.meta` resolves to global `ImportMeta` (with declaration merging)
// =============================================================================

@(test)
test_bug_0002_import_meta_global_interface_and_merging :: proc(t: ^testing.T) {
	// 1. Merged global `ImportMeta` declarations across `.d.ts` files expose `.url` and `.env.DEV`.
	{
		files := [3]program.Memory_File{
			{
				path = "/app/base-meta.d.ts",
				content = `
					interface ImportMeta {
						readonly url: string;
					}
				`,
			},
			{
				path = "/app/vite-env.d.ts",
				content = `
					interface ImportMetaEnv {
						readonly DEV: boolean;
						readonly MODE: string;
					}
					interface ImportMeta {
						readonly env: ImportMetaEnv;
					}
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					export const u: string = import.meta.url;
					export const isDev: boolean = import.meta.env.DEV;
					export const mode: string = import.meta.env.MODE;
				`,
			},
		}
		roots := [3]string{"/app/base-meta.d.ts", "/app/vite-env.d.ts", "/app/main.ts"}
		res := _b13_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}

	// 2. Accessing a non-existent property on `import.meta` or assigning wrong type reports an error.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/meta.d.ts",
				content = `
					interface ImportMeta {
						readonly url: string;
						readonly env: { readonly DEV: boolean };
					}
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					export const bad1: number = import.meta.url;
					export const bad2 = import.meta.nonExistentProp;
				`,
			},
		}
		roots := [2]string{"/app/meta.d.ts", "/app/main.ts"}
		res := _b13_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_b13_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		_b13_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 3. Without a global `ImportMeta` declaration (`no_lib = true`), `import.meta` falls back cleanly to `object`.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.no_lib = true
		cfg.use_builtin_prelude = false
		res := _b13_check(`
			export const meta: object = import.meta;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}
}

// =============================================================================
// Bug #0003b: Overload probing rejects explicit type arguments violating constraints
// =============================================================================

@(test)
test_bug_0003b_overload_probing_type_arg_constraint_rejection :: proc(t: ^testing.T) {
	// 1. Vite-style `glob<string>('./*.ts')` MUST skip `<Eager extends boolean>` overload without
	// emitting a spurious `DIAG_T_TYPE_ARG_CONSTRAINT`, and resolve to the `<T>` overload!
	{
		res := _b13_check(`
			declare function glob<Eager extends boolean>(
				pattern: string,
				opts?: { eager?: Eager },
			): Eager extends true ? Record<string, unknown> : Record<string, () => Promise<unknown>>;
			declare function glob<T>(
				pattern: string,
				opts?: { eager?: false },
			): Record<string, () => Promise<T>>;

			const mods = glob<string>("./*.ts");
			const loader: () => Promise<string> = mods["./a.ts"];
			const eagerMods = glob<true>("./*.ts", { eager: true });
			const val: unknown = eagerMods["./a.ts"];
			void loader;
			void val;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}

	// 2. When ALL overloads reject the explicit type argument constraint, emit `no_overload_matches`
	// (no spurious leaked constraint errors) and prefer matching type-param arity for fallback return type.
	{
		res := _b13_check(`
			declare function pick(x: string): number;
			declare function pick<T extends number>(x: string): T;
			declare function pick<T extends boolean>(x: string): T;

			const r: string = pick<string>("hello");
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
		testing.expect(t, !_b13_has_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), "overload probing must not leak constraint error")
		testing.expect(t, !_b13_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "fallback should prefer type-param-arity candidate returning T=string")
	}

	// 3. Heap-allocated type argument buffer (>8 type params) must cleanly free on constraint rejection
	// (verified by ODIN_TEST_FAIL_ON_BAD_MEMORY=true and ASan!).
	{
		res := _b13_check(`
			declare function many<
				A extends number, B, C, D, E, F, G, H, I
			>(x: string): [A, B, C, D, E, F, G, H, I];
			declare function many<
				A extends string, B, C, D, E, F, G, H, I
			>(x: string): A;

			const s: string = many<string, 1, 2, 3, 4, 5, 6, 7, 8>("ok");
			void s;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}
}

// =============================================================================
// Bonus Memory-Safety Fix: `_resolve_obj_literal_method_this` with 40+ properties
// =============================================================================

@(test)
test_obj_literal_method_this_reallocation_safety :: proc(t: ^testing.T) {
	// 48 properties + methods using `this` forces `c.member_builder.props` to grow/reallocate
	// inside `_resolve_obj_literal_method_this`. Under ASan and ODIN_TEST_FAIL_ON_BAD_MEMORY,
	// holding a slice across `member_builder_add_prop` would trigger heap-use-after-free.
	{
		res := _b13_check(`
			const big = {
				p00: 0, p01: 1, p02: 2, p03: 3, p04: 4, p05: 5, p06: 6, p07: 7,
				p08: 8, p09: 9, p10: 10, p11: 11, p12: 12, p13: 13, p14: 14, p15: 15,
				p16: 16, p17: 17, p18: 18, p19: 19, p20: 20, p21: 21, p22: 22, p23: 23,
				p24: 24, p25: 25, p26: 26, p27: 27, p28: 28, p29: 29, p30: 30, p31: 31,
				p32: 32, p33: 33, p34: 34, p35: 35, p36: 36, p37: 37, p38: 38, p39: 39,
				p40: "s40", p41: "s41", p42: "s42", p43: "s43",
				p44: true, p45: false, p46: 46, p47: "last",
				sum(): number {
					return this.p00 + this.p15 + this.p31 + this.p46;
				},
				label(): string {
					return this.p40 + this.p47;
				},
				get flag(): boolean {
					return this.p44;
				},
			};
			const n: number = big.sum();
			const s: string = big.label();
			const b: boolean = big.flag;
			void n;
			void s;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}

	// Non-existent property on `this` inside a 40+ property object literal still reports TS2339!
	{
		res := _b13_check(`
			const big = {
				p00: 0, p01: 1, p02: 2, p03: 3, p04: 4, p05: 5, p06: 6, p07: 7,
				p08: 8, p09: 9, p10: 10, p11: 11, p12: 12, p13: 13, p14: 14, p15: 15,
				p16: 16, p17: 17, p18: 18, p19: 19, p20: 20, p21: 21, p22: 22, p23: 23,
				p24: 24, p25: 25, p26: 26, p27: 27, p28: 28, p29: 29, p30: 30, p31: 31,
				p32: 32, p33: 33, p34: 34, p35: 35, p36: 36, p37: 37, p38: 38, p39: 39,
				bad() {
					return this.doesNotExist;
				},
			};
			void big;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// Wave-2 Handoffs: globalThis, async arrow expression body, object-literal getter TS2378, field-init gate
// =============================================================================

@(test)
test_handoff_globalthis_undeclared_index_access_and_readonly :: proc(t: ^testing.T) {
	// With `no_lib = true`, `globalThis` is not declared in `pb.globals`, matching official ES2015 libs.
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.no_lib = true
	cfg.use_builtin_prelude = false

	// 1. `(typeof globalThis)["globalThis"]` resolves cleanly via `get_global_this_type`.
	{
		res := _b13_check(`
			declare const w_e: (typeof globalThis)["globalThis"];
			var x = 1;
			globalThis.x = 3;
			declare const gx: typeof globalThis.x;
			const n: number = gx;
			void w_e;
			void n;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}

	// 2. Writing to `globalThis.globalThis` or a global `const` via `globalThis` reports readonly error.
	{
		res := _b13_check(`
			globalThis.globalThis = 1 as any;
			const y = 2;
			globalThis.y = 4;
		`, cfg)
		defer check_memory_result_destroy(&res)
		readonly_count := 0
		for d in res.diags.items {
			if d.code == diag.DIAG_T_READONLY_ASSIGN {
				readonly_count += 1
			}
		}
		testing.expect_value(t, readonly_count, 2)
	}
}

@(test)
test_handoff_async_arrow_expr_body_unwrap_awaited :: proc(t: ^testing.T) {
	// Valid: `async (): Promise<number> => Promise.resolve(1)` unwraps `Promise<number>` to `number`.
	{
		res := _b13_check(`
			type MyPromise<T> = Promise<T>;
			declare var p: Promise<number>;
			declare var mp: MyPromise<number>;

			const f1 = async (): Promise<number> => Promise.resolve(1);
			const f2 = async (): Promise<number> => mp;
			const f3 = async (): MyPromise<number> => p;
			void f1;
			void f2;
			void f3;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}

	// Invalid: `async (): Promise<string> => Promise.resolve(1)` still emits assignability error.
	{
		res := _b13_check(`
			const bad = async (): Promise<string> => Promise.resolve(1);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_handoff_object_literal_getter_missing_return :: proc(t: ^testing.T) {
	// 1. Concrete object-literal `get` accessor without return emits TS2378 (`DIAG_T_RETURN_MISSING`).
	{
		res := _b13_check(`
			var v = { get Foo() { } };
			void v;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_tag(t, &res, "getter_must_return")
	}

	// 2. Even with explicit `: void` or contextual property type, empty getter must emit TS2378.
	{
		res := _b13_check(`
			const o1 = { get a(): void {} };
			const o2: { readonly b: number } = { get b() {} };
			void o1;
			void o2;
		`)
		defer check_memory_result_destroy(&res)
		missing_count := 0
		for d in res.diags.items {
			if d.tag == "getter_must_return" {
				missing_count += 1
			}
		}
		testing.expect_value(t, missing_count, 2)
	}

	// 3. Object-literal `get` accessor that returns a value succeeds cleanly.
	{
		res := _b13_check(`
			const ok = { get Foo() { return 42; } };
			const n: number = ok.Foo;
			void n;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_ok(t, &res)
	}
}

@(test)
test_handoff_prop_used_before_init_field_gate :: proc(t: ^testing.T) {
	// Property used before init inside field initializer still emits TS2729,
	// while reading the same property inside a method does not.
	{
		res := _b13_check(`
			class C {
				a = this.b;
				b = 1;
				m() {
					return this.b;
				}
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_b13_expect_tag(t, &res, "property_used_before_init")
		testing.expect_value(t, len(res.diags.items), 1)
	}
}

@(test)
test_bug_0001_deep_eval_depth_does_not_poison_global_alias_cache :: proc(t: ^testing.T) {
	// Bug #0001 regression: if a file with deeply nested types reaches `MAX_EVAL_DEPTH`
	// while resolving a global type alias (like `Exclude` used by `Omit`) for the first time,
	// that transient depth-limit `TYPE_ERROR` MUST NOT be permanently cached in
	// `c.declared_types[Exclude]` to poison subsequent files checked in the same worker.
	files := [2]program.Memory_File{
		{
			path = "/b0001/deep.d.ts",
			content = `
export type Wrap<T> = { v: T };
// 70 layers of nested generic object types force eval_depth >= MAX_EVAL_DEPTH (64)
// right when Exclude is resolved at the bottom under skipLibCheck = true!
export type Deep64 =
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
  Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<Wrap<
    Exclude<"a" | "b", "b">
  >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>;
export declare const deepVal: Deep64;
`,
		},
		{
			path = "/b0001/main.ts",
			content = `
import { deepVal } from "./deep";
void deepVal;

interface EnvOpts {
  consumer?: "client" | "server";
  build?: { minify?: boolean };
}
type DefaultEnv = Omit<EnvOpts, "consumer">;
interface UserCfg extends DefaultEnv {
  root?: string;
}
function defineCfg(c: UserCfg): UserCfg;
function defineCfg(c: () => UserCfg): UserCfg;
function defineCfg(c: UserCfg | (() => UserCfg)): UserCfg {
  return typeof c === "function" ? c() : c;
}
export const cfg = defineCfg({ build: {} });
export const ex: "a" = "a" as Exclude<"a" | "b", "b">;
`,
		},
	}
	roots := [2]string{"/b0001/deep.d.ts", "/b0001/main.ts"}
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = true
	cfg.options.strict_null_checks = true
	cfg.options.skip_lib_check = true
	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	_b13_expect_ok(t, &res)
}

@(test)
test_bug_0001_self_recursive_mapped_alias_chainable_function :: proc(t: ^testing.T) {
	// Bug #0001 real-world root cause (Vitest 5.1.2 TypedChainableFunction):
	// A self-recursive mapped type `{ [x in keyof T]: TypedChainableFunction<T, F, C> }`
	// over a small 6-key object must remain lazy / coinductive in O(1) instead of
	// expanding 6^100 times and exhausting INSTANTIATION_COUNT_BUDGET (poisoning `Exclude`/`Omit`).
	files := [2]program.Memory_File{
		{
			path = "/b0001_chain/vitest_mock.ts",
			content = `
type TypedChainableFunction<T, F extends (...args: any[]) => any, C = object> =
  F & { [x in keyof T]: TypedChainableFunction<T, F, C> } & {
    fn: (this: Record<keyof T, any>, ...args: Parameters<F>) => ReturnType<F>;
  } & C;

interface Modifiers {
  concurrent: boolean;
  sequential: boolean;
  only: boolean;
  skip: boolean;
  todo: boolean;
  fails: boolean;
}
declare const test: TypedChainableFunction<Modifiers, (name: string, fn: () => void) => void>;
test("ok", () => {});
test.only.skip.concurrent("chained", () => {});
`,
		},
		{
			path = "/b0001_chain/vite_mock.ts",
			content = `
interface EnvOpts {
  consumer?: "client" | "server";
  resolve?: { alias?: string };
  build?: { minify?: boolean };
}
type DefaultEnv = Omit<EnvOpts, "consumer" | "resolve"> & { resolve?: { alias?: string } };
interface UserCfg extends DefaultEnv {
  root?: string;
}
function defineCfg(c: UserCfg): UserCfg;
function defineCfg(c: () => UserCfg): UserCfg;
function defineCfg(c: UserCfg | (() => UserCfg)): UserCfg {
  return typeof c === "function" ? c() : c;
}
export const cfg = defineCfg({ build: {} });
export const ex: "a" = "a" as Exclude<"a" | "b", "b">;
`,
		},
	}
	roots := [2]string{"/b0001_chain/vitest_mock.ts", "/b0001_chain/vite_mock.ts"}
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = true
	cfg.options.strict_null_checks = true
	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	_b13_expect_ok(t, &res)
}
