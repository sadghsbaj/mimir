#+vet explicit-allocators
package mimir_astro

import "base:runtime"
import "core:mem"
import "core:testing"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_sem "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

@(private = "file")
_run_astro_sem :: proc(
	t: ^testing.T,
	ar: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
	opts: Semantic_Options = ASTRO_SEMANTIC_OPTIONS_DEFAULT,
) -> (
	pres: Parse_Result,
	sres: Semantic_Result,
) {
	ar_err := arena.init(ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte})
	testing.expect_value(t, ar_err, nil)
	_ = diag.bag_init(bag, {}, arena.allocator(ar))

	desc, _ := source.descriptor_from_path("src/pages/index.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "src/pages/index.astro", text = src, desc = desc}
	pres = parse(ar, &sf, bag, ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.oom_hit, "parse ok")

	sres = analyze(ar, pres.doc, &sf, bag, opts)
	testing.expect(t, sres.model != nil && !sres.oom_hit, "analyze ok")
	return
}

@(private = "file")
_sem_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(test)
test_semantic_frontmatter_info_and_unified_scoping :: proc(t: ^testing.T) {
	src := `---
import Card from '../components/Card.astro';
import Counter from '../components/Counter.svelte';

export interface Props {
	title: string;
	items: { id: string; label: string }[];
}

export const prerender = false;
export const partial = true;
export async function getStaticPaths() {
	return [];
}

const data = await fetch('/api');
const { title, items } = Astro.props;
const id = "main-list";
if (!data) return Astro.redirect('/404');
const unusedHelper = 42;
---
<main {id}>
	<Card title={title}>
		<ul>
			{items.map((entry) => <li data-id={entry.id}>{entry.label}</li>)}
		</ul>
		<Counter client:visible={{ rootMargin: "100px" }} />
	</Card>
</main>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	_, sres := _run_astro_sem(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	m := sres.model
	testing.expect_value(t, sres.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	info := m.frontmatter_info
	testing.expect_value(t, info.has_props_type, true)
	testing.expect_value(t, info.has_get_static_paths, true)
	testing.expect_value(t, info.prerender, Prerender_State.Static_False)
	testing.expect_value(t, info.is_partial, true)
	testing.expect_value(t, info.has_top_level_await, true)
	testing.expect_value(t, info.has_top_level_return, true)
	testing.expect_value(t, info.uses_astro_global, true)
	testing.expect_value(t, len(info.imported_bindings), 2)

	// Verify frontmatter symbols used in template are resolved via Dialect_Hooks.
	sc := &m.frontmatter_sem.scoping
	root_scope := syntax.SCOPE_ID_ROOT
	card_sym, has_card := js_sem.find_binding_str(sc, root_scope, "Card")
	testing.expect(t, has_card, "Card binding")
	testing.expect(t, is_frontmatter_symbol_used_in_template(m, card_sym), "Card used in template")

	title_sym, has_title := js_sem.find_binding_str(sc, root_scope, "title")
	testing.expect(t, has_title, "title binding")
	testing.expect(t, is_frontmatter_symbol_used_in_template(m, title_sym), "title used in template")

	id_sym, has_id := js_sem.find_binding_str(sc, root_scope, "id")
	testing.expect(t, has_id, "id binding")
	testing.expect(t, is_frontmatter_symbol_used_in_template(m, id_sym), "shorthand {id} used in template")

	unused_sym, has_unused := js_sem.find_binding_str(sc, root_scope, "unusedHelper")
	testing.expect(t, has_unused, "unusedHelper binding")
	testing.expect(t, !is_frontmatter_symbol_used_in_template(m, unused_sym), "unusedHelper not used in template")

	// Verify arrow callback parameter `entry` inside `{items.map((entry) => <li data-id={entry.id}>{entry.label}</li>)}`
	// was resolved inside the arrow scope via `on_host_expr` (NOT leaked as unresolved root reference!).
	testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(sc, "entry")), 0)
	testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(sc, "Astro")), 0)
}

@(test)
test_semantic_client_and_server_directives :: proc(t: ^testing.T) {
	src := `---
import ImportedWidget from './Widget.svelte';
const LocalComp = ImportedWidget;
---
<div client:load>bad html</div>
<button server:defer>bad html defer</button>
<Fragment client:idle>bad fragment</Fragment>
<ImportedWidget client:load client:visible />
<ImportedWidget client:only />
<ImportedWidget client:media />
<LocalComp client:only="svelte" />
<ImportedWidget client:only="svelte" />
<ImportedWidget server:defer client:load />
<ImportedWidget server:defer>
	<div slot="fallback">Loading...</div>
</ImportedWidget>
<my-custom-el client:visible></my-custom-el>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	_, sres := _run_astro_sem(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, sres.has_errors, true)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_CLIENT_ON_HTML), 2)          // div + Fragment
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_SERVER_DEFER_INVALID), 2)   // button + combined with client:load
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_MULTIPLE_CLIENT_DIRS), 1)   // client:load + client:visible
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_CLIENT_ONLY_MISSING_VAL), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_CLIENT_MEDIA_MISSING_VAL), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_CLIENT_ONLY_NO_IMPORT), 1)  // LocalComp only; ImportedWidget passes!
}

