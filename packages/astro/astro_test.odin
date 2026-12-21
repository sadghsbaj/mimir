#+vet explicit-allocators
package mimir_astro

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
_Test_Env :: struct {
	a:   arena.Arena,
	bag: diag.Diag_Bag,
}

@(private = "file")
_env_init :: proc(t: ^testing.T, env: ^_Test_Env) {
	err := arena.init(&env.a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte})
	testing.expect_value(t, err, nil)
	_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
}

@(private = "file")
_env_destroy :: proc(env: ^_Test_Env) {
	arena.destroy(&env.a)
}

@(private = "file")
_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	if bag == nil {
		return false
	}
	for item in bag.items {
		if item.code == code {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Frontmatter Parsing & Edge Cases
// =============================================================================

@(test)
test_astro_frontmatter_valid_and_edge_cases :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 1a. Normal TS frontmatter + top-level return + top-level await + `---` in literals/comments/regex + division.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		src := `---
import Card from './Card.astro';
interface Props { title: string; }
const a = "---";
const b = '---';
const c = ` + "`" + `
---
${'---'}
` + "`" + `;
// --- line comment
/* --- block comment --- */
const re = /---\/test/;
const ratio = 10 / 2 / 5;
const dashes = "----";
const data = await fetch('/api');
if (!data.ok) {
	return Astro.redirect('/404');
}
const { title } = Astro.props;
---
<h1>{title}</h1>`

		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(env.bag.items), 0)
		testing.expect(t, res.doc != nil && res.doc.frontmatter != nil, "expected frontmatter")
		testing.expect(t, .Has_Frontmatter in res.doc.doc_flags, "expected Has_Frontmatter flag")

		fm := res.doc.frontmatter
		testing.expect_value(t, fm.has_close_fence, true)
		testing.expect(t, fm.program != nil, "expected parsed TS frontmatter program")
		testing.expect(t, len(fm.program.body) >= 10, "expected parsed statements in frontmatter")
		testing.expect(t, strings.contains(fm.raw, "Astro.redirect"), "expected full frontmatter raw text")

		elems, err := find_elements(res.doc, arena.allocator(&env.a), "h1")
		testing.expect_value(t, err, nil)
		testing.expect_value(t, len(elems), 1)
	}

	// 1b. Leading whitespace + HTML comment before `---`, and `---` in template body after frontmatter.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		src := "  \n<!-- leading banner -->\n---\nconst x = 1;\n---\n<p>before --- after</p>\n---\n"
		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(env.bag.items), 0)
		testing.expect(t, res.doc.frontmatter != nil && res.doc.frontmatter.has_close_fence, "expected frontmatter after leading comment")
		testing.expect(t, res.doc.frontmatter.program != nil && len(res.doc.frontmatter.program.body) == 1, "expected 1 stmt")
	}

	// 1c. UTF-8 BOM stripped while preserving host offsets.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		src := "\xEF\xBB\xBF---\nconst a = 1;\n---\n<div/>"
		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect(t, res.doc.frontmatter != nil, "expected frontmatter after BOM")
		testing.expect_value(t, res.doc.frontmatter.open_fence_span, sp.from_bounds(3, 6))
	}

	// 1d. Unclosed frontmatter emits DIAG_H_ASTRO_UNCLOSED_FRONTMATTER.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		res := parse_string(&env.a, "---\nconst x = 1;\n", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_UNCLOSED_FRONTMATTER), "expected DIAG_H_ASTRO_UNCLOSED_FRONTMATTER")
		testing.expect(t, res.doc.frontmatter != nil && !res.doc.frontmatter.has_close_fence, "has_close_fence must be false")
	}

	// 1e. Unterminated JS block comment in frontmatter emits DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		res := parse_string(&env.a, "---\n/* unclosed\n---\n<div/>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT), "expected DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT")
	}

	// 1f. Missing opening `---` emits DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		res := parse_string(&env.a, "const title = 'Hi';\n---\n<h1>{title}</h1>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN), "expected DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN")
	}
}

// =============================================================================
// 2. All Astro 5/6/7 Directives & Non-Directive Colon Attributes
// =============================================================================

