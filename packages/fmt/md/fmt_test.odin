#+vet explicit-allocators
package fmt_md

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import md "../../md"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_make_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
_parse_doc :: proc(t: ^testing.T, a: ^arena.Arena, src: string) -> ^md.Document {
	sf, err := source.from_string(sp.SOURCE_ID_FIRST, "<test.md>", src, {})
	testing.expect(t, err == nil, "source.from_string should succeed")
	res := md.parse(a, &sf, nil, md.MD_OPTIONS_DOCS)
	testing.expect(t, !res.oom_hit, "md.parse should not OOM")
	testing.expect(t, !res.has_errors, "md.parse should not error")
	testing.expect(t, res.doc != nil, "md.parse should return a Document")
	return res.doc
}

@(private = "file")
_inlines_struct_equal :: proc(a, b: []md.Inline_Node) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if md.inline_kind(a[i]) != md.inline_kind(b[i]) {
			return false
		}
		switch na in a[i] {
		case ^md.Text:
			nb := b[i].(^md.Text)
			if na.text != nb.text {
				return false
			}
		case ^md.Soft_Break, ^md.Hard_Break:
			// Equivalent kind suffices.
		case ^md.Code_Span:
			nb := b[i].(^md.Code_Span)
			if na.code != nb.code {
				return false
			}
		case ^md.Emphasis:
			nb := b[i].(^md.Emphasis)
			if !_inlines_struct_equal(na.children, nb.children) {
				return false
			}
		case ^md.Strong:
			nb := b[i].(^md.Strong)
			if !_inlines_struct_equal(na.children, nb.children) {
				return false
			}
		case ^md.Strikethrough:
			nb := b[i].(^md.Strikethrough)
			if !_inlines_struct_equal(na.children, nb.children) {
				return false
			}
		case ^md.Link:
			nb := b[i].(^md.Link)
			if na.dest != nb.dest || na.title != nb.title || !_inlines_struct_equal(na.children, nb.children) {
				return false
			}
		case ^md.Image:
			nb := b[i].(^md.Image)
			if na.dest != nb.dest || na.title != nb.title || !_inlines_struct_equal(na.children, nb.children) {
				return false
			}
		case ^md.Autolink:
			nb := b[i].(^md.Autolink)
			if na.dest != nb.dest || na.label != nb.label || na.is_email != nb.is_email {
				return false
			}
		case ^md.Html_Inline:
			nb := b[i].(^md.Html_Inline)
			if na.raw != nb.raw {
				return false
			}
		case ^md.Footnote_Ref:
			nb := b[i].(^md.Footnote_Ref)
			if na.normalized_label != nb.normalized_label {
				return false
			}
		case ^md.Task_Marker:
			nb := b[i].(^md.Task_Marker)
			if na.checked != nb.checked {
				return false
			}
		}
	}
	return true
}

