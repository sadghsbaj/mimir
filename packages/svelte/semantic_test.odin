#+vet explicit-allocators
package mimir_svelte

import "base:runtime"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import js_sem "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

@(private = "file")
_parse_and_analyze_sfc :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	src: string,
	path: string = "Comp.svelte",
	opts: Semantic_Options = SVELTE_SEMANTIC_OPTIONS_DEFAULT,
) -> (
	res: Semantic_Result,
	bag: diag.Diag_Bag,
	sf: source.Source_File,
) {
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(a)), runtime.Allocator_Error.None)
	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf_val, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, src, desc)
	testing.expect_value(t, sf_err, nil)
	sf = sf_val

	pres := parse(a, &sf, &bag)
	testing.expect_value(t, pres.oom_hit, false)
	testing.expect(t, pres.doc != nil, "parsed Document non-nil")

	res = analyze(a, pres.doc, &sf, &bag, opts)
	return res, bag, sf
}

@(private = "file")
_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for item in bag.items {
		if item.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_find_diag_by_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> (diag.Diagnostic, bool) {
	for item in bag.items {
		if item.code == code {
			return item, true
		}
	}
	return {}, false
}

@(private = "file")
_count_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for item in bag.items {
		if item.code == code {
			n += 1
		}
	}
	return n
}

@(test)
test_template_references_mark_script_symbols_used :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script lang="ts">
	import MyComp from './MyComp.svelte';
	import * as UI from './ui';
	import { writable } from 'svelte/store';

	let { headerSlot }: { headerSlot: () => void } = $props();
	let title = $state('hello');
	let value = $state('');
	let checked = $state(false);
	let active = $state(true);
	let isOpen = $state(false);
	let color = $state('red');
	let accent = $state('#0af');
	let rawHtml = '<b>hi</b>';
	let dbgVar = 1;
	let spreadProps = { id: 'x' };
	let disabled = false;
	const count = writable(0);
	const StoreComp = writable(MyComp);

	function action(node: HTMLElement) { return { destroy() {} }; }
	function fade(node: HTMLElement) { return {}; }
	function fly(node: HTMLElement) { return {}; }
	function slide(node: HTMLElement) { return {}; }
	function flip(node: HTMLElement) { return {}; }
	function attachFn(node: HTMLElement) { return () => {}; }

	const scriptOnly = 10;
	const scriptConsumer = scriptOnly + 1;
	const unusedVar = 999;
</script>

<h1>{title}</h1>
<MyComp {...spreadProps} {disabled} />
<UI.Card />
<$StoreComp />
<input
	use:action
	transition:fade
	in:fly
	out:slide
	animate:flip
	bind:value
	bind:checked={checked}
	class:active
	class:open={isOpen}
	style:color
	style:--accent={accent}
	{@attach attachFn}
/>
<p>{$count}</p>
{@html rawHtml}
{@debug dbgVar}
{@render headerSlot()}
{@render footer()}

