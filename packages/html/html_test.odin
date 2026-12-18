package mimir_html

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import js_semantic "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

@(test)
test_diag_code_partition_and_ast_headers :: proc(t: ^testing.T) {
	testing.expect(t, !is_html_diag_code(diag.Diag_Code(7699)))
	testing.expect(t, is_html_diag_code(HTML_DIAG_CODE_MIN))
	testing.expect(t, is_html_diag_code(DIAG_M_HTML_UNCLOSED_ELEMENT))
	testing.expect(t, is_html_diag_code(HTML_DIAG_CODE_MAX))
	testing.expect(t, !is_html_diag_code(diag.Diag_Code(7850)))

	// Verify O(1) Raw_Ptr_Union header extraction matches exhaustive switch for every Node variant + nils.
	doc := Document{header = Node_Header{span = sp.from_bounds(0, 10), id = 0, kind = .Document}}
	dt := Doctype{header = Node_Header{span = sp.from_bounds(0, 15), id = 1, kind = .Doctype, flags = {.Quirks}}}
	el := Element{header = Node_Header{span = sp.from_bounds(15, 26), id = 2, kind = .Element}}
	tx := Text{header = Node_Header{span = sp.from_bounds(20, 22), id = 3, kind = .Text}}
	cm := Comment{header = Node_Header{span = sp.from_bounds(26, 35), id = 4, kind = .Comment}}
	cd := Cdata{header = Node_Header{span = sp.from_bounds(35, 50), id = 5, kind = .Cdata}}
	pi := Processing_Instruction{header = Node_Header{span = sp.from_bounds(50, 60), id = 6, kind = .Processing_Instruction}}
	bg := Bogus{header = Node_Header{span = sp.from_bounds(60, 66), id = 7, kind = .Bogus}}
	ip := Interpolation{header = Node_Header{span = sp.from_bounds(66, 72), id = 8, kind = .Interpolation}}
	db := Directive_Block{header = Node_Header{span = sp.from_bounds(72, 90), id = 9, kind = .Directive_Block}}

	nodes := [?]Node{
		nil,
		(^Element)(nil),
		&doc,
		&dt,
		&el,
		&tx,
		&cm,
		&cd,
		&pi,
		&bg,
		&ip,
		&db,
	}

	for n in nodes {
		testing.expect_value(t, node_header(n), _node_header_safe(n))
	}

	testing.expect_value(t, node_kind(nil), Node_Kind.Invalid)
	testing.expect_value(t, node_id(nil), NODE_ID_NONE)
	testing.expect_value(t, node_span(nil), sp.SPAN_NONE)
	testing.expect_value(t, node_kind((^Element)(nil)), Node_Kind.Invalid)
	testing.expect_value(t, node_kind(&dt), Node_Kind.Doctype)
	testing.expect_value(t, node_flags(&dt), Node_Flags{.Quirks})
	testing.expect_value(t, node_id(&db), Node_Id(9))
}

