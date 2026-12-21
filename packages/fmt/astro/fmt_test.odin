#+vet explicit-allocators
package fmt_astro

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import astro "../../astro"

// =============================================================================
// Test Fixtures
// =============================================================================

@(private = "file")
FIXTURE_FULL_PAGE :: `---
import Layout from "../layouts/Layout.astro";
import Card from "../components/Card.astro";

interface Props {
  title: string;
  items: string[];
  active?: boolean;
}

const { title, items, active = false } = Astro.props;
const props = { variant: "featured", elevated: true };
const name = "Mimir";
---
<!doctype html>
<!-- Page root comment -->
<Layout title={title} lang='en'>
<Fragment slot="head">
<meta charset='utf-8' />
<title>{ title } - Docs</title>
</Fragment>

<main class="container">
<section class="hero">
<h1>{title}</h1>
<p>Read <a href="https://example.com/very/long/documentation/path/that/must/wrap/cleanly">{title}</a>.</p>
<p>Adjacent: <span>{name}</span><span>{title}</span> and spaced <span>{name}</span> <span>{title}</span>.</p>
</section>

<section class="cards">
<Card client:visible {...props} {name} class:list={["card", { active }]} transition:name="hero-card" transition:animate={fade} data-greeting=` + "`Hello ${name}`" + ` data-expr={` + "`Hi ${title}`" + `} />
<Card client:load client:media="(max-width: 50em)" set:html={rawHtml} set:text={plainText} />
</section>

<>
<h2>Items</h2>
<ul>
{items.map((item) => <li>{item}</li>)}
</ul>
</>

<div is:raw>{notAnExpression}  exact
    indentation preserved</div>

<pre class="code">  hello world
    preserved indent
    <!-- comment inside pre -->
</pre>

<textarea name="notes">  keep
    exact {name}  </textarea>

<slot name="footer">
<p>Default footer</p>
</slot>
</main>

<script>
const ready: boolean = true;
console.log(ready);
</script>
<script is:inline define:vars={{ title }}>
console.log(title);
</script>
<script type="application/json">
{"version": 1, "name": "astro-app"}
</script>
<style is:global>
body { margin: 0; color: #111; }
</style>
<style lang="scss">
$accent: #ff5d01;
.hero { h1 { color: $accent; } }
</style>
</Layout>`

@(private = "file")
FIXTURE_IGNORE_AND_COMMENTS :: `<!-- top comment before frontmatter -->
---
const x = 1;
---
<!-- after frontmatter -->
<div class="wrapper">
<!-- mimir-fmt-ignore -->
<div   b='2'   a = "1" ><Card  client:load   {...props}  ><!-- nested inside ignored --></Card></div>
<p>Hello <!-- inline comment --> world and foo<!-- glued -->bar.</p>
<p>{<!-- comment inside expr -->}</p>
<ul>{items.map((x) => <li><!-- map comment -->{x}</li>)}</ul>
<!-- trailing comment -->
</div>`

@(private = "file")
FIXTURE_TAG_COMMENTS_AND_DIRECTIVES :: `---
const id = "card-1";
---
<Card
  // primary client directive
  client:idle
  /* spread props */
  {...rest}
  { id }
  server:defer
  transition:persist
  class:list={[ "a", "b" ]}
  data-tpl=` + "`prefix-${id}`" + `
  unquoted=hello
>
  <slot />
</Card>`

@(private = "file")
FIXTURE_EMPTY_FM_AND_FRAGMENTS :: `---
---
<><span>{a}</span><span>{b}</span></>
<MyComp is:raw>{rawExpr}  keep</MyComp>
<script is:raw>const x = {notFormatted};</script>
<script type="text/plain">plain text payload</script>`

// =============================================================================
// Helpers & Mock Embedded Hook
// =============================================================================

@(private = "file")
Mock_Call :: struct {
	lang:       ir.Embedded_Lang,
	line_width: u16,
	raw_len:    int,
}

@(private = "file")
Mock_Hook_State :: struct {
	calls:      [dynamic]Mock_Call,
	fail_all:   bool,
	fail_lang:  Maybe(ir.Embedded_Lang),
}

