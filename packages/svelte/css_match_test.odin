package mimir_svelte

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_semantic "mimir_css:semantic"

@(private = "file")
_run_css_match :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
	opts: Css_Match_Options = CSS_MATCH_OPTIONS_DEFAULT,
) -> Css_Match_Result {
	a_err := arena.init(a)
	testing.expect_value(t, a_err, mem.Allocator_Error.None)

	b_err := diag.bag_init(bag, {}, arena.allocator(a))
	testing.expect_value(t, b_err, mem.Allocator_Error.None)

	sf := source.Source_File{
		id   = sp.Source_Id(1),
		text = src,
	}

	pres := parse(a, &sf, bag, SVELTE_OPTIONS_DEFAULT)
	testing.expect(t, !pres.oom_hit, "svelte parse must not hit OOM")
	testing.expect(t, pres.doc != nil, "svelte parse must return non-nil doc")

	if pres.doc == nil || pres.doc.style == nil || !pres.doc.style.parsed || pres.doc.style.parse.sheet == nil {
		return {}
	}

	sres := css_semantic.analyze(a, pres.doc.style.parse.sheet, &sf, bag)
	testing.expect(t, !sres.oom_hit, "css_semantic.analyze must not hit OOM")
	testing.expect(t, sres.sem != nil, "css_semantic.analyze must return non-nil model")

	res := match_scoped_css(a, pres.doc, sres.sem, bag, opts)
	testing.expect(t, !res.oom_hit, "match_scoped_css must not hit OOM")
	return res
}

@(private = "file")
_slice_span :: proc(src: string, s: sp.Span) -> string {
	if !sp.is_valid(s) || int(s.end) > len(src) || s.start > s.end {
		return ""
	}
	return src[s.start:s.end]
}

@(private = "file")
_count_unused_diags :: proc(bag: ^diag.Diag_Bag) -> int {
	count := 0
	for d in bag.items {
		if d.code == DIAG_H_SVELTE_UNUSED_CSS_SELECTOR {
			count += 1
		}
	}
	return count
}

@(test)
test_css_match_basic_used_and_unused_with_exact_spans :: proc(t: ^testing.T) {
	src := `<main id="app">
	<button class="btn primary" type="submit" data-role="nav-item" lang="en-US">Go</button>
</main>
<style>
	button.primary { color: red; }
	#app { display: block; }
	[type="SUBMIT"] { font-weight: bold; }
	[data-role^="nav"] { padding: 4px; }
	[data-role$="item"] { margin: 2px; }
	[data-role*="av-i"] { border: 0; }
	[lang|="en"] { quotes: auto; }
	[class~="btn"] { cursor: pointer; }
	* { box-sizing: border-box; }
	.ghost { opacity: 0; }
	#missing { display: none; }
	[data-role="other"] { color: gray; }
	[type="SUBMIT" s] { color: purple; }
	.primary, .unused-in-list { text-decoration: none; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, res.total_checked, u32(15))
	testing.expect_value(t, res.matched_count, u32(10))
	testing.expect_value(t, len(res.unused), 5)
	testing.expect_value(t, _count_unused_diags(&bag), 5)

	expected_texts := [5]string{
		".ghost",
		"#missing",
		`[data-role="other"]`,
		`[type="SUBMIT" s]`,
		".unused-in-list",
	}

	for exp, i in expected_texts {
		u := res.unused[i]
		testing.expect_value(t, _slice_span(src, u.span), exp)
		testing.expect_value(t, u.canonical, exp)
	}
	// `.unused-in-list` is selector index 1 in `.primary, .unused-in-list`.
	testing.expect_value(t, res.unused[4].selector_idx, u32(1))

	// Verify diagnostic metadata (Warning severity, H5250 code, exact host span).
	diag_idx := 0
	for d in bag.items {
		if d.code != DIAG_H_SVELTE_UNUSED_CSS_SELECTOR {
			continue
		}
		testing.expect_value(t, d.code, DIAG_H_SVELTE_CSS_UNUSED_SELECTOR)
		testing.expect_value(t, d.severity, diag.Severity.Warning)
		testing.expect_value(t, _slice_span(src, d.span), expected_texts[diag_idx])
		diag_idx += 1
	}
}

@(test)
test_css_match_emit_diagnostics_disabled :: proc(t: ^testing.T) {
	src := `<div class="ok"></div>
<style>
	.ok { color: green; }
	.unused { color: red; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src, Css_Match_Options{emit_diagnostics = false})
	defer arena.destroy(&a)

	testing.expect_value(t, res.total_checked, u32(2))
	testing.expect_value(t, res.matched_count, u32(1))
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ".unused")
	testing.expect_value(t, _count_unused_diags(&bag), 0)
}

