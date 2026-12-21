#+vet explicit-allocators
package fmt_svelte

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import svelte "../../svelte"

@(private = "file")
_rt_expect_valid_idempotent :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	hook: ir.Embedded_Hook = {},
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_svelte(src, opts, hook, alloc = alloc)
	testing.expect(t, r1.ok, "first Svelte format pass must succeed")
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
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "reparse.svelte", r1.output, source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	})
	testing.expect_value(t, sf_err, nil)
	pr := svelte.parse(&pa, &sf, nil, svelte.SVELTE_OPTIONS_DEFAULT)
	testing.expect(t, !pr.has_errors && pr.doc != nil, "formatted Svelte must re-parse cleanly")

	r2 := format_svelte(r1.output, opts, hook, alloc = alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expect(t, r2.ok, "second Svelte format pass must succeed")
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed, "second Svelte format pass must report changed == false")
	return r1.output
}

@(test)
test_redteam_svelte_attr_expr_quote_normalization_idempotent :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Simulate fmt_js normalizing `'shorthand'` -> `"shorthand"` inside `{expr}`.
	quote_norm_hook := ir.Embedded_Hook{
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
			_ = lang
			_ = opts
			buf, err := arena.alloc_slice(a, u8, len(src))
			if err != nil {
				return "", false
			}
			for i in 0 ..< len(src) {
				buf[i] = '"' if src[i] == '\'' else src[i]
			}
			return string(buf), true
		},
	}

	src := `<SomeComponent attr="{obj ?? 'shorthand'}" class="btn {active ? 'on' : 'off'}" />`
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, quote_norm_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, `attr='{obj ?? "shorthand"}'`), "outer quote must switch to single quote when formatted expr introduces double quotes")
	testing.expect(t, strings.contains(out, `class='btn {active ? "on" : "off"}'`), "mixed text + expr attribute must pick non-colliding outer quote on pass 1")
}

@(test)
test_redteam_svelte_expr_and_const_js_comments_preserved :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Simulate fmt_js emitting trailing semicolon before trailing comments (`const x = a; /* c */`, `42; // b`).
	js_comment_hook := ir.Embedded_Hook{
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
			_ = lang
			_ = opts
			trimmed := strings.trim_space(src)
			if trimmed == "(/**/ 42)" || trimmed == "((/**/ 42))" {
				return "/**/ 42;\n", true
			}
			if trimmed == "const x = item.value /* a */" {
				return "const x = item.value; /* a */\n", true
			}
			if trimmed == "const y = (item.n) // b" || trimmed == "const y = item.n // b" {
				return "const y = item.n; // b\n", true
			}
			if trimmed == "const z = (item.a /* c */) /* d */" || trimmed == "const z = item.a /* c */ /* d */" {
				return "const z = item.a /* c */; /* d */\n", true
			}
			// Pass through trimmed input verbatim.
			out, err := arena.alloc_slice(a, u8, len(trimmed))
			if err != nil {
				return "", false
			}
			copy(out, trimmed)
			return string(out), true
		},
	}

	src1 := `{(/**/ 42)}`
	out1 := _rt_expect_valid_idempotent(t, src1, ir.DEFAULT_FORMAT_OPTIONS, js_comment_hook, alloc)
	defer delete(out1, alloc)
	testing.expect_value(t, out1, "{ /**/ 42 }\n")

	src2 := "{#each items as item}\n\t{@const x = item.value /* a */}\n\t{x}\n\t{@const y = (item.n) // b\n\t}\n\t{y}\n\t{@const z = (item.a /* c */) /* d */}\n\t{z}\n{/each}\n"
	out2 := _rt_expect_valid_idempotent(t, src2, ir.DEFAULT_FORMAT_OPTIONS, js_comment_hook, alloc)
	defer delete(out2, alloc)
	testing.expect(t, strings.contains(out2, "{@const x = item.value /* a */}"), "block comment after @const must be preserved without stray semicolon")
	testing.expect(t, strings.contains(out2, "{@const y = item.n // b\n  }"), "line comment after @const must break before closing brace")
	testing.expect(t, strings.contains(out2, "{@const z = item.a /* c */ /* d */}"), "nested + trailing comments in @const must both be preserved")
}

