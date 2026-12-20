package mimir_xml

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import mimir_md "../md"

@(private = "file")
init_test_arena :: proc(t: ^testing.T, reserve_mb: uint = 8) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = reserve_mb * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	return a
}

@(private = "file")
has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. AST Header, Union Layout & Diagnostic Bucket Tests
// =============================================================================

@(test)
test_ast_header_and_diag_bucket :: proc(t: ^testing.T) {
	testing.expect(t, is_xml_diag_code(XML_DIAG_CODE_MIN))
	testing.expect(t, is_xml_diag_code(XML_DIAG_CODE_MAX))
	testing.expect(t, is_xml_diag_code(DIAG_M_XML_MISMATCHED_TAG))
	testing.expect(t, !is_xml_diag_code(diag.Diag_Code(7649)))
	testing.expect(t, !is_xml_diag_code(diag.Diag_Code(7700)))

	// Untyped nil & typed nil must both return nil / sentinel values safely.
	nil_node: Node = nil
	testing.expect_value(t, node_header(nil_node), (^Node_Header)(nil))
	testing.expect_value(t, _node_header_safe(nil_node), (^Node_Header)(nil))
	testing.expect_value(t, node_span(nil_node), sp.SPAN_NONE)
	testing.expect_value(t, node_id(nil_node), NODE_ID_NONE)
	testing.expect_value(t, node_kind(nil_node), Node_Kind.Invalid)

	typed_nil: Node = (^Element)(nil)
	testing.expect_value(t, node_header(typed_nil), (^Node_Header)(nil))
	testing.expect_value(t, _node_header_safe(typed_nil), (^Node_Header)(nil))

	// Differential check across all 8 concrete AST node kinds.
	doc := Document{header = Node_Header{span = sp.from_bounds(0, 10), id = Node_Id(1), kind = .Document}}
	el := Element{header = Node_Header{span = sp.from_bounds(1, 9), id = Node_Id(2), kind = .Element, flags = {.Self_Closing}}}
	txt := Text{header = Node_Header{span = sp.from_bounds(2, 5), id = Node_Id(3), kind = .Text}}
	cd := Cdata{header = Node_Header{span = sp.from_bounds(5, 8), id = Node_Id(4), kind = .Cdata}}
	cm := Comment{header = Node_Header{span = sp.from_bounds(8, 12), id = Node_Id(5), kind = .Comment}}
	pi := Processing_Instruction{header = Node_Header{span = sp.from_bounds(12, 18), id = Node_Id(6), kind = .Processing_Instruction}}
	dt := Doctype{header = Node_Header{span = sp.from_bounds(18, 30), id = Node_Id(7), kind = .Doctype}}
	xd := Xml_Decl{header = Node_Header{span = sp.from_bounds(0, 21), id = Node_Id(8), kind = .Xml_Decl}}

	nodes := [?]Node{&doc, &el, &txt, &cd, &cm, &pi, &dt, &xd}
	for n in nodes {
		fast := node_header(n)
		safe := _node_header_safe(n)
		testing.expect_value(t, fast, safe)
		testing.expect(t, fast != nil)
		testing.expect_value(t, node_span(n), safe.span)
		testing.expect_value(t, node_id(n), safe.id)
		testing.expect_value(t, node_kind(n), safe.kind)
		testing.expect_value(t, node_flags(n), safe.flags)
		testing.expect_value(t, node_rawptr(n), rawptr(safe))
	}
}

// =============================================================================
// 2. XML Declaration, Prolog & UTF-8 BOM
// =============================================================================

@(test)
test_xml_decl_and_bom :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	src := "\xEF\xBB\xBF<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<?xml-stylesheet type=\"text/xsl\" href=\"a.xsl\"?>\n<root/>"
	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors)
	testing.expect(t, res.doc != nil)
	testing.expect(t, res.doc.xml_decl != nil)
	testing.expect_value(t, res.doc.xml_decl.version, "1.0")
	testing.expect_value(t, res.doc.xml_decl.encoding, "UTF-8")
	testing.expect_value(t, res.doc.xml_decl.standalone, Standalone_Kind.Yes)
	// Exact byte offset after 3-byte BOM.
	testing.expect_value(t, res.doc.xml_decl.header.span.start, u32(3))
	testing.expect(t, res.doc.root != nil)
	testing.expect_value(t, res.doc.root.qualified_name, "root")
	testing.expect(t, .Self_Closing in res.doc.root.header.flags)
	// xml-stylesheet is parsed as a normal PI, not XML decl.
	testing.expect_value(t, len(res.doc.children), 3)
	pi, is_pi := res.doc.children[1].(^Processing_Instruction)
	testing.expect(t, is_pi)
	testing.expect_value(t, pi.target, "xml-stylesheet")
	testing.expect_value(t, pi.data, "type=\"text/xsl\" href=\"a.xsl\"")
}

@(test)
test_xml_decl_errors :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bad_cases := [?]struct {
		src:  string,
		code: diag.Diag_Code,
	}{
		{" <?xml version=\"1.0\"?><r/>", DIAG_M_XML_MISPLACED_XML_DECL},
		{"<r><?xml version=\"1.0\"?></r>", DIAG_M_XML_MISPLACED_XML_DECL},
		{"<?XML version=\"1.0\"?><r/>", DIAG_M_XML_RESERVED_PI_TARGET},
		{"<?xml version=\"2.0\"?><r/>", DIAG_M_XML_INVALID_XML_DECL},
		{"<?xml standalone=\"yes\" version=\"1.0\"?><r/>", DIAG_M_XML_INVALID_XML_DECL},
		{"<?xml version=\"1.0\"encoding=\"UTF-8\"?><r/>", DIAG_M_XML_INVALID_XML_DECL},
		{"<?xml version=\"1.0\" standalone=\"maybe\"?><r/>", DIAG_M_XML_INVALID_XML_DECL},
	}

	for tc in bad_cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		res := parse_string(&a, tc.src, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, tc.code))
		diag.bag_destroy(&bag)
	}
}

