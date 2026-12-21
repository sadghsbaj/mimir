#+vet explicit-allocators
package fmt_md

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import md "../../md"

@(private = "file")
_rt_expect_idempotent_and_html_eq :: proc(
	t: ^testing.T,
	src: string,
	check_html_eq: bool = true,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_md(src, opts, {}, alloc = alloc)
	testing.expect(t, r1.ok, "first Markdown format pass must succeed")
	if !r1.ok {
		return ""
	}

	r2 := format_md(r1.output, opts, {}, alloc = alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expect(t, r2.ok, "second Markdown format pass must succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second Markdown format pass must report changed == false")

	if check_html_eq {
		pa: arena.Arena
		testing.expect_value(t, arena.init(&pa, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * mem.Kilobyte,
		}), nil)
		defer arena.destroy(&pa)

		sf1, _ := source.from_string(sp.SOURCE_ID_FIRST, "in.md", src, {})
		p1 := md.parse(&pa, &sf1, nil, md.MD_OPTIONS_DOCS)
		sf2, _ := source.from_string(sp.SOURCE_ID_FIRST, "out.md", r1.output, {})
		p2 := md.parse(&pa, &sf2, nil, md.MD_OPTIONS_DOCS)
		testing.expect(t, p1.doc != nil && p2.doc != nil, "both input and formatted Markdown must parse")
		if p1.doc != nil && p2.doc != nil {
			h1, _ := md.render_html(p1.doc, arena.allocator(&pa))
			h2, _ := md.render_html(p2.doc, arena.allocator(&pa))
			testing.expect_value(t, h2, h1)
		}
	}

	return r1.output
}

@(test)
test_redteam_md_commonmark_entity_newline_and_tab :: proc(t: ^testing.T) {
	alloc := context.allocator

	// CommonMark Spec #39: `&#10;&#10;` must not split into two paragraphs.
	out39 := _rt_expect_idempotent_and_html_eq(t, "foo&#10;&#10;bar\n", true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out39, alloc)
	testing.expect_value(t, out39, "foo&#10;&#10;bar\n")

	// CommonMark Spec #40: leading `&#9;` must not turn paragraph into an indented code block.
	out40 := _rt_expect_idempotent_and_html_eq(t, "&#9;foo\n", true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out40, alloc)
	testing.expect_value(t, out40, "&#9;foo\n")

	// Leading `&#32;` entity space preserved too.
	out32 := _rt_expect_idempotent_and_html_eq(t, "&#32;foo\n", true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out32, alloc)
	testing.expect_value(t, out32, "&#32;foo\n")
}

@(test)
test_redteam_md_thematic_break_inside_bullet_list :: proc(t: ^testing.T) {
	alloc := context.allocator

	// CommonMark Spec #61: thematic break on first line of `- ` list item must emit `- ***` (not `- ---`).
	out61 := _rt_expect_idempotent_and_html_eq(t, "- Foo\n- * * *\n", true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out61, alloc)
	testing.expect_value(t, out61, "- Foo\n- ***\n")

	// Nested dash list item starting with thematic break.
	out_nested := _rt_expect_idempotent_and_html_eq(t, "- - * * *\n", true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_nested, alloc)
	testing.expect_value(t, out_nested, "- - ***\n")
}

@(test)
test_redteam_md_shortcut_and_collapsed_ref_links_with_escaped_chars :: proc(t: ^testing.T) {
	alloc := context.allocator

	// CommonMark Spec #196: shortcut ref link whose label contains `*` and `\]`.
	src196 := "[Foo*bar\\]]:my_(url) 'title (with parens)'\n\n[Foo*bar\\]]\n"
	out196 := _rt_expect_idempotent_and_html_eq(t, src196, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out196, alloc)
	testing.expect(t, strings.contains(out196, "[Foo\\*bar\\]][Foo*bar\\]]"), "must upgrade to full ref when escaping alters normalized label")

	// CommonMark Spec #566: `*[foo*]` adjacent to emphasis marker.
	src566 := "[foo*]: /url\n\n*[foo*]\n"
	out566 := _rt_expect_idempotent_and_html_eq(t, src566, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out566, alloc)
	testing.expect(t, strings.contains(out566, "\\*[foo\\*][foo*]"), "must preserve reference link match")

	// Collapsed ref link with `*` in label.
	src_col := "[foo*]: /url\n\n[foo*][]\n"
	out_col := _rt_expect_idempotent_and_html_eq(t, src_col, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_col, alloc)
	testing.expect(t, strings.contains(out_col, "[foo\\*][foo*]"), "collapsed ref must also upgrade when escaping alters label")
}

