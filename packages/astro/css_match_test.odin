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

@(test)
test_css_match_class_list_exact_repro_and_accumulation :: proc(t: ^testing.T) {
	// Exact repro: `class:list={["card", { active: isActive }]}` must NOT silence H5850 for unused selectors!
	{
		src := `---
const isActive = true;
---
<div class:list={["card", { active: isActive }]}>Hello</div>
<style>
	.card { padding: 1rem; }
	.active { font-weight: bold; }
	.unused-selector-with-class-list { color: red; }
</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.matched_count, u32(2))
		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
		if len(res.unused) == 1 {
			testing.expect_value(t, res.unused[0].canonical, ".unused-selector-with-class-list")
		}
	}

	// Multiple `class` + `class:list` attributes accumulate cleanly while still flagging `.orphan`.
	{
		src := `---
const cond = true;
const flag = false;
---
<div class="base" class:list={[{ active: cond }, cond && "extra", flag ? "a" : "b", null || "fb", undefined ?? "def"]}></div>
<style>
	.base { display: block; }
	.active { color: blue; }
	.extra { margin: 0; }
	.a { opacity: 1; }
	.b { opacity: 0.5; }
	.fb { padding: 2px; }
	.def { gap: 4px; }
	.orphan { display: none; }
</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.matched_count, u32(7))
		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
	}
}

@(test)
test_css_match_class_list_set_nested_objects_and_ts_wrappers :: proc(t: ^testing.T) {
	// `new Set([...])`, nested arrays, elisions, spread array literal, shorthand `{ active }`,
	// multi-token keys, computed literal/conditional keys, static false/true values, TS `as const`/`satisfies`.
	src := `---
const active = true;
const cond = false;
const flag = true;
---
<div class:list={[
	new Set(["s1", "s2", { s3: cond }]),
	new Set(),
	["nested", , ...["spread-a", "spread-b"]],
	{ active, "foo bar": cond, ["c1"]: cond, [flag ? "c2" : "c3"]: true, off: false, on: true },
	("paren" as const),
	("sat" satisfies string),
	(0, "seq"),
	42,
	0,
	null,
	undefined,
	false,
	true,
	void 0,
	!cond,
]}></div>
<style>
	.s1, .s2, .s3 { display: flex; }
	.nested { color: red; }
	.spread-a { color: green; }
	.spread-b { color: blue; }
	.active { font-weight: bold; }
	.foo.bar { gap: 4px; }
	.c1, .c2, .c3 { border: 1px solid; }
	.on { opacity: 1; }
	.paren { margin: 0; }
	.sat { padding: 0; }
	.seq { top: 0; }
	.off { display: none; }
	.never-used { visibility: hidden; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	// `.off` (static `false` -> emitted into `cond_cls` for feature-toggle safety) matches;
	// only `.never-used` is unused!
	testing.expect_value(t, len(res.unused), 1)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
	if len(res.unused) == 1 {
		testing.expect_value(t, res.unused[0].canonical, ".never-used")
	}
}

@(test)
test_css_match_class_expr_templates_and_opaque_escape_hatches :: proc(t: ^testing.T) {
	// Static `class={expr}` and whitespace-isolated template literals resolve precisely.
	{
		src := `---
const cond = true;
const flag = false;
---
<div class={flag ? "yes" : "no"}></div>
<span class=` + "`tpl-base ${cond ? 'tpl-cond' : ''}`" + `></span>
<p class:list={[` + "`list-tpl ${cond && 'list-opt'}`" + `]}></p>
<style>
	.yes { color: green; }
	.no { color: red; }
	.tpl-base.tpl-cond { font-weight: bold; }
	.list-tpl.list-opt { text-decoration: underline; }
	.unused-expr-class { display: none; }
</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.matched_count, u32(4))
		testing.expect_value(t, len(res.unused), 1)
		testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 1)
	}

	// Every opaque escape hatch MUST stay conservative (zero false positives).
	opaque_cases := [?]string{
		`<div class:list={[dynVar]}></div>`,
		`<div class:list={cls}></div>`,
		`<div class:list={getClasses()}></div>`,
		`<div class:list={{ ...obj }}></div>`,
		`<div class:list={{ [dynKey]: true }}></div>`,
		`<div class:list={[...dynArr]}></div>`,
		`<div class:list={[new Set(dynItems)]}></div>`,
		`<div class:list={[` + "`btn-${x}`" + `]}></div>`,
		`<div class={dynVar}></div>`,
		`<div class=` + "`btn-${x}`" + `></div>`,
		`<div class=` + "`${a}${b}`" + `></div>`,
	}
	for el_markup in opaque_cases {
		src := strings.concatenate({
			el_markup,
			`<style>.arbitrary-dynamic-class { color: purple; }</style>`,
		}, context.allocator)
		defer delete(src, context.allocator)

		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expectf(t, len(res.unused) == 0, "opaque case %s should not flag unused", el_markup)
	}
}

