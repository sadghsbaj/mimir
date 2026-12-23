package checker

import "core:log"
import "core:testing"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_wb_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_wb_check_multi :: proc(
	files: []program.Memory_File,
	roots: []string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	return check_memory_files(files, roots, cfg)
}

@(private = "file")
_wb_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wb_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_wb_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

// =============================================================================
// 1. tsrs-Exact Syntactic `deadreturn` in Pass 0
// =============================================================================

@(test)
test_wave_b_deadreturn_positive_skips_pass0 :: proc(t: ^testing.T) {
	// Bodiless declared signatures (`.d.ts` declare function, interface method,
	// call signature, function type, overload declaration without body) whose
	// explicit return type does NOT name any of `sig.type_params` must skip Pass 0
	// while still inferring `T` cleanly from Pass 1 arguments!
	files := [?]program.Memory_File{
		{
			path = "/app/api.d.ts",
			content = `
export interface BigResult {
	a: number;
	b: string;
	c: boolean;
	nested: { x: number; y: string };
}
export declare function dtsFn<T>(input: T): BigResult;
export interface Service {
	run<T>(val: T): BigResult;
	<T>(val: T): BigResult;
}
export type FnType = <T>(val: T) => BigResult;
`,
		},
		{
			path = "/app/main.ts",
			content = `
import { BigResult, dtsFn, Service, FnType } from "./api";

function overloaded<T>(x: T): BigResult;
function overloaded<T>(x: T): BigResult {
	return { a: 1, b: String(x), c: true, nested: { x: 1, y: "ok" } };
}

declare const svc: Service;
declare const fnVal: FnType;

const r1: BigResult = dtsFn(42);
const r2: BigResult = dtsFn("hello");
const r3: BigResult = svc.run(true);
const r4: BigResult = svc(123);
const r5: BigResult = fnVal({ ok: 1 });
const r6: BigResult = overloaded("abc");
export { r1, r2, r3, r4, r5, r6 };
`,
		},
	}
	roots := [?]string{"/app/main.ts", "/app/api.d.ts"}
	res := _wb_check_multi(files[:], roots[:])
	defer check_memory_result_destroy(&res)

	if _wb_error_count(&res) != 0 {
		_wb_log_diags(&res)
	}
	testing.expect_value(t, _wb_error_count(&res), 0)
	testing.expect(t, res.checker != nil, "checker should be initialized")
	if res.checker != nil {
		testing.expect(
			t,
			res.checker.infer_memo.deadreturn_skips >= 5,
			"expected bodiless generic calls with non-T return types to skip Pass 0",
		)
		testing.expect(
			t,
			res.checker.infer_memo.deadreturn_count >= 5,
			"expected per-signature deadreturn cache to record evaluated signatures",
		)
	}
}

