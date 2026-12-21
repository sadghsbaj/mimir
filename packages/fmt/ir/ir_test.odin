#+vet explicit-allocators
package fmt_ir

import "core:io"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"

@(private = "file")
_make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 2 * 1024 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
_print_helper :: proc(
	t: ^testing.T,
	b: ^Doc_Builder,
	opts: Format_Options,
	out_a: ^arena.Arena,
) -> string {
	out, ok := doc_print(b, opts, out_a, context.allocator)
	testing.expect(t, ok, "doc_print should succeed")
	return out
}

@(test)
test_options_and_diag_codes :: proc(t: ^testing.T) {
	testing.expect_value(t, diag.code_prefix(DIAG_F_PARSE_ERROR), u8('F'))
	testing.expect_value(t, diag.code_prefix(DIAG_F_UNSUPPORTED_DIALECT), u8('F'))
	testing.expect_value(t, diag.code_prefix(DIAG_F_COMMENT_LOSS), u8('F'))
	testing.expect_value(t, diag.code_prefix(DIAG_F_DEPTH_LIMIT), u8('F'))
	testing.expect_value(t, diag.code_prefix(DIAG_F_OOM), u8('F'))
	testing.expect_value(t, diag.code_prefix(DIAG_F_NOT_FORMATTED), u8('F'))

	def := default_format_options()
	testing.expect_value(t, def.line_width, u16(100))
	testing.expect_value(t, def.indent_width, u8(2))
	testing.expect_value(t, def.indent_style, Indent_Style.Space)
	testing.expect_value(t, def.quotes, Quote_Style.Double)
	testing.expect_value(t, def.semicolons, Semicolon_Style.Always)
	testing.expect_value(t, def.trailing_commas, Trailing_Comma_Style.All)
	testing.expect_value(t, def.html_whitespace, Html_Whitespace_Mode.Css)

	n0 := normalize_format_options(Format_Options{})
	testing.expect_value(t, n0.line_width, u16(100))
	testing.expect_value(t, n0.indent_width, u8(2))

	n_low := normalize_format_options(Format_Options{line_width = 10, indent_width = 1})
	testing.expect_value(t, n_low.line_width, u16(40))
	testing.expect_value(t, n_low.indent_width, u8(1))

	n_high := normalize_format_options(Format_Options{line_width = 500, indent_width = 20})
	testing.expect_value(t, n_high.line_width, u16(200))
	testing.expect_value(t, n_high.indent_width, u8(8))
}

@(test)
test_basic_primitives_flat_and_broken :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// UTF-8 display width check.
	testing.expect_value(t, doc_width_utf8(""), u32(0))
	testing.expect_value(t, doc_width_utf8("hello"), u32(5))
	testing.expect_value(t, doc_width_utf8("café"), u32(4))
	testing.expect_value(t, doc_width_utf8("αβγ"), u32(3))

	// Flat group: Line -> ' ', Softline -> "", Space -> ' '.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g := doc_group_begin(&b)
	doc_text(&b, "a")
	doc_line(&b)
	doc_text(&b, "b")
	doc_softline(&b)
	doc_text(&b, "c")
	doc_space(&b)
	doc_text_owned(&b, "d")
	doc_group_end(&b, g)

	opts := default_format_options()
	opts.line_width = 40
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "a bc d\n")

	// Broken group: Line -> '\n', Softline -> '\n'.
	opts.line_width = 4
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "a\nb\nc d\n")

	// Hardline, Empty_Line, Literal_Line inside Indent.
	doc_builder_reset(&b)
	ind := doc_indent_begin(&b, 1)
	doc_text(&b, "x")
	doc_hardline(&b)
	doc_text(&b, "y")
	doc_empty_line(&b)
	doc_text(&b, "z")
	doc_literal_line(&b)
	doc_text(&b, "raw")
	doc_indent_end(&b, ind)

	opts = default_format_options()
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "x\n  y\n\n  z\nraw\n")
}

