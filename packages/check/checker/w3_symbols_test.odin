#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_w3s_check :: proc(src: string, cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w3s_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			errs += 1
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file", require_results)
_w3s_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.severity == .Error && d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_w3s_count_tag :: proc(res: ^Check_Memory_Result, tag: string) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.tag == tag {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_w3s_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

// =============================================================================
// 1. Perf-7: Large Feature Intersection Property Lookup, L1 Cache & Proto Fallback
// =============================================================================

@(test)
test_w3_perf7_large_intersection_prop_cache_and_proto :: proc(t: ^testing.T) {
	// 22-way intersection (exceeds old [16] stack buffer) + repeated lookups + Object.prototype fallback.
	res := _w3s_check(`
interface F01<T> { f01(): T }
interface F02<T> { f02(): T }
interface F03<T> { f03(): T }
interface F04<T> { f04(): T }
interface F05<T> { f05(): T }
interface F06<T> { f06(): T }
interface F07<T> { f07(): T }
interface F08<T> { f08(): T }
interface F09<T> { f09(): T }
interface F10<T> { f10(): T }
interface F11<T> { f11(): T }
interface F12<T> { f12(): T }
interface F13<T> { f13(): T }
interface F14<T> { f14(): T }
interface F15<T> { f15(): T }
interface F16<T> { f16(): T }
interface F17<T> { f17(): T }
interface F18<T> { f18(): T }
interface F19<T> { f19(): T }
interface F20<T> { f20(): T }
interface F21<T> { f21(): this }
interface F22<T> { readonly tag: string }

type BigTable<T> =
  F01<T> & F02<T> & F03<T> & F04<T> & F05<T> & F06<T> & F07<T> & F08<T> &
  F09<T> & F10<T> & F11<T> & F12<T> & F13<T> & F14<T> & F15<T> & F16<T> &
  F17<T> & F18<T> & F19<T> & F20<T> & F21<T> & F22<T>;

function useTable(tbl: BigTable<number>): number {
  const a: number = tbl.f01();
  const b: number = tbl.f20();
  const c: number = tbl.f21().f15();
  const d: string = tbl.tag;
  const s: string = tbl.toString();
  void d; void s;
  return a + b + c;
}
void useTable;
`)
	defer check_memory_result_destroy(&res)
	_w3s_expect_ok(t, &res, "perf7_22way_intersection")
	testing.expect(t, res.checker.prop_lookup_cache != nil, "L1 prop_lookup_cache must be lazily populated on finalized intersection lookups")

	// Negative: missing property on 22-way intersection still reports property_not_exist cleanly.
	res_neg := _w3s_check(`
interface A1 { a1: number }
interface A2 { a2: number }
declare const x: A1 & A2;
const bad = x.nonexistent;
void bad;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _w3s_has_tag(&res_neg, "property_not_exist"), "missing property on intersection must still fail")
}

@(test)
test_w3_perf7_prop_lookup_cache_invalidated_on_static_class_members :: proc(t: ^testing.T) {
	// Red-team regression: static getter referencing a later unannotated static field must not
	// poison `prop_lookup_cache` with the provisional `TYPE_ANY` shell before Pass 2B finishes.
	res_getter := _w3s_check(`
class C {
  static get a() { return C.b; }
  static b = 123;
}
const ok: number = C.b;
const bad: string = C.b;
void ok; void bad;
`)
	defer check_memory_result_destroy(&res_getter)
	testing.expect_value(t, _w3s_count_tag(&res_getter, "type_not_assignable"), 1)

	// Same check when a static field initializer reads a later unannotated static field.
	res_field := _w3s_check(`
class D {
  static a = D.b;
  static b = 123;
}
const bad: string = D.b;
void bad;
`)
	defer check_memory_result_destroy(&res_field)
	testing.expect(t, _w3s_has_tag(&res_field, "type_not_assignable"), "C.b must resolve to number, not stale TYPE_ANY")
}

// =============================================================================
// 2. Perf-6 & X-1: Deep Generic Alias DAG Caching, Boundary Flattening & Real Cycles
// =============================================================================

@(test)
test_w3_x1_perf6_deep_generic_alias_dag_and_cycle_guard :: proc(t: ^testing.T) {
	// Deep non-recursive diamond generic alias DAG (18+ params & layers):
	// Previously hit instantiation_budget_limit / instantiation_depth_limit when
	// `resolving_type_alias_depth > 0` disabled all caches and `.Object` double-counted depth.
	res := _w3s_check(`
type Compute<T> = { [K in keyof T]: T[K] } & {};
type Wrap1<A, B> = Compute<{ a: A; b: B }>;
type Wrap2<A, B> = Compute<Wrap1<A, B> & { c: Wrap1<B, A> }>;
type Wrap3<A, B> = Compute<Wrap2<A, B> & { d: Wrap2<B, A> }>;
type Wrap4<A, B> = Compute<Wrap3<A, B> & { e: Wrap3<B, A> }>;
type Wrap5<A, B> = Compute<Wrap4<A, B> & { f: Wrap4<B, A> }>;
type Wrap6<A, B> = Compute<Wrap5<A, B> & { g: Wrap5<B, A> }>;

// 18-parameter conditional boundary (tests Perf-6 [32] stack buffers & unique outer_slice fast path).
type BigCond<
  T1, T2, T3, T4, T5, T6, T7, T8, T9,
  T10, T11, T12, T13, T14, T15, T16, T17, T18
> = T1 extends string ? [T1, T9, T18] : [T2, T10, T17];

type R = Wrap6<string, number>;
type BC = BigCond<'ok', 2, 3, 4, 5, 6, 7, 8, 'mid', 10, 11, 12, 13, 14, 15, 16, 17, 'end'>;

declare const r: R;
const a: string = r.a;
const g_a: number = r.g.a;
const bc: ['ok', 'mid', 'end'] = ['ok', 'mid', 'end'] as BC;
void a; void g_a; void bc;
`)
	defer check_memory_result_destroy(&res)
	_w3s_expect_ok(t, &res, "x1_perf6_deep_diamond_dag")
	testing.expect_value(t, res.checker.circular_alias_hits, u32(0))

	// Real direct circular alias MUST still increment `circular_alias_hits` and emit `circular_type`!
	res_circ := _w3s_check(`
type Bad = Bad;
declare const x: Bad;
void x;
`)
	defer check_memory_result_destroy(&res_circ)
	testing.expect(t, res_circ.checker.circular_alias_hits > 0, "real direct alias cycle must bump circular_alias_hits")
	testing.expect(t, _w3s_has_tag(&res_circ, "circular_type"), "real direct alias cycle must emit circular_type")
}

// =============================================================================
// 3. D-3: Re-Entrant `keyof` & Constraint Check During Pending Heritage Merge Drain
// =============================================================================

@(test)
test_w3_d3_pending_heritage_drain_complete_members :: proc(t: ^testing.T) {
	// Reproduces drizzle-orm `SelectQB` / `SelectBase` mutual heritage + Omit<SelectBase, 'where'>:
	// During heritage drain, resolving `createJoin` must never snapshot a half-merged `SelectBase`
	// missing `where` / `leftJoin`.
	res := _w3s_check(`
type OmitMethods<T extends SelectQB<any>, K extends keyof T> = Omit<T, K>;

interface SelectBase<S> extends SelectQB<S> {
  execute(): Promise<S>;
}

interface SelectQB<S> {
  _: S;
  getUsedTables(): string[];
  createJoin(): OmitMethods<SelectBase<S>, 'where' | 'leftJoin'>;
  leftJoin(): this;
  where(): this;
}

declare const q: SelectBase<{ id: number }>;
const joined = q.createJoin();
const tables: string[] = joined.getUsedTables();
void tables;
`)
	defer check_memory_result_destroy(&res)
	_w3s_expect_ok(t, &res, "d3_pending_heritage_drain")
}

// =============================================================================
// 4. D-5 + D-6 + P3-F: Class Method Contextual Override, Polymorphic `this`, Ctor Props
// =============================================================================

@(test)
test_w3_d5_d6_p3f_class_inference :: proc(t: ^testing.T) {
	// D-5: Unannotated override method gets contextual return type from base class (`'explicit' | 'all'`, not `string`).
	res_d5 := _w3s_check(`
abstract class BaseCache {
  abstract strategy(): 'explicit' | 'all';
  abstract asyncStrategy(): Promise<'explicit' | 'all'>;
}
class UpstashCache extends BaseCache {
  useGlobally = false;
  override strategy() {
    return this.useGlobally ? 'all' : 'explicit';
  }
  override async asyncStrategy() {
    return this.useGlobally ? 'all' : 'explicit';
  }
}
const c = new UpstashCache();
const s: 'explicit' | 'all' = c.strategy();
const p: Promise<'explicit' | 'all'> = c.asyncStrategy();
void s; void p;
`)
	defer check_memory_result_destroy(&res_d5)
	_w3s_expect_ok(t, &res_d5, "d5_contextual_override_return")

	// D-5 negative: genuinely incompatible override still fails `incompatible_override`!
	res_d5_neg := _w3s_check(`
abstract class BaseCache {
  abstract strategy(): 'explicit' | 'all';
}
class BadCache extends BaseCache {
  override strategy() {
    return 123;
  }
}
void BadCache;
`)
	defer check_memory_result_destroy(&res_d5_neg)
	testing.expect(t, _w3s_has_tag(&res_d5_neg, "incompatible_override"), "incompatible override must still emit incompatible_override")

	// D-6: Deferred class method inferring polymorphic `this` invalidates cached flags so
	// `new Builder<T>().setToken('x')` substitutes `this -> Builder<T>` instead of leaking raw `this`.
	res_d6 := _w3s_check(`
class Builder<T> {
  token?: string;
  setToken(t?: string) {
    this.token = t;
    return this;
  }
  $dynamic(): Builder<T> {
    return this;
  }
}
function make<T>(): Omit<Builder<T>, 'token'> {
  return new Builder<T>().setToken('x');
}
void make;
`)
	defer check_memory_result_destroy(&res_d6)
	_w3s_expect_ok(t, &res_d6, "d6_deferred_polymorphic_this")

	// P3-F: Unannotated, initializer-less class property inferred from constructor `this.prop = rhs`.
	res_p3f := _w3s_check(`
const CODES = { A: 1, B: 2 } as const;
class MyError {
  public readonly code;
  public label;
  public maybe;
  constructor(opts: { code: keyof typeof CODES; flag: boolean }) {
    this.code = opts.code;
    if (opts.flag) {
      this.label = 'yes';
      this.maybe = 1;
    } else {
      this.label = 'no';
    }
  }
}
function f(e: MyError): number {
  const lbl: string = e.label;
  const mb: number | undefined = e.maybe;
  void lbl; void mb;
  return CODES[e.code];
}
void f;
`)
	defer check_memory_result_destroy(&res_p3f)
	_w3s_expect_ok(t, &res_p3f, "p3f_ctor_prop_inference")

	// P3-F negative: conditionally-assigned property without else includes `undefined` under strictNullChecks.
	res_p3f_neg := _w3s_check(`
class PartialInit {
  value;
  constructor(flag: boolean) {
    if (flag) {
      this.value = 42;
    }
  }
}
function g(p: PartialInit): number {
  return p.value;
}
void g;
`)
	defer check_memory_result_destroy(&res_p3f_neg)
	testing.expect(t, _w3s_has_tag(&res_p3f_neg, "type_not_assignable"), "conditionally-assigned ctor property must include undefined")
}

// =============================================================================
// 5. P3-B: Type-Level Concrete Indexed Access Validation (`TS2339`) & Recovery
// =============================================================================

@(test)
test_w3_p3b_concrete_indexed_access_validation_and_recovery :: proc(t: ^testing.T) {
	// Missing literal key on concrete `.Object` and `.Intersection` must emit `property_not_exist`
	// and recover as `TYPE_ERROR` so downstream `.connect()` and `let x: Ext | false` do NOT cascade!
	res := _w3s_check(`
interface Win {
  readonly location: string;
}
interface Glob {
  readonly console: unknown;
}
declare const w: Win & Glob;

type Ext1 = Win['__MISSING__'];
type Ext2 = (typeof w)['__MISSING__'];

function f(ext: NonNullable<Ext2>) {
  ext.connect();
}

function g() {
  let x: Ext2 | false;
  try {
    x = false;
  } catch {}
  if (!x) return;
  f(x);
}
void f; void g;
declare const e1: Ext1;
void e1;
`)
	defer check_memory_result_destroy(&res)
	testing.expect_value(t, _w3s_count_tag(&res, "property_not_exist"), 2)
	testing.expect_value(t, _w3s_count_tag(&res, "used_before_assigned"), 0)
	testing.expect_value(t, _w3s_count_tag(&res, "arg_not_assignable"), 0)

	// Positive: valid property or matching index signature on `.Object` / `.Intersection` passes cleanly.
	res_ok := _w3s_check(`
interface WithIdx {
  [key: string]: number;
}
interface Named {
  a: string;
}
type T1 = (Named & { b: boolean })['a'];
type T2 = (Named & { b: boolean })['b'];
type T3 = WithIdx['anything'];
type T4 = WithIdx[0];
const v1: T1 = 'hi';
const v2: T2 = true;
const v3: T3 = 1;
const v4: T4 = 2;
void v1; void v2; void v3; void v4;
`)
	defer check_memory_result_destroy(&res_ok)
	_w3s_expect_ok(t, &res_ok, "p3b_valid_concrete_ia")
}

// =============================================================================
// 6. P3: Numeric Literal Property Keys Tagged with `Prop_Flag.Numeric_Key`
// =============================================================================

@(test)
test_w3_p3_numeric_key_prop_flag :: proc(t: ^testing.T) {
	res := _w3s_check(`
type T = {
  0: string;
  "1": string;
  [2]: number;
  3(): void;
};
declare const x: T;
void x;
`)
	defer check_memory_result_destroy(&res)
	_w3s_expect_ok(t, &res, "p3_numeric_key_type_literal")

	// Inspect the resolved symbol type for `x` and verify exact `.Numeric_Key` flags!
	x_atom, a_ok := lookup_pb_atom(res.checker, "x")
	testing.expect(t, a_ok, "symbol x must exist in program binder")
	if a_ok {
		sym_id := binder.resolve_name(res.checker.pb, 0, 0, x_atom, binder.SYMBOL_VALUE_MASK)
		testing.expect(t, sym_id != binder.SYMBOL_ID_NONE, "symbol x must resolve")
		xt := get_type_of_symbol(res.checker, sym_id)
		ensure_object_members_resolved(res.checker, xt)
		obj := ct.store_object(&res.checker.store, xt)
		testing.expect(t, obj != nil, "x type must be object")
		if obj != nil {
			p0, ok0 := ct.object_find_prop(&res.checker.store, obj, intern_str(res.checker, "0"))
			p1, ok1 := ct.object_find_prop(&res.checker.store, obj, intern_str(res.checker, "1"))
			p2, ok2 := ct.object_find_prop(&res.checker.store, obj, intern_str(res.checker, "2"))
			p3, ok3 := ct.object_find_prop(&res.checker.store, obj, intern_str(res.checker, "3"))
			testing.expect(t, ok0 && (.Numeric_Key in p0.flags), "numeric literal key 0 must have Numeric_Key")
			testing.expect(t, ok1 && (.Numeric_Key not_in p1.flags), "string literal key \"1\" must NOT have Numeric_Key")
			testing.expect(t, ok2 && (.Numeric_Key in p2.flags), "computed numeric key [2] must have Numeric_Key")
			testing.expect(t, ok3 && (.Numeric_Key in p3.flags), "numeric method key 3() must have Numeric_Key")
		}
	}
}

// =============================================================================
// 7. P2: Mutable Expando & `let` Widening of `unique symbol` -> `symbol`
// =============================================================================

@(test)
test_w3_p2_unique_symbol_widening_on_expando :: proc(t: ^testing.T) {
	// Function declaration expando assignment WITHOUT `as` widens `unique symbol` -> `symbol`,
	// matching tsgo TS2322 (`es-toolkit` `curry.ts` / `curryRight.ts` pattern)!
	res_err := _w3s_check(`
const sym: unique symbol = Symbol('p');
function outer() {}
outer.placeholder = sym as typeof sym | string;

function make(): (() => void) & { placeholder: typeof outer.placeholder } {
  function wrapper() {}
  wrapper.placeholder = outer.placeholder;
  return wrapper;
}
void make;
`)
	defer check_memory_result_destroy(&res_err)
	testing.expect(t, _w3s_has_tag(&res_err, "type_not_assignable"), "mutable expando without type assertion must widen unique symbol -> symbol and fail assignment to unique symbol")

	// Positive: expando assignment WITH `as` preserves `unique symbol`.
	res_ok := _w3s_check(`
const sym: unique symbol = Symbol('p');
function outer() {}
outer.placeholder = sym as typeof sym | string;

function make(): (() => void) & { placeholder: typeof outer.placeholder } {
  function wrapper() {}
  wrapper.placeholder = outer.placeholder as typeof outer.placeholder;
  return wrapper;
}
void make;
`)
	defer check_memory_result_destroy(&res_ok)
	_w3s_expect_ok(t, &res_ok, "p2_expando_with_as_preserves_unique_symbol")
}

// =============================================================================
// 8. P6: `_apply_cond_flow_substs` (`extends any`/`error` Absorption & Concrete `.Object`)
// =============================================================================

@(test)
test_w3_p6_cond_flow_absorption_and_concrete_object :: proc(t: ^testing.T) {
	// Part A: `K extends keyof B ? K extends ErrorType ? PropValue<B, K> : ...`
	// `extends any` / `extends error` absorbs intersection `(keyof B & error) == error`,
	// leaving `K` un-narrowed so `PropValue<B, K>` reports `T3144 type_arg_constraint` (radashi mergeOptions.ts)!
	res_absorb := _w3s_check(`
import type { MissingKeys } from "nonexistent-radashi-mod";
type PropValue<T extends object, K extends keyof T> = T[K];
type MergeValue<
  A extends object,
  B extends object,
  K extends keyof A | keyof B,
> = K extends keyof B
  ? K extends MissingKeys<B>
    ? K extends keyof A
      ? PropValue<A, K> | PropValue<B, K>
      : PropValue<B, K>
    : B[K]
  : K extends keyof A
    ? PropValue<A, K>
    : never;
declare const x: MergeValue<{ a: number }, { b: string }, 'a' | 'b'>;
void x;
`)
	defer check_memory_result_destroy(&res_absorb)
	testing.expect_value(t, _w3s_count_code(&res_absorb, diag.DIAG_T_CANNOT_FIND_MODULE), 1)
	testing.expect_value(t, _w3s_count_code(&res_absorb, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 3)

	// Part A2: explicit `extends any` also absorbs outer narrowing cleanly.
	res_any := _w3s_check(`
type NeedB<B extends object, K extends keyof B> = B[K];
type Test<A extends object, B extends object, K extends keyof A | keyof B> =
  K extends keyof B
    ? K extends any
      ? NeedB<B, K>
      : never
    : never;
declare const y: Test<{ a: number }, { b: string }, 'a' | 'b'>;
void y;
`)
	defer check_memory_result_destroy(&res_any)
	testing.expect_value(t, _w3s_count_code(&res_any, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)

	// Part B: `.Other` entry narrows concrete `.Object` (`typeof globalThis extends { [P in Id]: any }`).
	res_glob := _w3s_check(`
declare const fakeGlobal: { readonly Date: new () => { getTime(): number } };
type GlobalObj<Id extends string> =
  typeof fakeGlobal extends { [P in Id]: any }
    ? InstanceType<(typeof fakeGlobal)[Id]>
    : never;
type D = GlobalObj<'Date'>;
declare const d: D;
const ms: number = d.getTime();
void ms;
`)
	defer check_memory_result_destroy(&res_glob)
	_w3s_expect_ok(t, &res_glob, "p6_other_narrows_concrete_object")
}
