#+vet explicit-allocators
package lint_web

import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import lint_core "mimir_lint:core"
import astro "../../astro"

@(private = "file")
_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_find_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> (^diag.Diagnostic, bool) {
	for &d in bag.items {
		if d.code == code {
			return &d, true
		}
	}
	return nil, false
}

// =============================================================================
// 1. CSS Property & Descriptor Table Invariants
// =============================================================================

@(test)
test_css_property_table_invariants :: proc(t: ^testing.T) {
	testing.expect(t, len(KNOWN_CSS_PROPERTIES) >= 550, "expected >= 550 standard CSS properties")
	for i in 0 ..< len(KNOWN_CSS_PROPERTIES) {
		prop := KNOWN_CSS_PROPERTIES[i]
		testing.expect(t, len(prop) > 0, "empty property entry")
		for j in 0 ..< len(prop) {
			c := prop[j]
			testing.expect(t, !(c >= 'A' && c <= 'Z'), "CSS property table entry must be lowercase")
		}
		if i > 0 {
			prev := KNOWN_CSS_PROPERTIES[i - 1]
			testing.expect(t, prev < prop, "KNOWN_CSS_PROPERTIES must be strictly ascending with zero duplicates")
		}
	}

	for i in 0 ..< len(KNOWN_CSS_DESCRIPTORS) {
		desc := KNOWN_CSS_DESCRIPTORS[i]
		testing.expect(t, len(desc) > 0, "empty descriptor entry")
		for j in 0 ..< len(desc) {
			c := desc[j]
			testing.expect(t, !(c >= 'A' && c <= 'Z'), "CSS descriptor table entry must be lowercase")
		}
		if i > 0 {
			prev := KNOWN_CSS_DESCRIPTORS[i - 1]
			testing.expect(t, prev < desc, "KNOWN_CSS_DESCRIPTORS must be strictly ascending with zero duplicates")
		}
	}

	// Spot-check modern CSS4, Anchor, Container, View Transition, Scroll-Driven, and SVG properties.
	modern_props := [?]string{
		"container-type",
		"container-name",
		"anchor-name",
		"position-anchor",
		"position-area",
		"position-try-fallbacks",
		"view-transition-name",
		"view-transition-class",
		"animation-timeline",
		"scroll-timeline-name",
		"text-wrap",
		"text-box-trim",
		"field-sizing",
		"interpolate-size",
		"overlay",
		"d",
		"fill",
		"stroke",
		"stroke-width",
		"paint-order",
		"COLOR",
	}
	for p in modern_props {
		testing.expect(t, is_known_css_property(p), "expected known CSS property")
	}
	testing.expect(t, !is_known_css_property("colr"), "misspelled property must not match")
	testing.expect(t, !is_known_css_property("not-a-real-prop"), "unknown property must not match")
}

// =============================================================================
// 2. HTML5 Rules + Shared Markup Security Rules
// =============================================================================

@(test)
test_html_require_img_alt :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `<!doctype html>
<html>
  <body>
    <img src="hero.png">
    <img src="ok.png" alt="Hero banner">
    <img src="decorative.png" alt="">
    <img src="hidden.png" aria-hidden="true">
    <img src="pres.png" role="presentation">
    <img src="none.png" role="none">
  </body>
</html>`
	lint_html_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT), 1)
	d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT)
	testing.expect(t, ok, "expected html/require-img-alt diagnostic")
	if ok {
		testing.expect_value(t, d.tag, "html/require-img-alt")
		testing.expect_value(t, src[d.span.start:d.span.end], `<img src="hero.png">`)
	}
}

@(test)
test_html_no_duplicate_id :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `<div id="app"></div>
<section id="app"></section>
<span id=""></span>
<span id=""></span>
<p id="item-{i}"></p>
<p id="item-{i}"></p>
<footer id="unique"></footer>`
	lint_html_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 1)
	d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID)
	testing.expect(t, ok, "expected html/no-duplicate-id diagnostic")
	if ok {
		testing.expect_value(t, d.tag, "html/no-duplicate-id")
		testing.expect_value(t, d.severity, diag.Severity.Error)
		testing.expect_value(t, len(d.labels), 1)
		if len(d.labels) == 1 {
			testing.expect_value(t, d.labels[0].kind, diag.Label_Kind.Prev_Decl)
			testing.expect_value(t, src[d.labels[0].span.start:d.labels[0].span.end], `id="app"`)
		}
	}
}

@(test)
test_html_security_unsafe_href_and_target_blank :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `<a href="  JaVaScRiPt:alert(1)">bad1</a>
<a href="vbscript:msgbox(1)">bad2</a>
<iframe src="data:text/html,<script>alert(1)</script>"></iframe>
<form action="javascript:void(0)"><button formaction="javascript:x()"></button></form>
<a href="https://example.com" target="_blank">unsafe blank</a>
<a href="https://example.com" target="_blank" rel="noopener">safe1</a>
<a href="https://example.com" target="_blank" rel="external noreferrer">safe2</a>
<a href="https://example.com" target="_blank" rel="external">missing token</a>`
	lint_html_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 5)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 2)

	// Verify .Safe auto-fix on target="_blank" without rel, and NO fix when rel already exists.
	safe_fix_count := 0
	no_fix_count := 0
	for &d in bag.items {
		if d.code == lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK {
			safety, has_fix := diag.diag_fix_safety(&d)
			if has_fix {
				testing.expect_value(t, safety, diag.Fix_Safety.Safe)
				safe_fix_count += 1
			} else {
				no_fix_count += 1
			}
		}
	}
	testing.expect_value(t, safe_fix_count, 1)
	testing.expect_value(t, no_fix_count, 1)

	// Verify applying the .Safe fix produces valid markup with rel="noopener noreferrer".
	single_src := `<a href="https://example.com" target="_blank">go</a>`
	bag2: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag2, {}, alloc), nil)
	defer diag.bag_destroy(&bag2)

	lint_html_source(single_src, nil, {}, &bag2, nil, alloc)
	edits := lint_core.collect_applicable_edits(bag2.items[:], .Safe_Only, alloc, u32(len(single_src)))
	defer if edits != nil { delete(edits, alloc) }
	testing.expect_value(t, len(edits), 1)
	fixed, apply_err := source.apply_edits(single_src, edits, alloc)
	testing.expect_value(t, apply_err, nil)
	defer delete(fixed, alloc)
	testing.expect_value(t, fixed, `<a href="https://example.com" target="_blank" rel="noopener noreferrer">go</a>`)
}