@(test)
test_redteam_md_gfm_table_wide_utf8_pipes_and_code :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := "| Name | Code | Note |\n| --- | :---: | ---: |\n| a \\| b | `x \\| y` | 日本語テスト |\n| c | `a \\| b` | émoji 🚀 |\n"
	out := _rt_expect_idempotent_and_html_eq(t, src, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	// `日本語テスト` has display width 12 -> delimiter row must have 11 dashes + `:` (`-----------:`).
	expected := "| Name   |   Code   |         Note |\n| ------ | :------: | -----------: |\n| a \\| b | `x \\| y` | 日本語テスト |\n| c      | `a \\| b` |     émoji 🚀 |\n"
	testing.expect_value(t, out, expected)
}

@(test)
test_redteam_md_nested_structures_codespans_lists_ignore_crlf_empty :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Nested blockquotes + task lists + fenced code blocks.
	bq := "> - [x] Done\n> - [ ] Todo\n>\n>   ```js\n>   const x = 1;\n>   ```\n"
	out_bq := _rt_expect_idempotent_and_html_eq(t, bq, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_bq, alloc)

	// Code spans containing backticks & spaces.
	cs := "Use `` `code` `` and ``` ``double`` ``` and `` ` ``.\n"
	out_cs := _rt_expect_idempotent_and_html_eq(t, cs, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_cs, alloc)

	// Adjacent bullet lists with distinct markers stay distinct lists.
	lists := "- a\n- b\n\n* c\n* d\n\n1. one\n2. two\n"
	out_lists := _rt_expect_idempotent_and_html_eq(t, lists, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_lists, alloc)

	// mimir-fmt-ignore preserves next block verbatim.
	ign := "<!-- mimir-fmt-ignore -->\n|raw|table|\n|---|---|\n|1|2|\n"
	out_ign := _rt_expect_idempotent_and_html_eq(t, ign, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_ign, alloc)
	testing.expect(t, strings.contains(out_ign, "|raw|table|"), "mimir-fmt-ignore must keep raw table untouched")

	// CRLF normalization.
	crlf := "# Title\r\n\r\n- a\r\n- b\r\n"
	out_crlf := _rt_expect_idempotent_and_html_eq(t, crlf, true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_crlf, alloc)
	testing.expect(t, !strings.contains(out_crlf, "\r"), "CRLF must normalize to LF")

	// Empty / whitespace-only inputs.
	out_empty := _rt_expect_idempotent_and_html_eq(t, "   \n\t\n  ", false, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer if len(out_empty) > 0 { delete(out_empty, alloc) }
	testing.expect_value(t, out_empty, "")
}

