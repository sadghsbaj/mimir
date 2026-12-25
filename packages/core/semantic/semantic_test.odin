package semantic

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:cfg"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Test Harness Helpers
// =============================================================================

@(private = "file")
_Test_Run :: struct {
	a:           arena.Arena,
	bag:         diag.Diag_Bag,
	parse:       parser.Parse_Result,
	sem:         Semantic_Result,
	parser_errs: int,
}

@(private = "file")
_run_analyze :: proc(
	t: ^testing.T,
	run: ^_Test_Run,
	code: string,
	desc: source.Source_Descriptor,
	opts: Semantic_Options = {},
	parse_opts: parser.Parse_Options = {},
) {
	run^ = {}
	testing.expect_value(t, arena.init(&run.a), nil)
	testing.expect_value(t, diag.bag_init(&run.bag, {}, arena.allocator(&run.a)), nil)

	sf, sf_err := source.from_string(sp.Source_Id(1), "test", code, desc)
	testing.expect_value(t, sf_err, nil)
	run.parse = parser.parse(&run.a, &sf, &run.bag, parse_opts)
	run.parser_errs = int(run.bag.error_count)
	run.sem = analyze(&run.a, run.parse.program, &run.bag, opts)
}

@(private = "file")
_run_destroy :: proc(run: ^_Test_Run) {
	destroy(&run.sem.semantic)
	arena.destroy(&run.a)
}

@(private = "file")
_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, start_idx := 0) -> bool {
	if bag == nil {
		return false
	}
	for i in start_idx ..< len(bag.items) {
		if bag.items[i].code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_count_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code, start_idx := 0) -> int {
	if bag == nil {
		return 0
	}
	n := 0
	for i in start_idx ..< len(bag.items) {
		if bag.items[i].code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_expect_diag :: proc(
	t: ^testing.T,
	code: string,
	desc: source.Source_Descriptor,
	expected_code: diag.Diag_Code,
	loc := #caller_location,
) {
	run: _Test_Run
	_run_analyze(t, &run, code, desc)
	defer _run_destroy(&run)
	testing.expect(t, _has_diag_code(&run.bag, expected_code, run.parser_errs), code, loc = loc)
}

@(private = "file")
_expect_diag_count :: proc(
	t: ^testing.T,
	code: string,
	desc: source.Source_Descriptor,
	expected_code: diag.Diag_Code,
	expected_count: int,
	loc := #caller_location,
) {
	run: _Test_Run
	_run_analyze(t, &run, code, desc)
	defer _run_destroy(&run)
	testing.expect_value(t, _count_diag_code(&run.bag, expected_code, run.parser_errs), expected_count, loc = loc)
}

@(private = "file")
_expect_ok :: proc(
	t: ^testing.T,
	code: string,
	desc: source.Source_Descriptor,
	loc := #caller_location,
) {
	run: _Test_Run
	_run_analyze(t, &run, code, desc)
	defer _run_destroy(&run)
	testing.expect_value(t, run.sem.has_errors, false, loc = loc)
}

// =============================================================================
// 1. Scoping, Hoisting, Arguments, Direct_Eval, Parameter Scope & Catch B.3.4
// =============================================================================

@(test)
test_semantic_scoping_hoisting_and_direct_eval :: proc(t: ^testing.T) {
	code := `
function outer(a = x) {
	var x = 1;
	{
		var hoisted = 2;
		function annexB() {}
		eval("hoisted");
	}
	return a + x + hoisted + annexB();
}
`
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_js(.Script))
	defer _run_destroy(&run)

	testing.expect_value(t, run.parser_errs, 0)
	testing.expect_value(t, run.sem.has_errors, false)

	sc := &run.sem.semantic.scoping
	root := syntax.SCOPE_ID_ROOT

	outer_sym, ok_outer := find_binding_str(sc, root, "outer")
	testing.expect(t, ok_outer)
	testing.expect(t, .Function in scoping_symbol_flags(sc, outer_sym))

	// Direct_Eval must bubble up from inner block -> outer function -> root scope.
	testing.expect(t, .Direct_Eval in scoping_scope_flags(sc, root))

	fn_node, is_fn := run.parse.program.body[0].(^ast.Function_Node)
	testing.expect(t, is_fn && fn_node != nil)
	fn_scope := fn_node.scope_id
	testing.expect(t, !syntax.scope_id_is_none(fn_scope))
	testing.expect(t, .Function in scoping_scope_flags(sc, fn_scope))
	testing.expect(t, .Direct_Eval in scoping_scope_flags(sc, fn_scope))

	hoisted_sym, ok_h := find_binding_str(sc, fn_scope, "hoisted")
	testing.expect(t, ok_h)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, hoisted_sym)), 1)

	annex_sym, ok_ab := find_binding_str(sc, fn_scope, "annexB")
	testing.expect(t, ok_ab)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, annex_sym)), 1)

	// Parameter default `a = x` must NOT resolve to body `var x = 1` -> unresolved root ref.
	testing.expect_value(t, len(scoping_root_unresolved_str(sc, "x")), 1)
}

@(test)
test_semantic_catch_var_b34_and_conflicts :: proc(t: ^testing.T) {
	// Valid ECMA-262 B.3.4: simple catch param `e` + `var e = 1` inside catch block.
	{
		code := `
function f() {
	try {} catch (e) {
		var e = 1;
		e;
	}
	return e;
}
`
		run: _Test_Run
		_run_analyze(t, &run, code, source.descriptor_js(.Script))
		defer _run_destroy(&run)
		testing.expect_value(t, run.sem.has_errors, false)

		sc := &run.sem.semantic.scoping
		fn_node := run.parse.program.body[0].(^ast.Function_Node)
		outer_var_sym, has_outer := find_binding_str(sc, fn_node.scope_id, "e")
		testing.expect(t, has_outer)
		testing.expect_value(t, len(sc.catch_var_bindings), 1)

		linked := false
		for catch_sym, target_sym in sc.catch_var_bindings {
			if target_sym == outer_var_sym && (.Catch_Variable in scoping_symbol_flags(sc, catch_sym)) {
				linked = true
			}
		}
		testing.expect(t, linked)
	}

	_expect_diag(t, `try {} catch (e) { let e = 1; }`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
	_expect_ok(t, `try {} catch (e) { { let e = 1; } }`, source.descriptor_js(.Script))
	_expect_diag(t, `try {} catch ({ e }) { var e = 1; }`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
}

@(test)
test_semantic_arguments_isolation_and_named_fn_expr :: proc(t: ^testing.T) {
	code := `
const arguments = 42;
function regular() {
	const arrow = () => arguments;
	return arrow();
}
const g = (function n(n) { return n; });
`
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_js(.Script))
	defer _run_destroy(&run)
	testing.expect_value(t, run.sem.has_errors, false)

	sc := &run.sem.semantic.scoping
	top_args, ok := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "arguments")
	testing.expect(t, ok)

	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, top_args)), 0)
	testing.expect_value(t, len(scoping_root_unresolved_str(sc, "arguments")), 1)
}