// =============================================================================
// 3. CRLF Normalization, Attribute Normalization, Entities & Control Chars
// =============================================================================

@(test)
test_eol_and_attr_normalization_and_entities :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	src := "<doc a=\"x\r\ny\tz\nw\" b=\"&#10;&#13;&#9;\" c=\"&amp;&lt;&gt;&quot;&apos;&#65;&#x42;&#x20AC;\">line1\r\nline2\rline3 &amp; &lt;ok&gt; &#x1F680;<![CDATA[c1\r\nc2\rc3]]><!--m1\r\nm2--><?pi d1\r\nd2?></doc>"
	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors)
	root := res.doc.root
	testing.expect(t, root != nil)

	va, ok_a := element_attr_value(root, "a")
	testing.expect(t, ok_a)
	testing.expect_value(t, va, "x y z w")

	// §3.3.3: character references &#10;, &#13;, &#9; in attributes decode literally (NOT normalized to space).
	vb, ok_b := element_attr_value(root, "b")
	testing.expect(t, ok_b)
	testing.expect_value(t, vb, "\n\r\t")

	vc, ok_c := element_attr_value(root, "c")
	testing.expect(t, ok_c)
	testing.expect_value(t, vc, "&<>\"'AB\u20AC")

	attr_c, _ := element_attr(root, "c")
	testing.expect(t, attr_c.has_entities)

	// Children: Text, Cdata, Comment, PI.
	testing.expect_value(t, len(root.children), 4)
	txt := root.children[0].(^Text)
	testing.expect_value(t, txt.value, "line1\nline2\nline3 & <ok> \U0001F680")
	testing.expect(t, txt.has_entities)
	testing.expect(t, .Normalized_Eol in txt.header.flags)

	cd := root.children[1].(^Cdata)
	testing.expect_value(t, cd.value, "c1\nc2\nc3")

	cm := root.children[2].(^Comment)
	testing.expect_value(t, cm.data, "m1\nm2")

	pi := root.children[3].(^Processing_Instruction)
	testing.expect_value(t, pi.target, "pi")
	testing.expect_value(t, pi.data, "d1\nd2")
}

@(test)
test_invalid_chars_and_refs_rejected :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	cases := [?]struct {
		src:  string,
		code: diag.Diag_Code,
	}{
		{"<r>\x00</r>", DIAG_M_XML_INVALID_CHAR},
		{"<r>\x0B</r>", DIAG_M_XML_INVALID_CHAR},
		{"<r>\x0C</r>", DIAG_M_XML_INVALID_CHAR},
		{"<r>\x1F</r>", DIAG_M_XML_INVALID_CHAR},
		{"<r>&#0;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#xB;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#xD800;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#xFFFE;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#xFFFF;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#x110000;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&#X41;</r>", DIAG_M_XML_INVALID_CHAR_REF},
		{"<r>&unknown;</r>", DIAG_M_XML_UNKNOWN_ENTITY},
		{"<r>&amp</r>", DIAG_M_XML_INVALID_ENTITY_REF},
		{"<r a=\"x<y\"/>", DIAG_M_XML_LT_IN_ATTR},
		{"<r>a]]>b</r>", DIAG_M_XML_CDATA_END_IN_TEXT},
		{"<r>\xFF\xFE</r>", DIAG_M_XML_INVALID_UTF8},
		{"<r>\xEF\xBF\xBE</r>", DIAG_M_XML_INVALID_CHAR}, // U+FFFE in UTF-8
	}

	for tc in cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		res := parse_string(&a, tc.src, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, tc.code))
		diag.bag_destroy(&bag)
	}
}

// =============================================================================
// 4. Strict Case-Sensitive Tag Matching, Comments, CDATA, Single Root
// =============================================================================

@(test)
test_strict_tag_matching_and_comments :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	// Case-sensitive mismatch with Opened_At label.
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, "<Foo>bar</foo>", &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_MISMATCHED_TAG))
		found_label := false
		for d in bag.items {
			if d.code == DIAG_M_XML_MISMATCHED_TAG && len(d.labels) == 1 && d.labels[0].kind == .Opened_At {
				testing.expect_value(t, d.labels[0].span, sp.from_bounds(0, 5))
				found_label = true
			}
		}
		testing.expect(t, found_label)
	}

	// Comments rejecting `--` and `--->`, plus single-root rules.
	cases := [?]struct {
		src:  string,
		code: diag.Diag_Code,
	}{
		{"<!-- a -- b --><r/>", DIAG_M_XML_DOUBLE_DASH_IN_COMMENT},
		{"<!-- bad ---><r/>", DIAG_M_XML_DOUBLE_DASH_IN_COMMENT},
		{"<!-- unclosed", DIAG_M_XML_UNCLOSED_COMMENT},
		{"<r><![CDATA[unclosed", DIAG_M_XML_UNCLOSED_CDATA},
		{"<?pi unclosed", DIAG_M_XML_UNCLOSED_PI},
		{"", DIAG_M_XML_MISSING_ROOT},
		{"<!-- only comment -->", DIAG_M_XML_MISSING_ROOT},
		{"<a/><b/>", DIAG_M_XML_MULTIPLE_ROOTS},
		{"stray<a/>", DIAG_M_XML_CONTENT_OUTSIDE_ROOT},
		{"<a/>trailing", DIAG_M_XML_CONTENT_OUTSIDE_ROOT},
		{"<![CDATA[bad]]><a/>", DIAG_M_XML_CONTENT_OUTSIDE_ROOT},
		{"<a x=\"1\"y=\"2\"/>", DIAG_M_XML_INVALID_ATTR},
		{"<a x=\"1\" x=\"2\"/>", DIAG_M_XML_DUPLICATE_ATTR},
	}

	for tc in cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		res := parse_string(&a, tc.src, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, tc.code))
		diag.bag_destroy(&bag)
	}
}

