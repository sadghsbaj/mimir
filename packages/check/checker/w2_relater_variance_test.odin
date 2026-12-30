#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

// =============================================================================
// W2 Relater & Variance Test Helpers
// =============================================================================

@(private = "file")
_w2_non_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = false
	opts.strict_null_checks = false
	opts.no_implicit_any = false
	opts.strict_function_types = false
	cfg.options = opts
	return cfg
}

@(private = "file")
_w2_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w2_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w2_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_w2_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w2_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _w2_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Red-Team M1 + S5: `unknown` / unconstrained `T` / `void` -> Union Soundness
// =============================================================================

@(test)
test_w2_m1_unknown_and_void_to_union_soundness :: proc(t: ^testing.T) {
	// Positive (strictNullChecks: true): `unknown`, unconstrained `T`, and `void` are assignable
	// to `{} | null | undefined` (and `({} & {}) | null | undefined`).
	{
		res := _w2_check(`
			declare const unk: unknown;
			declare const v: void;
			type EmptyAlias = {};

			const ok1: {} | null | undefined = unk;
			const ok2: ({} & {}) | null | undefined = unk;
			const ok3: EmptyAlias | null | undefined = unk;
			const ok4: {} | null | undefined | string = unk;
			const ok5: {} | null | undefined = v;

			function gen<T>(t: T) {
				const g1: {} | null | undefined = t;
				const g2: ({} & {}) | null | undefined = t;
				void [g1, g2];
			}
			void [ok1, ok2, ok3, ok4, ok5, gen];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m1_positive_strict")
	}

	// Positive (strictNullChecks: false): `unknown` is assignable to `{} | string`.
	{
		res := _w2_check(`
			declare const unk: unknown;
			const ok1: {} | string = unk;
			const ok2: ({} & {}) | string = unk;
			void [ok1, ok2];
		`, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "m1_positive_nonstrict")
	}

	// Negative M1 repros (ALL MUST BE REJECTED!):
	neg_cases := [?]struct {
		label: string,
		src:   string,
	}{
		{"neg_record_number", `declare const unk: unknown; const x: Record<string, number> | null | undefined = unk; void x;`},
		{"neg_record_unknown", `declare const unk: unknown; const x: Record<string, unknown> | null | undefined = unk; void x;`},
		{"neg_record_any", `declare const unk: unknown; const x: { [k: string]: any } | null | undefined = unk; void x;`},
		{"neg_optional_prop", `declare const unk: unknown; const x: { a?: number } | null | undefined = unk; void x;`},
		{"neg_partial_obj", `declare const unk: unknown; const x: Partial<{ x: number }> | null | undefined = unk; void x;`},
		{"neg_tostring", `declare const unk: unknown; const x: { toString(): string } | null | undefined = unk; void x;`},
		{"neg_object_kw", `declare const unk: unknown; const x: object | null | undefined = unk; void x;`},
		{"neg_Object_iface", `declare const unk: unknown; const x: Object | null | undefined = unk; void x;`},
		{"neg_empty_iface", `interface EmptyI {} declare const unk: unknown; const x: EmptyI | null | undefined = unk; void x;`},
		{"neg_unk_void_not_undef", `declare const unk: unknown; const x: {} | null | void = unk; void x;`},
		{"neg_void_no_null", `declare const v: void; const x: {} | undefined = v; void x;`},
		{"neg_tparam_record", `function f<T>(t: T) { const x: Record<string, number> | null | undefined = t; void x; } void f;`},
		{"neg_tparam_opt", `function f<T>(t: T) { const x: { a?: number } | null | undefined = t; void x; } void f;`},
		{"neg_tparam_object", `function f<T>(t: T) { const x: object | null | undefined = t; void x; } void f;`},
	}
	for tc in neg_cases {
		res := _w2_check(tc.src)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, tc.label)
	}

	// Negative under strictNullChecks: false (`Record`, `{ a?: number }`, `object`, and `void`).
	nonstrict_neg := [?]struct {
		label: string,
		src:   string,
	}{
		{"nonstrict_neg_record", `declare const unk: unknown; const x: Record<string, number> | string = unk; void x;`},
		{"nonstrict_neg_opt", `declare const unk: unknown; const x: { a?: number } | string = unk; void x;`},
		{"nonstrict_neg_object", `declare const unk: unknown; const x: object | string = unk; void x;`},
		{"nonstrict_neg_void", `declare const v: void; const x: {} | null | undefined = v; void x;`},
	}
	for tc in nonstrict_neg {
		res := _w2_check(tc.src, _w2_non_strict_cfg())
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, tc.label)
	}
}

// =============================================================================
// 2. Red-Team S1: `_relate_erased_ref_signatures` Instantiates Return Type for Strict_Subtype
// =============================================================================

@(test)
test_w2_s1_erased_ref_sig_strict_subtype_any_return :: proc(t: ^testing.T) {
	// Generic interface `Fn<R> { (): R }` instantiated as `Fn<any>` vs `(...args: any[]) => unknown`:
	// Under `.Strict_Subtype`, `() => any` MUST NOT be a strict subtype of `(...args: any[]) => unknown`!
	// Under `.Assignable` (and for `Fn<number>` under `.Strict_Subtype`), it MUST succeed!
	res := _w2_check(`
		interface Fn<R> { (): R; }
		type TopUnk = (...args: any[]) => unknown;
		declare const fnAny: Fn<any>;
		declare const fnNum: Fn<number>;
		declare const topUnk: TopUnk;
		void [fnAny, fnNum, topUnk];
	`)
	defer check_memory_result_destroy(&res)
	_w2_expect_ok(t, &res, "s1_setup")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	fn_any_sym := _lookup_global_symbol(c, "fnAny")
	fn_num_sym := _lookup_global_symbol(c, "fnNum")
	top_unk_sym := _lookup_global_symbol(c, "topUnk")
	fn_any_t := get_type_of_symbol(c, fn_any_sym)
	fn_num_t := get_type_of_symbol(c, fn_num_sym)
	top_unk_t := get_type_of_symbol(c, top_unk_sym)

	testing.expect(t, fn_any_t != ct.TYPE_NONE && fn_num_t != ct.TYPE_NONE && top_unk_t != ct.TYPE_NONE, "resolved test symbols")
	testing.expect(t, is_type_assignable_to(c, fn_any_t, top_unk_t), "Fn<any> is assignable to TopUnk")
	testing.expect(t, is_type_related_to(c, fn_num_t, top_unk_t, .Strict_Subtype), "Fn<number> is a strict subtype of TopUnk")
	testing.expect(t, !is_type_related_to(c, fn_any_t, top_unk_t, .Strict_Subtype), "Fn<any> MUST NOT be a strict subtype of TopUnk")
}

// =============================================================================
// 3. Pool D3a: Deferred Conditional Relation Without Spurious `is_distributive !=` Reject
// =============================================================================

@(test)
test_w2_d3a_deferred_conditional_distributive_mismatch :: proc(t: ^testing.T) {
	// Positive: `TReturning extends undefined ? Q : TReturning[]` (is_distributive = true)
	// relates to `this['_']['returning'] extends undefined ? Q : this['_']['returning'][]` (is_distributive = false).
	{
		res := _w2_check(`
			interface QueryResult<Q, TReturning> {
				readonly _: {
					readonly returning: TReturning;
				};
				execute(): this['_']['returning'] extends undefined ? Q : this['_']['returning'][];
			}

			class Builder<Q, TReturning> implements QueryResult<Q, TReturning> {
				declare readonly _: {
					readonly returning: TReturning;
				};
				execute(): TReturning extends undefined ? Q : TReturning[] {
					return null as any;
				}
			}

			function asQuery<Q, R>(b: Builder<Q, R>): QueryResult<Q, R> {
				return b;
			}
			void asQuery;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d3a_positive")
	}

	// Negative: distributive `T extends string ? 1 : 2` MUST still fail against non-distributive
	// `[T] extends [string] ? 1 : 2` (different check types `T` vs `[T]`).
	{
		res := _w2_check(`
			function bad<T>(x: T extends string ? 1 : 2): [T] extends [string] ? 1 : 2 {
				return x;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d3a_negative_tuple_wrap")
	}
}

// =============================================================================
// 4. Pool D1: Variance Safety Belt (Preserve `.Unreliable` When Probe Returns Invariant)
// =============================================================================

@(test)
test_w2_d1_variance_safety_belt_preserves_unreliable :: proc(t: ^testing.T) {
	// Positive: when a marker probe hits `Reports_Unreliable` (e.g. expanding/recursive conditional
	// cutoff during `_probe_subtype_isolated`) AND returns Invariant (`{.Covariant, .Contravariant}`),
	// `_measure_variance_via_marker_probe` MUST preserve `.Unreliable` (never stripping it when
	// `!is_cov && !is_contra`), so structural fallback is never prematurely bypassed!
	{
		res := _w2_check(`
			type DeepCond<T> = T extends { k: infer K } ? DeepCond<{ next: K }> : { value: T; set: (v: T) => void };
			interface DeepBox<T> {
				readonly meta: DeepCond<T>;
			}
			declare const b1: DeepBox<string>;
			void b1;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d1_setup")

		c := res.checker
		testing.expect(t, c != nil, "checker should be live")
		if c != nil {
			sym := _lookup_global_symbol(c, "DeepBox")
			vs := get_type_param_variances(c, sym)
			testing.expect_value(t, len(vs), 1)
			if len(vs) == 1 {
				testing.expect(t, .Covariant in vs[0] && .Contravariant in vs[0], "DeepBox<T> probes as Invariant")
				testing.expect(t, .Unmeasurable not_in vs[0], "DeepBox<T> probe should not exceed budget")
			}
		}
	}

	// Positive 2: deeply nested recursive conditional that triggers `Reports_Unreliable` during
	// probing MUST keep `.Unreliable` even if both probe directions return false (Invariant).
	{
		res := _w2_check(`
			type Nest<T> = { a: T; set: (x: T) => void; next: T extends object ? Nest<T> : never };
			interface RecBox<T> {
				readonly body: Nest<T>;
			}
			declare const r1: RecBox<number>;
			const r2: RecBox<number> = r1;
			void r2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d1_recursive_positive")
	}

	// Negative: structurally incompatible instantiations MUST still be rejected!
	{
		res := _w2_check(`
			type CondInv<T> = T extends { k: infer _K } ? { value: string } : { value: T; set: (v: T) => void };
			interface TableLike<T> {
				readonly meta: CondInv<T>;
				readonly name: string;
			}
			declare const t1: TableLike<{ k: number }>;
			const t2: TableLike<string> = t1;
			void t2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d1_negative_incompatible")
	}
}

// =============================================================================
// 5. Pool D2: Homomorphic `-?` Mapped Types Over Intersections (`Required<Update<...>>`)
// =============================================================================

@(test)
test_w2_d2_homomorphic_required_over_intersection :: proc(t: ^testing.T) {
	// Positive: `Required<Update<Base, P>> <: Base`, `Required<Update<T, { a: "hi" }>> <: Base`,
	// `Required<Update<T, P>> <: Base`, and partial-to-subset `Required<P> <: { a: string }` when `a` is required.
	{
		res := _w2_check(`
			interface Base {
				a: string;
				b: number;
			}
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;

			type Good1<P extends Partial<Base>> = ExpectBase<Required<Update<Base, P>>>;
			type Good2<T extends Base> = ExpectBase<Required<Update<T, { a: "hi" }>>>;
			type Good3<T extends Base, P extends Partial<Base>> = ExpectBase<Required<Update<T, P>>>;

			function fGood1<P extends Partial<Base>>(x: Required<Update<Base, P>>): Base {
				return x;
			}
			function fGood2<T extends Base>(x: Required<Update<T, { a: "hi" }>>): Base {
				return x;
			}
			function fGoodRequiredSubset<P extends { a: string; b?: number }>(x: Required<P>): { a: string } {
				return x;
			}
			type KeepTypes = [Good1<{}>, Good2<Base>, Good3<Base, {}>];
			void [fGood1, fGood2, fGoodRequiredSubset];
			declare const _k: KeepTypes;
			void _k;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "d2_positive")
	}

	// Negative 1 (Bad1): `Required<P>` where `P extends Partial<Base>` MUST STAY REJECTED!
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Bad1<P extends Partial<Base>> = ExpectBase<Required<P>>;
			declare const _b: Bad1<{}>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad1_required_partial")
	}

	// Negative 2 (Bad2): `Required<Update<Base, P>>` where `P extends { a?: string }` MUST STAY REJECTED!
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;
			type Bad2<P extends { a?: string }> = ExpectBase<Required<Update<Base, P>>>;
			declare const _b: Bad2<{}>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad2_unconstrained_b")
	}

	// Negative 3 (Bad3): `P extends { a?: number }` conflicts with `Base['a']: string`.
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;
			type Bad3<P extends { a?: number }> = ExpectBase<Required<Update<Base, P>>>;
			declare const _b: Bad3<{}>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad3_wrong_a")
	}

	// Negative 4 (Bad4): `P extends { a?: string; b?: string }` conflicts with `Base['b']: number`.
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;
			type Bad4<P extends { a?: string; b?: string }> = ExpectBase<Required<Update<Base, P>>>;
			declare const _b: Bad4<{}>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad4_wrong_b")
	}

	// Negative 5 (Bad5): `Update<Base, P>` WITHOUT `Required` has optional props from `P`.
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;
			type Bad5<P extends Partial<Base>> = ExpectBase<Update<Base, P>>;
			declare const _b: Bad5<{}>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad5_without_required")
	}

	// Negative 6 (Bad6): `Required<Update<T, { a: number }>>` conflicts with `Base['a']: string`.
	{
		res := _w2_check(`
			interface Base { a: string; b: number; }
			type ExpectBase<T extends Base> = T;
			type Update<T, U> = { [K in Exclude<keyof T, keyof U>]: T[K] } & U;
			type Bad6<T extends Base> = ExpectBase<Required<Update<T, { a: number }>>>;
			declare const _b: Bad6<Base>;
			void _b;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "d2_bad6_concrete_wrong_a")
	}
}

// =============================================================================
// 6. Pool P3b: Deferred Mapped Template With `K extends keyof TP` Against Index Sig
// =============================================================================

@(test)
test_w2_p3b_deferred_mapped_conditional_exclude_to_index :: proc(t: ^testing.T) {
	// Positive: XState `ProvidedActorMap` pattern against `{ [key: string]: Logic }`.
	{
		res := _w2_check(`
			interface Logic { run(): void; }

			type ProvidedMap<
				TD extends Record<string, Logic>,
				TP extends { [K in keyof TD]?: Logic }
			> = {
				[K in keyof TD]: K extends keyof TP
					? ({} extends Pick<TP, K> ? TD[K] | Exclude<TP[K], undefined> : Exclude<TP[K], undefined>)
					: TD[K];
			};

			function accept<
				TD extends Record<string, Logic>,
				TP extends { [K in keyof TD]?: Logic }
			>(m: ProvidedMap<TD, TP>): { [key: string]: Logic } {
				return m;
			}

			type ProvidedMapPartial<
				TD extends Record<string, Logic>,
				TP extends Partial<TD>
			> = {
				[K in keyof TD]: K extends keyof TP
					? ({} extends Pick<TP, K> ? TD[K] | Exclude<TP[K], undefined> : Exclude<TP[K], undefined>)
					: TD[K];
			};

			function acceptPartial<
				TD extends Record<string, Logic>,
				TP extends Partial<TD>
			>(m: ProvidedMapPartial<TD, TP>): { [key: string]: Logic } {
				return m;
			}
			void [accept, acceptPartial];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p3b_positive")
	}

	// Negative: when `TP` allows `Logic | number`, `Exclude<TP[K], undefined>` is `Logic | number`,
	// which MUST NOT be assignable to `{ [key: string]: Logic }`!
	{
		res := _w2_check(`
			interface Logic { run(): void; }

			type BadProvidedMap<
				TD extends Record<string, Logic>,
				TP extends { [K in keyof TD]?: Logic | number }
			> = {
				[K in keyof TD]: K extends keyof TP
					? ({} extends Pick<TP, K> ? TD[K] | Exclude<TP[K], undefined> : Exclude<TP[K], undefined>)
					: TD[K];
			};

			function reject<
				TD extends Record<string, Logic>,
				TP extends { [K in keyof TD]?: Logic | number }
			>(m: BadProvidedMap<TD, TP>): { [key: string]: Logic } {
				return m;
			}
			void reject;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3b_negative_extra_member")
	}
}

// =============================================================================
// 7. Pool P4: Intersection-to-Union Explicit Index Signature Bypass
// =============================================================================

@(test)
test_w2_p4_intersection_to_union_index_sig_guard :: proc(t: ^testing.T) {
	// Positive: explicit index signature constituents (`{ [k: string]: number }`, `number[]`)
	// still match `{ [s: string]: number } | ArrayLike<number>`, and `Object.values(Partial<Core> & T)`
	// falls through cleanly to the `{}` overload (`any[]`) instead of bypassing into `{ [s: string]: unknown }`.
	{
		res := _w2_check(`
			interface Core { a: number; b: string; }

			function explicitIdx(x: { a: number } & { [k: string]: number }) {
				const r: { [s: string]: number } | ArrayLike<number> = x;
				return r;
			}
			function explicitArr(x: { tag: string } & number[]) {
				const r: { [s: string]: number } | ArrayLike<number> = x;
				return r;
			}
			function objValues<T extends IFeature>(x: Partial<Core> & T) {
				const vals = Object.values(x);
				// Falls through to Object.values(o: {}): any[] so downstream usage works cleanly.
				const first: string = vals[0];
				return first;
			}
			interface IFeature { id: string; }
			void [explicitIdx, explicitArr, objValues];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p4_positive")
	}

	// Negative 1: `{ a: number } & { b: string }` must NOT bypass into `{ [s: string]: number } | ArrayLike<number>`.
	{
		res := _w2_check(`
			function bad1(x: { a: number } & { b: string }) {
				const r: { [s: string]: number } | ArrayLike<number> = x;
				return r;
			}
			void bad1;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p4_neg_conflicting_prop")
	}

	// Negative 2: `ICore & { b: string }` (non-implicitly-indexable interface) must NOT bypass via `{ b: string }`.
	{
		res := _w2_check(`
			interface ICore { a: number; }
			function bad2(x: ICore & { b: string }) {
				const r: { [s: string]: unknown } | ArrayLike<unknown> = x;
				return r;
			}
			void bad2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p4_neg_interface_bypass")
	}

	// Negative 3: `Partial<Core> & T` (where `T extends IFeature`, non-implicitly-indexable) must NOT bypass via `Partial<Core>`.
	{
		res := _w2_check(`
			interface Core { a: number; b: string; }
			interface IFeature { id: string; }
			function bad3<T extends IFeature>(x: Partial<Core> & T) {
				const r: { [s: string]: unknown } | ArrayLike<unknown> = x;
				return r;
			}
			void bad3;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p4_neg_partial_tparam_bypass")
	}
}

// =============================================================================
// 8. Pool P7a: Single-Element Variadic Tuple Source `[...A]` Assignable to `A`
// =============================================================================

@(test)
test_w2_p7a_variadic_tuple_source_to_target :: proc(t: ^testing.T) {
	// Positive: `[...A] <: A` (both mutable and readonly-constrained `A`), `[...Parameters<F>] <: Parameters<F>`,
	// and `readonly [...A] <: readonly [string, number]`.
	{
		res := _w2_check(`
			function f1<A extends unknown[]>(x: [...A]): A {
				return x;
			}
			function f2<A extends readonly unknown[]>(x: [...A]): A {
				return x;
			}
			function f3<F extends (...args: any[]) => any>(x: [...Parameters<F>]): Parameters<F> {
				return x;
			}
			function f4<A extends [string, number]>(x: readonly [...A]): readonly [string, number] {
				return x;
			}
			function f5<A extends [string, number]>(x: [...A]): [string, number] {
				return x;
			}
			void [f1, f2, f3, f4, f5];
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_ok(t, &res, "p7a_positive")
	}

	// Negative 1: `readonly [...A]` is NOT assignable to `A` when `A extends unknown[]`.
	{
		res := _w2_check(`
			function bad1<A extends unknown[]>(x: readonly [...A]): A {
				return x;
			}
			void bad1;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7a_neg_ro_to_mutable_tp")
	}

	// Negative 2: `readonly [...A]` is NOT assignable to `A` even when `A extends readonly unknown[]`
	// (because `A` could be instantiated with a mutable tuple).
	{
		res := _w2_check(`
			function bad2<A extends readonly unknown[]>(x: readonly [...A]): A {
				return x;
			}
			void bad2;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7a_neg_ro_to_ro_constrained_tp")
	}

	// Negative 3: `readonly [...A]` is NOT assignable to mutable `[string, number]`.
	{
		res := _w2_check(`
			function bad3<A extends [string, number]>(x: readonly [...A]): [string, number] {
				return x;
			}
			void bad3;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7a_neg_ro_to_mutable_tuple")
	}

	// Negative 4: `[...A]` is NOT assignable to an unrelated type parameter `B`.
	{
		res := _w2_check(`
			function bad4<A extends unknown[], B extends unknown[]>(x: [...A]): B {
				return x;
			}
			void bad4;
		`)
		defer check_memory_result_destroy(&res)
		_w2_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p7a_neg_unrelated_tp")
	}
}
