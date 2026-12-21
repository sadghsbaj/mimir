#+vet explicit-allocators
package fmt_html

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import html "../../html"

@(private = "file")
_rt_expect_valid_idempotent :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	hook: ir.Embedded_Hook = {},
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_html(src, opts, hook, alloc = alloc)
	testing.expect(t, r1.ok, "first HTML format pass must succeed")
	testing.expect_value(t, r1.comments_out, r1.comments_in)
	if !r1.ok {
		return ""
	}

	// Re-parse formatted output and assert zero HTML syntax errors.
	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&pa)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "reparse.html", r1.output, {})
	testing.expect_value(t, sf_err, nil)
	pr := html.parse(&pa, &sf, nil, html.HTML_OPTIONS_DEFAULT)
	testing.expect(t, !pr.has_errors && pr.doc != nil, "formatted HTML must re-parse cleanly")

	// Strict idempotency check.
	r2 := format_html(r1.output, opts, hook, alloc = alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expect(t, r2.ok, "second HTML format pass must succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second HTML format pass must report changed == false")
	return r1.output
}

@(test)
test_redteam_html_plaintext_no_duplicate_close_tag :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "<div>before</div>\n<plaintext>raw <tags> & text\nstill raw"

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode
		out := _rt_expect_valid_idempotent(t, src, opts, {}, alloc)
		defer delete(out, alloc)
		testing.expect(t, !strings.contains(out, "</plaintext>"), "<plaintext> must never synthesize a closing tag")
		testing.expect(t, strings.contains(out, "<plaintext>raw <tags> & text\nstill raw"), "<plaintext> body must be preserved verbatim")
	}

	// Also test the biome-html obsolete-tags case where input already contains literal `</plaintext>` inside body.
	src2 := "<xmp></xmp>\n<plaintext></plaintext>\n<tt></tt>\n"
	out2 := _rt_expect_valid_idempotent(t, src2, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out2, alloc)
	testing.expect_value(t, strings.count(out2, "</plaintext>"), 1)
}

@(test)
test_redteam_html_unquoted_attr_with_both_quotes :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `<div data-x=a"b'c data-y=plain>hi</div>`
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	testing.expect_value(t, out, "<div data-x=\"a&quot;b'c\" data-y=\"plain\">hi</div>\n")
}

@(test)
test_redteam_html_inline_whitespace_boundaries_all_modes :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Inline punctuation after long-URL anchor across .Css, .Strict, .Ignore.
	long_link := `<p>See <a href="https://example.com/very/long/documentation/path/for/mimir">docs</a>.</p>`
	o_css := ir.DEFAULT_FORMAT_OPTIONS
	o_css.line_width = 40
	o_css.html_whitespace = .Css
	out_css := _rt_expect_valid_idempotent(t, long_link, o_css, {}, alloc)
	defer delete(out_css, alloc)
	testing.expect(t, strings.contains(out_css, ">docs</a\n  >."), "css mode must bracket-hug punctuation without inserting space")

	o_strict := o_css
	o_strict.html_whitespace = .Strict
	out_strict := _rt_expect_valid_idempotent(t, long_link, o_strict, {}, alloc)
	defer delete(out_strict, alloc)
	testing.expect(t, !strings.contains(out_strict, "</a> ."), "strict mode must not insert whitespace before punctuation")

	o_ignore := o_css
	o_ignore.html_whitespace = .Ignore
	out_ignore := _rt_expect_valid_idempotent(t, long_link, o_ignore, {}, alloc)
	defer delete(out_ignore, alloc)

	// 2. Adjacent inline spans with vs without separating space.
	no_space := "<p><span>a</span><span>b</span></p>"
	with_space := "<p><span>a</span> <span>b</span></p>"
	out_ns := _rt_expect_valid_idempotent(t, no_space, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_ns, alloc)
	testing.expect_value(t, out_ns, "<p><span>a</span><span>b</span></p>\n")

	out_ws := _rt_expect_valid_idempotent(t, with_space, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_ws, alloc)
	testing.expect_value(t, out_ws, "<p><span>a</span> <span>b</span></p>\n")

	// 3. Inline code edge whitespace preserved in .Css and .Strict.
	code_src := `<p><code class="x"> a </code></p>`
	out_code := _rt_expect_valid_idempotent(t, code_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_code, alloc)
	testing.expect_value(t, out_code, "<p><code class=\"x\"> a </code></p>\n")
}

