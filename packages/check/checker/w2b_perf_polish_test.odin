#+vet explicit-allocators
package checker

import "core:log"
import "core:mem"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_w2b_check :: proc(src: string, cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w2b_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_w2b_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_w2b_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Perf RC-1A: `keyof` over Recursive Conditional Overloads (`type-fest`)
// =============================================================================

@(test)
test_w2b_rc1a_keyof_recursive_conditional_overloads_terminates :: proc(t: ^testing.T) {
	// Models `type-fest`'s `Overloads` + `OverloadParameters` pattern where `keyof` wraps a
	// self-referential conditional type inside relation probes. Must terminate quickly without
	// runaway recursion, while preserving sound `keyof` conditional assignability.
	res := _w2b_check(`
type LastOverload<T> = T extends { (...args: infer A): infer R } ? (...args: A) => R : never;
type CollectOverloads<T, Acc extends unknown[] = []> =
	[T] extends [never]
		? Acc
		: T extends { (...args: infer A): infer R }
			? CollectOverloads<Exclude<T, (...args: A) => R>, [...Acc, (...args: A) => R]>
			: Acc;

type OverloadKeys<T> = keyof CollectOverloads<T>;

function testOverloadKeys<T>(k: OverloadKeys<T>) {
	const x: keyof CollectOverloads<T> = k;
	void x;
}

type CondObj<T> = T extends string ? { a: number; b: string } : { a: number; c: boolean };
function acceptSharedKey<T>() {
	const ok: keyof CondObj<T> = "a";
	void ok;
}
void testOverloadKeys;
void acceptSharedKey;
`)
	defer check_memory_result_destroy(&res)
	if _w2b_error_count(&res) != 0 {
		_w2b_log_diags(&res)
	}
	testing.expect_value(t, _w2b_error_count(&res), 0)
}

@(test)
test_w2b_rc1a_is_deeply_nested_unwraps_index_type :: proc(t: ^testing.T) {
	// Direct invariant test: `is_deeply_nested_type` must unwrap `.Index` (`keyof X`)
	// via `_recursion_identity_target` so repeated `Index(Cond)` frames on `target_stack`
	// trigger the nesting cutoff.
	res := _w2b_check(`
type RecCond<T> = T extends string ? RecCond<T[]> : { a: 1 };
type K<T> = keyof RecCond<T>;
declare const x: K<unknown>;
void x;
`)
	defer check_memory_result_destroy(&res)
	c := res.checker
	// Create 7 distinct `.Index` types wrapping distinct instantiations of the same generic
	// `.Object` reference (`Gen<string>`, `Gen<Gen<string>>`, ...) to verify `.Index` unwrapping
	// in `_recursion_identity_target` and `is_deeply_nested_type`.
	gen_shell, _ := ct.make_object_type(&c.store, {}, binder.Symbol_Id(1))
	stack: [7]ct.Type_Id
	cur_arg := ct.TYPE_STRING
	for i in 0 ..< 7 {
		args := [1]ct.Type_Id{cur_arg}
		ref_id, _ := ct.make_type_reference(&c.store, gen_shell, args[:])
		idx_id, _ := ct.make_index_type(&c.store, ref_id)
		stack[i] = idx_id
		cur_arg = ref_id
	}
	testing.expect_value(t, _recursion_identity_target(c, stack[6]) != stack[6], true)
	testing.expect(
		t,
		is_deeply_nested_type(c, stack[6], stack[:], 6),
		"is_deeply_nested_type must detect >= 6 repeated .Index-wrapped generic targets",
	)
}

// =============================================================================
// 2. Perf RC-1B: Cyclic Variadic Tuple / Union Recursion Guard
// =============================================================================

@(test)
test_w2b_rc1b_cyclic_variadic_tuple_union_terminates_and_exact :: proc(t: ^testing.T) {
	// Previously `_extract_variadic_elem_type` <-> `_tuple_element_union` <-> `_unwrap_tuple_rest_elem`
	// reset `depth = 0` on every Tuple -> Union -> Tuple hop (2^30 blowup).
	// Must terminate instantaneously AND compute the exact union fixed point (`string | number`).
	res_ok := _w2b_check(`
type RecTuple = [string, ...RecTuple] | [number, ...RecTuple];
type MultiRec =
	| ["a", ...MultiRec]
	| ["b", ...MultiRec]
	| ["c", ...MultiRec]
	| ["d", ...MultiRec];

declare const rt: RecTuple;
const arrOk: (string | number)[] = rt;
const objOk: { length: number } = rt;

declare const mr: MultiRec;
const mArrOk: ("a" | "b" | "c" | "d")[] = mr;
void arrOk;
void objOk;
void mArrOk;
`)
	defer check_memory_result_destroy(&res_ok)
	if _w2b_error_count(&res_ok) != 0 {
		_w2b_log_diags(&res_ok)
	}
	testing.expect_value(t, _w2b_error_count(&res_ok), 0)

	// Negative check: `RecTuple` is NOT assignable to `boolean[]` (proves union fixed point didn't collapse to `never`/`any`).
	res_bad := _w2b_check(`
type RecTuple = [string, ...RecTuple] | [number, ...RecTuple];
declare const rt: RecTuple;
const arrBad: boolean[] = rt;
void arrBad;
`)
	defer check_memory_result_destroy(&res_bad)
	testing.expect(t, _w2b_error_count(&res_bad) > 0, "cyclic variadic tuple must still reject incompatible array element type")
}

// =============================================================================
// 3. Perf RC-2: Worker Reuse Across Benign `instantiation_limit_hits`
// =============================================================================

@(test)
test_w2b_rc2_pool_reuses_worker_on_benign_instantiation_limit_hits :: proc(t: ^testing.T) {
	// File 1 triggers a benign instantiation depth limit (`instantiation_limit_hits > 0`),
	// while files 2..4 are normal files (one with an intentional type error).
	// Worker must NOT be destroyed/re-initialized (`budget_resets == 0`), and subsequent files
	// must check cleanly with zero cross-file poisoning!
	files := [4]program.Memory_File{
		{
			path = "/f1_deep.ts",
			content = `
type DeepWrap<T, N extends unknown[] = []> = N["length"] extends 100
	? T
	: DeepWrap<[T], [...N, 1]>;
export type DeepRes = DeepWrap<string>;
export const deepVal: number = 1;
`,
		},
		{
			path = "/f2_ok.ts",
			content = `
import { deepVal } from "./f1_deep";
export const doubled: number = deepVal + 1;
`,
		},
		{
			path = "/f3_err.ts",
			content = `
import { doubled } from "./f2_ok";
export const bad: string = doubled;
`,
		},
		{
			path = "/f4_ok.ts",
			content = `
export interface Clean { id: string; count: number }
export const c: Clean = { id: "ok", count: 42 };
`,
		},
	}
	roots := [4]string{"/f1_deep.ts", "/f2_ok.ts", "/f3_err.ts", "/f4_ok.ts"}

	prog, ok := program.program_load_memory(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
	testing.expect(t, ok, "program_load_memory failed")
	defer program.program_destroy(prog)

	ref_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&ref_bag, diag.Bag_Options{unlimited = true}, context.allocator), mem.Allocator_Error.None)
	defer diag.bag_destroy(&ref_bag)
	ref_ok := check_program(prog, &ref_bag, context.allocator)

	par_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&par_bag, diag.Bag_Options{unlimited = true}, context.allocator), mem.Allocator_Error.None)
	defer diag.bag_destroy(&par_bag)
	par_ok, stats := check_program_parallel(prog, &par_bag, Check_Pool_Options{
		worker_count            = 1,
		memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
		use_fennel_partitioning = true,
	}, context.allocator)

	testing.expect_value(t, stats.files_checked, 4)
	testing.expect_value(t, stats.budget_resets, 0)
	testing.expect_value(t, par_ok, ref_ok)
	testing.expect_value(t, len(par_bag.items), len(ref_bag.items))
	testing.expect(t, len(par_bag.items) >= 1, "expected intentional error in /f3_err.ts")
}

