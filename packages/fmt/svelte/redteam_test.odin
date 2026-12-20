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