@(test)
test_css_match_global_scoping_and_special_rules :: proc(t: ^testing.T) {
	src := `<div class="card"><span>Hi</span></div>
<style>
	:global(.ext) { color: red; }
	:global(:root) { --accent: blue; }
	:global {
		.from-block { margin: 0; }
		:root { --bg: white; }
		.outer {
			& > .inner { padding: 4px; }
		}
	}
	.card :global(p) { line-height: 1.5; }
	.missing :global(p) { line-height: 2; }
	:global(.dark) .card { background: black; }
	:global(.dark) .absent { background: gray; }
	.card:global(.open) { display: block; }
	.missing:global(.open) { display: none; }
	.card :global {
		article { color: navy; }
	}
	.missing-block :global {
		article { color: teal; }
	}
	::view-transition-old(root) { animation-duration: 0.2s; }
	@keyframes fade {
		from { opacity: 0; }
		to { opacity: 1; }
	}
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 4)
	testing.expect_value(t, _count_unused_diags(&bag), 4)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ".missing :global(p)")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), ":global(.dark) .absent")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), ".missing:global(.open)")
	testing.expect_value(t, _slice_span(src, res.unused[3].span), ".missing-block :global")
}

@(test)
test_css_match_nested_css_and_grouping_at_rules :: proc(t: ^testing.T) {
	src := `<section class="page">
	<div class="card featured">
		<h2 class="title">Hello</h2>
		<p class="body">World</p>
	</div>
</section>
<style>
	.page {
		.card {
			& > .title { font-size: 2rem; }
			& > .missing { font-size: 1rem; }
			&.featured { border: 1px solid; }
			&.nope { border: 0; }
			&:global(.open) { opacity: 1; }
			@media (min-width: 640px) {
				& > .body { color: black; }
				& > .ghost { color: gray; }
			}
			@supports (display: grid) {
				@layer components {
					> .title { letter-spacing: 0.02em; }
				}
			}
		}
	}
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 3)
	testing.expect_value(t, _count_unused_diags(&bag), 3)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "& > .missing")
	testing.expect_value(t, res.unused[0].canonical, ".page .card > .missing")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), "&.nope")
	testing.expect_value(t, res.unused[1].canonical, ".page .card.nope")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), "& > .ghost")
	testing.expect_value(t, res.unused[2].canonical, ".page .card > .ghost")
}

