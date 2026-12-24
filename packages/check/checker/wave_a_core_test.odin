package checker

import "core:log"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_wa_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_wa_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wa_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

// =============================================================================
// 1. Per-Statement / Per-Expression Instantiation Budget & Zero Relater Bump
// =============================================================================

@(test)
test_wave_a_per_statement_budget_reset_no_poisoning :: proc(t: ^testing.T) {
	// Statements inside a function body must each get a fresh instantiation budget and
	// complexity emission state: an exhausted budget before statement 1 must NOT poison
	// statement 2 or suppress diagnostics on statement 3.
	src := `
function run() {
	const ok1: number = 1;
	const ok2: string = "hello";
	const bad: number = "not-a-number";
	return ok1 + ok2.length + bad;
}
`
	res := _wa_check(src)
	defer check_memory_result_destroy(&res)

	testing.expect(t, _wa_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "real mismatch inside function must be reported")

	// Directly simulate a poisoned counter before calling `check_stmt` on the first top-level statement.
	c := res.checker
	testing.expect(t, c != nil, "checker should be initialized")
	if c == nil {
		return
	}
	f := binder.get_file(c.pb, binder.File_Id(1))
	for meta in res.prog.files {
		if meta.kind != .Lib && meta.prog != nil {
			f = binder.get_file(c.pb, meta.file_id)
			break
		}
	}
	testing.expect(t, f != nil && f.program != nil && len(f.program.body) > 0, "expected user AST body")
	if f == nil || f.program == nil || len(f.program.body) == 0 {
		return
	}

	c.instantiation_count = INSTANTIATION_COUNT_BUDGET + 500
	c.complexity_limit_emitted = true
	check_stmt(c, f.file_id, f.program.body[0])
	testing.expect(t, c.instantiation_count < INSTANTIATION_COUNT_BUDGET, "check_stmt must reset instantiation_count on entry")
	testing.expect(t, !c.complexity_limit_emitted, "check_stmt must reset complexity_limit_emitted on entry")

	// Verify relater checks do NOT burn instantiation_count (removed _bump_instantiation_budget in relater.odin).
	c.instantiation_count = 0
	s_obj, _ := ct.make_object_type(&c.store, {.Anonymous})
	t_obj, _ := ct.make_object_type(&c.store, {.Anonymous})
	_ = is_type_assignable_to(c, s_obj, t_obj)
	testing.expect_value(t, c.instantiation_count, 0)
}

// =============================================================================
// 2. Sound Recursion Guards: Unilateral Conditional Cutoff & General Object Soundness
// =============================================================================

