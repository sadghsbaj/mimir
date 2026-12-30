package checker

import "core:fmt"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w2_expect_diags_identical :: proc(t: ^testing.T, a, b: ^diag.Diag_Bag, label: string) {
	if len(a.items) != len(b.items) {
		for d, i in a.items {
			testing.expectf(t, false, "[%s] A[%d]: sid=%v span=%v code=%v tag=%q exp=%q got=%q", label, i, d.source_id, d.span, d.code, d.tag, d.expected, d.found)
		}
		for d, i in b.items {
			testing.expectf(t, false, "[%s] B[%d]: sid=%v span=%v code=%v tag=%q exp=%q got=%q", label, i, d.source_id, d.span, d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(
		t,
		len(a.items) == len(b.items),
		"[%s] diagnostic count mismatch: %d vs %d",
		label,
		len(a.items),
		len(b.items),
	)
	n := min(len(a.items), len(b.items))
	for i in 0 ..< n {
		da := a.items[i]
		db := b.items[i]
		testing.expectf(t, da.source_id == db.source_id, "[%s] diag[%d] source_id mismatch", label, i)
		testing.expectf(t, da.span == db.span, "[%s] diag[%d] span mismatch", label, i)
		testing.expectf(t, da.code == db.code, "[%s] diag[%d] code mismatch: %v vs %v", label, i, da.code, db.code)
		testing.expectf(t, da.tag == db.tag, "[%s] diag[%d] tag mismatch: %q vs %q", label, i, da.tag, db.tag)
		testing.expectf(t, da.expected == db.expected, "[%s] diag[%d] expected mismatch: %q vs %q", label, i, da.expected, db.expected)
		testing.expectf(t, da.found == db.found, "[%s] diag[%d] found mismatch: %q vs %q", label, i, da.found, db.found)
	}
}

@(private = "file")
_w2_has_diag :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, tag: string = "") -> bool {
	for d in bag.items {
		if d.code == code && (len(tag) == 0 || d.tag == tag) {
			return true
		}
	}
	return false
}

@(private = "file")
_w2_count_diag_found :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, tag: string, found: string) -> int {
	n := 0
	for d in bag.items {
		if d.code == code && d.tag == tag && d.found == found {
			n += 1
		}
	}
	return n
}

// -----------------------------------------------------------------------------
// 1. Red-Team M5: Multi-Thread Determinism (1 vs 2 vs 4 workers under speculative probes)
// -----------------------------------------------------------------------------

@(test)
test_w2_m5_multithread_speculative_probe_determinism :: proc(t: ^testing.T) {
	// Multiple files where callers invoke overloaded functions (triggering speculative `c.diags = nil`
	// probes) that lazily resolve module-level generic aliases and interfaces with real constraint
	// errors declared in sibling files. Regardless of worker partitioning (1 vs 2 vs 4 threads),
	// diagnostics MUST be 100% identical AND speculative non-matching overload callbacks must not leak.
	N :: 10
	owned_paths := make([]string, N)
	owned_srcs := make([]string, N)
	mem_files := make([]program.Memory_File, N)
	roots := make([]string, N)
	defer {
		for s in owned_paths { delete(s) }
		for s in owned_srcs { delete(s) }
		delete(owned_paths)
		delete(owned_srcs)
		delete(mem_files)
		delete(roots)
	}

	owned_paths[0] = fmt.aprint("/w2m5/constraints.ts")
	owned_srcs[0] = fmt.aprint(`
export type RequireString<T extends string> = T;
export interface Box<T extends string> { value: T; }
`)

	owned_paths[1] = fmt.aprint("/w2m5/bad_decls.ts")
	owned_srcs[1] = fmt.aprint(`
import type { RequireString, Box } from "./constraints";
export type BadAlias<A extends string = RequireString<number>> = { a: A };
export interface BadIface extends Box<number> { extra: boolean; }
`)

	owned_paths[2] = fmt.aprint("/w2m5/overloads.ts")
	owned_srcs[2] = fmt.aprint(`
import type { BadAlias, BadIface } from "./bad_decls";
export function pick(x: BadAlias, cb: (v: string) => number): number;
export function pick(x: BadIface, cb: (v: number) => string): string;
export function pick(x: unknown, cb: (v: any) => any): any { return cb(x); }
`)

	for i in 3 ..< N {
		owned_paths[i] = fmt.aprintf("/w2m5/caller_%d.ts", i)
		owned_srcs[i] = fmt.aprintf(`
import {{ pick }} from "./overloads";
import type {{ BadIface }} from "./bad_decls";
declare const bi: BadIface;
// Overload 1 (BadAlias) fails speculatively; overload 2 (BadIface) succeeds.
// The callback v.toFixed() is valid ONLY on overload 2 (number) and MUST NOT emit errors from overload 1!
export const out_%d: string = pick(bi, (v) => v.toFixed(2));
`, i)
	}

	for i in 0 ..< N {
		mem_files[i] = program.Memory_File{path = owned_paths[i], content = owned_srcs[i]}
		roots[i] = owned_paths[i]
	}

	prog, ok := program.program_load_memory(mem_files, roots)
	if !ok && prog != nil {
		for d in prog.diags.items {
			testing.expectf(t, false, "unexpected load diag: code=%v tag=%q exp=%q got=%q", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, ok, "program load failed")
	defer program.program_destroy(prog)

	bag1, bag2, bag4: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag1, diag.Bag_Options{unlimited = true}), nil)
	testing.expect_value(t, diag.bag_init(&bag2, diag.Bag_Options{unlimited = true}), nil)
	testing.expect_value(t, diag.bag_init(&bag4, diag.Bag_Options{unlimited = true}), nil)
	defer {
		diag.bag_destroy(&bag1)
		diag.bag_destroy(&bag2)
		diag.bag_destroy(&bag4)
	}

	opts1 := DEFAULT_CHECK_POOL_OPTIONS; opts1.worker_count = 1
	opts2 := DEFAULT_CHECK_POOL_OPTIONS; opts2.worker_count = 2
	opts4 := DEFAULT_CHECK_POOL_OPTIONS; opts4.worker_count = 4

	_, _ = check_program_parallel(prog, &bag1, opts1)
	_, _ = check_program_parallel(prog, &bag2, opts2)
	_, _ = check_program_parallel(prog, &bag4, opts4)

	// Both real constraint errors in bad_decls.ts MUST be present (never swallowed by speculative probe),
	// and zero spurious callback errors from overload 1!
	testing.expect(t, _w2_has_diag(&bag1, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "type_arg_constraint"), "expected T3144 from bad_decls.ts")
	testing.expect(t, !_w2_has_diag(&bag1, diag.DIAG_T_PROPERTY_NOT_EXIST), "speculative overload 1 must not leak property_not_exist")

	_w2_expect_diags_identical(t, &bag1, &bag2, "M5 1 vs 2 workers")
	_w2_expect_diags_identical(t, &bag1, &bag4, "M5 1 vs 4 workers")
}

@(test)
test_w2_m5_cross_file_budget_isolation :: proc(t: ^testing.T) {
	files := []program.Memory_File{
		{path = "/xf/a.ts", content = "export const a: number = 1;"},
		{path = "/xf/b.ts", content = "import { a } from './a'; export const b: number = a + 1;"},
	}
	res := check_memory_files(files, []string{"/xf/a.ts", "/xf/b.ts"})
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.ok, "expected clean check")

	c := res.checker
	file_a := binder.File_Id(0)
	file_b := binder.File_Id(1)
	c.cur_file = file_b
	c.instantiation_count = 123
	c.file_instantiation_count = 456
	c.file_relation_steps = 789
	c.cross_file_instantiation_count = 0
	c.cross_file_relation_steps = 0
	c.cross_file_budget_depth = 0

	// Entering cross-file budget isolates file_b's counters while charging cross_file counters.
	g := _enter_cross_file_budget(c, file_a)
	testing.expect(t, g.active, "cross-file budget guard must activate for different file")
	c.instantiation_count += 5000
	c.file_instantiation_count += 5000
	c.file_relation_steps += 9000
	_exit_cross_file_budget(c, g)

	testing.expect_value(t, c.instantiation_count, 123)
	testing.expect_value(t, c.file_instantiation_count, 456)
	testing.expect_value(t, c.file_relation_steps, 789)
	testing.expect_value(t, c.cross_file_instantiation_count, 5000)
	testing.expect_value(t, c.cross_file_relation_steps, 9000)

	// Same-file guard is a no-op.
	g_same := _enter_cross_file_budget(c, file_b)
	testing.expect(t, !g_same.active, "same-file guard must not activate")

	// Once cross-file safety cap is exhausted, guard stops isolating so runaway recursion terminates.
	c.cross_file_instantiation_count = CROSS_FILE_INSTANTIATION_BUDGET
	g_cap := _enter_cross_file_budget(c, file_a)
	testing.expect(t, !g_cap.active, "guard must respect CROSS_FILE_INSTANTIATION_BUDGET safety cap")
}