@(test)
test_redteam_html_pre_textarea_svg_entities_attrs_comments_ignore :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Preformatted & textarea exact indentation preserved inside nested container.
	pre_src := "<div>\n  <pre>  exact\n    indent\n</pre>\n  <textarea>  x  </textarea>\n</div>\n"
	out_pre := _rt_expect_valid_idempotent(t, pre_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_pre, alloc)
	testing.expect(t, strings.contains(out_pre, "<pre>  exact\n    indent\n</pre>"), "<pre> body must stay byte-exact")
	testing.expect(t, strings.contains(out_pre, "<textarea>  x  </textarea>"), "<textarea> body must stay byte-exact")

	// SVG/MathML mixed-case tag & attribute names preserved.
	svg_src := `<svg viewBox="0 0 100 100"><defs><linearGradient id="g"><stop offset="0%" /></linearGradient></defs><foreignObject><math><mtext>x</mtext></math></foreignObject></svg>`
	out_svg := _rt_expect_valid_idempotent(t, svg_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_svg, alloc)
	testing.expect(t, strings.contains(out_svg, `viewBox="0 0 100 100"`), "SVG viewBox casing must be preserved")
	testing.expect(t, strings.contains(out_svg, "<linearGradient"), "SVG linearGradient casing must be preserved")
	testing.expect(t, strings.contains(out_svg, "<foreignObject>"), "SVG foreignObject casing must be preserved")

	// Entities, boolean & empty attributes, inline comments, and mimir-fmt-ignore.
	misc_src := `<p>&amp; &lt; &nbsp; &#x20; hello<!-- mid -->world and <!-- spaced --> text.</p><input disabled type="text" value="" readonly /><div><!-- mimir-fmt-ignore --><span   class='keep'>  a   b  </span></div>`
	out_misc := _rt_expect_valid_idempotent(t, misc_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_misc, alloc)
	testing.expect(t, strings.contains(out_misc, "&amp; &lt; &nbsp; &#x20;"), "raw HTML entities must be preserved")
	testing.expect(t, strings.contains(out_misc, `disabled type="text" value="" readonly`), "boolean & empty attrs must be preserved")
	testing.expect(t, strings.contains(out_misc, "hello<!-- mid -->world"), "adjacent inline comment must stay glued")
	testing.expect(t, strings.contains(out_misc, "<span   class='keep'>  a   b  </span>"), "mimir-fmt-ignore must preserve element verbatim")
}

@(test)
test_redteam_html_embedded_multiline_template_and_block_comment_no_drift :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Mock embedded hook behaving like real fmt_js / fmt_css: canonicalizes normal code lines
	// to column 0 while preserving template-literal text and multi-line comment continuation lines
	// verbatim from `src`.
	mock_hook := ir.Embedded_Hook{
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
			_ = a
			if lang == .JS {
				// Keep the exact template-literal body & block-comment continuation lines from `src`,
				// while canonicalizing normal code indentation to col 0 (as fmt_js does).
				start_tpl := strings.index(src, "`line1")
				end_tpl := strings.index(src, "`;")
				start_cm := strings.index(src, "/* c1")
				end_cm := strings.index(src, "*/")
				if start_tpl < 0 || end_tpl < 0 || start_cm < 0 || end_cm < 0 {
					return "", false
				}
				tpl := src[start_tpl:end_tpl + 2]
				cm := src[start_cm:end_cm + 2]
				parts := [5]string{"const s = ", tpl, "\n", cm, "\nconst x = 1;\n"}
				total := 0
				for p in parts { total += len(p) }
				buf, err := arena.alloc_slice(a, u8, total)
				if err != nil { return "", false }
				pos := 0
				for p in parts { copy(buf[pos:], p); pos += len(p) }
				return string(buf), true
			}
			if lang == .CSS {
				start_cm := strings.index(src, "/* css1")
				end_cm := strings.index(src, "*/")
				if start_cm < 0 || end_cm < 0 {
					return "", false
				}
				cm := src[start_cm:end_cm + 2]
				parts := [3]string{"div {\n  ", cm, "\n  color: red;\n}\n"}
				total := 0
				for p in parts { total += len(p) }
				buf, err := arena.alloc_slice(a, u8, total)
				if err != nil { return "", false }
				pos := 0
				for p in parts { copy(buf[pos:], p); pos += len(p) }
				return string(buf), true
			}
			return "", false
		},
	}

	src := "<div>\n  <script>\nconst s = `line1\nline2\nline3`;\n/* c1\n   c2 */\nconst x = 1;\n  </script>\n  <style>\ndiv {\n  /* css1\n     css2 */\n  color: red;\n}\n  </style>\n</div>\n"
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)

	// Template literal continuation lines `line2` and `line3` must NEVER gain indentation spaces.
	testing.expect(t, strings.contains(out, "`line1\nline2\nline3`;"), "template literal body lines must not be indented")
	// Multi-line comment continuation lines must stay exact and never drift on pass 2.
	testing.expect(t, strings.contains(out, "/* c1\n   c2 */"), "JS block comment continuation must not drift")
	testing.expect(t, strings.contains(out, "/* css1\n     css2 */"), "CSS block comment continuation must not drift")
}

