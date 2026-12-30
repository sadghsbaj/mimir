#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

@(private = "file")
_w5_strict_cfg :: proc() -> program.Load_Config {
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
_w5_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w5_strict_cfg(), context.allocator)
}

@(private = "file")
_w5_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w5_has_tag :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code, tag: string) -> bool {
	for d in res.diags.items {
		if d.code == code && d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_w5_lookup_val_type :: proc(t: ^testing.T, c: ^Checker, name: string) -> ct.Type_Id {
	atom, a_ok := lookup_pb_atom(c, name)
	testing.expectf(t, a_ok, "expected atom for %q", name)
	if !a_ok {
		return ct.TYPE_NONE
	}
	sym_id := binder.resolve_name(c.pb, 0, 0, atom, binder.SYMBOL_VALUE_MASK)
	testing.expectf(t, sym_id != binder.SYMBOL_ID_NONE, "expected symbol for %q", name)
	if sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	return get_type_of_symbol(c, sym_id)
}

@(private = "file")
_w5_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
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
// 1. Cluster X-C part 1: Substitution(any-constrained, C) Narrows Base Constraint
// =============================================================================

@(test)
test_w5_substitution_any_base_constraint_narrows :: proc(t: ^testing.T) {
	// Direct checker API test: Substitution(T extends any, { type: string }) must narrow
	// its base constraint to `{ type: string }`, while Substitution(T extends any, unknown/any)
	// preserves `any`.
	res := _w5_check(`
		interface EventObj { type: string; }
		declare const ev: EventObj;
	`)
	defer check_memory_result_destroy(&res)
	_w5_expect_ok(t, &res, "setup")

	c := res.checker
	ev_t := _w5_lookup_val_type(t, c, "ev")

	tp_any, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "TAny"), ct.TYPE_ANY, ct.TYPE_NONE)
	sub_narrow, _ := ct.make_substitution_type(&c.store, tp_any, ev_t, false)
	base_narrow := get_base_constraint_type(c, sub_narrow)
	testing.expect_value(t, base_narrow, ev_t)

	sub_unk, _ := ct.make_substitution_type(&c.store, tp_any, ct.TYPE_UNKNOWN, false)
	testing.expect_value(t, get_base_constraint_type(c, sub_unk), ct.TYPE_ANY)

	sub_any, _ := ct.make_substitution_type(&c.store, tp_any, ct.TYPE_ANY, false)
	testing.expect_value(t, get_base_constraint_type(c, sub_any), ct.TYPE_ANY)

	// End-to-end TypeScript check: inside a conditional true branch `T extends { type: string }`,
	// where `T extends any`, accessing `x.type` must yield `string` (not `any`), so assigning
	// to `string` succeeds while assigning to `number` MUST fail with T3131.
	pos := _w5_check(`
		type Narrowed<T extends any> = T extends { type: string } ? T : never;
		function ok<T extends any>(x: Narrowed<T>): string {
			return x.type;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w5_expect_ok(t, &pos, "substitution_any_narrow_positive")

	neg := _w5_check(`
		type Narrowed<T extends any> = T extends { type: string } ? T : never;
		function bad<T extends any>(x: Narrowed<T>): number {
			return x.type;
		}
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(
		t,
		_w5_count_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1,
		"Substitution(T extends any, { type: string }) must narrow x.type to string and reject number",
	)
}

// =============================================================================
// 2. Cluster X-B2: Cyclic Generic Alias Instantiations Preserve `alias_origins`
// =============================================================================

@(test)
test_w5_cyclic_alias_origin_preserved :: proc(t: ^testing.T) {
	// Cyclic generic alias `ActorRuntime<TSendEvent>` referencing `ActorTrigger<TSendEvent>`:
	// resolving `ActorRuntime` populates `pending_deferred_types` / cyclic alias shells while
	// instantiating `ActorTrigger<TSendEvent>`. Both `ActorTrigger` and `ActorRuntime` must
	// still record their `alias_origins` regardless of evaluation order.
	src_runtime_first := `
		type EventA = { type: "a" };
		type EventAB = { type: "a" } | { type: "b" };

		type ActorTrigger<TEvent> = {
			send: (ev: TEvent) => void;
		};

		type ActorRuntime<TSendEvent> = {
			trigger: ActorTrigger<TSendEvent>;
			self: ActorRuntime<TSendEvent>;
		};

		declare const rtAB: ActorRuntime<EventAB>;
		const rtA: ActorRuntime<EventA> = rtAB;
		const trigA: ActorTrigger<EventA> = rtAB.trigger;
		void rtA;
		void trigA;
	`
	res1 := _w5_check(src_runtime_first)
	defer check_memory_result_destroy(&res1)
	_w5_expect_ok(t, &res1, "cyclic_alias_runtime_first")

	// Verify `alias_origins` actually tagged both `ActorTrigger` and cyclic `ActorRuntime`.
	c := res1.checker
	trig_t := _w5_lookup_val_type(t, c, "trigA")
	_, trig_args, has_trig_orig := _alias_origin_get(&c.variance_cache, trig_t)
	testing.expect(t, has_trig_orig && len(trig_args) == 1, "ActorTrigger<EventA> instantiated inside cyclic ActorRuntime must preserve alias_origin")

	rt_t := _w5_lookup_val_type(t, c, "rtA")
	_, rt_args, has_rt_orig := _alias_origin_get(&c.variance_cache, rt_t)
	testing.expect(t, has_rt_orig && len(rt_args) == 1, "cyclic ActorRuntime<EventA> must preserve alias_origin")

	// Negative case: reversing contravariance (narrower EventA -> wider EventAB) MUST still fail!
	neg := _w5_check(`
		type EventA = { type: "a" };
		type EventAB = { type: "a" } | { type: "b" };

		type ActorTrigger<TEvent> = {
			send: (ev: TEvent) => void;
		};

		type ActorRuntime<TSendEvent> = {
			trigger: ActorTrigger<TSendEvent>;
			self: ActorRuntime<TSendEvent>;
		};

		declare const rtA: ActorRuntime<EventA>;
		const badRt: ActorRuntime<EventAB> = rtA;
		const badTrig: ActorTrigger<EventAB> = rtA.trigger;
		void badRt;
		void badTrig;
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(
		t,
		_w5_count_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 2,
		"narrower ActorRuntime<EventA> and ActorTrigger<EventA> must not assign to EventAB targets",
	)

	// Recursive identity instantiation (`Tree<T>` inside `type Tree<T> = ...`):
	// covariant check must succeed and contravariant reverse must fail.
	tree_pos := _w5_check(`
		type Tree<T> = { value: T; next?: Tree<T> };
		declare const ts: Tree<string>;
		const tsu: Tree<string | number> = ts;
		void tsu;
	`)
	defer check_memory_result_destroy(&tree_pos)
	_w5_expect_ok(t, &tree_pos, "recursive_identity_alias_covariant")

	tc := tree_pos.checker
	ts_t := _w5_lookup_val_type(t, tc, "ts")
	_, ts_args, has_ts_orig := _alias_origin_get(&tc.variance_cache, ts_t)
	testing.expect(t, has_ts_orig && len(ts_args) == 1, "recursive identity alias Tree<string> must preserve alias_origin")

	tree_neg := _w5_check(`
		type Tree<T> = { value: T; next?: Tree<T> };
		declare const tsu: Tree<string | number>;
		const badTree: Tree<string> = tsu;
		void badTree;
	`)
	defer check_memory_result_destroy(&tree_neg)
	testing.expect(
		t,
		_w5_count_code(&tree_neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1,
		"Tree<string | number> must not be assignable to Tree<string>",
	)
}

// =============================================================================
// 3. Cross-File Cyclic Resolution Determinism (Valibot `TWrapped` Pattern)
// =============================================================================

@(test)
test_w5_cross_file_cyclic_constraints_and_templates_order_independent :: proc(t: ^testing.T) {
	// Multi-file cyclic graph modeled after Valibot's `getDefaultsAsync` -> `BaseSchema` ->
	// `BaseIssue` -> `NullableSchema` / `other.ts`: checking in either file order or across
	// 1 vs 2 vs 4 workers must emit 0 spurious cross-file T3144 / template_placeholder errors.
	base_src := `
		import type { NullableSchema } from "./nullable";
		export interface BaseIssue<TInput> {
			readonly input: TInput;
			readonly schema?: NullableSchema<BaseSchema<unknown, unknown, BaseIssue<unknown>>, undefined>;
		}
		export interface BaseSchema<out TInput, out TOutput, out TIssue extends BaseIssue<unknown>> {
			readonly kind: "schema";
			readonly expects: string;
			readonly "~types"?: {
				readonly input: TInput;
				readonly output: TOutput;
				readonly issue: TIssue;
			};
		}
	`
	other_src := `
		import type { BaseIssue, BaseSchema } from "./base";
		export type InferInput<TItem extends BaseSchema<unknown, unknown, BaseIssue<unknown>>> =
			NonNullable<TItem["~types"]>["input"];
		export type InferOutput<TItem extends BaseSchema<unknown, unknown, BaseIssue<unknown>>> =
			NonNullable<TItem["~types"]>["output"];
		export type Default<
			TWrapped extends BaseSchema<unknown, unknown, BaseIssue<unknown>>,
			TDefault extends InferInput<TWrapped> | undefined
		> = TDefault;
	`
	nullable_src := `
		import type { BaseIssue, BaseSchema } from "./base";
		import type { Default, InferInput, InferOutput } from "./other";
		export interface NullableSchema<
			TWrapped extends BaseSchema<unknown, unknown, BaseIssue<unknown>>,
			TDefault extends Default<TWrapped, null | undefined>
		> extends BaseSchema<
			InferInput<TWrapped> | null,
			InferOutput<TWrapped> | null,
			BaseIssue<unknown>
		> {
			readonly type: "nullable";
			readonly expects: ` + "`(${TWrapped[\"expects\"]} | null)`" + `;
			readonly wrapped: TWrapped;
			readonly default: TDefault;
		}
	`
	entry_src := `
		import type { BaseIssue, BaseSchema } from "./base";
		import type { NullableSchema } from "./nullable";
		export function getDefault<
			TSchema extends BaseSchema<unknown, unknown, BaseIssue<unknown>>
		>(schema: NullableSchema<TSchema, undefined>): string {
			return schema.expects;
		}
	`

	// Order A: entry file checked FIRST (cold worker hits BaseSchema -> NullableSchema -> other).
	files_entry_first := [4]program.Memory_File{
		{path = "/val/getDefaults.ts", content = entry_src},
		{path = "/val/nullable.ts", content = nullable_src},
		{path = "/val/other.ts", content = other_src},
		{path = "/val/base.ts", content = base_src},
	}
	roots_entry_first := [4]string{
		"/val/getDefaults.ts",
		"/val/nullable.ts",
		"/val/other.ts",
		"/val/base.ts",
	}
	res_a := check_memory_files(files_entry_first[:], roots_entry_first[:], _w5_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res_a)
	_w5_expect_ok(t, &res_a, "valibot_entry_first")

	// Order B: base file checked FIRST.
	files_base_first := [4]program.Memory_File{
		{path = "/val/base.ts", content = base_src},
		{path = "/val/other.ts", content = other_src},
		{path = "/val/nullable.ts", content = nullable_src},
		{path = "/val/getDefaults.ts", content = entry_src},
	}
	roots_base_first := [4]string{
		"/val/base.ts",
		"/val/other.ts",
		"/val/nullable.ts",
		"/val/getDefaults.ts",
	}
	res_b := check_memory_files(files_base_first[:], roots_base_first[:], _w5_strict_cfg(), context.allocator)
	defer check_memory_result_destroy(&res_b)
	_w5_expect_ok(t, &res_b, "valibot_base_first")

	// Parallel determinism check: 1 vs 2 vs 4 workers all emit 0 errors.
	prog, load_ok := program.program_load_memory(files_entry_first[:], roots_entry_first[:], _w5_strict_cfg(), context.allocator)
	testing.expect(t, load_ok && prog != nil, "program_load_memory failed")
	defer program.program_destroy(prog)

	for wc in ([3]int{1, 2, 4}) {
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
		opts := DEFAULT_CHECK_POOL_OPTIONS
		opts.worker_count = wc
		_, _ = check_program_parallel(prog, &bag, opts, context.allocator)
		testing.expectf(t, len(bag.items) == 0, "worker_count=%d expected 0 diagnostics, got %d", wc, len(bag.items))
		diag.bag_destroy(&bag)
	}

	// Negative check: genuine same-file T3144 and template_placeholder_not_assignable MUST still report!
	neg_same := _w5_check(`
		type OnlyStr<T extends string> = T;
		type BadArg = OnlyStr<number>;
		type BadTpl<T extends { obj: { k: number } }> = ` + "`prefix_${T[\"obj\"]}`" + `;
		type BadDefault<T extends string = number> = T;
	`)
	defer check_memory_result_destroy(&neg_same)
	testing.expect(
		t,
		_w5_count_code(&neg_same, diag.DIAG_T_TYPE_ARG_CONSTRAINT) >= 2,
		"same-file T3144 type-arg and default constraint errors must still be reported",
	)
	testing.expect(
		t,
		_w5_has_tag(&neg_same, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "template_placeholder_not_assignable"),
		"same-file template_placeholder_not_assignable must still be reported",
	)
}

// =============================================================================
// 4. Cluster X-E1: Inferring From Intersection Containing Conditional Type
// =============================================================================

@(test)
test_w5_infer_intersection_with_conditional_to_conditional :: proc(t: ^testing.T) {
	// Source is an intersection `StateIdInputs<TOuter> & { readonly __tag?: true }` matched
	// against target `StateIdInputs<TInner>` (both instantiations of the same conditional decl):
	// inference must extract `TInner = TOuter` from the matching `.Conditional` constituent.
	pos := _w5_check(`
		type StateIdInputs<TStateSchema> = TStateSchema extends { states: infer TStates }
			? keyof TStates
			: never;

		declare function acceptIds<TStateSchema>(ids: StateIdInputs<TStateSchema>): TStateSchema;

		function forward<TOuter extends { states: Record<string, unknown> }>(
			ids: StateIdInputs<TOuter> & { readonly __brand?: "id" },
		): TOuter {
			return acceptIds(ids);
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w5_expect_ok(t, &pos, "infer_intersection_matching_cond_decl")

	// When the intersection contains an unrelated conditional FIRST and the matching conditional
	// SECOND, `_infer_to_conditional_type` must prefer the constituent with matching `decl`.
	prefer_decl := _w5_check(`
		type OtherCond<X> = X extends number ? string : boolean;
		type StateIdInputs<TStateSchema> = TStateSchema extends { states: infer TStates }
			? keyof TStates
			: never;

		declare function acceptIds<TStateSchema>(ids: StateIdInputs<TStateSchema>): TStateSchema;

		function forwardTwo<TOuter extends { states: Record<string, unknown> }, TOther>(
			ids: OtherCond<TOther> & StateIdInputs<TOuter>,
		): TOuter {
			return acceptIds(ids);
		}
	`)
	defer check_memory_result_destroy(&prefer_decl)
	_w5_expect_ok(t, &prefer_decl, "infer_intersection_prefers_matching_cond_decl")

	// Negative check: mismatched return type MUST still fail (proves TInner was inferred as TOuter, not `any`).
	neg := _w5_check(`
		type StateIdInputs<TStateSchema> = TStateSchema extends { states: infer TStates }
			? keyof TStates
			: never;

		declare function acceptIds<TStateSchema>(ids: StateIdInputs<TStateSchema>): TStateSchema;

		function badForward<TOuter extends { states: { idle: unknown } }>(
			ids: StateIdInputs<TOuter> & { readonly __brand?: "id" },
		): number {
			return acceptIds(ids);
		}
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(
		t,
		_w5_count_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1,
		"inferred TStateSchema = TOuter must not be assignable to number",
	)
}
