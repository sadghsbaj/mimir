package svelte_check

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import svelte "../../svelte"
import checker "mimir_check:checker"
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

// =============================================================================
// P0-8: NUL + Digit String Literal Escaping (`\u0000` vs Strict Octal `\01`)
// =============================================================================

@(test)
test_svelte_p0_nul_plus_digit_string_escaping :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	src := "<script lang=\"ts\">\nconst ok = true;\nvoid ok;\n</script>\n" +
		"<div title=\"a\x001b\x000c\x007\">ok</div>\n"

	// Lower directly and verify `\u0000` is emitted instead of strict-mode octal `\01`.
	sf := source.Source_File{
		id   = sp.SOURCE_ID_FIRST,
		path = "/app/Nul.svelte",
		text = src,
		desc = source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			extension   = .Svelte,
			host        = .Svelte,
			features    = {.TypeScript, .Svelte_Runes},
		},
	}
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), nil)
	pres := svelte.parse(&a, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
	testing.expect(t, pres.doc != nil && !pres.oom_hit && !pres.has_errors)
	sres := svelte.analyze(&a, pres.doc, &sf, &bag, svelte.SVELTE_SEMANTIC_OPTIONS_DEFAULT)
	testing.expect(t, !sres.oom_hit)
	low := lower_svelte_to_ts(&a, pres.doc, src, sres.model, context.allocator)
	testing.expect(t, !low.oom_hit)
	testing.expect(t, strings.contains(low.ts_text, "\\u00001"), "expected \\u0000 escape before digit 1")
	testing.expect(t, strings.contains(low.ts_text, "\\u00000"), "expected \\u0000 escape before digit 0")
	testing.expect(t, !strings.contains(low.ts_text, "\\01"), "must not emit invalid strict-mode octal \\01")

	// Full E2E check must succeed with zero errors.
	files := [1]program.Memory_File{
		{path = "/app/Nul.svelte", content = src},
	}
	roots := [1]string{"/app/Nul.svelte"}
	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)
	testing.expect(t, res.ok && !res.has_errors, "NUL+digit attribute in Svelte must typecheck with 0 errors")
	testing.expect_value(t, len(res.diags.items), 0)
}

// =============================================================================
// Hygiene: `svelte_preprocess_hook`, `svelte_remap_diag` & Non-Clobbering Hooks
// =============================================================================

@(test)
test_svelte_preprocess_hook_remap_and_preserve_caller_hooks :: proc(t: ^testing.T) {
	// 1. Verify caller-supplied `cfg.preprocessors` are preserved (not clobbered!) by `check_svelte_memory`.
	Spy :: struct {
		called: int,
	}
	spy := Spy{}
	spy_proc :: proc(
		user_data: rawptr,
		path: string,
		raw_text: string,
		source_id: sp.Source_Id,
		worker_arena: ^arena.Arena,
		diags: ^diag.Diag_Bag,
	) -> program.Preprocess_File_Result {
		_ = raw_text
		_ = source_id
		_ = worker_arena
		_ = diags
		s := (^Spy)(user_data)
		if s != nil && strings.has_suffix(path, ".svelte") {
			s.called += 1
		}
		return program.Preprocess_File_Result{handled = false}
	}

	caller_hooks := [1]program.Preprocess_Hook{
		{proc_ = spy_proc, user_data = &spy},
	}

	src := `<script lang="ts">
	const bad: number = "not_a_number";
	void bad;
</script>
<p>hi</p>
`
	files := [1]program.Memory_File{
		{path = "/hook/App.svelte", content = src},
	}
	roots := [1]string{"/hook/App.svelte"}

	opts := default_svelte_check_options()
	opts.load.preprocessors = caller_hooks[:]
	opts.pool.worker_count = 1

	res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
	defer svelte_check_result_destroy(&res)
	testing.expect(t, spy.called >= 1, "caller-supplied preprocessors hook must be preserved and invoked")
	testing.expect(t, !res.ok && res.has_errors, "Svelte hook appended after caller hook must still lower & typecheck")

	// 2. Verify standalone `svelte_preprocess_hook` + `svelte_remap_diag` API symmetry.
	ctx := Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = true,
		scratch_alloc      = {}, // Zero allocator must fall back cleanly to worker_arena!
	}
	exts := [1]string{".svelte"}
	amb := [1]program.Memory_File{{path = SVELTE5_PRELUDE_PATH, content = SVELTE5_PRELUDE_DTS}}
	hooks := [1]program.Preprocess_Hook{svelte_preprocess_hook(&ctx)}
	cfg := program.default_load_config()
	cfg.extra_source_extensions = exts[:]
	cfg.extra_ambient_sources = amb[:]
	cfg.preprocessors = hooks[:]

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, context.allocator)
	testing.expect(t, prog != nil)
	defer program.program_destroy(prog)

	raw_diags: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&raw_diags, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	defer diag.bag_destroy(&raw_diags)
	_, _ = checker.check_program_parallel(prog, &raw_diags, checker.DEFAULT_CHECK_POOL_OPTIONS, context.allocator)

	remapped_found := false
	for d in raw_diags.items {
		if remapped, keep := svelte_remap_diag(prog, d); keep && remapped.severity == .Error {
			if _, raw, ok := svelte_original_source(prog, d.source_id); ok {
				snip := _diag_slice(raw, remapped.span)
				if strings.contains(snip, "bad") || strings.contains(snip, "not_a_number") {
					remapped_found = true
				}
			}
		}
	}
	testing.expect(t, remapped_found, "svelte_remap_diag must remap .svelte TS error to original offsets")
}

// =============================================================================
// Multi-Worker (1 vs 4) Bit-for-Bit Determinism
// =============================================================================

@(test)
test_svelte_multi_worker_1_vs_4_determinism :: proc(t: ^testing.T) {
	N_COMPS :: 24
	files, ferr := make([dynamic]program.Memory_File, 0, N_COMPS + 1, context.allocator)
	testing.expect_value(t, ferr, nil)
	defer {
		for f in files {
			delete(f.path, context.allocator)
			delete(f.content, context.allocator)
		}
		delete(files)
	}
	roots, rerr := make([dynamic]string, 0, N_COMPS + 1, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(roots)

	shared_path, _ := strings.clone("/sdet/shared.ts", context.allocator)
	shared_src, _ := strings.clone(`export interface Item { id: number; name: string; }
export function fmtItem(it: Item): string { return it.name; }
`, context.allocator)
	_, _ = append(&files, program.Memory_File{path = shared_path, content = shared_src})
	_, _ = append(&roots, shared_path)

	for i in 0 ..< N_COMPS {
		path := fmt.aprintf("/sdet/S%02d.svelte", i, allocator = context.allocator)
		content: string
		switch i % 4 {
		case 0:
			// Clean Svelte 5 component.
			content = fmt.aprintf(`<script lang="ts">
	import type {{ Item }} from "./shared";
	import {{ fmtItem }} from "./shared";
	interface Props {{ items: Item[]; }}
	let {{ items }}: Props = $props();
</script>
<ul class="list">{{#each items as it (it.id)}}<li class="row">{{fmtItem(it)}}</li>{{/each}}</ul>
<style>.list {{ margin: 0; }} .row {{ color: green; }}</style>
`, allocator = context.allocator)
		case 1:
			// Intentional TS type error.
			content = fmt.aprintf(`<script lang="ts">
	import type {{ Item }} from "./shared";
	interface Props {{ item: Item; }}
	let {{ item }}: Props = $props();
	const wrong: number = item.name;
	void wrong;
</script>
<p>{{item.id}}</p>
`, allocator = context.allocator)
		case 2:
			// Unused scoped CSS warning + Svelte rune placement error ($props inside function).
			content = fmt.aprintf(`<script lang="ts">
	function bad() {{ return $props(); }}
	void bad;
</script>
<div class="used">ok %d</div>
<style>.used {{ color: black; }} .ghost_%d {{ color: red; }}</style>
`, i, i, allocator = context.allocator)
		case 3:
			// Cross-component prop mismatch against S00.svelte.
			content = fmt.aprintf(`<script lang="ts">
	import S00 from "./S00.svelte";
	const n = %d;
</script>
<S00 items={{n}} />
`, i, allocator = context.allocator)
		}
		_, _ = append(&files, program.Memory_File{path = path, content = content})
		_, _ = append(&roots, path)
	}

	opts_1 := default_svelte_check_options()
	opts_1.pool.worker_count = 1
	r1 := check_svelte_memory(files[:], roots[:], opts_1, context.allocator)
	defer svelte_check_result_destroy(&r1)
	testing.expect(t, !r1.ok && len(r1.diags.items) >= 12, "svelte determinism suite must produce multiple diagnostics")

	opts_4 := default_svelte_check_options()
	opts_4.pool.worker_count = 4
	for round in 0 ..< 3 {
		r4 := check_svelte_memory(files[:], roots[:], opts_4, context.allocator)
		defer svelte_check_result_destroy(&r4)

		testing.expectf(t, len(r4.diags.items) == len(r1.diags.items), "round %d: diag count mismatch %d vs %d", round, len(r4.diags.items), len(r1.diags.items))
		testing.expect_value(t, r4.has_errors, r1.has_errors)

		n := min(len(r1.diags.items), len(r4.diags.items))
		for k in 0 ..< n {
			d1 := r1.diags.items[k]
			d4 := r4.diags.items[k]
			p1, _, _ := svelte_original_source(r1.prog, d1.source_id)
			p4, _, _ := svelte_original_source(r4.prog, d4.source_id)
			testing.expectf(t, p1 == p4, "round %d diag[%d]: path mismatch %q vs %q", round, k, p1, p4)
			testing.expectf(t, d1.code == d4.code, "round %d diag[%d]: code mismatch %v vs %v", round, k, d1.code, d4.code)
			testing.expectf(t, d1.severity == d4.severity, "round %d diag[%d]: severity mismatch", round, k)
			testing.expectf(t, d1.span == d4.span, "round %d diag[%d]: span mismatch %v vs %v", round, k, d1.span, d4.span)
			testing.expectf(t, d1.tag == d4.tag, "round %d diag[%d]: tag mismatch %q vs %q", round, k, d1.tag, d4.tag)
			testing.expectf(t, d1.expected == d4.expected, "round %d diag[%d]: expected mismatch", round, k)
			testing.expectf(t, d1.found == d4.found, "round %d diag[%d]: found mismatch", round, k)
		}
	}
}

@(test)
test_e2e_svelte_562_mount_real_world :: proc(t: ^testing.T) {
	pkg_json := `{
  "name": "svelte",
  "version": "5.62.0",
  "types": "./types/index.d.ts",
  "exports": {
    ".": { "types": "./types/index.d.ts" }
  }
}`
	svelte_dts := `declare module 'svelte' {
	export interface ComponentInternals {
		[key: string]: any;
	}
	export interface ComponentConstructorOptions<Props extends Record<string, any> = Record<string, any>> {
		target: Element | Document | ShadowRoot;
		anchor?: Element;
		props?: Props;
		context?: Map<any, any>;
		hydrate?: boolean;
		intro?: boolean;
		$$inline?: boolean;
	}
	export class SvelteComponent<
		Props extends Record<string, any> = Record<string, any>,
		Events extends Record<string, any> = any,
		Slots extends Record<string, any> = any
	> {
		[prop: string]: any;
		constructor(options: ComponentConstructorOptions<Props>);
		$destroy(): void;
		$on<K extends Extract<keyof Events, string>>(
			type: K,
			callback: ((e: Events[K]) => void) | null | undefined
		): () => void;
		$set(props: Partial<Props>): void;
		$$prop_def: Props;
		$$events_def: Events;
		$$slot_def: Slots;
	}
	export type ComponentType<Component extends SvelteComponent = SvelteComponent> = new (
		options: ComponentConstructorOptions<
			Component extends SvelteComponent<infer Props> ? Props : never
		>
	) => Component;
	export interface Component<
		Props extends Record<string, any> = {},
		Exports extends Record<string, any> = {},
		Bindings extends keyof Props | '' = string
	> {
		(this: void, internals: ComponentInternals, props: Props): Exports;
		element?: typeof HTMLElement;
		z_$$bindings?: Bindings;
	}
	export interface MountOptions<
		Props extends Record<string, any> = Record<string, any>,
		Renderer = undefined
	> {
		target: Document | Element | ShadowRoot;
		anchor?: Node;
		props?: Props;
		events?: Record<string, (e: any) => any>;
		context?: Map<any, any>;
		intro?: boolean;
		transformError?: (error: unknown) => unknown;
		renderer?: Renderer;
	}
	export function mount<
		Props extends Record<string, any>,
		Exports extends Record<string, any>,
		Renderer = undefined
	>(
		component: ComponentType<SvelteComponent<Props>> | Component<Props, Exports, any>,
		options: MountOptions<Props, Renderer>
	): Exports;
}
`
	app_svelte := `<script lang="ts">
	let count = $state(0);
</script>
<button onclick={() => (count += 1)}>{count}</button>
`
	main_ts := `import { mount } from "svelte";
import App from "./App.svelte";

const app = mount(App, {
	target: document.getElementById("app")!,
});
export default app;
`
	files := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_dts},
		{path = "/ws/src/App.svelte", content = app_svelte},
		{path = "/ws/src/main.ts", content = main_ts},
	}
	roots := [2]string{"/ws/src/main.ts", "/ws/src/App.svelte"}

	// Test both skip_lib_check = false AND skip_lib_check = true (zero T3136/T3143/T3144 errors)!
	for skip in ([2]bool{false, true}) {
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = skip
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("skip_lib_check=%v diag: file=%s code=%v tag=%s expected=%q found=%q hint=%q", skip, path, d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expectf(t, res.ok && !res.has_errors, "Svelte 5.62 mount(App, target) failed with skip_lib_check=%v", skip)
	}

	// Also verify type-alias MountOptions<Props, Renderer = undefined> (exact Svelte 5.62 .d.ts shape) with skip_lib_check = true.
	svelte_type_alias_dts := strings.concatenate({
		`declare module 'svelte' {
	export interface ComponentInternals { [key: string]: any; }
	export interface ComponentConstructorOptions<Props extends Record<string, any> = Record<string, any>> {
		target: Element | Document | ShadowRoot;
		props?: Props;
	}
	export class SvelteComponent<
		Props extends Record<string, any> = Record<string, any>,
		Events extends Record<string, any> = any,
		Slots extends Record<string, any> = any
	> {
		[prop: string]: any;
		constructor(options: ComponentConstructorOptions<Props>);
		$set(props: Partial<Props>): void;
		$$prop_def: Props;
		$$events_def: Events;
		$$slot_def: Slots;
	}
	export type ComponentType<Component extends SvelteComponent = SvelteComponent> = new (
		options: ComponentConstructorOptions<Component extends SvelteComponent<infer Props> ? Props : never>
	) => Component;
	export interface Component<
		Props extends Record<string, any> = {},
		Exports extends Record<string, any> = {},
		Bindings extends keyof Props | '' = string
	> {
		(this: void, internals: ComponentInternals, props: Props): Exports;
	}
	export type MountOptions<
		Props extends Record<string, any> = Record<string, any>,
		Renderer = undefined
	> = {
		target: Document | Element | ShadowRoot;
		anchor?: Node;
		intro?: boolean;
		renderer?: Renderer;
	} & (Record<string, never> extends Props ? { props?: Props } : { props: Props });
	export function mount<
		Props extends Record<string, any>,
		Exports extends Record<string, any>,
		Renderer = undefined
	>(
		component: ComponentType<SvelteComponent<Props>> | Component<Props, Exports, any>,
		options: MountOptions<Props, Renderer>
	): Exports;
}
`,
	}, context.allocator)
	defer delete(svelte_type_alias_dts, context.allocator)

	files_alias := files
	files_alias[1].content = svelte_type_alias_dts
	opts_alias := default_svelte_check_options()
	opts_alias.load.options.skip_lib_check = true
	res_alias := check_svelte_memory(files_alias[:], roots[:], opts_alias, context.allocator)
	defer svelte_check_result_destroy(&res_alias)
	if !res_alias.ok {
		for d in res_alias.diags.items {
			path, _, _ := svelte_original_source(res_alias.prog, d.source_id)
			testing.expect(t, false, fmt.tprintf("type-alias MountOptions diag: file=%s code=%v tag=%s expected=%q found=%q", path, d.code, d.tag, d.expected, d.found))
		}
	}
	testing.expect(t, res_alias.ok && !res_alias.has_errors, "Svelte 5.62 type-alias MountOptions with skip_lib_check=true must pass cleanly")
}