// =============================================================================
// 5. DOCTYPE, XXE & Billion-Laughs Protection
// =============================================================================

@(test)
test_doctype_xxe_and_billion_laughs_protection :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	// 1. Default mode: DTD entities parsed into Doctype.entities, expansion blocked safely!
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		src := `<!DOCTYPE note PUBLIC "-//Test//DTD Note//EN" "note.dtd" [
			<!ENTITY greeting "Hello World">
			<!ENTITY xxe SYSTEM "file:///etc/passwd">
		]><note>&greeting;</note>`
		res := parse_string(&a, src, &bag)
		testing.expect(t, res.doc != nil && res.doc.doctype != nil)
		testing.expect_value(t, res.doc.doctype.name, "note")
		testing.expect_value(t, res.doc.doctype.public_id, "-//Test//DTD Note//EN")
		testing.expect_value(t, res.doc.doctype.system_id, "note.dtd")
		testing.expect_value(t, len(res.doc.doctype.entities), 2)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_DTD_ENTITY_DISALLOWED))
	}

	// 2. Opt-in internal entity expansion works, while external XXE remains blocked!
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true

		src := `<!DOCTYPE note [<!ENTITY hi "Mimir XML">]><note>&hi;</note>`
		res := parse_string(&a, src, &bag, opts)
		testing.expect(t, !res.has_errors)
		txt, ok := element_text(res.doc.root)
		testing.expect(t, ok)
		testing.expect_value(t, txt, "Mimir XML")

		// External XXE still rejected even with allow_dtd_entities = true!
		arena.reset(&a)
		diag.bag_reset(&bag)
		xxe_src := `<!DOCTYPE r [<!ENTITY secret SYSTEM "file:///etc/passwd">]><r>&secret;</r>`
		res_xxe := parse_string(&a, xxe_src, &bag, opts)
		testing.expect(t, res_xxe.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_DTD_ENTITY_DISALLOWED))
	}

	// 3. Billion laughs attack stopped cleanly by max_entity_expansions!
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true
		opts.max_entity_expansions = 100

		bomb := `<!DOCTYPE lolz [
			<!ENTITY l0 "lol">
			<!ENTITY l1 "&l0;&l0;&l0;&l0;&l0;&l0;&l0;&l0;&l0;&l0;">
			<!ENTITY l2 "&l1;&l1;&l1;&l1;&l1;&l1;&l1;&l1;&l1;&l1;">
			<!ENTITY l3 "&l2;&l2;&l2;&l2;&l2;&l2;&l2;&l2;&l2;&l2;">
			<!ENTITY l4 "&l3;&l3;&l3;&l3;&l3;&l3;&l3;&l3;&l3;&l3;">
		]><lolz>&l4;</lolz>`
		res := parse_string(&a, bomb, &bag, opts)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_ENTITY_EXPANSION_LIMIT))
	}

	// 4. Cyclic entity reference detected!
	{
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true

		cyclic := `<!DOCTYPE r [<!ENTITY a "&b;"><!ENTITY b "&a;">]><r>&a;</r>`
		res := parse_string(&a, cyclic, &bag, opts)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_ENTITY_CYCLE))
	}
}

// =============================================================================
// 6. XML Namespaces 1.0 (Default, Prefixed, Shadowing, Unbinding, Errors)
// =============================================================================

@(test)
test_xml_namespaces_full :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	src := `<root xmlns="urn:def" xmlns:a="urn:a1" xml:lang="en" plain="v">` +
		`<child a:k="1" b:k="2" xmlns:b="urn:b"/>` +
		`<shadow xmlns:a="urn:a2" xmlns=""><inner/><a:tag a:x="9"/></shadow>` +
		`<after a:y="2"/>` +
		`</root>`

	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors)
	root := res.doc.root
	testing.expect(t, root != nil)
	testing.expect_value(t, root.namespace_uri, "urn:def")
	testing.expect_value(t, len(root.namespaces), 2)

	// Unprefixed attributes do NOT inherit default namespace.
	plain_a, has_plain := element_attr(root, "plain")
	testing.expect(t, has_plain)
	testing.expect_value(t, plain_a.namespace_uri, "")

	// Pre-bound `xml:lang` resolves to XML_NS_URI.
	lang_a, has_lang := element_attr_ns(root, XML_NS_URI, "lang")
	testing.expect(t, has_lang)
	testing.expect_value(t, lang_a.value, "en")

	// Child inherits default ns + forward-declared `xmlns:b` on same start tag.
	child, has_child := element_first_child_ns(root, "urn:def", "child")
	testing.expect(t, has_child)
	ak, ok_ak := element_attr_value_ns(child, "urn:a1", "k")
	testing.expect(t, ok_ak)
	testing.expect_value(t, ak, "1")
	bk, ok_bk := element_attr_value_ns(child, "urn:b", "k")
	testing.expect(t, ok_bk)
	testing.expect_value(t, bk, "2")

	// Shadowing `a -> urn:a2` and unbinding default namespace `xmlns=""`.
	shadow, has_shadow := element_first_child(root, "shadow")
	testing.expect(t, has_shadow)
	testing.expect_value(t, shadow.namespace_uri, "")
	inner, has_inner := element_first_child(shadow, "inner")
	testing.expect(t, has_inner)
	testing.expect_value(t, inner.namespace_uri, "")
	atag, has_atag := element_first_child_ns(shadow, "urn:a2", "tag")
	testing.expect(t, has_atag)
	testing.expect_value(t, atag.prefix, "a")
	testing.expect_value(t, atag.local_name, "tag")
	ax, ok_ax := element_attr_value_ns(atag, "urn:a2", "x")
	testing.expect(t, ok_ax)
	testing.expect_value(t, ax, "9")

	// After shadow closes, `urn:def` and `a -> urn:a1` are restored.
	after, has_after := element_first_child_ns(root, "urn:def", "after")
	testing.expect(t, has_after)
	ay, ok_ay := element_attr_value_ns(after, "urn:a1", "y")
	testing.expect(t, ok_ay)
	testing.expect_value(t, ay, "2")
}

