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
  <math><mi>x</mi><annotation-xml encoding="text/html"><p>desc</p></annotation-xml></math>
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

@(test)
test_redteam_p0_dos_and_safety_guards :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 1 * mem.Megabyte,
	}), nil)
	defer arena.destroy(&ar)

	input_ar: arena.Arena
	testing.expect_value(t, arena.init(&input_ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 512 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&input_ar)
	ia := arena.allocator(&input_ar)

	// 1. P0 #1: 10,000-attribute tag O(A) duplicate detection (must finish in milliseconds, not O(A^2)).
	{
		sb, _ := strings.builder_make_len_cap(0, 200 * 1024, ia)
		strings.write_string(&sb, "<div")
		for i in 0 ..< 10000 {
			strings.write_string(&sb, " a")
			buf: [16]u8
			n := i
			pos := len(buf)
			if n == 0 {
				pos -= 1
				buf[pos] = '0'
			} else {
				for n > 0 {
					pos -= 1
					buf[pos] = u8('0' + (n % 10))
					n /= 10
				}
			}
			strings.write_bytes(&sb, buf[pos:])
			strings.write_string(&sb, "=1")
		}
		// Add a duplicate of the first and last attribute.
		strings.write_string(&sb, " a0=dup A9999=dup>ok</div>")
		src := strings.to_string(sb)

		arena.reset(&ar)
		res := parse_string(&ar, src)
		testing.expect(t, res.doc != nil && !res.oom_hit)
		el := res.doc.children[0].(^Element)
		testing.expect_value(t, len(el.attrs), 10002)
		testing.expect(t, !el.attrs[0].is_duplicate)
		testing.expect(t, !el.attrs[9999].is_duplicate)
		testing.expect(t, el.attrs[10000].is_duplicate)
		testing.expect(t, el.attrs[10001].is_duplicate)
	}

	// 2. P0 #2: 1024-deep <div> + 20,000 stray </x> O(N) rejection & bounded Bogus allocation.
	{
		sb, _ := strings.builder_make_len_cap(0, 128 * 1024, ia)
		for _ in 0 ..< 1024 {
			strings.write_string(&sb, "<div>")
		}
		for _ in 0 ..< 20000 {
			strings.write_string(&sb, "</x>")
		}
		for _ in 0 ..< 1024 {
			strings.write_string(&sb, "</div>")
		}
		src := strings.to_string(sb)

		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)
		res := parse_string(&ar, src, &bag, Parse_Options{
			max_depth      = MAX_HARD_DEPTH,
			max_recoveries = 32,
			decode_text    = true,
		})
		testing.expect(t, res.doc != nil && !res.oom_hit && res.has_errors)
		// Recovery cap (32) must prevent allocating 20,000 Bogus nodes!
		testing.expect(t, res.doc.node_count < 1100)
	}

	// 3. P0 #3: walk_node clamps max_depth = max(u32) & guards typed-nil Node((^Element)(nil)).
	{
		Visits :: struct {
			count: int,
		}
		vc: Visits
		v := Visitor{
			user_data = &vc,
			max_depth = max(u32),
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = node
				_ = depth
				(^Visits)(v.user_data).count += 1
				return .Continue
			},
		}
		// Typed-nil must NOT invoke visitor callbacks or crash.
		testing.expect(t, walk_node(Node((^Element)(nil)), &v, 0))
		testing.expect_value(t, vc.count, 0)
		// Depth > MAX_HARD_DEPTH must safely return without u32 overflow.
		arena.reset(&ar)
		res := parse_string(&ar, "<div><p>hi</p></div>")
		testing.expect(t, res.doc != nil)
		testing.expect(t, walk_node(res.doc, &v, max(u32)))
		testing.expect_value(t, vc.count, 0)
		walk_document(res.doc, &v)
		testing.expect(t, vc.count == 4)
	}

	// 4. P0 #4 & P2: Public tokenizer_init nil-arena safety, span-bounds clamping, and uppercase last_start_tag.
	{
		// Nil arena with uppercase tag/attrs must trigger OOM cleanly without nil-deref crash.
		tok_nil: Tokenizer
		tokenizer_init(&tok_nil, nil, `<DIV CLASS="x">hi</DIV>`)
		tk := tokenizer_next(&tok_nil)
		testing.expect_value(t, tk.kind, Token_Kind.Eof)
		testing.expect(t, tok_nil.oom_hit)

		// Span overflow clamping: base_offset near max(u32) must not wrap u32.
		arena.reset(&ar)
		tok_ovf: Tokenizer
		tokenizer_init(&tok_ovf, &ar, "abcdef", 0, max(u32) - 4)
		testing.expect(t, tok_ovf.has_errors)
		testing.expect_value(t, tok_ovf.end, 3)
		tk_ovf := tokenizer_next(&tok_ovf)
		testing.expect_value(t, tk_ovf.kind, Token_Kind.Text)
		testing.expect_value(t, tk_ovf.span, sp.from_bounds(max(u32) - 4, max(u32) - 1))

		// Uppercase opts.last_start_tag must match lowercase </script>.
		arena.reset(&ar)
		tok_lst: Tokenizer
		tokenizer_init(&tok_lst, &ar, "var x = 1;</script>", 0, 0, 0, nil, Tokenizer_Options{
			initial_state  = .Script_Data,
			last_start_tag = "SCRIPT",
			decode_text    = true,
		})
		t1 := tokenizer_next(&tok_lst)
		t2 := tokenizer_next(&tok_lst)
		testing.expect_value(t, t1.kind, Token_Kind.Text)
		testing.expect_value(t, t1.data, "var x = 1;")
		testing.expect_value(t, t2.kind, Token_Kind.End_Tag)
		testing.expect_value(t, t2.lower_name, "script")
	}
}