@(private = "file")
mock_embedded_proc :: proc(
	user_data: rawptr,
	lang: ir.Embedded_Lang,
	src: string,
	opts: ir.Format_Options,
	a: ^arena.Arena,
) -> (
	formatted: string,
	ok: bool,
) {
	st := (^Mock_Hook_State)(user_data)
	if st != nil {
		_ = append(&st.calls, Mock_Call{
			lang       = lang,
			line_width = opts.line_width,
			raw_len    = len(src),
		})
		if st.fail_all {
			return "", false
		}
		if fl, has_fl := st.fail_lang.?; has_fl && fl == lang {
			return "", false
		}
	}

	// Deterministic, idempotent mock normalization: strip outer blank lines and normalize
	// each line by trimming leading/trailing spaces, keeping single-line bodies clean.
	trimmed := strings.trim_space(src)
	if len(trimmed) == 0 {
		return "", true
	}

	sb: strings.Builder
	strings.builder_init(&sb, arena.allocator(a))

	#partial switch lang {
	case .TSX:
		// Preserve frontmatter indentation verbatim, normalizing only trailing line whitespace & EOF.
		rem := trimmed
		first := true
		for len(rem) > 0 {
			nl := strings.index_byte(rem, '\n')
			line: string
			if nl >= 0 {
				line = rem[:nl]
				rem = rem[nl + 1:]
			} else {
				line = rem
				rem = ""
			}
			line_t := strings.trim_right(line, " \t\r")
			if !first {
				strings.write_byte(&sb, '\n')
			}
			first = false
			strings.write_string(&sb, line_t)
		}
		strings.write_byte(&sb, '\n')

	case .TS, .JS:
		// Normalize per-line indentation deterministically while preserving valid TS/JS syntax.
		rem := trimmed
		first := true
		for len(rem) > 0 {
			nl := strings.index_byte(rem, '\n')
			line: string
			if nl >= 0 {
				line = rem[:nl]
				rem = rem[nl + 1:]
			} else {
				line = rem
				rem = ""
			}
			line_t := strings.trim_right(line, " \t\r")
			if !first {
				strings.write_byte(&sb, '\n')
			}
			first = false
			// Dedent common 2-space indent if lines came from indented <script>.
			if len(line_t) > 0 {
				strings.write_string(&sb, strings.trim_left(line_t, " \t"))
			}
		}
		strings.write_byte(&sb, '\n')

	case .CSS:
		rem := trimmed
		first := true
		for len(rem) > 0 {
			nl := strings.index_byte(rem, '\n')
			line: string
			if nl >= 0 {
				line = rem[:nl]
				rem = rem[nl + 1:]
			} else {
				line = rem
				rem = ""
			}
			line_t := strings.trim_space(line)
			if !first {
				strings.write_byte(&sb, '\n')
			}
			first = false
			strings.write_string(&sb, line_t)
		}
		strings.write_byte(&sb, '\n')

	case .JSON:
		strings.write_string(&sb, trimmed)
		strings.write_byte(&sb, '\n')

	case:
		return "", false
	}

	return strings.to_string(sb), true
}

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
expect_reparse_clean :: proc(t: ^testing.T, a: ^arena.Arena, formatted: string) -> ^astro.Document {
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)

	a_ptr := (^arena.Arena)(rawptr(a))
	res := astro.parse_string(a_ptr, formatted, &bag, astro.ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, !res.has_errors && !res.oom_hit && res.doc != nil)
	testing.expect_value(t, len(bag.items), 0)
	return res.doc
}

@(private = "file")
collect_astro_signature :: proc(doc: ^astro.Document, sb: ^strings.Builder) {
	if doc == nil {
		return
	}
	if doc.frontmatter != nil {
		strings.write_string(sb, "FM(")
		strings.write_string(sb, strings.trim_space(doc.frontmatter.raw))
		strings.write_string(sb, ");")
	}
	collect_nodes_signature(doc.children, sb)
}

@(private = "file")
collect_attrs_signature :: proc(attrs: []astro.Attr_Item, sb: ^strings.Builder) {
	for item in attrs {
		switch it in item {
		case ^astro.Attribute:
			if it != nil {
				strings.write_string(sb, ",A:")
				strings.write_string(sb, it.name)
				if it.value_kind != .Boolean {
					strings.write_byte(sb, '=')
					strings.write_string(sb, strings.trim_space(it.raw_value))
				}
			}
		case ^astro.Directive:
			if it != nil {
				strings.write_string(sb, ",D:")
				strings.write_string(sb, it.full_name)
				if it.value_kind != .Boolean {
					strings.write_byte(sb, '=')
					strings.write_string(sb, strings.trim_space(it.raw_value))
				}
			}
		case ^astro.Spread_Attribute:
			if it != nil {
				strings.write_string(sb, ",SP")
			}
		case ^astro.Shorthand_Attribute:
			if it != nil {
				strings.write_string(sb, ",SH:")
				strings.write_string(sb, it.name)
			}
		case ^astro.Tag_Comment:
			if it != nil {
				strings.write_string(sb, ",TC:")
				strings.write_string(sb, it.raw)
			}
		}
	}
}

