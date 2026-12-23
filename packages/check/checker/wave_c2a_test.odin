#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wc2a_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wc2a_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_wc2a_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_wc2a_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _wc2a_error_count(res)
	if errs != 0 {
		_wc2a_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file", require_results)
_wc2a_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	sid := _lookup_global_symbol(c, name)
	if sid == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sid)
}

@(private = "file", require_results)
_wc2a_variance_cached :: proc(c: ^Checker, sym: binder.Symbol_Id) -> bool {
	if c == nil || sym == binder.SYMBOL_ID_NONE {
		return false
	}
	for e in c.variance_cache.entries {
		if e.sym == sym {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Variance Probing Cap, Identical-Arg Short-Circuit & Zero Marker Leakage
// =============================================================================

@(test)
test_wave_c2a_variance_exact_on_standard_generics :: proc(t: ^testing.T) {
	res := _wc2a_check(`
interface Box<T> {
	value: T;
}
interface Callback<T> {
	run: (x: T) => void;
}
interface Cell<T> {
	get: () => T;
	set: (x: T) => void;
}
interface MethodBivariant<T> {
	handle(x: T): void;
}
interface Phantom<T> {
	id: string;
}
interface ExplicitOut<out T> {
	value: T;
}
interface ExplicitIn<in T> {
	consume: (x: T) => void;
}
interface ExplicitInOut<in out T> {
	value: T;
}
interface OuterSmall<T> {
	inner: Box<T>;
}

declare let bNum: Box<number>;
declare let bUnion: Box<number | string>;
bUnion = bNum;

declare let cNum: Callback<number>;
declare let cUnion: Callback<number | string>;
cNum = cUnion;

declare let oNum: OuterSmall<number>;
declare let oUnion: OuterSmall<number | string>;
oUnion = oNum;
`)
	defer check_memory_result_destroy(&res)
	_wc2a_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Verify exact variance classifications on standard small/medium generics.
	box_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "Box"))
	testing.expect_value(t, len(box_v), 1)
	testing.expect_value(t, box_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})

	cb_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "Callback"))
	testing.expect_value(t, len(cb_v), 1)
	testing.expect_value(t, cb_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Contravariant})

	cell_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "Cell"))
	testing.expect_value(t, len(cell_v), 1)
	testing.expect_value(t, cell_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant, .Contravariant})

	biv_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "MethodBivariant"))
	testing.expect_value(t, len(biv_v), 1)
	testing.expect_value(t, biv_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{})

	ph_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "Phantom"))
	testing.expect_value(t, len(ph_v), 1)
	testing.expect_value(t, ph_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Independent})

	out_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "ExplicitOut"))
	testing.expect_value(t, len(out_v), 1)
	testing.expect_value(t, out_v[0], ct.Variance_Flags{.Covariant})

	in_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "ExplicitIn"))
	testing.expect_value(t, len(in_v), 1)
	testing.expect_value(t, in_v[0], ct.Variance_Flags{.Contravariant})

	inout_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "ExplicitInOut"))
	testing.expect_value(t, len(inout_v), 1)
	testing.expect_value(t, inout_v[0], ct.Variance_Flags{.Covariant, .Contravariant})

	outer_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "OuterSmall"))
	testing.expect_value(t, len(outer_v), 1)
	testing.expect_value(t, outer_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
}

