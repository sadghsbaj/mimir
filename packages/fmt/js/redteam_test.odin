#+vet explicit-allocators
package fmt_js

import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"

@(private = "file")
_rt_reparse_check :: proc(
	t: ^testing.T,
	src: string,
	desc: source.Source_Descriptor,
	expected_comments: u32,
	label: string,
	loc := #caller_location,
) {
	a: arena.Arena
	init_err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, init_err == nil, "arena init", loc = loc)
	defer arena.destroy(&a)

	sf, sf_err := source.from_string(sp.SOURCE_ID_NONE, "<redteam>", src, desc)
	testing.expect(t, sf_err == nil, "source.from_string", loc = loc)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(&a))
	res := parser.parse(&a, &sf, &bag, parser.Parse_Options{
		omit_parens        = false,
		attach_comments    = true,
		skip_module_record = true,
	})
	if res.has_errors || res.has_fatal_error || res.program == nil || bag.error_count > 0 {
		for d in bag.items {
			log.errorf("[%s] reparse diag: tag=%s hint=%s span=%d..%d", label, d.tag, d.hint, d.span.start, d.span.end)
		}
		log.errorf("[%s] reparse failed on:\n%s", label, src)
		testing.expect(t, false, "reparse must have 0 syntax errors", loc = loc)
		return
	}
	if u32(len(res.program.comments)) != expected_comments {
		log.errorf("[%s] reparse comment count drift: expected=%d got=%d\nOUT:\n%s", label, expected_comments, len(res.program.comments), src)
		testing.expect(t, false, "reparse comment count must match", loc = loc)
	}
}

@(private = "file")
_rt_check_both_semi_modes :: proc(
	t: ^testing.T,
	src: string,
	desc: source.Source_Descriptor,
	label: string,
	loc := #caller_location,
) -> (
	out_always: string,
	out_as_needed: string,
) {
	alloc := context.allocator
	modes := [2]ir.Semicolon_Style{.Always, .As_Needed}
	outs: [2]string

	for mi in 0 ..< 2 {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.semicolons = modes[mi]

		res1 := format_js(src, desc, opts, nil, nil, sp.SOURCE_ID_NONE, alloc)
		if !res1.ok || res1.comments_in != res1.comments_out {
			log.errorf("[%s mode=%v] format1 failed ok=%v skipped=%v cin=%d cout=%d", label, modes[mi], res1.ok, res1.skipped_syntax_error, res1.comments_in, res1.comments_out)
			testing.expect(t, false, "format1 ok + comment preservation", loc = loc)
			if len(res1.output) > 0 {
				delete(res1.output, alloc)
			}
			continue
		}

		_rt_reparse_check(t, res1.output, desc, res1.comments_in, label, loc = loc)

		res2 := format_js(res1.output, desc, opts, nil, nil, sp.SOURCE_ID_NONE, alloc)
		defer if len(res2.output) > 0 {
			delete(res2.output, alloc)
		}
		if !res2.ok || res2.output != res1.output {
			log.errorf("[%s mode=%v] non-idempotent!\n--- PASS 1 ---\n%s\n--- PASS 2 ---\n%s", label, modes[mi], res1.output, res2.output)
			testing.expect(t, false, "strict idempotency", loc = loc)
		}

		outs[mi] = res1.output
	}

	return outs[0], outs[1]
}

// =============================================================================
// 1. ASI Hazards (Both .Always and .As_Needed)
// =============================================================================

