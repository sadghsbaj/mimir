#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wb_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wb_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%d tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file")
_wb_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	err_count := 0
	for d in res.diags.items {
		if d.severity == .Error {
			err_count += 1
		}
	}
	if err_count != 0 {
		_wb_log_diags(res)
	}
	testing.expect_value(t, err_count, 0)
}

// =============================================================================
// 1. Interned Type_List_Id (len <= 3 packed fast path + len >= 4 slab + dedup)
// =============================================================================

@(test)
test_wave_b_type_list_interning :: proc(t: ^testing.T) {
	res := _wb_check(`const x = 1;`)
	defer check_memory_result_destroy(&res)
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Empty list -> TYPE_LIST_NONE.
	empty_id, empty_err := ct.intern_type_list(&c.store, nil)
	testing.expect_value(t, empty_err, nil)
	testing.expect_value(t, empty_id, ct.TYPE_LIST_NONE)
	testing.expect_value(t, len(ct.store_type_list(&c.store, ct.TYPE_LIST_NONE)), 0)

	// len 1, 2, 3 packed inline fast path + deduplication + length discrimination.
	l1_a, err1 := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING})
	l1_b, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING})
	l2_a, err2 := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NONE})
	l2_b, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER})
	l2_c, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER})
	l3_a, err3 := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})
	l3_b, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})

	testing.expect_value(t, err1, nil)
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, err3, nil)
	testing.expect(t, l1_a != ct.TYPE_LIST_NONE, "1-elem list must be non-none")
	testing.expect_value(t, l1_a, l1_b)
	testing.expect(t, l1_a != l2_a, "[string] and [string, TYPE_NONE] must have distinct Type_List_Ids")
	testing.expect_value(t, l2_b, l2_c)
	testing.expect_value(t, l3_a, l3_b)
	testing.expect_value(t, len(ct.store_type_list(&c.store, l3_a)), 3)

	// len >= 4 slab hash table + deduplication + table growth across 48 distinct lists.
	l4_a, err4 := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN, ct.TYPE_BIGINT})
	l4_b, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN, ct.TYPE_BIGINT})
	l4_diff, _ := ct.intern_type_list(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BIGINT, ct.TYPE_BOOLEAN})
	testing.expect_value(t, err4, nil)
	testing.expect_value(t, l4_a, l4_b)
	testing.expect(t, l4_a != l4_diff, "order matters for Type_List_Id")
	testing.expect_value(t, len(ct.store_type_list(&c.store, l4_a)), 4)

	for i in 0 ..< 48 {
		lit, _ := ct.make_number_literal(&c.store, f64(i))
		s_id1, _ := ct.intern_type_list(&c.store, []ct.Type_Id{lit, ct.TYPE_STRING})
		s_id2, _ := ct.intern_type_list(&c.store, []ct.Type_Id{lit, ct.TYPE_STRING})
		testing.expect_value(t, s_id1, s_id2)

		long_id1, _ := ct.intern_type_list(&c.store, []ct.Type_Id{lit, ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})
		long_id2, _ := ct.intern_type_list(&c.store, []ct.Type_Id{lit, ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})
		testing.expect_value(t, long_id1, long_id2)
	}
}

// =============================================================================
// 2. 16-Byte Value-Interned Type_Mapper & Canonicalization
// =============================================================================

