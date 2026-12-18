package css_parser

import "base:runtime"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

@(private = "file")
_parse_at_css :: proc(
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
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "at_rules.css", text, {})
	testing.expect(t, sf_err == nil, "source init")

	res = parse(&a, &sf, &bag, opts)
	return
}

// =============================================================================
// 1. `@media`, `@supports` (incl. 2026 `at-rule()` & `named-feature()`) & `@document`
// =============================================================================

@(test)
test_at_rule_media_supports_and_document :: proc(t: ^testing.T) {
	src := `
@media screen and (400px <= width < 900px) {
	.card {
		display: grid;
		@media (prefers-color-scheme: dark) {
			color: white;
			.title { font-weight: 700; }
			background: black;
		}
	}
}

@supports at-rule(@starting-style) and named-feature(anchor-position-follows-transforms) and selector(:has(> a)) and (display: grid) {
	.modern { display: grid; }
}

@supports not (font-tech(color-COLRv1) or font-format(woff2)) {
	.fallback { color: gray; }
}

@supports (--var) or func(10, 20) {
	.gen { opacity: 1; }
}

@-moz-document url("https://example.com/"), url-prefix(https://example.org/) {
	body { color: green; }
}
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "media, supports (2026), and document must parse cleanly")
	testing.expect_value(t, len(res.sheet.items), 5)

	// 1. @media (top-level + nested inside style rule with interleaved Nested_Declarations)
	m0, is_m0 := res.sheet.items[0].(^css_ast.Media_Rule)
	testing.expect(t, is_m0)
	testing.expect(t, .Has_Block in m0.flags)
	testing.expect(t, len(m0.prelude) >= 3)
	testing.expect_value(t, len(m0.items), 1)
	card := m0.items[0].(^css_ast.Style_Rule)
	testing.expect_value(t, len(card.items), 2)
	nested_m, is_nm := card.items[1].(^css_ast.Media_Rule)
	testing.expect(t, is_nm)
	testing.expect_value(t, len(nested_m.items), 3) // color: white; .title {}; Nested_Declarations(background: black)
	_, is_d0 := nested_m.items[0].(^css_ast.Declaration)
	_, is_sr1 := nested_m.items[1].(^css_ast.Style_Rule)
	_, is_nd2 := nested_m.items[2].(^css_ast.Nested_Declarations)
	testing.expect(t, is_d0)
	testing.expect(t, is_sr1)
	testing.expect(t, is_nd2)

	// 2. @supports with 2026 at-rule(@starting-style), named-feature(...), selector(:has(> a)), (display: grid)
	s1, is_s1 := res.sheet.items[1].(^css_ast.Supports_Rule)
	testing.expect(t, is_s1)
	testing.expect(t, .Has_Block in s1.flags)
	testing.expect_value(t, len(s1.items), 1)

	b_top, ok_top := s1.condition.(^css_ast.Supports_Binary)
	testing.expect(t, ok_top)
	testing.expect_value(t, b_top.op, css_ast.Logical_Op.And)
	decl_rhs, ok_decl := b_top.right.(^css_ast.Supports_Decl)
	testing.expect(t, ok_decl)
	testing.expect_value(t, decl_rhs.decl.name, "display")

	b_mid, ok_mid := b_top.left.(^css_ast.Supports_Binary)
	testing.expect(t, ok_mid)
	sel_test, ok_sel := b_mid.right.(^css_ast.Supports_Feature_Test)
	testing.expect(t, ok_sel)
	testing.expect_value(t, sel_test.kind, css_ast.Supports_Test_Kind.Selector)
	testing.expect(t, sel_test.selector != nil)

	b_low, ok_low := b_mid.left.(^css_ast.Supports_Binary)
	testing.expect(t, ok_low)
	at_test, ok_at := b_low.left.(^css_ast.Supports_Feature_Test)
	testing.expect(t, ok_at)
	testing.expect_value(t, at_test.kind, css_ast.Supports_Test_Kind.At_Rule)
	testing.expect_value(t, len(at_test.values), 1)
	testing.expect_value(t, at_test.values[0].kind, css_ast.Value_Kind.At_Keyword)

	nf_test, ok_nf := b_low.right.(^css_ast.Supports_Feature_Test)
	testing.expect(t, ok_nf)
	testing.expect_value(t, nf_test.kind, css_ast.Supports_Test_Kind.Named_Feature)
	testing.expect_value(t, len(nf_test.values), 1)

	// 3. @supports not (font-tech(...) or font-format(...))
	s2, is_s2 := res.sheet.items[2].(^css_ast.Supports_Rule)
	testing.expect(t, is_s2)
	s2_not, ok_not := s2.condition.(^css_ast.Supports_Not)
	testing.expect(t, ok_not)
	s2_or, ok_or := s2_not.inner.(^css_ast.Supports_Binary)
	testing.expect(t, ok_or)
	testing.expect_value(t, s2_or.op, css_ast.Logical_Op.Or)
	ft_left, ok_ft := s2_or.left.(^css_ast.Supports_Feature_Test)
	ff_right, ok_ff := s2_or.right.(^css_ast.Supports_Feature_Test)
	testing.expect(t, ok_ft)
	testing.expect(t, ok_ff)
	testing.expect_value(t, ft_left.kind, css_ast.Supports_Test_Kind.Font_Tech)
	testing.expect_value(t, ff_right.kind, css_ast.Supports_Test_Kind.Font_Format)

	// 4. @supports general-enclosed
	s3, is_s3 := res.sheet.items[3].(^css_ast.Supports_Rule)
	testing.expect(t, is_s3)
	s3_bin, ok_s3 := s3.condition.(^css_ast.Supports_Binary)
	testing.expect(t, ok_s3)
	ge_l, ok_gel := s3_bin.left.(^css_ast.Supports_Feature_Test)
	ge_r, ok_ger := s3_bin.right.(^css_ast.Supports_Feature_Test)
	testing.expect(t, ok_gel)
	testing.expect(t, ok_ger)
	testing.expect_value(t, ge_l.kind, css_ast.Supports_Test_Kind.General_Enclosed)
	testing.expect_value(t, ge_r.kind, css_ast.Supports_Test_Kind.General_Enclosed)

	// 5. @-moz-document
	doc, is_doc := res.sheet.items[4].(^css_ast.Document_Rule)
	testing.expect(t, is_doc)
	testing.expect_value(t, doc.at_kind, css_syntax.At_Rule_Kind.Moz_Document)
	testing.expect(t, .Vendor_Prefixed in doc.flags)
	testing.expect(t, .Has_Block in doc.flags)
	testing.expect_value(t, len(doc.items), 1)
}

// =============================================================================
// 2. `@container` (2026 Name-Only, `scroll-state`, `anchored`, Range `style()`)
// =============================================================================

@(test)
test_at_rule_container_modern_2025_2026 :: proc(t: ^testing.T) {
	src := `
@container sidebar { .item { padding: 0; } }
@container scroll-state(stuck: top) { .hdr { box-shadow: 0 2px 4px black; } }
@container anchored(fallback: flip-block) { .arrow { rotate: 180deg; } }
@container style(--gap > 1em) and style(10px <= --pad <= 20px) { .grid { gap: 2rem; } }
@container card (inline-size >= 30cqi) or style(--theme: dark) { .btn { color: white; } }
@container not style(--compact) { .box { padding: 2rem; } }
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "all 2025/2026 @container forms must parse cleanly")
	testing.expect_value(t, len(res.sheet.items), 6)

	// 0: Name-only `@container sidebar {}`
	c0, ok0 := res.sheet.items[0].(^css_ast.Container_Rule)
	testing.expect(t, ok0)
	testing.expect_value(t, c0.name, "sidebar")
	testing.expect(t, c0.condition == nil)
	testing.expect_value(t, len(c0.items), 1)

	// 1: `@container scroll-state(stuck: top)`
	c1, ok1 := res.sheet.items[1].(^css_ast.Container_Rule)
	testing.expect(t, ok1)
	testing.expect_value(t, c1.name, "")
	ss, ok_ss := c1.condition.(^css_ast.Container_Scroll_State_Query)
	testing.expect(t, ok_ss)
	testing.expect_value(t, ss.feature, "stuck")
	testing.expect(t, len(ss.values) >= 3)

	// 2: `@container anchored(fallback: flip-block)`
	c2, ok2 := res.sheet.items[2].(^css_ast.Container_Rule)
	testing.expect(t, ok2)
	anch, ok_anch := c2.condition.(^css_ast.Container_Anchored_Query)
	testing.expect(t, ok_anch)
	testing.expect_value(t, anch.feature, "fallback")
	testing.expect(t, len(anch.values) >= 3)

	// 3: `@container style(--gap > 1em) and style(10px <= --pad <= 20px)`
	c3, ok3 := res.sheet.items[3].(^css_ast.Container_Rule)
	testing.expect(t, ok3)
	c3_bin, ok_c3b := c3.condition.(^css_ast.Container_Binary)
	testing.expect(t, ok_c3b)
	testing.expect_value(t, c3_bin.op, css_ast.Logical_Op.And)
	st_l, ok_stl := c3_bin.left.(^css_ast.Container_Style_Query)
	st_r, ok_str := c3_bin.right.(^css_ast.Container_Style_Query)
	testing.expect(t, ok_stl)
	testing.expect(t, ok_str)
	testing.expect_value(t, st_l.kind, css_ast.Style_Query_Kind.Range)
	testing.expect_value(t, st_r.kind, css_ast.Style_Query_Kind.Range)

	// 4: `@container card (inline-size >= 30cqi) or style(--theme: dark)`
	c4, ok4 := res.sheet.items[4].(^css_ast.Container_Rule)
	testing.expect(t, ok4)
	testing.expect_value(t, c4.name, "card")
	c4_bin, ok_c4b := c4.condition.(^css_ast.Container_Binary)
	testing.expect(t, ok_c4b)
	testing.expect_value(t, c4_bin.op, css_ast.Logical_Op.Or)
	sz_l, ok_sz := c4_bin.left.(^css_ast.Container_Size_Query)
	st_d, ok_std := c4_bin.right.(^css_ast.Container_Style_Query)
	testing.expect(t, ok_sz)
	testing.expect(t, ok_std)
	testing.expect_value(t, sz_l.feature, "inline-size")
	testing.expect_value(t, st_d.kind, css_ast.Style_Query_Kind.Decl)
	testing.expect(t, st_d.decl != nil)
	testing.expect_value(t, st_d.decl.name, "--theme")

	// 5: `@container not style(--compact)`
	c5, ok5 := res.sheet.items[5].(^css_ast.Container_Rule)
	testing.expect(t, ok5)
	c5_not, ok_c5n := c5.condition.(^css_ast.Container_Not)
	testing.expect(t, ok_c5n)
	st_b, ok_stb := c5_not.inner.(^css_ast.Container_Style_Query)
	testing.expect(t, ok_stb)
	testing.expect_value(t, st_b.kind, css_ast.Style_Query_Kind.Boolean)
}

