package css_parser

import "base:runtime"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

@(private = "file")
_parse_css :: proc(
	t: ^testing.T,
	text: string,
	opts: Css_Parse_Options = {},
) -> (
	a: arena.Arena,
	bag: diag.Diag_Bag,
	sf: source.Source_File,
	res: Parse_Result,
) {
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil, "arena init")

	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None, "bag init")

	sf_err: source.Source_Error
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "test.css", text, {})
	testing.expect(t, sf_err == nil, "source init")

	res = parse(&a, &sf, &bag, opts)
	return
}

// =============================================================================
// 1. Standard Rules, Declarations, !important, Custom Properties & Escapes
// =============================================================================

@(test)
test_standard_rules_declarations_and_escapes :: proc(t: ^testing.T) {
	src := `
.btn {
	color: #ff00aa !important;
	padding: 10px 2rem;
	--empty: ;
	--accent: var(--brand, oklch(65% 0.15 240));
	--block: { a: 1; };
	width: calc(100% - 20px);
	height: --my-fn(10px, 20px);
	c\6f lor: "hello\20 world";
}
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "standard CSS should parse without errors")
	testing.expect(t, !res.oom_hit)
	testing.expect(t, res.sheet != nil)
	testing.expect_value(t, res.sheet.id, css_syntax.NODE_ID_ROOT)
	testing.expect(t, .Has_Custom_Props in res.sheet.flags)
	testing.expect_value(t, len(res.sheet.items), 1)

	rule, is_rule := res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect(t, is_rule)
	testing.expect(t, .Has_Declarations in rule.flags)
	testing.expect_value(t, len(rule.selectors), 1)
	testing.expect_value(t, len(rule.items), 8)

	// Decl 0: color: #ff00aa !important;
	d0, ok0 := rule.items[0].(^css_ast.Declaration)
	testing.expect(t, ok0)
	testing.expect_value(t, d0.name, "color")
	testing.expect(t, .Is_Important in d0.flags)
	testing.expect(t, .Has_Semicolon in d0.flags)
	testing.expect(t, !sp.is_none(d0.important_span))
	testing.expect_value(t, len(d0.values), 1)
	testing.expect_value(t, d0.values[0].kind, css_ast.Value_Kind.Hash)

	// Decl 1: padding: 10px 2rem;
	d1 := rule.items[1].(^css_ast.Declaration)
	testing.expect_value(t, d1.name, "padding")
	testing.expect_value(t, len(d1.values), 2)
	testing.expect_value(t, d1.values[0].kind, css_ast.Value_Kind.Dimension)
	testing.expect_value(t, d1.values[0].unit, css_syntax.Unit_Kind.Px)
	testing.expect_value(t, d1.values[0].payload.num, f64(10))
	testing.expect_value(t, d1.values[1].unit, css_syntax.Unit_Kind.Rem)
	testing.expect_value(t, d1.values[1].payload.num, f64(2))

	// Decl 2: --empty: ;
	d2 := rule.items[2].(^css_ast.Declaration)
	testing.expect_value(t, d2.name, "--empty")
	testing.expect(t, .Is_Custom_Property in d2.flags)
	testing.expect(t, .Has_Semicolon in d2.flags)
	testing.expect_value(t, len(d2.values), 0)

	// Decl 3: --accent: var(...)
	d3 := rule.items[3].(^css_ast.Declaration)
	testing.expect(t, .Is_Custom_Property in d3.flags)
	testing.expect(t, .Has_Var_Ref in d3.flags)

	// Decl 4: --block: { a: 1; };
	d4 := rule.items[4].(^css_ast.Declaration)
	testing.expect(t, .Is_Custom_Property in d4.flags)
	testing.expect_value(t, len(d4.values), 1)
	testing.expect_value(t, d4.values[0].kind, css_ast.Value_Kind.Simple_Block)
	testing.expect_value(t, d4.values[0].payload.block.delim, css_ast.Block_Delim.Curly)

	// Decl 5: width: calc(...)
	d5 := rule.items[5].(^css_ast.Declaration)
	testing.expect(t, .Has_Calc in d5.flags)

	// Decl 6: height: --my-fn(10px, 20px);
	d6 := rule.items[6].(^css_ast.Declaration)
	testing.expect_value(t, len(d6.values), 1)
	testing.expect_value(t, d6.values[0].kind, css_ast.Value_Kind.Function)
	testing.expect(t, .Is_Custom_Func in d6.values[0].flags)
	testing.expect(t, .Is_Custom_Func in d6.values[0].payload.func.flags)
	testing.expect_value(t, d6.values[0].payload.func.name, "--my-fn")

	// Decl 7: escaped ident & string
	d7 := rule.items[7].(^css_ast.Declaration)
	testing.expect(t, .Name_Escaped in d7.flags)
	testing.expect_value(t, d7.name, "color")
	testing.expect_value(t, len(d7.values), 1)
	testing.expect_value(t, d7.values[0].kind, css_ast.Value_Kind.String)
	testing.expect(t, .Escaped in d7.values[0].flags)
	testing.expect(t, d7.values[0].payload.decoded != nil)
	testing.expect_value(t, d7.values[0].payload.decoded.text, "hello world")
}

// =============================================================================
// 2. Selectors L4/L5 + 2023-2026 + Chained Pseudos + Dialects
// =============================================================================

@(test)
test_modern_selectors_and_chained_pseudos :: proc(t: ^testing.T) {
	src := `
svg|a#main.hero[data-role="nav" i]:is(.active, .current):where(.a, 123invalid, .b):not(.hidden) {}
.card:has(> img, + .note) {}
li:nth-child(2n+1 of .visible), li:nth-last-child(odd), li:nth-of-type(-n+3), li:nth-col(4) {}
.car::scroll-button(*), ::view-transition-group(*.card), ::view-transition-group-children(cards), ::picker(select) {}
:heading(1, 2), .car::column::scroll-marker:target-current, li::before::marker, ::search-text:current {}
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "modern 2025/2026 selectors should parse cleanly (including forgiving :where)")
	testing.expect_value(t, len(res.sheet.items), 5)

	// Rule 0: namespace, id, class, attr, :is, forgiving :where, :not
	r0 := res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect_value(t, len(r0.selectors), 1)
	c0 := r0.selectors[0].compounds[0]
	testing.expect(t, c0.type_sel != nil)
	testing.expect_value(t, c0.type_sel.ns, "svg")
	testing.expect_value(t, c0.type_sel.name, "a")
	testing.expect(t, .Has_Ns in c0.type_sel.flags)
	testing.expect_value(t, len(c0.sub_selectors), 6)

	attr_sel := c0.sub_selectors[2].(^css_ast.Attr_Selector)
	testing.expect_value(t, attr_sel.name, "data-role")
	testing.expect_value(t, attr_sel.matcher, css_ast.Attr_Matcher.Exact)
	testing.expect_value(t, attr_sel.value, "nav")
	testing.expect_value(t, attr_sel.modifier, css_ast.Attr_Modifier.I)

	where_sel := c0.sub_selectors[4].(^css_ast.Pseudo_Class_Selector)
	testing.expect_value(t, where_sel.name, "where")
	testing.expect_value(t, where_sel.arg.form, css_ast.Pseudo_Arg_Form.Selector_List)
	// Forgiving :where(.a, 123invalid, .b) keeps the 2 valid selectors without emitting errors.
	testing.expect_value(t, len(where_sel.arg.data.selectors), 2)

	// Rule 1: .card:has(> img, + .note)
	r1 := res.sheet.items[1].(^css_ast.Style_Rule)
	has_sel := r1.selectors[0].compounds[0].sub_selectors[1].(^css_ast.Pseudo_Class_Selector)
	testing.expect_value(t, has_sel.name, "has")
	testing.expect_value(t, len(has_sel.arg.data.selectors), 2)
	testing.expect(t, .Is_Relative in has_sel.arg.data.selectors[0].flags)
	testing.expect_value(t, has_sel.arg.data.selectors[0].compounds[0].combinator_before, css_ast.Combinator.Child)
	testing.expect_value(t, has_sel.arg.data.selectors[1].compounds[0].combinator_before, css_ast.Combinator.Next_Sibling)

	// Rule 2: :nth-child(2n+1 of .visible), odd, -n+3, 4
	r2 := res.sheet.items[2].(^css_ast.Style_Rule)
	testing.expect_value(t, len(r2.selectors), 4)
	nth0 := r2.selectors[0].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector).arg.data.nth
	testing.expect_value(t, nth0.a, i32(2))
	testing.expect_value(t, nth0.b, i32(1))
	testing.expect(t, .Has_Of in nth0.flags)
	testing.expect_value(t, len(nth0.of_selectors), 1)

	nth1 := r2.selectors[1].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector).arg.data.nth
	testing.expect(t, .Is_Odd in nth1.flags)
	testing.expect_value(t, nth1.a, i32(2))
	testing.expect_value(t, nth1.b, i32(1))

	nth2 := r2.selectors[2].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector).arg.data.nth
	testing.expect_value(t, nth2.a, i32(-1))
	testing.expect_value(t, nth2.b, i32(3))

	nth3 := r2.selectors[3].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector).arg.data.nth
	testing.expect_value(t, nth3.a, i32(0))
	testing.expect_value(t, nth3.b, i32(4))

	// Rule 3: functional pseudo-elements with wildcards & view-transition selectors
	r3 := res.sheet.items[3].(^css_ast.Style_Rule)
	testing.expect_value(t, len(r3.selectors), 4)
	scroll_btn := r3.selectors[0].compounds[0].sub_selectors[1].(^css_ast.Pseudo_Element_Selector)
	testing.expect_value(t, scroll_btn.name, "scroll-button")
	testing.expect_value(t, scroll_btn.arg.form, css_ast.Pseudo_Arg_Form.Values)
	testing.expect_value(t, len(scroll_btn.arg.data.values), 1)
	testing.expect_value(t, scroll_btn.arg.data.values[0].delim, u8('*'))

	vtg := r3.selectors[1].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Element_Selector)
	testing.expect_value(t, vtg.name, "view-transition-group")
	testing.expect_value(t, len(vtg.arg.data.values), 3) // `*`, `.`, `card`

	// Rule 4: :heading(1, 2) + chained pseudo-elements & state-on-pseudo-element
	r4 := res.sheet.items[4].(^css_ast.Style_Rule)
	testing.expect_value(t, len(r4.selectors), 4)

	heading := r4.selectors[0].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector)
	testing.expect_value(t, heading.name, "heading")
	testing.expect_value(t, heading.arg.form, css_ast.Pseudo_Arg_Form.Values)
	testing.expect_value(t, len(heading.arg.data.values), 3) // `1`, `,`, `2`

	// `.car::column::scroll-marker:target-current` -> 4 sub-selectors in order
	chained := r4.selectors[1].compounds[0].sub_selectors
	testing.expect_value(t, len(chained), 4)
	testing.expect_value(t, chained[1].(^css_ast.Pseudo_Element_Selector).name, "column")
	testing.expect_value(t, chained[2].(^css_ast.Pseudo_Element_Selector).name, "scroll-marker")
	testing.expect_value(t, chained[3].(^css_ast.Pseudo_Class_Selector).name, "target-current")

	// `li::before::marker`
	bm := r4.selectors[2].compounds[0].sub_selectors
	testing.expect_value(t, len(bm), 2)
	testing.expect_value(t, bm[0].(^css_ast.Pseudo_Element_Selector).name, "before")
	testing.expect_value(t, bm[1].(^css_ast.Pseudo_Element_Selector).name, "marker")

	// `::search-text:current`
	st := r4.selectors[3].compounds[0].sub_selectors
	testing.expect_value(t, len(st), 2)
	testing.expect_value(t, st[0].(^css_ast.Pseudo_Element_Selector).name, "search-text")
	testing.expect_value(t, st[1].(^css_ast.Pseudo_Class_Selector).name, "current")
}

