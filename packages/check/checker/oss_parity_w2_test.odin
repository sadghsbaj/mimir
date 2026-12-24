#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_w2_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_w2_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_w2_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _w2_error_count(res)
	if errs != 0 {
		_w2_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_w2_expect_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result, expected_min: int = 1) {
	errs := _w2_error_count(res)
	if errs < expected_min {
		_w2_log_diags(res)
	}
	testing.expect(t, errs >= expected_min, "expected at least one type error")
}

@(private = "file", require_results)
_w2_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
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
// 1. Non-Array Rest Parameters & Union-of-Tuples Spread Arguments
// =============================================================================

@(test)
test_w2_non_array_rest_and_union_of_tuples_spread :: proc(t: ^testing.T) {
	// Positive cases: union-of-tuples rest params, readonly spread mutability stripping,
	// leading fixed + non-array rest, variadic tuple tail, optional params + union spread.
	ok_res := _w2_check(`
declare function parseUpdate(
	...args: [{ a: number }] | [string, number]
): void;

function set(
	...args: [{ a: number }] | [string, number]
): void {
	parseUpdate(...args);
}

// Readonly union-of-tuples spread passed to mutable union-of-tuples rest param:
declare const roArgs: readonly [{ a: number }] | readonly [string, number];
parseUpdate(...roArgs);

// Direct positional calls matching each union branch:
parseUpdate({ a: 42 });
parseUpdate("col", 123);

// Leading fixed param + non-array rest param:
declare function prefixed(tag: boolean, ...args: [string] | [number, boolean]): void;
declare const tailUnion: [string] | [number, boolean];
prefixed(true, ...tailUnion);
prefixed(false, "ok");
prefixed(true, 1, false);

// Variadic tuple tail rest parameter:
declare function withTail(a: number, ...rest: [string, ...boolean[], number]): void;
withTail(1, "head", true, false, 99);
withTail(1, "head", 99);

// Empty tuple branch in union-of-tuples rest:
declare function optUnion(...args: [] | [string]): void;
declare const emptyTup: [];
optUnion();
optUnion(...emptyTup);
optUnion("hello");

// Callee without non-array rest param (all optional) called with union-of-tuples spread:
declare function optParams(a?: string, b?: number): void;
declare const optSpread: [string] | [string, number];
optParams(...optSpread);

void set;
`)
	defer check_memory_result_destroy(&ok_res)
	_w2_expect_ok(t, &ok_res)

	// Negative 1: correlated tuple position mismatch (branch 0's string + branch 1's boolean).
	bad_corr := _w2_check(`
declare function f(...args: [string] | [number, boolean]): void;
f("wrong", true);
`)
	defer check_memory_result_destroy(&bad_corr)
	_w2_expect_errors(t, &bad_corr)

	// Negative 2: mismatched union-of-tuples spread against union-of-tuples rest param.
	bad_spread := _w2_check(`
declare function f(...args: [string] | [number, boolean]): void;
declare const bad: [string] | [boolean, number];
f(...bad);
`)
	defer check_memory_result_destroy(&bad_spread)
	_w2_expect_errors(t, &bad_spread)

	// Negative 3: empty tuple spread against non-empty union-of-tuples rest param.
	bad_empty := _w2_check(`
declare function f(...args: [string] | [number, boolean]): void;
declare const empty: [];
f(...empty);
`)
	defer check_memory_result_destroy(&bad_empty)
	_w2_expect_errors(t, &bad_empty)

	// Negative 4: variadic tuple tail element type mismatch.
	bad_tail := _w2_check(`
declare function withTail(a: number, ...rest: [string, ...boolean[], number]): void;
withTail(1, "head", true, "not-a-number");
`)
	defer check_memory_result_destroy(&bad_tail)
	_w2_expect_errors(t, &bad_tail)

	// Negative 5: union-of-tuples spread ahead of unsatisfied required params (TS2556 / callWithSpread5).
	bad_req := _w2_check(`
declare const x: number;
declare const u: [number, number] | [number, number, number];
declare function fn(a: number, b: number, c: number, ...rest: number[]): void;
fn(...u, x);
`)
	defer check_memory_result_destroy(&bad_req)
	_w2_expect_errors(t, &bad_req)

	// Negative 6: incompatible union-of-tuples spread against all-optional callee.
	bad_opt_spread := _w2_check(`
declare function optParams(a?: string, b?: number): void;
declare const badSpread: [string] | [number, number];
optParams(...badSpread);
`)
	defer check_memory_result_destroy(&bad_opt_spread)
	_w2_expect_errors(t, &bad_opt_spread)
}