@(private = "file")
_blocks_struct_equal :: proc(a, b: []md.Block_Node) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if md.block_kind(a[i]) != md.block_kind(b[i]) {
			return false
		}
		switch na in a[i] {
		case ^md.Document:
			nb := b[i].(^md.Document)
			if !_blocks_struct_equal(na.blocks, nb.blocks) {
				return false
			}
		case ^md.Heading:
			nb := b[i].(^md.Heading)
			if na.level != nb.level || !_inlines_struct_equal(na.inlines, nb.inlines) {
				return false
			}
		case ^md.Paragraph:
			nb := b[i].(^md.Paragraph)
			if !_inlines_struct_equal(na.inlines, nb.inlines) {
				return false
			}
		case ^md.Block_Quote:
			nb := b[i].(^md.Block_Quote)
			if na.alert_kind != nb.alert_kind || !_blocks_struct_equal(na.blocks, nb.blocks) {
				return false
			}
		case ^md.List:
			nb := b[i].(^md.List)
			if na.ordered != nb.ordered || na.tight != nb.tight || na.start != nb.start || len(na.items) != len(nb.items) {
				return false
			}
			for j in 0 ..< len(na.items) {
				if na.items[j].task_state != nb.items[j].task_state {
					return false
				}
				if !_blocks_struct_equal(na.items[j].blocks, nb.items[j].blocks) {
					return false
				}
			}
		case ^md.List_Item:
			nb := b[i].(^md.List_Item)
			if na.task_state != nb.task_state || !_blocks_struct_equal(na.blocks, nb.blocks) {
				return false
			}
		case ^md.Code_Block:
			nb := b[i].(^md.Code_Block)
			if na.lang != nb.lang || na.info != nb.info || na.body != nb.body {
				return false
			}
		case ^md.Html_Block:
			nb := b[i].(^md.Html_Block)
			if na.raw != nb.raw {
				return false
			}
		case ^md.Thematic_Break:
			// Equivalent kind suffices.
		case ^md.Link_Ref_Def:
			nb := b[i].(^md.Link_Ref_Def)
			if na.normalized_label != nb.normalized_label || na.dest != nb.dest || na.title != nb.title {
				return false
			}
		case ^md.Frontmatter:
			nb := b[i].(^md.Frontmatter)
			if na.format != nb.format || na.raw != nb.raw {
				return false
			}
		case ^md.Table:
			nb := b[i].(^md.Table)
			if len(na.alignments) != len(nb.alignments) || len(na.rows) != len(nb.rows) {
				return false
			}
			for c in 0 ..< len(na.alignments) {
				if na.alignments[c] != nb.alignments[c] {
					return false
				}
			}
			for r in 0 ..< len(na.rows) {
				ra := na.rows[r]
				rb := nb.rows[r]
				if ra.is_header != rb.is_header || len(ra.cells) != len(rb.cells) {
					return false
				}
				for c in 0 ..< len(ra.cells) {
					if ra.cells[c].align != rb.cells[c].align || !_inlines_struct_equal(ra.cells[c].inlines, rb.cells[c].inlines) {
						return false
					}
				}
			}
		case ^md.Table_Row, ^md.Table_Cell:
		case ^md.Footnote_Def:
			nb := b[i].(^md.Footnote_Def)
			if na.normalized_label != nb.normalized_label || !_blocks_struct_equal(na.blocks, nb.blocks) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
_verify_idempotent_and_semantic :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	check_html: bool = true,
	check_ast: bool = true,
) -> string {
	out_a := _make_arena(t)
	defer arena.destroy(&out_a)

	res1 := format_md(src, opts, {}, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res1.ok, "first format_md pass should succeed")

	res2 := format_md(res1.output, opts, {}, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res2.ok, "second format_md pass should succeed")
	testing.expect_value(t, res2.output, res1.output)
	testing.expect_value(t, res2.changed, false)

	if check_ast || check_html {
		pa := _make_arena(t)
		defer arena.destroy(&pa)
		doc1 := _parse_doc(t, &pa, src)
		doc2 := _parse_doc(t, &pa, res1.output)

		if check_ast {
			testing.expect(t, _blocks_struct_equal(doc1.blocks, doc2.blocks), "re-parsed AST should match original structure")
		}
		if check_html {
			html1, e1 := md.render_html(doc1, arena.allocator(&pa))
			html2, e2 := md.render_html(doc2, arena.allocator(&pa))
			testing.expect(t, e1 == .None && e2 == .None, "render_html should succeed")
			testing.expect_value(t, html2, html1)
		}
	}

	// Copy to allocator so caller can inspect outside arena lifetime if needed.
	cloned, c_err := strings.clone(res1.output, context.allocator)
	testing.expect(t, c_err == .None, "strings.clone should succeed")
	return cloned
}

// =============================================================================
// Mock Embedded Formatter Hook
// =============================================================================

@(private = "file")
Mock_Hook_State :: struct {
	calls:          int,
	last_lang:      ir.Embedded_Lang,
	seen_langs:     bit_set[ir.Embedded_Lang],
	fail_on_prefix: string,
}

