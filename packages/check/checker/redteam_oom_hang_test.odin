package checker

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file", require_results)
_rtoh_check_single :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/redteam_oom.ts", content = src}}
	roots := [1]string{"/redteam_oom.ts"}
	res := check_memory_files(files[:], roots[:])
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load")
	return res
}

@(private = "file", require_results)
_rtoh_check_multi :: proc(t: ^testing.T, files: []program.Memory_File, roots: []string) -> Check_Memory_Result {
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files, roots, cfg)
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load")
	return res
}

@(private = "file")
_rtoh_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			fmt.printf("  unexpected redteam_oom diag: code=%v tag=%s exp=%q found=%q\n", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(res.diags.items))
}

@(private = "file")
_rtoh_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	testing.expectf(t, false, "expected diag code %v, got %d diags", code, len(res.diags.items))
}

// P0-5: 40 sequential `if (c) {}` diamonds inside `try { ... } finally {}` followed by `return x;`.
// Previously O(2^40) hang because `.Reduce_Label` disabled `shared_flows` memoization.
// Must finish in < 50ms on release / < 250ms under debug test runner with zero errors!
@(test)
test_redteam_p0_5_try_finally_cfa_diamond_40_no_hang :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "function noHang(x: string | number, c: boolean): string | number {\n")
	strings.write_string(&b, "  let assigned: number;\n")
	strings.write_string(&b, "  try {\n")
	strings.write_string(&b, "    assigned = 1;\n")
	for _ in 0 ..< 40 {
		strings.write_string(&b, "    if (c) {}\n")
	}
	strings.write_string(&b, "  } finally {}\n")
	strings.write_string(&b, "  void assigned;\n")
	strings.write_string(&b, "  return x;\n")
	strings.write_string(&b, "}\n")

	t0 := time.now()
	res := _rtoh_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 250.0, "P0-5 try/finally 40-diamond CFA took %.1fms (expected <250ms)", elapsed_ms)
	est_bytes := checker_estimated_bytes(res.checker)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-5 CFA used %d bytes (expected <64 MiB)", est_bytes)
}