@(test)
test_semantic_reference_flags_and_member_write_target :: proc(t: ^testing.T) {
	code := `
let a = 1;
let b = { x: 1 };
let c = { y: 2 };
a = 2;
a += 3;
b.x = 4;
delete c.y;
const d = a;
`
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_js(.Script))
	defer _run_destroy(&run)
	testing.expect_value(t, run.sem.has_errors, false)

	sc := &run.sem.semantic.scoping
	sym_a, _ := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "a")
	refs_a := scoping_symbol_resolved_references(sc, sym_a)
	testing.expect_value(t, len(refs_a), 3)
	testing.expect(t, syntax.reference_flags_is_write_only(scoping_reference_flags(sc, refs_a[0])))
	testing.expect(t, syntax.reference_flags_is_read_write(scoping_reference_flags(sc, refs_a[1])))
	testing.expect(t, syntax.reference_flags_is_read_only(scoping_reference_flags(sc, refs_a[2])))

	sym_b, _ := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "b")
	refs_b := scoping_symbol_resolved_references(sc, sym_b)
	testing.expect_value(t, len(refs_b), 1)
	testing.expect(t, .Member_Write_Target in scoping_reference_flags(sc, refs_b[0]))
	testing.expect(t, .Read in scoping_reference_flags(sc, refs_b[0]))

	sym_c, _ := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "c")
	refs_c := scoping_symbol_resolved_references(sc, sym_c)
	testing.expect_value(t, len(refs_c), 1)
	testing.expect(t, .Member_Write_Target in scoping_reference_flags(sc, refs_c[0]))
}

// =============================================================================
// 2. TypeScript Merging, Namespace Instantiation, Reference Flags & `infer`
// =============================================================================

@(test)
test_semantic_ts_merging_namespaces_and_refs :: proc(t: ^testing.T) {
	code := `
import type { Foo } from "./foo";
const Foo = 1;

interface Box { a: number; }
interface Box { b: string; }

class Widget {}
interface Widget { extra: boolean; }
namespace Widget { export const version = 1; }

namespace TypesOnly {
	export interface Inner { v: number; }
	export type Alias = Inner;
}

type RefBox = Box;
type QueryFoo = typeof Foo;
type Qualified = TypesOnly.Inner;
type Unwrap<T> = T extends Array<infer U> ? U : U;
export { Foo, RefBox };
`
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_ts(.Module))
	defer _run_destroy(&run)
	testing.expect_value(t, run.parser_errs, 0)
	testing.expect_value(t, run.sem.has_errors, false)

	sc := &run.sem.semantic.scoping
	root := syntax.SCOPE_ID_ROOT

	foo_sym, ok_foo := find_binding_str(sc, root, "Foo")
	testing.expect(t, ok_foo)
	foo_flags := scoping_symbol_flags(sc, foo_sym)
	testing.expect(t, .Type_Import in foo_flags)
	testing.expect(t, .Const_Variable in foo_flags)
	testing.expect(t, scoping_symbol_has_redeclarations(sc, foo_sym))

	box_sym, ok_box := find_binding_str(sc, root, "Box")
	testing.expect(t, ok_box)
	testing.expect(t, scoping_symbol_has_redeclarations(sc, box_sym))

	widget_sym, ok_w := find_binding_str(sc, root, "Widget")
	testing.expect(t, ok_w)
	w_flags := scoping_symbol_flags(sc, widget_sym)
	testing.expect(t, .Class in w_flags)
	testing.expect(t, .Interface in w_flags)
	testing.expect(t, .Value_Module in w_flags)

	to_sym, ok_to := find_binding_str(sc, root, "TypesOnly")
	testing.expect(t, ok_to)
	to_flags := scoping_symbol_flags(sc, to_sym)
	testing.expect(t, .Namespace_Module in to_flags)
	testing.expect(t, !(.Value_Module in to_flags))

	// `U` in `false_type` of `Unwrap<T>` is outside conditional scope -> unresolved!
	testing.expect_value(t, len(scoping_root_unresolved_str(sc, "U")), 1)
}

@(test)
test_semantic_ts_parameter_decorators_scope :: proc(t: ^testing.T) {
	code := `
const token = { KEY: "k" };
function Inject(_k: string) { return (_t: any, _p: any, _i: number) => {}; }
class Service {
	constructor(@Inject(token.KEY) private readonly token: number) {
		void token;
	}
}
`
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_ts(.Module))
	defer _run_destroy(&run)
	testing.expect_value(t, run.sem.has_errors, false)

	sc := &run.sem.semantic.scoping
	outer_token, ok := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "token")
	testing.expect(t, ok)

	// Decorator `@Inject(token.KEY)` resolves to outer `const token`, not constructor param.
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, outer_token)), 1)
}

// =============================================================================
// 3. Ast_Nodes, CFG Construction, Class_Table, Enum_Data & Unused Labels
// =============================================================================

@(test)
test_semantic_nodes_cfg_enums_and_labels :: proc(t: ^testing.T) {
	code := `
const enum Color {
	Red = 1,
	Green,
	Blue = Red | (1 << 2),
	Label = "c_" + Blue,
}

function controlFlow(x: number, flag: boolean) {
	unusedLbl: {
		if (flag) {
			return x ?? 0;
		}
	}
	let total = 0;
	for (let i = 0; i < x; i++) {
		if (i === 2) continue;
		total += i;
	}
	switch (total) {
	case 0:
		return 1;
	default:
		break;
	}
	try {
		if (total < 0) throw new Error("neg");
	} catch (err) {
		total = 0;
	} finally {
		total ||= 1;
	}
	return total > 0 ? total : Color.Blue;
}
`
	opts := Semantic_Options{
		build_nodes = true,
		build_cfg   = true,
		eval_enums  = true,
	}
	run: _Test_Run
	_run_analyze(t, &run, code, source.descriptor_ts(.Module), opts)
	defer _run_destroy(&run)

	testing.expect_value(t, run.parser_errs, 0)
	testing.expect_value(t, run.sem.has_errors, false)
	testing.expect(t, run.sem.semantic.has_nodes)
	testing.expect(t, run.sem.semantic.has_cfg)
	testing.expect(t, run.sem.semantic.has_enum_data)

	// Ast_Nodes checks.
	nodes := &run.sem.semantic.nodes
	testing.expect(t, ast_nodes_len(nodes) > 20)
	root_node, root_ok := ast_nodes_get(nodes, syntax.NODE_ID_ROOT)
	testing.expect(t, root_ok)
	_, is_prog := root_node.(^ast.Program)
	testing.expect(t, is_prog)
	testing.expect(t, !cfg.block_id_is_none(ast_nodes_cfg_block_id(nodes, syntax.NODE_ID_ROOT)))

	// CFG checks.
	g := &run.sem.semantic.cfg_graph
	testing.expect(t, cfg.block_count(g) > 10)
	has_implicit_else := false
	for i in 0 ..< int(cfg.block_count(g)) {
		if .Implicit_Else in g.blocks.flags[i] {
			has_implicit_else = true
			break
		}
	}
	testing.expect(t, has_implicit_else, "if-without-else should produce an Implicit_Else block")

	seen_true := false
	seen_false := false
	seen_nullish := false
	seen_logical := false
	seen_case_match := false
	seen_case_default := false
	seen_err_explicit := false
	seen_finalize := false
	for i in 0 ..< int(cfg.edge_count(g)) {
		#partial switch g.edges.kind[i] {
		case .True_Branch:
			seen_true = true
		case .False_Branch:
			seen_false = true
		case .Nullish_Short_Circuit:
			seen_nullish = true
		case .Logical_Short_Circuit:
			seen_logical = true
		case .Case_Match:
			seen_case_match = true
		case .Case_Default:
			seen_case_default = true
		case .Error_Explicit:
			seen_err_explicit = true
		case .Finalize:
			seen_finalize = true
		}
	}
	testing.expect(t, seen_true && seen_false)
	testing.expect(t, seen_nullish && seen_logical)
	testing.expect(t, seen_case_match && seen_case_default)
	testing.expect(t, seen_err_explicit && seen_finalize)

	// Enum_Data checks.
	sc := &run.sem.semantic.scoping
	ed := &run.sem.semantic.enum_data
	enum_decl := run.parse.program.body[0].(^ast.Ts_Enum_Declaration)
	testing.expect(t, !syntax.scope_id_is_none(enum_decl.scope_id))
	testing.expect_value(t, enum_decl.scope_id, enum_decl.body.scope_id)

	color_sym, _ := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "Color")
	testing.expect(t, enum_data_is_const(ed, color_sym))

	green_sym, ok_g := find_binding_str(sc, enum_decl.scope_id, "Green")
	testing.expect(t, ok_g)
	green_val, ok_gv := enum_data_get_value(ed, green_sym)
	testing.expect(t, ok_gv)
	testing.expect_value(t, green_val.kind, Enum_Member_Value_Kind.Number)
	testing.expect_value(t, green_val.number, 2.0)

	blue_sym, _ := find_binding_str(sc, enum_decl.scope_id, "Blue")
	blue_val, ok_bv := enum_data_get_value(ed, blue_sym)
	testing.expect(t, ok_bv)
	testing.expect_value(t, blue_val.number, 5.0)

	label_sym, _ := find_binding_str(sc, enum_decl.scope_id, "Label")
	label_val, ok_lv := enum_data_get_value(ed, label_sym)
	testing.expect(t, ok_lv)
	testing.expect_value(t, label_val.kind, Enum_Member_Value_Kind.String)
	testing.expect_value(t, label_val.str_val, "c_5")

	// Unused label check.
	testing.expect_value(t, len(run.sem.semantic.unused_label_nodes), 1)
}