@(test)
test_astro_directives_and_doc_flags :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	src := `---
const active = true;
const htmlStr = "<b>ok</b>";
const color = "red";
---
<div
	class:list={['base', { active }]}
	set:html={htmlStr}
	transition:name="hero"
	transition:animate="slide"
	transition:persist
	transition:persist-props
	xlink:href="#icon"
	xml:lang="en"
	x-on:click="open = true"
	:class="bound"
/>
<p set:text="plain" is:raw>{not_expr}</p>
<Widget client:load />
<Widget client:idle />
<Widget client:visible />
<Widget client:media="(max-width: 600px)" />
<Widget client:only="react" />
<Widget client:custom-strategy />
<ServerIsland server:defer />
<slot name="header" />
<template><script>console.log(1)</script></template>
<style define:vars={{ color }}>.a { color: var(--color); }</style>
<style is:global>.g { margin: 0; }</style>`

	res := parse_string(&env.a, src, &env.bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)

	// Verify all Doc_Flags are populated accurately.
	flags := res.doc.doc_flags
	testing.expect(t, .Has_Frontmatter in flags, "Has_Frontmatter")
	testing.expect(t, .Has_Scoped_Style in flags, "Has_Scoped_Style")
	testing.expect(t, .Has_Global_Style in flags, "Has_Global_Style")
	testing.expect(t, .Has_Client_Directive in flags, "Has_Client_Directive")
	testing.expect(t, .Has_Server_Defer in flags, "Has_Server_Defer")
	testing.expect(t, .Has_Transitions in flags, "Has_Transitions")
	testing.expect(t, .Has_Slot in flags, "Has_Slot")
	testing.expect(t, .Has_Define_Vars in flags, "Has_Define_Vars")
	testing.expect(t, .Has_Template_Element in flags, "Has_Template_Element")

	// Check directives count & classification.
	all_dirs, derr := find_directives(res.doc, arena.allocator(&env.a))
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, len(all_dirs), 17)

	client_dirs, cerr := find_directives(res.doc, arena.allocator(&env.a), Directive_Prefix.Client)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, len(client_dirs), 6)
	testing.expect_value(t, client_dirs[0].directive.sub_name, "load")
	testing.expect_value(t, client_dirs[1].directive.sub_name, "idle")
	testing.expect_value(t, client_dirs[2].directive.sub_name, "visible")
	testing.expect_value(t, client_dirs[3].directive.sub_name, "media")
	testing.expect_value(t, client_dirs[4].directive.sub_name, "only")
	testing.expect_value(t, client_dirs[5].directive.sub_name, "custom-strategy")

	// Verify non-directive colon attributes on `<div>` remain regular `^Attribute` nodes.
	divs, eerr := find_elements(res.doc, arena.allocator(&env.a), "div")
	testing.expect_value(t, eerr, nil)
	testing.expect_value(t, len(divs), 1)
	_, ok_xlink := attr_get(divs[0].attrs, "xlink:href")
	_, ok_xml := attr_get(divs[0].attrs, "xml:lang")
	_, ok_xon := attr_get(divs[0].attrs, "x-on:click")
	_, ok_vue := attr_get(divs[0].attrs, ":class")
	testing.expect(t, ok_xlink && ok_xml && ok_xon && ok_vue, "colon non-directives must remain Attribute nodes")

	// Verify directive_get helper.
	d_tname, ok_tn := directive_get(divs[0].attrs, .Transition, "name")
	testing.expect(t, ok_tn && d_tname.decoded_value == "hero", "expected transition:name='hero'")
}

// =============================================================================
// 3. All Attribute Syntaxes
// =============================================================================

@(test)
test_astro_attribute_syntaxes :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	src := `<a href=https://example.com/>link</a>
<img src=foo.png/>
<div
	{/* block tag comment */}
	{
		// line tag comment
	}
	id="a&amp;b"
	color=#18b218
	disabled
	empty={}
	tpl=` + "`" + `btn-${variant}` + "`" + `
	{href}
	{...props}
	@click="go()"
	x.data="1"
	:bind="2"
/>`

	res := parse_string(&env.a, src, &env.bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)

	// `<a href=https://example.com/>link</a>` -> NOT self-closing, URL preserves trailing `/`.
	anchors, aerr := find_elements(res.doc, arena.allocator(&env.a), "a")
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, len(anchors), 1)
	testing.expect_value(t, anchors[0].is_self_closing, false)
	href_attr, ok_href := attr_get(anchors[0].attrs, "href")
	testing.expect(t, ok_href && href_attr.value_kind == .Unquoted, "expected unquoted href")
	testing.expect_value(t, href_attr.decoded_value, "https://example.com/")

	// `<img src=foo.png/>` -> self-closing, `src="foo.png"`.
	imgs, ierr := find_elements(res.doc, arena.allocator(&env.a), "img")
	testing.expect_value(t, ierr, nil)
	testing.expect_value(t, len(imgs), 1)
	testing.expect_value(t, imgs[0].is_self_closing, true)
	src_attr, ok_src := attr_get(imgs[0].attrs, "src")
	testing.expect(t, ok_src && src_attr.decoded_value == "foo.png", "expected src='foo.png'")

	// `<div>` attributes: tag comments, decoded entity, unquoted hex, boolean, empty expr, template literal, shorthand, spread, framework attrs.
	divs, derr := find_elements(res.doc, arena.allocator(&env.a), "div")
	testing.expect_value(t, derr, nil)
	testing.expect_value(t, len(divs), 1)

	id_attr, ok_id := attr_get(divs[0].attrs, "id")
	testing.expect(t, ok_id && id_attr.decoded_value == "a&b", "expected entity-decoded id='a&b'")

	col_attr, ok_col := attr_get(divs[0].attrs, "color")
	testing.expect(t, ok_col && col_attr.value_kind == .Unquoted && col_attr.decoded_value == "#18b218", "expected hex color")

	dis_attr, ok_dis := attr_get(divs[0].attrs, "disabled")
	testing.expect(t, ok_dis && dis_attr.value_kind == .Boolean, "expected boolean attr")

	empty_attr, ok_empty := attr_get(divs[0].attrs, "empty")
	testing.expect(t, ok_empty && empty_attr.value_kind == .Expression && empty_attr.expr == nil, "expected empty expr attr")

	tpl_attr, ok_tpl := attr_get(divs[0].attrs, "tpl")
	testing.expect(t, ok_tpl && tpl_attr.value_kind == .Template_Literal, "expected template literal attr")
	_, is_js_tpl := tpl_attr.expr.(^js_ast.Template_Literal)
	testing.expect(t, is_js_tpl, "expected parsed ^js_ast.Template_Literal")

	found_block_cmt := false
	found_line_cmt := false
	found_shorthand := false
	found_spread := false
	for item in divs[0].attrs {
		#partial switch it in item {
		case ^Tag_Comment:
			if it.is_line {
				found_line_cmt = true
			} else {
				found_block_cmt = true
			}
		case ^Shorthand_Attribute:
			if it.name == "href" && it.expr != nil {
				found_shorthand = true
			}
		case ^Spread_Attribute:
			if it.expr != nil {
				found_spread = true
			}
		}
	}
	testing.expect(t, found_block_cmt && found_line_cmt, "expected both block and line tag comments")
	testing.expect(t, found_shorthand && found_spread, "expected shorthand and spread attributes")

	// Template literal attribute immediately before `/>` (must not parse `/` as division!).
	arena.reset(&env.a)
	_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
	r2 := parse_string(&env.a, "<div class=`a-${b}`/>", &env.bag)
	testing.expect_value(t, r2.has_errors, false)
}

