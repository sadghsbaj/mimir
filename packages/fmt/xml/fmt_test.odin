#+vet explicit-allocators
package fmt_xml

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import xml "../../xml"

// =============================================================================
// Test Fixtures
// =============================================================================

@(private = "file")
FIXTURE_MAVEN_POM :: `<?xml version="1.0" encoding="UTF-8"?>
<!-- Project Object Model -->
<project xmlns="http://maven.apache.org/POM/4.0.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd">
<modelVersion>4.0.0</modelVersion>
<groupId>dev.mimir</groupId>
<artifactId>mimir-core</artifactId>
<version>1.0.0-SNAPSHOT</version>

<dependencies>
<!-- Core runtime -->
<dependency><groupId>org.slf4j</groupId><artifactId>slf4j-api</artifactId><version>2.0.12</version></dependency>
<dependency>
<groupId>junit</groupId>
<artifactId>junit</artifactId>
<scope>test</scope>
</dependency>
</dependencies>
</project>`

@(private = "file")
FIXTURE_SVG_ICON :: `<?xml version="1.0" encoding="UTF-8"?>
<svg width="24" xmlns="http://www.w3.org/2000/svg" height="24" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 24 24" fill="none">
<defs>
<linearGradient id="grad" x1="0%" y1="0%" x2="100%" y2="100%">
<stop offset="0%" stop-color="#0ea5e9"></stop>
<stop offset="100%" stop-color="#6366f1"/>
</linearGradient>
<path id="bolt" d="M13 2L3 14h9l-1 8 10-12h-9l1-8z"></path>
</defs>
<use xlink:href="#bolt" fill="url(#grad)"/>
</svg>`

@(private = "file")
FIXTURE_RSS_ATOM :: `<?xml version="1.0" encoding="UTF-8"?>
<?xml-stylesheet type="text/xsl" href="/rss.xsl"?>
<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
<channel>
<title>Mimir Releases &amp; News</title>
<link>https://example.com/feed</link>
<atom:link href="https://example.com/feed.xml" rel="self" type="application/rss+xml"></atom:link>
<item>
<title>Release 0.1</title>
<description><![CDATA[<p>Hello &amp; welcome to <b>Mimir</b>!</p>]]></description>
<content>
<![CDATA[
line 1
  line 2 <raw> & untouched
]]>
</content>
</item>
</channel>
</rss>`

@(private = "file")
FIXTURE_DOCTYPE_PI :: `<?xml version="1.0" encoding="UTF-8" standalone="no"?>
<?target-pi mode="strict" flag="on"?>
<!DOCTYPE note SYSTEM "Note.dtd">
<!-- Top-level comment before root -->
<note id='n1'>
<?inner-pi keep="yes"?>
<to>Alice &amp; Bob</to>
<from>Mimir</from>
<body>Don&apos;t forget the meeting!</body>
</note>
<!-- Trailing comment after root -->`

@(private = "file")
FIXTURE_MIXED_CONTENT :: `<article>
<p>Hello <b>world</b>.</p>
<p>Click <a   href='https://example.com'  title="AT&amp;T &lt;3" >here</a> for <em>more</em> info!</p>
<p>Prefix <![CDATA[a < b]]> suffix and <!-- inline note --><span>end</span>.</p>
</article>`

@(private = "file")
FIXTURE_XML_SPACE_PRESERVE :: `<doc>
<pre xml:space="preserve">  line 1
    <b>indented</b>  trailing  
  <!-- comment inside preserve -->
</pre>
<code xml:space="preserve">   </code>
<empty xml:space="preserve"></empty>
</doc>`

@(private = "file")
FIXTURE_IGNORE_DIRECTIVE :: `<root>
<!-- mimir-fmt-ignore -->
<raw   b='2'   a = "1" ><nested  x="y"><!-- inner comment --></nested></raw>
<formatted   a='1'  b="2"></formatted>
<only-comment><!-- keep me --></only-comment>
</root>`

// =============================================================================
// Semantic Equivalence & Round-Trip Helpers
// =============================================================================

