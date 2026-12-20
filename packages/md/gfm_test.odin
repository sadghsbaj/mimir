package mimir_md

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import toml "../toml"

@(private = "file")
make_gfm_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	return a
}

@(private = "file")
make_gfm_bag :: proc(t: ^testing.T, a: ^arena.Arena) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	return bag
}

@(private = "file")
expect_html :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	md: string,
	expected_html: string,
	opts: Parse_Options,
) {
	arena.reset(a)
	res := parse_string(a, md, nil, opts)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect(t, res.doc != nil)
	actual, err := render_html(res.doc, arena.allocator(a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect_value(t, actual, expected_html)
}

// =============================================================================
// 1. GFM Tables (.Tables) — pulldown-cmark gfm_table.rs + table.rs edge cases
// =============================================================================

@(test)
test_gfm_tables :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Tables}}

	// gfm_table_test_0001: basic table
	expect_html(
		t,
		&a,
		"| foo | bar |\n| --- | --- |\n| baz | bim |\n",
		"<table>\n<thead>\n<tr>\n<th>foo</th>\n<th>bar</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>baz</td>\n<td>bim</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// gfm_table_test_0002: alignments (left, center, right) + no outer pipes
	expect_html(
		t,
		&a,
		"| abc | defghi | jkl |\n:-: | -----------: | :---\nbar | baz | qux\n",
		"<table>\n<thead>\n<tr>\n<th style=\"text-align: center\">abc</th>\n<th style=\"text-align: right\">defghi</th>\n<th style=\"text-align: left\">jkl</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td style=\"text-align: center\">bar</td>\n<td style=\"text-align: right\">baz</td>\n<td style=\"text-align: left\">qux</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// gfm_table_test_0003: escaped \| in text, inside code spans, and inside emphasis
	expect_html(
		t,
		&a,
		"| f\\|oo  |\n| ------ |\n| b `\\|` az |\n| b **\\|** im |\n",
		"<table>\n<thead>\n<tr>\n<th>f|oo</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>b <code>|</code> az</td>\n</tr>\n<tr>\n<td>b <strong>|</strong> im</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// Unescaped pipe inside backtick code span stays inside cell
	expect_html(
		t,
		&a,
		"| code | desc |\n| --- | --- |\n| `a | b` | union |\n",
		"<table>\n<thead>\n<tr>\n<th>code</th>\n<th>desc</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td><code>a | b</code></td>\n<td>union</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// gfm_table_test_0004: interrupted by blockquote
	expect_html(
		t,
		&a,
		"| abc | def |\n| --- | --- |\n| bar | baz |\n> bar\n",
		"<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n<blockquote>\n<p>bar</p>\n</blockquote>\n",
		opts,
	)

	// gfm_table_test_0005: body row without pipes padded to header column count + closed by blank line
	expect_html(
		t,
		&a,
		"| abc | def |\n| --- | --- |\n| bar | baz |\nbar\n\nbar\n",
		"<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n<tr>\n<td>bar</td>\n<td></td>\n</tr>\n</tbody>\n</table>\n<p>bar</p>\n",
		opts,
	)

	// gfm_table_test_0006: mismatched header vs delimiter column count -> plain paragraph
	expect_html(
		t,
		&a,
		"| abc | def |\n| --- |\n| bar |\n",
		"<p>| abc | def |\n| --- |\n| bar |</p>\n",
		opts,
	)

	// gfm_table_test_0007: short row padded, long row truncated
	expect_html(
		t,
		&a,
		"| abc | def |\n| --- | --- |\n| bar |\n| bar | baz | boo |\n",
		"<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td></td>\n</tr>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// gfm_table_test_0008: header-only table
	expect_html(
		t,
		&a,
		"| abc | def |\n| --- | --- |\n",
		"<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody></tbody>\n</table>\n",
		opts,
	)

	// gfm_table_test_0009: table with leading '|' interrupts paragraph
	expect_html(
		t,
		&a,
		"Hello World\n| abc | def |\n| --- | --- |\n| bar | baz |\n",
		"<p>Hello World</p>\n<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n",
		opts,
	)

	// Setext heading with no pipes MUST remain <h2>, not a table!
	expect_html(t, &a, "Test header\n-----------\n", "<h2>Test header</h2>\n", opts)

	// Verify AST structure & alignment metadata in header.meta + field
	arena.reset(&a)
	res := parse_string(&a, "| L | C | R | N |\n| :--- | :---: | ---: | --- |\n| 1 | 2 | 3 | 4 |\n", nil, opts)
	testing.expect(t, res.doc != nil && len(res.doc.blocks) == 1)
	tbl, tbl_ok := res.doc.blocks[0].(^Table)
	testing.expect_value(t, tbl_ok, true)
	testing.expect_value(t, len(tbl.alignments), 4)
	testing.expect_value(t, tbl.alignments[0], Table_Align.Left)
	testing.expect_value(t, tbl.alignments[1], Table_Align.Center)
	testing.expect_value(t, tbl.alignments[2], Table_Align.Right)
	testing.expect_value(t, tbl.alignments[3], Table_Align.None)
	testing.expect_value(t, len(tbl.rows), 2)
	testing.expect_value(t, tbl.rows[0].is_header, true)
	testing.expect_value(t, tbl.rows[1].is_header, false)
	testing.expect_value(t, tbl.rows[0].cells[1].align, Table_Align.Center)
	testing.expect_value(t, tbl.rows[0].cells[1].header.meta, u16(Table_Align.Center))
	testing.expect_value(t, tbl.rows[1].cells[2].align, Table_Align.Right)
	testing.expect_value(t, tbl.rows[1].cells[2].header.meta, u16(Table_Align.Right))

	// Disabled in pure CommonMark ({})
	expect_html(
		t,
		&a,
		"| foo | bar |\n| --- | --- |\n| baz | bim |\n",
		"<p>| foo | bar |\n| --- | --- |\n| baz | bim |</p>\n",
		MD_OPTIONS_COMMONMARK,
	)
}

// =============================================================================
// 2. GFM Task Lists (.Task_Lists)
// =============================================================================

@(test)
test_gfm_task_lists :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Task_Lists}}

	// Basic unchecked + checked (lowercase & uppercase X)
	expect_html(
		t,
		&a,
		"- [ ] foo\n- [x] bar\n- [X] baz\n",
		"<ul>\n<li><input disabled=\"\" type=\"checkbox\"> foo</li>\n<li><input disabled=\"\" type=\"checkbox\" checked=\"\"> bar</li>\n<li><input disabled=\"\" type=\"checkbox\" checked=\"\"> baz</li>\n</ul>\n",
		opts,
	)

	// Nested task list
	expect_html(
		t,
		&a,
		"- [x] foo\n  - [ ] bar\n  - [x] baz\n- [ ] bim\n",
		"<ul>\n<li><input disabled=\"\" type=\"checkbox\" checked=\"\"> foo\n<ul>\n<li><input disabled=\"\" type=\"checkbox\"> bar</li>\n<li><input disabled=\"\" type=\"checkbox\" checked=\"\"> baz</li>\n</ul>\n</li>\n<li><input disabled=\"\" type=\"checkbox\"> bim</li>\n</ul>\n",
		opts,
	)

	// Missing space after ']' is NOT a task marker
	expect_html(
		t,
		&a,
		"- [ ]foo\n- [x]bar\n- [ ]\n",
		"<ul>\n<li>[ ]foo</li>\n<li>[x]bar</li>\n<li>[ ]</li>\n</ul>\n",
		opts,
	)

	// Verify AST: ^Task_Marker inline + List_Item.task_state + header.meta
	arena.reset(&a)
	res := parse_string(&a, "- [ ] todo\n- [X] done\n", nil, opts)
	lst := res.doc.blocks[0].(^List)
	testing.expect_value(t, len(lst.items), 2)
	testing.expect_value(t, lst.items[0].task_state, Task_State.Unchecked)
	testing.expect_value(t, lst.items[0].header.meta, u16(Task_State.Unchecked))
	testing.expect_value(t, lst.items[1].task_state, Task_State.Checked)
	testing.expect_value(t, lst.items[1].header.meta, u16(Task_State.Checked))

	p0 := lst.items[0].blocks[0].(^Paragraph)
	tm0, tm0_ok := p0.inlines[0].(^Task_Marker)
	testing.expect_value(t, tm0_ok, true)
	testing.expect_value(t, tm0.checked, false)

	p1 := lst.items[1].blocks[0].(^Paragraph)
	tm1, tm1_ok := p1.inlines[0].(^Task_Marker)
	testing.expect_value(t, tm1_ok, true)
	testing.expect_value(t, tm1.checked, true)

	// Disabled in pure CommonMark ({})
	expect_html(t, &a, "- [ ] foo\n- [x] bar\n", "<ul>\n<li>[ ] foo</li>\n<li>[x] bar</li>\n</ul>\n", MD_OPTIONS_COMMONMARK)
}

// =============================================================================
// 3. GFM Strikethrough (.Strikethrough) — gfm_strikethrough.rs + strikethrough.rs
// =============================================================================

@(test)
test_gfm_strikethrough :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Strikethrough}}

	expect_html(t, &a, "~~Hi~~ Hello, ~there~ world!\n", "<p><del>Hi</del> Hello, <del>there</del> world!</p>\n", opts)
	expect_html(t, &a, "This ~~has a\n\nnew paragraph~~.\n", "<p>This ~~has a</p>\n<p>new paragraph~~.</p>\n", opts)
	expect_html(t, &a, "This will ~~~not~~~ strike.\n", "<p>This will ~~~not~~~ strike.</p>\n", opts)
	expect_html(t, &a, "~~This is *stricken out*~~\n", "<p><del>This is <em>stricken out</em></del></p>\n", opts)
	expect_html(t, &a, "~~This is \\~\\~stricken~~\n", "<p><del>This is ~~stricken</del></p>\n", opts)
	expect_html(t, &a, "This~~is~~stricken\n", "<p>This<del>is</del>stricken</p>\n", opts)
	expect_html(t, &a, "~~This~~is~~stricken~~\n", "<p><del>This</del>is<del>stricken</del></p>\n", opts)
	expect_html(t, &a, "Here I strike out an exclamation point~~!~~.\n", "<p>Here I strike out an exclamation point<del>!</del>.</p>\n", opts)
	expect_html(t, &a, "~This is stricken out~\n", "<p><del>This is stricken out</del></p>\n", opts)
	expect_html(t, &a, "~This is \\~stricken~\n", "<p><del>This is ~stricken</del></p>\n", opts)
	expect_html(t, &a, "This~is~nothing\n", "<p>This~is~nothing</p>\n", opts)
	expect_html(t, &a, "~This~is~nothing~\n", "<p><del>This~is~nothing</del></p>\n", opts)
	expect_html(t, &a, "Here I fail to strike out an exclamation point~!~.\n", "<p>Here I fail to strike out an exclamation point~!~.</p>\n", opts)
	expect_html(t, &a, "Here I fail to strike out a tilde ~~~.\n", "<p>Here I fail to strike out a tilde ~~~.</p>\n", opts)
	expect_html(t, &a, "Here I fail to match up ~~tildes~.\n", "<p>Here I fail to match up ~~tildes~.</p>\n", opts)
	expect_html(t, &a, "Here I fail to match up ~tildes~~.\n", "<p>Here I fail to match up ~tildes~~.</p>\n", opts)
	expect_html(t, &a, "~~This ~is stricken.~~\n", "<p><del>This ~is stricken.</del></p>\n", opts)
	expect_html(t, &a, "~This ~~is stricken.~\n", "<p><del>This ~~is stricken.</del></p>\n", opts)
	expect_html(t, &a, "~This ~~is stricken~ but this is not~~\n", "<p><del>This ~~is stricken</del> but this is not~~</p>\n", opts)

	// Disabled in pure CommonMark ({})
	expect_html(t, &a, "~~Hi~~ ~there~\n", "<p>~~Hi~~ ~there~</p>\n", MD_OPTIONS_COMMONMARK)
}

