#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"

// =============================================================================
// Wave-3 Flow / Expr / Stmt Test Helpers
// =============================================================================

@(private = "file")
_w3_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
	path: string = "/app/main.ts",
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = path, content = src}}
	roots := [1]string{path}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_w3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_w3_has_tag :: proc(res: ^Check_Memory_Result, tag: string) -> bool {
	for d in res.diags.items {
		if d.tag == tag {
			return true
		}
	}
	return false
}

@(private = "file")
_w3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, res.ok && !res.has_errors, "%s: expected 0 typechecker errors", label)
}

@(private = "file")
_w3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code, label: string = "") {
	if !_w3_has_code(res, code) {
		log.errorf("[%s] expected diag code %v, got %d diagnostics:", label, code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, _w3_has_code(res, code), "%s: expected diagnostic code %v", label, code)
}

@(private = "file")
_w3_expect_tag :: proc(t: ^testing.T, res: ^Check_Memory_Result, tag: string, label: string = "") {
	if !_w3_has_tag(res, tag) {
		log.errorf("[%s] expected diag tag %q, got %d diagnostics:", label, tag, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expectf(t, _w3_has_tag(res, tag), "%s: expected diagnostic tag %q", label, tag)
}

@(private = "file")
_w3_line_of_offset :: proc "contextless" (src: string, off: u32) -> int {
	line := 1
	limit := min(int(off), len(src))
	for i in 0 ..< limit {
		if src[i] == '\n' {
			line += 1
		}
	}
	return line
}

// =============================================================================
// 1. D-7: `typeof x === 'function'` / `!== 'function'` on Type_Parameter / Substitution
// =============================================================================

@(test)
test_w3_d7_typeof_function_narrows_type_parameter_union :: proc(t: ^testing.T) {
	pos := _w3_check(`
		interface Decoder<T> {
			mapFromDriverValue(v: any): T;
		}
		function use<T, D extends Decoder<T> | Decoder<T>['mapFromDriverValue']>(d: D): Decoder<T> {
			return typeof d === 'function' ? { mapFromDriverValue: d } : d;
		}
		function useWithSub<T, D extends Decoder<T> | ((v: any) => T) | null>(d: D): Decoder<T> {
			if (d === null) {
				return { mapFromDriverValue: (v: any) => v as T };
			}
			return typeof d === 'function' ? { mapFromDriverValue: d } : d;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "d7_typeof_function_type_param")

	// Negative: without narrowing, passing `d` directly where `Decoder<T>` is required must fail.
	neg := _w3_check(`
		interface Decoder<T> {
			mapFromDriverValue(v: any): T;
		}
		function bad<T, D extends Decoder<T> | ((v: any) => T)>(d: D): Decoder<T> {
			return d;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "d7_unnarrowed_fails")
}

// =============================================================================
// 2. X-6: Discriminant Narrowing on Deferred `.Conditional` / `.Indexed_Access`
// =============================================================================

@(test)
test_w3_x6_discriminant_narrowing_conditional_and_indexed_access :: proc(t: ^testing.T) {
	pos := _w3_check(`
		type ActionEffect = { kind: 'action'; type: string; ok: true };
		type BuiltinEffect = { kind: 'builtin'; exec(): void; ok: false };
		type EffectFor<T> = T extends { a: infer _A }
			? ActionEffect | BuiltinEffect
			: ActionEffect | BuiltinEffect;

		function runCond<T>(
			effect: EffectFor<T>,
			execAction: (e: ActionEffect) => void,
			execBuiltin: (e: BuiltinEffect) => void,
		) {
			if (effect.kind === 'action') {
				execAction(effect);
			} else {
				execBuiltin(effect);
			}
			if (effect.ok) {
				execAction(effect);
			}
		}

		interface EffectMap {
			x: ActionEffect | BuiltinEffect;
		}
		function runIA<K extends keyof EffectMap>(
			effect: EffectMap[K],
			execAction: (e: ActionEffect) => void,
		) {
			if (effect.kind === 'action') {
				execAction(effect);
			}
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "x6_discriminant_cond_ia")

	// Negative: without discriminant check, passing `EffectFor<T>` to `execAction` fails.
	neg := _w3_check(`
		type ActionEffect = { kind: 'action'; type: string };
		type BuiltinEffect = { kind: 'builtin'; exec(): void };
		type EffectFor<T> = T extends { a: infer _A }
			? ActionEffect | BuiltinEffect
			: ActionEffect | BuiltinEffect;
		function bad<T>(effect: EffectFor<T>, execAction: (e: ActionEffect) => void) {
			execAction(effect);
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "x6_unnarrowed_fails")
}

// =============================================================================
// 3. P3-C: Non-Optional Discriminant Narrowing Preserves Nullable Constituents
// =============================================================================

@(test)
test_w3_p3c_discriminant_preserves_nullable_ts18047 :: proc(t: ^testing.T) {
	// Non-optional `if (r.done)` must NOT strip `null` from `r` -> `r.value` inside must report possibly_nullish!
	src := `
type R = { done: true; value: number } | { done?: false; value: string } | null;
function f(r: R) {
	if (r.done) {
		return r.value;
	}
	return r.value;
}
`
	res := _w3_check(src)
	defer check_memory_result_destroy(&res)
	found_line5 := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_POSSIBLY_NULLISH && _w3_line_of_offset(src, d.span.start) == 5 {
			found_line5 = true
		}
	}
	testing.expect(t, found_line5, "p3c: non-optional `if (r.done)` must preserve null and report possibly_nullish on `r.value` (line 5)")

	// Equality discriminant `if (r.done === true)` must also preserve `null`.
	src_eq := `
type R = { done: true; value: number } | { done: false; value: string } | null;
function f(r: R) {
	if (r.done === true) {
		return r.value;
	}
	return 0;
}
`
	res_eq := _w3_check(src_eq)
	defer check_memory_result_destroy(&res_eq)
	found_eq_line5 := false
	for d in res_eq.diags.items {
		if d.code == diag.DIAG_T_POSSIBLY_NULLISH && _w3_line_of_offset(src_eq, d.span.start) == 5 {
			found_eq_line5 = true
		}
	}
	testing.expect(t, found_eq_line5, "p3c: non-optional `if (r.done === true)` must preserve null on line 5")

	// Optional chaining `if (r?.done)` MUST still strip `null` cleanly (0 errors!).
	opt_ok := _w3_check(`
		type R = { done: true; value: number } | { done?: false; value: string } | null;
		function f(r: R): number {
			if (r?.done) {
				return r.value;
			}
			return 0;
		}
	`)
	defer check_memory_result_destroy(&opt_ok)
	_w3_expect_ok(t, &opt_ok, "p3c_optional_chain_strips_null")
}

// =============================================================================
// 4. P3-O: `in`-Operator Narrowing Strips Optionality Under exactOptionalPropertyTypes
// =============================================================================

@(test)
test_w3_p3o_in_operator_exact_optional_property_types :: proc(t: ^testing.T) {
	src := `
		type P = { readonly p?: number } & (
			| { readonly v: string }
			| { readonly e: unknown; readonly v?: string }
		);
		function f(prev: P | undefined): P {
			if (prev && 'v' in prev) {
				const check: string = prev.v;
				return { p: 1, e: 2, v: check };
			}
			return { p: 1, e: 2 };
		}
	`
	cfg_exact := program.default_load_config()
	cfg_exact.options.exact_optional_property_types = true
	cfg_exact.options.present += {.Exact_Optional_Property_Types}
	res_exact := _w3_check(src, cfg_exact)
	defer check_memory_result_destroy(&res_exact)
	_w3_expect_ok(t, &res_exact, "p3o_exact_optional_strips_undefined")

	// Without exactOptionalPropertyTypes, `{ v: undefined }` satisfies `'v' in prev`,
	// so `prev.v` remains `string | undefined` and assigning to `string` MUST fail!
	cfg_non_exact := program.default_load_config()
	cfg_non_exact.options.exact_optional_property_types = false
	cfg_non_exact.options.present += {.Exact_Optional_Property_Types}
	res_non_exact := _w3_check(src, cfg_non_exact)
	defer check_memory_result_destroy(&res_non_exact)
	_w3_expect_code(t, &res_non_exact, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3o_non_exact_keeps_undefined")
}

// =============================================================================
// 5. P3-L: In-Pass Generator Yield Inference & Nested Generator Save/Restore
// =============================================================================

@(test)
test_w3_p3l_generator_in_pass_yield_inference :: proc(t: ^testing.T) {
	// Superstruct pattern: yield tuple with an error subexpression must preserve
	// contextual tuple type so only T3142 fires (NOT cascading T3132!).
	res := _w3_check(`
		declare function make(opts: { entries?: (v: unknown) => Iterable<[string, unknown, number]> }): void;
		declare function isObj(v: unknown): v is object;
		make({
			*entries(v) {
				if (isObj(v)) {
					yield ['k', v['k'], 1];
				}
			},
		});
	`)
	defer check_memory_result_destroy(&res)
	_w3_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "p3l_expected_ts7053")
	testing.expect(t, !_w3_has_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "p3l: must NOT emit cascading T3132 on generator return")

	// Nested generators must save/restore `c.cur_inferred_yields` cleanly without leaking inner yields.
	nested := _w3_check(`
		function* outer() {
			function* inner() {
				yield "inner-string";
			}
			const _g: Generator<string, void, unknown> = inner();
			yield 42;
		}
		const o: Generator<number, void, unknown> = outer();
	`)
	defer check_memory_result_destroy(&nested)
	_w3_expect_ok(t, &nested, "p3l_nested_generators_isolated")

	// Negative: outer generator yielding number is NOT assignable to Generator<string, ...>.
	nested_neg := _w3_check(`
		function* outer() {
			function* inner() {
				yield "inner-string";
			}
			void inner;
			yield 42;
		}
		const bad: Generator<string, void, unknown> = outer();
	`)
	defer check_memory_result_destroy(&nested_neg)
	_w3_expect_code(t, &nested_neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3l_nested_no_leak_negative")
}

// =============================================================================
// 6. P13: Assignment Expression Object-Literal Property Elaboration
// =============================================================================

@(test)
test_w3_p13_assignment_obj_literal_elaboration :: proc(t: ^testing.T) {
	src := `
type Opts = { limit: number };
function parallel(options: Opts | number) {
	options = {
		limit: options,
	};
}
`
	res := _w3_check(src)
	defer check_memory_result_destroy(&res)
	_w3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p13_elaborated_error")
	found_prop_line := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			ln := _w3_line_of_offset(src, d.span.start)
			if ln == 5 {
				found_prop_line = true
			}
		}
	}
	testing.expect(t, found_prop_line, "p13: error must elaborate onto property line 5 (`limit: options`), not assignment line 4")
}

// =============================================================================
// 7. P15e: Emit TS7019 (`implicit_any_rest_param`) on Unannotated Rest Params
// =============================================================================

@(test)
test_w3_p15e_implicit_any_rest_param_fn_expr_and_arrow :: proc(t: ^testing.T) {
	res_fn := _w3_check(`
		export function f(): any {
			return function inner(...args) { return args; };
		}
	`)
	defer check_memory_result_destroy(&res_fn)
	_w3_expect_tag(t, &res_fn, "implicit_any_rest_param", "p15e_fn_expr_rest")

	res_arrow := _w3_check(`
		export const g = (...args) => args;
	`)
	defer check_memory_result_destroy(&res_arrow)
	_w3_expect_tag(t, &res_arrow, "implicit_any_rest_param", "p15e_arrow_rest")

	// Positive: contextually typed rest param must NOT emit TS7019.
	res_ctx := _w3_check(`
		type Handler = (...args: number[]) => number;
		export const h: Handler = (...args) => args.length;
	`)
	defer check_memory_result_destroy(&res_ctx)
	_w3_expect_ok(t, &res_ctx, "p15e_contextual_rest_ok")
}

// =============================================================================
// 8. P1: Contextual Tuple Unwrapping Through NoInfer (`.Substitution`) & `.Indexed_Access`
// =============================================================================

@(test)
test_w3_p1_contextual_tuple_noinfer_and_indexed_access :: proc(t: ^testing.T) {
	pos := _w3_check(`
		declare function withLazy<P>(lazy: (arg: P) => void, arg: NoInfer<P>): void;
		declare const lazy1: (arg: readonly [fn: (x: number) => void, n: number]) => void;
		declare const fn: (x: number) => void;
		withLazy(lazy1, [fn, 1]);

		function groupBy<T, K extends PropertyKey>(out: Record<K, [T, ...T[]]>, k: K, item: T) {
			out[k] = [item];
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p1_noinfer_and_indexed_access_tuple")

	// Negative: incompatible tuple element still fails.
	neg := _w3_check(`
		declare function withLazy<P>(lazy: (arg: P) => void, arg: NoInfer<P>): void;
		declare const lazy1: (arg: readonly [fn: (x: number) => void, n: number]) => void;
		declare const badFn: (x: string) => void;
		withLazy(lazy1, [badFn, 1]);
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, neg.has_errors, "p1: bad tuple element inside NoInfer<tuple> must error")
}

// =============================================================================
// 9. P3: Tag Numeric Literal Property Keys With `Prop_Flag.Numeric_Key`
// =============================================================================

@(test)
test_w3_p3_numeric_key_expr_literal_prop_flag :: proc(t: ^testing.T) {
	src := `
		const k = 2;
		export const obj = {
			0: "zero",
			"1": "one-str",
			[k]: "two-num",
			["3"]: "three-str",
			4() { return 4; },
			"5"() { return 5; },
		};
	`
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	prog, ok := program.program_load_memory(files[:], roots[:], program.default_load_config(), context.allocator)
	defer program.program_destroy(prog)
	testing.expect(t, ok, "program_load_memory")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)
	c: Checker
	init_err := checker_init(&c, prog, &bag, context.allocator)
	defer checker_destroy(&c)
	testing.expect_value(t, init_err, nil)

	fid := binder.FILE_ID_NONE
	for pf in prog.files {
		if pf.path == "/app/main.ts" {
			fid = pf.file_id
			break
		}
	}
	testing.expect(t, fid != binder.FILE_ID_NONE, "main.ts file_id found")
	check_file(&c, fid)

	f := binder.get_file(c.pb, fid)
	obj_atom, has_obj_atom := lookup_pb_atom(&c, "obj")
	testing.expect(t, has_obj_atom, "obj atom found")
	obj_sym := binder.resolve_name(c.pb, fid, f.program.id, obj_atom, binder.SYMBOL_VALUE_MASK)
	testing.expect(t, obj_sym != binder.SYMBOL_ID_NONE, "obj symbol found")

	obj_t := get_type_of_symbol(&c, obj_sym)
	p0, ok0 := get_property_of_type(&c, obj_t, intern_str(&c, "0"))
	p1, ok1 := get_property_of_type(&c, obj_t, intern_str(&c, "1"))
	p2, ok2 := get_property_of_type(&c, obj_t, intern_str(&c, "2"))
	p3, ok3 := get_property_of_type(&c, obj_t, intern_str(&c, "3"))
	p4, ok4 := get_property_of_type(&c, obj_t, intern_str(&c, "4"))
	p5, ok5 := get_property_of_type(&c, obj_t, intern_str(&c, "5"))

	testing.expect(t, ok0 && (.Numeric_Key in p0.flags), "0: must have Numeric_Key")
	testing.expect(t, ok1 && (.Numeric_Key not_in p1.flags), "\"1\": must NOT have Numeric_Key")
	testing.expect(t, ok2 && (.Numeric_Key in p2.flags), "[k] (k=2): must have Numeric_Key")
	testing.expect(t, ok3 && (.Numeric_Key not_in p3.flags), "[\"3\"]: must NOT have Numeric_Key")
	testing.expect(t, ok4 && (.Numeric_Key in p4.flags), "4(): must have Numeric_Key")
	testing.expect(t, ok5 && (.Numeric_Key not_in p5.flags), "\"5\"(): must NOT have Numeric_Key")
}

// =============================================================================
// 10. P3-G: Variadic Generic Tuple `[...T][0]` Under noUncheckedIndexedAccess
// =============================================================================

@(test)
test_w3_p3g_variadic_generic_tuple_index_zero :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.no_unchecked_indexed_access = true
	cfg.options.present += {.No_Unchecked_Indexed_Access}

	pos := _w3_check(`
		interface Cfg { $types: any; isDev: boolean; }
		interface Router { _def: { _config: Cfg } }
		declare function make(cfg: Cfg): void;
		function merge<TRouters extends Router[]>(...list: [...TRouters]) {
			make({ ...list[0]?._def._config, isDev: true });
		}
	`, cfg)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p3g_variadic_generic_tuple_no_undefined")

	// Concrete rest tuple `[...string[]][0]` MUST still include `| undefined` under noUncheckedIndexedAccess!
	neg := _w3_check(`
		function concreteRest(...list: [...string[]]): string {
			return list[0];
		}
	`, cfg)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p3g_concrete_rest_keeps_undefined")
}

// =============================================================================
// 11. P8a/b/c: Union `keyof == any`, `Prop extends any` vs `{}`, Distributive `LocalizeUnitIndex`
// =============================================================================

@(test)
test_w3_p8a_union_element_access_keyof_any :: proc(t: ^testing.T) {
	pos := _w3_check(`
		function filt<T>(c: ArrayLike<T> | Record<any, any>, k: keyof T) {
			return c[k] as T;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p8a_union_record_any_keyof")

	// Negative: non-indexable key `boolean` must still fail!
	neg := _w3_check(`
		function bad<T>(c: ArrayLike<T> | Record<any, any>, b: boolean) {
			return c[b];
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_INVALID_INDEX, "p8a_boolean_key_still_fails")
}

@(test)
test_w3_p8b_prop_extends_any_cannot_index_empty_object :: proc(t: ^testing.T) {
	res_direct := _w3_check(`
		function gbpDirect<Prop extends any>(item: unknown, prop: Prop) {
			return item?.[prop];
		}
	`)
	defer check_memory_result_destroy(&res_direct)
	_w3_expect_code(t, &res_direct, diag.DIAG_T_INVALID_INDEX, "p8b_direct_unknown_prop_extends_any_ts2536")

	res := _w3_check(`
		function gbp<T extends readonly unknown[], Prop extends any>(data: T, prop: Prop) {
			for (const item of data) {
				const key = item?.[prop];
				void key;
			}
		}
	`)
	defer check_memory_result_destroy(&res)
	_w3_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX, "p8b_for_of_prop_extends_any_ts2536")
}

@(test)
test_w3_p8c_distributive_localize_unit_index_ts2536 :: proc(t: ^testing.T) {
	// Direct negative check: `arr[idx]` must emit DIAG_T_INVALID_INDEX (TS2536).
	neg := _w3_check(`
		type LV<V extends 0 | "a"> = V extends "a" ? Record<"a", string> : readonly [string, string];
		type LUI<V extends 0 | "a"> = V extends 0 | "a" ? keyof LV<V> : number;
		function build<V extends 0 | "a">(): () => string {
			return () => {
				let arr!: LV<V>;
				let idx!: LUI<V>;
				return arr[idx];
			};
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_INVALID_INDEX, "p8c_localize_unit_index_ts2536")

	// With @ts-expect-error: TS2536 consumes the directive and returns TYPE_ERROR so return type passes!
	pos := _w3_check(`
		type LV<V extends 0 | "a"> = V extends "a" ? Record<"a", string> : readonly [string, string];
		type LUI<V extends 0 | "a"> = V extends 0 | "a" ? keyof LV<V> : number;
		function build<V extends 0 | "a">(): () => string {
			return () => {
				let arr!: LV<V>;
				let idx!: LUI<V>;
				// @ts-expect-error
				return arr[idx];
			};
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p8c_localize_unit_index_expect_error_consumed")
}

// =============================================================================
// 12. P2: Widen `.Unique_Symbol` -> `symbol` on Mutable Expando Property Assignments
// =============================================================================

@(test)
test_w3_p2_expando_unique_symbol_widening :: proc(t: ^testing.T) {
	// Mutable expando assignment without `as` widens `unique symbol` to `symbol`,
	// so returning `w` where `{ p: typeof s | string }` is expected MUST emit T3131 (TS2322)!
	neg := _w3_check(`
		const s: unique symbol = Symbol('p');
		declare const ph: typeof s | string;
		function h(): (() => void) & { p: typeof s | string } {
			const w = () => {};
			w.p = ph;
			return w;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p2_expando_widens_unique_symbol")

	// Explicit type assertion `as typeof s | string` preserves `unique symbol` -> 0 errors!
	pos := _w3_check(`
		const s: unique symbol = Symbol('p');
		declare const ph: typeof s | string;
		function h(): (() => void) & { p: typeof s | string } {
			const w = () => {};
			w.p = ph as typeof s | string;
			return w;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p2_expando_as_preserves_unique_symbol")
}

// =============================================================================
// 13. P12: Expando Collection From Variable Initializers & Annotated `pre_sym`
// =============================================================================

@(test)
test_w3_p12_expando_var_init_and_annotated_pre_sym :: proc(t: ^testing.T) {
	pos := _w3_check(`
		type TF<A extends any[]> = {
			(...a: A): void;
			isT(): boolean;
			trig(...a: A): void;
		};
		function throttle<A extends any[]>(fn: (...a: A) => any): TF<A> {
			const throttled: TF<A> = (...a: A) => {
				if (!isT()) trig(...a);
			};
			const isT = () => false;
			throttled.isT = isT;
			const trig = (throttled.trig = (...a: A) => {
				fn(...a);
			});
			return throttled;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p12_throttle_expando_var_init")

	// Negative: still catches missing expando property on annotated type!
	neg := _w3_check(`
		type TF = { (): void; missingProp(): void };
		function bad(): TF {
			const f: TF = () => {};
			return f;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "p12_missing_expando_still_errors")
}

// =============================================================================
// 14. P15f: Pre-Seed `const x = (expr) as T` Symbol Type Before Checking `expr`
// =============================================================================

@(test)
test_w3_p15f_const_as_assertion_seeds_symbol_type :: proc(t: ^testing.T) {
	// Negative: self-reference to nonexistent property `cancel` inside `(() => ...) as Debounced` MUST emit TS2339!
	neg := _w3_check(`
		type Debounced = { flush(): void; callee: () => void };
		function make() {
			const debounced = (() => {
				debounced.cancel();
			}) as Debounced;
			return debounced;
		}
	`)
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_PROPERTY_NOT_EXIST, "p15f_self_ref_missing_prop_ts2339")

	// Positive: self-reference to valid property `flush` passes cleanly!
	pos := _w3_check(`
		type Debounced = { (): void; flush(): void };
		function make() {
			const debounced = (() => {
				debounced.flush();
			}) as Debounced;
			return debounced;
		}
	`)
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "p15f_self_ref_valid_prop_ok")
}

// =============================================================================
// 15. Perf-9: JSDoc `@typedef` Fast-Path via `program.comments` & `.Has_Jsdoc`
// =============================================================================

@(test)
test_w3_perf9_jsdoc_typedef_fast_path :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.check_js = true
	cfg.options.present += {.Check_Js}

	pos := _w3_check(`
		/**
		 * @typedef {{ id: number, name: string }} User
		 */
		/**
		 * @typedef {Object} Profile
		 * @property {User} user
		 * @property {boolean} [active]
		 */
		/**
		 * @param {Profile} p
		 * @returns {number}
		 */
		export function getId(p) {
			return p.user.id;
		}
	`, cfg, "/app/main.js")
	defer check_memory_result_destroy(&pos)
	_w3_expect_ok(t, &pos, "perf9_jsdoc_typedef_valid")

	// Negative: type mismatch against `@typedef` property still reports an error.
	neg := _w3_check(`
		/**
		 * @typedef {{ id: number }} User
		 */
		/**
		 * @param {User} u
		 * @returns {string}
		 */
		export function bad(u) {
			return u.id;
		}
	`, cfg, "/app/main.js")
	defer check_memory_result_destroy(&neg)
	_w3_expect_code(t, &neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "perf9_jsdoc_typedef_mismatch")
}

// =============================================================================
// 16. P3-A: Unresolved Import / Error Index Emits TS7053 on Concrete Objects
// =============================================================================

@(test)
test_w3_p3a_error_index_emits_ts7053_on_concrete_object :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	res := _w3_check(`
		import { getAxis, missingObj } from "nonexistent-pkg";
		interface State { x: number; y: number; }
		declare const state: State;
		declare const arr: number[];
		declare const dict: Record<string, number>;
		const axis = getAxis();
		const v1 = state[axis];
		const v2 = arr[axis];
		const v3 = dict[axis];
		const v4 = missingObj[axis];
		void v1; void v2; void v3; void v4;
	`, cfg)
	defer check_memory_result_destroy(&res)
	_w3_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_MODULE, "p3a_missing_module")
	// Exactly 1 TS7053 (on `state[axis]`), zero cascading TS7053 on `arr[axis]`, `dict[axis]`, or `missingObj[axis]`!
	idx_errs := 0
	for d in res.diags.items {
		if d.code == diag.DIAG_T_INVALID_INDEX {
			idx_errs += 1
		}
	}
	testing.expect_value(t, idx_errs, 1)
}