{#snippet footer()}
	<span>footer</span>
{/snippet}
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.model != nil && res.model.js != nil, "model populated")

	sc := &res.model.js.scoping
	inst_scope := res.model.instance_scope

	// Every script symbol referenced in template MUST have ref_count > 0 AND is_script_symbol_used_in_template == true.
	template_used := [?]string{
		"MyComp", "UI", "headerSlot", "title", "value", "checked",
		"active", "isOpen", "color", "accent", "rawHtml", "dbgVar",
		"spreadProps", "disabled", "count", "StoreComp", "action",
		"fade", "fly", "slide", "flip", "attachFn",
	}
	for name in template_used {
		sym, ok := js_sem.find_binding_str(sc, inst_scope, name)
		testing.expectf(t, ok, "expected instance binding '%s'", name)
		refs := js_sem.scoping_symbol_resolved_references(sc, sym)
		testing.expectf(t, len(refs) > 0, "expected binding '%s' to be referenced (got 0)", name)
		testing.expectf(
			t,
			is_script_symbol_used_in_template(res.model, sym),
			"expected '%s' to be marked used in template",
			name,
		)
	}

	// `bind:value` and `bind:checked={checked}` must carry both Read and Write flags.
	val_sym, _ := js_sem.find_binding_str(sc, inst_scope, "value")
	val_refs := js_sem.scoping_symbol_resolved_references(sc, val_sym)
	testing.expect_value(t, len(val_refs), 1)
	val_flags := js_sem.scoping_reference_flags(sc, val_refs[0])
	testing.expect(t, .Read in val_flags && .Write in val_flags, "bind:value shorthand is read+write")

	chk_sym, _ := js_sem.find_binding_str(sc, inst_scope, "checked")
	chk_refs := js_sem.scoping_symbol_resolved_references(sc, chk_sym)
	testing.expect_value(t, len(chk_refs), 1)
	chk_flags := js_sem.scoping_reference_flags(sc, chk_refs[0])
	testing.expect(t, .Read in chk_flags && .Write in chk_flags, "bind:checked={checked} is read+write")

	// `scriptOnly` is used in script only (NOT template); `unusedVar` has 0 refs.
	so_sym, ok_so := js_sem.find_binding_str(sc, inst_scope, "scriptOnly")
	testing.expect(t, ok_so)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, so_sym)), 1)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, so_sym), false)

	sc_sym, ok_sc := js_sem.find_binding_str(sc, inst_scope, "scriptConsumer")
	testing.expect(t, ok_sc)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, sc_sym)), 0)

	un_sym, ok_un := js_sem.find_binding_str(sc, inst_scope, "unusedVar")
	testing.expect(t, ok_un)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, un_sym)), 0)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, un_sym), false)

	// Store subscriptions (`$count` and `<$StoreComp />`) must link to their backing symbols.
	testing.expect_value(t, len(res.model.store_subscriptions), 2)
	count_sym, _ := js_sem.find_binding_str(sc, inst_scope, "count")
	store_comp_sym, _ := js_sem.find_binding_str(sc, inst_scope, "StoreComp")
	found_count_sub := false
	found_comp_sub := false
	for sub in res.model.store_subscriptions {
		if sub.store_name == "count" {
			found_count_sub = true
			testing.expect_value(t, sub.symbol_id, count_sym)
			testing.expect_value(t, sub.in_template, true)
		} else if sub.store_name == "StoreComp" {
			found_comp_sub = true
			testing.expect_value(t, sub.symbol_id, store_comp_sym)
			testing.expect_value(t, sub.in_template, true)
		}
	}
	testing.expect(t, found_count_sub, "$count store subscription recorded")
	testing.expect(t, found_comp_sub, "<$StoreComp /> store subscription recorded")
}

@(test)
test_module_and_instance_script_scope_isolation :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script module lang="ts">
	export interface Base { id: string }
	export const SHARED = 42;
	const MOD_ONLY = 1;
	const leakProbe = instanceOnly;
</script>

<script lang="ts" generics="T extends Base">
	let current: T;
	const instanceOnly = SHARED + 1;
	const tplVal = instanceOnly + 1;
</script>

<p>{SHARED} {tplVal} {current}</p>
{#snippet row<U extends T>(item: U)}
	<span>{item}</span>
{/snippet}
{@render row(current)}
`

	res, _, _ := _parse_and_analyze_sfc(t, &a, src)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	sc := &res.model.js.scoping

	// Module bindings live in module_scope (ROOT) and resolve references from instance script + template.
	shared_sym, ok_shared := js_sem.find_binding_str(sc, res.model.module_scope, "SHARED")
	testing.expect(t, ok_shared, "SHARED in module scope")
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, shared_sym)), 2)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, shared_sym), true)

	mod_only_sym, ok_mo := js_sem.find_binding_str(sc, res.model.module_scope, "MOD_ONLY")
	testing.expect(t, ok_mo)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, mod_only_sym)), 0)

	// Instance bindings do NOT leak into module_scope; `leakProbe = instanceOnly` stays unresolved at root!
	_, leaked_to_root := js_sem.find_binding_str(sc, res.model.module_scope, "instanceOnly")
	testing.expect(t, !leaked_to_root, "instanceOnly must not exist in module scope")
	testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(sc, "instanceOnly")), 1)

	inst_sym, ok_inst := js_sem.find_binding_str(sc, res.model.instance_scope, "instanceOnly")
	testing.expect(t, ok_inst, "instanceOnly in instance scope")
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, inst_sym)), 1)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, inst_sym), false)

	// `<script lang="ts" generics="T extends Base">` resolves `Base` from module_scope and declares `T` in instance_scope (not module_scope)!
	base_sym, ok_base := js_sem.find_binding_str(sc, res.model.module_scope, "Base")
	testing.expect(t, ok_base)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, base_sym)), 1)

	_, t_in_mod := js_sem.find_binding_str(sc, res.model.module_scope, "T")
	testing.expect(t, !t_in_mod, "instance <script generics='T'> must not leak into module_scope")

	t_sym, ok_t := js_sem.find_binding_str(sc, res.model.instance_scope, "T")
	testing.expect(t, ok_t, "instance <script generics='T'> declared in instance_scope")
	// Referenced in `let current: T` and `{#snippet row<U extends T>}`.
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, t_sym)), 2)
}