// =============================================================================
// 4. GFM Extended Autolinks (.Autolinks) — GFM §6.9
// =============================================================================

@(test)
test_gfm_extended_autolinks :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Autolinks}}

	// www. autolink
	expect_html(
		t,
		&a,
		"Visit www.commonmark.org/help for more.\n",
		"<p>Visit <a href=\"http://www.commonmark.org/help\">www.commonmark.org/help</a> for more.</p>\n",
		opts,
	)

	// http:// and https:// autolinks + trailing punctuation stripping
	expect_html(
		t,
		&a,
		"See https://example.com/a?b=1, and http://foo.bar.org/baz?!.:*_~\n",
		"<p>See <a href=\"https://example.com/a?b=1\">https://example.com/a?b=1</a>, and <a href=\"http://foo.bar.org/baz\">http://foo.bar.org/baz</a>?!.:*_~</p>\n",
		opts,
	)

	// Balanced vs unmatched ')' stripping
	expect_html(
		t,
		&a,
		"Check (https://example.com/foo(bar)) and https://example.com/a(b).\n",
		"<p>Check (<a href=\"https://example.com/foo(bar)\">https://example.com/foo(bar)</a>) and <a href=\"https://example.com/a(b)\">https://example.com/a(b)</a>.</p>\n",
		opts,
	)

	// Trailing unknown entity `&hl;` stripped at `;`
	expect_html(
		t,
		&a,
		"www.google.com/search?q=commonmark&hl;\n",
		"<p><a href=\"http://www.google.com/search?q=commonmark\">www.google.com/search?q=commonmark</a>&amp;hl;</p>\n",
		opts,
	)

	// Domain validation: underscores rejected in last two segments, allowed in earlier segments
	expect_html(
		t,
		&a,
		"www.a_b.c and www.a.b_c and www.a_b.c.d\n",
		"<p>www.a_b.c and www.a.b_c and <a href=\"http://www.a_b.c.d\">www.a_b.c.d</a></p>\n",
		opts,
	)

	// Emails + trailing punctuation & trailing '-'/'_' rejection
	expect_html(
		t,
		&a,
		"Mail foo+tag@sub.example.com. Not foo@bar.baz- or foo@bar.baz_\n",
		"<p>Mail <a href=\"mailto:foo+tag@sub.example.com\">foo+tag@sub.example.com</a>. Not foo@bar.baz- or foo@bar.baz_</p>\n",
		opts,
	)

	// Must NOT autolink inside links, code spans, or raw HTML
	expect_html(
		t,
		&a,
		"[www.example.com](https://other.test) `https://code.test` <span data-url=\"https://raw.test\">ok</span>\n",
		"<p><a href=\"https://other.test\">www.example.com</a> <code>https://code.test</code> <span data-url=\"https://raw.test\">ok</span></p>\n",
		opts,
	)

	// Autolink inside emphasis works
	expect_html(
		t,
		&a,
		"*www.example.com*\n",
		"<p><em><a href=\"http://www.example.com\">www.example.com</a></em></p>\n",
		opts,
	)

	// Exact host byte span check
	arena.reset(&a)
	src := "Go to https://mimir.dev/docs! Now."
	res := parse_string(&a, src, nil, opts)
	p0 := res.doc.blocks[0].(^Paragraph)
	testing.expect_value(t, len(p0.inlines), 3)
	al, al_ok := p0.inlines[1].(^Autolink)
	testing.expect_value(t, al_ok, true)
	testing.expect_value(t, src[al.span.start:al.span.end], "https://mimir.dev/docs")

	// Disabled in pure CommonMark ({})
	expect_html(t, &a, "Visit www.example.com and a@b.com\n", "<p>Visit www.example.com and a@b.com</p>\n", MD_OPTIONS_COMMONMARK)
}

