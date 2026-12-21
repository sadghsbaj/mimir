#+vet explicit-allocators
package fmt_css

import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import ir "mimir_fmt:ir"

@(private = "file")
_rt_css_check :: proc(
	t: ^testing.T,
	src: string,
	label: string,
	dialects: css_syntax.Css_Dialect_Flags = DEFAULT_CSS_DIALECTS,
	loc := #caller_location,
) -> string {
	alloc := context.allocator
	configs := [3]ir.Format_Options{
		ir.DEFAULT_FORMAT_OPTIONS,
		{
			line_width      = 40,
			indent_width    = 2,
			indent_style    = .Space,
			quotes          = .Single,
			semicolons      = .Always,
			trailing_commas = .All,
		},
		{
			line_width      = 80,
			indent_width    = 4,
			indent_style    = .Tab,
			quotes          = .Double,
			semicolons      = .Always,
			trailing_commas = .All,
		},
	}

	default_out: string
	for cfg, ci in configs {
		res1 := format_css_with_dialects(src, cfg, dialects, nil, nil, sp.SOURCE_ID_NONE, alloc)
		if !res1.ok || res1.comments_in != res1.comments_out {
			log.errorf("[%s cfg=%d] format1 failed ok=%v skipped=%v cin=%d cout=%d", label, ci, res1.ok, res1.skipped_syntax_error, res1.comments_in, res1.comments_out)
			testing.expect(t, false, "format_css ok + comment preservation", loc = loc)
			if len(res1.output) > 0 {
				delete(res1.output, alloc)
			}
			continue
		}

		// Re-parse formatted output and verify 0 errors, no bogus nodes, identical comment count.
		a: arena.Arena
		_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte, commit_size = 64 * mem.Kilobyte})
		sf, _ := source.from_string(sp.SOURCE_ID_NONE, "<css>", res1.output, {})
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		pres := css_parser.parse(&a, &sf, &bag, css_parser.Css_Parse_Options{
			source_opts     = css_syntax.Css_Source_Options{embedding = .Stylesheet, dialects = dialects},
			attach_comments = true,
		})
		if pres.oom_hit || pres.has_errors || pres.sheet == nil || css_ast.has_bogus_nodes(pres.sheet) {
			log.errorf("[%s cfg=%d] reparse failed on:\n%s", label, ci, res1.output)
			testing.expect(t, false, "CSS reparse must produce 0 errors", loc = loc)
		} else if u32(len(pres.sheet.comments)) != res1.comments_in {
			log.errorf("[%s cfg=%d] comment drift: expected=%d got=%d\n%s", label, ci, res1.comments_in, len(pres.sheet.comments), res1.output)
			testing.expect(t, false, "CSS comment count must match on reparse", loc = loc)
		}
		arena.destroy(&a)

		// Strict idempotency: fmt(fmt(src)) == fmt(src).
		res2 := format_css_with_dialects(res1.output, cfg, dialects, nil, nil, sp.SOURCE_ID_NONE, alloc)
		defer if len(res2.output) > 0 {
			delete(res2.output, alloc)
		}
		if !res2.ok || res2.output != res1.output {
			log.errorf("[%s cfg=%d] non-idempotent!\n--- PASS 1 ---\n%s\n--- PASS 2 ---\n%s", label, ci, res1.output, res2.output)
			testing.expect(t, false, "CSS strict idempotency", loc = loc)
		}

		if ci == 0 {
			default_out = res1.output
		} else {
			delete(res1.output, alloc)
		}
	}
	return default_out
}