// =============================================================================
// 4. Dialect_Hooks Smoke Test (Svelte 5 Runes + Template Expression)
// =============================================================================

@(private = "file")
_Svelte_Hook_State :: struct {
	state_sym:   syntax.Symbol_Id,
	derived_sym: syntax.Symbol_Id,
	tpl_scope:   syntax.Scope_Id,
	extra_expr:  ast.Expr,
}

@(private = "file")
_svelte_on_enter :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	_ = prog
	st := (^_Svelte_Hook_State)(ctx.user_data)
	st.state_sym = dialect_declare_synthetic_symbol(
		ctx,
		"$state",
		sp.SPAN_EMPTY,
		{.Function, .Host_Global, .Reactive_Binding},
	)
	st.derived_sym = dialect_declare_synthetic_symbol(
		ctx,
		"$derived",
		sp.SPAN_EMPTY,
		{.Function, .Host_Global, .Reactive_Binding},
	)
}

@(private = "file")
_svelte_on_exit :: proc(ctx: ^Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Svelte_Hook_State)(ctx.user_data)
	st.tpl_scope = dialect_push_scope(ctx, prog.id, {.Template_Scope})
	dialect_visit_extra_expr(ctx, st.extra_expr)
	dialect_pop_scope(ctx)
}

@(test)
test_semantic_dialect_hooks_svelte_runes :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)

	script_sf, s_err := source.from_string(
		sp.Source_Id(1),
		"Counter.svelte",
		"let count = $state(0); const doubled = $derived(count * 2);",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, s_err, nil)
	p_res := parser.parse(&a, &script_sf, &bag)
	testing.expect_value(t, p_res.has_errors, false)

	tpl_sf, t_err := source.from_string(
		sp.Source_Id(1),
		"Counter.svelte",
		"count + doubled",
		source.descriptor_ts(.Module),
	)
	testing.expect_value(t, t_err, nil)
	tpl_res := parser.parse(&a, &tpl_sf, &bag)
	testing.expect_value(t, tpl_res.has_errors, false)
	tpl_stmt := tpl_res.program.body[0].(^ast.Expr_Stmt)

	hook_state := _Svelte_Hook_State{
		extra_expr = tpl_stmt.expression,
	}
	hooks := Dialect_Hooks{
		user_data     = &hook_state,
		on_enter_root = _svelte_on_enter,
		on_exit_root  = _svelte_on_exit,
	}

	sem_res := analyze(&a, p_res.program, &bag, Semantic_Options{
		dialect_hooks = &hooks,
		build_cfg     = true,
	})
	defer destroy(&sem_res.semantic)

	testing.expect_value(t, sem_res.has_errors, false)
	sc := &sem_res.semantic.scoping

	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, hook_state.state_sym)), 1)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, hook_state.derived_sym)), 1)
	testing.expect_value(t, len(sc.root_unresolved_refs), 0)

	count_sym, ok_c := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "count")
	testing.expect(t, ok_c)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, count_sym)), 2)

	doubled_sym, ok_d := find_binding_str(sc, syntax.SCOPE_ID_ROOT, "doubled")
	testing.expect(t, ok_d)
	testing.expect_value(t, len(scoping_symbol_resolved_references(sc, doubled_sym)), 1)
	testing.expect(t, .Template_Scope in scoping_scope_flags(sc, hook_state.tpl_scope))
}

// =============================================================================
// 5. All 29 JS Early Syntax Checkers (Positive & Negative)
// =============================================================================