@(test)
test_selector_dialects :: proc(t: ^testing.T) {
	// Without dialect flag -> DIAG_C_DIALECT_DISABLED
	{
		a, bag, _, res := _parse_css(t, `:global(.foo) { color: red; }`)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, len(bag.items) > 0)
		testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_DIALECT_DISABLED)
	}

	// With .Svelte_Compat -> `:global { ... }` and `:global(.foo)` valid
	{
		opts := Css_Parse_Options{
			source_opts = {dialects = {.Svelte_Compat}},
		}
		a, bag, _, res := _parse_css(t, `.wrap { :global { color: red; } } :global(.x) { margin: 0; }`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors)
	}

	// With .Vue_Scoped -> `:deep(.child)` and `>>>` combinator valid
	{
		opts := Css_Parse_Options{
			source_opts = {dialects = {.Vue_Scoped}},
		}
		a, bag, _, res := _parse_css(t, `.a >>> .b:deep(.c) { display: block; }`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors)
		rule := res.sheet.items[0].(^css_ast.Style_Rule)
		testing.expect_value(t, rule.selectors[0].compounds[1].combinator_before, css_ast.Combinator.Deep_Vue)
	}
}

// =============================================================================
// 3. CSS Nesting, Tight Disambiguation & Nested_Declarations Interleaving
// =============================================================================

