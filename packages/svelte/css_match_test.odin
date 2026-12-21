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

// =============================================================================
// Static `class` Expression & Svelte 5 `clsx` Analysis Tests (Bug 2)
// =============================================================================

@(test)
test_css_match_bug2_clsx_does_not_silence_unused_tagless_selectors :: proc(t: ^testing.T) {
	src := `<script lang="ts">
	let cond = true;
</script>
<footer class={["footer mt-3", { "opacity-75": cond }]}>
	<span>Copyright</span>
</footer>
<style>
	.footer { display: flex; }
	.mt-3 { margin-top: 1rem; }
	.opacity-75 { opacity: 0.75; }
	footer:not(.opacity-75) { opacity: 1; }
	footer:not(.footer) { color: red; }
	footer:not([class=""]) { padding: 4px; }
	[class] { box-sizing: border-box; }
	[class~="footer"] { font-size: 0.9rem; }
	[class~="opacity-75"] { transition: opacity 0.2s; }
	[class^="footer"] { border-top: 1px solid; }
	[class~="orphan"] { color: purple; }
	.orphan-unused-selector { color: orange; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	testing.expect_value(t, len(res.unused), 3)
	testing.expect_value(t, _count_unused_diags(&bag), 3)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "footer:not(.footer)")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), `[class~="orphan"]`)
	testing.expect_value(t, _slice_span(src, res.unused[2].span), ".orphan-unused-selector")
}

@(test)
test_css_match_clsx_all_static_expression_forms :: proc(t: ^testing.T) {
	src := `<script lang="ts">
	let cond = true;
	let active = false;
	let other = true;
	function side() { return 0; }
</script>
<div class={['arr-a arr-b', ['nested-a', ['nested-b']], ...['sp-a', 'sp-b'], , undefined, null, false, true, 0, void 0, !cond, 42]}></div>
<section class={{
	'str-a str-b': true,
	ident_always: (true as const),
	ident_cond: cond,
	active,
	123: true,
	456n: cond,
}}></section>
<main class={{
	['comp-a comp-b']: true,
	[cond ? 'comp-c' : 'comp-d']: cond,
	...{ 'sp-obj-a': true, 'sp-obj-b': cond },
	meth() {},
	get getter() { return true; },
	['comp-meth']() {},
}}></main>
<article class={[
	cond && 'and-cls',
	'or-a' || 'or-b',
	(cond ? 'null-a' : null) ?? 'null-b',
	cond ? 'tern-a' : 'tern-b',
	` + "`tpl-only`" + `,
	` + "`tpl-static ${cond ? 'tpl-dyn' : ''}`" + `,
	` + "`${other ? 'tpl-lead' : ''} tpl-trail`" + `,
	((['ts-as'] as const) satisfies readonly string[])!,
	(side(), 'seq-cls'),
]}></article>
<p class="quoted-static {cond ? 'quoted-dyn' : ''} {other && 'quoted-and'}"></p>
<aside class="{cond ? 'quoted-only-a' : 'quoted-only-b'}"></aside>
<style>
	/* All statically extracted tokens must match */
	.arr-a, .arr-b, .nested-a, .nested-b, .sp-a, .sp-b, .\34 2 { color: red; }
	.str-a, .str-b, .ident_always, .ident_cond, .active, .\31 23, .\34 56 { color: blue; }
	.comp-a, .comp-b, .comp-c, .comp-d, .sp-obj-a, .sp-obj-b { color: green; }
	.meth, .getter, .comp-meth { color: teal; }
	.and-cls, .or-a, .or-b, .null-a, .null-b, .tern-a, .tern-b { color: navy; }
	.tpl-only, .tpl-static, .tpl-dyn, .tpl-lead, .tpl-trail { color: olive; }
	.ts-as, .seq-cls { color: maroon; }
	.quoted-static, .quoted-dyn, .quoted-and { color: coral; }
	.quoted-only-a, .quoted-only-b { color: indigo; }
	/* Unconditional vs conditional :not(...) precision */
	section:not(.ident_cond) { opacity: 1; }
	section:not(.active) { opacity: 0.9; }
	section:not(.ident_always) { opacity: 0; }
	div:not(.arr-a) { display: none; }
	p:not(.quoted-dyn) { margin: 0; }
	p:not(.quoted-static) { margin: 1px; }
	/* Truly unused selector must NOT be silenced by any of the above */
	.never-matched-anywhere { display: none; }
</style>`

	a: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &a, &bag, src)
	defer arena.destroy(&a)

	// Note: CSS escapes like `.\34 2` decode to `"42"` in css_ast, matching numeric literal `42`.
	// Check exact unused list: only the 3 impossible `:not(...)` and `.never-matched-anywhere`.
	testing.expect_value(t, len(res.unused), 4)
	testing.expect_value(t, _count_unused_diags(&bag), 4)
	testing.expect_value(t, _slice_span(src, res.unused[0].span), "section:not(.ident_always)")
	testing.expect_value(t, _slice_span(src, res.unused[1].span), "div:not(.arr-a)")
	testing.expect_value(t, _slice_span(src, res.unused[2].span), "p:not(.quoted-static)")
	testing.expect_value(t, _slice_span(src, res.unused[3].span), ".never-matched-anywhere")
}

@(test)
test_css_match_clsx_opaque_escape_hatches :: proc(t: ^testing.T) {
	// Every opaque expression form must remain conservatively dynamic (zero false positives).
	cases := [?]struct {
		label: string,
		src:   string,
	}{
		{
			label = "array_ident",
			src   = `<div class={[dyn]}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "array_spread_ident",
			src   = `<div class={[...arr]}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "object_spread_ident_and_not_safety",
			src   = `<div class={{ always: true, ...obj }}></div><style>div.anything { color: red; } div:not(.always) { color: blue; }</style>`,
		},
		{
			label = "object_computed_ident",
			src   = `<div class={{ [dyn]: true }}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "logical_or_dyn",
			src   = `<div class={dyn || 'a'}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "logical_coalesce_dyn",
			src   = `<div class={dyn ?? 'a'}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "call_expr",
			src   = `<div class={getCls()}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "member_expr",
			src   = `<div class={styles.btn}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "binary_concat",
			src   = `<div class={'a' + 'b'}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "shorthand_class",
			src   = `<div {class}></div><style>div.anything { color: red; }</style>`,
		},
		{
			label = "glued_quoted_prefix_and_not_safety",
			src   = `<div class="btn-{size}"></div><style>div.btn-lg { color: red; } div:not(.btn-) { color: blue; }</style>`,
		},
		{
			label = "glued_quoted_adjacent_exprs",
			src   = `<div class="{a}{b}"></div><style>div.ab { color: red; }</style>`,
		},
		{
			label = "glued_template_literal",
			src   = "<div class={`btn-${size}`}></div><style>div.btn-lg { color: red; }</style>",
		},
		{
			label = "glued_template_adjacent_exprs",
			src   = "<div class={`${a}${b}`}></div><style>div.ab { color: red; }</style>",
		},
		{
			label = "quoted_array_not_clsx",
			src   = `<div class="{['a']}"></div><style>div.anything { color: red; }</style>`,
		},
	}

	for tc in cases {
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, tc.src)
		testing.expectf(t, len(res.unused) == 0, "%s: expected 0 unused selectors, got %d", tc.label, len(res.unused))
		arena.destroy(&a)
	}
}

@(test)
test_css_match_multiple_class_attrs_accumulation :: proc(t: ^testing.T) {
	// 1. Static + statically-resolved clsx accumulate cleanly without turning opaque.
	{
		src := `<span class="base" class={['extra', { toggled: cond }]}></span>
<style>
	span.base { color: red; }
	span.extra { color: blue; }
	span.toggled { color: green; }
	span[class~="base"] { padding: 1px; }
	span[class~="extra"] { padding: 2px; }
	span[class~="toggled"] { padding: 3px; }
	span:not([class="base"]) { margin: 1px; }
	span[class~="orphan"] { color: gray; }
	.orphan-class { color: orange; }
</style>`

		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 2)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), `span[class~="orphan"]`)
		testing.expect_value(t, _slice_span(src, res.unused[1].span), ".orphan-class")
	}

	// 2. Resolved clsx + opaque dynamic class in either order stays opaque.
	for src in ([2]string{
		`<span class={['extra']} class={dyn}></span><style>span.anything { color: red; }</style>`,
		`<span class={dyn} class={['extra']}></span><style>span.anything { color: red; }</style>`,
	}) {
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		testing.expect_value(t, len(res.unused), 0)
		arena.destroy(&a)
	}
}

@(test)
test_css_match_clsx_depth_guard_and_panic_allocator_overflow :: proc(t: ^testing.T) {
	// 1. Adversarial > 32-level array nesting and > 32-level paren nesting hit depth guard -> opaque.
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		strings.write_string(&sb, "<div class={")
		for _ in 0 ..< 40 {
			strings.write_string(&sb, "[")
		}
		strings.write_string(&sb, "'deep'")
		for _ in 0 ..< 40 {
			strings.write_string(&sb, "]")
		}
		strings.write_string(&sb, "}></div><span class={")
		for _ in 0 ..< 40 {
			strings.write_string(&sb, "(")
		}
		strings.write_string(&sb, "'deep-p'")
		for _ in 0 ..< 40 {
			strings.write_string(&sb, ")")
		}
		strings.write_string(&sb, "}></span><style>div.any-a { color: red; } span.any-b { color: blue; }</style>")

		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, strings.to_string(sb))
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 0)
	}

	// 2. Zero implicit allocations under `runtime.panic_allocator()` including cold arena overflow (>16 static, >8 dir).
	{
		src := `<footer class={[
			"s01 s02 s03 s04 s05 s06 s07 s08 s09 s10 s11 s12 s13 s14 s15 s16 s17 s18",
			{
				d01: c, d02: c, d03: c, d04: c, d05: c, d06: c, d07: c, d08: c, d09: c, d10: c,
			},
		]}></footer>
<style>
	.s01, .s18, .d01, .d10 { color: green; }
	.orphan-overflow { color: red; }
</style>`

		a: arena.Arena
		testing.expect_value(t, arena.init(&a), mem.Allocator_Error.None)
		defer arena.destroy(&a)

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

		context.allocator = prev_alloc

		testing.expect(t, b_err == .None && !pres.oom_hit && !sres.oom_hit && !mres.oom_hit)
		testing.expect_value(t, len(mres.unused), 1)
		testing.expect_value(t, _slice_span(src, mres.unused[0].span), ".orphan-overflow")
		testing.expect_value(t, _count_unused_diags(&bag), 1)
	}
}

@(test)
test_css_match_redteam_object_overrides_proto_and_opaque_rollback :: proc(t: ^testing.T) {
	// 1. Object literals with overrides, computed keys, spreads, or accessors MUST NOT
	// falsely treat `a: true` as unconditionally present for `div:not(.a)` — and still catch `.orphan`!
	non_opaque_cases := [?]struct {
		label: string,
		src:   string,
	}{
		{
			label = "dup_key_false",
			src   = `<div class={{ a: true, a: false }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "dup_key_cond",
			src   = `<div class={{ a: true, a: cond }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "dup_ident_and_string_key",
			src   = `<div class={{ a: true, "a": false }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "computed_conditional_override",
			src   = `<div class={{ a: true, [cond ? 'a' : 'b']: false }}></div><style>div.a { color: red; } div.b { color: green; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "literal_spread_override",
			src   = `<div class={{ a: true, ...{ a: false } }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "setter_accessor_override",
			src   = `<div class={{ a: true, set a(v) {} }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
		{
			label = "getter_accessor_override",
			src   = `<div class={{ a: true, get a() { return false; } }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } .orphan { color: gray; }</style>`,
		},
	}

	for tc in non_opaque_cases {
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, tc.src)
		testing.expectf(t, len(res.unused) == 1, "%s: expected exactly 1 unused (.orphan), got %d", tc.label, len(res.unused))
		if len(res.unused) == 1 {
			testing.expect_value(t, _slice_span(tc.src, res.unused[0].span), ".orphan")
		}
		arena.destroy(&a)
	}

	// 2. Opaque rollback cases (including nested spreads, __proto__, and heap-spill rollback > 16 tokens).
	opaque_cases := [?]struct {
		label: string,
		src:   string,
	}{
		{
			label = "computed_dyn_override_rollback",
			src   = `<div class={{ a: true, [dyn]: false }}></div><style>div.a { color: red; } div:not(.a) { color: blue; } div.any { color: green; }</style>`,
		},
		{
			label = "nested_spread_opaque_rollback",
			src   = `<div class={{ a: true, ...{ b: true, ...obj } }}></div><style>div:not(.a) { color: red; } div:not(.b) { color: blue; } div.any { color: green; }</style>`,
		},
		{
			label = "proto_ident_opaque",
			src   = `<div class={{ __proto__: dynObj }}></div><style>div.from-proto { color: red; }</style>`,
		},
		{
			label = "proto_string_opaque",
			src   = `<div class={{ "__proto__": dynObj }}></div><style>div.from-proto { color: red; }</style>`,
		},
		{
			label = "heap_spill_rollback_on_opaque",
			src   = `<div class={["s01 s02 s03 s04 s05 s06 s07 s08 s09 s10 s11 s12 s13 s14 s15 s16 s17 s18", dyn]}></div><style>div:not(.s01) { color: red; } div:not(.s18) { color: blue; } div.any { color: green; }</style>`,
		},
	}

	for tc in opaque_cases {
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, tc.src)
		testing.expectf(t, len(res.unused) == 0, "%s: expected 0 unused selectors, got %d", tc.label, len(res.unused))
		arena.destroy(&a)
	}

	// 3. Contrast test: across array elements, `['a', { a: false }]` STILL emits `'a'` unconditionally!
	{
		src := `<div class={['a', { a: false }]}></div>
<style>
	div.a { color: green; }
	div:not(.a) { color: red; }
	.orphan { color: gray; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 2)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), "div:not(.a)")
		testing.expect_value(t, _slice_span(src, res.unused[1].span), ".orphan")
	}
}