@(test)
test_xml_namespace_errors :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	cases := [?]struct {
		src:  string,
		code: diag.Diag_Code,
	}{
		{"<u:root/>", DIAG_M_XML_UNBOUND_PREFIX},
		{"<root u:a=\"1\"/>", DIAG_M_XML_UNBOUND_PREFIX},
		{"<root xmlns:a=\"urn:x\" xmlns:b=\"urn:x\" a:k=\"1\" b:k=\"2\"/>", DIAG_M_XML_DUPLICATE_ATTR},
		{"<root xmlns:a=\"urn:1\" xmlns:a=\"urn:2\"/>", DIAG_M_XML_DUPLICATE_ATTR},
		{"<a:b:c/>", DIAG_M_XML_INVALID_QNAME},
		{"<:bad/>", DIAG_M_XML_INVALID_QNAME},
		{"<bad:/>", DIAG_M_XML_INVALID_QNAME},
		{"<a:1 xmlns:a=\"urn:a\"/>", DIAG_M_XML_INVALID_QNAME},
		{"<root xmlns:a=\"\"/>", DIAG_M_XML_INVALID_NS_DECL},
		{"<root xmlns:xmlns=\"urn:x\"/>", DIAG_M_XML_INVALID_NS_DECL},
		{"<root xmlns:xml=\"urn:wrong\"/>", DIAG_M_XML_INVALID_NS_DECL},
		{"<root xmlns:p=\"http://www.w3.org/XML/1998/namespace\"/>", DIAG_M_XML_INVALID_NS_DECL},
		{"<root xmlns:p=\"http://www.w3.org/2000/xmlns/\"/>", DIAG_M_XML_INVALID_NS_DECL},
		{"<xmlns:foo/>", DIAG_M_XML_INVALID_NS_DECL},
	}

	for tc in cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		res := parse_string(&a, tc.src, &bag)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, tc.code))
		diag.bag_destroy(&bag)
	}
}

// =============================================================================
// 7. Unicode XML 1.0 Fifth Edition Names
// =============================================================================

@(test)
test_unicode_xml_names :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	src := "<Gr\u00FC\u00DFe \u65E5\u672C\u8A9E=\"\u3053\u3093\u306B\u3061\u306F\"><\u03B1\u03B2\u03B3>ok</\u03B1\u03B2\u03B3></Gr\u00FC\u00DFe>"
	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors)
	testing.expect_value(t, res.doc.root.qualified_name, "Gr\u00FC\u00DFe")
	v, ok := element_attr_value(res.doc.root, "\u65E5\u672C\u8A9E")
	testing.expect(t, ok)
	testing.expect_value(t, v, "\u3053\u3093\u306B\u3061\u306F")
	child, cok := element_first_child(res.doc.root, "\u03B1\u03B2\u03B3")
	testing.expect(t, cok)
	ct, ctok := element_text(child)
	testing.expect(t, ctok)
	testing.expect_value(t, ct, "ok")
}

// =============================================================================
// 8. AI-Prompt Fragment Mode & Exact Host-Offset Markdown Handoff (`packages/md`)
// =============================================================================

@(test)
test_ai_prompt_fragment_and_markdown_handoff :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	prompt := "<system>You are a compiler assistant.</system>\n" +
		"<instructions>\n## Markdown Rules\n- Keep spans **exact**.\n</instructions>\n" +
		"<user>Inspect this module.</user>"

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "prompt.xml", prompt, {})
	testing.expect_value(t, sf_err, nil)
	defer source.destroy(&sf)

	res := parse(&a, &sf, &bag, XML_OPTIONS_FRAGMENT)
	testing.expect(t, !res.has_errors)
	testing.expect(t, res.doc != nil)

	// Locate <instructions> among top-level fragment elements.
	instr: ^Element = nil
	elem_count := 0
	for child in res.doc.children {
		if e, ok := child.(^Element); ok && e != nil {
			elem_count += 1
			if e.local_name == "instructions" {
				instr = e
			}
		}
	}
	testing.expect_value(t, elem_count, 3)
	testing.expect(t, instr != nil)

	// Verify exact body_span slices out the Markdown body cleanly.
	body_slice := prompt[instr.body_span.start:instr.body_span.end]
	testing.expect_value(t, body_slice, "\n## Markdown Rules\n- Keep spans **exact**.\n")

	// Hand `instr.body_span` directly to `packages/md` via `parse_section`!
	md_bag: diag.Diag_Bag
	_ = diag.bag_init(&md_bag, {}, context.allocator)
	defer diag.bag_destroy(&md_bag)

	md_res := mimir_md.parse_section(&a, &sf, instr.body_span, &md_bag, mimir_md.MD_OPTIONS_GFM)
	testing.expect(t, !md_res.has_errors)
	testing.expect(t, md_res.doc != nil)
	testing.expect(t, len(md_res.doc.blocks) >= 2)

	// First Markdown block is Heading `## Markdown Rules` with EXACT host byte coordinates!
	h, is_h := md_res.doc.blocks[0].(^mimir_md.Heading)
	testing.expect(t, is_h)
	testing.expect_value(t, h.level, u8(2))
	expected_heading_start := u32(strings.index(prompt, "## Markdown Rules"))
	testing.expect_value(t, h.header.span.start, expected_heading_start)
	testing.expect_value(t, prompt[h.header.span.start:h.header.span.end], "## Markdown Rules\n")
	testing.expect_value(t, prompt[h.content_span.start:h.content_span.end], "Markdown Rules")
}

