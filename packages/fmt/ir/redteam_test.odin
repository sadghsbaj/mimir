#+vet explicit-allocators
package fmt_ir

import "core:io"
import "core:strings"
import "core:testing"
import "mimir:arena"

@(private = "file")
_rt_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * 1024 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect(t, err == nil, "arena.init")
	return a
}

@(test)
test_redteam_fill_with_line_suffix_and_if_break :: proc(t: ^testing.T) {
	a := _rt_arena(t)
	defer arena.destroy(&a)

	// 1. Fill combined with Line_Suffix and Line_Suffix_Boundary forces break at boundary.
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		fm := doc_fill_begin(&b)

		i0 := doc_fill_item_begin(&b)
		doc_text(&b, "alpha")
		ls := doc_line_suffix_begin(&b)
		doc_text(&b, " // c0")
		doc_line_suffix_end(&b, ls)
		doc_fill_item_end(&b, i0)

		s0 := doc_fill_item_begin(&b)
		doc_line_suffix_boundary(&b)
		doc_line(&b)
		doc_fill_item_end(&b, s0)

		i1 := doc_fill_item_begin(&b)
		doc_text(&b, "beta")
		doc_fill_item_end(&b, i1)

		s1 := doc_fill_item_begin(&b)
		doc_line(&b)
		doc_fill_item_end(&b, s1)

		i2 := doc_fill_item_begin(&b)
		doc_text(&b, "gamma")
		doc_fill_item_end(&b, i2)

		doc_fill_end(&b, fm)

		opts := default_format_options()
		opts.line_width = 40
		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "print fill+suffix")
		testing.expect_value(t, out, "alpha // c0\nbeta gamma\n")
	}

	// 2. If_Break nested inside Fill content & separator items (both flat and broken).
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		fm := doc_fill_begin(&b)

		c0 := doc_fill_item_begin(&b)
		doc_text(&b, "item_one")
		doc_if_break_text(&b, "_BRK", "_FLT")
		doc_fill_item_end(&b, c0)

		s0 := doc_fill_item_begin(&b)
		ib := doc_if_break_begin(&b)
		doc_hardline(&b)
		doc_if_break_else(&b, ib)
		doc_text(&b, " + ")
		doc_if_break_end(&b, ib)
		doc_fill_item_end(&b, s0)

		c1 := doc_fill_item_begin(&b)
		doc_text(&b, "item_two")
		doc_fill_item_end(&b, c1)

		doc_fill_end(&b, fm)

		opts := default_format_options()
		// Wide enough for "item_one_FLT + item_two" (23 chars):
		opts.line_width = 30
		out_wide, ok_w := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok_w, "print wide")
		testing.expect_value(t, out_wide, "item_one_FLT + item_two\n")

		// Narrow (14 chars): c0 fits flat ("item_one_FLT" = 12), triple does not -> s0 breaks!
		opts.line_width = 14
		out_mid, ok_m := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok_m, "print mid")
		testing.expect_value(t, out_mid, "item_one_FLT\nitem_two\n")

		// Very narrow (6 chars): even c0 does not fit flat -> c0 takes broken branch!
		opts.line_width = 6
		out_narrow, ok_n := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok_n, "print narrow")
		testing.expect_value(t, out_narrow, "item_one_BRK\nitem_two\n")
	}
}

@(test)
test_redteam_expand_parent_in_if_break_branches :: proc(t: ^testing.T) {
	a := _rt_arena(t)
	defer arena.destroy(&a)
	opts := default_format_options()
	opts.line_width = 80

	// 1. Expand_Parent inside BROKEN branch of If_Break must NOT expand enclosing group when flat fits.
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		g := doc_group_begin(&b)
		doc_text(&b, "a")
		doc_line(&b)
		ib := doc_if_break_begin(&b)
		doc_expand_parent(&b)
		doc_text(&b, "B")
		doc_if_break_else(&b, ib)
		doc_text(&b, "F")
		doc_if_break_end(&b, ib)
		doc_group_end(&b, g)

		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "print broken-branch expand")
		testing.expect_value(t, out, "a F\n")

		narrow := opts
		narrow.line_width = 2
		out_n, ok_n := doc_print(&b, narrow, &a, context.allocator)
		testing.expect(t, ok_n, "print narrow")
		testing.expect_value(t, out_n, "a\nB\n")
	}

	// 2. Expand_Parent inside FLAT (else) branch of If_Break MUST force enclosing group to break!
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		g := doc_group_begin(&b)
		doc_text(&b, "a")
		doc_line(&b)
		ib := doc_if_break_begin(&b)
		doc_text(&b, "B")
		doc_if_break_else(&b, ib)
		doc_expand_parent(&b)
		doc_text(&b, "F")
		doc_if_break_end(&b, ib)
		doc_group_end(&b, g)

		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "print flat-branch expand")
		testing.expect_value(t, out, "a\nB\n")
	}
}

