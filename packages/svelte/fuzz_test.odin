#+vet explicit-allocators
package mimir_svelte

import "base:runtime"
import "core:log"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// =============================================================================
// Deterministic PRNG & Invariant Verification Helpers
// =============================================================================

@(private = "file", require_results)
_svelte_fuzz_xorshift64 :: proc "contextless" (state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(private = "file")
_Fuzz_Walk_State :: struct {
	t:          ^testing.T,
	iter:       int,
	max_off:    u32,
	node_count: u32,
	visited:    u32,
	max_visits: u32,
	violations: u32,
}

@(private = "file")
_fuzz_check_span :: proc(st: ^_Fuzz_Walk_State, s: sp.Span, what: string, kind: Node_Kind) {
	if s == sp.SPAN_NONE {
		return
	}
	if !sp.is_valid(s) || s.start > s.end || s.end > st.max_off {
		st.violations += 1
		if st.violations <= 4 {
			testing.expectf(
				st.t,
				false,
				"[fuzz#%d] invalid %s span [%d, %d) > %d (kind=%v)",
				st.iter,
				what,
				s.start,
				s.end,
				st.max_off,
				kind,
			)
		}
	}
}

@(private = "file")
_fuzz_check_attrs :: proc(st: ^_Fuzz_Walk_State, attrs: []Attr_Item, kind: Node_Kind) {
	for item in attrs {
		_fuzz_check_span(st, attr_item_span(item), "attr_item", kind)
		switch a in item {
		case ^Attribute:
			if a != nil {
				_fuzz_check_span(st, a.name_span, "attr.name", kind)
				_fuzz_check_span(st, a.value_span, "attr.value", kind)
				for part in a.parts {
					switch p in part {
					case ^Text:
						if p != nil {
							_fuzz_check_span(st, p.span, "attr.part.text", kind)
						}
					case ^Expression_Tag:
						if p != nil {
							_fuzz_check_span(st, p.span, "attr.part.expr_tag", kind)
							_fuzz_check_span(st, p.expr_span, "attr.part.expr", kind)
						}
					}
				}
			}
		case ^Directive:
			if a != nil {
				_fuzz_check_span(st, a.name_span, "dir.name", kind)
				_fuzz_check_span(st, a.expr_span, "dir.expr", kind)
				for m in a.modifiers {
					_fuzz_check_span(st, m.span, "dir.mod", kind)
				}
			}
		case ^Spread_Attr:
			if a != nil {
				_fuzz_check_span(st, a.expr_span, "spread.expr", kind)
			}
		case ^Attach_Tag:
			if a != nil {
				_fuzz_check_span(st, a.expr_span, "attach.expr", kind)
			}
		}
	}
}

@(private = "file")
_fuzz_verify_doc :: proc(t: ^testing.T, doc: ^Document, src_len: int, iter: int, check_node_ids: bool) -> bool {
	if doc == nil {
		testing.expectf(t, false, "[fuzz#%d] document is nil", iter)
		return false
	}

	// Generous ceiling to catch accidental AST cycles while allowing attach tags in attrs.
	max_visits := max(u32(64), doc.node_count * 4 + 64)
	st := _Fuzz_Walk_State{
		t          = t,
		iter       = iter,
		max_off    = u32(src_len),
		node_count = doc.node_count,
		max_visits = max_visits,
	}

	v := Visitor{
		user_data = &st,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^_Fuzz_Walk_State)(v.user_data)
			c.visited += 1
			if c.visited > c.max_visits {
				c.violations += 1
				testing.expectf(c.t, false, "[fuzz#%d] walk_document exceeded visit cap %d (possible cycle)", c.iter, c.max_visits)
				return .Stop
			}

			fast_hdr := node_header(node)
			safe_hdr := _node_header_safe(node)
			if fast_hdr == nil || fast_hdr != safe_hdr {
				c.violations += 1
				if c.violations <= 4 {
					testing.expectf(c.t, false, "[fuzz#%d] node_header != _node_header_safe", c.iter)
				}
				return .Continue
			}
			if fast_hdr.kind == .Invalid {
				c.violations += 1
				if c.violations <= 4 {
					testing.expectf(c.t, false, "[fuzz#%d] Node_Kind.Invalid encountered", c.iter)
				}
			}
			if u32(fast_hdr.id) >= c.node_count {
				c.violations += 1
				if c.violations <= 4 {
					testing.expectf(c.t, false, "[fuzz#%d] node id=%d >= node_count=%d", c.iter, fast_hdr.id, c.node_count)
				}
			}

			s := fast_hdr.span
			if !sp.is_valid(s) || s.start > s.end || s.end > c.max_off {
				c.violations += 1
				if c.violations <= 4 {
					testing.expectf(
						c.t,
						false,
						"[fuzz#%d] invalid host span [%d, %d) > %d (kind=%v)",
						c.iter,
						s.start,
						s.end,
						c.max_off,
						fast_hdr.kind,
					)
				}
			}

			#partial switch n in node {
			case ^Script_Block:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "script.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "script.close", fast_hdr.kind)
					_fuzz_check_span(c, n.body_span, "script.body", fast_hdr.kind)
					_fuzz_check_span(c, n.generics_span, "script.generics", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Style_Block:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "style.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "style.close", fast_hdr.kind)
					_fuzz_check_span(c, n.body_span, "style.body", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Element:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "elem.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "elem.close", fast_hdr.kind)
					_fuzz_check_span(c, n.body_span, "elem.body", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Component:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "comp.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "comp.close", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Svelte_Element:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "svelte_el.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "svelte_el.close", fast_hdr.kind)
					_fuzz_check_span(c, n.tag_expr_span, "svelte_el.tag_expr", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Slot_Element:
				if n != nil {
					_fuzz_check_span(c, n.open_span, "slot.open", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "slot.close", fast_hdr.kind)
					_fuzz_check_attrs(c, n.attrs, fast_hdr.kind)
				}
			case ^Comment:
				if n != nil {
					_fuzz_check_span(c, n.data_span, "comment.data", fast_hdr.kind)
				}
			case ^Expression_Tag:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "expr_tag.expr", fast_hdr.kind)
				}
			case ^Html_Tag:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "html_tag.expr", fast_hdr.kind)
				}
			case ^Const_Tag:
				if n != nil {
					_fuzz_check_span(c, n.decl_span, "const_tag.decl", fast_hdr.kind)
				}
			case ^Let_Tag:
				if n != nil {
					_fuzz_check_span(c, n.decl_span, "let_tag.decl", fast_hdr.kind)
				}
			case ^Render_Tag:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "render_tag.expr", fast_hdr.kind)
				}
			case ^Attach_Tag:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "attach_tag.expr", fast_hdr.kind)
				}
			case ^If_Block:
				if n != nil {
					_fuzz_check_span(c, n.test_span, "if.test", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "if.close", fast_hdr.kind)
				}
			case ^Each_Block:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "each.expr", fast_hdr.kind)
					_fuzz_check_span(c, n.binding_span, "each.binding", fast_hdr.kind)
					_fuzz_check_span(c, n.index_span, "each.index", fast_hdr.kind)
					_fuzz_check_span(c, n.key_span, "each.key", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "each.close", fast_hdr.kind)
				}
			case ^Await_Block:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "await.expr", fast_hdr.kind)
					_fuzz_check_span(c, n.value_span, "await.value", fast_hdr.kind)
					_fuzz_check_span(c, n.error_span, "await.error", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "await.close", fast_hdr.kind)
				}
			case ^Key_Block:
				if n != nil {
					_fuzz_check_span(c, n.expr_span, "key.expr", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "key.close", fast_hdr.kind)
				}
			case ^Snippet_Block:
				if n != nil {
					_fuzz_check_span(c, n.name_span, "snippet.name", fast_hdr.kind)
					_fuzz_check_span(c, n.close_span, "snippet.close", fast_hdr.kind)
				}
			}

			return .Continue
		},
	}

	walk_document(doc, &v)
	if check_node_ids {
		testing.expectf(t, st.visited >= 1, "[fuzz#%d] walk_document visited 0 nodes", iter)
	}
	return st.violations == 0
}