@(test)
test_redteam_svelte5_modern_syntax_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := `<script module lang="ts">
export const VERSION = 5;
</script>
<script lang="ts">
let items = $state([{ id: 1, name: "a" }]);
</script>

{#snippet badge<T extends string>(label: T)}
  <span class="badge">{label}</span>
{/snippet}

<p>{ { a: 1, b: 2 } }</p>
<p>Result: {#if items.length > 0}yes{:else}no{/if}.</p>

{#each items as { id, name }, i (id)}
  {@const upper = name.toUpperCase()}
  <li>{i}: {@render badge(upper)}</li>
{:else}
  <p>empty</p>
{/each}

{#await fetchData()}
  <p>loading</p>
{:then val}
  <p>{val}</p>
{:catch err}
  <p>{err}</p>
{/await}

<button
  on:click|preventDefault|stopPropagation={handle}
  bind:value={get, set}
  use:tooltip={{ text: "hi" }}
  transition:fade|global={{ duration: 200 }}
>
  Click
</button>

<svelte:boundary onerror={onErr}>
  <div {@attach attachFn}>inside</div>
  {#snippet failed(err)}
    <p>{err}</p>
  {/snippet}
</svelte:boundary>

<pre>  exact
    pre
</pre>
<!-- mimir-fmt-ignore -->
<div   class='keep'>  untouched  </div>
`

	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 50
	out := _rt_expect_valid_idempotent(t, src, opts, {}, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "{#snippet badge<T extends string>(label: T)}"), "generic snippet must be preserved")
	testing.expect(t, strings.contains(out, "{#if items.length > 0}yes{:else}no{/if}."), "inline if + trailing punctuation must stay glued")
	testing.expect(t, strings.contains(out, "on:click|preventDefault|stopPropagation={handle}"), "directive modifiers must be preserved")
	testing.expect(t, strings.contains(out, "bind:value={get, set}"), "function binding must be preserved")
	testing.expect(t, strings.contains(out, "{@attach attachFn}"), "@attach must be preserved")
	testing.expect(t, strings.contains(out, "<svelte:boundary"), "<svelte:boundary> must be preserved")
	testing.expect(t, strings.contains(out, "<pre>  exact\n    pre\n</pre>"), "<pre> body must stay byte-exact")
	testing.expect(t, strings.contains(out, "<div   class='keep'>  untouched  </div>"), "mimir-fmt-ignore must stay verbatim")
}