@(test)
test_simd_scanners_and_zero_copy_lowercase :: proc(t: ^testing.T) {
	// Text stop across short (<16B), exact 16B, and >32B unaligned runs.
	s1 := "0123456789abcdef0123456789abcdef<tag>"
	testing.expect_value(t, simd_find_text_stop(s1, 0, len(s1)), 32)
	testing.expect_value(t, simd_find_text_stop(s1, 3, len(s1)), 32)
	testing.expect_value(t, simd_find_text_stop("no stops here at all!!!", 0, 23), 23)

	s2 := "abcdefghijklmnop&amp;qrstuvwxyz"
	testing.expect_value(t, simd_find_text_stop(s2, 0, len(s2)), 16)

	s3 := "01234567890123456789\"end"
	testing.expect_value(t, simd_find_attr_double_stop(s3, 0, len(s3)), 20)

	s4 := "01234567890123456789'end"
	testing.expect_value(t, simd_find_attr_single_stop(s4, 0, len(s4)), 20)

	s5 := "01234567890123456789-->"
	testing.expect_value(t, simd_find_comment_dash(s5, 0, len(s5)), 20)

	s6 := "01234567890123456789</style>"
	testing.expect_value(t, simd_find_rawtext_lt(s6, 0, len(s6)), 20)

	ws := "   \t\n\f\r          \t\nhello"
	testing.expect_value(t, simd_skip_html_ws(ws, 0, len(ws)), 19)

	up := "already_lower_0123456789_Z_tail"
	testing.expect_value(t, simd_find_uppercase(up, 0, len(up)), 25)
	testing.expect_value(t, simd_find_uppercase("all-lowercase-tag-name-0123456789", 0, 33), 33)

	// Verify zero-copy pointer identity for lowercase tags & attributes vs allocated uppercase.
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}), nil)
	defer arena.destroy(&ar)

	src := `<article data-testid="card" CLASS="Hero">plain text</article>`
	res := parse_string(&ar, src)
	testing.expect(t, !res.has_errors && res.doc != nil)
	el := res.doc.children[0].(^Element)
	testing.expect_value(t, el.tag_name, "article")
	testing.expect_value(t, el.lower_tag_name, "article")
	testing.expect(t, raw_data(el.tag_name) == raw_data(el.lower_tag_name))

	testing.expect_value(t, el.attrs[0].name, "data-testid")
	testing.expect(t, raw_data(el.attrs[0].name) == raw_data(el.attrs[0].lower_name))
	testing.expect(t, raw_data(el.attrs[0].raw_value) == raw_data(el.attrs[0].value))

	testing.expect_value(t, el.attrs[1].name, "CLASS")
	testing.expect_value(t, el.attrs[1].lower_name, "class")
	testing.expect(t, raw_data(el.attrs[1].name) != raw_data(el.attrs[1].lower_name))
}

@(test)
test_entities_whatwg_edge_cases :: proc(t: ^testing.T) {
	// Longest-prefix named entities & semicolon vs attribute rules.
	r1 := decode_char_ref("&CounterClockwiseContourIntegral;", 1, 33, in_attr = false)
	testing.expect(t, r1.matched)
	testing.expect_value(t, entity_result_string(&r1), "\u2233")
	testing.expect_value(t, r1.errors, Entity_Errors{})

	// &notit; -> matches legacy `not` in data, stays literal in attr!
	r_data := decode_char_ref("&notit;", 1, 7, in_attr = false)
	testing.expect(t, r_data.matched)
	testing.expect_value(t, entity_result_string(&r_data), "\u00AC")
	testing.expect_value(t, r_data.consumed, 3)
	testing.expect(t, .Missing_Semicolon in r_data.errors)

	r_attr := decode_char_ref("&notit;", 1, 7, in_attr = true)
	testing.expect(t, !r_attr.matched)
	testing.expect_value(t, r_attr.errors, Entity_Errors{})

	// &notin; -> exact semicolon match wins over `not` in BOTH data and attr!
	r_notin := decode_char_ref("&notin;", 1, 7, in_attr = true)
	testing.expect(t, r_notin.matched)
	testing.expect_value(t, entity_result_string(&r_notin), "\u2209")
	testing.expect_value(t, r_notin.consumed, 6)

	// &copy=1 -> literal in attr, decoded in data!
	r_copy_attr := decode_char_ref("&copy=1", 1, 7, in_attr = true)
	testing.expect(t, !r_copy_attr.matched)
	r_copy_data := decode_char_ref("&copy=1", 1, 7, in_attr = false)
	testing.expect(t, r_copy_data.matched)
	testing.expect_value(t, entity_result_string(&r_copy_data), "\u00A9")

	// Numeric: Windows-1252 C1 remap, NUL, surrogate, overflow clamp.
	r_euro := decode_char_ref("&#128;", 1, 6, in_attr = false)
	testing.expect(t, r_euro.matched)
	testing.expect_value(t, entity_result_string(&r_euro), "\u20AC")
	testing.expect(t, .Control_Char_Ref in r_euro.errors)

	r_tm := decode_char_ref("&#x99;", 1, 6, in_attr = false)
	testing.expect(t, r_tm.matched)
	testing.expect_value(t, entity_result_string(&r_tm), "\u2122")

	r_nul := decode_char_ref("&#0;", 1, 4, in_attr = false)
	testing.expect(t, r_nul.matched)
	testing.expect_value(t, entity_result_string(&r_nul), "\uFFFD")
	testing.expect(t, .Null_Char_Ref in r_nul.errors)

	r_surr := decode_char_ref("&#xD800;", 1, 8, in_attr = false)
	testing.expect(t, r_surr.matched)
	testing.expect_value(t, entity_result_string(&r_surr), "\uFFFD")
	testing.expect(t, .Surrogate_Char_Ref in r_surr.errors)

	r_ovf := decode_char_ref("&#99999999999999;", 1, 17, in_attr = false)
	testing.expect(t, r_ovf.matched)
	testing.expect_value(t, entity_result_string(&r_ovf), "\uFFFD")
	testing.expect(t, .Char_Ref_Outside_Unicode_Range in r_ovf.errors)
}