// =============================================================================
// 4. Nested Markup Inside JS Expressions & Disambiguation
// =============================================================================

@(test)
test_astro_nested_expressions_and_host_hook :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	src := `<main>
	<ul>{items.map(x => <li class="r">{x.name}{x.badge && <span>{x.badge}</span>}</li>)}</ul>
	{cond && <Card><p>hi</p></Card>}
	{flag ? <A/> : <B/>}
	{ <div>1</div> <div>2</div> }
	{ <section /> }
	{/* block comment */}
	{
		// line comment
	}
	{<!-- html comment -->}
	{}
	{a < b}
	{fn<string>(x)}
	{<T,>(x: T) => <em/>}
	{<T extends string>(x: T) => <strong/>}
	{await Promise.resolve("ok")}
	{<i/> && <u/>}
</main>`

	res := parse_string(&env.a, src, &env.bag)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)

	// Walker must discover ALL nested elements & components inside Host_Expr AND implicit_children!
	lis, _ := find_elements(res.doc, arena.allocator(&env.a), "li")
	testing.expect_value(t, len(lis), 1)
	spans, _ := find_elements(res.doc, arena.allocator(&env.a), "span")
	testing.expect_value(t, len(spans), 1)
	ps, _ := find_elements(res.doc, arena.allocator(&env.a), "p")
	testing.expect_value(t, len(ps), 1)
	divs, _ := find_elements(res.doc, arena.allocator(&env.a), "div")
	testing.expect_value(t, len(divs), 2)
	secs, _ := find_elements(res.doc, arena.allocator(&env.a), "section")
	testing.expect_value(t, len(secs), 1)
	ems, _ := find_elements(res.doc, arena.allocator(&env.a), "em")
	testing.expect_value(t, len(ems), 1)
	strongs, _ := find_elements(res.doc, arena.allocator(&env.a), "strong")
	testing.expect_value(t, len(strongs), 1)
	is, _ := find_elements(res.doc, arena.allocator(&env.a), "i")
	testing.expect_value(t, len(is), 1)
	us, _ := find_elements(res.doc, arena.allocator(&env.a), "u")
	testing.expect_value(t, len(us), 1)

	cards, _ := find_components(res.doc, arena.allocator(&env.a), "Card")
	testing.expect_value(t, len(cards), 1)
	as, _ := find_components(res.doc, arena.allocator(&env.a), "A")
	testing.expect_value(t, len(as), 1)
	bs, _ := find_components(res.doc, arena.allocator(&env.a), "B")
	testing.expect_value(t, len(bs), 1)
}

// =============================================================================
// 5. Fragments, Slots, Components, Namespaces, RCDATA, Raw & Void Elements
// =============================================================================

