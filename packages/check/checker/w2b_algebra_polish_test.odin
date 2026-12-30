#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "core:time"
import diag "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_w2bp_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file", require_results)
_w2bp_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_w2bp_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w2bp_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := _w2bp_error_count(res)
	if errs != 0 {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s exp=%q got=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, errs == 0, "[%s] expected zero type errors, got %d", label, errs)
}

// =============================================================================
// 1. Cross-file Type Alias Conditional Branch Suppression (`zod-v4-src` Normalize<T>)
// =============================================================================

@(test)
test_w2b_cross_file_type_alias_conditional_branch_no_spurious_t3144 :: proc(t: ^testing.T) {
	// Positive: cross-file lazy resolution of `Normalize<T>` must NOT emit a spurious T3144
	// on `StripError<T>` while `cond_flow_active_len == 0` in the importing file.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/types.ts",
				content = `
export interface HasError {
	error?: string;
	message?: string;
}
export type StripError<U extends HasError> = Omit<U, "error" | "message"> & { clean: true };
export type Normalize<T> = T extends HasError ? StripError<T> : T;
`,
			},
			{
				path = "/app/use.ts",
				content = `
import type { Normalize } from "./types";

export type Wrapped<T> = Normalize<T>;

const ok1: Normalize<{ error?: string; message?: string; code: number }> = {
	code: 42,
	clean: true,
};
const ok2: Normalize<number> = 7;

export function passthrough<T>(x: Wrapped<T>): Normalize<T> {
	return x;
}
export { ok1, ok2 };
`,
			},
		}
		roots := [2]string{"/app/use.ts", "/app/types.ts"}
		res := check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "cross_file_normalize_positive")
	}

	// Negative: genuinely unsatisfied constraint inside a type-alias conditional true branch
	// MUST still emit `DIAG_T_TYPE_ARG_CONSTRAINT` when its declaring file is checked.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/types.ts",
				content = `
export type NeedsStr<U extends { a: string }> = U["a"];
export type BadNorm<T> = T extends { a: number } ? NeedsStr<T> : never;
`,
			},
			{
				path = "/app/use.ts",
				content = `
import type { BadNorm } from "./types";
export type X = BadNorm<{ a: number }>;
`,
			},
		}
		roots := [2]string{"/app/use.ts", "/app/types.ts"}
		res := check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_has_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), "bad conditional alias branch must still emit T3144")
	}
}

// =============================================================================
// 2. Concrete 9-Key Lazy Mapped Type with Conditional Template (`kysely-src` ShadowMapped)
// =============================================================================

@(test)
test_w2b_concrete_lazy_mapped_conditional_template_not_instantiable :: proc(t: ^testing.T) {
	// Positive: 9-key concrete lazy `ShadowMapped<DB, A, R>` has a `.Conditional` template
	// (`K extends A ? R : DB[K]`) whose only free variable is the mapped key `K` itself.
	// It must NOT be classified as instantiable, so conditionals and property accesses resolve cleanly.
	{
		res := _w2bp_check(`
type ShadowMapped<DB, A extends keyof DB, R> = {
	[K in keyof DB]: K extends A ? R : DB[K];
};

interface NineKeyDB {
	t1: { id: number };
	t2: { name: string };
	t3: { active: boolean };
	t4: { count: number };
	t5: { label: string };
	t6: { flag: boolean };
	t7: { score: number };
	t8: { tag: string };
	t9: { ok: boolean };
}

type Updated = ShadowMapped<NineKeyDB, "t1", { id: string; extra: number }>;
type CheckUpdated = Updated extends { t1: { id: string; extra: number }; t9: { ok: boolean } } ? "yes" : "no";

const tag: CheckUpdated = "yes";
declare const db: Updated;
const idStr: string = db.t1.id;
const extraNum: number = db.t1.extra;
const nameStr: string = db.t2.name;
const okBool: boolean = db.t9.ok;

// When R is genuinely an open type parameter, ShadowMapped stays generic/instantiable.
function withFreeR<R>(row: ShadowMapped<NineKeyDB, "t1", R>["t1"]): R {
	return row;
}
export { tag, idStr, extraNum, nameStr, okBool, withFreeR };
`)
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "kysely_shadow_mapped_positive")
	}

	// Negative: wrong property type on the shadowed key MUST fail.
	{
		res := _w2bp_check(`
type ShadowMapped<DB, A extends keyof DB, R> = {
	[K in keyof DB]: K extends A ? R : DB[K];
};
interface NineKeyDB {
	t1: { id: number };
	t2: { name: string };
	t3: { active: boolean };
	t4: { count: number };
	t5: { label: string };
	t6: { flag: boolean };
	t7: { score: number };
	t8: { tag: string };
	t9: { ok: boolean };
}
type Updated = ShadowMapped<NineKeyDB, "t1", { id: string }>;
declare const db: Updated;
const bad: number = db.t1.id;
export { bad };
`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_error_count(&res) >= 1, "mismatched shadowed key property type must fail")
	}
}

