#+vet explicit-allocators
package fmt_xml

import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import xml "../../xml"

@(private = "file")
_rt_verify_xml :: proc(t: ^testing.T, src: string, opts: ir.Format_Options, label: string) -> string {
	out_a: arena.Arena
	err := arena.init(&out_a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * 1024 * 1024})
	testing.expect(t, err == nil, "arena init")
	defer arena.destroy(&out_a)

	r1 := format_xml(src, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r1.ok, "[%s] format_xml failed (skipped=%v)", label, r1.skipped_syntax_error)
	testing.expect_value(t, r1.comments_out, r1.comments_in)
	testing.expectf(t, !strings.contains(r1.output, "\r"), "[%s] output must not contain CR: %q", label, r1.output)

	// Strict idempotency.
	r2 := format_xml(r1.output, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r2.ok, "[%s] second pass failed", label)
	testing.expect_value(t, r2.output, r1.output)
	testing.expectf(t, !r2.changed, "[%s] second pass must be unchanged", label)

	// Re-parse formatted output cleanly with zero errors.
	p_a: arena.Arena
	_ = arena.init(&p_a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * 1024 * 1024})
	defer arena.destroy(&p_a)

	sf2, _ := source.from_string(sp.SOURCE_ID_FIRST, label, r1.output, {})
	p2 := xml.parse(&p_a, &sf2, nil, xml.XML_OPTIONS_DEFAULT)
	testing.expectf(t, !p2.has_errors && p2.doc != nil, "[%s] formatted XML failed re-parse:\n%s", label, r1.output)

	cloned, _ := strings.clone(r1.output, context.allocator)
	return cloned
}

@(test)
test_redteam_xml_preserve_mixed_entities_ns_doctype_and_crlf :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"xml_space_preserve_nested_comments",
			"<root><pre xml:space=\"preserve\">  <a>  hello\n    <!-- inner -->\n  </a>  </pre></root>",
		},
		{
			"xml_space_preserve_crlf",
			"<root>\r\n  <pre xml:space=\"preserve\">a\r\n  b</pre>\r\n</root>\r\n",
		},
		{
			"mixed_text_inline_cdata_comment",
			"<p>Hello <b>bold</b> <![CDATA[raw <x>&amp;]]> <!-- note --> world!</p>",
		},
		{
			"entities_attrs_and_text",
			"<el a=\"&amp;&lt;&gt;&#10;&#x20;\" b='say \"hi\" &amp; &#x27;'>&amp; &lt; &#10; &#x20;</el>",
		},
		{
			"single_quoted_attr_with_double_quote",
			"<el a='hello \"world\"' b='plain' />",
		},
		{
			"namespaces_and_prefixed_attrs",
			"<root xmlns=\"http://example.com\" xmlns:a=\"http://a.example.com\" a:attr=\"1\"><a:child a:x='2' /></root>",
		},
		{
			"doctype_internal_subset_and_pi",
			"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE note [\n  <!ELEMENT note (to,from)>\n]>\n<?target data?>\n<note><to>A</to><from>B &amp; C</from></note>",
		},
		{
			"doctype_with_comment_inside",
			"<!DOCTYPE note [\n  <!-- dtd comment -->\n  <!ELEMENT note (#PCDATA)>\n]>\n<note>ok</note>",
		},
		{
			"ignore_root_and_nested_crlf",
			"<root>\r\n  <!-- mimir-fmt-ignore -->\r\n  <keep   a='1'>\r\n    <!-- kept inner -->\r\n    <x   />\r\n  </keep>\r\n  <fmt   a='1'></fmt>\r\n</root>\r\n",
		},
		{
			"multiline_comment_and_cdata_crlf",
			"<root>\r\n  <!-- line1\r\n       line2 -->\r\n  <![CDATA[c1\r\nc2]]>\r\n</root>\r\n",
		},
		{
			"multiline_attr_crlf",
			"<el a=\"line1\r\nline2\" b=\"1\" />",
		},
		{
			"ws_only_entity_text",
			"<root><sp>&#x20;</sp><nl>&#10;</nl><lit> </lit></root>",
		},
		{
			"bom_xml",
			"\xEF\xBB\xBF<root><a /></root>",
		},
	}

	opts_narrow := ir.Format_Options{line_width = 40, indent_width = 2}
	for tc in cases {
		out1 := _rt_verify_xml(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.name)
		delete(out1, context.allocator)
		out2 := _rt_verify_xml(t, tc.src, opts_narrow, tc.name)
		delete(out2, context.allocator)
	}
}

@(test)
test_redteam_xml_deep_nesting_250 :: proc(t: ^testing.T) {
	DEPTH :: 250
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "<a>")
	}
	strings.write_string(&sb, "leaf")
	for _ in 0 ..< DEPTH {
		strings.write_string(&sb, "</a>")
	}

	out := _rt_verify_xml(t, strings.to_string(sb), ir.DEFAULT_FORMAT_OPTIONS, "deep_250")
	defer delete(out, context.allocator)
	testing.expect_value(t, strings.count(out, "<a>"), DEPTH)
	testing.expect_value(t, strings.count(out, "</a>"), DEPTH)
	testing.expect(t, strings.contains(out, "leaf"), "preserves leaf text")
}
