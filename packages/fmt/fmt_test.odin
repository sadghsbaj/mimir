#+vet explicit-allocators
package mimir_fmt

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import fmt_astro "mimir_fmt:astro"
import fmt_html "mimir_fmt:html"
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_md "mimir_fmt:md"
import fmt_order "mimir_fmt:order"
import fmt_svelte "mimir_fmt:svelte"
import config "../config"
import workspace "../workspace"

@(private = "file")
_expect_idempotent :: proc(
	t: ^testing.T,
	src: string,
	path: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_path(src, path, opts, alloc = alloc)
	testing.expect(t, r1.ok, "first pass format must succeed")
	if !r1.ok {
		return ""
	}

	r2 := format_path(r1.output, path, opts, alloc = alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expect(t, r2.ok, "second pass format must succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second pass must report changed == false")
	return r1.output
}

@(test)
test_is_formattable_kind_all_19_dialects :: proc(t: ^testing.T) {
	supported := [19]workspace.File_Kind{
		.JS,
		.MJS,
		.CJS,
		.JSX,
		.TS,
		.MTS,
		.CTS,
		.TSX,
		.D_TS,
		.Svelte,
		.Astro,
		.CSS,
		.HTML,
		.JSON,
		.JSONC,
		.YAML,
		.XML,
		.MD,
		.TOML,
	}
	for k in supported {
		testing.expect(t, is_formattable_kind(k), "supported dialect must be formattable")
	}
	testing.expect(t, !is_formattable_kind(.Unknown), ".Unknown must not be formattable")
}

@(test)
test_options_from_config_and_overrides :: proc(t: ^testing.T) {
	cfg := config.Fmt_Config{
		line_width      = 88,
		indent_width    = 4,
		indent_style    = .Tab,
		quotes          = .Single,
		semicolons      = .As_Needed,
		trailing_commas = .None,
		html_whitespace = .Strict,
	}
	opts := options_from_config(cfg)
	testing.expect_value(t, opts.line_width, u16(88))
	testing.expect_value(t, opts.indent_width, u8(4))
	testing.expect_value(t, opts.indent_style, ir.Indent_Style.Tab)
	testing.expect_value(t, opts.quotes, ir.Quote_Style.Single)
	testing.expect_value(t, opts.semicolons, ir.Semicolon_Style.As_Needed)
	testing.expect_value(t, opts.trailing_commas, ir.Trailing_Comma_Style.None)
	testing.expect_value(t, opts.html_whitespace, ir.Html_Whitespace_Mode.Strict)

	files_all_ts := [1]string{"src/**/*.ts"}
	files_legacy := [1]string{"src/legacy/**"}
	files_html := [1]string{"**/*.html"}
	overrides := [3]config.Override_Rule{
		{
			files   = files_all_ts[:],
			has_fmt = true,
			fmt     = config.Fmt_Override{
				has_quotes     = true,
				quotes         = .Double,
				has_semicolons = true,
				semicolons     = .Always,
			},
		},
		{
			files   = files_legacy[:],
			has_fmt = true,
			fmt     = config.Fmt_Override{
				has_line_width   = true,
				line_width       = 120,
				has_indent_style = true,
				indent_style     = .Space,
				has_indent_width = true,
				indent_width     = 2,
				has_quotes       = true,
				quotes           = .Single,
			},
		},
		{
			files   = files_html[:],
			has_fmt = true,
			fmt     = config.Fmt_Override{
				has_html_whitespace = true,
				html_whitespace     = .Ignore,
			},
		},
	}

	// Regular TS matches rule 1 only.
	o_ts := apply_config_overrides(opts, "src/app.ts", overrides[:])
	testing.expect_value(t, o_ts.line_width, u16(88))
	testing.expect_value(t, o_ts.quotes, ir.Quote_Style.Double)
	testing.expect_value(t, o_ts.semicolons, ir.Semicolon_Style.Always)

	// Legacy TS matches rule 1 then rule 2 (later rule wins on quotes, keeps semicolons from rule 1).
	o_leg := apply_config_overrides(opts, "src/legacy/old.ts", overrides[:])
	testing.expect_value(t, o_leg.line_width, u16(120))
	testing.expect_value(t, o_leg.indent_style, ir.Indent_Style.Space)
	testing.expect_value(t, o_leg.indent_width, u8(2))
	testing.expect_value(t, o_leg.quotes, ir.Quote_Style.Single)
	testing.expect_value(t, o_leg.semicolons, ir.Semicolon_Style.Always)

	// HTML matches rule 3 only.
	o_html := apply_config_overrides(opts, "public/index.html", overrides[:])
	testing.expect_value(t, o_html.html_whitespace, ir.Html_Whitespace_Mode.Ignore)
	testing.expect_value(t, o_html.line_width, u16(88))

	// Unmatched path stays unchanged.
	o_css := apply_config_overrides(opts, "styles/main.css", overrides[:])
	testing.expect_value(t, o_css, opts)
}

@(test)
test_format_path_all_19_dialects_idempotent :: proc(t: ^testing.T) {
	alloc := context.allocator

	Case :: struct {
		path: string,
		src:  string,
	}

	cases := [19]Case{
		{"a.js", "export const x=1+2\n"},
		{"a.mjs", "export const y=2+3\n"},
		{"a.cjs", "const z=require('fs')\nmodule.exports={z}\n"},
		{"a.jsx", "export const C=()=><div className='hi'>hello</div>\n"},
		{"a.ts", "export const n:number=1+2\n"},
		{"a.mts", "export type ID=string|number\n"},
		{"a.cts", "const x:number=42\nexport=x\n"},
		{"a.tsx", "export const Btn=({label}:{label:string})=><button>{label}</button>\n"},
		{"a.d.ts", "export declare function greet(name:string):string\n"},
		{"a.svelte", "<script lang=\"ts\">let x:number=1+2</script><p>{x+1}</p><style>p{color:red}</style>\n"},
		{"a.astro", "---\nconst title:string='Hi'\n---\n<h1>{title}</h1><style>h1{color:blue}</style>\n"},
		{"a.css", ".btn{color:red;padding:4px 8px;}\n"},
		{"a.html", "<!doctype html><html><body><p>Hello</p></body></html>\n"},
		{"a.json", "{\"b\":2,\"a\":[1,2,3]}\n"},
		{"a.jsonc", "{\n// comment\n\"a\":1,\n}\n"},
		{"a.yaml", "name:   mimir\nitems:\n  - one\n  - two\n"},
		{"a.xml", "<root><item id='1'>hello</item></root>\n"},
		{"a.md", "#   Hello\n\n- item 1\n- item 2\n"},
		{"a.toml", "[pkg]\nname='mimir'\nversion='0.1.0'\n"},
	}

	for c in cases {
		out := _expect_idempotent(t, c.src, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc)
		testing.expect(t, len(out) > 0, "formatted output must be non-empty")
		delete(out, alloc)
	}
}

@(test)
test_embedded_html_js_json_css :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `<!doctype html>
<html>
<head>
<style>.card{color:red;background:white;}</style>
<script type="application/json">{"a":1,"b":[2,3]}</script>
</head>
<body>
<script>const x=1+2;console.log('hi',x)</script>
</body>
</html>
`
	out := _expect_idempotent(t, src, "index.html", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "color: red;"), "embedded CSS must be formatted")
	testing.expect(t, strings.contains(out, "const x = 1 + 2;"), "embedded JS must be formatted")
	testing.expect(t, strings.contains(out, `console.log("hi", x);`), "embedded JS quotes/semis must be formatted")
	testing.expect(t, strings.contains(out, `"a": 1`), "embedded JSON must be formatted")
}

