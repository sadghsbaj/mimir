#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_w6_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	cfg := program.default_load_config()
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w6_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
_w6_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string) {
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
// Task 1: jotai identity-TP signature alignment, lexical TP shadowing, and
//         unresolved `could_contain_type_variables` cache guard
// =============================================================================

@(test)
test_w6_task1_jotai_sig_identity_and_lexical_shadowing :: proc(t: ^testing.T) {
	// 1a + 1b: Mutually recursive `Atom` / `WritableAtom` / `Getter` / `Setter` pattern from `jotai`:
	// Calling `set(writableAtom, ...)` matches `s_orig_tps == t_orig_tps` (`Setter`'s own TPs)
	// while those exact `Type_Id`s are also outer inference targets in `state.infos`.
	// Identity alignment must NOT erase `Value` to `unknown`, and nested `t_orig_tps` must
	// lexically shadow outer `state.infos` so local params never poison outer candidates.
	{
		res := _w6_check(`
			type Getter = <Value>(atom: Atom<Value>) => Value;
			type Setter = <Value, Args extends unknown[], Result>(
				atom: WritableAtom<Value, Args, Result>,
				...args: Args
			) => Result;
			interface Atom<Value> {
				read: (get: Getter) => Value;
			}
			interface WritableAtom<Value, Args extends unknown[], Result> extends Atom<Value> {
				write: (get: Getter, set: Setter, ...args: Args) => Result;
			}

			declare const countAtom: WritableAtom<number, [next: number], boolean>;
			declare const set: Setter;
			const ok: boolean = set(countAtom, 42);

			declare function useAtomValue<Value>(atom: Atom<Value>): Value;
			const count: number = useAtomValue(countAtom);

			declare function deriveAtom<Value, Args extends unknown[], Result>(
				base: WritableAtom<Value, Args, Result>,
			): [Value, Args, Result];
			const tuple: [number, [next: number], boolean] = deriveAtom(countAtom);

			void ok; void count; void tuple;
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task1_jotai_setter_positive")
	}

	// Negative soundness: wrong return type / wrong arg type MUST still be rejected!
	{
		res := _w6_check(`
			type Getter = <Value>(atom: Atom<Value>) => Value;
			type Setter = <Value, Args extends unknown[], Result>(
				atom: WritableAtom<Value, Args, Result>,
				...args: Args
			) => Result;
			interface Atom<Value> {
				read: (get: Getter) => Value;
			}
			interface WritableAtom<Value, Args extends unknown[], Result> extends Atom<Value> {
				write: (get: Getter, set: Setter, ...args: Args) => Result;
			}

			declare const countAtom: WritableAtom<number, [next: number], boolean>;
			declare const set: Setter;
			const bad: string = set(countAtom, 42);
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task1_jotai_setter_negative")
	}

	// 1c: Direct check of `could_contain_type_variables` cache guard:
	// An unresolved signature (`return_type == TYPE_NONE`) returning `true` through a sibling
	// unresolved cycle must NOT poison `.Contains_Type_Variables_Computed` when `saw_unresolved` is set.
	{
		res := _w6_check(`
			interface Node {
				next: Node;
				value: number;
			}
			declare const n: Node;
			void n;
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task1c_cyclic_interface")

		c := res.checker
		// Build a synthetic object with a signature whose return_type is TYPE_NONE (unresolved)
		// and a type-param param so walk sees both `saw_unresolved` and `res == true`.
		tp_id, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
		testing.expect(t, tp_err == nil && tp_id != ct.TYPE_NONE, "make_type_param")
		sig_id, sig_err := ct.store_add_signature(&c.store, ct.Signature{
			return_type = ct.TYPE_NONE,
			params      = []ct.Param_Info{{name = intern_str(c, "x"), type_id = tp_id}},
		})
		testing.expect(t, sig_err == nil && sig_id != ct.SIG_ID_NONE, "make_signature")
		obj_id, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		testing.expect(t, obj_err == nil && obj_id != ct.TYPE_NONE, "make_object_type")
		mark := member_builder_push(c)
		member_builder_add_call_sig(c, mark, sig_id)
		member_builder_freeze(c, obj_id, mark)
		member_builder_pop(c, mark)

		has_tv := could_contain_type_variables(c, obj_id)
		testing.expect(t, has_tv, "expected true while unresolved sig has type param")
		h := ct.store_header(&c.store, obj_id)
		testing.expect(t, h != nil && (.Contains_Type_Variables_Computed not_in h.object_flags),
			"1c: must NOT permanently cache Contains_Type_Variables_Computed when saw_unresolved")
	}
}

// =============================================================================
// Task 2: Object spread materializes concrete-key mapped types with generic
//         value types & preserves generic constituents in `_spread_combine_types`
// =============================================================================

@(test)
test_w6_task2_spread_mapped_and_generic_combine :: proc(t: ^testing.T) {
	// 2a: Concrete-key `Omit<Action<TContext, TEvent>, 'internal'>` whose property values
	// contain type variables MUST materialize in `{ ...a, extra }`!
	{
		res := _w6_check(`
			interface Action<TContext, TEvent> {
				type: string;
				params: TContext;
				event: TEvent;
				internal: number;
			}
			export function cloneAction<TContext, TEvent>(
				a: Omit<Action<TContext, TEvent>, 'internal'>,
				extra: boolean,
			): { type: string; params: TContext; event: TEvent; extra: boolean } {
				return { ...a, extra };
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task2a_spread_omit_with_generic_values")
	}

	// 2b: Union spread followed by object props (`_spread_combine_types`) MUST preserve
	// unmaterialized generic/mapped intersection constituents instead of silently dropping them!
	{
		res := _w6_check(`
			export function mergeUnionSpread<T extends { tag: string }>(
				a: ({ base: number } & T) | { other: string },
				b: { done: boolean },
			): ({ base: number; done: boolean } & T) | { other: string; done: boolean } {
				return { ...a, ...b };
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task2b_spread_combine_preserves_generic_constituents")
	}

	// 2c: Negative soundness: missing/incompatible property after spread MUST still fail!
	{
		res := _w6_check(`
			interface Action<TContext, TEvent> {
				type: string;
				params: TContext;
				event: TEvent;
				internal: number;
			}
			export function badClone<TContext, TEvent>(
				a: Omit<Action<TContext, TEvent>, 'internal'>,
			): { type: string; internal: number } {
				return { ...a };
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task2c_spread_omit_omitted_key_still_missing")
	}
}

// =============================================================================
// Task 3: Conditional -> Mapped base constraint chaining, Mapped base keyof
//         in `_validate_indexed_access_type`, and Substitution `any` narrowing
// =============================================================================

@(test)
test_w6_task3_conditional_mapped_base_constraint_indexed_access :: proc(t: ^testing.T) {
	// 3a: Type parameter `TEvent extends EventOf<TLogic>` where `EventOf<TLogic>` is a conditional
	// yielding a mapped type over an inferred event constrained to `EventObject` chains base
	// constraint through `.Mapped` so `TEvent['type']` is valid!
	{
		res := _w6_check(`
			type EventObject = { type: string };
			type MappedEvent<T extends EventObject> = { [K in keyof T]: T[K] };
			type EventOf<TLogic extends { __ev?: any }> = TLogic extends { __ev?: infer E }
				? E extends EventObject
					? MappedEvent<E>
					: EventObject
				: EventObject;
			export type EventTypeOf<
				TLogic extends { __ev?: any },
				TEvent extends EventOf<TLogic>,
			> = TEvent['type'];
			export function getType<
				TLogic extends { __ev?: any },
				TEvent extends EventOf<TLogic>,
			>(ev: TEvent): EventTypeOf<TLogic, TEvent> {
				return ev.type;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task3a_conditional_mapped_indexed_access_positive")
	}

	// 3b: Negative soundness: invalid key on `TEvent extends EventOf<TLogic>` MUST emit DIAG_T_INVALID_INDEX!
	{
		res := _w6_check(`
			type EventObject = { type: string };
			type MappedEvent<T extends EventObject> = { [K in keyof T]: T[K] };
			type EventOf<TLogic extends { __ev?: any }> = TLogic extends { __ev?: infer E }
				? E extends EventObject
					? MappedEvent<E>
					: EventObject
				: EventObject;
			export type BadKey<
				TLogic extends { __ev?: any },
				TEvent extends EventOf<TLogic>,
			> = TEvent['missing'];
			export function useBad<
				TLogic extends { __ev?: any },
				TEvent extends EventOf<TLogic>,
			>(x: BadKey<TLogic, TEvent>): void {
				void x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "task3b_conditional_mapped_invalid_key_rejected")
	}
}

// =============================================================================
// Task 4: Unified fix for Exclude<RequiredEventTypes<NoInfer<...>>, ...> -> never
//         AND valibot `Omit<TSchema['entries'], TKeys[number]>` rejecting full spread
// =============================================================================

@(test)
test_w6_task4_unified_exclude_strict_subtype :: proc(t: ^testing.T) {
	// 4a (`xstate/{shortestPaths,simplePaths}`):
	// `Exclude<RequiredEventTypes<EventFromLogic<NoInfer<TLogic>>>, EventFromLogic<TLogic>['type']>`
	// gets base constraint `never` via `.Strict_Subtype` even when `base_check` widens to `any`!
	{
		res := _w6_check(`
			type EventObject = { type: string };
			type EventFromLogic<TLogic extends { __ev?: any }> = TLogic extends { __ev?: infer E }
				? E extends EventObject
					? E
					: EventObject
				: EventObject;
			type RequiredEventTypes<TEvent extends EventObject> = TEvent['type'];
			type MissingEvents<TLogic extends { __ev?: any }> = Exclude<
				RequiredEventTypes<EventFromLogic<NoInfer<TLogic>>>,
				EventFromLogic<TLogic>['type']
			>;
			function assertNever(x: never): void { void x; }
			export function checkExcluded<TLogic extends { __ev?: any }>(m: MissingEvents<TLogic>): void {
				assertNever(m);
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_ok(t, &res, "task4a_xstate_exclude_noinfer_becomes_never")
	}

	// 4b (`valibot/omit.ts:478`):
	// `Omit<TSchema['entries'], TKeys[number]>` MUST NOT collapse `Exclude<keyof TSchema['entries'], TKeys[number]>`
	// to `never` (which would turn `Omit<...>` into `{}` and falsely accept `{ ...schema.entries }`)!
	{
		res := _w6_check(`
			interface ObjectSchema<TEntries extends Record<string, any>> {
				entries: TEntries;
			}
			export function badOmit<
				const TSchema extends ObjectSchema<Record<string, any>>,
				const TKeys extends readonly (keyof TSchema['entries'])[],
			>(schema: TSchema, _keys: TKeys): Omit<TSchema['entries'], TKeys[number]> {
				return { ...schema.entries };
			}
		`)
		defer check_memory_result_destroy(&res)
		_w6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "task4b_valibot_omit_rejects_unfiltered_spread")
	}
}

// =============================================================================
// Task 5: Mutually recursive Mapped <-> Conditional cycles caught at depth 2
// =============================================================================

@(test)
test_w6_task5_mutually_recursive_mapped_conditional_no_t3156 :: proc(t: ^testing.T) {
	res := _w6_check(`
		type StepA<T> = {
			[K in keyof T]: StepCond<T[K]>;
		};
		type StepCond<V> = V extends object ? StepB<V> : V;
		type StepB<T> = {
			[K in keyof T]: StepA<T[K]>;
		};

		interface RecursiveNode {
			id: string;
			child: RecursiveNode;
			meta: { nested: RecursiveNode; count: number };
		}

		export type Deep = StepA<RecursiveNode>;
		declare const d: Deep;
		const id: string = d.id;
		const count: number = d.meta.count;
		void id; void count;
	`)
	defer check_memory_result_destroy(&res)
	_w6_expect_ok(t, &res, "task5_mutually_recursive_mapped_conditional")
	testing.expect_value(t, res.checker.mapped_eval_depth, 0)
	for d in res.diags.items {
		testing.expect(t, d.code != diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "must NOT emit T3156 complexity limit")
	}
}

// =============================================================================
// Task 6: `_flatten_boundary_mapper` / `_remap_mapper_targets` depth cap <= 2
// =============================================================================

@(test)
test_w6_task6_flatten_mapper_depth_cap_no_t3156 :: proc(t: ^testing.T) {
	res := _w6_check(`
		type Wrap1<A, B, C, D> = {
			[K in keyof A]: A[K] extends B ? Wrap2<A, B, C, D> : C | D;
		};
		type Wrap2<A, B, C, D> = {
			[K in keyof B]: B[K] extends C ? Wrap3<A, B, C, D> : A | D;
		};
		type Wrap3<A, B, C, D> = {
			[K in keyof C]: C[K] extends D ? { ok: true } : { ok: false };
		};

		type Inst = Wrap1<
			{ a: { x: number }; b: string },
			{ x: { y: string }; z: boolean },
			{ y: number; w: string },
			string
		>;
		declare const inst: Inst;
		export const ok = inst;
	`)
	defer check_memory_result_destroy(&res)
	_w6_expect_ok(t, &res, "task6_flatten_mapper_depth_cap")
	testing.expect_value(t, res.checker.flatten_mapper_depth, 0)
	for d in res.diags.items {
		testing.expect(t, d.code != diag.DIAG_T_TYPE_COMPLEXITY_LIMIT, "must NOT emit T3156 complexity limit")
	}
}
