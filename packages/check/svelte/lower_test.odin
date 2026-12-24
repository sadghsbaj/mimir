#+vet explicit-allocators
package svelte_check

import "base:runtime"
import "core:log"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import svelte "../../svelte"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_verify_ts_parses_clean :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	ts_text: string,
	path: string,
	is_dts := false,
) {
	desc := source.descriptor_ts(.Module)
	if is_dts {
		dts_desc, dts_ok := source.descriptor_from_path(path)
		testing.expect(t, dts_ok, "expected valid .d.ts descriptor")
		desc = dts_desc
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, ts_text, desc)
	testing.expect_value(t, sf_err, nil)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, allocator = arena.allocator(a))
	testing.expect_value(t, bag_err, nil)
	res := js_parser.parse(a, &sf, &bag)

	if res.has_errors || res.has_fatal_error || len(bag.items) > 0 {
		log.errorf("TS parse failed for %s (%d diagnostics):\n--- TS ---\n%s\n--- END ---", path, len(bag.items), ts_text)
		for d in bag.items {
			log.errorf("  [%d..%d] %s: %s (expected=%q, found=%q)", d.span.start, d.span.end, d.tag, d.hint, d.expected, d.found)
		}
	}
	testing.expect(t, !res.has_errors, "generated TS must parse with 0 errors")
	testing.expect(t, !res.has_fatal_error, "generated TS must have no fatal parse error")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.program != nil, "parsed program must be non-nil")
}

@(private = "file")
_verify_span_map_invariants :: proc(t: ^testing.T, sm: ^Span_Map, ts_len: u32, orig_len: u32) {
	prev_end := u32(0)
	for entry in sm.entries {
		testing.expect(t, entry.gen_start < entry.gen_end, "Span_Map_Entry must be non-empty")
		testing.expect(t, entry.gen_start >= prev_end, "Span_Map_Entry list must be sorted & non-overlapping")
		testing.expect(t, entry.gen_end <= ts_len, "Span_Map_Entry gen_end within ts_text")
		testing.expect(t, entry.orig_start <= entry.orig_end, "Span_Map_Entry orig_start <= orig_end")
		testing.expect(t, entry.orig_end <= orig_len, "Span_Map_Entry orig_end within raw_text")
		prev_end = entry.gen_end
	}

	prev_ig_end := u32(0)
	for ig in sm.ignore_ranges {
		testing.expect(t, ig.gen_start < ig.gen_end, "Ignore_Range must be non-empty")
		testing.expect(t, ig.gen_start >= prev_ig_end, "Ignore_Range list must be sorted & non-overlapping")
		testing.expect(t, ig.gen_end <= ts_len, "Ignore_Range gen_end within ts_text")
		prev_ig_end = ig.gen_end
	}
}

@(private = "file")
_lower_and_verify :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	svelte_src: string,
	name: string,
	run_semantic := false,
) -> Lower_Result {
	sf := source.Source_File{
		text = svelte_src,
		path = name,
		desc = source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Svelte,
			extension   = .Svelte,
			features    = {.Embedded_Script, .Svelte_Runes},
		},
		id   = sp.SOURCE_ID_FIRST,
	}

	sbag: diag.Diag_Bag
	sbag_err := diag.bag_init(&sbag, allocator = arena.allocator(a))
	testing.expect_value(t, sbag_err, nil)
	pres := svelte.parse(a, &sf, &sbag)
	if pres.has_errors || len(sbag.items) > 0 {
		log.errorf("Svelte parse failed for %s (%d diags)", name, len(sbag.items))
		for d in sbag.items {
			log.errorf("  [%d..%d] %s: %s", d.span.start, d.span.end, d.tag, d.hint)
		}
	}
	testing.expect(t, !pres.has_errors, "Svelte input must parse cleanly")
	testing.expect(t, pres.doc != nil, "parsed Svelte doc must be non-nil")

	sem: ^svelte.Semantic_Model
	if run_semantic {
		sem_res := svelte.analyze(a, pres.doc, &sf, &sbag)
		testing.expect(t, !sem_res.oom_hit, "Svelte semantic analysis must not OOM")
		sem = sem_res.model
	}

	low := lower_svelte_to_ts(a, pres.doc, svelte_src, sem, context.allocator)
	testing.expect(t, !low.oom_hit, "lowering must not OOM")
	_verify_span_map_invariants(t, &low.span_map, u32(len(low.ts_text)), u32(len(svelte_src)))
	_verify_ts_parses_clean(t, a, low.ts_text, name)
	return low
}

