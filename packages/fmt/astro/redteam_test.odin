#+vet explicit-allocators
package fmt_astro

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import astro "../../astro"

@(private = "file")
_rt_expect_valid_idempotent :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	hook: ir.Embedded_Hook = {},
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_astro(src, opts, hook, alloc = alloc)
	testing.expect(t, r1.ok, "first Astro format pass must succeed")
	testing.expect_value(t, r1.comments_out, r1.comments_in)
	if !r1.ok {
		return ""
	}

	pa: arena.Arena
	testing.expect_value(t, arena.init(&pa, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&pa)
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		host        = .Astro,
		extension   = .Astro,
		features    = {.TypeScript, .Embedded_Script},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "reparse.astro", r1.output, desc)
	testing.expect_value(t, sf_err, nil)
	pr := astro.parse(&pa, &sf, nil, astro.ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, !pr.has_errors && pr.doc != nil, "formatted Astro must re-parse cleanly")

	r2 := format_astro(r1.output, opts, hook, alloc = alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expect(t, r2.ok, "second Astro format pass must succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second Astro format pass must report changed == false")
	return r1.output
}

@(test)
test_redteam_astro_unquoted_both_quotes_and_hug_open_tag_comment :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Unquoted attribute containing both double and single quotes must escape colliding quotes.
	src1 := `<span data-x=a"b'c>hi</span>`
	out1 := _rt_expect_valid_idempotent(t, src1, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out1, alloc)
	testing.expect_value(t, out1, "<span data-x=\"a&quot;b'c\">hi</span>\n")

	// Inline bracket-hugging open tag ending with a bare `//` Tag_Comment must break before `>`.
	src2 := "<span\n  class=\"a\"\n  // trailing line comment\n>hi</span>\n"
	out2 := _rt_expect_valid_idempotent(t, src2, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out2, alloc)
	testing.expect(t, strings.contains(out2, "// trailing line comment\n"), "line tag comment must break before '>'")
}

@(test)
test_redteam_astro_directives_raw_fragments_inline_punct_and_ignore :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := `---
---
<>
  <div is:raw>{notJs + <<<}</div>
  <Card client:visible {...props} class:list={["a", { b: true }]} transition:name="hero" />
  <ul>{items.map((x) => <li>{x}</li>)}</ul>
  <p>See <a href="https://example.com/very/long/astro/documentation/url">{label}</a>.</p>
  <!-- keep comment -->
  <!-- mimir-fmt-ignore -->
  <div   class='keep'>  untouched  </div>
</>
<script is:inline>const x = 1;</script>
<style is:global>.a { color: red; }</style>
<style lang="scss">$c: red; .b { &:hover { color: $c; } }</style>
`

	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 45
	out := _rt_expect_valid_idempotent(t, src, opts, {}, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.has_prefix(out, "---\n---\n"), "empty frontmatter must normalize cleanly")
	testing.expect(t, strings.contains(out, "<div is:raw>{notJs + <<<}</div>"), "is:raw content must stay verbatim")
	testing.expect(t, strings.contains(out, "client:visible"), "client directive must be preserved")
	testing.expect(t, strings.contains(out, "{...props}"), "spread attribute must be preserved")
	testing.expect(t, strings.contains(out, ">{label}</a\n    >."), "inline anchor + punctuation must bracket-hug")
	testing.expect(t, strings.contains(out, "<!-- keep comment -->"), "HTML comment must be preserved")
	testing.expect(t, strings.contains(out, "<div   class='keep'>  untouched  </div>"), "mimir-fmt-ignore must stay verbatim")
	testing.expect(t, strings.contains(out, "$c: red; .b { &:hover { color: $c; } }</style>"), "non-CSS <style lang=scss> body must stay verbatim")
}