@(private = "file")
_mock_embedded_proc :: proc(
	user_data: rawptr,
	lang: ir.Embedded_Lang,
	src: string,
	opts: ir.Format_Options,
	a: ^arena.Arena,
) -> (
	formatted: string,
	ok: bool,
) {
	_ = opts
	st := (^Mock_Hook_State)(user_data)
	st.calls += 1
	st.last_lang = lang
	st.seen_langs += {lang}

	if len(st.fail_on_prefix) > 0 && strings.has_prefix(strings.trim_space(src), st.fail_on_prefix) {
		return "", false
	}

	// Deterministic idempotent mock formatting:
	// - Trim leading/trailing blank space per line, normalize "a=1" -> "a = 1" for JS/TS,
	//   or "key:val" -> "key: val" for YAML, ending with '\n'.
	trimmed := strings.trim_space(src)
	if len(trimmed) == 0 {
		return "", true
	}

	if lang == .JS || lang == .TS || lang == .JSX || lang == .TSX {
		if trimmed == "const x=1" || trimmed == "const x = 1;" {
			res, err := arena.alloc_string(a, "const x = 1;\n")
			return res, err == nil
		}
	}
	if lang == .JSON {
		if trimmed == "{\"a\":1,\"b\":2}" || trimmed == "{\n  \"a\": 1,\n  \"b\": 2\n}" {
			res, err := arena.alloc_string(a, "{\n  \"a\": 1,\n  \"b\": 2\n}\n")
			return res, err == nil
		}
	}
	if lang == .YAML {
		if trimmed == "title:Mimir\nauthor:Core" || trimmed == "title: Mimir\nauthor: Core" {
			res, err := arena.alloc_string(a, "title: Mimir\nauthor: Core\n")
			return res, err == nil
		}
		if trimmed == "UNSAFE_FM" {
			res, err := arena.alloc_string(a, "---\nfoo: bar\n")
			return res, err == nil
		}
	}

	// Generic idempotent fallback: trimmed + "\n".
	out, err := arena.alloc_concat(a, trimmed, "\n")
	return out, err == nil
}

// =============================================================================
// Core Formatting, Tables, Lists, Blockquotes, Inlines & README Tests
// =============================================================================

@(test)
test_headings_and_thematic_breaks :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"Main Title\n",
		"==========\n",
		"\n",
		"Section Two\n",
		"-----------\n",
		"\n",
		"###   Trimmed Heading   ###\n",
		"\n",
		"#### Heading ending with hash \\#\n",
		"\n",
		"***\n",
		"\n",
		"_ _ _\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	expected := strings.concatenate({
		"# Main Title\n",
		"\n",
		"## Section Two\n",
		"\n",
		"### Trimmed Heading\n",
		"\n",
		"#### Heading ending with hash \\#\n",
		"\n",
		"---\n",
		"\n",
		"---\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	testing.expect_value(t, out, expected)
}