@(test)
test_e2e_svelte_562_mount_exact_conditional_and_es_module :: proc(t: ^testing.T) {
	pkg_json := `{
  "name": "svelte",
  "version": "5.62.0",
  "types": "./types/index.d.ts",
  "exports": {
    ".": { "types": "./types/index.d.ts" }
  }
}`
	// Exact Svelte 5.62 ES-module `.d.ts` shape (top-level `export` declarations, NOT `declare module 'svelte'`,
	// with exact `MountDOMOptions`, `MountRenderer`, `MountRendererTarget`, `MountRendererAnchor`,
	// `MountOptions<Props, Renderer = undefined>`, and `export function mount`).
	svelte_dts := `export interface ComponentInternals {
	[key: string]: any;
}
export interface ComponentConstructorOptions<Props extends Record<string, any> = Record<string, any>> {
	target: Element | Document | ShadowRoot;
	anchor?: Element;
	props?: Props;
	context?: Map<any, any>;
	hydrate?: boolean;
	intro?: boolean;
	$$inline?: boolean;
}
export class SvelteComponent<
	Props extends Record<string, any> = Record<string, any>,
	Events extends Record<string, any> = any,
	Slots extends Record<string, any> = any
> {
	[prop: string]: any;
	constructor(options: ComponentConstructorOptions<Props>);
	$destroy(): void;
	$on<K extends Extract<keyof Events, string>>(
		type: K,
		callback: ((e: Events[K]) => void) | null | undefined
	): () => void;
	$set(props: Partial<Props>): void;
	$$prop_def: Props;
	$$events_def: Events;
	$$slot_def: Slots;
}
export type ComponentType<Component extends SvelteComponent = SvelteComponent> = new (
	options: ComponentConstructorOptions<
		Component extends SvelteComponent<infer Props> ? Props : never
	>
) => Component;
export interface Component<
	Props extends Record<string, any> = {},
	Exports extends Record<string, any> = {},
	Bindings extends keyof Props | '' = string
> {
	(this: void, internals: ComponentInternals, props: Props): {
		$set?: any;
		$on?: any;
	} & Exports;
	element?: typeof HTMLElement;
	z_$$bindings?: Bindings;
}
export interface MountDOMOptions {
	target: Document | Element | ShadowRoot;
	anchor?: Node;
}
export interface MountRenderer<TNode = any> {
	createElement(type: string): TNode;
}
export type MountRendererTarget<R> = R extends MountRenderer<infer T> ? T : never;
export type MountRendererAnchor<R> = R extends MountRenderer<infer T> ? T : never;
export type MountOptions<
	Props extends Record<string, any> = Record<string, any>,
	Renderer = undefined
> = (Renderer extends undefined
	? MountDOMOptions
	: Renderer extends MountRenderer
		? {
				renderer: Renderer;
				target: MountRendererTarget<Renderer>;
				anchor?: MountRendererAnchor<Renderer>;
			}
		: MountDOMOptions) & {
	events?: Record<string, (e: any) => any>;
	context?: Map<any, any>;
	intro?: boolean;
	transformError?: (error: unknown) => unknown | Promise<unknown>;
} & ({} extends Props ? { props?: Props } : { props: Props });

export function mount<
	Props extends Record<string, any>,
	Exports extends Record<string, any>,
	Renderer = undefined
>(
	component: ComponentType<SvelteComponent<Props>> | Component<Props, Exports, any>,
	options: MountOptions<Props, Renderer>
): Exports;
`
	app_no_props := `<script lang="ts">
	let count = $state(0);
</script>
<button onclick={() => (count += 1)}>{count}</button>
`
	app_opt_props := `<script lang="ts">
	interface Props {
		title?: string;
	}
	let { title = "hi" }: Props = $props();
	export function reset(): void {}
</script>
<h1>{title}</h1>
`
	app_req_props := `<script lang="ts">
	let { title }: { title: string } = $props();
</script>
<h1>{title}</h1>
`
	main_ts := `import { mount } from "svelte";
import App from "./App.svelte";
import OptApp from "./OptApp.svelte";
import ReqApp from "./ReqApp.svelte";

const target = document.getElementById("app");
if (!target) {
	throw new Error("Missing #app mount element");
}

const app = mount(App, { target });
const optApp = mount(OptApp, { target });
const reqApp = mount(ReqApp, { target, props: { title: "hi" } });
export { app, optApp, reqApp };
`
	files := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_dts},
		{path = "/ws/src/App.svelte", content = app_no_props},
		{path = "/ws/src/OptApp.svelte", content = app_opt_props},
		{path = "/ws/src/ReqApp.svelte", content = app_req_props},
		{path = "/ws/src/main.ts", content = main_ts},
	}
	roots := [4]string{"/ws/src/main.ts", "/ws/src/App.svelte", "/ws/src/OptApp.svelte", "/ws/src/ReqApp.svelte"}

	for skip in ([2]bool{false, true}) {
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = skip
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("exact 5.62 skip_lib_check=%v diag: file=%s code=%v tag=%s expected=%q found=%q hint=%q", skip, path, d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expectf(t, res.ok && !res.has_errors, "exact Svelte 5.62 mount failed with skip_lib_check=%v", skip)
	}

	// Also test the exact Svelte 5.62 ambient-module `.d.ts` shape (`declare module 'svelte' { ... }`,
	// which is what `node_modules/svelte/types/index.d.ts` actually ships and merges with `SVELTE5_PRELUDE_DTS`!).
	svelte_ambient_dts := strings.concatenate({"declare module 'svelte' {\n", svelte_dts, "\n}\n"}, context.allocator)
	defer delete(svelte_ambient_dts, context.allocator)

	files_amb := files
	files_amb[1].content = svelte_ambient_dts
	for skip in ([2]bool{false, true}) {
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = skip
		res := check_svelte_memory(files_amb[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)

		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("exact 5.62 ambient skip_lib_check=%v diag: file=%s code=%v tag=%s expected=%q found=%q hint=%q", skip, path, d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expectf(t, res.ok && !res.has_errors, "exact Svelte 5.62 ambient mount failed with skip_lib_check=%v", skip)
	}

	// Negative case: missing required `props` on `ReqApp` MUST fail cleanly!
	// Also test: 2 overloads of `mount` + unshadowed conditional `type MountOptions` + non-runes App (`Record<string, any>`)!
	app_no_runes := `<script lang="ts">
	const label = "hello";
</script>
<p>{label}</p>
`
	svelte_2overloads := strings.concatenate({
		svelte_dts,
		`
export function mount<
	Props extends Record<string, any>,
	Exports extends Record<string, any>,
	Renderer = undefined
>(
	component: Component<Props, Exports, any>,
	options: MountOptions<Props, Renderer>
): Exports;
`,
	}, context.allocator)
	defer delete(svelte_2overloads, context.allocator)

	main_2ov := `import { mount } from "svelte";
import App from "./App.svelte";
import NoRunes from "./NoRunes.svelte";
import OptApp from "./OptApp.svelte";
import ReqApp from "./ReqApp.svelte";

const target = document.getElementById("app");
if (!target) {
	throw new Error("Missing #app mount element");
}

const a1 = mount(App, { target });
const a2 = mount(NoRunes, { target });
const a3 = mount(OptApp, { target });
const a4 = mount(ReqApp, { target, props: { title: "hi" } });
export { a1, a2, a3, a4 };
`
	files_2ov := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_2overloads},
		{path = "/ws/src/App.svelte", content = app_no_props},
		{path = "/ws/src/NoRunes.svelte", content = app_no_runes},
		{path = "/ws/src/OptApp.svelte", content = app_opt_props},
		{path = "/ws/src/ReqApp.svelte", content = app_req_props},
		{path = "/ws/src/main.ts", content = main_2ov},
	}
	roots_2ov := [5]string{"/ws/src/main.ts", "/ws/src/App.svelte", "/ws/src/NoRunes.svelte", "/ws/src/OptApp.svelte", "/ws/src/ReqApp.svelte"}
	opts_2ov := default_svelte_check_options()
	opts_2ov.load.options.skip_lib_check = true
	res_2ov := check_svelte_memory(files_2ov[:], roots_2ov[:], opts_2ov, context.allocator)
	defer svelte_check_result_destroy(&res_2ov)
	if !res_2ov.ok {
		for d in res_2ov.diags.items {
			path, _, _ := svelte_original_source(res_2ov.prog, d.source_id)
			testing.expect(t, false, fmt.tprintf("2-overload conditional MountOptions diag: file=%s code=%v tag=%s expected=%q found=%q hint=%q", path, d.code, d.tag, d.expected, d.found, d.hint))
		}
	}
	testing.expect(t, res_2ov.ok && !res_2ov.has_errors, "2-overload conditional MountOptions must pass")
	main_bad := `import { mount } from "svelte";
import ReqApp from "./ReqApp.svelte";

const target = document.getElementById("app");
if (!target) {
	throw new Error("Missing #app mount element");
}

const bad = mount(ReqApp, { target });
export { bad };
`
	files_bad := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_dts},
		{path = "/ws/src/ReqApp.svelte", content = app_req_props},
		{path = "/ws/src/main.ts", content = main_bad},
	}
	roots_bad := [2]string{"/ws/src/main.ts", "/ws/src/ReqApp.svelte"}
	opts_bad := default_svelte_check_options()
	opts_bad.load.options.skip_lib_check = true
	res_bad := check_svelte_memory(files_bad[:], roots_bad[:], opts_bad, context.allocator)
	defer svelte_check_result_destroy(&res_bad)
	testing.expect(t, res_bad.has_errors, "mount(ReqApp, { target }) missing required props must report a type error")
}