@(test)
test_css_match_dynamic_escape_hatches :: proc(t: ^testing.T) {
	src := `<script>
	let active = true;
	let cond = true;
	let dyn = 'extra';
	let props = {};
	let tag = 'h1';
	let myId = 'x';
	let state = 'open';
</script>
<button class="base" class:active class:selected={cond}>Dir</button>
<div class={[cond && 'from-clsx']}>ArrayClsx</div>
<span class={{ toggled: cond }}>ObjClsx</span>
<p class="a {dyn}">Interp</p>
<article {...props}>Spread</article>
<svelte:element this={tag} class="dyn-el">Dynamic</svelte:element>
<section id={myId} data-state={state}>DynAttrs</section>
<style>
	button.active { color: red; }
	button.selected { color: blue; }
	button.never-on-button { color: orange; }
	div.from-clsx { display: flex; }
	span.toggled { font-weight: bold; }
	p.anything { margin: 0; }
	article.spread-cls#spread-id[data-any="1"] { padding: 4px; }
	h1.dyn-el { font-size: 2rem; }
	h1.wrong-on-dyn { font-size: 1rem; }
	section#any-id[data-state="open"] { opacity: 1; }
	section[data-other="1"] { opacity: 0; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 3)
	testing.expect_value(t, _count_unused_diags(&bag), 3)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "button.never-on-button")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), "h1.wrong-on-dyn")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), `section[data-other="1"]`)
}

@(test)
test_css_match_control_flow_if_each_await_key :: proc(t: ^testing.T) {
	src := `<script>
	let a = true, b = false, items = [1, 2], prom = Promise.resolve(1), k = 0;
</script>
<div class="wrap">
	<header class="head"></header>
	{#if a}
		<p class="t1"></p>
		<p class="t2"></p>
	{:else if b}
		<span class="e1"></span>
	{:else}
		<em class="e2"></em>
	{/if}
	<footer class="foot"></footer>
</div>
<div class="opt">
	<span class="pre"></span>
	{#if a}
		<i class="mid"></i>
	{/if}
	<b class="post"></b>
</div>
<ul class="list">
	{#each items as item}
		<li class="item">{item}</li>
	{:else}
		<li class="empty">Empty</li>
	{/each}
</ul>
<dl>
	{#each items as item}
		<dt>K</dt>
		<dd>V</dd>
	{/each}
</dl>
<section class="async-box">
	{#key k}
		{#await prom}
			<span class="loading"></span>
		{:then val}
			<span class="done">{val}</span>
		{:catch err}
			<span class="fail">{err}</span>
		{/await}
	{/key}
</section>
<style>
	.wrap > .t1 { color: red; }
	.head + .t1 { color: red; }
	.head + .e1 { color: red; }
	.head + .e2 { color: red; }
	.t2 + .foot { color: red; }
	.e1 + .foot { color: red; }
	.e2 + .foot { color: red; }
	.head ~ .foot { color: red; }
	.pre + .post { color: green; }
	.mid + .post { color: green; }
	.list > .item { display: block; }
	.item + .item { margin-top: 4px; }
	.item ~ .item { border-top: 1px solid; }
	dd + dt { margin-top: 8px; }
	dt + dd { margin-left: 8px; }
	dt ~ dt { font-weight: bold; }
	.async-box > .loading { opacity: 0.5; }
	.async-box > .done { opacity: 1; }
	.async-box > .fail { color: red; }
	/* Unused: mutually exclusive branches & impossible adjacencies */
	.t1 + .e1 { color: purple; }
	.e1 + .e2 { color: purple; }
	.head + .foot { color: purple; }
	.item + .empty { color: purple; }
	dt + dt { color: purple; }
	.loading + .done { color: purple; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 6)
	testing.expect_value(t, _count_unused_diags(&bag), 6)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ".t1 + .e1")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), ".e1 + .e2")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), ".head + .foot")
	testing.expect_value(t, _slice_span(src, res.unused[3].span), ".item + .empty")
	testing.expect_value(t, _slice_span(src, res.unused[4].span), "dt + dt")
	testing.expect_value(t, _slice_span(src, res.unused[5].span), ".loading + .done")
}

@(test)
test_css_match_snippets_and_render :: proc(t: ^testing.T) {
	src := `{#snippet badge(text)}
	<span class="badge">{text}</span>
{/snippet}
{#snippet nested()}
	<div class="inner"><em class="deep">hi</em></div>
{/snippet}
<div class="card">
	{@render badge('new')}
	{@render nested()}
</div>
<style>
	.card .badge { color: red; }
	.card > .badge { font-weight: bold; }
	.card .deep { font-style: italic; }
	.inner > .deep { color: blue; }
	.missing .badge { color: gray; }
	.card > .deep { color: orange; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 2)
	testing.expect_value(t, _count_unused_diags(&bag), 2)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ".missing .badge")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), ".card > .deep")
}

@(test)
test_css_match_component_and_opaque_boundaries :: proc(t: ^testing.T) {
	src := `<script>
	import Child from './Child.svelte';
	let markup = '<div class="foo">hi</div>';
	let fn = null;
</script>
<Child class="foo" />
<slot />
{@html markup}
{@render fn?.()}
<Child>
	<span class="slotted">inside</span>
</Child>
<style>
	div { color: red; }
	.foo { color: blue; }
	.slotted { color: green; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, res.total_checked, u32(3))
	testing.expect_value(t, res.matched_count, u32(1))
	testing.expect_value(t, len(res.unused), 2)
	testing.expect_value(t, _count_unused_diags(&bag), 2)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "div")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), ".foo")
}