@(test)
test_css_nesting_and_nested_declarations_order :: proc(t: ^testing.T) {
	src := `
.card {
	color:red;
	a:hover {
		background:blue;
	}
	color: blue;
	font-size: 14px;
	> .child {
		display: flex;
	}
	padding: 8px;
	&:focus {
		outline: none;
	}
}
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "CSS Nesting with tight decl/selector disambiguation must parse cleanly")
	testing.expect(t, .Has_Nesting in res.sheet.flags)

	card := res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect(t, .Has_Declarations in card.flags)
	testing.expect(t, .Has_Nested_Rules in card.flags)

	// Exact order preservation:
	// [0] Declaration(`color:red;`)
	// [1] Style_Rule(`a:hover`)
	// [2] Nested_Declarations([`color: blue;`, `font-size: 14px;`])
	// [3] Style_Rule(`> .child`)
	// [4] Nested_Declarations([`padding: 8px;`])
	// [5] Style_Rule(`&:focus`)
	testing.expect_value(t, len(card.items), 6)

	d0, ok0 := card.items[0].(^css_ast.Declaration)
	testing.expect(t, ok0)
	testing.expect_value(t, d0.name, "color")

	r1, ok1 := card.items[1].(^css_ast.Style_Rule)
	testing.expect(t, ok1)
	testing.expect_value(t, r1.selectors[0].compounds[0].type_sel.name, "a")
	testing.expect_value(t, r1.selectors[0].compounds[0].sub_selectors[0].(^css_ast.Pseudo_Class_Selector).name, "hover")
	testing.expect_value(t, len(r1.items), 1)
	testing.expect_value(t, r1.items[0].(^css_ast.Declaration).name, "background")

	nd2, ok2 := card.items[2].(^css_ast.Nested_Declarations)
	testing.expect(t, ok2)
	testing.expect(t, .Implicit in nd2.flags)
	testing.expect_value(t, len(nd2.declarations), 2)
	testing.expect_value(t, nd2.declarations[0].name, "color")
	testing.expect_value(t, nd2.declarations[1].name, "font-size")
	testing.expect_value(t, nd2.span.start, nd2.declarations[0].span.start)
	testing.expect_value(t, nd2.span.end, nd2.declarations[1].span.end)

	r3, ok3 := card.items[3].(^css_ast.Style_Rule)
	testing.expect(t, ok3)
	testing.expect(t, .Is_Relative in r3.selectors[0].flags)
	testing.expect_value(t, r3.selectors[0].compounds[0].combinator_before, css_ast.Combinator.Child)

	nd4, ok4 := card.items[4].(^css_ast.Nested_Declarations)
	testing.expect(t, ok4)
	testing.expect_value(t, len(nd4.declarations), 1)
	testing.expect_value(t, nd4.declarations[0].name, "padding")

	r5, ok5 := card.items[5].(^css_ast.Style_Rule)
	testing.expect(t, ok5)
	testing.expect(t, .Has_Nesting_Sel in r5.flags)
}

// =============================================================================
// 4. 2025/2026 `if(...)` & Typed `attr(...)`
// =============================================================================

@(test)
test_if_function_and_nested_linear_time :: proc(t: ^testing.T) {
	src := `
.box {
	padding: if(style(--x > 1em): 1rem; media(width < 40rem): 0.5rem; else: 0);
	color:if(style(--a: 1): if(supports(display: grid): #111; else: #222); media(width < 30rem) and style(--b: 2): #333; else: #000);
	margin: 4px;
}
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "if() with ; branches and nested tight if() must parse cleanly")
	rule := res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect_value(t, len(rule.items), 3)

	// Decl 0: padding: if(...)
	d0 := rule.items[0].(^css_ast.Declaration)
	testing.expect_value(t, d0.name, "padding")
	testing.expect(t, .Has_If_Func in d0.flags)
	testing.expect_value(t, len(d0.values), 1)
	testing.expect_value(t, d0.values[0].kind, css_ast.Value_Kind.If_Function)

	if0 := d0.values[0].payload.if_fn
	testing.expect_value(t, len(if0.branches), 3)
	testing.expect_value(t, if0.branches[0].test_kind, css_ast.If_Test_Kind.Style)
	testing.expect_value(t, if0.branches[1].test_kind, css_ast.If_Test_Kind.Media)
	testing.expect_value(t, if0.branches[2].test_kind, css_ast.If_Test_Kind.Else)
	testing.expect_value(t, len(if0.branches[0].result_values), 1)
	testing.expect_value(t, if0.branches[0].result_values[0].unit, css_syntax.Unit_Kind.Rem)

	// Decl 1: tight `color:if(...)` with nested `if(...)` and boolean compound expr
	d1 := rule.items[1].(^css_ast.Declaration)
	testing.expect_value(t, d1.name, "color")
	testing.expect(t, .Has_If_Func in d1.flags)
	if1 := d1.values[0].payload.if_fn
	testing.expect_value(t, len(if1.branches), 3)
	testing.expect_value(t, if1.branches[0].result_values[0].kind, css_ast.Value_Kind.If_Function)
	inner_if := if1.branches[0].result_values[0].payload.if_fn
	testing.expect_value(t, len(inner_if.branches), 2)
	testing.expect_value(t, inner_if.branches[0].test_kind, css_ast.If_Test_Kind.Supports)
	testing.expect_value(t, inner_if.branches[1].test_kind, css_ast.If_Test_Kind.Else)
	testing.expect_value(t, if1.branches[1].test_kind, css_ast.If_Test_Kind.Boolean_Expr)

	// Decl 2: confirms outer declaration after if() parsed cleanly
	d2 := rule.items[2].(^css_ast.Declaration)
	testing.expect_value(t, d2.name, "margin")
}

@(test)
test_typed_attr_function :: proc(t: ^testing.T) {
	src := `
.item {
	width: attr(ns|data-w type(<length> | <percentage>), 10px);
	gap: attr(data-g px, 8px);
	content: attr(data-label raw-string, "none");
	z-index: attr(data-z number);
	opacity: attr(data-o %, 50%);
}
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)
	rule := res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect_value(t, len(rule.items), 5)

	a0 := rule.items[0].(^css_ast.Declaration).values[0].payload.attr_fn
	testing.expect(t, !sp.is_none(a0.ns_span))
	testing.expect_value(t, a0.name, "data-w")
	testing.expect_value(t, a0.type_kind, css_ast.Attr_Type_Kind.Type_Syntax)
	testing.expect(t, len(a0.type_values) >= 5)
	testing.expect_value(t, len(a0.fallback), 1)
	testing.expect_value(t, a0.fallback[0].unit, css_syntax.Unit_Kind.Px)

	a1 := rule.items[1].(^css_ast.Declaration).values[0].payload.attr_fn
	testing.expect_value(t, a1.name, "data-g")
	testing.expect_value(t, a1.type_kind, css_ast.Attr_Type_Kind.Unit)
	testing.expect_value(t, a1.unit_kind, css_syntax.Unit_Kind.Px)
	testing.expect_value(t, len(a1.fallback), 1)

	a2 := rule.items[2].(^css_ast.Declaration).values[0].payload.attr_fn
	testing.expect_value(t, a2.type_kind, css_ast.Attr_Type_Kind.Raw_String)
	testing.expect_value(t, len(a2.fallback), 1)

	a3 := rule.items[3].(^css_ast.Declaration).values[0].payload.attr_fn
	testing.expect_value(t, a3.type_kind, css_ast.Attr_Type_Kind.Number)
	testing.expect_value(t, len(a3.fallback), 0)

	a4 := rule.items[4].(^css_ast.Declaration).values[0].payload.attr_fn
	testing.expect_value(t, a4.type_kind, css_ast.Attr_Type_Kind.Unit)
	testing.expect_value(t, len(a4.fallback), 1)
}

// =============================================================================
// 5. All 4 Embedding Modes + parse_section + Convenience Helpers
// =============================================================================

@(test)
test_all_embedding_modes_and_parse_section :: proc(t: ^testing.T) {
	// 1. Stylesheet with CDO/CDC + @-rule + retain_tokens
	{
		opts := Css_Parse_Options{retain_tokens = true}
		a, bag, _, res := _parse_css(t, `<!-- @media (width < 40rem) { .a { color: red; } } -->`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors)
		testing.expect_value(t, len(res.sheet.items), 1)
		media_r, is_media := res.sheet.items[0].(^css_ast.Media_Rule)
		testing.expect(t, is_media)
		testing.expect(t, .Has_Block in media_r.flags)
		testing.expect_value(t, len(media_r.items), 1)
		testing.expect(t, len(res.tokens) > 0)
	}

	// 2. Embedded_Style via parse_section with non-zero host base_offset & host_stop_tag
	{
		host_text := `<div>hi</div><style>.hero { color: green; }</style><p>end</p>`
		style_start := u32(strings.index(host_text, ".hero"))
		style_end := u32(len(host_text))

		a: arena.Arena
		_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		host_desc := source.Source_Descriptor{base_offset = 100}
		host_sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "page.html", host_text, host_desc)

		opts := Css_Parse_Options{
			source_opts   = {embedding = .Embedded_Style},
			host_stop_tag = "</style>",
		}
		sec_range := sp.from_bounds(100 + style_start, 100 + style_end)
		res := parse_section(&a, &host_sf, sec_range, &bag, opts)

		testing.expect(t, !res.has_errors)
		testing.expect_value(t, res.sheet.embedding, css_syntax.Css_Embedding_Kind.Embedded_Style)
		testing.expect_value(t, len(res.sheet.items), 1)
		rule := res.sheet.items[0].(^css_ast.Style_Rule)
		testing.expect_value(t, rule.span.start, 100 + style_start)
		// Host stop </style> stops parsing cleanly before <p>end</p>.
		stop_pos := u32(strings.index(host_text, "</style>"))
		testing.expect_value(t, res.sheet.span.end, 100 + stop_pos)
	}

	// 3. Inline_Declarations (`style="..."`)
	{
		opts := Css_Parse_Options{
			source_opts = {embedding = .Inline_Declarations},
		}
		a, bag, _, res := _parse_css(t, `color: red; margin: 4px !important`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, !res.has_errors)
		testing.expect_value(t, res.sheet.embedding, css_syntax.Css_Embedding_Kind.Inline_Declarations)
		testing.expect_value(t, len(res.sheet.items), 2)
		testing.expect_value(t, res.sheet.items[0].(^css_ast.Declaration).name, "color")
		d1 := res.sheet.items[1].(^css_ast.Declaration)
		testing.expect_value(t, d1.name, "margin")
		testing.expect(t, .Is_Important in d1.flags)
	}

	// 4. Styled_Snippet (mixed declarations + nested rules + interleaved Nested_Declarations)
	{
		opts := Css_Parse_Options{
			source_opts = {embedding = .Styled_Snippet},
		}
		a, bag, _, res := _parse_css(t, `color: red; &:hover { color: blue; } padding: 4px;`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, !res.has_errors)
		testing.expect_value(t, res.sheet.embedding, css_syntax.Css_Embedding_Kind.Styled_Snippet)
		testing.expect_value(t, len(res.sheet.items), 3)
		_, is_d0 := res.sheet.items[0].(^css_ast.Declaration)
		_, is_r1 := res.sheet.items[1].(^css_ast.Style_Rule)
		_, is_nd2 := res.sheet.items[2].(^css_ast.Nested_Declarations)
		testing.expect(t, is_d0)
		testing.expect(t, is_r1)
		testing.expect(t, is_nd2)
	}

	// 5. Convenience helpers
	{
		a: arena.Arena
		_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
		defer arena.destroy(&a)

		s_res := parse_selector_list_string(&a, `.a > .b, #c:hover`)
		testing.expect(t, !s_res.has_errors)
		testing.expect_value(t, len(s_res.selectors), 2)

		d_res := parse_declaration_list_string(&a, `display: grid; gap: 1rem`)
		testing.expect(t, !d_res.has_errors)
		testing.expect_value(t, len(d_res.declarations), 2)
		testing.expect_value(t, d_res.declarations[1].name, "gap")
	}
}