@(test)
test_group_exact_line_width_boundary :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// "alpha beta" has exact display width 10.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g := doc_group_begin(&b)
	doc_text(&b, "alpha")
	doc_line(&b)
	doc_text(&b, "beta")
	doc_group_end(&b, g)

	opts := default_format_options()
	opts.line_width = 10
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "alpha beta\n")

	opts.line_width = 9
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "alpha\nbeta\n")
}

@(test)
test_trailing_text_lookahead :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// group("foo(" + indent(softline + "bar") + softline) + ");"
	// Flat width of group alone is 7 ("foo(bar"), with ");" is 9 ("foo(bar);").
	// Follow with hardline + long line to verify lookahead stops at outer hardline!
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g := doc_group_begin(&b)
	doc_text(&b, "foo(")
	ind := doc_indent_begin(&b)
	doc_softline(&b)
	doc_text(&b, "bar")
	doc_indent_end(&b, ind)
	doc_softline(&b)
	doc_group_end(&b, g)
	doc_text(&b, ");")
	doc_hardline(&b)
	doc_text(&b, "this_next_line_is_much_longer_than_nine_chars();")

	opts := default_format_options()
	// line_width == 9: "foo(bar);" fits exactly, next line after hardline must NOT force break.
	opts.line_width = 9
	testing.expect_value(
		t,
		_print_helper(t, &b, opts, &a),
		"foo(bar);\nthis_next_line_is_much_longer_than_nine_chars();\n",
	)

	// line_width == 8: "foo(bar" (7) fits alone, but "foo(bar);" (9) exceeds 8 -> MUST break!
	opts.line_width = 8
	testing.expect_value(
		t,
		_print_helper(t, &b, opts, &a),
		"foo(\n  bar\n);\nthis_next_line_is_much_longer_than_nine_chars();\n",
	)
}

@(test)
test_expand_propagation :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Hardline inside inner group forces outer group to break even though width is tiny.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g_outer := doc_group_begin(&b)
	doc_text(&b, "a")
	doc_line(&b)
	g_inner := doc_group_begin(&b)
	doc_text(&b, "b")
	doc_hardline(&b)
	doc_text(&b, "c")
	doc_group_end(&b, g_inner)
	doc_group_end(&b, g_outer)

	opts := default_format_options()
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "a\nb\nc\n")

	// Expand_Parent forces enclosing group to break.
	doc_builder_reset(&b)
	g_ep := doc_group_begin(&b)
	doc_text(&b, "x")
	doc_line(&b)
	doc_expand_parent(&b)
	doc_text(&b, "y")
	doc_group_end(&b, g_ep)
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "x\ny\n")

	// doc_hard_group_begin forces both itself and enclosing group to break.
	doc_builder_reset(&b)
	g_o2 := doc_group_begin(&b)
	doc_text(&b, "1")
	doc_line(&b)
	g_h := doc_hard_group_begin(&b)
	doc_text(&b, "2")
	doc_line(&b)
	doc_text(&b, "3")
	doc_group_end(&b, g_h)
	doc_group_end(&b, g_o2)
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "1\n2\n3\n")

	// Hardline inside broken branch of If_Break must NOT falsely expand outer group when flat fits.
	doc_builder_reset(&b)
	g_ib := doc_group_begin(&b)
	doc_text(&b, "ok")
	ib := doc_if_break_begin(&b)
	doc_hardline(&b)
	doc_text(&b, "broken")
	doc_if_break_else(&b, ib)
	doc_text(&b, "_flat")
	doc_if_break_end(&b, ib)
	doc_group_end(&b, g_ib)
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "ok_flat\n")
}