@(private = "file")
collect_nodes_signature :: proc(nodes: []astro.Node, sb: ^strings.Builder) {
	for child in nodes {
		#partial switch n in child {
		case ^astro.Doctype:
			if n != nil {
				strings.write_string(sb, "DT(")
				strings.write_string(sb, strings.to_lower(n.name, context.temp_allocator))
				strings.write_string(sb, ");")
			}
		case ^astro.Comment:
			if n != nil {
				strings.write_string(sb, "C(")
				strings.write_string(sb, n.raw)
				strings.write_string(sb, ");")
			}
		case ^astro.Element:
			if n != nil {
				strings.write_string(sb, "E(")
				strings.write_string(sb, n.name_lower if n.ns == .HTML else n.name)
				collect_attrs_signature(n.attrs, sb)
				strings.write_string(sb, ")[")
				collect_nodes_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^astro.Component:
			if n != nil {
				strings.write_string(sb, "COMP(")
				strings.write_string(sb, n.name)
				collect_attrs_signature(n.attrs, sb)
				strings.write_string(sb, ")[")
				collect_nodes_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^astro.Fragment:
			if n != nil {
				strings.write_string(sb, "FRAG[")
				collect_nodes_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^astro.Slot:
			if n != nil {
				strings.write_string(sb, "SLOT(")
				collect_attrs_signature(n.attrs, sb)
				strings.write_string(sb, ")[")
				collect_nodes_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^astro.Script_Block:
			if n != nil {
				strings.write_string(sb, "SCRIPT(")
				collect_attrs_signature(n.attrs, sb)
				strings.write_string(sb, ");")
			}
		case ^astro.Style_Block:
			if n != nil {
				strings.write_string(sb, "STYLE(")
				collect_attrs_signature(n.attrs, sb)
				strings.write_string(sb, ");")
			}
		case ^astro.Expression:
			if n != nil {
				strings.write_string(sb, "EXPR(")
				strings.write_string(sb, strings.trim_space(n.raw))
				strings.write_string(sb, ");")
			}
		case ^astro.Text:
			if n != nil {
				t := strings.trim_space(n.raw)
				if len(t) > 0 {
					strings.write_string(sb, "T;")
				}
			}
		}
	}
}

// =============================================================================
// Tests
// =============================================================================

@(test)
test_full_astro_page_and_roundtrip :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	state := Mock_Hook_State{}
	state.calls.allocator = context.allocator
	defer delete(state.calls)

	hook := ir.Embedded_Hook{
		proc_     = mock_embedded_proc,
		user_data = &state,
	}

	res := format_astro(FIXTURE_FULL_PAGE, ir.DEFAULT_FORMAT_OPTIONS, hook, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res.ok)
	testing.expect(t, !res.skipped_syntax_error)
	testing.expect_value(t, res.comments_in, u32(2))
	testing.expect_value(t, res.comments_out, u32(2))

	// Frontmatter fence formatting + blank line separation before template.
	testing.expect(t, strings.has_prefix(res.output, "---\n"))
	testing.expect(t, strings.contains(res.output, "---\n\n<!DOCTYPE html>\n"))

	// Directives, shorthand, spread, template-literal attribute, fragments, expressions.
	testing.expect(t, strings.contains(res.output, "client:visible"))
	testing.expect(t, strings.contains(res.output, "{...props}"))
	testing.expect(t, strings.contains(res.output, "{name}"))
	testing.expect(t, strings.contains(res.output, `class:list={["card", { active }]}`))
	testing.expect(t, strings.contains(res.output, `transition:name="hero-card"`))
	testing.expect(t, strings.contains(res.output, "transition:animate={fade}"))
	testing.expect(t, strings.contains(res.output, "data-greeting=`Hello ${name}`"))
	testing.expect(t, strings.contains(res.output, "data-expr={`Hi ${title}`}"))
	testing.expect(t, strings.contains(res.output, "set:html={rawHtml}"))
	testing.expect(t, strings.contains(res.output, "set:text={plainText}"))
	testing.expect(t, strings.contains(res.output, "{items.map((item) => <li>{item}</li>)}"))
	testing.expect(t, strings.contains(res.output, "<>\n"))
	testing.expect(t, strings.contains(res.output, "</>\n"))

	// Verbatim preservation of `is:raw`, `<pre>`, `<textarea>`, and `<style lang="scss">`.
	testing.expect(t, strings.contains(res.output, "<div is:raw>{notAnExpression}  exact\n    indentation preserved</div>"))
	testing.expect(t, strings.contains(res.output, "  hello world\n    preserved indent\n    <!-- comment inside pre -->\n</pre>"))
	testing.expect(t, strings.contains(res.output, "<textarea name=\"notes\">  keep\n    exact {name}  </textarea>"))
	testing.expect(t, strings.contains(res.output, "$accent: #ff5d01;\n.hero { h1 { color: $accent; } }"))

	// Re-parse formatted output cleanly & compare AST structural signature.
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	orig_doc := expect_reparse_clean(t, &parse_a, FIXTURE_FULL_PAGE)
	fmt_doc := expect_reparse_clean(t, &parse_a, res.output)

	sb_orig, sb_fmt: strings.Builder
	strings.builder_init(&sb_orig, context.allocator)
	defer strings.builder_destroy(&sb_orig)
	strings.builder_init(&sb_fmt, context.allocator)
	defer strings.builder_destroy(&sb_fmt)

	collect_astro_signature(orig_doc, &sb_orig)
	collect_astro_signature(fmt_doc, &sb_fmt)
	testing.expect_value(t, strings.to_string(sb_fmt), strings.to_string(sb_orig))

	// Strict idempotency.
	res2 := format_astro(res.output, ir.DEFAULT_FORMAT_OPTIONS, hook, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res2.ok)
	testing.expect(t, !res2.changed)
	testing.expect_value(t, res2.output, res.output)
}

@(test)
test_inline_whitespace_and_bracket_hugging :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Long anchor URL followed by period: NEVER introduce a space before `.`!
	src_link := `<p>Read <a href="https://example.com/very/long/documentation/path/that/exceeds/width">{title}</a>.</p>`
	opts40 := ir.DEFAULT_FORMAT_OPTIONS
	opts40.line_width = 40

	res_link := format_astro(src_link, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_link.ok)
	testing.expect(t, !strings.contains(res_link.output, "</a> ."))
	testing.expect(t, !strings.contains(res_link.output, "</a>\n"))
	testing.expect(t, strings.contains(res_link.output, ">."))
	testing.expect(t, strings.contains(res_link.output, ">{title}</a"))

	res_link2 := format_astro(res_link.output, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_link2.ok)
	testing.expect_value(t, res_link2.output, res_link.output)

	// 2. Adjacent inline spans with expressions MUST remain adjacent (zero space inserted).
	src_adj := `<p><span>{a}</span><span>{b}</span></p>`
	res_adj := format_astro(src_adj, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_adj.ok)
	testing.expect_value(t, res_adj.output, "<p><span>{a}</span><span>{b}</span></p>\n")

	// 3. Inline component before punctuation MUST NOT introduce space before `!`.
	src_comp := `<p>Hello <Badge variant="primary" size="large" emphasis="strong">New</Badge>!</p>`
	res_comp := format_astro(src_comp, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_comp.ok)
	testing.expect(t, !strings.contains(res_comp.output, "</Badge> !"))
	testing.expect(t, strings.contains(res_comp.output, ">!"))

	res_comp2 := format_astro(res_comp.output, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_comp2.ok)
	testing.expect_value(t, res_comp2.output, res_comp.output)

	// 4. `<pre>`, `<textarea>`, and `is:raw` verbatim preservation.
	src_raw := `<div is:raw>  {notExpr}
    keep  </div>
<pre>  a
    b</pre>
<textarea>  c
    d</textarea>`
	res_raw := format_astro(src_raw, opts40, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_raw.ok)
	testing.expect(t, strings.contains(res_raw.output, "<div is:raw>  {notExpr}\n    keep  </div>"))
	testing.expect(t, strings.contains(res_raw.output, "<pre>  a\n    b</pre>"))
	testing.expect(t, strings.contains(res_raw.output, "<textarea>  c\n    d</textarea>"))
}

@(test)
test_embedded_hook_dispatch_and_fallbacks :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	src := `---
const x: number = 1;
---
<Layout>
  <script>
const a: string = "hi";
  </script>
  <script is:inline>
const b = 2;
  </script>
  <script type="application/json">
{"ok": true}
  </script>
  <script type="text/plain">
raw script text
  </script>
  <script is:raw>
const raw = 1;
  </script>
  <style>
.a { color: red; }
  </style>
  <style lang="css">
.b { color: blue; }
  </style>
  <style lang="scss">
$x: 1; .c { color: $x; }
  </style>
  <style lang="less">
@y: 2; .d { color: @y; }
  </style>
</Layout>`

	state := Mock_Hook_State{}
	state.calls.allocator = context.allocator
	defer delete(state.calls)

	hook := ir.Embedded_Hook{
		proc_     = mock_embedded_proc,
		user_data = &state,
	}

	res := format_astro(src, ir.DEFAULT_FORMAT_OPTIONS, hook, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res.ok)

	// Expected delegations in exact order:
	// 1. Frontmatter -> .TSX
	// 2. <script> -> .TS
	// 3. <script is:inline> -> .JS
	// 4. <script type="application/json"> -> .JSON
	//    (<script type="text/plain"> and <script is:raw> skipped -> verbatim!)
	// 5. <style> -> .CSS
	// 6. <style lang="css"> -> .CSS
	//    (<style lang="scss"> and <style lang="less"> skipped -> verbatim!)
	testing.expect_value(t, len(state.calls), 6)
	if len(state.calls) == 6 {
		testing.expect_value(t, state.calls[0].lang, ir.Embedded_Lang.TSX)
		testing.expect_value(t, state.calls[0].line_width, u16(100))

		testing.expect_value(t, state.calls[1].lang, ir.Embedded_Lang.TS)
		// Indented inside <Layout> (level 1) + script body (+1) = 2 levels * 2 = 4 cols -> 96.
		testing.expect_value(t, state.calls[1].line_width, u16(96))

		testing.expect_value(t, state.calls[2].lang, ir.Embedded_Lang.JS)
		testing.expect_value(t, state.calls[3].lang, ir.Embedded_Lang.JSON)
		testing.expect_value(t, state.calls[4].lang, ir.Embedded_Lang.CSS)
		testing.expect_value(t, state.calls[5].lang, ir.Embedded_Lang.CSS)
	}

	// Formatted `<script>` and `<style>` bodies are indented inside their tags.
	testing.expect(t, strings.contains(res.output, "  <script>\n    const a: string = \"hi\";\n  </script>"))
	testing.expect(t, strings.contains(res.output, "  <style>\n    .a { color: red; }\n  </style>"))
	// Non-CSS `<style lang="scss">` and `<style lang="less">` preserved verbatim.
	testing.expect(t, strings.contains(res.output, "$x: 1; .c { color: $x; }"))
	testing.expect(t, strings.contains(res.output, "@y: 2; .d { color: @y; }"))

	// Fallback when hook is nil -> preserves frontmatter, script, style cleanly & idempotently.
	res_nil := format_astro(src, ir.DEFAULT_FORMAT_OPTIONS, {}, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_nil.ok)
	testing.expect(t, strings.contains(res_nil.output, "const x: number = 1;"))
	testing.expect(t, strings.contains(res_nil.output, "const a: string = \"hi\";"))
	testing.expect(t, strings.contains(res_nil.output, ".a { color: red; }"))

	res_nil2 := format_astro(res_nil.output, ir.DEFAULT_FORMAT_OPTIONS, {}, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_nil2.ok)
	testing.expect_value(t, res_nil2.output, res_nil.output)

	// Fallback when hook returns `!ok` -> preserves cleanly & idempotently.
	fail_state := Mock_Hook_State{fail_all = true}
	fail_state.calls.allocator = context.allocator
	defer delete(fail_state.calls)

	fail_hook := ir.Embedded_Hook{
		proc_     = mock_embedded_proc,
		user_data = &fail_state,
	}
	res_fail := format_astro(src, ir.DEFAULT_FORMAT_OPTIONS, fail_hook, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res_fail.ok)
	testing.expect_value(t, res_fail.output, res_nil.output)
}