@(test)
test_astro_elements_fragments_slots_namespaces :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	src := `<!DOCTYPE html>
<>
	<Fragment><span>frag</span></Fragment>
	<slot />
	<slot name="fallback"><p>def</p></slot>
	<slot name={dynSlot} is:inline />
	<ns.Comp />
	<my-custom-el />
	<svg><path d="M0 0"/><foreignObject><div>html</div></foreignObject></svg>
	<math><mi>{x + y}</mi></math>
	<title>Site - {title} <b>raw</b></title>
	<textarea>Hello {user} <i>literal</i></textarea>
	<div is:raw><span>{ignored}</span></div>
	<iframe><p>{ignored2}</p></iframe>
	<br><img src="a.png"><selectedcontent>
</>`

	res := parse_string(&env.a, src, &env.bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)
	testing.expect(t, res.doc.doctype != nil && res.doc.doctype.name == "html", "expected doctype html")

	// Check Fragment component (`is_fragment_named`), member component (`is_member_expr`).
	frags, _ := find_components(res.doc, arena.allocator(&env.a), "Fragment")
	testing.expect_value(t, len(frags), 1)
	testing.expect_value(t, frags[0].is_fragment_named, true)

	ns_comps, _ := find_components(res.doc, arena.allocator(&env.a), "ns.Comp")
	testing.expect_value(t, len(ns_comps), 1)
	testing.expect_value(t, ns_comps[0].is_member_expr, true)

	// Custom element.
	customs, _ := find_elements(res.doc, arena.allocator(&env.a), "my-custom-el")
	testing.expect_value(t, len(customs), 1)
	testing.expect_value(t, customs[0].is_custom_element, true)

	// SVG & MathML namespaces.
	paths, _ := find_elements(res.doc, arena.allocator(&env.a), "path")
	testing.expect_value(t, len(paths), 1)
	testing.expect_value(t, paths[0].ns, Namespace.SVG)

	mis, _ := find_elements(res.doc, arena.allocator(&env.a), "mi")
	testing.expect_value(t, len(mis), 1)
	testing.expect_value(t, mis[0].ns, Namespace.MathML)
	// Inside `<math>`, `{x + y}` MUST be literal Text, NOT an Expression!
	testing.expect_value(t, len(mis[0].children), 1)
	mi_txt, is_mi_txt := mis[0].children[0].(^Text)
	testing.expect(t, is_mi_txt && mi_txt.raw == "{x + y}", "expected literal text inside <math>")

	// `<title>` RCDATA: `{title}` parsed as Expression, `<b>raw</b>` stays literal Text!
	titles, _ := find_elements(res.doc, arena.allocator(&env.a), "title")
	testing.expect_value(t, len(titles), 1)
	title_expr_count := 0
	for ch in titles[0].children {
		if _, is_e := ch.(^Expression); is_e {
			title_expr_count += 1
		}
		_, is_el := ch.(^Element)
		testing.expect(t, !is_el, "RCDATA <title> must not parse <b> as child Element")
	}
	testing.expect_value(t, title_expr_count, 1)

	// `<textarea>` RCDATA: `{user}` parsed as Expression, `<i>` stays literal Text!
	tas, _ := find_elements(res.doc, arena.allocator(&env.a), "textarea")
	testing.expect_value(t, len(tas), 1)
	ta_expr_count := 0
	for ch in tas[0].children {
		if _, is_e := ch.(^Expression); is_e {
			ta_expr_count += 1
		}
		_, is_el := ch.(^Element)
		testing.expect(t, !is_el, "RCDATA <textarea> must not parse <i> as child Element")
	}
	testing.expect_value(t, ta_expr_count, 1)

	// `is:raw` on `<div>` and `<iframe>`: raw single text child, no nested `<span>`/`<p>`/`{}`.
	iframes, _ := find_elements(res.doc, arena.allocator(&env.a), "iframe")
	testing.expect_value(t, len(iframes), 1)
	testing.expect_value(t, iframes[0].is_raw, true)
	testing.expect_value(t, len(iframes[0].children), 1)
	if_txt, ok_if_txt := iframes[0].children[0].(^Text)
	testing.expect(t, ok_if_txt && if_txt.raw == "<p>{ignored2}</p>", "iframe must keep raw text")

	// Void elements including `selectedcontent`.
	scs, _ := find_elements(res.doc, arena.allocator(&env.a), "selectedcontent")
	testing.expect_value(t, len(scs), 1)
	testing.expect_value(t, scs[0].is_void, true)

	// Error on Fragment shorthand with attributes `< slot="named">hi</>`.
	arena.reset(&env.a)
	_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
	r_bad_frag := parse_string(&env.a, `< slot="named">hi</>`, &env.bag)
	testing.expect_value(t, r_bad_frag.has_errors, true)
	testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_FRAGMENT_SHORTHAND_ATTRS), "expected DIAG_H_ASTRO_FRAGMENT_SHORTHAND_ATTRS")
}

// =============================================================================
// 6. `<script>` & `<style>` Classification, Close-Tag Safety & Inline CSS
// =============================================================================

@(test)
test_astro_scripts_and_styles :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	src := `<script>
	const el = document.querySelector('div')!;
	const fake = ` + "`" + `</script>` + "`" + `;
	// </script>
	const s = "</script>";
</script>
<script src="./entry.ts"></script>
<script type="module">export const x = 1;</script>
<script is:inline>var a = 1;</script>
<script define:vars={{ x }}>console.log(x);</script>
<script data-astro-rerun>console.log('rerun');</script>
<script type="application/ld+json">{"@type": "WebPage"}</script>
<script is:raw>not { valid } js %%%</script>
<svg><script>const inSvg = 1;</script></svg>
<template><script>const inTpl = 1;</script></template>
<style>
	/* </style> */
	.btn::after { content: "</style>"; }
	:global(.outer) { color: red; }
</style>
<style is:global>.g { color: blue; }</style>
<style is:inline>.i { color: green; }</style>
<style define:vars={{ c }}>.v { color: var(--c); }</style>
<style lang="scss">$x: 1; .s { color: $x; }</style>
<div style="color: red; padding: 4px;">styled</div>`

	res := parse_string(&env.a, src, &env.bag)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)

	// Verify all 10 `<script>` blocks.
	testing.expect_value(t, len(res.doc.scripts), 10)
	// 0: bare hoisted TS script (with `</script>` inside template literal/comment/string)
	s0 := res.doc.scripts[0]
	testing.expect_value(t, s0.script_kind, Script_Kind.Processed_Module)
	testing.expect_value(t, s0.is_hoisted, true)
	testing.expect(t, s0.program != nil && len(s0.program.body) == 3, "expected 3 statements in bare TS script")

	// 1: sole static src hoisted
	s1 := res.doc.scripts[1]
	testing.expect_value(t, s1.script_kind, Script_Kind.Processed_Module)
	testing.expect_value(t, s1.is_hoisted, true)
	testing.expect_value(t, s1.src_static, "./entry.ts")

	// 2: type="module"
	s2 := res.doc.scripts[2]
	testing.expect_value(t, s2.script_kind, Script_Kind.Module_JS)
	testing.expect_value(t, s2.is_hoisted, true)
	testing.expect(t, s2.program != nil, "expected parsed module program")

	// 3: is:inline
	s3 := res.doc.scripts[3]
	testing.expect_value(t, s3.script_kind, Script_Kind.Inline_JS)
	testing.expect_value(t, s3.is_inline_explicit, true)
	testing.expect_value(t, s3.is_hoisted, false)

	// 4: define:vars
	s4 := res.doc.scripts[4]
	testing.expect_value(t, s4.has_define_vars, true)
	testing.expect_value(t, s4.is_inline_implicit, true)
	testing.expect_value(t, s4.is_hoisted, false)

	// 5: data-astro-rerun
	s5 := res.doc.scripts[5]
	testing.expect_value(t, s5.has_rerun, true)
	testing.expect_value(t, s5.is_inline_implicit, true)

	// 6: application/ld+json
	s6 := res.doc.scripts[6]
	testing.expect_value(t, s6.script_kind, Script_Kind.Json)
	testing.expect(t, s6.program == nil, "JSON script should not be JS-parsed")

	// 7: is:raw
	s7 := res.doc.scripts[7]
	testing.expect_value(t, s7.script_kind, Script_Kind.Raw)
	testing.expect(t, s7.program == nil, "is:raw script should not be JS-parsed")

	// 8 & 9: inside `<svg>` and `<template>` (non-hoistable context)
	testing.expect_value(t, res.doc.scripts[8].in_non_hoistable_context, true)
	testing.expect_value(t, res.doc.scripts[8].is_hoisted, false)
	testing.expect_value(t, res.doc.scripts[9].in_non_hoistable_context, true)
	testing.expect_value(t, res.doc.scripts[9].is_hoisted, false)

	// Verify all 5 `<style>` blocks.
	testing.expect_value(t, len(res.doc.styles), 5)
	st0 := res.doc.styles[0]
	testing.expect_value(t, st0.is_scoped, true)
	testing.expect_value(t, st0.is_extracted, true)
	testing.expect(t, st0.stylesheet != nil, "expected parsed CSS stylesheet for scoped style")

	st1 := res.doc.styles[1]
	testing.expect_value(t, st1.is_global, true)
	testing.expect_value(t, st1.is_scoped, false)
	testing.expect_value(t, st1.is_extracted, true)

	st2 := res.doc.styles[2]
	testing.expect_value(t, st2.is_inline, true)
	testing.expect_value(t, st2.is_extracted, false)
	testing.expect_value(t, st2.is_scoped, false)

	st3 := res.doc.styles[3]
	testing.expect_value(t, st3.has_define_vars, true)
	testing.expect_value(t, st3.is_scoped, true)

	st4 := res.doc.styles[4]
	testing.expect_value(t, st4.lang, "scss")
	testing.expect(t, st4.stylesheet == nil, "non-CSS lang='scss' should not be CSS-parsed")

	// Inline `style="..."` parsed via mimir_css:parser.
	divs, _ := find_elements(res.doc, arena.allocator(&env.a), "div")
	testing.expect_value(t, len(divs), 1)
	style_attr, ok_st := attr_get(divs[0].attrs, "style")
	testing.expect(t, ok_st && style_attr.inline_style != nil, "expected parsed inline_style stylesheet")
}