@(test)
test_indent_dedent_align_space_and_tab :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	doc_text(&b, "L0")
	i1 := doc_indent_begin(&b, 2)
	doc_hardline(&b)
	doc_text(&b, "L2")
	al := doc_align_begin(&b, 3)
	doc_hardline(&b)
	doc_text(&b, "L2+3")
	doc_align_end(&b, al)
	d1 := doc_dedent_begin(&b, 1)
	doc_hardline(&b)
	doc_text(&b, "L1")
	d2 := doc_dedent_begin(&b, 5) // saturates at 0
	doc_hardline(&b)
	doc_text(&b, "L0_sat")
	doc_dedent_end(&b, d2)
	doc_dedent_end(&b, d1)
	doc_indent_end(&b, i1)

	opts_space := default_format_options()
	opts_space.indent_style = .Space
	opts_space.indent_width = 2
	testing.expect_value(
		t,
		_print_helper(t, &b, opts_space, &a),
		"L0\n    L2\n       L2+3\n  L1\nL0_sat\n",
	)

	opts_tab := default_format_options()
	opts_tab.indent_style = .Tab
	opts_tab.indent_width = 4
	testing.expect_value(
		t,
		_print_helper(t, &b, opts_tab, &a),
		"L0\n\t\tL2\n\t\t   L2+3\n\tL1\nL0_sat\n",
	)
}

@(test)
test_if_break_local_and_outer_group_id :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Immediate group (group_id == 0): trailing comma only when broken.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g := doc_group_begin(&b)
	doc_text(&b, "[")
	ind := doc_indent_begin(&b)
	doc_softline(&b)
	doc_text(&b, "alpha,")
	doc_line(&b)
	doc_text(&b, "beta")
	doc_if_break_text(&b, ",")
	doc_indent_end(&b, ind)
	doc_softline(&b)
	doc_text(&b, "]")
	doc_group_end(&b, g)

	opts := default_format_options()
	opts.line_width = 20
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "[alpha, beta]\n")

	opts.line_width = 10
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "[\n  alpha,\n  beta,\n]\n")

	// Explicit outer group_id: inner group fits flat, but If_Break references outer group!
	doc_builder_reset(&b)
	g_outer := doc_group_begin(&b)
	doc_text(&b, "outer_head")
	doc_line(&b)
	g_inner := doc_group_begin(&b)
	doc_text(&b, "in")
	doc_if_break_text(&b, "_OUTER_BROKE", "_OUTER_FLAT", g_outer.id)
	doc_group_end(&b, g_inner)
	doc_group_end(&b, g_outer)

	opts.line_width = 40
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "outer_head in_OUTER_FLAT\n")

	opts.line_width = 16
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "outer_head\nin_OUTER_BROKE\n")
}

@(test)
test_fill_word_wrapping :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	words := [?]string{"one", "two", "three", "four", "five"}
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	fm := doc_fill_begin(&b)
	for w, i in words {
		if i > 0 {
			sm := doc_fill_item_begin(&b)
			doc_line(&b)
			doc_fill_item_end(&b, sm)
		}
		im := doc_fill_item_begin(&b)
		doc_text(&b, w)
		doc_fill_item_end(&b, im)
	}
	doc_fill_end(&b, fm)

	opts := default_format_options()
	// "one two" = 7 <= 10; "one two three" = 13 > 10 -> break after "two".
	// "three four" = 10 <= 10 -> fits on line 2!
	// "five" on line 3.
	opts.line_width = 10
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "one two\nthree four\nfive\n")

	// Oversized single word does not stall or corrupt subsequent wrapping.
	doc_builder_reset(&b)
	fm2 := doc_fill_begin(&b)
	ov_words := [?]string{"supercalifragilistic", "a", "b", "c"}
	for w, i in ov_words {
		if i > 0 {
			sm := doc_fill_item_begin(&b)
			doc_line(&b)
			doc_fill_item_end(&b, sm)
		}
		im := doc_fill_item_begin(&b)
		doc_text(&b, w)
		doc_fill_item_end(&b, im)
	}
	doc_fill_end(&b, fm2)
	opts.line_width = 8
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "supercalifragilistic\na b c\n")
}