@(test)
test_template_block_scoping_and_isolation :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script lang="ts">
	import ListComp from './ListComp.svelte';
	type Item = { id: number; label?: string };
	let items: Item[] = $state([]);
	const defLabel = 'fallback';
	const promise = Promise.resolve(42);
	let show = $state(true);
	const defSuffix = '!';
</script>

{@render badge(items[0])}

{#each items as { id, label = defLabel }: Item, idx (id)}
	{@const full = label + idx}
	<span>{full}</span>
{:else}
	<span>{id}</span>
{/each}

{#await promise}
	<p>loading</p>
{:then resolvedVal}
	<p>{resolvedVal}</p>
{:catch errVal}
	<p>{errVal} {resolvedVal}</p>
{/await}

{#if show}
	{const branchOnly = 123}
	{@const branchConst = branchOnly + 1}
	<p>{branchConst}</p>
{:else}
	{let altOnly = 456}
	<p>{altOnly} {branchOnly}</p>
{/if}

<ListComp let:row let:meta={{ tag }}>
	<span>{row} {tag}</span>
</ListComp>
<span>{row} {altOnly}</span>

{#snippet badge<T>(entry: T, suffix = defSuffix)}
	<em>{entry}{suffix}</em>
{/snippet}
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	sc := &res.model.js.scoping
	inst_scope := res.model.instance_scope

	// Script bindings referenced inside block headers/annotations/defaults are all resolved!
	for name in ([?]string{"ListComp", "Item", "items", "defLabel", "promise", "show", "defSuffix"}) {
		sym, ok := js_sem.find_binding_str(sc, inst_scope, name)
		testing.expectf(t, ok, "binding '%s' exists", name)
		testing.expectf(t, len(js_sem.scoping_symbol_resolved_references(sc, sym)) > 0, "binding '%s' used", name)
	}

	// Hoisted `{#snippet badge}` was referenced BEFORE its declaration via `{@render badge(...)}`.
	badge_sym, ok_badge := js_sem.find_binding_str(sc, res.model.template_scope, "badge")
	testing.expect(t, ok_badge, "badge hoisted into template_scope")
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, badge_sym)), 1)

	// Block-scoped bindings MUST NOT leak across branches or out of blocks/components!
	// Unresolved leak probes:
	//   - `id` inside `{#each ...}{:else}`
	//   - `resolvedVal` inside `{:catch}`
	//   - `branchOnly` inside `{:else}`
	//   - `row` outside `<ListComp let:row>`
	//   - `altOnly` outside `{#if}`
	for leaked in ([?]string{"id", "resolvedVal", "branchOnly", "row", "altOnly"}) {
		testing.expectf(
			t,
			len(js_sem.scoping_root_unresolved_str(sc, leaked)) == 1,
			"expected '%s' to be unresolved outside its block scope",
			leaked,
		)
	}

	// Properly scoped references inside their own blocks must NOT be unresolved!
	for clean in ([?]string{"label", "idx", "full", "errVal", "branchConst", "tag", "entry", "suffix", "badge"}) {
		testing.expectf(
			t,
			len(js_sem.scoping_root_unresolved_str(sc, clean)) == 0,
			"expected '%s' to resolve cleanly inside its scope",
			clean,
		)
	}
}