@(private = "file")
make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * 1024 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
is_ignorable_ws :: proc(n: xml.Node) -> bool {
	if t, ok := n.(^xml.Text); ok && t != nil {
		return (.Whitespace_Only in t.header.flags) && !t.has_entities
	}
	return false
}

@(private = "file")
collect_semantic_nodes :: proc(nodes: []xml.Node, preserve_ws: bool, alloc: mem.Allocator) -> [dynamic]xml.Node {
	out: [dynamic]xml.Node
	out.allocator = alloc
	for n in nodes {
		if !preserve_ws && is_ignorable_ws(n) {
			continue
		}
		append(&out, n)
	}
	return out
}

@(private = "file")
assert_nodes_semantically_equal :: proc(
	t: ^testing.T,
	orig: []xml.Node,
	fmtd: []xml.Node,
	preserve_ws: bool,
	alloc: mem.Allocator,
) {
	a := collect_semantic_nodes(orig, preserve_ws, alloc)
	defer delete(a)
	b := collect_semantic_nodes(fmtd, preserve_ws, alloc)
	defer delete(b)

	testing.expect_value(t, len(b), len(a))
	if len(a) != len(b) {
		return
	}

	for i in 0 ..< len(a) {
		ka := xml.node_kind(a[i])
		kb := xml.node_kind(b[i])
		testing.expect_value(t, kb, ka)
		if ka != kb {
			return
		}

		#partial switch na in a[i] {
		case ^xml.Xml_Decl:
			nb := b[i].(^xml.Xml_Decl)
			testing.expect_value(t, nb.version, na.version)
			testing.expect_value(t, nb.encoding, na.encoding)
			testing.expect_value(t, nb.standalone, na.standalone)
		case ^xml.Doctype:
			nb := b[i].(^xml.Doctype)
			testing.expect_value(t, nb.name, na.name)
			testing.expect_value(t, nb.public_id, na.public_id)
			testing.expect_value(t, nb.system_id, na.system_id)
		case ^xml.Processing_Instruction:
			nb := b[i].(^xml.Processing_Instruction)
			testing.expect_value(t, nb.target, na.target)
			testing.expect_value(t, nb.data, na.data)
		case ^xml.Comment:
			nb := b[i].(^xml.Comment)
			testing.expect_value(t, nb.data, na.data)
		case ^xml.Cdata:
			nb := b[i].(^xml.Cdata)
			testing.expect_value(t, nb.value, na.value)
		case ^xml.Text:
			nb := b[i].(^xml.Text)
			testing.expect_value(t, nb.value, na.value)
		case ^xml.Element:
			nb := b[i].(^xml.Element)
			testing.expect_value(t, nb.qualified_name, na.qualified_name)
			testing.expect_value(t, nb.namespace_uri, na.namespace_uri)
			testing.expect_value(t, len(nb.namespaces), len(na.namespaces))
			if len(na.namespaces) == len(nb.namespaces) {
				for j in 0 ..< len(na.namespaces) {
					testing.expect_value(t, nb.namespaces[j].prefix, na.namespaces[j].prefix)
					testing.expect_value(t, nb.namespaces[j].uri, na.namespaces[j].uri)
				}
			}
			testing.expect_value(t, len(nb.attrs), len(na.attrs))
			if len(na.attrs) == len(nb.attrs) {
				for j in 0 ..< len(na.attrs) {
					testing.expect_value(t, nb.attrs[j].qualified_name, na.attrs[j].qualified_name)
					testing.expect_value(t, nb.attrs[j].namespace_uri, na.attrs[j].namespace_uri)
					testing.expect_value(t, nb.attrs[j].value, na.attrs[j].value)
				}
			}

			child_preserve := preserve_ws
			if val, ok := xml.element_attr_value(na, "xml:space"); ok && val == "preserve" {
				child_preserve = true
			}
			// Also preserve exact text boundaries in mixed-content elements.
			if !child_preserve {
				has_non_ws := false
				has_other := false
				for ch in na.children {
					#partial switch c in ch {
					case ^xml.Text:
						if c != nil && !((.Whitespace_Only in c.header.flags) && !c.has_entities) {
							has_non_ws = true
						}
					case ^xml.Element, ^xml.Comment, ^xml.Processing_Instruction, ^xml.Cdata:
						has_other = true
					}
				}
				if has_non_ws && has_other {
					child_preserve = true
				}
			}
			assert_nodes_semantically_equal(t, na.children, nb.children, child_preserve, alloc)
		}
	}
}

