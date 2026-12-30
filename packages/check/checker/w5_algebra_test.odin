#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_w5a_strict_cfg :: proc() -> program.Load_Config {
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
_w5a_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w5a_strict_cfg(), context.allocator)
}

@(private = "file")
_w5a_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w5a_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w5a_lookup_global_type :: proc(c: ^Checker, name: string) -> ct.Type_Id {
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
// 1. Cluster X-A: Definite-false distributive conditional on `.Intersection` of
//    non-callable `.Object`s (`xstate` `StepActorLogic`)
// =============================================================================

@(test)
test_w5_definite_false_distributive_object_intersection :: proc(t: ^testing.T) {
	// Positive (both non-`infer` and `infer` distributive conditionals):
	// `StepActorLogic<S, E> = Omit<ActorLogic<S, E>, 'transition'> & { id?: string; transition: ... }`
	// has 0 call signatures and 0 construct signatures across all constituents -> resolves early to false!
	{
		res := _w5a_check(`
			interface ActorLogic<S, E> {
				transition: (state: S, event: E) => S;
				getInitialSnapshot: () => S;
			}
			type StepActorLogic<S, E> = Omit<ActorLogic<S, E>, "transition"> & {
				id?: string;
				transition: (state: S, event: E) => S;
			};

			type IsFn<T> = T extends (...args: any[]) => any ? "fn" : "obj";
			type IsCtor<T> = T extends new (...args: any[]) => any ? "ctor" : "obj";
			type UnwrapFn<T> = T extends (...args: any[]) => infer R ? R : T;

			function f<S, E>(
				a: IsFn<StepActorLogic<S, E>>,
				b: IsCtor<StepActorLogic<S, E>>,
				c: UnwrapFn<StepActorLogic<S, E>>,
			) {
				const okA: "obj" = a;
				const okB: "obj" = b;
				const okC: StepActorLogic<S, E> = c;
				void okA; void okB; void okC;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_w5a_expect_ok(t, &res, "intersection_non_callable_definite_false_positive")
	}

	// Soundness guard: if ANY constituent IS callable, it MUST NOT take the false branch!
	// And negative check: `IsFn<StepActorLogic<S, E>>` is strictly `"obj"`, NOT assignable to `"fn"`.
	{
		res := _w5a_check(`
			interface ActorLogic<S, E> {
				transition: (state: S, event: E) => S;
				getInitialSnapshot: () => S;
			}
			type StepActorLogic<S, E> = Omit<ActorLogic<S, E>, "transition"> & {
				id?: string;
				transition: (state: S, event: E) => S;
			};
			interface CallableLogic<S> {
				(s: S): S;
				kind: string;
			}
			type IsFn<T> = T extends (...args: any[]) => any ? "fn" : "obj";

			function g<S, E>(
				badObj: IsFn<StepActorLogic<S, E>>,
				goodFn: IsFn<CallableLogic<S> & { id: string }>,
			) {
				const err1: "fn" = badObj;
				const okFn: "fn" = goodFn;
				void err1; void okFn;
			}
			void g;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// 2. Cluster X-D part 1: Distributive conditional constraint preserves `never`
//    when `base_check` is assignable to `inst_ext` (`xstate` `Exclude<R, E['type']>`)
// =============================================================================

@(test)
test_w5_distributive_conditional_constraint_preserves_sound_never :: proc(t: ^testing.T) {
	// Positive: `R extends E['type']` => `Exclude<R, E['type']>` has base constraint `never`!
	{
		res := _w5a_check(`
			type EventObj = { type: string };
			function handleExcluded<E extends EventObj, R extends E["type"]>(
				x: Exclude<R, E["type"]>,
			): never {
				return x;
			}
			function handleLiteralExcluded<T extends "a" | "b">(
				x: Exclude<T, "a" | "b">,
			): never {
				return x;
			}
			void handleExcluded; void handleLiteralExcluded;
		`)
		defer check_memory_result_destroy(&res)
		_w5a_expect_ok(t, &res, "exclude_base_check_assignable_to_ext_preserves_never")
	}

	// Soundness guard (negative):
	// 1. When `base_check` is NOT assignable to `inst_ext`, false-branch-only `never` MUST still be
	//    rejected so the constraint stays `string` (NOT `never`).
	// 2. When `R extends any`, `Exclude<R, string>` MUST NOT collapse to `never`!
	{
		res := _w5a_check(`
			type OnlyWithB<T> = T extends { a: number; b: string } ? string : never;
			function f<T extends { a: number }>(x: OnlyWithB<T>) {
				const ok: string = x;
				const bad: number = x;
				void ok; void bad;
			}
			function g<R extends any>(x: Exclude<R, string>): never {
				return x;
			}
			void f; void g;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
	}
}

// =============================================================================
// 3. `remeda/src/omit.ts:70`: Genuine unresolved `TYPE_ERROR` short-circuits
//    distributive conditional base constraint to `TYPE_ERROR` without recursing
// =============================================================================

@(test)
test_w5_distributive_conditional_error_short_circuits_to_error :: proc(t: ^testing.T) {
	res := _w5a_check(`
		type RecDist<T> = T extends string ? RecDist<[T]> : T;
		type Sample<U extends MissingBase> = RecDist<U>;
		function useSample<U extends MissingBase>(x: Sample<U>): number {
			return x;
		}
		void useSample;
	`)
	defer check_memory_result_destroy(&res)
	testing.expect(t, _w5a_count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME) >= 1, "expected missing base diagnostic")
	// Genuine `TYPE_ERROR` base constraint must not produce cascading TS2322 or TS2589 errors!
	testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 0)
	testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), 0)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}
	sample_t := _w5a_lookup_global_type(c, "Sample")
	testing.expect_value(t, ct.store_kind(&c.store, sample_t), ct.Type_Kind.Conditional)

	// Direct constraint query returns `TYPE_ERROR` (not `TYPE_UNKNOWN` and not recursing as `any`).
	dist_c := get_constraint_of_distributive_conditional_type(c, sample_t)
	testing.expect_value(t, dist_c, ct.TYPE_ERROR)
	base_c := get_conditional_base_constraint(c, sample_t)
	testing.expect_value(t, base_c, ct.TYPE_ERROR)

	// Under OOM / abort flags, `TYPE_ERROR` MUST still return `TYPE_NONE` (not mask abort).
	c.oom = true
	dist_oom := get_constraint_of_distributive_conditional_type(c, sample_t)
	c.oom = false
	testing.expect_value(t, dist_oom, ct.TYPE_NONE)
}

// =============================================================================
// 4. `tanstack-table`: `Partial<UnionOfInstantiableIntersections>` resolves
//    properties via Case A P7 (not deferred `.Indexed_Access`)
// =============================================================================

@(test)
test_w5_partial_union_of_instantiable_intersections :: proc(t: ^testing.T) {
	// Positive: `Partial<ColDef<F, D, any>>` distributes over `.Union` of instantiable
	// `.Intersection`s (`ColBase<F, D, V> & U_i` where `ColBase` contains conditional `FeatureExt<F>`).
	// Property lookup on `.header`, `.footer`, `.id` resolves concrete optional property types!
	{
		res := _w5a_check(`
			interface FeatureFlags {
				sorting?: boolean;
				filtering?: boolean;
			}
			interface CoreColBase<F extends FeatureFlags, D, V> {
				id?: string;
				header?: string | ((info: D) => V);
				footer?: string;
				meta?: Record<string, unknown>;
			}
			type FeatureExt<F extends FeatureFlags> = F extends { sorting: true }
				? { enableSorting?: boolean }
				: {};
			type ColBase<F extends FeatureFlags, D, V> = CoreColBase<F, D, V> & FeatureExt<F>;
			type DisplayCol<F extends FeatureFlags, D, V> = ColBase<F, D, V> & { id: string };
			type GroupCol<F extends FeatureFlags, D, V> = ColBase<F, D, V> & { columns?: ColDef<F, D, V>[] };
			type AccessorKeyCol<F extends FeatureFlags, D, V> = ColBase<F, D, V> & { accessorKey: keyof D };
			type ColDef<F extends FeatureFlags, D, V> =
				| DisplayCol<F, D, V>
				| GroupCol<F, D, V>
				| AccessorKeyCol<F, D, V>;

			function readDefaultCol<F extends FeatureFlags, D>(
				defCol: Partial<ColDef<F, D, any>>,
			) {
				const h: string | ((info: D) => any) | undefined = defCol.header;
				const f: string | undefined = defCol.footer;
				const id: string | undefined = defCol.id;
				void h; void f; void id;
			}
			void readDefaultCol;
		`)
		defer check_memory_result_destroy(&res)
		_w5a_expect_ok(t, &res, "partial_union_of_instantiable_intersections_positive")
	}

	// Negative: resolved property types are exact (NOT `any` and still optional under `Partial`).
	{
		res := _w5a_check(`
			interface FeatureFlags {
				sorting?: boolean;
			}
			interface CoreColBase<F extends FeatureFlags, D> {
				id?: string;
				footer?: string;
				rowData?: D;
			}
			type FeatureExt<F extends FeatureFlags> = F extends { sorting: true }
				? { enableSorting?: boolean }
				: {};
			type ColBase<F extends FeatureFlags, D> = CoreColBase<F, D> & FeatureExt<F>;
			type ColDef<F extends FeatureFlags, D> =
				| (ColBase<F, D> & { id: string })
				| (ColBase<F, D> & { accessorKey: keyof D });

			function badReads<F extends FeatureFlags, D>(
				defCol: Partial<ColDef<F, D>>,
			) {
				const badType: number = defCol.footer;
				const missingUndef: string = defCol.footer;
				const missingProp = defCol.nonExistentProp;
				void badType; void missingUndef; void missingProp;
			}
			void badReads;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
		testing.expect_value(t, _w5a_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}
}
