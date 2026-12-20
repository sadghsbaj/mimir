package css_values

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"

@(private = "file")
_approx_eq :: proc(a, b: f64, eps: f64 = 1e-6) -> bool {
	return abs(a - b) <= eps
}

@(private = "file")
_parse_sheet :: proc(
	t: ^testing.T,
	text: string,
) -> (
	a: arena.Arena,
	bag: diag.Diag_Bag,
	sf: source.Source_File,
	res: css_parser.Parse_Result,
) {
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil, "arena init")

	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None, "bag init")

	sf_err: source.Source_Error
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "values_test.css", text, {})
	testing.expect(t, sf_err == nil, "source init")

	res = css_parser.parse(&a, &sf, &bag)
	return
}

@(private = "file")
_parse_decl_values :: proc(
	t: ^testing.T,
	val_css: string,
) -> (
	a: arena.Arena,
	sf: source.Source_File,
	vals: []css_ast.Component_Value,
) {
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil, "arena init")

	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None, "bag init")
	defer diag.bag_destroy(&bag)

	sf_err: source.Source_Error
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "decl.css", val_css, {})
	testing.expect(t, sf_err == nil, "source init")

	res := css_parser.parse(&a, &sf, &bag, css_parser.Css_Parse_Options{
		source_opts = {embedding = .Inline_Declarations},
	})
	testing.expect(t, !res.has_errors, "inline decl parse should succeed")
	testing.expect(t, res.sheet != nil && len(res.sheet.items) >= 1, "expected declaration")
	decl, ok := res.sheet.items[0].(^css_ast.Declaration)
	testing.expect(t, ok, "item 0 should be Declaration")
	return a, sf, decl.values
}

@(private = "file")
_parse_prop_val :: proc(
	t: ^testing.T,
	val_raw: string,
) -> (
	a: arena.Arena,
	sf: source.Source_File,
	vals: []css_ast.Component_Value,
) {
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil, "arena init")

	text, cat_err := arena.alloc_concat(&a, "x: ", val_raw, ";")
	testing.expect(t, cat_err == nil, "concat")

	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None, "bag init")
	defer diag.bag_destroy(&bag)

	sf_err: source.Source_Error
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "decl.css", text, {})
	testing.expect(t, sf_err == nil, "source init")

	res := css_parser.parse(&a, &sf, &bag, css_parser.Css_Parse_Options{
		source_opts = {embedding = .Inline_Declarations},
	})
	testing.expect(t, !res.has_errors, val_raw)
	testing.expect(t, res.sheet != nil && len(res.sheet.items) >= 1, val_raw)
	decl, ok := res.sheet.items[0].(^css_ast.Declaration)
	testing.expect(t, ok, "item 0 should be Declaration")
	return a, sf, decl.values
}

// =============================================================================
// 1. Dimensions, Ratios & Exact Unit Conversions
// =============================================================================

@(test)
test_dimensions_and_unit_conversions :: proc(t: ^testing.T) {
	a, sf, vals := _parse_decl_values(t, "x: 16px 2.54cm 25.4mm 4q 1in 1pc 72pt 2rem 50cqi 0 90deg 100grad 3.141592653589793rad 0.5turn 1.5s 250ms 96dpi 96dpcm 2dppx 3x 1.5fr 50%;")
	defer arena.destroy(&a)

	testing.expect_value(t, len(vals), 22)

	// Absolute lengths -> px
	l_px, ok := parse_length(vals[0], &sf)
	testing.expect(t, ok)
	testing.expect_value(t, l_px.unit, css_syntax.Unit_Kind.Px)
	px_v, px_ok := length_to_px(l_px)
	testing.expect(t, px_ok && _approx_eq(px_v, 16.0))

	l_cm, ok_cm := parse_length(vals[1], &sf)
	testing.expect(t, ok_cm)
	cm_px, cm_ok := length_to_px(l_cm)
	testing.expect(t, cm_ok && _approx_eq(cm_px, 96.0))

	l_mm, ok_mm := parse_length(vals[2], &sf)
	testing.expect(t, ok_mm)
	mm_px, mm_ok := length_to_px(l_mm)
	testing.expect(t, mm_ok && _approx_eq(mm_px, 96.0))

	l_q, ok_q := parse_length(vals[3], &sf)
	testing.expect(t, ok_q)
	q_px, q_ok := length_to_px(l_q)
	testing.expect(t, q_ok && _approx_eq(q_px, 96.0 / 25.4))

	l_in, ok_in := parse_length(vals[4], &sf)
	testing.expect(t, ok_in)
	in_px, in_ok := length_to_px(l_in)
	testing.expect(t, in_ok && _approx_eq(in_px, 96.0))

	l_pc, ok_pc := parse_length(vals[5], &sf)
	testing.expect(t, ok_pc)
	pc_px, pc_ok := length_to_px(l_pc)
	testing.expect(t, pc_ok && _approx_eq(pc_px, 16.0))

	l_pt, ok_pt := parse_length(vals[6], &sf)
	testing.expect(t, ok_pt)
	pt_px, pt_ok := length_to_px(l_pt)
	testing.expect(t, pt_ok && _approx_eq(pt_px, 96.0))

	// Relative lengths parse but length_to_px returns false.
	l_rem, ok_rem := parse_length(vals[7], &sf)
	testing.expect(t, ok_rem && l_rem.unit == .Rem)
	_, rem_px_ok := length_to_px(l_rem)
	testing.expect(t, !rem_px_ok)

	l_cqi, ok_cqi := parse_length(vals[8], &sf)
	testing.expect(t, ok_cqi && l_cqi.unit == .Cqi)

	// Unitless 0 allowed for <length> and <angle>, disallowed for <time>.
	l_zero, ok_z := parse_length(vals[9], &sf)
	testing.expect(t, ok_z && l_zero.value == 0 && l_zero.unit == .Px)
	_, ok_z_strict := parse_length(vals[9], &sf, nil, allow_unitless_zero = false)
	testing.expect(t, !ok_z_strict)

	a_zero, ok_az := parse_angle(vals[9], &sf)
	testing.expect(t, ok_az && a_zero.value == 0 && a_zero.unit == .Deg)

	_, ok_tz := parse_time(vals[9], &sf)
	testing.expect(t, !ok_tz)

	// Angles -> deg
	ang_deg, ok_d := parse_angle(vals[10], &sf)
	testing.expect(t, ok_d)
	dv, dok := angle_to_deg(ang_deg)
	testing.expect(t, dok && _approx_eq(dv, 90.0))

	ang_grad, ok_g := parse_angle(vals[11], &sf)
	testing.expect(t, ok_g)
	gv, gok := angle_to_deg(ang_grad)
	testing.expect(t, gok && _approx_eq(gv, 90.0))

	ang_rad, ok_r := parse_angle(vals[12], &sf)
	testing.expect(t, ok_r)
	rv, rok := angle_to_deg(ang_rad)
	testing.expect(t, rok && _approx_eq(rv, 180.0))

	ang_turn, ok_tu := parse_angle(vals[13], &sf)
	testing.expect(t, ok_tu)
	tuv, tuok := angle_to_deg(ang_turn)
	testing.expect(t, tuok && _approx_eq(tuv, 180.0))

	// Time -> ms
	t_s, ok_s := parse_time(vals[14], &sf)
	testing.expect(t, ok_s)
	ms_s, ms_s_ok := time_to_ms(t_s)
	testing.expect(t, ms_s_ok && _approx_eq(ms_s, 1500.0))

	t_ms, ok_ms := parse_time(vals[15], &sf)
	testing.expect(t, ok_ms)
	ms_v, ms_ok := time_to_ms(t_ms)
	testing.expect(t, ms_ok && _approx_eq(ms_v, 250.0))

	// Resolution -> dppx
	r_dpi, ok_dpi := parse_resolution(vals[16], &sf)
	testing.expect(t, ok_dpi)
	dpi_v, dpi_ok := resolution_to_dppx(r_dpi)
	testing.expect(t, dpi_ok && _approx_eq(dpi_v, 1.0))

	r_dpcm, ok_dpcm := parse_resolution(vals[17], &sf)
	testing.expect(t, ok_dpcm)
	dpcm_v, dpcm_ok := resolution_to_dppx(r_dpcm)
	testing.expect(t, dpcm_ok && _approx_eq(dpcm_v, 2.54))

	r_dppx, ok_dppx := parse_resolution(vals[18], &sf)
	testing.expect(t, ok_dppx)
	dppx_v, dppx_ok := resolution_to_dppx(r_dppx)
	testing.expect(t, dppx_ok && _approx_eq(dppx_v, 2.0))

	r_x, ok_x := parse_resolution(vals[19], &sf)
	testing.expect(t, ok_x)
	xv, xok := resolution_to_dppx(r_x)
	testing.expect(t, xok && _approx_eq(xv, 3.0))

	// Flex, Percentage, Length_Percentage, Generic Dimension
	fl, ok_fl := parse_flex(vals[20], &sf)
	testing.expect(t, ok_fl && _approx_eq(fl.value, 1.5) && fl.unit == .Fr)

	pct, ok_pct := parse_percentage(vals[21], &sf)
	testing.expect(t, ok_pct && _approx_eq(pct.value, 50.0))

	lp1, ok_lp1 := parse_length_percentage(vals[21], &sf)
	testing.expect(t, ok_lp1 && lp1.kind == .Percentage && _approx_eq(lp1.value, 50.0))
	lp2, ok_lp2 := parse_length_percentage(vals[0], &sf)
	testing.expect(t, ok_lp2 && lp2.kind == .Length && lp2.unit == .Px && _approx_eq(lp2.value, 16.0))

	dim, ok_dim := parse_dimension(vals[14], &sf)
	testing.expect(t, ok_dim && dim.unit == .S && _approx_eq(dim.value, 1.5))
}