@(test)
test_css_match_redteam_non_clsx_stringification_matrix :: proc(t: ^testing.T) {
	// 1. Svelte quoted attributes lower `{expr}` to `${expr ?? ''}` (.Quoted_Attr).
	{
		src := `<div class="q {0} {false} {true} {null} {undefined} {void 0} {42n}"></div>
<span class="a {cond && 'b'}"></span>
<style>
	div.q, div.\30 , div.false, div.true, div.\34 2 { color: green; }
	div.null, div.undefined { color: red; }
	span.a, span.b, span.false, span.\30 , span.NaN { color: blue; }
	span.null, span.undefined { color: orange; }
	.orphan { color: gray; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 5)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), "div.null")
		testing.expect_value(t, _slice_span(src, res.unused[1].span), "div.undefined")
		testing.expect_value(t, _slice_span(src, res.unused[2].span), "span.null")
		testing.expect_value(t, _slice_span(src, res.unused[3].span), "span.undefined")
		testing.expect_value(t, _slice_span(src, res.unused[4].span), ".orphan")
	}

	// 2. JS template literals use `ToString` (.To_String).
	{
		src := "<p class={`t ${0} ${false} ${true} ${null} ${undefined} ${void 0} ${42n}`}></p>\n" +
			"<em class={`t2 ${cond && 'b'} ${!cond}`}></em>\n" +
			"<style>\n" +
			"\tp.t, p.\\30 , p.false, p.true, p.null, p.undefined, p.\\34 2 { color: green; }\n" +
			"\tem.t2, em.b, em.false, em.true, em.\\30 , em.NaN, em.null, em.undefined { color: blue; }\n" +
			"\t.orphan { color: red; }\n" +
			"</style>"
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), ".orphan")
	}

	// 3. Computed object keys use `ToPropertyKey`/`ToString` (.To_String).
	{
		src := `<section class={{ [0]: true, [null]: true, [false]: true, [undefined]: true, [void 0]: true, [42n]: true }}></section>
<style>
	section.\30 , section.null, section.false, section.undefined, section.\34 2 { color: green; }
	.orphan { color: red; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), ".orphan")
	}
}

