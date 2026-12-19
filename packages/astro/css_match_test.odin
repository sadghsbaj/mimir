#+vet explicit-allocators
package mimir_astro

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_semantic "mimir_css:semantic"

@(private = "file")
_run_css_match :: proc(
	t: ^testing.T,
	ar: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
) -> Css_Match_Result {
	ar_err := arena.init(ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte})
	testing.expect_value(t, ar_err, nil)
	_ = diag.bag_init(bag, {}, arena.allocator(ar))

	desc, _ := source.descriptor_from_path("test.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "test.astro", text = src, desc = desc}
	pres := parse(ar, &sf, bag, ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.oom_hit, "parse ok")

	res: Css_Match_Result
	if len(pres.doc.styles) > 0 && pres.doc.styles[0].stylesheet != nil {
		cres := css_semantic.analyze(ar, pres.doc.styles[0].stylesheet, &sf, bag)
		testing.expect(t, cres.sem != nil && !cres.oom_hit, "css semantic ok")
		res = match_scoped_css(ar, pres.doc, pres.doc.styles[0], cres.sem, bag)
	}
	return res
}

@(private = "file")
_bag_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(test)
test_css_match_basic_and_combinators :: proc(t: ^testing.T) {
	src := `<main id="app" data-role="primary">
	<section class="card active">
		<h1>Title</h1>
		<p class="lead">Hello</p>
		<span class="badge">New</span>
	</section>
</main>
<style>
	main#app { display: block; }
	.card.active > h1 { color: red; }
	h1 + p.lead { margin: 0; }
	h1 ~ span.badge { font-size: 12px; }
	[data-role="primary"] .card { padding: 8px; }
	.nonexistent { color: gray; }
	section > span.badge { color: blue; }
	p.lead > h1 { color: green; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.matched_count, u32(6))
	testing.expect_value(t, len(res.unused), 2)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 2)
}

@(test)
test_css_match_nested_host_expr_and_dynamic_attrs :: proc(t: ^testing.T) {
	src := `---
const items = ["a", "b"];
const show = true;
const extra = { "data-x": "1" };
const htmlStr = "<article class='injected'><em>hi</em></article>";
---
<ul class:list={["list", { active: show }]}>
	{items.map((item) => <li class="row"><a href="/x">{item}</a></li>)}
</ul>
{show && <div class="alert">Warn</div>}
{ <p class="imp-a">1</p> <p class="imp-b">2</p> }
<div {...extra}></div>
<div class="host" set:html={htmlStr}></div>
<style>
	ul.list.active > li.row a { color: navy; }
	li.row + li.row { border-top: 1px solid #ccc; }
	.alert { color: orange; }
	p.imp-a + p.imp-b { margin-top: 4px; }
	.from-spread[data-x="1"] { display: flex; }
	.host article.injected em { font-style: italic; }
	table.never-matches { opacity: 0; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.matched_count, u32(6))
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
}

@(test)
test_css_match_global_root_keyframes_and_validation :: proc(t: ^testing.T) {
	src := `<div class="card"><p>Body</p></div>
<style>
	:root { --accent: blue; }
	:global(body) { margin: 0; }
	:global(.dark) .card { background: black; }
	.card :global(> .dynamic-child) { color: white; }
	.card :global(ul, ol) { padding-left: 1rem; }
	::view-transition-old(root) { animation: fade 0.2s; }
	@keyframes fade { from { opacity: 0; } to { opacity: 1; } }
	:global() { color: red; }
	:host(:global(a, b)) { color: blue; }
	.ghost :global(span) { color: pink; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	// `.card` rules match; `:root`, `:global(body)`, `::view-transition*`, `:host(...)`, `@keyframes`, `:global()` are skipped; `.ghost :global(span)` is unused!
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_EMPTY_GLOBAL), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_INVALID_GLOBAL), 1)
}

@(test)
test_css_match_nesting_pseudos_fragments_and_global_style :: proc(t: ^testing.T) {
	src := `<section class="panel">
	<>
		<h2 class="title">Heading</h2>
	</>
	<Fragment>
		<p class="body">Copy</p>
	</Fragment>
	<Card>
		<footer class="foot">Done</footer>
	</Card>
</section>
<style>
	@media (min-width: 640px) {
		.panel {
			& > .title { font-weight: bold; }
			.title + .body { margin-top: 1rem; }
			&:has(> .title) { border: 1px solid; }
			:is(.title, .missing) { letter-spacing: 0.02em; }
			.body:not(.title) { line-height: 1.5; }
			.foot { font-size: 0.875rem; }
			.title:not(.title) { display: none; }
		}
	}
</style>
<style is:global>
	.global-unused-is-allowed { color: red; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	// Only `.panel .title:not(.title)` should be unused!
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)

	// Confirm `<style is:global>` is completely skipped when passed to `match_scoped_css`.
	desc, _ := source.descriptor_from_path("test.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "test.astro", text = src, desc = desc}
	pres := parse(&ar, &sf, nil, ASTRO_OPTIONS_DEFAULT)
	testing.expect_value(t, len(pres.doc.styles), 2)
	cres2 := css_semantic.analyze(&ar, pres.doc.styles[1].stylesheet, &sf, nil)
	res2 := match_scoped_css(&ar, pres.doc, pres.doc.styles[1], cres2.sem, &bag)
	testing.expect_value(t, res2.total_checked, u32(0))
	testing.expect_value(t, len(res2.unused), 0)
}

@(test)
test_css_match_never_scoped_and_large_budget :: proc(t: ^testing.T) {
	// Zero implicit context.allocator usage proof + large >256 sibling BFS path.
	var_ar: arena.Arena
	testing.expect_value(t, arena.init(&var_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&var_ar)

	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 16 * 1024, arena.allocator(&var_ar))
	strings.write_string(&b, "<head><title>T</title><meta charset=\"utf-8\"></head><div class=\"wrap\">")
	for i in 0 ..< 300 {
		if i == 0 {
			strings.write_string(&b, "<span class=\"first\">0</span>")
		} else if i == 299 {
			strings.write_string(&b, "<span class=\"last\">end</span>")
		} else {
			strings.write_string(&b, "<i>x</i>")
		}
	}
	strings.write_string(&b, "</div><style>title { color: red; } .first ~ .last { color: green; }</style>")
	src := strings.to_string(b)

	desc, _ := source.descriptor_from_path("large.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "large.astro", text = src, desc = desc}

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	pres := parse(&var_ar, &sf, nil, ASTRO_OPTIONS_DEFAULT)
	cres := css_semantic.analyze(&var_ar, pres.doc.styles[0].stylesheet, &sf, nil)
	mres := match_scoped_css(&var_ar, pres.doc, pres.doc.styles[0], cres.sem, nil)

	// `title` is in NEVER_SCOPED_ELEMENTS (unused in scoped style), `.first ~ .last` matches via >256 BFS!
	testing.expect_value(t, mres.oom_hit, false)
	testing.expect_value(t, mres.matched_count, u32(1))
	testing.expect_value(t, len(mres.unused), 1)
}