@(test)
test_redteam_asi_hazards :: proc(t: ^testing.T) {
	js := source.descriptor_js(.Module)
	ts := source.descriptor_ts(.Module)
	alloc := context.allocator

	// Core ASI starters: [, (, `, /, +, -, ++, --
	{
		src := "const a = 1;\n[1, 2].forEach((x) => x);\nconst b = 1;\n(x + y)();\nconst c = 1;\n`tpl`;\nconst d = 1;\n/re/.test(s);\nconst e = 1;\n+x;\nconst f = 1;\n-x;\nconst g = 1;\n++x;\nconst h = 1;\n--x;\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, js, "asi_core_starters")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_n, "\n;[1, 2].forEach"), "leading semi before [")
		testing.expect(t, strings.contains(out_n, "\n;(x + y)()"), "leading semi before (")
		testing.expect(t, strings.contains(out_n, "\n;`tpl`"), "leading semi before template")
		testing.expect(t, strings.contains(out_n, "\n;/re/.test(s)"), "leading semi before regex")
		testing.expect(t, strings.contains(out_n, "\n;+x"), "leading semi before +")
		testing.expect(t, strings.contains(out_n, "\n;-x"), "leading semi before -")
		testing.expect(t, strings.contains(out_n, "\n;++x"), "leading semi before ++")
		testing.expect(t, strings.contains(out_n, "\n;--x"), "leading semi before --")
	}

	// Regression: parenthesized member/assignment LHS must emit leading `;` in As_Needed mode!
	{
		src := "let c = {};\n(c ? 0 : 1).foo = 1;\nlet x = {};\n(x as any).bar = 2;\nlet y = {};\n(y as any)[k] = 3;\nlet n;\nvar i = a[b];\n(n = r[i]).configurable = true;\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "asi_paren_member_lhs")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_n, "\n;(c ? 0 : 1).foo = 1"), "leading semi before (cond).foo = 1")
		testing.expect(t, strings.contains(out_n, "\n;(x as any).bar = 2"), "leading semi before (x as any).bar = 2")
		testing.expect(t, strings.contains(out_n, "\n;(y as any)[k] = 3"), "leading semi before (y as any)[k] = 3")
		testing.expect(t, strings.contains(out_n, "\n;(n = r[i]).configurable = true"), "leading semi before (n = r[i]).configurable")
	}

	// Regression: blank line + trailing/inter-statement comments before detached `;` in As_Needed mode!
	{
		src := "import { Fragment } from \"react\"; // trailing\n\nlet a = 1;\n\n// inter-statement comment\n(a as any) = 2;\n\nfunction f(ok: boolean, arr: number[] | undefined) {\n  if (ok) return false;\n\n  // after unbraced if\n  (arr || (arr = [])).push(1);\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "asi_detached_semi_blank_lines")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_n, "let a = 1\n\n// inter-statement comment\n;(a as any) = 2"), "blank line + comment before ;(a as any)")
		testing.expect(t, strings.contains(out_n, "    return false\n\n  // after unbraced if\n  ;(arr || (arr = [])).push(1)"), "unbraced if + blank line + comment before ;(...)")
	}

	// Return / throw with multiline block comments.
	{
		src := "function f(x) {\n  return (\n    /* multi\n       line */\n    x + 1\n  );\n}\nfunction g(err) {\n  throw (\n    /* multi\n       line */\n    err\n  );\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, js, "asi_return_throw_multiline")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "return ("), "return keeps parens")
		testing.expect(t, strings.contains(out_a, "throw ("), "throw keeps parens")
	}

	// Class fields followed by [computed](), *gen(), async [x](), and bare contextual modifier field names (`static; y = 4`).
	{
		src := "class C {\n  a = 1;\n  [computed]() {}\n  b = 2;\n  *gen() {}\n  c = 3;\n  async [x]() {}\n  static;\n  y = 4;\n  get;\n  m() {}\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, js, "asi_class_members")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_n, "a = 1;\n  [computed]() {}"), "semi before [computed]()")
		testing.expect(t, strings.contains(out_n, "b = 2;\n  *gen() {}"), "semi before *gen()")
		testing.expect(t, strings.contains(out_n, "static;\n  y = 4"), "semi after bare static field")
		testing.expect(t, strings.contains(out_n, "get;\n  m() {}"), "semi after bare get field")
	}
}

// =============================================================================
// 2. Precedence, TypeScript Casts, Instantiation, For-In, JSX Traps
// =============================================================================

@(test)
test_redteam_precedence_and_semantic_traps :: proc(t: ^testing.T) {
	js := source.descriptor_js(.Module)
	ts := source.descriptor_ts(.Module)
	tsx := source.descriptor_tsx(.Module)
	alloc := context.allocator

	// Arithmetic, exponentiation, nullish, new, numeric member, stmt-start parens, unary +/-
	{
		src := "const r = [\n  a - (b - c),\n  a / (b / c),\n  (a ** b) ** c,\n  (-a) ** 2,\n  (-1) ** 2,\n  a ?? (b || c),\n  (a && b) ?? c,\n  (a ?? b) && c,\n  new (f())(),\n  new (a.b())(),\n  (1).toString(),\n  (1_000).toString(),\n  a + +b,\n  a - -b,\n  a + ++b,\n  a - --b,\n];\n({ a: 1 }).a;\n(function() {})();\n(class {});\nconst fn = () => ({ a: 1 });\nexport default (function() {})();\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, js, "prec_js_traps")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "a - (b - c)"), "a - (b - c)")
		testing.expect(t, strings.contains(out_a, "a / (b / c)"), "a / (b / c)")
		testing.expect(t, strings.contains(out_a, "(a ** b) ** c"), "(a ** b) ** c")
		testing.expect(t, strings.contains(out_a, "(-a) ** 2"), "(-a) ** 2")
		testing.expect(t, strings.contains(out_a, "(-1) ** 2"), "(-1) ** 2")
		testing.expect(t, strings.contains(out_a, "a ?? (b || c)"), "a ?? (b || c)")
		testing.expect(t, strings.contains(out_a, "(a && b) ?? c"), "(a && b) ?? c")
		testing.expect(t, strings.contains(out_a, "(a ?? b) && c"), "(a ?? b) && c")
		testing.expect(t, strings.contains(out_a, "new (f())()"), "new (f())()")
		testing.expect(t, strings.contains(out_a, "new (a.b())()"), "new (a.b())()")
		testing.expect(t, strings.contains(out_a, "(1).toString()"), "(1).toString()")
		testing.expect(t, strings.contains(out_a, "(1_000).toString()"), "(1_000).toString()")
		testing.expect(t, strings.contains(out_a, "() => ({ a: 1 })"), "() => ({ a: 1 })")
		testing.expect(t, strings.contains(out_a, "export default (function() {})();"), "export default IIFE")
	}

	// Regression: `for` init with `in` inside Expr, Variable_Declaration, `using`, and destructuring default.
	{
		src := "for ((a in b);;) {}\nfor (let x = (a in b);;) {}\nfor (using u = (a in b);;) {}\nfor (const { k = (a in b) } = o;;) {}\nfor (const fn = () => (a in b);;) {}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "prec_for_init_in")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "for ((a in b);;)"), "for expr in")
		testing.expect(t, strings.contains(out_a, "for (let x = (a in b);;)"), "for let init in")
		testing.expect(t, strings.contains(out_a, "for (using u = (a in b);;)"), "for using init in")
		testing.expect(t, strings.contains(out_a, "for (const { k = (a in b) } = o;;)"), "for pattern default in")
	}

	// Regression: TS assignment targets `(x as any) = 1`, `(<any>x) = 1`, `(x satisfies any) = 1`,
	// optional chaining + non-null, instantiation element access `(f<number>)["x"]`, `x as T satisfies U`.
	{
		src := "let x: any = 0;\n(x as any) = 1;\n(<any>x) = 2;\n(x satisfies any) = 3;\nconst r = [a?.b!, (a?.b)!, (a?.b)(), x as T satisfies U, (f<number>)[\"x\"], (f<number>).y];\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "prec_ts_assign_and_inst")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "(x as any) = 1;"), "as assign parens")
		testing.expect(t, strings.contains(out_a, "(<any>x) = 2;"), "angle assertion assign parens")
		testing.expect(t, strings.contains(out_a, "(x satisfies any) = 3;"), "satisfies assign parens")
		testing.expect(t, strings.contains(out_a, "(f<number>)[\"x\"]"), "instantiation computed member parens")
		testing.expect(t, strings.contains(out_a, "(f<number>).y"), "instantiation static member parens")
	}

	// Regression: TSX generic arrow `<T,>`, JSX callee `(<Div />)(<this />)`, JSX sequence expr `<A>{(a, b)}</A>`.
	{
		src := "const id = <T,>(x: T) => x;\nconst idConst = <const T,>(x: T) => x;\nfunction m() {\n  (<Div.Element />)(<this />);\n  return <A x={(a, b)}>{(a, b)}</A>;\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, tsx, "tsx_parens_and_generic")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "<T,>(x: T) => x"), "TSX arrow trailing comma")
		testing.expect(t, strings.contains(out_a, "(<Div.Element />)(<this />);"), "JSX callee parens")
		testing.expect(t, strings.contains(out_a, "<A x={(a, b)}>{(a, b)}</A>"), "JSX sequence expr parens")
	}
}

// =============================================================================
// 3. Comments, Decorators, Ambient/Overloads, Index Signatures, Escapes, Unicode
// =============================================================================

@(test)
test_redteam_comments_ts_decorators_and_edge_cases :: proc(t: ^testing.T) {
	js := source.descriptor_js(.Module)
	ts := source.descriptor_ts(.Module)
	dts := source.descriptor_dts(.Module)
	tsx := source.descriptor_tsx(.Module)
	alloc := context.allocator

	// Regression: consecutive trailing `//` line comments MUST NEVER merge onto one line!
	{
		src := "type Feature =\n  | \"A\" // comment A\n  // section B\n  | \"B\" // comment B\n  // section C\n  | \"C\";\nconst v = cond\n  // line 1\n  // line 2\n  ? yes()\n  // line 3\n  // line 4\n  : no();\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "consecutive_trailing_line_comments")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, !strings.contains(out_a, "// comment A // section B"), "no merged // comments in union")
		testing.expect(t, !strings.contains(out_a, "// line 1 // line 2"), "no merged // comments in ternary")
	}

	// Regression: `//` line comment inside template `${...}` and JSX `{...}` must stay inside `}`!
	{
		src := "const s = `a ${/* c1 */ x /* c2 */} b ${y // inside tpl\n} c`;\nconst el = <div>\n  {x // inside jsx\n  }\n  <span>ok</span>\n</div>;\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, tsx, "line_comment_in_tpl_and_jsx")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, !strings.contains(out_a, "{x} // inside jsx"), "line comment must not leak into JSX text")
		testing.expect(t, !strings.contains(out_a, "c`; // inside tpl"), "line comment must not leak outside template")
	}

	// Regression: decorators before vs after `export` / `export default`, plus `@(x)(1)` & `@(x).y` idempotency.
	{
		src := "@dec\nexport class A {}\nexport @dec class B {}\n@dec\nexport default class C {}\nclass E {\n  @(x)(1) a() {}\n  @(x).y b() {}\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "decorators_export_and_parens")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "@dec\nexport class A {}"), "preserve @dec before export")
		testing.expect(t, strings.contains(out_a, "export @dec\nclass B {}"), "preserve export @dec")
		testing.expect(t, strings.contains(out_a, "@dec\nexport default class C {}"), "preserve @dec before export default")
	}

	// Regression: ambient functions inside `declare global` / `declare namespace` + TS function overloads
	// must NOT gain spurious `declare` keyword, and `{ [k: string]: string; }` must NOT double-emit `;;`!
	{
		src := "interface RegExpMatchArray {\n  groups?: {\n    [key: string]: string;\n  };\n}\ndeclare global {\n  function helper(x: number): void;\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, dts, "dts_ambient_fn_and_index_sig")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, !strings.contains(out_a, "declare function helper"), "no spurious declare inside declare global")
		testing.expect(t, !strings.contains(out_a, ";;"), "no double semicolon on Ts_Index_Signature")
	}
	{
		src := "function overload(x: string): string;\nfunction overload(x: number): number;\nfunction overload(x: string | number) {\n  return x;\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "ts_function_overloads")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, !strings.contains(out_a, "declare function"), "overloads must not emit declare")
	}

	// Regression: speculative TS `<` backtrack with trailing comma (e.g. `Debug.assert(a < B, "msg",)`).
	{
		src := "Debug.assert(\n  state < TransformationState.Completed,\n  \"Cannot modify after completion.\",\n);\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "ts_speculative_generic_backtrack")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "state < TransformationState.Completed"), "preserve < comparison")
	}

	// Regression: escaped contextual/reserved keyword identifiers (`\u0061s`, `l\u0065t`, `st\u0061tic`).
	{
		src := "import { type as \\u0061s } from \"m\";\nexport { type \\u0061s } from \"m\";\nfor (l\\u0065t of []) {}\nclass K {\n  st\\u0061tic\n  x\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "escaped_keyword_idents")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "\\u0061s"), "preserve escaped \\u0061s")
		testing.expect(t, strings.contains(out_a, "l\\u0065t"), "preserve escaped l\\u0065t")
	}

	// Modern TS features: `using`/`await using`, `import type`, `export type * as ns`, `satisfies`,
	// `const` type params, variance `in out T`, mapped types `-readonly`/`-?`/`as`, conditional `infer U extends V`.
	{
		src := "import type { A } from 'm';\nexport type * as ns from 'm';\ntype M<T> = { -readonly [K in keyof T as `k_${string & K}`]-?: T[K] };\ntype C<T> = T extends Array<infer U extends string> ? U : never;\ntype V<in out T> = (x: T) => T;\nasync function f<const T>(x: T) {\n  using a = get();\n  await using b = get();\n  return x satisfies unknown;\n}\n"
		out_a, out_n := _rt_check_both_semi_modes(t, src, ts, "modern_ts_features")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect(t, strings.contains(out_a, "export type * as ns from \"m\";"), "export type * as ns")
		testing.expect(t, strings.contains(out_a, "-readonly ["), "mapped -readonly")
		testing.expect(t, strings.contains(out_a, "]-?:"), "mapped -?")
		testing.expect(t, strings.contains(out_a, "infer U extends string"), "infer extends")
		testing.expect(t, strings.contains(out_a, "in out T"), "variance in out")
	}

	// Regex vs division, empty/comment-only, CRLF, UTF-8 BOM, astral Unicode (emoji/CJK), deep nesting (220).
	{
		out_a, out_n := _rt_check_both_semi_modes(t, "", js, "empty_file")
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expect_value(t, out_a, "")

		c_a, c_n := _rt_check_both_semi_modes(t, "// line\r\n/* block */\r\n", js, "comment_only_crlf")
		defer delete(c_a, alloc)
		defer delete(c_n, alloc)
		testing.expect_value(t, c_a, "// line\n/* block */\n")

		bom_a, bom_n := _rt_check_both_semi_modes(t, "\xef\xbb\xbfconst x = \"日本語🎉\";\r\nconst r = a / /b\\/c/gi.source.length;\r\n", js, "bom_crlf_unicode_regex")
		defer delete(bom_a, alloc)
		defer delete(bom_n, alloc)
		testing.expect(t, strings.contains(bom_a, "日本語🎉"), "astral unicode preserved")
		testing.expect(t, strings.contains(bom_a, "/b\\/c/gi"), "regex preserved")

		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "const deep = ")
		for _ in 0 ..< 220 {
			strings.write_string(&sb, "[")
		}
		strings.write_string(&sb, "1")
		for _ in 0 ..< 220 {
			strings.write_string(&sb, "]")
		}
		strings.write_string(&sb, ";\n")
		d_a, d_n := _rt_check_both_semi_modes(t, strings.to_string(sb), js, "deep_nesting_220")
		defer delete(d_a, alloc)
		defer delete(d_n, alloc)
		testing.expect(t, len(d_a) > 400, "deep nesting formatted")
	}
}

@(test)
test_redteam_lhs_parens_assign_update_and_for_let :: proc(t: ^testing.T) {
	js_script := source.descriptor_js(.Script)
	js_mod := source.descriptor_js(.Module)
	ts_mod := source.descriptor_ts(.Module)
	alloc := context.allocator

	// Round-trip invariant: every case must format cleanly, re-parse with 0 syntax errors,
	// and be strictly 2-pass idempotent under both `.Always` and `.As_Needed`.
	Case :: struct {
		label: string,
		src:   string,
		desc:  source.Source_Descriptor,
	}
	cases := [?]Case{
		{"obj_member_assign", "({ a: 1 }).a = 2;\n", js_mod},
		{"obj_computed_assign", "({ a: 1 })[\"a\"] = 2;\n", js_mod},
		{"obj_member_postfix_update", "({ a: 1 }).a++;\n", js_mod},
		{"obj_computed_postfix_update", "({ a: 1 })[\"a\"]--;\n", js_mod},
		{"arrow_obj_member_postfix_update", "const f = () => ({ a: 1 }).a++;\n", js_mod},
		{"arrow_obj_member_assign", "const f = () => ({ a: 1 }).a = 2;\n", js_mod},
		{"fn_member_assign", "(function(){}).x = 1;\n", js_mod},
		{"fn_member_postfix_update", "(function(){}).x++;\n", js_mod},
		{"class_member_assign", "(class{}).x = 1;\n", js_mod},
		{"class_member_postfix_update", "(class{}).x++;\n", js_mod},
		{"ts_obj_non_null_assign", "({ a: 1 })!.a = 2;\n", ts_mod},
		{"ts_obj_non_null_update", "({ a: 1 })!.a++;\n", ts_mod},
		{"let_computed_chain_assign", "(let)[0].a = 1;\n", js_script},
		{"let_computed_chain_update", "(let)[0].a++;\n", js_script},
		{"for_of_let_ident", "for ((let) of arr) {}\n", js_script},
		{"for_of_let_member", "for ((let).a of arr) {}\n", js_script},
		{"for_of_let_computed", "for ((let)[0] of arr) {}\n", js_script},
		{"for_await_of_let_member", "async function g() {\n  for await ((let).a of arr) {}\n}\n", js_script},
		{"for_in_let_computed", "for ((let)[0] in obj) {}\n", js_script},
		{"for_in_let_ident", "for ((let) in obj) {}\n", js_script},
		{"for_in_let_computed_member", "for ((let)[0].a in obj) {}\n", js_script},
		{"for_of_object_destructure", "for ({ a } of arr) {}\n", js_mod},
		{"for_of_async_ident", "for ((async) of arr) {}\n", js_mod},
		{"for_of_async_member", "for (async.a of arr) {}\n", js_mod},
		{"for_init_let_computed_assign", "for ((let)[0] = 1; ; ) {}\n", js_script},
		{"for_init_let_computed_update", "for ((let)[0]++; ; ) {}\n", js_script},
	}

	for c in cases {
		out_a, out_n := _rt_check_both_semi_modes(t, c.src, c.desc, c.label)
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
	}
}

@(test)
test_redteam_member_call_chain_comment_matrix :: proc(t: ^testing.T) {
	js := source.descriptor_js(.Module)
	alloc := context.allocator

	// Comment-placement matrix across every position of a chained method call:
	// MUST preserve 100% of comments (0 DIAG_F_COMMENT_LOSS), re-parse cleanly, and stay idempotent.
	cases := [?]struct {
		label: string,
		src:   string,
	}{
		{"head_before_prop", "a.b()./* keep */c();\n"},
		{"mid_before_prop", "a./* keep */b().c();\n"},
		{"head_after_prop", "a.b().c/* keep */();\n"},
		{"mid_after_prop", "a.b/* keep */().c();\n"},
		{"mid_after_call", "a.b()/* keep */.c();\n"},
		{"head_after_call", "a.b().c()/* keep */;\n"},
		{"deep_chain_mid_prop_comment", "a.b().c()./* keep */d().e();\n"},
		{"deep_chain_mid_call_comment", "a.b().c().d()/* keep */.e().f();\n"},
		{"multi_comments_in_chain", "a./* c1 */b()/* c2 */./* c3 */c/* c4 */();\n"},
		{"line_comment_before_head_prop", "a.b()\n  // keep\n  .c();\n"},
		{"line_comment_before_mid_prop", "a\n  // keep\n  .b()\n  .c();\n"},
		{"line_comment_after_head_prop", "a.b().c // keep\n  ();\n"},
	}

	for c in cases {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, alloc)
		defer diag.bag_destroy(&bag)

		res := format_js(c.src, js, ir.DEFAULT_FORMAT_OPTIONS, nil, &bag, sp.SOURCE_ID_NONE, alloc)
		defer if len(res.output) > 0 {
			delete(res.output, alloc)
		}
		testing.expectf(t, res.ok, "[%s] format_js must succeed", c.label)
		testing.expect_value(t, bag.error_count, u32(0))
		testing.expect_value(t, res.comments_out, res.comments_in)

		out_a, out_n := _rt_check_both_semi_modes(t, c.src, js, c.label)
		defer delete(out_a, alloc)
		defer delete(out_n, alloc)
		testing.expectf(t, strings.contains(out_a, "/* ") || strings.contains(out_a, "// "),
			"[%s] comment must remain in output: %s", c.label, out_a)
	}
}