// =============================================================================
// 5. Footnotes (.Footnotes) — pulldown-cmark footnotes.rs
// =============================================================================

@(test)
test_gfm_footnotes :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Footnotes, .Tables}}

	// footnotes_test_0001: defined vs missing footnote ref
	expect_html(
		t,
		&a,
		"Lorem ipsum.[^a] [^missing]\n\n[^a]: Cool.\n",
		"<p>Lorem ipsum.<sup class=\"footnote-reference\"><a href=\"#a\">1</a></sup> [^missing]</p>\n<div class=\"footnote-definition\" id=\"a\"><sup class=\"footnote-definition-label\">1</sup>\n<p>Cool.</p>\n</div>\n",
		opts,
	)

	// footnotes_test_0004 & 0009: multi-line indented continuation & multiple blank lines
	expect_html(
		t,
		&a,
		"See [^1].\n\n[^1]: first para\n\n\n    second para\n",
		"<p>See <sup class=\"footnote-reference\"><a href=\"#1\">1</a></sup>.</p>\n<div class=\"footnote-definition\" id=\"1\"><sup class=\"footnote-definition-label\">1</sup>\n<p>first para</p>\n<p>second para</p>\n</div>\n",
		opts,
	)

	// footnotes_test_0006: lazy continuation line
	expect_html(
		t,
		&a,
		"Ref [^ab].\n\n[^ab]: a\nb\n",
		"<p>Ref <sup class=\"footnote-reference\"><a href=\"#ab\">1</a></sup>.</p>\n<div class=\"footnote-definition\" id=\"ab\"><sup class=\"footnote-definition-label\">1</sup>\n<p>a\nb</p>\n</div>\n",
		opts,
	)

	// footnotes_test_0012: non-nesting `[^foo]: [^bar]: 1`
	expect_html(
		t,
		&a,
		"[^foo] [^bar]\n\n[^foo]: [^bar]: 1\n",
		"<p><sup class=\"footnote-reference\"><a href=\"#foo\">1</a></sup> <sup class=\"footnote-reference\"><a href=\"#bar\">2</a></sup></p>\n<div class=\"footnote-definition\" id=\"foo\"><sup class=\"footnote-definition-label\">1</sup></div>\n<div class=\"footnote-definition\" id=\"bar\"><sup class=\"footnote-definition-label\">2</sup>\n<p>1</p>\n</div>\n",
		opts,
	)

	// footnotes_test_0016: shortcut link immediately followed by footnote ref `[cmark-gfm][^c]`
	expect_html(
		t,
		&a,
		"My [cmark-gfm][^c].\n\n[cmark-gfm]: https://example.com\n\n[^c]: note\n",
		"<p>My <a href=\"https://example.com\">cmark-gfm</a><sup class=\"footnote-reference\"><a href=\"#c\">1</a></sup>.</p>\n<div class=\"footnote-definition\" id=\"c\"><sup class=\"footnote-definition-label\">1</sup>\n<p>note</p>\n</div>\n",
		opts,
	)

	// footnotes_test_0021: empty `[^]: url` stays normal link reference definition
	expect_html(
		t,
		&a,
		"Test [^] link\n\n[^]: https://example.org\n",
		"<p>Test <a href=\"https://example.org\">^</a> link</p>\n",
		opts,
	)

	// footnotes_test_0027 & 0028: footnote ref inside link and image alt
	expect_html(
		t,
		&a,
		"[link[^1]](https://example.com) ![img[^1]](a.png)\n\n[^1]: note\n",
		"<p><a href=\"https://example.com\">link<sup class=\"footnote-reference\"><a href=\"#1\">1</a></sup></a> <img src=\"a.png\" alt=\"img[1]\" /></p>\n<div class=\"footnote-definition\" id=\"1\"><sup class=\"footnote-definition-label\">1</sup>\n<p>note</p>\n</div>\n",
		opts,
	)

	// Verify doc.footnote_defs + find_footnote_def lookup helper
	arena.reset(&a)
	res := parse_string(&a, "Hello[^Note1].\n\n[^Note1]: Details here.\n", nil, opts)
	testing.expect_value(t, len(res.doc.footnote_defs), 1)
	def := find_footnote_def(res.doc, "note1")
	testing.expect(t, def != nil)
	testing.expect_value(t, def.label, "Note1")
	testing.expect_value(t, find_footnote_def(res.doc, "absent"), (^Footnote_Def)(nil))
}