@(private = "file")
_expect_roundtrip :: proc(
	t: ^testing.T,
	low: ^Lower_Result,
	orig_src: string,
	gen_needle: string,
	expected_orig: string,
) {
	idx := strings.index(low.ts_text, gen_needle)
	testing.expect(t, idx >= 0, "expected generated substring to exist in ts_text")
	if idx < 0 {
		log.errorf("needle %q not found in:\n%s", gen_needle, low.ts_text)
		return
	}
	gen_span := sp.from_bounds(u32(idx), u32(idx + len(gen_needle)))
	orig_span, ok := span_map_to_original(&low.span_map, gen_span)
	testing.expect(t, ok, "expected span_map_to_original to resolve")
	if !ok {
		return
	}
	got, slice_ok := sp.slice(orig_span, orig_src)
	testing.expect(t, slice_ok, "mapped original span must be in bounds")
	testing.expect_value(t, got, expected_orig)
}

// =============================================================================
// 1. Embedded Svelte 5 Prelude Parse Gate
// =============================================================================

@(test)
test_svelte5_prelude_parses_with_zero_errors :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	_verify_ts_parses_clean(t, &a, SVELTE5_PRELUDE_DTS, SVELTE5_PRELUDE_PATH, is_dts = true)
	testing.expect(t, strings.contains(SVELTE5_PRELUDE_DTS, "declare function $state"), "prelude declares $state")
	testing.expect(t, strings.contains(SVELTE5_PRELUDE_DTS, "declare module \"svelte\""), "prelude declares svelte module")
	testing.expect(t, strings.contains(SVELTE5_PRELUDE_DTS, "declare module \"svelte/attachments\""), "prelude declares svelte/attachments")
}

// =============================================================================
// 2. Span_Map & Ignore_Range O(log N) Lookup Unit Tests
// =============================================================================

@(test)
test_span_map_binary_search_and_ignore_ranges :: proc(t: ^testing.T) {
	entries := [3]Span_Map_Entry{
		{gen_start = 10, gen_end = 25, orig_start = 100, orig_end = 115}, // 1:1 verbatim (len 15)
		{gen_start = 30, gen_end = 35, orig_start = 200, orig_end = 220}, // non-1:1 anchor (5 -> 20)
		{gen_start = 50, gen_end = 60, orig_start = 300, orig_end = 310}, // 1:1 verbatim (len 10)
	}
	ignores := [2]Ignore_Range{
		{gen_start = 36, gen_end = 48},
		{gen_start = 70, gen_end = 90},
	}
	sm := Span_Map{
		entries       = entries[:],
		ignore_ranges = ignores[:],
	}

	// Exact 1:1 sub-span mapping.
	orig, ok := span_map_to_original(&sm, sp.from_bounds(12, 18))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(102, 108))

	// 1:1 sub-span spilling past entry end clamps safely to orig_end.
	orig, ok = span_map_to_original(&sm, sp.from_bounds(20, 29))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(110, 115))

	// Non-1:1 anchor returns the full original anchor span.
	orig, ok = span_map_to_original(&sm, sp.from_bounds(31, 34))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(200, 220))

	// Last entry 1:1 match.
	orig, ok = span_map_to_original(&sm, sp.from_bounds(50, 60))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(300, 310))

	// Overlap fallback: starts in synthetic glue, overlaps into entry 1.
	orig, ok = span_map_to_original(&sm, sp.from_bounds(28, 33))
	testing.expect(t, ok)
	testing.expect_value(t, orig, sp.from_bounds(200, 220))

	// Pure synthetic glue -> unmapped.
	orig, ok = span_map_to_original(&sm, sp.from_bounds(0, 5))
	testing.expect(t, !ok)
	testing.expect_value(t, orig, sp.SPAN_EMPTY)

	orig, ok = span_map_to_original(&sm, sp.from_bounds(25, 30))
	testing.expect(t, !ok)
	testing.expect_value(t, orig, sp.SPAN_EMPTY)

	orig, ok = span_map_to_original(&sm, sp.from_bounds(60, 65))
	testing.expect(t, !ok)
	testing.expect_value(t, orig, sp.SPAN_EMPTY)

	// Ignore ranges.
	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(35, 36)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(36, 48)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(40, 44)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(40, 40)))
	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(48, 48)))
	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(44, 50)))
	testing.expect(t, span_map_is_ignored(&sm, sp.from_bounds(75, 85)))
	testing.expect(t, !span_map_is_ignored(&sm, sp.from_bounds(90, 95)))
}