@(private = "file")
verify_roundtrip_and_idempotency :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options,
) -> string {
	out_a := make_test_arena(t)
	defer arena.destroy(&out_a)

	r1 := format_xml(src, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r1.ok, "first format_xml should succeed")
	testing.expect(t, !r1.skipped_syntax_error, "valid XML must not skip syntax error")
	testing.expect_value(t, r1.comments_out, r1.comments_in)

	// Idempotency: fmt(fmt(x)) == fmt(x)
	r2 := format_xml(r1.output, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r2.ok, "second format_xml should succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second pass should report changed == false")
	testing.expect_value(t, r2.comments_out, r1.comments_in)

	// Semantic round-trip: re-parse both original and formatted XML and compare ASTs.
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	orig_p := xml.parse_string(&parse_a, src, nil, xml.XML_OPTIONS_DEFAULT)
	testing.expect(t, !orig_p.has_errors && orig_p.doc != nil, "original XML should parse cleanly")

	fmtd_p := xml.parse_string(&parse_a, r1.output, nil, xml.XML_OPTIONS_DEFAULT)
	testing.expect(t, !fmtd_p.has_errors && fmtd_p.doc != nil, "formatted XML must parse with 0 errors")

	if orig_p.doc != nil && fmtd_p.doc != nil {
		assert_nodes_semantically_equal(t, orig_p.doc.children, fmtd_p.doc.children, false, context.allocator)
	}

	cloned, clone_err := strings.clone(r1.output, context.allocator)
	testing.expect(t, clone_err == .None, "clone formatted output should succeed")
	return cloned
}

// =============================================================================
// Core Feature Tests
// =============================================================================