@(test)
test_ratio_and_dimension_diagnostics :: proc(t: ^testing.T) {
	a, sf, vals := _parse_decl_values(t, "aspect-ratio: 16 / 9;")
	defer arena.destroy(&a)

	r, ok := parse_ratio(vals, &sf)
	testing.expect(t, ok)
	testing.expect(t, _approx_eq(r.width, 16.0))
	testing.expect(t, _approx_eq(r.height, 9.0))

	a2, sf2, vals2 := _parse_decl_values(t, "aspect-ratio: 1.5;")
	defer arena.destroy(&a2)
	r2, ok2 := parse_ratio(vals2, &sf2)
	testing.expect(t, ok2 && _approx_eq(r2.width, 1.5) && _approx_eq(r2.height, 1.0))

	// Negative ratio & negative resolution rejected with DIAG_C_INVALID_DIMENSION.
	a3, sf3, vals3 := _parse_decl_values(t, "x: -16 / 9;")
	defer arena.destroy(&a3)
	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None)
	defer diag.bag_destroy(&bag)

	_, ok3 := parse_ratio(vals3, &sf3, &bag)
	testing.expect(t, !ok3)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_INVALID_DIMENSION)

	a4, sf4, vals4 := _parse_decl_values(t, "x: -2dppx;")
	defer arena.destroy(&a4)
	_, ok4 := parse_resolution(vals4[0], &sf4, &bag)
	testing.expect(t, !ok4)
	testing.expect_value(t, len(bag.items), 2)
}

// =============================================================================
// 2. An+B Microsyntax & Matcher
// =============================================================================

@(test)
test_an_plus_b_matrix_and_matches :: proc(t: ^testing.T) {
	Case :: struct {
		raw: string,
		a:   i32,
		b:   i32,
	}

	valid := [?]Case{
		{"odd", 2, 1},
		{"ODD", 2, 1},
		{"even", 2, 0},
		{"Even", 2, 0},
		{"2n+1", 2, 1},
		{"-n+3", -1, 3},
		{"3n-2", 3, -2},
		{"+n", 1, 0},
		{"-n", -1, 0},
		{"n", 1, 0},
		{"5", 0, 5},
		{"+5", 0, 5},
		{"-4", 0, -4},
		{"2n + 1", 2, 1},
		{"2n - 1", 2, -1},
		{"2n +1", 2, 1},
		{"2n -1", 2, -1},
		{"2n+ 1", 2, 1},
		{"2n- 1", 2, -1},
		{"0n+5", 0, 5},
		{"  -2N + 6  ", -2, 6},
	}

	for tc in valid {
		got, ok := parse_an_plus_b(tc.raw)
		testing.expect(t, ok, tc.raw)
		testing.expect_value(t, got.a, tc.a)
		testing.expect_value(t, got.b, tc.b)

		// Also verify component-value tokenization parity via real CSS parser.
		a, sf, vals := _parse_prop_val(t, tc.raw)
		got_v, ok_v := parse_an_plus_b_values(vals, &sf)
		arena.destroy(&a)
		testing.expect(t, ok_v, tc.raw)
		testing.expect_value(t, got_v.a, tc.a)
		testing.expect_value(t, got_v.b, tc.b)
	}

	invalid := [?]string{
		"",
		"   ",
		"2.5n",
		"1.5",
		"+ n",
		"- n",
		"2n + -1",
		"2n+-1",
		"2 n",
		"n+1 foo",
		"odd 1",
		"- 4",
	}
	for bad in invalid {
		_, ok := parse_an_plus_b(bad)
		testing.expect(t, !ok, bad)
	}

	// Verify an_plus_b_matches semantics.
	odd_ab, _ := parse_an_plus_b("odd")
	testing.expect(t, !an_plus_b_matches(odd_ab, 0))
	testing.expect(t, an_plus_b_matches(odd_ab, 1))
	testing.expect(t, !an_plus_b_matches(odd_ab, 2))
	testing.expect(t, an_plus_b_matches(odd_ab, 3))

	first3, _ := parse_an_plus_b("-n+3")
	testing.expect(t, an_plus_b_matches(first3, 1))
	testing.expect(t, an_plus_b_matches(first3, 2))
	testing.expect(t, an_plus_b_matches(first3, 3))
	testing.expect(t, !an_plus_b_matches(first3, 4))

	step3, _ := parse_an_plus_b("3n-2")
	testing.expect(t, an_plus_b_matches(step3, 1))
	testing.expect(t, !an_plus_b_matches(step3, 2))
	testing.expect(t, !an_plus_b_matches(step3, 3))
	testing.expect(t, an_plus_b_matches(step3, 4))

	fixed5, _ := parse_an_plus_b("5")
	testing.expect(t, !an_plus_b_matches(fixed5, 4))
	testing.expect(t, an_plus_b_matches(fixed5, 5))
	testing.expect(t, !an_plus_b_matches(fixed5, 6))

	neg4, _ := parse_an_plus_b("-4")
	testing.expect(t, !an_plus_b_matches(neg4, 1))
	testing.expect(t, !an_plus_b_matches(neg4, 4))
}

// =============================================================================
// 3. @property Syntax Parser & Value Validator
// =============================================================================

@(test)
test_property_syntax_and_validation :: proc(t: ^testing.T) {
	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, b_err == .None)
	defer diag.bag_destroy(&bag)

	// Universal "*"
	syn_u, ok_u := parse_property_syntax(&a, `"*"`, &bag)
	testing.expect(t, ok_u && syn_u.is_universal)
	testing.expect_value(t, len(syn_u.components), 1)
	testing.expect_value(t, syn_u.components[0].kind, Syntax_Component_Kind.Universal)

	// <length>
	syn_len, ok_len := parse_property_syntax(&a, `"<length>"`, &bag)
	testing.expect(t, ok_len && !syn_len.is_universal && len(syn_len.components) == 1)
	testing.expect_value(t, syn_len.components[0].kind, Syntax_Component_Kind.Length)

	// <length-percentage>+
	syn_lp, ok_lp := parse_property_syntax(&a, `"<length-percentage>+"`, &bag)
	testing.expect(t, ok_lp && len(syn_lp.components) == 1)
	testing.expect_value(t, syn_lp.components[0].kind, Syntax_Component_Kind.Length_Percentage)
	testing.expect_value(t, syn_lp.components[0].multiplier, Syntax_Multiplier.Space_List)

	// <custom-ident>#
	syn_ci, ok_ci := parse_property_syntax(&a, `"<custom-ident>#"`, &bag)
	testing.expect(t, ok_ci && len(syn_ci.components) == 1)
	testing.expect_value(t, syn_ci.components[0].kind, Syntax_Component_Kind.Custom_Ident)
	testing.expect_value(t, syn_ci.components[0].multiplier, Syntax_Multiplier.Comma_List)

	// auto | <length> | <color>
	syn_alt, ok_alt := parse_property_syntax(&a, `"auto | <length> | <color>"`, &bag)
	testing.expect(t, ok_alt && len(syn_alt.components) == 3)
	testing.expect_value(t, syn_alt.components[0].kind, Syntax_Component_Kind.Ident_Literal)
	testing.expect_value(t, syn_alt.components[0].literal, "auto")
	testing.expect_value(t, syn_alt.components[1].kind, Syntax_Component_Kind.Length)
	testing.expect_value(t, syn_alt.components[2].kind, Syntax_Component_Kind.Color)

	// Validate values against parsed syntaxes.
	{
		da, dsf, dv := _parse_decl_values(t, "initial-value: 12px;")
		defer arena.destroy(&da)
		testing.expect(t, validate_property_value(syn_len, dv, &dsf))
		testing.expect(t, validate_property_value(syn_alt, dv, &dsf))
		testing.expect(t, validate_property_value(syn_u, dv, &dsf))
	}
	{
		da, dsf, dv := _parse_decl_values(t, "initial-value: auto;")
		defer arena.destroy(&da)
		testing.expect(t, validate_property_value(syn_alt, dv, &dsf))
		testing.expect(t, !validate_property_value(syn_len, dv, &dsf))
	}
	{
		da, dsf, dv := _parse_decl_values(t, "initial-value: oklch(65% 0.15 240);")
		defer arena.destroy(&da)
		testing.expect(t, validate_property_value(syn_alt, dv, &dsf))
	}
	{
		da, dsf, dv := _parse_decl_values(t, "initial-value: 10px 50% 2rem;")
		defer arena.destroy(&da)
		testing.expect(t, validate_property_value(syn_lp, dv, &dsf))
	}
	{
		da, dsf, dv := _parse_decl_values(t, "initial-value: foo, bar, baz;")
		defer arena.destroy(&da)
		testing.expect(t, validate_property_value(syn_ci, dv, &dsf))
	}
	{
		// Reject CSS-wide keyword in <custom-ident>#.
		da, dsf, dv := _parse_decl_values(t, "initial-value: foo, inherit;")
		defer arena.destroy(&da)
		testing.expect(t, !validate_property_value(syn_ci, dv, &dsf))
	}
	{
		// Reject var() in @property initial-value even for universal `*` and typed syntaxes.
		da, dsf, dv := _parse_decl_values(t, "initial-value: var(--other);")
		defer arena.destroy(&da)
		testing.expect(t, !validate_property_value(syn_u, dv, &dsf))
		testing.expect(t, !validate_property_value(syn_len, dv, &dsf))
	}

	// Reject invalid syntax definitions.
	invalid_syntaxes := [?]string{
		`""`,
		`"* | <color>"`,
		`"<color> | *"`,
		`"*+"`,
		`"<transform-list>+"`,
		`"<transform-list>#"`,
		`"<unknown-type>"`,
		`"<length> |"`,
		`"| <length>"`,
		`"<length> +"`,
		`"initial"`,
		`"revert-rule"`,
	}
	for bad in invalid_syntaxes {
		_, ok := parse_property_syntax(&a, bad, &bag)
		testing.expect(t, !ok, bad)
	}
	testing.expect(t, len(bag.items) == len(invalid_syntaxes))
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX)

	// Unified <css-type> via attr(data-w type(<length> | <percentage>), 10px)
	sa, _, ssf, sres := _parse_sheet(t, `.x { width: attr(data-w type(<length> | <percentage>), 10px); }`)
	defer arena.destroy(&sa)
	testing.expect(t, !sres.has_errors)
	sr := sres.sheet.items[0].(^css_ast.Style_Rule)
	decl := sr.items[0].(^css_ast.Declaration)
	attr_fn := decl.values[0].payload.attr_fn
	syn_attr, ok_attr := parse_css_type_values(&a, attr_fn.type_values, &ssf)
	testing.expect(t, ok_attr && len(syn_attr.components) == 2)
	testing.expect_value(t, syn_attr.components[0].kind, Syntax_Component_Kind.Length)
	testing.expect_value(t, syn_attr.components[1].kind, Syntax_Component_Kind.Percentage)
}

