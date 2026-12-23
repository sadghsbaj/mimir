package checker

import "core:log"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import str "mimir:str"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// 1. Struct Size & Alignment Budgets (44 B Object_Type_Data, 56 B Check_Symbol)
// =============================================================================

@(test)
test_wave_c1_struct_sizes_and_alignment :: proc(t: ^testing.T) {
	testing.expect(t, size_of(ct.Object_Type_Data) <= 48, "Object_Type_Data must stay <= 48 B")
	testing.expect_value(t, size_of(ct.Object_Type_Data), 44)
	testing.expect_value(t, align_of(ct.Object_Type_Data), 4)

	testing.expect(t, size_of(binder.Check_Symbol) <= 64, "Check_Symbol must fit in 1 cache line (<= 64 B)")
	testing.expect_value(t, size_of(binder.Check_Symbol), 56)
	testing.expect(t, align_of(binder.Check_Symbol) <= 8, "Check_Symbol alignment must be <= 8")
}

// =============================================================================
// 2. Dual-Allocator Type_Store: Tracking Allocator & Real Bump Arena (0 Leaks)
// =============================================================================

@(private = "file")
_exercise_dual_alloc_store :: proc(t: ^testing.T, s: ^ct.Type_Store, expect_supports_free: bool) {
	testing.expect_value(t, s.arena_supports_free, expect_supports_free)

	// Interned strings: skip owned_strings tracking when arena is a real bump arena.
	for i in 0 ..< 32 {
		_, err := ct.make_string_literal(s, str.Atom(i + 100), "wave_c1_lit")
		testing.expect_value(t, err, nil)
	}
	if !expect_supports_free {
		testing.expect_value(t, len(s.owned_strings), 0)
	}

	// Trigger multi-slab Type_List_Pool growth (> 1024 entries across >= 2 slabs)
	// and verify earlier slices stay pointer-stable and intact.
	first_list_id := ct.TYPE_LIST_NONE
	for i in 0 ..< 400 {
		arr := [4]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_BOOLEAN, ct.Type_Id(i + 10)}
		lid, err := ct.intern_type_list(s, arr[:])
		testing.expect_value(t, err, nil)
		if i == 0 {
			first_list_id = lid
		}
	}
	first_slice := ct.store_type_list(s, first_list_id)
	testing.expect_value(t, len(first_slice), 4)
	testing.expect_value(t, first_slice[0], ct.TYPE_STRING)
	testing.expect_value(t, first_slice[3], ct.Type_Id(10))

	// Frozen object members + rare post-freeze incremental growth across all 5 member slices.
	obj_id, obj_err := ct.make_object_type(s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, obj_err, nil)

	init_props := [2]ct.Prop_Info{
		{name = str.Atom(10), type_id = ct.TYPE_STRING},
		{name = str.Atom(11), type_id = ct.TYPE_NUMBER},
	}
	sig1, s1_err := ct.store_add_signature(s, ct.Signature{return_type = ct.TYPE_VOID})
	testing.expect_value(t, s1_err, nil)
	sig2, s2_err := ct.store_add_signature(s, ct.Signature{return_type = ct.TYPE_BOOLEAN})
	testing.expect_value(t, s2_err, nil)
	init_calls := [1]ct.Sig_Id{sig1}
	init_ctors := [1]ct.Sig_Id{sig1}
	init_idxs := [1]ct.Index_Info{{key_type = ct.TYPE_STRING, value_type = ct.TYPE_ANY}}
	init_bases := [1]ct.Type_Id{ct.TYPE_EMPTY_OBJECT}

	f_err := ct.object_freeze_members(s, obj_id, init_props[:], init_calls[:], init_ctors[:], init_idxs[:], init_bases[:])
	testing.expect_value(t, f_err, nil)
	testing.expect(t, !s.any_heap_member_slices, "pure frozen slices must not set any_heap_member_slices")

	// Post-freeze growth transitions affected slices to pool_alloc without leaking frozen arena slices.
	for i in 0 ..< 12 {
		ap_err := ct.object_add_prop(s, obj_id, ct.Prop_Info{
			name    = str.Atom(20 + i),
			type_id = ct.TYPE_NUMBER,
		})
		testing.expect_value(t, ap_err, nil)
	}
	testing.expect(t, s.any_heap_member_slices, "post-freeze append must mark any_heap_member_slices")
	testing.expect_value(t, ct.object_add_call_sig(s, obj_id, sig2, true), nil)
	testing.expect_value(t, ct.object_add_call_sig(s, obj_id, sig2, true), nil) // dedup
	testing.expect_value(t, ct.object_add_construct_sig(s, obj_id, sig2, true), nil)
	testing.expect_value(t, ct.object_add_index_info(s, obj_id, ct.Index_Info{key_type = ct.TYPE_NUMBER, value_type = ct.TYPE_STRING}, true), nil)
	base2_id, b2_err := ct.make_object_type(s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, b2_err, nil)
	testing.expect_value(t, ct.object_add_base_type(s, obj_id, base2_id, true), nil)

	obj := ct.store_object(s, obj_id)
	testing.expect_value(t, len(ct.object_props(s, obj)), 14)
	testing.expect_value(t, len(ct.object_call_sigs(s, obj)), 2)
	testing.expect_value(t, len(ct.object_construct_sigs(s, obj)), 2)
	testing.expect_value(t, len(ct.object_index_infos(s, obj)), 2)
	testing.expect_value(t, len(ct.object_base_types(s, obj)), 2)

	// Verify hash-bucket lookup still finds both original frozen props and newly appended props.
	if p0, ok := ct.object_find_prop(s, obj, str.Atom(10)); testing.expect(t, ok, "find frozen prop") {
		testing.expect_value(t, p0.type_id, ct.TYPE_STRING)
	}
	if p_last, ok := ct.object_find_prop(s, obj, str.Atom(31)); testing.expect(t, ok, "find post-freeze prop") {
		testing.expect_value(t, p_last.type_id, ct.TYPE_NUMBER)
	}

	// Sparse Object_Cold_Table fields (<2% of objects).
	cold_args := [2]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER}
	testing.expect_value(t, ct.object_set_alias_type_args(s, obj_id, cold_args[:]), nil)
	testing.expect_value(t, ct.object_set_evolving_element(s, obj_id, ct.TYPE_BOOLEAN), nil)
	testing.expect_value(t, ct.object_set_reverse_mapped(s, obj_id, ct.TYPE_STRING, ct.TYPE_NUMBER), nil)
	testing.expect_value(t, len(ct.object_alias_type_args(s, obj_id)), 2)
	testing.expect_value(t, ct.object_evolving_element(s, obj_id), ct.TYPE_BOOLEAN)
	rs, rt := ct.object_reverse_mapped(s, obj_id)
	testing.expect_value(t, rs, ct.TYPE_STRING)
	testing.expect_value(t, rt, ct.TYPE_NUMBER)

	// Signature type_params replacement (tests freeing old arena slice when arena_supports_free).
	tps1 := [1]ct.Type_Id{ct.TYPE_STRING}
	tps2 := [2]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER}
	testing.expect_value(t, ct.store_signature_set_type_params(s, sig1, tps1[:]), nil)
	testing.expect_value(t, ct.store_signature_set_type_params(s, sig1, tps2[:]), nil)
	testing.expect_value(t, len(ct.store_signature(s, sig1).type_params), 2)

	// Deferred type reference placeholder list + replacement.
	shell, sh_err := ct.make_deferred_type_reference(s, obj_id, 2)
	testing.expect_value(t, sh_err, nil)
	testing.expect_value(t, len(ct.object_type_args(s, ct.store_object(s, shell))), 2)
	testing.expect_value(t, ct.object_type_args(s, ct.store_object(s, shell))[0], ct.TYPE_NONE)
	testing.expect_value(t, ct.object_set_type_args(s, shell, cold_args[:]), nil)
	testing.expect_value(t, ct.object_type_args(s, ct.store_object(s, shell))[1], ct.TYPE_NUMBER)

	// Scratch-buffer union/intersection operations must allocate scratch via pool_alloc and leak 0 bytes.
	u_members := [4]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_NULL, ct.TYPE_UNDEFINED}
	uid, u_err := ct.make_union(s, u_members[:])
	testing.expect_value(t, u_err, nil)
	nn, nn_err := ct.get_non_nullable_type(s, uid)
	testing.expect_value(t, nn_err, nil)
	testing.expect(t, nn != ct.TYPE_NONE, "non-nullable union should succeed")

	testing.expect(t, ct.store_heap_bytes(s) > 0, "store_heap_bytes must report pool_alloc memory")
}