@(test)
test_redteam_dedent_underflow_and_align_with_tabs :: proc(t: ^testing.T) {
	a := _rt_arena(t)
	defer arena.destroy(&a)

	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")

	// Dedent directly from 0 (must clamp to 0 without u16 underflow!).
	d0 := doc_dedent_begin(&b, 100)
	doc_text(&b, "zero")
	doc_hardline(&b)
	doc_text(&b, "still_zero")
	// Indent 2 inside dedent, then Align 3, then huge Dedent 50 -> levels=0 while align_spaces=3 preserved!
	i2 := doc_indent_begin(&b, 2)
	al := doc_align_begin(&b, 3)
	doc_hardline(&b)
	doc_text(&b, "t2_a3")
	d_huge := doc_dedent_begin(&b, 50)
	doc_hardline(&b)
	doc_text(&b, "t0_a3")
	doc_dedent_end(&b, d_huge)
	doc_align_end(&b, al)
	doc_indent_end(&b, i2)
	doc_dedent_end(&b, d0)

	opts := default_format_options()
	opts.indent_style = .Tab
	opts.indent_width = 4
	out, ok := doc_print(&b, opts, &a, context.allocator)
	testing.expect(t, ok, "print tab+align+dedent")
	testing.expect_value(t, out, "zero\nstill_zero\n\t\t   t2_a3\n   t0_a3\n")
}

@(test)
test_redteam_deep_1000_groups_with_line_suffix :: proc(t: ^testing.T) {
	a := _rt_arena(t)
	defer arena.destroy(&a)

	DEPTH :: 1000
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")

	groups := make([]Doc_Group, DEPTH, context.allocator)
	defer delete(groups, context.allocator)

	for i in 0 ..< DEPTH {
		groups[i] = doc_group_begin(&b)
		doc_text(&b, "[")
		if i == 0 || i == DEPTH / 2 || i == DEPTH - 1 {
			ls := doc_line_suffix_begin(&b)
			doc_text(&b, " // s")
			doc_line_suffix_end(&b, ls)
		}
		doc_softline(&b)
	}
	doc_text(&b, "x")
	for i := DEPTH - 1; i >= 0; i -= 1 {
		doc_softline(&b)
		doc_text(&b, "]")
		doc_group_end(&b, groups[i])
	}

	opts := default_format_options()
	opts.line_width = 80
	out, ok := doc_print(&b, opts, &a, context.allocator)
	testing.expect(t, ok, "1000-deep groups + line_suffix must succeed")
	testing.expect_value(t, strings.count(out, "["), DEPTH)
	testing.expect_value(t, strings.count(out, "]"), DEPTH)
	testing.expect_value(t, strings.count(out, "// s"), 3)
	testing.expect(t, strings.contains(out, "x"), "contains leaf x")
}