@(test)
test_inlines_code_spans_links_and_escaping :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"Mix _italic_, __bold__, ~~strike~~, and **nested _emph_** plus *a*_b_.\n",
		"\n",
		"Code spans: `simple`, ``a `b` c``, `` `edge` ``, ``  padded  ``, ` `, and `a ``b`` c`.\n",
		"\n",
		"Links: [site](https://example.com \"Title\"), [empty](), [titled](<> \"T\"), [sp](<https://example.com/a b>), ![logo](img.png \"Logo\").\n",
		"\n",
		"Autolinks: <https://mimir.dev>, <dev@mimir.dev>, and www.example.org.\n",
		"\n",
		"Hard break via spaces  \n",
		"and backslash\\\n",
		"continues with <span>raw html</span>.\n",
		"\n",
		"Escapes: snake_case_name, 2 * 3, \\*literal\\*, \\<not-tag\\>, \\&copy;, \\`tick\\`, and bang\\![link](https://example.com).\n",
		"\n",
		"Line-start escapes:\n",
		"\\# not heading\n",
		"\\> not quote\n",
		"\\- not list\n",
		"1\\. not ordered\n",
		"\n",
		"Reference [docs][d], [collapsed][], [shortcut], and literal \\[docs] vs normal [array].\n",
		"\n",
		"[d]: https://docs.example.com \"Docs\"\n",
		"[collapsed]: https://collapsed.example.com\n",
		"[shortcut]: https://shortcut.example.com\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "*italic*"), "emphasis should normalize to *...*")
	testing.expect(t, strings.contains(out, "**bold**"), "strong should normalize to **...**")
	testing.expect(t, strings.contains(out, "~~strike~~"), "strikethrough should use ~~...~~")
	testing.expect(t, strings.contains(out, "**nested _emph_**"), "nested emphasis inside strong should stay unambiguous")
	testing.expect(t, strings.contains(out, "``a `b` c``"), "inline code with inner backtick should use double backticks")
	testing.expect(t, strings.contains(out, "`` `edge` ``"), "inline code with leading/trailing backtick should pad with spaces")
	testing.expect(t, strings.contains(out, "snake_case_name"), "intraword underscores should not be over-escaped")
	testing.expect(t, strings.contains(out, "2 * 3"), "space-surrounded asterisk should not be over-escaped")
	testing.expect(t, strings.contains(out, "normal [array]"), "non-ref brackets should not be over-escaped")
	testing.expect(t, strings.contains(out, "Hard break via spaces\\\nand backslash\\\n"), "hard breaks should normalize to backslash")
}

@(test)
test_lists_tight_loose_nested_and_tasks :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"## Tight Unordered\n",
		"\n",
		"* alpha\n",
		"* beta\n",
		"  + nested one\n",
		"  + nested two\n",
		"* gamma\n",
		"\n",
		"## Adjacent Distinct Lists\n",
		"\n",
		"* list one\n",
		"+ list two\n",
		"\n",
		"## Ordered & Multi-Digit\n",
		"\n",
		"1) First\n",
		"2) Second\n",
		"   1. Sub-one\n",
		"   2. Sub-two\n",
		"\n",
		"10. Start at ten\n",
		"    continuation line\n",
		"99. Becomes eleven\n",
		"\n",
		"## Task Lists\n",
		"\n",
		"* [ ] Todo item\n",
		"* [x] Done lowercase\n",
		"* [X] Done uppercase\n",
		"\n",
		"## Loose List\n",
		"\n",
		"- Loose item 1\n",
		"\n",
		"  Continuation paragraph.\n",
		"\n",
		"  ```js\n",
		"  const x = 1;\n",
		"  ```\n",
		"\n",
		"- Loose item 2\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "- alpha\n- beta\n  - nested one\n  - nested two\n- gamma\n"), "tight unordered list normalized to -")
	testing.expect(t, strings.contains(out, "- list one\n\n* list two\n"), "adjacent distinct unordered lists alternate marker to stay distinct")
	testing.expect(t, strings.contains(out, "1. First\n2. Second\n   1. Sub-one\n   2. Sub-two\n"), "ordered list normalized cleanly")
	testing.expect(t, strings.contains(out, "10) Start at ten\n    continuation line\n11) Becomes eleven\n"), "adjacent ordered lists alternate delimiter and align multi-digit continuation")
	testing.expect(t, strings.contains(out, "- [ ] Todo item\n- [x] Done lowercase\n- [x] Done uppercase\n"), "task markers normalized to [ ] / [x]")
	testing.expect(t, strings.contains(out, "- Loose item 1\n\n  Continuation paragraph.\n\n  ```js\n  const x = 1;\n  ```\n\n- Loose item 2\n"), "loose list indentation preserved")
}