@(test)
test_ignore_directive_and_comment_preservation :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	res := format_astro(FIXTURE_IGNORE_AND_COMMENTS, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res.ok)
	// Comments:
	// 1. top comment before frontmatter
	// 2. after frontmatter
	// 3. mimir-fmt-ignore
	// 4. nested inside ignored
	// 5. inline comment
	// 6. glued
	// 7. comment inside expr
	// 8. map comment (inside Host_Expr!)
	// 9. trailing comment
	testing.expect_value(t, res.comments_in, u32(9))
	testing.expect_value(t, res.comments_out, u32(9))

	// Leading comment before frontmatter stays before `---`!
	testing.expect(t, strings.has_prefix(res.output, "<!-- top comment before frontmatter -->\n---\n"))
	// Ignored element preserved byte-for-byte verbatim!
	testing.expect(t, strings.contains(res.output, `<div   b='2'   a = "1" ><Card  client:load   {...props}  ><!-- nested inside ignored --></Card></div>`))
	// Glued inline comment preserved without added spaces!
	testing.expect(t, strings.contains(res.output, "foo<!-- glued -->bar."))
	testing.expect(t, strings.contains(res.output, "{<!-- comment inside expr -->}"))
	testing.expect(t, strings.contains(res.output, "<li><!-- map comment -->{x}</li>"))

	// Re-parse clean & idempotent.
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)
	_ = expect_reparse_clean(t, &parse_a, res.output)

	res2 := format_astro(res.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res2.ok)
	testing.expect_value(t, res2.output, res.output)

	// Direct guard test: comment count mismatch emits `ir.DIAG_F_COMMENT_LOSS`.
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	ok := check_comment_preservation(3, 2, &bag, sp.SOURCE_ID_FIRST)
	testing.expect(t, !ok)
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].code, ir.DIAG_F_COMMENT_LOSS)
	}
}