@(test)
test_wave_b_mapper_16b_interning_and_canonicalization :: proc(t: ^testing.T) {
	#assert(size_of(ct.Type_Mapper) == 16 && align_of(ct.Type_Mapper) == 4)

	res := _wb_check(`const x = 1;`)
	defer check_memory_result_destroy(&res)
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	tp_t, _ := ct.make_type_param(&c.store)
	tp_u, _ := ct.make_type_param(&c.store)
	tp_v, _ := ct.make_type_param(&c.store)

	// Identity canonicalization: Simple(T -> T) == MAPPER_ID_NONE, Array([T, U] -> [T, U]) == MAPPER_ID_NONE.
	m_id_simple, _ := ct.make_simple_mapper(&c.store, tp_t, tp_t)
	testing.expect_value(t, m_id_simple, ct.MAPPER_ID_NONE)

	m_id_arr, _ := ct.make_array_mapper(&c.store, []ct.Type_Id{tp_t, tp_u}, []ct.Type_Id{tp_t, tp_u})
	testing.expect_value(t, m_id_arr, ct.MAPPER_ID_NONE)

	// 1-element Array canonicalizes to identical Simple Mapper_Id!
	m_s1, _ := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_STRING)
	m_s2, _ := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_STRING)
	m_a1, _ := ct.make_array_mapper(&c.store, []ct.Type_Id{tp_t}, []ct.Type_Id{ct.TYPE_STRING})
	testing.expect(t, m_s1 != ct.MAPPER_ID_NONE, "non-identity simple mapper must be non-none")
	testing.expect_value(t, m_s1, m_s2)
	testing.expect_value(t, m_s1, m_a1)

	// Structurally identical Array, Merged, and Composite mappers return identical Mapper_Id!
	m_arr1, _ := ct.make_array_mapper(&c.store, []ct.Type_Id{tp_t, tp_u}, []ct.Type_Id{ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})
	m_arr2, _ := ct.make_array_mapper(&c.store, []ct.Type_Id{tp_t, tp_u}, []ct.Type_Id{ct.TYPE_NUMBER, ct.TYPE_BOOLEAN})
	testing.expect_value(t, m_arr1, m_arr2)

	// merge(m, m) == m; merge(m1, m2) interned.
	m_self_merge, _ := ct.merge_mappers(&c.store, m_s1, m_s1)
	testing.expect_value(t, m_self_merge, m_s1)

	m_mg1, _ := ct.merge_mappers(&c.store, m_s1, m_arr1)
	m_mg2, _ := ct.merge_mappers(&c.store, m_s2, m_arr2)
	testing.expect_value(t, m_mg1, m_mg2)

	m_tv, _ := ct.make_simple_mapper(&c.store, tp_t, tp_v)
	m_vn, _ := ct.make_simple_mapper(&c.store, tp_v, ct.TYPE_NUMBER)
	m_cp1, _ := ct.combine_mappers(&c.store, m_tv, m_vn)
	m_cp2, _ := ct.combine_mappers(&c.store, m_tv, m_vn)
	testing.expect_value(t, m_cp1, m_cp2)

	// Shadow mapper preserves `T -> T` so merging over `T -> string` masks `T` cleanly!
	m_shadow, _ := ct.make_shadow_simple_mapper(&c.store, tp_t, tp_t)
	testing.expect(t, m_shadow != ct.MAPPER_ID_NONE, "shadow mapper must preserve T -> T")
	m_masked, _ := ct.merge_mappers(&c.store, m_shadow, m_s1)
	looked, ok := ct.mapper_lookup(&c.store, m_masked, tp_t)
	testing.expect(t, ok, "masked mapper must still bind T")
	testing.expect_value(t, looked, tp_t)
}

// =============================================================================
// 3. Boundary Re-Flattening (Depth-1 Mappers + Polymorphic `this_type` Preservation)
// =============================================================================