// =============================================================================
// 4. CSS Color Level 4 & 5
// =============================================================================

@(test)
test_color_tables_sorted_and_complete :: proc(t: ^testing.T) {
	// Ensure binary search LUTs are strictly ascending.
	for i in 1 ..< len(NAMED_COLOR_TABLE) {
		testing.expect(t, NAMED_COLOR_TABLE[i - 1].name < NAMED_COLOR_TABLE[i].name, NAMED_COLOR_TABLE[i].name)
	}
	for i in 1 ..< len(SYSTEM_COLOR_TABLE) {
		testing.expect(t, SYSTEM_COLOR_TABLE[i - 1] < SYSTEM_COLOR_TABLE[i], SYSTEM_COLOR_TABLE[i])
	}
	for i in 1 ..< len(COLOR_SPACE_TABLE) {
		testing.expect(t, COLOR_SPACE_TABLE[i - 1].name < COLOR_SPACE_TABLE[i].name, COLOR_SPACE_TABLE[i].name)
	}

	rgb, ok := lookup_named_color("RebeccaPurple")
	testing.expect(t, ok && rgb == [3]u8{102, 51, 153})

	rgb2, ok2 := lookup_named_color("cornflowerblue")
	testing.expect(t, ok2 && rgb2 == [3]u8{100, 149, 237})

	testing.expect(t, lookup_system_color("CanvasText"))
	testing.expect(t, lookup_system_color("AccentColor"))
	testing.expect(t, !lookup_system_color("NotASystemColor"))
}