@(test)
test_legacy_at_const_invalid_placement_emits_diag :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<div>{@const x = 1}{x}</div>`
	res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
	testing.expect_value(t, res.has_errors, true)
	testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_CONST_INVALID_PLACEMENT), "expected H5151 for {@const} inside <div>")
}

@(test)
test_all_18_svelte_5_61_runes_classification :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<svelte:options customElement="my-widget" />

<script lang="ts">
	let { value = $bindable(0) }: { value?: number } = $props();
	const uid = $props.id();
	let count = $state(0);
	let rawList = $state.raw([1, 2, 3]);
	const doubled = $derived(count * 2);
	const computed = $derived.by(() => count + value);

	class Box {
		x = $state(1);
		y: number;
		constructor() {
			this.y = $state(2);
		}
	}

	$effect(() => {
		$inspect.trace('main-effect');
		console.log($state.snapshot(rawList), $state.eager(count), $effect.tracking(), $effect.pending());
	});
	$effect.pre(() => {
		console.log(doubled, computed, uid);
	});
	const cleanup = $effect.root(() => {
		$inspect(count);
		$inspect(doubled).with((type, val) => console.log(type, val));
	});
	const hostEl = $host();
	const box = new Box();

	// Locally shadowed $state must NOT be classified as a Svelte rune!
	function shadowed($state: (n: number) => number) {
		return $state(42);
	}
	console.log(cleanup, hostEl, box, shadowed((n) => n));
</script>

{let tplCount = $state(0)}
{const tplDouble = $derived(tplCount * 2)}
<p>{tplCount} {tplDouble}</p>
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, res.model.is_runes_mode, true)
	testing.expect_value(t, res.model.has_custom_element, true)

	buf := make([dynamic]Rune_Call, 0, 8, arena.allocator(&a))

	// Every single one of the 18 Svelte 5.61.1 runes must be detected!
	all_18 := [18]Rune_Kind{
		.State,
		.State_Raw,
		.State_Snapshot,
		.State_Eager,
		.Derived,
		.Derived_By,
		.Effect,
		.Effect_Pre,
		.Effect_Tracking,
		.Effect_Root,
		.Effect_Pending,
		.Props,
		.Props_Id,
		.Bindable,
		.Inspect,
		.Inspect_With,
		.Inspect_Trace,
		.Host,
	}
	for rk in all_18 {
		found := find_runes_by_kind(res.model, rk, &buf)
		testing.expectf(t, len(found) >= 1, "expected at least 1 rune of kind %v (%s)", rk, rune_kind_name(rk))
	}

	// Exact counts:
	// - `$state`: count, Box.x, constructor this.y, tplCount = 4 (shadowed($state) excluded!)
	testing.expect_value(t, len(find_runes_by_kind(res.model, .State, &buf)), 4)
	// - `$inspect`: only standalone `$inspect(count)` = 1 (NOT double-counted from `$inspect(doubled).with(...)`!)
	testing.expect_value(t, len(find_runes_by_kind(res.model, .Inspect, &buf)), 1)
	testing.expect_value(t, len(find_runes_by_kind(res.model, .Inspect_With, &buf)), 1)

	// Template `{let tplCount = $state(0)}` must have `in_template == true` and valid `symbol_id` with `.Reactive_Binding`.
	state_calls := find_runes_by_kind(res.model, .State, &buf)
	found_tpl_state := false
	for rc in state_calls {
		if rc.in_template {
			found_tpl_state = true
			testing.expect(t, !syntax.symbol_id_is_none(rc.symbol_id), "tplCount symbol_id populated")
			flags := js_sem.scoping_symbol_flags(&res.model.js.scoping, rc.symbol_id)
			testing.expect(t, .Reactive_Binding in flags, "tplCount has .Reactive_Binding flag")
		}
	}
	testing.expect(t, found_tpl_state, "template {let tplCount = $state(0)} recorded with in_template=true")
}

@(test)
test_runes_mode_auto_detection_and_options_override :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. Legacy component with `export let`, `$:`, `$$props` and NO runes -> runes mode false, 0 errors.
	legacy_src := `<script>
	export let count = 0;
	$: doubled = count * 2;
</script>
<p>{doubled} {$$props.title}</p>
`
	r1, b1, _ := _parse_and_analyze_sfc(t, &a, legacy_src)
	testing.expect_value(t, r1.has_errors, false)
	testing.expect_value(t, len(b1.items), 0)
	testing.expect_value(t, r1.model.is_runes_mode, false)

	// 2. Explicit `<svelte:options runes={true} />` forces runes mode even with no runes.
	opt_true_src := `<svelte:options runes={true} /><p>hi</p>`
	r2, b2, _ := _parse_and_analyze_sfc(t, &a, opt_true_src)
	testing.expect_value(t, r2.has_errors, false)
	testing.expect_value(t, len(b2.items), 0)
	testing.expect_value(t, r2.model.is_runes_mode, true)

	// 3. Explicit `<svelte:options runes={false} />` rejects runes.
	opt_false_src := `<svelte:options runes={false} /><script>let x = $state(0);</script><p>{x}</p>`
	r3, b3, _ := _parse_and_analyze_sfc(t, &a, opt_false_src)
	testing.expect_value(t, r3.model.is_runes_mode, false)
	testing.expect_value(t, r3.has_errors, true)
	testing.expect(t, _has_diag_code(&b3, DIAG_H_SVELTE_RUNE_INVALID_USAGE), "runes rejected when runes={false}")

	// 4. Modern-only template syntax (`{let}` / `{@attach}`) auto-enables runes mode.
	mod_tpl_src := `{let x = 1}<p>{x}</p>`
	r4, b4, _ := _parse_and_analyze_sfc(t, &a, mod_tpl_src)
	testing.expect_value(t, r4.has_errors, false)
	testing.expect_value(t, len(b4.items), 0)
	testing.expect_value(t, r4.model.is_runes_mode, true)

	// 5. `{#snippet}` + `{@render}` does NOT force runes mode (valid in legacy mode).
	snip_src := `{#snippet greet()}<p>hi</p>{/snippet}{@render greet()}`
	r5, b5, _ := _parse_and_analyze_sfc(t, &a, snip_src)
	testing.expect_value(t, r5.has_errors, false)
	testing.expect_value(t, len(b5.items), 0)
	testing.expect_value(t, r5.model.is_runes_mode, false)
}