@(test)
test_wave_b_boundary_reflatten_and_this_type :: proc(t: ^testing.T) {
	res := _wb_check(`
		type Cond1<A> = A extends string ? "s" : "o";
		type Cond2<B> = Cond1<B>;
		type Cond3<C> = Cond2<C>;
		export const r1: Cond3<"hi"> = "s";
		export const r2: Cond3<42> = "o";

		class Fluent<T> {
			val!: T;
			self(): this { return this; }
			box(): { item: T; owner: this } { return { item: this.val, owner: this }; }
			condOnThis(): this extends Fluent<number> ? "num" : "other" {
				return "other" as any;
			}
		}
		class SubFluent extends Fluent<number> {
			extra = true;
		}
		const sf = new SubFluent();
		export const checkExtra: boolean = sf.self().extra;
		export const checkBox: boolean = sf.box().owner.extra;
		export const checkCondThis: "num" = sf.condOnThis();
	`)
	defer check_memory_result_destroy(&res)
	_wb_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Verify `get_outer_type_params(c, decl, ..., include_this_types = true)` collects BOTH
	// enclosing class type param `T` AND enclosing class `this_type` on `condOnThis`'s return conditional!
	cond_decl := binder.NODE_REF_NONE
	for fi in 0 ..< len(c.pb.files) {
		f := binder.get_file(c.pb, binder.File_Id(fi))
		if f == nil {
			continue
		}
		for n in f.nodes {
			if cn, is_cn := n.(^ast.Ts_Conditional_Type); is_cn && cn != nil {
				// Find the `this extends Fluent<number> ? ...` conditional inside `Fluent`.
				if _, is_this := cn.check_type.(^ast.Ts_This_Type); is_this {
					cond_decl = binder.Node_Ref{file = binder.File_Id(fi), node = cn.id}
					break
				}
			}
		}
		if cond_decl != binder.NODE_REF_NONE {
			break
		}
	}
	testing.expect(t, cond_decl != binder.NODE_REF_NONE, "expected conditional on `this` inside Fluent")
	if cond_decl != binder.NODE_REF_NONE {
		outer, _ := make([dynamic]ct.Type_Id, 0, 8, context.allocator)
		defer delete(outer)
		ok := get_outer_type_params(c, cond_decl, &outer, include_this_types = true)
		testing.expect(t, ok, "get_outer_type_params should succeed")
		found_this := false
		for tp in outer {
			if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_this_type {
				found_this = true
				testing.expect(
					t,
					is_type_param_possibly_referenced(c, tp, cond_decl),
					"enclosing class this_type MUST be marked possibly referenced when `this` appears in conditional",
				)
			}
		}
		testing.expect(t, found_this, "get_outer_type_params must include enclosing class this_type")
	}

	// Verify nested conditional instantiation flattens to depth-1 mapper (NOT Mapper_Kind.Composite)!
	cond1_sym := binder.SYMBOL_ID_NONE
	for sym_idx in 1 ..< len(c.pb.symbols) {
		if atom_str(c, c.pb.symbols[sym_idx].name) == "Cond1" {
			cond1_sym = binder.Symbol_Id(sym_idx)
			break
		}
	}
	testing.expect(t, cond1_sym != binder.SYMBOL_ID_NONE, "expected Cond1 symbol")
	if cond1_sym != binder.SYMBOL_ID_NONE {
		c1_t := get_declared_type_of_symbol(c, cond1_sym)
		cd1 := ct.store_conditional(&c.store, c1_t)
		testing.expect(t, cd1 != nil, "Cond1 should be a deferred conditional")
		if cd1 != nil {
			tp_a := cd1.check_type
			tp_x, _ := ct.make_type_param(&c.store)
			tp_y, _ := ct.make_type_param(&c.store)
			tp_z, _ := ct.make_type_param(&c.store)

			m1, _ := ct.make_simple_mapper(&c.store, tp_a, tp_x)
			m2, _ := ct.make_simple_mapper(&c.store, tp_x, tp_y)
			m3, _ := ct.make_simple_mapper(&c.store, tp_y, tp_z)

			inst1 := instantiate_type(c, c1_t, m1)
			inst2 := instantiate_type(c, inst1, m2)
			inst3 := instantiate_type(c, inst2, m3)

			cd3 := ct.store_conditional(&c.store, inst3)
			testing.expect(t, cd3 != nil, "inst3 must still be a deferred conditional")
			if cd3 != nil {
				m_ptr := ct.store_mapper(&c.store, cd3.mapper)
				testing.expect(t, m_ptr != nil, "inst3 must have a mapper")
				if m_ptr != nil {
					testing.expect_value(t, m_ptr.kind, ct.Mapper_Kind.Simple)
					testing.expect_value(t, ct.Type_Id(m_ptr.a), tp_a)
					testing.expect_value(t, ct.Type_Id(m_ptr.b), tp_z)
				}
			}

			// Canonical hit: instantiating `c1_t` directly with `tp_a -> tp_z` returns the EXACT SAME Type_Id as `inst3`!
			m_direct, _ := ct.make_simple_mapper(&c.store, tp_a, tp_z)
			inst_direct := instantiate_type(c, c1_t, m_direct)
			testing.expect_value(t, inst_direct, inst3)
		}
	}
}