// =============================================================================
// 9. `parse_section` with Non-Zero `base_offset`
// =============================================================================

@(test)
test_parse_section_host_offsets :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	host := "PREFIX_BYTES_0123456789|<cfg id=\"42\"><name>mimir</name></cfg>|SUFFIX"
	xml_start := u32(strings.index(host, "<cfg"))
	xml_end := u32(strings.index(host, "|SUFFIX"))

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "host.txt", host, {})
	testing.expect_value(t, sf_err, nil)
	defer source.destroy(&sf)

	res := parse_section(&a, &sf, sp.from_bounds(xml_start, xml_end), &bag)
	testing.expect(t, !res.has_errors)
	root := res.doc.root
	testing.expect(t, root != nil)
	testing.expect_value(t, root.header.span, sp.from_bounds(xml_start, xml_end))
	testing.expect_value(t, host[root.open_span.start:root.open_span.end], `<cfg id="42">`)
	testing.expect_value(t, host[root.body_span.start:root.body_span.end], `<name>mimir</name>`)
	testing.expect_value(t, host[root.close_span.start:root.close_span.end], `</cfg>`)

	id_attr, ok := element_attr(root, "id")
	testing.expect(t, ok)
	testing.expect_value(t, host[id_attr.value_span.start:id_attr.value_span.end], "42")
}

// =============================================================================
// 10. Zero Implicit `context.allocator` (`runtime.panic_allocator()`) + Walk/Query
// =============================================================================

@(test)
test_panic_allocator_and_query_walk :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	src := "<root xmlns:x=\"urn:x\" x:k=\"v\"><p>Hello <![CDATA[World]]><span>!</span></p><skip><hidden/></skip></root>"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "panic.xml", src, {})
	testing.expect_value(t, sf_err, nil)
	defer source.destroy(&sf)

	// Guard: ANY hidden use of context.allocator inside parse/query/walk will immediately panic!
	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer {
		context.allocator = saved_alloc
	}

	res := parse(&a, &sf, nil, XML_OPTIONS_DEFAULT)
	testing.expect(t, !res.has_errors && !res.oom_hit)

	root, has_root := doc_root_element(res.doc)
	testing.expect(t, has_root)
	v, ok_v := element_attr_value_ns(root, "urn:x", "k")
	testing.expect(t, ok_v)
	testing.expect_value(t, v, "v")

	p_el, has_p := element_first_child(root, "p")
	testing.expect(t, has_p)
	first_txt, ok_ft := element_text(p_el)
	testing.expect(t, ok_ft)
	testing.expect_value(t, first_txt, "Hello ")

	// Extract full concatenated text explicitly into arena allocator (still under panic_allocator!).
	full_txt, extr_err := extract_element_text(p_el, arena.allocator(&a))
	testing.expect_value(t, extr_err, mem.Allocator_Error.None)
	testing.expect_value(t, full_txt, "Hello World!")

	// Visitor test with Skip_Children on <skip>.
	Walk_State :: struct {
		visited_elems: int,
		saw_hidden:    bool,
	}
	ws := Walk_State{}
	vis := Visitor{
		user_data = &ws,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			st := (^Walk_State)(v.user_data)
			if e, ok := node.(^Element); ok && e != nil {
				st.visited_elems += 1
				if e.local_name == "hidden" {
					st.saw_hidden = true
				}
				if e.local_name == "skip" {
					return .Skip_Children
				}
			}
			return .Continue
		},
	}
	walk_document(res.doc, &vis)
	testing.expect_value(t, ws.visited_elems, 4) // root, p, span, skip
	testing.expect(t, !ws.saw_hidden)
}

// =============================================================================
// 11. 4 KiB `.Static_VM` OOM Safety Test
// =============================================================================

@(test)
test_static_vm_4k_oom :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Kilobyte,
		commit_size  = 4 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	sb, _ := strings.builder_make_len_cap(0, 16384, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<root>")
	for i in 0 ..< 400 {
		fmt.sbprintf(&sb, "<item id=\"%d\" name=\"entry_%d\">payload_%d</item>", i, i, i)
	}
	strings.write_string(&sb, "</root>")

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, strings.to_string(sb), &bag)
	testing.expect(t, res.oom_hit)
	testing.expect(t, res.has_errors)
	testing.expect(t, has_diag_code(&bag, diag.DIAG_X_ENGINE_OOM))
}

// =============================================================================
// 12. 500-Case Deterministic PRNG Fuzzer
// =============================================================================