// =============================================================================
// 3. CSS Rules (Duplicate Declarations, Empty Blocks, Unknown Properties)
// =============================================================================

@(test)
test_css_duplicate_declarations_and_fallback_fp_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// Intentional progressive-enhancement fallbacks MUST produce zero diagnostics.
	fallbacks := `.hero {
  height: 100vh;
  height: 100dvh;
  background: #ffffff;
  background: linear-gradient(to bottom, #fff, #000);
  color: rgb(255 0 0);
  color: oklch(0.6 0.2 30);
  display: -webkit-box;
  display: flex;
  position: -webkit-sticky;
  position: sticky;
  width: -moz-fit-content;
  width: fit-content;
  padding: 16px;
  padding: env(safe-area-inset-top);
  font-size: 16px;
  font-size: clamp(14px, 2vw, 20px);
  border-color: #333;
  border-color: var(--border);
  --Theme: light;
  --theme: dark;
}`
	lint_css_source(fallbacks, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, len(bag.items), 0)

	// Real accidental duplicates MUST be flagged.
	diag.bag_reset(&bag)
	dupes := `.bad {
  color: red;
  color: blue;
  margin: 4px;
  margin: 8px;
  padding-top: 10px;
  padding-top: 20px;
  height: 100dvh;
  height: 100dvh;
}`
	lint_css_source(dupes, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS), 4)
	d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS)
	testing.expect(t, ok, "expected duplicate declaration diag")
	if ok {
		testing.expect_value(t, len(d.labels), 1)
	}
}

@(test)
test_css_no_empty_block :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `.empty {}
.commented { /* intentionally empty */ }
@media (min-width: 600px) {}
@supports (display: grid) {}
@layer reset;
@layer utilities {}
@keyframes hold {
  0%, 50% {}
  100% { opacity: 0; }
}
.nonempty { color: red; }`
	lint_css_source(src, nil, {}, &bag, nil, alloc)

	// .empty, @media, @supports -> 3 empty blocks.
	// .commented (comment FP guard), @layer reset; / @layer utilities {} (layer order!),
	// and @keyframes 0%, 50% {} stops (hold animation state!) -> ALL allowed!
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK), 3)
	d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK)
	testing.expect(t, ok, "expected css/no-empty-block diag")
	if ok {
		safety, has_fix := diag.diag_fix_safety(d)
		testing.expect(t, has_fix, "expected .Safe auto-fix on css/no-empty-block")
		testing.expect_value(t, safety, diag.Fix_Safety.Safe)
	}
}

@(test)
test_css_no_unknown_property :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `.card {
  color: red;
  --custom-token: 42px;
  -webkit-line-clamp: 3;
  -moz-osx-font-smoothing: grayscale;
  container-type: inline-size;
  anchor-name: --my-anchor;
  view-transition-name: card;
  text-wrap: balance;
  colr: blue;
  fake-prop: 1px;
}
@font-face {
  font-family: "Inter";
  src: url("/inter.woff2") format("woff2");
  font-display: swap;
  unicode-range: U+0000-00FF;
  size-adjust: 100%;
  ascent-override: 90%;
  descent-override: 20%;
  line-gap-override: 0%;
}
@property --angle {
  syntax: "<angle>";
  inherits: false;
  initial-value: 0deg;
}
@counter-style thumbs {
  system: cyclic;
  symbols: "+";
  suffix: " ";
  fallback: disc;
  speak-as: bullets;
}
@page {
  size: A4;
  marks: crop;
  bleed: 6pt;
  margin: 1cm;
}
@supports (totally-future-prop: 1) {
  .ok { display: grid; }
}`
	lint_css_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY), 2)
	testing.expect_value(t, len(bag.items), 2)
}

@(test)
test_css_base_offset_shifting :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// Standalone CSS parsed at offset 0, linted with base_offset = 100.
	css_src := `.a { colr: red; }`
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM}), nil)
	defer arena.destroy(&a)

	sf := source.Source_File{text = css_src, id = sp.Source_Id(1)}
	res := css_parser.parse(&a, &sf, nil)
	testing.expect(t, res.sheet != nil, "expected CSS stylesheet")

	lint_css(res.sheet, css_src, &sf, Web_Lint_Options{base_offset = 100}, &bag, nil, alloc)
	d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY)
	testing.expect(t, ok, "expected unknown property diagnostic")
	if ok {
		// "colr" is at bytes [5, 9) in css_src -> shifted to [105, 109).
		testing.expect_value(t, d.span.start, u32(105))
		testing.expect_value(t, d.span.end, u32(109))
	}
}