@(test)
test_line_suffix_and_boundary :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Multiple suffixes flush in FIFO order before newline, plus EOF suffix flush.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	doc_text(&b, "a")
	s1 := doc_line_suffix_begin(&b)
	doc_text(&b, " // c1")
	doc_comment_marker(&b)
	doc_line_suffix_end(&b, s1)
	doc_text(&b, ";")
	s2 := doc_line_suffix_begin(&b)
	doc_text(&b, " // c2")
	doc_comment_marker(&b)
	doc_line_suffix_end(&b, s2)
	doc_hardline(&b)
	doc_text(&b, "b;")
	s3 := doc_line_suffix_begin(&b)
	doc_text(&b, " // eof")
	doc_comment_marker(&b)
	doc_line_suffix_end(&b, s3)

	testing.expect_value(t, b.comment_count, u32(3))
	opts := default_format_options()
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "a; // c1 // c2\nb; // eof\n")

	// Line_Suffix_Boundary flushes pending suffixes immediately and forces group break.
	doc_builder_reset(&b)
	g := doc_group_begin(&b)
	doc_text(&b, "if (x)")
	sb := doc_line_suffix_begin(&b)
	doc_text(&b, " // guard")
	doc_line_suffix_end(&b, sb)
	doc_line_suffix_boundary(&b)
	doc_line(&b)
	doc_text(&b, "run();")
	doc_group_end(&b, g)

	testing.expect_value(t, _print_helper(t, &b, opts, &a), "if (x) // guard\nrun();\n")
}

@(test)
test_blank_line_hygiene_and_eof :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Empty doc -> "".
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	opts := default_format_options()
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "")

	// Whitespace-only doc -> "".
	doc_hardline(&b)
	doc_empty_line(&b)
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "")

	// Indented blank lines must have zero trailing spaces; trailing spaces before '\n' stripped;
	// multiple trailing newlines normalized to a single '\n'.
	doc_builder_reset(&b)
	ind := doc_indent_begin(&b, 2)
	doc_text(&b, "a")
	doc_space(&b)
	doc_space(&b)
	doc_empty_line(&b)
	doc_text(&b, "b")
	doc_hardline(&b)
	doc_hardline(&b)
	doc_indent_end(&b, ind)

	testing.expect_value(t, _print_helper(t, &b, opts, &a), "a\n\n    b\n")
}

@(test)
test_verbatim_multiline_and_single_line :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Multi-line verbatim preserved as-is without re-indenting inner lines, and forces group break.
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")
	g := doc_group_begin(&b)
	doc_text(&b, "const s =")
	ind := doc_indent_begin(&b)
	doc_line(&b)
	doc_verbatim(&b, "`line1\n  keep  \nline3`")
	doc_indent_end(&b, ind)
	doc_group_end(&b, g)

	opts := default_format_options()
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "const s =\n  `line1\n  keep  \nline3`\n")

	// Single-line verbatim does not force break when fitting.
	doc_builder_reset(&b)
	g2 := doc_group_begin(&b)
	doc_text(&b, "x =")
	doc_line(&b)
	doc_verbatim_owned(&b, "`ok`")
	doc_group_end(&b, g2)
	testing.expect_value(t, _print_helper(t, &b, opts, &a), "x = `ok`\n")
}