// =============================================================================
// 4. Canonical Caches (`sig_inst_cache`, `cond_inst_cache`, `mapped_inst_cache`,
//    `ref_inst_cache`) + Cycle Safety (Zero Poisoned Shells)
// =============================================================================

@(test)
test_wave_b_canonical_caches_and_cycle_safety :: proc(t: ^testing.T) {
	res := _wb_check(`
		interface Box<T> {
			value: T;
			map<U>(fn: (x: T) => U): Box<U>;
		}
		type MyPartial<T> = { [K in keyof T]?: T[K] };
		type WrapPartial<U> = MyPartial<U>;
		type IsStr<T> = T extends string ? true : false;
		type WrapIsStr<U> = IsStr<U>;

		type Tree<T> = T | Tree<T>[] | { left: Tree<T>; right: Tree<T> };
		const t1: Tree<number> = { left: 1, right: [2, { left: 3, right: 4 }] };
		export const tOut: Tree<number> = t1;

		declare const b1: Box<number>;
		declare const b2: Box<number>;
		export const mapped1: Box<string> = b1.map((n) => n.toFixed());
		export const mapped2: Box<string> = b2.map((n) => n.toFixed());

		export const p1: MyPartial<{ a: number }> = {};
		export const p2: WrapPartial<{ a: number }> = { a: 1 };
		export const c1: IsStr<"a"> = true;
		export const c2: WrapIsStr<"a"> = true;
	`)
	defer check_memory_result_destroy(&res)
	_wb_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Verify all canonical caches & front-cache were populated cleanly.
	testing.expect(t, c.inst_front_cache != nil, "inst_front_cache should be lazily allocated on generic code")
	testing.expect(t, c.cond_inst_cache.count > 0, "cond_inst_cache should record canonical conditional instantiations")
	testing.expect(t, c.mapped_inst_cache.count > 0, "mapped_inst_cache should record canonical mapped instantiations")
	testing.expect(t, c.sig_inst_cache.count > 0, "sig_inst_cache should record canonical signature instantiations")
	testing.expect(t, c.store.ref_inst_cache.count > 0, "4 B keyless ref_inst_cache should record generic Type_References")

	// Direct signature instantiation dedup: repeated `instantiate_signature` with equivalent mappers returns identical Sig_Id!
	tp_t, _ := ct.make_type_param(&c.store)
	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		decl        = binder.NODE_REF_NONE,
		return_type = tp_t,
	})
	m_num_1, _ := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_NUMBER)
	m_num_2, _ := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_NUMBER)
	s_before := ct.store_sig_count(&c.store)
	inst_s1 := instantiate_signature(c, sig_id, m_num_1)
	s_after_1 := ct.store_sig_count(&c.store)
	inst_s2 := instantiate_signature(c, sig_id, m_num_2)
	s_after_2 := ct.store_sig_count(&c.store)

	testing.expect_value(t, inst_s1, inst_s2)
	testing.expect_value(t, s_after_1, s_before + 1)
	testing.expect_value(t, s_after_2, s_after_1)

	// Re-entrant `inst_front_cache` safety: same `type_id` with two different mappers NEVER collides!
	m_str, _ := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_STRING)
	arr_t := make_array_type(c, tp_t, false)
	arr_num := instantiate_type(c, arr_t, m_num_1)
	arr_str := instantiate_type(c, arr_t, m_str)
	testing.expect(t, arr_num != arr_str, "same type instantiated under different mappers must produce distinct results")
	testing.expect_value(t, instantiate_type(c, arr_t, m_num_2), arr_num)
	testing.expect_value(t, instantiate_type(c, arr_t, m_str), arr_str)

	// Cycle-safety guard: while `unpopulated_inst_shells > 0`, `_can_cache_canonical` MUST be false!
	c.unpopulated_inst_shells += 1
	testing.expect(t, !_can_cache_canonical(c, c.instantiation_limit_hits), "must never cache while unpopulated_inst_shells > 0")
	c.unpopulated_inst_shells -= 1
	testing.expect(t, _can_cache_canonical(c, c.instantiation_limit_hits), "should allow caching once shells are populated")
}