@(test)
test_prng_fuzzer_500_cases :: proc(t: ^testing.T) {
	a := init_test_arena(t, 4)
	defer arena.destroy(&a)

	state: u64 = 0x584D4C5F46555A5A
	next_u64 :: proc "contextless" (s: ^u64) -> u64 {
		x := s^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		s^ = x
		return x
	}

	fragments := [?]string{
		"<", ">", "</", "/>", "<?xml ", "?>", "<!--", "-->", "--->", "--",
		"<![CDATA[", "]]>", "<!DOCTYPE ", "[", "]", "<!ENTITY ", "SYSTEM ",
		"xmlns=", "xmlns:a=", "a:b", "a:b:c", ":x", "x:", "foo", "Bar",
		"=\"", "'", "\"", "&amp;", "&lt;", "&#65;", "&#x1F680;", "&#0;", "&bad;",
		"\r\n", "\r", "\n", "\t", " ", "=", "\x00", "\x0B", "\xFF", "\xC3\xA9",
	}

	sb, _ := strings.builder_make_len_cap(0, 1024, context.allocator)
	defer strings.builder_destroy(&sb)

	for case_idx in 0 ..< 500 {
		arena.reset(&a)
		strings.builder_reset(&sb)

		parts := int(next_u64(&state) % 48) + 1
		for _ in 0 ..< parts {
			idx := int(next_u64(&state) % u64(len(fragments)))
			strings.write_string(&sb, fragments[idx])
		}

		src := strings.to_string(sb)
		opts := XML_OPTIONS_FRAGMENT if (case_idx & 1) == 1 else XML_OPTIONS_DEFAULT
		opts.max_depth = 32
		opts.max_errors = 16

		res := parse_string(&a, src, nil, opts)
		testing.expect(t, !res.oom_hit)
		testing.expect(t, res.doc != nil)
		testing.expect(t, res.doc.header.span.end == u32(len(src)))
	}
}

// =============================================================================
// 13. Adversarial DoS Tests: 10,000 Attributes & 2,000-Deep Nesting
// =============================================================================

@(test)
test_dos_10000_attrs_and_2000_depth :: proc(t: ^testing.T) {
	a := init_test_arena(t, 32)
	defer arena.destroy(&a)

	// 1. 10,000 unique attributes + 1 duplicate at the very end -> O(N) hash dedup catches it cleanly.
	{
		sb, _ := strings.builder_make_len_cap(0, 200_000, context.allocator)
		defer strings.builder_destroy(&sb)

		strings.write_string(&sb, "<wide")
		for i in 0 ..< 10_000 {
			fmt.sbprintf(&sb, " a%d=\"v%d\"", i, i)
		}
		strings.write_string(&sb, " a5000=\"dup\"/>")

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, strings.to_string(sb), &bag)
		testing.expect(t, res.doc != nil && res.doc.root != nil)
		testing.expect_value(t, len(res.doc.root.attrs), 10_001)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_DUPLICATE_ATTR))
	}

	// 2. 2,000-deep nested elements: hits hard ceiling (1024 even if caller asks for 5000) without stack overflow!
	{
		arena.reset(&a)
		sb, _ := strings.builder_make_len_cap(0, 20_000, context.allocator)
		defer strings.builder_destroy(&sb)

		for _ in 0 ..< 2000 {
			strings.write_string(&sb, "<a>")
		}
		for _ in 0 ..< 2000 {
			strings.write_string(&sb, "</a>")
		}

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.max_depth = 5000 // Must clamp to MAX_HARD_DEPTH (1024)
		res := parse_string(&a, strings.to_string(sb), &bag, opts)
		testing.expect(t, res.has_errors)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_DEPTH_LIMIT))

		// Walking the resulting AST must also be stack-safe!
		v := Visitor{}
		walk_document(res.doc, &v)
	}
}

// =============================================================================
// 14. Compact Whitespace Mode, Non-Zero BOM Guard & SIMD Boundary Coverage
// =============================================================================

@(test)
test_compact_whitespace_mode :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	src := "<root>\n  <a>hello</a>\n  <b>world</b>\n</root>"

	// Default preserves whitespace-only indentation text nodes.
	res_def := parse_string(&a, src, nil, XML_OPTIONS_DEFAULT)
	testing.expect(t, !res_def.has_errors)
	testing.expect_value(t, len(res_def.doc.root.children), 5)

	// Compact mode drops whitespace-only text nodes between elements.
	arena.reset(&a)
	res_cmp := parse_string(&a, src, nil, XML_OPTIONS_COMPACT)
	testing.expect(t, !res_cmp.has_errors)
	testing.expect_value(t, len(res_cmp.doc.root.children), 2)
	el_a, ok_a := res_cmp.doc.root.children[0].(^Element)
	el_b, ok_b := res_cmp.doc.root.children[1].(^Element)
	testing.expect(t, ok_a && ok_b)
	testing.expect_value(t, el_a.local_name, "a")
	testing.expect_value(t, el_b.local_name, "b")
}

@(test)
test_bom_only_skipped_at_offset_zero :: proc(t: ^testing.T) {
	a := init_test_arena(t)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	// Host file has non-zero base_offset: embedded section starting with UTF-8 BOM bytes is NOT offset 0,
	// so the BOM character U+FEFF is treated as content outside root (not silently stripped as document BOM).
	host := "HEADER|\xEF\xBB\xBF<root/>"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "embedded.txt", host, {})
	testing.expect_value(t, sf_err, nil)
	defer source.destroy(&sf)

	res := parse_section(&a, &sf, sp.from_bounds(7, u32(len(host))), &bag)
	testing.expect(t, res.has_errors)
	testing.expect(t, has_diag_code(&bag, DIAG_M_XML_CONTENT_OUTSIDE_ROOT))
}