// =============================================================================
// 6. Lossless Error Recovery & Infinite-Loop Guard
// =============================================================================

@(test)
test_lossless_error_recovery :: proc(t: ^testing.T) {
	src := `
}
123bad { broken: ( [ { ; } ] ); }
.good {
	??? invalid decl;
	color: green;
	bad-prop;
	margin: 10px;
}
.unclosed { padding: 4px;
`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, res.has_errors)
	testing.expect(t, css_ast.has_bogus_nodes(res.sheet))
	testing.expect(t, len(res.sheet.items) >= 4)

	// Verify `.good` rule was recovered and still parsed `color: green;` and `margin: 10px;`.
	found_good := false
	for item in res.sheet.items {
		if r, ok := item.(^css_ast.Style_Rule); ok {
			if len(r.selectors) == 1 && len(r.selectors[0].compounds) == 1 && len(r.selectors[0].compounds[0].sub_selectors) == 1 {
				if cls, is_cls := r.selectors[0].compounds[0].sub_selectors[0].(^css_ast.Class_Selector); is_cls && cls.name == "good" {
					found_good = true
					decl_count := 0
					for sub in r.items {
						if _, is_d := sub.(^css_ast.Declaration); is_d {
							decl_count += 1
						}
					}
					testing.expect(t, decl_count >= 2, "valid declarations inside .good must survive recovery")
				}
			}
		}
	}
	testing.expect(t, found_good, ".good rule must survive surrounding syntax errors")
}