@(test)
test_css_match_redteam_numeric_and_bigint_matrix :: proc(t: ^testing.T) {
	// 1. Non-canonical non-zero Numeric_Literals must be conservatively opaque (never push raw!).
	opaque_cases := [?]struct {
		label: string,
		src:   string,
	}{
		{label = "hex_array", src = `<div class={[0x10]}></div><style>div.\31 6 { color: red; }</style>`},
		{label = "sep_array", src = `<div class={[1_000]}></div><style>div.\31 000 { color: red; }</style>`},
		{label = "float_array", src = `<div class={[1.0]}></div><style>div.\31  { color: red; }</style>`},
		{label = "exp_array", src = `<div class={[1e2]}></div><style>div.\31 00 { color: red; }</style>`},
		{label = "long_decimal_array", src = `<div class={[1234567890123456]}></div><style>div.any { color: red; }</style>`},
		{label = "hex_obj_key", src = `<div class={{ 0x10: true }}></div><style>div.\31 6 { color: red; }</style>`},
		{label = "sep_obj_key", src = `<div class={{ 1_000: true }}></div><style>div.\31 000 { color: red; }</style>`},
		{label = "float_obj_key", src = `<div class={{ 1.0: true }}></div><style>div.\31  { color: red; }</style>`},
		{label = "exp_obj_key", src = `<div class={{ 1e2: true }}></div><style>div.\31 00 { color: red; }</style>`},
	}

	for tc in opaque_cases {
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, tc.src)
		testing.expectf(t, len(res.unused) == 0, "%s: expected 0 unused selectors, got %d", tc.label, len(res.unused))
		arena.destroy(&a)
	}

	// 2. Zero numerics (0, 0.0, 0x0) and BigInts (0n, 99n) in clsx are ignored (NOT a wildcard sink!).
	{
		src := `<div class={[0, 0.0, 0x0, 0n, 99n, 123]}></div>
<span class={{ 0.0: true, 123: true, 456n: cond }}></span>
<style>
	div.\31 23 { color: green; }
	div.\30  { color: red; }
	div.\39 9 { color: red; }
	span.\30 , span.\31 23, span.\34 56 { color: blue; }
	.orphan { color: orange; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 3)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), `div.\30 `)
		testing.expect_value(t, _slice_span(src, res.unused[1].span), `div.\39 9`)
		testing.expect_value(t, _slice_span(src, res.unused[2].span), ".orphan")
	}
}

@(test)
test_css_match_redteam_empty_falsy_whitespace_and_static_vm_oom :: proc(t: ^testing.T) {
	// 1. Static empty `class=""` vs expression empty/falsy `class={""}` / `class={[false, null]}` / `class={false}`.
	{
		src := `<div class=""></div>
<style>
	div[class] { color: green; }
	div[class~="foo"] { color: red; }
	div:not([class]) { color: red; }
	div:not([class=""]) { color: red; }
	.orphan { color: orange; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 4)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), `div[class~="foo"]`)
		testing.expect_value(t, _slice_span(src, res.unused[1].span), `div:not([class])`)
		testing.expect_value(t, _slice_span(src, res.unused[2].span), `div:not([class=""])`)
		testing.expect_value(t, _slice_span(src, res.unused[3].span), ".orphan")
	}

	for expr_src in ([3]string{
		`<div class={""}></div>`,
		`<div class={[false, null]}></div>`,
		`<div class={false}></div>`,
	}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		strings.write_string(&sb, expr_src)
		strings.write_string(&sb, `
<style>
	div[class] { color: green; }
	div:not([class]) { color: green; }
	div:not([class=""]) { color: green; }
	div[class~="foo"] { color: red; }
	.orphan { color: orange; }
</style>`)
		src := strings.to_string(sb)
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		testing.expect_value(t, len(res.unused), 2)
		if len(res.unused) == 2 {
			testing.expect_value(t, _slice_span(src, res.unused[0].span), `div[class~="foo"]`)
			testing.expect_value(t, _slice_span(src, res.unused[1].span), ".orphan")
		}
		arena.destroy(&a)
		strings.builder_destroy(&sb)
	}

	// 2. Leading/trailing whitespace in quoted attr + combined static + directive + clsx.
	{
		src := `<p class=" {cond ? 'a' : 'b'} "></p>
<div class="base" class:dir={cond} class={['extra']}></div>
<style>
	p.a, p.b { color: green; }
	div.base, div.dir, div.extra { color: blue; }
	div[class~="base"], div[class~="dir"], div[class~="extra"] { padding: 2px; }
	div:not(.dir), div:not([class="base"]) { margin: 1px; }
	div:not(.base) { opacity: 0; }
	div:not(.extra) { opacity: 0; }
	div[class~="orphan"] { color: purple; }
	.orphan { color: orange; }
</style>`
		a: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &a, &bag, src)
		defer arena.destroy(&a)

		testing.expect_value(t, len(res.unused), 4)
		testing.expect_value(t, _slice_span(src, res.unused[0].span), "div:not(.base)")
		testing.expect_value(t, _slice_span(src, res.unused[1].span), "div:not(.extra)")
		testing.expect_value(t, _slice_span(src, res.unused[2].span), `div[class~="orphan"]`)
		testing.expect_value(t, _slice_span(src, res.unused[3].span), ".orphan")
	}

	// 3. Static_VM tight-arena OOM test specifically targeting `_Class_Collector` heap spill (>16 static, >8 dir).
	{
		sb: strings.Builder
		strings.builder_init(&sb, context.allocator)
		defer strings.builder_destroy(&sb)

		// Repeat enough spilling elements so 4 KiB Static_VM is guaranteed to OOM inside `match_scoped_css`.
		for _ in 0 ..< 24 {
			strings.write_string(&sb, `<footer class={[` +
				`"s01 s02 s03 s04 s05 s06 s07 s08 s09 s10 s11 s12 s13 s14 s15 s16 s17 s18 s19 s20",` +
				`{ d01: c, d02: c, d03: c, d04: c, d05: c, d06: c, d07: c, d08: c, d09: c, d10: c, d11: c, d12: c }` +
				`]}></footer>` + "\n")
		}
		strings.write_string(&sb, "<style>\n\t.s01, .s20, .d01, .d12 { color: green; }\n\t.orphan-oom { color: red; }\n</style>")
		src := strings.to_string(sb)

		parse_arena: arena.Arena
		testing.expect_value(t, arena.init(&parse_arena), mem.Allocator_Error.None)
		defer arena.destroy(&parse_arena)

		parse_bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&parse_bag, {}, arena.allocator(&parse_arena)), mem.Allocator_Error.None)

		sf := source.Source_File{
			id   = sp.Source_Id(1),
			text = src,
		}
		pres := parse(&parse_arena, &sf, &parse_bag, SVELTE_OPTIONS_DEFAULT)
		testing.expect(t, !pres.oom_hit && pres.doc != nil && pres.doc.style != nil && pres.doc.style.parsed)
		sres := css_semantic.analyze(&parse_arena, pres.doc.style.parse.sheet, &sf, &parse_bag)
		testing.expect(t, !sres.oom_hit && sres.sem != nil)

		sizes := [?]uint{
			4 * mem.Kilobyte,
			8 * mem.Kilobyte,
			16 * mem.Kilobyte,
			32 * mem.Kilobyte,
			128 * mem.Kilobyte,
		}
		saw_oom := false
		saw_clean_match := false
		for cap_bytes in sizes {
			fixed: arena.Arena
			a_err := arena.init(&fixed, arena.Arena_Options{
				mode         = .Static_VM,
				reserve_size = cap_bytes,
				commit_size  = cap_bytes,
			})
			testing.expect_value(t, a_err, mem.Allocator_Error.None)

			match_bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&match_bag, {}, context.allocator), mem.Allocator_Error.None)

			prev_alloc := context.allocator
			context.allocator = runtime.panic_allocator()
			mres := match_scoped_css(&fixed, pres.doc, sres.sem, &match_bag, Css_Match_Options{emit_diagnostics = false})
			context.allocator = prev_alloc

			if mres.oom_hit {
				saw_oom = true
			} else {
				testing.expect_value(t, len(mres.unused), 1)
				testing.expect_value(t, _slice_span(src, mres.unused[0].span), ".orphan-oom")
				saw_clean_match = true
			}

			diag.bag_destroy(&match_bag)
			arena.destroy(&fixed)
		}
		testing.expect(t, saw_oom, "4 KiB Static_VM arena must trigger clean OOM inside match_scoped_css / _Class_Collector spill")
		testing.expect(t, saw_clean_match, "128 KiB Static_VM arena must complete match cleanly")
	}
}