// =============================================================================
// 3. Lowering Tests for All Svelte 5 Constructs
// =============================================================================

@(test)
test_lower_module_script_props_bindable_and_exports :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script module lang="ts">
export const VERSION = "5.0";
export type Mode = "a" | "b";
</script>

<script lang="ts">
import { tick } from "svelte";

interface Props {
	label: string;
	value?: number;
	open?: boolean;
}

let { label, value = $bindable(0), open = $bindable(false) }: Props = $props();
let count = $state(0);

export function focus(): void {
	void tick();
	count += 1;
}
</script>

<p>{label}: {value} ({count})</p>`

	low := _lower_and_verify(t, &a, src, "Input.svelte")
	testing.expect(t, low.is_ts, "detected TS")
	testing.expect(t, low.is_runes_mode, "detected runes mode")
	testing.expect(t, !low.has_generics, "not generic")
	testing.expect(t, strings.contains(low.ts_text, "export const VERSION = \"5.0\";"), "module script exported at top level")
	testing.expect(t, strings.contains(low.ts_text, "import { tick } from \"svelte\";"), "imports hoisted to top level")
	testing.expect(t, strings.contains(low.ts_text, "props: {} as Props"), "explicit Props type wired")
	testing.expect(t, strings.contains(low.ts_text, "exports: {focus: focus}"), "exported function wired")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_bindings(\"value\", \"open\")"), "bindable props wired")
	testing.expect(t, strings.contains(low.ts_text, "export default __mimir_component;"), "default component export")

	_expect_roundtrip(t, &low, src, "export const VERSION = \"5.0\";", "export const VERSION = \"5.0\";")
	_expect_roundtrip(t, &low, src, "function focus(): void", "function focus(): void")
	_expect_roundtrip(t, &low, src, "count += 1;", "count += 1;")
}

@(test)
test_lower_generic_component :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts" generics="T extends { id: number }, U = string">
interface Props {
	items: T[];
	meta?: U;
	onselect?: (item: T) => void;
}
let { items, meta, onselect }: Props = $props();
</script>

{#each items as item (item.id)}
	<button onclick={() => onselect?.(item)}>{item.id} {meta}</button>
{/each}`

	low := _lower_and_verify(t, &a, src, "Table.svelte")
	testing.expect(t, low.is_ts)
	testing.expect(t, low.has_generics, "generic component flag set")
	testing.expect(t, strings.contains(low.ts_text, "function __mimir_render<T extends { id: number }, U = string>()"), "generic render fn")
	testing.expect(t, strings.contains(low.ts_text, "interface __MimirGenericProps<T extends { id: number }, U = string>"), "generic props interface hoisted")
	testing.expect(t, strings.contains(low.ts_text, "__MimirGenericProps<T, U>"), "generic component export preserves type params")
	testing.expect(t, strings.contains(low.ts_text, "__checkBinding?: (name: never) => void"), "generic bindings check emitted")

	_expect_roundtrip(t, &low, src, "T extends { id: number }, U = string", "T extends { id: number }, U = string")
	_expect_roundtrip(t, &low, src, "onselect?.(item)", "onselect?.(item)")
}