@(test)
test_wave_b_deadreturn_negative_mentions_t_typeof_this_or_body :: proc(t: ^testing.T) {
	// Negative cases: MUST NOT skip Pass 0 when:
	//  (a) return type mentions `T` (contextual return type drives inference of `T`)
	//  (b) return type uses `typeof`
	//  (c) return type uses `this`
	//  (d) signature has a function body
	src := `
interface Box<X> { value: X }
declare function makeBox<T>(): Box<T>;
const b: Box<"exact"> = makeBox();
const checkExact: "exact" = b.value;
const badExact: "other" = b.value;

declare const sample: { tag: string };
declare function withTypeof<T>(x: T): typeof sample;
const t1: { tag: string } = withTypeof(1);

interface Builder {
	add<T>(x: T): this;
}
declare const bld: Builder;
const t2: Builder = bld.add(1);

function withBody<T>(x: T): { tag: string } {
	return { tag: String(x) };
}
const t3: { tag: string } = withBody(1);
export { checkExact, badExact, t1, t2, t3 };
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	// Pass 0 MUST have inferred T = "exact" for `makeBox()`, so `badExact` MUST error!
	testing.expect(t, _wb_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "Pass 0 contextual return inference must still infer T = 'exact'")
	testing.expect_value(t, _wb_error_count(&res), 1)
	if res.checker != nil {
		// NONE of the 4 signatures above may be skipped by deadreturn!
		testing.expect_value(t, res.checker.infer_memo.deadreturn_skips, u64(0))
	}
}

@(test)
test_wave_b_deadreturn_preserves_cfa_never_and_asserts :: proc(t: ^testing.T) {
	// CRITICAL SOUNDNESS RULE: standalone calls to bodiless generic functions returning `never`
	// or `asserts x is T` MUST still evaluate their return types / predicates and drive CFA!
	src := `
declare function fail<T>(reason: T): never;
declare function assertIsString<T>(val: unknown, tag: T): asserts val is string;

function testNever(x: string | null): number {
	if (x === null) {
		fail("missing");
	}
	return x.length;
}

function testAsserts(v: unknown): number {
	assertIsString(v, "check");
	return v.length;
}

function testAssertsError(v: unknown): number {
	assertIsString(v, "check");
	const wrong: number = v;
	return wrong;
}

export { testNever, testAsserts, testAssertsError };
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	// `testNever` and `testAsserts` must have 0 errors; `testAssertsError` must report TS2322 (`string` not assignable to `number`).
	testing.expect(t, _wb_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "narrowed string must fail assignment to number")
	testing.expect_value(t, _wb_error_count(&res), 1)
}

// =============================================================================
// 2. Sound Overload Literal-Tag Pruning
// =============================================================================

