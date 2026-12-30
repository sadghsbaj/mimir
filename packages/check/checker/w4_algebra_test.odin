#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_w4a_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_w4a_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w4a_strict_cfg(), context.allocator)
}

@(private = "file")
_w4a_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			if d.severity == .Error {
				log.errorf(
					"[%s] unexpected error code=%v tag=%s exp=%q got=%q hint=%q",
					label,
					d.code,
					d.tag,
					d.expected,
					d.found,
					d.hint,
				)
			}
		}
	}
	testing.expectf(t, !res.has_errors, "[%s] expected 0 errors", label)
}

@(private = "file")
_w4a_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w4a_lookup_global_type :: proc(c: ^Checker, name: string) -> ct.Type_Id {
	if c == nil || c.pb == nil {
		return ct.TYPE_NONE
	}
	atom, ok := lookup_pb_atom(c, name)
	if !ok {
		return ct.TYPE_NONE
	}
	sid, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom)
	if !found || sid == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	return get_declared_type_of_symbol(c, sid)
}

// =============================================================================
// 1. Pairwise `eval_keyof_type` union intersection folding (`date-fns/buildLocalizeFn`)
// =============================================================================

@(test)
test_w4_keyof_union_pairwise_folding :: proc(t: ^testing.T) {
	// 5 disjoint 12-key interfaces -> product 12^5 = 248,832 >= MAX_UNION_CONSTITUENTS (100,000).
	// Pairwise folding collapses `keyof (A | B | C | D | E)` to `never` without overflowing to `TYPE_ERROR`.
	{
		res := _w4a_check(`
			interface A { a0: number; a1: number; a2: number; a3: number; a4: number; a5: number; a6: number; a7: number; a8: number; a9: number; a10: number; a11: number; }
			interface B { b0: number; b1: number; b2: number; b3: number; b4: number; b5: number; b6: number; b7: number; b8: number; b9: number; b10: number; b11: number; }
			interface C { c0: number; c1: number; c2: number; c3: number; c4: number; c5: number; c6: number; c7: number; c8: number; c9: number; c10: number; c11: number; }
			interface D { d0: number; d1: number; d2: number; d3: number; d4: number; d5: number; d6: number; d7: number; d8: number; d9: number; d10: number; d11: number; }
			interface E { e0: number; e1: number; e2: number; e3: number; e4: number; e5: number; e6: number; e7: number; e8: number; e9: number; e10: number; e11: number; }

			type DisjointKeys = keyof (A | B | C | D | E);
			function acceptNever(k: DisjointKeys): never {
				return k;
			}
			void acceptNever;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "keyof_disjoint_5_unions_positive")
		k_t := _w4a_lookup_global_type(res.checker, "DisjointKeys")
		testing.expect_value(t, k_t, ct.TYPE_NEVER)
	}

	// 5 large interfaces sharing exactly one key `"shared"`: pairwise folding preserves `"shared"` cleanly.
	{
		res := _w4a_check(`
			interface A { shared: number; a1: number; a2: number; a3: number; a4: number; a5: number; a6: number; a7: number; a8: number; a9: number; a10: number; a11: number; }
			interface B { shared: number; b1: number; b2: number; b3: number; b4: number; b5: number; b6: number; b7: number; b8: number; b9: number; b10: number; b11: number; }
			interface C { shared: number; c1: number; c2: number; c3: number; c4: number; c5: number; c6: number; c7: number; c8: number; c9: number; c10: number; c11: number; }
			interface D { shared: number; d1: number; d2: number; d3: number; d4: number; d5: number; d6: number; d7: number; d8: number; d9: number; d10: number; d11: number; }
			interface E { shared: number; e1: number; e2: number; e3: number; e4: number; e5: number; e6: number; e7: number; e8: number; e9: number; e10: number; e11: number; }

			type SharedKey = keyof (A | B | C | D | E);
			const ok: SharedKey = "shared";
			const bad: SharedKey = "a1";
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// 2. Indexed access with `never` checks index signatures (`es-toolkit/sampleSize`)
// =============================================================================

@(test)
test_w4_indexed_access_never_index_signatures :: proc(t: ^testing.T) {
	// Positive: `Record<string, T>[never]` -> `T`, dual index sig prefers `number`,
	// symbol index sig returns its value type, union distributes, and no-index-sig stays `never`.
	{
		res := _w4a_check(`
			function f<T>(
				a: Record<string, T>[never],
				b: { [k: string]: string; [k: number]: number }[never],
				c: { [k: symbol]: boolean }[never],
				d: { a: string }[never],
				e: (Record<string, string> | { a: number })[never],
				g: (Record<string, string> & { a: number })[never],
			) {
				const okA: T = a;
				const okB: number = b;
				const okC: boolean = c;
				const okD: never = d;
				const okE: string = e;
				const okG: string = g;
				void okA; void okB; void okC; void okD; void okE; void okG;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "indexed_access_never_index_signatures_positive")
	}

	// Negative: `Record<string, string>[never]` is `string` (NOT `never`, NOT assignable to `number`),
	// and `{ [k: string]: string; [k: number]: number }[never]` is `number` (NOT assignable to `boolean`).
	{
		res := _w4a_check(`
			declare const a: Record<string, string>[never];
			declare const b: { [k: string]: string; [k: number]: number }[never];
			declare const c: { [k: symbol]: boolean }[never];
			const badA: number = a;
			const badB: boolean = b;
			const badC: string = c;
			void badA; void badB; void badC;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 3)
	}
}

// =============================================================================
// 3. Conditional `Assume<X, Target>` caps `t_res == any` to `ext_cap` (`drizzle-orm/select`)
// =============================================================================

@(test)
test_w4_conditional_assume_any_base_capped_to_ext_cap :: proc(t: ^testing.T) {
	// Positive: `Assume<X, PreparedQuery<C>>` where `X`'s base constraint is `any`
	// caps the true branch to `PreparedQuery<C>` rather than collapsing to `any`.
	{
		res := _w4a_check(`
			type Assume<T, U> = T extends U ? T : U;
			interface PreparedQuery<C> {
				execute(): C;
			}
			interface HKT {
				type: any;
			}
			class QueryBuilder<T extends { hkt: HKT; result: unknown }> {
				declare _: T;
				prepare(): Assume<this["_"]["hkt"]["type"], PreparedQuery<T["result"]>> {
					return {} as any;
				}
				run(): T["result"] {
					return this.prepare().execute();
				}
			}
			void QueryBuilder;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "assume_any_base_capped_positive")
	}

	// Negative: `this.prepare()` has base constraint `PreparedQuery<T["result"]>`, NOT `any`,
	// so assigning it to `number` MUST fail with DIAG_T_TYPE_NOT_ASSIGNABLE.
	{
		res := _w4a_check(`
			type Assume<T, U> = T extends U ? T : U;
			interface PreparedQuery<C> {
				execute(): C;
			}
			interface HKT {
				type: any;
			}
			class QueryBuilder<T extends { hkt: HKT; result: unknown }> {
				declare _: T;
				prepare(): Assume<this["_"]["hkt"]["type"], PreparedQuery<T["result"]>> {
					return {} as any;
				}
				bad(): number {
					return this.prepare();
				}
			}
			void QueryBuilder;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// Regression: explicit literal `any` branch (`T extends string ? number : any` and
	// `T extends string ? any : number`) MUST still preserve `any` default constraint.
	{
		res := _w4a_check(`
			type KeepFalseAny<T> = T extends string ? number : any;
			type KeepTrueAny<T> = T extends string ? any : number;
			function f<T>(a: KeepFalseAny<T>, b: KeepTrueAny<T>): boolean {
				const x: boolean = a;
				const y: boolean = b;
				return x && y;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "literal_any_branch_preserved")
	}
}

// =============================================================================
// 4. Distributive conditional constraint treats non-abort `TYPE_ERROR` as `any` (`remeda/omit`)
// =============================================================================

@(test)
test_w4_distributive_conditional_error_base_check_as_any :: proc(t: ^testing.T) {
	res := _w4a_check(`
		type Classify<T> = T extends string ? number : boolean;
		type Sample<U extends MissingBase> = Classify<U>;
	`)
	defer check_memory_result_destroy(&res)
	testing.expect(t, _w4a_count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME) >= 1, "expected missing base diagnostic")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}
	sample_t := _w4a_lookup_global_type(c, "Sample")
	testing.expect_value(t, ct.store_kind(&c.store, sample_t), ct.Type_Kind.Conditional)

	// Non-abort `base_check == TYPE_ERROR` treats `base_check = TYPE_ANY`, yielding `number | boolean`.
	dist_c := get_constraint_of_distributive_conditional_type(c, sample_t)
	num_or_bool, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN)
	testing.expect_value(t, dist_c, num_or_bool)

	// Under OOM / abort flags, `TYPE_ERROR` MUST NOT be coerced to `any`.
	c.oom = true
	dist_oom := get_constraint_of_distributive_conditional_type(c, sample_t)
	c.oom = false
	testing.expect_value(t, dist_oom, ct.TYPE_NONE)
}

// =============================================================================
// 5. Nested same-alias conditionals in `inst_check` (`trpc/sse`: `Parameters<Parameters<T>[1]>[0]`)
// =============================================================================

@(test)
test_w4_nested_same_alias_conditional_base_constraint :: proc(t: ^testing.T) {
	// Positive: `Parameters<Parameters<T>[1]>[0]` and `ReturnType<ReturnType<T>>`
	// resolve their inner check-type conditionals without false decl-cycle detection.
	{
		res := _w4a_check(`
			type MyParams<T extends (...args: any) => any> = T extends (...args: infer P) => any ? P : never;
			type MyReturn<T extends (...args: any) => any> = T extends (...args: any) => infer R ? R : any;

			type OuterFn = (a: string, cb: (x: number, y: boolean) => void) => () => string;

			function useNested<T extends OuterFn>(
				x: MyParams<MyParams<T>[1]>[0],
				y: MyParams<MyParams<T>[1]>[1],
				r: MyReturn<MyReturn<T>>,
			) {
				const okX: number = x;
				const okY: boolean = y;
				const okR: string = r;
				void okX; void okY; void okR;
			}
			void useNested;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "nested_same_alias_conditional_positive")
	}

	// Negative: resolved constraint is exact (`number`, NOT `any`/`never`), so mismatched assignments fail.
	{
		res := _w4a_check(`
			type MyParams<T extends (...args: any) => any> = T extends (...args: infer P) => any ? P : never;
			type OuterFn = (a: string, cb: (x: number) => void) => void;

			function badNested<T extends OuterFn>(x: MyParams<MyParams<T>[1]>[0]): string {
				return x;
			}
			void badNested;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// Cycle guard safety: genuinely recursive self-referencing conditional still terminates cleanly.
	{
		res := _w4a_check(`
			type RecLeaf<T> = T extends { next: infer U } ? RecLeaf<U> : string;
			function f<T>(x: RecLeaf<T>): string {
				return x;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "genuine_recursive_conditional_terminates")
	}
}

// =============================================================================
// 6. `TS2589` (`DIAG_T_TYPE_COMPLEXITY_LIMIT`) anchors on `active_check_site_span` (`remeda/times`)
// =============================================================================

@(test)
test_w4_ts2589_active_check_site_span :: proc(t: ^testing.T) {
	res := _w4a_check(`
		type MAX_SIZE = 46;
		type AnyPred<A, B> = any;
		type TimesArray<
			T,
			N extends number,
			Iteration extends readonly unknown[] = [],
		> = number extends N
			? T[]
			: AnyPred<N, MAX_SIZE> extends true
				? [...TimesArray<T, MAX_SIZE, Iteration>, ...T[]]
				: N extends Iteration["length"]
					? []
					: [T, ...TimesArray<T, N, [unknown, ...Iteration]>];
		type LeadIn<N extends unknown[], X> = N["length"] extends 9 ? (X extends 0 ? LeadIn<N, X> : never) : LeadIn<[...N, 0], X>;
		type TailInf<N extends unknown[] = []> = N["length"] extends 2000 ? N : TailInf<[...N, 0]>;
	`)
	defer check_memory_result_destroy(&res)
	// With W4-1's branch tuple rest check active, `TimesArray` already emits TS2589
	// automatically at the `TimesArray<T, MAX_SIZE, Iteration>` rest element during setup!
	testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), 1)

	c := res.checker
	testing.expect(t, c != nil && c.pb != nil, "checker should be live")
	if c == nil || c.pb == nil {
		return
	}

	times_t := _w4a_lookup_global_type(c, "TimesArray")
	lead_t := _w4a_lookup_global_type(c, "LeadIn")
	tail_t := _w4a_lookup_global_type(c, "TailInf")
	testing.expect_value(t, ct.store_kind(&c.store, times_t), ct.Type_Kind.Conditional)
	testing.expect_value(t, ct.store_kind(&c.store, lead_t), ct.Type_Kind.Conditional)
	testing.expect_value(t, ct.store_kind(&c.store, tail_t), ct.Type_Kind.Conditional)
	cd_times := ct.store_conditional(&c.store, times_t)
	cd_lead := ct.store_conditional(&c.store, lead_t)
	cd_tail := ct.store_conditional(&c.store, tail_t)
	testing.expect(t, cd_times != nil && cd_lead != nil && cd_tail != nil, "aliases must be conditional")
	if cd_times == nil || cd_lead == nil || cd_tail == nil {
		return
	}

	site_file := cd_lead.decl.file
	expected_span := sp.Span{start = 42, end = 64}
	saved_diags := c.diags
	c.diags = &res.diags
	defer c.diags = saved_diags
	c.cur_file = site_file

	// 1. `is_rec_overflow` (`instantiation_depth_limit` via `(step - start_step) >= 8` under `any`):
	//    must anchor on `active_check_site_span` when set on `c.cur_file`.
	empty_tup, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
	lead_n_tp := cd_lead.check_type
	if ia := ct.store_indexed_access(&c.store, cd_lead.check_type); ia != nil {
		lead_n_tp = ia.object_type
	}
	lead_x_tp := ct.TYPE_NONE
	if lead_true := get_conditional_true_type(c, lead_t); ct.store_kind(&c.store, lead_true) == .Conditional {
		if inner_cd := ct.store_conditional(&c.store, lead_true); inner_cd != nil {
			lead_x_tp = inner_cd.check_type
		}
	}
	testing.expect(t, lead_x_tp != ct.TYPE_NONE, "LeadIn inner check_type must resolve")
	lead_params := [2]ct.Type_Id{lead_n_tp, lead_x_tp}
	lead_args := [2]ct.Type_Id{empty_tup, ct.TYPE_ANY}
	lead_mapper, _ := ct.make_array_mapper(&c.store, lead_params[:], lead_args[:])
	c.active_check_site_file = site_file
	c.active_check_site_span = expected_span
	c.complexity_limit_emitted = false
	c.instantiation_limit_hits = 0
	diag_before_rec := len(res.diags.items)
	_ = _eval_conditional_loop(c, lead_t, cd_lead^, lead_mapper, 0)
	found_rec := false
	for i in diag_before_rec ..< len(res.diags.items) {
		d := res.diags.items[i]
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT && d.tag == "instantiation_depth_limit" {
			found_rec = true
			testing.expect_value(t, d.span, expected_span)
			break
		}
	}
	testing.expect(t, found_rec, "expected rec_overflow instantiation_depth_limit anchored on active_check_site_span")

	// 2. Eager self-recursive tuple spread under `any` (`TimesArray<number, 10>` -> `is_eager_self_rec`):
	//    must anchor on `active_check_site_span` when set on `c.cur_file`.
	times_sym := binder.SYMBOL_ID_NONE
	if atom, ok := lookup_pb_atom(c, "TimesArray"); ok {
		if sid, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			times_sym = sid
		}
	}
	testing.expect(t, times_sym != binder.SYMBOL_ID_NONE, "TimesArray symbol must resolve")
	if times_sym != binder.SYMBOL_ID_NONE {
		sym_ptr := binder.get_symbol(c.pb, times_sym)
		decl_node, decl_file := _find_type_alias_decl(c, sym_ptr)
		testing.expect(t, decl_node != nil && decl_node.type_parameters != nil, "TimesArray decl must resolve")
		if decl_node != nil && decl_node.type_parameters != nil {
			tp_stack: [8]ct.Type_Id = ---
			tparams, tp_heap := _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
			defer if tp_heap {
				delete(tparams, c.heap_alloc)
			}
			lit_10, _ := ct.make_number_literal(&c.store, 10)
			t_args := [3]ct.Type_Id{ct.TYPE_NUMBER, lit_10, empty_tup}
			c.active_check_site_file = site_file
			c.active_check_site_span = expected_span
			c.complexity_limit_emitted = false
			c.instantiation_limit_hits = 0
			diag_before_eager := len(res.diags.items)
			_ = _instantiate_type_alias_body(c, times_sym, tparams, t_args[:], site_file, sp.SPAN_EMPTY)
			found_eager := false
			for i in diag_before_eager ..< len(res.diags.items) {
				d := res.diags.items[i]
				if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT && d.tag == "instantiation_depth_limit" {
					found_eager = true
					testing.expect_value(t, d.span, expected_span)
					break
				}
			}
			testing.expect(t, found_eager, "expected TimesArray instantiation_depth_limit anchored on active_check_site_span")
		}
	}

	// 3. Tail-recursion overflow (`tail_recursion_limit`): must also anchor on `active_check_site_span`.
	tail_tp := cd_tail.check_type
	if ia := ct.store_indexed_access(&c.store, cd_tail.check_type); ia != nil {
		tail_tp = ia.object_type
	}
	tail_mapper, _ := ct.make_simple_mapper(&c.store, tail_tp, empty_tup)
	c.active_check_site_file = site_file
	c.active_check_site_span = expected_span
	c.complexity_limit_emitted = false
	c.instantiation_limit_hits = 0
	diag_before_tail := len(res.diags.items)
	_ = _eval_conditional_loop(c, tail_t, cd_tail^, tail_mapper, 0)
	found_tail := false
	for i in diag_before_tail ..< len(res.diags.items) {
		d := res.diags.items[i]
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			found_tail = true
			testing.expect_value(t, d.span, expected_span)
			break
		}
	}
	testing.expect(t, found_tail, "expected tail_recursion_limit anchored on active_check_site_span")

	// 4. When `active_check_site_span` is empty, fallback must NOT use the stale span.
	c.active_check_site_span = sp.SPAN_EMPTY
	c.complexity_limit_emitted = false
	c.instantiation_limit_hits = 0
	diag_before_fb := len(res.diags.items)
	_ = _eval_conditional_loop(c, lead_t, cd_lead^, lead_mapper, 0)
	found_fallback := false
	for i in diag_before_fb ..< len(res.diags.items) {
		d := res.diags.items[i]
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			found_fallback = true
			testing.expect(t, d.span != expected_span, "empty active_check_site_span must fall back to decl span")
			break
		}
	}
	testing.expect(t, found_fallback, "expected fallback DIAG_T_TYPE_COMPLEXITY_LIMIT")
}

// =============================================================================
// 7. `Record<ErrorType, V>` materializes string/number/symbol index signatures (`remeda/groupByProp`)
// =============================================================================

@(test)
test_w4_mapped_error_constraint_materializes_any_index_sigs :: proc(t: ^testing.T) {
	// Positive: `Record<MissingKey, number>` reports the missing name, accepts number values,
	// and preserves value type `number` on indexed access (matching `tsgo`).
	{
		res := _w4a_check(`
			type R = Record<MissingKey, number>;
			const r: R = { a: 1, 0: 2 };
			const okStr: number = r["foo"];
			const okNum: number = r[0];
			void okStr; void okNum;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w4a_count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME) >= 1, "missing key reported")
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 0)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_EXCESS_PROPERTY), 0)
	}

	// Negative: `Record<MissingKey, number>["foo"]` is `number` (NOT `any`), so assigning to `string` fails!
	{
		res := _w4a_check(`
			type R = Record<MissingKey, number>;
			declare const r: R;
			const bad: string = r["foo"];
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w4a_count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME) >= 1, "missing key reported")
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// 8. Homomorphic mapped type distributes over `.Union` before instantiability deferral (`tanstack-table`)
// =============================================================================

@(test)
test_w4_homomorphic_mapped_distributes_instantiable_union :: proc(t: ^testing.T) {
	// Positive: `Partial<U1<T> | U2<T> | U3<T>>` and `Partial<T | undefined>` distribute cleanly.
	{
		res := _w4a_check(`
			interface ColA<T> { id: string; accessorKey: keyof T; meta?: string }
			interface ColB<T> { id: string; accessorFn: (row: T) => unknown; header?: string }
			interface ColC<T> { id: string; columns: ColDef<T>[]; footer?: string }
			type ColDef<T> = ColA<T> | ColB<T> | ColC<T>;

			function acceptPartialCol<T>(p: Partial<ColDef<T>>): Partial<ColA<T>> | Partial<ColB<T>> | Partial<ColC<T>> {
				return p;
			}
			function fromPartA<T>(a: Partial<ColA<T>>): Partial<ColDef<T>> {
				return a;
			}
			function partialWithUndef<T>(x: Partial<T>, flag: boolean): Partial<T | undefined> {
				return flag ? x : undefined;
			}
			void acceptPartialCol; void fromPartA; void partialWithUndef;
		`)
		defer check_memory_result_destroy(&res)
		_w4a_expect_ok(t, &res, "homomorphic_mapped_instantiable_union_positive")
	}

	// Negative: `Partial<T | undefined>` distributes to `Partial<T> | undefined`,
	// which MUST NOT be assignable to `Partial<T>` under strictNullChecks!
	{
		res := _w4a_check(`
			function bad<T>(x: Partial<T | undefined>): Partial<T> {
				return x;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}