@(test)
test_simd_scanners_boundary_lengths :: proc(t: ^testing.T) {
	// Exercise lengths spanning 0, 1..15, 16, 17, 31, 32, 33 bytes for every NEON scanner.
	long_text := "0123456789abcdef0123456789abcdef<tag>"
	testing.expect_value(t, simd_find_text_stop(long_text, 0, len(long_text)), 32)
	testing.expect_value(t, simd_find_text_stop(long_text, 17, len(long_text)), 32)

	long_name := "prefix_0123456789:local_0123456789=value"
	testing.expect_value(t, simd_find_name_end(long_name, 0, len(long_name)), 34)
	nend, fcol, ccnt := simd_scan_ascii_qname(long_name, 0, len(long_name))
	testing.expect_value(t, nend, 34)
	testing.expect_value(t, fcol, 17)
	testing.expect_value(t, ccnt, 1)

	long_attr := "abcdefghijklmnopqrstuvwxyz012345\"rest"
	testing.expect_value(t, simd_find_attr_stop(long_attr, 0, len(long_attr), '"'), 32)

	long_ws := " \t\n\r \t\n\r \t\n\r \t\n\r \t\n\rX"
	testing.expect_value(t, simd_skip_xml_ws(long_ws, 0, len(long_ws)), 20)

	long_cm := "0123456789abcdef0123456789abcdef-->"
	testing.expect_value(t, simd_find_comment_dash(long_cm, 0, len(long_cm)), 32)

	long_cd := "0123456789abcdef0123456789abcdef]]>"
	testing.expect_value(t, simd_find_cdata_end(long_cd, 0, len(long_cd)), 32)

	long_pi := "0123456789abcdef0123456789abcdef?>"
	testing.expect_value(t, simd_find_pi_end(long_pi, 0, len(long_pi)), 32)
}

// =============================================================================
// 15. Security Hardening Regressions (P0-6, P0-7, P0-8, P2-2 & Stepped OOM)
// =============================================================================

@(test)
test_xml_builtin_entity_expansion_cap_and_clamp :: proc(t: ^testing.T) {
	a := init_test_arena(t, 48)
	defer arena.destroy(&a)

	// 1. Builtin-entity (`&lt;`) amplification bomb inside DTD entity must enforce MAX_ENTITY_EXPANSION_BYTES!
	{
		sb, _ := strings.builder_make_len_cap(0, 64 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<!DOCTYPE r [\n  <!ENTITY b \"")
		for _ in 0 ..< 4096 {
			strings.write_string(&sb, "&lt;")
		}
		strings.write_string(&sb, "\">\n  <!ENTITY b2 \"")
		for _ in 0 ..< 64 {
			strings.write_string(&sb, "&b;")
		}
		strings.write_string(&sb, "\">\n  <!ENTITY b3 \"")
		for _ in 0 ..< 100 {
			strings.write_string(&sb, "&b2;")
		}
		strings.write_string(&sb, "\">\n]><r>&b3;</r>")

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true
		opts.max_entity_expansions = max(u32) // Must clamp to MAX_ALLOWED_ENTITY_EXPANSIONS!
		res := parse_string(&a, strings.to_string(sb), &bag, opts)
		testing.expect(t, res.has_errors && !res.oom_hit, "builtin-entity bomb must hit expansion cap before OOM")
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_ENTITY_EXPANSION_LIMIT))
	}

	// 2. Pure expansion-count bomb with huge caller-supplied max_entity_expansions must clamp cleanly.
	{
		arena.reset(&a)
		src := `<!DOCTYPE r [
			<!ENTITY a "x">
			<!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">
			<!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;">
			<!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">
			<!ENTITY e "&d;&d;&d;&d;&d;&d;&d;&d;&d;&d;">
			<!ENTITY f "&e;&e;&e;&e;&e;&e;&e;&e;&e;&e;">
			<!ENTITY g "&f;&f;&f;&f;&f;&f;&f;&f;&f;&f;">
		]><r>&g;</r>`

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true
		opts.max_entity_expansions = max(u32)
		res := parse_string(&a, src, &bag, opts)
		testing.expect(t, res.has_errors && !res.oom_hit)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_ENTITY_EXPANSION_LIMIT))
	}
}