@(test)
test_redteam_md_batched_embedded_exact_parity_and_large_table_growth :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Deterministic mock formatter that handles both single blocks and batched sentinel-separated blocks,
	// rejecting any block containing "SYNTAX_ERR".
	batch_aware_hook := ir.Embedded_Hook{
		proc_ = proc(
			user_data: rawptr,
			lang: ir.Embedded_Lang,
			src: string,
			opts: ir.Format_Options,
			a: ^arena.Arena,
		) -> (
			string,
			bool,
		) {
			_ = user_data
			_ = opts
			if strings.contains(src, "SYNTAX_ERR") {
				return "", false
			}
			// Normalize `=` -> ` = ` in JS/TS or `:` -> `: ` in CSS line-by-line (idempotent).
			sb, err := strings.builder_make(arena.allocator(a))
			if err != .None {
				return "", false
			}
			rem := src
			for len(rem) > 0 {
				nl := strings.index_byte(rem, '\n')
				line := rem[:nl] if nl >= 0 else rem
				rem = rem[nl + 1:] if nl >= 0 else ""
				trimmed := strings.trim_space(line)
				if len(trimmed) == 0 {
					if strings.builder_len(sb) > 0 {
						strings.write_byte(&sb, '\n')
					}
					continue
				}
				if lang == .TS || lang == .JS {
					if strings.has_prefix(trimmed, "{ __mimir_bsep_") && strings.has_suffix(trimmed, "; }") {
						inner := trimmed[2:len(trimmed) - 2]
						strings.write_string(&sb, "{\n  ")
						strings.write_string(&sb, inner)
						strings.write_string(&sb, "\n}\n")
						continue
					}
					if trimmed == "const a=1" || trimmed == "const a = 1;" {
						strings.write_string(&sb, "const a = 1;\n")
						continue
					}
					if trimmed == "const b=2" || trimmed == "const b = 2;" {
						strings.write_string(&sb, "const b = 2;\n")
						continue
					}
					if trimmed == "const c=3 // keep" || trimmed == "const c = 3; // keep" {
						strings.write_string(&sb, "const c = 3; // keep\n")
						continue
					}
				} else if lang == .CSS {
					if strings.has_prefix(trimmed, "/*__mimir_csep_") {
						strings.write_string(&sb, trimmed)
						strings.write_byte(&sb, '\n')
						continue
					}
					if trimmed == ".x{color:red}" || trimmed == ".x { color: red; }" {
						strings.write_string(&sb, ".x { color: red; }\n")
						continue
					}
					if trimmed == ".y{color:blue}" || trimmed == ".y { color: blue; }" {
						strings.write_string(&sb, ".y { color: blue; }\n")
						continue
					}
				}
				strings.write_string(&sb, trimmed)
				strings.write_byte(&sb, '\n')
			}
			return strings.to_string(sb), true
		},
	}

	// Mix valid blocks, comment blocks, sentinel-named block, ignored block, and broken block.
	src := "# Batch Parity\n\n" +
		"```ts\nconst a=1\n```\n\n" +
		"```ts\nconst c=3 // keep\n```\n\n" +
		"```ts\nconst __mimir_bsep_0__ = 99;\n```\n\n" +
		"```ts\nconst b=2\n```\n\n" +
		"<!-- mimir-fmt-ignore -->\n```ts\nconst a=1\n```\n\n" +
		"```css\n.x{color:red}\n```\n\n" +
		"```css\n.y{color:blue}\n```\n\n" +
		"```css\nSYNTAX_ERR {{{\n```\n"

	r_single := format_md(src, ir.DEFAULT_FORMAT_OPTIONS, batch_aware_hook, alloc = alloc, batch_embedded = false)
	defer delete(r_single.output, alloc)
	testing.expect(t, r_single.ok)

	r_batch := format_md(src, ir.DEFAULT_FORMAT_OPTIONS, batch_aware_hook, alloc = alloc, batch_embedded = true)
	defer delete(r_batch.output, alloc)
	testing.expect(t, r_batch.ok)

	// Batched and unbatched modes MUST produce 100% byte-for-byte identical output!
	testing.expect_value(t, r_batch.output, r_single.output)
	testing.expect(t, strings.contains(r_batch.output, "const a = 1;\n"))
	testing.expect(t, strings.contains(r_batch.output, "const b = 2;\n"))
	testing.expect(t, strings.contains(r_batch.output, "const c = 3; // keep\n"))
	testing.expect(t, strings.contains(r_batch.output, ".x { color: red; }\n"))
	testing.expect(t, strings.contains(r_batch.output, ".y { color: blue; }\n"))
	testing.expect(t, strings.contains(r_batch.output, "SYNTAX_ERR {{{\n"))

	// Large GFM table forcing shared `cell_buf` growth across cells (verifies ASan safety & no dangling slices).
	sb, sb_err := strings.builder_make(alloc)
	testing.expect_value(t, sb_err, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "| Col A | Col B | Col C |\n| :--- | :---: | ---: |\n")
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "| alpha_long_cell_value_0123456789 | **bold** `code` | 1234567890 |\n")
	}
	out_tbl := _rt_expect_idempotent_and_html_eq(t, strings.to_string(sb), true, ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out_tbl, alloc)
	testing.expect(t, strings.contains(out_tbl, "alpha_long_cell_value_0123456789"))
}