// =============================================================================
// 3. RC-3A: Bounded `_substitute_expr_in_type` + Pool D5 Narrowing + Literal Depth Cap
// =============================================================================

@(test)
test_w2b_substitute_expr_bounded_and_d5_narrowing_preserved :: proc(t: ^testing.T) {
	// Positive: deeply nested conditional chain with expression-level indexed access narrowing
	// must check rapidly with zero complexity-limit errors while preserving D5 narrowing & literal context.
	{
		start := time.now()
		res := _w2bp_check(`
type DeepCond<T, K extends keyof T> =
	T[K] extends { a: string }
		? T[K] extends { b: number }
			? T[K] extends { c: boolean }
				? T[K] extends { d: string }
					? T[K] extends { e: number }
						? T[K] extends { f: boolean }
							? { a: T[K]["a"]; b: T[K]["b"]; c: T[K]["c"]; d: T[K]["d"]; e: T[K]["e"]; f: T[K]["f"] }
							: T[K]["a"]
						: T[K]["b"]
					: T[K]["c"]
				: T[K]["a"]
			: T[K]["a"]
		: never;

// Pool D5 expression-level narrowing preserved (Record<string, unknown> so base constraint is NOT any!):
type ExtractName<TSchema extends Record<string, unknown>, K extends keyof TSchema> =
	TSchema[K] extends { _: { name: string } } ? { dbName: TSchema[K]["_"]["name"] } : never;

function getDbName<TSchema extends Record<string, unknown>, K extends keyof TSchema>(
	v: ExtractName<TSchema, K>,
): string {
	return v.dbName;
}

// Contextual literal preference through conditionals (within depth cap):
type LitCtx<B> = B extends true ? "alpha" : "beta";
function takeLit(x: LitCtx<true>): "alpha" {
	return x;
}
const rLit = takeLit("alpha");
export type { DeepCond };
export { getDbName, rLit };
`)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "rc3a_bounded_sub_expr_positive")
		testing.expect(t, !_w2bp_has_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), "must not emit T3156")
		testing.expectf(t, elapsed_ms < 200.0, "deep conditional substitution took %.2fms (expected < 200ms)", elapsed_ms)
	}

	// Negative: Pool D5 narrowed property still rejects incompatible target type.
	{
		res := _w2bp_check(`
type ExtractName<TSchema extends Record<string, unknown>, K extends keyof TSchema> =
	TSchema[K] extends { _: { name: string } } ? { dbName: TSchema[K]["_"]["name"] } : never;

function badDbName<TSchema extends Record<string, unknown>, K extends keyof TSchema>(
	v: ExtractName<TSchema, K>,
): number {
	return v.dbName;
}
export { badDbName };
`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_error_count(&res) >= 1, "narrowed string dbName must not be assignable to number")
	}
}

// =============================================================================
// 4. RC-4: Restrictive Probe Suppression + Nested Conditional/Mapped -> unknown
// =============================================================================