@(test)
test_tree_builder_void_rawtext_implicit_and_foreign :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 2 * mem.Megabyte, commit_size = 128 * mem.Kilobyte}), nil)
	defer arena.destroy(&ar)

	src := `<!DOCTYPE html>
<html>
<head><title>A &amp; B</title><meta charset="utf-8"><link rel="stylesheet" href="a.css">
<body>
  <p>First<p>Second
  <ul><li>One<li>Two</ul>
  <table><thead><tr><th>K<tbody><tr><td>V1<td>V2</table>
  <svg viewBox="0 0 100 100"><linearGradient id="g" /><foreignObject><div class="in-fo"><br>ok</div></foreignObject><![CDATA[1 < 2]]></svg>
  <math><mi>x</mi><annotation-xml><p>desc</p></annotation-xml></math>
  <textarea><b>&lt;raw&gt;</b></textarea>
  <style>.a > .b { color: red; }</style>
  <script>if (a < b && c > d) { console.log("<!-- <script></script> -->"); }</script>
</body>
</html>`

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
	res := parse_string(&ar, src, &bag)
	testing.expect(t, !res.has_errors && !res.oom_hit && res.doc != nil)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.doc.doctype != nil)
	testing.expect_value(t, res.doc.doctype.name, "html")
	testing.expect(t, !res.doc.doctype.force_quirks)

	// Query elements across HTML, SVG, MathML.
	alloc := arena.allocator(&ar)
	p_elems, perr := query_elements_by_tag(res.doc, "p", alloc)
	testing.expect_value(t, perr, mem.Allocator_Error.None)
	testing.expect_value(t, len(p_elems), 3) // First, Second, and <p> inside MathML annotation-xml!
	testing.expect_value(t, p_elems[0].tag_kind, Tag_Kind.Implicitly_Closed)
	testing.expect_value(t, p_elems[1].tag_kind, Tag_Kind.Implicitly_Closed)
	testing.expect_value(t, p_elems[2].tag_kind, Tag_Kind.Normal)

	li_elems, _ := query_elements_by_tag(res.doc, "li", alloc)
	testing.expect_value(t, len(li_elems), 2)
	testing.expect_value(t, li_elems[0].tag_kind, Tag_Kind.Implicitly_Closed)
	testing.expect_value(t, li_elems[1].tag_kind, Tag_Kind.Implicitly_Closed)

	td_elems, _ := query_elements_by_tag(res.doc, "td", alloc)
	testing.expect_value(t, len(td_elems), 2)
	testing.expect_value(t, td_elems[0].tag_kind, Tag_Kind.Implicitly_Closed)
	testing.expect_value(t, td_elems[1].tag_kind, Tag_Kind.Implicitly_Closed)

	// SVG preserves exact case & self-closing, restores HTML namespace inside <foreignObject>.
	lg_elems, _ := query_elements_by_tag(res.doc, "linearGradient", alloc)
	testing.expect_value(t, len(lg_elems), 1)
	testing.expect_value(t, lg_elems[0].tag_name, "linearGradient")
	testing.expect_value(t, lg_elems[0].namespace, Namespace.Svg)
	testing.expect_value(t, lg_elems[0].tag_kind, Tag_Kind.Self_Closing)

	div_elems, _ := query_elements_by_tag(res.doc, "div", alloc)
	testing.expect_value(t, len(div_elems), 1)
	testing.expect_value(t, div_elems[0].namespace, Namespace.Html)
	br_in_div := div_elems[0].children[0].(^Element)
	testing.expect_value(t, br_in_div.tag_kind, Tag_Kind.Void)

	// RCDATA <title> decoded entity `&amp;` while keeping raw span intact.
	titles, _ := query_elements_by_tag(res.doc, "title", alloc)
	testing.expect_value(t, len(titles), 1)
	testing.expect_value(t, titles[0].content_model, Content_Model.Rcdata)
	testing.expect_value(t, titles[0].children[0].(^Text).value, "A & B")
	testing.expect_value(t, src[titles[0].body_span.start:titles[0].body_span.end], "A &amp; B")

	// Script body_span exact zero-copy slice (double-escaped `<!-- <script></script> -->` did NOT prematurely close!).
	scripts, _ := query_elements_by_tag(res.doc, "script", alloc)
	testing.expect_value(t, len(scripts), 1)
	testing.expect_value(
		t,
		src[scripts[0].body_span.start:scripts[0].body_span.end],
		`if (a < b && c > d) { console.log("<!-- <script></script> -->"); }`,
	)
}