@(test)
test_css_match_functional_pseudos_is_where_not_has :: proc(t: ^testing.T) {
	src := `<div class="card">
	<button class="btn" class:disabled={off}><span class="icon"></span></button>
</div>
<style>
	:is(.btn, .ghost) { cursor: pointer; }
	:where(.missing, .card) { padding: 8px; }
	:is(.nope1, .nope2) { display: none; }
	.btn:not(.disabled) { opacity: 1; }
	.btn:not(:hover) { color: black; }
	button:not(button) { color: red; }
	.card:has(> .btn) { border: 1px solid; }
	.card:has(.icon) { display: flex; }
	.card:has(> .icon) { gap: 4px; }
	.card:has(.missing) { margin: 0; }
	.btn:hover::before { content: ""; }
	.btn:nth-child(2n+1) { padding: 2px; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 4)
	testing.expect_value(t, _count_unused_diags(&bag), 4)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ":is(.nope1, .nope2)")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), "button:not(button)")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), ".card:has(> .icon)")
	testing.expect_value(t, _slice_span(src, res.unused[3].span), ".card:has(.missing)")
}

@(test)
test_css_match_large_template_subsequent_sibling_fallback :: proc(t: ^testing.T) {
	// Exercise the > 256-node arena-backed BFS path for `~`.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "<div>\n")
	strings.write_string(&sb, `<span class="first"></span>` + "\n")
	for _ in 0 ..< 270 {
		strings.write_string(&sb, `<i class="filler"></i>` + "\n")
	}
	strings.write_string(&sb, `<span class="last"></span>` + "\n")
	strings.write_string(&sb, "</div>\n")
	strings.write_string(&sb, "<style>\n\t.first ~ .last { color: green; }\n\t.missing ~ .last { color: red; }\n</style>")

	src := strings.to_string(sb)
	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, res.total_checked, u32(2))
	testing.expect_value(t, res.matched_count, u32(1))
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _count_unused_diags(&bag), 1)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), ".missing ~ .last")
}

@(test)
test_css_match_zero_implicit_allocations_panic_allocator :: proc(t: ^testing.T) {
	src := `<div class="card">
	{#each items as item}
		<p class="item" class:active>{item}</p>
	{/each}
</div>
<style>
	.card {
		& > .item { color: red; }
		& > .missing { color: blue; }
	}
	.item + .item { margin-top: 4px; }
	.item ~ .item { padding-top: 2px; }
	:global(.ext) { display: block; }
</style>`

	a: arena.Arena
	a_err := arena.init(&a)
	testing.expect_value(t, a_err, mem.Allocator_Error.None)
	defer arena.destroy(&a)

	// Install panic_allocator to prove ZERO implicit context.allocator usage across the full pipeline!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	bag: diag.Diag_Bag
	b_err := diag.bag_init(&bag, {}, arena.allocator(&a))
	sf := source.Source_File{
		id   = sp.Source_Id(1),
		text = src,
	}

	pres := parse(&a, &sf, &bag, SVELTE_OPTIONS_DEFAULT)
	sres := css_semantic.analyze(&a, pres.doc.style.parse.sheet, &sf, &bag)
	mres := match_scoped_css(&a, pres.doc, sres.sem, &bag)

	// Restore allocator before `testing.expect*` (which may allocate format strings on failure).
	context.allocator = prev_alloc

	testing.expect(t, b_err == .None && !pres.oom_hit && !sres.oom_hit && !mres.oom_hit)
	testing.expect_value(t, len(mres.unused), 1)
	testing.expect_value(t, _slice_span(src, mres.unused[0].span), "& > .missing")
	testing.expect_value(t, _count_unused_diags(&bag), 1)
}

@(test)
test_css_match_nil_and_empty_inputs :: proc(t: ^testing.T) {
	a: arena.Arena
	a_err := arena.init(&a)
	testing.expect_value(t, a_err, mem.Allocator_Error.None)
	defer arena.destroy(&a)

	// Nil doc / css_sem returns empty result without error.
	r_nil := match_scoped_css(&a, nil, nil)
	testing.expect(t, !r_nil.oom_hit)
	testing.expect_value(t, r_nil.total_checked, u32(0))
	testing.expect_value(t, len(r_nil.unused), 0)

	// Component without <style> returns empty result.
	a2: arena.Arena
	bag2: diag.Diag_Bag
	r_nostyle := _run_css_match(t, &a2, &bag2, `<div class="hi">Hello</div>`)
	defer arena.destroy(&a2)
	testing.expect(t, !r_nostyle.oom_hit)
	testing.expect_value(t, r_nostyle.total_checked, u32(0))
	testing.expect_value(t, _count_unused_diags(&bag2), 0)

	// Empty <style></style> returns empty result.
	a3: arena.Arena
	bag3: diag.Diag_Bag
	r_empty := _run_css_match(t, &a3, &bag3, `<div class="hi"></div><style></style>`)
	defer arena.destroy(&a3)
	testing.expect(t, !r_empty.oom_hit)
	testing.expect_value(t, r_empty.total_checked, u32(0))
	testing.expect_value(t, _count_unused_diags(&bag3), 0)
}

@(test)
test_css_match_advanced_nesting_and_edge_cases :: proc(t: ^testing.T) {
	src := `<script>
	let items = [1, 2];
	let id = 'dyn-id';
	let extra = 'cls';
</script>
<div class="dark">
	<div class="a"><span class="c"></span></div>
</div>
<ul>
	{#each items as item}
		<li class="row">{item}</li>
	{/each}
</ul>
<section class="wrap"><p class="target"></p></section>
<section class="empty-sec"></section>
<div {id}></div>
<span class={extra}></span>
<style>
	/* Multi-selector parent: .a matches, div.b unused; & > .c matches via .a; & > .miss flagged once */
	.a, div.b {
		& > .c { color: green; }
		& > .miss { color: red; }
		.dark & { background: black; }
		.light & { background: white; }
	}
	/* Self-sibling nesting inside {#each} */
	.row {
		& + & { margin-top: 4px; }
	}
	/* & inside :has(&) */
	.target {
		.wrap:has(&) { border: 1px solid; }
		.empty-sec:has(&) { border: 0; }
	}
	/* @container, @starting-style, :nth-child(... of S), shorthand {id} & class={expr} */
	@container (min-width: 200px) {
		.a { padding: 4px; }
		div.no-container-match { padding: 0; }
	}
	@starting-style {
		.row { opacity: 0; }
		div.ghost-start { opacity: 0; }
	}
	li:nth-child(2n+1 of .row) { color: blue; }
	li:nth-child(2n+1 of .missing-row) { color: gray; }
	div#resolved-from-shorthand { display: block; }
	span.resolved-from-expr { display: inline; }
	.matched-by-dynamic-span { display: inline; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 7)
	testing.expect_value(t, _count_unused_diags(&bag), 7)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "div.b")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), "& > .miss")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), ".light &")
	testing.expect_value(t, _slice_span(src, res.unused[3].span), ".empty-sec:has(&)")
	testing.expect_value(t, _slice_span(src, res.unused[4].span), "div.no-container-match")
	testing.expect_value(t, _slice_span(src, res.unused[5].span), "div.ghost-start")
	testing.expect_value(t, _slice_span(src, res.unused[6].span), "li:nth-child(2n+1 of .missing-row)")
}