@(test)
test_embedded_svelte5_ts_css_and_expr :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `<script lang="ts">
let count:number=$state(0)
const doubled= $derived(count*2)
</script>

<button onclick={()=>count+=1}>Count: {count+1} ({doubled*3})</button>

<style>
button{color:red;border:1px solid black}
</style>
`
	out := _expect_idempotent(t, src, "Counter.svelte", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "let count: number = $state(0);"), "embedded Svelte TS must be formatted")
	testing.expect(t, strings.contains(out, "{count + 1}"), "Svelte template expression must be formatted")
	testing.expect(t, strings.contains(out, "{doubled * 3}"), "Svelte second template expression must be formatted")
	testing.expect(t, strings.contains(out, "border: 1px solid black;"), "embedded Svelte CSS must be formatted")
}

@(test)
test_embedded_astro_frontmatter_script_style :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `---
interface Props{title:string;count:number}
const {title,count}=Astro.props as Props
---
<main>
<h1>{title}</h1>
</main>
<script>const msg='ready';console.log(msg)</script>
<style>main{padding:16px;margin:0}</style>
`
	out := _expect_idempotent(t, src, "Card.astro", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "title: string;"), "Astro TS frontmatter must be formatted")
	testing.expect(t, strings.contains(out, "const { title, count } = Astro.props as Props;"), "Astro frontmatter stmt must be formatted")
	testing.expect(t, strings.contains(out, `const msg = "ready";`), "Astro embedded script must be formatted")
	testing.expect(t, strings.contains(out, "padding: 16px;"), "Astro embedded style must be formatted")
}

@(test)
test_embedded_markdown_multi_language_and_recursion :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `---
title:   Mimir Guide
tags: [a,b]
---

#   Mimir Docs

` + "```ts\nconst x:number=1+2\n```" + `

` + "```json\n{\"hello\":\"world\",\"n\":1}\n```" + `

` + "```css\n.box{display:flex;gap:8px}\n```" + `

` + "```html\n<div><script>const a=1+2</script></div>\n```" + `

` + "```svelte\n<script lang=\"ts\">let n:number=1+2</script><p>{n+1}</p><style>p{color:blue}</style>\n```" + `
`
	out := _expect_idempotent(t, src, "README.md", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "title: Mimir Guide"), "Markdown YAML frontmatter must be formatted")
	testing.expect(t, strings.contains(out, "const x: number = 1 + 2;"), "Markdown TS fence must be formatted")
	testing.expect(t, strings.contains(out, `"hello": "world"`), "Markdown JSON fence must be formatted")
	testing.expect(t, strings.contains(out, "display: flex;"), "Markdown CSS fence must be formatted")
	testing.expect(t, strings.contains(out, "const a = 1 + 2;"), "Markdown -> HTML -> JS recursive embedded must be formatted")
	testing.expect(t, strings.contains(out, "let n: number = 1 + 2;"), "Markdown -> Svelte -> TS recursive embedded must be formatted")
	testing.expect(t, strings.contains(out, "color: blue;"), "Markdown -> Svelte -> CSS recursive embedded must be formatted")
}

@(test)
test_unsupported_extension_and_arena_output :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Unsupported extension emits DIAG_F_UNSUPPORTED_DIALECT (F6002).
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	res := format_path("hello world\n", "notes.txt", ir.DEFAULT_FORMAT_OPTIONS, diags = &bag, source_id = sp.SOURCE_ID_FIRST, alloc = alloc)
	testing.expect(t, !res.ok, "unknown dialect must return ok == false")
	testing.expect_value(t, len(bag.items), 1)
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].code, ir.DIAG_F_UNSUPPORTED_DIALECT)
		testing.expect_value(t, bag.items[0].tag, "fmt.unsupported_dialect")
	}

	// Arena output path allocates output inside caller's out_arena with zero heap leaks.
	out_arena: arena.Arena
	testing.expect_value(t, arena.init(&out_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&out_arena)

	r_arena := format_path("const x=1+2\n", "app.ts", ir.DEFAULT_FORMAT_OPTIONS, out_arena = &out_arena, alloc = alloc)
	testing.expect(t, r_arena.ok)
	testing.expect_value(t, r_arena.output, "const x = 1 + 2;\n")
	testing.expect(t, r_arena.changed)
}