@(test)
test_invalid_rune_contexts_and_legacy_conflicts :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. `$props()` in `<script module>` -> exact host span.
	{
		src := "<script module>\nconst p = $props();\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok, "expected DIAG_H_SVELTE_RUNE_INVALID_USAGE for $props() in module")
		expected_start := u32(strings.index(src, "$props()"))
		testing.expect_value(t, d.span.start, expected_start)
		testing.expect_value(t, d.span.end, expected_start + u32(len("$props()")))
	}

	// 2. Duplicate `$props()` in instance `<script>` -> exact host span of second `$props()`.
	{
		src := "<script>\nlet { a } = $props();\nlet { b } = $props();\n</script><p>{a}{b}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok, "expected duplicate $props() diagnostic")
		expected_start := u32(strings.last_index(src, "$props()"))
		testing.expect_value(t, d.span.start, expected_start)
		testing.expect_value(t, d.span.end, expected_start + u32(len("$props()")))
	}

	// 3. `$bindable()` outside `$props()` destructuring.
	{
		src := "<script>\nlet x = $bindable(1);\n</script><p>{x}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok, "expected $bindable() outside $props() error")
		expected_start := u32(strings.index(src, "$bindable(1)"))
		testing.expect_value(t, d.span.start, expected_start)
	}

	// 4. `$state()` inside expression arg (`console.log($state(0))`).
	{
		src := "<script>\nconsole.log($state(0));\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok, "expected $state() inside arg error")
		expected_start := u32(strings.index(src, "$state(0)"))
		testing.expect_value(t, d.span.start, expected_start)
	}

	// 5. `$effect()` assigned to variable instead of expression statement.
	{
		src := "<script>\nconst e = $effect(() => {});\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE), "expected $effect() placement error")
	}

	// 6. `$host()` without `<svelte:options customElement=...>` emits Warning (not Error).
	{
		src := "<script>\nconst h = $host();\n</script><p>{h}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, false)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok, "expected warning for $host() without customElement")
		testing.expect_value(t, d.severity, diag.Severity.Warning)
	}

	// 7. `export let` in runes mode -> `DIAG_H_SVELTE_LEGACY_EXPORT_IN_RUNES_MODE` with exact host span!
	{
		src := "<script>\nlet x = $state(0);\nexport let legacy = 1;\n</script><p>{x}{legacy}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_LEGACY_EXPORT_IN_RUNES_MODE)
		testing.expect(t, ok, "expected DIAG_H_SVELTE_LEGACY_EXPORT_IN_RUNES_MODE")
		expected_start := u32(strings.index(src, "export let legacy = 1;"))
		testing.expect_value(t, d.span.start, expected_start)
	}

	// 8. `$:` reactive statement in runes mode -> `DIAG_H_SVELTE_LEGACY_REACTIVE_STMT_IN_RUNES_MODE` with exact host span!
	{
		src := "<script>\nlet x = $state(0);\n$: doubled = x * 2;\n</script><p>{doubled}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_LEGACY_REACTIVE_STMT_IN_RUNES_MODE)
		testing.expect(t, ok, "expected DIAG_H_SVELTE_LEGACY_REACTIVE_STMT_IN_RUNES_MODE")
		expected_start := u32(strings.index(src, "$: doubled = x * 2;"))
		testing.expect_value(t, d.span.start, expected_start)
	}

	// 9. `$inspect.trace()` not as first statement of function body.
	{
		src := "<script>\n$effect(() => { const a = 1; $inspect.trace(); console.log(a); });\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE), "expected $inspect.trace() placement error")
	}
}

@(test)
test_standalone_svelte_ts_module_analyzer :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. Valid `.svelte.ts` module using `$state`, `$derived`, `$effect`, `$inspect`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `export function createCounter(initial: number) {
	let count = $state(initial);
	const doubled = $derived(count * 2);
	$effect(() => {
		$inspect.trace('counter');
		console.log(doubled);
	});
	return {
		get count() { return count; },
		inc() { count += 1; }
	};
}
`
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "counter.svelte.ts", src, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)

		mres := analyze_svelte_module(&a, &sf, &bag)
		testing.expect_value(t, mres.oom_hit, false)
		testing.expect_value(t, mres.has_errors, false)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect(t, mres.js != nil && mres.program != nil)
		testing.expect_value(t, len(mres.runes), 4)
		for rc in mres.runes {
			testing.expect_value(t, rc.in_module, true)
			testing.expect_value(t, rc.in_template, false)
		}
		// Only `console` is an external browser global; all runes resolved to synthetic globals!
		testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(&mres.js.scoping, "$state")), 0)
		testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(&mres.js.scoping, "$derived")), 0)
		testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(&mres.js.scoping, "$effect")), 0)
		testing.expect_value(t, len(js_sem.scoping_root_unresolved_str(&mres.js.scoping, "$inspect")), 0)
	}

	// 2. Invalid `.svelte.ts` using component-only `$props()`, `$props.id()`, `$bindable()`, `$host()`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `const { x = $bindable(0) } = $props();