@(test)
test_helpers_ignore_directive_and_newlines :: proc(t: ^testing.T) {
	// Positive cases across JS/CSS/HTML/YAML/TOML comment syntaxes.
	testing.expect(t, has_ignore_directive("// mimir-fmt-ignore"), "line comment")
	testing.expect(t, has_ignore_directive("//mimir-fmt-ignore"), "compact line comment")
	testing.expect(t, has_ignore_directive("// mimir-fmt-ignore: keep alignment"), "with reason")
	testing.expect(t, has_ignore_directive("/* mimir-fmt-ignore */"), "block comment")
	testing.expect(t, has_ignore_directive("/*mimir-fmt-ignore*/"), "compact block comment")
	testing.expect(t, has_ignore_directive("<!-- mimir-fmt-ignore -->"), "html comment")
	testing.expect(t, has_ignore_directive("<!--mimir-fmt-ignore-->"), "compact html comment")
	testing.expect(t, has_ignore_directive("# mimir-fmt-ignore"), "hash comment")
	testing.expect(t, has_ignore_directive("#mimir-fmt-ignore"), "compact hash comment")
	testing.expect(t, has_ignore_directive("mimir-fmt-ignore"), "bare directive")
	testing.expect(t, has_ignore_directive("/**\n * mimir-fmt-ignore\n */"), "jsdoc block")

	// Negative boundary cases.
	testing.expect(t, !has_ignore_directive("// mimir-fmt-ignore-next"), "suffix hyphen")
	testing.expect(t, !has_ignore_directive("// not-mimir-fmt-ignore"), "prefix hyphen")
	testing.expect(t, !has_ignore_directive("// mimir-fmt-ignore_block"), "suffix underscore")
	testing.expect(t, !has_ignore_directive("// mimir-fmt-ignored"), "suffix alpha")
	testing.expect(t, !has_ignore_directive("// xmimir-fmt-ignore"), "prefix alpha")
	testing.expect(t, !has_ignore_directive("// prettier-ignore"), "other tool")
	testing.expect(t, !has_ignore_directive(""), "empty")

	// Lint suppression directive classification.
	testing.expect_value(t, classify_lint_directive("<!-- mimir-lint-disable-next-line html/require-img-alt -->"), Lint_Directive_Kind.Disable_Next_Line)
	testing.expect_value(t, classify_lint_directive("{/* mimir-lint-disable-next-line astro/no-set-html-directive */}"), Lint_Directive_Kind.Disable_Next_Line)
	testing.expect_value(t, classify_lint_directive("/* mimir-lint-disable-next-line no-eval -- reason */"), Lint_Directive_Kind.Disable_Next_Line)
	testing.expect_value(t, classify_lint_directive("<!-- mimir-lint-disable-line html/require-img-alt -->"), Lint_Directive_Kind.Disable_Line)
	testing.expect_value(t, classify_lint_directive("{/* mimir-lint-disable-line */}"), Lint_Directive_Kind.Disable_Line)
	testing.expect_value(t, classify_lint_directive("<!-- mimir-lint-disable html/require-img-alt -->"), Lint_Directive_Kind.Range_Or_File)
	testing.expect_value(t, classify_lint_directive("<!-- mimir-lint-enable html/require-img-alt -->"), Lint_Directive_Kind.Range_Or_File)
	testing.expect_value(t, classify_lint_directive("<!-- mimir-lint-disable-file -->"), Lint_Directive_Kind.Range_Or_File)
	testing.expect_value(t, classify_lint_directive("<!-- not-mimir-lint-disable-next-line -->"), Lint_Directive_Kind.None)
	testing.expect_value(t, classify_lint_directive("<!-- regular comment -->"), Lint_Directive_Kind.None)
	testing.expect_value(t, classify_lint_directive(""), Lint_Directive_Kind.None)

	// Newline & blank-line helpers.
	// Byte layout: 0:'a' 1:'\n' 2:'b' 3:'\n' 4:'\n' 5:'c' 6:'\r' 7:'\n' 8:'\r' 9:'\n' 10:'d' 11:'\r' 12:'e'
	src := "a\nb\n\nc\r\n\r\nd\re"
	testing.expect_value(t, count_newlines_between(src, 0, 2), u32(1))
	testing.expect(t, !has_blank_line_between(src, 0, 2), "single newline is not blank line")
	testing.expect_value(t, count_newlines_between(src, 2, 5), u32(2))
	testing.expect(t, has_blank_line_between(src, 2, 5), "LF blank line")
	testing.expect_value(t, count_newlines_between(src, 5, 10), u32(2))
	testing.expect(t, has_blank_line_between(src, 5, 10), "CRLF blank line")
	testing.expect_value(t, count_newlines_between(src, 10, u32(len(src))), u32(1))
	testing.expect_value(t, count_newlines_between(src, 10, 5), u32(0))

	// Trailing horizontal whitespace trimmer.
	testing.expect_value(t, trim_trailing_ws_line("hello   \t \r"), "hello")
	testing.expect_value(t, trim_trailing_ws_line("   "), "")
	testing.expect_value(t, trim_trailing_ws_line("abc"), "abc")
}