@(test)
test_redteam_astro_embedded_multiline_template_and_css_comment_no_drift :: proc(t: ^testing.T) {
	alloc := context.allocator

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
			if lang == .TSX {
				return strings.trim_space(src), true
			}
			if lang == .JS || lang == .TS {
				start_tpl := strings.index(src, "`first")
				end_tpl := strings.index(src, "`;")
				start_cm := strings.index(src, "/* m1")
				end_cm := strings.index(src, "*/")
				if start_tpl < 0 || end_tpl < 0 || start_cm < 0 || end_cm < 0 {
					return "", false
				}
				tpl := src[start_tpl:end_tpl + 2]
				cm := src[start_cm:end_cm + 2]
				parts := [4]string{"const s = ", tpl, "\n", cm}
				total := 0
				for p in parts { total += len(p) }
				buf, err := arena.alloc_slice(a, u8, total)
				if err != nil { return "", false }
				pos := 0
				for p in parts { copy(buf[pos:], p); pos += len(p) }
				return string(buf), true
			}
			if lang == .CSS {
				start_cm := strings.index(src, "/* s1")
				end_cm := strings.index(src, "*/")
				if start_cm < 0 || end_cm < 0 {
					return "", false
				}
				cm := src[start_cm:end_cm + 2]
				parts := [3]string{"main {\n  ", cm, "\n  color: red;\n}\n"}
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

	src := "---\nconst tpl = `a\nb`;\n---\n<main>\n  <script>\nconst s = `first\nsecond`;\n/* m1\n   m2 */\n  </script>\n  <style>\nmain {\n  /* s1\n     s2 */\n  color: red;\n}\n  </style>\n</main>\n"
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "`first\nsecond`;"), "Astro embedded script template literal must not gain indent spaces")
	testing.expect(t, strings.contains(out, "/* m1\n   m2 */"), "Astro embedded script block comment must not drift")
	testing.expect(t, strings.contains(out, "/* s1\n     s2 */"), "Astro embedded style block comment must not drift")
}

@(test)
test_redteam_astro_embedded_js_regex_after_ctrl_paren_no_desync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #2]: JS regex immediately after `)` in `if`/`while` inside Astro `<script>`
	// must NOT corrupt subsequent multi-line template strings or drift indentation.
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
			if lang != .JS && lang != .TS {
				return "", false
			}
			start_tpl := strings.index(src, "`first")
			end_tpl := strings.index(src, "`;")
			if start_tpl < 0 || end_tpl < 0 {
				return "", false
			}
			tpl := src[start_tpl:end_tpl + 2]
			prefix := "if (ok) /`/.test(x);\nconst s = "
			suffix := "\nif (ok) /`/.test(y);\nconst z = 1;\n"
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

	src := "<main>\n  <script>\nif (ok) /`/.test(x);\nconst s = `first\nsecond`;\nif (ok) /`/.test(y);\nconst z = 1;\n  </script>\n</main>\n"
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "    if (ok) /`/.test(x);\n"), "if-header regex line must be indented")
	testing.expect(t, strings.contains(out, "    const s = `first\nsecond`;\n"), "Astro <script> multiline template must stay exact")
	testing.expect(t, strings.contains(out, "    if (ok) /`/.test(y);\n"), "second if-header regex line must be indented")
	testing.expect(t, strings.contains(out, "    const z = 1;\n"), "code after template must stay properly indented")
}

@(test)
test_redteam_astro_lint_disable_directives_preserve_line_breaks :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [E2E-2]: Both `{/* mimir-lint-disable-next-line ... */}` JSX comment expressions
	// AND `<!-- mimir-lint-disable-next-line ... -->` HTML comments (plus `disable-line`)
	// MUST preserve line boundaries without collapsing or over-suppressing subsequent siblings.
	src_jsx_comment := `<div>
  {/* mimir-lint-disable-next-line astro/no-set-html-directive */}
  <Fragment set:html={raw} />
  <img src="/b.png" />
</div>
`
	src_html_comment := `<div>
  <!-- mimir-lint-disable-next-line html/require-img-alt -->
  <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src_disable_line := `<div>
  <img src="/0.png" />
  <Fragment set:html={raw} /> {/* mimir-lint-disable-line astro/no-set-html-directive */}
  <img src="/2.png" />