// =============================================================================
// 4. Svelte 5 Rules + Shared Markup Security + Embedded <style>
// =============================================================================

@(test)
test_svelte_rules_and_debug_autofix :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `<script>
  let count = $state(0);
  let items = $state([1, 2, 3]);
  let obj = $state({ a: 1 });
  let raw = $state.raw(10);

  // BAD: direct mutations of $state inside $derived and $derived.by
  const bad1 = $derived(count++);
  const bad2 = $derived.by(() => {
    items.push(4);
    obj.a = 2;
    raw += 1;
    return count;
  });

  // GOOD: local variable mutation, shadowed local variable, and non-mutating copy sort
  const good1 = $derived.by(() => {
    let acc = 0;
    acc++;
    return acc + count;
  });
  const good2 = $derived.by(() => {
    let count = 5;
    count += 1;
    return count;
  });
  const good3 = $derived.by(() => {
    return [...items].sort();
  });
  const good4 = $derived(items.slice().reverse());
</script>

{#each items as item}
  <p>{item}</p>
{/each}

{#each items as item (item)}
  <p id="item-{item}">{item}</p>
{/each}

{@debug count}
{@html raw}
<img src="x.png" />
<img {...props} />
<a href="javascript:alert(1)" target="_blank">bad</a>

<style>
  .box { colr: red; }
</style>`

	lint_svelte_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED), 4)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DEBUG_TAG), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY), 1)

	// Verify embedded <style> span points to exact "colr" slice in the host Svelte source!
	css_diag, css_ok := _find_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY)
	testing.expect(t, css_ok, "expected CSS diagnostic from Svelte <style>")
	if css_ok {
		testing.expect_value(t, src[css_diag.span.start:css_diag.span.end], "colr")
	}

	// Verify {@debug count} .Safe auto-fix deletes the exact tag!
	dbg_diag, dbg_ok := _find_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DEBUG_TAG)
	testing.expect(t, dbg_ok, "expected svelte/no-debug-tag diag")
	if dbg_ok {
		safety, has_fix := diag.diag_fix_safety(dbg_diag)
		testing.expect(t, has_fix, "expected .Safe fix on {@debug}")
		testing.expect_value(t, safety, diag.Fix_Safety.Safe)
		edits := diag.diag_fix_edits(dbg_diag)
		testing.expect_value(t, len(edits), 1)
		if len(edits) == 1 {
			testing.expect_value(t, src[edits[0].span.start:edits[0].span.end], "{@debug count}")
			testing.expect_value(t, edits[0].replacement, "")
		}
	}
}

// =============================================================================
// 5. Astro Rules + Shared Markup Security + Embedded <style>
// =============================================================================

@(test)
test_astro_unused_define_vars :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `---
const usedVar = "hello";
const unusedVar = "bye";
const primary = "#00f";
const unusedColor = "#f00";
---
<div class="box">Hi</div>

<script define:vars={{ usedVar, unusedVar }}>
  console.log(usedVar);
</script>

<style define:vars={{ primary, unusedColor }}>
  .box {
    color: var(--primary);
  }
</style>`

	lint_astro_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS), 2)
	found_unused_js := false
	found_unused_css := false
	for d in bag.items {
		if d.code == lint_core.DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS {
			if d.found == "unusedVar" {
				found_unused_js = true
			} else if d.found == "unusedColor" {
				found_unused_css = true
			}
		}
	}
	testing.expect(t, found_unused_js, "expected unusedVar flagged in <script define:vars>")
	testing.expect(t, found_unused_css, "expected unusedColor flagged in <style define:vars>")
}

@(test)
test_astro_non_serializable_client_props_and_security :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `---
import Widget from "./Widget.astro";
import Island from "./Island.tsx";
const rawHtml = "<b>hi</b>";
const props = { alt: "x" };
---
<!-- Static Astro component (no client:*): functions & Maps ARE allowed! -->
<Widget onClick={() => console.log("ok")} data={new Map()} sym={Symbol("ok")} />

<!-- Hydrated client:* islands: non-serializable props MUST be flagged; Map/Set are Astro-serializable! -->
<Island
  client:load
  title="ok"
  count={42}
  cache={new Map()}
  tags={new Set()}
  onClick={() => {}}
  handler={function() {}}
  sym={Symbol("id")}
  wm={new WeakMap()}
  ws={new WeakSet()}
  wr={new WeakRef({})}
  ctor={class {}}
/>

<div set:html={rawHtml}></div>
<img src="a.png" />
<img {...props} />
<a href="javascript:alert(1)" target="_blank">x</a>

<style>
  .empty {}
</style>`

	lint_astro_source(src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 7)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 0)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_REQUIRE_IMG_ALT), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK), 1)

	// Verify embedded <style> diagnostic span matches exact `{}` in host Astro source!
	css_diag, css_ok := _find_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_EMPTY_BLOCK)
	testing.expect(t, css_ok, "expected css/no-empty-block from Astro <style>")
	if css_ok {
		testing.expect_value(t, src[css_diag.span.start:css_diag.span.end], "{}")
	}
}

// =============================================================================
// 6. Reusable scratch_arena (P11) + Rule Config Overrides + Memory Safety
// =============================================================================