// =============================================================================
// 7. Comment Attachment (`Comment_Table`)
// =============================================================================

@(test)
test_comment_attachment :: proc(t: ^testing.T) {
	src := `
/*! license header */
/* leading on rule */
.box {
	/* leading on decl */
	color: red; /* trailing on decl */
}
.empty { /* inner comment */ }
`
	opts := Css_Parse_Options{
		attach_comments = true,
	}
	a, bag, _, res := _parse_css(t, src, opts)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.comments), 5)
	testing.expect(t, .Is_Important in res.sheet.comments[0].flags)

	r_box := res.sheet.items[0].(^css_ast.Style_Rule)
	r_empty := res.sheet.items[1].(^css_ast.Style_Rule)
	decl_color := r_box.items[0].(^css_ast.Declaration)

	box_leading := css_ast.leading_comments(&res.sheet.comment_table, rawptr(r_box))
	testing.expect_value(t, len(box_leading), 2)
	testing.expect_value(t, box_leading[0], u32(0))
	testing.expect_value(t, box_leading[1], u32(1))

	decl_leading := css_ast.leading_comments(&res.sheet.comment_table, rawptr(decl_color))
	testing.expect_value(t, len(decl_leading), 1)
	testing.expect_value(t, decl_leading[0], u32(2))

	decl_trailing := css_ast.trailing_comments(&res.sheet.comment_table, rawptr(decl_color))
	testing.expect_value(t, len(decl_trailing), 1)
	testing.expect_value(t, decl_trailing[0], u32(3))

	empty_inner := css_ast.inner_comments(&res.sheet.comment_table, rawptr(r_empty))
	testing.expect_value(t, len(empty_inner), 1)
	testing.expect_value(t, empty_inner[0], u32(4))

	// Verify Comment_Table entries are strictly sorted ascending by uintptr(node_ptr).
	entries := res.sheet.comment_table.entries
	for i in 1 ..< len(entries) {
		testing.expect(t, uintptr(entries[i - 1].node_ptr) < uintptr(entries[i].node_ptr))
	}
}

// =============================================================================
// 8. 16 KiB Static_VM Arena OOM Safety Test
// =============================================================================

@(test)
test_static_vm_16kib_oom_safety :: proc(t: ^testing.T) {
	// Generate a CSS stylesheet large enough to exhaust a 16 KiB Static_VM arena.
	sb: strings.Builder
	strings.builder_init(&sb, 0, 16384, context.allocator)
	defer strings.builder_destroy(&sb)

	for i in 0 ..< 400 {
		strings.write_string(&sb, ".item-")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " { color: #112233; padding: 10px 20px; margin: calc(1rem + 2px); }\n")
	}
	big_css := strings.to_string(sb)

	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 16 * 1024,
		commit_size  = 16 * 1024,
	})
	testing.expect(t, a_err == nil, "16 KiB Static_VM arena init")
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "oom.css", big_css, {})
	res := parse(&a, &sf, &bag)

	testing.expect(t, res.oom_hit, "16 KiB Static_VM arena must hit OOM cleanly")
	testing.expect(t, res.has_errors)
	testing.expect(t, res.has_fatal_error)

	oom_count := 0
	for d in bag.items {
		if d.code == diag.DIAG_X_ENGINE_OOM {
			oom_count += 1
			testing.expect(t, .Fatal in d.flags)
		}
	}
	testing.expect_value(t, oom_count, 1)
}

// =============================================================================
// 9. AST Walker & Cursor Lookup End-to-End Integration
// =============================================================================

@(test)
test_walk_and_node_at_offset_integration :: proc(t: ^testing.T) {
	src := `.card { color: red; .title { font-weight: 700; } }`
	a, bag, _, res := _parse_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)

	// Walk all Declaration nodes using present_kinds filter.
	decl_count := 0
	wctx: css_ast.Walk_Ctx
	css_ast.walk_ctx_init(&wctx, context.allocator, &decl_count)
	defer css_ast.walk_ctx_destroy(&wctx)

	visitor := css_ast.Visitor{
		kind_filter = {.Declaration},
		enter_node = proc(ctx: ^css_ast.Walk_Ctx, node: css_ast.Css_Node) -> css_ast.Walk_Control {
			cnt := (^int)(ctx.user_data)
			cnt^ += 1
			return .Continue
		},
	}
	css_ast.walk_stylesheet(res.sheet, &visitor, &wctx)
	testing.expect_value(t, decl_count, 2)

	// Locate deepest node at `font-weight`.
	fw_off := u32(strings.index(src, "font-weight"))
	node, ok := css_ast.node_at_offset(res.sheet, fw_off)
	testing.expect(t, ok)
	decl, is_decl := node.(^css_ast.Declaration)
	testing.expect(t, is_decl)
	testing.expect_value(t, decl.name, "font-weight")
}

// =============================================================================
// 10. Speculation + Arena Temp + Comments + Retain Tokens + Zero Implicit Alloc
// =============================================================================