@(test)
test_tag_comments_and_empty_frontmatter :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	res1 := format_astro(FIXTURE_TAG_COMMENTS_AND_DIRECTIVES, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res1.ok)
	testing.expect(t, strings.contains(res1.output, "// primary client directive\n"))
	testing.expect(t, strings.contains(res1.output, "/* spread props */"))
	testing.expect(t, strings.contains(res1.output, "{id}"))
	testing.expect(t, strings.contains(res1.output, `unquoted="hello"`))

	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)
	_ = expect_reparse_clean(t, &parse_a, res1.output)

	res1_again := format_astro(res1.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res1_again.ok)
	testing.expect_value(t, res1_again.output, res1.output)

	// Empty frontmatter `---\n---` + adjacent fragment + raw script.
	res2 := format_astro(FIXTURE_EMPTY_FM_AND_FRAGMENTS, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res2.ok)
	testing.expect(t, strings.has_prefix(res2.output, "---\n---\n\n"))
	testing.expect(t, strings.contains(res2.output, "<><span>{a}</span><span>{b}</span></>"))
	testing.expect(t, strings.contains(res2.output, "<MyComp is:raw>{rawExpr}  keep</MyComp>"))
	testing.expect(t, strings.contains(res2.output, "<script is:raw>const x = {notFormatted};</script>"))
	_ = expect_reparse_clean(t, &parse_a, res2.output)

	res2_again := format_astro(res2.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, res2_again.ok)
	testing.expect_value(t, res2_again.output, res2.output)
}