@(test)
test_reusable_scratch_arena_and_rule_config :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// Run all 4 source linters repeatedly with the same scratch_arena and verify zero leaks / dirty-state bugs.
	for _ in 0 ..< 4 {
		diag.bag_reset(&bag)
		lint_html_source(`<img src="x.png"><div id="a"></div><div id="a"></div>`, nil, {}, &bag, &scratch, alloc)
		testing.expect_value(t, len(bag.items), 2)

		diag.bag_reset(&bag)
		lint_css_source(`.x { colr: red; } .y {}`, nil, {}, &bag, &scratch, alloc)
		testing.expect_value(t, len(bag.items), 2)

		diag.bag_reset(&bag)
		lint_svelte_source(`{@debug x}<style>.z { badprop: 1; }</style>`, nil, {}, &bag, &scratch, alloc)
		testing.expect_value(t, len(bag.items), 2)

		diag.bag_reset(&bag)
		lint_astro_source(`<div set:html={x}></div><style>.w {}</style>`, nil, {}, &bag, &scratch, alloc)
		testing.expect_value(t, len(bag.items), 2)
	}

	// Verify scratch arena rewound completely after temp_end.
	testing.expect_value(t, arena.total_used(&scratch), uint(0))

	// Verify disabling a rule via Rule_Config suppresses its diagnostic.
	cfg := lint_core.default_rule_config()
	cfg.severities[.Html_Require_Img_Alt] = .Off
	diag.bag_reset(&bag)
	lint_html_source(`<img src="x.png">`, nil, Web_Lint_Options{rules = &cfg}, &bag, &scratch, alloc)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_edge_cases_security_and_svelte_ts_and_astro_directives :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// HTML edge cases: entity-obfuscated javascript: URL, SVG xlink:href, <area target="_blank">,
	// triple duplicate id (2nd and 3rd both point to 1st).
	html_src := `<a href="java&#x09;script:alert(1)">obfuscated</a>
<svg><a xlink:href="javascript:void(0)"></a></svg>
<map><area href="https://example.com" TARGET="_BLANK" /></map>
<div id="dup"></div><p id="dup"></p><span id="dup"></span>`
	lint_html_source(html_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 2)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 2)

	// Svelte TS runes edge cases: Map/Set mutators, delete, local array push allowed, dynamic id skipped.
	diag.bag_reset(&bag)
	svelte_src := `<script lang="ts">
  let map = $state<Map<string, number>>(new Map());
  let list = $state<number[]>([]);
  let rec = $state<{ a?: number }>({});

  const bad = $derived.by(() => {
    map.set("k", 1);
    map.delete("k");
    map.clear();
    list.splice(0, 1);
    list.sort();
    delete rec.a;
    return 0;
  });

  const ok = $derived.by(() => {
    const tmp: number[] = [];
    tmp.push(1);
    tmp.sort();
    return tmp.length;
  });
</script>
<div id={dynamicId}></div>
<div id={dynamicId}></div>`
	lint_svelte_source(svelte_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED), 6)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 0)

	// Astro edge cases: comments/strings/member-access do not count as define:vars uses,
	// shorthand object property DOES count, all client:* directives checked, serializable props allowed.
	diag.bag_reset(&bag)
	astro_src := `---
import Island from "./Island.tsx";
const usedShort = 1;
const onlyComment = 2;
const onlyMember = 3;
const cssCommentOnly = "red";
---
<div id={` + "`item-${usedShort}`" + `}></div>
<div id={` + "`item-${usedShort}`" + `}></div>
<Island client:idle ok={new Date()} okMap={new Map()} okSet={new Set()} cfg={{ cb: () => {} }} />
<Island client:visible fn={() => 1} />
<Island client:media="(max-width: 600px)" s={Symbol("a")} />
<Island client:only="react" m={new WeakMap()} />

<script define:vars={{ usedShort, onlyComment, onlyMember }}>
  // onlyComment
  const obj = { usedShort };
  console.log("onlyComment", obj.onlyMember);
</script>

<style define:vars={{ cssCommentOnly }}>
  /* var(--cssCommentOnly) */
  .a { color: blue; }
</style>`
	lint_astro_source(astro_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 0)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 4)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS), 3)
}