const id = $props.id();
const host = $host();
export { x, id, host };
`
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "bad.svelte.ts", src, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)

		mres := analyze_svelte_module(&a, &sf, &bag)
		testing.expect_value(t, mres.has_errors, true)
		testing.expect_value(t, _count_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE), 4)
	}
}

@(test)
test_css_semantic_integration_and_custom_properties :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<div class="card">hello</div>
<style>
	:global(:root) { --local-gap: 8px; }
	.card {
		gap: var(--local-gap);
		color: var(--theme-fg);
	}
</style>
`
	synth_props := [1]css_semantic.Synthetic_Custom_Property{
		{name = "--theme-fg"},
	}
	opts := SVELTE_SEMANTIC_OPTIONS_DEFAULT
	opts.synthetic_custom_properties = synth_props[:]

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "Styled.svelte", opts)
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.model.css != nil, "embedded <style> analyzed into model.css")
	testing.expect(t, css_semantic.rule_count(res.model.css) >= 2, "both CSS rules indexed")

	unres_buf := make([dynamic]css_syntax.Var_Ref_Id, 0, 4, arena.allocator(&a))
	unres := css_semantic.unresolved_var_refs(res.model.css, &unres_buf)
	testing.expect_value(t, len(unres), 0)
	testing.expect_value(t, css_semantic.var_ref_count(res.model.css), u32(2))
}

@(test)
test_semantic_nil_safety_and_template_only_document :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// Nil-input safety across all public entrypoints and helpers.
	testing.expect_value(t, classify_rune_call(nil), Rune_Kind.None)
	testing.expect_value(t, is_script_symbol_used_in_template(nil, syntax.SYMBOL_ID_NONE), false)
	testing.expect(t, find_runes_by_kind(nil, .State, nil) == nil)
	r_nil := analyze(nil, nil, nil)
	testing.expect(t, r_nil.model == nil)
	testing.expect_value(t, r_nil.has_errors, true)
	testing.expect_value(t, r_nil.oom_hit, true)
	m_nil := analyze_svelte_module(nil, nil)
	testing.expect(t, m_nil.js == nil)
	testing.expect_value(t, m_nil.has_errors, true)
	testing.expect_value(t, m_nil.oom_hit, true)

	// Template-only `.svelte` with NO `<script>` blocks at all.
	src := `{let n = $state(1)}{const d = $derived(n * 2)}<p>{n} -> {d}</p>`
	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "TemplateOnly.svelte")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, res.model.is_runes_mode, true)
	testing.expect_value(t, len(res.model.runes), 2)
}

@(test)
test_store_subs_in_script_member_component_and_shadowing :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script lang="ts">
	import { writable } from 'svelte/store';
	const counter = writable(0);
	const StoreNS = writable({ Panel: null });
	const unsubStore = writable(0);

	function bump() {
		$counter += 1;
	}
	// Parameter named $unsubStore shadows auto-subscription and must NOT reference unsubStore!
	function shadowed($unsubStore: number) {
		return $unsubStore + 1;
	}
	console.log(bump, shadowed);
</script>

<$StoreNS.Panel />
<button onclick={() => $counter++}>inc</button>
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "Stores.svelte")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	sc := &res.model.js.scoping
	inst_scope := res.model.instance_scope

	// `counter` referenced via `$counter += 1` (script) + `$counter++` (template arrow) -> 2 refs, used in template!
	cnt_sym, ok_cnt := js_sem.find_binding_str(sc, inst_scope, "counter")
	testing.expect(t, ok_cnt)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, cnt_sym)), 2)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, cnt_sym), true)

	// `StoreNS` referenced via `<$StoreNS.Panel />` -> 1 ref, used in template!
	ns_sym, ok_ns := js_sem.find_binding_str(sc, inst_scope, "StoreNS")
	testing.expect(t, ok_ns)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, ns_sym)), 1)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, ns_sym), true)

	// `unsubStore` was shadowed by param `$unsubStore` -> MUST remain 0 refs!
	un_sym, ok_un := js_sem.find_binding_str(sc, inst_scope, "unsubStore")
	testing.expect(t, ok_un)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, un_sym)), 0)

	// 3 store subscriptions: script `$counter`, template `<$StoreNS.Panel />`, template `$counter++`.
	testing.expect_value(t, len(res.model.store_subscriptions), 3)
}