@(test)
test_redteam_html_embedded_js_regex_after_ctrl_paren_no_desync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #2]: JS regex literals immediately after `)` closing `if`/`while`/`for`/`with`
	// headers (`if (ok) /`/.test(x);`, `while (ok) /[/*]/.test(x);`) must NOT flip `in_tpl_text`
	// or `in_block_comment` and corrupt subsequent runtime multi-line template strings or drift indentation.
	js_body := "if (ok) /`/.test(x);\nwhile (ok) /[/*]/.test(x);\nfor (let i = 0; i < 1; i++) /`/.test(x);\nwith (obj) /[/*]/.test(x);\nconst tpl = `line1\nline2\nline3`;\nconst after = (a + b) / 2;\n"

	mock_hook := ir.Embedded_Hook{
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
			if lang != .JS {
				return "", false
			}
			// Preserve the runtime template-literal body verbatim from `src` while canonicalizing
			// code lines to col 0 (mirroring real `fmt_js`).
			start_tpl := strings.index(src, "`line1")
			end_tpl := strings.index(src, "`;")
			if start_tpl < 0 || end_tpl < 0 {
				return "", false
			}
			tpl := src[start_tpl:end_tpl + 2]
			prefix := "if (ok) /`/.test(x);\nwhile (ok) /[/*]/.test(x);\nfor (let i = 0; i < 1; i++) /`/.test(x);\nwith (obj) /[/*]/.test(x);\nconst tpl = "
			suffix := "\nconst after = (a + b) / 2;\n"
			total := len(prefix) + len(tpl) + len(suffix)
			buf, err := arena.alloc_slice(a, u8, total)
			if err != nil {
				return "", false
			}
			copy(buf[:len(prefix)], prefix)
			copy(buf[len(prefix):len(prefix) + len(tpl)], tpl)
			copy(buf[len(prefix) + len(tpl):], suffix)
			return string(buf), true
		},
	}

	src := strings.concatenate({"<div>\n  <script>\n", js_body, "  </script>\n</div>\n"}, alloc)
	defer delete(src, alloc)

	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "    if (ok) /`/.test(x);\n"), "if-header regex line must be indented")
	testing.expect(t, strings.contains(out, "    while (ok) /[/*]/.test(x);\n"), "while-header regex line must be indented")
	testing.expect(t, strings.contains(out, "    const tpl = `line1\nline2\nline3`;\n"), "runtime multiline template must stay byte-exact without added indent")
	testing.expect(t, strings.contains(out, "    const after = (a + b) / 2;\n"), "post-template code line must stay properly indented")
}

@(test)
test_redteam_html_lint_disable_directives_preserve_line_breaks :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [E2E-2]: `mimir-lint-disable-next-line` and `mimir-lint-disable-line` comments
	// MUST preserve line boundaries across all whitespace modes:
	// 1) Never collapse the directive onto the same line as the target sibling.
	// 2) Never pull a third sibling from line 3 onto the suppressed line 2 (no over-suppression).
	// 3) Strictly 2-pass idempotent.
	src_next_line := `<div>
  <!-- mimir-lint-disable-next-line html/require-img-alt -->
  <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src_with_before := `<div>
  <img src="/0.png" />
  <!-- mimir-lint-disable-next-line html/require-img-alt -->
  <img src="/1.png" />
  <img src="/2.png" />