@(test)
test_redteam_regressions_css_svelte_astro :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// 1. CSS: modern W3C properties, Tailwind @plugin options, unknown at-rule descriptors,
	//    and @font-face distinct src fallbacks (while catching exact src duplicates & nested bad props).
	css_src := `.modern {
  frame-sizing: auto;
  column-height: 10em;
  masonry-direction: row;
  overflow-clip-margin-block: 4px;
  text-decoration-trim: auto;
}
view-transition {
  navigation: auto;
}
@plugin "@tailwindcss/forms" {
  strategy: "class";
  className: wysiwyg;
}
@custom-at-rule {
  custom-descriptor: 1;
  .nested-bad { colr: red; }
}
@font-face {
  font-family: "Legacy";
  src: url("legacy.eot");
  src: url("legacy.woff2");
}
@font-face {
  font-family: "ExactDup";
  src: url("dup.woff2");
  src: url("dup.woff2");
}`
	lint_css_source(css_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS), 1)

	// 2. Svelte 5: mutually exclusive {#if}/{:else}, {#await}/{:then}/{:catch}, {#each}/{:else} IDs
	//    must not false-positive, while outer-sibling duplicates (before or after) MUST still trigger.
	diag.bag_reset(&bag)
	svelte_ids_src := `{#if open}
  <div id="modal">Open</div>
{:else}
  <div id="modal">Closed</div>
{/if}
{#await promise}
  <span id="status">Loading</span>
{:then val}
  <span id="status">{val}</span>
{:catch err}
  <span id="status">{err}</span>
{/await}
{#each items as item (item.id)}
  <p id="list-box">{item.name}</p>
{:else}
  <p id="list-box">Empty</p>
{/each}
<div id="modal">Conflicts with branch above</div>`
	lint_svelte_source(svelte_ids_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_HTML_NO_DUPLICATE_ID), 1)

	// 3. Svelte 5: deferred closures inside $derived/$derived.by must NOT false-positive,
	//    while synchronous IIFEs and array callbacks (.map/.forEach) MUST still be flagged.
	diag.bag_reset(&bag)
	svelte_derived_src := `<script>
  let count = $state(0);
  let items = $state([1, 2, 3]);

  // Valid deferred closures (not executed during derived evaluation):
  const onClick = $derived(() => { count += 1; });
  const actions = $derived({
    inc: () => { count += 1; },
    reset() { count = 0; },
  });
  const factory = $derived.by(() => {
    return () => { count += 1; };
  });

  // Invalid synchronous mutations (IIFE & .map callback):
  const badIife = $derived((() => { count += 1; return 1; })());
  const badMap = $derived(items.map((x) => { count += 1; return x * 2; }));
</script>`
	lint_svelte_source(svelte_derived_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED), 2)

	// 4. Astro: sibling <style> blocks, CSS-escaped var names, inline style attrs, and is:global exports.
	diag.bag_reset(&bag)
	astro_vars_src := `---
const foreground = "red";
const accent = "blue";
const globalColor = "green";
const deadVar = "purple";
---
<div style="color: var(--accent)">Hi</div>
<style define:vars={{ foreground, accent, deadVar }}></style>
<style is:global define:vars={{ globalColor }}></style>
<style>
  .card { color: var(--fore\67 round); }
</style>`
	lint_astro_source(astro_vars_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS), 1)
	d_ast, ok_ast := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS)
	testing.expect(t, ok_ast, "expected only deadVar to be flagged")
	if ok_ast {
		testing.expect_value(t, d_ast.found, "deadVar")
	}
}