@(test)
test_lower_if_and_each_blocks :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
interface Item { id: number; name: string; }
let items: Item[] = $state([]);
let mode: number = $state(0);
</script>

{#if mode === 1}
	<span>one</span>
{:else if mode === 2}
	<span>two</span>
{:else}
	<span>other</span>
{/if}

{#each items as item: Item, i (item.id)}
	<div>{i}: {item.name}</div>
{:else}
	<p>empty</p>
{/each}

{#each { length: 3 }}
	<hr />
{/each}`

	low := _lower_and_verify(t, &a, src, "ControlFlow.svelte")
	testing.expect(t, strings.contains(low.ts_text, "} else if (mode === 2) {"), "else-if chain emitted")
	testing.expect(t, strings.contains(low.ts_text, "const item: Item = __mimir_it"), "typed each binding separated from for-of header")
	testing.expect(t, strings.contains(low.ts_text, "const i: number = 0;"), "each index typed as number")
	testing.expect(t, strings.contains(low.ts_text, "void (item.id);"), "each key expression checked")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_ensure_array({ length: 3 })"), "count-only each block lowered")

	_expect_roundtrip(t, &low, src, "mode === 2", "mode === 2")
	_expect_roundtrip(t, &low, src, "item: Item", "item: Item")
	_expect_roundtrip(t, &low, src, "item.name", "item.name")
}

@(test)
test_lower_await_blocks :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
declare function loadUser(): Promise<{ name: string }>;
let p = loadUser();
</script>

{#await p}
	<p>loading</p>
{:then user}
	<p>{user.name}</p>
{:catch err}
	<p>{String(err)}</p>
{/await}

{#await loadUser() then data}
	<span>{data.name}</span>
{/await}

{#await p catch failure}
	<span>{String(failure)}</span>
{/await}`

	low := _lower_and_verify(t, &a, src, "AwaitDemo.svelte")
	testing.expect(t, strings.contains(low.ts_text, "const __mimir_tpl = async () => {"), "await wraps template in async arrow")
	testing.expect(t, strings.contains(low.ts_text, "await (p)"), "await expression lowered")
	testing.expect(t, strings.contains(low.ts_text, "const user = __mimir_aw"), "then binding lowered")
	testing.expect(t, strings.contains(low.ts_text, "const err = __mimir_err"), "catch binding lowered")
	testing.expect(t, strings.contains(low.ts_text, "as unknown;"), "catch error typed as unknown")

	_expect_roundtrip(t, &low, src, "user.name", "user.name")
	_expect_roundtrip(t, &low, src, "data.name", "data.name")
}

@(test)
test_lower_snippets_and_render_tags :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
import type { Snippet } from "svelte";
declare const Table: any;
let optionalHeader: Snippet<[string]> | undefined = $state(undefined);
</script>

{@render row("early")}
{@render optionalHeader?.("hi")}

{#snippet row(item: string)}
	<li>{item.toUpperCase()}</li>
{/snippet}

{#snippet genericBadge<T extends string>(val: T)}
	<span>{val}</span>
{/snippet}

<Table>
	{#snippet cell(text: string)}
		<td>{text}</td>
	{/snippet}
	<p>fallback body</p>
</Table>`

	low := _lower_and_verify(t, &a, src, "Snippets.svelte")
	// Verify top-level snippet `row` is hoisted BEFORE `{@render row("early")}`!
	row_decl_pos := strings.index(low.ts_text, "const row = (item: string): __MimirSvelteSnippetReturn =>")
	render_pos := strings.index(low.ts_text, "__mimir_svelte_ensure_snippet(row(\"early\"))")
	testing.expect(t, row_decl_pos >= 0 && render_pos >= 0 && row_decl_pos < render_pos, "top-level snippet must be hoisted before render call")
	testing.expect(t, strings.contains(low.ts_text, "const genericBadge = <T extends string>(val: T): __MimirSvelteSnippetReturn =>"), "generic snippet lowered")
	testing.expect(t, strings.contains(low.ts_text, "cell: (text: string) =>"), "component snippet child lowered as prop")
	testing.expect(t, strings.contains(low.ts_text, "children: () => __mimir_svelte_any()"), "implicit children prop added for non-snippet body")

	_expect_roundtrip(t, &low, src, "item.toUpperCase()", "item.toUpperCase()")
	_expect_roundtrip(t, &low, src, "optionalHeader?.(\"hi\")", "optionalHeader?.(\"hi\")")
}

@(test)
test_lower_special_tags_and_declarations :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
let items = [1, 2, 3];
let htmlStr = "<b>hi</b>";
function myAttach(el: Element) {
	void el;
}
</script>

{#each items as n}
	{@const doubled = n * 2}
	{const tripled = n * 3}
	{let acc = doubled + tripled}
	{@html htmlStr}
	{@debug doubled, acc}
	<div {@attach myAttach}>{acc}</div>
{/each}`

	low := _lower_and_verify(t, &a, src, "Tags.svelte")
	testing.expect(t, strings.contains(low.ts_text, "const doubled = n * 2;"), "{@const} lowered")
	testing.expect(t, strings.contains(low.ts_text, "const tripled = n * 3;"), "{const} lowered")
	testing.expect(t, strings.contains(low.ts_text, "let acc = doubled + tripled;"), "{let} lowered")
	testing.expect(t, strings.contains(low.ts_text, "void (htmlStr);"), "{@html} lowered")
	testing.expect(t, strings.contains(low.ts_text, "void (doubled, acc);"), "{@debug} lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_attach(__mimir_e"), "{@attach} lowered")

	_expect_roundtrip(t, &low, src, "doubled = n * 2", "doubled = n * 2")
	_expect_roundtrip(t, &low, src, "const tripled = n * 3", "const tripled = n * 3")
	_expect_roundtrip(t, &low, src, "let acc = doubled + tripled", "let acc = doubled + tripled")
}

@(test)
test_lower_components_props_spread_bindings :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
declare const MyComp: any;
let shorthand = 42;
let spread = { extra: true };
let x = $state("hello");
let ref: any = $state(undefined);
let getVal = () => 1;
let setVal = (v: number) => { void v; };
</script>

<MyComp
	a={1}
	b="hi"
	c="prefix {shorthand}"
	flag
	{shorthand}
	{...spread}
	bind:val={x}
	bind:pair={getVal, setVal}
	bind:this={ref}
>
	child {x}
</MyComp>`

	low := _lower_and_verify(t, &a, src, "CompUsage.svelte")
	testing.expect(t, strings.contains(low.ts_text, "MyComp(__mimir_svelte_internals, {"), "component call lowered")
	testing.expect(t, strings.contains(low.ts_text, "a: 1"), "expr attr lowered")
	testing.expect(t, strings.contains(low.ts_text, "b: \"hi\""), "static string attr lowered")
	testing.expect(t, strings.contains(low.ts_text, "c: `prefix ${shorthand}`"), "interpolated attr lowered")
	testing.expect(t, strings.contains(low.ts_text, "flag: true"), "boolean attr lowered")
	testing.expect(t, strings.contains(low.ts_text, "...spread"), "spread attr lowered")
	testing.expect(t, strings.contains(low.ts_text, "val: x"), "bind:val prop lowered")
	testing.expect(t, strings.contains(low.ts_text, "pair: __mimir_svelte_get_set(getVal, setVal)"), "get/set bind lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_check_binding(MyComp, \"val\")"), "binding check emitted")
	testing.expect(t, strings.contains(low.ts_text, "() => { ref = __mimir_c0; };"), "bind:this wired in deferred closure to component return exports")

	// Verify CFA widening for `bind:val={x}` is enclosed in an Ignore_Range.
	widen := "() => { x = __mimir_svelte_any(); };"
	widx := strings.index(low.ts_text, widen)
	testing.expect(t, widx >= 0, "bind widening stub emitted")
	if widx >= 0 {
		testing.expect(t, span_map_is_ignored(&low.span_map, sp.from_bounds(u32(widx), u32(widx + len(widen)))), "bind widening must be ignored")
	}

	_expect_roundtrip(t, &low, src, "MyComp", "MyComp")
	_expect_roundtrip(t, &low, src, "getVal", "getVal")
}

@(test)
test_lower_html_elements_directives_and_svelte_special_elements :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
import { fade } from "svelte/transition";
declare const DynComp: any;
let active = $state(true);
let color = $state("red");
let name = $state("world");
let inputEl: HTMLInputElement | undefined = $state(undefined);
let tag = $state("section");
function tooltip(node: HTMLElement, text?: string) {
	void node;
	void text;
}
</script>

<svelte:window onkeydown={(e) => void e.key} />
<svelte:document onvisibilitychange={() => {}} />
<svelte:body class:active />

<input
	type="text"
	aria-label="User name"
	data-testid="name-input"
	class:active
	class:dark={!active}
	style:color
	style:font-size="14px"
	use:tooltip={"tip"}
	transition:fade={{ duration: 100 }}
	bind:value={name}
	bind:this={inputEl}
	onclick={(e) => void e.clientX}
/>

<svelte:element this={tag} class="box">
	<span>inside dynamic tag</span>
</svelte:element>

<svelte:component this={DynComp} title="hello" />

<svelte:boundary onerror={(err) => void err}>
	<p>{name}</p>
	{#snippet failed(error, reset)}
		<button onclick={reset}>{String(error)}</button>
	{/snippet}
	{#snippet pending()}
		<p>loading</p>
	{/snippet}
</svelte:boundary>`

	low := _lower_and_verify(t, &a, src, "Elements.svelte")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_el(\"svelte:window\""), "svelte:window lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_el(\"svelte:document\""), "svelte:document lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_el(\"svelte:body\""), "svelte:body lowered")
	testing.expect(t, strings.contains(low.ts_text, "\"aria-label\": \"User name\""), "hyphenated attr quoted")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_style_val(color);"), "shorthand style: lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_style_val(\"14px\");"), "static style: lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_action_param(__mimir_e"), "use:action lowered")
	testing.expect(t, strings.contains(low.ts_text, "() => { inputEl = __mimir_e"), "bind:this on element lowered in deferred closure")
	testing.expect(t, strings.contains(low.ts_text, "DynComp(__mimir_svelte_internals, {"), "svelte:component lowered")
	testing.expect(t, strings.contains(low.ts_text, "__mimir_svelte_el(\"svelte:boundary\""), "svelte:boundary lowered")
	testing.expect(t, strings.contains(low.ts_text, "failed: (error, reset) =>"), "boundary failed snippet wired")
	testing.expect(t, strings.contains(low.ts_text, "pending: () =>"), "boundary pending snippet wired")

	_expect_roundtrip(t, &low, src, "e.clientX", "e.clientX")
	_expect_roundtrip(t, &low, src, "e.key", "e.key")
}

