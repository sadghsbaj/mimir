package checker

import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import ct "mimir_check:types"

@(test)
test_w1_conditional_infer_scope_remeda_and_typebox :: proc(t: ^testing.T) {
	// Pool R2 (Remeda DataLastBuilder) + Pool T2 (TypeBox StaticType):
	// `infer` params inside `extends` MUST NOT shadow outer aliases/type params in `check_type` or `false_type`.
	src := `
type MyParameters<T extends (...args: any) => any> =
	T extends (...args: infer P) => any ? P : never;

type DataLastBuilder<F extends (...args: any[]) => any> =
	MyParameters<F> extends [infer Data, ...infer MyParameters]
		? (...args: MyParameters) => (data: Data) => ReturnType<F>
		: never;

declare function add(data: string, a: number, b: boolean): number;
declare const dataLastAdd: DataLastBuilder<typeof add>;
const fnResult: number = dataLastAdd(1, true)("hello");

interface TCodec<T, D> {
	readonly _t: T;
	readonly _d: D;
}
interface TBox<V> {
	readonly _v: V;
}

type StaticType<Type> =
	Type extends TCodec<infer Type, infer D>
		? D
		: Type extends TBox<infer V>
			? V
			: Type;

declare const s1: StaticType<TCodec<string, number>>;
const check1: number = s1;
declare const s2: StaticType<TBox<boolean>>;
const check2: boolean = s2;
declare const s3: StaticType<"literal">;
const check3: "literal" = s3;
`
	res := check_memory_files([]program.Memory_File{{path = "/cond_scope.ts", content = src}}, []string{"/cond_scope.ts"})
	defer check_memory_result_destroy(&res)
	testing.expectf(t, res.ok && !res.has_errors, "expected zero errors for Remeda + TypeBox infer scoping, got %d", len(res.diags.items))
}

@(test)
test_w1_infer_constraint_references_sibling_infer_still_diagnosed :: proc(t: ^testing.T) {
	// `extends_type` MUST still keep the conditional scope pushed so `infer V extends U`
	// still detects `infer_constraint_references_infer`.
	src := `
type Bad<T> = T extends [infer U, infer V extends U] ? [U, V] : never;
`
	res := check_memory_files([]program.Memory_File{{path = "/bad_infer.ts", content = src}}, []string{"/bad_infer.ts"})
	defer check_memory_result_destroy(&res)
	found := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_INVALID_TYPE_PARAM && d.tag == "infer_constraint_references_infer" {
			found = true
			break
		}
	}
	testing.expect(t, found, "expected infer_constraint_references_infer diagnostic")
}

@(test)
test_w1_dts_param_skip_preserves_typeof_and_type_predicates :: proc(t: ^testing.T) {
	dts := `
export declare function mirror(x: number): typeof x;
export declare function isString(val: unknown): val is string;
export declare function joinStrings(a: string, b: string, ...rest: string[]): string;
`
	src := `
import { mirror, isString, joinStrings } from "./api";
const n: number = mirror(42);
const bad: string = mirror(42);
function f(v: string | number): number {
	if (isString(v)) {
		return v.length;
	}
	return v + n;
}
const s: string = joinStrings("a", "b", "c");
`
	res := check_memory_files(
		[]program.Memory_File{
			{path = "/api.d.ts", content = dts},
			{path = "/use.ts", content = src},
		},
		[]string{"/use.ts"},
	)
	defer check_memory_result_destroy(&res)
	// Exactly 1 error: `const bad: string = mirror(42)` (number not assignable to string).
	testing.expect_value(t, len(res.diags.items), 1)
}

@(test)
test_w1_pool_auto_worker_count_small_repo_scaling :: proc(t: ^testing.T) {
	// Tiny repos (`<= 12` files or `< 15_000` weight) stay single-worker (0 thread / duplicate arena overhead).
	testing.expect_value(t, pool_auto_worker_count(12, 1, 500.0, 0), 1)
	testing.expect_value(t, pool_auto_worker_count(12, 12, 40_000.0, 2), 1)
	testing.expect_value(t, pool_auto_worker_count(12, 25, 14_999.0, 0), 1)

	// Small repos (`<= 32` files or `< 60_000` weight, e.g. ts-pattern) cap at `min(cores, 2)`.
	testing.expect_value(t, pool_auto_worker_count(12, 20, 25_000.0, 5), 2)
	testing.expect_value(t, pool_auto_worker_count(12, 32, 80_000.0, 5), 2)
	testing.expect_value(t, pool_auto_worker_count(12, 45, 55_000.0, 1), 2)
	testing.expect_value(t, pool_auto_worker_count(1, 24, 30_000.0, 0), 1)

	// Larger repos keep 4..8 workers.
	testing.expect_value(t, pool_auto_worker_count(12, 64, 80_000.0, 1), 4)
	testing.expect_value(t, pool_auto_worker_count(12, 281, 450_000.0, 90), 8)
}

@(test)
test_w1_shared_struct_fields_contract :: proc(t: ^testing.T) {
	res := check_memory_files([]program.Memory_File{{path = "/contract.ts", content = `export const x = 1;`}}, []string{"/contract.ts"})
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.checker != nil)

	c := res.checker
	// Verify `base_constraint_memo` is wired into init, estimated_bytes, and destroy (0 leaks).
	testing.expect(t, c.base_constraint_memo.alloc.procedure != nil)
	before := checker_estimated_bytes(c)
	_steady_type_map_put(&c.base_constraint_memo, ct.TYPE_STRING, ct.TYPE_STRING)
	after := checker_estimated_bytes(c)
	testing.expect(t, after > before, "checker_estimated_bytes must account for base_constraint_memo")
	val, hit := _steady_type_map_get(&c.base_constraint_memo, ct.TYPE_STRING)
	testing.expect(t, hit)
	testing.expect_value(t, val, ct.TYPE_STRING)

	// Verify active stack & cached global object/function fields exist with clean defaults.
	testing.expect_value(t, c.base_constraint_active_len, 0)
	testing.expect_value(t, len(c.base_constraint_active), 16)
	testing.expect_value(t, c.global_object_type, ct.TYPE_NONE)
	testing.expect_value(t, c.global_function_type, ct.TYPE_NONE)

	// Verify `Pending_Constraint_Check` new fields default to TYPE_NONE / MAPPER_ID_NONE.
	pcc: Pending_Constraint_Check
	testing.expect_value(t, pcc.raw_constraint, ct.TYPE_NONE)
	testing.expect_value(t, pcc.mapper, ct.MAPPER_ID_NONE)
}