@(test)
test_redteam_custom_props_var_and_calc :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Custom properties including space-toggle, empty, CRLF brace block, calc, and !important.
	{
		src := ":root {\r\n  --empty: ;\r\n  --tight:;\r\n  --ws:   a   b;\r\n  --fn: calc(1 + 2);\r\n  --brace: {\r\n    a: 1\r\n  };\r\n  --imp: 1 !important;\r\n}\r\n"
		out := _rt_css_check(t, src, "custom_props_crlf")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "--empty: ;"), "preserve space-toggle --empty: ;")
		testing.expect(t, strings.contains(out, "--tight:;"), "preserve tight --tight:;")
		testing.expect(t, strings.contains(out, "--fn: calc(1 + 2);"), "preserve --fn: calc(1 + 2);")
		testing.expect(t, strings.contains(out, "--brace: { a: 1 };"), "preserve trailing space before } on CRLF custom prop")
	}

	// Regression: `var(--x, )` space-toggle fallback MUST remain distinct from `var(--y,)` empty fallback!
	{
		src := ".a {\n  color: var(--x, );\n  border: var(--y,);\n  background: var(--z,   );\n}\n"
		out := _rt_css_check(t, src, "var_space_fallback")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "color: var(--x, );"), "preserve var(--x, ) space fallback")
		testing.expect(t, strings.contains(out, "border: var(--y,);"), "preserve var(--y,) empty fallback")
		testing.expect(t, strings.contains(out, "background: var(--z, );"), "normalize var(--z,   ) to single space fallback")
	}

	// Math functions: calc with +/- unary negative, nested parens, and tight mul/div.
	{
		src := ".a {\n  width: calc(100% - 2rem);\n  height: calc(100% + -1rem);\n  margin: calc(100% - -1rem);\n  padding: calc((100% - 2rem) / 2);\n  top: calc(100%*2/3);\n  left: min(100%, 500px - 2rem);\n}\n"
		out := _rt_css_check(t, src, "calc_math_ops")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "calc(100% - 2rem)"), "calc subtraction")
		testing.expect(t, strings.contains(out, "calc(100% + -1rem)"), "calc add unary negative")
		testing.expect(t, strings.contains(out, "calc(100% - -1rem)"), "calc sub unary negative")
		testing.expect(t, strings.contains(out, "calc(100% * 2 / 3)"), "calc mul/div spacing")
	}
}

@(test)
test_redteam_comments_selectors_and_at_rules :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Compound vs descendant comment preservation.
	{
		src := ".a/*c*/.b { color: red; }\n.a /*c*/ .b { color: blue; }\n"
		out := _rt_css_check(t, src, "compound_vs_descendant_comment")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, ".a/*c*/.b {"), "compound comment stays glued")
		testing.expect(t, strings.contains(out, ".a /*c*/ .b {"), "descendant comment keeps spaces")
	}

	// Regression: line comment inside `:nth-child(2n + 1 // c\n)` under `.Allow_Line_Comments`
	// must NOT comment out closing `)`!
	{
		pcss := DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments}
		src := "li:nth-child(2n + 1 // c\n) { color: red; }\n"
		out := _rt_css_check(t, src, "nth_child_line_comment", pcss)
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "// c\n)"), "line comment before ) keeps newline")
	}

	// Regression: comment placement fidelity in `@scope`, `@import layer(...)`, `[attr = val i]`, `if()`, `attr()`.
	{
		src := "@import \"a.css\" layer(/*c*/ base) supports(display: grid);\n@scope /*c1*/ (.card /*c2*/) /*c3*/ to /*c4*/ (.footer /*c5*/) {\n  a[href /*c6*/ = /*c7*/ \"foo\" /*c8*/ i] {\n    padding: if(/*c9*/ media(width >= 600px) /*c10*/: /*c11*/ 2rem; else: 1rem);\n    width: attr(data-w /*c12*/ type(<length>) /*c13*/, /*c14*/ 1rem);\n  }\n}\n"
		out := _rt_css_check(t, src, "comment_placement_fidelity")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "layer(/*c*/ base)"), "comment stays inside layer()")
		testing.expect(t, strings.contains(out, "(.card /*c2*/) /*c3*/ to /*c4*/ (.footer /*c5*/)"), "comments stay around @scope to")
		testing.expect(t, strings.contains(out, "a[href /*c6*/ =/*c7*/\"foo\" /*c8*/ i]"), "comments stay in attr selector slots")
		testing.expect(t, strings.contains(out, "/*c10*/: /*c11*/ 2rem"), "comments stay around if() colon")
		testing.expect(t, strings.contains(out, "/*c12*/ type(<length>) /*c13*/, /*c14*/ 1rem"), "comments stay around attr() type and comma")
	}

	// CSS Nesting, @layer, @container, @supports, @keyframes, @property, Tailwind v4.
	{
		src := "@layer a, b;\n@import \"tailwindcss\";\n@theme { --color-brand: #3b82f6; }\n@utility tab-* { tab-size: --value(integer); }\n@custom-variant dark (&:where(.dark, .dark *));\n@property --angle { syntax: \"<angle>\"; inherits: false; initial-value: 0deg; }\n@keyframes spin { 0%, 50% { opacity: 0; } 100% { opacity: 1; } }\n@keyframes fade { from { opacity: 0; } to { opacity: 1; } }\n@container card (min-width: 400px) and (max-width: 800px) {\n  .card {\n    & { color: red; }\n    &:hover { color: blue; }\n    & > .child { @apply px-4 hover:bg-[#1da1f2] w-[calc(100%-2rem)] text-sm/6 !font-bold; }\n    @media (min-width: 768px) { color: green; }\n  }\n}\n@supports (display: grid) and (not (display: subgrid)) {\n  .grid { display: grid; }\n}\n"
		out := _rt_css_check(t, src, "modern_css_and_tailwind_v4")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "@layer a, b;"), "@layer statement")
		testing.expect(t, strings.contains(out, "@apply px-4 hover:bg-[#1da1f2] w-[calc(100%-2rem)] text-sm/6 !font-bold;"), "Tailwind @apply arbitrary values intact")
	}
}