@(test)
test_css_match_class_list_not_and_attr_selectors :: proc(t: ^testing.T) {
	src := `---
const isActive = true;
---
<div class:list={["card", { active: isActive, pinned: true }]}></div>
<style>
	div:not(.active) { opacity: 0.8; }
	div:not(.card) { display: none; }
	div:not(.pinned) { visibility: hidden; }
	[class] { box-sizing: border-box; }
	[class~="card"] { padding: 8px; }
	[class~="active"] { color: blue; }
	[class~="ACTIVE" i] { border-color: blue; }
	[class~="orphan"] { color: red; }
	div:not([class=""]) { margin: 4px; }
	[class^="ca"] { line-height: 1.4; }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	res := _run_css_match(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, res.oom_hit, false)
	// Unused: `div:not(.card)`, `div:not(.pinned)`, `[class~="orphan"]` (3 total).
	// Matched: `div:not(.active)`, `[class]`, `[class~="card"]`, `[class~="active"]`,
	//          `[class~="ACTIVE" i]`, `div:not([class=""])`, `[class^="ca"]` (7 total).
	testing.expect_value(t, res.matched_count, u32(7))
	testing.expect_value(t, len(res.unused), 3)
	testing.expect_value(t, _bag_count_code(&bag, DIAG_H_ASTRO_CSS_UNUSED_SELECTOR), 3)
}

@(test)
test_css_match_class_list_depth_guard_spill_and_panic_alloc :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	// 1. >32 nested arrays hits MAX_CLASS_EXPR_DEPTH gracefully (conservative opaque, zero crash, zero implicit alloc).
	deep_b: strings.Builder
	strings.builder_init_len_cap(&deep_b, 0, 512, arena.allocator(&ar))
	strings.write_string(&deep_b, `<div class:list={`)
	for _ in 0 ..< 40 {
		strings.write_byte(&deep_b, '[')
	}
	strings.write_string(&deep_b, `"deep"`)
	for _ in 0 ..< 40 {
		strings.write_byte(&deep_b, ']')
	}
	strings.write_string(&deep_b, `}></div><style>.deep { color: red; } .anything { color: blue; }</style>`)
	deep_src := strings.to_string(deep_b)

	// 2. >16 classes triggers cold arena spill cleanly under `runtime.panic_allocator()`.
	spill_b: strings.Builder
	strings.builder_init_len_cap(&spill_b, 0, 1024, arena.allocator(&ar))
	strings.write_string(&spill_b, `<div class:list={[`)
	for i in 0 ..< 20 {
		if i > 0 {
			strings.write_string(&spill_b, ", ")
		}
		strings.write_string(&spill_b, `"c`)
		strings.write_int(&spill_b, i)
		strings.write_byte(&spill_b, '"')
	}
	strings.write_string(&spill_b, `, { `)
	for i in 0 ..< 20 {
		if i > 0 {
			strings.write_string(&spill_b, ", ")
		}
		strings.write_string(&spill_b, `d`)
		strings.write_int(&spill_b, i)
		strings.write_string(&spill_b, `: cond`)
	}
	strings.write_string(&spill_b, ` }]}></div><style>.c0, .c19, .d0, .d19 { color: green; } .not-in-list { color: red; }</style>`)
	spill_src := strings.to_string(spill_b)

	desc, _ := source.descriptor_from_path("guard.astro")
	deep_sf := source.Source_File{id = sp.Source_Id(0), path = "deep.astro", text = deep_src, desc = desc}
	spill_sf := source.Source_File{id = sp.Source_Id(1), path = "spill.astro", text = spill_src, desc = desc}

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Deep >32 nesting: degrades conservatively to opaque -> 0 unused.
	deep_pres := parse(&ar, &deep_sf, nil, ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, deep_pres.doc != nil && !deep_pres.oom_hit)
	deep_cres := css_semantic.analyze(&ar, deep_pres.doc.styles[0].stylesheet, &deep_sf, nil)
	deep_mres := match_scoped_css(&ar, deep_pres.doc, deep_pres.doc.styles[0], deep_cres.sem, nil)
	testing.expect_value(t, deep_mres.oom_hit, false)
	testing.expect_value(t, len(deep_mres.unused), 0)

	// >16 static + >16 conditional spill: matches all 4 used selectors and flags `.not-in-list`.
	spill_pres := parse(&ar, &spill_sf, nil, ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, spill_pres.doc != nil && !spill_pres.oom_hit)
	spill_cres := css_semantic.analyze(&ar, spill_pres.doc.styles[0].stylesheet, &spill_sf, nil)
	spill_mres := match_scoped_css(&ar, spill_pres.doc, spill_pres.doc.styles[0], spill_cres.sem, nil)
	testing.expect_value(t, spill_mres.oom_hit, false)
	testing.expect_value(t, spill_mres.matched_count, u32(4))
	testing.expect_value(t, len(spill_mres.unused), 1)
}

@(test)
test_css_match_redteam_object_overrides_rollback_and_modes :: proc(t: ^testing.T) {
	// 1. Object_Expr overrides & opaque rollback MUST never pollute `static_classes` and falsely flag `div:not(.a)`.
	no_false_not_cases := [?]string{
		`<div class:list={[{ a: true, a: false }]}></div>`,
		`<div class:list={[{ a: true, a: cond }]}></div>`,
		`<div class:list={[{ a: true, [dynKey]: false }]}></div>`,
		`<div class:list={[{ a: true, ...dynObj }]}></div>`,
		`<div class:list={[{ a: true, ...{ a: false } }]}></div>`,
		`<div class:list={[{ a: true, ...{ b: true, ...dynObj } }]}></div>`,
		`<div class:list={[{ a: true, __proto__: dynObj }]}></div>`,
		`<div class:list={[{ a: false }]}></div>`,
	}
	for el_markup in no_false_not_cases {
		src := strings.concatenate({
			el_markup,
			`<style>div:not(.a) { opacity: 0.5; }</style>`,
		}, context.allocator)
		defer delete(src, context.allocator)

		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expectf(t, len(res.unused) == 0, "redteam case %s must NOT flag div:not(.a) unused", el_markup)
	}

	// 2. `{ __proto__: dynObj }` must be opaque (zero FPs on inherited prototype keys).
	{
		src := `<div class:list={[{ a: true, __proto__: dynObj }]}></div><style>.inherited-key { color: red; }</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, len(res.unused), 0)
	}

	// 3. Static `class:list="a b"` (string without `{}`), `:not([class])`, `:not([class~="card"])`.
	{
		src := `<div class:list="a b"></div>
<style>
	.a.b { display: block; }
	div:not(.a) { display: none; }
	div:not([class]) { margin: 0; }
	div:not([class~="a"]) { padding: 0; }
	.unused-str-list { color: red; }
</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)
		testing.expect_value(t, res.oom_hit, false)
		// `div:not(.a)` and `.unused-str-list` are unused; `:not([class])` and `:not([class~="a"])` stay conservative (0 FPs).
		testing.expect_value(t, res.matched_count, u32(3))
		testing.expect_value(t, len(res.unused), 2)
	}

	// 4. `class:list={new Set("abc")}`, `class={[...]}`, `class={{...}}`, `class={new Set([...])}`,
	//    and non-canonical numeric literals (`0x10`, `1_000`, `1.0`, `1e2`) MUST stay opaque (0 FPs).
	extra_opaque_cases := [?]string{
		`<div class:list={new Set("abc")}></div>`,
		`<div class={["a", "b"]}></div>`,
		`<div class={{ a: true }}></div>`,
		`<div class={new Set(["a"])}></div>`,
		`<div class:list={[0x10]}></div>`,
		`<div class:list={[1_000]}></div>`,
		`<div class:list={[1.0]}></div>`,
		`<div class:list={[1e2]}></div>`,
		`<div class:list={[{ 0x10: true }]}></div>`,
	}
	for el_markup in extra_opaque_cases {
		src := strings.concatenate({
			el_markup,
			`<style>.arbitrary-opaque { color: teal; }</style>`,
		}, context.allocator)
		defer delete(src, context.allocator)

		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expectf(t, len(res.unused) == 0, "opaque case %s must not flag unused", el_markup)
	}

	// 5. `allow_clsx == false` (`To_String` mode): `0`/`false`/`null`/`undefined`/`.And` stringify instead of dropping.
	{
		src := `---
const cond = false;
---
<div class={cond && "on"}></div>
<span class={0}></span>
<p class={null}></p>
<b class={void 0}></b>
<style>
	div.false { color: red; }
	div.on { color: green; }
	span.\30 { color: blue; }
	p.null { color: orange; }
	b.undefined { color: gray; }
	.never-stringified { display: none; }
</style>`
		ar: arena.Arena
		bag: diag.Diag_Bag
		res := _run_css_match(t, &ar, &bag, src)
		defer arena.destroy(&ar)

		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.matched_count, u32(5))
		testing.expect_value(t, len(res.unused), 1)
		if len(res.unused) == 1 {
			testing.expect_value(t, res.unused[0].canonical, ".never-stringified")
		}
	}

	// 6. Tight `.Static_VM` OOM sweep during `_class_vec_push` spill under `runtime.panic_allocator()`:
	//    must degrade cleanly with `oom_hit = true` and zero panics/leaks.
	{
		parse_ar: arena.Arena
		testing.expect_value(t, arena.init(&parse_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
		defer arena.destroy(&parse_ar)

		b: strings.Builder
		strings.builder_init_len_cap(&b, 0, 2048, arena.allocator(&parse_ar))
		strings.write_string(&b, `<div class:list={[`)
		for i in 0 ..< 48 {
			if i > 0 {
				strings.write_string(&b, ", ")
			}
			strings.write_string(&b, `"tok`)
			strings.write_int(&b, i)
			strings.write_byte(&b, '"')
		}
		strings.write_string(&b, `]}></div><style>.tok0 { color: red; } .unused { color: blue; }</style>`)
		src := strings.to_string(b)

		desc, _ := source.descriptor_from_path("oom.astro")
		sf := source.Source_File{id = sp.Source_Id(0), path = "oom.astro", text = src, desc = desc}
		pres := parse(&parse_ar, &sf, nil, ASTRO_OPTIONS_DEFAULT)
		testing.expect(t, pres.doc != nil && !pres.oom_hit)
		cres := css_semantic.analyze(&parse_ar, pres.doc.styles[0].stylesheet, &sf, nil)
		testing.expect(t, cres.sem != nil && !cres.oom_hit)

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		// Sweep exact remaining-byte budgets in a `.Static_VM` arena so OOM hits inside
		// `_template_index_build` and `_class_vec_push` spill cleanly under `runtime.panic_allocator()`.
		hit_oom := false
		hit_ok := false
		for rem in ([?]uint{64, 256, 512, 1024, 1536, 2048, 3072, 4096, 16384}) {
			tight: arena.Arena
			testing.expect_value(t, arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = 64 * mem.Kilobyte}), nil)
			avail := tight.curr_block.reserved - uint(tight.cur - uintptr(tight.curr_block.base))
			if avail > rem {
				_, _ = arena.alloc_bytes_raw(&tight, avail - rem, 1)
			}
			mres := match_scoped_css(&tight, pres.doc, pres.doc.styles[0], cres.sem, nil)
			if mres.oom_hit {
				hit_oom = true
			} else {
				hit_ok = true
			}
			arena.destroy(&tight)
		}
		testing.expect(t, hit_oom, "tight Static_VM sweep must trigger OOM gracefully without panic")
		testing.expect(t, hit_ok, "sufficient Static_VM budget must succeed cleanly")
	}
}
