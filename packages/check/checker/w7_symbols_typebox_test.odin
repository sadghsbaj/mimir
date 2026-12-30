#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w7_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w7_check_multi :: proc(files: []program.Memory_File, roots: []string) -> Check_Memory_Result {
	cfg := program.default_load_config()
	return check_memory_files(files, roots, cfg, context.allocator)
}

@(private = "file")
_w7_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	errs := 0
	for d in res.diags.items {
		if d.severity == .Error {
			errs += 1
			log.errorf("[%s] unexpected diag code=%d tag=%s exp=%q found=%q hint=%q span=%d..%d",
				label, int(d.code), d.tag, d.expected, d.found, d.hint, d.span.start, d.span.end)
		}
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file")
_w7_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
	found := false
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			found = true
			break
		}
	}
	if !found {
		for d in res.diags.items {
			log.errorf("[%s] got diag code=%d tag=%s exp=%q found=%q hint=%q",
				label, int(d.code), d.tag, d.expected, d.found, d.hint)
		}
		log.errorf("[%s] expected diag code=%d", label, int(code))
	}
	testing.expect(t, found, label)
}

// =============================================================================
// Task 1: Arity-aware `_flatten_boundary_mapper` & `_remap_mapper_targets`
// =============================================================================

@(test)
test_w7_task1_arity_aware_flatten_mapper :: proc(t: ^testing.T) {
	// 1a: Low-arity (<= 5 params) 3-level nested generic conditional/mapped composition
	// (zod-v4 v3 / type-fest pattern) must flatten cleanly and preserve exact types.
	{
		res := _w7_check(`
			type Inner<A, B> = A extends string ? { key: A; val: B } : { key: never; val: B };
			type Mid<X, Y> = { [K in keyof Inner<X, Y>]: Inner<X, Y>[K] };
			type Outer<P, Q> = P extends string ? Mid<P, Q> : never;

			type R = Outer<"hello", number>;
			const ok: R = { key: "hello", val: 42 };
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "task1a_low_arity_3level_positive")
	}

	// Negative check for 1a: wrong property value type must still fail.
	{
		res := _w7_check(`
			type Inner<A, B> = A extends string ? { key: A; val: B } : { key: never; val: B };
			type Mid<X, Y> = { [K in keyof Inner<X, Y>]: Inner<X, Y>[K] };
			type Outer<P, Q> = P extends string ? Mid<P, Q> : never;

			type R = Outer<"hello", number>;
			const bad: R = { key: "hello", val: "wrong" };
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1a_low_arity_3level_negative")
	}

	// 1b: High-arity (>= 6 params) nested mapper composition (xstate/setup.ts pattern)
	// must bail at depth 2 and fall back cleanly to lazy combine_mappers without exploding.
	{
		res := _w7_check(`
			type MachineLike<T1, T2, T3, T4, T5, T6, T7, T8> = {
				state: T1;
				event: T2;
				actors: T3;
				actions: T4;
				guards: T5;
				delays: T6;
				tags: T7;
				output: T8;
			};
			type Wrap1<A1, A2, A3, A4, A5, A6, A7, A8> = {
				[K in keyof MachineLike<A1, A2, A3, A4, A5, A6, A7, A8>]:
					MachineLike<A1, A2, A3, A4, A5, A6, A7, A8>[K];
			};
			type Wrap2<B1, B2, B3, B4, B5, B6, B7, B8> =
				B1 extends object
					? Wrap1<B1, B2, B3, B4, B5, B6, B7, B8>
					: never;
			type Setup<C1, C2, C3, C4, C5, C6, C7, C8> = {
				create: () => Wrap2<C1, C2, C3, C4, C5, C6, C7, C8>;
			};

			declare const s: Setup<{ count: number }, { type: "INC" }, string, boolean, number, string, "idle", void>;
			const m = s.create();
			const n: number = m.state.count;
			const tag: "idle" = m.tags;
			void n; void tag;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "task1b_high_arity_nested_setup")
		testing.expect_value(t, res.checker.instantiation_limit_hits, u32(0))
	}
}

// =============================================================================
// Task 2: `arg_mapper` in `_resolve_and_check_type_args_buf` + `_drain_pending_deferred_types`
// =============================================================================

@(test)
test_w7_task2_alias_default_arg_mapper_and_drain_cond_base :: proc(t: ^testing.T) {
	// 2a: TypeBox-style chained defaulted type parameters inside nested generic aliases.
	// Explicit args must be substituted with `arg_mapper` BEFORE evaluating defaulted params
	// so defaults instantiate directly against concrete args (avoiding DAG duplication).
	{
		res := _w7_check(`
			type Box<T> = { value: T };
			type Unbox<T> = T extends { value: infer V } ? V : T;
			type Chain<
				T,
				A = Box<T>,
				B = Box<A>,
				C = Box<B>,
				D = Unbox<Unbox<Unbox<C>>>,
			> = D;
			type Outer<X> = Chain<X>;

			const ok: Outer<string> = "hello";
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "task2a_typebox_default_chain_positive")
	}

	// Negative check for 2a: substituted default chain must still enforce concrete type.
	{
		res := _w7_check(`
			type Box<T> = { value: T };
			type Unbox<T> = T extends { value: infer V } ? V : T;
			type Chain<
				T,
				A = Box<T>,
				B = Box<A>,
				C = Unbox<Unbox<B>>,
			> = C;
			type Outer<X> = Chain<X>;

			const bad: Outer<string> = 123;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2a_typebox_default_chain_negative")
	}

	// 2b: Local generic alias with 0 explicit type arguments (`ta_node == nil && provided == 0`)
	// whose defaults reference an outer type parameter — must substitute outer TP without double-applying!
	{
		res := _w7_check(`
			type Wrap<T> = { wrapped: T };
			function outer<O>(x: O): [Wrap<O>, Wrap<O>] {
				type Local<A = O, B = [A, O]> = B;
				type Inst = Local extends [infer P, infer Q] ? [Wrap<P>, Wrap<Q>] : never;
				const v: Inst = [{ wrapped: x }, { wrapped: x }];
				return v;
			}
			const pair: [{ wrapped: number }, { wrapped: number }] = outer(42);
			void pair;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "task2b_zero_arg_local_alias_default_outer_tp")
	}

	// 2c: Direct check that `_drain_pending_deferred_types` isolates and restores `c.active_cond_base`.
	{
		res := _w7_check(`export const x = 1;`)
		defer check_memory_result_destroy(&res)
		c := res.checker
		outer_act := _Cond_Base_Active{
			visited_nodes = _COND_BASE_MAX_VISITED,
		}
		c.active_cond_base = &outer_act
		_drain_pending_deferred_types(c)
		testing.expect(t, c.active_cond_base == &outer_act, "task2c: active_cond_base must be restored after drain")
		c.active_cond_base = nil
	}
}

// =============================================================================
// Task 3: Cross-file nested budget isolation (`Cross_File_Budget_Guard.is_outer`)
// =============================================================================

@(test)
test_w7_task3_cross_file_nested_budget_isolation :: proc(t: ^testing.T) {
	res := _w7_check(`export const ok = 1;`)
	defer check_memory_result_destroy(&res)
	c := res.checker

	cur_f := binder.File_Id(1)
	other_f1 := binder.File_Id(2)
	other_f2 := binder.File_Id(3)
	c.cur_file = cur_f
	c.instantiation_count = 111
	c.file_instantiation_count = 222
	c.file_relation_steps = 333
	c.cross_file_instantiation_count = 500
	c.cross_file_relation_steps = 600
	c.cross_file_budget_depth = 0

	// Outer enter switches to cross-file cumulative counters and resets per-symbol inst count.
	g1 := _enter_cross_file_budget(c, other_f1)
	testing.expect(t, g1.active, "outer guard active")
	testing.expect(t, g1.is_outer, "outer guard is_outer")
	testing.expect_value(t, c.cross_file_budget_depth, 1)
	testing.expect_value(t, c.instantiation_count, 0)
	testing.expect_value(t, c.file_instantiation_count, 500)
	testing.expect_value(t, c.file_relation_steps, 600)

	c.instantiation_count += 40
	c.file_instantiation_count += 40
	c.file_relation_steps += 70

	// Nested enter resets `instantiation_count` while continuously charging file/relation counters!
	g2 := _enter_cross_file_budget(c, other_f2)
	testing.expect(t, g2.active, "nested guard active")
	testing.expect(t, !g2.is_outer, "nested guard must NOT be is_outer")
	testing.expect_value(t, c.cross_file_budget_depth, 2)
	testing.expect_value(t, c.instantiation_count, 0)
	testing.expect_value(t, c.file_instantiation_count, 540)
	testing.expect_value(t, c.file_relation_steps, 670)

	c.instantiation_count += 300_000
	c.file_instantiation_count += 300_000
	c.file_relation_steps += 1_000

	// Nested exit restores outer symbol's `instantiation_count` WITHOUT rolling back cumulative cross-file spend.
	_exit_cross_file_budget(c, g2)
	testing.expect_value(t, c.cross_file_budget_depth, 1)
	testing.expect_value(t, c.instantiation_count, 40)
	testing.expect_value(t, c.file_instantiation_count, 300_540)
	testing.expect_value(t, c.file_relation_steps, 1_670)

	// Outer exit writes cumulative cross-file spend back and restores cur_file's counters.
	_exit_cross_file_budget(c, g1)
	testing.expect_value(t, c.cross_file_budget_depth, 0)
	testing.expect_value(t, c.instantiation_count, 111)
	testing.expect_value(t, c.file_instantiation_count, 222)
	testing.expect_value(t, c.file_relation_steps, 333)
	testing.expect_value(t, c.cross_file_instantiation_count, 300_540)
	testing.expect_value(t, c.cross_file_relation_steps, 1_670)

	// Depth cap (>= 32) returns inactive guard.
	c.cross_file_budget_depth = 32
	g_cap := _enter_cross_file_budget(c, other_f1)
	testing.expect(t, !g_cap.active, "depth >= 32 must return inactive guard")
	c.cross_file_budget_depth = 0

	// Exhausted cross-file budget returns inactive guard.
	c.cross_file_instantiation_count = CROSS_FILE_INSTANTIATION_BUDGET
	g_exhaust := _enter_cross_file_budget(c, other_f1)
	testing.expect(t, !g_exhaust.active, "exhausted budget must return inactive guard")
}

// =============================================================================
// Task 4: Cross-file deferred class inference isolation (`symbols_class.odin`)
// =============================================================================

@(test)
test_w7_task4_cross_file_deferred_class_inference_isolation :: proc(t: ^testing.T) {
	// `dep.ts` has a class with unannotated property initializers, getters, and methods that
	// contain internal errors. Checking `main.ts` alone via `_check_file_raw` (without checking
	// `dep.ts`) must NOT leak `dep.ts`'s errors into `main.ts`'s diagnostic bag, while still
	// inferring the class's member types accurately!
	files := [2]program.Memory_File{
		{
			path = "/app/dep.ts",
			content = `
				declare function takeNum(n: number): number;
				export class Builder {
					count = takeNum("bad_in_dep_only");
					get label() {
						takeNum("bad_in_getter");
						return "ok";
					}
					compute() {
						takeNum("bad_in_method");
						return 123;
					}
				}
			`,
		},
		{
			path = "/app/main.ts",
			content = `
				import { Builder } from "./dep";
				const b = new Builder();
				const c: number = b.count;
				const l: string = b.label;
				const r: number = b.compute();
				void c; void l; void r;
			`,
		},
	}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	prog, _ := program.program_load_memory(files[:], roots[:], cfg, context.allocator)
	testing.expect(t, prog != nil, "program_load_memory")
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator) == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	chk, chk_err := new(Checker, context.allocator)
	testing.expect(t, chk_err == .None && chk != nil, "alloc checker")
	defer {
		checker_destroy(chk)
		free(chk, context.allocator)
	}
	testing.expect(t, checker_init(chk, prog, &bag, context.allocator) == nil, "checker_init")

	main_fid := binder.FILE_ID_NONE
	for meta in prog.files {
		if meta.path == "/app/main.ts" {
			main_fid = meta.file_id
			break
		}
	}
	testing.expect(t, main_fid != binder.FILE_ID_NONE, "found main.ts")
	_check_file_raw(chk, main_fid)
	errs := 0
	for d in bag.items {
		if d.severity == .Error {
			errs += 1
			log.errorf("[task4_cross_file_class_inference_no_leak] unexpected diag code=%d tag=%s", int(d.code), d.tag)
		}
	}
	testing.expect_value(t, errs, 0)

	// Negative check: `main.ts` still observes accurate inferred types from `dep.ts`!
	files_bad := [2]program.Memory_File{
		files[0],
		{
			path = "/app/main.ts",
			content = `
				import { Builder } from "./dep";
				const b = new Builder();
				const wrong: string = b.count;
				void wrong;
			`,
		},
	}
	res_bad := _w7_check_multi(files_bad[:], roots[:])
	defer check_memory_result_destroy(&res_bad)
	_w7_expect_code(t, &res_bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task4_cross_file_inferred_type_still_enforced")
}

// =============================================================================
// Task 5 & Task 6: `active_cond_base` isolation in member resolution & indexed
// access, per-item `_drain_pending_constraint_checks` budget, and re-entrant
// cross-file merged declaration guard
// =============================================================================

@(test)
test_w7_task5_and_6_members_cond_base_drain_and_merged_decls :: proc(t: ^testing.T) {
	// 5a: `ensure_object_members_resolved` isolates `c.active_cond_base` and restores it.
	{
		res := _w7_check(`
			interface Box { a: number; }
			declare const b: Box;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		c := res.checker
		// Create a fresh unresolved object shell and enter `ensure_object_members_resolved`
		// with an exhausted `active_cond_base` installed by an outer caller.
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous})
		testing.expect(t, err == nil && obj_id != ct.TYPE_NONE, "make_object_type")
		outer_act := _Cond_Base_Active{
			visited_nodes = _COND_BASE_MAX_VISITED,
		}
		c.active_cond_base = &outer_act
		ensure_object_members_resolved(c, obj_id)
		testing.expect(t, c.active_cond_base == &outer_act, "5a: active_cond_base restored")
		c.active_cond_base = nil
	}

	// 5b: `_drain_pending_constraint_checks` saves/restores outer `instantiation_count`
	// and resets `instantiation_count = 0` per item while bounded by `FILE_INSTANTIATION_BUDGET`.
	{
		res := _w7_check(`export const x = 1;`)
		defer check_memory_result_destroy(&res)
		c := res.checker
		main_fid := binder.FILE_ID_NONE
		for meta in res.prog.files {
			if meta.path == "/app/main.ts" {
				main_fid = meta.file_id
				break
			}
		}
		testing.expect(t, main_fid != binder.FILE_ID_NONE, "found main.ts")
		c.diags = &res.diags
		c.cur_file = main_fid
		c.instantiation_count = INSTANTIATION_COUNT_BUDGET + 50
		c.file_instantiation_count = 100
		_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
			file_id    = main_fid,
			span       = sp.Span{},
			arg        = ct.TYPE_STRING,
			constraint = ct.TYPE_NUMBER,
		})
		_drain_pending_constraint_checks(c)
		testing.expect_value(t, c.instantiation_count, INSTANTIATION_COUNT_BUDGET + 50)
		// Even though outer `instantiation_count` was exhausted, the per-item reset allowed
		// the constraint check to run and report `T3144 type_arg_constraint`!
		_w7_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT, "5b_drain_constraint_per_item_reset")
	}

	// 5c: Cross-file merged interface declarations referenced during active relater/variance
	// checks must not corrupt relater state or leak errors.
	{
		files := [2]program.Memory_File{
			{
				path = "/app/merged.ts",
				content = `
					export interface Table<T> {
						id: T;
					}
					export interface Table<T> {
						name: string;
					}
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					import type { Table } from "./merged";
					declare const t: Table<number>;
					const check: Table<number | string> = t;
					const id: number = t.id;
					const name: string = t.name;
					void check; void id; void name;
				`,
			},
		}
		roots := [1]string{"/app/main.ts"}
		res := _w7_check_multi(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "5c_cross_file_merged_decl_clean")
	}

	// 6: Indexed access validation (`T[K]`) with conditional base constraint (xstate/createActor.ts pattern)
	// resolves accurately and still rejects invalid index keys.
	{
		res := _w7_check(`
			type ExtractSnapshot<T> = T extends { snapshot: infer S } ? S : never;
			interface ActorLike<TSnapshot extends { value: string; context: unknown }> {
				snapshot: TSnapshot;
				getValue: () => TSnapshot["value"];
			}
			type SnapVal<T extends ActorLike<{ value: string; context: unknown }>> =
				ExtractSnapshot<T>["value"];
			declare const v: SnapVal<ActorLike<{ value: "running"; context: number }>>;
			const ok: "running" = v;
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_ok(t, &res, "task6_indexed_access_cond_base_positive")
	}
	{
		res := _w7_check(`
			type BadIndex<T extends { value: string }> = T["missing"];
			type R = BadIndex<{ value: "a" }>;
			declare const r: R;
			void r;
		`)
		defer check_memory_result_destroy(&res)
		_w7_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "task6_indexed_access_negative")
	}
}

// =============================================================================
// Task 7: Unmaterialized `.Instantiated` object in `could_contain_type_variables`
// =============================================================================

@(test)
test_w7_task7_unmaterialized_instantiated_object_type_vars :: proc(t: ^testing.T) {
	res := _w7_check(`export const ok = 1;`)
	defer check_memory_result_destroy(&res)
	c := res.checker

	tp_t, err_t := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
	tp_u, err_u := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "U"))
	testing.expect(t, err_t == nil && err_u == nil, "make type params")

	// Build resolved generic template object `{ a: T; b: number }`.
	tpl_obj, err_tpl := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect(t, err_tpl == nil, "make template object")
	mark := member_builder_push(c)
	member_builder_add_prop(c, mark, ct.Prop_Info{name = intern_str(c, "a"), type_id = tp_t})
	member_builder_add_prop(c, mark, ct.Prop_Info{name = intern_str(c, "b"), type_id = ct.TYPE_NUMBER})
	member_builder_freeze(c, tpl_obj, mark)
	member_builder_pop(c, mark)

	// 7a: Lazy unmaterialized `.Instantiated` object (`Members_Resolved` NOT set) with concrete mapper `{ T -> string }`:
	// Must return `false` AND cache `.Contains_Type_Variables_Computed` without materializing!
	m_concrete, err_mc := ct.make_simple_mapper(&c.store, tp_t, ct.TYPE_STRING)
	testing.expect(t, err_mc == nil && m_concrete != ct.MAPPER_ID_NONE, "make concrete mapper")
	inst_concrete, err_ic := ct.make_object_type(&c.store, {.Anonymous, .Instantiated})
	testing.expect(t, err_ic == nil, "make inst_concrete")
	if od := ct.store_object(&c.store, inst_concrete); od != nil {
		od.target = tpl_obj
		od.mapper = m_concrete
	}

	testing.expect(t, !could_contain_type_variables(c, inst_concrete),
		"7a: concrete instantiated object must NOT contain type variables")
	h_conc := ct.store_header(&c.store, inst_concrete)
	testing.expect(t, h_conc != nil && (.Members_Resolved not_in h_conc.object_flags),
		"7a: must remain unmaterialized")
	testing.expect(t, h_conc != nil && (.Contains_Type_Variables_Computed in h_conc.object_flags) &&
		(.Contains_Type_Variables not_in h_conc.object_flags),
		"7a: must cache Contains_Type_Variables_Computed = false")

	// 7b: Lazy `.Instantiated` object with free type-var mapper `{ T -> U }`:
	// Must return `true`!
	m_generic, err_mg := ct.make_simple_mapper(&c.store, tp_t, tp_u)
	testing.expect(t, err_mg == nil && m_generic != ct.MAPPER_ID_NONE, "make generic mapper")
	inst_generic, err_ig := ct.make_object_type(&c.store, {.Anonymous, .Instantiated})
	testing.expect(t, err_ig == nil, "make inst_generic")
	if od := ct.store_object(&c.store, inst_generic); od != nil {
		od.target = tpl_obj
		od.mapper = m_generic
	}
	testing.expect(t, could_contain_type_variables(c, inst_generic),
		"7b: instantiated object with free TP in mapper must return true")

	// 7c: Template `{ a: T; c: U }` instantiated with `{ T -> string }` still leaves `U` free -> must return `true`!
	tpl_two, err_t2 := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect(t, err_t2 == nil, "make tpl_two")
	mark2 := member_builder_push(c)
	member_builder_add_prop(c, mark2, ct.Prop_Info{name = intern_str(c, "a"), type_id = tp_t})
	member_builder_add_prop(c, mark2, ct.Prop_Info{name = intern_str(c, "c"), type_id = tp_u})
	member_builder_freeze(c, tpl_two, mark2)
	member_builder_pop(c, mark2)

	inst_partial, err_ip := ct.make_object_type(&c.store, {.Anonymous, .Instantiated})
	testing.expect(t, err_ip == nil, "make inst_partial")
	if od := ct.store_object(&c.store, inst_partial); od != nil {
		od.target = tpl_two
		od.mapper = m_concrete
	}
	testing.expect(t, could_contain_type_variables(c, inst_partial),
		"7c: instantiated object with unmapped outer free TP in target must return true")
}