@(test)
test_redteam_svelte_textarea_and_style_multiline_comment :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Textarea exact whitespace preserved inside container.
	ta := "<div><textarea>  keep\n    exact  </textarea></div>\n"
	out_ta := _rt_expect_valid_idempotent(t, ta, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_ta, alloc)
	testing.expect(t, strings.contains(out_ta, "<textarea>  keep\n    exact  </textarea>"), "Svelte <textarea> must preserve exact inner whitespace")

	// Multi-line CSS block comment inside <style> must not drift indentation on pass 2.
	css_hook := ir.Embedded_Hook{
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
			if lang == .CSS {
				start_cm := strings.index(src, "/* applies")
				end_cm := strings.index(src, "*/")
				if start_cm < 0 || end_cm < 0 {
					return "", false
				}
				cm := src[start_cm:end_cm + 2]
				parts := [3]string{"div :global(strong) {\n  ", cm, "\n  color: goldenrod;\n}\n"}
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

	style_src := "<style>\n  div :global(strong) {\n    /* applies to all <strong> elements,\n\t\t   that are inside <div> */\n    color: goldenrod;\n  }\n</style>\n"
	out_st := _rt_expect_valid_idempotent(t, style_src, ir.DEFAULT_FORMAT_OPTIONS, css_hook, alloc)
	defer delete(out_st, alloc)
	testing.expect(t, strings.contains(out_st, "/* applies to all <strong> elements,\n\t\t   that are inside <div> */"), "multi-line CSS block comment continuation must not drift")
}

@(test)
test_redteam_svelte_expr_fast_path_flat_tags_and_scratch_spill :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Track which expressions actually hit the embedded hook.
	Hook_Log :: struct {
		called_unspaced: bool,
		called_dotted:   bool,
		called_quoted:   bool,
		called_wide_bin: bool,
	}
	log_state: Hook_Log
	spy_hook := ir.Embedded_Hook{
		user_data = &log_state,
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
			_ = lang
			_ = opts
			st := (^Hook_Log)(user_data)
			trimmed := strings.trim_space(src)
			if trimmed == "(x+1)" {
				st.called_unspaced = true
				out, err := arena.alloc_string(a, "(x + 1);\n")
				return out, err == nil
			}
			if trimmed == "(node . id)" {
				st.called_dotted = true
				out, err := arena.alloc_string(a, "(node.id);\n")
				return out, err == nil
			}
			if trimmed == "(a ?? 'fallback')" {
				st.called_quoted = true
				out, err := arena.alloc_string(a, "(a ?? \"fallback\");\n")
				return out, err == nil
			}
			if trimmed == "(veryLongIdentifierName.nestedProp > anotherLongIdentifier)" ||
			   strings.contains(trimmed, "veryLongIdentifierName.nestedProp >") {
				st.called_wide_bin = true
				out, err := arena.alloc_string(a, "(veryLongIdentifierName.nestedProp >\n  anotherLongIdentifier);\n")
				return out, err == nil
			}
			out, err := arena.alloc_string(a, trimmed)
			return out, err == nil
		},
	}

	// 1. Canonical simple exprs bypass hook, while non-canonical / quoted / overflowing binops MUST hit hook.
	src := `<section class="panel" data-active={node.active}>
{#if visible.length > 0}
<p>{x+1} {node . id} {node.name} {a?.b?.c} {!node.disabled} {a ?? 'fallback'}</p>
<p>{veryLongIdentifierName.nestedProp > anotherLongIdentifier}</p>
<p class="empty">Short flat leaf text here.</p>
{/if}
</section>
`
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 40
	out := _rt_expect_valid_idempotent(t, src, narrow, spy_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, log_state.called_unspaced, "unspaced binary expr must invoke embedded hook")
	testing.expect(t, log_state.called_dotted, "spaced member chain must invoke embedded hook")
	testing.expect(t, log_state.called_quoted, "single-quoted expr must invoke embedded hook")
	testing.expect(t, log_state.called_wide_bin, "binary expr exceeding line_width must invoke embedded hook")
	testing.expect(t, strings.contains(out, "{x + 1}"), "unspaced expr must be formatted")
	testing.expect(t, strings.contains(out, "{node.id}"), "spaced member chain must be formatted")
	testing.expect(t, strings.contains(out, `{a ?? "fallback"}`), "quoted expr must be formatted")
	testing.expect(t, strings.contains(out, "<section\n"), "long open tag must still wrap at narrow line_width")
	testing.expect(t, strings.contains(out, "<p class=\"empty\">\n"), "leaf <p> exceeding line_width must still wrap")

	// 2. Inline token scratch spill (> 128 tokens) under ASan and idempotency.
	sb, sb_err := strings.builder_make(alloc)
	testing.expect_value(t, sb_err, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<p>")
	for _ in 0 ..< 180 {
		strings.write_string(&sb, "word ")
	}
	strings.write_string(&sb, "<span>tail</span></p>\n")
	out_big := _rt_expect_valid_idempotent(t, strings.to_string(sb), ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_big, alloc)
	testing.expect(t, strings.contains(out_big, "<span>tail</span>"), "spilled inline scratch must preserve all tokens")
}

@(test)
test_redteam_svelte_embedded_js_regex_after_ctrl_paren_no_desync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #2]: regex immediately after `)` in `if`/`while` inside `<script>`
	// must NOT flip template/comment state or drift indentation.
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
			start_tpl := strings.index(src, "`a\nb")
			end_tpl := strings.index(src, "`;")
			if start_tpl < 0 || end_tpl < 0 {
				return "", false
			}
			tpl := src[start_tpl:end_tpl + 2]
			prefix := "if (ok) /`/.test(x);\nwhile (ok) /[/*]/.test(x);\nconst s = "
			suffix := "\nconst z = 1;\n"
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

	src := "<script>\nif (ok) /`/.test(x);\nwhile (ok) /[/*]/.test(x);\nconst s = `a\nb\nc`;\nconst z = 1;\n</script>\n\n<p>{z}</p>\n"
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, mock_hook, alloc)
	defer delete(out, alloc)

	testing.expect(t, strings.contains(out, "  const s = `a\nb\nc`;\n"), "Svelte <script> multiline template must stay exact")
	testing.expect(t, strings.contains(out, "  const z = 1;\n"), "code after template must stay properly indented")
}