</div>
`
	src_disable_line := `<div>
  <img src="/0.png" />
  <img src="/1.png" /> <!-- mimir-lint-disable-line html/require-img-alt -->
  <img src="/2.png" />
</div>
`
	src_inline_parent := `<span>
  <!-- mimir-lint-disable-next-line html/require-img-alt -->
  <img src="/a.png" />
  <img src="/b.png" />
</span>
`

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		out1 := _rt_expect_valid_idempotent(t, src_next_line, opts, {}, alloc)
		defer delete(out1, alloc)
		testing.expect(t, strings.contains(out1, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"disable-next-line must not collapse or over-suppress")

		out2 := _rt_expect_valid_idempotent(t, src_with_before, opts, {}, alloc)
		defer delete(out2, alloc)
		testing.expect(t, strings.contains(out2, "<img src=\"/0.png\" />\n  <!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/1.png\" />\n  <img src=\"/2.png\" />\n"),
			"preceding and following siblings must stay on separate lines")

		out3 := _rt_expect_valid_idempotent(t, src_disable_line, opts, {}, alloc)
		defer delete(out3, alloc)
		testing.expect(t, strings.contains(out3, "<img src=\"/0.png\" />\n  <img src=\"/1.png\" /> <!-- mimir-lint-disable-line html/require-img-alt -->\n  <img src=\"/2.png\" />\n"),
			"disable-line must keep its target on the same line without pulling previous or next siblings")

		out4 := _rt_expect_valid_idempotent(t, src_inline_parent, opts, {}, alloc)
		defer delete(out4, alloc)
		testing.expect(t, strings.contains(out4, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"disable-next-line inside inline parent must preserve line breaks")
	}

	// Regression [BLOCKER 2 & 3]: multi-token long `.Disable_Line` row (>80 cols),
	// trailing comment on same line as `disable-next-line`, leading `disable-line` before element,
	// and inline `<p>text\n<!-- disable-next-line -->\n<img a />\n<img b /></p>`.
	src_long_disable_line := `<div>
  <!-- mimir-lint-disable-line html/require-img-alt --> hello <img src="/very/long/path/to/some/image/that/exceeds/eighty/columns.png" />
  <img src="/b.png" />
</div>
`
	src_trailing_note := `<div>
  <!-- mimir-lint-disable-next-line html/require-img-alt --> <!-- note -->
  <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src_leading_disable_line := `<div>
  <!-- mimir-lint-disable-line html/require-img-alt --> <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src_inline_p := `<p>text