// -----------------------------------------------------------------------------
// 2. Red-Team M6: Base Constraint Cycle Epoch Prevents Cache Poisoning
// -----------------------------------------------------------------------------

@(test)
test_w2_m6_base_constraint_cycle_epoch_no_cache_poisoning :: proc(t: ^testing.T) {
	files := []program.Memory_File{
		{path = "/m6.ts", content = "export const ok = 1;"},
	}
	res := check_memory_files(files, []string{"/m6.ts"})
	defer check_memory_result_destroy(&res)

	c := res.checker
	// Create a synthetic type parameter T constrained to string, and wrap it in a Union `T | number`.
	tp_id, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"), ct.TYPE_STRING)
	testing.expect_value(t, tp_err, nil)
	u_id, u_err := ct.make_union2(&c.store, tp_id, ct.TYPE_NUMBER)
	testing.expect_value(t, u_err, nil)

	// 1. Depth cutoff (`depth >= 8`) MUST bump `base_constraint_cycle_epoch` and NOT memoize.
	ep0 := c.base_constraint_cycle_epoch
	cutoff := false
	r_depth := _get_base_constraint_type_depth(c, tp_id, 8, &cutoff)
	testing.expect_value(t, r_depth, tp_id)
	testing.expect(t, cutoff, "depth >= 8 must set hit_cutoff")
	testing.expect(t, c.base_constraint_cycle_epoch > ep0, "depth >= 8 must increment base_constraint_cycle_epoch")
	_, in_memo0 := _steady_type_map_get(&c.base_constraint_memo, tp_id)
	testing.expect(t, !in_memo0, "depth-truncated result must NOT be cached in base_constraint_memo")

	// 2. Active-stack cycle cutoff MUST bump `base_constraint_cycle_epoch` so an outer wrapper `T | number`
	//    computing its constraint while `T` is active NEVER permanently caches the cycle-truncated `T | number`!
	c.base_constraint_active[0] = tp_id
	c.base_constraint_active_len = 1
	ep1 := c.base_constraint_cycle_epoch
	_ = get_base_constraint_type(c, u_id)
	c.base_constraint_active_len = 0

	testing.expect(t, c.base_constraint_cycle_epoch > ep1, "cycle cutoff must increment base_constraint_cycle_epoch")
	_, in_memo1 := _steady_type_map_get(&c.base_constraint_memo, u_id)
	testing.expect(t, !in_memo1, "outer union wrapping a cycle-truncated member must NOT poison base_constraint_memo")

	// Now resolving `u_id` cleanly MUST produce `string | number`!
	expected_u, _ := ct.make_union2(&c.store, ct.TYPE_STRING, ct.TYPE_NUMBER)
	clean_res := get_base_constraint_type(c, u_id)
	testing.expect_value(t, clean_res, expected_u)

	// 3. Active-stack overflow cutoff MUST also bump `base_constraint_cycle_epoch` (use fresh unmemoized tp2).
	tp2_id, tp2_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "U"), ct.TYPE_NUMBER)
	testing.expect_value(t, tp2_err, nil)
	c.base_constraint_active_len = len(c.base_constraint_active)
	ep2 := c.base_constraint_cycle_epoch
	cutoff2 := false
	_ = _get_base_constraint_type_depth(c, tp2_id, 0, &cutoff2)
	c.base_constraint_active_len = 0
	testing.expect(t, cutoff2, "full active stack must set hit_cutoff")
	testing.expect(t, c.base_constraint_cycle_epoch > ep2, "full active stack must increment base_constraint_cycle_epoch")
}