// =============================================================================
// 7. Strict Error Recovery, Safety Limits & OOM
// =============================================================================

@(test)
test_astro_error_recovery_and_limits :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 7a. Unclosed element.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "<div><span>hi", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_UNCLOSED_ELEMENT), "expected UNCLOSED_ELEMENT")
	}

	// 7b. Mismatched closing tag (`<div><span></div>`).
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "<div><span></div>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_MISMATCHED_END_TAG), "expected MISMATCHED_END_TAG")
	}

	// 7c. Stray closing tag (`</section>`).
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "<p>ok</p></section>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_STRAY_END_TAG), "expected STRAY_END_TAG")
	}

	// 7d. Void element end tags (`</br>`, `</img>`) emit errors, while `<selectedcontent></selectedcontent>` is allowed.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "<br></br><img/></img><selectedcontent></selectedcontent>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		void_end_count := 0
		for item in env.bag.items {
			if item.code == DIAG_H_ASTRO_VOID_ELEMENT_END_TAG {
				void_end_count += 1
			}
		}
		testing.expect_value(t, void_end_count, 2)
	}

	// 7e. Unclosed embedded element inside `{cond && <div>}` must NOT close outer `<div>`!
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "<section>{cond && <div>}</section>", &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_UNCLOSED_ELEMENT), "expected inner unclosed div error")
		// Outer `<section>` MUST still be closed properly!
		secs, _ := find_elements(res.doc, arena.allocator(&env.a), "section")
		testing.expect_value(t, len(secs), 1)
		testing.expect(t, !sp.is_none(secs[0].close_span), "outer <section> must close cleanly")
	}

	// 7f. Duplicate attribute, invalid spread, invalid shorthand, unterminated template attr.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, `<div id="1" id="2" {...} {1 + 2} a=` + "`" + `unclosed`, &env.bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_DUPLICATE_ATTR), "expected DUPLICATE_ATTR")
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_INVALID_SPREAD), "expected INVALID_SPREAD")
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_INVALID_SHORTHAND), "expected INVALID_SHORTHAND")
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_UNTERMINATED_TEMPLATE_ATTR), "expected UNTERMINATED_TEMPLATE_ATTR")
	}

	// 7g. Depth limit.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		opts := ASTRO_OPTIONS_DEFAULT
		opts.max_depth = 3
		res := parse_string(&env.a, "<div><div><div><div><div>x</div></div></div></div></div>", &env.bag, opts)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_DEPTH_LIMIT), "expected DEPTH_LIMIT")
	}

	// 7h. Recovery limit.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		opts := ASTRO_OPTIONS_DEFAULT
		opts.max_recoveries = 3
		res := parse_string(&env.a, "</a></b></c></d></e></f>", &env.bag, opts)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&env.bag, DIAG_H_ASTRO_RECOVERY_LIMIT), "expected RECOVERY_LIMIT")
	}

	// 7i. OOM nil arena.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		sf := source.Source_File{text = "<div/>", id = sp.SOURCE_ID_FIRST}
		res := parse(nil, &sf, &env.bag)
		testing.expect_value(t, res.oom_hit, true)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, res.doc == nil, "nil arena must return nil doc")
		testing.expect(t, _has_diag_code(&env.bag, diag.DIAG_X_ENGINE_OOM), "expected DIAG_X_ENGINE_OOM")
	}

	// 7j. Zero implicit `context.allocator` usage proof (panic_allocator).
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		saved_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer func_restore(saved_alloc)
		res := parse_string(&env.a, "---\nconst x = 1;\n---\n<div class='a'>{items.map(i => <span>{i}</span>)}</div><style>.a { color: red; }</style>", &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.oom_hit, false)
	}
}