@(test)
test_speculation_with_comments_tokens_and_arena_temp_hygiene :: proc(t: ^testing.T) {
	src := `
.card {
	/* c1 */ a:hover /* c2 */ { color:red; /* c3 */ }
	/* c4 */ color:/* c5 */blue;
	width:calc(10px + 20px);
	a:is(.x, .y) { display:block; }
	color:if(style(--x: 1): 1px; else: 2px);
}
`
	opts := Css_Parse_Options{
		retain_tokens   = true,
		attach_comments = true,
	}
	a, bag, _, res := _parse_css(t, src, opts)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, a.temp_count, uint(0))
	testing.expect_value(t, len(res.sheet.comments), 5)
	testing.expect(t, len(res.tokens) > 20)

	card := res.sheet.items[0].(^css_ast.Style_Rule)
	// [0] a:hover, [1] Nested_Declarations(color, width), [2] a:is(.x, .y), [3] Nested_Declarations(color:if)
	testing.expect_value(t, len(card.items), 4)
	_, ok0 := card.items[0].(^css_ast.Style_Rule)
	nd1, ok1 := card.items[1].(^css_ast.Nested_Declarations)
	_, ok2 := card.items[2].(^css_ast.Style_Rule)
	nd3, ok3 := card.items[3].(^css_ast.Nested_Declarations)
	testing.expect(t, ok0)
	testing.expect(t, ok1)
	testing.expect(t, ok2)
	testing.expect(t, ok3)
	testing.expect_value(t, len(nd1.declarations), 2)
	testing.expect_value(t, len(nd3.declarations), 1)
	testing.expect(t, .Has_If_Func in nd3.declarations[0].flags)
}

@(test)
test_deep_nested_if_linear_and_limits :: proc(t: ^testing.T) {
	// 25 levels deep tight `color:if(...)` must stay strictly linear (zero exponential backtracking).
	sb: strings.Builder
	strings.builder_init(&sb, 0, 2048, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, ".x { color:")
	DEPTH :: 25
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "if(style(--a:1): ")
	}
	strings.write_string(&sb, "red")
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "; else: blue)")
	}
	strings.write_string(&sb, "; }")

	a, bag, _, res := _parse_css(t, strings.to_string(sb))
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, a.temp_count, uint(0))
	rule := res.sheet.items[0].(^css_ast.Style_Rule)
	decl := rule.items[0].(^css_ast.Declaration)
	testing.expect(t, .Has_If_Func in decl.flags)

	cur := decl.values[0].payload.if_fn
	actual_depth := 0
	for cur != nil {
		actual_depth += 1
		if len(cur.branches) > 0 && len(cur.branches[0].result_values) == 1 && cur.branches[0].result_values[0].kind == .If_Function {
			cur = cur.branches[0].result_values[0].payload.if_fn
		} else {
			break
		}
	}
	testing.expect_value(t, actual_depth, DEPTH)

	// Depth limit guard
	{
		opts := Css_Parse_Options{max_recursion_depth = 8}
		da, dbag, _, dres := _parse_css(t, ".a { x: ((((((((((((1)))))))))))); }", opts)
		defer arena.destroy(&da)
		defer diag.bag_destroy(&dbag)
		testing.expect(t, dres.has_errors)
		found_depth := false
		for d in dbag.items {
			if d.code == css_syntax.DIAG_C_DEPTH_LIMIT {
				found_depth = true
				break
			}
		}
		testing.expect(t, found_depth, "expected DIAG_C_DEPTH_LIMIT")
	}

	// Recovery limit guard
	{
		opts := Css_Parse_Options{max_recoveries = 4}
		ra, rbag, _, rres := _parse_css(t, "} } } } } } } } }", opts)
		defer arena.destroy(&ra)
		defer diag.bag_destroy(&rbag)
		testing.expect(t, rres.has_errors)
		testing.expect(t, rres.has_fatal_error)
		found_rec := false
		for d in rbag.items {
			if d.code == css_syntax.DIAG_C_RECOVERY_LIMIT {
				found_rec = true
				break
			}
		}
		testing.expect(t, found_rec, "expected DIAG_C_RECOVERY_LIMIT")
	}
}

@(test)
test_zero_implicit_context_allocator_and_legacy_features :: proc(t: ^testing.T) {
	src := `
// line comment
.btn:before {
	composes: base from "./base.css";
	color: var(--c);
}
`
	a: arena.Arena
	_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "btn.module.css", src, {})
	opts := Css_Parse_Options{
		source_opts     = {dialects = {.Css_Modules, .Allow_Line_Comments}},
		attach_comments = true,
		retain_tokens   = true,
	}

	// Prove zero implicit context.allocator use during full parse + comment attachment.
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res := parse(&a, &sf, &bag, opts)
	context.allocator = prev_alloc

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.comments), 1)
	testing.expect_value(t, res.sheet.comments[0].kind, css_ast.Comment_Kind.Line)

	rule := res.sheet.items[0].(^css_ast.Style_Rule)
	// `:before` normalized to Pseudo_Element_Selector with .Legacy_Single
	pe, is_pe := rule.selectors[0].compounds[0].sub_selectors[1].(^css_ast.Pseudo_Element_Selector)
	testing.expect(t, is_pe)
	testing.expect(t, .Legacy_Single in pe.flags)
	testing.expect_value(t, pe.name, "before")

	// `composes` flagged with .Is_Composes under .Css_Modules
	d0 := rule.items[0].(^css_ast.Declaration)
	testing.expect(t, .Is_Composes in d0.flags)
}

@(test)
test_empty_stylesheet_inner_comments :: proc(t: ^testing.T) {
	opts := Css_Parse_Options{attach_comments = true}
	a, bag, _, res := _parse_css(t, `/* only comment 1 */ /* only comment 2 */`, opts)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.items), 0)
	testing.expect_value(t, len(res.sheet.comments), 2)
	inner := css_ast.inner_comments(&res.sheet.comment_table, rawptr(res.sheet))
	testing.expect_value(t, len(inner), 2)
}

