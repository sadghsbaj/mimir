#+vet explicit-allocators
package fmt_html

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import html "../../html"

// =============================================================================
// Test Fixtures
// =============================================================================

@(private = "file")
FIXTURE_SPA_DOCUMENT :: `<!doctype HTML>
<!-- Root SPA Shell -->
<html lang='en'>
<head>
<meta charset='utf-8'/>
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Mimir &amp; Dashboard</title>
<link rel="stylesheet" href="/assets/app.css" crossorigin/>
<style>
body { margin: 0; color: #111; }
</style>
</head>
<body>
<header class="site-header" id="top" data-role="banner">
<nav aria-label="Main navigation">
<ul>
<li><a href="/">Home</a></li>
<li><a href="/docs">Docs</a></li>
</ul>
</nav>
</header>

<main>
<section class="hero">
<h1>Welcome to Mimir</h1>
<p>See <a href="https://example.com/very/long/url/that/must/wrap/across/lines">Documentation</a>.</p>
<p>Inline badges: <span>alpha</span><span>beta</span> and <span>one</span> <span>two</span>.</p>
</section>

<section class="editor">
<form action="/submit" method="post" novalidate>
<label for="bio">Bio</label>
<input id="name" type="text" placeholder='Say "hello"' required disabled/>
<textarea id="bio">  keep
    exact  </textarea>
<button type="submit">Save</button><button type="reset">Reset</button>
</form>

<pre>  exact
    indent
  <!-- preserved inside pre -->
</pre>
</section>

<section class="metrics">
<table>
<thead>
<tr><th>Metric</th><th>Value</th></tr>
</thead>
<tbody>
<tr><td>Throughput</td><td>420 MB/s</td></tr>
</tbody>
</table>
</section>

<svg viewBox="0 0 24 24" width="24" height="24">
<path d="M0 0h24v24H0z" />
</svg>
</main>

<!-- Footer comment -->
<footer>
<p>Built with <strong>Odin</strong> &amp; <em>Mimir</em>.<br/>All rights reserved.</p>
</footer>
<script type="module" defer>
const app = { ready: true };
console.log(app);
</script>
</body>
</html>`

@(private = "file")
FIXTURE_IGNORE_AND_COMMENTS :: `<!DOCTYPE html>
<!-- top comment -->
<div class="wrapper">
<!-- mimir-fmt-ignore -->
<div   b='2'   a = "1" ><span  x="y"><!-- nested inside ignored -->  raw  </span></div>
<p>Hello <!-- inline comment --> world and foo<!-- glued -->bar.</p>
<!-- trailing comment -->
</div>`

// =============================================================================
// Helpers
// =============================================================================

@(private = "file")
make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * 1024 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect_value(t, err, nil)
	return a
}

@(private = "file")
expect_reparse_clean :: proc(t: ^testing.T, a: ^arena.Arena, formatted: string) -> ^html.Document {
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)

	a_ptr := (^arena.Arena)(rawptr(a))
	res := html.parse_string(a_ptr, formatted, &bag, html.HTML_OPTIONS_DEFAULT)
	testing.expect(t, !res.has_errors && !res.oom_hit && res.doc != nil)
	testing.expect_value(t, len(bag.items), 0)
	return res.doc
}

@(private = "file")
collect_dom_signature :: proc(nodes: []html.Node, sb: ^strings.Builder) {
	for child in nodes {
		#partial switch n in child {
		case ^html.Doctype:
			if n != nil {
				strings.write_string(sb, "DT(")
				strings.write_string(sb, n.name)
				strings.write_string(sb, ");")
			}
		case ^html.Comment:
			if n != nil {
				strings.write_string(sb, "C(")
				strings.write_string(sb, n.data)
				strings.write_string(sb, ");")
			}
		case ^html.Element:
			if n != nil {
				strings.write_string(sb, "E(")
				strings.write_string(sb, n.lower_tag_name)
				for a in n.attrs {
					strings.write_byte(sb, ',')
					strings.write_string(sb, a.lower_name)
					if a.has_value {
						strings.write_byte(sb, '=')
						strings.write_string(sb, a.value)
					}
				}
				strings.write_string(sb, ")[")
				collect_dom_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		}
	}
}

@(private = "file")
assert_dom_structure_equal :: proc(t: ^testing.T, a_src: string, b_src: string, alloc: mem.Allocator) {
	arena_a := make_test_arena(t)
	defer arena.destroy(&arena_a)
	doc_a := expect_reparse_clean(t, &arena_a, a_src)

	arena_b := make_test_arena(t)
	defer arena.destroy(&arena_b)
	doc_b := expect_reparse_clean(t, &arena_b, b_src)

	sb_a, err_a := strings.builder_make(alloc)
	testing.expect_value(t, err_a, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb_a)

	sb_b, err_b := strings.builder_make(alloc)
	testing.expect_value(t, err_b, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb_b)

	collect_dom_signature(doc_a.children, &sb_a)
	collect_dom_signature(doc_b.children, &sb_b)

	testing.expect_value(t, strings.to_string(sb_b), strings.to_string(sb_a))
}