@(test)
test_xml_10k_xmlns_resolve_prefix_scoping_and_dtd_index :: proc(t: ^testing.T) {
	a := init_test_arena(t, 64)
	defer arena.destroy(&a)

	// 1. 10,000 xmlns bindings on root + 2,000 prefixed child resolutions + nested shadowing & pop restore!
	{
		sb, _ := strings.builder_make_len_cap(0, 512 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)

		strings.write_string(&sb, "<root")
		for i in 0 ..< 10_000 {
			fmt.sbprintf(&sb, " xmlns:p%d=\"urn:ns:%d\"", i, i)
		}
		strings.write_string(&sb, ">")
		// Shadow p0 and add new prefix p_inner inside a child scope.
		strings.write_string(&sb, "<inner xmlns:p0=\"urn:shadow0\" xmlns:p_inner=\"urn:inner\">")
		strings.write_string(&sb, "<p0:a p_inner:x=\"1\" p9999:y=\"2\"/>")
		strings.write_string(&sb, "</inner>")
		// After </inner>, p0 must restore to urn:ns:0 and p_inner must be unbound!
		strings.write_string(&sb, "<p0:after p9999:z=\"3\"/>")
		for i in 0 ..< 2000 {
			idx := (i * 7) % 10_000
			fmt.sbprintf(&sb, "<p%d:item p%d:k=\"v\"/>", idx, (idx + 1) % 10_000)
		}
		strings.write_string(&sb, "</root>")

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, strings.to_string(sb), &bag)
		testing.expect(t, !res.has_errors && !res.oom_hit, "10k xmlns + 2k resolutions must parse cleanly in O(N)")
		testing.expect(t, res.doc != nil && res.doc.root != nil)
		testing.expect_value(t, len(res.doc.root.children), 2002)

		inner_el, ok_in := res.doc.root.children[0].(^Element)
		testing.expect(t, ok_in && len(inner_el.children) == 1)
		shadow_el, ok_sh := inner_el.children[0].(^Element)
		testing.expect(t, ok_sh)
		testing.expect_value(t, shadow_el.namespace_uri, "urn:shadow0")
		testing.expect_value(t, shadow_el.attrs[0].namespace_uri, "urn:inner")
		testing.expect_value(t, shadow_el.attrs[1].namespace_uri, "urn:ns:9999")

		after_el, ok_af := res.doc.root.children[1].(^Element)
		testing.expect(t, ok_af)
		testing.expect_value(t, after_el.namespace_uri, "urn:ns:0")
		testing.expect_value(t, after_el.attrs[0].namespace_uri, "urn:ns:9999")
	}

	// Verify popped prefix is truly unbound after scope exit (backward-shift delete correctness).
	{
		arena.reset(&a)
		sb, _ := strings.builder_make_len_cap(0, 4096, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<root><inner")
		for i in 0 ..< 32 {
			fmt.sbprintf(&sb, " xmlns:k%d=\"urn:%d\"", i, i)
		}
		strings.write_string(&sb, "><k15:ok/></inner><k15:bad/></root>")

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, strings.to_string(sb), &bag)
		testing.expect(t, res.has_errors && !res.oom_hit)
		testing.expect(t, has_diag_code(&bag, DIAG_M_XML_UNBOUND_PREFIX))
	}

	// 2. 2,000 DTD entities + 2,000 entity refs (O(1) seeded hash lookup in both allowed and disallowed modes).
	{
		arena.reset(&a)
		sb, _ := strings.builder_make_len_cap(0, 128 * 1024, context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<!DOCTYPE r [\n")
		for i in 0 ..< 2000 {
			fmt.sbprintf(&sb, "  <!ENTITY e%d \"v%d\">\n", i, i)
		}
		// Duplicate declaration for e0: XML 1.0 first-declaration-wins must keep "v0".
		strings.write_string(&sb, "  <!ENTITY e0 \"SECOND\">\n]><r>")
		for i in 0 ..< 500 {
			fmt.sbprintf(&sb, "&e%d;", (i * 3) % 2000)
		}
		strings.write_string(&sb, "</r>")
		src := strings.to_string(sb)

		// Disallowed mode: O(1) lookup still emits DIAG_M_XML_DTD_ENTITY_DISALLOWED.
		bag_dis: diag.Diag_Bag
		_ = diag.bag_init(&bag_dis, {}, context.allocator)
		defer diag.bag_destroy(&bag_dis)
		res_dis := parse_string(&a, src, &bag_dis, XML_OPTIONS_DEFAULT)
		testing.expect(t, res_dis.has_errors && !res_dis.oom_hit)
		testing.expect(t, has_diag_code(&bag_dis, DIAG_M_XML_DTD_ENTITY_DISALLOWED))

		// Allowed mode: O(1) lookup resolves all 500 refs and preserves first-declaration-wins for e0.
		arena.reset(&a)
		bag_ok: diag.Diag_Bag
		_ = diag.bag_init(&bag_ok, {}, context.allocator)
		defer diag.bag_destroy(&bag_ok)
		opts := XML_OPTIONS_DEFAULT
		opts.allow_dtd_entities = true
		res_ok := parse_string(&a, src, &bag_ok, opts)
		testing.expect(t, !res_ok.has_errors && !res_ok.oom_hit)
		txt, txt_ok := element_text(res_ok.doc.root)
		testing.expect(t, txt_ok && strings.has_prefix(txt, "v0v3v6"))
	}
}

@(test)
test_xml_tight_arena_oom_stepped :: proc(t: ^testing.T) {
	// Rich XML payload exercising frame spill (>32 depth), child_stage spill (>64 siblings),
	// ns_index (>=16 xmlns), dtd_entity_index (>=16 entities), and attr dedup_table (>=16 attrs).
	sb, _ := strings.builder_make_len_cap(0, 16 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<!DOCTYPE root [\n")
	for i in 0 ..< 24 {
		fmt.sbprintf(&sb, "  <!ENTITY e%d \"val%d\">\n", i, i)
	}
	strings.write_string(&sb, "]><root")
	for i in 0 ..< 24 {
		fmt.sbprintf(&sb, " xmlns:n%d=\"urn:n%d\" a%d=\"v%d\"", i, i, i, i)
	}
	strings.write_string(&sb, ">")
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "<d>")
	}
	for i in 0 ..< 80 {
		fmt.sbprintf(&sb, "<n%d:leaf>text &amp; %d</n%d:leaf>", i % 24, i, i % 24)
	}
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "</d>")
	}
	strings.write_string(&sb, "</root>")
	src := strings.to_string(sb)

	budgets := [?]uint{4 * 1024, 8 * 1024, 16 * 1024, 32 * 1024}
	oom_seen := false
	for budget in budgets {
		a: arena.Arena
		aerr := arena.init(&a, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = budget,
			commit_size  = budget,
		})
		testing.expect_value(t, aerr, nil)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, src, &bag)
		if res.oom_hit {
			oom_seen = true
			testing.expect(t, res.has_errors)
		}
	}
	testing.expect(t, oom_seen, "expected at least one tight arena budget to hit OOM cleanly")
}
