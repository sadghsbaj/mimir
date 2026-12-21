#+vet explicit-allocators
package fmt_svelte

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import svelte "../../svelte"

// =============================================================================
// Test Fixtures
// =============================================================================

@(private = "file")
FIXTURE_SVELTE5_COMPONENT :: `<script module lang="ts">
export interface Item { id: string; label: string; active: boolean; }
</script>
<script lang="ts">
  let { items = [], title = 'Dashboard', ...rest }: { items: Item[]; title?: string } = $props();
  let count = $state(0);
  let doubled = $derived(count * 2);
  let query = $state('');
  let tag = $state('div');
  $effect(() => { console.log(doubled); });
</script>
<svelte:head>
<title>{title}</title>
</svelte:head>
<svelte:window on:keydown|preventDefault={handleKey} />
<!-- Header snippet -->
{#snippet badge(label: string, active: boolean)}
<span class="badge" class:active={active}>{label}</span>
{/snippet}
<main class="shell" {@attach tooltip(title)}>
<h1>{title}</h1>
<p>Count: <strong>{count}</strong>. See <a href="https://example.com/very/long/url/that/must/wrap/cleanly">docs</a>.</p>
<p>Adjacent: <span>{count}</span><span>{doubled}</span> and { { a: 1 } }.</p>
<p>You have {count} {#if count === 1}item{:else}items{/if}.</p>
<input bind:value={query} use:focus={true} style:color={accent} style:border|important="1px solid red" />
<Button {title} {...rest} on:click|preventDefault={increment} transition:fade|global={{ duration: 150 }} in:fly out:slide />
{#if count > 10}
<p>High count</p>
{:else if count > 0}
<p>Active: {count}</p>
{:else}
<p>Empty</p>
{/if}
<ul>
{#each items as item, i (item.id)}
{@const isEven = i % 2 === 0}
<li animate:flip={{ duration: 120 }} class:even={isEven}>
{@render badge(item.label, item.active)}
</li>
{:else}
<li>No items found</li>
{/each}
</ul>
{#await loadPromise}
<p>Loading...</p>
{:then data}
<div>{@html data.markup}</div>
{:catch err}
<p class="error">{err.message}</p>
{/await}
{#key count}
<svelte:element this={tag} bind:this={el}>Keyed</svelte:element>
{/key}
<pre>  exact
    preformatted
  <!-- comment inside pre -->
</pre>
<textarea>  keep {query}
    indent  </textarea>
<slot name="footer"><span>Default footer</span></slot>
</main>
<style>
.shell { display: grid; gap: 1rem; }
.badge { font-weight: 600; }
</style>`

@(private = "file")
FIXTURE_AWAIT_AND_EACH_FORMS :: `<script>
let items = [1, 2, 3];
let p1 = Promise.resolve('ok');
let p2 = Promise.reject(new Error('boom'));
</script>
<div>
{#each items, idx}
<span>{idx}</span>
{/each}
{#await p1 then val}
<p>{val}</p>
{:catch err}
<p>{err}</p>
{/await}
{#await p2 catch err}
<p>{err}</p>
{/await}
{#await p1}
<p>Pending only</p>
{/await}
{@debug items, p1}
</div>`

@(private = "file")
FIXTURE_IGNORE_AND_COMMENTS :: `<!-- top banner -->
<script>
const a = 1;
</script>

<!-- template intro -->
<div class="box">
<!-- mimir-fmt-ignore -->
<div   b='2'   a = "1" ><span  x="y"><!-- inside ignored elem -->  raw  </span></div>
<!-- mimir-fmt-ignore -->
{#if   ok  }<p  class='raw'>  <!-- inside ignored if -->  kept  </p>{/if}
<p>Hello <!-- inline comment --> world and foo<!-- glued -->bar.</p>
<!-- trailing comment -->
</div>

<!-- mimir-fmt-ignore -->
<style>
.raw   {   color:   red;  }
</style>`

// =============================================================================
// Test Helpers
// =============================================================================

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
expect_reparse_clean :: proc(t: ^testing.T, a: ^arena.Arena, formatted: string) -> ^svelte.Document {
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)

	a_ptr := (^arena.Arena)(rawptr(a))
	res := svelte.parse_string(a_ptr, formatted, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
	testing.expect(t, !res.has_errors && !res.oom_hit && res.doc != nil)
	testing.expect_value(t, len(bag.items), 0)
	return res.doc
}