@(test)
test_redteam_verbatim_crlf_empty_lines_trailing_spaces :: proc(t: ^testing.T) {
	a := _rt_arena(t)
	defer arena.destroy(&a)
	opts := default_format_options()

	// 1. Verbatim with trailing spaces is protected from line-ws trimming before Hardline.
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		doc_verbatim(&b, "keep_spaces   ")
		doc_hardline(&b)
		doc_text(&b, "next")
		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "verbatim trailing spaces")
		testing.expect_value(t, out, "keep_spaces   \nnext\n")
	}

	// 2. Verbatim starting with CRLF under pending indent must NOT emit stray spaces before "\r\n".
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		ind := doc_indent_begin(&b, 2)
		doc_text(&b, "head")
		doc_hardline(&b)
		doc_verbatim(&b, "\r\nbody")
		doc_indent_end(&b, ind)
		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "verbatim leading crlf")
		testing.expect_value(t, out, "head\n\r\nbody\n")
	}

	// 3. Verbatim with bare CR sets DOC_FLAG_MULTILINE and breaks enclosing group.
	{
		b: Doc_Builder
		testing.expect(t, doc_builder_init(&b, &a), "init")
		g := doc_group_begin(&b)
		doc_text(&b, "a")
		doc_line(&b)
		doc_verbatim(&b, "b\rc")
		doc_group_end(&b, g)
		out, ok := doc_print(&b, opts, &a, context.allocator)
		testing.expect(t, ok, "verbatim bare cr")
		testing.expect_value(t, out, "a\nb\rc\n")
	}
}

@(test)
test_redteam_unified_diff_eof_newline_and_edge_cases :: proc(t: ^testing.T) {
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	// 1. Earlier line changed AND trailing newline added on unchanged final line!
	{
		strings.builder_reset(&sb)
		err := write_unified_diff(
			strings.to_writer(&sb),
			"f.js",
			"line1\nline2",
			"LINE1\nline2\n",
			context.allocator,
		)
		testing.expect_value(t, err, io.Error.None)
		expected :=
			"--- a/f.js\n+++ b/f.js\n" +
			"@@ -1,2 +1,2 @@\n" +
			"-line1\n-line2\n\\ No newline at end of file\n" +
			"+LINE1\n+line2\n"
		testing.expect_value(t, strings.to_string(sb), expected)
	}

	// 2. Far-apart line 1 edit AND trailing newline added on line 10 -> MUST produce TWO hunks!
	{
		strings.builder_reset(&sb)
		old_s := "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10"
		new_s := "L1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n"
		err := write_unified_diff(strings.to_writer(&sb), "two.js", old_s, new_s, context.allocator)
		testing.expect_value(t, err, io.Error.None)
		out := strings.to_string(sb)
		testing.expect_value(t, strings.count(out, "@@ "), 2)
		testing.expect(t, strings.contains(out, "-l10\n\\ No newline at end of file\n+l10\n"), "second hunk must capture EOF newline addition")
	}

	// 3. Both files missing trailing newline, final line in Equal context -> must emit "\ No newline at end of file".
	{
		strings.builder_reset(&sb)
		err := write_unified_diff(strings.to_writer(&sb), "both.js", "a\nb", "A\nb", context.allocator)
		testing.expect_value(t, err, io.Error.None)
		expected :=
			"--- a/both.js\n+++ b/both.js\n" +
			"@@ -1,2 +1,2 @@\n" +
			"-a\n+A\n b\n\\ No newline at end of file\n"
		testing.expect_value(t, strings.to_string(sb), expected)
	}

	// 4. Single line without newline -> appended second line with newline ("a" -> "a\nb\n").
	{
		strings.builder_reset(&sb)
		err := write_unified_diff(strings.to_writer(&sb), "add.js", "a", "a\nb\n", context.allocator)
		testing.expect_value(t, err, io.Error.None)
		expected :=
			"--- a/add.js\n+++ b/add.js\n" +
			"@@ -1 +1,2 @@\n" +
			"-a\n\\ No newline at end of file\n+a\n+b\n"
		testing.expect_value(t, strings.to_string(sb), expected)
	}

	// 5. Empty to empty -> empty diff.
	{
		strings.builder_reset(&sb)
		err := write_unified_diff(strings.to_writer(&sb), "empty.js", "", "", context.allocator)
		testing.expect_value(t, err, io.Error.None)
		testing.expect_value(t, strings.to_string(sb), "")
	}

	// 6. Empty to single line without newline.
	{
		strings.builder_reset(&sb)
		err := write_unified_diff(strings.to_writer(&sb), "new.js", "", "hello", context.allocator)
		testing.expect_value(t, err, io.Error.None)
		testing.expect_value(
			t,
			strings.to_string(sb),
			"--- a/new.js\n+++ b/new.js\n@@ -0,0 +1 @@\n+hello\n\\ No newline at end of file\n",
		)
	}
}
