package checker

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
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

@(private = "file", require_results)
_rtoh_check_single_tsx :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.jsx = .React_JSX
	cfg := program.default_load_config()
	cfg.options = opts
	files := [1]program.Memory_File{{path = "/redteam_oom.tsx", content = src}}
	roots := [1]string{"/redteam_oom.tsx"}
	res := check_memory_files(files[:], roots[:], cfg)
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load tsx")
	return res
}

// P0-1: Nested generic `id(id(...(1)...))` depth 30, 12-overload generic depth 10,
// and nested generic `<Box><Box>...</Box></Box>` TSX depth 25 (must stay O(D), < 500ms, < 64 MiB).
@(test)
test_redteam_p0_1_nested_generic_calls_overloads_and_tsx :: proc(t: ^testing.T) {
	// 1a. Depth-30 nested generic call + depth-10 12-overload generic call
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)

		strings.write_string(&b, "declare function id<T>(x: T): T;\nconst nested30 = ")
		for _ in 0 ..< 30 {
			strings.write_string(&b, "id(")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< 30 {
			strings.write_string(&b, ")")
		}
		strings.write_string(&b, ";\nconst ok30: number = nested30;\n")

		for i in 0 ..< 11 {
			fmt.sbprintf(&b, "declare function ov<T extends {{ k%d: number }}>(x: T): T;\n", i)
		}
		strings.write_string(&b, "declare function ov<T>(x: T): T;\nconst nestedOv = ")
		for _ in 0 ..< 10 {
			strings.write_string(&b, "ov(")
		}
		strings.write_string(&b, "1")
		for _ in 0 ..< 10 {
			strings.write_string(&b, ")")
		}
		strings.write_string(&b, ";\nconst okOv: number = nestedOv;\nvoid ok30; void okOv;\n")

		t0 := time.now()
		res := _rtoh_check_single(t, strings.to_string(b))
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(t0))
		est_bytes := checker_estimated_bytes(res.checker)

		_rtoh_expect_no_errors(t, &res)
		testing.expectf(t, elapsed_ms < 500.0, "P0-1 nested calls/overloads took %.1fms (expected <500ms)", elapsed_ms)
		testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-1 calls/overloads used %d bytes (expected <64 MiB)", est_bytes)
		testing.expect(t, !res.checker.oom, "P0-1 calls/overloads must not OOM")
	}

	// 1b. Depth-25 nested generic TSX `<Box><Box>...</Box></Box>`
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)

		strings.write_string(&b, "declare namespace JSX { interface Element { kind: 'el'; } }\n")
		strings.write_string(&b, "declare function Box<T = unknown>(props: { children?: T }): JSX.Element;\n")
		strings.write_string(&b, "const tree = ")
		for _ in 0 ..< 25 {
			strings.write_string(&b, "<Box>")
		}
		strings.write_string(&b, "{1}")
		for _ in 0 ..< 25 {
			strings.write_string(&b, "</Box>")
		}
		strings.write_string(&b, ";\nconst okTree: JSX.Element = tree;\nvoid okTree;\n")

		t0 := time.now()
		res := _rtoh_check_single_tsx(t, strings.to_string(b))
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(t0))
		est_bytes := checker_estimated_bytes(res.checker)

		_rtoh_expect_no_errors(t, &res)
		testing.expectf(t, elapsed_ms < 500.0, "P0-1 TSX depth-25 took %.1fms (expected <500ms)", elapsed_ms)
		testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-1 TSX depth-25 used %d bytes (expected <64 MiB)", est_bytes)
		testing.expect(t, !res.checker.oom, "P0-1 TSX depth-25 must not OOM")
	}
}