// =============================================================================
// 6. GitHub Blockquote Alerts (.Blockquote_Alerts) — blockquotes_tags.rs
// =============================================================================

@(test)
test_github_blockquote_alerts :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Blockquote_Alerts}}

	cases := [?]struct {
		tag:  string,
		kind: Alert_Kind,
		cls:  string,
	}{
		{"[!NOTE]", .Note, "markdown-alert-note"},
		{"[!TIP]", .Tip, "markdown-alert-tip"},
		{"[!IMPORTANT]", .Important, "markdown-alert-important"},
		{"[!WARNING]", .Warning, "markdown-alert-warning"},
		{"[!CAUTION]", .Caution, "markdown-alert-caution"},
		{"[!caution]  \t", .Caution, "markdown-alert-caution"},
	}

	for tc in cases {
		arena.reset(&a)
		md, _ := strings.concatenate({"> ", tc.tag, "\n> Body line.\n"}, arena.allocator(&a))
		res := parse_string(&a, md, nil, opts)
		testing.expect(t, res.doc != nil && len(res.doc.blocks) == 1)
		bq, bq_ok := res.doc.blocks[0].(^Block_Quote)
		testing.expect_value(t, bq_ok, true)
		testing.expect_value(t, bq.alert_kind, tc.kind)
		testing.expect_value(t, bq.header.meta, u16(tc.kind))
		html, err := render_html(res.doc, arena.allocator(&a))
		testing.expect_value(t, err, mem.Allocator_Error.None)
		exp, _ := strings.concatenate({"<blockquote class=\"", tc.cls, "\">\n<p>Body line.</p>\n</blockquote>\n"}, arena.allocator(&a))
		testing.expect_value(t, html, exp)
	}

	// Empty alert blockquote, repeated [!CAUTION] on line 3 stays literal, nested alerts, unknown [!Hello]
	expect_html(t, &a, "> [!CAUTION]\n", "<blockquote class=\"markdown-alert-caution\">\n</blockquote>\n", opts)
	expect_html(
		t,
		&a,
		"> [!CAUTION]\n> Line 1.\n> [!CAUTION]\n> Line 2.\n",
		"<blockquote class=\"markdown-alert-caution\">\n<p>Line 1.\n[!CAUTION]\nLine 2.</p>\n</blockquote>\n",
		opts,
	)
	expect_html(
		t,
		&a,
		"> [!CAUTION]\n> Line 1.\n> > [!TIP]\n> > Line 2.\n",
		"<blockquote class=\"markdown-alert-caution\">\n<p>Line 1.</p>\n<blockquote class=\"markdown-alert-tip\">\n<p>Line 2.</p>\n</blockquote>\n</blockquote>\n",
		opts,
	)
	expect_html(
		t,
		&a,
		"> [!Hello]\n> Normal quote.\n",
		"<blockquote>\n<p>[!Hello]\nNormal quote.</p>\n</blockquote>\n",
		opts,
	)

	// Disabled in pure CommonMark ({})
	expect_html(
		t,
		&a,
		"> [!NOTE]\n> Body.\n",
		"<blockquote>\n<p>[!NOTE]\nBody.</p>\n</blockquote>\n",
		MD_OPTIONS_COMMONMARK,
	)
}

// =============================================================================
// 7. Frontmatter (.Frontmatter) — YAML KV + TOML + Diagnostics + Host Spans
// =============================================================================