@(test)
test_redteam_embedded_html_template_literal_and_multiline_comments :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "<div>\n  <script>\n    const msg = `hello\nworld\n${foo(1+2)}`;\n    /* multi\n       line */\n    const x=1+2;\n  </script>\n  <style>\n    .box {\n      /* css line 1\n         css line 2 */\n      color:red;\n    }\n  </style>\n</div>\n"

	out := _expect_idempotent(t, src, "page.html", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "`hello\nworld\n${foo(1 + 2)}`"), "HTML embedded JS template literal must keep exact newlines and format interpolation")
	testing.expect(t, strings.contains(out, "/* multi\n       line */"), "HTML embedded JS multi-line comment must not drift")
	testing.expect(t, strings.contains(out, "/* css line 1\n         css line 2 */"), "HTML embedded CSS multi-line comment must not drift")
	testing.expect(t, strings.contains(out, "color: red;"), "HTML embedded CSS declarations must be formatted")
}

@(test)
test_redteam_embedded_svelte5_comments_quotes_and_multiline_style :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "<script module lang=\"ts\">\nexport const BASE:number=10\n</script>\n<script lang=\"ts\">\nlet items=$state([{id:1,name:'a'}])\n</script>\n\n<SomeComponent attr=\"{obj ?? 'shorthand'}\" class=\"btn {active ? 'on' : 'off'}\" />\n\n{(/**/ 42)}\n\n{#each items as item (item.id)}\n  {@const a = item.id /* c1 */}\n  {@const b = (item.name) // c2\n  }\n  {@const c = (item.id /* c3 */) /* c4 */}\n  <p>{a} {b} {c}</p>\n{/each}\n\n<style>\n  div :global(strong) {\n    /* applies to <strong>,\n       inside <div> */\n    color:goldenrod;\n  }\n</style>\n"

	out := _expect_idempotent(t, src, "App.svelte", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "export const BASE: number = 10;"), "module script TS must be formatted")
	testing.expect(t, strings.contains(out, `attr='{obj ?? "shorthand"}'`), "quoted attr expr must switch outer quotes to single on pass 1")
	testing.expect(t, strings.contains(out, `class='btn {active ? "on" : "off"}'`), "mixed quoted attr expr must switch outer quotes on pass 1")
	testing.expect(t, strings.contains(out, "{ /**/ 42 }"), "expression tag JS comment must be preserved")
	testing.expect(t, strings.contains(out, "{@const a = item.id /* c1 */}"), "@const block comment must be preserved without stray semicolon")
	testing.expect(t, strings.contains(out, "{@const b = item.name // c2\n  }"), "@const line comment must break before closing brace")
	testing.expect(t, strings.contains(out, "{@const c = item.id /* c3 */ /* c4 */}"), "nested and trailing @const comments must both be preserved")
	testing.expect(t, strings.contains(out, "/* applies to <strong>,\n       inside <div> */"), "Svelte <style> multi-line comment must not drift")
	testing.expect(t, strings.contains(out, "color: goldenrod;"), "Svelte <style> CSS must be formatted")
}

@(test)
test_redteam_embedded_astro_generics_directives_and_multiline_blocks :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "---\nfunction id<T extends string>(x:T):T{return x}\nconst items:string[]=['a','b']\n---\n<><ul>{items.map((x)=><li>{id<string>(x)}</li>)}</ul><Card client:visible {...props} class:list={[\"a\",{b:true}]} /><div is:raw>{notJs}</div></>\n<script is:inline>\nconst t = `a\nb`;\nconst y=1+2\n</script>\n<style is:global>\n.x{\n/* g1\n   g2 */\ncolor:blue}\n</style>\n<style lang=\"scss\">$c: red; .b { &:hover { color: $c; } }</style>\n"

	out := _expect_idempotent(t, src, "Page.astro", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "function id<T extends string>(x: T): T {"), "Astro TSX frontmatter generics must be formatted")
	testing.expect(t, strings.contains(out, "<div is:raw>{notJs}</div>"), "Astro is:raw must stay verbatim")
	testing.expect(t, strings.contains(out, "`a\nb`;"), "Astro embedded script template literal must not gain indent")
	testing.expect(t, strings.contains(out, "const y = 1 + 2;"), "Astro <script is:inline> JS must be formatted")
	testing.expect(t, strings.contains(out, "/* g1\n   g2 */"), "Astro <style is:global> multi-line comment must not drift")
	testing.expect(t, strings.contains(out, "color: blue;"), "Astro <style is:global> CSS must be formatted")
	testing.expect(t, strings.contains(out, `<style lang="scss">$c: red; .b { &:hover { color: $c; } }</style>`), "Astro non-CSS <style lang=scss> must stay verbatim")
}