@(test)
test_recovery_opened_at_labels_bom_section_and_templates :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 1 * mem.Megabyte, commit_size = 64 * mem.Kilobyte}), nil)
	defer arena.destroy(&ar)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

	// 1. Stray end tag and mismatched end tag emit Opened_At label & preserve valid ancestors.
	bad := `<div><span>hello</bogus></section></div>`
	res := parse_string(&ar, bad, &bag)
	testing.expect(t, res.has_errors && res.doc != nil)
	testing.expect(t, len(bag.items) >= 2)
	// Verify Opened_At label present on mismatch/stray diagnostic.
	found_opened_label := false
	for d in bag.items {
		for lbl in d.labels {
			if lbl.kind == .Opened_At {
				found_opened_label = true
			}
		}
	}
	testing.expect(t, found_opened_label)

	// 2. BOM skip at offset 0 preserves exact byte spans.
	diag.bag_reset(&bag)
	bom_src := "\xEF\xBB\xBF<div>hi</div>"
	bom_res := parse_string(&ar, bom_src, &bag)
	testing.expect(t, !bom_res.has_errors && bom_res.doc != nil)
	div := bom_res.doc.children[0].(^Element)
	testing.expect_value(t, div.span, sp.from_bounds(3, u32(len(bom_src))))
	testing.expect_value(t, bom_src[div.span.start:div.span.end], "<div>hi</div>")

	// 3. parse_section preserves exact host base_offset.
	host_src := "PREFIX_12345<section id=\"s\"><em>ok</em></section>SUFFIX"
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "host.txt", host_src, {})
	testing.expect_value(t, sf_err, nil)
	sec_range := sp.from_bounds(12, 49)
	sec_res := parse_section(&ar, &host_sf, sec_range, &bag)
	testing.expect(t, !sec_res.has_errors && sec_res.doc != nil)
	sec_el := sec_res.doc.children[0].(^Element)
	testing.expect_value(t, host_src[sec_el.span.start:sec_el.span.end], `<section id="s"><em>ok</em></section>`)
	em_el := sec_el.children[0].(^Element)
	testing.expect_value(t, host_src[em_el.span.start:em_el.span.end], `<em>ok</em>`)

	// 4. Template_Expressions (`{expr}`) and Double_Mustache (`{{expr}}`).
	tpl_src := `<p>Hello {user.name} and {fn({ a: 1 })}</p>`
	tpl_res := parse_string(&ar, tpl_src, &bag, default_options({.Template_Expressions}))
	testing.expect(t, !tpl_res.has_errors && tpl_res.doc != nil)
	p_el := tpl_res.doc.children[0].(^Element)
	testing.expect_value(t, len(p_el.children), 4)
	i1 := p_el.children[1].(^Interpolation)
	i2 := p_el.children[3].(^Interpolation)
	testing.expect_value(t, i1.expr, "user.name")
	testing.expect(t, !i1.is_double)
	testing.expect_value(t, i2.expr, "fn({ a: 1 })")

	mst_src := `<span>{{ count + 1 }}</span>`
	mst_res := parse_string(&ar, mst_src, &bag, default_options({.Double_Mustache}))
	testing.expect(t, !mst_res.has_errors && mst_res.doc != nil)
	sp_el := mst_res.doc.children[0].(^Element)
	mi := sp_el.children[0].(^Interpolation)
	testing.expect_value(t, mi.expr, " count + 1 ")
	testing.expect(t, mi.is_double)
}