@(test)
test_maven_pom_formatting :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_MAVEN_POM, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
		"<!-- Project Object Model -->\n" +
		"<project\n" +
		"  xmlns=\"http://maven.apache.org/POM/4.0.0\"\n" +
		"  xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"\n" +
		"  xsi:schemaLocation=\"http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd\"\n" +
		">\n" +
		"  <modelVersion>4.0.0</modelVersion>\n" +
		"  <groupId>dev.mimir</groupId>\n" +
		"  <artifactId>mimir-core</artifactId>\n" +
		"  <version>1.0.0-SNAPSHOT</version>\n" +
		"\n" +
		"  <dependencies>\n" +
		"    <!-- Core runtime -->\n" +
		"    <dependency>\n" +
		"      <groupId>org.slf4j</groupId>\n" +
		"      <artifactId>slf4j-api</artifactId>\n" +
		"      <version>2.0.12</version>\n" +
		"    </dependency>\n" +
		"    <dependency>\n" +
		"      <groupId>junit</groupId>\n" +
		"      <artifactId>junit</artifactId>\n" +
		"      <scope>test</scope>\n" +
		"    </dependency>\n" +
		"  </dependencies>\n" +
		"</project>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_svg_namespaces_and_self_closing :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_SVG_ICON, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	// Verify namespace order (width before xmlns, height before xmlns:xlink) and self-closing normalization.
	expected :=
		"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
		"<svg\n" +
		"  width=\"24\"\n" +
		"  xmlns=\"http://www.w3.org/2000/svg\"\n" +
		"  height=\"24\"\n" +
		"  xmlns:xlink=\"http://www.w3.org/1999/xlink\"\n" +
		"  viewBox=\"0 0 24 24\"\n" +
		"  fill=\"none\"\n" +
		">\n" +
		"  <defs>\n" +
		"    <linearGradient id=\"grad\" x1=\"0%\" y1=\"0%\" x2=\"100%\" y2=\"100%\">\n" +
		"      <stop offset=\"0%\" stop-color=\"#0ea5e9\" />\n" +
		"      <stop offset=\"100%\" stop-color=\"#6366f1\" />\n" +
		"    </linearGradient>\n" +
		"    <path id=\"bolt\" d=\"M13 2L3 14h9l-1 8 10-12h-9l1-8z\" />\n" +
		"  </defs>\n" +
		"  <use xlink:href=\"#bolt\" fill=\"url(#grad)\" />\n" +
		"</svg>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_rss_atom_cdata_and_pi :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_RSS_ATOM, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
		"<?xml-stylesheet type=\"text/xsl\" href=\"/rss.xsl\"?>\n" +
		"<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\">\n" +
		"  <channel>\n" +
		"    <title>Mimir Releases &amp; News</title>\n" +
		"    <link>https://example.com/feed</link>\n" +
		"    <atom:link href=\"https://example.com/feed.xml\" rel=\"self\" type=\"application/rss+xml\" />\n" +
		"    <item>\n" +
		"      <title>Release 0.1</title>\n" +
		"      <description><![CDATA[<p>Hello &amp; welcome to <b>Mimir</b>!</p>]]></description>\n" +
		"      <content>\n" +
		"        <![CDATA[\n" +
		"line 1\n" +
		"  line 2 <raw> & untouched\n" +
		"]]>\n" +
		"      </content>\n" +
		"    </item>\n" +
		"  </channel>\n" +
		"</rss>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_xml_decl_doctype_pi_and_top_level_comments :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_DOCTYPE_PI, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"no\"?>\n" +
		"<?target-pi mode=\"strict\" flag=\"on\"?>\n" +
		"<!DOCTYPE note SYSTEM \"Note.dtd\">\n" +
		"<!-- Top-level comment before root -->\n" +
		"<note id=\"n1\">\n" +
		"  <?inner-pi keep=\"yes\"?>\n" +
		"  <to>Alice &amp; Bob</to>\n" +
		"  <from>Mimir</from>\n" +
		"  <body>Don&apos;t forget the meeting!</body>\n" +
		"</note>\n" +
		"<!-- Trailing comment after root -->\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_mixed_content_preserves_inline_boundaries :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_MIXED_CONTENT, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	// Critical: `<p>Hello <b>world</b>.</p>` MUST NOT gain a space before `.`!
	testing.expect(t, strings.contains(out, "  <p>Hello <b>world</b>.</p>\n"), "must preserve exact boundary before '.'")
	testing.expect(t, strings.contains(out, "  <p>Click <a href=\"https://example.com\" title=\"AT&amp;T &lt;3\">here</a> for <em>more</em> info!</p>\n"), "must clean inline attr spacing without touching text or entities")
	testing.expect(t, strings.contains(out, "  <p>Prefix <![CDATA[a < b]]> suffix and <!-- inline note --><span>end</span>.</p>\n"), "must preserve mixed CDATA and comment boundaries")
}