@(test)
test_redteam_embedded_markdown_all_dialects_and_recursion_depth :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := "---\ntitle:   Full Embedded Test\ntags: [md,fmt]\n---\n\n#   Docs\n\n" +
		"```ts\nconst a:number=1+2\n```\n\n" +
		"```json\n{\"k\":1,\"v\":[2,3]}\n```\n\n" +
		"```css\n.x{color:red}\n```\n\n" +
		"```html\n<div><script>const s=`a\nb`;const n=1+2</script></div>\n```\n\n" +
		"```svelte\n<Comp attr=\"{x ?? 'hi'}\" />\n<style>\ndiv {\n  /* s1\n     s2 */\n  color:blue\n}\n</style>\n```\n\n" +
		"```astro\n---\nconst title:string='hi'\n---\n<h1>{title}</h1>\n```\n\n" +
		"```toml\n[pkg]\nname='mimir'\n```\n\n" +
		"```yaml\nkey:   value\n```\n\n" +
		"```xml\n<root><item  id='1'>hi</item></root>\n```\n"

	out := _expect_idempotent(t, src, "GUIDE.md", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "title: Full Embedded Test"), "YAML frontmatter must be formatted")
	testing.expect(t, strings.contains(out, "const a: number = 1 + 2;"), "TS fence must be formatted")
	testing.expect(t, strings.contains(out, `"k": 1`), "JSON fence must be formatted")
	testing.expect(t, strings.contains(out, "color: red;"), "CSS fence must be formatted")
	testing.expect(t, strings.contains(out, "`a\nb`;"), "MD -> HTML -> JS template literal must not drift")
	testing.expect(t, strings.contains(out, `attr='{x ?? "hi"}'`), "MD -> Svelte -> JS attr quotes must be idempotent")
	testing.expect(t, strings.contains(out, "/* s1\n     s2 */"), "MD -> Svelte -> CSS multi-line comment must not drift")
	testing.expect(t, strings.contains(out, `const title: string = "hi";`), "MD -> Astro -> TSX frontmatter must be formatted")
	testing.expect(t, strings.contains(out, `name = 'mimir'`), "TOML fence must normalize spacing while preserving literal string")
	testing.expect(t, strings.contains(out, "key: value"), "YAML fence must be formatted")
	testing.expect(t, strings.contains(out, `<item id="1">hi</item>`), "XML fence must be formatted")
}