@(test)
test_redteam_p1_spec_edge_cases :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&ar)

	// 1. P1 #5: WHATWG §13.2.5.18-22 Script Data Escaped `<!-->` and `<!--->` close at FIRST `</script>`.
	{
		for src in ([2]string{
			`<script><!--><script></script>alert(1)</script>`,
			`<script><!---><script></script>alert(1)</script>`,
		}) {
			arena.reset(&ar)
			res := parse_string(&ar, src)
			testing.expect(t, res.doc != nil && !res.oom_hit)
			sc := res.doc.children[0].(^Element)
			testing.expect_value(t, sc.lower_tag_name, "script")
			body := src[sc.body_span.start:sc.body_span.end]
			testing.expect(t, !strings.contains(body, "alert(1)"))
			testing.expect(t, strings.has_suffix(body, "<script>"))
			// `alert(1)` must appear AFTER the closed <script> element as sibling text!
			testing.expect(t, len(res.doc.children) >= 2)
			after_txt := res.doc.children[1].(^Text)
			testing.expect_value(t, after_txt.value, "alert(1)")
		}
	}

	// 2. P1 #6: Valid HTML5 implicit closing of <p> before <li>/<td> and <caption> before <tr>.
	{
		arena.reset(&ar)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), mem.Allocator_Error.None)

		list_src := `<ul><li><p>A<li><p>B</ul>`
		lres := parse_string(&ar, list_src, &bag)
		testing.expect(t, lres.doc != nil && !lres.has_errors && len(bag.items) == 0)
		ul := lres.doc.children[0].(^Element)
		testing.expect_value(t, len(ul.children), 2)
		li0 := ul.children[0].(^Element)
		li1 := ul.children[1].(^Element)
		testing.expect_value(t, li0.lower_tag_name, "li")
		testing.expect_value(t, li1.lower_tag_name, "li")
		testing.expect_value(t, li0.children[0].(^Element).lower_tag_name, "p")
		testing.expect_value(t, li1.children[0].(^Element).lower_tag_name, "p")

		diag.bag_reset(&bag)
		tbl_src := `<table><caption>Title<tr><td><p>1<td><p>2</table>`
		tres := parse_string(&ar, tbl_src, &bag)
		testing.expect(t, tres.doc != nil && !tres.has_errors && len(bag.items) == 0)
		tbl := tres.doc.children[0].(^Element)
		testing.expect_value(t, len(tbl.children), 2)
		cap_el := tbl.children[0].(^Element)
		tr_el := tbl.children[1].(^Element)
		testing.expect_value(t, cap_el.lower_tag_name, "caption")
		testing.expect_value(t, cap_el.tag_kind, Tag_Kind.Implicitly_Closed)
		testing.expect_value(t, tr_el.lower_tag_name, "tr")
		testing.expect_value(t, len(tr_el.children), 2)
		testing.expect_value(t, tr_el.children[0].(^Element).lower_tag_name, "td")
		testing.expect_value(t, tr_el.children[1].(^Element).lower_tag_name, "td")
	}

	// 3. P1 #7: MathML <annotation-xml> encoding check, SVG <style>/<script> discovery, foreign breakout.
	{
		arena.reset(&ar)
		alloc := arena.allocator(&ar)
		// With encoding="text/html": HTML integration point (no breakout, <p> is HTML child of annotation-xml).
		m_ok := `<math><annotation-xml encoding="text/html"><p>ok</p></annotation-xml></math>`
		r_ok := parse_string(&ar, m_ok)
		testing.expect(t, r_ok.doc != nil && !r_ok.has_errors)
		math_ok := r_ok.doc.children[0].(^Element)
		ann_ok := math_ok.children[0].(^Element)
		testing.expect_value(t, ann_ok.lower_tag_name, "annotation-xml")
		testing.expect_value(t, len(ann_ok.children), 1)
		p_in_ann := ann_ok.children[0].(^Element)
		testing.expect_value(t, p_in_ann.namespace, Namespace.Html)

		// Without encoding="text/html": stays MathML; non-breakout <mrow/> stays MathML, breakout <p> exits math!
		m_math := `<math><annotation-xml><mrow /></annotation-xml></math>`
		r_math := parse_string(&ar, m_math)
		testing.expect(t, r_math.doc != nil && !r_math.has_errors)
		mrow := r_math.doc.children[0].(^Element).children[0].(^Element).children[0].(^Element)
		testing.expect_value(t, mrow.namespace, Namespace.MathML)
		testing.expect_value(t, mrow.tag_kind, Tag_Kind.Self_Closing)

		m_brk := `<math><annotation-xml><p>escaped</p></annotation-xml></math>`
		r_brk := parse_string(&ar, m_brk)
		testing.expect(t, r_brk.doc != nil && r_brk.has_errors)
		// <p> must have broken out of <math> as a sibling of <math> at document root!
		testing.expect(t, len(r_brk.doc.children) >= 2)
		testing.expect_value(t, r_brk.doc.children[0].(^Element).lower_tag_name, "math")
		testing.expect_value(t, r_brk.doc.children[1].(^Element).lower_tag_name, "p")
		testing.expect_value(t, r_brk.doc.children[1].(^Element).namespace, Namespace.Html)

		// SVG <style> and <script> discovered by find_embedded_sections.
		svg_emb := `<svg><style>.a { fill: red; }</style><script>const s = 1;</script></svg>`
		r_svg := parse_string(&ar, svg_emb)
		testing.expect(t, r_svg.doc != nil && !r_svg.has_errors)
		secs, serr := find_embedded_sections(r_svg.doc, alloc)
		testing.expect_value(t, serr, mem.Allocator_Error.None)
		testing.expect_value(t, len(secs), 2)
		testing.expect_value(t, secs[0].kind, Embedded_Section_Kind.Style)
		testing.expect_value(t, secs[1].kind, Embedded_Section_Kind.Script)
		testing.expect_value(t, svg_emb[secs[0].span.start:secs[0].span.end], ".a { fill: red; }")
		testing.expect_value(t, svg_emb[secs[1].span.start:secs[1].span.end], "const s = 1;")
	}

	// 4. P1 #8 & P2: Template {expr} nested backticks, JS comments, and unclosed Interpolation flag.
	{
		arena.reset(&ar)
		tpl1 := "<p>{`a ${`b`} c`}</p>"
		r1 := parse_string(&ar, tpl1, nil, default_options({.Template_Expressions}))
		testing.expect(t, r1.doc != nil && !r1.has_errors)
		ip1 := r1.doc.children[0].(^Element).children[0].(^Interpolation)
		testing.expect_value(t, ip1.expr, "`a ${`b`} c`")
		testing.expect(t, .Unclosed not_in ip1.flags)

		tpl2 := "<p>{a /* don't } */ + b}</p>"
		r2 := parse_string(&ar, tpl2, nil, default_options({.Template_Expressions}))
		testing.expect(t, r2.doc != nil && !r2.has_errors)
		ip2 := r2.doc.children[0].(^Element).children[0].(^Interpolation)
		testing.expect_value(t, ip2.expr, "a /* don't } */ + b")

		tpl3 := "<p>{a // don't }\n + b}</p>"
		r3 := parse_string(&ar, tpl3, nil, default_options({.Template_Expressions}))
		testing.expect(t, r3.doc != nil && !r3.has_errors)
		ip3 := r3.doc.children[0].(^Element).children[0].(^Interpolation)
		testing.expect_value(t, ip3.expr, "a // don't }\n + b")

		tpl_unc := "<p>{unclosed_expr"
		r_unc := parse_string(&ar, tpl_unc, nil, default_options({.Template_Expressions}))
		testing.expect(t, r_unc.doc != nil && r_unc.has_errors)
		ip_unc := r_unc.doc.children[0].(^Element).children[0].(^Interpolation)
		testing.expect(t, .Unclosed in ip_unc.flags)
	}

	// 5. P1 #9 & P2: Mid-file parse_section preserves U+FEFF & non-arena 0-match queries do not leak.
	{
		arena.reset(&ar)
		host_src := "PREFIX\xEF\xBB\xBF<b>x</b>"
		host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "sec.txt", host_src, {})
		testing.expect_value(t, sf_err, nil)
		sres := parse_section(&ar, &host_sf, sp.from_bounds(6, u32(len(host_src))))
		testing.expect(t, sres.doc != nil && !sres.has_errors)
		// First child must be the U+FEFF text node (NOT stripped because base_offset == 6 > 0).
		first_txt := sres.doc.children[0].(^Text)
		testing.expect_value(t, first_txt.raw, "\xEF\xBB\xBF")

		// 0-match query with context.allocator (tracking allocator in odin test) must return nil & zero leaks!
		no_match, qerr := query_elements_by_tag(sres.doc, "nonexistent", context.allocator)
		testing.expect_value(t, qerr, mem.Allocator_Error.None)
		testing.expect(t, no_match == nil)

		no_secs, serr := find_embedded_sections(sres.doc, context.allocator)
		testing.expect_value(t, serr, mem.Allocator_Error.None)
		testing.expect(t, no_secs == nil)
	}
}