</div>
`

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		out1 := _rt_expect_valid_idempotent(t, src_jsx_comment, opts, {}, alloc)
		defer delete(out1, alloc)
		testing.expect(t, strings.contains(out1, "{/* mimir-lint-disable-next-line astro/no-set-html-directive */}\n  <Fragment set:html={raw} />\n  <img src=\"/b.png\" />\n"),
			"Astro {/* disable-next-line */} must not collapse or over-suppress")

		out2 := _rt_expect_valid_idempotent(t, src_html_comment, opts, {}, alloc)
		defer delete(out2, alloc)
		testing.expect(t, strings.contains(out2, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"Astro <!-- disable-next-line --> must not collapse or over-suppress")

		out3 := _rt_expect_valid_idempotent(t, src_disable_line, opts, {}, alloc)
		defer delete(out3, alloc)
		testing.expect(t, strings.contains(out3, "<img src=\"/0.png\" />\n  <Fragment set:html={raw} /> {/* mimir-lint-disable-line astro/no-set-html-directive */}\n  <img src=\"/2.png\" />\n"),
			"Astro disable-line must keep line boundaries intact")
	}

	// Regression [BLOCKER 2 & 3]: multi-token long `.Disable_Line` row (>80 cols),
	// trailing comment on same line as `disable-next-line`, leading `disable-line`,
	// inline `<p>`, and consecutive `<Fragment set:html={...} />` siblings.
	src_long_dl := `<div>
  {/* mimir-lint-disable-line html/require-img-alt */} hello <img src="/very/long/path/to/some/image/that/exceeds/eighty/columns.png" />
  <img src="/b.png" />
</div>
`
	src_note_nl := `<div>
  {/* mimir-lint-disable-next-line astro/no-set-html-directive */} {/* note */}
  <Fragment set:html={x} />
  <Fragment set:html={y} />
</div>
`
	src_lead_dl := `<div>
  <!-- mimir-lint-disable-line html/require-img-alt --> <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src_p_nl := `<p>text
<!-- mimir-lint-disable-next-line html/require-img-alt -->
<img src="/a.png" />
<img src="/b.png" /></p>
`
	src_two_frags := `<div>
  {/* mimir-lint-disable-next-line astro/no-set-html-directive */}
  <Fragment set:html={x} />
  <Fragment set:html={y} />
</div>
`

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		o_long := _rt_expect_valid_idempotent(t, src_long_dl, opts, {}, alloc)
		defer delete(o_long, alloc)
		testing.expect(t, strings.contains(o_long, "{/* mimir-lint-disable-line html/require-img-alt */} hello <img"),
			"Astro long multi-token disable-line row must keep <img starting on the same line as directive")
		testing.expect(t, strings.contains(o_long, "/>\n  <img src=\"/b.png\" />\n"),
			"Astro next-line sibling after long disable-line must stay separate")

		o_note := _rt_expect_valid_idempotent(t, src_note_nl, opts, {}, alloc)
		defer delete(o_note, alloc)
		testing.expect(t, strings.contains(o_note, "{/* mimir-lint-disable-next-line astro/no-set-html-directive */} {/* note */}\n  <Fragment set:html={x} />\n  <Fragment set:html={y} />\n"),
			"Astro trailing comment on disable-next-line row must not steal target")

		o_lead := _rt_expect_valid_idempotent(t, src_lead_dl, opts, {}, alloc)
		defer delete(o_lead, alloc)
		testing.expect(t, strings.contains(o_lead, "<!-- mimir-lint-disable-line html/require-img-alt --> <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"Astro leading disable-line must stay glued to its target")

		o_p := _rt_expect_valid_idempotent(t, src_p_nl, opts, {}, alloc)
		defer delete(o_p, alloc)
		testing.expect(t, strings.contains(o_p, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />"),
			"Astro inline <p> disable-next-line must preserve all line breaks")

		o_frags := _rt_expect_valid_idempotent(t, src_two_frags, opts, {}, alloc)
		defer delete(o_frags, alloc)
		testing.expect(t, strings.contains(o_frags, "{/* mimir-lint-disable-next-line astro/no-set-html-directive */}\n  <Fragment set:html={x} />\n  <Fragment set:html={y} />\n"),
			"Astro consecutive <Fragment> siblings must stay on separate lines")
	}
}