// =============================================================================
// 3. `@scope`, `@starting-style`, `@layer` (Statement, Named Block, Anonymous)
// =============================================================================

@(test)
test_at_rule_scope_starting_style_and_layer :: proc(t: ^testing.T) {
	src := `
@layer reset, base.tokens;
@layer base.tokens { :root { --a: 1; } }
@layer { .anon { color: blue; } }

@scope (.card) to (.slot) {
	color: red;
	:scope > p { margin: 0; }
	padding: 1rem;
}

@scope {
	a { text-decoration: none; }
}

@starting-style {
	.dialog { opacity: 0; }
}
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "@layer, @scope, and @starting-style must parse cleanly")
	testing.expect(t, .Has_Layers in res.sheet.flags)
	testing.expect_value(t, len(res.sheet.items), 6)

	// 0: `@layer reset, base.tokens;`
	l0, ok0 := res.sheet.items[0].(^css_ast.Layer_Statement_Rule)
	testing.expect(t, ok0)
	testing.expect(t, .Has_Semicolon in l0.flags)
	testing.expect_value(t, len(l0.names), 2)
	testing.expect_value(t, len(l0.names[0].parts), 1)
	testing.expect_value(t, l0.names[0].parts[0], "reset")
	testing.expect_value(t, len(l0.names[1].parts), 2)
	testing.expect_value(t, l0.names[1].parts[0], "base")
	testing.expect_value(t, l0.names[1].parts[1], "tokens")

	// 1: `@layer base.tokens { ... }`
	l1, ok1 := res.sheet.items[1].(^css_ast.Layer_Block_Rule)
	testing.expect(t, ok1)
	testing.expect(t, .Has_Block in l1.flags)
	testing.expect(t, !(.Anonymous_Layer in l1.flags))
	testing.expect_value(t, len(l1.name.parts), 2)
	testing.expect_value(t, l1.name.parts[0], "base")
	testing.expect_value(t, l1.name.parts[1], "tokens")
	testing.expect_value(t, len(l1.items), 1)

	// 2: Anonymous `@layer { ... }`
	l2, ok2 := res.sheet.items[2].(^css_ast.Layer_Block_Rule)
	testing.expect(t, ok2)
	testing.expect(t, .Anonymous_Layer in l2.flags)
	testing.expect_value(t, len(l2.name.parts), 0)
	testing.expect_value(t, len(l2.items), 1)

	// 3: `@scope (.card) to (.slot) { color: red; :scope > p { ... } padding: 1rem; }`
	sc3, ok3 := res.sheet.items[3].(^css_ast.Scope_Rule)
	testing.expect(t, ok3)
	testing.expect(t, .Has_Block in sc3.flags)
	testing.expect(t, .Has_To_Limit in sc3.flags)
	testing.expect_value(t, len(sc3.from_selectors), 1)
	testing.expect_value(t, len(sc3.to_selectors), 1)
	testing.expect_value(t, len(sc3.items), 3)
	d_sc0, ok_sc0 := sc3.items[0].(^css_ast.Declaration)
	_, ok_sc1 := sc3.items[1].(^css_ast.Style_Rule)
	nd_sc2, ok_sc2 := sc3.items[2].(^css_ast.Nested_Declarations)
	testing.expect(t, ok_sc0)
	testing.expect_value(t, d_sc0.name, "color")
	testing.expect(t, ok_sc1)
	testing.expect(t, ok_sc2)
	testing.expect_value(t, len(nd_sc2.declarations), 1)
	testing.expect_value(t, nd_sc2.declarations[0].name, "padding")

	// 4: Implicit `@scope { ... }`
	sc4, ok4 := res.sheet.items[4].(^css_ast.Scope_Rule)
	testing.expect(t, ok4)
	testing.expect(t, !(.Has_To_Limit in sc4.flags))
	testing.expect_value(t, len(sc4.from_selectors), 0)
	testing.expect_value(t, len(sc4.to_selectors), 0)

	// 5: `@starting-style { ... }`
	st5, ok5 := res.sheet.items[5].(^css_ast.Starting_Style_Rule)
	testing.expect(t, ok5)
	testing.expect(t, .Has_Block in st5.flags)
	testing.expect_value(t, len(st5.items), 1)
}

// =============================================================================
// 4. `@function` (2025/2026), `@property`, `@position-try`, `@view-transition`
// =============================================================================

@(test)
test_at_rule_function_property_position_try_and_view_transition :: proc(t: ^testing.T) {
	src := `
@function --fluid(--min <length>: 1rem, --max type(<length> | <percentage>)) returns <length> {
	--fallback: 16px;
	@media (width > 40rem) {
		result: var(--max);
	}
	result: var(--min);
}

@property --angle {
	syntax: "<angle>";
	inherits: false;
	initial-value: 0deg;
}

@position-try --flip {
	top: anchor(bottom);
	left: anchor(left);
}

@view-transition {
	navigation: auto;
}
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "@function, @property, @position-try, @view-transition must parse cleanly")
	testing.expect_value(t, len(res.sheet.items), 4)

	// 0: @function --fluid
	fn, is_fn := res.sheet.items[0].(^css_ast.Function_Rule)
	testing.expect(t, is_fn)
	testing.expect_value(t, fn.name, "--fluid")
	testing.expect(t, .Has_Block in fn.flags)
	testing.expect_value(t, len(fn.params), 2)

	testing.expect_value(t, fn.params[0].name, "--min")
	testing.expect_value(t, len(fn.params[0].type_values), 3) // `<`, `length`, `>`
	testing.expect_value(t, len(fn.params[0].default_value), 1)
	testing.expect_value(t, fn.params[0].default_value[0].unit, css_syntax.Unit_Kind.Rem)

	testing.expect_value(t, fn.params[1].name, "--max")
	testing.expect_value(t, len(fn.params[1].type_values), 1)
	testing.expect_value(t, fn.params[1].type_values[0].kind, css_ast.Value_Kind.Function)
	testing.expect_value(t, fn.params[1].type_values[0].payload.func.name, "type")
	testing.expect_value(t, len(fn.params[1].default_value), 0)

	testing.expect_value(t, len(fn.return_type), 3) // `<`, `length`, `>`
	testing.expect_value(t, len(fn.items), 3)

	// --fallback, @media { result: var(--max); }, result: var(--min);
	d_local, ok_loc := fn.items[0].(^css_ast.Declaration)
	testing.expect(t, ok_loc)
	testing.expect(t, .Is_Custom_Property in d_local.flags)

	m_inner, ok_mi := fn.items[1].(^css_ast.Media_Rule)
	testing.expect(t, ok_mi)
	testing.expect_value(t, len(m_inner.items), 1)
	d_res_nested, ok_rn := m_inner.items[0].(^css_ast.Declaration)
	testing.expect(t, ok_rn)
	testing.expect_value(t, d_res_nested.name, "result")
	testing.expect(t, .Is_Result_Descriptor in d_res_nested.flags)

	d_res_top, ok_rt := fn.items[2].(^css_ast.Declaration)
	testing.expect(t, ok_rt)
	testing.expect_value(t, d_res_top.name, "result")
	testing.expect(t, .Is_Result_Descriptor in d_res_top.flags)

	// 1: @property --angle
	prop, is_prop := res.sheet.items[1].(^css_ast.Property_Rule)
	testing.expect(t, is_prop)
	testing.expect_value(t, prop.name, "--angle")
	testing.expect_value(t, len(prop.declarations), 3)

	// 2: @position-try --flip
	pt, is_pt := res.sheet.items[2].(^css_ast.Position_Try_Rule)
	testing.expect(t, is_pt)
	testing.expect_value(t, pt.name, "--flip")
	testing.expect_value(t, len(pt.declarations), 2)

	// 3: @view-transition
	vt, is_vt := res.sheet.items[3].(^css_ast.View_Transition_Rule)
	testing.expect(t, is_vt)
	testing.expect_value(t, len(vt.declarations), 1)
	testing.expect_value(t, vt.declarations[0].name, "navigation")
}