@(test)
test_frontmatter_yaml_toml_and_diagnostics :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	opts := Parse_Options{dialects = {.Frontmatter}}

	// 1. YAML KV frontmatter with quotes, escapes, comments, and exact host spans
	yaml_src :=
		"---\n" +
		"# leading comment\n" +
		"title: \"Mimir \\\"Fast\\\" Engine\" # inline comment\n" +
		"author: 'Ada''s Notes'\n" +
		"version: 2 # bump\n" +
		"draft: false\n" +
		"---\n" +
		"# Heading\n"

	bag := make_gfm_bag(t, &a)
	res := parse_string(&a, yaml_src, &bag, opts)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, len(bag.items), 0)
	fm := document_frontmatter(res.doc)
	testing.expect(t, fm != nil)
	testing.expect_value(t, fm.format, Frontmatter_Format.YAML)
	testing.expect_value(t, fm.delimiter, "---")
	testing.expect_value(t, yaml_src[fm.body_span.start:fm.body_span.end], fm.raw)
	testing.expect_value(t, len(fm.entries), 4)

	testing.expect_value(t, fm.entries[0].key, "title")
	testing.expect_value(t, yaml_src[fm.entries[0].key_span.start:fm.entries[0].key_span.end], "title")
	testing.expect_value(t, fm.entries[0].value, "Mimir \"Fast\" Engine")

	testing.expect_value(t, fm.entries[1].key, "author")
	testing.expect_value(t, fm.entries[1].value, "Ada's Notes")

	testing.expect_value(t, fm.entries[2].key, "version")
	testing.expect_value(t, fm.entries[2].value, "2")
	testing.expect_value(t, yaml_src[fm.entries[2].value_span.start:fm.entries[2].value_span.end], "2")

	testing.expect_value(t, fm.entries[3].key, "draft")
	testing.expect_value(t, fm.entries[3].value, "false")

	// Frontmatter emits no HTML
	html, herr := render_html(res.doc, arena.allocator(&a))
	testing.expect_value(t, herr, mem.Allocator_Error.None)
	testing.expect_value(t, html, "<h1>Heading</h1>\n")

	// 2. YAML closed with `...`
	expect_html(t, &a, "---\ntitle: example\n...\nBody\n", "<p>Body</p>\n", opts)

	// 3. TOML `+++` frontmatter
	arena.reset(&a)
	toml_src := "+++\ntitle = \"Doc\"\ncount = 7\n+++\nHello\n"
	res2 := parse_string(&a, toml_src, nil, opts)
	fm2 := document_frontmatter(res2.doc)
	testing.expect(t, fm2 != nil)
	testing.expect_value(t, fm2.format, Frontmatter_Format.TOML)
	testing.expect_value(t, fm2.delimiter, "+++")
	testing.expect_value(t, toml_src[fm2.body_span.start:fm2.body_span.end], "title = \"Doc\"\ncount = 7\n")
	html2, _ := render_html(res2.doc, arena.allocator(&a))
	testing.expect_value(t, html2, "<p>Hello</p>\n")

	// 4. Disambiguation: `---\n---\n`, blank line after `---`, indented `    ---`, mid-doc `---`
	expect_html(t, &a, "---\n---\n", "<hr />\n<hr />\n", opts)
	expect_html(t, &a, "---\n\ntitle: x\n---\n", "<hr />\n<h2>title: x</h2>\n", opts)
	expect_html(t, &a, "    ---\n    Things\n    ---\n", "<pre><code>---\nThings\n---\n</code></pre>\n", opts)

	// 5. Unclosed frontmatter diagnostic (`---` and `+++`)
	arena.reset(&a)
	bag_unclosed := make_gfm_bag(t, &a)
	res_u1 := parse_string(&a, "---\ntitle: unclosed\n", &bag_unclosed, opts)
	testing.expect(t, document_frontmatter(res_u1.doc) == nil)
	has_unclosed_diag := false
	for d in bag_unclosed.items {
		if d.code == DIAG_M_MD_UNCLOSED_FRONTMATTER {
			has_unclosed_diag = true
		}
	}
	testing.expect_value(t, has_unclosed_diag, true)

	arena.reset(&a)
	bag_unclosed2 := make_gfm_bag(t, &a)
	_ = parse_string(&a, "+++\ntitle = \"unclosed\"\n", &bag_unclosed2, opts)
	has_unclosed_toml := false
	for d in bag_unclosed2.items {
		if d.code == DIAG_M_MD_UNCLOSED_FRONTMATTER {
			has_unclosed_toml = true
		}
	}
	testing.expect_value(t, has_unclosed_toml, true)

	// 6. Malformed YAML KV line diagnostic
	arena.reset(&a)
	bag_inv := make_gfm_bag(t, &a)
	res_inv := parse_string(&a, "---\nbad line without colon\nkey: \"unclosed quote\nvalid: ok\n---\n", &bag_inv, opts)
	fm_inv := document_frontmatter(res_inv.doc)
	testing.expect(t, fm_inv != nil)
	testing.expect_value(t, len(fm_inv.entries), 1)
	testing.expect_value(t, fm_inv.entries[0].key, "valid")
	inv_count := 0
	for d in bag_inv.items {
		if d.code == DIAG_M_MD_INVALID_FRONTMATTER {
			inv_count += 1
		}
	}
	testing.expect_value(t, inv_count, 2)
}

// =============================================================================
// 8. Walk & AI-Agent Query API + Zero Implicit Allocations (MD_OPTIONS_DOCS)
// =============================================================================

@(test)
test_walk_query_api_and_zero_implicit_allocs :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	bag := make_gfm_bag(t, &a)

	doc_src :=
		"---\n" +
		"title: API Guide\n" +
		"---\n" +
		"# Intro *Fast*\n\n" +
		"Visit [Mimir](https://mimir.dev) or www.example.com and ~~old~~[^f1].\n\n" +
		"## Code Samples\n\n" +
		"```ts\nconst a: number = 1;\n```\n\n" +
		"```css\n.x { color: red; }\n```\n\n" +
		"```TS\nconst b: string = \"hi\";\n```\n\n" +
		"- [x] Ship Phase 2\n\n" +
		"[^f1]: Footnote body.\n"

	// Prove zero implicit heap allocations across parse + walk + queries + HTML render!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	res := parse_string(&a, doc_src, &bag, MD_OPTIONS_DOCS)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect(t, res.doc != nil)

	alloc := arena.allocator(&a)

	// document_frontmatter
	fm := document_frontmatter(res.doc)
	testing.expect(t, fm != nil)
	testing.expect_value(t, fm.entries[0].value, "API Guide")

	// find_headings + extract_plain_text
	headings, h_err := find_headings(res.doc, alloc)
	testing.expect_value(t, h_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(headings), 2)
	h0_txt, t_err := extract_plain_text(headings[0].inlines, alloc)
	testing.expect_value(t, t_err, mem.Allocator_Error.None)
	testing.expect_value(t, h0_txt, "Intro Fast")

	// find_links & find_autolinks
	links, l_err := find_links(res.doc, alloc)
	testing.expect_value(t, l_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(links), 1)
	testing.expect_value(t, links[0].dest, "https://mimir.dev")

	autolinks, al_err := find_autolinks(res.doc, alloc)
	testing.expect_value(t, al_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(autolinks), 1)
	testing.expect_value(t, autolinks[0].dest, "http://www.example.com")

	// find_code_blocks & find_code_blocks_by_lang (case-insensitive)
	all_cb, cb_err := find_code_blocks(res.doc, alloc)
	testing.expect_value(t, cb_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(all_cb), 3)

	ts_cb, ts_err := find_code_blocks_by_lang(res.doc, "ts", alloc)
	testing.expect_value(t, ts_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(ts_cb), 2)

	css_cb, css_err := find_code_blocks_by_lang(res.doc, "css", alloc)
	testing.expect_value(t, css_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(css_cb), 1)

	// Pre-order / post-order Visitor + Stop + Depth guard
	Walk_Stats :: struct {
		enter_blocks:  int,
		leave_blocks:  int,
		enter_inlines: int,
		leave_inlines: int,
	}
	stats: Walk_Stats
	v := Visitor{
		user_data = &stats,
		enter_block = proc(v: ^Visitor, node: Block_Node) -> Walk_Action {
			(^Walk_Stats)(v.user_data).enter_blocks += 1
			return .Continue
		},
		leave_block = proc(v: ^Visitor, node: Block_Node) {
			(^Walk_Stats)(v.user_data).leave_blocks += 1
		},
		enter_inline = proc(v: ^Visitor, node: Inline_Node) -> Walk_Action {
			(^Walk_Stats)(v.user_data).enter_inlines += 1
			return .Continue
		},
		leave_inline = proc(v: ^Visitor, node: Inline_Node) {
			(^Walk_Stats)(v.user_data).leave_inlines += 1
		},
	}
	walk_document(res.doc, &v)
	testing.expect(t, stats.enter_blocks >= 8)
	testing.expect_value(t, stats.enter_blocks, stats.leave_blocks)
	testing.expect(t, stats.enter_inlines >= 8)
	testing.expect_value(t, stats.enter_inlines, stats.leave_inlines)

	// Depth guard triggers cleanly
	v_shallow := Visitor{max_depth = 2}
	walk_document(res.doc, &v_shallow)
	testing.expect_value(t, v_shallow.depth_hit, true)

	// Document plain text extraction
	doc_txt, dt_err := extract_plain_text(res.doc, alloc)
	testing.expect_value(t, dt_err, mem.Allocator_Error.None)
	testing.expect(t, strings.contains(doc_txt, "Intro Fast"))
	testing.expect(t, strings.contains(doc_txt, "Ship Phase 2"))
}