// =============================================================================
// 2. Unconditional Inference Constraint Clamping & Union Contextual Array Elem
// =============================================================================

@(test)
test_w2_inference_constraint_clamping_and_union_array_context :: proc(t: ^testing.T) {
	// Positive: overloaded generic method with dependent constraint union containing
	// string literals + readonly array (Kysely `.where('type', 'in', ['table', 'view'])`),
	// plus string-like union filtering and multi-array union contextualization.
	ok_res := _w2_check(`
type Expr<V> = { readonly _v: V };
type OperandOrList<T> = T | readonly T[] | Expr<T>;

interface Query<Row> {
	where<K extends keyof Row, V extends OperandOrList<Row[K]>>(
		lhs: K,
		op: "in" | "=" | "!=",
		rhs: V,
	): Query<Row>;
	where(cb: (q: Query<Row>) => boolean): Query<Row>;
}

interface SqliteMaster {
	type: "table" | "view" | "index" | "trigger";
	name: string;
}

declare const q: Query<SqliteMaster>;
const q2 = q.where("type", "in", ["table", "view"]).where("name", "=", "users");

// String constituent in contextual union must never shadow array element literals via String[number]:
declare function acceptStrOrLiterals(v: string | readonly ("alpha" | "beta")[]): void;
acceptStrOrLiterals(["alpha", "beta"]);

// Multiple array constituents in contextual union must all contribute contextual element types:
declare function acceptMultiArrays(v: "ignored" | readonly ("a" | "b")[] | readonly ("c" | "d")[]): void;
acceptMultiArrays(["a", "b"]);
acceptMultiArrays(["c", "d"]);

void q2;
`)
	defer check_memory_result_destroy(&ok_res)
	_w2_expect_ok(t, &ok_res)

	// Negative 1: invalid element literal inside array contextualized by union must still fail.
	bad_elem := _w2_check(`
type OperandOrList<T> = T | readonly T[];
interface Query<Row> {
	where<K extends keyof Row, V extends OperandOrList<Row[K]>>(lhs: K, op: "in" | "=", rhs: V): Query<Row>;
	where(cb: (q: Query<Row>) => boolean): Query<Row>;
}
interface SqliteMaster { type: "table" | "view"; }
declare const q: Query<SqliteMaster>;
q.where("type", "in", ["table", "bogus"]);
`)
	defer check_memory_result_destroy(&bad_elem)
	_w2_expect_errors(t, &bad_elem)

	// Negative 2: incompatible overload arguments must still be rejected after unconditional clamping.
	bad_overload := _w2_check(`
declare function pick<T extends string>(x: T): T;
declare function pick<T extends number>(x: T): T;
pick(true);
`)
	defer check_memory_result_destroy(&bad_overload)
	_w2_expect_errors(t, &bad_overload)
}

// =============================================================================
// 3. Self-Recursive Variance & Monotone Conditional Check Variance
// =============================================================================