@(private = "file")
collect_svelte_signature :: proc(nodes: []svelte.Node, sb: ^strings.Builder) {
	for child in nodes {
		#partial switch n in child {
		case ^svelte.Comment:
			if n != nil {
				strings.write_string(sb, "C(")
				strings.write_string(sb, n.data)
				strings.write_string(sb, ");")
			}
		case ^svelte.Element:
			if n != nil {
				strings.write_string(sb, "E(")
				strings.write_string(sb, n.lower_tag_name)
				strings.write_string(sb, ")[")
				collect_svelte_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Component:
			if n != nil {
				strings.write_string(sb, "Comp(")
				strings.write_string(sb, n.name)
				strings.write_string(sb, ")[")
				collect_svelte_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Svelte_Element:
			if n != nil {
				strings.write_string(sb, "SE(")
				strings.write_string(sb, n.tag_name)
				strings.write_string(sb, ")[")
				collect_svelte_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Slot_Element:
			if n != nil {
				strings.write_string(sb, "Slot[")
				collect_svelte_signature(n.children, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Expression_Tag:
			if n != nil {
				strings.write_string(sb, "Expr;")
			}
		case ^svelte.Html_Tag:
			if n != nil {
				strings.write_string(sb, "Html;")
			}
		case ^svelte.Const_Tag:
			if n != nil {
				strings.write_string(sb, "Const;")
			}
		case ^svelte.Let_Tag:
			if n != nil {
				strings.write_string(sb, "Let;")
			}
		case ^svelte.Render_Tag:
			if n != nil {
				strings.write_string(sb, "Render;")
			}
		case ^svelte.Debug_Tag:
			if n != nil {
				strings.write_string(sb, "Debug(")
				for id, i in n.identifiers {
					if i > 0 {
						strings.write_byte(sb, ',')
					}
					strings.write_string(sb, id.name)
				}
				strings.write_string(sb, ");")
			}
		case ^svelte.If_Block:
			if n != nil {
				strings.write_string(sb, "If[")
				collect_svelte_signature(n.consequent, sb)
				strings.write_string(sb, "|")
				collect_svelte_signature(n.alternate, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Each_Block:
			if n != nil {
				strings.write_string(sb, "Each[")
				collect_svelte_signature(n.body, sb)
				strings.write_string(sb, "|")
				collect_svelte_signature(n.fallback, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Await_Block:
			if n != nil {
				strings.write_string(sb, "Await[")
				collect_svelte_signature(n.pending, sb)
				strings.write_string(sb, "|")
				collect_svelte_signature(n.then_body, sb)
				strings.write_string(sb, "|")
				collect_svelte_signature(n.catch_body, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Key_Block:
			if n != nil {
				strings.write_string(sb, "Key[")
				collect_svelte_signature(n.body, sb)
				strings.write_string(sb, "];")
			}
		case ^svelte.Snippet_Block:
			if n != nil {
				strings.write_string(sb, "Snippet(")
				strings.write_string(sb, n.name)
				strings.write_string(sb, ")[")
				collect_svelte_signature(n.body, sb)
				strings.write_string(sb, "];")
			}
		}
	}
}

@(private = "file")
assert_svelte_structure_equal :: proc(t: ^testing.T, a_src: string, b_src: string, alloc: mem.Allocator) {
	arena_a := make_test_arena(t)
	defer arena.destroy(&arena_a)
	doc_a := expect_reparse_clean(t, &arena_a, a_src)

	arena_b := make_test_arena(t)
	defer arena.destroy(&arena_b)
	doc_b := expect_reparse_clean(t, &arena_b, b_src)

	testing.expect_value(t, doc_b.module_script != nil, doc_a.module_script != nil)
	testing.expect_value(t, doc_b.instance_script != nil, doc_a.instance_script != nil)
	testing.expect_value(t, doc_b.style != nil, doc_a.style != nil)

	sb_a, err_a := strings.builder_make(alloc)
	testing.expect_value(t, err_a, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb_a)

	sb_b, err_b := strings.builder_make(alloc)
	testing.expect_value(t, err_b, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb_b)

	collect_svelte_signature(doc_a.children, &sb_a)
	collect_svelte_signature(doc_b.children, &sb_b)

	testing.expect_value(t, strings.to_string(sb_b), strings.to_string(sb_a))
}

@(private = "file")
assert_idempotent :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options,
	embedded: ir.Embedded_Hook = {},
	alloc: mem.Allocator = context.allocator,
) -> string {
	r1 := format_svelte(src, opts, embedded, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	testing.expect(t, r1.ok)
	testing.expect(t, !r1.skipped_syntax_error)
	testing.expect_value(t, r1.comments_in, r1.comments_out)

	r2 := format_svelte(r1.output, opts, embedded, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	defer delete(r2.output, alloc)
	testing.expect(t, r2.ok)
	testing.expect_value(t, r2.output, r1.output)
	testing.expect(t, !r2.changed)
	return r1.output
}

// =============================================================================
// 1. Realistic Svelte 5 Component Formatting & Round-Trip
// =============================================================================

@(test)
test_svelte5_full_component_and_roundtrip :: proc(t: ^testing.T) {
	alloc := context.allocator

	out := assert_idempotent(t, FIXTURE_SVELTE5_COMPONENT, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	assert_svelte_structure_equal(t, FIXTURE_SVELTE5_COMPONENT, out, alloc)

	// Top-level `<script module>`, `<script>`, template, and `<style>` are separated by blank lines.
	testing.expect(t, strings.contains(out, "</script>\n\n<script lang=\"ts\">"))
	testing.expect(t, strings.contains(out, "</script>\n\n<svelte:head>"))
	testing.expect(t, strings.contains(out, "</main>\n\n<style>"))

	// Svelte 5 runes, snippets, directives, spread, shorthand, attach, and blocks all preserved cleanly.
	testing.expect(t, strings.contains(out, "{#snippet badge(label: string, active: boolean)}"))
	testing.expect(t, strings.contains(out, "{@attach tooltip(title)}"))
	testing.expect(t, strings.contains(out, "{@const isEven = i % 2 === 0}"))
	testing.expect(t, strings.contains(out, "{@render badge(item.label, item.active)}"))
	testing.expect(t, strings.contains(out, "{@html data.markup}"))
	testing.expect(t, strings.contains(out, "{#each items as item, i (item.id)}"))
	testing.expect(t, strings.contains(out, "{:else if count > 0}"))
	testing.expect(t, strings.contains(out, "{#await loadPromise}"))
	testing.expect(t, strings.contains(out, "{:then data}"))
	testing.expect(t, strings.contains(out, "{:catch err}"))
	testing.expect(t, strings.contains(out, "{#key count}"))
	testing.expect(t, strings.contains(out, "bind:value={query}"))
	testing.expect(t, strings.contains(out, "use:focus={true}"))
	testing.expect(t, strings.contains(out, "style:color={accent}"))
	testing.expect(t, strings.contains(out, "style:border|important=\"1px solid red\""))
	testing.expect(t, strings.contains(out, "on:click|preventDefault={increment}"))
	testing.expect(t, strings.contains(out, "transition:fade|global={{ duration: 150 }}"))
	testing.expect(t, strings.contains(out, "{title}"))
	testing.expect(t, strings.contains(out, "{...rest}"))
	testing.expect(t, strings.contains(out, "animate:flip={{ duration: 120 }}"))

	// Inline whitespace safety: no space before `.`, adjacent spans stay adjacent, inline `{#if}` tight.
	testing.expect(t, strings.contains(out, "<strong>{count}</strong>."))
	testing.expect(t, strings.contains(out, "<span>{count}</span><span>{doubled}</span>"))
	testing.expect(t, strings.contains(out, "You have {count} {#if count === 1}item{:else}items{/if}."))
	testing.expect(t, strings.contains(out, "{{ a: 1 }}"))

	// Verbatim `<pre>` and `<textarea>`.
	testing.expect(t, strings.contains(out, "<pre>  exact\n    preformatted\n  <!-- comment inside pre -->\n</pre>"))
	testing.expect(t, strings.contains(out, "<textarea>  keep {query}\n    indent  </textarea>"))
}

@(test)
test_await_shorthand_and_each_no_as_forms :: proc(t: ^testing.T) {
	alloc := context.allocator

	out := assert_idempotent(t, FIXTURE_AWAIT_AND_EACH_FORMS, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	assert_svelte_structure_equal(t, FIXTURE_AWAIT_AND_EACH_FORMS, out, alloc)

	testing.expect(t, strings.contains(out, "{#each items, idx}"))
	testing.expect(t, strings.contains(out, "{#await p1 then val}"))
	testing.expect(t, strings.contains(out, "{#await p2 catch err}"))
	testing.expect(t, strings.contains(out, "{#await p1}\n    <p>Pending only</p>\n  {/await}"))
	testing.expect(t, strings.contains(out, "{@debug items, p1}"))
}

// =============================================================================
// 2. HTML5 Inline Whitespace Sensitivity & Bracket-Hugging
// =============================================================================

@(test)
test_inline_whitespace_sensitivity_and_hugging :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Narrow line_width = 40 must wrap the long `<a>` attribute via bracket-hugging WITHOUT inserting a space before `.`.
	narrow_opts := ir.DEFAULT_FORMAT_OPTIONS
	narrow_opts.line_width = 40

	src_link := `<p>See <a href="https://example.com/very/long/url">docs</a>.</p>`
	out_link := assert_idempotent(t, src_link, narrow_opts, {}, alloc)
	defer delete(out_link, alloc)
	expected_link := `<p>
  See
  <a
    href="https://example.com/very/long/url"
    >docs</a
  >.
</p>
`
	testing.expect_value(t, out_link, expected_link)

	// Re-parse formatted link and verify zero whitespace inside `<a>` and zero space before `.`.
	link_arena := make_test_arena(t)
	defer arena.destroy(&link_arena)
	link_doc := expect_reparse_clean(t, &link_arena, out_link)
	p_elem := link_doc.children[0].(^svelte.Element)
	testing.expect_value(t, p_elem.lower_tag_name, "p")
	testing.expect_value(t, len(p_elem.children), 3)
	a_elem := p_elem.children[1].(^svelte.Element)
	testing.expect_value(t, a_elem.lower_tag_name, "a")
	testing.expect_value(t, len(a_elem.children), 1)
	testing.expect_value(t, a_elem.children[0].(^svelte.Text).raw, "docs")
	after_text := p_elem.children[2].(^svelte.Text).raw
	testing.expect(t, strings.has_prefix(after_text, "."))

	// Adjacent inline elements with expressions stay glued without space.
	src_adj := `<p><span>{a}</span><span>{b}</span></p>`
	out_adj := assert_idempotent(t, src_adj, narrow_opts, {}, alloc)
	defer delete(out_adj, alloc)
	testing.expect(t, strings.contains(out_adj, "<span>{a}</span><span>{b}</span>"))

	// Inline `{count}` inside `<strong>` before `.` never gains a space before `.`.
	src_count := `<p>Count: <strong>{count}</strong>.</p>`
	out_count := assert_idempotent(t, src_count, narrow_opts, {}, alloc)
	defer delete(out_count, alloc)
	testing.expect(t, strings.contains(out_count, "<strong>{count}</strong>."))

	// Preformatted `<pre>` preserved verbatim even at narrow line width.
	src_pre :: "<pre>\n  line 1\n    indented  {x}\n</pre>"
	out_pre := assert_idempotent(t, src_pre, narrow_opts, {}, alloc)
	defer delete(out_pre, alloc)
	testing.expect_value(t, out_pre, src_pre + "\n")
}

// =============================================================================
// 3. Top-Level Ordering Preservation
// =============================================================================

@(test)
test_top_level_source_order_preserved :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Template first, then `<script>`, then `<style>`.
	src := "<h1>Title</h1>\n<script>\nlet x = 1;\n</script>\n<style>\nh1 { color: red; }\n</style>"
	out := assert_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	h1_idx := strings.index(out, "<h1>Title</h1>")
	sc_idx := strings.index(out, "<script>")
	st_idx := strings.index(out, "<style>")
	testing.expect(t, h1_idx >= 0 && sc_idx > h1_idx && st_idx > sc_idx)
	testing.expect(t, strings.contains(out, "<h1>Title</h1>\n\n<script>"))
	testing.expect(t, strings.contains(out, "</script>\n\n<style>"))
}

// =============================================================================
// 4. Embedded Hook Delegation (`<script>`, `<style>`, `{expr}`, Fallbacks)
// =============================================================================

@(private = "file")
Mock_Hook_State :: struct {
	ts_calls:        int,
	js_calls:        int,
	css_calls:       int,
	other_calls:     int,
	last_line_width: u16,
	fail_all:        bool,
	corrupt_braces:  bool,
}

@(private = "file")
mock_embedded_hook :: proc(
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
	st.last_line_width = opts.line_width
	#partial switch lang {
	case .TS:
		st.ts_calls += 1
	case .JS:
		st.js_calls += 1
	case .CSS:
		st.css_calls += 1
	case:
		st.other_calls += 1
	}

	if st.fail_all {
		return "", false
	}
	if st.corrupt_braces {
		res, err := arena.alloc_string(a, "{{broken")
		return res, err == nil
	}

	trimmed := strings.trim_space(src)
	if lang == .CSS {
		// Simulate a CSS formatter normalizing spacing + outputting at column 0 regardless of input indent.
		if trimmed == "p{color:red}" || strings.contains(trimmed, "color: red;") {
			res, err := arena.alloc_string(a, "p {\n  color: red;\n}\n")
			return res, err == nil
		}
		res, err := arena.alloc_string(a, trimmed)
		return res, err == nil
	}

	// Simulate a JS/TS statement formatter adding a trailing `;\n` and normalizing `a+b` -> `a + b`.
	if trimmed == "(a+b)" || trimmed == "(a + b)" {
		res, err := arena.alloc_string(a, "(a + b);\n")
		return res, err == nil
	}
	if trimmed == "({ a: 1 })" || trimmed == "({a:1})" {
		res, err := arena.alloc_string(a, "({ a: 1 });\n")
		return res, err == nil
	}
	if trimmed == "const x=a+b" || trimmed == "const x = a + b" {
		res, err := arena.alloc_string(a, "const x = a + b;\n")
		return res, err == nil
	}
	if trimmed == "function foo(a:string) {}" || trimmed == "function foo(a: string) {}" {
		res, err := arena.alloc_string(a, "function foo(a: string) {}\n")
		return res, err == nil
	}
	if trimmed == "let x=1" || trimmed == "let x = 1;" {
		res, err := arena.alloc_string(a, "let x = 1;\n")
		return res, err == nil
	}
	if trimmed == "const y:number=2" || trimmed == "const y: number = 2;" {
		res, err := arena.alloc_string(a, "const y: number = 2;\n")
		return res, err == nil
	}

	res, err := arena.alloc_string(a, trimmed)
	return res, err == nil
}

@(test)
test_embedded_hook_dispatch_and_expr_formatting :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. `<script lang="ts">` -> `.TS`, `<style>` -> `.CSS`, `{expr}` -> `.TS` (strip `;`, keep `{ a: 1 }` balanced),
	//    `{#snippet foo(a:string)}` -> formatted cleanly!
	src_ts := `<script lang="ts">const y:number=2</script>
{#snippet foo(a:string)}
{@const x=a+b}
<p>{a+b} and { {a:1} }</p>
{/snippet}
<style>p{color:red}</style>`

	state := Mock_Hook_State{}
	hook := ir.Embedded_Hook{proc_ = mock_embedded_hook, user_data = &state}
	out_ts := assert_idempotent(t, src_ts, ir.DEFAULT_FORMAT_OPTIONS, hook, alloc)
	defer delete(out_ts, alloc)

	testing.expect(t, state.ts_calls >= 4)
	testing.expect_value(t, state.js_calls, 0)
	testing.expect(t, state.css_calls >= 1)
	testing.expect_value(t, state.other_calls, 0)

	testing.expect(t, strings.contains(out_ts, "<script lang=\"ts\">\n  const y: number = 2;\n</script>"))
	testing.expect(t, strings.contains(out_ts, "{#snippet foo(a: string)}"))
	testing.expect(t, strings.contains(out_ts, "{@const x = a + b}"))
	testing.expect(t, strings.contains(out_ts, "<p>{a + b} and {{ a: 1 }}</p>"))
	testing.expect(t, !strings.contains(out_ts, "{a + b;}"))
	testing.expect(t, strings.contains(out_ts, "<style>\n  p {\n    color: red;\n  }\n</style>"))
	assert_svelte_structure_equal(t, src_ts, out_ts, alloc)

	// 2. Plain `<script>` -> `.JS`, `<style lang="scss">` stays verbatim (hook NOT called for SCSS!).
	src_js_scss := "<script>let x=1</script>\n<p>{x}</p>\n<style lang=\"scss\">$c: red; p { color: $c; }</style>"
	state2 := Mock_Hook_State{}
	hook2 := ir.Embedded_Hook{proc_ = mock_embedded_hook, user_data = &state2}
	out_js := assert_idempotent(t, src_js_scss, ir.DEFAULT_FORMAT_OPTIONS, hook2, alloc)
	defer delete(out_js, alloc)

	testing.expect(t, state2.js_calls >= 1)
	testing.expect_value(t, state2.ts_calls, 0)
	testing.expect_value(t, state2.css_calls, 0)
	testing.expect(t, strings.contains(out_js, "<script>\n  let x = 1;\n</script>"))
	testing.expect(t, strings.contains(out_js, "<style lang=\"scss\">$c: red; p { color: $c; }</style>"))

	// 3. Hook returning `!ok` preserves `<script>`, `<style>`, and `{expr}` verbatim (zero code loss).
	state_fail := Mock_Hook_State{fail_all = true}
	hook_fail := ir.Embedded_Hook{proc_ = mock_embedded_hook, user_data = &state_fail}
	out_fail := assert_idempotent(t, src_ts, ir.DEFAULT_FORMAT_OPTIONS, hook_fail, alloc)
	defer delete(out_fail, alloc)
	testing.expect(t, strings.contains(out_fail, "<script lang=\"ts\">const y:number=2</script>"))
	testing.expect(t, strings.contains(out_fail, "<style>p{color:red}</style>"))
	testing.expect(t, strings.contains(out_fail, "{a+b}"))

	// 4. Hook returning unbalanced braces falls back safely to original trimmed expression.
	state_bad := Mock_Hook_State{corrupt_braces = true}
	hook_bad := ir.Embedded_Hook{proc_ = mock_embedded_hook, user_data = &state_bad}
	r_bad := format_svelte("<p>{a+b}</p>", ir.DEFAULT_FORMAT_OPTIONS, hook_bad, nil, nil, sp.SOURCE_ID_FIRST, alloc)
	defer delete(r_bad.output, alloc)
	testing.expect(t, r_bad.ok)
	testing.expect_value(t, r_bad.output, "<p>{a+b}</p>\n")
}

// =============================================================================
// 5. Comments, `<!-- mimir-fmt-ignore -->` & Comment-Loss Guard
// =============================================================================

@(test)
test_comments_and_mimir_fmt_ignore :: proc(t: ^testing.T) {
	alloc := context.allocator

	out := assert_idempotent(t, FIXTURE_IGNORE_AND_COMMENTS, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)

	assert_svelte_structure_equal(t, FIXTURE_IGNORE_AND_COMMENTS, out, alloc)

	// Ignored element, ignored `{#if}` block, and ignored `<style>` remain 100% verbatim.
	testing.expect(t, strings.contains(out, `<div   b='2'   a = "1" ><span  x="y"><!-- inside ignored elem -->  raw  </span></div>`))
	testing.expect(t, strings.contains(out, `{#if   ok  }<p  class='raw'>  <!-- inside ignored if -->  kept  </p>{/if}`))
	testing.expect(t, strings.contains(out, ".raw   {   color:   red;  }"))

	// All inline & block comments preserved verbatim.
	testing.expect(t, strings.contains(out, "<!-- top banner -->"))
	testing.expect(t, strings.contains(out, "<!-- template intro -->"))
	testing.expect(t, strings.contains(out, "<!-- inline comment -->"))
	testing.expect(t, strings.contains(out, "foo<!-- glued -->bar."))
	testing.expect(t, strings.contains(out, "<!-- trailing comment -->"))

	// Direct guard test: comment count mismatch emits `ir.DIAG_F_COMMENT_LOSS`.
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, alloc)
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	ok := check_comment_preservation(3, 2, &bag, sp.SOURCE_ID_FIRST)
	testing.expect(t, !ok)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, ir.DIAG_F_COMMENT_LOSS)
}

// =============================================================================
// 6. Attribute Wrapping & Quoted Expression Preservation
// =============================================================================

@(test)
test_long_attribute_wrapping_and_quoted_expr :: proc(t: ^testing.T) {
	alloc := context.allocator

	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 50

	src := `<MyButton {label} {...props} bind:value={val} class:active={isActive} on:click|preventDefault={submit} {@attach tip(msg)} title="{expr}" />`
	out := assert_idempotent(t, src, opts, {}, alloc)
	defer delete(out, alloc)

	// Long tag wraps each attribute onto its own indented line and preserves `title="{expr}"` quotes!
	testing.expect(t, strings.contains(out, "<MyButton\n"))
	testing.expect(t, strings.contains(out, "\n  {label}\n"))
	testing.expect(t, strings.contains(out, "\n  {...props}\n"))
	testing.expect(t, strings.contains(out, "\n  bind:value={val}\n"))
	testing.expect(t, strings.contains(out, "\n  class:active={isActive}\n"))
	testing.expect(t, strings.contains(out, "\n  on:click|preventDefault={submit}\n"))
	testing.expect(t, strings.contains(out, "\n  {@attach tip(msg)}\n"))
	testing.expect(t, strings.contains(out, "\n  title=\"{expr}\"\n/>"))
	assert_svelte_structure_equal(t, src, out, alloc)
}

// =============================================================================
// 7. Strict Idempotency Option Matrix
// =============================================================================

@(test)
test_idempotency_option_matrix :: proc(t: ^testing.T) {
	alloc := context.allocator

	fixtures := []string{
		FIXTURE_SVELTE5_COMPONENT,
		FIXTURE_AWAIT_AND_EACH_FORMS,
		FIXTURE_IGNORE_AND_COMMENTS,
	}
	ws_modes := []ir.Html_Whitespace_Mode{.Css, .Strict, .Ignore}
	indent_styles := []ir.Indent_Style{.Space, .Tab}
	widths := []u16{40, 100}

	for src in fixtures {
		for ws in ws_modes {
			for ind in indent_styles {
				for w in widths {
					opts := ir.DEFAULT_FORMAT_OPTIONS
					opts.html_whitespace = ws
					opts.indent_style = ind
					opts.line_width = w

					out := assert_idempotent(t, src, opts, {}, alloc)
					defer delete(out, alloc)

					// Every formatted output must re-parse cleanly with 0 diagnostics.
					check_arena := make_test_arena(t)
					_ = expect_reparse_clean(t, &check_arena, out)
					arena.destroy(&check_arena)
				}
			}
		}
	}
}

// =============================================================================
// 8. Syntax-Error Safety & Arena Output Allocation (Zero Implicit Allocator)
// =============================================================================

@(test)
test_syntax_error_safety_and_diag_cloning :: proc(t: ^testing.T) {
	alloc := context.allocator

	bad_inputs := []string{
		"{#if cond}<p>Unclosed block</p>",
		"<div class=\"unclosed\"><span>broken</div>",
		"{@render }",
		"<script>const = ;</script><p>hi</p>",
	}

	for bad in bad_inputs {
		bag: diag.Diag_Bag
		bag_err := diag.bag_init(&bag, {}, alloc)
		testing.expect_value(t, bag_err, mem.Allocator_Error.None)

		res := format_svelte(bad, ir.DEFAULT_FORMAT_OPTIONS, {}, nil, &bag, sp.SOURCE_ID_FIRST, alloc)
		testing.expect(t, !res.ok)
		testing.expect(t, res.skipped_syntax_error)
		testing.expect_value(t, len(res.output), 0)
		testing.expect(t, len(bag.items) > 0)

		// Verify cloned diagnostic strings remain valid after formatter scratch arena was destroyed.
		for d in bag.items {
			testing.expect(t, len(d.tag) > 0)
		}
		diag.bag_destroy(&bag)
	}
}

@(test)
test_arena_output_zero_implicit_context_alloc :: proc(t: ^testing.T) {
	out_arena := make_test_arena(t)
	defer arena.destroy(&out_arena)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	res := format_svelte(
		FIXTURE_SVELTE5_COMPONENT,
		ir.DEFAULT_FORMAT_OPTIONS,
		{},
		&out_arena,
		nil,
		sp.SOURCE_ID_FIRST,
		runtime.panic_allocator(),
	)
	testing.expect(t, res.ok)
	testing.expect(t, !res.skipped_syntax_error)
	testing.expect(t, len(res.output) > 0)
	testing.expect_value(t, res.comments_in, res.comments_out)
}

// =============================================================================
// 9. Boundary Whitespace Ergonomics, Consistent Blank Lines & Self-Closing Voids
// =============================================================================

@(test)
test_boundary_ws_ui_and_standalone_inline_svelte :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Collapsed UI `<button>` trims boundary newline whitespace in `.Css`.
	btn_src := `<button class="submit-btn" type="submit" disabled={!canSubmit}>
  Add
</button>`
	out_btn := assert_idempotent(t, btn_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_btn, alloc)
	testing.expect_value(t, out_btn, "<button class=\"submit-btn\" type=\"submit\" disabled={!canSubmit}>Add</button>\n")

	// 2. Standalone inline `<span>` with multiline indentation trims boundary newline whitespace.
	span_src := `<span class="remaining">
  {stats.active} {stats.active === 1 ? "task" : "tasks"} left
</span>`
	out_span := assert_idempotent(t, span_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_span, alloc)
	testing.expect_value(
		t,
		out_span,
		"<span class=\"remaining\">{stats.active} {stats.active === 1 ? \"task\" : \"tasks\"} left</span>\n",
	)

	// 3. Standalone inline `<span>` inside flex/footer alongside `<button>` separated by blank line.
	footer_src := `<footer class="footer">
  <span class="remaining">
    {stats.active} {stats.active === 1 ? "task" : "tasks"} left
  </span>

  <button class="clear-btn" onclick={onClear}>
    Clear completed
  </button>
</footer>`
	out_footer := assert_idempotent(t, footer_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_footer, alloc)
	expected_footer := `<footer class="footer">
  <span class="remaining">{stats.active} {stats.active === 1 ? "task" : "tasks"} left</span>

  <button class="clear-btn" onclick={onClear}>Clear completed</button>
</footer>
`
	testing.expect_value(t, out_footer, expected_footer)

	// 4. Explicit horizontal space inside standalone `<span>` is preserved & idempotent across widths.
	horiz_src := `<span class="twenty-one-char-name"> x </span>`
	for w in u16(38) ..= u16(50) {
		opts_w := ir.DEFAULT_FORMAT_OPTIONS
		opts_w.line_width = w
		out_h := assert_idempotent(t, horiz_src, opts_w, {}, alloc)
		testing.expect(t, strings.contains(out_h, "> x <"))
		delete(out_h, alloc)
	}

	// 5. Running prose preserves inline whitespace boundaries.
	prose1 := `<p>Hello <a href="/">world</a>!</p>`
	out_p1 := assert_idempotent(t, prose1, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p1, alloc)
	testing.expect_value(t, out_p1, "<p>Hello <a href=\"/\">world</a>!</p>\n")

	prose2 := "<p>Click <a href=\"/\">\n  here\n</a> now</p>"
	out_p2 := assert_idempotent(t, prose2, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p2, alloc)
	testing.expect_value(t, out_p2, "<p>Click <a href=\"/\"> here </a> now</p>\n")

	prose3 := "<p>a<span>\n  b\n</span>c</p>"
	out_p3 := assert_idempotent(t, prose3, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_p3, alloc)
	testing.expect_value(t, out_p3, "<p>a<span> b </span>c</p>\n")

	glued_spans := "<div><span>a</span><span>\n  b\n</span></div>"
	out_glued := assert_idempotent(t, glued_spans, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_glued, alloc)
	testing.expect_value(t, out_glued, "<div><span>a</span><span> b </span></div>\n")

	// 6. `html_whitespace = .Strict` preserves boundary whitespace strictly.
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	out_btn_strict := assert_idempotent(t, btn_src, opts_strict, {}, alloc)
	defer delete(out_btn_strict, alloc)
	testing.expect_value(t, out_btn_strict, "<button class=\"submit-btn\" type=\"submit\" disabled={!canSubmit}> Add </button>\n")

	out_span_strict := assert_idempotent(t, span_src, opts_strict, {}, alloc)
	defer delete(out_span_strict, alloc)
	testing.expect_value(
		t,
		out_span_strict,
		"<span class=\"remaining\"> {stats.active} {stats.active === 1 ? \"task\" : \"tasks\"} left </span>\n",
	)
}

@(test)
test_consistent_sibling_blank_lines_svelte :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Blank line between `<TaskForm />` and `<FilterBar />`, and between `<FilterBar />` and `{#if}`.
	app_src :: `<main>
  <TaskForm onAdd={addTask} />

  <FilterBar {filter} {stats} onFilter={setFilter} />

  {#if filteredTasks.length === 0}
    <p>No tasks yet</p>
  {/if}
</main>`
	out_app := assert_idempotent(t, app_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_app, alloc)
	testing.expect_value(t, out_app, app_src + "\n")

	// 2. Blank lines between `<input />`, `{#if}`, `<span>`, and `<button class="delete-btn">`.
	item_src := `<li class="task-item">
  <input type="checkbox" checked={task.done} />

  {#if editing}
    <input class="edit-input" type="text" bind:value={editText} />
  {:else}
    <span class="title">
      {task.title}
    </span>
  {/if}

  <span class="meta">
    {task.createdAt}
  </span>



  <button class="delete-btn" onclick={onDelete}>
    Delete
  </button>
</li>`
	out_item := assert_idempotent(t, item_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_item, alloc)
	expected_item := `<li class="task-item">
  <input type="checkbox" checked={task.done} />

  {#if editing}
    <input class="edit-input" type="text" bind:value={editText} />
  {:else}
    <span class="title">{task.title}</span>
  {/if}

  <span class="meta">{task.createdAt}</span>

  <button class="delete-btn" onclick={onDelete}>Delete</button>
</li>
`
	testing.expect_value(t, out_item, expected_item)

	// 3. 0 blank lines stays 0 blank lines; 3+ blank lines collapse to 1 across Svelte blocks/tags.
	mixed_src := `<div>
  <p>One</p>
  <p>Two</p>
  {#if show}
    <p>Shown</p>
  {/if}



  <!-- comment -->



  {@render badge()}



  {@html raw}
</div>`
	out_mixed := assert_idempotent(t, mixed_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_mixed, alloc)
	expected_mixed := `<div>
  <p>One</p>
  <p>Two</p>
  {#if show}
    <p>Shown</p>
  {/if}

  <!-- comment -->

  {@render badge()}

  {@html raw}
</div>
`
	testing.expect_value(t, out_mixed, expected_mixed)
}

@(test)
test_uniform_self_closing_void_elements_svelte :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Single-line void elements (with or without `/` in input) uniformly emit ` />`.
	src := `<div>
  <input class="edit-input" type="text">
  <input class="other-input" type="text" />
  <br>
  <br/>
  <hr>
  <img src="/logo.png" alt="Logo">
</div>`
	out := assert_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out, alloc)
	testing.expect(t, strings.contains(out, `<input class="edit-input" type="text" />`))
	testing.expect(t, strings.contains(out, `<input class="other-input" type="text" />`))
	testing.expect(t, strings.contains(out, "<br />"))
	testing.expect(t, strings.contains(out, "<hr />"))
	testing.expect(t, strings.contains(out, `<img src="/logo.png" alt="Logo" />`))
	testing.expect(t, !strings.contains(out, "//>"))
	testing.expect(t, !strings.contains(out, "<br/>"))
	assert_svelte_structure_equal(t, src, out, alloc)

	// Multi-line attributes on void `<input>` align closing `/>` cleanly like components.
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 40
	multi_src := `<input class="edit-input" type="text" bind:value={editText} placeholder="Edit task" required />`
	out_multi := assert_idempotent(t, multi_src, narrow, {}, alloc)
	defer delete(out_multi, alloc)
	expected_multi := `<input
  class="edit-input"
  type="text"
  bind:value={editText}
  placeholder="Edit task"
  required
/>
`
	testing.expect_value(t, out_multi, expected_multi)
	testing.expect(t, !strings.contains(out_multi, "//>"))
}

// =============================================================================
// 10. Sibling Component Stacking vs Inline Prose Preservation
// =============================================================================

@(test)
test_sibling_components_stack_vertically_in_blocks_svelte :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Exact production repro: sibling components inside `{#if}` MUST stay stacked vertically.
	repro_src :: `{#if showLabs}
  <ModernShowcase tasks={taskStore.visibleTasks} />
  <AiTraps label="demo" />
{/if}`
	out_repro := assert_idempotent(t, repro_src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_repro, alloc)
	testing.expect_value(t, out_repro, repro_src + "\n")

	// 2. Single-line space-separated sibling components in `{#if}` and `<div>` stack vertically.
	if_spaced :: "{#if showLabs}\n  <A /> <B />\n{/if}"
	out_if_spaced := assert_idempotent(t, if_spaced, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_if_spaced, alloc)
	testing.expect_value(t, out_if_spaced, "{#if showLabs}\n  <A />\n  <B />\n{/if}\n")

	div_spaced :: `<div><A /> <B /></div>`
	out_div_spaced := assert_idempotent(t, div_spaced, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_div_spaced, alloc)
	testing.expect_value(t, out_div_spaced, "<div>\n  <A />\n  <B />\n</div>\n")

	// 3. Component with children + self-closing sibling stays stacked vertically.
	card_footer :: "<Card>hi</Card>\n<Footer />"
	out_cf := assert_idempotent(t, card_footer, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_cf, alloc)
	testing.expect_value(t, out_cf, "<Card>hi</Card>\n<Footer />\n")

	// 4. `<svelte:component>` and nested component containers stack siblings cleanly.
	dyn_comp :: "<div>\n  <svelte:component this={Current} />\n  <AiTraps label=\"demo\" />\n</div>"
	out_dyn := assert_idempotent(t, dyn_comp, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_dyn, alloc)
	testing.expect_value(t, out_dyn, dyn_comp + "\n")

	nested_comp :: "<Layout>\n  <Header /> <Hero />\n</Layout>"
	out_nested := assert_idempotent(t, nested_comp, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_nested, alloc)
	testing.expect_value(t, out_nested, "<Layout>\n  <Header />\n  <Hero />\n</Layout>\n")

	// 5. Mixed block container: sibling components + inline element separated by newline preserve breaks.
	mixed_block :: "<div>\n  <CompA />\n  <CompB />\n  <span class=\"meta\">Note</span>\n</div>"
	out_mixed := assert_idempotent(t, mixed_block, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
	defer delete(out_mixed, alloc)
	testing.expect_value(t, out_mixed, mixed_block + "\n")

	// 6. Genuine inline component usage in prose / phrasing contexts stays inline.
	inline_cases := [?]string{
		"<p>Hello <Badge /> world</p>\n",
		"<button><Icon /> Save</button>\n",
		"<button><IconA /> <IconB /></button>\n",
		"<span><IconA /> <IconB /></span>\n",
		"Click <Link>here</Link> now\n",
		"<p>See <Link>here</Link>.</p>\n",
		"<p>Hello <BadgeA /> <BadgeB /> world</p>\n",
	}
	for src in inline_cases {
		out := assert_idempotent(t, src, ir.DEFAULT_FORMAT_OPTIONS, {}, alloc)
		testing.expect_value(t, out, src)
		delete(out, alloc)
	}

	// 7. Zero-whitespace `<A /><B />` under `.Css` and `.Strict` MUST NOT invent whitespace!
	zero_ws_cases := [?]string{
		`<A /><B />`,
		`<div><A /><B /></div>`,
		"{#if ok}\n  <A /><B />\n{/if}",
	}
	for ws in ([2]ir.Html_Whitespace_Mode{.Css, .Strict}) {
		opts := ir.DEFAULT_FORMAT_OPTIONS
		opts.html_whitespace = ws
		for src in zero_ws_cases {
			out := assert_idempotent(t, src, opts, {}, alloc)
			testing.expect(t, strings.contains(out, "<A /><B />"))
			delete(out, alloc)
		}
	}

	// 8. `html_whitespace = .Strict` respects strict whitespace sensitivity (no invented edge whitespace).
	opts_strict := ir.DEFAULT_FORMAT_OPTIONS
	opts_strict.html_whitespace = .Strict
	out_strict_div := assert_idempotent(t, `<div><A /> <B /></div>`, opts_strict, {}, alloc)
	defer delete(out_strict_div, alloc)
	testing.expect_value(t, out_strict_div, "<div><A /> <B /></div>\n")
}