@(test)
test_unified_diff :: proc(t: ^testing.T) {
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	// 1. Identical -> empty output.
	err := write_unified_diff(strings.to_writer(&sb), "a.ts", "const x = 1;\n", "const x = 1;\n", context.allocator)
	testing.expect_value(t, err, io.Error.None)
	testing.expect_value(t, strings.to_string(sb), "")

	// 2. Single-line edit.
	strings.builder_reset(&sb)
	err = write_unified_diff(
		strings.to_writer(&sb),
		"src/app.ts",
		"const x=1;\n",
		"const x = 1;\n",
		context.allocator,
	)
	testing.expect_value(t, err, io.Error.None)
	testing.expect_value(
		t,
		strings.to_string(sb),
		"--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-const x=1;\n+const x = 1;\n",
	)

	// 3. Multi-hunk diff (> 6 equal lines between edits -> 2 hunks).
	old_multi := "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\n"
	new_multi := "L1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nL12\n"
	strings.builder_reset(&sb)
	err = write_unified_diff(strings.to_writer(&sb), "m.js", old_multi, new_multi, context.allocator)
	testing.expect_value(t, err, io.Error.None)
	expected_multi :=
		"--- a/m.js\n+++ b/m.js\n" +
		"@@ -1,4 +1,4 @@\n-l1\n+L1\n l2\n l3\n l4\n" +
		"@@ -9,4 +9,4 @@\n l9\n l10\n l11\n-l12\n+L12\n"
	testing.expect_value(t, strings.to_string(sb), expected_multi)

	// 4. Pure addition from empty.
	strings.builder_reset(&sb)
	err = write_unified_diff(strings.to_writer(&sb), "new.js", "", "a\nb\n", context.allocator)
	testing.expect_value(t, err, io.Error.None)
	testing.expect_value(t, strings.to_string(sb), "--- a/new.js\n+++ b/new.js\n@@ -0,0 +1,2 @@\n+a\n+b\n")

	// 5. Pure deletion to empty.
	strings.builder_reset(&sb)
	err = write_unified_diff(strings.to_writer(&sb), "del.js", "a\nb\n", "", context.allocator)
	testing.expect_value(t, err, io.Error.None)
	testing.expect_value(t, strings.to_string(sb), "--- a/del.js\n+++ b/del.js\n@@ -1,2 +0,0 @@\n-a\n-b\n")

	// 6. Trailing-newline-only difference.
	strings.builder_reset(&sb)
	err = write_unified_diff(strings.to_writer(&sb), "nl.js", "x", "x\n", context.allocator)
	testing.expect_value(t, err, io.Error.None)
	testing.expect_value(
		t,
		strings.to_string(sb),
		"--- a/nl.js\n+++ b/nl.js\n@@ -1 +1 @@\n-x\n\\ No newline at end of file\n+x\n",
	)
}

@(test)
test_deep_nesting_stress_500 :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	DEPTH :: 500
	b: Doc_Builder
	testing.expect(t, doc_builder_init(&b, &a), "init")

	groups := make([]Doc_Group, DEPTH, context.allocator)
	defer delete(groups, context.allocator)
	indents := make([]Doc_Mark, DEPTH, context.allocator)
	defer delete(indents, context.allocator)

	for i in 0 ..< DEPTH {
		groups[i] = doc_group_begin(&b)
		doc_text(&b, "(")
		indents[i] = doc_indent_begin(&b, 1)
		doc_softline(&b)
	}
	doc_text(&b, "leaf")
	for i := DEPTH - 1; i >= 0; i -= 1 {
		doc_indent_end(&b, indents[i])
		doc_softline(&b)
		doc_text(&b, ")")
		doc_group_end(&b, groups[i])
	}

	opts := default_format_options()
	opts.line_width = 80
	out, ok := doc_print(&b, opts, &a, context.allocator)
	testing.expect(t, ok, "deep nested doc_print must succeed without stack overflow")
	testing.expect(t, len(out) > DEPTH * 2, "output should contain all brackets and leaf")
	testing.expect(t, strings.contains(out, "leaf"), "output should contain leaf")

	// Also test heap-allocated output path (out_arena == nil).
	heap_out, heap_ok := doc_print(&b, opts, nil, context.allocator)
	defer delete(heap_out, context.allocator)
	testing.expect(t, heap_ok, "heap doc_print must succeed")
	testing.expect_value(t, heap_out, out)
}

