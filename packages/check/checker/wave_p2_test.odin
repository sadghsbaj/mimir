#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wp2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wp2_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_wp2_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_wp2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _wp2_error_count(res)
	if errs != 0 {
		_wp2_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file", require_results)
_wp2_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	sid := _lookup_global_symbol(c, name)
	if sid == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sid)
}

// =============================================================================
// 1A. Structural Variance: Wrapper-Tuple & Monotone Conditionals
// =============================================================================

@(test)
test_wave_p2_variance_wrapper_tuple_and_monotone_conditionals :: proc(t: ^testing.T) {
	res := _wp2_check(`
type DrainCov<T> = [T] extends [unknown] ? { readonly value: T } : never;
type DrainContra<T> = [T] extends [any] ? (x: T) => void : never;
type OutputOf<T> = T extends { _zod: { output: any } } ? T["_zod"]["output"] : unknown;
type CondContraUnknown<T> = T extends { a: any } ? (x: T) => void : unknown;

interface WrapDrainCov<T> {
	inner: DrainCov<T>;
}
interface WrapDrainContra<T> {
	inner: DrainContra<T>;
}
interface ConstrainedZodLike<T extends { _zod: { output: any } }> {
	readonly out: OutputOf<T>;
}
interface UnconstrainedZodLike<T> {
	readonly out: OutputOf<T>;
}
interface WrapCondContraUnknown<T> {
	fn: CondContraUnknown<T>;
}

declare const dcSub: WrapDrainCov<"hi">;
declare let dcSup: WrapDrainCov<string>;
dcSup = dcSub;

declare const dcnSup: WrapDrainContra<string>;
declare let dcnSub: WrapDrainContra<"hi">;
dcnSub = dcnSup;

declare const czSub: ConstrainedZodLike<{ _zod: { output: "a" } }>;
declare let czSup: ConstrainedZodLike<{ _zod: { output: string } }>;
czSup = czSub;

declare const uzSub: UnconstrainedZodLike<{ _zod: { output: "a" } }>;
declare let uzSup: UnconstrainedZodLike<{ _zod: { output: string } }>;
uzSup = uzSub;
`)
	defer check_memory_result_destroy(&res)
	_wp2_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	dc_v := get_type_param_variances(c, _wp2_find_global_sym(c, "WrapDrainCov"))
	testing.expect(t, len(dc_v) == 1 && dc_v[0] == {.Covariant}, "DrainCov wrapper tuple must measure as pure Covariant")

	dcn_v := get_type_param_variances(c, _wp2_find_global_sym(c, "WrapDrainContra"))
	testing.expect(t, len(dcn_v) == 1 && dcn_v[0] == {.Contravariant}, "DrainContra wrapper tuple must measure as pure Contravariant")

	cz_v := get_type_param_variances(c, _wp2_find_global_sym(c, "ConstrainedZodLike"))
	testing.expect(t, len(cz_v) == 1 && cz_v[0] == {.Covariant}, "Constrained OutputOf<T> must measure as pure Covariant")

	uz_v := get_type_param_variances(c, _wp2_find_global_sym(c, "UnconstrainedZodLike"))
	testing.expect(t, len(uz_v) == 1 && uz_v[0] == {.Covariant}, "Unconstrained OutputOf<T> with unknown false branch must measure as pure Covariant")

	ccu_v := get_type_param_variances(c, _wp2_find_global_sym(c, "WrapCondContraUnknown"))
	testing.expect(
		t,
		len(ccu_v) == 1 && ccu_v[0] == {.Covariant, .Contravariant},
		"Contravariant true branch with unknown false branch must measure as Invariant (sound boundary)",
	)

	// Negative checks: reversed directions must still be rejected!
	res_neg := _wp2_check(`
type DrainCov<T> = [T] extends [unknown] ? { readonly value: T } : never;
type OutputOf<T> = T extends { _zod: { output: any } } ? T["_zod"]["output"] : unknown;
interface WrapDrainCov<T> { inner: DrainCov<T>; }
interface UnconstrainedZodLike<T> { readonly out: OutputOf<T>; }

declare const dcSup: WrapDrainCov<string>;
const bad1: WrapDrainCov<"hi"> = dcSup;

declare const uzSup: UnconstrainedZodLike<{ _zod: { output: string } }>;
const bad2: UnconstrainedZodLike<{ _zod: { output: "a" } }> = uzSup;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wp2_error_count(&res_neg) >= 2, "reversed covariant wrapper/monotone conditional assignments must fail")
}

// =============================================================================
// 1B. Structural Variance: Mutual Recursion Un-Poisoned (.Covariant + .Unreliable)
// =============================================================================

@(test)
test_wave_p2_variance_mutual_recursion_unpoisoned_and_sound :: proc(t: ^testing.T) {
	res := _wp2_check(`
type OutputOf<T> = T extends { _zod: { output: any } } ? T["_zod"]["output"] : unknown;

interface ZodLikeType<O> {
	readonly _zod: { output: O };
	optional(): ZodLikeOptional<this>;
}
interface ZodLikeOptional<T extends ZodLikeType<any>> extends ZodLikeType<OutputOf<T> | undefined> {
	unwrap(): T;
}

interface QueryBuilder<DB, TB, O> {
	where(cb: (eb: ExprBuilder<DB, TB>) => boolean): QueryBuilder<DB, TB, O>;
	execute(): Promise<O[]>;
}
interface ExprBuilder<DB, TB> {
	selectFrom(): QueryBuilder<DB, TB, {}>;
}

// Contravariant mutual cycle: MUST NOT falsely cache ContraB as pure Covariant!
interface ContraA<T> {
	consume: (x: T) => void;
	toB(): ContraB<T>;
}
interface ContraB<T> {
	toA(): ContraA<T>;
}

declare const qbSub: QueryBuilder<{ u: { id: 1 } }, "u", { id: 1 }>;
declare let qbSup: QueryBuilder<{ u: { id: number } }, string, { id: number }>;
qbSup = qbSub;
`)
	defer check_memory_result_destroy(&res)
	_wp2_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	qb_v := get_type_param_variances(c, _wp2_find_global_sym(c, "QueryBuilder"))
	testing.expect_value(t, len(qb_v), 3)
	testing.expect(t, .Unmeasurable not_in qb_v[0], "mutually recursive QueryBuilder<DB> must NOT be poisoned with .Unmeasurable")
	testing.expect(t, (.Covariant in qb_v[0]) && (.Unreliable in qb_v[0]), "QueryBuilder<DB> must be .Covariant + .Unreliable")

	eb_v := get_type_param_variances(c, _wp2_find_global_sym(c, "ExprBuilder"))
	testing.expect_value(t, len(eb_v), 2)
	testing.expect(t, .Unmeasurable not_in eb_v[0], "mutually recursive ExprBuilder<DB> must NOT be poisoned with .Unmeasurable")
	testing.expect(t, (.Covariant in eb_v[0]) && (.Unreliable in eb_v[0]), "ExprBuilder<DB> must be .Covariant + .Unreliable")

	zo_v := get_type_param_variances(c, _wp2_find_global_sym(c, "ZodLikeOptional"))
	testing.expect_value(t, len(zo_v), 1)
	testing.expect(t, .Unmeasurable not_in zo_v[0], "ZodLikeOptional<T> must NOT be poisoned with .Unmeasurable")
	testing.expect(t, .Covariant in zo_v[0], "ZodLikeOptional<T> must be Covariant")

	// Query ContraA first, then ContraB: ContraB must reflect ContraA's contravariance (Invariant + Unreliable),
	// NEVER prematurely cached as pure Covariant!
	ca_v := get_type_param_variances(c, _wp2_find_global_sym(c, "ContraA"))
	cb_v := get_type_param_variances(c, _wp2_find_global_sym(c, "ContraB"))
	testing.expect(t, len(ca_v) == 1 && (.Contravariant in ca_v[0]), "ContraA must include .Contravariant")
	testing.expect(t, len(cb_v) == 1 && (.Contravariant in cb_v[0]), "ContraB must include .Contravariant even when ContraA was queried first")

	// Negative checks: invalid directions must fail!
	res_neg := _wp2_check(`
interface ContraA<T> {
	consume: (x: T) => void;
	toB(): ContraB<T>;
}
interface ContraB<T> {
	toA(): ContraA<T>;
}
declare const bSub: ContraB<"a">;
const bad: ContraB<string> = bSub;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wp2_error_count(&res_neg) >= 1, "ContraB<'a'> must NOT assign to ContraB<string>")
}