@(test)
test_conformance_edge_case_regressions :: proc(t: ^testing.T) {
	// 1. Compound nesting glued idents (&__bar, &_title, &--mod) + BMP emoji custom props + @-ms-keyframes + @page margin nested @container + unicode-range
	{
		src := `
.card {
	--☂-color: red;
	--✨-color: blue;
	&__bar { color: var(--☂-color); }
	&_title { color: var(--✨-color); }
	&--active { opacity: 1; }
}
@-ms-keyframes slide {
	0% { top: 0; }
	100% { top: 100%; }
}
@page :first {
	@top-left-corner {
		content: "hdr";
		@container (500px <= width <= 800px) {}
	}
}
@font-face {
	unicode-range: U+12e112, U+1e1ee1-FFFFFF, U+1e1ee?;
}
`
		a, bag, _, res := _parse_css(t, src, {attach_comments = true, retain_tokens = true})
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		testing.expect_value(t, len(res.sheet.items), 4)

		card := res.sheet.items[0].(^css_ast.Style_Rule)
		testing.expect_value(t, card.items[0].(^css_ast.Declaration).name, "--☂-color")
		testing.expect_value(t, card.items[1].(^css_ast.Declaration).name, "--✨-color")
		bar_rule := card.items[2].(^css_ast.Style_Rule)
		bar_subs := bar_rule.selectors[0].compounds[0].sub_selectors
		testing.expect_value(t, len(bar_subs), 2)
		_, is_nest := bar_subs[0].(^css_ast.Nesting_Selector)
		bar_type, is_type := bar_subs[1].(^css_ast.Type_Selector)
		testing.expect(t, is_nest && is_type)
		testing.expect_value(t, bar_type.name, "__bar")

		mod_rule := card.items[4].(^css_ast.Style_Rule)
		mod_type, is_mod := mod_rule.selectors[0].compounds[0].sub_selectors[1].(^css_ast.Type_Selector)
		testing.expect(t, is_mod)
		testing.expect_value(t, mod_type.name, "--active")

		kf, is_kf := res.sheet.items[1].(^css_ast.Keyframes_Rule)
		testing.expect(t, is_kf)
		testing.expect_value(t, kf.at_kind, css_syntax.At_Rule_Kind.Ms_Keyframes)
		testing.expect_value(t, len(kf.blocks), 2)

		pg := res.sheet.items[2].(^css_ast.Page_Rule)
		pm := pg.items[0].(^css_ast.Page_Margin_Rule)
		testing.expect_value(t, len(pm.items), 2)
		_, is_cont := pm.items[1].(^css_ast.Container_Rule)
		testing.expect(t, is_cont)
	}

	// 2. Leading-zero hex & decimal HTML quote entities in Inline_Declarations
	{
		opts := Css_Parse_Options{
			source_opts = {
				embedding = .Inline_Declarations,
				dialects  = {.Html_Quote_Entities},
			},
		}
		a, bag, _, res := _parse_css(t, `font-family: &QUOT;Rotis&#X0022;, &#0034;Sans&#34;, &#x0027;Mono&#0039;`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		testing.expect_value(t, len(res.sheet.items), 1)
	}

	// 3. Tailwind v4 `@theme` wildcard custom properties (`--*`, `--color-*`)
	{
		opts := Css_Parse_Options{
			source_opts = {dialects = {.Tailwind_V4}},
		}
		a, bag, _, res := _parse_css(t, `@theme { --*: initial; --color-*: initial; --spacing-*: initial; }`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		tw := res.sheet.items[0].(^css_ast.Tailwind_At_Rule)
		testing.expect_value(t, len(tw.items), 3)
		testing.expect_value(t, tw.items[0].(^css_ast.Declaration).name, "--*")
		testing.expect_value(t, tw.items[1].(^css_ast.Declaration).name, "--color-*")
		testing.expect_value(t, tw.items[2].(^css_ast.Declaration).name, "--spacing-*")
	}
}

@(test)
test_redteam_hardening_regressions :: proc(t: ^testing.T) {
	// 1. P0 #1: 30-deep `a:hover { a:hover { ... /* c */ } }` with retain_tokens + attach_comments
	// must complete in linear time (<50ms even in debug/ASan) with 0 diagnostics & all comments/tokens intact.
	{
		DEPTH :: 30
		sb := strings.builder_make(0, 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, "a:hover { /* c */ ")
		}
		strings.write_string(&sb, "color: red;")
		for _ in 0 ..< DEPTH {
			strings.write_string(&sb, " }")
		}
		src := strings.to_string(sb)

		t0 := time.tick_now()
		a, bag, _, res := _parse_css(t, src, {retain_tokens = true, attach_comments = true})
		elapsed := time.tick_since(t0)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		testing.expectf(t, elapsed < 250 * time.Millisecond, "30-deep nesting took too long: %v", elapsed)
		testing.expect_value(t, len(res.sheet.comments), DEPTH)
		testing.expect(t, len(res.tokens) > DEPTH * 4, "retained tokens must cover full 30-deep tree")
		testing.expect(t, .Has_Nesting in res.sheet.flags, "Has_Nesting flag must be set")

		// Verify all 30 nested Style_Rules exist down to the innermost Declaration.
		cur_items := res.sheet.items
		for _ in 0 ..< DEPTH {
			testing.expect_value(t, len(cur_items), 1)
			sr, ok := cur_items[0].(^css_ast.Style_Rule)
			testing.expect(t, ok)
			cur_items = sr.items
		}
		testing.expect_value(t, len(cur_items), 1)
		decl, decl_ok := cur_items[0].(^css_ast.Declaration)
		testing.expect(t, decl_ok && decl.name == "color")
	}

	// 2. P0 #1: Syntax error inside nested `a:hover { color: red; ???; margin: 0; }`
	// emits diagnostic AND preserves BOTH `color: red` and `margin: 0` (no silent loss or truncation).
	{
		src := `div { a:hover { color: red; ???; margin: 0; } }`
		a, bag, _, res := _parse_css(t, src, {retain_tokens = true, attach_comments = true})
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, res.has_errors && len(bag.items) > 0, "must emit diagnostic for ???")
		testing.expect_value(t, len(res.sheet.items), 1)
		outer := res.sheet.items[0].(^css_ast.Style_Rule)
		testing.expect_value(t, len(outer.items), 1)
		inner := outer.items[0].(^css_ast.Style_Rule)

		found_color := false
		found_margin := false
		for item in inner.items {
			if d, ok := item.(^css_ast.Declaration); ok {
				if d.name == "color" {
					found_color = true
				} else if d.name == "margin" {
					found_margin = true
				}
			}
		}
		testing.expect(t, found_color && found_margin, "both color and margin declarations must be preserved")
	}

	// 3. P0 #2: 5,000-term `@supports (a:1) and (b:2) and ...` parses, walks, and queries offset safely.
	{
		TERMS :: 5000
		sb := strings.builder_make(0, TERMS * 12 + 32, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "@supports ")
		for i in 0 ..< TERMS {
			if i > 0 {
				strings.write_string(&sb, " and ")
			}
			strings.write_string(&sb, "(a:1)")
		}
		strings.write_string(&sb, " { .x { color: red; } }")
		src := strings.to_string(sb)

		a, bag, _, res := _parse_css(t, src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		decl_count := 0
		wctx: css_ast.Walk_Ctx
		css_ast.walk_ctx_init(&wctx, context.allocator, &decl_count)
		defer css_ast.walk_ctx_destroy(&wctx)

		v := css_ast.Visitor{
			enter_node = proc(c: ^css_ast.Walk_Ctx, node: css_ast.Css_Node) -> css_ast.Walk_Control {
				if _, ok := node.(^css_ast.Supports_Decl); ok {
					(^int)(c.user_data)^ += 1
				}
				return .Continue
			},
		}
		css_ast.walk_stylesheet(res.sheet, &v, &wctx)
		testing.expect_value(t, decl_count, TERMS)

		// Offset inside the very first `(a:1)` term (deepest leftmost leaf in binary spine).
		node, ok := css_ast.node_at_offset(res.sheet, 12, .Inclusive_End)
		testing.expect(t, ok)
		_, is_decl := node.(^css_ast.Declaration)
		testing.expect(t, is_decl)
	}

	// 4. P1 #9: Escaped `\75 rl(foo.png)` decodes to `"foo.png"`.
	{
		src := `@import \75 rl(foo.png); .a { background: \75 rl(bar.png); }`
		a, bag, _, res := _parse_css(t, src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		imp := res.sheet.items[0].(^css_ast.Import_Rule)
		testing.expect_value(t, imp.url, "foo.png")

		rule := res.sheet.items[1].(^css_ast.Style_Rule)
		decl := rule.items[0].(^css_ast.Declaration)
		testing.expect_value(t, len(decl.values), 1)
		testing.expect_value(t, decl.values[0].kind, css_ast.Value_Kind.Url)
		testing.expect(t, decl.values[0].payload.decoded != nil)
		testing.expect_value(t, decl.values[0].payload.decoded.text, "bar.png")
	}

	// 5. P1 #10: `@function` curly-braced default value `{ 1px, 2px }`.
	{
		src := `@function --pick(--items: { 1px, 2px }) { result: var(--items); }`
		a, bag, _, res := _parse_css(t, src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		fn := res.sheet.items[0].(^css_ast.Function_Rule)
		testing.expect_value(t, len(fn.params), 1)
		testing.expect_value(t, len(fn.params[0].default_value), 1)
		testing.expect_value(t, fn.params[0].default_value[0].kind, css_ast.Value_Kind.Simple_Block)
		testing.expect_value(t, fn.params[0].default_value[0].payload.block.delim, css_ast.Block_Delim.Curly)
	}

	// 6. P1 #10: `:nth-child(2/*c*/n)` and `:nth-child(2n of )` emit diagnostics.
	{
		a1, bag1, _, res1 := _parse_css(t, `li:nth-child(2/*c*/n) { color: red; }`)
		defer arena.destroy(&a1)
		defer diag.bag_destroy(&bag1)
		testing.expect(t, res1.has_errors && len(bag1.items) > 0, "2/*c*/n must emit diagnostic")

		a2, bag2, _, res2 := _parse_css(t, `li:nth-child(2n of ) { color: red; }`)
		defer arena.destroy(&a2)
		defer diag.bag_destroy(&bag2)
		testing.expect(t, res2.has_errors && len(bag2.items) > 0, "empty `of )` must emit diagnostic")
	}

	// 7. P1 #10: `@import ... layer(b\61 se)` decodes escaped layer names.
	{
		src := `@import "a.css" layer(b\61 se); @import "b.css" layer(f\6f o.b\61 r);`
		a, bag, _, res := _parse_css(t, src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		imp0 := res.sheet.items[0].(^css_ast.Import_Rule)
		testing.expect_value(t, imp0.layer_name, "base")
		imp1 := res.sheet.items[1].(^css_ast.Import_Rule)
		testing.expect_value(t, imp1.layer_name, "foo.bar")
	}

	// 8. P1 #10: `@supports` & `@container` emit diagnostics when condition is nil with stray prelude/query.
	{
		a1, bag1, _, res1 := _parse_css(t, `@supports foo bar { a { color: red; } }`)
		defer arena.destroy(&a1)
		defer diag.bag_destroy(&bag1)
		testing.expect(t, res1.has_errors && len(bag1.items) > 0, "invalid @supports prelude must emit diagnostic")

		a2, bag2, _, res2 := _parse_css(t, `@container sidebar 123 { a { color: red; } }`)
		defer arena.destroy(&a2)
		defer diag.bag_destroy(&bag2)
		testing.expect(t, res2.has_errors && len(bag2.items) > 0, "invalid @container query must emit diagnostic")
	}

	// 9. P1 #10: Comment attachment with `\f` newline and `_enter_block_body` on descriptor/keyframes/page blocks.
	{
		src := "@font-face {\n/* lead-ff */\nsrc: url(a.woff2);\n}\n@keyframes k {\n/* lead-kf */\nfrom {\n/* lead-decl */\nopacity: 0;\n}\n}\n/* ff-nl */\f.x { color: red; }"
		a, bag, _, res := _parse_css(t, src, {attach_comments = true})
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 diags, got %d", len(bag.items))
		testing.expect_value(t, len(res.sheet.comments), 4)
		testing.expect(t, .Trailing_Newline in res.sheet.comments[3].flags, "\\f must be treated as trailing newline")

		ff := res.sheet.items[0].(^css_ast.Font_Face_Rule)
		ff_decl_lead := css_ast.leading_comments(&res.sheet.comment_table, rawptr(ff.declarations[0]))
		testing.expect_value(t, len(ff_decl_lead), 1)

		kf := res.sheet.items[1].(^css_ast.Keyframes_Rule)
		kf_blk_lead := css_ast.leading_comments(&res.sheet.comment_table, rawptr(&kf.blocks[0]))
		testing.expect_value(t, len(kf_blk_lead), 1)
		kf_decl_lead := css_ast.leading_comments(&res.sheet.comment_table, rawptr(kf.blocks[0].declarations[0]))
		testing.expect_value(t, len(kf_decl_lead), 1)
	}
}