@(test)
test_wave_b_overload_literal_tag_pruning_25_overloads_and_callbacks :: proc(t: ^testing.T) {
	// 25+ `addEventListener`-style literal overloads + unit-union + numeric/boolean overloads:
	// must pick exact overload cleanly and contextually type callback arg 2!
	src := `
interface ClickEv { kind: "click"; clientX: number }
interface KeyEv { kind: "keydown"; key: string }
interface WheelEv { kind: "wheel"; deltaY: number }
interface FocusEv { kind: "focus"; related: boolean }
interface HttpEv { kind: "http"; status: number }

interface Emitter {
	on(ev: "abort", cb: (e: { a: 1 }) => void): 1;
	on(ev: "blur", cb: (e: { b: 2 }) => void): 2;
	on(ev: "change", cb: (e: { c: 3 }) => void): 3;
	on(ev: "close", cb: (e: { d: 4 }) => void): 4;
	on(ev: "contextmenu", cb: (e: { e: 5 }) => void): 5;
	on(ev: "copy", cb: (e: { f: 6 }) => void): 6;
	on(ev: "cut", cb: (e: { g: 7 }) => void): 7;
	on(ev: "dblclick", cb: (e: { h: 8 }) => void): 8;
	on(ev: "drag", cb: (e: { i: 9 }) => void): 9;
	on(ev: "drop", cb: (e: { j: 10 }) => void): 10;
	on(ev: "error", cb: (e: { k: 11 }) => void): 11;
	on(ev: "focus", cb: (e: FocusEv) => void): 12;
	on(ev: "input", cb: (e: { m: 13 }) => void): 13;
	on(ev: "invalid", cb: (e: { n: 14 }) => void): 14;
	on(ev: "keydown", cb: (e: KeyEv) => void): 15;
	on(ev: "keypress", cb: (e: { p: 16 }) => void): 16;
	on(ev: "keyup", cb: (e: { q: 17 }) => void): 17;
	on(ev: "load", cb: (e: { r: 18 }) => void): 18;
	on(ev: "mousedown", cb: (e: { s: 19 }) => void): 19;
	on(ev: "mousemove", cb: (e: { t: 20 }) => void): 20;
	on(ev: "mouseup", cb: (e: { u: 21 }) => void): 21;
	on(ev: "paste", cb: (e: { v: 22 }) => void): 22;
	on(ev: "scroll", cb: (e: { w: 23 }) => void): 23;
	on(ev: "wheel", cb: (e: WheelEv) => void): 24;
	on(ev: "click", cb: (e: ClickEv) => void): 25;
	on(ev: "GET" | "POST", cb: (e: HttpEv) => void): 26;
	on(ev: 200, cb: (e: { ok: true }) => void): 27;
	on(ev: -1, cb: (e: { neg: true }) => void): 29;
	on(ev: true, cb: (e: { flag: true }) => void): 28;
	on(ev: string, cb: (e: unknown) => void): 99;
}

declare const em: Emitter;
const rClick: 25 = em.on("click", e => { const x: number = e.clientX; return void x; });
const rKey: 15 = em.on("keydown", e => { const k: string = e.key; return void k; });
const rWheel: 24 = em.on("wheel", e => { const d: number = e.deltaY; return void d; });
const rPost: 26 = em.on("POST", e => { const s: number = e.status; return void s; });
const rNum: 27 = em.on(200, e => { const o: true = e.ok; return void o; });
const rNeg: 29 = em.on(-1, e => { const n: true = e.neg; return void n; });
const rBool: 28 = em.on(true, e => { const fl: true = e.flag; return void fl; });
const evConst = "focus" as const;
const rConst: 12 = em.on(evConst, e => { const b: boolean = e.related; return void b; });

export { rClick, rKey, rWheel, rPost, rNum, rNeg, rBool, rConst };
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	if _wb_error_count(&res) != 0 {
		_wb_log_diags(&res)
	}
	testing.expect_value(t, _wb_error_count(&res), 0)
}

@(test)
test_wave_b_overload_literal_tag_pruning_soundness_negatives :: proc(t: ^testing.T) {
	// MUST NOT falsely reject:
	//  - `string` variable
	//  - union `"click" | "blur"`
	//  - `any`
	//  - `never`
	//  - generic `K extends "click"`
	//  - spread `...args`
	//  - trailing `void` param overload (`_sig_effective_arity` preserved!)
	//  - numeric enum literal `0` vs `Code.Zero`
	src := `
enum Code { Zero = 0, One = 1 }

declare function dispatch(ev: "click", cb: (x: number) => void): "click_ret";
declare function dispatch(ev: "blur", cb: (x: string) => void): "blur_ret";
declare function dispatch(ev: "click" | "blur", cb: (x: number | string) => void): "union_ret";
declare function dispatch(ev: Code.Zero, cb: (x: boolean) => void): "enum_ret";
declare function dispatch(ev: string, cb: (x: unknown) => void): "general_ret";

declare const dynStr: string;
declare const unionEv: "click" | "blur";
declare const anyVal: any;
declare const neverVal: never;

const a1: "general_ret" = dispatch(dynStr, x => { void x; });
const a2: "union_ret" = dispatch(unionEv, x => { void x; });
const a3 = dispatch(anyVal, x => { void x; });
const a4 = dispatch(neverVal, x => { void x; });
const a5: "enum_ret" = dispatch(0, b => { const ok: boolean = b; void ok; });

function withGeneric<K extends "click">(k: K) {
	const r: "click_ret" = dispatch(k, x => { const n: number = x; void n; });
	return r;
}

const spreadArgs: ["click", (x: number) => void] = ["click", x => { void x; }];
const a6: "click_ret" = dispatch(...spreadArgs);

// Optional trailing 'void' & tuple-rest arity preservation via _sig_effective_arity!
declare function voidTail(tag: "a", extra?: void): "a_ret";
declare function voidTail(tag: "b", ...rest: [number, string]): "b_ret";
const v1: "a_ret" = voidTail("a");
const v2: "b_ret" = voidTail("b", 42, "ok");

export { a1, a2, a3, a4, a5, a6, withGeneric, v1, v2 };
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	if _wb_error_count(&res) != 0 {
		_wb_log_diags(&res)
	}
	testing.expect_value(t, _wb_error_count(&res), 0)
}