@(test)
test_subtle_commonmark_edge_cases :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"+++\n",
		"title = \"TOML Frontmatter\"\n",
		"+++\n",
		"\n",
		"-\n",
		"- non-empty\n",
		"\n",
		">\n",
		"\n",
		"```\n",
		"```\n",
		"\n",
		"```\n",
		"\n",
		"```\n",
		"\n",
		"~~~info`tick\n",
		"tilde fence kept\n",
		"~~~\n",
		"\n",
		"- tight paragraph\n",
		"  ***\n",
		"\n",
		"> | k | v |\n",
		"> | :- | -: |\n",
		"> | x | 1 |\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	testing.expect(t, strings.has_prefix(out, "+++\ntitle = \"TOML Frontmatter\"\n+++\n"), "TOML frontmatter preserved")
	testing.expect(t, strings.contains(out, "-\n- non-empty\n"), "empty list item preserved without trailing space")
	testing.expect(t, strings.contains(out, "\n>\n"), "empty blockquote preserved without trailing space")
	testing.expect(t, strings.contains(out, "~~~info`tick\ntilde fence kept\n~~~\n"), "backtick in info string uses tilde fence")
	testing.expect(t, strings.contains(out, "- tight paragraph\n  ***\n"), "thematic break after tight paragraph avoids Setext H2")
	testing.expect(t, strings.contains(out, "> | k    |    v |\n> | :--- | ---: |\n> | x    |    1 |\n"), "table inside blockquote aligned and prefixed")
}

@(test)
test_blockquotes_nested_and_alerts :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"> # Quoted Heading\n",
		">\n",
		"> Paragraph one.\n",
		">\n",
		"> > Nested quote\n",
		"> >\n",
		"> > - item A\n",
		"> > - item B\n",
		">\n",
		"> ```txt\n",
		"> line 1\n",
		">\n",
		"> line 3\n",
		"> ```\n",
		"\n",
		"> [!NOTE]\n",
		"> Helpful alert callout.\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	expected := strings.concatenate({
		"> # Quoted Heading\n",
		">\n",
		"> Paragraph one.\n",
		">\n",
		"> > Nested quote\n",
		"> >\n",
		"> > - item A\n",
		"> > - item B\n",
		">\n",
		"> ```txt\n",
		"> line 1\n",
		">\n",
		"> line 3\n",
		"> ```\n",
		"\n",
		"> [!NOTE]\n",
		"> Helpful alert callout.\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	testing.expect_value(t, out, expected)
}

@(test)
test_gfm_tables_alignment_and_utf8 :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"| Name|Align|Count|Notes|\n",
		"|:---|:---:|---:|---|\n",
		"| café | ok | 42 | `a\\|b` |\n",
		"| 日本語 | centered | 1000 | a \\| b |\n",
		"| a | b | 1 | |\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	expected := strings.concatenate({
		"| Name   |  Align   | Count | Notes  |\n",
		"| :----- | :------: | ----: | ------ |\n",
		"| café   |    ok    |    42 | `a\\|b` |\n",
		"| 日本語 | centered |  1000 | a \\| b |\n",
		"| a      |    b     |     1 |        |\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	testing.expect_value(t, out, expected)
}

