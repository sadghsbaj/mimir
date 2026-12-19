package svelte_check

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import svelte "../../svelte"
import program "mimir_check:program"

@(private = "file")
_has_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_has_any_ts_error :: proc(bag: ^diag.Diag_Bag) -> bool {
	for d in bag.items {
		if d.severity == .Error && !svelte.is_svelte_diag_code(d.code) {
			return true
		}
	}
	return false
}

@(private = "file")
_first_ts_error :: proc(bag: ^diag.Diag_Bag) -> (diag.Diagnostic, bool) {
	for d in bag.items {
		if d.severity == .Error && !svelte.is_svelte_diag_code(d.code) {
			return d, true
		}
	}
	return {}, false
}

@(private = "file")
_diag_slice :: proc(raw: string, s: sp.Span) -> string {
	if !sp.is_valid(s) || int(s.end) > len(raw) || s.start > s.end {
		return ""
	}
	return raw[s.start:s.end]
}

@(test)
test_e2e_valid_svelte5_component_zero_errors :: proc(t: ^testing.T) {
	src := `<script module lang="ts">
	export const VERSION = 5;
</script>

<script lang="ts">
	import type { Snippet } from "svelte";
	import { writable } from "svelte/store";

	interface Props {
		title: string;
		count?: number;
		value?: string;
		header?: Snippet<[text: string]>;
		children?: Snippet;
	}

	let { title, count = 0, value = $bindable(""), header, children }: Props = $props();
	let local = $state(count);
	let doubled = $derived(local * 2);
	let computed = $derived.by(() => doubled + 1);
	const store = writable(10);

	$effect(() => {
		const x: number = computed;
		void x;
	});

	export function reset(): void {
		local = 0;
	}

	function handleClick(e: MouseEvent) {
		void e.clientX;
		local += 1;
	}

	const items = [{ id: 1, label: "one" }, { id: 2, label: "two" }];
	const promise = Promise.resolve("ready");
	let user: { name: string } | null = null;
	let inputEl: HTMLInputElement | undefined = undefined;
</script>

{#snippet badge(label: string)}
	<span class="badge">{label}</span>
{/snippet}

<div class="card">
	<h1>{title} ({VERSION})</h1>
	<p>{local} / {doubled} / {computed} / {$store}</p>
	{#if user !== null}
		<p>{user.name}</p>
	{/if}
	{#each items as item, idx (item.id)}
		{const text = item.label}
		<p>{idx}: {text}</p>
	{/each}
	{#await promise then val}
		<p>{val.toUpperCase()}</p>
	{/await}
	<input bind:this={inputEl} bind:value={value} />
	<button onclick={handleClick}>Inc</button>
	{@render badge("ok")}
	{@render header?.(title)}
	{@render children?.()}
</div>

<style>
	.card { padding: 1rem; }
	.badge { color: green; }
</style>
`
	files := [1]program.Memory_File{
		{path = "/app/App.svelte", content = src},
	}
	roots := [1]string{"/app/App.svelte"}

	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected diag code=%v tag=%s span=%v..%v expected=%q found=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "valid Svelte 5 component must typecheck with 0 errors")
	testing.expect_value(t, len(res.diags.items), 0)
}

@(test)
test_e2e_template_and_script_type_errors_remap_to_exact_svelte_spans :: proc(t: ^testing.T) {
	// 1. Type error in <script> AND type error in template {expr} + CFA narrowing check.
	src := `<script lang="ts">
	const badNum: number = "not_a_number";
	let maybeUser: { name: string } | null = null;
	function takeStr(s: string): void { void s; }
</script>

{#if maybeUser !== null}
	<p>{maybeUser.name}</p>
{/if}
<p>{takeStr(12345)}</p>
<p>{badNum}</p>
`
	files := [1]program.Memory_File{
		{path = "/app/Err.svelte", content = src},
	}
	roots := [1]string{"/app/Err.svelte"}

	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	testing.expect(t, !res.ok && res.has_errors, "invalid script + template assignments must report TS errors")

	saw_script_err := false
	saw_template_err := false
	for d in res.diags.items {
		if d.severity != .Error {
			continue
		}
		path, orig_text, ok := svelte_original_source(res.prog, d.source_id)
		testing.expect(t, ok && path == "/app/Err.svelte")
		snippet := _diag_slice(orig_text, d.span)
		if strings.contains(snippet, "badNum") || strings.contains(snippet, "not_a_number") {
			saw_script_err = true
		}
		if strings.contains(snippet, "12345") || strings.contains(snippet, "takeStr") {
			saw_template_err = true
		}
	}
	testing.expect(t, saw_script_err, "script type error must remap back to original .svelte span")
	testing.expect(t, saw_template_err, "template expression type error must remap back to original .svelte span")
}