@(private = "file")
func_restore :: proc(alloc: runtime.Allocator) {
	context.allocator = alloc
}

// =============================================================================
// 8. Walker Controls, Differential Header Invariants & Real Astro Fixtures
// =============================================================================

@(test)
test_astro_walker_headers_and_real_fixtures :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 8a. Differential header invariant (`node_header` == `_node_header_safe`) + `node_from_header` round-trip.
	{
		src := `---
const x = 1;
---
<!DOCTYPE html>
<!-- cmt -->
<main data-x={cond && <Badge />}><>{items.map(i => <Card>{i}</Card>)}<slot/></></main>
<script>console.log(1);</script>
<style>main { display: block; }</style>`

		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)

		Diff_Ctx :: struct {
			t:             ^testing.T,
			visited:       int,
			found_badge:   bool,
			found_card:    bool,
			header_errors: int,
		}
		dctx := Diff_Ctx{t = t}
		v := Visitor{
			user_data = &dctx,
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = depth
				c := (^Diff_Ctx)(v.user_data)
				c.visited += 1
				h_fast := node_header(node)
				h_safe := _node_header_safe(node)
				if h_fast != h_safe || h_fast == nil {
					c.header_errors += 1
				} else {
					rt, ok := node_from_header(h_fast)
					if !ok || node_header(rt) != h_fast {
						c.header_errors += 1
					}
				}
				if comp, ok := node.(^Component); ok {
					if comp.name == "Badge" {
						c.found_badge = true
					} else if comp.name == "Card" {
						c.found_card = true
					}
				}
				return .Continue
			},
		}
		walk_document(res.doc, &v)
		testing.expect(t, dctx.visited >= 10, "expected full tree walk")
		testing.expect_value(t, dctx.header_errors, 0)
		testing.expect(t, dctx.found_badge, "walker must visit Host_Expr inside attribute expr")
		testing.expect(t, dctx.found_card, "walker must visit Host_Expr inside template expr")

		// Verify Walk_Action.Stop stops traversal cleanly.
		stop_count := 0
		v_stop := Visitor{
			user_data = &stop_count,
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = node
				_ = depth
				cnt := (^int)(v.user_data)
				cnt^ += 1
				if cnt^ == 3 {
					return .Stop
				}
				return .Continue
			},
		}
		walk_document(res.doc, &v_stop)
		testing.expect_value(t, stop_count, 3)

		// Verify Walk_Action.Skip_Children skips descendants.
		skip_found_card := false
		v_skip := Visitor{
			user_data = &skip_found_card,
			enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
				_ = depth
				if el, ok := node.(^Element); ok && el.name_lower == "main" {
					return .Skip_Children
				}
				if comp, ok := node.(^Component); ok && comp.name == "Card" {
					(^bool)(v.user_data)^ = true
				}
				return .Continue
			},
		}
		walk_document(res.doc, &v_skip)
		testing.expect_value(t, skip_found_card, false)
	}

	// 8b. Real `.astro` fixtures smoke tests from `references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/`.
	fixtures := [?]string{
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/Favicon.astro",
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/HeaderDropDown.astro",
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/PillLink.astro",
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/SEO.astro",
		"references/astro-compiler-rs/crates/astro_codegen/benches/fixtures/SocialLinks.astro",
	}

	parsed_fixtures := 0
	for rel_path in fixtures {
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))

		path := rel_path
		data, rerr := os.read_entire_file(path, arena.allocator(&env.a))
		if rerr != nil {
			alt, _ := strings.concatenate({"../../", rel_path}, arena.allocator(&env.a))
			data, rerr = os.read_entire_file(alt, arena.allocator(&env.a))
			if rerr == nil {
				path = alt
			} else {
				env_refs, has_env := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator)
				defer if has_env {
					delete(env_refs, context.allocator)
				}
				if has_env && len(env_refs) > 0 {
					trimmed := strings.trim_prefix(rel_path, "references/")
					env_alt, _ := strings.concatenate({env_refs, "/", trimmed}, arena.allocator(&env.a))
					data, rerr = os.read_entire_file(env_alt, arena.allocator(&env.a))
					if rerr == nil {
						path = env_alt
					}
				}
				if rerr != nil {
					continue
				}
			}
		}
		parsed_fixtures += 1

		desc, ok_desc := source.descriptor_from_path(path)
		testing.expect(t, ok_desc, "expected .astro descriptor")

		sf := source.Source_File{
			text = string(data),
			path = path,
			desc = desc,
			id   = sp.SOURCE_ID_FIRST,
		}
		res := parse(&env.a, &sf, &env.bag)
		testing.expectf(t, !res.oom_hit, "[%s] unexpected OOM", path)
		testing.expectf(t, !res.has_errors && len(env.bag.items) == 0, "[%s] parse failed with %d diags", path, len(env.bag.items))
		testing.expectf(t, res.doc != nil && res.doc.node_count > 1, "[%s] expected non-empty AST", path)

		if strings.has_suffix(rel_path, "Favicon.astro") {
			testing.expect(t, res.doc.frontmatter == nil, "Favicon.astro has no frontmatter")
			testing.expect_value(t, len(res.doc.scripts), 1)
			testing.expect(t, res.doc.scripts[0].is_hoisted && res.doc.scripts[0].program != nil, "Favicon.astro hoisted TS script")
		} else if strings.has_suffix(rel_path, "HeaderDropDown.astro") {
			testing.expect(t, res.doc.frontmatter != nil && res.doc.frontmatter.program != nil, "HeaderDropDown frontmatter")
			testing.expect_value(t, len(res.doc.scripts), 1)
			icons, _ := find_components(res.doc, arena.allocator(&env.a), "Icon")
			testing.expect_value(t, len(icons), 2)
			spans, _ := find_elements(res.doc, arena.allocator(&env.a), "span")
			testing.expect_value(t, len(spans), 1)
		} else if strings.has_suffix(rel_path, "SEO.astro") {
			testing.expect(t, res.doc.frontmatter != nil && res.doc.frontmatter.program != nil, "SEO frontmatter")
			metas, _ := find_elements(res.doc, arena.allocator(&env.a), "meta")
			testing.expect(t, len(metas) >= 10, "SEO.astro meta tags including conditional Host_Expr ones")
		}
	}
	testing.expect_value(t, parsed_fixtures, 5)
}