@(test)
test_wave_a_deferred_conditional_unilateral_depth_cutoff :: proc(t: ^testing.T) {
	// (a) Infinitely expanding recursive deferred conditional on one side must terminate
	//     cleanly at depth 10 without hang or OOM.
	src_inf := `
type Box<T> = { value: T };
type InfCond<T> = T extends string ? InfCond<Box<T>> : InfCond<Box<T>>;

function testSource<T>(x: InfCond<T>): number {
	return x as unknown as number;
}
function testRelate<T>(a: InfCond<T>, b: { unrelated: boolean }) {
	const r1: typeof b = a;
	const r2: InfCond<T> = b;
	return [r1, r2];
}
`
	res_inf := _wa_check(src_inf)
	defer check_memory_result_destroy(&res_inf)
	// Must terminate quickly without crashing or leaking memory (diagnostic count is secondary for pathological InfCond).
	testing.expect(t, res_inf.checker != nil, "infinitely expanding deferred conditional must terminate cleanly")

	// (b) Valid deep recursive conditional (depth 5 < 10) must still evaluate accurately
	//     and catch genuine mismatches (zero false negatives!).
	src_valid := `
type Unwrap<T> = T extends { inner: infer U } ? Unwrap<U> : T;
type Nested5 = { inner: { inner: { inner: { inner: { inner: number } } } } };

const good: Unwrap<Nested5> = 42;
const bad: Unwrap<Nested5> = "wrong";
`
	res_valid := _wa_check(src_valid)
	defer check_memory_result_destroy(&res_valid)
	testing.expect(t, _wa_has_code(&res_valid, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "valid recursive conditional mismatch must still error")

	// (c) General structural object recursion with unilateral nesting must STILL catch deep
	//     property mismatches (proving we kept expanding_flags == 3 for objects, NOT unilateral!).
	src_obj := `
interface A { next: A; leaf: number; }
interface B { next: { next: { next: { leaf: string } } }; }

declare const a: A;
const bad: B = a;
`
	res_obj := _wa_check(src_obj)
	defer check_memory_result_destroy(&res_obj)
	testing.expect(t, _wa_has_code(&res_obj, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "unilateral object mismatch must still report TS2322")
}

// =============================================================================
// 3. Inference: invokeOnce Expanding Guard, Open-Addressed Visited & Raw Generic Shell
// =============================================================================

@(test)
test_wave_a_inference_invoke_once_and_raw_generic_shell :: proc(t: ^testing.T) {
	// (a) Coinductive expanding inference (`Deep<Deep<T>>` vs `Loop<U>`) must terminate cleanly:
	//     `tsc`/`tsgo` infers `U = number` (so `const checkNum: number = out` succeeds!) AND
	//     soundly rejects `extract(d)` with TS2345 on `next.val` (`Deep<number>` is not `number`),
	//     while `Wide<U> = { next: Wide<unknown>; val: U }` accepts `Deep<number>` with 0 errors!
	src_circ := `
type Deep<T> = { next: Deep<Deep<T>>; val: T };
type Loop<U> = { next: Loop<U>; val: U };
type Wide<U> = { next: Wide<unknown>; val: U };

declare function extract<U>(x: Loop<U>): U;
declare function extractWide<U>(x: Wide<U>): U;
declare const d: Deep<number>;
const out = extract(d);
const checkNum: number = out;
const okOut = extractWide(d);
const checkWide: number = okOut;
void checkNum; void checkWide;
`
	res_circ := _wa_check(src_circ)
	defer check_memory_result_destroy(&res_circ)
	testing.expect(t, _wa_has_code(&res_circ, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "Deep<number> must fail Loop<number> on next.val (tsc TS2345)")
	testing.expect(t, !_wa_has_code(&res_circ, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "coinductive expanding inference must terminate and infer U = number")

	// (b) Raw generic class/interface shell (`this` inside generic class) + subclass base-chain
	//     inheritance (`SubBox<number>` extends `BaseBox<number, string>`) must infer accurately.
	src_shell := `
class BaseBox<A, B> {
	a!: A;
	b!: B;
	clone(): BaseBox<A, B> {
		return unwrapBase(this);
	}
}
class SubBox<X> extends BaseBox<X, string> {
	extra!: boolean;
}
declare function unwrapBase<A, B>(box: BaseBox<A, B>): BaseBox<A, B>;
declare function firstArg<A, B>(box: BaseBox<A, B>): A;
declare function secondArg<A, B>(box: BaseBox<A, B>): B;

declare const sub: SubBox<number>;
const aVal: number = firstArg(sub);
const bVal: string = secondArg(sub);
const badA: string = firstArg(sub);
`
	res_shell := _wa_check(src_shell)
	defer check_memory_result_destroy(&res_shell)
	testing.expect(t, _wa_has_code(&res_shell, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "SubBox<number> -> BaseBox<A, B> must infer A = number and reject string")
	// Exactly 1 error (only `badA`, NOT `clone()`, `aVal`, or `bVal`!).
	err_count := 0
	for d in res_shell.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			err_count += 1
		}
	}
	if err_count != 1 {
		_wa_log_diags(&res_shell)
	}
	testing.expect_value(t, err_count, 1)

	// (c) Exercise inline-to-heap growth of Inference_State open-addressed visited table (> 16 pairs).
	src_large := `
interface BigTarget<T> {
	p0: { v: T }; p1: { v: T }; p2: { v: T }; p3: { v: T };
	p4: { v: T }; p5: { v: T }; p6: { v: T }; p7: { v: T };
	p8: { v: T }; p9: { v: T }; p10: { v: T }; p11: { v: T };
	p12: { v: T }; p13: { v: T }; p14: { v: T }; p15: { v: T };
	p16: { v: T }; p17: { v: T }; p18: { v: T }; p19: { v: T };
}
declare function takeBig<T>(x: BigTarget<T>): T;
declare const srcBig: {
	p0: { v: number }; p1: { v: number }; p2: { v: number }; p3: { v: number };
	p4: { v: number }; p5: { v: number }; p6: { v: number }; p7: { v: number };
	p8: { v: number }; p9: { v: number }; p10: { v: number }; p11: { v: number };
	p12: { v: number }; p13: { v: number }; p14: { v: number }; p15: { v: number };
	p16: { v: number }; p17: { v: number }; p18: { v: number }; p19: { v: number };
};
const bigRes: number = takeBig(srcBig);
`
	res_large := _wa_check(src_large)
	defer check_memory_result_destroy(&res_large)
	if res_large.has_errors {
		_wa_log_diags(&res_large)
	}
	testing.expect(t, res_large.ok, "large visited table spill must infer cleanly with zero leaks")
}

// =============================================================================
// 4. Template-Literal Scratch Buffer: Zero Arena Leak & Re-Entrant Correctness
// =============================================================================

@(test)
test_wave_a_template_literal_scratch_buffer_zero_arena_leak :: proc(t: ^testing.T) {
	// Functional & nested splicing check in TS source.
	src := "type Hex = \"0\" | \"1\" | \"2\" | \"3\" | \"4\" | \"5\" | \"6\" | \"7\" | \"8\" | \"9\" | \"a\" | \"b\" | \"c\" | \"d\" | \"e\" | \"f\";\n" +
		"type ByteHex = `${Hex}${Hex}`;\n" +
		"type Nested<T extends string> = `pre_${`mid_${T}`}_suf`;\n" +
		"const okByte: ByteHex = \"ff\";\n" +
		"const badByte: ByteHex = \"gg\";\n" +
		"const okNested: Nested<\"x\"> = \"pre_mid_x_suf\";\n"
	res := _wa_check(src)
	defer check_memory_result_destroy(&res)
	testing.expect(t, _wa_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "invalid hex byte must fail template literal union check")
	err_count := 0
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			err_count += 1
		}
	}
	if err_count != 1 {
		_wa_log_diags(&res)
	}
	testing.expect_value(t, err_count, 1)

	// Direct zero-arena-leak check: evaluate a 16x16=256 template literal cross-product twice.
	// On the second run (100% intern hits), `c.arena` usage MUST grow by 0 bytes!
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	digits := [16]string{"0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"}
	lit_ids: [16]ct.Type_Id
	for d, i in digits {
		atom := intern_str(c, d)
		lit_ids[i], _ = ct.make_string_literal(&c.store, atom, d)
	}
	hex_union, _ := ct.make_union(&c.store, lit_ids[:])

	texts := [3]string{"0x", "_", ""}
	slots := [2]ct.Type_Id{hex_union, hex_union}

	first := eval_template_literal_type(c, texts[:], slots[:])
	testing.expect(t, first != ct.TYPE_ERROR && first != ct.TYPE_NONE, "first template expansion must succeed")
	testing.expect_value(t, len(c.template_str_buf), 0)

	second := eval_template_literal_type(c, texts[:], slots[:])
	testing.expect_value(t, second, first)
	testing.expect_value(t, len(c.template_str_buf), 0)

	// Re-evaluating all 256 combinations via `_eval_single_template_literal` on already-interned
	// string literals must allocate 0 bytes in `c.arena` (all assembly uses reusable `template_str_buf`).
	used_before := arena.total_used(&c.arena)
	for a in lit_ids {
		for b in lit_ids {
			pair := [2]ct.Type_Id{a, b}
			lit := _eval_single_template_literal(c, texts[:], pair[:])
			testing.expect(t, lit != ct.TYPE_ERROR && lit != ct.TYPE_NONE, "interned literal hit must succeed")
		}
	}
	used_after := arena.total_used(&c.arena)

	testing.expect_value(t, len(c.template_str_buf), 0)
	testing.expect_value(t, used_after, used_before)
}

// =============================================================================
// 5. `_remap_mapper_targets` Actually Flattens Mapper (No Composite Bloat)
// =============================================================================

@(test)
test_wave_a_remap_mapper_targets_flattens_mapper :: proc(t: ^testing.T) {
	// End-to-end semantic test: nested generic conditional & mapped types instantiated across scopes.
	src := `
type InnerCond<T> = T extends string ? { kind: "str"; v: T } : { kind: "other"; v: T };
type WrapCond<U> = InnerCond<U>;
type InnerMapped<T> = { readonly [K in keyof T]: T[K] };
type WrapMapped<U> = InnerMapped<U>;

const c1: WrapCond<"abc"> = { kind: "str", v: "abc" };
const c2: WrapCond<number> = { kind: "other", v: 123 };
const m1: WrapMapped<{ a: number; b: string }> = { a: 1, b: "x" };
const badC: WrapCond<"abc"> = { kind: "other", v: "abc" };
`
	res := _wa_check(src)
	defer check_memory_result_destroy(&res)
	testing.expect(t, _wa_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "nested conditional mismatch must error")
	err_count := 0
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			err_count += 1
		}
	}
	if err_count != 1 {
		_wa_log_diags(&res)
	}
	testing.expect_value(t, err_count, 1)

	// Direct unit check on `instantiate_type`: remapping a deferred conditional whose
	// `data.mapper` maps `T -> U` under non-enclosing outer mapper `U -> V` must produce
	// a flat `Mapper_Simple(T -> V)`, NOT a `Mapper_Composite` chain!
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	// Pick two distinct real type parameter symbols from the parsed AST so `_mapper_sources_enclose_decl`
	// has authentic scope data: `WrapCond`'s `U` does NOT enclose `InnerCond`'s conditional decl!
	tp_t, _ := ct.make_type_param(&c.store)
	tp_u := ct.TYPE_NONE
	tp_v, _ := ct.make_type_param(&c.store)

	inner_cond_decl := binder.NODE_REF_NONE
	for sym_idx in 1 ..< len(c.pb.symbols) {
		sym := &c.pb.symbols[sym_idx]
		name := atom_str(c, sym.name)
		if name == "U" && binder.symbol_has_decls(sym) && tp_u == ct.TYPE_NONE {
			tp_u, _ = ct.make_type_param(&c.store, binder.Symbol_Id(sym_idx))
		}
		if name == "InnerCond" && binder.symbol_has_decls(sym) {
			inner_cond_decl = sym.first_decl
		}
	}

	testing.expect(t, inner_cond_decl != binder.NODE_REF_NONE && tp_u != ct.TYPE_NONE, "expected InnerCond decl and U param")
	if inner_cond_decl == binder.NODE_REF_NONE || tp_u == ct.TYPE_NONE {
		return
	}

	m_t_to_u, _ := ct.make_simple_mapper(&c.store, tp_t, tp_u)
	m_u_to_v, _ := ct.make_simple_mapper(&c.store, tp_u, tp_v)
	deferred_cond, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		decl            = inner_cond_decl,
		check_type      = tp_t,
		extends_type    = ct.TYPE_STRING,
		true_type       = ct.TYPE_NUMBER,
		false_type      = ct.TYPE_BOOLEAN,
		mapper          = m_t_to_u,
		is_distributive = true,
	})

	inst_cond := instantiate_type(c, deferred_cond, m_u_to_v)
	cd := ct.store_conditional(&c.store, inst_cond)
	testing.expect(t, cd != nil, "instantiated deferred conditional should remain conditional")
	if cd == nil {
		return
	}
	m_ptr := ct.store_mapper(&c.store, cd.mapper)
	testing.expect(t, m_ptr != nil, "remapped conditional should have a mapper")
	if m_ptr != nil {
		testing.expect_value(t, m_ptr.kind, ct.Mapper_Kind.Simple)
		if m_ptr.kind == .Simple {
			testing.expect_value(t, ct.Type_Id(m_ptr.a), tp_t)
			testing.expect_value(t, ct.Type_Id(m_ptr.b), tp_v)
		}
	}
}

// =============================================================================
// 6. `_type_mentions_any_param` Direct-Mapped Cache Soundness (Stack Slice Safety)
// =============================================================================

@(test)
test_wave_a_mentions_param_cache_soundness :: proc(t: ^testing.T) {
	res := _wa_check(`const x = 1;`)
	defer check_memory_result_destroy(&res)
	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	tp1, _ := ct.make_type_param(&c.store)
	tp2, _ := ct.make_type_param(&c.store)
	u_with_tp1, _ := ct.make_union2(&c.store, tp1, ct.TYPE_STRING)

	// Reuse the EXACT same stack buffer address for `{tp1}` then `{tp2}` to guarantee
	// cache keying validates param values, never pointer addresses!
	buf := [1]ct.Type_Id{tp1}
	testing.expect(t, _type_mentions_any_param(c, u_with_tp1, buf[:], 0), "union must mention tp1")
	buf[0] = tp2
	testing.expect(t, !_type_mentions_any_param(c, u_with_tp1, buf[:], 0), "union must NOT mention tp2 (no stale cache hit)")
	buf[0] = tp1
	testing.expect(t, _type_mentions_any_param(c, u_with_tp1, buf[:], 0), "union must still mention tp1 on cache hit")
}