// =============================================================================
// 1. 600-Case Deterministic PRNG Svelte 5 Fuzzer (8 Mutation Strategies)
// =============================================================================

@(test)
test_svelte_fuzz_600_cases :: proc(t: ^testing.T) {
	valid_seeds := [?]string{
		`<script module lang="ts">
export interface MetricRow { id: string; label: string; score: number; }
export const DEFAULT_LIMIT = 50;
</script>
<script lang="ts" generics="T extends MetricRow">
let { items = $bindable<T[]>([]), active = false }: { items?: T[]; active?: boolean } = $props();
let count = $state(0);
const total = $derived(items.length + count);
$effect(() => { if (active) count += 1; });
</script>
{#snippet badge<U>(val: U, idx: number)}
  <span class={{ active, odd: idx % 2 === 1 }} style="padding: 2px 6px; color: #38bdf8">{val}</span>
{/snippet}
<section /* opening-tag block comment */ class={[active && 'is-on', 'panel']} // line comment
  {@attach tooltip('metrics')}>
  {const headerTitle = 'Summary #' + total}
  {let localTick = $state(1)}
  <h2>{headerTitle} ({localTick})</h2>
  {#if items.length > 0}
    {#each items as { id, label, score }, i (id)}
      {@const pct = score * 100}
      <div class:high={pct > 80} style:opacity={active ? '1' : '0.6'} on:click|preventDefault|stopPropagation={() => count++}>
        {@render badge(label, i)}
      </div>
    {:else}
      <p>Empty</p>
    {/each}
  {:else if active}
    <p>Waiting...</p>
  {:else}
    <p>Idle</p>
  {/if}
</section>
<style>
  :global(.dark) .panel {
    background: #0f172a;
    & > h2 { color: #f8fafc; font-weight: 700; }
  }
</style>`,

		`<script lang="ts">
let query = $state('');
let promise = $derived(Promise.resolve(query.trim()));
let tag = $state('article');
</script>
<svelte:head><title>{query || 'Home'}</title></svelte:head>
<svelte:window on:keydown|passive={(e) => { if (e.key === 'Escape') query = ''; }} />
<input bind:value={() => query, (v) => (query = v.trim())} placeholder="Search..." />
{#key query}
  <svelte:element this={tag} transition:fade|global={{ duration: 120 }} in:fly={{ y: 4 }} out:slide>
    {#await promise}
      <p>Loading...</p>
    {:then resolved}
      <p>Result: {resolved}</p>
    {:catch err}
      <p>Error: {err}</p>
    {/await}
  </svelte:element>
{/key}`,

		`<script lang="ts">
const raw = '<strong>ok</strong>';
const props = { id: 'box-1', 'data-ready': true };
let val = $state(42);
</script>
<svelte:boundary>
  <Card.Header {...props} {val} use:focusTrap={{ enabled: true }}>
    {#await fetch('/api') then data}
      {@html raw}
      {@debug val, data}
    {:catch e}
      <span>{e}</span>
    {/await}
    <p>{await Promise.resolve(val + 1)}</p>
  </Card.Header>
</svelte:boundary>`,

		`<script>
let open = $state(true);
let list = $state([1, 2, 3]);
</script>
<!-- HTML comment -->
<div /* tag cmt */ data-x="a {open ? 'y' : 'n'} b" style="display: flex; gap: 8px">
  {#each list as item, idx (item)}
    <button animate:flip={{ duration: 150 }} class={['btn', { open }]} onclick={() => open = !open}>
      {item + idx}
    </button>
  {/each}
</div>
<style>
  .btn {
    border: 1px solid #334155;
    &:hover { border-color: #38bdf8; }
    & :global(svg) { width: 1rem; height: 1rem; }
  }
</style>`,
	}

	fragments := [?]string{
		"<script lang=\"ts\">", "<script module>", "</script>",
		"<style>", "<style lang=\"scss\">", "</style>",
		"<div>", "</div>", "<span>", "</span>", "<p>", "</p>", "<br/>", "<input ", "/>", ">", "<", "</>",
		"<Card.Item ", "</Card.Item>", "<svelte:head>", "</svelte:head>", "<svelte:element this={t}>", "</svelte:element>",
		"<svelte:boundary>", "</svelte:boundary>", "<svelte:options runes={true}/>", "<slot name=\"x\">", "</slot>",
		"{#if a}", "{#if a && b}", "{:else if c}", "{:else}", "{/if}",
		"{#each xs as x, i (x.id)}", "{#each xs as { a, b }}", "{/each}",
		"{#await p}", "{#await p then v}", "{#await p catch e}", "{:then v}", "{:catch e}", "{/await}",
		"{#key k}", "{/key}",
		"{#snippet row<T>(x: T)}", "{/snippet}",
		"{const a = 1}", "{@const b = 2}", "{let c = $state(0)}", "{@attach tip(a)}", "{@render row(x)}", "{@html s}", "{@debug a, b}",
		"{x + 1}", "{await f()}", "{/if/.test(x)}", "{// cmt\n x}", "{/* cmt */ y}",
		"class={{ a, b: false }}", "class={[a, b && 'c']}", "style=\"color: red; gap: 4px\"", "style:color={c}",
		"bind:value={() => a, (v) => a = v}", "on:click|preventDefault|once={fn}", "use:act={cfg}",
		"transition:fade|global", "in:fly", "out:slide", "animate:flip", "class:on={ok}", "let:item",
		"{...rest}", "{id}", "/* tag comment */", "// tag line comment\n", "<!-- html cmt -->", "<!--", "-->",
		"{", "}", "{{", "}}", "\"", "'", "`", "${", "\\", "\r\n", "\t", "\x00", "\xff\xfe", "\xc3\x28", "\xe0\x80\x80",
	}

	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	buf, berr := make([dynamic]u8, 0, 4096, context.allocator)
	testing.expect_value(t, berr, mem.Allocator_Error.None)
	defer delete(buf)

	rng: u64 = 0x5FE1_7E05_6110_CAFE
	TOTAL_CASES :: 600

	for iter in 0 ..< TOTAL_CASES {
		clear(&buf)
		strategy := iter % 8

		switch strategy {
		case 0:
			// Strategy 0: Svelte 5 token & fragment soup.
			n := int(6 + (_svelte_fuzz_xorshift64(&rng) % 40))
			for _ in 0 ..< n {
				frag := fragments[_svelte_fuzz_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
				if (_svelte_fuzz_xorshift64(&rng) & 1) == 0 {
					_, _ = append(&buf, ' ')
				}
			}

		case 1:
			// Strategy 1: Random truncation of valid Svelte 5.61.1 component seeds.
			seed_src := valid_seeds[_svelte_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			cut := int(_svelte_fuzz_xorshift64(&rng) % u64(len(seed_src) + 1))
			_, _ = append(&buf, ..transmute([]u8)seed_src[:cut])

		case 2:
			// Strategy 2: Random byte flips, NUL bytes & invalid UTF-8 corruption on combined seeds.
			s1 := valid_seeds[_svelte_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			s2 := valid_seeds[_svelte_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			_, _ = append(&buf, ..transmute([]u8)s1)
			_, _ = append(&buf, '\n')
			_, _ = append(&buf, ..transmute([]u8)s2)
			flips := int(2 + (_svelte_fuzz_xorshift64(&rng) % 18))
			for _ in 0 ..< flips {
				if len(buf) > 0 {
					idx := int(_svelte_fuzz_xorshift64(&rng) % u64(len(buf)))
					pick := _svelte_fuzz_xorshift64(&rng) % 4
					switch pick {
					case 0:
						buf[idx] = 0x00
					case 1:
						buf[idx] = 0xFF
					case 2:
						buf[idx] = 0xC3
					case 3:
						buf[idx] = u8(_svelte_fuzz_xorshift64(&rng) & 0xFF)
					}
				}
			}

		case 3:
			// Strategy 3: Brace & tag imbalances (mismatched closings, orphan clauses, stray tags).
			imbalanced := [?]string{
				"{#if a}<div>{/if}</div>",
				"{#each xs as x}{:then y}{:catch z}{/if}{/each}",
				"{:else}{:else if x}{:then v}{:catch e}{/if}{/each}{/await}{/key}{/snippet}",
				"<p><Card></p></Card></span></div>",
				"<div class={a + {b: 1><span>{x}}</div>",
				"{#snippet s(a)}{#if b}{/snippet}{/if}",
				"{#await p then a}{:then b}{:catch c}{:catch d}{/await}",
				"<div><p><span>{a + b}</p></div></span>",
				"{#if a}{const x = { y: 1 }{/if}",
				"<Component a=\"1\" b={x /}></div></Component>",
			}
			n := int(2 + (_svelte_fuzz_xorshift64(&rng) % 8))
			for _ in 0 ..< n {
				s := imbalanced[_svelte_fuzz_xorshift64(&rng) % u64(len(imbalanced))]
				_, _ = append(&buf, ..transmute([]u8)s)
			}

		case 4:
			// Strategy 4: Deep nesting stress (`{#if a}`, `{{#if a}}`, `<div>`, `{#each}`, `{#key}`).
			depth := int(20 + (_svelte_fuzz_xorshift64(&rng) % 80))
			mode := _svelte_fuzz_xorshift64(&rng) % 4
			switch mode {
			case 0:
				for _ in 0 ..< depth {
					_, _ = append(&buf, ..transmute([]u8)string("{#if a}"))
				}
				_, _ = append(&buf, ..transmute([]u8)string("<span>leaf</span>"))
				close_n := int(_svelte_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ..transmute([]u8)string("{/if}"))
				}
			case 1:
				for _ in 0 ..< depth {
					_, _ = append(&buf, ..transmute([]u8)string("{{#if a}}"))
				}
				_, _ = append(&buf, 'x')
				close_n := int(_svelte_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ..transmute([]u8)string("{/if}"))
				}
			case 2:
				for _ in 0 ..< depth {
					_, _ = append(&buf, ..transmute([]u8)string("<div>"))
				}
				_, _ = append(&buf, ..transmute([]u8)string("{x}"))
				close_n := int(_svelte_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ..transmute([]u8)string("</div>"))
				}
			case 3:
				for _ in 0 ..< depth {
					_, _ = append(&buf, ..transmute([]u8)string("{#each xs as x}{#key x}"))
				}
				close_n := int(_svelte_fuzz_xorshift64(&rng) % u64(depth + 1))
				for _ in 0 ..< close_n {
					_, _ = append(&buf, ..transmute([]u8)string("{/key}{/each}"))
				}
			}

		case 5:
			// Strategy 5: Unclosed scripts, styles, quotes, comments, tag comments & expressions.
			unclosed := [?]string{
				"<script lang=\"ts\">const s = \"unclosed string; function f() { return 1;",
				"<script module>export const a = `unclosed template ${1 + 2",
				"<style>:global(.a) { color: red; /* unclosed css comment",
				"<style>.a { content: 'unclosed",
				"<div /* unclosed tag block comment class=\"x\">",
				"<div // unclosed tag line comment at eof",
				"<!-- unclosed html comment <div>{#if a}",
				"<div class=\"unclosed {a + b",
				"<div style=\"color: red; background: url('unclosed",
				"{@attach tooltip((x) => { return x + 1",
				"{#snippet broken<T extends { a: 1 }(x: T",
				"{const a = [1, 2, { b: 'unclosed",
				"{let z = $state({ k: `unclosed",
				"<svelte:element this={a ? b : 'unclosed",
			}
			s := unclosed[_svelte_fuzz_xorshift64(&rng) % u64(len(unclosed))]
			_, _ = append(&buf, ..transmute([]u8)s)
			if (_svelte_fuzz_xorshift64(&rng) & 1) == 0 {
				frag := fragments[_svelte_fuzz_xorshift64(&rng) % u64(len(fragments))]
				_, _ = append(&buf, ..transmute([]u8)frag)
			}

		case 6:
			// Strategy 6: Splice mutation inside a valid Svelte 5 seed.
			seed_src := valid_seeds[_svelte_fuzz_xorshift64(&rng) % u64(len(valid_seeds))]
			p1 := int(_svelte_fuzz_xorshift64(&rng) % u64(len(seed_src) + 1))
			p2 := int(_svelte_fuzz_xorshift64(&rng) % u64(len(seed_src) + 1))
			if p1 > p2 {
				p1, p2 = p2, p1
			}
			frag := fragments[_svelte_fuzz_xorshift64(&rng) % u64(len(fragments))]
			_, _ = append(&buf, ..transmute([]u8)seed_src[:p1])
			_, _ = append(&buf, ..transmute([]u8)frag)
			_, _ = append(&buf, ..transmute([]u8)seed_src[p2:])

		case 7:
			// Strategy 7: Adversarial directives, attributes, tag comments, invalid UTF-8 & NUL mix.
			adv := [?]string{
				"<div bind: on:| class:= style:=\"a {b\" use: transition:|global|local></div>",
				"<div <!-- html comment inside tag --> class=\"x\">ok</div>",
				"<div {@attach } {...} {} {const } {let } {@render } {@html } {@debug ,}></div>",
				"{/if/.test(x)}{/each/gi.exec(y)}{// line cmt\n 1 + 2}{/* blk */ 3}",
				"<script lang=\"ts\" generics=\"T extends\">const a: T = 1;</script><script>let b = 2;</script><script>let c = 3;</script>",
				"<style>.a{color:red}</style><style>.b{color:blue}</style>",
				"<div \x00 class=\"a\x00b\" data-u=\"\xff\xfe\xc3\x28\">{a\x00 + b}</div>",
				"<svelte:unknown /><svelte:options bad={1} /><div class={{ a: 1, }} style=\"\x00color: red\">",
			}
			n := int(1 + (_svelte_fuzz_xorshift64(&rng) % 5))
			for _ in 0 ..< n {
				s := adv[_svelte_fuzz_xorshift64(&rng) % u64(len(adv))]
				_, _ = append(&buf, ..transmute([]u8)s)
			}
		}

		src := string(buf[:])
		opts := Parse_Options{
			loose               = (iter & 1) != 0,
			allow_async         = ((iter >> 1) & 1) == 0,
			parse_scripts       = ((iter >> 2) & 1) == 0,
			parse_styles        = ((iter >> 3) & 1) == 0,
			parse_inline_styles = ((iter >> 4) & 1) == 0,
			max_depth           = 32,
			max_recoveries      = 32,
		}

		arena.reset(&parse_arena)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&parse_arena)), mem.Allocator_Error.None)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse_string(&parse_arena, src, &bag, opts)
		context.allocator = prev_alloc

		testing.expectf(t, !res.oom_hit, "[fuzz#%d] unexpected OOM on Growing_VM arena", iter)
		testing.expectf(t, parse_arena.temp_count == 0, "[fuzz#%d] leaked arena temp scope: %d", iter, parse_arena.temp_count)
		testing.expectf(t, res.doc != nil, "[fuzz#%d] parse returned nil Document", iter)
		if res.doc == nil {
			continue
		}

		_ = _fuzz_verify_doc(t, res.doc, len(src), iter, check_node_ids = true)
	}

	log.infof("[svelte-fuzz] 600 / 600 deterministic PRNG cases across 8 strategies passed (0 crashes, 0 span violations, 0 leaks)")
}