@(test)
test_e2e_svelte_action_and_attach_tag_typed :: proc(t: ^testing.T) {
	ok_src := `<script lang="ts">
	function autofocus(node: HTMLInputElement): void {
		node.focus();
		node.select();
	}
	function genericAction(node: HTMLElement): void {
		node.focus();
	}
	function withParam(node: HTMLInputElement, n: number): void {
		void node.value;
		void n;
	}
</script>
<input class="edit-input" type="text" use:autofocus />
<input use:genericAction />
<input use:withParam={42} />
<input {@attach (node: HTMLInputElement) => { node.select(); }} />
<input {@attach (node) => { node.select(); }} />
`
	files_ok := [1]program.Memory_File{{path = "/ws/src/TaskItem.svelte", content = ok_src}}
	roots_ok := [1]string{"/ws/src/TaskItem.svelte"}
	res_ok := check_svelte_memory(files_ok[:], roots_ok[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res_ok)
	if !res_ok.ok {
		for d in res_ok.diags.items {
			testing.expect(t, false, fmt.tprintf("use:action/@attach ok_src diag: code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
		}
	}
	testing.expect(t, res_ok.ok && !res_ok.has_errors, "tag-typed use:action and {@attach} on <input> must pass with 0 errors")

	bad_action_src := `<script lang="ts">
	function autofocus(node: HTMLInputElement): void {
		node.select();
	}
</script>
<div use:autofocus />
`
	files_bad_act := [1]program.Memory_File{{path = "/ws/src/BadAction.svelte", content = bad_action_src}}
	roots_bad_act := [1]string{"/ws/src/BadAction.svelte"}
	res_bad_act := check_svelte_memory(files_bad_act[:], roots_bad_act[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res_bad_act)
	testing.expect(t, _has_diag_code(&res_bad_act.diags, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "<div use:autofocus /> expecting HTMLInputElement must emit T3132")

	bad_attach_src := `<script lang="ts">
</script>
<div {@attach (node: HTMLInputElement) => { node.select(); }} />
`
	files_bad_att := [1]program.Memory_File{{path = "/ws/src/BadAttach.svelte", content = bad_attach_src}}
	roots_bad_att := [1]string{"/ws/src/BadAttach.svelte"}
	res_bad_att := check_svelte_memory(files_bad_att[:], roots_bad_att[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res_bad_att)
	testing.expect(t, _has_diag_code(&res_bad_att.diags, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "<div {@attach (node: HTMLInputElement) => ...} /> must emit T3132")
}

@(test)
test_e2e_real_lib_dom_event_map_mount_and_action :: proc(t: ^testing.T) {
	// Exact lib.dom.d.ts pattern: Element / HTMLElement / HTMLInputElement override
	// generic `addEventListener<K extends keyof *EventMap>(type: K, listener: (this: *, ev: *EventMap[K]) => any)`.
	dom_override_dts := `
interface ElementEventMap {
	fullscreenchange: Event;
	fullscreenerror: Event;
}
interface GlobalEventHandlersEventMap {
	click: MouseEvent;
	keydown: KeyboardEvent;
}
interface HTMLElementEventMap extends ElementEventMap, GlobalEventHandlersEventMap {}
interface AddEventListenerOptions {
	capture?: boolean;
	once?: boolean;
	passive?: boolean;
}
interface EventListener {
	(evt: Event): void;
}
interface EventListenerObject {
	handleEvent(object: Event): void;
}
type EventListenerOrEventListenerObject = EventListener | EventListenerObject;

interface Element {
	addEventListener<K extends keyof ElementEventMap>(
		type: K,
		listener: (this: Element, ev: ElementEventMap[K]) => any,
		options?: boolean | AddEventListenerOptions,
	): void;
	addEventListener(
		type: string,
		listener: EventListenerOrEventListenerObject,
		options?: boolean | AddEventListenerOptions,
	): void;
}
interface HTMLElement {
	addEventListener<K extends keyof HTMLElementEventMap>(
		type: K,
		listener: (this: HTMLElement, ev: HTMLElementEventMap[K]) => any,
		options?: boolean | AddEventListenerOptions,
	): void;
	addEventListener(
		type: string,
		listener: EventListenerOrEventListenerObject,
		options?: boolean | AddEventListenerOptions,
	): void;
}
interface HTMLInputElement {
	select(): void;
	addEventListener<K extends keyof HTMLElementEventMap>(
		type: K,
		listener: (this: HTMLInputElement, ev: HTMLElementEventMap[K]) => any,
		options?: boolean | AddEventListenerOptions,
	): void;
	addEventListener(
		type: string,
		listener: EventListenerOrEventListenerObject,
		options?: boolean | AddEventListenerOptions,
	): void;
}
`
	pkg_json := `{
  "name": "svelte",
  "version": "5.62.0",
  "types": "./types/index.d.ts",
  "exports": { ".": { "types": "./types/index.d.ts" } }
}`
	svelte_dts := `declare module 'svelte' {
	export interface ComponentInternals { [key: string]: any; }
	export interface ComponentConstructorOptions<Props extends Record<string, any> = Record<string, any>> {
		target: Element | Document | ShadowRoot;
		props?: Props;
	}
	export class SvelteComponent<
		Props extends Record<string, any> = Record<string, any>,
		Events extends Record<string, any> = any,
		Slots extends Record<string, any> = any
	> {
		[prop: string]: any;
		constructor(options: ComponentConstructorOptions<Props>);
		$set(props: Partial<Props>): void;
	}
	export type ComponentType<Component extends SvelteComponent = SvelteComponent> = new (
		options: ComponentConstructorOptions<Component extends SvelteComponent<infer Props> ? Props : never>
	) => Component;
	export interface Component<
		Props extends Record<string, any> = {},
		Exports extends Record<string, any> = {},
		Bindings extends keyof Props | '' = string
	> {
		(this: void, internals: ComponentInternals, props: Props): { $set?: any; $on?: any } & Exports;
		element?: typeof HTMLElement;
		z_$$bindings?: Bindings;
	}
	export interface MountDOMOptions {
		target: Document | Element | ShadowRoot;
		anchor?: Node;
	}
	export interface MountRenderer<TNode = any> {
		createElement(type: string): TNode;
	}
	export type MountRendererTarget<R> = R extends MountRenderer<infer T> ? T : never;
	export type MountRendererAnchor<R> = R extends MountRenderer<infer T> ? T : never;
	export type MountOptions<
		Props extends Record<string, any> = Record<string, any>,
		Renderer = undefined
	> = (Renderer extends undefined
		? MountDOMOptions
		: Renderer extends MountRenderer
			? {
				renderer: Renderer;
				target: MountRendererTarget<Renderer>;
				anchor?: MountRendererAnchor<Renderer>;
			}
			: MountDOMOptions) & {
		events?: Record<string, (e: any) => any>;
		context?: Map<any, any>;
		intro?: boolean;
		transformError?: (error: unknown) => unknown | Promise<unknown>;
	} & ({} extends Props ? { props?: Props } : { props: Props });
	export function mount<
		Props extends Record<string, any>,
		Exports extends Record<string, any>,
		Renderer = undefined
	>(
		component: ComponentType<SvelteComponent<Props>> | Component<Props, Exports, any>,
		options: MountOptions<Props, Renderer>
	): Exports;
}
`
	app_svelte := `<script lang="ts">
	function autofocus(node: HTMLInputElement): void {
		node.focus();
		node.select();
	}
	let count = $state(0);
</script>
<input class="edit-input" type="text" use:autofocus />
<button onclick={() => (count += 1)}>{count}</button>
`
	main_ts := `import { mount } from "svelte";
import App from "./App.svelte";

const target = document.getElementById("app");
if (!target) {
	throw new Error("Missing #app mount element");
}

const app = mount(App, { target });
export default app;
`
	files := [?]program.Memory_File{
		{path = "/ws/node_modules/svelte/package.json", content = pkg_json},
		{path = "/ws/node_modules/svelte/types/index.d.ts", content = svelte_dts},
		{path = "/ws/src/dom.d.ts", content = dom_override_dts},
		{path = "/ws/src/App.svelte", content = app_svelte},
		{path = "/ws/src/main.ts", content = main_ts},
	}
	roots := [3]string{"/ws/src/dom.d.ts", "/ws/src/main.ts", "/ws/src/App.svelte"}
	for skip in ([2]bool{false, true}) {
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = skip
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("real_lib_dom skip_lib_check=%v diag: file=%s code=%v tag=%s expected=%q found=%q", skip, path, d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expectf(t, res.ok && !res.has_errors, "real lib.dom.d.ts EventMap hierarchy with mount() and use:autofocus must pass (skip_lib_check=%v)", skip)
	}
}

@(test)
test_e2e_bug2_clsx_class_reports_unused_css_selector :: proc(t: ^testing.T) {
	src := `<script lang="ts">
	let cond = $state(true);
</script>
<footer class={["footer mt-3", { "opacity-75": cond }]}>
	<span>Footer</span>
</footer>
<style>
	.footer { display: flex; }
	.mt-3 { margin-top: 1rem; }
	.opacity-75 { opacity: 0.75; }
	footer:not(.opacity-75) { opacity: 1; }
	.orphan-unused-selector { color: red; }
</style>
`
	files := [1]program.Memory_File{
		{path = "/app/Footer.svelte", content = src},
	}
	roots := [1]string{"/app/Footer.svelte"}

	res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
	defer svelte_check_result_destroy(&res)

	testing.expect(t, res.ok && !res.has_errors, "component with clsx class and unused CSS warning must have 0 errors")
	testing.expect(t, !_has_any_ts_error(&res.diags), "must not produce TS errors")

	unused_count := 0
	saw_orphan := false
	for d in res.diags.items {
		if d.code == svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR {
			unused_count += 1
			_, orig, ok := svelte_original_source(res.prog, d.source_id)
			testing.expect(t, ok)
			if _diag_slice(orig, d.span) == ".orphan-unused-selector" {
				saw_orphan = true
			}
		}
	}
	testing.expect_value(t, unused_count, 1)
	testing.expect(t, saw_orphan, "H5250 svelte.css_unused_selector must fire specifically on .orphan-unused-selector")
}

@(test)
test_e2e_generic_component_bindable_props :: proc(t: ^testing.T) {
	child_src := `<script lang="ts" generics="T extends { id: string }">
	interface Props {
		items: T[];
		selectedId?: string;
		open?: boolean;
	}
	let { items, selectedId = $bindable(""), open = $bindable(false) }: Props = $props();
</script>
{#each items as item}
	<button onclick={() => { selectedId = item.id; open = true; }}>{item.id}</button>
{/each}
`

	// 1. Valid `bind:selectedId` and `bind:open` on generic component pass with 0 errors.
	parent_ok := `<script lang="ts">
	import GenericChild from "./GenericChild.svelte";
	let id = $state("");
	let isOpen = $state(false);
</script>
<GenericChild items={[{ id: "1" }]} bind:selectedId={id} bind:open={isOpen} />
`
	{
		files := [?]program.Memory_File{
			{path = "/gb/GenericChild.svelte", content = child_src},
			{path = "/gb/Parent.svelte", content = parent_ok},
		}
		roots := [1]string{"/gb/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag on generic bindable ok: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "bind:<bindable> on generic Svelte 5 component must pass")
	}

	// 2. Non-bindable `bind:items` on the SAME generic component MUST still fail.
	parent_bad_bind := `<script lang="ts">
	import GenericChild from "./GenericChild.svelte";
	let list = $state([{ id: "1" }]);
</script>
<GenericChild bind:items={list} />
`
	{
		files := [?]program.Memory_File{
			{path = "/gb/GenericChild.svelte", content = child_src},
			{path = "/gb/ParentBadBind.svelte", content = parent_bad_bind},
		}
		roots := [1]string{"/gb/ParentBadBind.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "bind:nonBindable on generic component must fail")
		saw_bind := false
		for d in res.diags.items {
			if d.severity == .Error && d.code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
				_, orig, ok := svelte_original_source(res.prog, d.source_id)
				if ok && strings.contains(_diag_slice(orig, d.span), "bind:items") {
					saw_bind = true
				}
			}
		}
		testing.expect(t, saw_bind, "bind:items error must point to bind:items")
	}

	// 3. Type mismatch on a valid `$bindable` prop on a generic component MUST fail.
	parent_bad_type := `<script lang="ts">
	import GenericChild from "./GenericChild.svelte";
	let badId = $state(123);
</script>
<GenericChild items={[{ id: "1" }]} bind:selectedId={badId} />
`
	{
		files := [?]program.Memory_File{
			{path = "/gb/GenericChild.svelte", content = child_src},
			{path = "/gb/ParentBadType.svelte", content = parent_bad_type},
		}
		roots := [1]string{"/gb/ParentBadType.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "wrong type on generic bind:selectedId must fail")
	}
}

@(test)
test_e2e_generic_exported_props_helpers_iterable_each_and_self :: proc(t: ^testing.T) {
	// 1. `export interface Props` + local helper interfaces/type aliases (both plain & T-dependent)
	//    + `export type Props = ...` inside generic Svelte components.
	grid_src := `<script lang="ts" generics="T extends { id: string }">
	export type SortDir = "asc" | "desc";
	interface Column<U> { key: keyof U; label: string; }
	type ItemCallback = (item: T) => void;
	export interface Props {
		items: T[];
		columns: Column<T>[];
		dir?: SortDir;
		onSelect?: ItemCallback;
	}
	let { items, columns, dir = "asc", onSelect }: Props = $props();
</script>
<div>{dir} {columns.length}</div>
{#each items as item}
	<button onclick={() => onSelect?.(item)}>{item.id}</button>
{/each}
`
	alias_src := `<script lang="ts" generics="T extends { id: string }">
	interface BaseConfig { title: string; }
	export type Props = BaseConfig & { items: T[] };
	let { title, items }: Props = $props();
</script>
<h1>{title}</h1>
{#each items as item}<span>{item.id}</span>{/each}
`
	parent_ok := `<script lang="ts">
	import Grid from "./Grid.svelte";
	import AliasList from "./AliasList.svelte";
	interface User { id: string; name: string; }
	const users: User[] = [{ id: "1", name: "Ada" }];
	function handleUser(u: User) { void u.name; }
</script>
<Grid items={users} columns={[{ key: "name", label: "Name" }]} dir="desc" onSelect={handleUser} />
<AliasList title="Users" items={users} />
`
	{
		files := [?]program.Memory_File{
			{path = "/gh/Grid.svelte", content = grid_src},
			{path = "/gh/AliasList.svelte", content = alias_src},
			{path = "/gh/Parent.svelte", content = parent_ok},
		}
		roots := [1]string{"/gh/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("unexpected diag in generic exported Props+helpers: file=%s code=%v tag=%s exp=%q found=%q", path, d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "generic export interface/type Props with local helper types must pass")
	}

	// 2. `{#each}` over `Iterable<T>` (positive + negative type inference proof).
	iter_ok := `<script lang="ts">
	interface Item { id: number; name: string; }
	let { items }: { items: Iterable<Item> } = $props();
	function takeNum(n: number) { void n; }
	function takeStr(s: string) { void s; }
</script>
{#each items as item}
	<p>{takeNum(item.id)} {takeStr(item.name)}</p>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/it/IterOk.svelte", content = iter_ok}}
		roots := [1]string{"/it/IterOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in Iterable #each: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "{#each} over Iterable<Item> must typecheck cleanly")
	}

	iter_bad := `<script lang="ts">
	interface Item { id: number; name: string; }
	let { items }: { items: Iterable<Item> } = $props();
	function takeNum(n: number) { void n; }
</script>
{#each items as item}
	<p>{takeNum(item.name)}</p>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/it/IterBad.svelte", content = iter_bad}}
		roots := [1]string{"/it/IterBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "{#each} over Iterable<Item> must infer Item and reject item.name as number")
	}

	// 3. `<svelte:self>` lowers attributes & directives (valid passes, invalid errors at exact spans).
	self_ok := `<script lang="ts">
	export let count: number;
	let val = "ok";
	function onStep() {}
</script>
{#if count > 0}
	<svelte:self count={count - 1} on:step={onStep} bind:value={val} />
{/if}
`
	{
		files := [1]program.Memory_File{{path = "/sf/SelfOk.svelte", content = self_ok}}
		roots := [1]string{"/sf/SelfOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, res.ok && !res.has_errors, "valid <svelte:self> attrs must pass cleanly")
	}

	self_bad := `<script lang="ts">
	export let count: number;
</script>
{#if count > 0}
	<svelte:self count={missingVar} {...missingSpread} on:step={missingFn} bind:value={missingBind} />
{/if}
`
	{
		files := [1]program.Memory_File{{path = "/sf/SelfBad.svelte", content = self_bad}}
		roots := [1]string{"/sf/SelfBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "<svelte:self> with undefined attr/directive expressions must fail")
		saw_var, saw_spread, saw_fn, saw_bind := false, false, false, false
		for d in res.diags.items {
			_, orig, ok := svelte_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			switch _diag_slice(orig, d.span) {
			case "missingVar":
				saw_var = true
			case "missingSpread":
				saw_spread = true
			case "missingFn":
				saw_fn = true
			case "missingBind":
				saw_bind = true
			}
		}
		testing.expect(t, saw_var, "<svelte:self> attr expr missingVar must be reported")
		testing.expect(t, saw_spread, "<svelte:self> spread missingSpread must be reported")
		testing.expect(t, saw_fn, "<svelte:self> on: directive missingFn must be reported")
		testing.expect(t, saw_bind, "<svelte:self> bind: directive missingBind must be reported")
	}
}

@(test)
test_e2e_redteam_generic_props_edge_cases_string_each_and_self_directives :: proc(t: ^testing.T) {
	// 1. Generic Svelte component with BOTH `$bindable()` AND `export function reset()`,
	//    plus aliased/quoted `$bindable()` props.
	gen_both := `<script lang="ts" generics="T extends { id: string }">
	interface Props {
		items: T[];
		selectedId?: string;
		"data-val"?: string;
	}
	let { items, selectedId = $bindable(""), "data-val": dataVal = $bindable("init") }: Props = $props();
	export function reset(): void {
		selectedId = "";
		dataVal = "init";
	}
</script>
<div>{items.length} {selectedId} {dataVal}</div>
`
	gen_both_parent := `<script lang="ts">
	import GenBoth from "./GenBoth.svelte";
	let id = $state("a");
	let dv = $state("b");
	let inst: { reset(): void } | undefined = $state();
</script>
<GenBoth items={[{ id: "1" }]} bind:selectedId={id} bind:data-val={dv} bind:this={inst} />
<button onclick={() => inst?.reset()}>Reset</button>
`
	{
		files := [?]program.Memory_File{
			{path = "/rtb/GenBoth.svelte", content = gen_both},
			{path = "/rtb/Parent.svelte", content = gen_both_parent},
		}
		roots := [1]string{"/rtb/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				path, _, _ := svelte_original_source(res.prog, d.source_id)
				testing.expect(t, false, fmt.tprintf("unexpected diag in gen_both: file=%s code=%v tag=%s exp=%q found=%q", path, d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "generic component with $bindable + quoted $bindable + export function reset() must pass")
	}

	// 2. Mutually recursive local helpers A <-> B inside generic component.
	mut_rec := `<script lang="ts" generics="T extends { id: string }">
	interface NodeA { item: T; child?: NodeB; }
	interface NodeB { item: T; parent?: NodeA; }
	interface Props { root: NodeA; }
	let { root }: Props = $props();
</script>
<div>{root.item.id} {root.child?.item.id}</div>
`
	{
		files := [1]program.Memory_File{{path = "/rtb/MutRec.svelte", content = mut_rec}}
		roots := [1]string{"/rtb/MutRec.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in mut_rec: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "mutually recursive T-dependent helpers A <-> B must pass cleanly")
	}

	// 3. Un-hoistable helpers (`interface Box<U> { val: U; item: T }` AND `typeof localVal`) must
	//    abort hoisting cleanly with ZERO TS2304 (including transitive `Props -> Wrapper -> Box<U>`).
	unhoist_generic_helper := `<script lang="ts" generics="T extends { id: string }">
	interface Box<U> { val: U; item: T; }
	interface Wrapper { boxed: Box<number>; }
	interface Props { wrapped: Wrapper; }
	let { wrapped }: Props = $props();
</script>
<div>{wrapped.boxed.val} {wrapped.boxed.item.id}</div>
`
	unhoist_typeof_direct := `<script lang="ts" generics="T">
	const cfg = { limit: 10 };
	interface Props { items: T[]; config: typeof cfg; }
	let { items, config }: Props = $props();
</script>
<div>{items.length} {config.limit}</div>
`
	unhoist_typeof_helper := `<script lang="ts" generics="T">
	const defaults = { dense: true };
	type DefaultCfg = typeof defaults;
	interface Props { items: T[]; cfg?: DefaultCfg; }
	let { items, cfg }: Props = $props();
</script>
<div>{items.length} {cfg?.dense}</div>
`
	for src in ([3]string{unhoist_generic_helper, unhoist_typeof_direct, unhoist_typeof_helper}) {
		files := [1]program.Memory_File{{path = "/rtb/Unhoist.svelte", content = src}}
		roots := [1]string{"/rtb/Unhoist.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in unhoistable generic props: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "un-hoistable generic Props helpers (Box<U> / typeof local) must abort hoisting cleanly with 0 TS2304")
	}

	// 4. `{#each "abc" as ch}` and `{#each str as ch}` must typecheck with `ch: string`.
	each_str := `<script lang="ts">
	let str: string = $state("hello");
	function takeStr(s: string) { void s; }
</script>
{#each "abc" as ch}<span>{takeStr(ch)}</span>{/each}
{#each str as ch}<span>{takeStr(ch)}</span>{/each}
`
	{
		files := [1]program.Memory_File{{path = "/rtb/EachStr.svelte", content = each_str}}
		roots := [1]string{"/rtb/EachStr.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in string #each: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "{#each} over string literal and string var must pass cleanly")
	}

	// 5. `<svelte:self {@attach fn} bind:this={ref} bind:v={get, set} />` (valid passes, invalid errors).
	self_adv_ok := `<script lang="ts">
	let { depth }: { depth: number } = $props();
	let ref: any = undefined;
	let cur = "ok";
	function attachFn(el: Element) { void el; }
	function getV(): string { return cur; }
	function setV(v: string): void { cur = v; }
</script>
{#if depth > 0}
	<svelte:self depth={depth - 1} {@attach attachFn} bind:this={ref} bind:v={getV, setV} />
{/if}
`
	{
		files := [1]program.Memory_File{{path = "/rtb/SelfAdvOk.svelte", content = self_adv_ok}}
		roots := [1]string{"/rtb/SelfAdvOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in SelfAdvOk: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "valid <svelte:self {@attach} bind:this bind:v={get,set}> must pass")
	}

	self_adv_bad := `<script lang="ts">
	let { depth }: { depth: number } = $props();
</script>
{#if depth > 0}
	<svelte:self depth={depth - 1} {@attach missingAttach} bind:this={missingRef} bind:v={missingGet, missingSet} />
{/if}
`
	{
		files := [1]program.Memory_File{{path = "/rtb/SelfAdvBad.svelte", content = self_adv_bad}}
		roots := [1]string{"/rtb/SelfAdvBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags))
		saw_att, saw_ref, saw_get, saw_set := false, false, false, false
		for d in res.diags.items {
			_, orig, ok := svelte_original_source(res.prog, d.source_id)
			if !ok {
				continue
			}
			switch _diag_slice(orig, d.span) {
			case "missingAttach":
				saw_att = true
			case "missingRef":
				saw_ref = true
			case "missingGet":
				saw_get = true
			case "missingSet":
				saw_set = true
			}
		}
		testing.expect(t, saw_att && saw_ref && saw_get && saw_set, "all 4 missing refs in <svelte:self> directives must be reported")
	}
}

@(test)
test_prod_finding_5_generic_svelte_props_no_internal_name_leak :: proc(t: ^testing.T) {
	comp_iface := `<script lang="ts" generics="T extends { id: string }">
	interface Props {
		item: T;
		onSelect: (item: T) => void;
	}
	let { item, onSelect }: Props = $props();
</script>
<button onclick={() => onSelect(item)}>{item.id}</button>
`
	comp_alias := `<script lang="ts" generics="T extends { id: string }">
	type Props = {
		item: T;
		onSelect: (item: T) => void;
	};
	let { item, onSelect }: Props = $props();
</script>
<button onclick={() => onSelect(item)}>{item.id}</button>
`
	app_ok := `<script lang="ts">
	import CompIface from "./CompIface.svelte";
	import CompAlias from "./CompAlias.svelte";
</script>
<CompIface item={{ id: "1" }} onSelect={(x) => { const id: string = x.id; void id; }} />
<CompAlias item={{ id: "2" }} onSelect={(x) => { const id: string = x.id; void id; }} />
`
	app_bad := `<script lang="ts">
	import CompIface from "./CompIface.svelte";
	import CompAlias from "./CompAlias.svelte";
</script>
<CompIface item={{ id: "1" }} onSelect={(x: number) => { void x; }} />
<CompAlias item={{ id: "2" }} onSelect={(x: number) => { void x; }} />
`
	// Positive: valid generic component usage passes cleanly.
	{
		files := [?]program.Memory_File{
			{path = "/f5/CompIface.svelte", content = comp_iface},
			{path = "/f5/CompAlias.svelte", content = comp_alias},
			{path = "/f5/AppOk.svelte", content = app_ok},
		}
		roots := [1]string{"/f5/AppOk.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, res.ok && !res.has_errors, "valid generic Svelte components must pass")
	}

	// Negative: prop mismatch emits clean `Props<...>` diagnostic with zero `__Mimir` internal name leaks!
	{
		files := [?]program.Memory_File{
			{path = "/f5/CompIface.svelte", content = comp_iface},
			{path = "/f5/CompAlias.svelte", content = comp_alias},
			{path = "/f5/AppBad.svelte", content = app_bad},
		}
		roots := [1]string{"/f5/AppBad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "invalid generic Svelte prop callback must fail")

		saw_clean_props := false
		for d in res.diags.items {
			testing.expect(t, !strings.contains(d.expected, "__Mimir"), fmt.tprintf("internal name leaked in expected: %q", d.expected))
			testing.expect(t, !strings.contains(d.found, "__Mimir"), fmt.tprintf("internal name leaked in found: %q", d.found))
			testing.expect(t, !strings.contains(d.hint, "__Mimir"), fmt.tprintf("internal name leaked in hint: %q", d.hint))
			if strings.contains(d.expected, "Props<{ id: string }>") {
				saw_clean_props = true
			}
		}
		testing.expect(t, saw_clean_props, "expected sanitized Props<{ id: string }> in generic component diagnostic")
	}
}

// =============================================================================
// W2 Fix 1: Svelte 5 `{#snippet}` Brand Parity With Real `node_modules/svelte`
// =============================================================================

@(test)
test_svelte5_snippet_brand_compat_with_and_without_node_modules :: proc(t: ^testing.T) {
	child_svelte := `<script lang="ts">
	import type { Snippet } from "svelte";
	let { child }: { child: Snippet<[number]> } = $props();
</script>
{@render child(1)}
`
	parent_ok := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
{#snippet num(x: number)}
	<span>{x}</span>
{/snippet}
<Child child={num} />
`
	parent_bad_param := `<script lang="ts">
	import Child from "./Child.svelte";
</script>
{#snippet str(x: string)}
	<span>{x}</span>
{/snippet}
<Child child={str} />
`
	parent_bad_fn := `<script lang="ts">
	import Child from "./Child.svelte";
	const notASnippet = (x: number) => String(x);
</script>
<Child child={notASnippet} />
`
	// 1. Without `node_modules/svelte` (embedded prelude `declare module "svelte"`).
	{
		files := [?]program.Memory_File{
			{path = "/sn1/Child.svelte", content = child_svelte},
			{path = "/sn1/Parent.svelte", content = parent_ok},
		}
		roots := [1]string{"/sn1/Parent.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("no-nm snippet diag: code=%v tag=%s exp=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "top-level {#snippet} passed to Snippet<[number]> must pass without node_modules/svelte")
	}
	{
		files := [?]program.Memory_File{
			{path = "/sn1/Child.svelte", content = child_svelte},
			{path = "/sn1/ParentBadParam.svelte", content = parent_bad_param},
		}
		roots := [1]string{"/sn1/ParentBadParam.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "Snippet<[string]> passed to Snippet<[number]> must fail")
	}
	{
		files := [?]program.Memory_File{
			{path = "/sn1/Child.svelte", content = child_svelte},
			{path = "/sn1/ParentBadFn.svelte", content = parent_bad_fn},
		}
		roots := [1]string{"/sn1/ParentBadFn.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "plain function passed to Snippet<[number]> must fail")
	}

	// 2. With real Svelte 5 `node_modules/svelte/types/index.d.ts` (`declare module 'svelte'` + `unique symbol SnippetReturn`).
	pkg_json := `{
  "name": "svelte",
  "version": "5.63.0",
  "types": "./types/index.d.ts",
  "exports": { ".": { "types": "./types/index.d.ts" } }
}`
	real_svelte_dts := `declare module 'svelte' {
	const SnippetReturn: unique symbol;
	export interface Snippet<Parameters extends unknown[] = []> {
		(
			this: void,
			...args: number extends Parameters['length'] ? never : Parameters
		): {
			'{@render ...} must be called with a Snippet': "import type { Snippet } from 'svelte'";
		} & typeof SnippetReturn;
	}
}
`
	boundary_with_real_snippet := `<script lang="ts">
	import type { Snippet } from "svelte";
	let { pending, failed }: {
		pending?: Snippet<[]>;
		failed?: Snippet<[error: unknown, reset: () => void]>;
	} = $props();
</script>
<svelte:boundary {pending} {failed}>
	<p>ok</p>
</svelte:boundary>
`
	{
		files := [?]program.Memory_File{
			{path = "/sn2/node_modules/svelte/package.json", content = pkg_json},
			{path = "/sn2/node_modules/svelte/types/index.d.ts", content = real_svelte_dts},
			{path = "/sn2/src/Child.svelte", content = child_svelte},
			{path = "/sn2/src/Parent.svelte", content = parent_ok},
			{path = "/sn2/src/Boundary.svelte", content = boundary_with_real_snippet},
		}
		roots := [2]string{"/sn2/src/Parent.svelte", "/sn2/src/Boundary.svelte"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("real-nm snippet diag: code=%v tag=%s exp=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "top-level {#snippet} + boundary must pass with real Svelte 5 SnippetReturn brand")
	}

	// 3. With ES-module `node_modules/svelte/types/index.d.ts` (`export type Snippet = ...` brand object).
	esm_svelte_dts := `export type Snippet<Parameters extends unknown[] = []> = {
	(this: void, ...args: Parameters): {
		"{@render ...} must be called with a Snippet": "import type { Snippet } from 'svelte'";
	};
};
`
	{
		files := [?]program.Memory_File{
			{path = "/sn3/node_modules/svelte/package.json", content = pkg_json},
			{path = "/sn3/node_modules/svelte/types/index.d.ts", content = esm_svelte_dts},
			{path = "/sn3/src/Child.svelte", content = child_svelte},
			{path = "/sn3/src/Parent.svelte", content = parent_ok},
		}
		roots := [1]string{"/sn3/src/Parent.svelte"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("esm-nm snippet diag: code=%v tag=%s exp=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "top-level {#snippet} must pass with ES-module Snippet brand")
	}
}

// =============================================================================
// W2 Fix 2: HTML Intrinsic Elements (`<td>`, `<th>`, `<dialog>`, `<textarea>`)
// =============================================================================

@(test)
test_svelte5_html_table_dialog_and_numeric_attr_typings :: proc(t: ^testing.T) {
	ok_src := `<script lang="ts">
	let val = $state("");
	let dialogEl = $state<HTMLDialogElement | null>(null);
	let open = $state(false);
</script>
<textarea rows={3} bind:value={val}></textarea>
<textarea rows="3" cols="40" maxlength="200"></textarea>
<textarea bind:value={val}></textarea>
<table>
	<thead>
		<tr>
			<th scope="col" colspan={2} abbr="Name" headers="h1">H</th>
			<th scope="colgroup" colspan="2">H2</th>
		</tr>
	</thead>
	<tbody>
		<tr>
			<td colspan={3} rowspan={2} headers="h1" abbr="Cell">x</td>
			<td colSpan={3} rowSpan="2">y</td>
		</tr>
	</tbody>
</table>
<dialog
	bind:this={dialogEl}
	{open}
	closedby="closerequest"
	class={{ open }}
	oncancel={(e) => { e.preventDefault(); const dlg: HTMLDialogElement = e.currentTarget; void dlg; }}
	onclose={(e) => { const ty: string = e.type; void ty; }}
	ontoggle={(e) => { const st: string = e.newState; void st; }}
	onbeforetoggle={(e) => { const prev: string = e.oldState; void prev; }}
></dialog>
<details {open} name="acc" ontoggle={(e) => { const ns: string = e.newState; void ns; }}>
	<summary>More</summary>
</details>
<button type="button" popovertarget="pop" popovertargetaction="toggle">Open</button>
`
	{
		files := [1]program.Memory_File{{path = "/html/Ok.svelte", content = ok_src}}
		roots := [1]string{"/html/Ok.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected html diag: code=%v tag=%s exp=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "table/dialog/textarea/details/popover HTML attrs & events must typecheck with 0 errors")
	}

	// Negative: non-numeric string on numeric HTML attribute (`rows="abc"`) MUST still fail!
	bad_src := `<textarea rows="abc"></textarea>`
	{
		files := [1]program.Memory_File{{path = "/html/Bad.svelte", content = bad_src}}
		roots := [1]string{"/html/Bad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "non-numeric rows=\"abc\" must still produce a type error")
	}
}

// =============================================================================
// W2 Fix 3: `H5250 svelte.css_unused_selector` Parity With Svelte 5 Compiler
// =============================================================================

@(test)
test_svelte5_css_unused_selector_dynamic_vs_static_class_array :: proc(t: ^testing.T) {
	// 1. Static clsx array (`class={["used-box", cond && "active"]}`): `.never-used` MUST emit H5250.
	static_src := `<script lang="ts">
	let { cond = false }: { cond?: boolean } = $props();
</script>
<div class={["used-box", cond && "active"]}>Hello</div>
<style>
	.used-box { color: white; }
	.active { color: blue; }
	.never-used { color: red; }
</style>
`
	{
		files := [1]program.Memory_File{{path = "/css/Static.svelte", content = static_src}}
		roots := [1]string{"/css/Static.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, res.ok, "H5250 is a warning, not an error")
		testing.expect(t, _has_diag_code(&res.diags, svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR), "static clsx array must warn H5250 on .never-used")
	}

	// 2. Dynamic clsx array (`class={["used-box", extra]}`): per Svelte 5.63 compiler (`css-prune.js`),
	//    `extra` may hold any runtime class on `<div>` so `.may-be-passed` is NOT flagged (0 false positives),
	//    while `span.never-used` (wrong element tag) IS flagged with H5250!
	dyn_src := `<script lang="ts">
	let { extra = "" }: { extra?: string } = $props();
</script>
<div class={["used-box", extra]}>Hello</div>
<style>
	.used-box { color: white; }
	.may-be-passed { color: green; }
	span.never-used { color: red; }
</style>
`
	{
		files := [1]program.Memory_File{{path = "/css/Dyn.svelte", content = dyn_src}}
		roots := [1]string{"/css/Dyn.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, res.ok, "H5250 is a warning, not an error")
		unused_count := 0
		saw_span_unused := false
		for d in res.diags.items {
			if d.code == svelte.DIAG_H_SVELTE_CSS_UNUSED_SELECTOR {
				unused_count += 1
				if strings.contains(d.found, "span.never-used") {
					saw_span_unused = true
				}
			}
		}
		testing.expect_value(t, unused_count, 1)
		testing.expect(t, saw_span_unused, "span.never-used must be flagged while .may-be-passed on dynamic <div> is preserved")
	}
}

// =============================================================================
// Bug #0007: Svelte SVG Elements & Attributes (String + Numeric, With & Without node_modules)
// =============================================================================

@(test)
test_svelte5_svg_elements_and_attributes_comprehensive :: proc(t: ^testing.T) {
	// 1. Exact Bug #0007 reproduction + comprehensive SVG 1.1/2 element & attribute coverage.
	ok_src := `<script lang="ts">
	let svgEl = $state<SVGSVGElement | null>(null);
	let lineEl = $state<SVGLineElement | null>(null);
	let genericSvgEl = $state<SVGElement | null>(null);
	const x1 = 0;
	const y1 = 0;
	const x2 = 10;
	const y2 = 20;
	const width = 200;
	const height = 100;
</script>

<svg
	bind:this={svgEl}
	xmlns="http://www.w3.org/2000/svg"
	xmlns:xlink="http://www.w3.org/1999/xlink"
	viewBox="0 0 {width} {height}"
	preserveAspectRatio="xMidYMid meet"
	width={width}
	height="100"
	role="img"
	aria-label="Chart"
	data-testid="chart-svg"
	--chart-accent="#0af"
	onclick={(e) => {
		const target: SVGSVGElement = e.currentTarget;
		void target;
	}}
>
	<title>Chart Title</title>
	<desc>Chart Description</desc>
	<defs>
		<linearGradient id="lg" x1="0%" y1="0%" x2="100%" y2="0%" gradientUnits="objectBoundingBox" gradientTransform="rotate(45)" spreadMethod="pad">
			<stop offset="0%" stop-color="#ff0" stop-opacity="1" />
			<stop offset={1} stop-color="#f00" stop-opacity={0.5} />
		</linearGradient>
		<radialGradient id="rg" cx="50%" cy="50%" r="50%" fx={0.5} fy={0.5} fr={0.1}>
			<stop offset="0" stop-color="white" />
			<stop offset="1" stop-color="black" />
		</radialGradient>
		<marker id="arrow" markerWidth={10} markerHeight="10" refX={5} refY="5" orient="auto" markerUnits="strokeWidth" viewBox="0 0 10 10">
			<path d="M 0 0 L 10 5 L 0 10 z" fill="currentColor" />
		</marker>
		<clipPath id="cp" clipPathUnits="userSpaceOnUse">
			<rect x={0} y={0} width={200} height={100} />
		</clipPath>
		<mask id="mk" maskUnits="objectBoundingBox">
			<rect x="0" y="0" width="200" height="100" fill="white" />
		</mask>
		<pattern id="pat" patternUnits="userSpaceOnUse" width={10} height={10}>
			<circle cx={5} cy={5} r={2} fill="gray" />
		</pattern>
		<filter id="flt" filterUnits="objectBoundingBox">
			<feGaussianBlur in="SourceGraphic" stdDeviation={2} result="blur" />
			<feOffset in="blur" dx={1} dy="2" result="off" />
			<feDropShadow dx={0} dy={2} stdDeviation={3} flood-color="#000" flood-opacity={0.3} />
			<feColorMatrix type="saturate" values="0.5" in="off" result="cm" />
			<feBlend in="SourceGraphic" in2="cm" mode="normal" result="blended" />
			<feComposite in="blended" in2="SourceAlpha" operator="in" />
			<feFlood flood-color="blue" flood-opacity="0.2" result="fl" />
			<feMerge>
				<feMergeNode in="fl" />
				<feMergeNode in="SourceGraphic" />
			</feMerge>
		</filter>
		<symbol id="dot" viewBox="0 0 10 10">
			<circle cx="5" cy="5" r="4" />
		</symbol>
	</defs>

	<g
		transform="translate(10, 10)"
		transform-origin="center"
		opacity={0.95}
		clip-path="url(#cp)"
		mask="url(#mk)"
		filter="url(#flt)"
		shape-rendering="geometricPrecision"
		pointer-events="none"
	>
		<!-- Exact Bug #0007 repro (string & numeric & shorthand coords) -->
		<line x1="0" />
		<line x1="0" x2="1" y1="0" y2="2" />
		<line
			bind:this={lineEl}
			x1={0}
			x2={1}
			y1={0}
			y2={2}
			stroke="currentColor"
			stroke-width={2}
			stroke-linecap="round"
			stroke-dasharray="4 2"
			stroke-dashoffset={1}
			stroke-opacity={0.8}
			vector-effect="non-scaling-stroke"
			marker-start="url(#arrow)"
			marker-mid="url(#arrow)"
			marker-end="url(#arrow)"
			pathLength={100}
		/>
		<line {x1} {y1} {x2} {y2} stroke-width="1.5" />

		<path
			bind:this={genericSvgEl}
			d="M0 0L1 2"
			fill="url(#lg)"
			fill-opacity={0.7}
			fill-rule="evenodd"
			clip-rule="nonzero"
			stroke="black"
			stroke-linejoin="round"
			stroke-miterlimit={4}
			paint-order="stroke fill"
		/>
		<circle cx="50" cy="50" r="20" fill="url(#rg)" />
		<circle cx={50} cy={50} r={20} stroke="red" stroke-width={1} />
		<rect x="10" y="10" width="40" height="30" rx="4" ry={4} fill="url(#pat)" />
		<ellipse cx={80} cy={40} rx="15" ry={10} fill="none" stroke="green" />
		<polygon points="0,0 10,0 5,10" fill="blue" />
		<polyline points="0,10 10,20 20,10" fill="none" stroke="purple" />

		<text
			x={20}
			y="30"
			dx={1}
			dy="2"
			text-anchor="middle"
			dominant-baseline="central"
			alignment-baseline="middle"
			font-size={12}
			font-family="sans-serif"
			font-weight={600}
			letter-spacing="0.05em"
		>
			Hello <tspan dx="2" dy={0}>SVG</tspan>
			<textPath href="#p" startOffset="50%" textLength={40} lengthAdjust="spacing">Path</textPath>
		</text>

		<use href="#dot" x={5} y={5} width={10} height={10} />
		<use xlink:href="#dot" x="15" y="5" />
		<image href="/icon.png" x={0} y={0} width={16} height={16} preserveAspectRatio="none" />
		<foreignObject x={0} y={0} width={50} height={20}>
			<span>HTML</span>
		</foreignObject>
		<circle cx={10} cy={10} r={5}>
			<animate attributeName="r" from={5} to={10} dur="1s" repeatCount="indefinite" />
			<animateTransform attributeName="transform" type="rotate" from="0 10 10" to="360 10 10" dur="2s" repeatCount="indefinite" />
		</circle>
	</g>
</svg>
`
	// 1a. Without `node_modules/svelte` (embedded prelude only).
	{
		files := [1]program.Memory_File{{path = "/svg1/Chart.svelte", content = ok_src}}
		roots := [1]string{"/svg1/Chart.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected svg diag (no-nm): code=%v tag=%s span=%v..%v exp=%q found=%q hint=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "comprehensive SVG elements & attributes must pass without node_modules/svelte")
	}

	// 1b. With simulated real `node_modules/svelte/elements.d.ts` + DOM SVG hierarchy + SVGAttributes spread.
	pkg_json := `{
  "name": "svelte",
  "version": "5.63.0",
  "exports": {
    "./elements": { "types": "./elements.d.ts" }
  }
}`
	real_elements_dts := `export interface SVGAttributes<T extends EventTarget> {
	viewBox?: string | null | undefined;
	fill?: string | null | undefined;
	stroke?: string | null | undefined;
	"stroke-width"?: number | string | null | undefined;
	"stroke-linecap"?: "butt" | "round" | "square" | "inherit" | null | undefined;
	"stroke-linejoin"?: "miter" | "round" | "bevel" | "inherit" | null | undefined;
	"fill-rule"?: "nonzero" | "evenodd" | "inherit" | null | undefined;
	x1?: number | string | null | undefined;
	y1?: number | string | null | undefined;
	x2?: number | string | null | undefined;
	y2?: number | string | null | undefined;
}
`
	dom_svg_dts := `interface SVGGraphicsElement extends SVGElement {}
interface SVGGeometryElement extends SVGGraphicsElement {}
interface SVGSVGElement extends SVGGraphicsElement {}
interface SVGLineElement extends SVGGeometryElement {}
`
	spread_src := `<script lang="ts">
	import type { SVGAttributes } from "svelte/elements";
	let { ...rest }: SVGAttributes<SVGSVGElement> = $props();
</script>
<svg {...rest}>
	<line x1="0" />
	<line x1="0" x2="1" y1="0" y2="2" />
	<line x1={0} x2={1} y1={0} y2={2} />
	<path d="M0 0L1 2" />
</svg>
`
	{
		files := [?]program.Memory_File{
			{path = "/svg2/node_modules/svelte/package.json", content = pkg_json},
			{path = "/svg2/node_modules/svelte/elements.d.ts", content = real_elements_dts},
			{path = "/svg2/src/dom_svg.d.ts", content = dom_svg_dts},
			{path = "/svg2/src/Chart.svelte", content = ok_src},
			{path = "/svg2/src/Spread.svelte", content = spread_src},
		}
		roots := [2]string{"/svg2/src/Chart.svelte", "/svg2/src/Spread.svelte"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected svg diag (with-nm): code=%v tag=%s span=%v..%v exp=%q found=%q hint=%q", d.code, d.tag, d.span.start, d.span.end, d.expected, d.found, d.hint))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "SVG elements + SVGAttributes spread must pass with real node_modules/svelte")
	}

	// 2. Negative tests: truly invalid SVG attributes and invalid value types MUST still be rejected!
	neg_cases := [?]struct {
		name: string,
		src:  string,
	}{
		{name = "unknown attr on <line>", src = `<svg><line notAnSvgAttr="1" /></svg>`},
		{name = "unknown attr on <svg>", src = `<svg bogusAttr={123}></svg>`},
		{name = "unknown attr on <circle>", src = `<svg><circle cx={10} cy={10} r={5} fooBar="baz" /></svg>`},
		{name = "object value for numeric/string x1", src = `<svg><line x1={{ bad: true }} /></svg>`},
		{name = "number value for string-only viewBox", src = `<svg viewBox={123}></svg>`},
		{name = "invalid fill-rule literal", src = `<svg><path d="M0 0" fill-rule="diagonal" /></svg>`},
	}
	for tc in neg_cases {
		files := [1]program.Memory_File{{path = "/svg-neg/Bad.svelte", content = tc.src}}
		roots := [1]string{"/svg-neg/Bad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), fmt.tprintf("negative SVG test %q must produce a type error", tc.name))
	}
}

// =============================================================================
// Eco-W4: Real-Ecosystem Svelte 5 Fixes (ComponentProps, $state()!, HTML/SVG Spreads,
//         <track>, MathML, and Invalid DOM bind:<prop> Detection)
// =============================================================================

@(test)
test_e2e_component_props_and_dynamic_component_with_and_without_node_modules :: proc(t: ^testing.T) {
	btn_src := `<script lang="ts">
	import type { Snippet } from "svelte";
	interface Props {
		variant?: "primary" | "ghost";
		title?: string;
		pressed?: boolean;
		children?: Snippet;
	}
	let { variant = "primary", title, pressed = $bindable(false), children }: Props = $props();
	export function clickButton(): void {
		pressed = !pressed;
	}
</script>
<button type="button" {title} data-variant={variant}>
	{#if children}{@render children()}{/if}
</button>
`
	host_src := `<script lang="ts">
	import type { Component, ComponentProps } from "svelte";
	import ActionButton from "./ActionButton.svelte";

	type ActionButtonProps = ComponentProps<typeof ActionButton>;
	const primaryBtnProps: ActionButtonProps = {
		variant: "primary",
		title: "Select first item",
	};

	const DynamicButton: Component<ActionButtonProps, { clickButton(): void }> = ActionButton;
	let actionBtnRef = $state<ReturnType<typeof ActionButton> | null>(null);
	let pressed = $state(false);
</script>
<DynamicButton bind:this={actionBtnRef} bind:pressed {...primaryBtnProps}>
	Click
</DynamicButton>
<button type="button" onclick={() => actionBtnRef?.clickButton()}>Trigger</button>
`
	bad_host_src := `<script lang="ts">
	import type { ComponentProps } from "svelte";
	import ActionButton from "./ActionButton.svelte";
	type ActionButtonProps = ComponentProps<typeof ActionButton>;
	const bad: ActionButtonProps = { variant: "invalid-variant" };
	void bad;
</script>
`
	// 1. Without node_modules/svelte (embedded ambient prelude).
	{
		files := [?]program.Memory_File{
			{path = "/cp1/ActionButton.svelte", content = btn_src},
			{path = "/cp1/Host.svelte", content = host_src},
		}
		roots := [2]string{"/cp1/ActionButton.svelte", "/cp1/Host.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag (no-nm ComponentProps): code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "ComponentProps<typeof Comp> + DynamicButton must pass without node_modules/svelte")
	}

	// 2. With real svelte@5.63.0-shaped node_modules/svelte/types/index.d.ts!
	real_svelte_pkg := `{
  "name": "svelte",
  "version": "5.63.0",
  "types": "./types/index.d.ts"
}`
	real_svelte_dts := `declare const __brand: unique symbol;
export type ComponentInternals = { readonly [__brand]: "ComponentInternals" };
export interface Snippet<Parameters extends unknown[] = []> {
	(this: void, ...args: Parameters): { "{@render ...} must be called with a Snippet": "import type { Snippet } from 'svelte'" };
}
export class SvelteComponent<Props extends Record<string, any> = Record<string, any>> {
	$$prop_def: Props;
	constructor(options: { target: Element; props?: Props });
}
export interface Component<
	Props extends Record<string, any> = {},
	Exports extends Record<string, any> = {},
	Bindings extends PropertyKey = string,
> {
	(
		this: void,
		internals: ComponentInternals,
		props: Props,
	): {
		$on?(type: string, callback: (e: any) => void): () => void;
		$set?(props: Partial<Props>): void;
	} & Exports;
	element?: typeof HTMLElement;
	z_$$bindings?: Bindings;
}
export type ComponentProps<Comp extends SvelteComponent | Component<any, any>> =
	Comp extends SvelteComponent<infer Props>
		? Props
		: Comp extends Component<infer Props, any>
			? Props
			: never;
`
	{
		files := [?]program.Memory_File{
			{path = "/cp2/node_modules/svelte/package.json", content = real_svelte_pkg},
			{path = "/cp2/node_modules/svelte/types/index.d.ts", content = real_svelte_dts},
			{path = "/cp2/src/ActionButton.svelte", content = btn_src},
			{path = "/cp2/src/Host.svelte", content = host_src},
		}
		roots := [2]string{"/cp2/src/ActionButton.svelte", "/cp2/src/Host.svelte"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag (with-nm ComponentProps): code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "ComponentProps<typeof Comp> must match real svelte@5.63.0 Component<infer Props, any>")
	}

	// 3. Negative check: invalid prop value against `ComponentProps<typeof ActionButton>` MUST fail!
	{
		files := [?]program.Memory_File{
			{path = "/cp3/node_modules/svelte/package.json", content = real_svelte_pkg},
			{path = "/cp3/node_modules/svelte/types/index.d.ts", content = real_svelte_dts},
			{path = "/cp3/src/ActionButton.svelte", content = btn_src},
			{path = "/cp3/src/BadHost.svelte", content = bad_host_src},
		}
		roots := [2]string{"/cp3/src/ActionButton.svelte", "/cp3/src/BadHost.svelte"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "wrong variant on ComponentProps<typeof ActionButton> must fail")
	}
}

@(test)
test_e2e_svelte_elements_spread_track_mathml_and_state_nonnull :: proc(t: ^testing.T) {
	// 1. Spreading real svelte/elements HTMLButtonAttributes/HTMLInputAttributes/HTMLAnchorAttributes/SVGAttributes
	//    + <track> + MathML (<math>, <mrow>, <mfrac>, <mi>, <mn>, <mo>, <msup>) + $state()! class field.
	pkg_json := `{
  "name": "svelte",
  "version": "5.63.0",
  "exports": {
    "./elements": { "types": "./elements.d.ts" }
  }
}`
	elements_dts := `type Booleanish = boolean | "true" | "false";
type EventHandler<E extends Event = Event, T extends EventTarget = Element> = (
	event: E & { currentTarget: EventTarget & T },
) => any;
export interface DOMAttributes<T extends EventTarget> {
	children?: any;
	onscroll?: EventHandler<UIEvent, T> | undefined | null;
	onscrollend?: EventHandler<UIEvent, T> | undefined | null;
	oncompositionstart?: EventHandler<CompositionEvent, T> | undefined | null;
	oncompositionupdate?: EventHandler<CompositionEvent, T> | undefined | null;
	oncompositionend?: EventHandler<CompositionEvent, T> | undefined | null;
	onclick?: EventHandler<MouseEvent, T> | undefined | null;
}
export interface HTMLAttributes<T extends EventTarget> extends DOMAttributes<T> {
	id?: string | undefined | null;
	class?: any;
	title?: string | undefined | null;
	translate?: "yes" | "no" | "" | undefined | null;
}
export interface HTMLButtonAttributes extends HTMLAttributes<HTMLButtonElement> {
	disabled?: boolean | undefined | null;
	form?: string | undefined | null;
	formaction?: string | undefined | null;
	formenctype?: "application/x-www-form-urlencoded" | "multipart/form-data" | "text/plain" | undefined | null;
	formmethod?: "dialog" | "get" | "post" | "DIALOG" | "GET" | "POST" | undefined | null;
	formnovalidate?: boolean | undefined | null;
	formtarget?: string | undefined | null;
	name?: string | undefined | null;
	type?: "submit" | "reset" | "button" | undefined | null;
	value?: string | string[] | number | undefined | null;
	popovertarget?: string | undefined | null;
	popovertargetaction?: "toggle" | "show" | "hide" | undefined | null;
	command?: string | undefined | null;
	commandfor?: string | undefined | null;
}
export interface HTMLInputAttributes extends HTMLAttributes<HTMLInputElement> {
	type?: string | undefined | null;
	value?: any;
	formaction?: string | undefined | null;
	formmethod?: "dialog" | "get" | "post" | undefined | null;
}
export interface HTMLAnchorAttributes extends HTMLAttributes<HTMLAnchorElement> {
	href?: string | undefined | null;
	media?: string | undefined | null;
	ping?: string | undefined | null;
}
export interface SVGAttributes<T extends EventTarget> extends DOMAttributes<T> {
	viewBox?: string | undefined | null;
	baseProfile?: number | string | undefined | null;
	autoReverse?: number | string | undefined | null;
	focusable?: number | string | undefined | null;
	preserveAlpha?: number | string | undefined | null;
	"color-interpolation"?: number | string | undefined | null;
	"flood-color"?: number | string | undefined | null;
	"lighting-color"?: number | string | undefined | null;
	"paint-order"?: number | string | undefined | null;
}
`
	comp_src := `<script lang="ts">
	import type { HTMLAnchorAttributes, HTMLButtonAttributes, HTMLInputAttributes, SVGAttributes } from "svelte/elements";
	interface Props {
		btnProps?: HTMLButtonAttributes;
		inputProps?: HTMLInputAttributes;
		anchorProps?: HTMLAnchorAttributes;
		svgProps?: SVGAttributes<SVGSVGElement>;
	}
	let { btnProps, inputProps, anchorProps, svgProps }: Props = $props();
</script>
<button type="submit" {...btnProps}>Go</button>
<input {...inputProps} />
<a {...anchorProps}>Link</a>
<svg viewBox="0 0 100 50" {...svgProps}>
	<foreignObject x={0} y={0} width={80} height={40}>
		<math display="inline">
			<mrow>
				<mfrac><mi>p</mi><mn>100</mn></mfrac>
				<mo>=</mo>
				<msup><mi>x</mi><mn>2</mn></msup>
			</mrow>
		</math>
	</foreignObject>
</svg>
<video controls>
	<track kind="captions" src="/captions.vtt" srclang="en" label="English" default />
</video>
`
	debounced_ts := `export class Debounced<T> {
	#current: T = $state()!;
	#raw: T = $state.raw()!;
	constructor(init: T) {
		this.#current = init;
		this.#raw = init;
	}
	get current(): T { return this.#current; }
	get raw(): T { return this.#raw; }
}
`
	{
		files := [?]program.Memory_File{
			{path = "/eco/node_modules/svelte/package.json", content = pkg_json},
			{path = "/eco/node_modules/svelte/elements.d.ts", content = elements_dts},
			{path = "/eco/src/Matrix.svelte", content = comp_src},
			{path = "/eco/src/debounced.svelte.ts", content = debounced_ts},
		}
		roots := [2]string{"/eco/src/Matrix.svelte", "/eco/src/debounced.svelte.ts"}
		opts := default_svelte_check_options()
		opts.load.options.skip_lib_check = true
		res := check_svelte_memory(files[:], roots[:], opts, context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in eco matrix test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "svelte/elements spreads, <track>, MathML, and $state()! must pass with 0 errors")
	}
}

@(test)
test_e2e_invalid_dom_bind_name_rejected_while_valid_and_component_binds_pass :: proc(t: ^testing.T) {
	// 1. Invalid DOM bindings on native elements MUST emit E[H5155] svelte.bind_invalid_name.
	bad_dom := `<script lang="ts">
	let scrollH = $state(0);
	let winW = $state(0);
	let elW = $state(0);
</script>
<div bind:scrollHeight={scrollH}></div>
<div bind:innerWidth={winW}></div>
<svelte:window bind:clientWidth={elW} />
`
	{
		files := [1]program.Memory_File{{path = "/bind1/BadDom.svelte", content = bad_dom}}
		roots := [1]string{"/bind1/BadDom.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)

		testing.expect(t, !res.ok && res.has_errors, "invalid DOM bindings must fail")
		invalid_count := 0
		saw_scroll_height := false
		for d in res.diags.items {
			if d.code == svelte.DIAG_H_SVELTE_INVALID_BIND_NAME {
				invalid_count += 1
				if d.found == "scrollHeight" {
					saw_scroll_height = true
				}
			}
		}
		testing.expect_value(t, invalid_count, 3)
		testing.expect(t, saw_scroll_height, "bind:scrollHeight must report svelte.bind_invalid_name")
	}

	// 2. Valid DOM bindings + custom component `bind:customProp` + custom element `<my-el bind:foo>` MUST pass!
	child_src := `<script lang="ts">
	let { customProp = $bindable("a") }: { customProp?: string } = $props();
</script>
<span>{customProp}</span>
`
	good_src := `<script lang="ts">
	import Child from "./Child.svelte";
	let val = $state("hello");
	let boxW = $state(0);
	let winW = $state(0);
	let vis = $state("");
	let custom = $state("ok");
	let ceVal = $state("ce");
</script>
<svelte:window bind:innerWidth={winW} />
<svelte:document bind:visibilityState={vis} />
<div bind:clientWidth={boxW} contenteditable="true" bind:innerHTML={val}></div>
<input bind:value={val} />
<Child bind:customProp={custom} />
<my-widget bind:customProp={ceVal}></my-widget>
`
	{
		files := [?]program.Memory_File{
			{path = "/bind2/Child.svelte", content = child_src},
			{path = "/bind2/Good.svelte", content = good_src},
		}
		roots := [2]string{"/bind2/Child.svelte", "/bind2/Good.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in valid bind test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "valid DOM bindings, custom component bind:, and custom element bind: must pass")
	}
}

@(test)
test_svelte_head_meta_link_and_standard_html5_elements :: proc(t: ^testing.T) {
	ok_src := `<script lang="ts">
	let query = $state("");
	let linkEl = $state<HTMLLinkElement | null>(null);
	let metaEl = $state<HTMLMetaElement | null>(null);
</script>

<svelte:head>
	<title>Page</title>
	<base href="https://example.com/" target="_blank" />
	<meta bind:this={metaEl} charset="utf-8" />
	<meta name="description" content="Svelte 5 meta test" />
	<meta property="og:title" content="OG Title" />
	<link bind:this={linkEl} rel="icon" href="/favicon.svg" type="image/svg+xml" />
	<link rel="stylesheet" href="/app.css" media="screen" crossorigin="anonymous" />
</svelte:head>

<search>
	<input type="search" bind:value={query} />
</search>
<address><data value="42">Forty-two</data></address>
<map name="m"><area shape="rect" coords="0,0,10,10" href="/go" alt="Go" /></map>
<object data="/doc.pdf" type="application/pdf" width="200" height="100"></object>
<embed src="/clip.svg" type="image/svg+xml" width="100" height="50" />
<ruby>漢<rt>かん</rt><rp>(</rp></ruby>
`
	{
		files := [1]program.Memory_File{{path = "/head/Ok.svelte", content = ok_src}}
		roots := [1]string{"/head/Ok.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in head/html5 test: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "<svelte:head> meta/link and standard HTML5 elements must typecheck cleanly")
	}

	// Negative: invalid attribute type on `<meta>` or `<link>` MUST fail!
	bad_src := `<svelte:head>
	<meta name={123} content="bad" />
</svelte:head>
`
	{
		files := [1]program.Memory_File{{path = "/head/Bad.svelte", content = bad_src}}
		roots := [1]string{"/head/Bad.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && res.has_errors, "invalid numeric `name` on <meta> must fail typecheck")
	}
}

@(test)
test_e2e_each_as_const_tuples_and_objects :: proc(t: ^testing.T) {
	// Bug Report #7 repro 1: `as const` tuple of tuples with array destructuring in `{#each}`
	tuple_src := `<script lang="ts">
	const rows = [["volume", "Master"], ["ui", "UI"]] as const;
	function takeKey(k: "volume" | "ui"): string { return k; }
	function takeLabel(l: "Master" | "UI"): string { return l; }
</script>
{#each rows as [key, label] (key)}
	<span>{takeKey(key)}: {takeLabel(label)}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/Tuple.svelte", content = tuple_src}}
		roots := [1]string{"/r7/Tuple.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in Tuple.svelte: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "Tuple.svelte as-const nested tuple #each must pass cleanly")
	}

	// Bug Report #7 repro 2: `as const` tuple of objects in `{#each}`
	rows_src := `<script lang="ts">
	const rows = [{ key: "volume", label: "Master" }, { key: "ui", label: "UI" }] as const;
	function takeKey(k: "volume" | "ui"): string { return k; }
	function takeLabel(l: "Master" | "UI"): string { return l; }
</script>
{#each rows as row (row.key)}
	<span>{takeKey(row.key)}: {takeLabel(row.label)}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/Rows.svelte", content = rows_src}}
		roots := [1]string{"/r7/Rows.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in Rows.svelte: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "Rows.svelte as-const object tuple #each must pass cleanly")
	}

	// Edge cases: empty `[] as const`, non-const tuple, and rest/optional tuple
	edge_src := `<script lang="ts">
	const empty = [] as const;
	const pair: [string, number] = ["a", 1];
	const restTup: readonly [string, ...number[]] = ["a", 1, 2];
	function takeUnion(v: string | number): string { return String(v); }
</script>
{#each empty as item}
	<span>{item}</span>
{/each}
{#each pair as val}
	<span>{takeUnion(val)}</span>
{/each}
{#each restTup as val}
	<span>{takeUnion(val)}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/Edges.svelte", content = edge_src}}
		roots := [1]string{"/r7/Edges.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		if !res.ok {
			for d in res.diags.items {
				testing.expect(t, false, fmt.tprintf("unexpected diag in Edges.svelte: code=%v tag=%s exp=%q found=%q", d.code, d.tag, d.expected, d.found))
			}
		}
		testing.expect(t, res.ok && !res.has_errors, "empty as-const, mutable tuple, and rest tuple #each must pass cleanly")
	}

	// Negative 1: wrong property access on `as const` row object MUST fail with `DIAG_T_PROPERTY_NOT_EXIST`!
	bad_prop_src := `<script lang="ts">
	const rows = [{ key: "volume", label: "Master" }, { key: "ui", label: "UI" }] as const;
</script>
{#each rows as row (row.key)}
	<span>{row.nonexistent}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/BadProp.svelte", content = bad_prop_src}}
		roots := [1]string{"/r7/BadProp.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_diag_code(&res.diags, diag.DIAG_T_PROPERTY_NOT_EXIST), "row.nonexistent on as-const tuple #each must emit DIAG_T_PROPERTY_NOT_EXIST")
	}

	// Negative 2: wrong type usage of destructured `as const` tuple binding MUST fail!
	bad_tuple_type_src := `<script lang="ts">
	const rows = [["volume", "Master"], ["ui", "UI"]] as const;
	function needNum(n: number): number { return n; }
</script>
{#each rows as [key, label] (key)}
	<span>{needNum(label)}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/BadTupleType.svelte", content = bad_tuple_type_src}}
		roots := [1]string{"/r7/BadTupleType.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_diag_code(&res.diags, diag.DIAG_T_ARG_NOT_ASSIGNABLE), "passing destructured string literal label to number param must fail")
	}

	// Negative 3: non-iterable `{#each notIterable as x}` MUST still error!
	bad_iter_src := `<script lang="ts">
	const notIterable = 42;
</script>
{#each notIterable as x}
	<span>{x}</span>
{/each}
`
	{
		files := [1]program.Memory_File{{path = "/r7/NotIterable.svelte", content = bad_iter_src}}
		roots := [1]string{"/r7/NotIterable.svelte"}
		res := check_svelte_memory(files[:], roots[:], default_svelte_check_options(), context.allocator)
		defer svelte_check_result_destroy(&res)
		testing.expect(t, !res.ok && _has_any_ts_error(&res.diags), "non-iterable #each must still emit a TS error")
	}
}