@(private = "file")
assert_idempotent :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options,
	embedded: ir.Embedded_Hook = {},
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_html(src, opts, embedded, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	testing.expect(t, r1.ok)
	testing.expect(t, !r1.skipped_syntax_error)
	testing.expect_value(t, r1.comments_in, r1.comments_out)

	r2 := format_html(r1.output, opts, embedded, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	defer delete(r2.output, alloc)
	testing.expect(t, r2.ok)
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed)
	return r1.output
}

// =============================================================================
// 1. Reusable HTML Whitespace Engine Unit Tests (`whitespace.odin`)
// =============================================================================

@(test)
test_whitespace_engine_classification :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Tag_Display classification & ASCII case-insensitivity.
	testing.expect_value(t, classify_html_tag("div"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("DIV"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("p"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("H1"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("section"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("blockquote"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("figcaption"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("select"), Tag_Display.Block)
	testing.expect_value(t, classify_html_tag("svg"), Tag_Display.Block)

	testing.expect_value(t, classify_html_tag("a"), Tag_Display.Inline)
	testing.expect_value(t, classify_html_tag("span"), Tag_Display.Inline)
	testing.expect_value(t, classify_html_tag("STRONG"), Tag_Display.Inline)
	testing.expect_value(t, classify_html_tag("code"), Tag_Display.Inline)
	testing.expect_value(t, classify_html_tag("my-custom-element"), Tag_Display.Inline)
	testing.expect_value(t, classify_html_tag("MyComponent"), Tag_Display.Inline)

	testing.expect_value(t, classify_html_tag("button"), Tag_Display.Inline_Block)
	testing.expect_value(t, classify_html_tag("label"), Tag_Display.Inline_Block)
	testing.expect_value(t, classify_html_tag("progress"), Tag_Display.Inline_Block)
	testing.expect_value(t, classify_html_tag("meter"), Tag_Display.Inline_Block)
	testing.expect_value(t, classify_html_tag("output"), Tag_Display.Inline)

	testing.expect_value(t, classify_html_tag("pre"), Tag_Display.Preformatted)
	testing.expect_value(t, classify_html_tag("Pre"), Tag_Display.Preformatted)
	testing.expect_value(t, classify_html_tag("textarea"), Tag_Display.Preformatted)
	testing.expect_value(t, classify_html_tag("TextArea"), Tag_Display.Preformatted)

	testing.expect_value(t, classify_html_tag("script"), Tag_Display.Raw_Embedded)
	testing.expect_value(t, classify_html_tag("SCRIPT"), Tag_Display.Raw_Embedded)
	testing.expect_value(t, classify_html_tag("style"), Tag_Display.Raw_Embedded)

	testing.expect_value(t, classify_html_tag("br"), Tag_Display.Void_Inline)
	testing.expect_value(t, classify_html_tag("wbr"), Tag_Display.Void_Inline)
	testing.expect_value(t, classify_html_tag("img"), Tag_Display.Void_Inline)
	testing.expect_value(t, classify_html_tag("input"), Tag_Display.Void_Inline)
	testing.expect_value(t, classify_html_tag("embed"), Tag_Display.Void_Inline)

	testing.expect_value(t, classify_html_tag("hr"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("meta"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("link"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("base"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("col"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("source"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("track"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("param"), Tag_Display.Void_Block)
	testing.expect_value(t, classify_html_tag("area"), Tag_Display.Void_Block)

	// All 14 HTML5 void elements.
	void_tags := []string{
		"area", "base", "br", "col", "embed", "hr", "img",
		"input", "link", "meta", "param", "source", "track", "wbr",
	}
	for vt in void_tags {
		testing.expect(t, is_html_void_tag(vt))
	}
	testing.expect(t, !is_html_void_tag("div"))
	testing.expect(t, !is_html_void_tag("span"))
	testing.expect(t, !is_html_void_tag("script"))

	// `is_whitespace_sensitive_tag` across `.Css`, `.Strict`, `.Ignore`.
	testing.expect(t, !is_whitespace_sensitive_tag("", .Strict))
	testing.expect(t, !is_whitespace_sensitive_tag("div", .Css))
	testing.expect(t, !is_whitespace_sensitive_tag("meta", .Css))
	testing.expect(t, is_whitespace_sensitive_tag("span", .Css))
	testing.expect(t, is_whitespace_sensitive_tag("a", .Css))
	testing.expect(t, !is_whitespace_sensitive_tag("button", .Css))
	testing.expect(t, !is_whitespace_sensitive_tag("label", .Css))
	testing.expect(t, !is_outer_block_tag("button", .Css))
	testing.expect(t, !is_outer_block_tag("label", .Css))
	testing.expect(t, is_whitespace_sensitive_tag("button", .Strict))
	testing.expect(t, is_whitespace_sensitive_tag("img", .Css))
	testing.expect(t, is_whitespace_sensitive_tag("my-badge", .Css))

	testing.expect(t, is_whitespace_sensitive_tag("div", .Strict))
	testing.expect(t, is_whitespace_sensitive_tag("span", .Strict))
	testing.expect(t, is_whitespace_sensitive_tag("pre", .Strict))

	testing.expect(t, !is_whitespace_sensitive_tag("div", .Ignore))
	testing.expect(t, !is_whitespace_sensitive_tag("span", .Ignore))
	testing.expect(t, is_whitespace_sensitive_tag("pre", .Ignore))
	testing.expect(t, is_whitespace_sensitive_tag("textarea", .Ignore))
	testing.expect(t, is_whitespace_sensitive_tag("script", .Ignore))
	testing.expect(t, is_whitespace_sensitive_tag("style", .Ignore))

	// Outer block distinction: `pre`/`script`/`style` are outer block, `textarea` is outer inline-block.
	testing.expect(t, is_outer_block_tag("pre", .Css))
	testing.expect(t, is_outer_block_tag("script", .Css))
	testing.expect(t, is_outer_block_tag("style", .Css))
	testing.expect(t, !is_outer_block_tag("textarea", .Css))
	testing.expect(t, !is_outer_block_tag("div", .Strict))
	testing.expect(t, is_outer_block_tag("span", .Ignore))

	// Whitespace string & word collapsing helpers.
	testing.expect(t, has_leading_html_ws("  hello"))
	testing.expect(t, !has_leading_html_ws("hello "))
	testing.expect(t, has_trailing_html_ws("hello\n"))
	testing.expect(t, !has_trailing_html_ws("\thello"))
	testing.expect(t, is_all_html_ws(" \t\n\r\f "))
	testing.expect(t, !is_all_html_ws(" a "))
	testing.expect_value(t, trim_html_ws("  hello\tworld \n"), "hello\tworld")

	a := make_test_arena(t)
	defer arena.destroy(&a)
	words, lead, trail, ok := collapse_inline_text_words("  hello\n\t world &amp; friends  ", &a)
	testing.expect(t, ok)
	testing.expect(t, lead)
	testing.expect(t, trail)
	testing.expect_value(t, len(words), 4)
	testing.expect_value(t, words[0], "hello")
	testing.expect_value(t, words[1], "world")
	testing.expect_value(t, words[2], "&amp;")
	testing.expect_value(t, words[3], "friends")

	// Boundary sensitivity helpers.
	testing.expect(t, is_dangling_ws_sensitive_boundary("a", "", false, .Css))
	testing.expect(t, is_dangling_ws_sensitive_boundary("span", "span", false, .Css))
	testing.expect(t, !is_dangling_ws_sensitive_boundary("span", "span", true, .Css))
	testing.expect(t, !is_dangling_ws_sensitive_boundary("div", "span", false, .Css))
	testing.expect(t, is_dangling_ws_sensitive_boundary("div", "span", false, .Strict))
	testing.expect(t, !is_dangling_ws_sensitive_boundary("a", "", false, .Ignore))

	testing.expect(t, is_parent_edge_ws_sensitive("a", "", false, .Css))
	testing.expect(t, !is_parent_edge_ws_sensitive("a", "div", false, .Css))
	testing.expect(t, !is_parent_edge_ws_sensitive("p", "", false, .Css))
	testing.expect(t, is_parent_edge_ws_sensitive("p", "", false, .Strict))
	testing.expect(t, !is_parent_edge_ws_sensitive("p", "", true, .Strict))
	testing.expect(t, !is_parent_edge_ws_sensitive("a", "", false, .Ignore))
	_ = alloc
}

// =============================================================================
// 2. Critical Whitespace Sensitivity & Bracket-Hugging Tests
// =============================================================================

@(test)
test_critical_inline_link_punctuation_bracket_hugging :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `<p>See <a href="https://example.com/very/long/url/that/must/wrap/across/lines">Documentation</a>.</p>`

	// At line_width = 80: `<p>` wraps, `<a>` bracket-hugs `Documentation` and `.` with ZERO space before `.`!
	opts_80 := ir.DEFAULT_FORMAT_OPTIONS
	opts_80.line_width = 80
	out_80 := assert_idempotent(t, src, opts_80, {}, alloc)
	defer delete(out_80, alloc)

	expected_80 := `<p>
  See
  <a href="https://example.com/very/long/url/that/must/wrap/across/lines"
    >Documentation</a
  >.
</p>
`
	testing.expect_value(t, out_80, expected_80)

	// Verify re-parsed DOM has exact text "Documentation" inside `<a>` (no leading/trailing ws!)
	// and "." immediately after `<a>` (no leading ws!).
	a_80 := make_test_arena(t)
	defer arena.destroy(&a_80)
	doc_80 := expect_reparse_clean(t, &a_80, out_80)
	p_elem := doc_80.children[0].(^html.Element)
	testing.expect_value(t, p_elem.lower_tag_name, "p")
	testing.expect_value(t, len(p_elem.children), 3)
	a_elem := p_elem.children[1].(^html.Element)
	testing.expect_value(t, a_elem.lower_tag_name, "a")
	testing.expect_value(t, len(a_elem.children), 1)
	testing.expect_value(t, a_elem.children[0].(^html.Text).raw, "Documentation")
	after_text := p_elem.children[2].(^html.Text).raw
	testing.expect(t, strings.has_prefix(after_text, "."))

	// At line_width = 50: attributes also wrap onto their own line while still bracket-hugging!
	opts_50 := ir.DEFAULT_FORMAT_OPTIONS
	opts_50.line_width = 50
	out_50 := assert_idempotent(t, src, opts_50, {}, alloc)
	defer delete(out_50, alloc)

	expected_50 := `<p>
  See
  <a
    href="https://example.com/very/long/url/that/must/wrap/across/lines"
    >Documentation</a
  >.
</p>
`
	testing.expect_value(t, out_50, expected_50)
	assert_dom_structure_equal(t, src, out_50, alloc)

	// Multi-attribute link with trailing punctuation.
	src_multi := `<p>Read <a href="https://example.com/docs" target="_blank" rel="noopener noreferrer">Guide</a>.</p>`
	opts_60 := ir.DEFAULT_FORMAT_OPTIONS
	opts_60.line_width = 60
	out_multi := assert_idempotent(t, src_multi, opts_60, {}, alloc)
	defer delete(out_multi, alloc)

	expected_multi := `<p>
  Read
  <a
    href="https://example.com/docs"
    target="_blank"
    rel="noopener noreferrer"
    >Guide</a
  >.
</p>
`
	testing.expect_value(t, out_multi, expected_multi)
}

@(test)
test_adjacent_inline_spans_whitespace_preservation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Adjacent spans with ZERO space between them MUST remain adjacent!
	out_adj := assert_idempotent(t, "<span>hello</span><span>world</span>", ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_adj, alloc)
	testing.expect_value(t, out_adj, "<span>hello</span><span>world</span>\n")

	// Adjacent spans inside a block element MUST remain adjacent!
	out_div_adj := assert_idempotent(t, "<div><span>hello</span><span>world</span></div>", ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_div_adj, alloc)
	testing.expect_value(t, out_div_adj, "<div><span>hello</span><span>world</span></div>\n")

	// Adjacent spans WITH space between them MUST keep the space!
	out_sp := assert_idempotent(t, "<span>hello</span> <span>world</span>", ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_sp, alloc)
	testing.expect_value(t, out_sp, "<span>hello</span> <span>world</span>\n")

	// Multiple whitespace collapses to a single space between inline siblings.
	out_sp2 := assert_idempotent(t, "<span>hello</span>   \n\t  <span>world</span>", ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_sp2, alloc)
	testing.expect_value(t, out_sp2, "<span>hello</span> <span>world</span>\n")

	// Whitespace-only inline element preserves single space in `.Css`, collapses in `.Ignore`.
	out_ws_css := assert_idempotent(t, "<span>   </span>", ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_ws_css, alloc)
	testing.expect_value(t, out_ws_css, "<span> </span>\n")

	opts_ign := ir.DEFAULT_FORMAT_OPTIONS
	opts_ign.html_whitespace = .Ignore
	out_ws_ign := assert_idempotent(t, "<span>   </span>", opts_ign, {}, alloc)
	defer delete(out_ws_ign, alloc)
	testing.expect_value(t, out_ws_ign, "<span></span>\n")
}

@(test)
test_preformatted_pre_and_textarea_verbatim :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "<article>\n<pre>  exact\n    indent\n</pre>\n<textarea>  keep  </textarea>\n</article>"

	modes := [3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}
	for mode in modes {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.line_width = 40
		opts.html_whitespace = mode

		out := assert_idempotent(t, src, opts, {}, alloc)
		defer delete(out, alloc)

		testing.expect(t, strings.contains(out, "<pre>  exact\n    indent\n</pre>"))
		testing.expect(t, strings.contains(out, "<textarea>  keep  </textarea>"))
		assert_dom_structure_equal(t, src, out, alloc)
	}
}

@(test)
test_html_whitespace_modes_css_strict_ignore :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Compare `.Css` vs `.Ignore` on `<div><span>hello</span><span>world</span></div>`.
	src_spans := "<div><span>hello</span><span>world</span></div>"
	opts_css := ir.DEFAULT_FORMAT_OPTIONS
	opts_css.html_whitespace = .Css
	out_css := assert_idempotent(t, src_spans, opts_css, {}, alloc)
	defer delete(out_css, alloc)
	testing.expect_value(t, out_css, "<div><span>hello</span><span>world</span></div>\n")

	opts_ignore := ir.DEFAULT_FORMAT_OPTIONS
	opts_ignore.html_whitespace = .Ignore
	out_ignore := assert_idempotent(t, src_spans, opts_ignore, {}, alloc)
	defer delete(out_ignore, alloc)
	expected_ignore := `<div>
  <span>hello</span>
  <span>world</span>
</div>
`
	testing.expect_value(t, out_ignore, expected_ignore)

	// 2. Compare `.Css` vs `.Strict` when a block container wraps (`line_width = 45`).
	src_box := `<div class="very-long-container-wrapper"><span>hello world</span></div>`
	opts_css_45 := ir.DEFAULT_FORMAT_OPTIONS
	opts_css_45.line_width = 45
	opts_css_45.html_whitespace = .Css
	out_box_css := assert_idempotent(t, src_box, opts_css_45, {}, alloc)
	defer delete(out_box_css, alloc)
	expected_box_css := `<div class="very-long-container-wrapper">
  <span>hello world</span>
</div>
`
	testing.expect_value(t, out_box_css, expected_box_css)

	// At `line_width = 40`, the 41-char open tag also wraps its attribute onto a new line.
	opts_css_40 := ir.DEFAULT_FORMAT_OPTIONS
	opts_css_40.line_width = 40
	opts_css_40.html_whitespace = .Css
	out_box_css_40 := assert_idempotent(t, src_box, opts_css_40, {}, alloc)
	defer delete(out_box_css_40, alloc)
	expected_box_css_40 := `<div
  class="very-long-container-wrapper"
>
  <span>hello world</span>
</div>
`
	testing.expect_value(t, out_box_css_40, expected_box_css_40)

	opts_strict_45 := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict_45.line_width = 45
	opts_strict_45.html_whitespace = .Strict
	out_box_strict := assert_idempotent(t, src_box, opts_strict_45, {}, alloc)
	defer delete(out_box_strict, alloc)
	expected_box_strict := `<div class="very-long-container-wrapper"
  ><span>hello world</span></div
>
`
	testing.expect_value(t, out_box_strict, expected_box_strict)

	// 3. `.Strict` preserves existing whitespace inside `<div> <span>hello</span> </div>`.
	src_strict_ws := `<div> <span>hello</span> </div>`
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	out_strict_ws := assert_idempotent(t, src_strict_ws, opts_strict, {}, alloc)
	defer delete(out_strict_ws, alloc)
	testing.expect_value(t, out_strict_ws, "<div> <span>hello</span> </div>\n")
}

// =============================================================================
// 3. Embedded `<script>` & `<style>` Hook Tests
// =============================================================================

@(private = "file")
Mock_Embed_Call :: struct {
	lang:       ir.Embedded_Lang,
	line_width: u16,
}

@(private = "file")
Mock_Embed_State :: struct {
	calls:      [16]Mock_Embed_Call,
	call_count: int,
	fail_all:   bool,
}

@(private = "file")
mock_embedded_formatter :: proc(
	user_data: rawptr,
	lang: ir.Embedded_Lang,
	src: string,
	opts: ir.Format_Options,
	a: ^arena.Arena,
) -> (
	formatted: string,
	ok: bool,
) {
	st := (^Mock_Embed_State)(user_data)
	if st != nil && st.call_count < len(st.calls) {
		st.calls[st.call_count] = Mock_Embed_Call{
			lang       = lang,
			line_width = opts.line_width,
		}
		st.call_count += 1
	}
	if st != nil && st.fail_all {
		return "", false
	}

	_ = src
	res_str: string
	#partial switch lang {
	case .CSS:
		res_str = "body {\n  color: red;\n}\n\n.card {\n  padding: 8px;\n}\n"
	case .JS:
		res_str = "const x = 1;\nconsole.log(x);\n"
	case .TS:
		res_str = "const n: number = 42;\n"
	case .JSON:
		res_str = "{\n  \"imports\": {\n    \"app\": \"/app.js\"\n  }\n}\n"
	case:
		return "", false
	}
	cloned, err := arena.alloc_string(a, res_str)
	if err != nil {
		return "", false
	}
	return cloned, true
}

@(test)
test_embedded_script_and_style_hooks :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := `<!DOCTYPE html>
<html>
<head>
<style>body{color:red}.card{padding:8px}</style>
<style lang="scss">$accent: #f00; body { color: $accent; }</style>
<script type="application/json">{"imports":{"app":"/app.js"}}</script>
<script type="importmap">{"imports":{"app":"/app.js"}}</script>
<script type="text/typescript">const n:number=42</script>
<script type="text/html"><div>unformatted template</div></script>
<script src="/bundle.js" defer></script>
</head>
<body>
<div>
<script type="module">const x=1;console.log(x)</script>
</div>
</body>
</html>`

	state: Mock_Embed_State
	hook := ir.Embedded_Hook{
		proc_     = mock_embedded_formatter,
		user_data = &state,
	}

	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 80
	opts.indent_width = 2

	res := format_html(src, opts, hook, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	defer delete(res.output, alloc)
	testing.expect(t, res.ok)

	// Exactly 5 embedded calls: <style>, json, importmap, ts, module js.
	// <style lang="scss">, <script type="text/html">, and empty <script src=...> MUST NOT invoke hook!
	testing.expect_value(t, state.call_count, 5)
	testing.expect_value(t, state.calls[0].lang, ir.Embedded_Lang.CSS)
	// `<head>` is indent 2 (html->head), `<style>` body is indent 3 => 80 - 3*2 = 74!
	testing.expect_value(t, state.calls[0].line_width, u16(74))
	testing.expect_value(t, state.calls[1].lang, ir.Embedded_Lang.JSON)
	testing.expect_value(t, state.calls[2].lang, ir.Embedded_Lang.JSON)
	testing.expect_value(t, state.calls[3].lang, ir.Embedded_Lang.TS)
	testing.expect_value(t, state.calls[4].lang, ir.Embedded_Lang.JS)
	// `html -> body -> div -> script` => body indent 4 => 80 - 4*2 = 72!
	testing.expect_value(t, state.calls[4].line_width, u16(72))

	// Check clean indentation & zero trailing spaces on blank line inside `<style>`.
	testing.expect(t, strings.contains(res.output, "    <style>\n      body {\n        color: red;\n      }\n\n      .card {\n        padding: 8px;\n      }\n    </style>"))
	// Check non-CSS `<style lang="scss">` and non-JS `<script type="text/html">` preserved verbatim.
	testing.expect(t, strings.contains(res.output, `<style lang="scss">$accent: #f00; body { color: $accent; }</style>`))
	testing.expect(t, strings.contains(res.output, `<script type="text/html"><div>unformatted template</div></script>`))
	testing.expect(t, strings.contains(res.output, `<script src="/bundle.js" defer></script>`))
	// Check deeply nested `<script type="module">` indented at 4 levels (8 spaces).
	testing.expect(t, strings.contains(res.output, "      <script type=\"module\">\n        const x = 1;\n        console.log(x);\n      </script>"))

	// Idempotency with embedded hook!
	state2: Mock_Embed_State
	hook2 := ir.Embedded_Hook{proc_ = mock_embedded_formatter, user_data = &state2}
	r2 := format_html(res.output, opts, hook2, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	defer delete(r2.output, alloc)
	testing.expect(t, r2.ok)
	testing.expect_value(t, r2.output, res.output)
	testing.expect(t, !r2.changed)

	// Fallback when embedded.proc_ == nil preserves body verbatim cleanly.
	raw_script := "<script>\n  const raw = 1;\n</script>"
	out_nil := assert_idempotent(t, raw_script, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_nil, alloc)
	testing.expect_value(t, out_nil, "<script>\n  const raw = 1;\n</script>\n")

	// Fallback when embedded.proc_ returns ok = false preserves body verbatim cleanly.
	fail_state := Mock_Embed_State{fail_all = true}
	fail_hook := ir.Embedded_Hook{proc_ = mock_embedded_formatter, user_data = &fail_state}
	out_fail := assert_idempotent(t, raw_script, ir.DEFAULT_FORMAT_OPTIONS, fail_hook, alloc)
	defer delete(out_fail, alloc)
	testing.expect_value(t, out_fail, "<script>\n  const raw = 1;\n</script>\n")
	testing.expect_value(t, fail_state.call_count, 2)
}

// =============================================================================
// 4. Attributes, Void Elements, DOCTYPE, Comments & `<!-- mimir-fmt-ignore -->`
// =============================================================================

@(test)
test_attributes_void_doctype_and_ignore :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Canonical DOCTYPE, void tags (no `/>`), boolean attrs, quote normalization, raw entity escapes.
	src := `<!doctype HTML>
<html lang='en'>
<head>
<meta charset='utf-8'/>
<link rel="icon" href="/a.ico?x=1&amp;y=2"/>
</head>
<body>
<input type="text" title='Say "hi"' data-raw="AT&amp;T &quot;ok&quot;" required disabled/>
<br/>
<hr/>
<img src="/logo.png" alt="Logo"/>
</body>
</html>`

	out := assert_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.has_prefix(out, "<!DOCTYPE html>\n"))
	testing.expect(t, strings.contains(out, `<meta charset="utf-8" />`))
	testing.expect(t, strings.contains(out, `href="/a.ico?x=1&amp;y=2"`))
	testing.expect(t, strings.contains(out, `title='Say "hi"'`))
	testing.expect(t, strings.contains(out, `data-raw="AT&amp;T &quot;ok&quot;"`))
	testing.expect(t, strings.contains(out, `required disabled />`))
	testing.expect(t, strings.contains(out, "<br />"))
	testing.expect(t, strings.contains(out, "<hr />"))
	testing.expect(t, strings.contains(out, `<img src="/logo.png" alt="Logo" />`))
	testing.expect(t, !strings.contains(out, "<br/>"))
	testing.expect(t, !strings.contains(out, "//>"))
	testing.expect(t, !strings.contains(out, "</br>"))
	assert_dom_structure_equal(t, src, out, alloc)

	// `<!-- mimir-fmt-ignore -->` & comment preservation.
	out_ign := assert_idempotent(t, FIXTURE_IGNORE_AND_COMMENTS, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_ign, alloc)

	testing.expect(t, strings.contains(out_ign, `<div   b='2'   a = "1" ><span  x="y"><!-- nested inside ignored -->  raw  </span></div>`))
	testing.expect(t, strings.contains(out_ign, "<!-- top comment -->"))
	testing.expect(t, strings.contains(out_ign, "<!-- inline comment -->"))
	testing.expect(t, strings.contains(out_ign, "foo<!-- glued -->bar."))
	testing.expect(t, strings.contains(out_ign, "<!-- trailing comment -->"))

	// Explicit comment-loss guard diagnostic test (`ir.DIAG_F_COMMENT_LOSS`).
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, alloc)
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	testing.expect(t, !check_comment_preservation(3, 2, &bag, sp.SOURCE_ID_FIRST))
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, ir.DIAG_F_COMMENT_LOSS)
}

// =============================================================================
// 5. Realistic SPA Document, Option Matrix, Idempotency & Re-Parse Round-Trip
// =============================================================================

@(test)
test_full_spa_and_option_matrix_idempotency :: proc(t: ^testing.T) {
	alloc := context.allocator

	fixtures := []string{
		FIXTURE_SPA_DOCUMENT,
		FIXTURE_IGNORE_AND_COMMENTS,
		`<p>See <a href="https://example.com/very/long/url/that/must/wrap/across/lines">Documentation</a>.</p>`,
		`<div><span>hello</span><span>world</span></div>`,
		`<div><span>hello</span> <span>world</span></div>`,
		`<a href="/card"><div><h2>Card Title</h2><p>Card body text</p></div></a>`,
		`<ul><li>One<li>Two<li>Three</ul>`,
	}

	opt_matrix := []ir.Format_Options{
		ir.DEFAULT_FORMAT_OPTIONS,
		{line_width = 40, indent_width = 2, indent_style = .Space, html_whitespace = .Css},
		{line_width = 80, indent_width = 4, indent_style = .Space, html_whitespace = .Css},
		{line_width = 80, indent_width = 2, indent_style = .Tab, html_whitespace = .Css},
		{line_width = 60, indent_width = 2, indent_style = .Space, html_whitespace = .Strict},
		{line_width = 60, indent_width = 2, indent_style = .Space, html_whitespace = .Ignore},
	}

	for fixture in fixtures {
		for opts in opt_matrix {
			out := assert_idempotent(t, fixture, opts, {}, alloc)
			defer delete(out, alloc)
			assert_dom_structure_equal(t, fixture, out, alloc)
		}
	}
}

// =============================================================================
// 6. Syntax-Error Safety, Empty Input & Zero-Implicit-Allocator Arena Output
// =============================================================================

@(test)
test_syntax_error_safety_and_arena_output :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Empty & whitespace-only inputs.
	r_empty := format_html("", ir.DEFAULT_FORMAT_OPTIONS, {}, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	testing.expect(t, r_empty.ok)
	testing.expect_value(t, r_empty.output, "")
	testing.expect(t, !r_empty.changed)

	r_ws := format_html("   \n\t  ", ir.DEFAULT_FORMAT_OPTIONS, {}, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	testing.expect(t, r_ws.ok)
	testing.expect_value(t, r_ws.output, "")
	testing.expect(t, r_ws.changed)

	// Malformed HTML inputs MUST fail cleanly with `skipped_syntax_error = true`
	// and deep-cloned diagnostics in `diags`.
	malformed_cases := []string{
		"<div><span></div>",
		"<div class=\"unclosed",
		"<!-- unclosed comment",
		"<div>hello</div></p>",
		"<br></br>",
	}

	for bad in malformed_cases {
		bag: diag.Diag_Bag
		bag_err := diag.bag_init(&bag, {}, alloc)
		testing.expect_value(t, bag_err, mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		res := format_html(bad, ir.DEFAULT_FORMAT_OPTIONS, {}, nil, &bag, sp.SOURCE_ID_FIRST, alloc)
		testing.expect(t, !res.ok)
		testing.expect(t, res.skipped_syntax_error)
		testing.expect_value(t, res.output, "")
		testing.expect(t, len(bag.items) > 0)
		// Verify cloned diagnostic strings remain valid after scratch arena destruction.
		for d in bag.items {
			testing.expect(t, len(d.tag) > 0)
		}
	}

	// Prove zero implicit `context.allocator` usage when `out_arena != nil`.
	out_arena := make_test_arena(t)
	defer arena.destroy(&out_arena)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	arena_res := format_html(
		FIXTURE_SPA_DOCUMENT,
		ir.DEFAULT_FORMAT_OPTIONS,
		{},
		&out_arena,
		nil,
		sp.SOURCE_ID_FIRST,
		{},
	)
	testing.expect(t, arena_res.ok)
	testing.expect(t, len(arena_res.output) > 0)
	testing.expect_value(t, arena_res.comments_in, arena_res.comments_out)
}

// =============================================================================
// 7. Boundary Whitespace Ergonomics, Sibling Blank Lines & Self-Closing Voids
// =============================================================================

@(test)
test_boundary_ws_ui_and_standalone_inline_elements :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Inline-block UI elements (`<button>`, `<label>`) always trim inner boundary whitespace in `.Css`.
	btn_src := `<button class="submit-btn" type="submit" disabled>
  Add
</button>`
	out_btn := assert_idempotent(t, btn_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_btn, alloc)
	testing.expect_value(t, out_btn, "<button class=\"submit-btn\" type=\"submit\" disabled>Add</button>\n")

	lbl_src := "<label for=\"email\">\n  Email address\n</label>"
	out_lbl := assert_idempotent(t, lbl_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_lbl, alloc)
	testing.expect_value(t, out_lbl, "<label for=\"email\">Email address</label>\n")

	// Adjacent buttons stay glued (outer-inline preserved).
	adj_btn := "<button>Save</button><button>Cancel</button>"
	out_adj_btn := assert_idempotent(t, adj_btn, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_adj_btn, alloc)
	testing.expect_value(t, out_adj_btn, "<button>Save</button><button>Cancel</button>\n")

	// 2. Standalone inline element with multiline indentation trims inner boundary whitespace.
	span_src := `<span class="remaining">
  3 tasks left
</span>`
	out_span := assert_idempotent(t, span_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_span, alloc)
	testing.expect_value(t, out_span, "<span class=\"remaining\">3 tasks left</span>\n")

	// Standalone inline element inside flex/container alongside `<button>` separated by blank line.
	footer_src := `<footer class="footer">
  <span class="remaining">
    3 tasks left
  </span>

  <button class="clear-btn">
    Clear
  </button>
</footer>`
	out_footer := assert_idempotent(t, footer_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_footer, alloc)
	expected_footer := `<footer class="footer">
  <span class="remaining">3 tasks left</span>

  <button class="clear-btn">Clear</button>
</footer>
`
	testing.expect_value(t, out_footer, expected_footer)

	// 3. Explicit horizontal whitespace (no newline) inside standalone inline element is preserved
	//    and remains strictly idempotent across narrow line-width boundaries.
	horiz_src := `<span class="twenty-one-char-name"> x </span>`
	for w in u16(38) ..= u16(50) {
		opts_w := ir.DEFAULT_FORMAT_OPTIONS
		opts_w.line_width = w
		out_h := assert_idempotent(t, horiz_src, opts_w, {}, alloc)
		testing.expect(t, strings.contains(out_h, "> x <"))
		delete(out_h, alloc)
	}

	// 4. Running prose preserves inner boundary whitespace on inline elements.
	prose1 := "<p>Hello <a href=\"/\">world</a>!</p>"
	out_p1 := assert_idempotent(t, prose1, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p1, alloc)
	testing.expect_value(t, out_p1, "<p>Hello <a href=\"/\">world</a>!</p>\n")

	prose2 := "<p>Click <a href=\"/\">\n  here\n</a> now</p>"
	out_p2 := assert_idempotent(t, prose2, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p2, alloc)
	testing.expect_value(t, out_p2, "<p>Click <a href=\"/\"> here </a> now</p>\n")

	prose3 := "<p>a<span>\n  b\n</span>c</p>"
	out_p3 := assert_idempotent(t, prose3, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p3, alloc)
	testing.expect_value(t, out_p3, "<p>a<span> b </span>c</p>\n")

	// 5. `html_whitespace = .Strict` still preserves boundary whitespace strictly.
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	out_btn_strict := assert_idempotent(t, btn_src, opts_strict, {}, alloc)
	defer delete(out_btn_strict, alloc)
	testing.expect_value(t, out_btn_strict, "<button class=\"submit-btn\" type=\"submit\" disabled> Add </button>\n")

	out_span_strict := assert_idempotent(t, span_src, opts_strict, {}, alloc)
	defer delete(out_span_strict, alloc)
	testing.expect_value(t, out_span_strict, "<span class=\"remaining\"> 3 tasks left </span>\n")
}

@(test)
test_consistent_sibling_blank_lines_and_void_self_closing :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Consistent blank-line preservation between inline/container siblings, 3+ -> 1, 0 -> 0.
	bl_src := `<li>
  <input type="checkbox">

  <span>Task title</span>



  <button class="delete-btn">Delete</button>
</li>`
	out_bl := assert_idempotent(t, bl_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_bl, alloc)
	expected_bl := `<li>
  <input type="checkbox" />

  <span>Task title</span>

  <button class="delete-btn">Delete</button>
</li>
`
	testing.expect_value(t, out_bl, expected_bl)

	no_bl_src := `<div>
  <p>First</p>
  <p>Second</p>
</div>`
	out_no_bl := assert_idempotent(t, no_bl_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_no_bl, alloc)
	testing.expect_value(t, out_no_bl, "<div>\n  <p>First</p>\n  <p>Second</p>\n</div>\n")

	// 2. Multi-line attributes on self-closing void elements align `/>` cleanly with zero `//>`.
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 40
	void_multi := `<input class="edit-input" type="text" placeholder="Enter task title" required disabled>`
	out_vm := assert_idempotent(t, void_multi, narrow, {}, alloc)
	defer delete(out_vm, alloc)
	expected_vm := `<input
  class="edit-input"
  type="text"
  placeholder="Enter task title"
  required
  disabled
/>
`
	testing.expect_value(t, out_vm, expected_vm)
	testing.expect(t, !strings.contains(out_vm, "//>"))
}