// =============================================================================
// 9. Real Cross-Engine Handoff Test (Markdown -> TOML + TypeScript + CSS)
// =============================================================================

@(test)
test_cross_engine_handoff_toml_ts_css :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	bag := make_gfm_bag(t, &a)

	md_src :=
		"+++\n" +
		"title = \"Mimir Cross-Engine\"\n" +
		"version = 2\n" +
		"\n" +
		"[author]\n" +
		"name = \"Ada\"\n" +
		"+++\n\n" +
		"# Architecture Guide\n\n" +
		"TypeScript snippet:\n\n" +
		"```ts filename=\"demo.ts\"\n" +
		"export const answer: number = 42;\n" +
		"```\n\n" +
		"CSS snippet:\n\n" +
		"```css\n" +
		".card {\n" +
		"  color: #123456;\n" +
		"  padding: 1rem;\n" +
		"}\n" +
		"```\n"

	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "guide.md", md_src, {})
	testing.expect_value(t, sf_err, nil)

	// 1. Parse host Markdown document with MD_OPTIONS_DOCS (all GFM + Frontmatter).
	md_res := parse(&a, &host_sf, &bag, MD_OPTIONS_DOCS)
	testing.expect_value(t, md_res.oom_hit, false)
	testing.expect_value(t, md_res.has_errors, false)
	testing.expect(t, md_res.doc != nil)

	// 2. Hand off TOML frontmatter `fm.body_span` -> `packages/toml` with host base_offset!
	fm := document_frontmatter(md_res.doc)
	testing.expect(t, fm != nil)
	testing.expect_value(t, fm.format, Frontmatter_Format.TOML)

	toml_slice, toml_sl_ok := source.slice(&host_sf, fm.body_span)
	testing.expect_value(t, toml_sl_ok, true)

	toml_desc := host_sf.desc
	toml_desc.base_offset = fm.body_span.start
	toml_sf := source.Source_File{
		text = toml_slice,
		path = host_sf.path,
		desc = toml_desc,
		id   = host_sf.id,
	}
	toml_res := toml.parse(&a, &toml_sf, &bag)
	testing.expect_value(t, toml_res.oom_hit, false)
	testing.expect_value(t, toml_res.has_errors, false)
	testing.expect(t, toml_res.doc != nil && toml_res.doc.root != nil)

	title_entry, title_ok := toml.table_get(toml_res.doc.root, "title")
	testing.expect_value(t, title_ok, true)
	testing.expect_value(t, title_entry.value.str_val, "Mimir Cross-Engine")

	// Assert TOML key_span & value.span slice back to EXACT host `.md` bytes!
	tkey_host, tkey_ok := source.slice(&host_sf, title_entry.key_span)
	testing.expect_value(t, tkey_ok, true)
	testing.expect_value(t, tkey_host, "title")

	tval_host, tval_ok := source.slice(&host_sf, title_entry.value.span)
	testing.expect_value(t, tval_ok, true)
	testing.expect_value(t, tval_host, "\"Mimir Cross-Engine\"")

	author_name_val, an_ok := toml.table_get_path(toml_res.doc.root, "author", "name")
	testing.expect_value(t, an_ok, true)
	testing.expect_value(t, author_name_val.str_val, "Ada")
	an_host, an_sl_ok := source.slice(&host_sf, author_name_val.span)
	testing.expect_value(t, an_sl_ok, true)
	testing.expect_value(t, an_host, "\"Ada\"")

	// 3. Hand off ```ts `cb.body_span` -> `mimir:parser.parse_section`!
	ts_blocks, ts_find_err := find_code_blocks_by_lang(md_res.doc, "ts", arena.allocator(&a))
	testing.expect_value(t, ts_find_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(ts_blocks), 1)
	ts_cb := ts_blocks[0]
	testing.expect_value(t, ts_cb.body_contiguous, true)

	ts_res := js_parser.parse_section(
		&a,
		&host_sf,
		ts_cb.body_span,
		source.descriptor_ts(.Module),
		&bag,
	)
	testing.expect_value(t, ts_res.has_errors, false)
	testing.expect(t, ts_res.program != nil && len(ts_res.program.body) == 1)

	exp_decl, exp_ok := ts_res.program.body[0].(^js_ast.Export_Declaration)
	testing.expect_value(t, exp_ok, true)
	exp_host, exp_sl_ok := source.slice(&host_sf, exp_decl.span)
	testing.expect_value(t, exp_sl_ok, true)
	testing.expect_value(t, exp_host, "export const answer: number = 42;")

	var_decl, var_ok := exp_decl.declaration.(^js_ast.Variable_Declaration)
	testing.expect_value(t, var_ok, true)
	testing.expect_value(t, len(var_decl.declarations), 1)
	decl0 := var_decl.declarations[0]
	bind_id, bind_ok := decl0.binding.(^js_ast.Binding_Ident)
	testing.expect_value(t, bind_ok, true)
	testing.expect_value(t, bind_id.name, "answer")
	bind_host, bind_sl_ok := source.slice(&host_sf, bind_id.span)
	testing.expect_value(t, bind_sl_ok, true)
	testing.expect_value(t, bind_host, "answer")

	init_host, init_sl_ok := source.slice(&host_sf, js_ast.expr_span(decl0.init))
	testing.expect_value(t, init_sl_ok, true)
	testing.expect_value(t, init_host, "42")

	// 4. Hand off ```css `cb.body_span` -> `mimir_css:parser.parse_section`!
	css_blocks, css_find_err := find_code_blocks_by_lang(md_res.doc, "css", arena.allocator(&a))
	testing.expect_value(t, css_find_err, mem.Allocator_Error.None)
	testing.expect_value(t, len(css_blocks), 1)
	css_cb := css_blocks[0]
	testing.expect_value(t, css_cb.body_contiguous, true)

	css_res := css_parser.parse_section(&a, &host_sf, css_cb.body_span, &bag)
	testing.expect_value(t, css_res.oom_hit, false)
	testing.expect_value(t, css_res.has_errors, false)
	testing.expect(t, css_res.sheet != nil && len(css_res.sheet.items) == 1)

	rule, rule_ok := css_res.sheet.items[0].(^css_ast.Style_Rule)
	testing.expect_value(t, rule_ok, true)
	prelude_host, pre_sl_ok := source.slice(&host_sf, rule.prelude_span)
	testing.expect_value(t, pre_sl_ok, true)
	testing.expect_value(t, strings.trim_space(prelude_host), ".card")
	testing.expect_value(t, len(rule.items), 2)

	decl_color, dc_ok := rule.items[0].(^css_ast.Declaration)
	testing.expect_value(t, dc_ok, true)
	testing.expect_value(t, decl_color.name, "color")
	dc_name_host, dcn_ok := source.slice(&host_sf, decl_color.name_span)
	testing.expect_value(t, dcn_ok, true)
	testing.expect_value(t, dc_name_host, "color")
	dc_full_host, dcf_ok := source.slice(&host_sf, decl_color.span)
	testing.expect_value(t, dcf_ok, true)
	testing.expect_value(t, dc_full_host, "color: #123456;")

	decl_pad, dp_ok := rule.items[1].(^css_ast.Declaration)
	testing.expect_value(t, dp_ok, true)
	testing.expect_value(t, decl_pad.name, "padding")
	dp_full_host, dpf_ok := source.slice(&host_sf, decl_pad.span)
	testing.expect_value(t, dpf_ok, true)
	testing.expect_value(t, dp_full_host, "padding: 1rem;")
}