@(test)
test_redteam_svelte_lint_disable_directives_preserve_line_breaks :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [E2E-2]: `mimir-lint-disable-next-line` and `mimir-lint-disable-line` in Svelte
	// must never collapse with the suppressed sibling or pull subsequent siblings onto the suppressed line.
	src1 := `<div>
  <!-- mimir-lint-disable-next-line html/require-img-alt -->
  <img src="/a.png" />
  <img src="/b.png" />
</div>
`
	src2 := `<div>
  <!-- mimir-lint-disable-next-line svelte/no-at-html-tags -->
  {@html raw}
  <img src="/b.png" />
</div>
`
	src3 := `<div>
  <img src="/0.png" />
  <img src="/1.png" /> <!-- mimir-lint-disable-line html/require-img-alt -->
  <img src="/2.png" />
</div>
`

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		out1 := _rt_expect_valid_idempotent(t, src1, opts, {}, alloc)
		defer delete(out1, alloc)
		testing.expect(t, strings.contains(out1, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"Svelte disable-next-line must preserve both line breaks")

		out2 := _rt_expect_valid_idempotent(t, src2, opts, {}, alloc)
		defer delete(out2, alloc)
		testing.expect(t, strings.contains(out2, "<!-- mimir-lint-disable-next-line svelte/no-at-html-tags -->\n  {@html raw}\n  <img src=\"/b.png\" />\n"),
			"Svelte disable-next-line before {@html} must preserve both line breaks")

		out3 := _rt_expect_valid_idempotent(t, src3, opts, {}, alloc)
		defer delete(out3, alloc)
		testing.expect(t, strings.contains(out3, "<img src=\"/0.png\" />\n  <img src=\"/1.png\" /> <!-- mimir-lint-disable-line html/require-img-alt -->\n  <img src=\"/2.png\" />\n"),
			"Svelte disable-line must keep line boundaries intact")
	}

	// Regression [BLOCKER 2 & 3]: multi-token long `.Disable_Line` row (>80 cols),
	// trailing comment on same line as `disable-next-line`, leading `disable-line`, and inline `<p>`.
	src_long_dl := `<div>
  <!-- mimir-lint-disable-line html/require-img-alt --> hello <img src="/very/long/path/to/some/image/that/exceeds/eighty/columns.png" />
  <img src="/b.png" />
</div>
`
	src_note_nl := `<div>
  <!-- mimir-lint-disable-next-line html/require-img-alt --> <!-- note -->
  <img src="/a.png" />
  <img src="/b.png" />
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

	for mode in ([3]ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = mode

		o_long := _rt_expect_valid_idempotent(t, src_long_dl, opts, {}, alloc)
		defer delete(o_long, alloc)
		testing.expect(t, strings.contains(o_long, "<!-- mimir-lint-disable-line html/require-img-alt --> hello <img"),
			"Svelte long multi-token disable-line row must keep <img starting on the same line as directive")
		testing.expect(t, strings.contains(o_long, "/>\n  <img src=\"/b.png\" />\n"),
			"Svelte next-line sibling after long disable-line must stay separate")

		o_note := _rt_expect_valid_idempotent(t, src_note_nl, opts, {}, alloc)
		defer delete(o_note, alloc)
		testing.expect(t, strings.contains(o_note, "<!-- mimir-lint-disable-next-line html/require-img-alt --> <!-- note -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"Svelte trailing comment on disable-next-line row must not steal target")

		o_lead := _rt_expect_valid_idempotent(t, src_lead_dl, opts, {}, alloc)
		defer delete(o_lead, alloc)
		testing.expect(t, strings.contains(o_lead, "<!-- mimir-lint-disable-line html/require-img-alt --> <img src=\"/a.png\" />\n  <img src=\"/b.png\" />\n"),
			"Svelte leading disable-line must keep target on same line")

		o_p := _rt_expect_valid_idempotent(t, src_p_nl, opts, {}, alloc)
		defer delete(o_p, alloc)
		testing.expect(t, strings.contains(o_p, "<!-- mimir-lint-disable-next-line html/require-img-alt -->\n  <img src=\"/a.png\" />\n  <img src=\"/b.png\" />"),
			"Svelte inline <p> disable-next-line must preserve all line breaks")
	}
}

@(test)
test_redteam_svelte_regex_aware_mini_scanners :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression [Fmt #9 + BLOCKER 1 + MINOR 1]: mini-scanners (`ends_with_js_line_comment`,
	// `has_matching_outer_parens`, `has_balanced_js_delims`, `strip_trailing_stmt_semi_arena`)
	// must handle regex literals, TS postfix `!` division (`x! / 2`), private fields, and templates.
	testing.expect(t, !ends_with_js_line_comment("/[//]/.test(s)"), "`//` inside regex class is not a line comment")
	testing.expect(t, ends_with_js_line_comment("/foo\"/.test(s) // real comment"), "real trailing // after regex with quote")
	testing.expect(t, ends_with_js_line_comment("x! / 2 // comment"), "TS postfix ! division before trailing // comment")
	testing.expect(t, !ends_with_js_line_comment("x! / 2"), "TS postfix ! division without comment")
	testing.expect(t, !ends_with_js_line_comment("this.#if(x) / 2"), "private field #if division")
	testing.expect(t, has_matching_outer_parens("(/[//]/.test(s))"), "outer parens with regex class containing //")
	testing.expect(t, has_matching_outer_parens("(/foo\"/.test(s) ? 'a' : 'b')"), "outer parens with regex containing quote")
	testing.expect(t, has_matching_outer_parens("(x! / 2)"), "outer parens with TS postfix ! division")
	testing.expect(t, has_matching_outer_parens("(this.#if(x) / 2)"), "outer parens with private field #if division")
	testing.expect(t, has_matching_outer_parens("(`a ${/b`/} c`)"), "outer parens with template containing regex backtick")
	testing.expect(t, has_balanced_js_delims("/[//]/.test(s)"), "balanced delims with regex class //")
	testing.expect(t, has_balanced_js_delims("/foo\"/.test(s) ? 'a' : 'b'"), "balanced delims with regex quote")
	testing.expect(t, has_balanced_js_delims("/[(]/.test(s)"), "balanced delims with regex paren inside class")
	testing.expect(t, has_balanced_js_delims("x! / 2 // comment"), "balanced delims with TS postfix ! division and comment")
	testing.expect(t, has_balanced_js_delims("`a ${/b`/} c`"), "balanced delims with template-nested regex backtick")

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)
	testing.expect_value(t, strip_trailing_stmt_semi_arena(&a, "/foo\"/.test(s); /* c */"), "/foo\"/.test(s) /* c */")
	testing.expect_value(t, strip_trailing_stmt_semi_arena(&a, "/[//]/.test(s); // c"), "/[//]/.test(s) // c")

	// End-to-end Svelte template formatting with regex expressions (mock hook normalizing quotes).
	hook := ir.Embedded_Hook{
		proc_ = proc(
			user_data: rawptr,
			lang: ir.Embedded_Lang,
			src: string,
			opts: ir.Format_Options,
			ar: ^arena.Arena,
		) -> (
			string,
			bool,
		) {
			_ = user_data
			_ = lang
			_ = opts
			trimmed := strings.trim_space(src)
			if trimmed == "(/[//]/.test(s))" {
				out, err := arena.alloc_string(ar, "(/[//]/.test(s));\n")
				return out, err == nil
			}
			if trimmed == "(/foo\"/.test(s) ? 'a' : 'b')" {
				out, err := arena.alloc_string(ar, "(/foo\"/.test(s) ? \"a\" : \"b\");\n")
				return out, err == nil
			}
			out, err := arena.alloc_string(ar, trimmed)
			return out, err == nil
		},
	}

	src := "<p>{/[//]/.test(s)}</p>\n<p>{/foo\"/.test(s) ? 'a' : 'b'}</p>\n"
	out := _rt_expect_valid_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, hook, alloc)
	defer delete(out, alloc)
	// Svelte pads leading `/` in `{ /.../ }` so it isn't ambiguous with `{/if}` closing tags.
	testing.expect_value(t, out, "<p>{ /[//]/.test(s) }</p>\n<p>{ /foo\"/.test(s) ? \"a\" : \"b\" }</p>\n")
}