@(test)
test_colors_level4_and_level5 :: proc(t: ^testing.T) {
	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil)
	defer arena.destroy(&a)

	// Hex colors: #f0a, #f0a8, #112233, #11223380
	{
		da, dsf, dv := _parse_decl_values(t, "c: #f0a;")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Hex && !c.has_alpha)
		testing.expect_value(t, c.rgba, [4]u8{0xff, 0x00, 0xaa, 0xff})
	}
	{
		da, dsf, dv := _parse_decl_values(t, "c: #11223380;")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Hex && c.has_alpha)
		testing.expect_value(t, c.rgba, [4]u8{0x11, 0x22, 0x33, 0x80})
	}

	// Named, transparent, currentColor, system color
	{
		da, dsf, dv := _parse_decl_values(t, "c: tomato transparent currentColor CanvasText;")
		defer arena.destroy(&da)
		c0, ok0 := parse_color_token(&a, dv[0], &dsf)
		testing.expect(t, ok0 && c0.kind == .Named && c0.rgba == [4]u8{255, 99, 71, 255})
		c1, ok1 := parse_color_token(&a, dv[1], &dsf)
		testing.expect(t, ok1 && c1.kind == .Transparent && c1.rgba == [4]u8{0, 0, 0, 0})
		c2, ok2 := parse_color_token(&a, dv[2], &dsf)
		testing.expect(t, ok2 && c2.kind == .Current_Color)
		c3, ok3 := parse_color_token(&a, dv[3], &dsf)
		testing.expect(t, ok3 && c3.kind == .System)
	}

	// rgb / rgba (legacy comma + modern space + none), hsl, hwb, lab, lch, oklab, oklch, color(display-p3 ...)
	functional_cases := [?]struct {
		css:       string,
		space:     Color_Space,
		has_alpha: bool,
	}{
		{"rgb(255, 0, 128)", .Srgb, false},
		{"rgba(100%, 0%, 50%, 0.5)", .Srgb, true},
		{"rgb(255 0 128 / 50%)", .Srgb, true},
		{"rgb(none 128 0 / none)", .Srgb, true},
		{"hsl(120deg, 100%, 50%)", .Hsl, false},
		{"hsl(0.5turn 50 50 / 80%)", .Hsl, true},
		{"hwb(120deg 20% 30% / 0.9)", .Hwb, true},
		{"lab(50% 40 59.5)", .Lab, false},
		{"lch(52.2% 72.2 50deg / 50%)", .Lch, true},
		{"oklab(59% 0.1 0.1)", .Oklab, false},
		{"oklch(65% 0.15 240 / 80%)", .Oklch, true},
		{"color(display-p3 1 0.5 0 / 0.8)", .Display_P3, true},
		{"color(display-p3-linear 0.5 0.2 0.1)", .Display_P3_Linear, false},
		{"color(xyz 0.2 0.3 0.4)", .Xyz_D65, false},
	}

	for tc in functional_cases {
		da, dsf, dv := _parse_prop_val(t, tc.css)
		c, ok := parse_color(&a, dv, &dsf)
		arena.destroy(&da)
		testing.expect(t, ok, tc.css)
		testing.expect_value(t, c.kind, Css_Color_Kind.Function)
		testing.expect_value(t, c.space, tc.space)
		testing.expect_value(t, c.has_alpha, tc.has_alpha)
	}

	// Verify `none` channel kind specifically.
	{
		da, dsf, dv := _parse_decl_values(t, "c: oklch(none 0.15 240 / none);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok)
		testing.expect_value(t, c.c1.kind, Color_Channel_Kind.None)
		testing.expect_value(t, c.alpha.kind, Color_Channel_Kind.None)
	}

	// color-mix() 2-stop with hue interpolation + 2026 3-stop multi-color
	{
		da, dsf, dv := _parse_decl_values(t, "c: color-mix(in oklch longer hue, red 30%, blue);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Color_Mix && c.mix != nil)
		testing.expect_value(t, c.mix.space, Color_Space.Oklch)
		testing.expect(t, c.mix.has_hue)
		testing.expect_value(t, c.mix.hue_mode, Hue_Interpolation.Longer)
		testing.expect_value(t, len(c.mix.stops), 2)
		testing.expect(t, c.mix.stops[0].has_percentage && _approx_eq(c.mix.stops[0].percentage, 30.0))
		testing.expect(t, !c.mix.stops[1].has_percentage)
	}
	{
		da, dsf, dv := _parse_decl_values(t, "c: color-mix(in oklch, red 20%, 30% blue, green);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Color_Mix && c.mix != nil)
		testing.expect_value(t, len(c.mix.stops), 3)
		testing.expect(t, c.mix.stops[1].has_percentage && _approx_eq(c.mix.stops[1].percentage, 30.0))
	}

	// light-dark()
	{
		da, dsf, dv := _parse_decl_values(t, "c: light-dark(#111, #eee);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Light_Dark && c.light_dark != nil)
		testing.expect_value(t, c.light_dark.light.rgba, [4]u8{0x11, 0x11, 0x11, 0xff})
		testing.expect_value(t, c.light_dark.dark.rgba, [4]u8{0xee, 0xee, 0xee, 0xff})
	}

	// Relative color syntax: oklch(from var(--bg) calc(l - 0.1) c h / 50%)
	{
		da, dsf, dv := _parse_decl_values(t, "c: oklch(from var(--bg) calc(l - 0.1) c h / 50%);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Relative && c.relative != nil)
		testing.expect_value(t, c.relative.space, Color_Space.Oklch)
		testing.expect_value(t, c.relative.origin.kind, Css_Color_Kind.Var)
		testing.expect_value(t, c.relative.origin.name, "--bg")
		testing.expect_value(t, c.relative.c1.kind, Color_Channel_Kind.Calc)
		testing.expect_value(t, c.relative.c2.kind, Color_Channel_Kind.Keyword)
		testing.expect_value(t, c.relative.c2.keyword, "c")
		testing.expect_value(t, c.relative.c3.keyword, "h")
		testing.expect(t, c.relative.has_alpha && c.relative.alpha.kind == .Percentage && _approx_eq(c.relative.alpha.value, 50.0))
	}

	// 2026 alpha(from var(--accent) / 25%)
	{
		da, dsf, dv := _parse_decl_values(t, "c: alpha(from var(--accent) / 25%);")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Relative && c.relative != nil)
		testing.expect(t, c.relative.is_alpha_func)
		testing.expect_value(t, c.relative.origin.kind, Css_Color_Kind.Var)
		testing.expect_value(t, c.relative.origin.name, "--accent")
		testing.expect(t, c.relative.has_alpha && _approx_eq(c.relative.alpha.value, 25.0))
	}

	// Invalid colors rejected cleanly.
	invalid_colors := [?]string{
		"#12345",
		"notacolor",
		"rgb(255, 50%, 0)", // mixed legacy comma
		"color-mix(in srgb longer hue, red, blue)", // hue method on rectangular space
		"light-dark(red)",
	}
	for bad in invalid_colors {
		da, dsf, dv := _parse_prop_val(t, bad)
		_, ok := parse_color(&a, dv, &dsf)
		arena.destroy(&da)
		testing.expect(t, !ok, bad)
	}
}

// =============================================================================
// 5. CSS Values L4/5 Math Expressions & Constant Folding
// =============================================================================

@(test)
test_calc_typed_division_calc_size_and_folding :: proc(t: ^testing.T) {
	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil)
	defer arena.destroy(&a)

	Fold_Case :: struct {
		css:      string,
		val:      f64,
		kind:     Simplified_Value_Kind,
		unit:     css_syntax.Unit_Kind,
	}

	cases := [?]Fold_Case{
		{"calc(10px + 20px)", 30.0, .Dimension, .Px},
		{"calc(1in + 4px)", 100.0, .Dimension, .Px},
		{"calc(100px / 10px)", 10.0, .Number, .Unknown},
		{"calc(1in / 24px)", 4.0, .Number, .Unknown},
		{"calc(10px / 1px * 1deg)", 10.0, .Dimension, .Deg},
		{"calc(50% / 25%)", 2.0, .Number, .Unknown},
		{"calc(2 * (3 + 4))", 14.0, .Number, .Unknown},
		{"min(10px, 2in, 5px)", 5.0, .Dimension, .Px},
		{"max(10px, 1in, 5px)", 96.0, .Dimension, .Px},
		{"clamp(10px, 5px, 20px)", 10.0, .Dimension, .Px},
		{"clamp(20px, 15px, 10px)", 20.0, .Dimension, .Px},
		{"round(nearest, 107px, 16px)", 112.0, .Dimension, .Px},
		{"round(up, 101px, 16px)", 112.0, .Dimension, .Px},
		{"round(down, 107px, 16px)", 96.0, .Dimension, .Px},
		{"round(to-zero, -107px, 16px)", -96.0, .Dimension, .Px},
		{"mod(10px, 3px)", 1.0, .Dimension, .Px},
		{"mod(-10px, 3px)", 2.0, .Dimension, .Px},
		{"rem(-10px, 3px)", -1.0, .Dimension, .Px},
		{"abs(-20px)", 20.0, .Dimension, .Px},
		{"sign(-20px)", -1.0, .Number, .Unknown},
		{"sin(90deg)", 1.0, .Number, .Unknown},
		{"cos(0deg)", 1.0, .Number, .Unknown},
		{"sin(pi / 2)", 1.0, .Number, .Unknown},
		{"pow(2, 3)", 8.0, .Number, .Unknown},
		{"sqrt(81)", 9.0, .Number, .Unknown},
		{"hypot(3px, 4px)", 5.0, .Dimension, .Px},
		{"log(e)", 1.0, .Number, .Unknown},
		{"exp(0)", 1.0, .Number, .Unknown},
		{"progress(600px, 400px, 1200px)", 0.25, .Number, .Unknown},
		{"calc-size(100px, size + 10px)", 110.0, .Dimension, .Px},
	}

	for tc in cases {
		da, dsf, dv := _parse_prop_val(t, tc.css)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		arena.destroy(&da)
		testing.expect(t, ok && expr != nil, tc.css)
		sv, folded := simplify_math_expr(expr)
		testing.expect(t, folded, tc.css)
		testing.expect_value(t, sv.kind, tc.kind)
		testing.expect_value(t, sv.unit, tc.unit)
		testing.expect(t, _approx_eq(sv.value, tc.val, 1e-5), tc.css)
	}

	// Dynamic calc-size(auto, size + 10px): parses cleanly, has .Calc_Size + .Size_Keyword, does not fold.
	{
		da, dsf, dv := _parse_decl_values(t, "h: calc-size(auto, size + 10px);")
		defer arena.destroy(&da)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, ok && expr != nil)
		testing.expect_value(t, expr.kind, Math_Expr_Kind.Calc_Size)
		testing.expect_value(t, expr.ident, "auto")
		testing.expect(t, expr.right != nil && expr.right.kind == .Binary)
		testing.expect_value(t, expr.right.left.kind, Math_Expr_Kind.Size_Keyword)
		_, folded := simplify_math_expr(expr)
		testing.expect(t, !folded)
	}

	// `size` keyword outside calc-size() must be rejected.
	{
		da, dsf, dv := _parse_decl_values(t, "h: calc(size + 10px);")
		defer arena.destroy(&da)
		_, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, !ok)
	}

	// Dynamic var() inside calc() parses cleanly but does not fold.
	{
		da, dsf, dv := _parse_decl_values(t, "w: calc(var(--gap) * 2 + 4px);")
		defer arena.destroy(&da)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, ok && expr != nil)
		_, folded := simplify_math_expr(expr)
		testing.expect(t, !folded)
	}

	// Missing whitespace around `+` must be rejected per CSS Values L4.
	{
		da, dsf, dv := _parse_decl_values(t, "w: calc(10px +20px);")
		defer arena.destroy(&da)
		_, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, !ok)
	}

	// Constants infinity / NaN
	{
		da, dsf, dv := _parse_decl_values(t, "z: calc(infinity);")
		defer arena.destroy(&da)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, ok)
		sv, folded := simplify_math_expr(expr)
		testing.expect(t, folded && math.is_inf(sv.value, 1))
	}
}

// =============================================================================
// 6. Media Queries L4/5 Intervals & Boolean Trees
// =============================================================================

@(test)
test_media_queries_l4_l5 :: proc(t: ^testing.T) {
	css := `
@media screen and (400px <= width < 1000px), not print, (hover) and (prefers-color-scheme: dark), (--sm) {}
`
	a, bag, sf, res := _parse_sheet(t, css)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)
	testing.expect(t, !res.has_errors)

	mr := res.sheet.items[0].(^css_ast.Media_Rule)
	mql, ok := parse_media_query_list(&a, mr.prelude, &sf, &bag)
	testing.expect(t, ok)
	testing.expect_value(t, len(mql.queries), 4)

	// Query 0: screen and (400px <= width < 1000px)
	q0 := mql.queries[0]
	testing.expect_value(t, q0.modifier, Media_Modifier.None)
	testing.expect_value(t, q0.media_type, "screen")
	testing.expect(t, q0.condition != nil && q0.condition.kind == .Feature_Range)
	testing.expect_value(t, q0.condition.range.feature, "width")
	testing.expect(t, q0.condition.range.has_left && q0.condition.range.has_right)
	testing.expect_value(t, q0.condition.range.left_op, Range_Op.Lt_Eq)
	testing.expect_value(t, q0.condition.range.right_op, Range_Op.Lt)
	testing.expect_value(t, len(q0.condition.range.left_value), 1)
	testing.expect_value(t, len(q0.condition.range.right_value), 1)

	// Query 1: not print
	q1 := mql.queries[1]
	testing.expect_value(t, q1.modifier, Media_Modifier.Not)
	testing.expect_value(t, q1.media_type, "print")
	testing.expect(t, q1.condition == nil)

	// Query 2: (hover) and (prefers-color-scheme: dark)
	q2 := mql.queries[2]
	testing.expect(t, q2.condition != nil && q2.condition.kind == .And)
	testing.expect_value(t, len(q2.condition.operands), 2)
	testing.expect_value(t, q2.condition.operands[0].kind, Media_Condition_Kind.Feature_Boolean)
	testing.expect_value(t, q2.condition.operands[0].feature, "hover")
	testing.expect_value(t, q2.condition.operands[1].kind, Media_Condition_Kind.Feature_Plain)
	testing.expect_value(t, q2.condition.operands[1].feature, "prefers-color-scheme")

	// Query 3: (--sm) custom media boolean
	q3 := mql.queries[3]
	testing.expect(t, q3.condition != nil && q3.condition.kind == .Feature_Boolean)
	testing.expect_value(t, q3.condition.feature, "--sm")

	// Invalid mixed direction range (400px < width > 1000px) must fail with DIAG_C_INVALID_MEDIA_QUERY.
	a2, bag2, sf2, res2 := _parse_sheet(t, `@media (400px < width > 1000px) {}`)
	defer arena.destroy(&a2)
	defer diag.bag_destroy(&bag2)
	mr2 := res2.sheet.items[0].(^css_ast.Media_Rule)
	_, ok2 := parse_media_query_list(&a2, mr2.prelude, &sf2, &bag2)
	testing.expect(t, !ok2)
	testing.expect(t, len(bag2.items) >= 1 && bag2.items[0].code == css_syntax.DIAG_C_INVALID_MEDIA_QUERY)
}