// -----------------------------------------------------------------------------
// 3. Red-Team M7: Soundness of `T3143 type_not_generic` on `type MyAny = any`
// -----------------------------------------------------------------------------

@(test)
test_w2_m7_type_not_generic_any_alias_vs_shorthand_ambient :: proc(t: ^testing.T) {
	// Positive 1: valid user `type MyAny = any; let x: MyAny<number>;` MUST emit T3143.
	{
		files := []program.Memory_File{
			{path = "/m7_pos1.ts", content = `
type MyAny = any;
let x: MyAny<number>;
`},
		}
		res := check_memory_files(files, []string{"/m7_pos1.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_diag(&res.diags, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic"), "MyAny<number> must emit T3143 type_not_generic")
	}

	// Positive 2: inside a deferred conditional branch (`type_node_members.odin`), `MyAny<number>` MUST emit T3143.
	{
		files := []program.Memory_File{
			{path = "/m7_pos2.ts", content = `
type MyAny = any;
type Check<T> = T extends string ? MyAny<number> : never;
`},
		}
		res := check_memory_files(files, []string{"/m7_pos2.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_diag(&res.diags, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic"), "deferred conditional MyAny<number> must emit T3143 type_not_generic")
	}

	// Negative 1: shorthand ambient module import MUST NOT emit T3143.
	{
		files := []program.Memory_File{
			{path = "/m7_ambient.d.ts", content = `declare module "untyped-mod";`},
			{path = "/m7_neg1.ts", content = `
import Untyped from "untyped-mod";
export let y: Untyped<number>;
`},
		}
		res := check_memory_files(files, []string{"/m7_ambient.d.ts", "/m7_neg1.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, !_w2_has_diag(&res.diags, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic"), "shorthand ambient module import must not emit T3143")
	}

	// Negative 2: unresolved import alias MUST NOT emit cascading T3143.
	{
		files := []program.Memory_File{
			{path = "/m7_neg2.ts", content = `
import type { Missing } from "./does-not-exist";
export let z: Missing<number>;
`},
		}
		res := check_memory_files(files, []string{"/m7_neg2.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, !_w2_has_diag(&res.diags, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic"), "unresolved import alias must not emit cascading T3143")
	}
}