@(test)
test_css_match_attr_class_with_directive_and_non_leading_amp :: proc(t: ^testing.T) {
	// 1. `[class~="foo"]` on `<div class="bar" class:foo={cond}>` + dynamic class alongside static class.
	{
		src := `<div class="bar" class:foo={cond}></div>
<span class="base" class={dyn}></span>
<style>
	[class~="foo"] { color: red; }
	[class~="bar"] { color: blue; }
	[class~="nope"] { color: gray; }
	span[class~="anything"] { font-weight: bold; }
	div[class~="nope"] { opacity: 0; }
</style>`

		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		// Note: `[class~="nope"]` matches `<span class="base" class={dyn}>` (dynamic class),
		// whereas `div[class~="nope"]` only targets `<div>` (static `bar` + directive `foo`) -> unused!
		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), `div[class~="nope"]`)
	}

	// 2. Non-leading `&` with multi-compound parent: `.a .b { .x > & {} }` means `.x > :is(.a .b)`.
	{
		src := `<div class="a">
	<div class="x">
		<div class="b"></div>
	</div>
</div>
<style>
	.a .b {
		.x > & { color: red; }
		.y > & { color: blue; }
	}
</style>`

		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), ".y > &")
	}

	// 3. Non-leading `&` with multi-compound parent MUST still require `.a` ancestor.
	{
		src := `<div class="x"><div class="b"></div></div>
<style>
	.a .b {
		.x > & { color: green; }
	}
</style>`

		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 2)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), ".a .b")
		testing.expect_value(t, _slice_span(src, res.unused[1].span), ".x > &")
	}
}