@(test)
test_w2b_restrictive_probe_no_t3156_and_sound_early_eval :: proc(t: ^testing.T) {
	// Positive: recursive ts-pattern-style Match<Input, Output, Handled> with nested conditionals
	// and mapped types inside generic refs & tuples must NEVER emit T3156 during speculative
	// restrictive probes, while `Assume<Cfg & { execute: T }, Cfg>` and `TakeTwo` stay exact.
	{
		start := time.now()
		res := _w2bp_check(`
type DeepExclude<A, B> =
	A extends B
		? never
		: A extends readonly [infer H, ...infer T]
			? B extends readonly [infer BH, ...infer BT]
				? [DeepExclude<H, BH>, ...DeepExclude<T, BT>]
				: A
			: A;

type InvertPattern<P, Input> =
	P extends readonly [infer H, ...infer T]
		? Input extends readonly [infer IH, ...infer IT]
			? [InvertPattern<H, IH>, ...InvertPattern<T, IT>]
			: never
		: P extends Record<string, unknown>
			? { [K in keyof P]: K extends keyof Input ? InvertPattern<P[K], Input[K]> : P[K] }
			: P;

type PickReturnValue<A, B> = A extends { __unset: true } ? B : A;

interface Match<Input, Output, Handled = never> {
	with<P, R>(
		pattern: P,
		handler: (val: InvertPattern<P, Input>) => R,
	): Match<DeepExclude<Input, InvertPattern<P, Input>>, PickReturnValue<Output, R>, Handled | P>;
	exhaustive(): Output;
}

declare function match<Input>(value: Input): Match<Input, { __unset: true }>;

function runMatch<T extends { kind: "a"; v: number } | { kind: "b"; s: string }>(input: T) {
	const m = match(input);
	return m;
}

// Verify Drizzle Assume<Cfg & { execute: T }, Cfg> and Zustand TakeTwo still work cleanly!
interface Cfg {
	name: string;
}
type Assume<T, U> = T extends U ? T : U;
function checkAssume<T>(x: Assume<Cfg & { execute: T }, Cfg>): [string, T] {
	return [x.name, x.execute];
}

type TakeTwo<T> = T extends { length: 0 }
	? [undefined, undefined]
	: T extends { length: 1 }
		? [T extends [infer A] ? A : never, undefined]
		: T extends { length: 2 }
			? T
			: T extends { length: 1 | 2 }
				? T
				: never;
type Pair<S> = TakeTwo<[partial: S, replace?: false]>;
function checkTakeTwo<S>(p: Pair<S>): S {
	return p[0];
}

export { runMatch, checkAssume, checkTakeTwo };
`)
		elapsed_ms := time.duration_milliseconds(time.since(start))
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "rc4_restrictive_probe_positive")
		testing.expect(t, !_w2bp_has_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), "speculative restrictive probe must not emit T3156")
		testing.expectf(t, elapsed_ms < 200.0, "ts-pattern Match restrictive check took %.2fms (expected < 200ms)", elapsed_ms)
	}

	// Negative: `Assume<{ execute: T }, Cfg>` must still reject `x.execute` (not a Cfg).
	{
		res := _w2bp_check(`
interface Cfg { name: string; }
type Assume<T, U> = T extends U ? T : U;
function badAssume<T>(x: Assume<{ execute: T }, Cfg>): T {
	return x.execute;
}
export { badAssume };
`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_error_count(&res) >= 1, "Assume<{ execute: T }, Cfg> must still fail x.execute")
	}
}

// =============================================================================
// 5. RC-5B + `xstate`: Overloaded `StepActorLogic<..., TEvent, TInput>` with Free Params
// =============================================================================