@(test)
test_polyglot_cross_engine_html_js_css_integration :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&ar)

	alloc := arena.allocator(&ar)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)

	html_src := `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Polyglot Mimir Page</title>
  <style>
    :root { --accent: #38bdf8; }
    .card {
      color: var(--accent);
      display: grid;
    }
  </style>
</head>
<body>
  <main class="card" style="padding: 1rem; margin-top: 8px">
    <h1>Mimir</h1>
  </main>
  <script type="module">
    const greeting = "hello";
    export function greet(name) {
      return greeting + " " + name;
    }
  </script>
</body>
</html>
`

	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "index.html", html_src, {})
	testing.expect_value(t, sf_err, nil)

	// 1. Parse HTML host document.
	hres := parse(&ar, &host_sf, &bag)
	testing.expect(t, !hres.has_errors && !hres.oom_hit && hres.doc != nil)
	testing.expect_value(t, len(bag.items), 0)

	// 2. Discover all embedded sections (<style>, inline style="...", <script type="module">).
	sections, sec_err := find_embedded_sections(hres.doc, alloc)
	testing.expect_value(t, sec_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(sections), 3)

	testing.expect_value(t, sections[0].kind, Embedded_Section_Kind.Style)
	testing.expect_value(t, sections[1].kind, Embedded_Section_Kind.Inline_Style)
	testing.expect_value(t, sections[2].kind, Embedded_Section_Kind.Script)
	testing.expect_value(t, sections[2].script_kind, Script_Kind.Module_Js)

	// 3. Handoff <style> -> mimir_css:parser.parse_section + mimir_css:semantic.analyze!
	style_res := css_parser.parse_section(&ar, &host_sf, sections[0].span, &bag, css_parser.Css_Parse_Options{
		source_opts = css_syntax.Css_Source_Options{embedding = .Embedded_Style},
	})
	testing.expect(t, !style_res.has_errors && style_res.sheet != nil)
	testing.expect_value(t, len(style_res.sheet.items), 2)
	// Verify every CSS rule span slices back cleanly into host_sf.text!
	for item in style_res.sheet.items {
		s := css_ast.block_item_span(item)
		testing.expect(t, s.start >= sections[0].span.start && s.end <= sections[0].span.end)
		slice_txt := host_sf.text[s.start:s.end]
		testing.expect(t, strings.contains(slice_txt, "{") && strings.contains(slice_txt, "}"))
	}
	css_sem := css_semantic.analyze(&ar, style_res.sheet, &host_sf, &bag, css_semantic.Css_Semantic_Options{
		check_diagnostics = true,
	})
	testing.expect(t, !css_sem.has_errors && css_sem.sem != nil)
	testing.expect_value(t, len(css_sem.sem.var_refs), 1)
	testing.expect_value(t, len(css_sem.sem.custom_props), 1)

	// 4. Handoff inline style="..." -> mimir_css:parser.parse_section (.Inline_Declarations)!
	inline_res := css_parser.parse_section(&ar, &host_sf, sections[1].span, &bag, css_parser.Css_Parse_Options{
		source_opts = css_syntax.Css_Source_Options{embedding = .Inline_Declarations},
	})
	testing.expect(t, !inline_res.has_errors && inline_res.sheet != nil)
	testing.expect_value(t, len(inline_res.sheet.items), 2)
	decl0 := inline_res.sheet.items[0].(^css_ast.Declaration)
	decl1 := inline_res.sheet.items[1].(^css_ast.Declaration)
	testing.expect_value(t, host_sf.text[decl0.name_span.start:decl0.name_span.end], "padding")
	testing.expect_value(t, host_sf.text[decl1.name_span.start:decl1.name_span.end], "margin-top")

	// 5. Handoff <script type="module"> -> mimir:parser.parse_section + mimir:semantic.analyze!
	js_desc := source.descriptor_js(.Module)
	js_res := js_parser.parse_section(&ar, &host_sf, sections[2].span, js_desc, &bag)
	testing.expect(t, !js_res.has_errors && js_res.program != nil)
	testing.expect_value(t, len(js_res.program.body), 2)
	// Verify JS AST statement spans map back directly into host_sf.text!
	stmt0_span := js_ast.stmt_span(js_res.program.body[0])
	stmt1_span := js_ast.stmt_span(js_res.program.body[1])
	testing.expect_value(t, host_sf.text[stmt0_span.start:stmt0_span.end], `const greeting = "hello";`)
	testing.expect(t, strings.has_prefix(host_sf.text[stmt1_span.start:stmt1_span.end], "export function greet(name)"))

	js_sem := js_semantic.analyze(&ar, js_res.program, &bag)
	testing.expect(t, !js_sem.has_errors)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_zero_implicit_allocator_with_panic_allocator :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&ar)

	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer {
		context.allocator = saved_alloc
	}

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(&ar))

	src := `<!DOCTYPE html><html><body><div class="a &amp; b" style="color:red"><p>Text &#x2713;<script>const x = 1;</script></div></body></html>`
	res := parse_string(&ar, src, &bag, HTML_OPTIONS_STRICT)
	testing.expect(t, res.doc != nil && !res.oom_hit)

	elems, qerr := query_elements_by_tag(res.doc, "div", arena.allocator(&ar))
	testing.expect_value(t, qerr, mem.Allocator_Error.None)
	testing.expect_value(t, len(elems), 1)

	secs, serr := find_embedded_sections(res.doc, arena.allocator(&ar))
	testing.expect_value(t, serr, mem.Allocator_Error.None)
	testing.expect_value(t, len(secs), 2)
}

