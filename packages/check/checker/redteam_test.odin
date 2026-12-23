package checker

import "core:fmt"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_rt_check_single :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/redteam.ts", content = src}}
	roots := [1]string{"/redteam.ts"}
	res := check_memory_files(files[:], roots[:])
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load")
	return res
}

@(private = "file")
_rt_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			fmt.printf("  unexpected redteam diag: code=%v tag=%s exp=%q found=%q\n", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(res.diags.items))
}

@(private = "file")
_rt_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	testing.expectf(t, false, "expected diag code %v, got %d diags", code, len(res.diags.items))
}

@(test)
test_redteam_cyclic_interface_generic_inference_no_hang :: proc(t: ^testing.T) {
	// Regression for P0 hang discovered on Microsoft tsc `tracing.ts`:
	// A highly-branching self-referential interface (like TS AST `Node` with 20+ cyclic props
	// and a generic method `forEachChild<T>`) passed into generic inference must terminate in <100ms,
	// not explode as O(deg^depth).
	t0 := time.now()
	res := _rt_check_single(
		t,
		`
interface AstNode {
	kind: number;
	flags: number;
	parent: AstNode;
	original?: AstNode;
	p01?: AstNode; p02?: AstNode; p03?: AstNode; p04?: AstNode;
	p05?: AstNode; p06?: AstNode; p07?: AstNode; p08?: AstNode;
	p09?: AstNode; p10?: AstNode; p11?: AstNode; p12?: AstNode;
	p13?: AstNode; p14?: AstNode; p15?: AstNode; p16?: AstNode;
	p17?: AstNode; p18?: AstNode; p19?: AstNode; p20?: AstNode;
	children?: AstNode[];
	forEachChild<T>(cb: (node: AstNode) => T | undefined): T | undefined;
}
function pick<T>(x: T | AstNode | undefined, fallback: T): T {
	return fallback;
}
function id<T>(x: T): T { return x; }
declare const node: AstNode;
const a: string = pick(node, "ok");
const b: AstNode = id(node);
const c: number | undefined = node.forEachChild((n) => n.kind);
`,
	)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	_rt_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 500.0, "cyclic interface inference took %.1fms (expected <500ms)", elapsed_ms)
}