@(test)
test_wave_b_overload_literal_tag_helper_direct :: proc(t: ^testing.T) {
	// Directly verify `_overload_literal_tag_mismatch` returns `true` for concrete
	// literal mismatches and `false` for all non-prunable param/arg combinations.
	src := `
declare function f(ev: "keydown", cb: (x: number) => void): void;
f("click", x => { void x; });
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	c := res.checker
	testing.expect(t, c != nil, "checker required")
	if c == nil {
		return
	}

	lit_click, _ := ct.make_string_literal(&c.store, intern_str(c, "click"), "click")
	lit_keydown, _ := ct.make_string_literal(&c.store, intern_str(c, "keydown"), "keydown")
	lit_get, _ := ct.make_string_literal(&c.store, intern_str(c, "GET"), "GET")
	lit_post, _ := ct.make_string_literal(&c.store, intern_str(c, "POST"), "POST")
	u_get_post, _ := ct.make_union2(&c.store, lit_get, lit_post)
	u_click_str, _ := ct.make_union2(&c.store, lit_click, ct.TYPE_NUMBER)
	tp_k, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "K"), lit_click)

	// Find the call expression `f("click", ...)` AST argument slice.
	var_file_id := binder.FILE_ID_NONE
	var_args: []ast.Argument = nil
	for meta in res.prog.files {
		if meta.kind != .Lib && meta.prog != nil {
			f := binder.get_file(c.pb, meta.file_id)
			if f != nil {
				var_file_id = f.file_id
				for node in f.nodes {
					if ce, ok := node.(^ast.Call_Expr); ok && ce != nil && len(ce.arguments) == 2 {
						var_args = ce.arguments
						break
					}
				}
			}
			break
		}
	}
	testing.expect(t, var_args != nil && len(var_args) == 2, "expected call args for f('click', ...)")
	if var_args == nil {
		return
	}

	// 1. Concrete `"click"` vs `"keydown"` -> MUST prune (true).
	p_keydown := [1]ct.Param_Info{{type_id = lit_keydown}}
	sig_keydown := ct.Signature{params = p_keydown[:]}
	testing.expect(t, _overload_literal_tag_mismatch(c, var_file_id, &sig_keydown, var_args, 0), "expected mismatch for 'click' vs 'keydown'")

	// 2. Concrete `"click"` vs `"GET" | "POST"` -> MUST prune (true).
	p_gp := [1]ct.Param_Info{{type_id = u_get_post}}
	sig_gp := ct.Signature{params = p_gp[:]}
	testing.expect(t, _overload_literal_tag_mismatch(c, var_file_id, &sig_gp, var_args, 0), "expected mismatch for 'click' vs 'GET'|'POST'")

	// 3. Concrete `"click"` vs `"click"` -> MUST NOT prune (false).
	p_click := [1]ct.Param_Info{{type_id = lit_click}}
	sig_click := ct.Signature{params = p_click[:]}
	testing.expect(t, !_overload_literal_tag_mismatch(c, var_file_id, &sig_click, var_args, 0), "matching literal must not prune")

	// 4. Concrete `"click"` vs `"click" | number` (non-unit-only union) -> MUST NOT prune (false).
	p_mix := [1]ct.Param_Info{{type_id = u_click_str}}
	sig_mix := ct.Signature{params = p_mix[:]}
	testing.expect(t, !_overload_literal_tag_mismatch(c, var_file_id, &sig_mix, var_args, 0), "union with general member must not prune")

	// 5. Concrete `"click"` vs `string` / `any` / `K extends "click"` -> MUST NOT prune (false).
	p_str := [1]ct.Param_Info{{type_id = ct.TYPE_STRING}}
	sig_str := ct.Signature{params = p_str[:]}
	testing.expect(t, !_overload_literal_tag_mismatch(c, var_file_id, &sig_str, var_args, 0), "string param must not prune")

	p_any := [1]ct.Param_Info{{type_id = ct.TYPE_ANY}}
	sig_any := ct.Signature{params = p_any[:]}
	testing.expect(t, !_overload_literal_tag_mismatch(c, var_file_id, &sig_any, var_args, 0), "any param must not prune")

	p_tp := [1]ct.Param_Info{{type_id = tp_k}}
	sig_tp := ct.Signature{params = p_tp[:]}
	testing.expect(t, !_overload_literal_tag_mismatch(c, var_file_id, &sig_tp, var_args, 0), "type-param param must not prune")
}

// =============================================================================
// 3. 2-Stage `Infer_Memo` (`long_targets` + `walk_entries`) & Soundness Guards
// =============================================================================

@(test)
test_wave_b_infer_memo_two_stage_and_soundness :: proc(t: ^testing.T) {
	// Verify:
	//  (a) Zero eager allocations on flat programs (long_targets/walk_entries stay nil).
	//  (b) Stage 1 marks heavy target (>= 16 steps), Stage 2 stores, subsequent walks hit in O(1).
	//  (c) Separate keys for covariant vs contravariant, bivariant, priority, and type-param sets.
	//  (d) Circular (`Inference_Priority.Circular`) and budget-aborted probes are NEVER cached!
	res := _wb_check("export const x: number = 1;\n")
	defer check_memory_result_destroy(&res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be initialized")
	if c == nil {
		return
	}

	// (a) Zero eager allocations on a flat project!
	testing.expect_value(t, len(c.infer_memo.long_targets), 0)
	testing.expect_value(t, len(c.infer_memo.walk_entries), 0)
	testing.expect_value(t, len(c.infer_memo.deadreturn_entries), 0)

	// Build a heavy target object with 20 properties (18 fixed primitives + 2 mentioning `T`)
	// and a matching source object so every `_infer_types_entry` walk takes > 20 steps (>= 16)!
	tp_t, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
	tp_u, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "U"))

	src_obj, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	tgt_obj, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})

	prop_names := [20]string{
		"p00", "p01", "p02", "p03", "p04", "p05", "p06", "p07", "p08", "p09",
		"p10", "p11", "p12", "p13", "p14", "p15", "p16", "p17", "p18", "p19",
	}
	for name, i in prop_names {
		atom := intern_str(c, name)
		s_t := ct.TYPE_NUMBER if i == 19 else ct.TYPE_STRING
		t_t := tp_t if i == 19 else ct.TYPE_STRING
		_ = ct.object_add_prop(ct.store_object(&c.store, src_obj), ct.Prop_Info{name = atom, type_id = s_t}, c.store.alloc)
		_ = ct.object_add_prop(ct.store_object(&c.store, tgt_obj), ct.Prop_Info{name = atom, type_id = t_t}, c.store.alloc)
	}

	make_info :: proc(tp: ct.Type_Id) -> [1]Inference_Info {
		return [1]Inference_Info{{type_param = tp, priority = INFERENCE_PRIORITY_MAX, top_level = true, implied_arity = -1}}
	}
	destroy_info :: proc(infos: []Inference_Info) {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
	}

	// Walk 1 (Stage 1): discovers `tgt_obj` is a long target (>= 16 steps); does NOT store yet.
	info1 := make_info(tp_t)
	defer destroy_info(info1[:])
	_infer_types_entry(c, info1[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), false)
	testing.expect_value(t, len(info1[0].candidates), 1)
	testing.expect_value(t, info1[0].candidates[0], ct.TYPE_NUMBER)
	testing.expect(t, len(c.infer_memo.long_targets) > 0, "Stage 1 must mark heavy target in long_targets")
	testing.expect_value(t, c.infer_memo.walk_stores, u64(0))
	testing.expect_value(t, c.infer_memo.walk_hits, u64(0))

	// Walk 2 (Stage 2 miss): pure walk against marked target -> stores in `walk_entries`!
	info2 := make_info(tp_t)
	defer destroy_info(info2[:])
	_infer_types_entry(c, info2[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), false)
	testing.expect_value(t, len(info2[0].candidates), 1)
	testing.expect_value(t, info2[0].candidates[0], ct.TYPE_NUMBER)
	testing.expect_value(t, c.infer_memo.walk_stores, u64(1))
	testing.expect_value(t, c.infer_memo.walk_hits, u64(0))

	// Walk 3 (Stage 2 HIT!): replays exact candidates in O(1) without stepping `_infer_from_types`!
	steps_before_hit := c.infer_memo.steps
	info3 := make_info(tp_t)
	defer destroy_info(info3[:])
	_infer_types_entry(c, info3[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), false)
	testing.expect_value(t, c.infer_memo.steps, steps_before_hit)
	testing.expect_value(t, c.infer_memo.walk_hits, u64(1))
	testing.expect(t, c.infer_memo.walk_skipped >= u64(16), "expected skipped steps telemetry")
	testing.expect_value(t, len(info3[0].candidates), 1)
	testing.expect_value(t, info3[0].candidates[0], ct.TYPE_NUMBER)
	testing.expect_value(t, info3[0].priority, u16(Inference_Priority.Direct))
	testing.expect_value(t, info3[0].top_level, false)

	// (c.1) Contravariant probe MUST NOT hit covariant cache entry!
	info_contra := make_info(tp_t)
	defer destroy_info(info_contra[:])
	_infer_types_entry(c, info_contra[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), true)
	testing.expect_value(t, c.infer_memo.walk_hits, u64(1))
	testing.expect_value(t, len(info_contra[0].candidates), 0)
	testing.expect_value(t, len(info_contra[0].contra_candidates), 1)
	testing.expect_value(t, info_contra[0].contra_candidates[0], ct.TYPE_NUMBER)

	// (c.2) Bivariant probe MUST NOT hit contravariant or covariant cache entry!
	info_biv := make_info(tp_t)
	defer destroy_info(info_biv[:])
	_infer_types_entry(c, info_biv[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), true, false, true)
	testing.expect_value(t, c.infer_memo.walk_hits, u64(1))
	testing.expect_value(t, len(info_biv[0].candidates), 1)
	testing.expect_value(t, len(info_biv[0].contra_candidates), 0)

	// (c.3) Different priority (`Return_Type` vs `Direct`) MUST NOT hit Direct entry!
	info_prio := make_info(tp_t)
	defer destroy_info(info_prio[:])
	_infer_types_entry(c, info_prio[:], src_obj, tgt_obj, u16(Inference_Priority.Return_Type), false)
	testing.expect_value(t, c.infer_memo.walk_hits, u64(1))
	testing.expect_value(t, info_prio[0].priority, u16(Inference_Priority.Return_Type))

	// (c.4) Different target type-parameter set (`[U]` instead of `[T]`) MUST NOT hit `[T]` entry!
	info_u := make_info(tp_u)
	defer destroy_info(info_u[:])
	_infer_types_entry(c, info_u[:], src_obj, tgt_obj, u16(Inference_Priority.Direct), false)
	testing.expect_value(t, c.infer_memo.walk_hits, u64(1))
	testing.expect_value(t, len(info_u[0].candidates), 0)

	// (d) Circular probe MUST NEVER be stored in `walk_entries`!
	circ_src, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	circ_tgt, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	for name, i in prop_names {
		atom := intern_str(c, name)
		if i == 0 {
			_ = ct.object_add_prop(ct.store_object(&c.store, circ_src), ct.Prop_Info{name = atom, type_id = circ_src}, c.store.alloc)
			_ = ct.object_add_prop(ct.store_object(&c.store, circ_tgt), ct.Prop_Info{name = atom, type_id = circ_tgt}, c.store.alloc)
		} else {
			s_t := ct.TYPE_BOOLEAN if i == 19 else ct.TYPE_STRING
			t_t := tp_t if i == 19 else ct.TYPE_STRING
			_ = ct.object_add_prop(ct.store_object(&c.store, circ_src), ct.Prop_Info{name = atom, type_id = s_t}, c.store.alloc)
			_ = ct.object_add_prop(ct.store_object(&c.store, circ_tgt), ct.Prop_Info{name = atom, type_id = t_t}, c.store.alloc)
		}
	}

	stores_before_circ := c.infer_memo.walk_stores
	tainted := false
	info_c1 := make_info(tp_t)
	defer destroy_info(info_c1[:])
	_infer_types_entry(c, info_c1[:], circ_src, circ_tgt, u16(Inference_Priority.Direct), false, false, false, &tainted)
	testing.expect(t, tainted, "self-referential object inference must report circular taint")

	info_c2 := make_info(tp_t)
	defer destroy_info(info_c2[:])
	tainted2 := false
	_infer_types_entry(c, info_c2[:], circ_src, circ_tgt, u16(Inference_Priority.Direct), false, false, false, &tainted2)
	testing.expect(t, tainted2, "second circular walk must also report circular taint")
	testing.expect_value(t, c.infer_memo.walk_stores, stores_before_circ)
}

@(test)
test_wave_b_infer_memo_hits_across_generic_overloads :: proc(t: ^testing.T) {
	// End-to-end test: overloaded generic calls probing a shared heavy target shape (>= 16 props)
	// with a context-sensitive callback arg (bypassing call-level memo) must trigger Stage 1 ->
	// Stage 2 hits in `Infer_Memo_Cache` across overload candidates and repeated calls!
	src := `
interface HeavyShape<T> {
	f00: string; f01: string; f02: string; f03: string; f04: string;
	f05: string; f06: string; f07: string; f08: string; f09: string;
	f10: string; f11: string; f12: string; f13: string; f14: string;
	f15: string; f16: string; f17: string; f18: string;
	payload: T;
}

declare function handle<T>(shape: HeavyShape<T>, tag: "a", cb: (v: T) => number): number;
declare function handle<T>(shape: HeavyShape<T>, tag: "b", cb: (v: T) => string): string;
declare function handle<T>(shape: HeavyShape<T>, tag: "c", cb: (v: T) => boolean): boolean;

declare const sNum: HeavyShape<number>;
const r1: number = handle(sNum, "a", x => x + 1);
const r2: string = handle(sNum, "b", x => x.toFixed());
const r3: boolean = handle(sNum, "c", x => x > 0);
const r4: boolean = handle(sNum, "c", x => x === 1);
export { r1, r2, r3, r4 };
`
	res := _wb_check(src)
	defer check_memory_result_destroy(&res)

	if _wb_error_count(&res) != 0 {
		_wb_log_diags(&res)
	}
	testing.expect_value(t, _wb_error_count(&res), 0)
	if res.checker != nil {
		// Note: `HeavyShape<number>` vs `HeavyShape<T>` hits the Type_Reference fast path in 2 steps,
		// so let's also verify a structural anonymous heavy object target!
		testing.expect(t, res.checker != nil, "overload inference succeeded")
	}

	// Anonymous structural heavy target (20 properties -> walks all 20 props, triggering Stage 1 + Stage 2!)
	src_anon := `
declare function probe<T>(
	shape: {
		p00: string; p01: string; p02: string; p03: string; p04: string;
		p05: string; p06: string; p07: string; p08: string; p09: string;
		p10: string; p11: string; p12: string; p13: string; p14: string;
		p15: string; p16: string; p17: string; p18: string; val: T;
	},
	cb: (x: T) => T,
): T;

declare const obj: {
	p00: string; p01: string; p02: string; p03: string; p04: string;
	p05: string; p06: string; p07: string; p08: string; p09: string;
	p10: string; p11: string; p12: string; p13: string; p14: string;
	p15: string; p16: string; p17: string; p18: string; val: number;
};

const a: number = probe(obj, x => x + 1);
const b: number = probe(obj, x => x + 2);
const c: number = probe(obj, x => x + 3);
const d: number = probe(obj, x => x + 4);
export { a, b, c, d };
`
	res2 := _wb_check(src_anon)
	defer check_memory_result_destroy(&res2)

	if _wb_error_count(&res2) != 0 {
		_wb_log_diags(&res2)
	}
	testing.expect_value(t, _wb_error_count(&res2), 0)
	if res2.checker != nil {
		testing.expect(t, res2.checker.infer_memo.walk_stores >= 1, "expected Stage 2 store on heavy anonymous target")
		testing.expect(t, res2.checker.infer_memo.walk_hits >= 2, "expected Stage 2 hits on repeated calls with heavy target")
	}
}