<!-- mimir-lint-disable-next-line html/require-img-alt -->
<img src="/a.png" />
<img src="/b.png" /></p>
`

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		o_long := _rt_expect_valid_idempotent(t, src_long_disable_line, opts, {}, alloc)
		defer delete(o_long, alloc)
		testing.expect(t, strings.contains(o_long, "<!-- mimir-lint-disable-line html/require-img-alt --> hello <img"),
			"long multi-token disable-line row must keep <img starting on the same line as directive")
		testing.expect(t, strings.contains(o_long, "/>\n  <img src=\"/b.png\" />\n"),
			"next-line sibling after long disable-line row must stay on its own line")

		o_note := _rt_expect_valid_idempotent(t, src_trailing_note, opts, {}, alloc)
		defer delete(o_note, alloc)
		testing.expect(t, strings.contains(o_note, "<!-- mimir-lint-disable-next-line html/require-img-alt --> <!-- note -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"same-line trailing comment must not steal disable-next-line target")

		o_lead := _rt_expect_valid_idempotent(t, src_leading_disable_line, opts, {}, alloc)
		defer delete(o_lead, alloc)
		testing.expect(t, strings.contains(o_lead, "<!-- mimir-lint-disable-line html/require-img-alt --> <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"leading disable-line must stay glued to its target and break before next line")

		o_p := _rt_expect_valid_idempotent(t, src_inline_p, opts, {}, alloc)
		defer delete(o_p, alloc)
		testing.expect(t, strings.contains(o_p, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />"),
			"inline <p> disable-next-line must keep directive, target, and third sibling on separate lines")
	}
}

@(test)
test_redteam_js_lex_state_ts_non_null_private_fields_and_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [BLOCKER 1 + MINOR 1 + MINOR 2]:
	// 1) TS postfix `!` before `/` division (`x! / 2`, `arr[0]! / 2`, `f()! / 2`) vs ASI prefix `a\n!/`/.test(x)`.
	// 2) Private identifiers `this.#if(x) / 2` and `this.#return / 2`.
	// 3) Property `a.if (ok) / 2`, `for await (const x of y) /`/.test(x);`, `a++ / b` vs `++a`.
	// 4) Nested parens depth > 64 + template with regex containing backtick `` `a ${/b`/} c` ``.
	// 5) Unterminated regex with trailing `\` before `\n` does not swallow `\n`.
	{
		st := js_lex_init()
		s := "/abc\\\nconst x = 1;"
		p := 0
		for {
			k, _, next := js_lex_next(&st, s, p)
			if k == .EOF {
				break
			}
			p = next
		}
		testing.expect(t, !st.in_regex, "trailing backslash before newline in regex must not swallow newline")
	}

	// Build a line with > 64 nested parens inside `if (...) /`/.test(x);` to verify paren_depth >= 64 safety.
	deep_sb, sb_err := strings.builder_make(alloc)
	testing.expect_value(t, sb_err, mem.Allocator_Error.None)
	defer strings.builder_destroy(&deep_sb)
	strings.write_string(&deep_sb, "if (")
	for _ in 0 ..< 70 {
		strings.write_byte(&deep_sb, '(')
	}
	strings.write_string(&deep_sb, "ok")
	for _ in 0 ..< 70 {
		strings.write_byte(&deep_sb, ')')
	}
	strings.write_string(&deep_sb, ") /`/.test(x);")
	deep_if := strings.to_string(deep_sb)

	js_lines := strings.concatenate({
		"const r = x! / 2 + arr[0]! / 2 + f()! / 2;\n",
		"const s = `line1\nline2`;\n",
		"const p1 = this.#if(x) / 2 + this.#return / 2;\n",
		"const p2 = a.if(ok) / 2;\n",
		"for await (const x of y) /`/.test(x);\n",
		"const inc = a++ / b + ++a;\n",
		"const t = `a ${/b`/} c`;\n",
		"a\n!/`/.test(x);\n",
		deep_if, "\n",
		"const tail = `t1\nt2`;\n",
		"const end = 1;\n",
	}, alloc)
	defer delete(js_lines, alloc)

	mock_hook := ir.Embedded_Hook{
		user_data = rawptr(&js_lines),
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
			if lang != .TS && lang != .JS {
				return "", false
			}
			// Preserve `s` and `tail` template bodies verbatim from `src` while re-normalizing code lines to col 0.
			s_start := strings.index(src, "`line1")
			s_end := strings.index(src, "line2`;")
			t_start := strings.index(src, "`t1")
			t_end := strings.index(src, "t2`;")
			if s_start < 0 || s_end < 0 || t_start < 0 || t_end < 0 {
				return "", false
			}
			s_tpl := src[s_start:s_end + len("line2`;")]
			t_tpl := src[t_start:t_end + len("t2`;")]
			base := (^string)(user_data)^
			idx_s := strings.index(base, "`line1")
			idx_s_end := strings.index(base, "line2`;") + len("line2`;")
			idx_t := strings.index(base, "`t1")
			idx_t_end := strings.index(base, "t2`;") + len("t2`;")
			parts := [5]string{base[:idx_s], s_tpl, base[idx_s_end:idx_t], t_tpl, base[idx_t_end:]}
			total := 0
			for part in parts { total += len(part) }
			buf, err := arena.alloc_slice(a, u8, total)
			if err != nil { return "", false }
			pos := 0
			for part in parts { copy(buf[pos:], part); pos += len(part) }
			return string(buf), true
		},
	}

	html_src := strings.concatenate({"<div>\n  <script lang=\"ts\">\n", js_lines, "  </script>\n</div>\n"}, alloc)
	defer delete(html_src, alloc)

	out := _rt_expect_valid_idempotent(t, html_src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)
	testing.expect(t, strings.contains(out, "    const s = `line1\nline2`;\n"), "TS x! / 2 must not corrupt subsequent multiline template")
	testing.expect(t, strings.contains(out, "    const tail = `t1\nt2`;\n"), "deep >64 parens, #if, a.if, for await, ++, and template-nested regex must not desync tail template")
	testing.expect(t, strings.contains(out, "    const end = 1;\n"), "final line after tail template must stay properly indented")
}