@(test)
test_media_queries_edge_cases :: proc(t: ^testing.T) {
	css := `
@media only screen and (min-width: 768px) and (max-width: 1200px) {}
@media not (color) {}
@media (1000px > width >= 400px) {}
@media (aspect-ratio >= 16 / 9) {}
@media ((width >= 400px) or (height >= 400px)) and (hover) {}
@media (width > 100px) and (height > 100px) or (color) {}
@media screen and (color) or (hover) {}
`
	a, bag, sf, res := _parse_sheet(t, css)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.items), 7)

	// 0: only screen and (...) and (...)
	mql0, ok0 := parse_media_query_list(&a, res.sheet.items[0].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok0 && len(mql0.queries) == 1)
	testing.expect_value(t, mql0.queries[0].modifier, Media_Modifier.Only)
	testing.expect_value(t, mql0.queries[0].media_type, "screen")
	testing.expect(t, mql0.queries[0].condition != nil && mql0.queries[0].condition.kind == .And)
	testing.expect_value(t, len(mql0.queries[0].condition.operands), 2)

	// 1: not (color) -> Media_Condition .Not (not media_type modifier!)
	mql1, ok1 := parse_media_query_list(&a, res.sheet.items[1].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok1 && len(mql1.queries) == 1)
	testing.expect_value(t, mql1.queries[0].modifier, Media_Modifier.None)
	testing.expect_value(t, mql1.queries[0].media_type, "")
	testing.expect(t, mql1.queries[0].condition != nil && mql1.queries[0].condition.kind == .Not)
	testing.expect_value(t, mql1.queries[0].condition.inner.feature, "color")

	// 2: descending double-bound interval (1000px > width >= 400px)
	mql2, ok2 := parse_media_query_list(&a, res.sheet.items[2].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok2)
	rng2 := mql2.queries[0].condition.range
	testing.expect(t, rng2.has_left && rng2.has_right)
	testing.expect_value(t, rng2.feature, "width")
	testing.expect_value(t, rng2.left_op, Range_Op.Gt)
	testing.expect_value(t, rng2.right_op, Range_Op.Gt_Eq)

	// 3: multi-token ratio range (aspect-ratio >= 16 / 9)
	mql3, ok3 := parse_media_query_list(&a, res.sheet.items[3].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok3)
	rng3 := mql3.queries[0].condition.range
	testing.expect_value(t, rng3.feature, "aspect-ratio")
	testing.expect_value(t, len(rng3.right_value), 3)
	ratio3, ok_r3 := parse_ratio(rng3.right_value, &sf)
	testing.expect(t, ok_r3 && _approx_eq(ratio3.width, 16.0) && _approx_eq(ratio3.height, 9.0))

	// 4: parenthesized ((a) or (b)) and (c)
	mql4, ok4 := parse_media_query_list(&a, res.sheet.items[4].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok4 && mql4.queries[0].condition.kind == .And)
	testing.expect_value(t, mql4.queries[0].condition.operands[0].kind, Media_Condition_Kind.Or)

	// 5 & 6: invalid mixed and/or and `or` after media type
	_, ok5 := parse_media_query_list(&a, res.sheet.items[5].(^css_ast.Media_Rule).prelude, &sf, &bag)
	testing.expect(t, !ok5)
	_, ok6 := parse_media_query_list(&a, res.sheet.items[6].(^css_ast.Media_Rule).prelude, &sf, &bag)
	testing.expect(t, !ok6)
}

@(test)
test_extended_color_calc_property_container_supports :: proc(t: ^testing.T) {
	// Verify remaining sorted lookup tables.
	for i in 1 ..< len(MATH_FUNC_TABLE) {
		testing.expect(t, MATH_FUNC_TABLE[i - 1].name < MATH_FUNC_TABLE[i].name)
	}
	for i in 1 ..< len(SYNTAX_TYPE_TABLE) {
		testing.expect(t, SYNTAX_TYPE_TABLE[i - 1].name < SYNTAX_TYPE_TABLE[i].name)
	}
	for i in 1 ..< len(TRANSFORM_FUNCTION_TABLE) {
		testing.expect(t, TRANSFORM_FUNCTION_TABLE[i - 1] < TRANSFORM_FUNCTION_TABLE[i])
	}
	for i in 1 ..< len(IMAGE_FUNCTION_TABLE) {
		testing.expect(t, IMAGE_FUNCTION_TABLE[i - 1] < IMAGE_FUNCTION_TABLE[i])
	}

	a: arena.Arena
	a_err := arena.init(&a, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, a_err == nil)
	defer arena.destroy(&a)

	// Relative color() with display-p3 + currentColor + CanvasText + 4-digit hex #f0a8
	{
		da, dsf, dv := _parse_prop_val(t, "#f0a8")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Hex && c.has_alpha)
		testing.expect_value(t, c.rgba, [4]u8{0xff, 0x00, 0xaa, 0x88})
	}
	{
		da, dsf, dv := _parse_prop_val(t, "color(from #ff0000 display-p3 r g calc(b * 0.5) / 80%)")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Relative && c.space == .Display_P3 && c.relative != nil)
		testing.expect_value(t, c.relative.origin.kind, Css_Color_Kind.Hex)
		testing.expect_value(t, c.relative.c3.kind, Color_Channel_Kind.Calc)
	}
	{
		da, dsf, dv := _parse_prop_val(t, "rgb(from currentColor r g b / 0.4)")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Relative && c.relative.origin.kind == .Current_Color)
	}
	{
		da, dsf, dv := _parse_prop_val(t, "hsl(from CanvasText h s l / none)")
		defer arena.destroy(&da)
		c, ok := parse_color(&a, dv, &dsf)
		testing.expect(t, ok && c.kind == .Relative && c.relative.origin.kind == .System && c.relative.alpha.kind == .None)
	}

	// Extended calc folding: inverse trig, log base, clamp none, relative unit folding, time/angle cancellation, unary neg.
	ext_calc := [?]struct {
		css:  string,
		val:  f64,
		kind: Simplified_Value_Kind,
		unit: css_syntax.Unit_Kind,
	}{
		{"atan2(10px, 10px)", 45.0, .Dimension, .Deg},
		{"asin(1)", 90.0, .Dimension, .Deg},
		{"acos(0)", 90.0, .Dimension, .Deg},
		{"atan(1)", 45.0, .Dimension, .Deg},
		{"log(8, 2)", 3.0, .Number, .Unknown},
		{"clamp(none, 150px, 100px)", 100.0, .Dimension, .Px},
		{"calc(10em + 5em)", 15.0, .Dimension, .Em},
		{"calc(10em / 2em)", 5.0, .Number, .Unknown},
		{"calc(1s / 250ms)", 4.0, .Number, .Unknown},
		{"calc(180deg / 0.25turn)", 2.0, .Number, .Unknown},
		{"round(1.5)", 2.0, .Number, .Unknown},
		{"calc(-(10px + 5px))", -15.0, .Dimension, .Px},
	}
	for tc in ext_calc {
		da, dsf, dv := _parse_prop_val(t, tc.css)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		arena.destroy(&da)
		testing.expect(t, ok, tc.css)
		sv, folded := simplify_math_expr(expr)
		testing.expect(t, folded, tc.css)
		testing.expect_value(t, sv.kind, tc.kind)
		testing.expect_value(t, sv.unit, tc.unit)
		testing.expect(t, _approx_eq(sv.value, tc.val, 1e-5), tc.css)
	}

	// Typed arithmetic with incompatible units `calc(10em / 1px * 1deg)`: parses, does not statically fold.
	{
		da, dsf, dv := _parse_prop_val(t, "calc(10em / 1px * 1deg)")
		defer arena.destroy(&da)
		expr, ok := parse_math_expr(&a, dv[0], &dsf)
		testing.expect(t, ok && expr != nil)
		_, folded := simplify_math_expr(expr)
		testing.expect(t, !folded)
	}

	// Remaining @property syntax types: <integer>, <angle>, <time>, <resolution>, <url>, <image>, <string>, <transform-list>, case-sensitive ident.
	{
		syn_int, _ := parse_property_syntax(&a, `"<integer>"`)
		da, dsf, dv := _parse_prop_val(t, "42")
		testing.expect(t, validate_property_value(syn_int, dv, &dsf))
		arena.destroy(&da)
		da2, dsf2, dv2 := _parse_prop_val(t, "4.2")
		testing.expect(t, !validate_property_value(syn_int, dv2, &dsf2))
		arena.destroy(&da2)
	}
	{
		syn_tl, ok_tl := parse_property_syntax(&a, `"<transform-list>"`)
		testing.expect(t, ok_tl)
		da, dsf, dv := _parse_prop_val(t, "translateX(10px) rotate(45deg) scale(2)")
		testing.expect(t, validate_property_value(syn_tl, dv, &dsf))
		arena.destroy(&da)
	}
	{
		syn_img, _ := parse_property_syntax(&a, `"<image>"`)
		da, dsf, dv := _parse_prop_val(t, "linear-gradient(red, blue)")
		testing.expect(t, validate_property_value(syn_img, dv, &dsf))
		arena.destroy(&da)
	}
	{
		syn_lit, _ := parse_property_syntax(&a, `"auto"`)
		da, dsf, dv := _parse_prop_val(t, "Auto")
		testing.expect(t, !validate_property_value(syn_lit, dv, &dsf))
		arena.destroy(&da)
	}

	// Double-bound style range + parse_container_query_values + string font-format in @supports.
	{
		sa, sbag, ssf, sres := _parse_sheet(t, `
@container style(10px <= --gap <= 20px) {}
@supports font-format("woff2") or at-rule(@unknown-future) {}
`)
		defer arena.destroy(&sa)
		defer diag.bag_destroy(&sbag)
		testing.expect(t, !sres.has_errors)

		cq, ok_cq := parse_container_rule(&a, sres.sheet.items[0].(^css_ast.Container_Rule), &ssf)
		testing.expect(t, ok_cq && cq.root != nil && cq.root.kind == .Style_Range)
		testing.expect_value(t, cq.root.range.feature, "--gap")
		testing.expect(t, cq.root.range.has_left && cq.root.range.has_right)
		testing.expect_value(t, cq.root.range.left_op, Range_Op.Lt_Eq)
		testing.expect_value(t, cq.root.range.right_op, Range_Op.Lt_Eq)

		sq, ok_sq := parse_supports_rule(&a, sres.sheet.items[1].(^css_ast.Supports_Rule), &ssf)
		testing.expect(t, ok_sq && sq != nil && sq.kind == .Or && len(sq.operands) == 2)
		testing.expect_value(t, sq.operands[0].kind, Supports_Query_Kind.Font_Format)
		testing.expect_value(t, sq.operands[0].feature_name, "woff2")
		testing.expect_value(t, sq.operands[1].kind, Supports_Query_Kind.At_Rule)
		testing.expect_value(t, sq.operands[1].feature_name, "unknown-future")
		testing.expect_value(t, sq.operands[1].at_rule_kind, css_syntax.At_Rule_Kind.Unknown)
	}

	// Direct parse_container_query_values on raw Component_Values.
	{
		da, dsf, dv := _parse_prop_val(t, "sidebar (inline-size >= 300px)")
		defer arena.destroy(&da)
		cq, ok := parse_container_query_values(&a, dv, &dsf)
		testing.expect(t, ok && cq.name == "sidebar" && cq.has_query && cq.root.kind == .Size_Range)
	}
}

