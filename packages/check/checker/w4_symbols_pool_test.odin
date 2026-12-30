#+vet explicit-allocators
package checker

import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

@(private = "file")
_w4_strict_cfg :: proc() -> program.Load_Config {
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
_w4_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w4_strict_cfg(), context.allocator)
}

@(private = "file")
_w4_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w4_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			if d.severity == .Error {
				testing.expectf(
					t,
					false,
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

// =============================================================================
// 1. O(F + D) Program `@ts-ignore` / `@ts-expect-error` Filtering
// =============================================================================

@(test)
test_w4_program_ts_ignore_filtering_o_d_lookup :: proc(t: ^testing.T) {
	// Multi-file program with suppressed and unsuppressed unresolved imports across files,
	// including multiple diagnostics in both clean and directive-bearing files.
	N :: 32
	owned_paths := make([]string, N, context.allocator)
	owned_srcs := make([]string, N, context.allocator)
	mem_files := make([]program.Memory_File, N, context.allocator)
	roots := make([]string, N, context.allocator)
	defer {
		for s in owned_paths { delete(s, context.allocator) }
		for s in owned_srcs { delete(s, context.allocator) }
		delete(owned_paths, context.allocator)
		delete(owned_srcs, context.allocator)
		delete(mem_files, context.allocator)
		delete(roots, context.allocator)
	}

	for i in 0 ..< N {
		owned_paths[i] = fmt.aprintf("/app/f_%d.ts", i, allocator = context.allocator)
		switch i {
		case 0:
			// Two suppressed imports + one unsuppressed import in the same file.
			owned_srcs[i] = strings.clone(
				`// @ts-ignore
import { a } from "./missing_suppressed_1";
// @ts-expect-error intentional missing module
import { b } from "./missing_suppressed_2";
import { c } from "./missing_unsuppressed_0";
export const x = [a, b, c];
`,
				context.allocator,
			)
		case 1:
			// Two unsuppressed imports in a file with NO suppression directive (tests negative caching).
			owned_srcs[i] = strings.clone(
				`import { u1 } from "./missing_unsuppressed_1a";
import { u2 } from "./missing_unsuppressed_1b";
export const y = [u1, u2];
`,
				context.allocator,
			)
		case:
			owned_srcs[i] = fmt.aprintf("export const v%d: number = %d;\n", i, i, allocator = context.allocator)
		}
		mem_files[i] = program.Memory_File{path = owned_paths[i], content = owned_srcs[i]}
		roots[i] = owned_paths[i]
	}

	prog, _ := program.program_load_memory(mem_files, roots, _w4_strict_cfg(), context.allocator)
	testing.expect(t, prog != nil, "program should load")
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	// Exactly 3 unsuppressed unresolved-module diagnostics remain (1 in f_0.ts, 2 in f_1.ts),
	// and 2 diagnostics were recorded in `prog.suppressed_diags`.
	testing.expect_value(t, len(prog.diags.items), 3)
	testing.expect_value(t, len(prog.suppressed_diags), 2)
}

// =============================================================================
// 2. Large Flat Repo (`>= 512` Files) Logical-Core Auto-Scaling
// =============================================================================

@(test)
test_w4_pool_large_flat_repo_logical_scaling :: proc(t: ^testing.T) {
	// Below 512 files on 6C/12T: keep physical-core cap (6) for lean RSS and zero SMT contention.
	testing.expect_value(t, pool_auto_worker_count(6, 134, 240_000.0, 16, 12), 6)
	testing.expect_value(t, pool_auto_worker_count(6, 306, 520_000.0, 120, 12), 6)
	testing.expect_value(t, pool_auto_worker_count(6, 511, 400_000.0, 0, 12), 6)
	testing.expect_value(t, pool_auto_worker_count(6, 200, 380_000.0, 1, 12), 4)

	// At and above 512 files on 6C/12T: scale up to `min(logical_cores, AUTO_SCALE_MAX_WORKERS)` = 8.
	testing.expect_value(t, pool_auto_worker_count(6, 512, 400_000.0, 0, 12), 8)
	testing.expect_value(t, pool_auto_worker_count(6, 1404, 800_000.0, 2, 12), 8)

	// Respect smaller logical core counts and upper cap (`AUTO_SCALE_MAX_WORKERS = 8`).
	testing.expect_value(t, pool_auto_worker_count(4, 1404, 800_000.0, 2, 4), 4)
	testing.expect_value(t, pool_auto_worker_count(4, 1404, 800_000.0, 2, 8), 8)
	testing.expect_value(t, pool_auto_worker_count(8, 1404, 800_000.0, 2, 16), 8)

	// Default 4-arg calls (logical_cores = 0) remain strictly capped by `cores`.
	testing.expect_value(t, pool_auto_worker_count(6, 1404, 800_000.0, 2), 6)
}

// =============================================================================
// 3. No Duplicate T3137 on Self-Referencing Variable Initializer
// =============================================================================

@(test)
test_w4_self_referencing_var_init_no_duplicate_t3137 :: proc(t: ^testing.T) {
	// `promiseDebounce` pattern: `return promise;` inside `new Promise(...)` triggers lazy
	// `_resolve_variable_symbol_type(promise)` while `_check_variable_declaration` is already
	// checking `d.init`. Missing property access inside `d.init` MUST emit T3137 exactly ONCE!
	res := _w4_check(`
		interface Box { a: number; }
		interface MiniPromise<T> {
			then(cb: (v: T) => void): MiniPromise<T>;
		}
		declare const MiniPromise: {
			new <T>(executor: (resolve: (value: T) => void) => void): MiniPromise<T>;
		};
		function debounce(box: Box) {
			const promise = new MiniPromise<number>(resolve => {
				const bad = box.nonExistentProp;
				resolve(bad);
				void promise;
			});
			return promise;
		}
		void debounce;
	`)
	defer check_memory_result_destroy(&res)

	testing.expect_value(t, _w4_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
}

// =============================================================================
// 4. Deep Chained Boundary Mapper Flattening Cap (No `14^k` T3156 Explosion)
// =============================================================================

@(test)
test_w4_deep_boundary_mapper_no_t3156_explosion :: proc(t: ^testing.T) {
	// 14-parameter nested conditional/mapped state-machine hierarchy:
	// must resolve cleanly with 0 `DIAG_T_TYPE_COMPLEXITY_LIMIT` errors and balanced depth counter.
	res := _w4_check(`
		type Inner<A, B, C, D, E, F, G, H, I, J, K, L, M, N> =
			A extends string
				? { a: A; b: B; c: C; d: D; e: E; f: F; g: G; h: H; i: I; j: J; k: K; l: L; m: M; n: N }
				: { fallback: N };

		type Layer1<A, B, C, D, E, F, G, H, I, J, K, L, M, N> =
			B extends number
				? Inner<A, B, C, D, E, F, G, H, I, J, K, L, M, N>
				: Inner<A, number, C, D, E, F, G, H, I, J, K, L, M, N>;

		type Layer2<A, B, C, D, E, F, G, H, I, J, K, L, M, N> =
			C extends boolean
				? Layer1<A, B, C, D, E, F, G, H, I, J, K, L, M, N>
				: Layer1<A, B, boolean, D, E, F, G, H, I, J, K, L, M, N>;

		type Layer3<A, B, C, D, E, F, G, H, I, J, K, L, M, N> =
			D extends object
				? { [P in keyof Layer2<A, B, C, D, E, F, G, H, I, J, K, L, M, N>]: Layer2<A, B, C, D, E, F, G, H, I, J, K, L, M, N>[P] }
				: Layer2<A, B, C, { ok: true }, E, F, G, H, I, J, K, L, M, N>;

		interface Machine<A, B, C, D, E, F, G, H, I, J, K, L, M, N> {
			state: Layer3<A, B, C, D, E, F, G, H, I, J, K, L, M, N>;
			provide<A2 extends A = A>(next: A2): Machine<A2, B, C, D, E, F, G, H, I, J, K, L, M, N>;
		}

		declare const m: Machine<"idle", 1, true, { ok: true }, 5, 6, 7, 8, 9, 10, 11, 12, 13, "end">;
		const m2 = m.provide("idle");
		const aVal: "idle" = m2.state.a;
		const nVal: "end" = m2.state.n;
		void aVal;
		void nVal;
	`)
	defer check_memory_result_destroy(&res)

	_w4_expect_ok(t, &res, "deep_14_param_machine")
	testing.expect_value(t, _w4_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), 0)
	if res.checker != nil {
		testing.expect_value(t, res.checker.flatten_mapper_depth, 0)
	}
}

// =============================================================================
// 5. Per-Type Pending Deferred Guard in `_validate_indexed_access_type`
// =============================================================================

@(test)
test_w4_indexed_access_validation_per_type_pending_guard :: proc(t: ^testing.T) {
	// End-to-end `zustand/devtools.ts:154` pattern: resolving an outer generic alias (`MyReturnType`)
	// defers a function constraint into `c.pending_deferred_types` while evaluating a concrete
	// indexed access (`MyWindow['__REDUX_DEVTOOLS_EXTENSION__']`). MUST still emit T3137!
	{
		e2e := _w4_check(`
			type MyReturnType<T extends (...args: any) => any> =
				T extends (...args: any) => infer R ? R : any;
			interface MyWindow {
				document: object;
			}
			type DevtoolsConn = MyReturnType<() => MyWindow['__REDUX_DEVTOOLS_EXTENSION__']>;
			declare const conn: DevtoolsConn;
			void conn;
		`)
		defer check_memory_result_destroy(&e2e)
		testing.expect_value(t, _w4_count_code(&e2e, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}

	// Unit-level verification: concrete resolved object (`win_obj`) MUST emit T3137 for missing
	// literal key even while an unrelated entry sits in `c.pending_deferred_types`, whereas an
	// object that IS itself pending (or an intersection containing a pending object) MUST NOT
	// emit a false T3137!
	res := _w4_check(`
		interface MyWindow {
			document: object;
		}
		declare let w: MyWindow;
		void w;
	`)
	defer check_memory_result_destroy(&res)
	_w4_expect_ok(t, &res, "setup_window")

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Build a resolved concrete object `{ document: number }` and an unrelated pending deferred object.
	win_obj, err1 := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, err1, nil)
	_ = ct.object_add_prop(&c.store, win_obj, ct.Prop_Info{name = intern_str(c, "document"), type_id = ct.TYPE_NUMBER})

	unrelated_pending, err2 := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, err2, nil)

	// Warm up lazy global `Object` members so lib materialization does not drain synthetic test entries.
	_, _ = get_property_of_type(c, win_obj, intern_str(c, "toString"))

	// Maintain the real invariant (`c.resolving_type_alias_depth > 0`) while `pending_deferred_types`
	// is populated so unrelated lookups inside `_validate_indexed_access_type` don't drain it early.
	c.resolving_type_alias_depth += 1
	defer c.resolving_type_alias_depth -= 1
	_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{type_id = unrelated_pending, kind = .Type_Literal})
	defer _ = pop(&c.pending_deferred_types)

	missing_key, k_err := ct.make_string_literal(&c.store, intern_str(c, "__REDUX_DEVTOOLS_EXTENSION__"), `"__REDUX_DEVTOOLS_EXTENSION__"`)
	testing.expect_value(t, k_err, nil)

	// 1. Concrete `win_obj` is NOT in `pending_deferred_types` -> MUST fail validation and emit T3137!
	test_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&test_bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	defer diag.bag_destroy(&test_bag)

	saved_diags := c.diags
	c.diags = &test_bag
	defer c.diags = saved_diags

	testing.expect_value(t, len(c.pending_deferred_types), 1)
	ok_win := _validate_indexed_access_type(c, c.cur_file, sp.Span{start = 1, end = 2}, win_obj, missing_key)
	testing.expect(t, !ok_win, "missing key on concrete resolved object must fail validation despite unrelated pending_deferred_types")
	testing.expect_value(t, len(test_bag.items), 1)
	if len(test_bag.items) > 0 {
		testing.expect_value(t, test_bag.items[0].code, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 2. Pending object ITSELF (`unrelated_pending`) MUST be skipped (returns true, emits 0 diags).
	diag.bag_rewind(&test_bag, 0)
	testing.expect_value(t, len(c.pending_deferred_types), 1)
	ok_self := _validate_indexed_access_type(c, c.cur_file, sp.Span{start = 1, end = 2}, unrelated_pending, missing_key)
	testing.expect(t, ok_self, "pending deferred object itself must skip concrete property_not_exist check")
	testing.expect_value(t, len(test_bag.items), 0)

	// 3. Intersection containing `unrelated_pending` MUST also be skipped (returns true, emits 0 diags).
	inter_elems := [2]ct.Type_Id{win_obj, unrelated_pending}
	inter_t, i_err := ct.make_intersection(&c.store, inter_elems[:])
	testing.expect_value(t, i_err, nil)
	testing.expect_value(t, len(c.pending_deferred_types), 1)
	ok_inter := _validate_indexed_access_type(c, c.cur_file, sp.Span{start = 1, end = 2}, inter_t, missing_key)
	testing.expect(t, ok_inter, "intersection containing a pending deferred constituent must skip check")
	testing.expect_value(t, len(test_bag.items), 0)
}

// =============================================================================
// 6. Conditional Branch Tuple Rest Element (`remeda/times.ts:27` TS2589 + Span)
// =============================================================================

@(test)
test_w4_branch_tuple_rest_ts2589_and_valid_recursive_tuples :: proc(t: ^testing.T) {
	// 6A. `TimesArray` declaration WITHOUT any external instantiation site MUST detect
	// infinite recursion in `[...TimesArray<T, MAX_LITERAL_SIZE, Iteration>, ...T[]]`
	// and anchor the TS2589 diagnostic to a non-empty span inside the branch!
	{
		res := _w4_check(`
			type MAX_LITERAL_SIZE = 46;
			type AnyPred<A, B> = any;
			type TimesArray<
				T,
				N extends number,
				Iteration extends readonly unknown[] = [],
			> = number extends N
				? T[]
				: AnyPred<N, MAX_LITERAL_SIZE> extends true
					? [...TimesArray<T, MAX_LITERAL_SIZE, Iteration>, ...T[]]
					: N extends Iteration["length"]
						? []
						: [T, ...TimesArray<T, N, [unknown, ...Iteration]>];
		`)
		defer check_memory_result_destroy(&res)

		testing.expect_value(t, _w4_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), 1)
		found_non_empty_span := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT && d.span != sp.SPAN_EMPTY {
				found_non_empty_span = true
			}
		}
		testing.expect(t, found_non_empty_span, "TS2589 in branch tuple rest element must carry active_check_site_span")
	}

	// 6B. Valid recursive tuples inside conditional branches (including nested `...infer R`)
	// MUST produce 0 errors and zero false TS2589!
	{
		res := _w4_check(
			"type Reverse<T extends readonly unknown[]> =\n" +
			"	T extends readonly [infer H, ...infer R]\n" +
			"		? [...Reverse<R>, H]\n" +
			"		: [];\n" +
			"type FlattenOnce<T extends readonly unknown[]> =\n" +
			"	T extends readonly [infer H, ...infer R]\n" +
			"		? H extends readonly unknown[]\n" +
			"			? [...H, ...FlattenOnce<R>]\n" +
			"			: [H, ...FlattenOnce<R>]\n" +
			"		: [];\n" +
			"type Split<S extends string, D extends string> =\n" +
			"	S extends `${infer H}${D}${infer Tail}`\n" +
			"		? [H, ...Split<Tail, D>]\n" +
			"		: [S];\n" +
			"type R1 = Reverse<[1, 2, 3]>;\n" +
			"const r1: R1 = [3, 2, 1];\n" +
			"const s1: Split<\"a.b.c\", \".\"> = [\"a\", \"b\", \"c\"];\n" +
			"void r1;\n" +
			"void s1;\n",
		)
		defer check_memory_result_destroy(&res)
		_w4_expect_ok(t, &res, "valid_recursive_tuples_in_cond_branches")
	}

	// 6C. Constraint error on a branch tuple rest element MUST NOT be duplicated!
	{
		res := _w4_check(`
			type NeedStr<S extends string> = S[];
			type BadBranch<T> = T extends true ? [...NeedStr<number>] : [];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w4_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
		testing.expect_value(t, _w4_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), 0)
	}
}