@(test)
test_extra_rune_context_edge_cases_and_svelte_js_module :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. `$props()` inside nested function is rejected.
	{
		src := "<script>\nfunction init() { let { a } = $props(); return a; }\ninit();\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE))
	}

	// 2. `$bindable()` inside non-`$props()` destructuring is rejected.
	{
		src := "<script>\nconst src = {};\nlet { a = $bindable(1) } = src;\n</script><p>{a}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE))
	}

	// 3. `$derived()` inside standalone template `{expr}` is rejected.
	{
		src := "<script>let n = $state(1);</script><p>{$derived(n * 2)}</p>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE))
	}

	// 4. `$host()` inside `<script module>` is an Error (not Warning).
	{
		src := "<script module>\nconst h = $host();\nexport { h };\n</script>"
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src)
		testing.expect_value(t, res.has_errors, true)
		d, ok := _find_diag_by_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE)
		testing.expect(t, ok)
		testing.expect_value(t, d.severity, diag.Severity.Error)
	}

	// 5. Standalone `.svelte.js` module with valid runes.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := "export class Store { items = $state.raw([]); count = $derived(this.items.length); }"
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "store.svelte.js", src, source.descriptor_js(.Module))
		testing.expect_value(t, sf_err, nil)

		mres := analyze_svelte_module(&a, &sf, &bag)
		testing.expect_value(t, mres.has_errors, false)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, len(mres.runes), 2)
	}
}

@(test)
test_legacy_export_let_with_snippet_no_false_runes_error :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script>
	export let name = 'world';
	$: greeting = 'Hello ' + name;
</script>

{#snippet row(x)}
	<p>{x}</p>
{/snippet}

{@render row(greeting)}
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "LegacySnippet.svelte")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, res.model.is_runes_mode, false)
}

@(test)
test_store_shadowing_template_locals_module_script_and_scopes :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script module lang="ts">
	import { writable } from 'svelte/store';
	const modStore = writable(1);
	// $store auto-subscriptions are disallowed in <script module> and must NOT be recorded.
	const modVal = $modStore;
	export { modVal };
</script>

<script lang="ts">
	import ListComp from './ListComp.svelte';
	const x = writable(10);
	const y = writable(20);
	const z = writable(30);
	const slotVal = writable(40);
	const realCount = writable(50);
	const loopVar = writable(60);
	const fnStore = writable(70);
	const clsStore = writable(80);
	const items = [1, 2];

	function testScopes() {
		for (let $loopVar = 0; $loopVar < 1; $loopVar++) {
			console.log($loopVar);
		}
		for (const $x of items) {
			console.log($x);
		}
		// After the for-loop exits, $loopVar is no longer shadowed -> real store sub!
		console.log($loopVar);
		function $fnStore() {
			return $fnStore;
		}
		class $clsStore {
			self() { return $clsStore; }
		}
		console.log($fnStore, $clsStore);
	}
	console.log(testScopes);
</script>

{#each items as $x}
	<span>{$x}</span>
{/each}

{let $y = 1}
<p>{$y}</p>

{#snippet f($z, { a = $realCount })}
	<em>{$z} {a}</em>
{/snippet}
{@render f(1, {})}

<ListComp let:$slotVal>
	<b>{$slotVal}</b>
</ListComp>
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "StoreShadow.svelte")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	// ONLY `$loopVar` (after the for-loop) and `$realCount` (snippet destructuring default) should be recorded!
	testing.expect_value(t, len(res.model.store_subscriptions), 2)

	sc := &res.model.js.scoping
	inst := res.model.instance_scope

	// Shadowed stores must have 0 references!
	for unused_store in ([?]string{"x", "y", "z", "slotVal", "fnStore", "clsStore"}) {
		sym, ok := js_sem.find_binding_str(sc, inst, unused_store)
		testing.expectf(t, ok, "expected binding '%s'", unused_store)
		testing.expectf(
			t,
			len(js_sem.scoping_symbol_resolved_references(sc, sym)) == 0,
			"store '%s' was shadowed and must have 0 store subscription refs",
			unused_store,
		)
	}

	// `modStore` in `<script module>` must have 0 refs (module `$modStore` is not a store sub).
	mod_sym, ok_mod := js_sem.find_binding_str(sc, res.model.module_scope, "modStore")
	testing.expect(t, ok_mod)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, mod_sym)), 0)

	// `realCount` (from `{#snippet f($z, { a = $realCount })}`) and `loopVar` (after for-loop) MUST resolve!
	rc_sym, ok_rc := js_sem.find_binding_str(sc, inst, "realCount")
	testing.expect(t, ok_rc)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, rc_sym)), 1)
	testing.expect_value(t, is_script_symbol_used_in_template(res.model, rc_sym), true)

	lv_sym, ok_lv := js_sem.find_binding_str(sc, inst, "loopVar")
	testing.expect(t, ok_lv)
	testing.expect_value(t, len(js_sem.scoping_symbol_resolved_references(sc, lv_sym)), 1)
}