// =============================================================================
// 7. Container Queries L3 (2025/2026)
// =============================================================================

@(test)
test_container_queries_modern :: proc(t: ^testing.T) {
	css := `
@container sidebar {}
@container card (300px <= inline-size < 600px) {}
@container style(--theme: dark) and style(--gap > 1em) {}
@container scroll-state(stuck: top) and scroll-state(scrolled: bottom) {}
@container anchored(fallback: flip-block) {}
`
	a, bag, sf, res := _parse_sheet(t, css)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.items), 5)

	// 0: Name-only `@container sidebar {}`
	cq0, ok0 := parse_container_rule(&a, res.sheet.items[0].(^css_ast.Container_Rule), &sf, &bag)
	testing.expect(t, ok0)
	testing.expect_value(t, cq0.name, "sidebar")
	testing.expect(t, !cq0.has_query && cq0.root == nil)

	// 1: Size interval range `@container card (300px <= inline-size < 600px)`
	cq1, ok1 := parse_container_rule(&a, res.sheet.items[1].(^css_ast.Container_Rule), &sf, &bag)
	testing.expect(t, ok1)
	testing.expect_value(t, cq1.name, "card")
	testing.expect(t, cq1.has_query && cq1.root != nil && cq1.root.kind == .Size_Range)
	testing.expect_value(t, cq1.root.range.feature, "inline-size")
	testing.expect_value(t, cq1.root.range.left_op, Range_Op.Lt_Eq)
	testing.expect_value(t, cq1.root.range.right_op, Range_Op.Lt)

	// 2: style(--theme: dark) and style(--gap > 1em)
	cq2, ok2 := parse_container_rule(&a, res.sheet.items[2].(^css_ast.Container_Rule), &sf, &bag)
	testing.expect(t, ok2 && cq2.root != nil && cq2.root.kind == .And)
	testing.expect_value(t, len(cq2.root.operands), 2)
	testing.expect_value(t, cq2.root.operands[0].kind, Container_Query_Kind.Style_Decl)
	testing.expect_value(t, cq2.root.operands[0].feature, "--theme")
	testing.expect_value(t, cq2.root.operands[1].kind, Container_Query_Kind.Style_Range)
	testing.expect_value(t, cq2.root.operands[1].range.feature, "--gap")
	testing.expect_value(t, cq2.root.operands[1].range.right_op, Range_Op.Gt)

	// 3: scroll-state(stuck: top) and scroll-state(scrolled: bottom)
	cq3, ok3 := parse_container_rule(&a, res.sheet.items[3].(^css_ast.Container_Rule), &sf, &bag)
	testing.expect(t, ok3 && cq3.root != nil && cq3.root.kind == .And)
	testing.expect_value(t, cq3.root.operands[0].kind, Container_Query_Kind.Scroll_State)
	testing.expect_value(t, cq3.root.operands[0].scroll_state_feature, Scroll_State_Feature.Stuck)
	testing.expect_value(t, cq3.root.operands[1].scroll_state_feature, Scroll_State_Feature.Scrolled)

	// 4: anchored(fallback: flip-block)
	cq4, ok4 := parse_container_rule(&a, res.sheet.items[4].(^css_ast.Container_Rule), &sf, &bag)
	testing.expect(t, ok4 && cq4.root != nil && cq4.root.kind == .Anchored)
	testing.expect_value(t, cq4.root.anchored_feature, Anchored_Feature.Fallback)
	testing.expect_value(t, len(cq4.root.values), 1)
}

// =============================================================================
// 8. @supports Analyzer & Static Evaluator
// =============================================================================

@(test)
test_supports_modern_and_evaluator :: proc(t: ^testing.T) {
	css := `
@supports at-rule(@starting-style) and named-feature(anchor-position-follows-transforms) and (display: grid) and selector(:has(> img)) and font-tech(color-COLRv1) and font-format(woff2) {}
@supports not (display: subgrid-fake) {}
`
	a, bag, sf, res := _parse_sheet(t, css)
	defer arena.destroy(&a)
	defer diag.bag_destroy(&bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, len(res.sheet.items), 2)

	sq0, ok0 := parse_supports_rule(&a, res.sheet.items[0].(^css_ast.Supports_Rule), &sf, &bag)
	testing.expect(t, ok0 && sq0 != nil && sq0.kind == .And)
	testing.expect_value(t, len(sq0.operands), 6)

	testing.expect_value(t, sq0.operands[0].kind, Supports_Query_Kind.At_Rule)
	testing.expect_value(t, sq0.operands[0].feature_name, "starting-style")
	testing.expect_value(t, sq0.operands[0].at_rule_kind, css_syntax.At_Rule_Kind.Starting_Style)

	testing.expect_value(t, sq0.operands[1].kind, Supports_Query_Kind.Named_Feature)
	testing.expect_value(t, sq0.operands[1].feature_name, "anchor-position-follows-transforms")

	testing.expect_value(t, sq0.operands[2].kind, Supports_Query_Kind.Declaration)
	testing.expect_value(t, sq0.operands[2].property, "display")

	testing.expect_value(t, sq0.operands[3].kind, Supports_Query_Kind.Selector)
	testing.expect(t, sq0.operands[3].selector != nil)

	testing.expect_value(t, sq0.operands[4].kind, Supports_Query_Kind.Font_Tech)
	testing.expect_value(t, sq0.operands[4].feature_name, "color-COLRv1")

	testing.expect_value(t, sq0.operands[5].kind, Supports_Query_Kind.Font_Format)
	testing.expect_value(t, sq0.operands[5].feature_name, "woff2")

	// Static evaluation with caller-supplied callbacks.
	eval := Supports_Evaluator{
		declaration = proc(_: rawptr, prop: string, _: []css_ast.Component_Value) -> bool {
			return prop == "display"
		},
		selector = proc(_: rawptr, sel: ^css_ast.Complex_Selector) -> bool {
			return sel != nil
		},
		font_tech = proc(_: rawptr, tech: string) -> bool {
			return tech == "color-COLRv1"
		},
		font_format = proc(_: rawptr, fmt: string) -> bool {
			return fmt == "woff2"
		},
		at_rule = proc(_: rawptr, _: string, kind: css_syntax.At_Rule_Kind) -> bool {
			return kind == .Starting_Style
		},
		named_feature = proc(_: rawptr, name: string) -> bool {
			return name == "anchor-position-follows-transforms"
		},
	}
	testing.expect(t, evaluate_supports(sq0, eval))

	// Flipping one feature callback to false causes the AND query to evaluate false.
	eval_partial := eval
	eval_partial.named_feature = proc(_: rawptr, _: string) -> bool { return false }
	testing.expect(t, !evaluate_supports(sq0, eval_partial))

	// Negated query `@supports not (display: subgrid-fake)`
	sq1, ok1 := parse_supports_rule(&a, res.sheet.items[1].(^css_ast.Supports_Rule), &sf, &bag)
	testing.expect(t, ok1 && sq1 != nil && sq1.kind == .Not)
	eval_no_decl := Supports_Evaluator{
		declaration = proc(_: rawptr, _: string, _: []css_ast.Component_Value) -> bool { return false },
	}
	testing.expect(t, evaluate_supports(sq1, eval_no_decl))
}