// =============================================================================
// 4. Perf RC-3B: Defer `_check_type_param_default_constraint` in Speculative Probes
// =============================================================================

@(test)
test_w2b_rc3b_deferred_default_constraint_emits_deterministically :: proc(t: ^testing.T) {
	// `BadDefault` has an invalid default type parameter (`string` does not satisfy `number`),
	// and is first referenced inside a speculative conditional probe.
	// Deferring the check to `pending_constraint_checks` must still emit TS2344 deterministically
	// at top-level drain, leaving `pending_constraint_checks` empty.
	res_bad := _w2b_check(`
type Probe<X> = X extends BadDefault ? 1 : 0;
type BadDefault<T extends number = string> = { value: T };
export type R = Probe<{ value: number }>;
`)
	defer check_memory_result_destroy(&res_bad)
	testing.expect(
		t,
		_w2b_has_code(&res_bad, diag.DIAG_T_TYPE_ARG_CONSTRAINT),
		"deferred default constraint violation must still emit TS2344 (DIAG_T_TYPE_ARG_CONSTRAINT)",
	)
	testing.expect_value(t, len(res_bad.checker.pending_constraint_checks), 0)

	// Valid default referenced inside a speculative conditional probe must pass cleanly with 0 errors.
	res_ok := _w2b_check(`
type Probe<X> = X extends GoodDefault ? 1 : 0;
type GoodDefault<T extends { id: string } = { id: string; extra: number }> = { value: T };
export type R = Probe<{ value: { id: string; extra: number } }>;
const ok: R = 1;
void ok;
`)
	defer check_memory_result_destroy(&res_ok)
	if _w2b_error_count(&res_ok) != 0 {
		_w2b_log_diags(&res_ok)
	}
	testing.expect_value(t, _w2b_error_count(&res_ok), 0)
	testing.expect_value(t, len(res_ok.checker.pending_constraint_checks), 0)
}