@(test)
test_svelte5_deprecation_and_template_decl_rules :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// 1. Positive suite: trigger every template / <script> tag Svelte 5 rule (X14404..=X14417 except JS-only X14406).
	bad_src := `<script lang="ts" context="module">
  export const VERSION = 1;
</script>
<svelte:options accessors immutable runes={false} />
<svelte:window on:keydown={onKey} />
<div class:active={isActive} class:selected use:tooltip={opts} on:click={handleClick}>
  {#if $$slots.header}
    <slot name="header" />
  {/if}
  <slot>fallback</slot>
  <button onclick={() => document.getElementById('app')}>go</button>
  <button onclick={() => window.document.querySelector('.box')}>q1</button>
  <button onclick={() => globalThis.document.querySelectorAll('li')}>q2</button>
  <button onclick={() => document.getElementsByClassName('c')}>q3</button>
  <button onclick={() => document.getElementsByTagName('div')}>q4</button>
</div>
<Card let:item>
  <div slot="header">{item}</div>
  <svelte:fragment slot="footer">Footer</svelte:fragment>
</Card>
<svelte:component this={DynamicComp} />
<svelte:self count={count - 1} />
{#if show}
  {@const legacy = count * 2}
  {const badDerived = $derived(count * 2)}
  {const badDerivedBy = $derived.by(() => count + 1)}
  {const badState = $state(0)}
  {const badRaw = $state.raw<number[]>([])}
  {const badCast = ($derived(count) as number)}
  {let badPlain = count * 2}
  {let badUninit}
  <p>{legacy}{badDerived}{badDerivedBy}{badState}{badRaw}{badCast}{badPlain}{badUninit}</p>
{/if}`

	lint_svelte_source(bad_src, nil, {}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE), 2)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_USE_ACTION), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 5)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_CONST_TAG), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST), 5)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET), 2)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE), 2)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE), 1)
	// Legacy slots: $$slots (1) + <slot name="header"> (1) + <slot> (1) + <div slot="header"> (1) + <svelte:fragment> (1) = 5 (no double-report on svelte:fragment slot="footer"!).
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 5)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SVELTE_SELF), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS), 3)

	// Verify Error defaults on X14409 & X14410.
	if d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST); ok {
		testing.expect_value(t, d.severity, diag.Severity.Error)
	}
	if d, ok := _find_code(&bag, lint_core.DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET); ok {
		testing.expect_value(t, d.severity, diag.Severity.Error)
	}

	// 2. Verify .Safe auto-fix on <script lang="ts" context="module"> -> <script lang="ts" module>.
	ctx_src := "<script lang=\"ts\" context=\"module\">\n  export const A = 1;\n</script>\n<p>ok</p>\n"
	diag.bag_reset(&bag)
	lint_svelte_source(ctx_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE), 1)
	edits := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(ctx_src)))
	defer if edits != nil { delete(edits, alloc) }
	testing.expect_value(t, len(edits), 1)
	fixed, apply_err := source.apply_edits(ctx_src, edits, alloc)
	testing.expect_value(t, apply_err, nil)
	defer delete(fixed, alloc)
	testing.expect_value(t, fixed, "<script lang=\"ts\" module>\n  export const A = 1;\n</script>\n<p>ok</p>\n")

	// 3. Negative / FP-guard suite: modern Svelte 5.56+ idioms + DSD <slot> + native Web Component slot="..." + shadowed document!
	clean_src := `<script lang="ts" module>
  export const VERSION = 2;
</script>
<svelte:options runes={true} namespace="html" css="injected" customElement="my-widget" />
<svelte:window onkeydown={onKey} />
<svelte:element this={tagName}>dynamic tag</svelte:element>
<div class={["btn", { active: isActive }]} {@attach tooltip(opts)} onclick={() => container.querySelector('.ok')}>
  <button onclick={(document) => document.getElementById('shadowed')}>ok</button>
  {#snippet header(title)}
    <h1>{title}</h1>
  {/snippet}
  {@render header("Hi")}
  <DynamicComp />
  <Self count={count - 1} />
  <template shadowrootmode="open"><slot /></template>
  <my-card><span slot="title">Native Web Component slot</span></my-card>
  {#if show}
    {const staticVal = 1}
    {const computedStatic = format(item)}
    {let derivedVal = $derived(count * 2)}
    {let derivedByVal = $derived.by(() => count + 1)}
    {let stateVal = $state(0)}
    {let rawVal = $state.raw<number[]>([])}
    {let castVal = ($derived(count) as number)}
    <p>{staticVal}{computedStatic}{derivedVal}{derivedByVal}{stateVal}{rawVal}{castVal}</p>
  {/if}
</div>`
	diag.bag_reset(&bag)
	lint_svelte_source(clean_src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_astro_set_html_conflict_view_transitions_and_fm_client_props :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// 1. astro/no-set-html-directive (X14607) across Element, Component, Fragment, Slot, Script, Style
	//    and NEVER emitting Security_No_Inner_Html (X11004).
	{
		src := `---
const html = "<b>hi</b>";
---
<div set:html={html} />
<Card set:html={html} />
<Fragment set:html={html} />
<slot set:html={html} />
<script set:html={html}></script>
<style set:html={html}></style>`
		lint_astro_source(src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE), 6)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES), 0)
	}

	// 2. astro/no-conflict-set-directives (X14608): set:html + set:text pair & meaningful children vs FP guards.
	{
		diag.bag_reset(&bag)
		src := `---
const x = "hi";
---
<!-- Pair conflict (1) -->
<div set:html={x} set:text={x} />
<!-- Children conflicts (6): text, element, expr, Fragment, script body, style body -->
<div set:html={x}>text child</div>
<div set:text={x}><span>child</span></div>
<div set:text={x}>{x}</div>
<Fragment set:html={x}><p>lost</p></Fragment>
<script set:html={x}>console.log(1);</script>
<style set:text={x}>.a { color: red; }</style>
<!-- FP GUARDS (MUST produce 0 conflict diagnostics): self-closing, empty, whitespace+comment, empty script/style -->
<div set:text={x} />
<div set:text={x}></div>
<div set:text={x}>
  <!-- ok comment -->
</div>
<script set:text={x}>   
  </script>
<style set:text={x}></style>`
		lint_astro_source(src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES), 7)

		// Verify the set:html + set:text conflict diagnostic carries prev_span pointing to set:html.
		found_pair_label := false
		for d in bag.items {
			if d.code == lint_core.DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES && len(d.labels) == 1 {
				lbl := d.labels[0]
				if sp.is_valid(lbl.span) && src[lbl.span.start:lbl.span.end] == "set:html={x}" {
					found_pair_label = true
				}
			}
		}
		testing.expect(t, found_pair_label, "expected prev_span label pointing to first set:* directive")
	}

	// 3. astro/no-deprecated-view-transitions (X14604): atomic frontmatter + template .Safe Fix_Multi,
	//    aliased import, and naming/reference conflict guards!
	{
		// 3a. Unaliased import + self-closing AND paired tags -> .Safe Fix_Multi renames all atomically!
		vt_src := "---\nimport { ViewTransitions } from \"astro:transitions\";\n---\n<html>\n  <head>\n    <ViewTransitions />\n    <ViewTransitions fallback=\"swap\"></ViewTransitions>\n  </head>\n</html>\n"
		diag.bag_reset(&bag)
		lint_astro_source(vt_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		d_vt, ok_vt := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS)
		testing.expect(t, ok_vt)
		safety, has_fix := diag.diag_fix_safety(d_vt)
		testing.expect(t, has_fix && safety == .Safe)
		edits := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(vt_src)))
		defer if edits != nil { delete(edits, alloc) }
		testing.expect_value(t, len(edits), 4) // import + <ViewTransitions /> + <ViewTransitions + </ViewTransitions>
		fixed, ferr := source.apply_edits(vt_src, edits, alloc)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, alloc)
		testing.expect_value(
			t,
			fixed,
			"---\nimport { ClientRouter } from \"astro:transitions\";\n---\n<html>\n  <head>\n    <ClientRouter />\n    <ClientRouter fallback=\"swap\"></ClientRouter>\n  </head>\n</html>\n",
		)

		// 3b. Aliased import -> .Safe single edit preserving local alias VT.
		alias_src := "---\nimport { ViewTransitions as VT } from \"astro:transitions\";\n---\n<VT />\n"
		diag.bag_reset(&bag)
		lint_astro_source(alias_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		edits_al := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(alias_src)))
		defer if edits_al != nil { delete(edits_al, alloc) }
		testing.expect_value(t, len(edits_al), 1)
		fixed_al, ferr_al := source.apply_edits(alias_src, edits_al, alloc)
		testing.expect_value(t, ferr_al, nil)
		defer delete(fixed_al, alloc)
		testing.expect_value(t, fixed_al, "---\nimport { ClientRouter as VT } from \"astro:transitions\";\n---\n<VT />\n")

		// 3c. Naming conflict: ClientRouter already imported -> diagnostic WITHOUT fix!
		conflict_src := "---\nimport { ViewTransitions } from \"astro:transitions\";\nimport ClientRouter from \"./ClientRouter.astro\";\n---\n<ViewTransitions />\n<ClientRouter />\n"
		diag.bag_reset(&bag)
		lint_astro_source(conflict_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		d_c, _ := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS)
		testing.expect_value(t, diag.diag_fix_count(d_c), 0)

		// 3d. Frontmatter JS reference to ViewTransitions -> diagnostic WITHOUT fix!
		ref_src := "---\nimport { ViewTransitions } from \"astro:transitions\";\nconst ref = ViewTransitions;\n---\n<ViewTransitions />\n"
		diag.bag_reset(&bag)
		lint_astro_source(ref_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		d_r, _ := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS)
		testing.expect_value(t, diag.diag_fix_count(d_r), 0)
	}

	// 4. Extended astro/no-non-serializable-client-prop (X14602): frontmatter bindings (direct, shorthand, nested) + FP guards!
	{
		diag.bag_reset(&bag)
		fm_src := `---
import Island from "./Island.tsx";
import StaticCard from "./StaticCard.astro";

function handleEvent() {}
const fn = () => {};
const lookup = new WeakMap();
const serializableMap = new Map();
const serializableSet = new Set(["a"]);
class Helper {}
let reassigned = () => {};
reassigned = "now-serializable" as unknown as () => void;

const count = 42;
const label = "ok";
const arr = [1, 2];
---
<!-- Flagged on client:* islands (7): fn decl, arrow const, WeakMap const, class decl, shorthand, nested obj, nested arr -->
<Island client:load onEvent={handleEvent} />
<Island client:visible cb={fn} data={lookup} cls={Helper} {fn} />
<Island client:idle opts={{ handler: handleEvent }} items={[lookup]} />

<!-- Allowed (FP guards): Map/Set (Astro-serializable), reassigned let, serializable frontmatter values, and server-only component -->
<Island client:load safe={reassigned} count={count} label={label} arr={arr} map={serializableMap} set={serializableSet} />
<StaticCard onEvent={handleEvent} data={lookup} cls={Helper} />`
		lint_astro_source(fm_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 7)
	}
}