// =============================================================================
// 9. Zero Implicit `context.allocator` Verification (`runtime.panic_allocator`)
// =============================================================================

@(test)
test_zero_implicit_context_allocator :: proc(t: ^testing.T) {
	css := `
.box {
	width: calc(100px / 10px + 5);
	color: color-mix(in oklch longer hue, oklch(from var(--c) l c h / 50%) 40%, light-dark(#111, #eee));
	margin: 16px;
	aspect-ratio: 16 / 9;
	--nth: 2n + 1;
}
@media screen and (400px <= width < 1000px) {}
@container card (300px <= inline-size < 600px) and style(--gap > 1em) and scroll-state(stuck: top) and anchored(fallback: flip-block) {}
@supports at-rule(@starting-style) and named-feature(anchor-position-follows-transforms) {}
`
	parse_arena, parse_bag, sf, res := _parse_sheet(t, css)
	defer arena.destroy(&parse_arena)
	defer diag.bag_destroy(&parse_bag)
	testing.expect(t, !res.has_errors)

	val_arena: arena.Arena
	va_err := arena.init(&val_arena, arena.Arena_Options{mode = .Growing_VM})
	testing.expect(t, va_err == nil)
	defer arena.destroy(&val_arena)

	// Strictly forbid ANY implicit context.allocator usage during all L4 value parsers!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer { context.allocator = prev_alloc }

	sr := res.sheet.items[0].(^css_ast.Style_Rule)
	d_calc := sr.items[0].(^css_ast.Declaration)
	d_color := sr.items[1].(^css_ast.Declaration)
	d_len := sr.items[2].(^css_ast.Declaration)
	d_ratio := sr.items[3].(^css_ast.Declaration)
	d_nth := sr.items[4].(^css_ast.Declaration)

	expr, ok_calc := parse_math_expr(&val_arena, d_calc.values[0], &sf)
	testing.expect(t, ok_calc)
	sv, ok_fold := simplify_math_expr(expr)
	testing.expect(t, ok_fold && _approx_eq(sv.value, 15.0))

	col, ok_col := parse_color(&val_arena, d_color.values, &sf)
	testing.expect(t, ok_col && col.kind == .Color_Mix)

	l, ok_l := parse_length(d_len.values[0], &sf)
	testing.expect(t, ok_l && l.value == 16.0)

	r, ok_r := parse_ratio(d_ratio.values, &sf)
	testing.expect(t, ok_r && r.width == 16.0 && r.height == 9.0)

	ab, ok_ab := parse_an_plus_b_values(d_nth.values, &sf)
	testing.expect(t, ok_ab && ab.a == 2 && ab.b == 1)

	syn, ok_syn := parse_property_syntax(&val_arena, `"<length> | <color>"`)
	testing.expect(t, ok_syn)
	testing.expect(t, validate_property_value(syn, d_len.values, &sf))

	mql, ok_mq := parse_media_query_list(&val_arena, res.sheet.items[1].(^css_ast.Media_Rule).prelude, &sf)
	testing.expect(t, ok_mq && len(mql.queries) == 1)

	cq, ok_cq := parse_container_rule(&val_arena, res.sheet.items[2].(^css_ast.Container_Rule), &sf)
	testing.expect(t, ok_cq && cq.name == "card")

	sq, ok_sq := parse_supports_rule(&val_arena, res.sheet.items[3].(^css_ast.Supports_Rule), &sf)
	testing.expect(t, ok_sq && sq != nil)
}

@(test)
test_redteam_iterative_supports_and_container_chains :: proc(t: ^testing.T) {
	// 5,000-term flat `@supports (a:1) and ...` must lower & evaluate iteratively with zero stack overflow.
	{
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, 80000, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "@supports (a: 1)")
		for _ in 1 ..< 5000 {
			strings.write_string(&sb, " and (a: 1)")
		}
		strings.write_string(&sb, " {}")

		a, bag, sf, res := _parse_sheet(t, strings.to_string(sb))
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors, "5000-term @supports should parse cleanly")
		testing.expect(t, res.sheet != nil && len(res.sheet.items) == 1)

		sr, ok_sr := res.sheet.items[0].(^css_ast.Supports_Rule)
		testing.expect(t, ok_sr && sr != nil)
		sq, ok_sq := parse_supports_rule(&a, sr, &sf, &bag)
		testing.expect(t, ok_sq && sq != nil, "5000-term @supports lowering must succeed")
		if sq != nil {
			testing.expect_value(t, sq.kind, Supports_Query_Kind.And)
			testing.expect_value(t, len(sq.operands), 5000)
			eval := Supports_Evaluator{
				declaration = proc(_: rawptr, prop: string, _: []css_ast.Component_Value) -> bool {
					return prop == "a"
				},
			}
			testing.expect(t, evaluate_supports(sq, eval), "evaluate_supports on 5000-term chain must return true")
		}
	}

	// Verify MAX_EVAL_DEPTH guard on deeply nested Supports_Query (.Not chain > 512).
	{
		a: arena.Arena
		testing.expect(t, arena.init(&a, {mode = .Growing_VM}) == nil)
		defer arena.destroy(&a)

		leaf, err := arena.alloc_clone(&a, Supports_Query{kind = .Declaration, property = "a"})
		testing.expect(t, err == nil)
		cur := leaf
		for _ in 0 ..< 600 {
			nxt, n_err := arena.alloc_clone(&a, Supports_Query{kind = .Not, inner = cur})
			testing.expect(t, n_err == nil)
			cur = nxt
		}
		eval := Supports_Evaluator{
			declaration = proc(_: rawptr, _: string, _: []css_ast.Component_Value) -> bool { return true },
		}
		// Must not stack overflow and must terminate cleanly at MAX_EVAL_DEPTH.
		_ = evaluate_supports(cur, eval)
	}

	// 5,000-term flat `@container (width > 1px) and ...` must lower iteratively with zero stack overflow.
	{
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, 110000, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "@container (width > 1px)")
		for _ in 1 ..< 5000 {
			strings.write_string(&sb, " and (width > 1px)")
		}
		strings.write_string(&sb, " {}")

		a, bag, sf, res := _parse_sheet(t, strings.to_string(sb))
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors, "5000-term @container should parse cleanly")
		testing.expect(t, res.sheet != nil && len(res.sheet.items) == 1)

		cr, ok_cr := res.sheet.items[0].(^css_ast.Container_Rule)
		testing.expect(t, ok_cr && cr != nil)
		cq, ok_cq := parse_container_rule(&a, cr, &sf, &bag)
		testing.expect(t, ok_cq && cq.root != nil, "5000-term @container lowering must succeed")
		if cq.root != nil {
			testing.expect_value(t, cq.root.kind, Container_Query_Kind.And)
			testing.expect_value(t, len(cq.root.operands), 5000)
		}
	}
}

@(test)
test_redteam_calc_unary_chain_and_math_correctness :: proc(t: ^testing.T) {
	// 5,000 repeated unary `-` signs: must parse & fold iteratively without stack overflow.
	{
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, 12000, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "calc(")
		for _ in 0 ..< 5000 {
			strings.write_string(&sb, "- ")
		}
		strings.write_string(&sb, "1px)")

		a, sf, vals := _parse_prop_val(t, strings.to_string(sb))
		defer arena.destroy(&a)
		testing.expect_value(t, len(vals), 1)
		expr, ok := parse_math_expr(&a, vals[0], &sf)
		testing.expect(t, ok && expr != nil, "5000 unary signs must parse cleanly")
		sv, ok_s := simplify_math_expr(expr)
		testing.expect(t, ok_s && sv.kind == .Dimension && sv.unit == .Px && _approx_eq(sv.value, 1.0), "5000 unary minuses should fold to +1px")
	}

	// Odd count (5001) unary `-` signs folds to -1px.
	{
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, 12000, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "calc(")
		for _ in 0 ..< 5001 {
			strings.write_string(&sb, "- ")
		}
		strings.write_string(&sb, "1px)")

		a, sf, vals := _parse_prop_val(t, strings.to_string(sb))
		defer arena.destroy(&a)
		expr, ok := parse_math_expr(&a, vals[0], &sf)
		testing.expect(t, ok && expr != nil, "5001 unary signs must parse cleanly")
		sv, ok_s := simplify_math_expr(expr)
		testing.expect(t, ok_s && sv.kind == .Dimension && sv.unit == .Px && _approx_eq(sv.value, -1.0), "5001 unary minuses should fold to -1px")
	}

	// progress(1in, 0in, 192px) == 0.5 (single common canonical unit alignment).
	{
		a, sf, vals := _parse_prop_val(t, "progress(1in, 0in, 192px)")
		defer arena.destroy(&a)
		expr, ok := parse_math_expr(&a, vals[0], &sf)
		testing.expect(t, ok)
		sv, ok_s := simplify_math_expr(expr)
		testing.expect(t, ok_s && sv.kind == .Number && _approx_eq(sv.value, 0.5), "progress(1in, 0in, 192px) must equal 0.5")
	}

	// hypot(0in, 1in, 96px) ≈ 135.764502px (rescaling when arg 0 is 0in + overflow-safe math.hypot).
	{
		a, sf, vals := _parse_prop_val(t, "hypot(0in, 1in, 96px)")
		defer arena.destroy(&a)
		expr, ok := parse_math_expr(&a, vals[0], &sf)
		testing.expect(t, ok)
		sv, ok_s := simplify_math_expr(expr)
		want := math.hypot(96.0, 96.0)
		testing.expect(t, ok_s && sv.kind == .Dimension && sv.unit == .Px && _approx_eq(sv.value, want, 1e-4), "hypot(0in, 1in, 96px) must equal sqrt(96^2 + 96^2)px")
	}

	// min/max/clamp NaN propagation per CSS Values L4 §10.5.
	{
		for raw in ([?]string{
			"min(1px, calc(NaN * 1px))",
			"min(calc(NaN * 1px), 1px)",
			"max(1px, calc(NaN * 1px))",
			"clamp(0px, calc(NaN * 1px), 10px)",
			"clamp(calc(NaN * 1px), 5px, 10px)",
			"clamp(0px, 5px, calc(NaN * 1px))",
		}) {
			a, sf, vals := _parse_prop_val(t, raw)
			expr, ok := parse_math_expr(&a, vals[0], &sf)
			testing.expectf(t, ok, "expected '%s' to parse", raw)
			sv, ok_s := simplify_math_expr(expr)
			testing.expectf(t, ok_s && math.is_nan(sv.value), "expected '%s' to propagate NaN", raw)
			arena.destroy(&a)
		}
	}
}