@(test)
test_xml_space_preserve :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_XML_SPACE_PRESERVE, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<doc>\n" +
		"  <pre xml:space=\"preserve\">  line 1\n" +
		"    <b>indented</b>  trailing  \n" +
		"  <!-- comment inside preserve -->\n" +
		"</pre>\n" +
		"  <code xml:space=\"preserve\">   </code>\n" +
		"  <empty xml:space=\"preserve\" />\n" +
		"</doc>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_ignore_directive_and_comments_only_element :: proc(t: ^testing.T) {
	out := verify_roundtrip_and_idempotency(t, FIXTURE_IGNORE_DIRECTIVE, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<root>\n" +
		"  <!-- mimir-fmt-ignore -->\n" +
		"  <raw   b='2'   a = \"1\" ><nested  x=\"y\"><!-- inner comment --></nested></raw>\n" +
		"  <formatted a=\"1\" b=\"2\" />\n" +
		"  <only-comment>\n" +
		"    <!-- keep me -->\n" +
		"  </only-comment>\n" +
		"</root>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_attribute_entities_quotes_and_whitespace_edge_cases :: proc(t: ^testing.T) {
	src := `<root>
<item title='say "hello" &amp; bye' alt='plain &lt;ok&gt;' data="a&amp;b&#xA;c"></item>
<name>mimir</name>
<padded>  keep spaces  </padded>
<sep> </sep>
<entity-space>&#x20;</entity-space>
<empty-block>
   
</empty-block>
</root>`

	out := verify_roundtrip_and_idempotency(t, src, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out, context.allocator)

	expected :=
		"<root>\n" +
		"  <item title='say \"hello\" &amp; bye' alt=\"plain &lt;ok&gt;\" data=\"a&amp;b&#xA;c\" />\n" +
		"  <name>mimir</name>\n" +
		"  <padded>  keep spaces  </padded>\n" +
		"  <sep> </sep>\n" +
		"  <entity-space>&#x20;</entity-space>\n" +
		"  <empty-block />\n" +
		"</root>\n"

	testing.expect_value(t, out, expected)
}

@(test)
test_idempotency_and_roundtrip_option_matrix :: proc(t: ^testing.T) {
	fixtures := [?]string{
		FIXTURE_MAVEN_POM,
		FIXTURE_SVG_ICON,
		FIXTURE_RSS_ATOM,
		FIXTURE_DOCTYPE_PI,
		FIXTURE_MIXED_CONTENT,
		FIXTURE_XML_SPACE_PRESERVE,
		FIXTURE_IGNORE_DIRECTIVE,
	}

	opt_matrix := [?]ir.Format_Options{
		{line_width = 100, indent_width = 2, indent_style = .Space},
		{line_width = 40, indent_width = 2, indent_style = .Space},
		{line_width = 100, indent_width = 4, indent_style = .Tab},
		{line_width = 40, indent_width = 2, indent_style = .Tab},
	}

	for fixture in fixtures {
		for opts in opt_matrix {
			out := verify_roundtrip_and_idempotency(t, fixture, opts)
			if opts.indent_style == .Tab && strings.contains(out, "\n\t") {
				// Confirmed tab indentation is active when nested.
			} else if opts.indent_style == .Tab {
				testing.expect(t, strings.contains(out, "\n\t"), "tab indent style should emit tabs for nested XML")
			}
			delete(out, context.allocator)
		}
	}
}

@(test)
test_syntax_errors_skip_and_copy_diagnostics :: proc(t: ^testing.T) {
	bad_inputs := [?]string{
		"",
		"   \n  ",
		"<root><child></root>",
		"<root attr=\"unterminated>",
		"<root><!-- unclosed comment</root>",
		"<root><a/><b/></root><extra/>",
		"<ns:unbound />",
	}

	for bad in bad_inputs {
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag_init should succeed")
		defer diag.bag_destroy(&bag)

		res := format_xml(bad, ir.DEFAULT_FORMAT_OPTIONS, nil, &bag, sp.Source_Id(7), context.allocator)
		testing.expect(t, !res.ok, "invalid XML must return ok == false")
		testing.expect(t, res.skipped_syntax_error, "invalid XML must set skipped_syntax_error == true")
		testing.expect_value(t, len(res.output), 0)
		testing.expect(t, diag.bag_has_errors(&bag), "syntax error diagnostics must be copied to caller bag")
		testing.expect(t, len(bag.items) > 0, "caller bag should contain at least one diagnostic")
		if len(bag.items) > 0 {
			testing.expect_value(t, bag.items[0].source_id, sp.Source_Id(7))
		}
	}
}

@(test)
test_comment_preservation_guard_emits_diag :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag_init should succeed")
	defer diag.bag_destroy(&bag)

	testing.expect(t, check_comment_preservation(3, 3, &bag, sp.Source_Id(4)), "matching counts should pass")
	testing.expect_value(t, len(bag.items), 0)

	testing.expect(t, !check_comment_preservation(3, 2, &bag, sp.Source_Id(4)), "mismatched counts must fail")
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].code, ir.DIAG_F_COMMENT_LOSS)
		testing.expect_value(t, bag.items[0].source_id, sp.Source_Id(4))
		testing.expect_value(t, bag.items[0].severity, diag.Severity.Error)
	}
}