@(test)
test_idempotency_and_reparse_matrix :: proc(t: ^testing.T) {
	fixtures := [?]string{
		FIXTURE_FULL_PAGE,
		FIXTURE_IGNORE_AND_COMMENTS,
		FIXTURE_TAG_COMMENTS_AND_DIRECTIVES,
		FIXTURE_EMPTY_FM_AND_FRAGMENTS,
		"",
		"   \n\t  ",
		"---\nconst only = true;\n---\n",
	}
	ws_modes := [?]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}
	indents := [?]ir.Indent_Style{.Space, .Tab}
	widths := [?]u16{40, 100}

	a := make_test_arena(t)
	defer arena.destroy(&a)
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	hook := ir.Embedded_Hook{proc_ = mock_embedded_proc}

	for src in fixtures {
		for wm in ws_modes {
			for ind in indents {
				for lw in widths {
					arena.reset(&a)
					arena.reset(&parse_a)

					opts := ir.DEFAULT_FORMAT_OPTIONS
					opts.html_whitespace = wm
					opts.indent_style = ind
					opts.line_width = lw

					// Without embedded hook.
					r1 := format_astro(src, opts, {}, out_arena = &a, alloc = context.allocator)
					testing.expect(t, r1.ok)
					testing.expect_value(t, r1.comments_in, r1.comments_out)
					if len(r1.output) > 0 {
						_ = expect_reparse_clean(t, &parse_a, r1.output)
					}
					r2 := format_astro(r1.output, opts, {}, out_arena = &a, alloc = context.allocator)
					testing.expect(t, r2.ok)
					testing.expect(t, !r2.changed)
					testing.expect_value(t, r2.output, r1.output)

					// With mock embedded hook.
					m1 := format_astro(src, opts, hook, out_arena = &a, alloc = context.allocator)
					testing.expect(t, m1.ok)
					testing.expect_value(t, m1.comments_in, m1.comments_out)
					if len(m1.output) > 0 {
						_ = expect_reparse_clean(t, &parse_a, m1.output)
					}
					m2 := format_astro(m1.output, opts, hook, out_arena = &a, alloc = context.allocator)
					testing.expect(t, m2.ok)
					testing.expect(t, !m2.changed)
					testing.expect_value(t, m2.output, m1.output)
				}
			}
		}
	}
}

@(test)
test_syntax_error_safety_and_diag_cloning :: proc(t: ^testing.T) {
	bad_inputs := [?]string{
		"---\nconst unclosed = 1;\n<div>hi</div>",
		"<div><span>mismatched</div>",
		"<div><p>unclosed",
		"---\nconst = ;\n---\n<p>bad frontmatter ts</p>",
		"<div class={></div>",
	}

	for bad in bad_inputs {
		bag: diag.Diag_Bag
		bag_err := diag.bag_init(&bag, {}, context.allocator)
		testing.expect_value(t, bag_err, mem.Allocator_Error.None)

		res := format_astro(bad, ir.DEFAULT_FORMAT_OPTIONS, diags = &bag, source_id = sp.SOURCE_ID_FIRST, alloc = context.allocator)
		testing.expect(t, !res.ok)
		testing.expect(t, res.skipped_syntax_error)
		testing.expect_value(t, res.output, "")
		testing.expect(t, len(bag.items) > 0)

		// Verify deep-cloned diagnostics remain readable after scratch arena destruction.
		for d in bag.items {
			testing.expect(t, len(d.tag) > 0 || len(d.hint) > 0)
		}
		diag.bag_destroy(&bag)
	}
}

@(test)
test_heap_alloc_and_zero_implicit_allocator :: proc(t: ^testing.T) {
	// 1. Heap output allocation path (`out_arena = nil`) must free cleanly with 0 leaks.
	res_heap := format_astro(FIXTURE_FULL_PAGE, ir.DEFAULT_FORMAT_OPTIONS, out_arena = nil, alloc = context.allocator)
	testing.expect(t, res_heap.ok)
	testing.expect(t, len(res_heap.output) > 0)
	delete(res_heap.output, context.allocator)

	// 2. Prove zero implicit `context.allocator` use when `out_arena != nil`.
	a := make_test_arena(t)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res_arena := format_astro(FIXTURE_FULL_PAGE, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = runtime.panic_allocator())
	context.allocator = prev_alloc

	testing.expect(t, res_arena.ok)
	testing.expect(t, len(res_arena.output) > 0)
}