// =============================================================================
// 2. Bounded Empirical Marker-Probe Fallback for Unmeasurable Conditionals (Hono Context<E>)
// =============================================================================

@(test)
test_wave_p2_bounded_marker_probe_for_hono_context_conditional :: proc(t: ^testing.T) {
	res := _wp2_check(`
type IsAny<T> = boolean extends (T extends never ? true : false) ? true : false;
interface Env {
	Variables?: Record<string, any>;
}
type SetVar<E extends Env> = <K extends keyof E["Variables"]>(key: K, value: E["Variables"][K]) => void;
type GetVar<E extends Env> = <K extends keyof E["Variables"]>(key: K) => E["Variables"][K];

class MiniContext<E extends Env = any, P extends string = any> {
	readonly env!: E;
	readonly path!: P;
	get set(): SetVar<IsAny<E> extends true ? { Variables: Record<PropertyKey, any> } : E> {
		return (() => {}) as any;
	}
	get get(): GetVar<IsAny<E> extends true ? { Variables: Record<PropertyKey, any> } : E> {
		return (() => undefined) as any;
	}
}

type MyEnv = { Variables: { userId: string } };
declare const ctxTyped: MiniContext<MyEnv, "/users">;
declare const ctxAny: MiniContext<any, any>;

const toAny: MiniContext<any, any> = ctxTyped;
const fromAny: MiniContext<MyEnv, "/users"> = ctxAny;
`)
	defer check_memory_result_destroy(&res)
	_wp2_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c != nil {
		ctx_v := get_type_param_variances(c, _wp2_find_global_sym(c, "MiniContext"))
		testing.expect_value(t, len(ctx_v), 2)
		testing.expect(t, .Unmeasurable not_in ctx_v[0], "MiniContext<E> must resolve via bounded marker probe (not .Unmeasurable)")
		testing.expect_value(t, ctx_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant, .Contravariant})
	}

	// Exact Hono Context pattern: `errorHandler: (err: Error, c: HonoCtx<E>) => void` (defaulted P/I!)
	// + `env: E["Bindings"]` + `get set()` / `get get()` with `IsAny<E>`!
	res_hono := _wp2_check(`
type IsAny<T> = boolean extends (T extends never ? true : false) ? true : false;
interface Env {
	Bindings?: Record<string, any>;
	Variables?: Record<string, any>;
}
type ErrorHandler<E extends Env = any> = (err: Error, c: HonoCtx<E>) => void;
interface SetVar<E extends Env> {
	<K extends keyof E["Variables"]>(key: K, value: E["Variables"][K]): void;
}
interface GetVar<E extends Env> {
	<K extends keyof E["Variables"]>(key: K): E["Variables"][K];
}
class HonoCtx<E extends Env = any, P extends string = any, I = {}> {
	readonly errorHandler: ErrorHandler<E> | undefined;
	env!: E["Bindings"];
	readonly path!: P;
	readonly input!: I;
	get set(): SetVar<IsAny<E> extends true ? { Variables: Record<PropertyKey, any> } : E> {
		return (() => {}) as any;
	}
	get get(): GetVar<IsAny<E> extends true ? { Variables: Record<PropertyKey, any> } : E> {
		return (() => undefined) as any;
	}
}
declare const hTyped: HonoCtx<{ Bindings: { DB: string } }, "/users", {}>;
declare const hAny: HonoCtx<any, any, {}>;
const okToAny: HonoCtx<any, any, {}> = hTyped;
const okFromAny: HonoCtx<{ Bindings: { DB: string } }, "/users", {}> = hAny;
`)
	defer check_memory_result_destroy(&res_hono)
	if res_hono.checker != nil {
		hv := get_type_param_variances(res_hono.checker, _wp2_find_global_sym(res_hono.checker, "HonoCtx"))
		testing.expect_value(t, len(hv), 3)
		testing.expect_value(t, hv[0], ct.Variance_Flags{.Covariant, .Contravariant})
	}
	_wp2_expect_ok(t, &res_hono)

	// Negative check: incompatible concrete environments MUST fail with ZERO `<marker:` leaks!
	res_neg := _wp2_check(`
type IsAny<T> = boolean extends (T extends never ? true : false) ? true : false;
interface Env { Variables?: Record<string, any>; }
type SetVar<E extends Env> = (v: E) => void;
class MiniContext<E extends Env = any> {
	readonly env!: E;
	get set(): SetVar<IsAny<E> extends true ? { Variables: Record<PropertyKey, any> } : E> {
		return (() => {}) as any;
	}
}
declare const cNum: MiniContext<{ Variables: { x: number } }>;
const bad: MiniContext<{ Variables: { x: string } }> = cNum;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wp2_error_count(&res_neg) >= 1, "MiniContext<{x: number}> must NOT assign to MiniContext<{x: string}>")
	for d in res_neg.diags.items {
		testing.expect(t, !strings.contains(d.expected, "marker:"), "no marker leak in expected diag")
		testing.expect(t, !strings.contains(d.found, "marker:"), "no marker leak in found diag")
		testing.expect(t, !strings.contains(d.hint, "marker:"), "no marker leak in hint diag")
	}

	// Performance guard check: giant shape (> 48 props) with unmeasurable conditional must NOT probe!
	sb, _ := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "type IsAny<T> = boolean extends (T extends never ? true : false) ? true : false;\n")
	strings.write_string(&sb, "interface HugeCond<E> {\n")
	strings.write_string(&sb, "\tcond: IsAny<E> extends true ? { a: any } : E;\n")
	for i in 0 ..< 55 {
		strings.write_string(&sb, "\tp")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": E;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, "declare const hc: HugeCond<number>;\n")

	start := time.now()
	res_big := _wp2_check(strings.to_string(sb))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res_big)
	_wp2_expect_ok(t, &res_big)
	if res_big.checker != nil {
		hv := get_type_param_variances(res_big.checker, _wp2_find_global_sym(res_big.checker, "HugeCond"))
		testing.expect(
			t,
			len(hv) == 1 && (.Unreliable in hv[0]) && (hv[0] & VARIANCE_MASK_BASE) == {.Covariant, .Contravariant},
			"giant (>48 props) unmeasurable conditional must be Invariant | Unreliable",
		)
	}
	testing.expectf(t, elapsed_ms < 200.0, "giant conditional guard must stay fast, got %.2fms", elapsed_ms)
}

// =============================================================================
// 3A & 3B. Generic `new Class(...)` Raw Shell & `implements`/`extends` Return-Type Inference
// =============================================================================

@(test)
test_wave_p2_new_generic_class_raw_shell_and_implements_return_inference :: proc(t: ^testing.T) {
	res := _wp2_check(`
interface QueryProps {
	readonly id: number;
}
interface SelectExpr<O> {
	readonly _output: O;
}
interface SelectQB<DB, TB extends keyof DB, O> extends SelectExpr<O> {
	readonly _db: DB;
	readonly _tb: TB;
	execute(): O[];
}
class SelectQBImpl<DB, TB extends keyof DB, O> implements SelectQB<DB, TB, O> {
	readonly _db!: DB;
	readonly _tb!: TB;
	readonly _output!: O;
	private readonly props: QueryProps;
	constructor(props: QueryProps) {
		this.props = props;
	}
	execute(): O[] {
		return [];
	}
}

// Fix 3A: Direct raw generic class shell return-type inference (new RawBox(...) -> RawBox<T>).
class RawBox<T, U> {
	readonly first!: T;
	readonly second!: U;
	constructor(public tag: string) {}
}
function makeRawBox<A, B>(): RawBox<A, B> {
	return new RawBox("ok");
}
const concreteBox: RawBox<number, string> = new RawBox("direct");
const boxFirst: number = concreteBox.first;
const boxSecond: string = concreteBox.second;

// Fix 3B: Return-type inference via target implements clause (SelectQBImpl implements SelectQB).
function createSelectQB<DB, TB extends keyof DB, O>(props: QueryProps): SelectQB<DB, TB, O> {
	return new SelectQBImpl(props);
}
type MyDB = { users: { id: number; name: string } };
const qb: SelectQB<MyDB, "users", { id: number }> = new SelectQBImpl({ id: 1 });
const rows: { id: number }[] = qb.execute();

// Fix 3B (extends): Return-type inference via target extends base class chain.
class BaseHolder<K, V> {
	readonly key!: K;
	readonly val!: V;
}
class SubHolder<K, V> extends BaseHolder<K, V> {
	constructor(public label: string) {
		super();
	}
}
const held: BaseHolder<"id", boolean> = new SubHolder("sub");
const hk: "id" = held.key;
const hv: boolean = held.val;
`)
	defer check_memory_result_destroy(&res)
	_wp2_expect_ok(t, &res)

	// Negative check: mismatched concrete type from inferred `new SelectQBImpl(...)` must fail!
	res_neg := _wp2_check(`
interface QueryProps { readonly id: number; }
interface SelectQB<DB, TB extends keyof DB, O> {
	execute(): Promise<O[]>;
}
class SelectQBImpl<DB, TB extends keyof DB, O> implements SelectQB<DB, TB, O> {
	constructor(_props: QueryProps) {}
	execute(): Promise<O[]> { return Promise.resolve([]); }
}
type MyDB = { users: { id: number } };
const qb: SelectQB<MyDB, "users", { id: number }> = new SelectQBImpl({ id: 1 });
const badRows: Promise<string[]> = qb.execute();
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wp2_error_count(&res_neg) >= 1, "inferred SelectQB<..., {id: number}>.execute() must reject Promise<string[]>")
}