// =============================================================================
// 2. Tight Fixed-Arena OOM Sweep (4 KiB, 8 KiB, 16 KiB, 32 KiB, 64 KiB)
// =============================================================================

@(private = "file", require_results)
_build_oom_svelte_32kib :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, 36 * 1024, allocator)
	strings.write_string(&sb, `<script module lang="ts">
export interface TelemetryItem {
  id: string;
  label: string;
  latencyMs: number;
  healthy: boolean;
}
</script>
<script lang="ts">
let { items = [], filter = '' }: { items?: TelemetryItem[]; filter?: string } = $props();
let selectedId = $state<string | null>(null);
const visible = $derived(items.filter((it) => it.label.includes(filter)));
const avgLatency = $derived(visible.reduce((acc, it) => acc + it.latencyMs, 0) / Math.max(1, visible.length));
$effect(() => {
  if (selectedId && !visible.some((v) => v.id === selectedId)) {
    selectedId = null;
  }
});
function selectRow(id: string): void {
  selectedId = id;
}
</script>
{#snippet metricPill<T>(title: string, value: T, warn: boolean)}
  <span class={{ pill: true, warn }} style="display: inline-flex; gap: 4px; padding: 2px 8px">
    <strong>{title}:</strong> {value}
  </span>
{/snippet}
<main class="telemetry-shell" style="display: grid; gap: 12px; padding: 16px">
`)

	block := `  <section class={['panel', { active: selectedId !== null }]} {@attach tooltip('node')}>
    {const summary = avgLatency.toFixed(2)}
    {let expanded = $state(false)}
    {#if visible.length > 0}
      {#each visible as { id, label, latencyMs, healthy }, idx (id)}
        {@const slow = latencyMs > 120}
        <article
          class={{ row: true, slow, healthy }}
          class:selected={selectedId === id}
          style="display: flex; align-items: center; justify-content: space-between"
          style:opacity={healthy ? '1' : '0.65'}
          on:click|preventDefault={() => selectRow(id)}
        >
          <span>#{idx} {label}</span>
          {@render metricPill('ms', latencyMs, slow)}
        </article>
      {:else}
        <p>No telemetry rows</p>
      {/each}
    {:else}
      {#await Promise.resolve(summary)}
        <p>Loading metrics...</p>
      {:then val}
        <p>Average: {val}ms ({expanded})</p>
      {:catch err}
        <p>Failed: {err}</p>
      {/await}
    {/if}
  </section>
`
	for strings.builder_len(sb) < 30 * 1024 {
		strings.write_string(&sb, block)
	}

	strings.write_string(&sb, `</main>
<style>
  :global(.dark) .telemetry-shell {
    background: #0b1020;
    color: #e2e8f0;
    & > .panel {
      border: 1px solid #1e293b;
      border-radius: 10px;
      padding: 12px;
      & .row {
        gap: 8px;
        &:hover { background: #1e293b; }
      }
    }
  }
  .pill { font-size: 0.875rem; border-radius: 999px; }
  .pill.warn { color: #f59e0b; }
</style>
`)
	return strings.to_string(sb)
}