// -----------------------------------------------------------------------------
// 4. Red-Team S4: `_tuple_apparent_element_type` Depth Guard
// -----------------------------------------------------------------------------

@(test)
test_w2_s4_tuple_apparent_element_type_depth_guard :: proc(t: ^testing.T) {
	files := []program.Memory_File{
		{path = "/s4.ts", content = `export type Nested<T extends unknown[]> = [number, ...[string, ...T]];`},
	}
	res := check_memory_files(files, []string{"/s4.ts"})
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.ok, "expected clean check")

	c := res.checker
	tp_id, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"), make_array_type(c, ct.TYPE_UNKNOWN, false))
	inner_tup, _ := ct.make_tuple_type(&c.store, []ct.Type_Id{ct.TYPE_STRING, tp_id}, []ct.Tuple_Elem_Flags{{}, {.Variadic}})
	outer_tup, _ := ct.make_tuple_type(&c.store, []ct.Type_Id{ct.TYPE_NUMBER, inner_tup}, []ct.Tuple_Elem_Flags{{}, {.Variadic}})

	// At depth 16 cutoff: returns TYPE_ANY safely without recursing.
	testing.expect_value(t, _tuple_apparent_element_type(c, outer_tup, 16), ct.TYPE_ANY)

	// At depth 0: computes normal union containing `number` and `string`.
	el := _tuple_apparent_element_type(c, outer_tup, 0)
	testing.expect(t, el != ct.TYPE_ANY && el != ct.TYPE_NONE && el != ct.TYPE_ERROR, "normal nested tuple element type should resolve")
}

// -----------------------------------------------------------------------------
// 5. Pool D6: Stale `Type_Reference` Materialization During `pending_heritage_merges`
// -----------------------------------------------------------------------------