@(test)
test_boundary_ws_ui_and_standalone_inline_astro :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	// 1. Collapsed UI `<button>` trims boundary newline whitespace in `.Css`.
	btn_src := `<button class="submit-btn" type="submit" disabled={!canSubmit}>
  Add
</button>`
	r_btn := format_astro(btn_src, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_btn.ok)
	testing.expect_value(t, r_btn.output, "<button class=\"submit-btn\" type=\"submit\" disabled={!canSubmit}>Add</button>\n")
	r_btn2 := format_astro(r_btn.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_btn2.ok && !r_btn2.changed)
	testing.expect_value(t, r_btn2.output, r_btn.output)

	// 2. Standalone inline `<span>` with multiline indentation trims boundary newline whitespace.
	span_src := `<span class="remaining">
  {stats.active} left
</span>`
	r_span := format_astro(span_src, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_span.ok)
	testing.expect_value(t, r_span.output, "<span class=\"remaining\">{stats.active} left</span>\n")
	r_span2 := format_astro(r_span.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_span2.ok && !r_span2.changed)
	testing.expect_value(t, r_span2.output, r_span.output)

	// 3. Running prose preserves inline whitespace boundaries.
	prose_src := "<p>Click <a href=\"/\">\n  here\n</a> now</p>"
	r_prose := format_astro(prose_src, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_prose.ok)
	testing.expect_value(t, r_prose.output, "<p>Click <a href=\"/\"> here </a> now</p>\n")
	r_prose2 := format_astro(r_prose.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_prose2.ok && !r_prose2.changed)

	// 4. Explicit horizontal whitespace in standalone `<span>` stays preserved & idempotent.
	horiz_src := `<span class="twenty-one-char-name"> x </span>`
	for w in u16(38) ..= u16(50) {
		opts_w := ir.DEFAULT_FORMAT_OPTIONS
		opts_w.line_width = w
		rh1 := format_astro(horiz_src, opts_w, out_arena = &a, alloc = context.allocator)
		testing.expect(t, rh1.ok)
		testing.expect(t, strings.contains(rh1.output, "> x <"))
		rh2 := format_astro(rh1.output, opts_w, out_arena = &a, alloc = context.allocator)
		testing.expect(t, rh2.ok && !rh2.changed)
		testing.expect_value(t, rh2.output, rh1.output)
	}

	// 5. `html_whitespace = .Strict` preserves boundary whitespace strictly.
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	r_bs := format_astro(btn_src, opts_strict, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_bs.ok)
	testing.expect_value(t, r_bs.output, "<button class=\"submit-btn\" type=\"submit\" disabled={!canSubmit}> Add </button>\n")
	r_ss := format_astro(span_src, opts_strict, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r_ss.ok)
	testing.expect_value(t, r_ss.output, "<span class=\"remaining\"> {stats.active} left </span>\n")

	_ = expect_reparse_clean(t, &parse_a, r_btn.output)
	_ = expect_reparse_clean(t, &parse_a, r_span.output)
}

@(test)
test_consistent_sibling_blank_lines_and_void_self_closing_astro :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	// 1. Consistent blank lines between Astro components & inline UI siblings, 3+ -> 1.
	src := `<main>
  <TaskForm />

  <FilterBar />



  <span class="meta">
    {count} items
  </span>

  <button class="clear-btn">
    Clear
  </button>
</main>`
	r1 := format_astro(src, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r1.ok)
	expected := `<main>
  <TaskForm />

  <FilterBar />

  <span class="meta">{count} items</span>

  <button class="clear-btn">Clear</button>
</main>
`
	testing.expect_value(t, r1.output, expected)
	r2 := format_astro(r1.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, r2.ok && !r2.changed)
	testing.expect_value(t, r2.output, r1.output)

	// 2. Uniform self-closing void elements (`<input ... />`, `<br />`, `<img ... />`, `<hr />`).
	void_src := `<div>
  <input class="edit-input" type="text">
  <br>
  <hr>
  <img src="/a.png" alt="A">
</div>`
	rv1 := format_astro(void_src, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, rv1.ok)
	testing.expect(t, strings.contains(rv1.output, `<input class="edit-input" type="text" />`))
	testing.expect(t, strings.contains(rv1.output, "<br />"))
	testing.expect(t, strings.contains(rv1.output, "<hr />"))
	testing.expect(t, strings.contains(rv1.output, `<img src="/a.png" alt="A" />`))
	testing.expect(t, !strings.contains(rv1.output, "//>"))
	_ = expect_reparse_clean(t, &parse_a, rv1.output)

	rv2 := format_astro(rv1.output, ir.DEFAULT_FORMAT_OPTIONS, out_arena = &a, alloc = context.allocator)
	testing.expect(t, rv2.ok && !rv2.changed)
	testing.expect_value(t, rv2.output, rv1.output)

	// Multi-line void `<input>` attributes align `/>` cleanly.
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 40
	multi_void := `<input class="edit-input" type="text" placeholder="Enter value" required disabled>`
	rm1 := format_astro(multi_void, narrow, out_arena = &a, alloc = context.allocator)
	testing.expect(t, rm1.ok)
	expected_rm := `<input
  class="edit-input"
  type="text"
  placeholder="Enter value"
  required
  disabled
/>
`
	testing.expect_value(t, rm1.output, expected_rm)
	testing.expect(t, !strings.contains(rm1.output, "//>"))
	_ = expect_reparse_clean(t, &parse_a, rm1.output)

	rm2 := format_astro(rm1.output, narrow, out_arena = &a, alloc = context.allocator)
	testing.expect(t, rm2.ok && !rm2.changed)
	testing.expect_value(t, rm2.output, rm1.output)
}