// P0-2: Tuple doubling 28 steps (`GrowT<[]>`) + template string doubling 30 steps (`GrowS<[]>`).
// Exponential algebra growth must hit clean bounded caps without OOM or hang (< 500ms, < 64 MiB).
@(test)
test_redteam_p0_2_tuple_and_template_doubling_bounded :: proc(t: ^testing.T) {
	src := `
type GrowT<N extends unknown[], Acc extends unknown[] = [1]> =
  N["length"] extends 28 ? Acc : GrowT<[...N, 1], [...Acc, ...Acc]>;
type BigT = GrowT<[]>;
declare const bt: BigT;

type GrowS<N extends unknown[], Acc extends string = "a"> =
  N["length"] extends 30 ? Acc : GrowS<[...N, 1], ` + "`${Acc}${Acc}`" + `>;
type BigS = GrowS<[]>;
declare const bs: BigS;

void bt; void bs;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < 500.0, "P0-2 tuple/template doubling took %.1fms (expected <500ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-2 tuple/template doubling used %d bytes (expected <64 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "P0-2 must not OOM")
}

// P0-3: Branching recursive depth-100 (`Branch<number>`) + all 4 `#0001` mapped-recursion bypasses
// (mutual generic, fn/lit-wrapped, `as`-remapped, tuple/union) must stay bounded (< 500ms, < 64 MiB).
@(test)
test_redteam_p0_3_branching_recursive_and_mapped_bypasses :: proc(t: ^testing.T) {
	src := `
// Branching recursive depth-100
type Branch<T, D extends unknown[] = []> =
  D["length"] extends 100 ? T : [Branch<T, [...D, 1]>, Branch<T, [...D, 1]>];
declare const br: Branch<number>;

// Bypass 1: mutual generic mapped recursion
type MA<T> = { [K in keyof T]: MB<T[K]> };
type MB<T> = { [K in keyof T]: MA<T[K]> };
declare const m1: MA<{ a: number }>;

// Bypass 2: fn/lit-wrapped mapped recursion
type WrapFn<T> = { [K in keyof T]: () => WrapFn<T> };
declare const m2: WrapFn<{ a: number }>;

// Bypass 3: as-remapped mapped recursion
type Remap<T> = { [K in keyof T as ` + "`p_${string & K}`" + `]: Remap<T> };
declare const m3: Remap<{ a: number }>;

// Bypass 4: tuple/union mapped recursion
type TupMap<T> = { [K in keyof T]: [TupMap<T>] | null };
declare const m4: TupMap<{ a: number }>;

const check1: typeof m1 = m1;
const check2: typeof m2 = m2;
const check3: typeof m3 = m3;
const check4: typeof m4 = m4;
void br; void check1; void check2; void check3; void check4;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < 500.0, "P0-3 branching/mapped bypasses took %.1fms (expected <500ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P0-3 used %d bytes (expected <64 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "P0-3 must not OOM")
}

// P1-3: 15-step intersection doubler must stay cleanly bounded (< 500ms, < 64 MiB).
@(test)
test_redteam_p1_3_intersection_doubler_15_steps :: proc(t: ^testing.T) {
	src := `
type GrowI<N extends unknown[], A = { a: 1 }> =
  N["length"] extends 15 ? A : GrowI<[...N, 1], { left: A } & { right: A }>;
type BigI = GrowI<[]>;
declare const bi: BigI;
const okBi: BigI = bi;
void okBi;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < 500.0, "P1-3 intersection doubler took %.1fms (expected <500ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P1-3 used %d bytes (expected <64 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "P1-3 must not OOM")
}

// P1-4: 200x200 union-union inference must stay fast & bounded (< 500ms, < 64 MiB).
@(test)
test_redteam_p1_4_union_union_inference_200x200 :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "type U200 = ")
	for i in 0 ..< 200 {
		if i > 0 {
			strings.write_string(&b, " | ")
		}
		fmt.sbprintf(&b, "\"u%d\"", i)
	}
	strings.write_string(&b, ";\ntype V200 = ")
	for i in 0 ..< 200 {
		if i > 0 {
			strings.write_string(&b, " | ")
		}
		fmt.sbprintf(&b, "\"u%d\"", (i * 7) % 200)
	}
	strings.write_string(&b, ";\n")
	strings.write_string(&b, "declare function inferUnion<T>(a: T, b: T): T;\n")
	strings.write_string(&b, "declare const uVal: U200;\n")
	strings.write_string(&b, "declare const vVal: V200;\n")
	strings.write_string(&b, "const resUnion: U200 = inferUnion(uVal, vVal);\n")
	strings.write_string(&b, "void resUnion;\n")

	t0 := time.now()
	res := _rtoh_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 500.0, "P1-4 200x200 union inference took %.1fms (expected <500ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "P1-4 used %d bytes (expected <64 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "P1-4 must not OOM")
}