@(test)
test_destructured_reactive_bindings_and_template_default_runes :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	src := `<script lang="ts">
	let { a, b = 1, nested: { c }, ...rest } = $props();
	let { x, y } = $derived({ x: a, y: b });
	const items = [{ k: 1 }];
	const p = Promise.resolve({ d: 2 });
</script>

{#snippet row(v = $state.snapshot(a))}
	<span>{v} {c} {x} {y} {rest}</span>
{/snippet}

{#each items as { k = $state.eager(a) }}
	<p>{k}</p>
{/each}

{#await p then { d = $effect.tracking() }}
	<em>{d}</em>
{/await}

{@render row()}
`

	res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "DestructuredReactive.svelte")
	testing.expect_value(t, res.oom_hit, false)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, res.model.is_runes_mode, true)

	sc := &res.model.js.scoping
	inst := res.model.instance_scope

	// Every destructured binding from `$props()` and `$derived(...)` must carry `.Reactive_Binding`!
	for name in ([?]string{"a", "b", "c", "rest", "x", "y"}) {
		sym, ok := js_sem.find_binding_str(sc, inst, name)
		testing.expectf(t, ok, "expected binding '%s'", name)
		flags := js_sem.scoping_symbol_flags(sc, sym)
		testing.expectf(t, .Reactive_Binding in flags, "expected '%s' to have .Reactive_Binding flag", name)
	}

	// Template default-initializer runes (`$state.snapshot`, `$state.eager`, `$effect.tracking`) must all be collected!
	buf := make([dynamic]Rune_Call, 0, 4, arena.allocator(&a))
	snaps := find_runes_by_kind(res.model, .State_Snapshot, &buf)
	testing.expect_value(t, len(snaps), 1)
	testing.expect_value(t, snaps[0].in_template, true)

	eagers := find_runes_by_kind(res.model, .State_Eager, &buf)
	testing.expect_value(t, len(eagers), 1)
	testing.expect_value(t, eagers[0].in_template, true)

	tracks := find_runes_by_kind(res.model, .Effect_Tracking, &buf)
	testing.expect_value(t, len(tracks), 1)
	testing.expect_value(t, tracks[0].in_template, true)
}

@(test)
test_rune_placement_allows_ts_non_null_and_type_assertions :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	// 1. Standalone `.svelte.ts` class fields & variables with `$state()!` / `$state.raw()!` / `as` / `satisfies` / parens.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `export class Debounced<T> {
	#current: T = $state()!;
	#raw: T = $state.raw()!;
	#paren: T = ($state()!);
	#asVal = $state() as T;
	#satVal = $state(0) satisfies number;
	computed = $derived(this.#current)!;
	constructor(init: T) {
		this.#current = init;
		this.#raw = init;
		this.#paren = init;
		this.#asVal = init;
	}
}
export function makeLocal<T>(init: T) {
	let v: T = $state()!;
	let r: T = $state.raw()!;
	v = init;
	r = init;
	return { v, r };
}
`
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "debounced.svelte.ts", src, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)

		mres := analyze_svelte_module(&a, &sf, &bag)
		testing.expect_value(t, mres.oom_hit, false)
		testing.expect_value(t, mres.has_errors, false)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, len(mres.runes), 8)
	}

	// 2. Inside `.svelte` component `<script lang="ts">`, `$state()!` on class field & variable passes.
	{
		src := `<script lang="ts">
	class Box<T> {
		#val: T = $state()!;
		constructor(x: T) { this.#val = x; }
		get val(): T { return this.#val; }
	}
	let item: string = $state()!;
	item = "ok";
	const box = new Box(item);
</script>
<p>{box.val}</p>
`
		res, bag, _ := _parse_and_analyze_sfc(t, &a, src, "NonNullRune.svelte")
		testing.expect_value(t, res.oom_hit, false)
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 3. Invalid placement with `!` (e.g. `return $state()!;` or `fn($state()!)`) MUST STILL emit H5150!
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `export function bad<T>(): T {
	return $state()!;
}
`
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "bad_nonnull.svelte.ts", src, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)

		mres := analyze_svelte_module(&a, &sf, &bag)
		testing.expect_value(t, mres.has_errors, true)
		testing.expect(t, _has_diag_code(&bag, DIAG_H_SVELTE_RUNE_INVALID_USAGE), "return $state()! must still fail H5150")
	}
}