@(test)
test_js_checkers_classes_and_private_idents :: proc(t: ^testing.T) {
	// #1: Duplicate private elements (JS), static/instance private (TS2804), valid getter+setter, TS public dupes.
	_expect_diag(t, `class C { #a = 1; #a = 2; }`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
	_expect_diag(t, `class C { static #a = 1; #a = 2; }`, source.descriptor_ts(.Module), diag.DIAG_T_STATIC_INSTANCE_PRIVATE)
	_expect_ok(t, `class C { get #a() { return 1; } set #a(v) {} }`, source.descriptor_js(.Script))
	_expect_diag(t, `class C { x = 1; x = 2; }`, source.descriptor_ts(.Module), diag.DIAG_S_REDECLARATION)
	_expect_ok(t, `class C { static x = 1; x = 2; }`, source.descriptor_ts(.Module))

	// #7 & #8: Private identifier outside class & undeclared inside class.
	_expect_diag(t, `const x = #a in obj;`, source.descriptor_js(.Script), diag.DIAG_S_PRIVATE_NOT_IN_CLASS)
	_expect_diag(t, `class C { m() { return this.#missing; } }`, source.descriptor_js(.Script), diag.DIAG_S_UNDECLARED_PRIVATE_ID)
	_expect_ok(t, `class Outer { #x = 1; m() { return class Inner { n(o) { return o.#x; } }; } }`, source.descriptor_js(.Script))

	// #20: Duplicate constructor & anonymous export default class.
	_expect_diag(t, `class C { constructor() {} constructor() {} }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_CLASS)
	_expect_ok(t, `export default class {}`, source.descriptor_js(.Module))

	// #21: JS class redeclaring function.
	_expect_diag(t, `function F() {} class F {}`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
}

@(test)
test_js_checkers_modules_strict_and_identifiers :: proc(t: ^testing.T) {
	// #2: Unresolved JS export.
	_expect_diag(t, `export { missing };`, source.descriptor_js(.Module), diag.DIAG_S_UNDEFINED_EXPORT)

	// #3: JS module import redeclared by value.
	_expect_diag(t, `import { a } from "m"; const a = 1;`, source.descriptor_js(.Module), diag.DIAG_S_REDECLARATION)

	// #4: Strict reserved keywords.
	_expect_diag(t, `"use strict"; var implements = 1;`, source.descriptor_js(.Script), diag.DIAG_S_RESERVED_KEYWORD)
	_expect_ok(t, `var implements = 1;`, source.descriptor_js(.Script))

	// #5 & #6: Strict `eval`/`arguments` binding & write, sloppy `let let`, `arguments` in class field/static block.
	_expect_diag(t, `"use strict"; var eval = 1;`, source.descriptor_js(.Script), diag.DIAG_S_STRICT_MODE_ASSIGN)
	_expect_diag(t, `"use strict"; arguments = 2;`, source.descriptor_js(.Script), diag.DIAG_S_STRICT_MODE_ASSIGN)
	_expect_diag(t, `let let = 1;`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_LET_DECL)
	_expect_diag(t, `class C { x = arguments; }`, source.descriptor_js(.Script), diag.DIAG_S_UNEXPECTED_ARGUMENTS)
	_expect_diag(t, `class C { static { arguments; } }`, source.descriptor_js(.Script), diag.DIAG_S_UNEXPECTED_ARGUMENTS)
	_expect_ok(t, `class C { x = function() { return arguments; }; }`, source.descriptor_js(.Script))

	// #9 & #10: Strict numeric & string legacy octal / leading-zero decimal / \8 escape.
	_expect_diag_count(t, `"use strict"; const a = 010; const b = 08;`, source.descriptor_js(.Script), diag.DIAG_S_STRICT_LITERAL, 2)
	_expect_diag_count(t, `"use strict"; const s = "\01"; const t = "\8";`, source.descriptor_js(.Script), diag.DIAG_S_STRICT_LITERAL, 2)
	_expect_ok(t, `const a = 010; const s = "\01";`, source.descriptor_js(.Script))

	// #11: `"use strict"` with non-simple parameter list.
	_expect_diag(t, `function f(a = 1) { "use strict"; }`, source.descriptor_js(.Script), diag.DIAG_S_ILLEGAL_USE_STRICT)
	_expect_ok(t, `function f(a) { "use strict"; }`, source.descriptor_js(.Script))
}

@(test)
test_js_checkers_control_flow_functions_and_expressions :: proc(t: ^testing.T) {
	// #12: `with` in strict mode / TS.
	_expect_diag(t, `"use strict"; with (obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_WITH_IN_STRICT)
	_expect_diag(t, `with (obj) {}`, source.descriptor_ts(.Script), diag.DIAG_S_WITH_IN_STRICT)
	_expect_ok(t, `with (obj) {}`, source.descriptor_js(.Script))

	// #13, #14 & #15: `break`, `continue`, duplicate labels, crossing function boundaries.
	_expect_diag(t, `break;`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_BREAK_CONTINUE)
	_expect_diag(t, `continue;`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_BREAK_CONTINUE)
	_expect_diag(t, `a: { continue a; }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_LABEL)
	_expect_diag(t, `a: a: while (true) { break a; }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_LABEL)
	_expect_diag(t, `a: while (true) { function f() { break a; } }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_LABEL)
	_expect_ok(t, `a: while (true) { function f() { a: while (true) { break a; } } break a; }`, source.descriptor_js(.Script))

	// #16 & #17: Function declaration in single-stmt & labeled positions.
	_expect_diag(t, `"use strict"; if (x) function f() {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FUNC_DECL)
	_expect_ok(t, `if (x) function f() {}`, source.descriptor_js(.Script))
	_expect_diag(t, `while (false) function f() {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FUNC_DECL)
	_expect_diag(t, `if (x) lbl: function f() {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FUNC_DECL)

	// #18 & #19: `for-in`/`for-of` initializer & `for await` in static block.
	_expect_ok(t, `for (var x = 1 in obj) {}`, source.descriptor_js(.Script))
	_expect_diag(t, `"use strict"; for (var x = 1 in obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)
	_expect_diag(t, `class C { static { for await (const x of y) {} } }`, source.descriptor_js(.Script), diag.DIAG_S_AWAIT_YIELD_CONTEXT)

	// #22 & #27: JS function & var redeclarations.
	_expect_ok(t, `{ function f() {} function f() {} }`, source.descriptor_js(.Script))
	_expect_diag(t, `{ async function f() {} function f() {} }`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
	_expect_diag(t, `{ function f() {} var f = 1; }`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)

	// #23: `super()` and `super.x`.
	_expect_diag(t, `class C { constructor() { super(); } }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_SUPER)
	_expect_ok(t, `class C extends B { constructor() { super(); } m() { return super.x; } f = super.y; static { super.z; } }`, source.descriptor_js(.Script))
	_expect_diag(t, `class C extends B { m() { super(); } }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_SUPER)
	_expect_ok(t, `const o = { m() { return super.x; } };`, source.descriptor_js(.Script))
	_expect_diag(t, `const o = { x: function() { return super.x; } };`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_SUPER)

	// #24: Duplicate `__proto__`.
	_expect_diag(t, `const o = { __proto__: a, __proto__: b };`, source.descriptor_js(.Script), diag.DIAG_S_REDECLARATION)
	_expect_ok(t, `const o = { __proto__: a, ["__proto__"]: b };`, source.descriptor_js(.Script))

	// #25: `delete ident` in strict mode & `delete this.#x`.
	_expect_diag(t, `"use strict"; var x = 1; delete x;`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_DELETE)
	_expect_diag(t, `class C { #x = 1; m() { delete this.#x; } }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_DELETE)

	// #26: Top-level `using` in script & `await using` in static block.
	_expect_diag(t, `using x = res;`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_USING_DECL)
	_expect_ok(t, `{ using x = res; }`, source.descriptor_js(.Script))
	_expect_diag(t, `class C { static { await using x = res; } }`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_USING_DECL)

	// #28 & #29: `await` & `yield` in formal parameters / static block.
	_expect_diag(t, `async function f(x = await 1) {}`, source.descriptor_js(.Script), diag.DIAG_S_AWAIT_YIELD_CONTEXT)
	_expect_diag(t, `function* g(x = yield 1) {}`, source.descriptor_js(.Script), diag.DIAG_S_AWAIT_YIELD_CONTEXT)
}

// =============================================================================
// 6. All 14 TypeScript Early Syntax Checkers (Positive & Negative)
// =============================================================================

@(test)
test_ts_checkers_all_fourteen :: proc(t: ^testing.T) {
	// #1: `export =` conflict vs valid empty `export {}`.
	_expect_diag(t, `export const a = 1; export = a;`, source.descriptor_ts(.Module), diag.DIAG_T_EXPORT_ASSIGNMENT_CONFLICT)
	_expect_ok(t, `const a = 1; export {}; export = a;`, source.descriptor_ts(.Module))

	// #2: Type annotation in `for-in` / `for-of` LHS.
	_expect_diag(t, `for (const x: string in obj) {}`, source.descriptor_ts(.Module), diag.DIAG_T_FOR_LEFT_TYPE_ANNOTATION)
	_expect_diag(t, `for (const x: number of arr) {}`, source.descriptor_ts(.Module), diag.DIAG_T_FOR_LEFT_TYPE_ANNOTATION)

	// #3 & #4: Abstract member in concrete class, missing overload impl, param prop in overload, accessor without body.
	_expect_diag(t, `class C { abstract foo(): void; }`, source.descriptor_ts(.Module), diag.DIAG_T_ABSTRACT_IN_CONCRETE)
	_expect_diag(t, `class C { foo(): void; }`, source.descriptor_ts(.Module), diag.DIAG_T_MISSING_IMPLEMENTATION)
	_expect_ok(t, `class C { foo(a: number): void; foo(a?: number) {} }`, source.descriptor_ts(.Module))
	_expect_diag(t, `class C { constructor(public x: number); constructor(x: number) {} }`, source.descriptor_ts(.Module), diag.DIAG_T_PARAM_PROP_NO_IMPL)
	_expect_diag(t, `class C { get x(): number; }`, source.descriptor_ts(.Module), diag.DIAG_T_MISSING_IMPLEMENTATION)

	// #5: Duplicate bound names in TS signature formal parameters.
	_expect_diag(t, `type F = (a: number, a: string) => void;`, source.descriptor_ts(.Module), diag.DIAG_S_REDECLARATION)

	// #6, #7 & #8: JSDoc nullable (`?T`), non-nullable (`!T`), unknown (`*`).
	_expect_diag(t, `type A = ?number;`, source.descriptor_ts(.Module), diag.DIAG_T_JSDOC_TYPE_SYNTAX)
	_expect_diag(t, `type B = !string;`, source.descriptor_ts(.Module), diag.DIAG_T_JSDOC_TYPE_SYNTAX)
	_expect_diag(t, `type C = *;`, source.descriptor_ts(.Module), diag.DIAG_T_JSDOC_TYPE_SYNTAX)

	// #9: Type predicate position.
	_expect_ok(t, `function isStr(x: unknown): x is string { return typeof x === "string"; }`, source.descriptor_ts(.Module))
	_expect_diag(t, `class C { get foo(): this is string { return true; } }`, source.descriptor_ts(.Module), diag.DIAG_T_TYPE_PREDICATE_POSITION)
	_expect_diag(t, `type C = new () => this is string;`, source.descriptor_ts(.Module), diag.DIAG_T_TYPE_PREDICATE_POSITION)

	// #10, #11 & #12: External module, namespace & global declaration placement.
	_expect_diag(t, `function f() { namespace Inner {} }`, source.descriptor_ts(.Module), diag.DIAG_T_INVALID_NAMESPACE_CONTEXT)
	_expect_diag(t, `global { interface Window { x: number; } }`, source.descriptor_ts(.Module), diag.DIAG_T_INVALID_NAMESPACE_CONTEXT)
	_expect_ok(t, `declare global { interface Window { x: number; } }`, source.descriptor_ts(.Module))
	_expect_diag(t, `declare module "outer" { declare module "inner" {} }`, source.descriptor_ts(.Module), diag.DIAG_T_INVALID_NAMESPACE_CONTEXT)

	// #13: TS enum missing initializer after string/non-constant initializer.
	_expect_diag(t, `enum E { A = "str", B }`, source.descriptor_ts(.Module), diag.DIAG_T_ENUM_MEMBER_INITIALIZER)
	_expect_ok(t, `enum E { A = 1, B }`, source.descriptor_ts(.Module))

	// #14: `infer` outside conditional `extends` clause.
	_expect_diag(t, `type Bad<T> = T extends string ? infer U : never;`, source.descriptor_ts(.Module), diag.DIAG_T_INFER_OUTSIDE_EXTENDS)
	_expect_ok(t, `type Good<T> = T extends Array<infer U> ? U : never;`, source.descriptor_ts(.Module))
}

// =============================================================================
// 7. Partial-AST Safety & Zero Implicit `context.allocator` Proof
// =============================================================================

@(test)
test_semantic_partial_ast_safety :: proc(t: ^testing.T) {
	malformed_inputs := [?]string{
		`const = ; function ( { if () { return ; }`,
		`class { #x = ; static { for (const in ) {} } }`,
		`try { throw ; } catch () { let x = ; } finally { break ; }`,
		`type T< = infer ; interface { (): ; }`,
	}
	for src in malformed_inputs {
		run: _Test_Run
		_run_analyze(
			t,
			&run,
			src,
			source.descriptor_ts(.Module),
			Semantic_Options{build_nodes = true, build_cfg = true, eval_enums = true},
			parser.Parse_Options{recovery_mode = .Sync_Statements},
		)
		testing.expect(t, scoping_scope_count(&run.sem.semantic.scoping) >= 1)
		_run_destroy(&run)
	}

	// Manually constructed AST containing all four Invalid_* nodes + nil optional fields.
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	inv_expr, _ := arena.alloc_clone(&a, ast.Invalid_Expr{id = syntax.Node_Id(1)})
	inv_stmt, _ := arena.alloc_clone(&a, ast.Invalid_Stmt{id = syntax.Node_Id(2)})
	inv_bind, _ := arena.alloc_clone(&a, ast.Invalid_Binding{id = syntax.Node_Id(3)})
	inv_type, _ := arena.alloc_clone(&a, ast.Invalid_Ts_Type{id = syntax.Node_Id(4)})
	decls, _ := arena.alloc_slice(&a, ast.Variable_Declarator, 1)
	decls[0] = ast.Variable_Declarator{
		id              = syntax.Node_Id(5),
		kind            = .Const,
		binding         = inv_bind,
		type_annotation = inv_type,
		init            = inv_expr,
	}
	var_decl, _ := arena.alloc_clone(&a, ast.Variable_Declaration{
		id           = syntax.Node_Id(6),
		kind         = .Const,
		declarations = decls,
	})
	body, _ := arena.alloc_slice(&a, ast.Stmt, 2)
	body[0] = inv_stmt
	body[1] = var_decl
	prog, _ := arena.alloc_clone(&a, ast.Program{
		id          = syntax.NODE_ID_ROOT,
		node_count  = 7,
		source_desc = source.descriptor_ts(.Module),
		body        = body,
	})

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)

	res := analyze(&a, prog, &bag, Semantic_Options{build_nodes = true, build_cfg = true, eval_enums = true})
	defer destroy(&res.semantic)
	testing.expect_value(t, scoping_scope_count(&res.semantic.scoping), u32(1))
	testing.expect_value(t, ast_nodes_len(&res.semantic.nodes), u32(7))
}

@(test)
test_semantic_zero_implicit_allocator_and_arena_reuse :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	code := `
export enum Mode { Off = 0, On = 1, Both = Off | On }
export class Engine {
	#count = 0;
	run(x: number): number {
		if (x > 0) {
			this.#count += x;
		}
		return this.#count;
	}
}
`
	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer {
		context.allocator = saved_alloc
	}

	for _ in 0 ..< 3 {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		sf, sf_err := source.from_string(sp.Source_Id(1), "engine.ts", code, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)
		p_res := parser.parse(&a, &sf, &bag)
		testing.expect_value(t, p_res.has_errors, false)

		sem_res := analyze(&a, p_res.program, &bag, Semantic_Options{
			build_nodes = true,
			build_cfg   = true,
			eval_enums  = true,
		})
		testing.expect_value(t, sem_res.has_errors, false)
		testing.expect(t, ast_nodes_len(&sem_res.semantic.nodes) > 0)
		testing.expect(t, cfg.block_count(&sem_res.semantic.cfg_graph) > 0)

		destroy(&sem_res.semantic)
		arena.reset(&a)
	}
}

// =============================================================================
// 8. Phase 6 Audit Regression Tests (CFG, Stack Safety, Scoping, JS/TS Checks)
// =============================================================================

@(test)
test_audit_switch_cfg_linear_and_fallthrough :: proc(t: ^testing.T) {
	// 1. 200-case switch must produce O(N) edges (not O(N^2) ~20,000+ edges).
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "function dispatch(x) { switch (x) {\n")
	for i in 0 ..< 200 {
		fmt.sbprintf(&sb, "case %d: return %d;\n", i, i)
	}
	strings.write_string(&sb, "default: return -1;\n} }\n")

	run: _Test_Run
	_run_analyze(
		t,
		&run,
		strings.to_string(sb),
		source.descriptor_js(.Script),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run)

	testing.expect_value(t, run.parser_errs, 0)
	testing.expect_value(t, run.sem.has_errors, false)
	g := &run.sem.semantic.cfg_graph
	// Linear switch CFG: ~10 edges per case (~2,000 total); O(N^2) would exceed 20,000.
	testing.expectf(t, cfg.edge_count(g) < 3500, "expected linear switch CFG edges < 3500, got %d", cfg.edge_count(g))

	// 2. Fallthrough must wire case[0].end -> case[1].body_start (NOT case[1].start test).
	run2: _Test_Run
	_run_analyze(
		t,
		&run2,
		`function f(x) { switch (x) { case 1: a(); case 2: b(); break; } }`,
		source.descriptor_js(.Script),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run2)
	testing.expect_value(t, run2.parser_errs, 0)

	g2 := &run2.sem.semantic.cfg_graph
	nodes := &run2.sem.semantic.nodes
	call_a_bb := cfg.BLOCK_ID_NONE
	call_b_bb := cfg.BLOCK_ID_NONE
	for idx in 0 ..< int(ast_nodes_len(nodes)) {
		if call, is_call := nodes.entries.node[idx].(^ast.Call_Expr); is_call && call != nil {
			if id, is_id := call.callee.(^ast.Ident_Ref); is_id && id != nil {
				if id.name == "a" {
					call_a_bb = nodes.entries.cfg_block_id[idx]
				} else if id.name == "b" {
					call_b_bb = nodes.entries.cfg_block_id[idx]
				}
			}
		}
	}
	testing.expect(t, !cfg.block_id_is_none(call_a_bb) && !cfg.block_id_is_none(call_b_bb))
	testing.expect(t, cfg.has_edge(g2, call_a_bb, call_b_bb, .Normal))
}

@(test)
test_audit_deep_chain_stack_safety :: proc(t: ^testing.T) {
	// 1. 5,000-deep `a + a + a + ...` binary expression chain (with nodes + CFG enabled).
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "let a = 1; let total = a")
	for _ in 0 ..< 5000 {
		strings.write_string(&sb, " + a")
	}
	strings.write_string(&sb, ";\n")

	run: _Test_Run
	_run_analyze(
		t,
		&run,
		strings.to_string(sb),
		source.descriptor_js(.Module),
		Semantic_Options{build_nodes = true, build_cfg = true},
	)
	defer _run_destroy(&run)
	testing.expect_value(t, run.parser_errs, 0)
	testing.expect_value(t, run.sem.has_errors, false)
	a_sym, a_ok := find_binding_str(&run.sem.semantic.scoping, syntax.SCOPE_ID_ROOT, "a")
	testing.expect(t, a_ok)
	testing.expect_value(t, len(scoping_symbol_resolved_references(&run.sem.semantic.scoping, a_sym)), 5001)

	// 2. 1,500-deep logical expression chain in CFG mode.
	strings.builder_reset(&sb)
	strings.write_string(&sb, "let flag = true; let r = flag")
	for _ in 0 ..< 1500 {
		strings.write_string(&sb, " && flag")
	}
	strings.write_string(&sb, ";\n")

	run_log: _Test_Run
	_run_analyze(
		t,
		&run_log,
		strings.to_string(sb),
		source.descriptor_js(.Module),
		Semantic_Options{build_cfg = true},
	)
	defer _run_destroy(&run_log)
	testing.expect_value(t, run_log.parser_errs, 0)
	testing.expect_value(t, run_log.sem.has_errors, false)

	// 3. 200-deep TS enum expression hits MAX_ENUM_EVAL_DEPTH cleanly without stack overflow.
	strings.builder_reset(&sb)
	strings.write_string(&sb, "enum Deep { A = 1")
	for _ in 0 ..< 200 {
		strings.write_string(&sb, " + 1")
	}
	strings.write_string(&sb, " }\n")

	run_enum: _Test_Run
	_run_analyze(
		t,
		&run_enum,
		strings.to_string(sb),
		source.descriptor_ts(.Module),
		Semantic_Options{eval_enums = true},
	)
	defer _run_destroy(&run_enum)
	testing.expect_value(t, run_enum.parser_errs, 0)
	testing.expect_value(t, run_enum.sem.has_errors, false)
	enum_sym, e_ok := find_binding_str(&run_enum.sem.semantic.scoping, syntax.SCOPE_ID_ROOT, "Deep")
	testing.expect(t, e_ok)
	body_scopes := enum_data_body_scopes(&run_enum.sem.semantic.enum_data, enum_sym)
	testing.expect_value(t, len(body_scopes), 1)
	if len(body_scopes) == 1 {
		mem_sym, m_ok := find_binding_str(&run_enum.sem.semantic.scoping, body_scopes[0], "A")
		testing.expect(t, m_ok)
		_, has_val := enum_data_get_value(&run_enum.sem.semantic.enum_data, mem_sym)
		testing.expect(t, !has_val)
	}
}

@(test)
test_audit_for_in_init_and_annex_b_hoisting :: proc(t: ^testing.T) {
	// #3: `for-in` initializer boolean check.
	_expect_ok(t, `for (var x = 1 in obj) {}`, source.descriptor_js(.Script))
	_expect_diag(t, `for (let x = 1 in obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)
	_expect_diag(t, `for (const x = 1 in obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)
	_expect_diag(t, `"use strict"; for (var x = 1 in obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)
	_expect_diag(t, `for (var { x } = 1 in obj) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)
	_expect_diag(t, `for (var x = 1 of arr) {}`, source.descriptor_js(.Script), diag.DIAG_S_INVALID_FOR_INIT)

	// #4: Annex B block-function hoisting must NOT hoist past an intermediate lexical binding.
	run_blocked: _Test_Run
	_run_analyze(
		t,
		&run_blocked,
		`{ let f = 1; { function f() {} } } f;`,
		source.descriptor_js(.Script),
	)
	defer _run_destroy(&run_blocked)
	testing.expect_value(t, run_blocked.sem.has_errors, false)
	_, hoisted_in_root := find_binding_str(&run_blocked.sem.semantic.scoping, syntax.SCOPE_ID_ROOT, "f")
	testing.expect(t, !hoisted_in_root)

	run_allowed: _Test_Run
	_run_analyze(
		t,
		&run_allowed,
		`{ { function g() {} } } g;`,
		source.descriptor_js(.Script),
	)
	defer _run_destroy(&run_allowed)
	testing.expect_value(t, run_allowed.sem.has_errors, false)
	_, g_in_root := find_binding_str(&run_allowed.sem.semantic.scoping, syntax.SCOPE_ID_ROOT, "g")
	testing.expect(t, g_in_root)
}

@(test)
test_audit_cfg_with_try_for_static_block :: proc(t: ^testing.T) {
	find_call_bb :: proc(sem: ^Semantic, callee_name: string) -> cfg.Block_Id {
		nodes := &sem.nodes
		for idx in 0 ..< int(ast_nodes_len(nodes)) {
			if call, ok := nodes.entries.node[idx].(^ast.Call_Expr); ok && call != nil {
				if id, is_id := call.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == callee_name {
					return nodes.entries.cfg_block_id[idx]
				}
			}
		}
		return cfg.BLOCK_ID_NONE
	}

	// #5: `with (o) { return 1; } dead();` -> `dead()` is unreachable.
	run_with: _Test_Run
	_run_analyze(
		t,
		&run_with,
		`function f(o) { with (o) { return 1; } dead(); }`,
		source.descriptor_js(.Script),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run_with)
	dead_with_bb := find_call_bb(&run_with.sem.semantic, "dead")
	testing.expect(t, !cfg.block_id_is_none(dead_with_bb))
	testing.expect(t, cfg.block_is_unreachable(&run_with.sem.semantic.cfg_graph, dead_with_bb))

	// #6a: `try { return 1; } catch { return 2; } finally { cleanup(); } dead();` -> `dead()` is unreachable.
	run_try: _Test_Run
	_run_analyze(
		t,
		&run_try,
		`function f() { try { return 1; } catch (e) { return 2; } finally { cleanup(); } dead(); }`,
		source.descriptor_js(.Module),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run_try)
	dead_try_bb := find_call_bb(&run_try.sem.semantic, "dead")
	testing.expect(t, !cfg.block_id_is_none(dead_try_bb))
	testing.expect(t, cfg.block_is_unreachable(&run_try.sem.semantic.cfg_graph, dead_try_bb))

	// #6b: `for (;;) { step(); } dead();` -> `dead()` is unreachable; with `break` -> `live()` is reachable.
	run_for_inf: _Test_Run
	_run_analyze(
		t,
		&run_for_inf,
		`function f() { for (;;) { step(); } dead(); }`,
		source.descriptor_js(.Module),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run_for_inf)
	dead_for_bb := find_call_bb(&run_for_inf.sem.semantic, "dead")
	testing.expect(t, !cfg.block_id_is_none(dead_for_bb))
	testing.expect(t, cfg.block_is_unreachable(&run_for_inf.sem.semantic.cfg_graph, dead_for_bb))

	run_for_brk: _Test_Run
	_run_analyze(
		t,
		&run_for_brk,
		`function f(c) { for (;;) { if (c) break; } live(); }`,
		source.descriptor_js(.Module),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run_for_brk)
	live_for_bb := find_call_bb(&run_for_brk.sem.semantic, "live")
	testing.expect(t, !cfg.block_id_is_none(live_for_bb))
	testing.expect(t, !cfg.block_is_unreachable(&run_for_brk.sem.semantic.cfg_graph, live_for_bb))

	// #6c: `Static_Block` CFG barrier prevents `break` inside static block from jumping to outer loop.
	run_sb: _Test_Run
	_run_analyze(
		t,
		&run_sb,
		`function f() { for (;;) { class C { static { break; } } } afterLoop(); }`,
		source.descriptor_js(.Module),
		Semantic_Options{build_cfg = true, build_nodes = true},
	)
	defer _run_destroy(&run_sb)
	after_sb_bb := find_call_bb(&run_sb.sem.semantic, "afterLoop")
	testing.expect(t, !cfg.block_id_is_none(after_sb_bb))
	testing.expect(t, cfg.block_is_unreachable(&run_sb.sem.semantic.cfg_graph, after_sb_bb))
}

@(test)
test_audit_class_elements_arguments_and_overloads :: proc(t: ^testing.T) {
	// #7a: Public static vs instance duplicate detection & 2-slot getter/setter tracking in TS.
	_expect_diag(t, `class C { static x = 1; x = 2; static x = 3; }`, source.descriptor_ts(.Module), diag.DIAG_S_REDECLARATION)
	_expect_diag(t, `class C { get x() { return 1; } set x(v: number) {} get x() { return 2; } }`, source.descriptor_ts(.Module), diag.DIAG_S_REDECLARATION)
	_expect_ok(t, `class C { static get x() { return 1; } static set x(v: number) {} get x() { return 2; } set x(v: number) {} }`, source.descriptor_ts(.Module))
	_expect_diag(t, `class C { static #p = 1; #p = 2; }`, source.descriptor_ts(.Module), diag.DIAG_T_STATIC_INSTANCE_PRIVATE)

	// #7b: Type-only `arguments` in Static_Block is legal; value `arguments` is an error.
	_expect_ok(t, `declare type arguments = number; class C { static { const x: arguments = 1; } }`, source.descriptor_ts(.Module))
	_expect_diag(t, `class C { static { console.log(arguments); } }`, source.descriptor_ts(.Module), diag.DIAG_S_UNEXPECTED_ARGUMENTS)

	// #7c: TS overload matching must verify matching `static`, matching `kind`, and `!Abstract`.
	_expect_diag(t, `class C { static foo(): void; foo() {} }`, source.descriptor_ts(.Module), diag.DIAG_T_MISSING_IMPLEMENTATION)
	_expect_diag(t, `abstract class C { foo(): void; abstract foo(): void; }`, source.descriptor_ts(.Module), diag.DIAG_T_MISSING_IMPLEMENTATION)
	_expect_ok(t, `class C { static foo(x: number): void; static foo(x: string): void; static foo(x: number | string) {} }`, source.descriptor_ts(.Module))

	// Scope_Binding_Map Knuth backward-shift delete stress test.
	m: Scope_Binding_Map
	testing.expect_value(t, scope_binding_map_init(&m, 16, context.allocator), nil)
	defer scope_binding_map_destroy(&m)
	for i in u32(0) ..< 200 {
		key := _pack_scope_atom(syntax.Scope_Id(i % 7), str.Atom(i + 1))
		ins, err := scope_binding_map_put(&m, key, syntax.Symbol_Id(i))
		testing.expect_value(t, err, nil)
		testing.expect(t, ins)
	}
	for i in u32(0) ..< 200 {
		if i % 2 == 0 {
			key := _pack_scope_atom(syntax.Scope_Id(i % 7), str.Atom(i + 1))
			testing.expect(t, scope_binding_map_delete(&m, key))
		}
	}
	testing.expect_value(t, m.count, u32(100))
	for i in u32(0) ..< 200 {
		key := _pack_scope_atom(syntax.Scope_Id(i % 7), str.Atom(i + 1))
		val, ok := scope_binding_map_get(&m, key)
		if i % 2 == 0 {
			testing.expect(t, !ok)
		} else {
			testing.expect(t, ok)
			testing.expect_value(t, val, syntax.Symbol_Id(i))
		}
	}
}

@(test)
test_cfg_scratch_spill_and_nodes_arena_reuse :: proc(t: ^testing.T) {
	// Deeply nested labeled while/break exceeding both the 64-frame inline ancestry stack
	// and the 4 KiB stack scratch buffer forces clean fallback allocation with zero leaks.
	sb := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)
	depth :: 60
	for i in 0 ..< depth {
		strings.write_string(&sb, "L")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": while (c) { if (x) break L")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "; ")
	}
	strings.write_string(&sb, "leaf();")
	for _ in 0 ..< depth {
		strings.write_string(&sb, " }")
	}
	src := strings.to_string(sb)

	run: _Test_Run
	_run_analyze(
		t,
		&run,
		src,
		source.descriptor_js(.Script),
		Semantic_Options{build_nodes = true, build_cfg = true},
	)
	defer _run_destroy(&run)

	testing.expect_value(t, run.parser_errs, 0)
	testing.expect(t, !run.sem.has_errors)
	testing.expect(t, cfg.block_count(&run.sem.semantic.cfg_graph) > u32(depth * 4))
	testing.expect(t, ast_nodes_len(&run.sem.semantic.nodes) > u32(depth * 6))

	// Reset the dirty arena and run a second parse + analyze with build_nodes + build_cfg
	// to verify zero stale state across arena.reset().
	arena.reset(&run.a)
	second_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&second_bag, {}, arena.allocator(&run.a)), nil)
	sf2, sf2_err := source.from_string(sp.Source_Id(2), "reuse.js", "function f(x) { if (x) return 1; return 2; } f(3);", source.descriptor_js(.Script))
	testing.expect_value(t, sf2_err, nil)
	p2 := parser.parse(&run.a, &sf2, &second_bag)
	testing.expect(t, !p2.has_errors && !p2.has_fatal_error && p2.program != nil)
	s2 := analyze(&run.a, p2.program, &second_bag, Semantic_Options{build_nodes = true, build_cfg = true})
	testing.expect(t, !s2.has_errors, "second analyze after arena.reset() must succeed cleanly")
	testing.expect_value(t, scoping_scope_count(&s2.semantic.scoping), u32(2))
	testing.expect_value(t, scoping_symbol_count(&s2.semantic.scoping), u32(2))
	testing.expect(t, ast_nodes_len(&s2.semantic.nodes) > 0 && ast_nodes_len(&s2.semantic.nodes) < 32)
	testing.expect(t, cfg.block_count(&s2.semantic.cfg_graph) > 0 && cfg.block_count(&s2.semantic.cfg_graph) < 32)
	run.sem = s2
}