// RT-2 P0: Recursive homomorphic mapped type `Deep<T>` reverse-inferred against a cyclic
// multi-branch interface `Node { next: Node; left: Node; right: Node; }`.
// Previously caused unbounded mutual recursion -> SIGSEGV stack overflow; must now stay bounded
// (< 100ms, < 32 MiB, zero crash) and leave subsequent reverse inference working cleanly!
@(test)
test_redteam_rt2_p0_cyclic_homomorphic_reverse_infer_no_overflow :: proc(t: ^testing.T) {
	src := `
type Deep<T> = { [K in keyof T]: Deep<T[K]> };
interface Node { next: Node; left: Node; right: Node; }
declare function unwrap<T>(x: Deep<T>): T;
declare const n: Node;
const u = unwrap(n);
void u;

// Subsequent valid reverse inference must still succeed cleanly after cyclic cap!
type Boxed<T> = { [K in keyof T]: { v: T[K] } };
declare function unbox<T>(x: Boxed<T>): T;
const ok = unbox({ a: { v: 42 }, b: { v: "hi" } });
const okA: number = ok.a;
const okB: string = ok.b;
void okA;
void okB;
`
	t0 := time.now()
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	_rtoh_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 100.0, "RT-2 P0 cyclic reverse infer took %.1fms (expected <100ms)", elapsed_ms)
	testing.expectf(t, est_bytes < uint(32 * mem.Megabyte), "RT-2 P0 cyclic reverse infer used %d bytes (expected <32 MiB)", est_bytes)
	testing.expect(t, !res.checker.oom, "RT-2 P0 cyclic reverse infer must not OOM")
	testing.expect_value(t, res.checker.reverse_infer_depth, 0)
	testing.expect_value(t, res.checker.reverse_infer_steps, 0)
}

// RT-2 P1: `node_types` cache poisoning in expando functions (`f.x = ...`, `g.y = ...`)
// and hoisted arrow expression bodies must NEVER silence `cannot_find_name` diagnostics!
@(test)
test_redteam_rt2_p1_expando_and_hoisted_arrow_not_silenced :: proc(t: ^testing.T) {
	src := `
function f() {}
f.x = doesNotExist + 1;
const g = () => {};
g.y = doesNotExist2 + 1;
const useH = () => h();
const h = () => doesNotExist3 + 1;
void f;
void g;
void useH;
`
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)

	found_1 := false
	found_2 := false
	found_3 := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.tag == "cannot_find_name" {
			switch d.found {
			case "doesNotExist":
				found_1 = true
			case "doesNotExist2":
				found_2 = true
			case "doesNotExist3":
				found_3 = true
			}
		}
	}
	testing.expect(t, found_1, "expando `f.x = doesNotExist + 1` must report cannot_find_name for doesNotExist")
	testing.expect(t, found_2, "expando `g.y = doesNotExist2 + 1` must report cannot_find_name for doesNotExist2")
	testing.expect(t, found_3, "hoisted arrow `const h = () => doesNotExist3 + 1` must report cannot_find_name for doesNotExist3")
}