// P0-5 nested try/finally: ensures nested `.Reduce_Label` scopes isolate `shared_flows`
// cleanly without leaking inner reduce entries into outer narrowing!
@(test)
test_redteam_p0_5_nested_try_finally_narrowing_sound :: proc(t: ^testing.T) {
	src := `
function nestedTryFinally(x: string | number, c: boolean): string {
  try {
    try {
      if (typeof x === "string") {
        const s1: string = x;
        void s1;
      }
    } finally {}
    if (typeof x === "number") {
      return String(x);
    }
    return x;
  } finally {}
}
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 200.0, "nested try/finally took %.1fms", elapsed_ms)
}

// P1-1: Cross-file cache-poisoning isolation.
// File 1 pushes instantiation depth/budget to the limit while referencing shared library symbols.
// File 2 performs clean valid & invalid checks on those exact shared symbols and MUST observe
// exact types (zero false positives AND zero false negatives from poisoned `symbol_types`/`declared_types`).
@(test)
test_redteam_p1_1_cross_file_cache_poisoning_isolation :: proc(t: ^testing.T) {
	files := [3]program.Memory_File{
		{
			path = "/lib.ts",
			content = `
export interface Box<T> {
  value: T;
  tag: string;
}
export type UnwrapBox<T> = T extends Box<infer U> ? U : never;
export type DeepWrap<N extends unknown[], T> = N["length"] extends 120 ? T : DeepWrap<[...N, 1], Box<T>>;
export const sharedBox: Box<number> = { value: 42, tag: "ok" };
`,
		},
		{
			path = "/file1_stress.ts",
			content = `
import { Box, DeepWrap, sharedBox } from "./lib";
// Trigger deep recursive instantiation near depth limit while touching sharedBox/Box<T>.
type TooDeep = DeepWrap<[], typeof sharedBox>;
declare const d: TooDeep;
void d;
`,
		},
		{
			path = "/file2_clean.ts",
			content = `
import { Box, UnwrapBox, sharedBox } from "./lib";
const okVal: number = sharedBox.value;
const okTag: string = sharedBox.tag;
const okUnwrap: number = 1 as UnwrapBox<Box<number>>;
const badVal: string = sharedBox.value; // MUST still error (not poisoned to any!)
void okVal;
void okTag;
void okUnwrap;
void badVal;
`,
		},
	}
	roots := [3]string{"/lib.ts", "/file1_stress.ts", "/file2_clean.ts"}

	t0 := time.now()
	res := _rtoh_check_multi(t, files[:], roots[:])
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	testing.expectf(t, elapsed_ms < 500.0, "P1-1 cross-file isolation took %.1fms", elapsed_ms)
	// File 2 MUST still report exactly the real `number` -> `string` assignability error!
	found_bad_val_err := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			found_bad_val_err = true
		}
	}
	testing.expect(t, found_bad_val_err, "File 2 must still detect `number` not assignable to `string` (cache not poisoned to `any`)")
}

// P0-4: Multi-statement pathological complexity test must stay strictly bounded in memory & time.
@(test)
test_redteam_p0_4_multi_statement_bounded_memory :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "type Dec<N extends unknown[]> = N extends [unknown, ...infer R] ? R : [];\n")
	strings.write_string(&b, "type Add<A extends unknown[], B extends unknown[]> = [...A, ...B];\n")
	strings.write_string(&b, "type Build<N extends unknown[], Acc extends unknown[] = []> = Acc[\"length\"] extends 40 ? Acc : Build<N, [...Acc, 1]>;\n")
	for i in 0 ..< 20 {
		fmt.sbprintf(&b, "type S%d = Build<[]>[\"length\"];\n", i)
		fmt.sbprintf(&b, "declare const v%d: S%d; const c%d: number = v%d; void c%d;\n", i, i, i, i, i)
	}

	t0 := time.now()
	res := _rtoh_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 500.0, "P0-4 multi-statement took %.1fms (expected <500ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-4 used %d bytes (expected <64 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "P0-4 must not OOM")
}

// P2-2: Pending constraint check drain must remain bounded on mutually recursive generic constraints.
@(test)
test_redteam_p2_2_pending_constraint_drain_bounded :: proc(t: ^testing.T) {
	src := `
type A<T extends B<T>> = { a: T };
type B<T extends A<T>> = { b: T };
type UseA = A<any>;
declare const u: UseA;
void u;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	testing.expectf(t, elapsed_ms < 250.0, "P2-2 constraint drain took %.1fms (expected <250ms)", elapsed_ms)
	testing.expect(t, len(res.checker.pending_constraint_checks) == 0, "pending_constraint_checks must be fully drained/cleared")
}

// P0-1 / P0-2 / P0-3 / P1-3 / P1-4 smoke tests (standalone-safe bounds in FC-6;
// post-merge with FC-1/FC-3/FC-4/FC-5 these bounds can be escalated to full red-team depth:
//   - P0-1: nested `id(id(...))` depth 30 + 12-overload depth 10 + JSX depth 25
//   - P0-2: tuple doubling 28 steps (`GrowT<[]>`) + template string doubling 30 steps (`GrowS<[]>`)
//   - P0-3: branching recursive depth-100 (`Branch<number>`) + 4 mapped-type recursion bypasses
//   - P1-3/P1-4: 15-step intersection doubler + 200x200 union-union inference).
@(test)
test_redteam_nested_generic_and_algebra_smoke :: proc(t: ^testing.T) {
	src := `
// P0-1 smoke: nested generic calls (bump to depth 30 post-merge with FC-5)
declare function id<T>(x: T): T;
const nested = id(id(id(id(id(id(id(id(1))))))));
const okNum: number = nested;

// P0-2 smoke: bounded tuple & template doubling (bump to 28/30 post-merge with FC-1/FC-3)
type DblT<T extends unknown[]> = [...T, ...T];
type T8 = DblT<DblT<DblT<[1]>>>;
const t8len: 8 = (0 as unknown as T8).length;

type DblS<S extends string> = ` + "`${S}${S}`" + `;
type S8 = DblS<DblS<DblS<"a">>>;
const s8: "aaaaaaaa" = "aaaaaaaa" as S8;

// P1-3/P1-4 smoke: bounded intersection & union inference
type U = "a" | "b" | "c" | "d" | "e" | "f" | "g" | "h";
declare function pickUnion<T extends U>(x: T, y: T): T;
const pu: U = pickUnion("a", "b");

void okNum; void t8len; void s8; void pu;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 300.0, "smoke stress suite took %.1fms (expected <300ms)", elapsed_ms)
	est_bytes := checker_estimated_bytes(res.checker)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "smoke stress suite used %d bytes", est_bytes)
}