// =============================================================================
// 5. Perf RC-5A: Deferred Mapped/Intersection Recursion & Optional Conflict Guard
// =============================================================================

@(test)
test_w2b_rc5a_recursive_mapped_intersection_terminates_and_preserves_checks :: proc(t: ^testing.T) {
	// Models `drizzle-orm`'s recursive mapped/intersection schema expansion against an indexed object.
	res_ok := _w2b_check(`
type DeepSchema<T> = {
	[K in keyof T]: DeepSchema<T[K]> & { __meta?: string };
};
function acceptRecord<T>(s: DeepSchema<T>) {
	const r: Record<string, unknown> = s;
	void r;
}
void acceptRecord;
`)
	defer check_memory_result_destroy(&res_ok)
	if _w2b_error_count(&res_ok) != 0 {
		_w2b_log_diags(&res_ok)
	}
	testing.expect_value(t, _w2b_error_count(&res_ok), 0)

	// Genuine optional property conflict in an intersection must still be rejected at normal depth.
	res_bad := _w2b_check(`
interface Target {
	a: string;
	opt?: number;
}
declare const src: { a: string } & { opt?: string };
const t: Target = src;
void t;
`)
	defer check_memory_result_destroy(&res_bad)
	testing.expect(t, _w2b_error_count(&res_bad) > 0, "optional property conflict in intersection must still be rejected")
}

// =============================================================================
// 6. Perf RC-5B: Lazy False-Branch in Step 5d Conditional Relation
// =============================================================================

@(test)
test_w2b_rc5b_step5d_lazy_false_branch_soundness_and_termination :: proc(t: ^testing.T) {
	// Both branches relate to `string` -> valid!
	res_ok := _w2b_check(`
type PickOrFallback<TP extends Record<string, string>, TD extends Record<string, string>, K extends keyof TD> =
	K extends keyof TP ? TP[K] : TD[K];

function okFn<TP extends Record<string, string>, TD extends Record<string, string>, K extends keyof TD>(
	v: PickOrFallback<TP, TD, K>,
) {
	const s: string = v;
	void s;
}
void okFn;
`)
	defer check_memory_result_destroy(&res_ok)
	if _w2b_error_count(&res_ok) != 0 {
		_w2b_log_diags(&res_ok)
	}
	testing.expect_value(t, _w2b_error_count(&res_ok), 0)

	// True branch fails (`number` not assignable to `string`) -> must reject cleanly (false branch skipped lazily).
	res_bad := _w2b_check(`
type BadBranch<T> = T extends string ? number : string;
function badFn<T>(v: BadBranch<T>) {
	const s: string = v;
	void s;
}
void badFn;
`)
	defer check_memory_result_destroy(&res_bad)
	testing.expect(t, _w2b_error_count(&res_bad) > 0, "Step 5d must reject when true branch fails to relate to target")

	// Deeply nested deferred conditional chain must terminate cleanly without exponential false-branch explosion.
	res_deep := _w2b_check(`
type DeepCond<T, U> =
	T extends 1 ? DeepCond<U, T> :
	T extends 2 ? DeepCond<U, T> :
	T extends 3 ? DeepCond<U, T> :
	string;
function deepFn<T, U>(v: DeepCond<T, U>) {
	const ok: unknown = v;
	void ok;
}
void deepFn;
`)
	defer check_memory_result_destroy(&res_deep)
	if _w2b_error_count(&res_deep) != 0 {
		_w2b_log_diags(&res_deep)
	}
	testing.expect_value(t, _w2b_error_count(&res_deep), 0)
}
