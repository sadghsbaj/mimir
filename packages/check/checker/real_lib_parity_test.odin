#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Real-`lib.*.d.ts` Checker Parity Tests
// =============================================================================

@(private = "file")
_rlp_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_rlp_strict_cfg :: proc() -> program.Load_Config {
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
_rlp_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_rlp_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	found := false
	for d in res.diags.items {
		if d.code == code {
			found = true
			break
		}
	}
	if !found {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, found, "expected specific diagnostic code")
}

// =============================================================================
// 1. Implicit `Object.prototype` Inheritance for `override` Checks
// =============================================================================

@(test)
test_real_lib_override_object_prototype_members :: proc(t: ^testing.T) {
	// Positive: in Microsoft's `lib.es5.d.ts`, `interface Error` does NOT write `extends Object`
	// and does NOT declare `toString()`. Any class extending a non-null base (including `Error`
	// or a bare interface/class) implicitly inherits `Object.prototype` members.
	{
		res := _rlp_check(`
			interface BareError {
				name: string;
				message: string;
			}
			interface BareErrorConstructor {
				new (message?: string): BareError;
			}
			declare const BareError: BareErrorConstructor;

			class CustomError extends BareError {
				override toString(): string {
					return this.message;
				}
				override valueOf(): Object {
					return this;
				}
			}

			class EmptyBase {}
			class Derived extends EmptyBase {
				override toString(): string {
					return "derived";
				}
			}

			class RealErrorSub extends Error {
				override toString(): string {
					return this.message;
				}
			}
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_ok(t, &res, "override_object_members_on_derived")
	}

	// Negative (TS4112): class WITHOUT an `extends` clause MUST STILL reject `override toString()`!
	{
		res := _rlp_check(`
			class NoBase {
				override toString(): string {
					return "";
				}
			}
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_OVERRIDE_ERROR)
	}

	// Negative (TS4112): class extending `null` does NOT inherit `Object.prototype`!
	{
		res := _rlp_check(`
			class NullBase extends null {
				override toString(): string {
					return "";
				}
			}
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_OVERRIDE_ERROR)
	}

	// Negative (TS4113): non-existent member on base AND not on `Object.prototype` MUST still error!
	{
		res := _rlp_check(`
			class EmptyBase {}
			class BadDerived extends EmptyBase {
				override doesNotExist(): void {}
			}
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_OVERRIDE_ERROR)
	}

	// Negative (TS4114): under `noImplicitOverride: true`, overriding `toString()` on a derived class
	// without `override` MUST emit `missing_override_modifier` (matching `tsgo`).
	{
		cfg := _rlp_strict_cfg()
		cfg.options.no_implicit_override = true
		res := _rlp_check(`
			class EmptyBase {}
			class MissingOverride extends EmptyBase {
				toString(): string {
					return "";
				}
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_OVERRIDE_ERROR)
	}
}

// =============================================================================
// 2. Generic `this: A` Parameter Inference (Microsoft `lib.es2019.array.d.ts` `flat`)
// =============================================================================

@(test)
test_real_lib_generic_this_param_inference :: proc(t: ^testing.T) {
	// Positive: exact Microsoft `lib.es2019.array.d.ts` `FlatArray` + `flat<A, D = 1>(this: A, depth?: D)`
	// signature, including multi-receiver calls (proving no `infer_memo` cross-receiver poisoning),
	// contextual callbacks depending on `A`, optional chaining, and unbound `this: T` -> `void`.
	{
		res := _rlp_check(`
			type MsFlatArray<Arr, Depth extends number> = {
				done: Arr;
				recur: Arr extends ReadonlyArray<infer InnerArr>
					? MsFlatArray<InnerArr, [-1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20][Depth]>
					: Arr;
			}[Depth extends -1 ? "done" : "recur"];

			interface Array<T> {
				msFlat<A, D extends number = 1>(this: A, depth?: D): MsFlatArray<A, D>[];
			}

			function testHonoPatterns(path: string | string[], nested: number[][][]) {
				for (const p of [path].msFlat()) {
					const s: string = p;
					const upper: string = p.toUpperCase();
					void s;
					void upper;
				}

				// Second call on a DIFFERENT receiver type must NOT hit a poisoned memo entry!
				const flatNums: number[] = nested.msFlat(2);
				const flatOnce: number[][] = nested.msFlat();
				void flatNums;
				void flatOnce;
			}

			interface Box<T> {
				value: T;
				unwrap<A>(this: Box<A>): A;
				mapBox<A, R>(this: Box<A>, fn: (x: A) => R): Box<R>;
			}

			declare const strBox: Box<string>;
			declare const numBox: Box<number>;
			declare const maybeBox: Box<number> | undefined;

			const sVal: string = strBox.unwrap();
			const nVal: number = numBox.unwrap();
			const mapped: Box<number> = strBox.mapBox((x) => x.length);
			const optVal: number | undefined = maybeBox?.unwrap();
			void sVal;
			void nVal;
			void mapped;
			void optVal;

			declare function unboundThis<T>(this: T): T;
			const ub: void = unboundThis();
			void ub;
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_ok(t, &res, "generic_this_param_inference_positive")
	}

	// Negative: inferred `A` from `this: A` MUST be concrete (`string`), NOT `any`/`unknown` silently!
	{
		res := _rlp_check(`
			interface Box<T> {
				value: T;
				unwrap<A>(this: Box<A>): A;
			}
			declare const numBox: Box<number>;
			const bad: string = numBox.unwrap();
			void bad;
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative: unbound call to `unboundThis<T>(this: T): T` infers `T = void`, not assignable to `string`.
	{
		res := _rlp_check(`
			declare function unboundThis<T>(this: T): T;
			const bad: string = unboundThis();
			void bad;
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. `this`-Parameter Overload Selection
// =============================================================================

@(test)
test_real_lib_this_param_overload_selection :: proc(t: ^testing.T) {
	// Positive: overloaded methods differing by `this` parameter select the matching overload.
	{
		res := _rlp_check(`
			interface Overloaded<T> {
				value: T;
				pick(this: Overloaded<string>): string;
				pick(this: Overloaded<number>): number;
			}
			declare const os: Overloaded<string>;
			declare const on: Overloaded<number>;
			const s: string = os.pick();
			const n: number = on.pick();
			void s;
			void n;
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_ok(t, &res, "this_param_overload_selection")
	}

	// Negative: wrong receiver type emits `DIAG_T_THIS_CONTEXT` (no double error).
	{
		res := _rlp_check(`
			interface Overloaded<T> {
				value: T;
				pick(this: Overloaded<string>): string;
				pick(this: Overloaded<number>): number;
			}
			declare const ob: Overloaded<boolean>;
			ob.pick();
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_THIS_CONTEXT)
	}
}

// =============================================================================
// 4. Union-of-Tuples Rest Parameter (Microsoft `lib.es2015.generator.d.ts` `Generator.next`)
// =============================================================================

@(test)
test_real_lib_union_tuple_rest_param :: proc(t: ^testing.T) {
	// Positive: 0 args and matching `TNext` arg pass `next(...[value]: [] | [TNext])`.
	{
		res := _rlp_check(`
			interface Gen<TNext> {
				next(...[value]: [] | [TNext]): number;
			}
			declare const g: Gen<boolean>;
			const a: number = g.next();
			const b: number = g.next(true);
			void [a, b];
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_ok(t, &res, "union_tuple_rest_param_positive")
	}

	// Negative: wrong arg type rejected (`arg_not_assignable`).
	{
		res := _rlp_check(`
			interface Gen<TNext> {
				next(...[value]: [] | [TNext]): number;
			}
			declare const g: Gen<boolean>;
			g.next("not-bool");
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// Negative: excess args beyond max tuple length rejected (`arg_count_mismatch`).
	{
		res := _rlp_check(`
			interface Gen<TNext> {
				next(...[value]: [] | [TNext]): number;
			}
			declare const g: Gen<boolean>;
			g.next(true, false);
		`, _rlp_strict_cfg())
		defer check_memory_result_destroy(&res)
		_rlp_expect_code(t, &res, diag.DIAG_T_ARG_COUNT_MISMATCH)
	}
}