@(test)
test_wave_c1_dual_alloc_tracking_allocator :: proc(t: ^testing.T) {
	s: ct.Type_Store
	err := ct.store_init(&s, context.allocator, context.allocator)
	testing.expect_value(t, err, nil)
	defer ct.store_destroy(&s)

	_exercise_dual_alloc_store(t, &s, true)
}

@(test)
test_wave_c1_dual_alloc_real_arena :: proc(t: ^testing.T) {
	a: arena.Arena
	a_err := arena.init(&a)
	testing.expect_value(t, a_err, nil)
	defer arena.destroy(&a)

	s: ct.Type_Store
	s_err := ct.store_init(&s, arena.allocator(&a), context.allocator)
	testing.expect_value(t, s_err, nil)
	// CRITICAL INVARIANT: destroy Type_Store BEFORE arena.destroy(&a)!
	defer ct.store_destroy(&s)

	_exercise_dual_alloc_store(t, &s, false)
}

// =============================================================================
// 3. Re-Entrant Member_Builder_Stack: Nested Literals, Recursive Generics,
//    Mutual Heritage Cycles, and Synthetic Astro `children` Prop
// =============================================================================

@(test)
test_wave_c1_reentrant_member_builder_and_cycles :: proc(t: ^testing.T) {
	// Exercises:
	// 1. Deeply nested object literals (re-entrant Member_Builder_Stack frames)
	// 2. Recursive generic interface resolution (`TreeNode<T>`)
	// 3. Post-freeze `pending_heritage_merges` replay (Base -> Outer -> Sub extends Base)
	src := `
interface Base {
	outer: Outer;
	b: string;
}
interface Outer {
	sub: Sub;
	x: number;
}
interface Sub extends Base {
	a: number;
}
interface TreeNode<T> {
	value: T;
	children: TreeNode<T>[];
	map<U>(fn: (x: T) => U): TreeNode<U>;
}
const nested = {
	a: {
		b: {
			c: { d: 1, e: "hello" },
			f: true,
		},
		g: [1, 2, 3],
	},
	h: () => ({ k: 42, inner: { m: "ok" } }),
};
const checkD: number = nested.a.b.c.d;
const checkE: string = nested.a.b.c.e;
const checkK: number = nested.h().k;
const checkM: string = nested.h().inner.m;

declare const sub: Sub;
const fromSub: number = sub.a;
const fromBase: string = sub.b;
const fromCycle: number = sub.outer.sub.a;

declare const root: TreeNode<number>;
const mapped: TreeNode<string> = root.map((x) => x.toFixed());
const firstVal: string = mapped.children[0].value;
`
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	res := check_memory_files(files[:], roots[:])
	defer check_memory_result_destroy(&res)

	err_count := 0
	for d in res.diags.items {
		if d.severity == .Error {
			log.errorf("unexpected diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
			err_count += 1
		}
	}
	testing.expect_value(t, err_count, 0)
	if res.checker != nil {
		testing.expect_value(t, len(res.checker.member_builder.props), 0)
	}
}

@(test)
test_wave_c1_astro_synthetic_children_post_freeze :: proc(t: ^testing.T) {
	// Verifies post-freeze `ct.object_add_prop` when Astro injects synthetic `children`
	// onto an already-frozen `{ title: "Hello" }` literal + its `regular_type`!
	// Note: `__mimir_astro_comp` must be ambient (not locally declared in the `.astro` file).
	files := [2]program.Memory_File{
		{
			path    = "/app/env.d.ts",
			content = `declare function __mimir_astro_comp(comp: any, props: any, hasChildren?: boolean): any;`,
		},
		{
			path = "/app/page.astro",
			content = `
declare function Card(props: { title: string; children: any }): any;
__mimir_astro_comp(Card, { title: "Hello" }, true);
`,
		},
	}
	roots := [2]string{"/app/env.d.ts", "/app/page.astro"}
	res := check_memory_files(files[:], roots[:])
	defer check_memory_result_destroy(&res)

	err_count := 0
	for d in res.diags.items {
		if d.severity == .Error {
			log.errorf("unexpected astro diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
			err_count += 1
		}
	}
	testing.expect_value(t, err_count, 0)
	if res.checker != nil {
		testing.expect(t, res.checker.store.any_heap_member_slices, "Astro post-freeze children prop injection must trigger heap transition")
	}
}

// =============================================================================
// 4. Intrusive Check_Symbol Multi-Decl Ordering & _merge_symbols O(1) Splicing
// =============================================================================

@(test)
test_wave_c1_symbol_intrusive_multi_decl_and_splice :: proc(t: ^testing.T) {
	// File A declares 3 merged global `Box` interfaces; File B declares 3 more.
	// Program linker's `_merge_symbols` MUST splice B's intrusive `extra_decls` list
	// onto A's tail in exact declaration order (6 total declarations), and reverse
	// interface-merging overload resolution must see all 6 in reverse order!
	files := [2]program.Memory_File{
		{
			path = "/app/a.ts",
			content = `
interface Box { a1: number; pick(x: 1): "one"; }
interface Box { a2: string; pick(x: 2): "two"; }
interface Box { a3: boolean; }
`,
		},
		{
			path = "/app/b.ts",
			content = `
interface Box { b1: number; pick(x: 3): "three"; }
interface Box { b2: string; }
interface Box { b3: boolean; }
declare const box: Box;
const r1: number = box.a1 + box.b1;
const r2: string = box.a2 + box.b2;
const r3: boolean = box.a3 && box.b3;
const p1: "one" = box.pick(1);
const p2: "two" = box.pick(2);
const p3: "three" = box.pick(3);
`,
		},
	}
	roots := [2]string{"/app/a.ts", "/app/b.ts"}

	res := check_memory_files(files[:], roots[:])
	defer check_memory_result_destroy(&res)
	testing.expect(t, res.prog != nil && res.checker != nil, "program and checker must initialize")
	if res.prog == nil || res.checker == nil {
		return
	}

	box_atom, has_box := str.interner_lookup(&res.prog.pb.interner, "Box")
	testing.expect(t, has_box, "Box atom must exist")
	sym_id, found := binder.symbol_table_pool_get(&res.prog.pb.tables, res.prog.pb.globals, box_atom)
	testing.expect(t, found, "global Box symbol must exist")
	sym := binder.get_symbol(&res.prog.pb, binder.get_canonical_symbol(&res.prog.pb, sym_id))
	testing.expect(t, sym != nil, "canonical Box symbol must exist")
	testing.expect(t, binder.symbol_has_decls(sym), "Box must have decls")
	testing.expect(t, binder.symbol_has_multiple_decls(sym), "Box must have multiple decls")
	testing.expect_value(t, binder.symbol_decl_count(&res.prog.pb, sym), 6)

	// Verify forward iterator order matches `symbol_collect_decls` (including heap spill with tiny stack buf).
	tiny_stack: [2]binder.Node_Ref = ---
	collected, on_heap := binder.symbol_collect_decls(&res.prog.pb, sym, tiny_stack[:], context.allocator)
	defer if on_heap {
		delete(collected, context.allocator)
	}
	testing.expect(t, on_heap, "6 decls with 2-slot stack buf must spill to heap cleanly")
	testing.expect_value(t, len(collected), 6)

	it := binder.symbol_decl_iter(&res.prog.pb, sym)
	idx := 0
	for ref in binder.symbol_decl_next(&it) {
		testing.expect_value(t, ref, collected[idx])
		idx += 1
	}
	testing.expect_value(t, idx, 6)

	// Verify full type-checking of the 6-way merged interface succeeded with 0 errors and clean builder stack.
	err_count := 0
	for d in res.diags.items {
		if d.severity == .Error {
			log.errorf("unexpected merged-iface diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
			err_count += 1
		}
	}
	testing.expect_value(t, err_count, 0)
	testing.expect_value(t, len(res.checker.member_builder.props), 0)
}

// =============================================================================
// 5. checker_estimated_bytes Accounts for Arena + Store Pools + Relation Caches
// =============================================================================

@(test)
test_wave_c1_estimated_bytes_accounts_for_all_pools :: proc(t: ^testing.T) {
	src := `
interface Point { x: number; y: number; z?: number; }
interface Named { name: string; }
type Entity = Point & Named;
const e: Entity = { x: 1, y: 2, name: "origin" };
const p: Point = e;
const n: Named = e;
`
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}

	prog, _ := program.program_load_memory(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
	testing.expect(t, prog != nil, "program_load_memory must succeed")
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator)
	testing.expect_value(t, b_err, nil)
	defer diag.bag_destroy(&bag)

	chk: Checker
	c_err := checker_init(&chk, prog, &bag, context.allocator)
	testing.expect_value(t, c_err, nil)
	defer checker_destroy(&chk)

	before_est := checker_estimated_bytes(&chk)
	check_file(&chk, binder.File_Id(0))
	after_est := checker_estimated_bytes(&chk)

	arena_used := arena.total_used(&chk.arena)
	store_heap := ct.store_heap_bytes(&chk.store)
	rel_heap := ct.relation_caches_heap_bytes(&chk.relations)

	testing.expect(t, store_heap > 0, "Type_Store pool_alloc heap bytes must be non-zero")
	testing.expect(t, rel_heap > 0, "Relation_Caches heap bytes must be non-zero after assignability checks")
	testing.expect(t, after_est >= arena_used + store_heap + rel_heap, "checker_estimated_bytes must include arena + store + relation caches")
	testing.expect(t, after_est >= before_est, "checker_estimated_bytes must reflect type-checking allocations")
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_wave_c1_self_referential_type_literal_and_interface_mid_resolution :: proc(t: ^testing.T) {
	// Regression test for type-fest `PackageJsonStandard` pattern: a deferred type alias object
	// or interface whose later property references an earlier property via `Pick<Self, ...>`
	// or `Self["prop"]` while `Self` is still mid-resolution, followed by compaction to arena!
	src := `
type PackageStandard = {
	name?: string;
	os?: string[];
	publishConfig?: PublishCfg;
};
type PublishCfg = Pick<PackageStandard, "name"> & {
	os?: NonNullable<PackageStandard["os"]>;
};
interface SelfIface {
	count: number;
	mirror: SelfIface["count"];
}
declare const pkg: PackageStandard;
const n: string | undefined = pkg.publishConfig?.name;
const os: string[] | undefined = pkg.publishConfig?.os;
declare const si: SelfIface;
const m: number = si.mirror;
`
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	res := check_memory_files(files[:], roots[:])
	defer check_memory_result_destroy(&res)

	err_count := 0
	for d in res.diags.items {
		if d.severity == .Error {
			log.errorf("unexpected self-ref diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
			err_count += 1
		}
	}
	testing.expect_value(t, err_count, 0)
}