@(test)
test_lower_store_auto_subscriptions_with_semantic :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
import { writable } from "svelte/store";
const count = writable(0);
let doubled = $derived($count * 2);
</script>

<button onclick={() => ($count += 1)}>{$count} / {doubled}</button>`

	low := _lower_and_verify(t, &a, src, "StoreDemo.svelte", run_semantic = true)
	sub_decl := "let $count = __mimir_svelte_store_get(count);"
	first := strings.index(low.ts_text, sub_decl)
	testing.expect(t, first >= 0, "store auto-subscription emitted")
	if first >= 0 {
		// Verify deduplication: `let $count = ...` appears exactly once.
		second := strings.index(low.ts_text[first + len(sub_decl):], sub_decl)
		testing.expect_value(t, second, -1)
	}
}

@(test)
test_lower_legacy_props_and_untyped_props :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	legacy_src := `<script lang="ts">
export let title: string;
export let count: number = 1;
</script>
<h1>{title} ({count})</h1>`

	legacy := _lower_and_verify(t, &a, legacy_src, "Legacy.svelte")
	testing.expect(t, !legacy.is_runes_mode, "legacy mode detected")
	testing.expect(t, strings.contains(legacy.ts_text, "title: string;"), "required legacy prop typed")
	testing.expect(t, strings.contains(legacy.ts_text, "count?: number;"), "defaulted legacy prop optional")

	untyped_src := `<script>