@(test)
test_gfm_table_minimum_alignment_markers :: proc(t: ^testing.T) {
	src := "| a | b | c | d |\n| - | :- | :-: | -: |\n| 1 | 2 | 3 | 4 |\n"
	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	expected := strings.concatenate({
		"| a   | b    |   c   |    d |\n",
		"| --- | :--- | :---: | ---: |\n",
		"| 1   | 2    |   3   |    4 |\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	testing.expect_value(t, out, expected)
}

@(test)
test_fenced_code_blocks_and_embedded_hook :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"---\n",
		"title:Mimir\n",
		"author:Core\n",
		"---\n",
		"\n",
		"~~~js\n",
		"const x=1\n",
		"~~~\n",
		"\n",
		"```json\n",
		"{\"a\":1,\"b\":2}\n",
		"```\n",
		"\n",
		"```ts\n",
		"INVALID_CODE {{{\n",
		"```\n",
		"\n",
		"```odin\n",
		"main :: proc() {}\n",
		"```\n",
		"\n",
		"````md\n",
		"```js\n",
		"console.log(1)\n",
		"```\n",
		"````\n",
		"\n",
		"    indented()\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	state := Mock_Hook_State{
		fail_on_prefix = "INVALID_CODE",
	}
	hook := ir.Embedded_Hook{
		proc_     = _mock_embedded_proc,
		user_data = &state,
	}

	out_a := _make_arena(t)
	defer arena.destroy(&out_a)

	res1 := format_md(src, ir.DEFAULT_FORMAT_OPTIONS, hook, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res1.ok, "format_md with embedded hook should succeed")
	testing.expect(t, .YAML in state.seen_langs, "YAML frontmatter should invoke .YAML hook")
	testing.expect(t, .JS in state.seen_langs, "js fence should invoke .JS hook")
	testing.expect(t, .JSON in state.seen_langs, "json fence should invoke .JSON hook")
	testing.expect(t, .TS in state.seen_langs, "ts fence should invoke .TS hook")

	// Verify formatted output + graceful fallback for invalid TS and unknown Odin.
	testing.expect(t, strings.contains(res1.output, "---\ntitle: Mimir\nauthor: Core\n---\n"), "frontmatter formatted via YAML hook")
	testing.expect(t, strings.contains(res1.output, "```js\nconst x = 1;\n```\n"), "JS code block formatted and normalized to backtick fence")
	testing.expect(t, strings.contains(res1.output, "```json\n{\n  \"a\": 1,\n  \"b\": 2\n}\n```\n"), "JSON code block formatted")
	testing.expect(t, strings.contains(res1.output, "```ts\nINVALID_CODE {{{\n```\n"), "invalid TS code preserved verbatim on hook failure")
	testing.expect(t, strings.contains(res1.output, "```odin\nmain :: proc() {}\n```\n"), "unknown language preserved verbatim")
	testing.expect(t, strings.contains(res1.output, "````md\n```js\nconsole.log(1)\n```\n````\n"), "nested triple backticks use 4-backtick fence")
	testing.expect(t, strings.contains(res1.output, "```\nindented()\n```\n"), "indented code block normalized to fenced")

	// Strict idempotency WITH the hook enabled!
	res2 := format_md(res1.output, ir.DEFAULT_FORMAT_OPTIONS, hook, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res2.ok, "second pass with hook should succeed")
	testing.expect_value(t, res2.output, res1.output)
	testing.expect_value(t, res2.changed, false)
}

@(test)
test_embedded_lang_tag_mapping :: proc(t: ^testing.T) {
	Case :: struct {
		tag:  string,
		want: ir.Embedded_Lang,
	}
	cases := []Case{
		{"js", .JS},
		{"javascript", .JS},
		{"TS", .TS},
		{"typescript", .TS},
		{"jsx", .JSX},
		{"tsx", .TSX},
		{"css", .CSS},
		{"html", .HTML},
		{"json", .JSON},
		{"jsonc", .JSONC},
		{"toml", .TOML},
		{"yaml", .YAML},
		{"yml", .YAML},
		{"xml", .XML},
		{"svelte", .Svelte},
		{"astro", .Astro},
	}

	out_a := _make_arena(t)
	defer arena.destroy(&out_a)

	for tc in cases {
		state: Mock_Hook_State
		hook := ir.Embedded_Hook{
			proc_     = _mock_embedded_proc,
			user_data = &state,
		}
		src := strings.concatenate({"```", tc.tag, "\nbody\n```\n"}, context.allocator)
		defer delete(src, context.allocator)

		res := format_md(src, ir.DEFAULT_FORMAT_OPTIONS, hook, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
		testing.expect(t, res.ok, "format_md should succeed for language tag")
		testing.expect_value(t, state.calls, 1)
		testing.expect_value(t, state.last_lang, tc.want)
	}
}

@(test)
test_html_blocks_and_ignore_directive :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"<div class=\"hero\">\n",
		"  <p>Verbatim HTML block</p>\n",
		"</div>\n",
		"\n",
		"<!-- mimir-fmt-ignore -->\n",
		"| messy|table |\n",
		"|---|---:|\n",
		"| 1 | 2 |\n",
		"\n",
		"<!-- mimir-fmt-ignore -->\n",
		"\n",
		"###    Keep   This   Heading   ###\n",
		"\n",
		"> <!-- mimir-fmt-ignore -->\n",
		"> _keep_   __verbatim__\n",
		"\n",
		"#   Format   This   Heading\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	out := _verify_idempotent_and_semantic(t, src)
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "<div class=\"hero\">\n  <p>Verbatim HTML block</p>\n</div>\n"), "HTML block preserved verbatim")
	testing.expect(t, strings.contains(out, "<!-- mimir-fmt-ignore -->\n| messy|table |\n|---|---:|\n| 1 | 2 |\n"), "ignored table preserved verbatim")
	testing.expect(t, strings.contains(out, "<!-- mimir-fmt-ignore -->\n\n###    Keep   This   Heading   ###\n"), "ignored heading with blank line preserved verbatim")
	testing.expect(t, strings.contains(out, "> <!-- mimir-fmt-ignore -->\n> _keep_   __verbatim__\n"), "ignored block inside blockquote preserved verbatim")
	testing.expect(t, strings.contains(out, "\n# Format   This   Heading\n"), "subsequent non-ignored heading formatted normally")
}