@(test)
test_w2_d6_stale_type_reference_pending_heritage_rematerialization :: proc(t: ^testing.T) {
	// Mutually referencing generic base/derived hierarchy (drizzle-orm pattern):
	// `QueryBase` references `PgSelect<T>` while `QueryBase` is mid-resolution,
	// forcing `PgSelect<number>` to materialize while `PgSelect`'s heritage merge from `QueryBase`
	// is still pending. Once `QueryBase` completes, `PgSelect<number>` MUST be invalidated and
	// re-materialized so inherited `leftJoin` and `where` are fully visible!
	files := []program.Memory_File{
		{path = "/d6.ts", content = `
export class QueryBase<T> {
	asSelect(): PgSelect<number> {
		return null as any;
	}
	leftJoin(table: string): this {
		return this;
	}
	where(cond: boolean): T {
		return null as any;
	}
}

export class PgSelect<T> extends QueryBase<T> {
	limit(n: number): this {
		return this;
	}
}

declare const q: QueryBase<string>;
const sel = q.asSelect();
export const ok1 = sel.leftJoin("users").limit(10).where(true);
export const ok2: number = ok1;
`},
	}
	res := check_memory_files(files, []string{"/d6.ts"})
	defer check_memory_result_destroy(&res)
	testing.expectf(t, res.ok, "expected 0 errors on re-materialized Type_Reference, got %d", len(res.diags.items))

	// Negative check: accessing a genuinely missing method still reports T3137.
	neg_files := []program.Memory_File{
		{path = "/d6_neg.ts", content = `
export class QueryBase<T> {
	asSelect(): PgSelect<number> { return null as any; }
	leftJoin(table: string): this { return this; }
}
export class PgSelect<T> extends QueryBase<T> {
	limit(n: number): this { return this; }
}
declare const q: QueryBase<string>;
const bad = q.asSelect().doesNotExist();
`},
	}
	neg_res := check_memory_files(neg_files, []string{"/d6_neg.ts"})
	defer check_memory_result_destroy(&neg_res)
	testing.expect(t, _w2_has_diag(&neg_res.diags, diag.DIAG_T_PROPERTY_NOT_EXIST), "missing method must still emit T3137")
}

// -----------------------------------------------------------------------------
// 6. Pool P1: Heritage & Qualified-Name Unresolved Import Cascades
// -----------------------------------------------------------------------------