@(test)
test_oom_tight_arena_no_panic :: proc(t: ^testing.T) {
	// 1. OOM inside Doc_Builder on a tiny 4 KiB Static_VM arena.
	tight: arena.Arena
	err := arena.init(&tight, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4096,
		commit_size  = 4096,
	})
	testing.expect(t, err == nil, "tight arena init")
	defer arena.destroy(&tight)

	b: Doc_Builder
	_ = doc_builder_init(&b, &tight, 16)
	for _ in 0 ..< 5000 {
		g := doc_group_begin(&b)
		doc_text(&b, "overflow_arena_safely")
		doc_line(&b)
		doc_group_end(&b, g)
	}
	testing.expect(t, b.oom_hit, "builder should record oom_hit cleanly")

	out_oom, ok_oom := doc_print(&b, default_format_options(), &tight, context.allocator)
	testing.expect(t, !ok_oom, "doc_print must return ok=false when builder hit OOM")
	testing.expect_value(t, out_oom, "")

	// 2. OOM during doc_print final output allocation into a tiny out_arena.
	big := _make_test_arena(t)
	defer arena.destroy(&big)

	b2: Doc_Builder
	testing.expect(t, doc_builder_init(&b2, &big), "init b2")
	for _ in 0 ..< 1000 {
		doc_text(&b2, "0123456789abcdef")
		doc_hardline(&b2)
	}
	testing.expect(t, !b2.oom_hit, "b2 should fit in big arena")

	tiny_out: arena.Arena
	err2 := arena.init(&tiny_out, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4096,
		commit_size  = 4096,
	})
	testing.expect(t, err2 == nil, "tiny_out init")
	defer arena.destroy(&tiny_out)

	out2, ok2 := doc_print(&b2, default_format_options(), &tiny_out, context.allocator)
	testing.expect(t, !ok2, "doc_print must return ok=false on out_arena OOM without leaking")
	testing.expect_value(t, out2, "")

	// 3. OOM when scratch allocator itself is backed by a tiny arena.
	tiny_scratch: arena.Arena
	err3 := arena.init(&tiny_scratch, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4096,
		commit_size  = 4096,
	})
	testing.expect(t, err3 == nil, "tiny_scratch init")
	defer arena.destroy(&tiny_scratch)

	out3, ok3 := doc_print(&b2, default_format_options(), &tiny_scratch, arena.allocator(&tiny_scratch))
	testing.expect(t, !ok3, "doc_print must return ok=false on scratch OOM without panicking")
	testing.expect_value(t, out3, "")
}

@(test)
test_unified_diff_bounded_fallback :: proc(t: ^testing.T) {
	old_sb: strings.Builder
	strings.builder_init(&old_sb, context.allocator)
	defer strings.builder_destroy(&old_sb)

	new_sb: strings.Builder
	strings.builder_init(&new_sb, context.allocator)
	defer strings.builder_destroy(&new_sb)

	// 600 disjoint lines exceed DIFF_MYERS_MAX_D (512) and exercise the bounded fallback cleanly.
	for _ in 0 ..< 600 {
		strings.write_string(&old_sb, "old_line\n")
		strings.write_string(&new_sb, "new_line\n")
	}

	diff_sb: strings.Builder
	strings.builder_init(&diff_sb, context.allocator)
	defer strings.builder_destroy(&diff_sb)

	err := write_unified_diff(
		strings.to_writer(&diff_sb),
		"big.js",
		strings.to_string(old_sb),
		strings.to_string(new_sb),
		context.allocator,
	)
	testing.expect_value(t, err, io.Error.None)
	diff_str := strings.to_string(diff_sb)
	testing.expect(t, strings.has_prefix(diff_str, "--- a/big.js\n+++ b/big.js\n@@ -1,600 +1,600 @@\n"), "bounded fallback hunk header")
}