@(test)
test_frontmatter_unsafe_hook_fallback :: proc(t: ^testing.T) {
	src := "---\nUNSAFE_FM\n---\n\n# Body\n"
	state: Mock_Hook_State
	hook := ir.Embedded_Hook{
		proc_     = _mock_embedded_proc,
		user_data = &state,
	}

	out_a := _make_arena(t)
	defer arena.destroy(&out_a)

	res := format_md(src, ir.DEFAULT_FORMAT_OPTIONS, hook, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res.ok, "format_md should fall back safely on unsafe frontmatter hook output")
	testing.expect_value(t, res.output, src)
}

@(test)
test_realistic_technical_readme_idempotency_and_options :: proc(t: ^testing.T) {
	readme := strings.concatenate({
		"---\n",
		"title: Mimir Compiler Foundation\n",
		"version: 1.0.0\n",
		"---\n",
		"\n",
		"Mimir Engine\n",
		"============\n",
		"\n",
		"High-performance _JS/TS/MD_ compiler infrastructure in **Odin** with ~~legacy~~ modern tooling.\n",
		"See [Architecture](https://mimir.dev/arch \"Architecture Docs\") or <https://mimir.dev>.\n",
		"\n",
		"![Pipeline Diagram](./docs/pipeline.svg \"Mimir Pipeline\")\n",
		"\n",
		"##   Feature Matrix   ##\n",
		"\n",
		"| Package|Status|Alignment|Notes|\n",
		"|:---|:---:|---:|---|\n",
		"| `packages/md` | Ready | 100% | CommonMark + GFM |\n",
		"| `packages/fmt/md` | βeta | 99% | Tables & `` `code` `` |\n",
		"| 日本語テスト | OK | 42 | UTF-8 width |\n",
		"\n",
		"### Roadmap\n",
		"\n",
		"* [x] Core lexer & AST\n",
		"* [x] GFM tables & task lists\n",
		"  * [x] Column width calculation\n",
		"  * [ ] Future MDX extensions\n",
		"* [ ] Incremental LSP\n",
		"\n",
		"> [!TIP]\n",
		"> Use `make verify` to run strict vet, unit tests, and ASan.\n",
		">\n",
		"> 1. Run `make check`\n",
		"> 2. Run `make test`\n",
		"> 3. Run `make asan`\n",
		"\n",
		"<!-- mimir-fmt-ignore -->\n",
		"|raw|preserved|\n",
		"|---|---|\n",
		"| x | y |\n",
		"\n",
		"<details>\n",
		"<summary>Benchmark Notes</summary>\n",
		"<p>Measured on ARM64 Linux.</p>\n",
		"</details>\n",
		"\n",
		"```ts\n",
		"export function greet(name: string): string {\n",
		"  return `Hello, ${name}`;\n",
		"}\n",
		"```\n",
		"\n",
		"Footnote example[^perf].\n",
		"\n",
		"[^perf]: Arena-backed zero-copy slices keep RSS minimal.\n",
	}, context.allocator)
	defer delete(readme, context.allocator)

	opt_variants := []ir.Format_Options{
		ir.DEFAULT_FORMAT_OPTIONS,
		{line_width = 80, indent_width = 4, indent_style = .Space},
		{line_width = 120, indent_width = 2, indent_style = .Tab},
	}

	for opts in opt_variants {
		out := _verify_idempotent_and_semantic(t, readme, opts)
		defer delete(out, context.allocator)
		testing.expect(t, strings.has_prefix(out, "---\ntitle: Mimir Compiler Foundation\n"), "frontmatter preserved")
		testing.expect(t, strings.contains(out, "\n# Mimir Engine\n"), "Setext H1 normalized to ATX")
		testing.expect(t, strings.contains(out, "\n## Feature Matrix\n"), "ATX closing hashes trimmed")
		testing.expect(t, strings.contains(out, "| `packages/fmt/md` |  βeta  |       99% | Tables & `` `code` `` |\n"), "UTF-8 table aligned")
	}
}