@(test)
test_wave_c2a_variance_identical_args_and_partial_mask :: proc(t: ^testing.T) {
	// Identical type arguments (`Pair<A, B> <: Pair<A, B>`) must short-circuit without
	// probing variance at all; differing ONLY on arg 1 must measure ONLY param 1!
	res := _wc2a_check(`
interface Pair<A, B> {
	first: A;
	second: B;
}
declare let p1: Pair<number, string>;
declare let p2: Pair<number, string>;
p2 = p1;
`)
	defer check_memory_result_destroy(&res)
	_wc2a_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}
	pair_sym := _wc2a_find_global_sym(c, "Pair")
	testing.expect(t, pair_sym != binder.SYMBOL_ID_NONE, "Pair symbol must exist")

	// Identical args `p2 = p1` must NOT have triggered variance measurement for `Pair`!
	testing.expect(
		t,
		!_wc2a_variance_cached(c, pair_sym),
		"identical-arg relation must short-circuit before probing variance",
	)

	// Now relate `Pair<number, "hi">` <: `Pair<number, string>`: only param index 1 differs!
	base_t := get_declared_type_of_symbol(c, pair_sym)
	hi_lit, _ := ct.make_string_literal(&c.store, intern_str(c, "hi"), "hi")
	ref_sub, _ := ct.make_type_reference(&c.store, base_t, []ct.Type_Id{ct.TYPE_NUMBER, hi_lit})
	ref_sup, _ := ct.make_type_reference(&c.store, base_t, []ct.Type_Id{ct.TYPE_NUMBER, ct.TYPE_STRING})
	testing.expect(t, is_type_assignable_to(c, ref_sub, ref_sup), "Pair<number, 'hi'> <: Pair<number, string>")

	// Verify ONLY bit 1 (param B) was measured; param A (bit 0) was never probed!
	found_entry := false
	for e in c.variance_cache.entries {
		if e.sym == pair_sym {
			found_entry = true
			testing.expect_value(t, e.measured_mask, u64(0b10))
			testing.expect_value(t, e.variances[1] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
			break
		}
	}
	testing.expect(t, found_entry, "Pair must be cached after differing-arg relation")

	// Requesting all params later fills bit 0 lazily and preserves bit 1.
	all_v := get_type_param_variances(c, pair_sym)
	testing.expect_value(t, len(all_v), 2)
	testing.expect_value(t, all_v[0] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
	testing.expect_value(t, all_v[1] & VARIANCE_MASK_BASE, ct.Variance_Flags{.Covariant})
}

@(test)
test_wave_c2a_giant_nested_generic_variance_cap_fast_and_no_marker_leak :: proc(t: ^testing.T) {
	// Models HonoBase -> HandlerInterface (35+ methods, 16 call overloads) & SelectQueryBuilder:
	// variance probing MUST cap immediately as `.Unmeasurable`, terminate in < 5ms,
	// still catch real mismatches structurally, and emit zero `<marker:` strings in diagnostics!
	sb, _ := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "interface GiantHandler<E, S, P extends string> {\n")
	for i in 0 ..< 16 {
		strings.write_string(&sb, "\t<P2 extends string>(path: P2, h")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": (env: E) => S): GiantApp<E, S, P>;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, "interface GiantApp<E, S, P extends string> {\n")
	strings.write_string(&sb, "\thandler: GiantHandler<E, S, P>;\n")
	strings.write_string(&sb, "\ttag: P;\n")
	for i in 0 ..< 66 {
		strings.write_string(&sb, "\tm")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "(x: E): GiantApp<E, S, P>;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, `
declare let appA: GiantApp<{ a: number }, string, "/a">;
declare let appB: GiantApp<{ a: number }, string, "/b">;
declare let appA2: GiantApp<{ a: number }, string, "/a">;
appA2 = appA;
appB = appA;
`)

	start := time.now()
	res := _wc2a_check(strings.to_string(sb))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res)

	// Must catch the real mismatch (`appB = appA`, tag "/a" vs "/b") and emit ZERO marker leaks!
	testing.expect(t, _wc2a_error_count(&res) >= 1, "appB = appA must report a real type mismatch")
	for d in res.diags.items {
		testing.expect(t, !strings.contains(d.expected, "marker:"), "no variance marker in expected diag")
		testing.expect(t, !strings.contains(d.found, "marker:"), "no variance marker in found diag")
		testing.expect(t, !strings.contains(d.hint, "marker:"), "no variance marker in hint diag")
	}

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c != nil {
		app_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "GiantApp"))
		testing.expect_value(t, len(app_v), 3)
		testing.expect(t, .Unreliable in app_v[0], "mutually recursive GiantApp generic must be marked .Unreliable")

		h_v := get_type_param_variances(c, _wc2a_find_global_sym(c, "GiantHandler"))
		testing.expect_value(t, len(h_v), 3)
		testing.expect(t, .Unreliable in h_v[0], "mutually recursive GiantHandler generic must be marked .Unreliable")
	}

	// Generous ceiling to avoid CI jitter while guaranteeing no quadratic blowup (seconds -> single-digit ms).
	testing.expectf(t, elapsed_ms < 250.0, "giant nested generic check must be fast, got %.2fms", elapsed_ms)
}

// =============================================================================
// 2. Hoisted `_infer_to_union` & `could_contain_type_variables` Caching
// =============================================================================

@(test)
test_wave_c2a_infer_to_union_multi_member_and_nested :: proc(t: ^testing.T) {
	res := _wc2a_check(`
interface Box<T> { box: T }
interface Wrap<U> { wrap: U }

declare function unwrapUnion<T>(x: T | null | undefined | false | 0 | ""): T;
const r1 = unwrapUnion("hello" as "hello" | null | undefined | false | 0 | "");
const ok1: "hello" = r1;

declare function extractBoxOrWrap<T, U>(
	x: Box<T> | Wrap<U> | null | undefined | boolean | number,
): [T, U];
declare let src: Box<string> | Wrap<Date> | null | undefined | number;
const pair = extractBoxOrWrap(src);
const p0: string = pair[0];
const p1: Date = pair[1];

// Pure inferable target union (len(non_infer_targets) == 0 fast path).
declare function unwrapTwo<A, B>(x: Box<A> | Wrap<B>): [A, B];
declare let src2: Box<number> | Wrap<boolean>;
const pair2 = unwrapTwo(src2);
const q0: number = pair2[0];
const q1: boolean = pair2[1];
`)
	defer check_memory_result_destroy(&res)
	_wc2a_expect_ok(t, &res)
}

@(test)
test_wave_c2a_could_contain_type_vars_caches_with_pending_deferred :: proc(t: ^testing.T) {
	res := _wc2a_check(`
interface Concrete {
	a: number;
	b: string;
}
declare let v: Concrete;
`)
	defer check_memory_result_destroy(&res)
	_wc2a_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Create a concrete anonymous object with resolved members AND a separate unrelated
	// pending deferred type entry; `could_contain_type_variables` must STILL cache cleanly!
	obj_id, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	testing.expect_value(t, obj_err, nil)
	_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{name = intern_str(c, "x"), type_id = ct.TYPE_NUMBER})

	// Simulate an unrelated deferred type sitting in `c.pending_deferred_types`.
	unrelated_tup, _ := ct.make_deferred_tuple_shell(&c.store, false)
	_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{type_id = unrelated_tup, kind = .Tuple_Type})
	defer _ = pop(&c.pending_deferred_types)

	has_vars := could_contain_type_variables(c, obj_id)
	testing.expect(t, !has_vars, "concrete object has no type variables")
	h := ct.store_header(&c.store, obj_id)
	testing.expect(
		t,
		h != nil && (.Contains_Type_Variables_Computed in h.object_flags),
		"concrete object must cache Contains_Type_Variables_Computed despite unrelated pending_deferred_types",
	)

	// Meanwhile, querying the pending deferred tuple itself must NOT falsely cache computed=false!
	tup_has := could_contain_type_variables(c, unrelated_tup)
	testing.expect(t, tup_has, "unresolved pending deferred tuple must conservatively report true")
}

// =============================================================================
// 3. Lazy Ref Members in `_relate_object_members` & `_infer_to_object`
// =============================================================================

@(test)
test_wave_c2a_lazy_relate_and_infer_50_method_callable_indexed_generic :: proc(t: ^testing.T) {
	// 50-method generic class with a call signature and string index signature:
	// relating & inferring against it must catch real signature/property mismatches
	// WITHOUT eagerly setting `.Members_Resolved` or materializing all 50 unused methods!
	sb, _ := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "interface BigCallable<T> {\n")
	strings.write_string(&sb, "\t(input: T): T;\n")
	strings.write_string(&sb, "\tvalue: T;\n")
	for i in 0 ..< 50 {
		strings.write_string(&sb, "\tunusedMethod")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "(arg: T): BigCallable<T>;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, "interface BigIndexed<T> {\n")
	strings.write_string(&sb, "\t[key: string]: T;\n")
	strings.write_string(&sb, "\tprimary: T;\n")
	for i in 0 ..< 50 {
		strings.write_string(&sb, "\tm")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": T;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, `
declare function inferCall<R>(fn: (x: number) => R): R;
declare let bigNum: BigCallable<number>;
const inferredRet = inferCall(bigNum);
const okRet: number = inferredRet;

declare function inferIndexVal<V>(rec: { [k: string]: V }): V;
declare let bigIdxStr: BigIndexed<string>;
const inferredVal = inferIndexVal(bigIdxStr);
const okVal: string = inferredVal;
`)

	res := _wc2a_check(strings.to_string(sb))
	defer check_memory_result_destroy(&res)
	_wc2a_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Construct fresh unmaterialized `BigCallable<number>` and `BigCallable<string>` refs,
	// relate them structurally (call sig + `value` prop) and verify:
	//   1) real mismatch is caught (`BigCallable<number>` is NOT assignable to `BigCallable<string>`)
	//   2) `.Members_Resolved` stays FALSE and fewer than 10 props are materialized (not all 51!).
	big_call_sym := _wc2a_find_global_sym(c, "BigCallable")
	big_call_base := get_declared_type_of_symbol(c, big_call_sym)
	testing.expect(t, big_call_base != ct.TYPE_NONE, "BigCallable base type must exist")

	ref_num, _ := ct.make_type_reference(&c.store, big_call_base, []ct.Type_Id{ct.TYPE_NUMBER})
	ref_str, _ := ct.make_type_reference(&c.store, big_call_base, []ct.Type_Id{ct.TYPE_STRING})
	ref_bool, _ := ct.make_type_reference(&c.store, big_call_base, []ct.Type_Id{ct.TYPE_BOOLEAN})

	// Relation mismatch check (fails fast on `value` / call signature).
	testing.expect(t, !is_type_assignable_to(c, ref_num, ref_str), "BigCallable<number> must NOT assign to BigCallable<string>")
	h_num := ct.store_header(&c.store, ref_num)
	obj_num := ct.store_object(&c.store, ref_num)
	testing.expect(
		t,
		h_num != nil && (.Members_Resolved not_in h_num.object_flags),
		"lazy _relate_object_members must NOT eagerly set .Members_Resolved on BigCallable<number>",
	)
	testing.expectf(
		t,
		len(ct.object_props(&c.store, obj_num)) < 10,
		"lazy _relate_object_members must not materialize all 51 props, got %d",
		len(ct.object_props(&c.store, obj_num)),
	)

	// Relate `BigCallable<boolean>` against a callable-only target `{ (input: boolean): boolean }`:
	// verifies lazy call-signature path succeeds WITHOUT materializing ANY of the 50 methods!
	callable_only, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	bool_param := [1]ct.Param_Info{{name = intern_str(c, "input"), type_id = ct.TYPE_BOOLEAN}}
	bool_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
		params        = bool_param[:],
		return_type   = ct.TYPE_BOOLEAN,
		min_arg_count = 1,
	})
	_ = ct.object_add_call_sig(&c.store, callable_only, bool_sig)
	testing.expect(t, is_type_assignable_to(c, ref_bool, callable_only), "BigCallable<boolean> must assign to (input: boolean) => boolean")

	h_bool := ct.store_header(&c.store, ref_bool)
	obj_bool := ct.store_object(&c.store, ref_bool)
	testing.expect(
		t,
		h_bool != nil && (.Members_Resolved not_in h_bool.object_flags),
		"call-signature relation must NOT eagerly resolve BigCallable<boolean>",
	)
	testing.expect_value(t, len(ct.object_props(&c.store, obj_bool)), 0)

	// Also test lazy index-signature relation on a fresh `BigIndexed<number>` against `{ [k: string]: string }`:
	big_idx_sym := _wc2a_find_global_sym(c, "BigIndexed")
	big_idx_base := get_declared_type_of_symbol(c, big_idx_sym)
	ref_idx_num, _ := ct.make_type_reference(&c.store, big_idx_base, []ct.Type_Id{ct.TYPE_NUMBER})

	idx_str_target, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = ct.object_add_index_info(&c.store, idx_str_target, ct.Index_Info{key_type = ct.TYPE_STRING, value_type = ct.TYPE_STRING})
	testing.expect(t, !is_type_assignable_to(c, ref_idx_num, idx_str_target), "BigIndexed<number> must NOT assign to { [k: string]: string }")

	h_idx := ct.store_header(&c.store, ref_idx_num)
	obj_idx := ct.store_object(&c.store, ref_idx_num)
	testing.expect(
		t,
		h_idx != nil && (.Members_Resolved not_in h_idx.object_flags),
		"index-signature relation must NOT eagerly materialize BigIndexed<number>",
	)
	testing.expect_value(t, len(ct.object_props(&c.store, obj_idx)), 0)

	// Verify `_infer_to_object` on a fresh `BigCallable<bigint>` against `{ (input: T): T }`
	// infers `bigint` WITHOUT eagerly materializing ANY of the 51 properties/methods!
	ref_infer_src, _ := ct.make_type_reference(&c.store, big_call_base, []ct.Type_Id{ct.TYPE_BIGINT})
	tp_t, _ := ct.make_type_param(&c.store)
	infer_tgt, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	tp_param := [1]ct.Param_Info{{name = intern_str(c, "input"), type_id = tp_t}}
	tp_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
		params        = tp_param[:],
		return_type   = tp_t,
		min_arg_count = 1,
	})
	_ = ct.object_add_call_sig(&c.store, infer_tgt, tp_sig)

	infos := [1]Inference_Info{{type_param = tp_t, priority = INFERENCE_PRIORITY_MAX, top_level = true, implied_arity = -1}}
	defer {
		if infos[0].candidates.allocator.procedure != nil {
			delete(infos[0].candidates)
		}
		if infos[0].contra_candidates.allocator.procedure != nil {
			delete(infos[0].contra_candidates)
		}
	}
	_infer_types_entry(c, infos[:], ref_infer_src, infer_tgt, u16(Inference_Priority.Direct), false)
	testing.expect(t, len(infos[0].candidates) > 0, "_infer_to_object must infer T from lazy call sig")
	if len(infos[0].candidates) > 0 {
		testing.expect_value(t, infos[0].candidates[0], ct.TYPE_BIGINT)
	}
	h_inf := ct.store_header(&c.store, ref_infer_src)
	obj_inf := ct.store_object(&c.store, ref_infer_src)
	testing.expect(
		t,
		h_inf != nil && (.Members_Resolved not_in h_inf.object_flags),
		"lazy _infer_to_object must NOT eagerly set .Members_Resolved",
	)
	testing.expect_value(t, len(ct.object_props(&c.store, obj_inf)), 0)
}

// =============================================================================
// 4. Fused Single-Pass `is_deeply_nested_type`
// =============================================================================

@(test)
test_wave_c2a_fused_is_deeply_nested_type :: proc(t: ^testing.T) {
	res := _wc2a_check(`
interface WrapA<T> { next: WrapB<WrapA<T>>; }
interface WrapB<T> { next: WrapC<WrapB<T>>; }
interface WrapC<T> { next: WrapA<WrapC<T>>; }

declare let a: WrapA<number>;
declare let b: WrapA<string>;
a = b;
`)
	defer check_memory_result_destroy(&res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Verify direct expanding sequence triggers single-pass count check, and finite
	// non-expanding refs do NOT trigger false positives.
	a_base := get_declared_type_of_symbol(c, _wc2a_find_global_sym(c, "WrapA"))
	b_base := get_declared_type_of_symbol(c, _wc2a_find_global_sym(c, "WrapB"))
	c_base := get_declared_type_of_symbol(c, _wc2a_find_global_sym(c, "WrapC"))

	r1, _ := ct.make_type_reference(&c.store, a_base, []ct.Type_Id{ct.TYPE_NUMBER})
	r2, _ := ct.make_type_reference(&c.store, b_base, []ct.Type_Id{r1})
	r3, _ := ct.make_type_reference(&c.store, c_base, []ct.Type_Id{r2})
	r4, _ := ct.make_type_reference(&c.store, a_base, []ct.Type_Id{r3})
	r5, _ := ct.make_type_reference(&c.store, b_base, []ct.Type_Id{r4})

	stack := [4]ct.Type_Id{r1, r2, r3, r4}
	keys := [4]u64{RELATER_KEY_UNSET, RELATER_KEY_UNSET, RELATER_KEY_UNSET, RELATER_KEY_UNSET}
	testing.expect(t, is_deeply_nested_type(c, r5, stack[:], 3, keys[:]), "expanding 4-frame wrapper chain must trigger guard")

	// Unwrapping (strictly decreasing Type_Id) must NOT trigger the expanding guard.
	unwrap_stack := [4]ct.Type_Id{r5, r4, r3, r2}
	unwrap_keys := [4]u64{RELATER_KEY_UNSET, RELATER_KEY_UNSET, RELATER_KEY_UNSET, RELATER_KEY_UNSET}
	testing.expect(t, !is_deeply_nested_type(c, r1, unwrap_stack[:], 3, unwrap_keys[:]), "unwrapping finite wrapper chain must NOT trigger guard")
}