@(test)
test_e2e_cross_file_component_props_bindables_exports_and_ts_modules :: proc(t: ^testing.T) {
	utils_ts := `export function formatCount(n: number): string {
	return "#" + String(n);
}
`
	counter_svelte_ts := `export function createCounter(initial: number) {
	let count = $state(initial);
	let doubled = $derived(count * 2);
	return {
		get count() { return count; },
		get doubled() { return doubled; },
		inc() { count += 1; },
	};
}
`
	child_svelte := `<script lang="ts">
	interface Props {
		label: string;
		count: number;
		value?: string;
	}
	let { label, count, value = $bindable("") }: Props = $props();
	export function focusInput(): void {
		void label;
		void count;
		void value;
	}
</script>
<p>{label}: {count} ({value})</p>
`
	// Valid parent usage.
	parent_ok := `<script lang="ts">
	import Child from "./Child.svelte";
	import { formatCount } from "./utils";
	import { createCounter } from "./counter.svelte";

	const ctr = createCounter(1);
	let text = $state("hello");
	let childRef: { focusInput(): void } | undefined = undefined;

	function trigger() {
		childRef?.focusInput();
	}
</script>

<Child label={formatCount(ctr.doubled)} count={ctr.count} bind:value={text} bind:this={childRef} />
<button onclick={trigger}>Focus</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/app/utils.ts", content = utils_ts},
			{path = "/app/counter.svelte.ts", content = counter_svelte_ts},
			{path = "/app/Child.svelte", content = child_svelte},
			{path = "/app/Parent.svelte", content = parent_ok},
		}
		roots := [1]string{"/app/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in valid cross-file app: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "valid cross-file .svelte <-> .ts <-> .svelte.ts app must pass cleanly")
	}

	// Invalid parent: wrong prop type (`count="bad"`) AND non-bindable `bind:label`.
	parent_bad := `<script lang="ts">
	import Child from "./Child.svelte";
	let lbl = $state("hi");
</script>

<Child bind:label={lbl} count="wrong_type" />
`
	{
		files := [?]program.Memory_File{
			{path = "/app/Child.svelte", content = child_svelte},
			{path = "/app/ParentBad.svelte", content = parent_bad},
		}
		roots := [1]string{"/app/ParentBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)

		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "wrong prop type and non-bindable bind: must report TS errors")

		saw_bind_err := false
		saw_prop_err := false
		for d in res.diags.items {
			if d.severity != .Error {
				continue
			}
			_, orig_text, ok := svelte_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			snip := _diag_slice(orig_text, d.span)
			if strings.contains(snip, "bind:label") {
				saw_bind_err = true
			}
			if strings.contains(snip, "count") || strings.contains(snip, "wrong_type") || strings.contains(snip, "Child") {
				saw_prop_err = true
			}
		}
		testing.expect(t, saw_prop_err, "wrong prop type error should map onto Child / count prop")
		testing.expect(t, saw_bind_err, "non-bindable prop error should map directly onto bind:label")
	}
}

@(test)
test_e2e_generic_component_and_snippet_inference :: proc(t: ^testing.T) {
	list_svelte := `<script lang="ts" generics="T extends { id: number }">
	import type { Snippet } from "svelte";
	interface Props {
		items: T[];
		row: Snippet<[item: T]>;
	}
	let { items, row }: Props = $props();
</script>
{#each items as item (item.id)}
	{@render row(item)}
{/each}
`
	use_ok := `<script lang="ts">
	import List from "./List.svelte";
	interface User { id: number; name: string; }
	const users: User[] = [{ id: 1, name: "Ada" }];
</script>
<List items={users}>
	{#snippet row(u)}
		<p>{u.id}: {u.name}</p>
	{/snippet}
</List>
`
	{
		files := [?]program.Memory_File{
			{path = "/g/List.svelte", content = list_svelte},
			{path = "/g/UseOk.svelte", content = use_ok},
		}
		roots := [1]string{"/g/UseOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in generic component ok test: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok, "valid generic Svelte 5 component + snippet must typecheck cleanly")
	}

	use_bad := `<script lang="ts">
	import List from "./List.svelte";
	const badItems = [{ id: "not-a-number" }];
</script>
<List items={badItems}>
	{#snippet row(u)}
		<p>{u.id}</p>
	{/snippet}
</List>
`
	{
		files := [?]program.Memory_File{
			{path = "/g/List.svelte", content = list_svelte},
			{path = "/g/UseBad.svelte", content = use_bad},
		}
		roots := [1]string{"/g/UseBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "violating generic constraint T extends { id: number } must fail typecheck")
	}
}

@(test)
test_e2e_svelte_semantic_runes_and_unused_css_diagnostics_merged :: proc(t: ^testing.T) {
	// 1. Unused scoped CSS selector (H5250) + invalid rune in `.svelte.ts` (H5150) + TS error.
	bad_mod := `export function bad() {
	const p = $props();
	return p;
}
`
	bad_comp := `<script lang="ts">
	import { bad } from "./bad.svelte";
	const n: number = "oops";
	void bad;
	void n;
</script>
<div class="used">hi</div>
<style>
	.used { color: blue; }
	.never-used { color: red; }
</style>
`
	files := [?]program.Memory_File{
		{path = "/s/bad.svelte.ts", content = bad_mod},
		{path = "/s/Comp.svelte", content = bad_comp},
	}
	roots := [1]string{"/s/Comp.svelte"}
	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	testing.expect(t, !res.ok && res.has_errors)
	testing.expect(t, _has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_RUNE_INVALID_USAGE), "component-only $props() in .svelte.ts must report H5150")
	testing.expect(t, _has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR), "unused .never-used CSS rule must report H5250")
	_, has_ts := _first_ts_error(&res.diags)
	testing.expect(t, has_ts, "TS type error must coexist with H5xxx Svelte diagnostics")
}

@(test)
test_e2e_disk_tsconfig_parallel_wave_20_svelte_components :: proc(t: ^testing.T) {
	base := "/tmp/mimir-svelte-check-disk-test"
	_ = os.remove_all(base)
	defer _ = os.remove_all(base)

	src := fmt.tprintf("%s/src", base)
	testing.expect_value(t, os.make_directory_all(src), nil)

	// Shared TS helper + 20 chained Svelte 5 components (>= 16 triggers wave-parallel lowering + FENNEL pool).
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/shared.ts", src), `export interface Item { id: number; name: string; }
export function fmtItem(it: Item): string { return it.name; }
`), nil)

	for i in 0 ..< 20 {
		path := fmt.tprintf("%s/C%02d.svelte", src, i)
		content: string
		if i == 0 {
			content = `<script lang="ts">
	import type { Item } from "./shared";
	import { fmtItem } from "./shared";
	interface Props { item: Item; }
	let { item }: Props = $props();
</script>
<p class="row">{fmtItem(item)}</p>
<style>.row { color: black; }</style>
`
		} else {
			content = fmt.tprintf(`<script lang="ts">
	import type {{ Item }} from "./shared";
	import Prev from "./C%02d.svelte";
	interface Props {{ item: Item; }}
	let {{ item }}: Props = $props();
</script>
<div class="wrap"><Prev {{item}} /></div>
<style>.wrap {{ display: block; }}</style>
`, i - 1)
		}
		testing.expect_value(t, os.write_entire_file(path, content), nil)
	}

	tc_path := fmt.tprintf("%s/tsconfig.json", base)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "moduleResolution": "bundler"
  },
  "include": ["src/**/*"]
}`), nil)

	res := check_svelte_tsconfig(tc_path, default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected disk diag: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "20-component parallel Svelte 5 tsconfig project must pass with 0 errors")
	testing.expect(t, res.stats.files_checked >= 21, "should check all 20 .svelte components + shared.ts")

	// Verify `svelte_file_data` returns parsed AST, semantic model, and span map for C19.svelte.
	meta, has_meta := program.program_file_by_path(res.prog, fmt.tprintf("%s/C19.svelte", src))
	testing.expect(t, has_meta && meta != nil)
	sfd, has_sfd := svelte_file_data(res.prog, meta.file_id)
	testing.expect(t, has_sfd && sfd != nil && sfd.doc != nil && sfd.sem != nil && len(sfd.span_map.entries) > 0)
}

@(test)
test_e2e_node_modules_svelte_ambient_dts_interop :: proc(t: ^testing.T) {
	// Reproduces real `node_modules/svelte` (Svelte 5.61.1) where package.json `exports["."].types`
	// points to an ambient `.d.ts` script (`./types/index.d.ts`) declaring `declare module 'svelte' { ... }`
	// with no top-level `export` statements.
	pkg_json := `{
  "name": "svelte",
  "version": "5.61.1",
  "types": "./types/index.d.ts",
  "exports": {
    ".": { "types": "./types/index.d.ts" },
    "./store": { "types": "./types/index.d.ts" }
  }
}`
	svelte_dts := `/// <reference types="esrap" />
declare const SnippetReturn: unique symbol;
declare module 'svelte' {
	export interface Snippet<Parameters extends unknown[] = []> {
		(
			this: void,
			...args: number extends Parameters['length'] ? never : Parameters
		): {
			'{@render ...} must be called with a Snippet': "import type { Snippet } from 'svelte'";
		} & typeof SnippetReturn;
	}
	export type ComponentProps<Comp> = Comp;
}
declare module 'svelte/compiler' {
	import type { MagicString } from 'magic-string';
	export function compile(src: string): MagicString;
}
declare module 'svelte/store' {
	export type Subscriber<T> = (value: T) => void;
	export interface Writable<T> {
		subscribe(run: Subscriber<T>): () => void;
		set(value: T): void;
	}
	export function writable<T>(value: T): Writable<T>;
}
`
	list_svelte := `<script lang="ts" generics="T extends { id: number }">
	import type { Snippet } from "svelte";
	interface Props {
		items: T[];
		row: Snippet<[item: T]>;
	}
	let { items, row }: Props = $props();
</script>
{#each items as item (item.id)}
	{@render row(item)}
{/each}
`
	app_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	import { writable } from "svelte/store";
	import List from "./List.svelte";

	interface Props {
		footer?: Snippet<[count: number]>;
	}
	let { footer }: Props = $props();
	const count = writable(3);
	const items = [{ id: 1, name: "Ada" }];
</script>
<List {items}>
	{#snippet row(it)}
		<p>{it.id}: {it.name}</p>
	{/snippet}
</List>
{@render footer?.($count)}
`
	files := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_dts},
		{path = "/ws/src/List.svelte", content = list_svelte},
		{path = "/ws/src/App.svelte", content = app_svelte},
	}
	roots := [1]string{"/ws/src/App.svelte"}

	opts := default_svelte_check_options()
	opts.load.options.skip_lib_check = true
	res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
	defer svelte_check_result_destroy(&res)

	if !res.ok {
		for d in res.diags.items {
			testing.expect(t, false, fmt.tprintf("unexpected diag with node_modules/svelte: code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res.ok && !res.has_errors, "real node_modules/svelte ambient .d.ts script interop must pass with 0 errors")
}