@(test)
test_astro_web_redteam_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), nil)
	defer diag.bag_destroy(&bag)

	// 1. X14604: multi-specifier import preserving `fade`, <ClientRouter.Sub /> conflict guard,
	//    <script> reference guard, and non-zero base_offset / emit_shift on Fix_Multi.
	{
		// 1a. Multi-specifier import preserves sibling `fade`.
		src_multi := "---\nimport { ViewTransitions, fade } from \"astro:transitions\";\n---\n<ViewTransitions />\n<div transition:animate={fade({ duration: '0.2s' })} />\n"
		lint_astro_source(src_multi, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		edits_m := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(src_multi)))
		defer if edits_m != nil { delete(edits_m, alloc) }
		testing.expect_value(t, len(edits_m), 2)
		fixed_m, ferr_m := source.apply_edits(src_multi, edits_m, alloc)
		testing.expect_value(t, ferr_m, nil)
		defer delete(fixed_m, alloc)
		testing.expect_value(
			t,
			fixed_m,
			"---\nimport { ClientRouter, fade } from \"astro:transitions\";\n---\n<ClientRouter />\n<div transition:animate={fade({ duration: '0.2s' })} />\n",
		)

		// 1b. <ClientRouter.Sub /> member component conflict -> diagnostic WITHOUT fix!
		diag.bag_reset(&bag)
		src_sub := "---\nimport { ViewTransitions } from \"astro:transitions\";\n---\n<ViewTransitions />\n<ClientRouter.Sub />\n"
		lint_astro_source(src_sub, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		d_sub, _ := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS)
		testing.expect_value(t, diag.diag_fix_count(d_sub), 0)

		// 1c. <script> reference to ViewTransitions -> diagnostic WITHOUT fix!
		diag.bag_reset(&bag)
		src_sc := "---\nimport { ViewTransitions } from \"astro:transitions\";\n---\n<ViewTransitions />\n<script>\n  console.log(ViewTransitions);\n</script>\n"
		lint_astro_source(src_sc, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		d_sc, _ := _find_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS)
		testing.expect_value(t, diag.diag_fix_count(d_sc), 0)

		// 1d. Non-zero base_offset AND explicit emit_shift shift ALL Fix_Multi spans consistently!
		diag.bag_reset(&bag)
		base :: u32(50)
		src_off := "---\nimport { ViewTransitions } from \"astro:transitions\";\n---\n<ViewTransitions />\n"
		lint_astro_source(src_off, nil, Web_Lint_Options{base_offset = base}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		edits_off := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(src_off)), base)
		defer if edits_off != nil { delete(edits_off, alloc) }
		testing.expect_value(t, len(edits_off), 2)
		testing.expect(t, edits_off[0].span.start >= base)
		testing.expect(t, edits_off[1].span.start >= base)
		fixed_off, ferr_off := source.apply_edits(src_off, edits_off, alloc, base)
		testing.expect_value(t, ferr_off, nil)
		defer delete(fixed_off, alloc)
		testing.expect_value(t, fixed_off, "---\nimport { ClientRouter } from \"astro:transitions\";\n---\n<ClientRouter />\n")

		// Also exercise emit_shift directly (doc parsed at 0, lint_astro called with base_offset = 50).
		diag.bag_reset(&bag)
		p_arena: arena.Arena
		testing.expect_value(t, arena.init(&p_arena, {mode = .Growing_VM}), nil)
		defer arena.destroy(&p_arena)
		sf0 := source.Source_File{text = src_off, id = sp.SOURCE_ID_FIRST}
		pres0 := astro.parse(&p_arena, &sf0, nil, astro.ASTRO_OPTIONS_DEFAULT)
		testing.expect(t, pres0.doc != nil)
		lint_astro(pres0.doc, src_off, &sf0, Web_Lint_Options{base_offset = base}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		edits_sh := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(src_off)), base)
		defer if edits_sh != nil { delete(edits_sh, alloc) }
		testing.expect_value(t, len(edits_sh), 2)
		fixed_sh, ferr_sh := source.apply_edits(src_off, edits_sh, alloc, base)
		testing.expect_value(t, ferr_sh, nil)
		defer delete(fixed_sh, alloc)
		testing.expect_value(t, fixed_sh, "---\nimport { ClientRouter } from \"astro:transitions\";\n---\n<ClientRouter />\n")
	}

	// 2. X14607 & X14608: Host_Expr inside .map() & attribute exprs, comment-only <script>/<style>,
	//    and comment-only `{/* ... */}` expression children.
	{
		diag.bag_reset(&bag)
		src := `---
const items = ["<b>a</b>"];
const raw = "<i>b</i>";
const x = "ok";
---
{items.map((i) => <div set:html={i} />)}
<Layout header={<div set:html={raw} />} />
<script set:html={x}>
  /* block comment */
  // line comment
</script>
<style set:html={x}>
  /* css comment only */
</style>
<div set:text={x}>{/* comment-only expression */}</div>`
		lint_astro_source(src, nil, {}, &bag, nil, alloc)
		// 4 set:html directives: inside .map(), inside header={...}, on <script>, on <style>.
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE), 4)
		// 0 conflict diagnostics: comment-only <script>/<style> and {/* ... */} child are NOT meaningful!
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES), 0)
	}

	// 3. X14602: nested-block let reassignment, for..of reassignment, var redeclaration,
	//    template callback parameter shadowing, and literal spread vs Astro.props spread.
	{
		diag.bag_reset(&bag)
		src := `---
import Island from "./Island.tsx";
const fn = () => {};
const items = ["a", "b"];
let nestedLet = () => {};
if (items.length > 0) {
  nestedLet = "safe" as unknown as () => void;
}
let loopLet = () => {};
for (loopLet of items as unknown as (() => void)[]) {}
var redeclVar = () => {};
var redeclVar = "safe" as unknown as () => void;
---
<!-- Flagged (1): literal spread with arrow function -->
<Island client:load {...{ onClick: () => {} }} />
<!-- Allowed (0-FP guards): Astro.props spread, nested let reassignment, for..of reassignment,
     var redeclaration, and template callback parameter shadowing fn -->
<Island client:load {...Astro.props} a={nestedLet} b={loopLet} c={redeclVar} />
{items.map((fn) => <Island client:load label={fn} />)}`
		lint_astro_source(src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 1)
	}

	// 4. Deeply nested (>64-level) Astro JS expressions MUST NOT leak Walk_Ctx overflow buffers!
	{
		diag.bag_reset(&bag)
		sb := strings.builder_make(alloc)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "---\nimport { ViewTransitions } from \"astro:transitions\";\nimport Island from \"./Island.tsx\";\nlet deepFn = () => {};\nconst deepVal = ")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, '(')
		}
		strings.write_string(&sb, "1")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, ";\nvoid deepVal;\n---\n<ViewTransitions />\n<Island client:load cb={deepFn} />\n<div>{")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, '(')
		}
		strings.write_string(&sb, "deepVal")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, "}</div>\n<script>\nconst s = ")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, '(')
		}
		strings.write_string(&sb, "42")
		for _ in 0 ..< 72 {
			strings.write_byte(&sb, ')')
		}
		strings.write_string(&sb, ";\nvoid s;\n</script>\n")

		deep_src := strings.to_string(sb)
		lint_astro_source(deep_src, nil, {}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 1)
	}
}