@(test)
test_static_vm_4kib_oom_guard :: proc(t: ^testing.T) {
	// Build a ~32 KiB HTML input in a separate arena.
	input_arena: arena.Arena
	testing.expect_value(t, arena.init(&input_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&input_arena)

	sb, _ := strings.builder_make_len_cap(0, 40 * 1024, arena.allocator(&input_arena))
	for strings.builder_len(sb) < 32 * 1024 {
		strings.write_string(&sb, `<div class="box" data-id="123"><p>Hello &amp; world</p></div>`)
	}
	big_html := strings.to_string(sb)

	// Tiny 4 KiB Static_VM arena must trigger clean OOM guard with DIAG_X_ENGINE_OOM.
	tiny_arena: arena.Arena
	testing.expect_value(t, arena.init(&tiny_arena, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Kilobyte,
		commit_size  = 4 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&tiny_arena)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&input_arena)), mem.Allocator_Error.None)

	res := parse_string(&tiny_arena, big_html, &bag)
	testing.expect(t, res.oom_hit)
	testing.expect(t, res.has_errors)
	found_oom_diag := false
	for d in bag.items {
		if d.code == diag.DIAG_X_ENGINE_OOM {
			found_oom_diag = true
			break
		}
	}
	testing.expect(t, found_oom_diag)
}