@(test)
test_semantic_style_script_slot_and_set_directives :: proc(t: ^testing.T) {
	src := `---
const html = "<b>hi</b>";
const accentColor = "#ff3e00";
const dynUrl = "/app.js";
const flag = true;
export const prerender = flag;
const posts = await Astro.glob('./posts/*.md');
---
<div is:global is:inline define:vars={{ accentColor }}>bad targets</div>
<div set:html={html} set:text="x">child content</div>
<img set:html={html} />
<section transition:persist-props>no persist</section>
<div data-astro-reload>bad reload</div>
<a href="/next" data-astro-reload>good reload</a>
<slot is:inline></slot>
<script hoist></script>
<script type="module" src="/x.js" data-astro-rerun></script>
<script src={dynUrl}></script>
<script define:vars={{ accentColor }}>
	console.log(accentColor);
</script>
<style global>.x { color: red; }</style>
<style define:vars={{ accentColor }}>
	div { color: var(--accentColor); }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	_, sres := _run_astro_sem(t, &ar, &bag, src, Semantic_Options{
		check_directives           = true,
		check_unused_css           = true,
		emit_implicit_inline_hints = true,
	})
	defer arena.destroy(&ar)

	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DYNAMIC_PRERENDER), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DEPRECATED_GLOB), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_IS_GLOBAL_INVALID_TARGET), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_IS_INLINE_INVALID_TARGET), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DEFINE_VARS_INVALID), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_SET_CONFLICT), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_SET_WITH_CHILDREN), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_SET_ON_VOID), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_TRANSITION_PERSIST_PROPS), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_INVALID_RELOAD_TARGET), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DEPRECATED_DIRECTIVE), 2) // hoist + global
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_CANNOT_RERUN), 1)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DYNAMIC_SCRIPT_SRC), 1)
	testing.expect(t, _sem_count_code(&bag, DIAG_H_ASTRO_IMPLICIT_INLINE_SCRIPT) >= 1, "implicit inline script hint")

	// Confirm `<script define:vars={{ accentColor }}>` injected `accentColor` into script_sems[3].
	testing.expect_value(t, len(sres.model.script_sems), 4)
	script_sc := &sres.model.script_sems[3].scoping
	_, has_var := js_sem.find_binding_str(script_sc, syntax.SCOPE_ID_ROOT, "accentColor")
	testing.expect(t, has_var, "define:vars injected synthetic binding in <script>")

	// Confirm `<style define:vars={{ accentColor }}>` injected synthetic `--accentColor` in css_sems[1].
	testing.expect_value(t, len(sres.model.css_sems), 2)
	testing.expect(t, len(sres.model.css_sems[1].synthetic_props) >= 1, "define:vars injected synthetic CSS custom prop")
}

@(test)
test_semantic_style_define_vars_no_scopeable_target :: proc(t: ^testing.T) {
	src := `---
const color = "red";
---
<slot />
<style define:vars={{ color }}>
	:global(body) { color: var(--color); }
</style>`

	ar: arena.Arena
	bag: diag.Diag_Bag
	_, sres := _run_astro_sem(t, &ar, &bag, src)
	defer arena.destroy(&ar)

	testing.expect_value(t, sres.model.has_scopeable_element, false)
	testing.expect_value(t, _sem_count_code(&bag, DIAG_H_ASTRO_DEFINE_VARS_NO_TARGET), 1)
}

@(test)
test_semantic_panic_allocator_and_oom :: proc(t: ^testing.T) {
	// Nil arena -> clean OOM result.
	oom_res := analyze(nil, nil, nil)
	testing.expect_value(t, oom_res.oom_hit, true)
	testing.expect_value(t, oom_res.has_errors, true)

	// Zero implicit `context.allocator` usage proof.
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	src := `---
const msg = "ok";
---
<div class="box">{msg}</div>
<style>.box { color: blue; }</style>`
	desc, _ := source.descriptor_from_path("ok.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "ok.astro", text = src, desc = desc}

	prev := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev

	pres := parse(&ar, &sf, nil, ASTRO_OPTIONS_DEFAULT)
	sres := analyze(&ar, pres.doc, &sf, nil, ASTRO_SEMANTIC_OPTIONS_DEFAULT)
	testing.expect_value(t, sres.oom_hit, false)
	testing.expect_value(t, sres.has_errors, false)
	testing.expect_value(t, len(sres.model.unused_css), 0)
}

@(test)
test_semantic_p0_cumulative_host_expr_depth_cap :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 8 * mem.Megabyte}), nil)
	defer arena.destroy(&ar)

	src := "---\nconst shallowLeaf = 1;\nconst deepLeaf = 2;\n---\n<div>{shallowLeaf}</div>\n"
	desc, _ := source.descriptor_from_path("src/pages/depth.astro")
	sf := source.Source_File{id = sp.Source_Id(0), path = "src/pages/depth.astro", text = src, desc = desc}
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&ar)), nil)

	pres := parse(&ar, &sf, &bag, ASTRO_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.oom_hit && !pres.has_errors)

	// Build a synthetic alternating `Element -> Expression(Host_Expr -> Element)` chain exceeding
	// `MAX_HARD_DEPTH`, terminating in an `Ident_Ref("deepLeaf")`. If `_astro_on_host_expr` reset
	// `depth` to 0 on every `Host_Expr` hop, `deepLeaf` would be visited despite exceeding
	// `MAX_HARD_DEPTH` (and a deeper chain would stack-overflow).
	leaf_ident, _ := arena.alloc_clone(&ar, js_ast.Ident_Ref{
		span         = sp.from_bounds(0, 1),
		id           = syntax.Node_Id(99999),
		reference_id = syntax.REFERENCE_ID_NONE,
		name         = "deepLeaf",
	})
	leaf_expr, _ := arena.alloc_clone(&ar, Expression{
		header = Node_Header{span = sp.from_bounds(0, 1), kind = .Expression},
		expr   = leaf_ident,
	})
	cur_child: Node = leaf_expr
	chain_steps :: int(MAX_HARD_DEPTH) + 16
	for _ in 0 ..< chain_steps {
		kids, _ := arena.alloc_slice(&ar, Node, 1)
		kids[0] = cur_child
		el, _ := arena.alloc_clone(&ar, Element{
			header     = Node_Header{span = sp.from_bounds(0, 1), kind = .Element},
			name       = "div",
			name_lower = "div",
			children   = kids,
		})
		he, _ := arena.alloc_clone(&ar, js_ast.Host_Expr{
			span    = sp.from_bounds(0, 1),
			id      = syntax.Node_Id(1),
			payload = rawptr(el),
		})
		ex, _ := arena.alloc_clone(&ar, Expression{
			header = Node_Header{span = sp.from_bounds(0, 1), kind = .Expression},
			expr   = he,
		})
		cur_child = ex
	}

	// Append the deep synthetic chain alongside the shallow parsed `<div>{shallowLeaf}</div>`.
	combined, _ := arena.alloc_slice(&ar, Node, len(pres.doc.children) + 1)
	copy(combined[:len(pres.doc.children)], pres.doc.children)
	combined[len(pres.doc.children)] = cur_child
	pres.doc.children = combined

	sres := analyze(&ar, pres.doc, &sf, &bag, Semantic_Options{
		check_directives = false,
		check_unused_css = false,
	})
	testing.expect(t, sres.model != nil && !sres.oom_hit && sres.model.frontmatter_has_sem)
	sc := &sres.model.frontmatter_sem.scoping
	shallow_sym, has_shallow := js_sem.find_binding_str(sc, syntax.SCOPE_ID_ROOT, "shallowLeaf")
	deep_sym, has_deep := js_sem.find_binding_str(sc, syntax.SCOPE_ID_ROOT, "deepLeaf")
	testing.expect(t, has_shallow && has_deep)
	testing.expect_value(t, is_frontmatter_symbol_used_in_template(sres.model, shallow_sym), true)
	testing.expect_value(t, is_frontmatter_symbol_used_in_template(sres.model, deep_sym), false)
}