// RT-2 P1: Nested `check_expr` mid-instantiation or inside an active probe budget must NOT
// reset `c.instantiation_count` to 0, while top-level `check_expr` still resets cleanly.
@(test)
test_redteam_rt2_p1_check_expr_preserves_active_instantiation_budget :: proc(t: ^testing.T) {
	src := `const x = 1 + 2; void x;`
	res := _rtoh_check_single(t, src)
	defer check_memory_result_destroy(&res)
	_rtoh_expect_no_errors(t, &res)

	c := res.checker
	fid := binder.FILE_ID_NONE
	for meta, i in res.prog.files {
		if meta.path == "/redteam_oom.ts" {
			fid = binder.File_Id(i)
			break
		}
	}
	f := binder.get_file(c.pb, fid)
	testing.expect(t, f != nil && f.program != nil && len(f.program.body) > 0, "expected parsed program")
	if f == nil || f.program == nil || len(f.program.body) == 0 {
		return
	}
	vd, is_vd := f.program.body[0].(^ast.Variable_Declaration)
	testing.expect(t, is_vd && vd != nil && len(vd.declarations) > 0, "expected Variable_Declaration")
	if !is_vd || vd == nil || len(vd.declarations) == 0 {
		return
	}
	expr := vd.declarations[0].init
	expr_id := ast.expr_id(expr)

	// Clear cached type for `expr` so `check_expr` executes its entry reset logic.
	if int(fid) < len(c.node_types) && int(expr_id) < len(c.node_types[fid]) {
		c.node_types[fid][expr_id] = 0
	}

	// 1. Mid-instantiation (`instantiation_depth > 0`): must preserve `instantiation_count`.
	c.instantiation_depth = 1
	c.relater.probe_inst_limit = 0
	c.instantiation_count = 1234
	c.flow_state.eval_depth = 1
	_ = check_expr(c, fid, expr)
	testing.expectf(t, c.instantiation_count >= 1234, "expected instantiation_count >= 1234 mid-instantiation, got %d", c.instantiation_count)

	// 2. Active probe budget (`relater.probe_inst_limit > 0`): must preserve `instantiation_count`.
	c.instantiation_depth = 0
	c.relater.probe_inst_limit = 5000
	c.instantiation_count = 777
	_ = check_expr(c, fid, expr)
	testing.expectf(t, c.instantiation_count >= 777, "expected instantiation_count >= 777 under probe budget, got %d", c.instantiation_count)

	// 3. Top-level (`instantiation_depth == 0 && probe_inst_limit == 0`): resets `instantiation_count` to 0.
	c.instantiation_depth = 0
	c.relater.probe_inst_limit = 0
	c.instantiation_count = 999
	_ = check_expr(c, fid, expr)
	c.flow_state.eval_depth = 0
	testing.expect_value(t, c.instantiation_count, 0)
}