@(test)
test_scratch_arena_reuse_all_10_languages_and_embedded_stress :: proc(t: ^testing.T) {
	alloc := context.allocator

	Case :: struct {
		path: string,
		src:  string,
	}

	cases := [13]Case{
		{"app.js", "// js comment\nexport const sum=(a,b)=>{return a+b}\nconst arr=[1,2,3]\n"},
		{"types.ts", "export interface User{id:string;name:string}\nexport const greet=(u:User):string=>`hi ${u.name}`\n"},
		{"Card.tsx", "export const Card=({title}:{title:string})=><section className='card'><h2>{title}</h2></section>\n"},
		{"styles.css", "/* header */\n@layer base{.card{display:grid;gap:8px;color:red}}\n"},
		{
			"page.html",
			"<!doctype html><html><head><style>.box{color:red;padding:4px}</style><script type=\"application/json\">{\"ok\":true,\"items\":[1,2]}</script></head><body><!-- note --><div class=\"box\"><script>const x=1+2;console.log('hi',x)</script></div></body></html>\n",
		},
		{
			"Widget.svelte",
			"<script lang=\"ts\">let count:number=$state(0)\nconst dbl=$derived(count*2)</script>\n<button onclick={()=>count+=1}>{count+1} / {dbl*2}</button>\n<style>button{color:blue;padding:4px 8px}</style>\n",
		},
		{
			"Layout.astro",
			"---\ninterface Props{title:string}\nconst {title}=Astro.props as Props\n---\n<main><h1>{title}</h1></main>\n<script>const ready=true;console.log(ready)</script>\n<style>main{margin:0;padding:16px}</style>\n",
		},
		{"data.json", "{\"z\":1,\"nested\":{\"arr\":[1,2,3],\"ok\":true}}\n"},
		{"tsconfig.jsonc", "{\n// compiler\n\"strict\":true,\n/* target */\n\"target\":\"ES2022\",\n}\n"},
		{"mimir.toml", "# config\n[fmt]\nline_width=100\nindent_width=2\ntags=['a','b']\n"},
		{"ci.yaml", "# pipeline\nname:   ci\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - run: make test\n"},
		{"pom.xml", "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!-- root -->\n<project><item id='1'>hello</item></project>\n"},
		{
			"README.md",
			"---\ntitle:   Stress Doc\ntags: [a,b]\n---\n\n#   Title\n\n" +
				"```ts\nconst a:number=1+2\n```\n\n" +
				"```ts\nconst b:number=3+4\n```\n\n" +
				"```json\n{\"k\":1,\"v\":[2,3]}\n```\n\n" +
				"```css\n.x{color:red}\n```\n\n" +
				"```css\n.y{color:blue}\n```\n\n" +
				"```html\n<div><script type=\"application/json\">{\"nested\":true,\"n\":42}</script><script>const q=1+2</script><style>div{margin:0}</style></div>\n```\n\n" +
				"```svelte\n<script lang=\"ts\">let n:number=1+2</script><p>{n+1}</p><style>p{color:green}</style>\n```\n",
		},
	}

	// Capture fresh-arena golden outputs for exact comparison.
	goldens: [len(cases)]string
	defer {
		for g in goldens {
			if len(g) > 0 {
				delete(g, alloc)
			}
		}
	}
	for c, i in cases {
		r := format_path(c.src, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc = alloc)
		testing.expectf(t, r.ok, "fresh format must succeed for %s", c.path)
		goldens[i] = r.output
	}

	// Reusable scratch_arena + out_arena across multiple iterations (triggers dirty-memory reuse).
	scratch_arena: arena.Arena
	testing.expect_value(t, arena.init(&scratch_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&scratch_arena)

	out_arena: arena.Arena
	testing.expect_value(t, arena.init(&out_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&out_arena)

	for iter in 0 ..< 4 {
		// Alternate between resetting scratch_arena and relying purely on temp_begin/temp_end rollback.
		if iter % 2 == 1 {
			arena.reset(&scratch_arena)
		}

		for c, i in cases {
			arena.reset(&out_arena)
			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
			defer diag.bag_destroy(&bag)

			r1 := format_path(
				c.src,
				c.path,
				ir.DEFAULT_FORMAT_OPTIONS,
				out_arena     = &out_arena,
				diags         = &bag,
				source_id     = sp.Source_Id(i + 1),
				alloc         = alloc,
				scratch_arena = &scratch_arena,
			)
			testing.expectf(t, r1.ok, "iter %d: format_path(%s) must succeed", iter, c.path)
			testing.expectf(t, len(bag.items) == 0, "iter %d: format_path(%s) must emit 0 diagnostics", iter, c.path)
			testing.expectf(t, r1.output == goldens[i], "iter %d: format_path(%s) output must match fresh-arena golden", iter, c.path)
			testing.expect_value(t, arena.total_used(&scratch_arena), uint(0))

			// Second pass for strict idempotency reusing the same scratch_arena (dirty memory).
			out_copy, clone_err := strings.clone(r1.output, alloc)
			testing.expect_value(t, clone_err, mem.Allocator_Error.None)
			defer delete(out_copy, alloc)

			arena.reset(&out_arena)
			r2 := format_path(
				out_copy,
				c.path,
				ir.DEFAULT_FORMAT_OPTIONS,
				out_arena     = &out_arena,
				diags         = &bag,
				source_id     = sp.Source_Id(i + 1),
				alloc         = alloc,
				scratch_arena = &scratch_arena,
			)
			testing.expectf(t, r2.ok, "iter %d: pass 2 format_path(%s) must succeed", iter, c.path)
			testing.expectf(t, !r2.changed, "iter %d: pass 2 format_path(%s) must be idempotent", iter, c.path)
			testing.expectf(t, r2.output == out_copy, "iter %d: pass 2 format_path(%s) must be byte-exact", iter, c.path)
			testing.expect_value(t, arena.total_used(&scratch_arena), uint(0))
		}
	}

	// Syntax-error inputs with reused scratch_arena: diagnostics must be deep-cloned BEFORE temp_end.
	bad_cases := [6]Case{
		{"bad.ts", "const x = { a: 1, ;;;"},
		{"bad.css", ".card { color: ;;; }}}"},
		{"bad.json", "{\"a\": [1, 2,}"},
		{"bad.toml", "[unclosed\nkey = = 1"},
		{"bad.yaml", "a: [1, 2\nb: : :"},
		{"bad.xml", "<root><unclosed></root>"},
	}

	for bc, idx in bad_cases {
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, alloc), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		arena.reset(&out_arena)
		r_bad := format_path(
			bc.src,
			bc.path,
			ir.DEFAULT_FORMAT_OPTIONS,
			out_arena     = &out_arena,
			diags         = &bag,
			source_id     = sp.Source_Id(idx + 1),
			alloc         = alloc,
			scratch_arena = &scratch_arena,
		)
		testing.expectf(t, !r_bad.ok && r_bad.skipped_syntax_error, "syntax error %s must be skipped cleanly", bc.path)
		testing.expectf(t, len(bag.items) > 0, "syntax error %s must emit diagnostics", bc.path)
		testing.expect_value(t, arena.total_used(&scratch_arena), uint(0))

		// Overwrite scratch_arena memory by formatting a valid TS file, then inspect cloned diagnostics
		// (ASan + content checks prove no diagnostic slice aliases scratch_arena).
		arena.reset(&out_arena)
		r_valid := format_path(
			cases[1].src,
			cases[1].path,
			ir.DEFAULT_FORMAT_OPTIONS,
			out_arena     = &out_arena,
			alloc         = alloc,
			scratch_arena = &scratch_arena,
		)
		testing.expect(t, r_valid.ok, "valid format after syntax error must succeed")
		testing.expect_value(t, r_valid.output, goldens[1])

		for d in bag.items {
			testing.expect(t, len(d.tag) > 0 || len(d.hint) > 0, "cloned diagnostic text must remain valid after scratch reuse")
		}
	}
}

@(test)
test_scratch_arena_aliasing_guards_and_heap_output :: proc(t: ^testing.T) {
	alloc := context.allocator

	shared: arena.Arena
	testing.expect_value(t, arena.init(&shared, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&shared)

	// 1. Defensive guard: out_arena == scratch_arena must NEVER clobber res.output via temp_end.
	r_alias := format_path(
		"export const answer=40+2\n",
		"alias.ts",
		ir.DEFAULT_FORMAT_OPTIONS,
		out_arena     = &shared,
		alloc         = alloc,
		scratch_arena = &shared,
	)
	testing.expect(t, r_alias.ok, "aliased out_arena == scratch_arena must succeed")
	testing.expect_value(t, r_alias.output, "export const answer = 40 + 2;\n")

	// 2. Defensive guard: diags backed by scratch_arena must NEVER clobber diagnostics via temp_end.
	alias_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&alias_bag, {}, arena.allocator(&shared)), mem.Allocator_Error.None)
	r_err_alias := format_path(
		"const x = { ;;;",
		"broken.ts",
		ir.DEFAULT_FORMAT_OPTIONS,
		out_arena     = nil,
		diags         = &alias_bag,
		alloc         = alloc,
		scratch_arena = &shared,
	)
	testing.expect(t, !r_err_alias.ok && r_err_alias.skipped_syntax_error)
	testing.expect(t, len(alias_bag.items) > 0, "aliased diag bag must remain intact")
	for d in alias_bag.items {
		testing.expect(t, len(d.tag) > 0 || len(d.hint) > 0)
	}

	// 3. Heap output (out_arena == nil) with reusable scratch_arena: 0 leaks and 0 retained scratch bytes.
	arena.reset(&shared)
	r_heap := format_path(
		".btn{color:red;padding:4px 8px}\n",
		"heap.css",
		ir.DEFAULT_FORMAT_OPTIONS,
		out_arena     = nil,
		alloc         = alloc,
		scratch_arena = &shared,
	)
	defer if len(r_heap.output) > 0 {
		delete(r_heap.output, alloc)
	}
	testing.expect(t, r_heap.ok, "heap output with reusable scratch_arena must succeed")
	testing.expect(t, strings.contains(r_heap.output, "color: red;"))
	testing.expect_value(t, arena.total_used(&shared), uint(0))

	// 4. format_js_expr with reusable scratch_arena (both plain and comment-bearing expressions).
	out_a: arena.Arena
	testing.expect_value(t, arena.init(&out_a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&out_a)

	desc_ts := source.descriptor_ts(.Module)
	for iter in 0 ..< 3 {
		arena.reset(&out_a)
		e1, ok1 := fmt_js.format_js_expr("  a+b*c  ", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, &out_a, alloc, &shared)
		testing.expectf(t, ok1, "iter %d: format_js_expr plain must succeed", iter)
		testing.expect_value(t, e1, "a + b * c")
		testing.expect_value(t, arena.total_used(&shared), uint(0))

		e2, ok2 := fmt_js.format_js_expr("items.filter(/* keep */ x=>x.ok)", desc_ts, ir.DEFAULT_FORMAT_OPTIONS, &out_a, alloc, &shared)
		testing.expectf(t, ok2, "iter %d: format_js_expr with comment must succeed", iter)
		testing.expect_value(t, e2, "items.filter(/* keep */ (x) => x.ok)")
		testing.expect_value(t, arena.total_used(&shared), uint(0))
	}
}

@(test)
test_e2e_css_property_sorting_across_css_html_svelte_astro :: proc(t: ^testing.T) {
	alloc := context.allocator

	css_cfg, css_bag, css_sf, css_ok := fmt_order.parse_css_order(
		"css-order.toml",
		config.default_css_order_template(),
		alloc,
	)
	defer fmt_order.css_order_destroy(&css_cfg)
	defer diag.bag_destroy(&css_bag)
	defer source.destroy(&css_sf)
	testing.expect(t, css_ok, "canonical embedded css-order.toml must parse cleanly")

	Case :: struct {
		path: string,
		src:  string,
	}

	cases := [4]Case{
		{
			path = "styles.css",
			src  = ".card {\n  color: red;\n  padding: 8px;\n  display: flex;\n  position: relative;\n  --gap: 4px;\n}\n",
		},
		{
			path = "index.html",
			src  = "<!doctype html>\n<html>\n  <head>\n    <style>\n      .card {\n        color: red;\n        padding: 8px;\n        display: flex;\n        position: relative;\n        --gap: 4px;\n      }\n    </style>\n  </head>\n  <body><div class=\"card\">Hi</div></body>\n</html>\n",
		},
		{
			path = "Card.svelte",
			src  = "<div class=\"card\">Hi</div>\n\n<style>\n  .card {\n    color: red;\n    padding: 8px;\n    display: flex;\n    position: relative;\n    --gap: 4px;\n  }\n</style>\n",
		},
		{
			path = "Card.astro",
			src  = "---\nconst title = \"Hi\";\n---\n\n<div class=\"card\">{title}</div>\n\n<style>\n  .card {\n    color: red;\n    padding: 8px;\n    display: flex;\n    position: relative;\n    --gap: 4px;\n  }\n</style>\n",
		},
	}

	for c in cases {
		r1 := format_path(c.src, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc = alloc, css_order = &css_cfg)
		testing.expectf(t, r1.ok, "%s: pass 1 must succeed", c.path)
		defer if len(r1.output) > 0 {
			delete(r1.output, alloc)
		}

		// Canonical outside-in logical order: --gap < position < display < padding < color.
		i_custom := strings.index(r1.output, "--gap: 4px;")
		i_pos := strings.index(r1.output, "position: relative;")
		i_disp := strings.index(r1.output, "display: flex;")
		i_pad := strings.index(r1.output, "padding: 8px;")
		i_col := strings.index(r1.output, "color: red;")

		testing.expectf(t, i_custom >= 0 && i_pos > i_custom && i_disp > i_pos && i_pad > i_disp && i_col > i_pad,
			"%s: CSS properties must be sorted in logical outside-in order, got:\n%s", c.path, r1.output)

		// Strict 2nd-pass idempotency.
		r2 := format_path(r1.output, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc = alloc, css_order = &css_cfg)
		defer if len(r2.output) > 0 {
			delete(r2.output, alloc)
		}
		testing.expectf(t, r2.ok, "%s: pass 2 must succeed", c.path)
		testing.expect_value(t, r2.output, r1.output)
		testing.expectf(t, !r2.changed, "%s: pass 2 must report changed == false", c.path)
	}

	// Also prove standalone embedded formatters sort CSS when called directly with css_order (no hook).
	{
		r_html := fmt_html.format_html("<style>.a{color:red;position:relative;display:flex;}</style>\n", alloc = alloc, css_order = &css_cfg)
		defer if len(r_html.output) > 0 {
			delete(r_html.output, alloc)
		}
		testing.expect(t, r_html.ok)
		testing.expect(t, strings.index(r_html.output, "position: relative;") < strings.index(r_html.output, "display: flex;"))
		testing.expect(t, strings.index(r_html.output, "display: flex;") < strings.index(r_html.output, "color: red;"))

		r_sv := fmt_svelte.format_svelte("<p>hi</p><style>p{color:red;display:block;position:absolute;}</style>\n", alloc = alloc, css_order = &css_cfg)
		defer if len(r_sv.output) > 0 {
			delete(r_sv.output, alloc)
		}
		testing.expect(t, r_sv.ok)
		testing.expect(t, strings.index(r_sv.output, "position: absolute;") < strings.index(r_sv.output, "display: block;"))
		testing.expect(t, strings.index(r_sv.output, "display: block;") < strings.index(r_sv.output, "color: red;"))

		r_as := fmt_astro.format_astro("<p>hi</p><style>p{color:red;display:block;position:absolute;}</style>\n", alloc = alloc, css_order = &css_cfg)
		defer if len(r_as.output) > 0 {
			delete(r_as.output, alloc)
		}
		testing.expect(t, r_as.ok)
		testing.expect(t, strings.index(r_as.output, "position: absolute;") < strings.index(r_as.output, "display: block;"))
		testing.expect(t, strings.index(r_as.output, "display: block;") < strings.index(r_as.output, "color: red;"))
	}
}

@(test)
test_e2e_import_sorting_across_ts_svelte_astro_and_html :: proc(t: ^testing.T) {
	alloc := context.allocator

	imp_cfg, imp_bag, imp_sf, imp_ok := fmt_js.parse_import_order(
		"import-order.toml",
		config.default_import_order_template(),
		alloc,
	)
	defer fmt_js.import_order_destroy(&imp_cfg)
	defer diag.bag_destroy(&imp_bag)
	defer source.destroy(&imp_sf)
	testing.expect(t, imp_ok, "canonical embedded import-order.toml must parse cleanly")

	Case :: struct {
		path: string,
		src:  string,
	}

	cases := [4]Case{
		{
			path = "app.ts",
			src  = "import { z, a } from \"./local\";\nimport { foo } from \"@/utils\";\nimport lodash from \"lodash\";\nimport fs from \"node:fs\";\n\nexport const v = [z, a, foo, lodash, fs];\n",
		},
		{
			path = "App.svelte",
			src  = "<script module lang=\"ts\">\n  import { b, a } from \"./mod\";\n  import path from \"node:path\";\n  export const M = [a, b, path];\n</script>\n\n<script lang=\"ts\">\n  import { z, a } from \"./local\";\n  import { foo } from \"$lib/utils\";\n  import lodash from \"lodash\";\n  import fs from \"node:fs\";\n\n  const v = [z, a, foo, lodash, fs];\n</script>\n\n<p>{v.length}</p>\n",
		},
		{
			path = "Page.astro",
			src  = "---\nimport { z, a } from \"./local\";\nimport { foo } from \"@/utils\";\nimport lodash from \"lodash\";\nimport fs from \"node:fs\";\n\nconst v = [z, a, foo, lodash, fs];\n---\n\n<p>{v.length}</p>\n",
		},
		{
			path = "index.html",
			src  = "<!doctype html>\n<html>\n  <body>\n    <script type=\"module\">\n      import { z, a } from \"./local\";\n      import { foo } from \"@/utils\";\n      import lodash from \"lodash\";\n      import fs from \"node:fs\";\n      console.log(z, a, foo, lodash, fs);\n    </script>\n  </body>\n</html>\n",
		},
	}

	for c in cases {
		r1 := format_path(c.src, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc = alloc, import_order = &imp_cfg)
		testing.expectf(t, r1.ok, "%s: pass 1 must succeed", c.path)
		defer if len(r1.output) > 0 {
			delete(r1.output, alloc)
		}

		// Canonical order: builtins ("node:fs") < external ("lodash") < framework/alias < sibling ("./local").
		i_node := strings.index(r1.output, `"node:fs"`)
		i_ext := strings.index(r1.output, `"lodash"`)
		i_local := strings.index(r1.output, `"./local"`)
		testing.expectf(t, i_node >= 0 && i_ext > i_node && i_local > i_ext,
			"%s: imports must be sorted by group order, got:\n%s", c.path, r1.output)
		testing.expectf(t, strings.contains(r1.output, "{ a, z }"),
			"%s: named import specifiers must be sorted, got:\n%s", c.path, r1.output)

		// Strict 2nd-pass idempotency.
		r2 := format_path(r1.output, c.path, ir.DEFAULT_FORMAT_OPTIONS, alloc = alloc, import_order = &imp_cfg)
		defer if len(r2.output) > 0 {
			delete(r2.output, alloc)
		}
		testing.expectf(t, r2.ok, "%s: pass 2 must succeed", c.path)
		testing.expect_value(t, r2.output, r1.output)
		testing.expectf(t, !r2.changed, "%s: pass 2 must report changed == false", c.path)
	}
}

@(test)
test_resolve_order_paths_overrides :: proc(t: ^testing.T) {
	base := config.Fmt_Config{
		css_order    = ".mimir/fmt/css-order.toml",
		import_order = ".mimir/fmt/import-order.toml",
	}
	legacy_files := [1]string{"src/legacy/**"}
	custom_files := [1]string{"src/custom/**"}
	overrides := [2]config.Override_Rule{
		{
			files   = legacy_files[:],
			has_fmt = true,
			fmt     = config.Fmt_Override{
				has_css_order    = true,
				css_order        = "",
				has_import_order = true,
				import_order     = "",
			},
		},
		{
			files   = custom_files[:],
			has_fmt = true,
			fmt     = config.Fmt_Override{
				has_css_order = true,
				css_order     = ".mimir/fmt/custom-css.toml",
			},
		},
	}

	c1, i1 := resolve_order_paths(base, "src/app.ts", overrides[:])
	testing.expect_value(t, c1, ".mimir/fmt/css-order.toml")
	testing.expect_value(t, i1, ".mimir/fmt/import-order.toml")

	c2, i2 := resolve_order_paths(base, "src/legacy/old.css", overrides[:])
	testing.expect_value(t, c2, "")
	testing.expect_value(t, i2, "")

	c3, i3 := resolve_order_paths(base, "src/custom/theme.css", overrides[:])
	testing.expect_value(t, c3, ".mimir/fmt/custom-css.toml")
	testing.expect_value(t, i3, ".mimir/fmt/import-order.toml")
}

@(test)
test_md_js_batch_vs_standalone_asi_differential :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #4]: Multi-block Markdown JS/TS/TSX batching MUST produce byte-for-byte
	// identical output to standalone formatting under BOTH `semicolons = .Always` and `.As_Needed`.
	// Specifically tests ASI-hazard block starts (`<Button />`, `[1, 2]`, `(a + b)`) and
	// directive-prologue blocks (`"use strict"`, `'use client'`).
	src := "# Differential Batch Parity\n\n" +
		"```tsx\nconst x=1\n```\n\n" +
		"```tsx\n<Button  label=\"hi\" />\n```\n\n" +
		"```tsx\n[1,2,3].forEach(fn)\n```\n\n" +
		"```tsx\n(a+b).toString()\n```\n\n" +
		"```ts\n\"use strict\";\nconst a=1\n```\n\n" +
		"```ts\n'use client';\nconst b=2\n```\n\n" +
		"```ts\n// directive after comment\n\"use strict\";\nconst d=4\n```\n\n" +
		"```ts\n{ __mimir_bsep_0__; }\nconst sentinel=true\n```\n\n" +
		"```ts\nconst c=3\n```\n\n" +
		"```ts\n[4,5].map((n)=>n*2)\n```\n"

	real_js_hook := ir.Embedded_Hook{
		proc_ = proc(
			user_data: rawptr,
			lang: ir.Embedded_Lang,
			code: string,
			opts: ir.Format_Options,
			a: ^arena.Arena,
		) -> (
			string,
			bool,
		) {
			_ = user_data
			desc: source.Source_Descriptor
			#partial switch lang {
			case .JS:
				desc = source.descriptor_js(.Module)
			case .TS:
				desc = source.descriptor_ts(.Module)
			case .JSX:
				desc = source.descriptor_jsx(.Module)
			case .TSX:
				desc = source.descriptor_tsx(.Module)
			case:
				return "", false
			}
			res := fmt_js.format_js(code, desc, opts, out_arena = a, alloc = {})
			return res.output, res.ok && !res.skipped_syntax_error
		},
	}

	for semi_mode in ([2]ir.Semicolon_Style{.Always, .As_Needed}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.semicolons = semi_mode
		opts.quotes = .Single

		r_batch := fmt_md.format_md(src, opts, real_js_hook, alloc = alloc, batch_embedded = true)
		defer delete(r_batch.output, alloc)
		testing.expect(t, r_batch.ok, "batched markdown format must succeed")

		r_single := fmt_md.format_md(src, opts, real_js_hook, alloc = alloc, batch_embedded = false)
		defer delete(r_single.output, alloc)
		testing.expect(t, r_single.ok, "standalone markdown format must succeed")

		testing.expect_value(t, r_batch.output, r_single.output)
		testing.expect(t, !strings.contains(r_batch.output, ";<Button"), "must never emit spurious ;<Button")
		testing.expect(t, !strings.contains(r_batch.output, ";[1, 2, 3]"), "must never emit spurious ;[1, 2, 3]")
		testing.expect(t, !strings.contains(r_batch.output, ";(a + b)"), "must never emit spurious ;(a + b)")
		testing.expect(t, !strings.contains(r_batch.output, ";[4, 5]"), "must never emit spurious ;[4, 5]")

		// 2-pass idempotency via top-level `format_path`.
		out_idem := _expect_idempotent(t, src, "doc.md", opts, alloc)
		defer delete(out_idem, alloc)
		testing.expect_value(t, out_idem, r_single.output)
	}
}