@(test)
test_w2_self_recursive_variance_and_monotone_conditional_check :: proc(t: ^testing.T) {
	// Positive: Kysely SelectQueryBuilder pattern ($if with compound self-recursion + Omit<O2, keyof O>
	// and $assertType with monotone conditional check `O extends T ? ... : ...`) resolves O as Covariant!
	ok_res := _w2_check(`
interface Builder<DB, TB extends keyof DB, O> {
	execute(): O[];
	$if<O2>(
		condition: boolean,
		func: (qb: this) => Builder<any, any, O & O2>,
	): Builder<DB, TB, O & Partial<Omit<O2, keyof O>>>;
	$assertType<T extends O>(): O extends T ? Builder<DB, TB, T> : { __error__: true };
}

class BuilderImpl<DB, TB extends keyof DB, O> implements Builder<DB, TB, O> {
	execute(): O[] { return []; }
	$if<O2>(
		condition: boolean,
		func: (qb: this) => Builder<any, any, O & O2>,
	): Builder<DB, TB, O & Partial<Omit<O2, keyof O>>> {
		if (condition) {
			return func(this);
		}
		return this as any;
	}
	$assertType<T extends O>(): O extends T ? Builder<DB, TB, T> : { __error__: true } {
		return this as any;
	}
}

interface CondCov<T> {
	readonly value: T;
	check(): T extends string ? number : boolean;
}

type AlwaysStr<T> = T extends number ? string : string;
interface ConstCondBox<T> {
	val: AlwaysStr<T>;
}
declare const cbNum: ConstCondBox<number>;
const cbBool: ConstCondBox<boolean> = cbNum;
void [BuilderImpl, cbBool];
`)
	defer check_memory_result_destroy(&ok_res)
	_w2_expect_ok(t, &ok_res)

	c := ok_res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c != nil {
		b_v := get_type_param_variances(c, _w2_find_global_sym(c, "Builder"))
		testing.expect_value(t, len(b_v), 3)
		testing.expect_value(t, b_v[2] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
		testing.expect(t, .Unmeasurable not_in b_v[2], "Builder O must not be Unmeasurable")

		cc_v := get_type_param_variances(c, _w2_find_global_sym(c, "CondCov"))
		testing.expect_value(t, len(cc_v), 1)
		testing.expect_value(t, cc_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})

		const_v := get_type_param_variances(c, _w2_find_global_sym(c, "ConstCondBox"))
		testing.expect_value(t, len(const_v), 1)
		testing.expect_value(t, const_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Independent})
	}

	// Negative 1: explicit `out T` variance annotation MUST still report TS2636 on contravariant
	// compound self-recursion (`strict_self_rec = true` in `_check_explicit_variance_annotations`).
	bad_explicit := _w2_check(`
interface Box<out T> {
	value: T;
	map(): Box<(x: T) => void>;
}
declare const b: Box<string>;
void b;
`)
	defer check_memory_result_destroy(&bad_explicit)
	_w2_expect_errors(t, &bad_explicit)

	// Negative 2: exact same-slot contravariant self-recursion MUST still flip variance to Invariant.
	bad_contra_rec := _w2_check(`
interface ContraRec<T> {
	readonly val: T;
	consume: (x: ContraRec<T>) => void;
}
declare const cs: ContraRec<string>;
const csu: ContraRec<string | number> = cs;
void csu;
`)
	defer check_memory_result_destroy(&bad_contra_rec)
	_w2_expect_errors(t, &bad_contra_rec)

	// Negative 3: incompatible covariant Builder output types MUST still fail.
	bad_builder := _w2_check(`
interface Builder<DB, TB extends keyof DB, O> {
	execute(): O[];
	$if<O2>(condition: boolean, func: (qb: this) => Builder<any, any, O & O2>): Builder<DB, TB, O & Partial<Omit<O2, keyof O>>>;
	$assertType<T extends O>(): O extends T ? Builder<DB, TB, T> : { __error__: true };
}
interface DB { t: { id: number } }
declare const b1: Builder<DB, "t", { a: number }>;
const b2: Builder<DB, "t", { a: string }> = b1;
void b2;
`)
	defer check_memory_result_destroy(&bad_builder)
	_w2_expect_errors(t, &bad_builder)
}