// =============================================================================
// 9. Diagnostic Code Partition, Parse_Options Toggles & Nil-Safety
// =============================================================================

@(test)
test_astro_options_toggles_and_invariants :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// Diagnostic bucket boundaries.
	testing.expect_value(t, is_astro_diag_code(diag.Diag_Code(5599)), false)
	testing.expect_value(t, is_astro_diag_code(ASTRO_DIAG_CODE_MIN), true)
	testing.expect_value(t, is_astro_diag_code(ASTRO_DIAG_CODE_MAX), true)
	testing.expect_value(t, is_astro_diag_code(diag.Diag_Code(5900)), false)

	// Typed-nil & untyped-nil header/host_expr safety.
	var_nil_el: ^Element = nil
	testing.expect(t, node_header(Node(var_nil_el)) == nil, "typed-nil header must be nil")
	testing.expect_value(t, node_span(Node(var_nil_el)), sp.SPAN_NONE)
	testing.expect_value(t, node_id(Node(var_nil_el)), NODE_ID_NONE)
	testing.expect_value(t, node_kind(Node(var_nil_el)), Node_Kind.Invalid)
	_, ok_he := host_expr_to_node(nil)
	testing.expect_value(t, ok_he, false)

	// Disabled embedded parsers (`parse_* = false`).
	opts_off := Parse_Options{
		parse_frontmatter   = false,
		parse_expressions   = false,
		parse_scripts       = false,
		parse_styles        = false,
		parse_inline_styles = false,
	}
	src := "---\nconst x = 1;\n---\n<div style=\"color: red\">{x + 1}</div><script>const y = 2;</script><style>.a { color: red; }</style>"
	res := parse_string(&env.a, src, &env.bag, opts_off)
	testing.expect_value(t, res.has_errors, false)
	testing.expect(t, res.doc.frontmatter != nil && res.doc.frontmatter.program == nil, "frontmatter not JS-parsed when disabled")
	testing.expect(t, len(res.doc.scripts) == 1 && res.doc.scripts[0].program == nil, "script not JS-parsed when disabled")
	testing.expect(t, len(res.doc.styles) == 1 && res.doc.styles[0].stylesheet == nil, "style not CSS-parsed when disabled")
	divs, _ := find_elements(res.doc, arena.allocator(&env.a), "div")
	testing.expect_value(t, len(divs), 1)
	st_attr, _ := attr_get(divs[0].attrs, "style")
	testing.expect(t, st_attr != nil && st_attr.inline_style == nil, "inline style not parsed when disabled")

	// Loose mode suppresses `has_errors` while recovering AST cleanly.
	arena.reset(&env.a)
	_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
	r_loose := parse_string(&env.a, "<div><span></div>", &env.bag, default_options(loose = true))
	testing.expect_value(t, r_loose.has_errors, false)
	testing.expect_value(t, len(env.bag.items), 0)
	testing.expect(t, r_loose.doc != nil && len(r_loose.doc.children) == 1, "loose mode still produces AST")
}