@(test)
test_w2_p1_unresolved_import_heritage_and_qualified_name :: proc(t: ^testing.T) {
	// Positive: interface extends unresolved `import type` must NOT emit T3119 `type_only_import_as_value`,
	// and qualified type name rooted at unresolved import must NOT emit T3116 `cannot_find_type`.
	{
		files := []program.Memory_File{
			{path = "/p1.ts", content = `
import type { Coords, DurationParser } from "missing-external-pkg";
export interface Pos extends Coords {
	z: number;
}
export type Opts = DurationParser.Options<string>;
`},
		}
		res := check_memory_files(files, []string{"/p1.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, !_w2_has_diag(&res.diags, diag.DIAG_T_TYPE_ONLY_VALUE), "interface extends unresolved type-only import must not emit T3119")
		testing.expect(t, !_w2_has_diag(&res.diags, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type"), "qualified name on unresolved import must not emit cascading T3116")
	}

	// Negative: qualified type name on a RESOLVED namespace with a missing member MUST STILL emit T3116!
	{
		files := []program.Memory_File{
			{path = "/p1_real.ts", content = `export namespace RealNs { export interface Valid { x: number; } }`},
			{path = "/p1_neg.ts", content = `
import { RealNs } from "./p1_real";
export type Bad = RealNs.MissingMember;
`},
		}
		res := check_memory_files(files, []string{"/p1_real.ts", "/p1_neg.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_diag(&res.diags, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type"), "missing member on resolved namespace must still emit T3116")
	}
}

// -----------------------------------------------------------------------------
// 7. Pool P9b: Deduplicate Missing Global Type Diagnostics Across Multi-File Program
// -----------------------------------------------------------------------------

@(test)
test_w2_p9b_dedup_missing_global_type_across_files :: proc(t: ^testing.T) {
	files := []program.Memory_File{
		{path = "/p9b/u1.ts", content = `export function fu1() { using a = {} as any; return a; }`},
		{path = "/p9b/u2.ts", content = `export function fu2() { using b = {} as any; return b; }`},
		{path = "/p9b/au1.ts", content = `export async function fau1() { await using c = {} as any; return c; }`},
		{path = "/p9b/au2.ts", content = `export async function fau2() { await using d = {} as any; return d; }`},
		{path = "/p9b_libs/lib.es5.d.ts", content = `interface Array<T> {} interface Boolean {} interface Function {} interface IArguments {} interface Number {} interface Object {} interface RegExp {} interface String {} interface Promise<T> {}`},
	}
	cfg := program.default_load_config()
	cfg.base_dir = "/p9b"
	cfg.lib_dir = "/p9b_libs"
	cfg.options.lib = []string{"es5"}
	cfg.options.present += {.Lib}
	res := check_memory_files(files, []string{"/p9b/u1.ts", "/p9b/u2.ts", "/p9b/au1.ts", "/p9b/au2.ts"}, cfg)
	defer check_memory_result_destroy(&res)

	disp_cnt := _w2_count_diag_found(&res.diags, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_global_type", "Disposable")
	adisp_cnt := _w2_count_diag_found(&res.diags, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_global_type", "AsyncDisposable")
	testing.expect_value(t, disp_cnt, 1)
	testing.expect_value(t, adisp_cnt, 1)
}

// -----------------------------------------------------------------------------
// 8. Pool P10a: Lazy Local-Var `cur_this_type` Isolation Inside Nested Method
// -----------------------------------------------------------------------------

@(test)
test_w2_p10a_lazy_local_var_this_type_isolation :: proc(t: ^testing.T) {
	// Positive (yup pattern): `min()` has no explicit return annotation so return inference
	// inspects `return this.test({ test(this: TestContext, value) { return value >= limit; } })`
	// while `cur_this_type == TestContext`, lazily resolving `let limit = this.prep(min)`.
	// `this` inside `let limit = this.prep(min)` MUST be `NumberSchema`, NOT `TestContext`!
	{
		files := []program.Memory_File{
			{path = "/p10a_pos.ts", content = `
interface TestContext {
	path: string;
}
interface TestConfig {
	test(this: TestContext, value: number): boolean;
}
class NumberSchema {
	prep(v: number): number {
		return v;
	}
	test(cfg: TestConfig): this {
		return this;
	}
	min(minVal: number) {
		let limit = this.prep(minVal);
		return this.test({
			test(this: TestContext, value: number) {
				const okNum: number = limit;
				return value >= okNum && this.path.length > 0;
			},
		});
	}
}
export const s = new NumberSchema().min(5);
`},
		}
		res := check_memory_files(files, []string{"/p10a_pos.ts"})
		defer check_memory_result_destroy(&res)
		testing.expectf(t, res.ok, "expected 0 errors for lazy local var this isolation, got %d", len(res.diags.items))
	}

	// Negative: if `this.prep()` returns `string`, assigning `limit` to `number` MUST fail with T3131.
	{
		files := []program.Memory_File{
			{path = "/p10a_neg.ts", content = `
interface TestContext { path: string; }
interface TestConfig { test(this: TestContext, value: number): boolean; }
class StrSchema {
	prep(v: number): string { return String(v); }
	test(cfg: TestConfig): this { return this; }
	min(minVal: number) {
		let limit = this.prep(minVal);
		return this.test({
			test(this: TestContext, value: number) {
				const bad: number = limit;
				return value > 0 && bad > 0;
			},
		});
	}
}
`},
		}
		res := check_memory_files(files, []string{"/p10a_neg.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_diag(&res.diags, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "string limit assigned to number must emit T3131")
	}
}

// -----------------------------------------------------------------------------
// 9. Pool P10d: Parenthesized Function Expando in Variable Declaration
// -----------------------------------------------------------------------------

@(test)
test_w2_p10d_parenthesized_function_expando :: proc(t: ^testing.T) {
	// Positive (radashi pattern): `const trigger = (throttled.trigger = () => "ok")`.
	{
		files := []program.Memory_File{
			{path = "/p10d_pos.ts", content = `
export function makeThrottled() {
	function throttled() { return 42; }
	const trigger = (throttled.trigger = () => "ok");
	const s: string = throttled.trigger();
	const s2: string = trigger();
	return { throttled, s, s2 };
}
`},
		}
		res := check_memory_files(files, []string{"/p10d_pos.ts"})
		defer check_memory_result_destroy(&res)
		testing.expectf(t, res.ok, "expected 0 errors for parenthesized function expando, got %d", len(res.diags.items))
	}

	// Negative: expando property preserves exact type `() => string` (not `any`), so assigning to `number` fails!
	{
		files := []program.Memory_File{
			{path = "/p10d_neg.ts", content = `
export function makeThrottled() {
	function throttled() { return 42; }
	const trigger = (throttled.trigger = () => "ok");
	const bad: number = throttled.trigger();
	return { bad, trigger };
}
`},
		}
		res := check_memory_files(files, []string{"/p10d_neg.ts"})
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2_has_diag(&res.diags, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "string expando return assigned to number must emit T3131")
	}
}
