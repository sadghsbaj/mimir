#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_w5_strict_cfg :: proc() -> program.Load_Config {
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
_w5_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w5_strict_cfg(), context.allocator)
}

@(private = "file")
_w5_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w5_line_of_offset :: proc "contextless" (src: string, off: u32) -> int {
	line := 1
	limit := min(int(off), len(src))
	for i in 0 ..< limit {
		if src[i] == '\n' {
			line += 1
		}
	}
	return line
}

@(private = "file")
_w5_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			if d.severity == .Error {
				log.errorf(
					"[%s] unexpected error code=%v tag=%s exp=%q got=%q hint=%q",
					label,
					d.code,
					d.tag,
					d.expected,
					d.found,
					d.hint,
				)
			}
		}
	}
	testing.expectf(t, res.ok && !res.has_errors, "[%s] expected 0 errors", label)
}

// =============================================================================
// 1. Cross-File Heritage Speculative Resolution Must Not Swallow TS2693
//    (`rxjs` `cold-observable.ts:3`, `subject.ts:4` regression)
// =============================================================================

@(test)
test_w5_cross_file_heritage_type_only_const_emits_ts2693 :: proc(t: ^testing.T) {
	// File `/app/a.ts` is checked BEFORE `/app/b.ts` and references `Sub` from `./b`,
	// triggering cross-file heritage resolution of `const Base = MyType` with `c.diags == nil`.
	// `check_expr` must NOT cache the silent-pass result for a non-suppressed user file,
	// so `/app/b.ts` still emits `DIAG_T_TYPE_ONLY_VALUE` (TS2693) when checked directly.
	a_src := `import { Sub } from "./b";
export const instance = new Sub();
`
	b_src := `interface MyType {
	value: number;
}
const Base = MyType;
export class Sub extends Base {}
`
	files_ab := [2]program.Memory_File{
		{path = "/app/a.ts", content = a_src},
		{path = "/app/b.ts", content = b_src},
	}
	roots_ab := [2]string{"/app/a.ts", "/app/b.ts"}
	res_ab := check_memory_files(files_ab[:], roots_ab[:], _w5_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res_ab)

	testing.expect_value(t, _w5_count_code(&res_ab, diag.DIAG_T_TYPE_ONLY_VALUE), 1)
	found_b_line := false
	for d in res_ab.diags.items {
		if d.code == diag.DIAG_T_TYPE_ONLY_VALUE {
			if _w5_line_of_offset(b_src, d.span.start) == 4 {
				found_b_line = true
			}
		}
	}
	testing.expect(t, found_b_line, "expected TS2693 on line 4 (`const Base = MyType`) in b.ts")

	// Also verify type-only import across 3 files (`a.ts` -> `b.ts` -> `types.ts`).
	types_src := `export interface MyObs {
	subscribe(): void;
}
`
	b_imp_src := `import type { MyObs } from "./types";
const Base = MyObs;
export class Sub extends Base {}
`
	files_3 := [3]program.Memory_File{
		{path = "/app/a.ts", content = a_src},
		{path = "/app/b.ts", content = b_imp_src},
		{path = "/app/types.ts", content = types_src},
	}
	roots_3 := [3]string{"/app/a.ts", "/app/b.ts", "/app/types.ts"}
	res_3 := check_memory_files(files_3[:], roots_3[:], _w5_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res_3)

	testing.expect_value(t, _w5_count_code(&res_3, diag.DIAG_T_TYPE_ONLY_VALUE), 1)

	// Reversed root order (`b.ts` before `a.ts`) must produce the exact same single TS2693.
	roots_ba := [2]string{"/app/b.ts", "/app/a.ts"}
	res_ba := check_memory_files(files_ab[:], roots_ba[:], _w5_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res_ba)
	testing.expect_value(t, _w5_count_code(&res_ba, diag.DIAG_T_TYPE_ONLY_VALUE), 1)
}

// =============================================================================
// 2. Assignment vs Concise-Arrow / Return ConditionalExpression Elaboration
//    (`valibot/partial.ts:288` vs `remeda/purryByArity.ts:45`)
// =============================================================================

@(test)
test_w5_assignment_does_not_elaborate_conditional_expr :: proc(t: ^testing.T) {
	// `=` assignment with a multi-line ConditionalExpression RHS must report a single
	// diagnostic on the assignment expression line (matching tsgo), NOT elaborate onto
	// the `?` / `:` branches.
	{
		res := _w5_check(`
			declare const cond: boolean;
			declare const entries: Record<string, { kind: "a"; value: number }>;
			// @ts-expect-error
			entries["x"] = cond
				? { kind: "b", value: 1 }
				: { kind: "c", value: 2 };
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "assign_conditional_ts_expect_error_on_assign_line")
	}

	// Without `@ts-expect-error`, both failing branches collapse to a single error
	// on the `target = cond` assignment line (line 4), not 2 branch errors on lines 5-6.
	{
		src := `
declare const cond: boolean;
let target: number = 0;
target = cond
	? "bad1"
	: "bad2";
void target;
`
		res := _w5_check(src)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				testing.expect_value(t, _w5_line_of_offset(src, d.span.start), 4)
			}
		}
	}

	// Direct object-literal RHS on `=` assignment still elaborates onto the failing property.
	{
		res := _w5_check(`
			type Obj = { a: number; b: string };
			let target: Obj = { a: 1, b: "ok" };
			target = {
				a: 1,
				// @ts-expect-error
				b: 42,
			};
			void target;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "assign_object_literal_still_elaborates")
	}
}

@(test)
test_w5_concise_arrow_and_return_elaborate_conditional_expr :: proc(t: ^testing.T) {
	// Concise arrow elaborates ConditionalExpression onto the failing branch line.
	{
		src := `
const pick = (flag: boolean): number =>
	flag
		? 42
		: "not-a-number";
void pick;
`
		res := _w5_check(src)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				testing.expect_value(t, _w5_line_of_offset(src, d.span.start), 5)
			}
		}
	}

	// `return` statement elaborates ConditionalExpression onto the failing branch line.
	{
		res := _w5_check(`
			function pick(flag: boolean): number {
				return flag
					? 42
					: // @ts-expect-error
					  "not-a-number";
			}
			void pick;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "return_conditional_elaboration_ts_expect_error")
	}

	// Without `@ts-expect-error`, `return` places the error on the failing branch line (line 5).
	{
		src := `
function pick(flag: boolean): number {
	return flag
		? 42
		: "not-a-number";
}
void pick;
`
		res := _w5_check(src)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				testing.expect_value(t, _w5_line_of_offset(src, d.span.start), 5)
			}
		}
	}

	// Async function `return` unwraps `Promise<T>` on branches during conditional elaboration.
	{
		res := _w5_check(`
			async function pickAsync(flag: boolean): Promise<number> {
				return flag
					? Promise.resolve(42)
					: // @ts-expect-error
					  Promise.resolve("bad-async");
			}
			void pickAsync;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "async_return_conditional_elaboration")
	}

	// Constructor `return` elaborates ConditionalExpression onto the failing branch line.
	{
		res := _w5_check(`
			class Box {
				value: number = 1;
				constructor(flag: boolean) {
					return flag
						? this
						: // @ts-expect-error
						  { value: "bad" };
				}
			}
			void Box;
		`)
		defer check_memory_result_destroy(&res)
		_w5_expect_ok(t, &res, "ctor_return_conditional_elaboration")
	}
}