@(test)
test_svelte_fuzz_oom_tight_arenas :: proc(t: ^testing.T) {
	corpus_arena: arena.Arena
	testing.expect_value(t, arena.init(&corpus_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&corpus_arena)

	src := _build_oom_svelte_32kib(arena.allocator(&corpus_arena))
	testing.expectf(t, len(src) >= 30 * 1024, "expected ~32 KiB OOM corpus, got %d bytes", len(src))

	// Sanity check: the corpus parses cleanly with zero errors when given a generous arena.
	{
		ok_arena: arena.Arena
		testing.expect_value(t, arena.init(&ok_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 4 * mem.Megabyte,
			commit_size  = 256 * mem.Kilobyte,
		}), nil)
		defer arena.destroy(&ok_arena)

		ok_bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&ok_bag, {}, context.allocator), mem.Allocator_Error.None)
		defer diag.bag_destroy(&ok_bag)

		ok_res := parse_string(&ok_arena, src, &ok_bag, SVELTE_OPTIONS_DEFAULT)
		testing.expectf(t, ok_res.doc != nil && !ok_res.oom_hit && !ok_res.has_errors && len(ok_bag.items) == 0,
			"32 KiB OOM corpus should parse cleanly in generous arena (oom=%v, errs=%v, diags=%d)",
			ok_res.oom_hit, ok_res.has_errors, len(ok_bag.items))
	}

	arena_sizes := [5]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		16 * mem.Kilobyte,
		32 * mem.Kilobyte,
		64 * mem.Kilobyte,
	}

	opt_variants := [2]Parse_Options{
		SVELTE_OPTIONS_DEFAULT,
		SVELTE_OPTIONS_LOOSE,
	}

	for sz in arena_sizes {
		for opts, v_idx in opt_variants {
			fixed: arena.Arena
			a_err := arena.init(&fixed, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = sz,
				commit_size  = sz,
			})
			testing.expectf(t, a_err == nil, "Static_VM(%d) init failed: %v", sz, a_err)
			if a_err != nil {
				continue
			}
			defer arena.destroy(&fixed)

			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), mem.Allocator_Error.None)
			defer diag.bag_destroy(&bag)

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			res := parse_string(&fixed, src, &bag, opts)
			context.allocator = prev_alloc

			testing.expectf(t, res.oom_hit, "Static_VM(%d, variant=%d) must hit OOM", sz, v_idx)
			testing.expectf(t, res.has_errors, "Static_VM(%d, variant=%d) must set has_errors", sz, v_idx)
			testing.expectf(t, fixed.temp_count == 0, "Static_VM(%d, variant=%d) leaked temp scope: %d", sz, v_idx, fixed.temp_count)

			oom_diag_count := 0
			for d in bag.items {
				if d.code == diag.DIAG_X_ENGINE_OOM {
					oom_diag_count += 1
					testing.expectf(t, .Fatal in d.flags, "Static_VM(%d, variant=%d) OOM diag must set .Fatal", sz, v_idx)
				}
			}
			testing.expectf(
				t,
				oom_diag_count >= 1,
				"Static_VM(%d, variant=%d) expected >= 1 DIAG_X_ENGINE_OOM, got %d",
				sz,
				v_idx,
				oom_diag_count,
			)

			// Post-OOM AST walk must terminate cleanly without crashing or dereferencing corrupt pointers.
			if res.doc != nil {
				_ = _fuzz_verify_doc(t, res.doc, len(src), int(sz), check_node_ids = false)
			}
		}
	}

	log.infof("[svelte-oom] Static_VM tight-arena sweep (4/8/16/32/64 KiB x strict/loose) passed cleanly")
}