@(test)
test_semantic_tight_arena_oom_safety :: proc(t: ^testing.T) {
	// Parse a moderately sized program into a roomy arena, then run semantic.analyze into
	// tight Static_VM arenas (4 KiB..16 KiB) to exercise _builder_init, scoping, nodes, and CFG OOM paths.
	sb := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 80 {
		fmt.sbprintf(&sb, "function fn_%d(a, b) {{ var v = a + b; if (v) {{ return v; }} return 0; }}\n", i)
		fmt.sbprintf(&sb, "var dup = %d;\n", i)
	}
	src := strings.to_string(sb)

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena), nil)
	defer arena.destroy(&parse_arena)
	parse_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&parse_bag, {}, arena.allocator(&parse_arena)), nil)
	sf, sf_err := source.from_string(sp.Source_Id(1), "oom_sem.js", src, source.descriptor_js(.Script))
	testing.expect_value(t, sf_err, nil)
	pres := parser.parse(&parse_arena, &sf, &parse_bag)
	testing.expect(t, !pres.has_errors && pres.program != nil)

	for sz in ([?]uint{4096, 8192, 16384}) {
		tight: arena.Arena
		testing.expect_value(
			t,
			arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = sz, commit_size = 4096}),
			nil,
		)
		sem_bag: diag.Diag_Bag
		_ = diag.bag_init(&sem_bag, {}, context.allocator)

		sres := analyze(
			&tight,
			pres.program,
			&sem_bag,
			Semantic_Options{build_nodes = true, build_cfg = true, eval_enums = true},
		)
		testing.expectf(t, sres.has_errors, "tight semantic arena (%dB) must report OOM cleanly without crashing", sz)

		diag.bag_destroy(&sem_bag)
		arena.destroy(&tight)
	}
}