@(test)
test_edge_cases_allocators_and_zero_implicit_alloc :: proc(t: ^testing.T) {
	// 1. Empty & whitespace-only inputs.
	out_a := _make_arena(t)
	defer arena.destroy(&out_a)

	r_empty := format_md("", ir.DEFAULT_FORMAT_OPTIONS, {}, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r_empty.ok, "empty input should succeed")
	testing.expect_value(t, r_empty.output, "")
	testing.expect_value(t, r_empty.changed, false)

	r_ws := format_md("   \n\t\n  ", ir.DEFAULT_FORMAT_OPTIONS, {}, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r_ws.ok, "whitespace-only input should succeed")
	testing.expect_value(t, r_ws.output, "")
	testing.expect_value(t, r_ws.changed, true)

	// 2. UTF-8 BOM & CRLF normalization.
	bom_src := "\xEF\xBB\xBF# Title\r\n\r\nHello world.\r\n"
	r_bom := format_md(bom_src, ir.DEFAULT_FORMAT_OPTIONS, {}, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r_bom.ok, "BOM+CRLF input should succeed")
	testing.expect_value(t, r_bom.output, "# Title\n\nHello world.\n")

	// 3. Heap allocator path (`out_arena == nil`).
	r_heap := format_md("#  Heap\n\n- a\n- b\n", ir.DEFAULT_FORMAT_OPTIONS, {}, nil, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r_heap.ok, "heap allocator path should succeed")
	defer delete(r_heap.output, context.allocator)
	testing.expect_value(t, r_heap.output, "# Heap\n\n- a\n- b\n")

	// 4. Missing both out_arena and alloc returns ok == false with diagnostic.
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, bag_err == .None, "bag_init should succeed")
	defer diag.bag_destroy(&bag)

	r_no_alloc := format_md("# Hi\n", ir.DEFAULT_FORMAT_OPTIONS, {}, nil, &bag, sp.SOURCE_ID_FIRST, mem.Allocator{})
	testing.expect_value(t, r_no_alloc.ok, false)
	testing.expect(t, len(bag.items) > 0, "diagnostic should be emitted when no allocator is provided")

	// 5. Prove ZERO implicit context.allocator allocations when `out_arena != nil`.
	{
		context.allocator = runtime.panic_allocator()
		r_zero := format_md(
			"# Zero Alloc\n\n| A | B |\n| :--- | ---: |\n| 1 | 2 |\n\n- [x] Done\n",
			ir.DEFAULT_FORMAT_OPTIONS,
			{},
			&out_a,
			nil,
			sp.SOURCE_ID_FIRST,
			mem.Allocator{},
		)
		testing.expect(t, r_zero.ok, "out_arena path must not touch context.allocator")
		testing.expect(t, len(r_zero.output) > 0, "output should be non-empty")
	}
}