// =============================================================================
// 5. Union_Front_Cache, Steady_Memo Caches & `try_distribute_conditional_by_ref_arg`
// =============================================================================

@(test)
test_wave_b_steady_memos_and_ref_arg_distribution :: proc(t: ^testing.T) {
	res := _wb_check(`
		interface Route<M extends string, P extends string, R> {
			readonly method: M;
			readonly path: P;
			readonly response: R;
		}
		type Routes =
			| Route<"GET", "/a", 1>
			| Route<"POST", "/b", 2>
			| Route<"PUT", "/c", 3>
			| Route<"DELETE", "/d", 4>
			| Route<"PATCH", "/e", 5>
			| Route<"HEAD", "/f", 6>
			| Route<"OPTIONS", "/g", 7>
			| Route<"GET", "/h", 8>
			| Route<"POST", "/i", 9>;

		type GetPaths<R> = R extends Route<"GET", infer P, any> ? P : never;
		type MissingPaths<R> = R extends Route<"TRACE", infer P, any> ? P : never;

		export const p1: GetPaths<Routes> = "/a";
		export const p2: GetPaths<Routes> = "/h";
		export type Empty = MissingPaths<Routes>;
		const checkNever: Empty extends never ? true : false = true;
		export const okNever: true = checkNever;

		// Exercise index_type_memo, indexed_access_union_memo, template_literal_results, generic_mapped_memo:
		type Obj = { alpha: number; beta: string; gamma: boolean };
		type Keys1 = keyof Obj;
		type Keys2 = keyof Obj;
		type Vals1 = Obj["alpha" | "beta"];
		type Vals2 = Obj["alpha" | "beta"];
		type Prefix<K extends string> = ` + "`" + `pre_${K}` + "`" + `;
		export const kOk: Keys1 = "alpha";
		export const kOk2: Keys2 = "gamma";
		export const vOk1: Vals1 = 1;
		export const vOk2: Vals2 = "hi";
		export const tpl1: Prefix<"x" | "y"> = "pre_x";
		export const tpl2: Prefix<"x" | "y"> = "pre_y";
	`)
	defer check_memory_result_destroy(&res)
	_wb_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	testing.expect(t, c.store.union_front_cache != nil, "union_front_cache should be populated")
	testing.expect(t, c.index_type_memo.count > 0, "index_type_memo should cache keyof evaluations")
	testing.expect(t, c.indexed_access_union_memo.count > 0, "indexed_access_union_memo should cache union indexed accesses")
	testing.expect(t, c.template_literal_results.count > 0, "template_literal_results should cache template instantiations")

	// Negative test: verify `GetPaths<Routes>` rejects non-GET path `"/b"` (zero false negatives!).
	neg := _wb_check(`
		interface Route<M extends string, P extends string, R> {
			readonly method: M;
			readonly path: P;
			readonly response: R;
		}
		type Routes =
			| Route<"GET", "/a", 1>
			| Route<"POST", "/b", 2>
			| Route<"PUT", "/c", 3>
			| Route<"DELETE", "/d", 4>
			| Route<"PATCH", "/e", 5>
			| Route<"HEAD", "/f", 6>
			| Route<"OPTIONS", "/g", 7>
			| Route<"GET", "/h", 8>;
		type GetPaths<R> = R extends Route<"GET", infer P, any> ? P : never;
		export const bad: GetPaths<Routes> = "/b";
	`)
	defer check_memory_result_destroy(&neg)
	err_count := 0
	for d in neg.diags.items {
		if d.severity == .Error && d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			err_count += 1
		}
	}
	testing.expect_value(t, err_count, 1)
}