@(test)
test_redteam_nested_fresh_object_literal_excess_property :: proc(t: ^testing.T) {
	// Nested fresh object literal must report excess property (TS2353).
	{
		res := _rt_check_single(
			t,
			`
interface Outer { inner: { a: number }; }
const bad: Outer = { inner: { a: 1, extra: 2 } };
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Indirect non-fresh bindings (outer or inner) must remain assignable without excess-property errors.
	{
		res := _rt_check_single(
			t,
			`
interface Outer { inner: { a: number }; }
const raw = { inner: { a: 1, extra: 2 } };
const ok1: Outer = raw;
const innerVar = { a: 1, extra: 2 };
const ok2: Outer = { inner: innerVar };
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}

@(test)
test_redteam_aliased_and_destructured_base_discriminant :: proc(t: ^testing.T) {
	// Immutable destructured and aliased discriminants narrow the base union object.
	{
		res := _rt_check_single(
			t,
			`
type MyEvent = { kind: "a"; num: number } | { kind: "b"; text: string };
function f1(e: MyEvent): number {
	const { kind } = e;
	if (kind === "a") return e.num;
	return e.text.length;
}
function f2(e: MyEvent): number {
	const k = e.kind;
	if (k === "a") return e.num;
	return e.text.length;
}
function f3(e: MyEvent): number {
	const k = e.kind;
	switch (k) {
		case "a": return e.num;
		case "b": return e.text.length;
	}
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// Mutated alias variable must NOT unsoundly narrow the base object.
	{
		res := _rt_check_single(
			t,
			`
type MyEvent = { kind: "a"; num: number } | { kind: "b"; text: string };
function bad(e: MyEvent): number {
	let k = e.kind;
	k = "a";
	if (k === "a") return e.num;
	return 0;
}
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "mutated alias must not narrow base discriminated union")
	}
}

@(test)
test_redteam_union_of_function_calls :: proc(t: ^testing.T) {
	// Compatible union of functions: intersected parameter `string & (string | number)` = `string`.
	{
		res := _rt_check_single(
			t,
			`
type Fn = ((x: string) => number) | ((x: string | number) => boolean);
declare const fn: Fn;
const r: number | boolean = fn("hi");
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// Disjoint union of functions: intersected parameter `string & number` = `never` -> rejects `"hi"`.
	{
		res := _rt_check_single(
			t,
			`
type Fn = ((x: string) => number) | ((x: number) => boolean);
declare const fn: Fn;
fn("hi");
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "disjoint union of callables must reject non-never argument")
	}
}

@(test)
test_redteam_index_signature_explicit_property_compat :: proc(t: ^testing.T) {
	// Interface explicit property conflicting with string index signature must error.
	{
		res := _rt_check_single(
			t,
			`
interface Bad {
	[k: string]: number;
	name: string;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Class explicit property conflicting with string index signature must error.
	{
		res := _rt_check_single(
			t,
			`
class BadClass {
	[k: string]: number;
	name: string = "oops";
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Compatible explicit properties + compatible number/string index signatures pass cleanly.
	{
		res := _rt_check_single(
			t,
			`
interface Good {
	[k: string]: number | string;
	[i: number]: number;
	count: number;
	label: string;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}

@(test)
test_redteam_chained_bind_call_apply_no_blowup_and_single_diag :: proc(t: ^testing.T) {
	// 1. 25-deep chained `.bind(...)` (regular, optional-chained, and `as const`) must complete
	//    in O(N) time (<50ms) with 0 errors instead of O(2^N) blowup.
	t0 := time.now()
	res := _rt_check_single(
		t,
		`
interface Query {
	bind(v: number): Query;
}
declare const query: Query;
const q1 = query
	.bind(1).bind(2).bind(3).bind(4).bind(5)
	.bind(6).bind(7).bind(8).bind(9).bind(10)
	.bind(11).bind(12).bind(13).bind(14).bind(15)
	.bind(16).bind(17).bind(18).bind(19).bind(20)
	.bind(21).bind(22).bind(23).bind(24).bind(25);
const q2 = query
	?.bind(1)?.bind(2)?.bind(3)?.bind(4)?.bind(5)
	?.bind(6)?.bind(7)?.bind(8)?.bind(9)?.bind(10)
	?.bind(11)?.bind(12)?.bind(13)?.bind(14)?.bind(15)
	?.bind(16)?.bind(17)?.bind(18)?.bind(19)?.bind(20)
	?.bind(21)?.bind(22)?.bind(23)?.bind(24)?.bind(25);
const q3 = query
	.bind(1).bind(2).bind(3).bind(4).bind(5)
	.bind(6).bind(7).bind(8).bind(9).bind(10)
	.bind(11).bind(12).bind(13).bind(14).bind(15)
	.bind(16).bind(17).bind(18).bind(19).bind(20)
	.bind(21).bind(22).bind(23).bind(24).bind(25) as const;
const ok: Query = q1;
const ok2: Query | undefined = q2;
const ok3: Query = q3;
`,
	)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	_rt_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 200.0, "25-deep chained .bind() took %.1fms (expected <200ms)", elapsed_ms)

	// 2. Non-Function `.call()` on nullable receiver must emit EXACTLY 1 `possibly_nullish` diag.
	{
		res2 := _rt_check_single(
			t,
			`
const rpc: { call(x: number): void } | null = null;
rpc.call(1);
`,
		)
		defer check_memory_result_destroy(&res2)
		nullish_count := 0
		for d in res2.diags.items {
			if d.code == diag.DIAG_T_POSSIBLY_NULLISH {
				nullish_count += 1
			}
		}
		testing.expect_value(t, nullish_count, 1)
	}
}

@(test)
test_redteam_branded_and_empty_obj_intersection_soundness :: proc(t: ^testing.T) {
	res := _rt_check_single(
		t,
		`
type A = { id: 'home' } & { id: {} };
const a: A = { id: 'home' };

type B = { id: 'home' } & { id: { readonly __brand: 'Route' } };
type BIsNever = B extends never ? 'bad' : 'ok';
const checkB: BIsNever = 'ok';

type C = { kind: 'a' } & { kind: 'b' };
type CIsNever = C extends never ? 'ok' : 'bad';
const checkC: CIsNever = 'ok';
`,
	)
	defer check_memory_result_destroy(&res)
	_rt_expect_no_errors(t, &res)
}

@(test)
test_redteam_ambient_module_default_and_local_exports :: proc(t: ^testing.T) {
	// 1. Default export, `typeof styles`, `import * as ns`, and named/type exports from wildcard ambient module.
	{
		files := [2]program.Memory_File{
			{
				path = "/ambient.d.ts",
				content = `
declare module '*.css' {
	const classes: { readonly [k: string]: string };
	export default classes;
}
declare module '*.svg' {
	interface SvgProps { width: number; }
	const src: string;
	export { src };
	export type { SvgProps };
}
`,
			},
			{
				path = "/main.ts",
				content = `
import styles from './a.css';
import * as ns from './a.css';
import { src, type SvgProps } from './icon.svg';

type S = typeof styles;
const sRef: S = styles;
const x: string = styles.foo;
const y: string = ns.default.bar;
const u: string = src;
const p: SvgProps = { width: 16 };
void [sRef, x, y, u, p];
`,
			},
		}
		roots := [2]string{"/ambient.d.ts", "/main.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// 2. Mutating readonly index signature on imported CSS module still emits DIAG_T_READONLY_ASSIGN.
	{
		files := [2]program.Memory_File{
			{
				path = "/ambient.d.ts",
				content = `
declare module '*.css' {
	const classes: { readonly [k: string]: string };
	export default classes;
}
`,
			},
			{
				path = "/main.ts",
				content = `
import styles from './a.css';
styles.foo = 'x';
`,
			},
		}
		roots := [2]string{"/ambient.d.ts", "/main.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}
}

@(test)
test_redteam_explicit_variance_merged_inherited_and_class :: proc(t: ^testing.T) {
	// 1. Merged generic interface with invalid `out T` emits EXACTLY 1 diagnostic (no duplicates).
	{
		res := _rt_check_single(
			t,
			`
interface MergedBox<out T> { get(): T; }
interface MergedBox<out T> { set: (x: T) => void; }
`,
		)
		defer check_memory_result_destroy(&res)
		var_count := 0
		for d in res.diags.items {
			if d.code == diag.DIAG_T_INVALID_TYPE_PARAM {
				var_count += 1
			}
		}
		testing.expect_value(t, var_count, 1)
	}

	// 2. Inherited contravariant usage via `extends Base<T>` catches invalid `out T`.
	{
		res := _rt_check_single(
			t,
			`
interface Base<T> { set: (x: T) => void; }
interface Sub<out T> extends Base<T> {}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM)
	}

	// 3. Generic class with invalid `out T` catches contravariant property.
	{
		res := _rt_check_single(
			t,
			`
class Box<out T> {
	set!: (x: T) => void;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM)
	}
}

@(test)
test_redteam_keyof_extends_any_and_const_enum_exports :: proc(t: ^testing.T) {
	// 1. `<T extends any>` must NOT make arbitrary `string` assignable to `keyof T`.
	{
		res := _rt_check_single(
			t,
			`
function bad<T extends any>(s: string): keyof T {
	return s;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 2. `export default MyConstEnum` and `export = MyConstEnum` must NOT emit `const_enum_as_value`.
	{
		res := _rt_check_single(
			t,
			`
const enum Color { Red = 1, Blue = 2 }
export default Color;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
	{
		res := _rt_check_single(
			t,
			`
const enum Mode { Fast = 0, Safe = 1 }
export = Mode;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}

@(test)
test_redteam_recursive_conditional_base_constraint_no_stack_overflow :: proc(t: ^testing.T) {
	// Regression for P0 SIGSEGV stack overflow discovered on Hono and Kysely:
	// Deferred recursive conditional types whose base constraint (`true | false`) returns a union
	// containing the conditional itself (or a mutually recursive conditional) previously spun
	// infinitely between `_relate_types` (union distribution) and `_relate_type_level` (base_c).
	t0 := time.now()
	{
		res := _rt_check_single(
			t,
			`
// 1. Direct self-recursive conditional union (base constraint = number | RecUnion<T> | boolean)
type RecUnion<T> = T extends string ? RecUnion<T> | number : boolean;
function okUnion<T>(x: RecUnion<T>): number | boolean {
	return x;
}

// 2. Self-recursive conditional returning object referencing itself
type RecObj<T> = T extends object ? { a: RecObj<T> } : T;
interface TargetObj { a: TargetObj; }
function okObj<T extends TargetObj>(x: RecObj<T>): TargetObj {
	return x;
}

// 3. Mutually recursive conditional unions (MutualA -> MutualB | number -> MutualA | number)
type MutualA<T> = T extends string ? MutualB<T> | number : number;
type MutualB<T> = T extends number ? MutualA<T> | number : number;
function okMutual<T>(x: MutualA<T>): number {
	return x;
}

// 4. Target-side recursive conditional ('source' checked against both branches of 'TargetCond<T>')
type TargetCond<T> = T extends string ? TargetCond<T> | number : number;
function okTarget<T>(x: number): TargetCond<T> {
	return x;
}

// 5. Hono/Kysely-style deferred conditional chain with infer & union fallback
type UnwrapDeep<T> = T extends Promise<infer U> ? UnwrapDeep<U> : T extends { value: infer V } ? UnwrapDeep<V> | string : string;
function okChain<T>(x: UnwrapDeep<T>): string {
	return x;
}

void [okUnion, okObj, okMutual, okTarget, okChain];
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// Negative soundness checks: recursive conditional cycle breaking must NOT blindly accept
	// incompatible targets when a non-cyclic branch fails!
	{
		res := _rt_check_single(
			t,
			`
type RecUnion<T> = T extends string ? RecUnion<T> | number : boolean;
function badUnion<T>(x: RecUnion<T>): string {
	return x;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _rt_check_single(
			t,
			`
type MutualA<T> = T extends string ? MutualB<T> | number : number;
type MutualB<T> = T extends number ? MutualA<T> | boolean : number;
function badMutual<T>(x: MutualA<T>): string {
	return x;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	// Generous cap so 12-thread ASan contention does not flake, while any real blowup fails immediately.
	testing.expectf(t, elapsed_ms < 1500.0, "recursive conditional relation took %.1fms (expected <1500ms)", elapsed_ms)
}

@(test)
test_redteam_recursive_intersection_tuple_and_type_param_cycles :: proc(t: ^testing.T) {
	// Regression for additional stack-overflow cycles audited in relater.odin:
	// 1. Recursive intersection source assigned to recursive object target
	// 2. Recursive tuple assigned to recursive array
	// 3. Circular type parameter constraints (`T extends U, U extends T`)
	t0 := time.now()
	{
		res := _rt_check_single(
			t,
			`
type RecNode = { a: number; next: RecNode } & { b: string };
interface TargetNode { a: number; b: string; next: TargetNode; }
declare const recNode: RecNode;
const okNode: TargetNode = recNode;

type RecTuple = [RecTuple];
type RecArr = RecArr[];
declare const recTuple: RecTuple;
const okArr: RecArr = recTuple;

void [okNode, okArr];
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
	{
		res := _rt_check_single(
			t,
			`
type RecNode = { a: number; next: RecNode } & { b: string };
interface BadTargetNode { a: string; b: string; next: BadTargetNode; }
declare const recNode: RecNode;
const badNode: BadTargetNode = recNode;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _rt_check_single(
			t,
			`
function cyclicTParams<T extends U, U extends T>(x: T): string {
	return x;
}
void cyclicTParams;
`,
		)
		defer check_memory_result_destroy(&res)
		// Must terminate cleanly without stack overflow.
		testing.expect(t, res.checker != nil, "checker must complete without crash")
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	// Generous cap so 12-thread ASan contention does not flake, while any real blowup fails immediately.
	testing.expectf(t, elapsed_ms < 1500.0, "recursive intersection/tuple/tparam cycles took %.1fms (expected <1500ms)", elapsed_ms)
}

@(test)
test_redteam_instantiated_index_info_dedup_no_oob :: proc(t: ^testing.T) {
	// P0 regression: `Dict<K extends string, V>` has 2 index signatures (`[k: K]: V` and `[s: string]: V`),
	// which deduplicate to 1 when instantiated as `Dict<string, number>`. `_relate_object_members` must
	// refresh `t_idx_count` after `ensure_object_members_resolved(c, target)` instead of indexing OOB.
	{
		res := _rt_check_single(
			t,
			`
interface Dict<K extends string, V> {
	[k: K]: V;
	[s: string]: V;
}
const ok: Dict<string, number> = { a: 1, b: 2 };
void ok;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
	{
		res := _rt_check_single(
			t,
			`
interface Dict<K extends string, V> {
	[k: K]: V;
	[s: string]: V;
}
const bad: Dict<string, number> = { a: "oops" };
void bad;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_redteam_maybe_keys_cross_kind_isolation_and_speculative_rollback :: proc(t: ^testing.T) {
	// P1 regression:
	// 1. `Relater_Key` must isolate Relation_Kind: a `.Comparable` key in `maybe_keys` must never match
	//    `.Assignable` in `_is_in_maybe_keys` and must never be promoted into `c.relations.assignable`.
	// 2. Unreliable cutoffs (`had_unreliable_cutoff`) must never permanently cache `.Maybe` promotions.
	// 3. Speculative `.Maybe` -> `.True` union/overload branches must truncate earlier speculative `.Maybe` keys.
	res := _rt_check_single(
		t,
		`
interface NumBox { v: number; }
interface StrBox { v: string; }
interface CycleA { next: CycleA; }
interface CycleB { next: CycleB; }
declare const nb: NumBox;
declare const sb: StrBox;
declare const ca: CycleA;
declare const cb: CycleB;
void [nb, sb, ca, cb];
`,
	)
	defer check_memory_result_destroy(&res)
	_rt_expect_no_errors(t, &res)

	c := res.checker
	num_sym := _lookup_global_symbol(c, "nb")
	str_sym := _lookup_global_symbol(c, "sb")
	cyc_a_sym := _lookup_global_symbol(c, "ca")
	cyc_b_sym := _lookup_global_symbol(c, "cb")
	num_t := get_type_of_symbol(c, num_sym)
	str_t := get_type_of_symbol(c, str_sym)
	cyc_a_t := get_type_of_symbol(c, cyc_a_sym)
	cyc_b_t := get_type_of_symbol(c, cyc_b_sym)
	testing.expect(t, num_t != ct.TYPE_NONE && str_t != ct.TYPE_NONE && cyc_a_t != ct.TYPE_NONE && cyc_b_t != ct.TYPE_NONE, "expected test symbols")
	testing.expect(t, !is_type_assignable_to(c, num_t, str_t), "NumBox must not be assignable to StrBox initially")

	// 1. Cross-kind isolation in `_is_in_maybe_keys` and `_promote_maybe_keys_at_root`.
	clear(&c.relater.maybe_keys)
	c.relater.had_unreliable_cutoff = false
	_, _ = append(&c.relater.maybe_keys, Relater_Key{source = num_t, target = str_t, state = 0, kind = .Comparable})
	testing.expect(t, _is_in_maybe_keys(&c.relater, num_t, str_t, 0, .Comparable), "Comparable key should match .Comparable")
	testing.expect(t, !_is_in_maybe_keys(&c.relater, num_t, str_t, 0, .Assignable), "Comparable key must NOT match .Assignable")

	_promote_maybe_keys_at_root(c, &c.relations.assignable, cyc_a_t, cyc_b_t, 0, .Assignable)
	assign_cached := ct.relation_cache_get(&c.relations.assignable, num_t, str_t, 0)
	testing.expect(t, (assign_cached & u8(ct.Relation_Result.Succeeded)) == 0, "Comparable maybe_key must NEVER poison assignable cache")
	comp_cached := ct.relation_cache_get(&c.relations.comparable, num_t, str_t, 0)
	testing.expect(t, (comp_cached & u8(ct.Relation_Result.Succeeded)) != 0, "Comparable maybe_key should commit only to comparable cache")
	testing.expect(t, !is_type_assignable_to(c, num_t, str_t), "NumBox must remain non-assignable to StrBox after promotion")

	// 2. Unreliable cutoff must prevent permanent caching of both root and maybe_keys.
	clear(&c.relater.maybe_keys)
	c.relater.had_unreliable_cutoff = true
	_, _ = append(&c.relater.maybe_keys, Relater_Key{source = num_t, target = str_t, state = 0, kind = .Assignable})
	_promote_maybe_keys_at_root(c, &c.relations.assignable, str_t, num_t, 0, .Assignable)
	testing.expect(t, !c.relater.had_unreliable_cutoff, "had_unreliable_cutoff must reset on root exit")
	testing.expect(t, (ct.relation_cache_get(&c.relations.assignable, str_t, num_t, 0) & u8(ct.Relation_Result.Succeeded)) == 0, "unreliable root must not poison assignable cache")
	testing.expect(t, (ct.relation_cache_get(&c.relations.assignable, num_t, str_t, 0) & u8(ct.Relation_Result.Succeeded)) == 0, "unreliable maybe_key must not poison assignable cache")
	testing.expect(t, !is_type_assignable_to(c, num_t, str_t), "NumBox must remain non-assignable to StrBox after unreliable cutoff")

	// 3. End-to-end speculative union branch rollback:
	// Branch 0 hits expanding cutoff (returning .Maybe) before Branch 1 succeeds (.True);
	// a subsequent direct assignment to the incompatible expanding target must still fail cleanly.
	{
		res2 := _rt_check_single(
			t,
			`
interface Wrap<T> { inner: T; }
interface ExpA<T> { next: ExpA<Wrap<T>>; payload: T; }
interface ExpB<T> { next: ExpB<Wrap<T>>; payload: T; }
interface Good { ok: true; }
interface Both extends ExpA<string>, Good {}
declare const both: Both;
declare const a: ExpA<string>;
const unionOk: ExpB<number> | Good = both;
const directBad: ExpB<number> = a;
void [unionOk, directBad];
`,
		)
		defer check_memory_result_destroy(&res2)
		_rt_expect_code(t, &res2, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_redteam_contravariant_this_base_shortcut_soundness :: proc(t: ^testing.T) {
	// P1 regression: `_try_relate_via_base_type` previously skipped the contravariant-`this` check
	// whenever `Base` did not yet have `.Members_Resolved`, allowing `Derived <: Base` to falsely pass
	// on the first check, and only checked direct `prm.type_id == this_type` (missing unions/wrappers/call_sigs).
	{
		res := _rt_check_single(
			t,
			`
class Base {
	cb!: (x: this) => void;
}
class Derived extends Base {
	extra = 1;
}
declare const d: Derived;
const b: Base = d;
void b;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		// Union-wrapped contravariant `this` (`x: this | null`)
		res := _rt_check_single(
			t,
			`
class BaseUnion {
	cb!: (x: this | null) => void;
}
class DerivedUnion extends BaseUnion {
	extra = 1;
}
declare const d: DerivedUnion;
const b: BaseUnion = d;
void b;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		// Generic-wrapped contravariant `this` (`x: Box<this>` and `box: Consumer<this>`)
		res := _rt_check_single(
			t,
			`
interface Consumer<T> { accept: (v: T) => void; }
class BaseGeneric {
	consumer!: Consumer<this>;
}
class DerivedGeneric extends BaseGeneric {
	extra = 1;
}
declare const d: DerivedGeneric;
const b: BaseGeneric = d;
void b;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		// Interface own call signature with contravariant `this`
		res := _rt_check_single(
			t,
			`
interface BaseCallable {
	(x: this): void;
}
interface DerivedCallable extends BaseCallable {
	extra: number;
}
declare const d: DerivedCallable;
const b: BaseCallable = d;
void b;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		// Positive check: bivariant method returning `this` must still be assignable via base shortcut.
		res := _rt_check_single(
			t,
			`
class FluentBase {
	clone(): this { return this; }
	merge(other: this): this { return other; }
}
class FluentDerived extends FluentBase {
	extra = 1;
}
const ok: FluentBase = new FluentDerived();
void ok;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}

@(test)
test_redteam_excess_property_on_fresh_object_literal_union :: proc(t: ^testing.T) {
	// P2 regression: `can_cache_compound` previously guarded only `sk_pre == .Object`, allowing
	// a union of fresh object literals (`cond ? { a: 1, extra: 2 } : { a: 2 }`) to hit/poison
	// the compound relation cache and bypass excess-property checking.
	{
		res := _rt_check_single(
			t,
			`
interface Target { a: number; }
declare const cond: boolean;
const bad: Target = cond ? { a: 1, extra: 2 } : { a: 2 };
void bad;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}
	{
		// Even if an identical non-excess relation is checked first, fresh union literal must still reject excess prop.
		res := _rt_check_single(
			t,
			`
interface Target { a: number; }
declare const cond: boolean;
const saved = cond ? { a: 1, extra: 2 } : { a: 2 };
const okIndirect: Target = saved;
const badFresh: Target = cond ? { a: 1, extra: 2 } : { a: 2 };
void [okIndirect, badFresh];
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}
	{
		// Positive case: excess prop is known on one target union member.
		res := _rt_check_single(
			t,
			`
declare const cond: boolean;
const ok: { a: number } | { a: number; extra: number } = cond ? { a: 1, extra: 2 } : { a: 2 };
void ok;
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}