// =============================================================================
// 5. `@keyframes` (incl. 2026 `scroll 50%`), `@import`, `@namespace`, `@charset`, `@custom-media`
// =============================================================================

@(test)
test_at_rule_keyframes_import_namespace_charset_and_custom_media :: proc(t: ^testing.T) {
	src := `
@charset "UTF-8";
@import "ui.css" layer(ui.base) supports(display: grid) (width > 40rem);
@import url("theme.css") layer supports(not (display: flex)) screen;
@namespace svg url("http://www.w3.org/2000/svg");
@custom-media --sm (width <= 40rem);
@custom-media --always true;

@keyframes reveal {
	entry 0% { opacity: 0; }
	scroll 50% { opacity: 0.5; }
	exit 100% { opacity: 1; }
}

@-webkit-keyframes pulse {
	from, 50% { transform: scale(1); }
	to { transform: scale(1.1); }
}
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "charset, import, namespace, custom-media, and keyframes must parse cleanly")
	testing.expect(t, .Has_Charset in res.sheet.flags)
	testing.expect(t, .Has_Layers in res.sheet.flags)
	testing.expect_value(t, len(res.sheet.items), 8)

	// 0: @charset
	ch, ok_ch := res.sheet.items[0].(^css_ast.Charset_Rule)
	testing.expect(t, ok_ch)
	testing.expect_value(t, ch.encoding, "UTF-8")
	testing.expect(t, .Has_Semicolon in ch.flags)

	// 1: @import "ui.css" layer(ui.base) supports(display: grid) (width > 40rem);
	im1, ok_im1 := res.sheet.items[1].(^css_ast.Import_Rule)
	testing.expect(t, ok_im1)
	testing.expect_value(t, im1.url, "ui.css")
	testing.expect(t, im1.has_layer)
	testing.expect_value(t, im1.layer_name, "ui.base")
	testing.expect(t, .Has_Supports in im1.flags)
	testing.expect(t, .Has_Media in im1.flags)
	testing.expect(t, .Has_Semicolon in im1.flags)
	im1_sd, ok_im1_sd := im1.supports_condition.(^css_ast.Supports_Decl)
	testing.expect(t, ok_im1_sd)
	testing.expect_value(t, im1_sd.decl.name, "display")
	testing.expect_value(t, len(im1.media_values), 1)

	// 2: @import url("theme.css") layer supports(not (display: flex)) screen;
	im2, ok_im2 := res.sheet.items[2].(^css_ast.Import_Rule)
	testing.expect(t, ok_im2)
	testing.expect_value(t, im2.url, "theme.css")
	testing.expect(t, im2.has_layer)
	testing.expect(t, .Anonymous_Layer in im2.flags)
	_, ok_im2_not := im2.supports_condition.(^css_ast.Supports_Not)
	testing.expect(t, ok_im2_not)

	// 3: @namespace
	ns, ok_ns := res.sheet.items[3].(^css_ast.Namespace_Rule)
	testing.expect(t, ok_ns)
	testing.expect_value(t, ns.prefix, "svg")
	testing.expect_value(t, ns.uri, "http://www.w3.org/2000/svg")

	// 4-5: @custom-media
	cm1, ok_cm1 := res.sheet.items[4].(^css_ast.Custom_Media_Rule)
	testing.expect(t, ok_cm1)
	testing.expect_value(t, cm1.name, "--sm")
	testing.expect(t, !cm1.is_bool_value)
	testing.expect_value(t, len(cm1.query), 1)

	cm2, ok_cm2 := res.sheet.items[5].(^css_ast.Custom_Media_Rule)
	testing.expect(t, ok_cm2)
	testing.expect_value(t, cm2.name, "--always")
	testing.expect(t, cm2.is_bool_value)
	testing.expect(t, cm2.bool_value)

	// 6: @keyframes reveal with entry 0%, scroll 50% (2026), exit 100%
	kf1, ok_kf1 := res.sheet.items[6].(^css_ast.Keyframes_Rule)
	testing.expect(t, ok_kf1)
	testing.expect_value(t, kf1.at_kind, css_syntax.At_Rule_Kind.Keyframes)
	testing.expect_value(t, kf1.name, "reveal")
	testing.expect_value(t, len(kf1.blocks), 3)

	testing.expect_value(t, kf1.blocks[0].selectors[0].kind, css_ast.Keyframe_Selector_Kind.Named_Range)
	testing.expect_value(t, kf1.blocks[0].selectors[0].range_name, css_ast.Keyframe_Range_Name.Entry)
	testing.expect_value(t, kf1.blocks[0].selectors[0].percentage, f64(0))

	testing.expect_value(t, kf1.blocks[1].selectors[0].kind, css_ast.Keyframe_Selector_Kind.Named_Range)
	testing.expect_value(t, kf1.blocks[1].selectors[0].range_name, css_ast.Keyframe_Range_Name.Scroll)
	testing.expect_value(t, kf1.blocks[1].selectors[0].percentage, f64(50))

	testing.expect_value(t, kf1.blocks[2].selectors[0].kind, css_ast.Keyframe_Selector_Kind.Named_Range)
	testing.expect_value(t, kf1.blocks[2].selectors[0].range_name, css_ast.Keyframe_Range_Name.Exit)
	testing.expect_value(t, kf1.blocks[2].selectors[0].percentage, f64(100))

	// 7: @-webkit-keyframes pulse
	kf2, ok_kf2 := res.sheet.items[7].(^css_ast.Keyframes_Rule)
	testing.expect(t, ok_kf2)
	testing.expect_value(t, kf2.at_kind, css_syntax.At_Rule_Kind.Webkit_Keyframes)
	testing.expect(t, .Vendor_Prefixed in kf2.flags)
	testing.expect_value(t, len(kf2.blocks), 2)
	testing.expect_value(t, len(kf2.blocks[0].selectors), 2)
	testing.expect_value(t, kf2.blocks[0].selectors[0].kind, css_ast.Keyframe_Selector_Kind.From)
	testing.expect_value(t, kf2.blocks[0].selectors[1].kind, css_ast.Keyframe_Selector_Kind.Percentage)
	testing.expect_value(t, kf2.blocks[1].selectors[0].kind, css_ast.Keyframe_Selector_Kind.To)
}

// =============================================================================
// 6. Font, Counter, Color-Profile, Page (+ 16 Margin Boxes) & Viewport
// =============================================================================

@(test)
test_at_rule_font_counter_color_page_and_viewport :: proc(t: ^testing.T) {
	src := `
@font-face {
	font-family: "Inter";
	src: url("inter.woff2") format("woff2");
	unicode-range: U+0025-00FF, U+4??;
}

@font-feature-values Taisho Gothic, "Otaru Kisa" {
	@styleset { nice-style: 12; }
	@swash { pretty: 1; }
	@annotation { circled: 1; }
}

@font-palette-values --dark {
	font-family: Rocher;
	override-colors: 0 #fff;
}

@counter-style thumbs {
	system: cyclic;
	symbols: "A";
}

@color-profile --fogra39 {
	src: url("fogra39.icc");
}

@color-profile device-cmyk {
	rendering-intent: relative-colorimetric;
}

@page :first {
	margin: 1cm;
	@top-center { content: "Hi"; }
	@bottom-right-corner { content: counter(page); }
}

@-ms-viewport {
	width: device-width;
}
`
	a, bag, _, res := _parse_at_css(t, src)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !res.has_errors, "font, counter, color-profile, page, and viewport at-rules must parse cleanly")
	testing.expect_value(t, len(res.sheet.items), 8)

	// 0: @font-face with unicode-range re-lexed to .Unicode_Range
	ff, ok_ff := res.sheet.items[0].(^css_ast.Font_Face_Rule)
	testing.expect(t, ok_ff)
	testing.expect_value(t, len(ff.declarations), 3)
	ur := ff.declarations[2]
	testing.expect_value(t, ur.name, "unicode-range")
	testing.expect_value(t, len(ur.values), 3) // U+0025-00FF, `,`, U+4??
	testing.expect_value(t, ur.values[0].kind, css_ast.Value_Kind.Unicode_Range)
	testing.expect_value(t, ur.values[2].kind, css_ast.Value_Kind.Unicode_Range)

	// 1: @font-feature-values
	ffv, ok_ffv := res.sheet.items[1].(^css_ast.Font_Feature_Values_Rule)
	testing.expect(t, ok_ffv)
	testing.expect(t, len(ffv.families) >= 4)
	testing.expect_value(t, len(ffv.items), 3)
	fb0, ok_fb0 := ffv.items[0].(^css_ast.Font_Feature_Block_Rule)
	testing.expect(t, ok_fb0)
	testing.expect_value(t, fb0.feature_kind, css_syntax.At_Rule_Kind.Styleset)
	testing.expect_value(t, len(fb0.declarations), 1)

	// 2: @font-palette-values
	fpv, ok_fpv := res.sheet.items[2].(^css_ast.Font_Palette_Values_Rule)
	testing.expect(t, ok_fpv)
	testing.expect_value(t, fpv.name, "--dark")
	testing.expect_value(t, len(fpv.declarations), 2)

	// 3: @counter-style
	cs, ok_cs := res.sheet.items[3].(^css_ast.Counter_Style_Rule)
	testing.expect(t, ok_cs)
	testing.expect_value(t, cs.name, "thumbs")
	testing.expect_value(t, len(cs.declarations), 2)

	// 4-5: @color-profile
	cp1, ok_cp1 := res.sheet.items[4].(^css_ast.Color_Profile_Rule)
	cp2, ok_cp2 := res.sheet.items[5].(^css_ast.Color_Profile_Rule)
	testing.expect(t, ok_cp1)
	testing.expect(t, ok_cp2)
	testing.expect_value(t, cp1.name, "--fogra39")
	testing.expect_value(t, cp2.name, "device-cmyk")

	// 6: @page :first with margin boxes
	pg, ok_pg := res.sheet.items[6].(^css_ast.Page_Rule)
	testing.expect(t, ok_pg)
	testing.expect_value(t, len(pg.prelude), 2) // `:`, `first`
	testing.expect_value(t, len(pg.items), 3)
	_, ok_pgd := pg.items[0].(^css_ast.Declaration)
	pm1, ok_pm1 := pg.items[1].(^css_ast.Page_Margin_Rule)
	pm2, ok_pm2 := pg.items[2].(^css_ast.Page_Margin_Rule)
	testing.expect(t, ok_pgd)
	testing.expect(t, ok_pm1)
	testing.expect(t, ok_pm2)
	testing.expect_value(t, pm1.margin_kind, css_syntax.At_Rule_Kind.Top_Center)
	testing.expect_value(t, len(pm1.declarations), 1)
	testing.expect_value(t, pm2.margin_kind, css_syntax.At_Rule_Kind.Bottom_Right_Corner)

	// 7: @-ms-viewport
	vp, ok_vp := res.sheet.items[7].(^css_ast.Viewport_Rule)
	testing.expect(t, ok_vp)
	testing.expect_value(t, vp.at_kind, css_syntax.At_Rule_Kind.Ms_Viewport)
	testing.expect(t, .Vendor_Prefixed in vp.flags)
	testing.expect_value(t, len(vp.declarations), 1)
}

// =============================================================================
// 7. Dialects: Tailwind v4 (all 10) & CSS Modules `@value` (Enabled vs Disabled)
// =============================================================================

@(test)
test_at_rule_dialects_tailwind_and_css_modules :: proc(t: ^testing.T) {
	tw_src := `
@theme inline { --color-brand: #3b82f6; }
@utility w/2 { width: 50%; }
@variant @xl { color: red; }
@custom-variant theme-midnight (&:where([data-theme="midnight"] *));
.btn { @apply bg-[#fff]/50 hover:text-sm; }
@source "../src";
@reference "./app.css";
@config "./tailwind.config.js";
@plugin "@tailwindcss/typography" { className: "prose"; }
@slot;
`
	// Enabled Tailwind v4 -> zero errors
	{
		opts := Css_Parse_Options{
			source_opts = {dialects = {.Tailwind_V4}},
		}
		a, bag, _, res := _parse_at_css(t, tw_src, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, !res.has_errors, "all 10 Tailwind v4 at-rules must parse cleanly when enabled")
		testing.expect_value(t, len(res.sheet.items), 10)

		t0 := res.sheet.items[0].(^css_ast.Tailwind_At_Rule)
		testing.expect_value(t, t0.kind, css_syntax.At_Rule_Kind.Theme)
		testing.expect(t, t0.has_block)

		t1 := res.sheet.items[1].(^css_ast.Tailwind_At_Rule)
		testing.expect_value(t, t1.kind, css_syntax.At_Rule_Kind.Utility)
		testing.expect_value(t, len(t1.prelude), 1)

		t2 := res.sheet.items[2].(^css_ast.Tailwind_At_Rule)
		testing.expect_value(t, t2.kind, css_syntax.At_Rule_Kind.Variant)

		btn := res.sheet.items[4].(^css_ast.Style_Rule)
		ap, is_ap := btn.items[0].(^css_ast.Tailwind_At_Rule)
		testing.expect(t, is_ap)
		testing.expect_value(t, ap.kind, css_syntax.At_Rule_Kind.Apply)
		testing.expect_value(t, len(ap.prelude), 2)
		testing.expect(t, .Has_Semicolon in ap.flags)

		t9 := res.sheet.items[9].(^css_ast.Tailwind_At_Rule)
		testing.expect_value(t, t9.kind, css_syntax.At_Rule_Kind.Slot)
		testing.expect(t, .Has_Semicolon in t9.flags)
	}

	// Disabled Tailwind v4 -> DIAG_C_DIALECT_DISABLED on every Tailwind at-rule, still recovers all 10 items!
	{
		a, bag, _, res := _parse_at_css(t, tw_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, res.has_errors)
		testing.expect_value(t, len(res.sheet.items), 10)
		disabled_count := 0
		for d in bag.items {
			if d.code == css_syntax.DIAG_C_DIALECT_DISABLED {
				disabled_count += 1
			}
		}
		testing.expect_value(t, disabled_count, 10)
	}

	// CSS Modules @value enabled vs disabled
	val_src := `
@value primary: #bf4040;
@value small as bp-small from "./breakpoints.css";
`
	{
		opts := Css_Parse_Options{
			source_opts = {dialects = {.Css_Modules}},
		}
		a, bag, _, res := _parse_at_css(t, val_src, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, !res.has_errors, "CSS Modules @value must parse cleanly when enabled")
		testing.expect_value(t, len(res.sheet.items), 2)
		v0, ok_v0 := res.sheet.items[0].(^css_ast.Css_Module_Value_Rule)
		testing.expect(t, ok_v0)
		testing.expect(t, .Has_Semicolon in v0.flags)
		testing.expect(t, len(v0.prelude) >= 3)
	}
	{
		a, bag, _, res := _parse_at_css(t, val_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, res.has_errors)
		testing.expect_value(t, len(bag.items), 2)
		testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_DIALECT_DISABLED)
		testing.expect_value(t, bag.items[1].code, css_syntax.DIAG_C_DIALECT_DISABLED)
	}
}

// =============================================================================
// 8. Error Recovery, Deprecated `@nest`, AST Walker & Zero Implicit Alloc
// =============================================================================

@(test)
test_at_rule_recovery_walker_and_zero_implicit_alloc :: proc(t: ^testing.T) {
	// Malformed / unclosed at-rules must recover cleanly without crashing or looping.
	bad_src := `
@property not-dashed { syntax: "<color>"; }
@function bad() { result: 1; }
@charset 123;
@import 456;
@layer ;
@media (width > 10px) { .ok { color: green; }
`
	{
		a, bag, _, res := _parse_at_css(t, bad_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)

		testing.expect(t, res.has_errors)
		testing.expect(t, css_ast.has_bogus_nodes(res.sheet))
		testing.expect(t, len(res.sheet.items) >= 5)

		// Last item is recovered Media_Rule containing `.ok` despite missing closing `}`.
		last_media, is_lm := res.sheet.items[len(res.sheet.items) - 1].(^css_ast.Media_Rule)
		testing.expect(t, is_lm)
		testing.expect_value(t, len(last_media.items), 1)
	}

	// Zero implicit context.allocator proof + AST walker + node_at_offset across modern at-rules.
	full_src := `
@layer base;
@function --double(--v <length>: 2px) returns <length> { result: calc(var(--v) * 2); }
@container sidebar { .a { @nest & .b { color: red; } } }
@supports at-rule(@starting-style) { @starting-style { .x { opacity: 0; } } }
`
	a: arena.Arena
	_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "modern.css", full_src, {})

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res := parse(&a, &sf, &bag)
	context.allocator = prev_alloc

	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.items), 4)
	testing.expect(t, .Function_Rule in res.sheet.present_kinds)
	testing.expect(t, .Container_Rule in res.sheet.present_kinds)
	testing.expect(t, .Supports_Feature_Test in res.sheet.present_kinds)
	testing.expect(t, .Starting_Style_Rule in res.sheet.present_kinds)

	// Cursor lookup reaches `result` declaration inside `@function`.
	res_off := u32(strings.index(full_src, "result"))
	node, found := css_ast.node_at_offset(res.sheet, res_off)
	testing.expect(t, found)
	decl, is_decl := node.(^css_ast.Declaration)
	testing.expect(t, is_decl)
	testing.expect_value(t, decl.name, "result")
	testing.expect(t, .Is_Result_Descriptor in decl.flags)
}

// =============================================================================
// 9. Exhaustive Spec Edge Cases: All 16 @page Margins, All 7 @keyframes Ranges,
//    All 7 @font-feature-values Blocks, Tight Spacing & Validation Diagnostics
// =============================================================================

@(test)
test_at_rule_exhaustive_margins_ranges_and_tight_syntax :: proc(t: ^testing.T) {
	// All 16 @page margin box rules
	page_src := `
@page {
	@top-left-corner { content: "1"; }
	@top-left { content: "2"; }
	@top-center { content: "3"; }
	@top-right { content: "4"; }
	@top-right-corner { content: "5"; }
	@bottom-left-corner { content: "6"; }
	@bottom-left { content: "7"; }
	@bottom-center { content: "8"; }
	@bottom-right { content: "9"; }
	@bottom-right-corner { content: "10"; }
	@left-top { content: "11"; }
	@left-middle { content: "12"; }
	@left-bottom { content: "13"; }
	@right-top { content: "14"; }
	@right-middle { content: "15"; }
	@right-bottom { content: "16"; }
}
`
	{
		a, bag, _, res := _parse_at_css(t, page_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors, "all 16 @page margin boxes must parse cleanly")
		pg := res.sheet.items[0].(^css_ast.Page_Rule)
		testing.expect_value(t, len(pg.items), 16)
		for item in pg.items {
			pm, ok := item.(^css_ast.Page_Margin_Rule)
			testing.expect(t, ok)
			testing.expect(t, css_syntax.at_rule_is_page_margin(pm.margin_kind))
			testing.expect_value(t, len(pm.declarations), 1)
		}
	}

	// All 7 @keyframes named timeline ranges + all 7 @font-feature-values blocks + tight spacing
	edge_src := `
@keyframes all-ranges {
	entry 0% { opacity: 0; }
	exit 100% { opacity: 0; }
	cover 25% { opacity: 0.5; }
	contain 75% { opacity: 0.8; }
	entry-crossing 10% { opacity: 0.2; }
	exit-crossing 90% { opacity: 0.9; }
	scroll 50% { opacity: 1; }
}
@font-feature-values "MyFont" {
	@stylistic { alt: 1; }
	@historical-forms { hist: 1; }
	@styleset { ss: 2; }
	@character-variant { cv: 3; }
	@swash { sw: 4; }
	@ornaments { orn: 5; }
	@annotation { ann: 6; }
}
@supports(transition-property:color)or ((animation-name:foo)and (transform:rotate(10deg))){}
@container(inline-size>=calc(200px)) { }
@container style (--responsive: true) { }
@container scroll-state(not ((stuck) and (scrolled: bottom))) { }
@import"test.css"supports(display: flex)screen and (orientation:landscape);
@namespace "http://www.w3.org/1999/xhtml";
@function --max-plus-x(--list <length>#, --x <length>) {
	result: calc(max(var(--list)) + var(--x));
}
@viewport { width: device-width; }
`
	{
		a, bag, _, res := _parse_at_css(t, edge_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors, "tight syntax, all 7 ranges, and all 7 font-feature blocks must parse cleanly")
		testing.expect_value(t, len(res.sheet.items), 10)

		kf := res.sheet.items[0].(^css_ast.Keyframes_Rule)
		testing.expect_value(t, len(kf.blocks), 7)
		expected_ranges := [7]css_ast.Keyframe_Range_Name{
			.Entry, .Exit, .Cover, .Contain, .Entry_Crossing, .Exit_Crossing, .Scroll,
		}
		for i in 0 ..< 7 {
			testing.expect_value(t, kf.blocks[i].selectors[0].range_name, expected_ranges[i])
		}

		ffv := res.sheet.items[1].(^css_ast.Font_Feature_Values_Rule)
		testing.expect_value(t, len(ffv.items), 7)

		// Verify AST walker traverses all at-rules cleanly without panic.
		visited := 0
		wctx: css_ast.Walk_Ctx
		css_ast.walk_ctx_init(&wctx, context.allocator, &visited)
		defer css_ast.walk_ctx_destroy(&wctx)
		visitor := css_ast.Visitor{
			enter_node = proc(ctx: ^css_ast.Walk_Ctx, _: css_ast.Css_Node) -> css_ast.Walk_Control {
				(^int)(ctx.user_data)^ += 1
				return .Continue
			},
		}
		css_ast.walk_stylesheet(res.sheet, &visitor, &wctx)
		testing.expect(t, visited >= 30)
	}

	// Validation diagnostics: mixed and/or without parens, unclosed @scope parens, multi-name @layer block
	diag_src := `
@supports (a: 1) and (b: 2) or (c: 3) {}
@container (width > 10px) and (height > 10px) or (aspect-ratio > 1) {}
@scope (.media-object {}
@layer a, b { .x { color: red; } }
`
	{
		a, bag, _, res := _parse_at_css(t, diag_src)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, res.has_errors)
		testing.expect_value(t, len(res.sheet.items), 4)

		has_sup_err := false
		has_cnt_err := false
		for d in bag.items {
			if d.code == css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION {
				has_sup_err = true
			}
			if d.code == css_syntax.DIAG_C_INVALID_CONTAINER_QUERY {
				has_cnt_err = true
			}
		}
		testing.expect(t, has_sup_err, "expected DIAG_C_INVALID_SUPPORTS_CONDITION on mixed and/or")
		testing.expect(t, has_cnt_err, "expected DIAG_C_INVALID_CONTAINER_QUERY on mixed and/or")
	}

	// CSS Modules @keyframes :local(name) / :global("name")
	{
		opts := Css_Parse_Options{source_opts = {dialects = {.Css_Modules}}}
		a, bag, _, res := _parse_at_css(t, `@keyframes :local(fade) { from { opacity: 0; } } @keyframes :global("spin") {}`, opts)
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors)
		testing.expect_value(t, len(res.sheet.items), 2)
		testing.expect_value(t, res.sheet.items[0].(^css_ast.Keyframes_Rule).name, "fade")
		testing.expect_value(t, res.sheet.items[1].(^css_ast.Keyframes_Rule).name, "spin")
	}
}