// =============================================================================
// 10. P1 GFM / HTML Quadratic DoS & Escaping Regression Tests
// =============================================================================

@(test)
test_gfm_dos_trailing_parens_and_www_rescan :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)
	buf_a := make_gfm_arena(t)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)
	opts := Parse_Options{dialects = {.Autolinks}}

	limit := 200 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 40 * time.Millisecond
	parse_limit := 400 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 100 * time.Millisecond

	// P0-1: "http://a.b/" + ")" * 50_000 must trim trailing parens in O(N), not O(N^2).
	{
		sb, _ := strings.builder_make_len_cap(0, 50_032, ba)
		strings.write_string(&sb, "http://a.b/")
		for _ in 0 ..< 50_000 {
			strings.write_byte(&sb, ')')
		}
		input := strings.to_string(sb)

		arena.reset(&a)
		t0 := time.tick_now()
		res := parse_string(&a, input, nil, opts)
		elapsed := time.tick_since(t0)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < limit, "P0-1 trailing parens DoS regression: took %v (limit %v)", elapsed, limit)

		als, al_err := find_autolinks(res.doc, arena.allocator(&a))
		testing.expect_value(t, al_err, mem.Allocator_Error.None)
		testing.expect_value(t, len(als), 1)
		testing.expect_value(t, als[0].dest, "http://a.b/")
	}

	// P0-1 correctness with one balanced paren + 50,000 trailing unmatched parens.
	{
		arena.reset(&buf_a)
		sb, _ := strings.builder_make_len_cap(0, 50_032, ba)
		strings.write_string(&sb, "http://a.b/x(y")
		for _ in 0 ..< 50_000 {
			strings.write_byte(&sb, ')')
		}
		input := strings.to_string(sb)

		arena.reset(&a)
		t0 := time.tick_now()
		res := parse_string(&a, input, nil, opts)
		elapsed := time.tick_since(t0)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < limit, "P0-1 balanced+trailing parens DoS regression: took %v (limit %v)", elapsed, limit)

		als, al_err := find_autolinks(res.doc, arena.allocator(&a))
		testing.expect_value(t, al_err, mem.Allocator_Error.None)
		testing.expect_value(t, len(als), 1)
		testing.expect_value(t, als[0].dest, "http://a.b/x(y)")
	}

	// P0-2: "_www." * 10_000 + "a_b" must scan in O(N), not O(N^2).
	{
		arena.reset(&buf_a)
		sb, _ := strings.builder_make_len_cap(0, 50_016, ba)
		for _ in 0 ..< 10_000 {
			strings.write_string(&sb, "_www.")
		}
		strings.write_string(&sb, "a_b")
		input := strings.to_string(sb)

		// Direct autolink scan itself must be sub-5ms (O(N), zero rescanning).
		scan_limit := 50 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 5 * time.Millisecond
		ts := time.tick_now()
		_, _, _, found := find_next_gfm_autolink(input, 0)
		scan_elapsed := time.tick_since(ts)
		testing.expect_value(t, found, false)
		testing.expectf(t, scan_elapsed < scan_limit, "P0-2 find_next_gfm_autolink DoS regression: took %v (limit %v)", scan_elapsed, scan_limit)

		// End-to-end parse_string (includes 10k '_' emphasis delimiter tokens in debug build).
		arena.reset(&a)
		t0 := time.tick_now()
		res := parse_string(&a, input, nil, opts)
		elapsed := time.tick_since(t0)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < parse_limit, "P0-2 _www. rescan DoS regression: took %v (limit %v)", elapsed, parse_limit)

		als, al_err := find_autolinks(res.doc, arena.allocator(&a))
		testing.expect_value(t, al_err, mem.Allocator_Error.None)
		testing.expect_value(t, len(als), 0)
	}

	// P0-2 correctness: valid www. after empty segment (`..`) must STILL match!
	expect_html(
		t,
		&a,
		"www.._www.example.com and www.a.._www.example.com and _www.a_www.._www.example.com\n",
		"<p>www.._<a href=\"http://www.example.com\">www.example.com</a> and www.a.._<a href=\"http://www.example.com\">www.example.com</a> and _www.a_www.._<a href=\"http://www.example.com\">www.example.com</a></p>\n",
		opts,
	)
}