// P0 #2 Regression (Zustand `tests/devtools.test.tsx` exponential CFA/Flow_Call OOM & hang):
// Sequential chained/curried calls referencing shared bindings (`createStore(wrap(...))` +
// `expect(connector.connect).toHaveBeenCalledWith(...)`) previously triggered exponential
// `_get_call_effects_signature` -> `_eval_flow_expr_type` -> `check_expr` -> CFA recursion,
// especially when `Checker` was initialized with `diags == nil` (as in type-aware linting)
// or when an earlier call emitted an overload diagnostic (leaving `node_types` uncached).
// Must stay strictly O(N) (< 250ms, < 32 MiB, zero OOM) in BOTH `diags != nil` and `diags == nil` modes,
// while preserving assertion and `never`-returning dotted-name call effects!
@(test)
test_redteam_p0_sequential_flow_calls_and_nil_diags_cache_no_hang :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, `
interface Box<T> { get(): T; set(v: T): void; }
declare function wrap<T>(fn: () => T, opts?: { enabled?: boolean; name?: string; store?: string; foo?: string }): () => T;
declare function createStore<T>(init: () => T): Box<T>;
declare function createStore<T>(): (init: () => T) => Box<T>;
declare function expect<T>(v: T): {
  toHaveBeenCalledTimes(n: number): void;
  toHaveBeenNthCalledWith(n: number, ...args: unknown[]): void;
};
declare function assertDefined<T>(v: T | undefined): asserts v is T;
declare function failNever(): never;

const connector = { connect: (opts: unknown) => opts };

function testSequentialCalls() {
  const name1 = "g1";
  const name2 = "g2";
  const opt1 = { name: name1, store: "s1", foo: "b1" };
  const opt2 = { name: name2, store: "s2", foo: "b2" };
  const init1 = { count: 0 };
  const init2 = { count: 1 };
`)
	for i in 0 ..< 24 {
		fmt.sbprintf(&b, "  createStore(wrap(() => init%d, {{ enabled: true, ...opt%d }}));\n", (i % 2) + 1, (i % 2) + 1)
		fmt.sbprintf(&b, "  createStore<{{ count: number }}>()(wrap(() => init%d, {{ enabled: true, ...opt%d }}));\n", (i % 2) + 1, (i % 2) + 1)
		fmt.sbprintf(&b, "  expect(connector.connect).toHaveBeenCalledTimes(%d);\n", i + 1)
		fmt.sbprintf(&b, "  expect(connector.connect).toHaveBeenNthCalledWith(%d, {{ foo: opt%d.foo, name: name%d }});\n", i + 1, (i % 2) + 1, (i % 2) + 1)
	}
	strings.write_string(&b, `
  let maybeNum: number | undefined = 42;
  assertDefined(maybeNum);
  const definiteNum: number = maybeNum;
  void definiteNum;
}

function testNeverReturn(flag: boolean): number {
  if (flag) {
    failNever();
  }
  return 1;
}
void testSequentialCalls;
void testNeverReturn;
`)
	src := strings.to_string(b)

	// 1. Standard mode (`diags != nil`): fast, bounded, zero errors (assertion & never still work!).
	{
		t0 := time.now()
		res := _rtoh_check_single(t, src)
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(t0))
		est_bytes := checker_estimated_bytes(res.checker)

		_rtoh_expect_no_errors(t, &res)
		testing.expectf(t, elapsed_ms < 250.0, "sequential flow calls (diags != nil) took %.1fms (expected <250ms)", elapsed_ms)
		testing.expectf(t, est_bytes < uint(32 * mem.Megabyte), "sequential flow calls (diags != nil) used %d bytes (expected <32 MiB)", est_bytes)
		testing.expect(t, !res.checker.oom, "must not OOM")
	}

	// 2. Diagnostics-disabled mode (`diags == nil`, as used by `lint_checked_program`):
	//    MUST cache `node_types` and stay equally fast and bounded!
	{
		files := [1]program.Memory_File{{path = "/redteam_nil_diags.ts", content = src}}
		roots := [1]string{"/redteam_nil_diags.ts"}
		prog, _ := program.program_load_memory(files[:], roots[:], program.default_load_config(), context.allocator)
		testing.expect(t, prog != nil, "program_load_memory failed")
		if prog != nil {
			defer program.program_destroy(prog)
			chk: Checker
			init_err := checker_init(&chk, prog, nil, context.allocator)
			testing.expect_value(t, init_err, nil)
			if init_err == nil {
				defer checker_destroy(&chk)
				t0 := time.now()
				for meta in prog.files {
					if meta.kind == .Root {
						check_file(&chk, meta.file_id)
					}
				}
				elapsed_ms := time.duration_milliseconds(time.since(t0))
				est_bytes := checker_estimated_bytes(&chk)
				testing.expectf(t, elapsed_ms < 250.0, "sequential flow calls (diags == nil) took %.1fms (expected <250ms)", elapsed_ms)
				testing.expectf(t, est_bytes < uint(32 * mem.Megabyte), "sequential flow calls (diags == nil) used %d bytes (expected <32 MiB)", est_bytes)
				testing.expect(t, !chk.oom, "diags == nil mode must not OOM")
			}
		}
	}
}