@(test)
test_semantic_deep_left_recursive_and_dos_hardening :: proc(t: ^testing.T) {
	// 1. 20k-node left-recursive Binary_Expr (`a + a + ...`) must not stack-overflow.
	{
		sb := strings.builder_make(0, 64 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "var a = 1; var r = a")
		for _ in 0 ..< 20_000 {
			strings.write_string(&sb, "+a")
		}
		strings.write_byte(&sb, ';')

		run: _Test_Run
		_run_analyze(t, &run, strings.to_string(sb), source.descriptor_js(.Script))
		defer _run_destroy(&run)
		testing.expect_value(t, run.parser_errs, 0)
		testing.expect(t, !run.sem.has_errors)
	}

	// 2. 10k-node mixed left-recursive Call_Expr + Static_Member_Expr (`f().a().a()...`) must not stack-overflow.
	{
		sb := strings.builder_make(0, 64 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "function f() { return f; } f()")
		for _ in 0 ..< 5_000 {
			strings.write_string(&sb, ".a()")
		}
		strings.write_byte(&sb, ';')

		run: _Test_Run
		_run_analyze(t, &run, strings.to_string(sb), source.descriptor_js(.Script))
		defer _run_destroy(&run)
		testing.expect_value(t, run.parser_errs, 0)
		testing.expect(t, !run.sem.has_errors)
	}

	// 3. 3k repeated `var x` redeclarations must complete in O(N) (no O(N^2) tail walk).
	{
		sb := strings.builder_make(0, 32 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 3_000 {
			strings.write_string(&sb, "var x = 1;\n")
		}

		run: _Test_Run
		_run_analyze(t, &run, strings.to_string(sb), source.descriptor_js(.Script))
		defer _run_destroy(&run)
		testing.expect_value(t, run.parser_errs, 0)
		testing.expect(t, !run.sem.has_errors)
	}

	// 4. 2k interleaved nested class element & private ref additions must stay O(N) amortized.
	{
		tbl: Class_Table
		testing.expect_value(t, class_table_init(&tbl, context.allocator), nil)
		defer class_table_destroy(&tbl)

		outer := class_table_enter_class(&tbl, syntax.Node_Id(1))
		for i in 0 ..< 2_000 {
			_ = class_table_add_element(&tbl, outer, Class_Element_Record{
				name       = str.Atom(i + 1),
				is_private = true,
			})
			class_table_add_private_ref(&tbl, outer, Private_Ident_Ref{
				name    = str.Atom(i + 1),
				node_id = syntax.Node_Id(i + 10),
			})
			inner := class_table_enter_class(&tbl, syntax.Node_Id(10_000 + i))
			_ = class_table_add_element(&tbl, inner, Class_Element_Record{
				name       = str.Atom(1),
				is_private = true,
			})
			class_table_add_private_ref(&tbl, inner, Private_Ident_Ref{
				name    = str.Atom(1),
				node_id = syntax.Node_Id(20_000 + i),
			})
			class_table_leave_class(&tbl)
		}
		class_table_leave_class(&tbl)

		testing.expect_value(t, len(class_table_elements(&tbl, outer)), 2_000)
		testing.expect_value(t, len(class_table_private_refs(&tbl, outer)), 2_000)
		testing.expect_value(t, class_table_elements(&tbl, outer)[0].name, str.Atom(1))
		testing.expect_value(t, class_table_elements(&tbl, outer)[1999].name, str.Atom(2_000))
	}
}

@(test)
test_ast_nodes_present_kinds_bit_packing :: proc(t: ^testing.T) {
	for k in ast.Ast_Kind {
		nodes: Ast_Nodes
		testing.expect_value(t, ast_nodes_init(&nodes, 4, context.allocator), nil)
		defer ast_nodes_destroy(&nodes)

		ast_nodes_push_kind(&nodes, nil, k, syntax.Node_Id(0), syntax.NODE_ID_NONE, syntax.SCOPE_ID_NONE, cfg.BLOCK_ID_NONE, {})

		expected: ast.Ast_Kind_Set
		if k != .Invalid {
			expected += {k}
		}
		testing.expectf(
			t,
			nodes.present_kinds == expected,
			"Ast_Nodes.present_kinds bit mismatch for Ast_Kind.%v: got %v, want %v",
			k,
			nodes.present_kinds,
			expected,
		)
	}
}
