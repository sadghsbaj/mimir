package checker

import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file")
_hardening_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG)
}

@(private = "file")
_hardening_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_hardening_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

// P1-1: Distributive conditional with `T extends any` must evaluate to `number | boolean`,
// NOT collapse to `any` due to `step >= 8` triggering immediately when `start_step == TAIL_RECURSION_CAP - 8`.
@(test)
test_p1_1_distributive_any_constraint_not_silently_any :: proc(t: ^testing.T) {
	bad_res := _hardening_check(`
type F<T extends any> = T extends string ? number : boolean;
function f<T extends any>(x: F<T>) {
	const bad: symbol = x;
	return bad;
}
`)
	defer check_memory_result_destroy(&bad_res)
	testing.expect(t, _hardening_has_code(&bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "expected T3131 assigning F<T> to symbol")

	ok_res := _hardening_check(`
type F<T extends any> = T extends string ? number : boolean;
function g<T extends any>(x: F<T>) {
	const ok: number | boolean = x;
	return ok;
}
type SelectType<T> = T extends { __select__: infer S } ? S : T;
const selAny: SelectType<any> = 42;
`)
	defer check_memory_result_destroy(&ok_res)
	testing.expect(t, ok_res.ok, "expected 0 errors for valid F<T> and SelectType<any>")
}

// P1-2: Deferred conditional relation checks must roll back coinductive `maybe_keys` /
// `had_unreliable_cutoff` on failure and preserve `.Maybe` without dropping it to `.True`.
@(test)
test_p1_2_deferred_conditional_rollback_and_infer_order :: proc(t: ^testing.T) {
	ok_res := _hardening_check(`
type Box<T> = { v: T };
type Unbox1<T> = T extends Box<infer U> ? U : never;
type Unbox2<T> = T extends Box<infer V> ? V : never;
function f<T>(x: Unbox1<T>): Unbox2<T> {
	return x;
}
`)
	defer check_memory_result_destroy(&ok_res)
	testing.expect(t, ok_res.ok, "expected matching deferred conditionals with infer to be assignable")

	bad_res := _hardening_check(`
type RecA<T> = T extends { a: infer U } ? RecA<U> : number;
type RecB<T> = T extends { b: infer V } ? RecB<V> : string;
function g<T, U>(x: RecA<T>, y: RecB<U>) {
	const a: RecB<U> = x;
	const b: RecA<T> = y;
	return [a, b];
}
`)
	defer check_memory_result_destroy(&bad_res)
	testing.expect_value(t, _hardening_count_code(&bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
}

// P1-3: Conditional-branch flow narrowing must NEVER poison `symbol_types`, `Type_Param_Data.constraint`,
// or emit duplicate diagnostics for `infer U extends ...` constraints.
@(test)
test_p1_3_cond_flow_no_symbol_or_mapped_poisoning :: proc(t: ^testing.T) {
	sym_res := _hardening_check(`
declare const g: <X>(x: X) => X;
type UseGInBranch<T> = T extends string ? typeof g : never;
function test(u: UseGInBranch<string>) {
	const n: number = g(42);
	const bad: string = g(42);
	return [u, n, bad];
}
`)
	defer check_memory_result_destroy(&sym_res)
	testing.expect_value(t, _hardening_count_code(&sym_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)

	mapped_res := _hardening_check(`
type MappedInBranch<T> = T extends { a: string; b: number }
	? { [K in keyof T]: T[K] }
	: { [K in keyof T]: T[K] };
const okVal: MappedInBranch<{ a: string; b: number }> = { a: "ok", b: 1 };
const badVal: MappedInBranch<{ a: string; b: number }> = { a: 123, b: 1 };
`)
	defer check_memory_result_destroy(&mapped_res)
	testing.expect_value(t, _hardening_count_code(&mapped_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)

	infer_dup_res := _hardening_check(`
type NeedStr<S extends string> = S;
type Outer<T> = T extends string
	? (T extends (infer U extends NeedStr<number>) ? U : never)
	: never;
`)
	defer check_memory_result_destroy(&infer_dup_res)
	testing.expect_value(t, _hardening_count_code(&infer_dup_res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
}

// P1-4: Mapped type `constraint_type` is already instantiated in `md.mapper`'s space;
// avoid double-instantiating it when checking indexed access / generic object types.
@(test)
test_p1_4_mapped_constraint_no_double_instantiation :: proc(t: ^testing.T) {
	res := _hardening_check(
		"type Prefixed<T, P extends string> = {\n" +
		"\t[K in keyof T as `${P}_${string & K}`]: T[K];\n" +
		"};\n" +
		"type Obj = { a: number; b: string };\n" +
		"function ok(o: Prefixed<Obj, \"x\">): number {\n" +
		"\treturn o[\"x_a\"];\n" +
		"}\n" +
		"function bad<T extends Obj>(o: Prefixed<T, \"x\">) {\n" +
		"\treturn o[\"nope\"];\n" +
		"}\n",
	)
	defer check_memory_result_destroy(&res)
	testing.expect(t, !res.ok, "expected invalid key on remapped generic mapped type to fail")
}

// P1-5: `Uppercase<infer S>` / intrinsic string mappings MUST intersect (not union)
// with existing constraints on `infer S`.
@(test)
test_p1_5_intrinsic_string_mapping_intersects_infer_constraint :: proc(t: ^testing.T) {
	res := _hardening_check(`
type StrBox<S extends "a" | "b"> = { s: S };
type ExtractNarrow<T> = T extends [StrBox<infer S>, Uppercase<infer S>] ? S : never;
const ok1: ExtractNarrow<[StrBox<"a">, "A"]> = "a";
const bad1: ExtractNarrow<[StrBox<"a">, "A"]> = "c";

type NumBox<S extends number> = { s: S };
type ExtractNever<T> = T extends [NumBox<infer S>, Uppercase<infer S>] ? S : never;
const bad2: ExtractNever<[NumBox<1>, "1"]> = "x";
`)
	defer check_memory_result_destroy(&res)
	testing.expect_value(t, _hardening_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
}

// P2-3: Explicit index signature in a later merged interface declaration replaces
// a synthesized late-bound computed property index signature from an earlier declaration.
@(test)
test_p2_3_merged_interface_late_bound_replaced_by_explicit_index_sig :: proc(t: ^testing.T) {
	res := _hardening_check(`
declare const dynKey: string;
interface Merged {
	[dynKey]: boolean;
}
interface Merged {
	[k: string]: number;
}
declare const m: Merged;
const ok: number = m["foo"];
const bad: boolean = m["foo"];
`)
	defer check_memory_result_destroy(&res)
	testing.expect_value(t, _hardening_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
}

// Perf: 200-member literal union inside template literal placeholders, `Uppercase<U>`,
// and conditional branches must validate in O(K) with zero errors.
@(test)
test_perf_200_member_literal_union_template_and_string_mapping :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "type U200 =\n")
	for i in 0 ..< 200 {
		fmt.sbprintf(&sb, "\t| \"k%d\"\n", i)
	}
	strings.write_string(&sb, ";\n")
	strings.write_string(&sb, "type Tpl = `pre_${U200}`;\n")
	strings.write_string(&sb, "type Up = Uppercase<U200>;\n")
	strings.write_string(&sb, "type InCond<X> = X extends string ? `p_${U200}` : Uppercase<U200>;\n")
	strings.write_string(&sb, "const a: Tpl = \"pre_k0\";\n")
	strings.write_string(&sb, "const b: Up = \"K199\";\n")
	strings.write_string(&sb, "const c: InCond<string> = \"p_k42\";\n")

	res := _hardening_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.ok, "expected 0 errors on 200-member literal union template and Uppercase")
}