@(test)
test_redteam_container_color_and_property_syntax :: proc(t: ^testing.T) {
	// `@container (calc(100px) <= width)` must parse cleanly via both parse_container_rule and parse_container_query_values.
	{
		a, bag, sf, res := _parse_sheet(t, "@container (calc(100px) <= width) {}")
		defer arena.destroy(&a)
		defer diag.bag_destroy(&bag)
		testing.expect(t, !res.has_errors)
		cr := res.sheet.items[0].(^css_ast.Container_Rule)
		cq, ok_cq := parse_container_rule(&a, cr, &sf, &bag)
		testing.expect(t, ok_cq && cq.root != nil && cq.root.kind == .Size_Range && cq.root.feature == "width")

		// Also test direct value-level parser `parse_container_query_values`.
		a2, sf2, vals2 := _parse_prop_val(t, "(calc(100px) <= width)")
		defer arena.destroy(&a2)
		cq2, ok_cq2 := parse_container_query_values(&a2, vals2, &sf2)
		testing.expect(t, ok_cq2 && cq2.root != nil && cq2.root.kind == .Size_Range && cq2.root.feature == "width")
	}

	// `alpha(from red / r)` rejected; `alpha(from red / alpha)` accepted.
	{
		a_bad, sf_bad, vals_bad := _parse_prop_val(t, "alpha(from red / r)")
		defer arena.destroy(&a_bad)
		_, ok_bad := parse_color(&a_bad, vals_bad, &sf_bad)
		testing.expect(t, !ok_bad, "alpha(from red / r) must reject RGB channel keyword 'r'")

		a_ok, sf_ok, vals_ok := _parse_prop_val(t, "alpha(from red / alpha)")
		defer arena.destroy(&a_ok)
		col_ok, ok_good := parse_color(&a_ok, vals_ok, &sf_ok)
		testing.expect(t, ok_good && col_ok.kind == .Relative, "alpha(from red / alpha) must be accepted")
	}

	// `color-mix()` rejects zero-sum `0% + 0%` and accepts `calc(...)` stop percentages.
	{
		a_zero, sf_zero, vals_zero := _parse_prop_val(t, "color-mix(in srgb, red 0%, blue 0%)")
		defer arena.destroy(&a_zero)
		_, ok_zero := parse_color(&a_zero, vals_zero, &sf_zero)
		testing.expect(t, !ok_zero, "color-mix(in srgb, red 0%, blue 0%) must be rejected")

		a_calc, sf_calc, vals_calc := _parse_prop_val(t, "color-mix(in srgb, red calc(25% + 25%), blue)")
		defer arena.destroy(&a_calc)
		col_calc, ok_calc := parse_color(&a_calc, vals_calc, &sf_calc)
		testing.expect(t, ok_calc && col_calc.kind == .Color_Mix && col_calc.mix != nil)
		if col_calc.mix != nil && len(col_calc.mix.stops) == 2 {
			testing.expect(t, col_calc.mix.stops[0].has_percentage && _approx_eq(col_calc.mix.stops[0].percentage, 50.0))
		}
	}

	// `calc(red)` rejected for `<length>`; `calc(10px + 20px)` accepted; `calc(10deg)` rejected for `<length>`.
	{
		a, sf, vals_bad := _parse_prop_val(t, "calc(red)")
		defer arena.destroy(&a)
		syn_len, ok_syn := parse_property_syntax(&a, `"<length>"`)
		testing.expect(t, ok_syn)
		testing.expect(t, !validate_property_value(syn_len, vals_bad, &sf), "calc(red) must be rejected for <length>")

		a2, sf2, vals_good := _parse_prop_val(t, "calc(10px + 20px)")
		defer arena.destroy(&a2)
		testing.expect(t, validate_property_value(syn_len, vals_good, &sf2), "calc(10px + 20px) must be accepted for <length>")

		a3, sf3, vals_deg := _parse_prop_val(t, "calc(10deg)")
		defer arena.destroy(&a3)
		testing.expect(t, !validate_property_value(syn_len, vals_deg, &sf3), "calc(10deg) must be rejected for <length>")
	}

	// `'"*"'` (single-quoted string containing double-quoted star) must NOT double-strip into universal `*`.
	{
		a, sf, vals := _parse_prop_val(t, `'"*"'`)
		defer arena.destroy(&a)
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None)
		defer diag.bag_destroy(&bag)
		_, ok := parse_css_type_values(&a, vals, &sf, &bag)
		testing.expect(t, !ok, "'\"*\"' must be rejected and not double-stripped to universal *")
		testing.expect(t, len(bag.items) >= 1 && bag.items[0].source_id == sf.id, "diagnostic must carry source_id from sf")
	}
}

@(test)
test_css_values_tight_arena_oom_sweep :: proc(t: ^testing.T) {
	// Parse rich CSS declarations & rules into a generous arena so component values stay alive.
	src := `
		.a {
			width: calc(10px + 20px * (3 + 4) - min(100%, 50vw, clamp(1rem, 2vw + 1px, 10rem)));
			color: color-mix(in oklch, oklch(0.7 0.2 120 / 80%) 40%, rgb(from rebeccapurple r g b / 0.5));
		}
		@media screen and (min-width: 600px) and (max-width: 1200px) and (hover: hover) { .a { color: red; } }
		@container sidebar (width >= 400px) and style(--theme: dark) { .a { color: blue; } }
		@supports (display: grid) and (not (color: oklch(0.5 0.1 100))) { .a { display: grid; } }
	`
	src_arena, src_bag, sf, sheet_res := _parse_sheet(t, src)
	defer arena.destroy(&src_arena)
	defer diag.bag_destroy(&src_bag)
	testing.expect(t, !sheet_res.has_errors && sheet_res.sheet != nil)

	// Extract parsed Component_Values for math, color, media, container, supports.
	style_rule := sheet_res.sheet.items[0].(^css_ast.Style_Rule)
	math_vals := style_rule.items[0].(^css_ast.Declaration).values
	color_vals := style_rule.items[1].(^css_ast.Declaration).values
	media_rule := sheet_res.sheet.items[1].(^css_ast.Media_Rule)
	container_rule := sheet_res.sheet.items[2].(^css_ast.Container_Rule)
	supports_rule := sheet_res.sheet.items[3].(^css_ast.Supports_Rule)

	// Build a long property syntax definition to force arena exhaustion at small Static_VM sizes.
	sb := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '"')
	for i in 0 ..< 256 {
		if i > 0 {
			strings.write_string(&sb, " | ")
		}
		strings.write_string(&sb, "<length>")
	}
	strings.write_byte(&sb, '"')
	big_syntax := strings.to_string(sb)

	// Sweep Static_VM tight arenas (4..32 KiB) under panic_allocator() to guarantee zero crashes/leaks/implicit allocs.
	arena_sizes := [4]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		16 * mem.Kilobyte,
		32 * mem.Kilobyte,
	}

	for sz in arena_sizes {
		fixed: arena.Arena
		testing.expect(t, arena.init(&fixed, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = sz,
			commit_size  = sz,
		}) == nil)
		defer arena.destroy(&fixed)

		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None)
		defer diag.bag_destroy(&bag)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()

		// Exhaust the tight arena repeatedly across all value parsers.
		for _ in 0 ..< 128 {
			_, _ = parse_math_expr(&fixed, math_vals[0], &sf, &bag)
			_, _ = parse_color(&fixed, color_vals, &sf, &bag)
			_, _ = parse_media_query_list(&fixed, media_rule.prelude, &sf, &bag)
			_, _ = parse_container_rule(&fixed, container_rule, &sf, &bag)
			_, _ = parse_supports_rule(&fixed, supports_rule, &sf, &bag)
			syn, syn_ok := parse_property_syntax(&fixed, big_syntax)
			if syn_ok {
				// Also exercises stack-backed mem.Arena math validation with zero syscalls!
				_ = validate_property_value(syn, math_vals, &sf)
			}
		}

		context.allocator = prev_alloc
		testing.expectf(t, fixed.temp_count == 0, "Static_VM(%d) leaked arena temp scope", sz)
	}
}