@(test)
test_redteam_strings_urls_encodings_and_depth :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Strings with escapes, url() quoted & unquoted, BOM, CRLF, astral Unicode, empty & comment-only.
	{
		out_empty := _rt_css_check(t, "", "css_empty")
		defer delete(out_empty, alloc)
		testing.expect_value(t, out_empty, "")

		out_comments := _rt_css_check(t, "/* c1 */\r\n\r\n/* c2 */\r\n", "css_comment_only")
		defer delete(out_comments, alloc)
		testing.expect_value(t, out_comments, "/* c1 */\n\n/* c2 */\n")

		src := "\xef\xbb\xbf.🚀 {\r\n  content: \"日本語🎉 \\\"quoted\\\"\";\r\n  font-family: 'it\\'s \"fine\"';\r\n  background: url(https://example.com/a.png);\r\n  mask: url(\"https://example.com/b.png\");\r\n  cursor: url('https://example.com/c.png'), auto;\r\n}\r\n"
		out := _rt_css_check(t, src, "css_bom_crlf_strings_urls_unicode")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, ".🚀 {"), "astral unicode selector")
		testing.expect(t, strings.contains(out, "url(https://example.com/a.png)"), "unquoted url")
		testing.expect(t, strings.contains(out, "url(\"https://example.com/b.png\")"), "quoted url")
	}

	// Deep nesting (100+ levels).
	{
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 105 {
			strings.write_string(&sb, ".n { ")
		}
		strings.write_string(&sb, "color: red;")
		for _ in 0 ..< 105 {
			strings.write_string(&sb, " }")
		}
		strings.write_string(&sb, "\n")
		out := _rt_css_check(t, strings.to_string(sb), "css_deep_nesting_105")
		defer delete(out, alloc)
		testing.expect(t, strings.contains(out, "color: red;"), "deep CSS nesting formatted")
	}
}

@(test)
test_redteam_css_keyframe_named_range_inline_comments :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #5]: comments directly abutting or spaced before the percentage in
	// `@keyframes` named range selectors (`entry /* c */0%`, `entry /* c */ 0%`) must never
	// bleed `*/` into the percentage slice or lose/move comments.
	src := `@keyframes fade {
  entry /* c */0% {
    opacity: 0;
  }
  entry /* c2 */ 25.5% {
    opacity: 0.25;
  }
  exit /* a */ /* b */100% {
    opacity: 1;
  }
  entry-crossing /* neg */-10% {
    opacity: 0.5;
  }
  contain /* sci */5e1% {
    opacity: 0.75;
  }
}
`
	out := _rt_css_check(t, src, "keyframe_named_range_inline_comments")
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "entry /* c */ 0% {"), "adjacent comment before 0% preserved cleanly")
	testing.expect(t, strings.contains(out, "entry /* c2 */ 25.5% {"), "spaced comment before 25.5% preserved cleanly")
	testing.expect(t, strings.contains(out, "exit /* a */ /* b */ 100% {"), "multiple comments before 100% preserved cleanly")
	testing.expect(t, strings.contains(out, "entry-crossing /* neg */ -10% {"), "hyphenated range name + negative pct preserved")
	testing.expect(t, strings.contains(out, "contain /* sci */ 5e1% {"), "scientific-notation pct preserved")
	testing.expect(t, !strings.contains(out, "*/0%"), "comment closing delimiter must never bleed into percentage")
}