// =============================================================================
// 4. Contextual Return Literal/Tuple Unwrapping (Readonly, Omit, Indexed_Access)
// =============================================================================

@(test)
test_wave_p2_return_context_literal_unwrapping :: proc(t: ^testing.T) {
	res := _wp2_check(`
declare function id<T>(x: T): T;
declare function freeze<T>(x: T): Readonly<T>;

const rReadonly: Readonly<{ status: "aborted"; pair: [number, "ok"] }> = freeze({
	status: "aborted",
	pair: [1, "ok"],
});

const rOmit: Omit<{ kind: "ready"; extra: number }, "extra"> = id({
	kind: "ready",
});

interface SchemaShape {
	_zod: {
		def: {
			type: "string";
			tuple: [1, 2];
		};
	};
}
function buildDef<T extends SchemaShape>(): T["_zod"]["def"] {
	const d: SchemaShape["_zod"]["def"] = id({
		type: "string",
		tuple: [1, 2],
	});
	return d as T["_zod"]["def"];
}

interface GenericDefCarrier<T extends { _zod: { def: { type: "string" } } }> {
	def: T["_zod"]["def"];
}
function checkIndexedReturn<T extends { _zod: { def: { type: "string" } } }>(
	wrap: <U extends { type: "string" }>(x: U) => U,
): T["_zod"]["def"] {
	return wrap({ type: "string" }) as T["_zod"]["def"];
}
`)
	defer check_memory_result_destroy(&res)
	_wp2_expect_ok(t, &res)

	// Negative check: wrong literal value inside Readonly / Omit / Indexed_Access return context must fail!
	res_neg := _wp2_check(`
declare function freeze<T>(x: T): Readonly<T>;
const bad: Readonly<{ status: "aborted" }> = freeze({ status: "wrong" });
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wp2_error_count(&res_neg) >= 1, "wrong literal inside Readonly return context must fail")
}