@(test)
test_out_arena_zero_heap_and_allocator_mode :: proc(t: ^testing.T) {
	// 1. Arena output mode with panic_allocator proves zero implicit context.allocator use!
	out_a := make_test_arena(t)
	defer arena.destroy(&out_a)

	{
		context.allocator = runtime.panic_allocator()
		res := format_xml(FIXTURE_MAVEN_POM, ir.DEFAULT_FORMAT_OPTIONS, &out_a, nil, sp.SOURCE_ID_NONE, runtime.panic_allocator())
		testing.expect(t, res.ok, "arena mode must succeed without heap allocations")
		testing.expect(t, len(res.output) > 0, "arena output must be non-empty")
		testing.expect_value(t, res.comments_in, u32(2))
		testing.expect_value(t, res.comments_out, u32(2))
	}

	// 2. Explicit heap allocator mode (out_arena == nil) frees cleanly with zero leaks.
	res_heap := format_xml(FIXTURE_SVG_ICON, ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_NONE, context.allocator)
	testing.expect(t, res_heap.ok, "allocator mode should succeed")
	testing.expect(t, len(res_heap.output) > 0, "allocator output should be non-empty")
	delete(res_heap.output, context.allocator)

	// 3. Nil out_arena + nil allocator returns ok == false cleanly.
	res_nil := format_xml("<a/>", ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_NONE, mem.Allocator{})
	testing.expect(t, !res_nil.ok, "nil out_arena and nil allocator must fail cleanly")
}

@(test)
test_additional_edge_cases :: proc(t: ^testing.T) {
	// 1. Top-level ignore directive + DOCTYPE internal subset.
	top_ignore := "<?xml version=\"1.0\"?>\n" +
		"<!DOCTYPE root [<!ELEMENT root ANY>]>\n" +
		"<!-- mimir-fmt-ignore -->\n" +
		"<root   b='2'   a=\"1\"><c  x='y'/></root>"
	out1 := verify_roundtrip_and_idempotency(t, top_ignore, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out1, context.allocator)
	testing.expect(t, strings.contains(out1, "<!DOCTYPE root [<!ELEMENT root ANY>]>\n"), "DOCTYPE internal subset preserved verbatim")
	testing.expect(t, strings.contains(out1, "<root   b='2'   a=\"1\"><c  x='y'/></root>\n"), "top-level ignored root preserved verbatim")

	// 2. Ignore directive inside mixed content + CDATA mixed with element + Unicode names/text.
	mixed_edge := "<doc>\n" +
		"<p>Hello <!-- mimir-fmt-ignore --><b   id='1' >world</b>.</p>\n" +
		"<p><![CDATA[Hello ]]><b>world</b></p>\n" +
		"<bücher><titel>Über &amp; Co.</titel></bücher>\n" +
		"<script type=\"text/javascript\">\n  const x = 1;\n</script>\n" +
		"</doc>"
	out2 := verify_roundtrip_and_idempotency(t, mixed_edge, ir.DEFAULT_FORMAT_OPTIONS)
	defer delete(out2, context.allocator)
	testing.expect(t, strings.contains(out2, "  <p>Hello <!-- mimir-fmt-ignore --><b   id='1' >world</b>.</p>\n"), "inline ignore inside mixed content preserved")
	testing.expect(t, strings.contains(out2, "  <p><![CDATA[Hello ]]><b>world</b></p>\n"), "CDATA + element treated as mixed content without injecting newlines")
	testing.expect(t, strings.contains(out2, "    <titel>Über &amp; Co.</titel>\n"), "UTF-8 element names and text preserved")
	testing.expect(t, strings.contains(out2, "  <script type=\"text/javascript\">\n  const x = 1;\n</script>\n"), "open tag with multiline text child stays on one line and preserves body verbatim")
}
