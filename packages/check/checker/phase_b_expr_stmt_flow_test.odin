#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_pb_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_pb_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	cfg.options.strict = false
	cfg.options.strict_null_checks = false
	cfg.options.no_implicit_any = false
	cfg.options.no_implicit_returns = false
	cfg.options.strict_function_types = false
	cfg.options.strict_property_initialization = false
	cfg.options.use_unknown_in_catch_variables = false
	cfg.options.target = .ES2015
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any, .No_Implicit_Returns, .Strict_Function_Types, .Strict_Property_Initialization, .Use_Unknown_In_Catch_Variables, .Target}
	return cfg
}

@(private = "file")
_pb_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_pb_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_pb_expect_tag :: proc(t: ^testing.T, res: ^Check_Memory_Result, tag: string) {
	if !_pb_has_tag(res, tag) {
		log.errorf("expected diag tag %q, got %d diagnostics:", tag, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _pb_has_tag(res, tag), "expected specific diagnostic tag")
}

// =============================================================================
// 1. TS2353: Excess Properties (Arrays, Nested Intersections, Spread, Destructuring)
// =============================================================================

@(test)
test_phase_b_excess_properties_arrays_spread_and_destructuring :: proc(t: ^testing.T) {
	// Fresh object literals in typed array must check excess properties even when BCT drops extra props.
	{
		res := _pb_check(`
			const arr: { id: number }[] = [{ id: 1 }, { id: 2, extra: "bad" }];
			void arr;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "excess_property")
	}
	// Non-fresh values in typed array are allowed.
	{
		res := _pb_check(`
			const item = { id: 2, extra: "ok" };
			const arr: { id: number }[] = [{ id: 1 }, item];
			void arr;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Fresh object literal with spread rejects unknown own key while allowing spread's own extra props.
	{
		res := _pb_check(`
			const base = { b: 1, fromSpread: 2 };
			const o: { a: number; b: number } = { a: 1, ...base, badOwn: 3 };
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "excess_property")
	}
	{
		res := _pb_check(`
			const base = { b: 1, fromSpread: 2 };
			const o: { a: number; b: number } = { a: 1, ...base };
			void o;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Destructuring a fresh object literal rejects unknown own properties (except empty `{}` or `...rest`).
	{
		res := _pb_check(`
			const { x } = { x: 1, y: 2 };
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "excess_property")
	}
	{
		res := _pb_check(`
			const {} = { x: 1, y: 2 };
			const { a, ...rest } = { a: 1, b: 2 };
			void [a, rest];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
}

// =============================================================================
// 2. TS7005 / TS7034: Evolving `any` Locals & Evolving `any[]` Arrays
// =============================================================================

@(test)
test_phase_b_evolving_any_and_evolving_array_no_implicit_any :: proc(t: ^testing.T) {
	// Captured evolving `any` variable inside closure errors under `noImplicitAny`.
	{
		res := _pb_check(`
			declare const cond: boolean;
			function f() {
				let x;
				if (cond) { x = 1; }
				const y = x;
				function inner() { const z = x; void z; }
				void [y, inner];
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "implicit_any_var")
	}
	// Local evolving `any` read in same function without closure capture is valid.
	{
		res := _pb_check(`
			declare const cond: boolean;
			function f() {
				let x;
				if (cond) { x = 1; }
				if (cond) { x = "hi"; }
				const y: number | string | undefined = x;
				void y;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Evolving empty array read before any element flows errors under `noImplicitAny`, while `.length` and post-push reads are valid.
	{
		res := _pb_check(`
			function f() {
				const a = [];
				const v = a[0];
				void v;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "implicit_any_evolving_array")
	}
	{
		res := _pb_check(`
			function f() {
				const a = [];
				const n = a.length;
				a.push(1);
				const arr: number[] = a;
				void [n, arr];
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Non-strict `noImplicitAny`: `var x = null` widens to `any` and reports TS7005.
	{
		cfg := _pb_non_strict_cfg()
		cfg.options.no_implicit_any = true
		res := _pb_check(`
			var x = null;
			void x;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "implicit_any_var")
	}
}

// =============================================================================
// 3. TS2339: Const Enum Bad Property & Fresh Object Literal Literal-Union Index
// =============================================================================

@(test)
test_phase_b_const_enum_bad_prop_and_fresh_obj_literal_union_index :: proc(t: ^testing.T) {
	// `const enum` unknown string literal index always errors even under `!noImplicitAny`.
	{
		cfg := _pb_non_strict_cfg()
		res := _pb_check(`
			const enum E { A }
			var x = E["B"];
			void x;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "property_not_exist")
	}
	{
		cfg := _pb_non_strict_cfg()
		res := _pb_check(`
			const enum E { A }
			var x = E["A"];
			void x;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Fresh object literal indexed by literal union containing missing key `'z'` errors, while `string` returns value union | undefined.
	{
		res := _pb_check(`
			function bad(k: "a" | "z") {
				return { a: 1, b: "x" }[k];
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "invalid_index_access")
	}
	{
		res := _pb_check(`
			function good(k: string) {
				return { a: 1, b: "x" }[k];
			}
			void good;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
}

// =============================================================================
// 4. TS2450 & T3147: Enum TDZ, Switch Discriminant Scope, Forward Ref in Types
// =============================================================================

@(test)
test_phase_b_enum_tdz_switch_scope_and_type_forward_ref :: proc(t: ^testing.T) {
	// Enum and const enum used before declaration in same execution container error (TS2450).
	{
		res := _pb_check(`
			const v = Color.Red;
			enum Color { Red, Blue }
			void v;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "enum_used_before_declaration")
	}
	{
		res := _pb_check(`
			const v = ConstColor.Red;
			const enum ConstColor { Red, Blue }
			void v;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "enum_used_before_declaration")
	}
	// Ambient `declare enum` and type-position references before enum declaration are valid.
	{
		res := _pb_check(`
			const v: Color = 0 as Color;
			const v2 = AmbColor.Red;
			enum Color { Red }
			declare enum AmbColor { Red }
			void [v, v2];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// `switch (x) { case 1: let x; }` evaluates `x` in outer scope, not TDZ.
	// Forward ref inside `interface` / `declare class` computed property key is in type position.
	{
		res := _pb_check(`
			for (let x = 0; x < 1; x++) {
				switch (x) {
					case 1:
						let x = 2;
						void x;
						break;
				}
			}
			interface Foo { [s1]: number; }
			const s1 = "a";
			declare class Bar { [s2]: string; }
			const s2 = "b";
			void [s1, s2];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
}

// =============================================================================
// 5. TS2488: Destructuring from `never`, Catch `unknown`, Iterator 0-Arg Check
// =============================================================================

@(test)
test_phase_b_destructuring_never_catch_unknown_and_iterator_arity :: proc(t: ^testing.T) {
	// Array destructuring assignment from `never` must emit TS2488.
	{
		res := _pb_check(`
			declare const b: null;
			let file: unknown;
			if (b === null) {
			} else {
				[file] = b;
			}
			void file;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "destructure_not_iterable")
	}
	// Catch clause destructuring of `unknown` reports property/iterable errors.
	{
		res := _pb_check(`
			try {} catch ({ x }) { void x; }
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "property_not_exist")
	}
	// `[Symbol.iterator](_: number)` with required parameter is NOT iterable.
	{
		res := _pb_check(`
			declare const Symbol: { readonly iterator: unique symbol };
			const iter = {
				[Symbol.iterator](_: number) {
					return { next() { return { done: true, value: undefined }; } };
				}
			};
			const arr = [...iter];
			void arr;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "spread_not_iterable")
	}
}

// =============================================================================
// 6. TS2301 & TS2420: Class Field Ctor Shadowing & `implements` Visibility
// =============================================================================

@(test)
test_phase_b_class_ctor_shadowing_and_implements_visibility :: proc(t: ^testing.T) {
	// TS2301 under target < ES2022 when instance field initializer references outer identifier shadowed by ctor param.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.target = .ES2015
		cfg.options.present += {.Target}
		res := _pb_check(`
			const field1 = "outer";
			class C {
				constructor(private field1: string) {}
				handler = () => field1;
			}
			void C;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "initializer_references_ctor_param")
	}
	// Allowed when shadowed locally inside lambda, on static fields, or under target >= ES2022.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.target = .ES2022
		cfg.options.present += {.Target}
		res := _pb_check(`
			const field1 = "outer";
			class C {
				constructor(private field1: string) {}
				handler = () => field1;
			}
			void C;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// TS2420: `private` or `protected` member cannot implement `public` interface member.
	{
		res := _pb_check(`
			interface I { x: number; }
			class C implements I { private x = 0; }
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "incompatible_implements_visibility")
	}
	{
		res := _pb_check(`
			interface I { x: number; }
			class C implements I { public x = 0; }
			void C;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
}

// =============================================================================
// 7. TS2774: Uncalled Function in Truthiness Condition
// =============================================================================

@(test)
test_phase_b_ts2774_uncalled_function_in_condition :: proc(t: ^testing.T) {
	// Uncalled non-nullable function unreferenced in body errors.
	{
		res := _pb_check(`
			function f(fn: () => boolean) {
				if (fn) {
					return 1;
				}
				return 0;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "always_truthy_function")
	}
	// Valid when referenced in body, optional, double-negated, or base has type assertion.
	{
		res := _pb_check(`
			interface I { always(): void; }
			function f(fn: () => boolean, u: unknown, opt?: () => boolean) {
				if (fn) { fn(); }
				if (opt) { return 1; }
				if (!!fn) { return 2; }
				if ((u as I).always) { return u; }
				return 0;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
}

// =============================================================================
// 8. TS7022, Bare Return, Accessor Visibility, Divergent Accessors, Expando, CFA
// =============================================================================

@(test)
test_phase_b_circular_var_return_accessors_expando_and_cfa :: proc(t: ^testing.T) {
	// TS7022: unannotated variable referencing itself in its initializer under `noImplicitAny`.
	{
		res := _pb_check(`
			declare function fn1<T>(cb: () => T): string;
			const res1 = fn1(() => res1);
			void res1;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "circular_var_initializer_implicit_any")
	}
	// Bare `return;` allowed under `!strictNullChecks && !noImplicitReturns`, rejected under `strictNullChecks`.
	{
		cfg := _pb_non_strict_cfg()
		res := _pb_check(`
			function f(): string { return; }
			void f;
		`, cfg)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	{
		res := _pb_check(`
			function f(): string { return; }
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "return_type_mismatch")
	}
	// Asymmetric accessor declaration order: public getter + private setter allows external reads regardless of order.
	{
		res := _pb_check(`
			class C {
				#name = "a";
				private set name(v: string) { this.#name = v; }
				public get name() { return this.#name; }
			}
			const c = new C();
			const s: string = c.name;
			void s;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Divergent getter/setter compound assignment (`get x(): number; set x(v: number | string); this.x += "1"`).
	{
		res := _pb_check(`
			class N {
				get x(): number { return 0; }
				set x(v: number | string) { void v; }
				m() { this.x += "1"; }
			}
			void N;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// CFA: narrowed `const` in class expression method, enum computed key, comma LHS, `instanceof Array` false branch, destructured props.
	{
		res := _pb_check(`
			enum E { A, B }
			declare const m: { [K in E]: string | null };
			if (m[E.A] !== null) {
				const s: string = m[E.A];
				void s;
			}
			function f(x: string | null) {
				const c = x;
				if (c !== null) {
					return class {
						bar() { return c.length; }
					};
				}
				return null;
			}
			function g(x: readonly number[] | number): readonly number[] {
				if (x instanceof Array) {
					return x;
				}
				return [x];
			}
			const other = () => true;
			const box: { inner: number | string } = { inner: 1 };
			if (typeof (other(), box).inner === "number") {
				const n: number = (other(), box).inner;
				void n;
			}
			const obj: { bar: number | null } = { bar: 1 };
			if (obj.bar !== null) {
				const { bar } = obj;
				const n: number = bar;
				void n;
			}
			const pos: 1 = +1;
			const empty: "" = "";
			let strLit = empty;
			strLit = strLit + "ok";
			void [f, g, pos, strLit];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Ambient `declare var` must NOT narrow across class expression constructor.
	{
		res := _pb_check(`
			declare var x: string | number;
			if (typeof x === "string") {
				const C = class {
					constructor() {
						const y: string = x;
						void y;
					}
				};
				void C;
			}
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_tag(t, &res, "type_not_assignable")
	}
	// Expando function with computed constant & symbol keys, IIFE with spread iterable, contextual tuple spread, and symbol index contextual prop.
	{
		res := _pb_check(`
			const sym = Symbol();
			const key = "X";
			export function fn() {}
			fn[sym] = "ok";
			fn[key] = 42;
			const a: string = fn[sym];
			const b: number = fn[key];

			declare const itNum: Iterable<number>;
			(function(first, ...rest) {
				const s: string = first;
				const nums: number[] = rest;
				void [s, nums];
			})("", ...itNum);

			const t3 = ["x", "y", "z"] as const;
			declare function fx<T extends [string, string, string, "a" | "b"]>(x: T): T;
			fx([...t3, "a"]);

			const mapSym: { [k: symbol]: (s: string) => number } = {
				[sym]: s => s.length,
			};
			void [a, b, mapSym];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Default-initialized mutated parameter (`x: string | undefined = "a"`) allows entry `.length` AND `x = undefined`.
	{
		res := _pb_check(`
			function foo(x: string | undefined = "a") {
				const n = x.length;
				x = undefined;
				void n;
			}
			void foo;
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Real-world OSS invariants (Zod/Hono/Kysely): explicit type args break circularity,
	// `as T` suppresses spread excess properties, and evolving `let` inside returned function expression stays local.
	{
		res := _pb_check(`
			declare function makeCheck<T>(fn: (x: T) => void): { id: T };
			function wrap<T>() {
				const ch = makeCheck<T>((x) => { void [x, ch.id]; });
				return ch;
			}
			interface Base { a: number; }
			const base: Base = { a: 1 };
			const asserted = { ...base, extra: 2 } as Base;
			const middleware = () => {
				return function handler(flag: boolean) {
					let payload;
					if (flag) { payload = { ok: true }; }
					if (!payload) { return null; }
					return payload;
				};
			};
			void [wrap, asserted, middleware];
		`)
		defer check_memory_result_destroy(&res)
		_pb_expect_ok(t, &res)
	}
	// Avoid unused import warning for tsconfig.
	_ = tsconfig.Target.ES2015
}