@(test)
test_gfm_dos_footnotes_and_table_backticks :: proc(t: ^testing.T) {
	a: arena.Arena
	init_err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&a)

	buf_a: arena.Arena
	buf_err := arena.init(&buf_a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect_value(t, buf_err, nil)
	defer arena.destroy(&buf_a)
	ba := arena.allocator(&buf_a)

	// P0-3: 5,000 unique footnotes must render HTML in O(N) via hash index, not O(N^2) linear scan.
	{
		FN_COUNT :: 5_000
		sb, _ := strings.builder_make_len_cap(0, FN_COUNT * 28, ba)
		for i in 0 ..< FN_COUNT {
			fmt.sbprintf(&sb, "[^f%d] ", i)
		}
		strings.write_string(&sb, "[^f0]\n\n")
		for i in 0 ..< FN_COUNT {
			fmt.sbprintf(&sb, "[^f%d]: note %d\n", i, i)
		}
		input := strings.to_string(sb)

		arena.reset(&a)
		opts := Parse_Options{dialects = {.Footnotes}}
		res := parse_string(&a, input, nil, opts)
		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expect_value(t, len(res.doc.footnote_defs), FN_COUNT)

		render_limit := 500 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 150 * time.Millisecond
		t0 := time.tick_now()
		html, herr := render_html(res.doc, arena.allocator(&a))
		elapsed := time.tick_since(t0)

		testing.expect_value(t, herr, mem.Allocator_Error.None)
		testing.expectf(t, elapsed < render_limit, "P0-3 5k footnotes render_html DoS regression: took %v (limit %v)", elapsed, render_limit)
		testing.expect(t, strings.contains(html, `<a href="#f0">1</a>`))
		testing.expect(t, strings.contains(html, `<a href="#f4999">5000</a>`))
		testing.expect(t, strings.contains(html, `id="f4999"><sup class="footnote-definition-label">5000</sup>`))
	}

	// P0-4: Unclosed backticks inside GFM table row must scan in O(N), not O(N^1.5)/O(N^2).
	{
		arena.reset(&buf_a)
		sb, _ := strings.builder_make_len_cap(0, 40_000, ba)
		strings.write_string(&sb, "| h1 | h2 |\n| --- | --- |\n| ")
		for _ in 0 ..< 10_000 {
			strings.write_string(&sb, "`a ")
		}
		strings.write_string(&sb, " | end |\n")
		input := strings.to_string(sb)

		arena.reset(&a)
		opts := Parse_Options{dialects = {.Tables}}
		table_limit := 100 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 15 * time.Millisecond
		t0 := time.tick_now()
		res := parse_string(&a, input, nil, opts)
		elapsed := time.tick_since(t0)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < table_limit, "P0-4 unclosed table backticks DoS regression: took %v (limit %v)", elapsed, table_limit)
		testing.expect_value(t, len(res.doc.blocks), 1)
		tbl, ok := res.doc.blocks[0].(^Table)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, len(tbl.rows), 2)
		testing.expect_value(t, len(tbl.rows[1].cells), 2)
	}

	// P0-4 variant: alternating unclosed backtick run lengths (1, 2, 3, 4) across a table row.
	{
		arena.reset(&buf_a)
		sb, _ := strings.builder_make_len_cap(0, 40_000, ba)
		strings.write_string(&sb, "| h1 | h2 |\n| --- | --- |\n| ")
		for _ in 0 ..< 2_000 {
			strings.write_string(&sb, "` `` ``` ```` x ")
		}
		strings.write_string(&sb, "| ok |\n")
		input := strings.to_string(sb)

		arena.reset(&a)
		opts := Parse_Options{dialects = {.Tables}}
		table_limit := 100 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 15 * time.Millisecond
		t0 := time.tick_now()
		res := parse_string(&a, input, nil, opts)
		elapsed := time.tick_since(t0)

		testing.expect(t, res.doc != nil && !res.oom_hit)
		testing.expectf(t, elapsed < table_limit, "P0-4 alternating table backticks DoS regression: took %v (limit %v)", elapsed, table_limit)
		tbl, ok := res.doc.blocks[0].(^Table)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, len(tbl.rows), 2)
	}
}

@(test)
test_html_simd_escape_and_href_lut_boundaries :: proc(t: ^testing.T) {
	a := make_gfm_arena(t)
	defer arena.destroy(&a)

	// Verify 256-byte HREF_SAFE_LUT matches CommonMark safe char set for every byte 0..=255.
	for bi in 0 ..< 256 {
		b := u8(bi)
		expected := is_ascii_alnum(b)
		if !expected {
			switch b {
			case '-', '_', '.', '!', '~', '*', '\'', '(', ')', ';', '/', '?', ':', '@', '=', '+', '$', ',', '#':
				expected = true
			}
		}
		testing.expectf(t, is_href_safe(b) == expected, "HREF_SAFE_LUT mismatch for byte 0x%02x", b)
	}

	// Verify SIMD HTML escaping across 16-byte chunk boundaries and growth on heavy expansion.
	arena.reset(&a)
	sb, _ := strings.builder_make_len_cap(0, 1024, arena.allocator(&a))
	for _ in 0 ..< 400 {
		strings.write_byte(&sb, '"')
	}
	res := parse_string(&a, strings.to_string(sb))
	testing.expect(t, res.doc != nil && !res.oom_hit)
	// Use heap allocator (context.allocator) to also verify leak-free growth & teardown!
	html, herr := render_html(res.doc, context.allocator)
	testing.expect_value(t, herr, mem.Allocator_Error.None)
	defer delete(html, context.allocator)
	testing.expect_value(t, len(html), 3 + 400 * 6 + 5) // "<p>" + 400*"&quot;" + "</p>\n"
	testing.expect(t, strings.has_prefix(html, "<p>&quot;&quot;"))
	testing.expect(t, strings.has_suffix(html, "&quot;</p>\n"))

	// Empty document with heap allocator must not leak!
	arena.reset(&a)
	empty_res := parse_string(&a, "")
	empty_html, eherr := render_html(empty_res.doc, context.allocator)
	testing.expect_value(t, eherr, mem.Allocator_Error.None)
	testing.expect_value(t, empty_html, "")
	delete(empty_html, context.allocator)
}