@(test)
test_sibling_components_stack_vertically_in_blocks_astro :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	parse_a := make_test_arena(t)
	defer arena.destroy(&parse_a)

	expect_fmt := proc(
		t: ^testing.T,
		a: ^arena.Arena,
		parse_a: ^arena.Arena,
		src: string,
		expected: string,
		opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	) {
		arena.reset(a)
		arena.reset(parse_a)
		r1 := format_astro(src, opts, out_arena = a, alloc = context.allocator)
		testing.expect(t, r1.ok)
		testing.expect_value(t, r1.output, expected)
		_ = expect_reparse_clean(t, parse_a, r1.output)

		r2 := format_astro(r1.output, opts, out_arena = a, alloc = context.allocator)
		testing.expect(t, r2.ok && !r2.changed)
		testing.expect_value(t, r2.output, r1.output)
	}

	// 1. Root-level sibling components stay stacked vertically.
	expect_fmt(t, &a, &parse_a, "<Header />\n<Hero />", "<Header />\n<Hero />\n")
	expect_fmt(t, &a, &parse_a, "<Header /> <Hero />", "<Header />\n<Hero />\n")
	expect_fmt(t, &a, &parse_a, "<Card>hi</Card>\n<Footer />", "<Card>hi</Card>\n<Footer />\n")

	// 2. Sibling components inside block HTML elements stay stacked (both newline and space separated).
	expect_fmt(t, &a, &parse_a, "<div>\n  <CompA />\n  <CompB />\n</div>", "<div>\n  <CompA />\n  <CompB />\n</div>\n")
	expect_fmt(t, &a, &parse_a, "<main><A /> <B /></main>", "<main>\n  <A />\n  <B />\n</main>\n")
	expect_fmt(t, &a, &parse_a, "<Layout>\n  <Header /> <Hero />\n</Layout>", "<Layout>\n  <Header />\n  <Hero />\n</Layout>\n")

	// 3. Mixed block container: expressions / inline elements + sibling components preserve breaks.
	expect_fmt(
		t,
		&a,
		&parse_a,
		"<div>\n  {banner}\n  <CompA />\n  <CompB />\n</div>",
		"<div>\n  {banner}\n  <CompA />\n  <CompB />\n</div>\n",
	)
	expect_fmt(
		t,
		&a,
		&parse_a,
		"<div>\n  <CompA />\n  <CompB />\n  <span class=\"meta\">Note</span>\n</div>",
		"<div>\n  <CompA />\n  <CompB />\n  <span class=\"meta\">Note</span>\n</div>\n",
	)

	// 4. Inline prose / phrasing component usage stays inline.
	expect_fmt(t, &a, &parse_a, "<p>Read <Badge /> now</p>", "<p>Read <Badge /> now</p>\n")
	expect_fmt(t, &a, &parse_a, "<button><Icon /> Save</button>", "<button><Icon /> Save</button>\n")
	expect_fmt(t, &a, &parse_a, "<button><IconA /> <IconB /></button>", "<button><IconA /> <IconB /></button>\n")
	expect_fmt(t, &a, &parse_a, "<span><IconA /> <IconB /></span>", "<span><IconA /> <IconB /></span>\n")
	expect_fmt(t, &a, &parse_a, "Click <Link>here</Link> now", "Click <Link>here</Link> now\n")
	expect_fmt(t, &a, &parse_a, "<p>Hello <BadgeA /> <BadgeB /> world</p>", "<p>Hello <BadgeA /> <BadgeB /> world</p>\n")

	// 5. Zero-whitespace `<A /><B />` under `.Css` and `.Strict` MUST NOT introduce whitespace.
	for ws in ([2]ir.Html_Whitespace_Mode{.Css, .Strict}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = ws
		expect_fmt(t, &a, &parse_a, "<A /><B />", "<A /><B />\n", opts)
		expect_fmt(t, &a, &parse_a, "<div><A /><B /></div>", "<div><A /><B /></div>\n", opts)
	}

	// 6. `html_whitespace = .Strict` respects strict whitespace sensitivity.
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	expect_fmt(t, &a, &parse_a, "<main><A /> <B /></main>", "<main><A /> <B /></main>\n", opts_strict)
}