@(test)
test_bug10b_astro_non_serializable_promises_errors_and_custom_classes :: proc(t: ^testing.T) {
	alloc := context.allocator
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), nil)
	defer diag.bag_destroy(&bag)

	src := `---
import CounterIsland from "./CounterIsland.svelte";

class CustomBox {
  value = 1;
}

const p = Promise.resolve(1);
const err = new Error("boom");
const box = new CustomBox();

const okMap = new Map();
const okSet = new Set([1]);
const okDate = new Date();
const okReg = /abc/;
const okUrl = new URL("https://example.com");
const okBytes = new Uint8Array(4);
---
<!-- Flagged (6): new Promise, Promise.resolve, new Error, frontmatter err, new CustomBox, frontmatter box -->
<CounterIsland client:load a={new Promise(() => {})} />
<CounterIsland client:load a={p} />
<CounterIsland client:load a={new Error("x")} />
<CounterIsland client:load a={err} />
<CounterIsland client:load a={new CustomBox()} />
<CounterIsland client:load a={box} />

<!-- Allowed: Astro natively serializable built-in instances -->
<CounterIsland
  client:load
  m={okMap}
  s={okSet}
  d={okDate}
  r={okReg}
  u={okUrl}
  b={okBytes}
  im={new Map()}
  is={new Set()}
  id={new Date()}
  ir={new RegExp("x")}
  iu={new URL("https://example.com")}
  ib={new Int32Array(2)}
/>
`
	lint_astro_source(src, nil, {}, &bag, nil, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP), 6)
}