@(test)
test_html_tight_arena_oom_sweep :: proc(t: ^testing.T) {
	// Build a ~32 KiB realistic HTML document (nested elements, entities, SVG, tables, scripts, styles, stray tags).
	sb := strings.builder_make(0, 36 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<!DOCTYPE html><html lang=\"en\"><head><title>OOM Sweep &amp; Test</title><style>.a { color: red; }</style></head><body>\n")
	for i in 0 ..< 140 {
		strings.write_string(&sb, `<section class="card" data-idx="`)
		strings.write_int(&sb, i)
		strings.write_string(&sb, `"><h2>Title &lt;`)
		strings.write_int(&sb, i)
		strings.write_string(&sb, `&gt;</h2><table><tr><td>A<td>B<tr><td>C<td>D</table><svg viewBox="0 0 10 10"><path d="M0 0L10 10"/></svg><p>Text &copy; 2026</span></section>`)
	}
	strings.write_string(&sb, "<script>const x = 1 + 2;</script></body></html>")
	src := strings.to_string(sb)

	// Sweep Static_VM fixed arenas from 4 KiB through 32 KiB under panic_allocator().
	arena_sizes := [6]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		12 * mem.Kilobyte,
		16 * mem.Kilobyte,
		24 * mem.Kilobyte,
		32 * mem.Kilobyte,
	}

	for sz in arena_sizes {
		fixed: arena.Arena
		testing.expectf(t, arena.init(&fixed, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = sz,
			commit_size  = sz,
		}) == nil, "Static_VM(%d) init failed", sz)
		defer arena.destroy(&fixed)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse_string(&fixed, src, &bag, HTML_OPTIONS_DEFAULT)
		context.allocator = prev_alloc

		testing.expectf(t, res.oom_hit, "HTML Static_VM(%d) must hit OOM", sz)
		testing.expectf(t, res.has_errors, "HTML Static_VM(%d) must flag has_errors", sz)
		testing.expectf(t, res.doc == nil, "HTML Static_VM(%d) must return nil doc on OOM", sz)
		testing.expectf(t, fixed.temp_count == 0, "HTML Static_VM(%d) leaked temp scope", sz)

		oom_diags := 0
		for d in bag.items {
			if d.code == diag.DIAG_X_ENGINE_OOM {
				oom_diags += 1
				testing.expectf(t, .Fatal in d.flags, "HTML Static_VM(%d) OOM diag must have .Fatal", sz)
			}
		}
		testing.expectf(t, oom_diags >= 1, "HTML Static_VM(%d) expected >= 1 DIAG_X_ENGINE_OOM, got %d", sz, oom_diags)
	}
}