@(test)
test_css_match_adversarial_dos_bounds_and_frontier_cap :: proc(t: ^testing.T) {
	// Strict < 10 ms budget in normal test mode; allow ASan instrumentation overhead under -sanitize:address.
	max_ms := 150.0 if (.Address in ODIN_SANITIZER_FLAGS) else 10.0

	// Helper to run parse + css_semantic + timed match_scoped_css with panic_allocator on match.
	run_timed_match :: proc(t: ^testing.T, src: string, label: string) -> (Css_Match_Result, time.Duration) {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), mem.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), mem.Allocator_Error.None)

		sf := source.Source_File{
			id   = sp.Source_Id(1),
			text = src,
		}
		pres := parse(&a, &sf, &bag, SVELTE_OPTIONS_DEFAULT)
		testing.expectf(t, !pres.oom_hit && pres.doc != nil && pres.doc.style != nil && pres.doc.style.parsed, "%s: parsed cleanly", label)
		sres := css_semantic.analyze(&a, pres.doc.style.parse.sheet, &sf, &bag)
		testing.expectf(t, !sres.oom_hit && sres.sem != nil, "%s: css analyzed", label)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		start := time.tick_now()
		mres := match_scoped_css(&a, pres.doc, sres.sem, &bag)
		elapsed := time.tick_since(start)
		context.allocator = prev_alloc

		testing.expectf(t, !mres.oom_hit, "%s: match must not OOM", label)
		// Copy summary values before arena destroy (unused slice not dereferenced after return).
		return Css_Match_Result{
			matched_count = mres.matched_count,
			total_checked = mres.total_checked,
			oom_hit       = mres.oom_hit,
		}, elapsed
	}

	// 1. 100 nested `<div>` + 20-`div` descendant selector (both matching and worst-case non-matching prefix).
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		for _ in 0 ..< 100 {
			strings.write_string(&sb, "<div>")
		}
		for _ in 0 ..< 100 {
			strings.write_string(&sb, "</div>")
		}
		strings.write_string(&sb, "\n<style>\n")
		// 20-div chain (matches) + non-matching prefix + 20-div chain (exponential backtracking without budget!).
		strings.write_string(&sb, "div")
		for _ in 0 ..< 19 {
			strings.write_string(&sb, " div")
		}
		strings.write_string(&sb, " { color: red; }\nspan")
		for _ in 0 ..< 20 {
			strings.write_string(&sb, " div")
		}
		strings.write_string(&sb, " { color: blue; }\n</style>")

		res, elapsed := run_timed_match(t, strings.to_string(sb), "100-nested-div-20-sel")
		ms := time.duration_milliseconds(elapsed)
		testing.expectf(t, ms < max_ms, "100-nested-div took %.2f ms (must be < %.0f ms)", ms, max_ms)
		testing.expect_value(t, res.total_checked, u32(2))
		// Conservative budget return ensures 0 false positives (both treated as matched when budget hits 0).
		testing.expect_value(t, res.matched_count, u32(2))
	}

	// 2. 300 sibling `<div>` + 12-`~` selector (exercises hoisted BFS buffers + step budget).
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		strings.write_string(&sb, "<section>")
		for _ in 0 ..< 300 {
			strings.write_string(&sb, "<div></div>")
		}
		strings.write_string(&sb, "</section>\n<style>\n")
		strings.write_string(&sb, "div")
		for _ in 0 ..< 12 {
			strings.write_string(&sb, " ~ div")
		}
		strings.write_string(&sb, " { color: red; }\nspan")
		for _ in 0 ..< 12 {
			strings.write_string(&sb, " ~ div")
		}
		strings.write_string(&sb, " { color: blue; }\n</style>")

		res, elapsed := run_timed_match(t, strings.to_string(sb), "300-siblings-12-tilde")
		ms := time.duration_milliseconds(elapsed)
		testing.expectf(t, ms < max_ms, "300-siblings took %.2f ms (must be < %.0f ms)", ms, max_ms)
		testing.expect_value(t, res.total_checked, u32(2))
		testing.expect_value(t, res.matched_count, u32(2))
	}

	// 3. Nested `:has(:has(:has(:has(span))))` over 60 elements (quartic without step budget!).
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		for _ in 0 ..< 60 {
			strings.write_string(&sb, "<div>")
		}
		for _ in 0 ..< 60 {
			strings.write_string(&sb, "</div>")
		}
		strings.write_string(&sb, "\n<style>\n")
		strings.write_string(&sb, "div:has(div:has(div:has(div:has(span)))) { color: red; }\n</style>")

		res, elapsed := run_timed_match(t, strings.to_string(sb), "nested-has")
		ms := time.duration_milliseconds(elapsed)
		testing.expectf(t, ms < max_ms, "nested :has took %.2f ms (must be < %.0f ms)", ms, max_ms)
		testing.expect_value(t, res.total_checked, u32(1))
		testing.expect_value(t, res.matched_count, u32(1))
	}

	// 4. 1,500 sequential `{#if a}<div class="a"/>{/if}` -> frontier capped at 64, O(N) indexing!
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		for _ in 0 ..< 1500 {
			strings.write_string(&sb, `{#if a}<div class="a"></div>{/if}`)
		}
		strings.write_string(&sb, "\n<style>\n")
		strings.write_string(&sb, ".a + .a { color: red; }\n.a ~ .a { color: green; }\n.missing { color: blue; }\n</style>")

		res, elapsed := run_timed_match(t, strings.to_string(sb), "1500-sequential-if")
		ms := time.duration_milliseconds(elapsed)
		testing.expectf(t, ms < max_ms, "1500 sequential {#if} took %.2f ms (must be < %.0f ms)", ms, max_ms)
		testing.expect_value(t, res.total_checked, u32(3))
		// `.a + .a` and `.a ~ .a` match; `.missing` is accurately flagged as unused!
		testing.expect_value(t, res.matched_count, u32(2))
	}
}