let { a, b = 1, ...rest } = $props();
</script>
<div {...rest}>{a} {b}</div>`

	untyped := _lower_and_verify(t, &a, untyped_src, "Untyped.svelte")
	testing.expect(t, untyped.is_runes_mode, "runes mode detected for untyped $props")
	testing.expect(t, strings.contains(untyped.ts_text, "{ a: any; b?: any; [key: string]: any; }"), "untyped props synthesized")
}

@(test)
test_lower_key_named_exports_async_expr_and_snippet_await :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	src := `<script lang="ts">
declare function fetchTitle(): Promise<string>;
let id = $state(1);
function helper() { return id; }
const internal = 42;
export { helper, internal as publicVal };
export const API = "v1";
</script>

{#key id}
	<h1>{await fetchTitle()}</h1>
{/key}

{#snippet asyncRow(p: Promise<number>)}
	{#await p then val}
		<span>{val}</span>
	{/await}
{/snippet}

{@render asyncRow(Promise.resolve(id))}`

	low := _lower_and_verify(t, &a, src, "AsyncAndKey.svelte")
	testing.expect(t, strings.contains(low.ts_text, "const __mimir_tpl = async () => {"), "template await expr triggers async wrapper")
	testing.expect(t, strings.contains(low.ts_text, "void (id);"), "{#key} expression lowered")
	testing.expect(t, strings.contains(low.ts_text, "const __mimir_stpl"), "async inside snippet uses internal async wrapper")
	testing.expect(t, strings.contains(low.ts_text, "helper: helper"), "named export specifier preserved")
	testing.expect(t, strings.contains(low.ts_text, "publicVal: internal"), "aliased named export preserved")
	testing.expect(t, strings.contains(low.ts_text, "API: API"), "export const preserved")

	_expect_roundtrip(t, &low, src, "await fetchTitle()", "await fetchTitle()")
}

@(test)
test_lower_zero_implicit_context_allocator_and_edge_cases :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	// Nil arena -> oom_hit without panic.
	nil_a := lower_svelte_to_ts(nil, nil, "", nil, context.allocator)
	testing.expect(t, nil_a.oom_hit)

	// Nil doc -> clean empty result.
	nil_d := lower_svelte_to_ts(&a, nil, "", nil, context.allocator)
	testing.expect(t, !nil_d.oom_hit)
	testing.expect_value(t, nil_d.ts_text, "")

	// Empty component parses and lowers cleanly.
	empty := _lower_and_verify(t, &a, "", "Empty.svelte")
	testing.expect(t, strings.contains(empty.ts_text, "export default __mimir_component;"))

	// Prove zero implicit context.allocator usage when explicit scratch_alloc is passed.
	src := `<script lang="ts">
let count = $state(0);
</script>
<button onclick={() => (count += 1)}>{count}</button>`

	sf := source.Source_File{
		text = src,
		path = "StrictAlloc.svelte",
		desc = source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Svelte,
			extension   = .Svelte,
			features    = {.Embedded_Script, .Svelte_Runes},
		},
		id = sp.SOURCE_ID_FIRST,
	}
	pres := svelte.parse(&a, &sf)
	testing.expect(t, !pres.has_errors && pres.doc != nil)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	low := lower_svelte_to_ts(&a, pres.doc, src, nil, arena.allocator(&a))
	testing.expect(t, !low.oom_hit)
	testing.expect(t, len(low.ts_text) > 0)
}

@(test)
test_lower_generic_bindable_exported_props_helpers_and_svelte_self :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a)
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	// 1. Generic component with `export interface Props`, local helper types (both self-contained and T-dependent),
	//    and multiple `$bindable()` props.
	src_gen := `<script lang="ts" generics="T extends { id: string }">
	export type SortDir = "asc" | "desc";
	interface Column<U> { key: keyof U; label: string; }
	type SelectHandler = (item: T) => void;
	export interface Props {
		items: T[];
		columns?: Column<T>[];
		dir?: SortDir;
		onSelect?: SelectHandler;
		selectedId?: string;
		open?: boolean;
	}
	let { items, columns, dir, onSelect, selectedId = $bindable(""), open = $bindable(false) }: Props = $props();
</script>
{#each items as item}
	<button onclick={() => onSelect?.(item)}>{item.id} {selectedId} {dir} {open} {columns?.length}</button>
{/each}`

	low_gen := _lower_and_verify(t, &a, src_gen, "GenericGrid.svelte")
	testing.expect(t, low_gen.has_generics)
	testing.expect(t, strings.contains(low_gen.ts_text, "interface __MimirGenericProps<T extends { id: string }>"), "export interface Props hoisted")
	testing.expect(t, strings.contains(low_gen.ts_text, "type SortDir = \"asc\" | \"desc\";"), "local helper type alias hoisted")
	testing.expect(t, strings.contains(low_gen.ts_text, "interface Column<U>"), "local generic helper interface hoisted")
	testing.expect(t, strings.contains(low_gen.ts_text, "type __MimirGenericHelper0<T extends { id: string }> = (item: T) => void;"), "T-dependent helper parameterized")
	testing.expect(t, strings.contains(low_gen.ts_text, "__checkBinding?: (name: \"selectedId\" | \"open\") => void"), "generic __checkBinding emits direct bindable union")
	_expect_roundtrip(t, &low_gen, src_gen, "onSelect?.(item)", "onSelect?.(item)")

	// 2. `<svelte:self>` lowers attributes, shorthands, spreads, and directives.
	src_self := `<script lang="ts">
	export let count: number;
	let label = "next";
	let extra = { depth: 1 };
	let val = "";
	function onDone() {}
</script>
{#if count > 0}
	<svelte:self count={count - 1} {label} {...extra} on:done={onDone} bind:value={val} />
{/if}`

	low_self := _lower_and_verify(t, &a, src_self, "Tree.svelte")
	testing.expect(t, strings.contains(low_self.ts_text, "void (count - 1);"), "<svelte:self> attr expr lowered")
	testing.expect(t, strings.contains(low_self.ts_text, "void (label);"), "<svelte:self> shorthand attr lowered")
	testing.expect(t, strings.contains(low_self.ts_text, "void (extra);"), "<svelte:self> spread attr lowered")
	testing.expect(t, strings.contains(low_self.ts_text, "void (onDone);"), "<svelte:self> on: directive lowered")
	testing.expect(t, strings.contains(low_self.ts_text, "void (val);"), "<svelte:self> bind: directive lowered")
	_expect_roundtrip(t, &low_self, src_self, "count - 1", "count - 1")
}
