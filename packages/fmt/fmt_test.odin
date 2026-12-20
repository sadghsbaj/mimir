#+vet explicit-allocators
package mimir_fmt

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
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