// =============================================================================
// Task 8: `_context_prefers_literal` silences `c.diags` & restores `instantiation_limit_hits`
// =============================================================================

@(test)
test_w7_task8_context_prefers_literal_silences_diags_and_limit_hits :: proc(t: ^testing.T) {
	// Finite conditional contextual type preserves literal type without errors.
	res := _w7_check(`
		type PreferCond<T> = T extends "ready" | "idle" ? T : string;
		declare function setup<T extends string>(x: PreferCond<T>): T;
		const r: "ready" = setup("ready");
		void r;
	`)
	defer check_memory_result_destroy(&res)
	_w7_expect_ok(t, &res, "task8_cond_literal_positive")

	// Direct regression check: when `_context_prefers_literal` triggers an instantiation-depth
	// limit inside `get_conditional_true_type` (simulated via `instantiation_depth = 60` +
	// deferred conditional with a non-trivial mapper), depth-0 entry MUST silence `c.diags`
	// and restore BOTH `c.diags` AND `c.instantiation_limit_hits`!
	c := res.checker
	main_fid := binder.FILE_ID_NONE
	for meta in res.prog.files {
		if meta.path == "/app/main.ts" {
			main_fid = meta.file_id
			break
		}
	}
	testing.expect(t, main_fid != binder.FILE_ID_NONE, "found main.ts")
	prev_diags := &res.diags
	c.diags = prev_diags
	c.cur_file = main_fid
	c.active_check_site_file = main_fid
	diags_before := len(res.diags.items)
	hits_before := c.instantiation_limit_hits

	tp_x, err_x := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "X"))
	testing.expect(t, err_x == nil, "make tp_x")
	m_x, err_m := ct.make_simple_mapper(&c.store, tp_x, ct.TYPE_STRING)
	testing.expect(t, err_m == nil, "make mapper")
	cond_id, err_c := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		check_type   = tp_x,
		extends_type = ct.TYPE_STRING,
		true_type    = tp_x,
		false_type   = ct.TYPE_NUMBER,
		mapper       = m_x,
	})
	testing.expect(t, err_c == nil, "make cond_id")

	saved_depth := c.instantiation_depth
	c.instantiation_depth = 60
	_ = _context_prefers_literal(c, cond_id, 0)
	c.instantiation_depth = saved_depth

	testing.expect(t, c.diags == prev_diags, "task8: c.diags restored")
	testing.expect_value(t, c.instantiation_limit_hits, hits_before)
	testing.expect_value(t, len(res.diags.items), diags_before)
}