@(test)
test_deterministic_prng_fuzzer_500_cases :: proc(t: ^testing.T) {
	xorshift64 :: proc "contextless" (s: ^u64) -> u64 {
		x := s^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		s^ = x
		return x
	}

	FRAGMENTS := [?]string{
		"<div>", "</div>", "<p>", "</p>", "<br>", "</br>", "<svg>", "</svg>",
		"<math>", "</math>", "<script>", "</script>", "<style>", "</style>",
		"<title>", "</title>", "<textarea>", "</textarea>", "<plaintext>",
		"<!--", "-->", "--!>", "<!DOCTYPE html>", "<!doctype>", "<![CDATA[", "]]>",
		"<?xml version='1.0'?>", "<? ", "<a ", " href=", "\"val&amp;\"", "'&notit;'",
		"unquoted=x", "/>", ">", "<", "</>", "&copy;", "&#0;", "&#x110000;", "&#128;",
		"{expr}", "{{a + b}}", "\r\n", "\r", "\x00", "<table><tr><td>", "<ul><li>",
		"<foreignObject>", "</foreignObject>", "<xmp>", "</xmp>",
	}

	input_arena: arena.Arena
	testing.expect_value(t, arena.init(&input_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&input_arena)

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&input_arena)), mem.Allocator_Error.None)

	seed: u64 = 0x5A17_C0DE_1234_9876
	dialect_combos := [4]Html_Dialect_Flags{
		{},
		{.Strict_Diagnostics},
		{.Allow_Xml_Self_Closing, .Preserve_PI},
		{.Template_Expressions, .Double_Mustache, .Preserve_PI},
	}

	for case_idx in 0 ..< 500 {
		arena.reset(&parse_arena)
		diag.bag_reset(&bag)

		sb, _ := strings.builder_make_len_cap(0, 512, arena.allocator(&parse_arena))
		n_frags := 4 + int(xorshift64(&seed) % 48)
		for _ in 0 ..< n_frags {
			pick := xorshift64(&seed)
			if pick % 6 == 0 {
				// Inject arbitrary ASCII bytes including punctuation/digits/control chars.
				b := u8(pick % 128)
				strings.write_byte(&sb, b)
			} else {
				frag := FRAGMENTS[int(pick % u64(len(FRAGMENTS)))]
				strings.write_string(&sb, frag)
			}
		}

		src := strings.to_string(sb)
		opts := Parse_Options{
			dialects       = dialect_combos[case_idx % len(dialect_combos)],
			max_depth      = 32,
			max_recoveries = 32,
			decode_text    = (case_idx % 5) != 0,
		}

		res := parse_string(&parse_arena, src, &bag, opts)
		testing.expectf(t, res.doc != nil && !res.oom_hit, "fuzz case %d returned nil/oom", case_idx)
		if res.doc == nil {
			continue
		}

		// Verify AST header & span bounds invariants across every node.
		Fuzz_Ctx :: struct {
			max_off:    u32,
			node_count: u32,
			bad:        bool,
		}
		fctx := Fuzz_Ctx{max_off = u32(len(src)), node_count = res.doc.node_count}
		v := Visitor{
			user_data = &fctx,
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = depth
				c := (^Fuzz_Ctx)(v.user_data)
				hdr := node_header(node)
				if hdr == nil || hdr != _node_header_safe(node) {
					c.bad = true
					return .Stop
				}
				if hdr.kind == .Invalid || u32(hdr.id) >= c.node_count {
					c.bad = true
					return .Stop
				}
				if !sp.is_valid(hdr.span) || hdr.span.start > hdr.span.end || hdr.span.end > c.max_off {
					c.bad = true
					return .Stop
				}
				return .Continue
			},
		}
		walk_document(res.doc, &v)
		testing.expectf(t, !fctx.bad, "fuzz case %d violated AST invariants (src=%q)", case_idx, src)
	}
}
