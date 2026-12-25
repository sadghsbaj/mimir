package checker

import "core:log"
import "core:os"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_dcfa_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_dcfa_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_dcfa_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_dcfa_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_dcfa_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _dcfa_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_dcfa_find_ts_lib_dir :: proc() -> (dir: string, owned: bool, ok: bool) {
	candidates := [?]string{
		"references/typescript/src/lib",
		"../../../references/typescript/src/lib",
	}
	for c in candidates {
		if os.is_dir(c) {
			return c, false, true
		}
	}
	env_dir, env_found := os.lookup_env("MIMIR_TS_LIB_DIR", context.allocator)
	if env_found {
		if len(env_dir) > 0 && os.is_dir(env_dir) {
			return env_dir, true, true
		}
		delete(env_dir, context.allocator)
	}
	return "", false, false
}

// =============================================================================
// 1. Loop Fixed-Point Analysis & Back-Edge Invalidation
// =============================================================================

@(test)
test_deep_cfa_loop_fixed_point :: proc(t: ^testing.T) {
	// Positive: unmutated narrowed variable preserves narrowing inside while/for loops;
	// mutated variable widens cleanly across iterations.
	{
		res := _dcfa_check(`
			declare const cond: boolean;
			declare function takeUnion(v: string | number): void;

			function unmutatedWhile(x: string | number): void {
				if (typeof x === "string") {
					while (cond) {
						const upper: string = x.toUpperCase();
					}
					for (let i = 0; i < 3; i++) {
						const len: number = x.length;
					}
				}
			}

			function mutatedWhileSafe(): void {
				let x: string | number = "hi";
				while (cond) {
					takeUnion(x);
					if (typeof x === "string") {
						const s: string = x.toUpperCase();
					}
					x = 42;
				}
				const after: string | number = x;
			}

			function multiStepStateMachine(): void {
				let state: "a" | "b" | "c" = "a";
				while (cond) {
					if (state === "a") {
						state = "b";
					} else if (state === "b") {
						state = "c";
					}
				}
				const finalState: "a" | "b" | "c" = state;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: mutated variable inside `while` MUST widen BEFORE mutation on iteration 2!
	{
		res := _dcfa_check(`
			declare const cond: boolean;
			function mutatedWhileUnsafe(): void {
				let x: string | number = "hi";
				while (cond) {
					x.toUpperCase();
					x = 42;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative: multi-iteration fixed point (`"a" -> "b" -> "c"`) MUST include `"c"`!
	{
		res := _dcfa_check(`
			declare const cond: boolean;
			function multiStepMustReachC(): void {
				let state: "a" | "b" | "c" = "a";
				while (cond) {
					if (state === "a") {
						state = "b";
					} else if (state === "b") {
						state = "c";
					}
				}
				const onlyAB: "a" | "b" = state;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. Closure Capture Narrowing (`const` & Never-Reassigned `let`/Param vs Mutated)
// =============================================================================

@(test)
test_deep_cfa_closure_capture :: proc(t: ^testing.T) {
	// Positive: `const`, never-reassigned `let`, and never-reassigned param preserve narrowing
	// inside arrow functions AND function expressions!
	{
		res := _dcfa_check(`
			declare function getVal(): string | null;
			declare function run(cb: () => string): void;

			function closureConstAndImmutableLet(param: string | number): string[] {
				const c: string | number = param;
				let immutableLet: string | null = getVal();

				if (typeof c === "string") {
					run(() => c.toUpperCase());
					run(function() { return c.trim(); });
				}
				if (immutableLet !== null) {
					run(() => immutableLet.toUpperCase());
					run(function() { return immutableLet.slice(1); });
				}
				if (typeof param === "string") {
					return [1, 2].map(() => param.toUpperCase());
				}
				return [];
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: reassigned `let` MUST reset inside closure (preventing unsound nullish access)!
	{
		res := _dcfa_check(`
			declare function getVal(): string | null;
			declare function schedule(cb: () => number): void;

			function closureReassignedLet(): void {
				let x: string | null = getVal();
				if (x) {
					schedule(() => x.length);
				}
				x = null;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Negative: reassigned parameter MUST reset inside closure!
	{
		res := _dcfa_check(`
			declare function schedule(cb: () => string): void;

			function closureReassignedParam(x: string | number): void {
				if (typeof x === "string") {
					schedule(() => x.toUpperCase());
				}
				x = 123;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 3. Aliased `const` Boolean Conditions (1-Level, 2-Level, Negation, Mutation Invalidation)
// =============================================================================

@(test)
test_deep_cfa_aliased_boolean_conditions :: proc(t: ^testing.T) {
	// Positive: 1-level alias, negated alias, and 2-level chained compound alias.
	{
		res := _dcfa_check(`
			function aliasedConditions(x: string | number): string {
				const isStr = typeof x === "string";
				if (isStr) {
					const u: string = x.toUpperCase();
				} else {
					const f: string = x.toFixed(2);
				}

				if (!isStr) {
					const f2: string = x.toFixed(1);
				} else {
					const u2: string = x.toLowerCase();
				}

				const isNonEmptyStr = isStr && x.length > 0;
				if (isNonEmptyStr) {
					return x.toUpperCase();
				}
				return "";
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: mutation between alias declaration and `if (isStr)` MUST invalidate alias narrowing!
	{
		res := _dcfa_check(`
			declare function getVal(): string | number;
			function staleAlias(): void {
				let x: string | number = getVal();
				const isStr = typeof x === "string";
				x = 42;
				if (isStr) {
					x.toUpperCase();
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 4. Destructured Discriminated Unions (`if`, `switch`, Renamed, Params, Aliased)
// =============================================================================

@(test)
test_deep_cfa_destructured_discriminated_unions :: proc(t: ^testing.T) {
	// Positive: `if`, `switch`, renamed bindings, parameter destructuring, and aliased condition!
	{
		res := _dcfa_check(`
			type Action =
				| { kind: "num"; value: number }
				| { kind: "str"; value: string };

			function handleIf(action: Action): string {
				const { kind, value } = action;
				if (kind === "num") {
					return value.toFixed(2);
				} else {
					return value.toUpperCase();
				}
			}

			function handleSwitch(action: Action): string {
				const { kind, value } = action;
				switch (kind) {
					case "num":
						return value.toFixed(1);
					case "str":
						return value.trim();
				}
			}

			function handleRenamedAndAliased({ kind: k, value: v }: Action): string {
				const isNum = k === "num";
				if (isNum) {
					return v.toFixed(0);
				}
				return v.toLowerCase();
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: wrong method in narrowed branch MUST fail.
	{
		res := _dcfa_check(`
			type Action = { kind: "num"; value: number } | { kind: "str"; value: string };
			function badDestr(action: Action): void {
				const { kind, value } = action;
				if (kind === "num") {
					value.toUpperCase();
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative: reassigned `let` discriminant MUST NOT narrow sibling destructured value!
	{
		res := _dcfa_check(`
			type Action = { kind: "num"; value: number } | { kind: "str"; value: string };
			function mutatedDestr(action: Action): void {
				let { kind, value } = action;
				kind = "num";
				if (kind === "num") {
					value.toFixed(2);
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 5. TS 5.5 Inferred Type Predicates
// =============================================================================

@(test)
test_deep_cfa_ts55_inferred_predicates :: proc(t: ^testing.T) {
	// Positive: `Array.filter` with unannotated arrow predicates + standalone inferred guards!
	{
		res := _dcfa_check(`
			class Foo { foo = 1; }
			class Bar { bar = "x"; }

			function testFilterPredicates(
				mixed: (string | number)[],
				nullable: (string | null | undefined)[],
				instances: (Foo | Bar)[],
				objs: ({ tag: number } | { label: string })[],
			): void {
				const strs: string[] = mixed.filter(x => typeof x === "string");
				const nonNull: string[] = nullable.filter(x => x !== null && x !== undefined);
				const foos: Foo[] = instances.filter(x => x instanceof Foo);
				const tagged: { tag: number }[] = objs.filter(x => "tag" in x);

				const isStr = (v: string | number) => typeof v === "string";
				function isNum(v: string | number) {
					return typeof v === "number";
				}
				const sample: string | number = mixed[0];
				if (isStr(sample)) {
					const s: string = sample.toUpperCase();
				}
				if (isNum(sample)) {
					const n: string = sample.toFixed(1);
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: filtered `string[]` is NOT assignable to `number[]`.
	{
		res := _dcfa_check(`
			function badFilterTarget(mixed: (string | number)[]): void {
				const bad: number[] = mixed.filter(x => typeof x === "string");
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: unsound predicate (`x !== null && x.length > 0`) MUST NOT infer `x is string`!
	{
		res := _dcfa_check(`
			function unsoundPredicate(items: (string | null)[]): void {
				const bad: string[] = items.filter(x => x !== null && x.length > 0);
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 6. Evolving `any[]` Arrays
// =============================================================================

@(test)
test_deep_cfa_evolving_arrays :: proc(t: ^testing.T) {
	// Positive: `push`, `unshift`, indexed assignment, branch join, and loop evolution!
	{
		res := _dcfa_check(`
			declare const cond: boolean;

			function testEvolving(): void {
				const a = [];
				a.push(1);
				const nums: number[] = a;
				a.push("x");
				const mixed: (number | string)[] = a;
				a[0] = true;
				const all: (number | string | boolean)[] = a;
				a.unshift(null);
				const withNull: (number | string | boolean | null)[] = a;

				const branched = [];
				if (cond) {
					branched.push(10);
				} else {
					branched.push("ten");
				}
				const br: (number | string)[] = branched;

				const looped = [];
				for (let i = 0; i < 3; i++) {
					looped.push(i);
				}
				const lp: number[] = looped;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: after pushing both number and string, assigning to `number[]` MUST fail!
	{
		res := _dcfa_check(`
			function badEvolving(): void {
				const a = [];
				a.push(1);
				a.push("x");
				const onlyNums: number[] = a;
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 7. Cross-Walk `flowmemo` Checkpoint Cache & Loop Tainting Invariant
// =============================================================================

@(test)
test_deep_cfa_flow_memo_soundness_and_hits :: proc(t: ^testing.T) {
	res := _dcfa_check(`
		declare const c1: boolean;
		declare const c2: boolean;
		declare const c3: boolean;

		function memoDiamond(x: string | number | boolean): number {
			if (c1) {
				x = "a";
			} else {
				x = "b";
			}
			// Shared Branch_Label checkpoint: repeated reads hit cross-walk flow_memo!
			const n1: number = x.length;
			const n2: number = x.toUpperCase().length;
			const n3: number = x.trim().length;

			if (c2) {
				while (c3) {
					const inside: string | number | boolean = x;
					x = 42;
				}
			}
			return n1 + n2 + n3;
		}
	`)
	defer check_memory_result_destroy(&res)
	_dcfa_expect_ok(t, &res)
	testing.expect(t, res.checker != nil)
	testing.expect(t, res.checker.flow_memo.stores > 0, "expected flow_memo checkpoint stores > 0")
	testing.expect(t, res.checker.flow_memo.hits > 0, "expected flow_memo cross-walk hits > 0")
}

// =============================================================================
// 8. Polymorphic `this` on Classes, Subclasses, Generics & Interfaces
// =============================================================================

@(test)
test_polymorphic_this_fluent_chaining :: proc(t: ^testing.T) {
	// Positive: fluent subclass chaining, base assignability, generic subclass, interface implements,
	// and built-in Array.sort / Map.set polymorphic `this`!
	{
		res := _dcfa_check(`
			class Base {
				x: number = 0;
				a(): this {
					this.x += 1;
					return this;
				}
			}

			class Sub extends Base {
				y: string = "";
				b(): this {
					this.y = "ok";
					return this.a();
				}
			}

			const sub: Sub = new Sub().a().b();
			const baseRef: Base = new Sub();
			const baseChain: Base = new Base().a();

			class Box<T> {
				val: T;
				constructor(v: T) {
					this.val = v;
				}
				set(v: T): this {
					this.val = v;
					return this;
				}
			}

			class SubBox extends Box<number> {
				tag(): this {
					return this.set(1);
				}
			}
			const sb: SubBox = new SubBox(0).set(42).tag();

			interface Fluent {
				step(): this;
			}
			interface SubFluent extends Fluent {
				finish(): string;
			}
			class MyFluent implements Fluent {
				step(): this {
					return this;
				}
			}
			declare const sf: SubFluent;
			const done: string = sf.step().finish();

			const arr: number[] = [3, 1, 2].sort().fill(0);
			const m: Map<string, number> = new Map<string, number>().set("a", 1).set("b", 2);
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: returning `new Base()` from `a(): this` MUST fail!
	{
		res := _dcfa_check(`
			class Base {
				bad(): this {
					return new Base();
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: `new Base().a()` has type `Base`, NOT `Sub`!
	{
		res := _dcfa_check(`
			class Base { a(): this { return this; } }
			class Sub extends Base { extra = 1; b(): this { return this; } }
			const bad: Sub = new Base().a();
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 9. `ThisType<T>` Contextual Marker & Explicit `this: Foo` Parameter Checking
// =============================================================================

@(test)
test_this_type_marker_and_explicit_this_param :: proc(t: ^testing.T) {
	// Positive: `ThisType<U>` types `this` inside object literal methods & getters;
	// explicit `this: Foo` passes on matching receiver; `this: void` passes anywhere.
	{
		res := _dcfa_check(`
			type Methods = {
				inc(): number;
				label(): string;
			} & ThisType<{ x: number; name: string }>;

			const m: Methods = {
				inc() {
					return this.x + 1;
				},
				label() {
					return this.name.toUpperCase();
				},
			};

			interface Counter {
				count: number;
				bump(this: Counter): number;
			}
			declare const c: Counter;
			const n: number = c.bump();

			function pureFn(this: void, v: number): number {
				return v * 2;
			}
			const r1: number = pureFn(5);
			const holder = { pureFn };
			const r2: number = holder.pureFn(5);
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: accessing nonexistent property on `ThisType<U>` emits `DIAG_T_PROPERTY_NOT_EXIST`.
	{
		res := _dcfa_check(`
			type Methods = { m(): number } & ThisType<{ x: number }>;
			const obj: Methods = {
				m() {
					return this.missing;
				},
			};
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative: unbound call to function requiring `this: Counter` MUST emit `DIAG_T_THIS_CONTEXT`!
	{
		res := _dcfa_check(`
			interface Counter {
				count: number;
				bump(this: Counter): number;
			}
			declare const c: Counter;
			const detached = c.bump;
			detached();
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT)
	}

	// Negative: wrong receiver type for `this: Counter` MUST emit `DIAG_T_THIS_CONTEXT`!
	{
		res := _dcfa_check(`
			interface Counter {
				count: number;
			}
			function bump(this: Counter): number {
				return this.count + 1;
			}
			const wrong = { name: "not a counter", bump };
			wrong.bump();
		`)
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT)
	}
}

// =============================================================================
// 10. Cross-File `declare module` Augmentation, Ambient Modules & `declare global`
// =============================================================================

@(test)
test_module_augmentation_ambient_and_declare_global :: proc(t: ^testing.T) {
	// Positive: physical module augmentation + ambient module + wildcard module + `declare global`
	// + generic global interface augmentation (`Array<T>`)!
	{
		files := [?]program.Memory_File{
			{
				path    = "/app/user.ts",
				content = `
					export interface User {
						id: number;
						name: string;
					}
				`,
			},
			{
				path    = "/app/aug.ts",
				content = `
					export {};
					declare module "./user" {
						interface User {
							extra: boolean;
						}
					}
					declare global {
						interface Window {
							__APP__: string;
						}
						interface Array<T> {
							firstOrNull(): T | null;
						}
					}
				`,
			},
			{
				path    = "/app/env.d.ts",
				content = `
					declare module "virtual:env" {
						export const MODE: string;
						export const PORT: number;
					}
					declare module "*.css" {
						const styles: Record<string, string>;
						export default styles;
					}
				`,
			},
			{
				path    = "/app/main.ts",
				content = `
					import { User } from "./user";
					import "./aug";
					import { MODE, PORT } from "virtual:env";
					import css from "./theme.css";

					const u: User = { id: 1, name: "Ada", extra: true };
					const flag: boolean = u.extra;
					const mode: string = MODE.toUpperCase();
					const port: number = PORT + 1;
					const cls: string = css["btn"];

					declare const win: Window;
					const appName: string = win.__APP__.trim();

					const names: string[] = ["a", "b"];
					const first: string | null = names.firstOrNull();
				`,
			},
		}
		roots := [?]string{"/app/main.ts", "/app/env.d.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_dcfa_expect_ok(t, &res)
	}

	// Negative: augmented property type mismatch + ambient module type mismatch + global mismatch!
	{
		files := [?]program.Memory_File{
			{
				path    = "/app/user.ts",
				content = `export interface User { id: number; }`,
			},
			{
				path    = "/app/aug.ts",
				content = `
					export {};
					declare module "./user" {
						interface User { extra: boolean; }
					}
					declare global {
						interface Window { __APP__: string; }
					}
				`,
			},
			{
				path    = "/app/env.d.ts",
				content = `declare module "virtual:env" { export const MODE: string; }`,
			},
			{
				path    = "/app/main.ts",
				content = `
					import { User } from "./user";
					import "./aug";
					import { MODE } from "virtual:env";

					const u: User = { id: 1, extra: "not-bool" };
					const badMode: number = MODE;
					declare const win: Window;
					const badApp: number = win.__APP__;
				`,
			},
		}
		roots := [?]string{"/app/main.ts", "/app/env.d.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_dcfa_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 11. Real-World `lib.es5.d.ts` + `lib.es2015.d.ts` + `lib.dom.generated.d.ts`
// =============================================================================

@(test)
test_real_world_lib_dom_and_es2015_integration :: proc(t: ^testing.T) {
	lib_dir, owned, found := _dcfa_find_ts_lib_dir()
	if !found {
		return
	}
	defer if owned {
		delete(lib_dir, context.allocator)
	}

	opts := tsconfig.default_compiler_options()
	opts.skip_lib_check = true
	libs := [2]string{"es2015", "dom"}
	opts.lib = libs[:]

	cfg := program.Load_Config{
		use_builtin_prelude          = false,
		lib_dir                      = lib_dir,
		options                      = opts,
		emit_unresolved_module_diags = true,
	}

	files := [?]program.Memory_File{
		{
			path    = "/app/dom_app.ts",
			content = `
				declare global {
					interface Window {
						__APP_VERSION__: string;
					}
				}

				export async function mountWidget(rootId: string): Promise<string[]> {
					const el = document.getElementById(rootId);
					if (!el) {
						return [];
					}
					el.classList.add("mounted");

					el.addEventListener("click", function(ev) {
						const target: EventTarget | null = ev.target;
						if (target instanceof HTMLElement) {
							target.focus();
						}
						this.setAttribute("data-clicked", "1");
					});

					const raw: (string | null)[] = [el.getAttribute("data-id"), window.__APP_VERSION__, null];
					const valid: string[] = raw.filter(v => v !== null);

					const cache = new Map<string, number>();
					cache.set("count", valid.length).set("ready", 1);

					const resolved = await Promise.resolve(valid);
					return resolved;
				}
			`,
		},
	}
	roots := [1]string{"/app/dom_app.ts"}

	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	_dcfa_expect_ok(t, &res)
}