@(test)
test_w2b_overloaded_step_actor_logic_with_free_type_params :: proc(t: ^testing.T) {
	// Positive: `StepTransition` has its matching tuple overload FIRST (`=> [TSnapshot, unknown[]]`)
	// and a single-snapshot overload SECOND (last, `=> TSnapshot`), plus free `TEvent`/`TInput`
	// matched against `any` in `ActorLogic`. Retrying `_try_match_infer_overloaded` with `hit_inst = nil`
	// resolves `SnapshotFrom<StepActorLogic<..., TEvent, TInput>>` cleanly!
	{
		res := _w2bp_check(`
interface ActorLogic<TSnapshot, TEvent, TInput = unknown> {
	transition(snapshot: TSnapshot, event: TEvent, scope: unknown): [TSnapshot, unknown[]];
	getInitialSnapshot(scope: unknown, input: TInput): TSnapshot;
}

interface StepTransition<TSnapshot, TEvent> {
	(snapshot: TSnapshot, event: TEvent, scope: unknown): [TSnapshot, unknown[]];
	(snapshot: TSnapshot, event: TEvent, scope: unknown): TSnapshot;
}

interface StepActorLogic<TSnapshot, TEvent, TInput> {
	transition: StepTransition<TSnapshot, TEvent>;
	getInitialSnapshot(scope: unknown, input: TInput): TSnapshot;
}

type SnapshotFrom<T> = T extends ActorLogic<infer TSnapshot, any, any> ? TSnapshot : never;

interface PromiseSnapshot<TOutput, TInput> {
	status: "active" | "done";
	output: TOutput | undefined;
	input: TInput;
}

function handlePromiseActor<TOutput, TInput, TEvent extends { type: string }>(
	snap: SnapshotFrom<StepActorLogic<PromiseSnapshot<TOutput, TInput>, TEvent, TInput>>,
): { out: TOutput | undefined; inp: TInput } {
	const st: "active" | "done" = snap.status;
	void st;
	return { out: snap.output, inp: snap.input };
}
export { handlePromiseActor };
`)
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "xstate_step_actor_logic_positive")
	}

	// Negative: wrong property type on the inferred `SnapshotFrom<StepActorLogic<...>>` MUST fail.
	{
		res := _w2bp_check(`
interface ActorLogic<TSnapshot, TEvent, TInput = unknown> {
	transition(snapshot: TSnapshot, event: TEvent, scope: unknown): [TSnapshot, unknown[]];
	getInitialSnapshot(scope: unknown, input: TInput): TSnapshot;
}
interface StepTransition<TSnapshot, TEvent> {
	(snapshot: TSnapshot, event: TEvent, scope: unknown): [TSnapshot, unknown[]];
	(snapshot: TSnapshot, event: TEvent, scope: unknown): TSnapshot;
}
interface StepActorLogic<TSnapshot, TEvent, TInput> {
	transition: StepTransition<TSnapshot, TEvent>;
	getInitialSnapshot(scope: unknown, input: TInput): TSnapshot;
}
type SnapshotFrom<T> = T extends ActorLogic<infer TSnapshot, any, any> ? TSnapshot : never;
interface PromiseSnapshot<TOutput, TInput> {
	status: "active" | "done";
	output: TOutput | undefined;
	input: TInput;
}
function badHandle<TOutput, TInput, TEvent extends { type: string }>(
	snap: SnapshotFrom<StepActorLogic<PromiseSnapshot<TOutput, TInput>, TEvent, TInput>>,
): number {
	return snap.status;
}
export { badHandle };
`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_error_count(&res) >= 1, "inferred SnapshotFrom status must not be assignable to number")
	}
}

// =============================================================================
// 6. `tanstack-table`: `UnionToIntersection` of Already-Distributed Union of Callables
// =============================================================================