@(test)
test_astro_frontmatter_closing_fence_line_invariants :: proc(t: ^testing.T) {
	env: _Test_Env
	_env_init(t, &env)
	defer _env_destroy(&env)

	// 1. `x---1` (postfix `--` followed by unary `-1`) must NOT terminate frontmatter prematurely.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		src := "---\nlet x = 5;\nconst y = x---1;\n---\n<p>{y}</p>\n"
		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(env.bag.items), 0)
		testing.expect(t, res.doc != nil && res.doc.frontmatter != nil, "expected frontmatter")
		testing.expect_value(t, res.doc.frontmatter.has_close_fence, true)
		testing.expect(t, strings.contains(res.doc.frontmatter.raw, "x---1"), "frontmatter raw must include x---1")
		ps, _ := find_elements(res.doc, arena.allocator(&env.a), "p")
		testing.expect_value(t, len(ps), 1)
	}

	// 2. `a---b` must NOT terminate frontmatter prematurely.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		src := "---\nlet a = 10;\nconst b = 3;\nconst c = a---b;\n---\n<span>{c}</span>\n"
		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(env.bag.items), 0)
		testing.expect(t, res.doc != nil && res.doc.frontmatter != nil && res.doc.frontmatter.has_close_fence)
		testing.expect(t, strings.contains(res.doc.frontmatter.raw, "a---b"), "frontmatter raw must include a---b")
		spans, _ := find_elements(res.doc, arena.allocator(&env.a), "span")
		testing.expect_value(t, len(spans), 1)
	}

	// 3. `----` (4 dashes) must NOT terminate frontmatter.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		src := "---\nlet n = 1;\nconst s = `\n----\n`;\nconst k = n-- - -1;\n---\n<div>{s}{k}</div>\n"
		res := parse_string(&env.a, src, &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(env.bag.items), 0)
		testing.expect(t, res.doc != nil && res.doc.frontmatter != nil && res.doc.frontmatter.has_close_fence)
		// Also test bare `----` outside template literal directly via scanner.
		raw_scan := "---\nconst a = 1;\n----\n---\n<p/>"
		sr := scan_frontmatter_body(raw_scan, 3, len(raw_scan))
		testing.expect(t, sr.has_close, "must skip ---- and find real closing ---")
		testing.expect(t, strings.contains(raw_scan[sr.content_start:sr.content_end], "----"), "---- stays inside frontmatter body")
	}

	// 4. `---x` and `x---` on a line must NOT terminate frontmatter.
	{
		raw_scan := "---\n---x\nx---\n---\n<div/>"
		sr := scan_frontmatter_body(raw_scan, 3, len(raw_scan))
		testing.expect(t, sr.has_close, "must find standalone closing ---")
		body := raw_scan[sr.content_start:sr.content_end]
		testing.expect(t, strings.contains(body, "---x") && strings.contains(body, "x---"), "non-standalone --- must remain in frontmatter")
	}

	// 5. Indented and trailing-horizontal-whitespace closing `---` fences MUST close cleanly (LF, CRLF, EOF).
	{
		cases := [?]string{
			"---\nconst a = 1;\n  ---\n<p>{a}</p>",
			"---\nconst a = 1;\n\t---\t  \n<p>{a}</p>",
			"---\r\nconst a = 1;\r\n  ---  \r\n<p>{a}</p>",
			"---\nconst a = 1;\n  ---  ",
		}
		for src in cases {
			arena.reset(&env.a)
			_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
			res := parse_string(&env.a, src, &env.bag)
			testing.expectf(t, !res.has_errors && len(env.bag.items) == 0, "indented/trailing-ws fence must parse cleanly: %q", src)
			testing.expect(t, res.doc != nil && res.doc.frontmatter != nil && res.doc.frontmatter.has_close_fence)
			testing.expect_value(t, src[res.doc.frontmatter.close_fence_span.start:res.doc.frontmatter.close_fence_span.end], "---")
		}
	}

	// 6. `--- ---` on the same line as opening fence must NOT close frontmatter.
	{
		raw_scan := "--- ---\n<p/>"
		sr := scan_frontmatter_body(raw_scan, 3, len(raw_scan))
		testing.expect(t, !sr.has_close, "closing --- on the same line as opening --- must not match")
	}

	// 7. BOM + empty frontmatter `---\n---\n<p/>`, comments on fence line (`/* c */ ---`, `--- /* c */`),
	//    and `---` inside regex/string/block comment.
	{
		arena.reset(&env.a)
		_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
		res := parse_string(&env.a, "\xEF\xBB\xBF---\n---\n<p/>", &env.bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect(t, res.doc != nil && res.doc.frontmatter != nil && res.doc.frontmatter.has_close_fence)
		ps, _ := find_elements(res.doc, arena.allocator(&env.a), "p")
		testing.expect_value(t, len(ps), 1)
	}
	{
		raw_scan := "---\n/* c */ ---\n--- /* c */\nconst r = /---/;\nconst s = \"---\";\n/* --- */\n---\n<div/>"
		sr := scan_frontmatter_body(raw_scan, 3, len(raw_scan))
		testing.expect(t, sr.has_close, "must find real closing ---")
		body := raw_scan[sr.content_start:sr.content_end]
		testing.expect(t, strings.contains(body, "/* c */ ---"), "comment before --- must not close")
		testing.expect(t, strings.contains(body, "--- /* c */"), "comment after --- must not close")
		testing.expect(t, strings.contains(body, "/---/"), "regex --- must not close")
		testing.expect(t, strings.contains(body, "\"---\""), "string --- must not close")
	}

	// 8. `<script>` close-tag scanning after control-flow header regex (`if (ok) /`/.test(x);` & `if (ok) /<\/script>/.test(x);`).
	{
		cases := [?]string{
			"<script>if (ok) /`/.test(x);</script><p>after</p>",
			"<script>if (ok) /<\\/script>/.test(x);</script><p>after</p>",
			"<script>while (cond) /`/.test(x);</script><p>after</p>",
			"<script>for (let i = 0; i < 1; i++) /`/.test(x);</script><p>after</p>",
		}
		for src in cases {
			arena.reset(&env.a)
			_ = diag.bag_init(&env.bag, {}, arena.allocator(&env.a))
			res := parse_string(&env.a, src, &env.bag)
			testing.expectf(t, !res.has_errors && len(env.bag.items) == 0, "control-flow regex inside <script> must parse cleanly: %s", src)
			testing.expect_value(t, len(res.doc.scripts), 1)
			ps, _ := find_elements(res.doc, arena.allocator(&env.a), "p")
			testing.expect_value(t, len(ps), 1)
		}
	}
}