@(test)
test_e2e_embedded_js_regex_and_svelte_regex_idempotency :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Full end-to-end tests with real `fmt_js` embedded hook across HTML, Svelte, and Astro
	// verifying [Fmt #2] (regex after `)` in control headers) and [Fmt #9] (Svelte regex expressions).
	html_src := "<div>\n  <script>\n    if (ok) /`/.test(x);\n    while (ok) /[/*]/.test(x);\n    const s = `line1\nline2`;\n    const n = (a + b) / 2;\n  </script>\n</div>\n"
	html_out := _expect_idempotent(t, html_src, "page.html", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(html_out, alloc)
	testing.expect(t, strings.contains(html_out, "    const s = `line1\nline2`;\n"), "HTML embedded script template preserved")

	svelte_src := "<script lang=\"ts\">\n  if (ok) /`/.test(x);\n  while (ok) /[/*]/.test(x);\n  const r = x! / 2;\n  const s = `line1\nline2`;\n</script>\n\n<p>{/[//]/.test(s)}</p>\n<p>{/foo\"/.test(s) ? 'a' : 'b'}</p>\n<p>{x! / 2 // keep\n}</p>\n<p>{(x! / 2)}</p>\n"
	svelte_out := _expect_idempotent(t, svelte_src, "Comp.svelte", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(svelte_out, alloc)
	testing.expect(t, strings.contains(svelte_out, "  const s = `line1\nline2`;\n"), "Svelte embedded script template preserved")
	testing.expect(t, strings.contains(svelte_out, "<p>{ /[//]/.test(s) }</p>\n"), "Svelte regex [//] formatted cleanly")
	testing.expect(t, strings.contains(svelte_out, "<p>{ /foo\"/.test(s) ? \"a\" : \"b\" }</p>\n"), "Svelte regex quote formatted cleanly")
	testing.expect(t, strings.contains(svelte_out, "x! / 2 // keep\n"), "Svelte TS postfix ! division with trailing line comment formatted cleanly")

	astro_src := "<main>\n  <script>\n    if (ok) /`/.test(x);\n    const s = `line1\nline2`;\n    if (ok) /`/.test(y);\n  </script>\n</main>\n"
	astro_out := _expect_idempotent(t, astro_src, "Page.astro", ir.DEFAULT_FORMAT_OPTIONS, alloc)
	defer delete(astro_out, alloc)
	testing.expect(t, strings.contains(astro_out, "    const s = `line1\nline2`;\n"), "Astro embedded script template preserved")
}