@(test)
test_w2b_union_to_intersection_already_distributed_callables_with_free_params :: proc(t: ^testing.T) {
	// Positive: `ColumnDef<TData, TValue>` is a 6-member union containing free type params `TData`/`TValue`.
	// The inner distributive conditional evaluates to `((x: M1) => any) | ... | ((x: M6) => any)`;
	// the outer non-distributive `infer R` MUST intersect all 6 contravariant callable params!
	{
		res := _w2bp_check(`
type UnionToIntersection<T> = (T extends any ? (x: T) => any : never) extends (x: infer R) => any ? R : never;

interface AccessorKeyColumnDef<TData, TValue> {
	accessorKey: string;
	cell?: (v: TValue) => string;
}
interface AccessorFnColumnDef<TData, TValue> {
	accessorFn: (row: TData) => TValue;
}
interface GroupColumnDef<TData, TValue> {
	columns?: ColumnDef<TData, TValue>[];
}
interface DisplayColumnDef<TData, TValue> {
	id: string;
	header?: string;
}
interface MetaColumnDef<TData, TValue> {
	meta?: { label: string; sample?: TData };
}
interface FooterColumnDef<TData, TValue> {
	footer?: (v: TValue) => string;
}
type ColumnDef<TData, TValue> =
	| AccessorKeyColumnDef<TData, TValue>
	| AccessorFnColumnDef<TData, TValue>
	| GroupColumnDef<TData, TValue>
	| DisplayColumnDef<TData, TValue>
	| MetaColumnDef<TData, TValue>
	| FooterColumnDef<TData, TValue>;

type ColumnDefResolved<TData, TValue> = Partial<UnionToIntersection<ColumnDef<TData, TValue>>>;

function constructColumn<TData, TValue>(col: ColumnDefResolved<TData, TValue>, row: TData) {
	const id: string | undefined = col.id;
	const key: string | undefined = col.accessorKey;
	const val: TValue | undefined = col.accessorFn ? col.accessorFn(row) : undefined;
	const hdr: string | undefined = col.header;
	const lbl: string | undefined = col.meta?.label;
	const ftr: ((v: TValue) => string) | undefined = col.footer;
	return { id, key, val, hdr, lbl, ftr };
}
export { constructColumn };
`)
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "tanstack_u2i_distributed_callables_positive")
	}

	// Negative: invalid property / wrong property type on `ColumnDefResolved<TData, TValue>` MUST fail.
	{
		res := _w2bp_check(`
type UnionToIntersection<T> = (T extends any ? (x: T) => any : never) extends (x: infer R) => any ? R : never;
interface A<T> { id: string; get(): T; }
interface B<U> { count: number; put(u: U): void; }
type Resolved<T, U> = Partial<UnionToIntersection<A<T> | B<U>>>;

function badCol<T, U>(col: Resolved<T, U>) {
	const bad1: number | undefined = col.id;
	const bad2 = col.doesNotExist;
	return [bad1, bad2];
}
export { badCol };
`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w2bp_error_count(&res) >= 2, "wrong prop type and missing prop on U2I result must fail")
	}
}

// =============================================================================
// 7. Final Red-Team B1: `_get_restrictive_instantiation` Must Recurse `.Intersection`
// =============================================================================

@(test)
test_w2b_restrictive_instantiation_intersection_soundness :: proc(t: ^testing.T) {
	// Positive: `[T & MyCond<U>] extends [{ x: string }]` with `T extends { x: any }`
	// must stay deferred at definition time and evaluate to `"NO"` for `{ x: number }`.
	{
		res := _w2bp_check(`
type MyCond<U> = U extends string ? { b: number } : { c: boolean };
type Test1<T extends { x: any }, U> = [T & MyCond<U>] extends [{ x: string }] ? "YES" : "NO";
type Test2<T extends { x: any }> = [T & { y: number }] extends [{ x: string }] ? "YES" : "NO";
const a: Test1<{ x: number }, string> = "NO";
const c: Test2<{ x: number }> = "NO";
export { a, c };
`)
		defer check_memory_result_destroy(&res)
		_w2bp_expect_ok(t, &res, "b1_restrictive_intersection_positive")
	}

	// Negative (soundness): assigning `"YES"` to `Test1<{ x: number }, string>`, `Test2<{ x: number }>`,
	// or uninstantiated `Test1<T, U>` / `Test2<T>` MUST all fail with T3131.
	{
		res := _w2bp_check(`
type MyCond<U> = U extends string ? { b: number } : { c: boolean };
type Test1<T extends { x: any }, U> = [T & MyCond<U>] extends [{ x: string }] ? "YES" : "NO";
type Test2<T extends { x: any }> = [T & { y: number }] extends [{ x: string }] ? "YES" : "NO";
const b: Test1<{ x: number }, string> = "YES";
const d: Test2<{ x: number }> = "YES";
function fn<T extends { x: any }, U>(v: Test1<T, U>, w: Test2<T>) {
	const bad1: "YES" = v;
	const bad2: "YES" = w;
	return [bad1, bad2];
}
export { b, d, fn };
`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w2bp_error_count(&res), 4)
	}
}
