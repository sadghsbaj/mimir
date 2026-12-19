#+vet explicit-allocators
package bench_svelte_check

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"

Generated_Svelte_App :: struct {
	files:       []program.Memory_File,
	roots:       []string,
	owned_strs:  [dynamic]string,
	total_bytes: int,
	total_lines: int,
}

@(private = "file")
_destroy_app :: proc(app: ^Generated_Svelte_App, alloc: mem.Allocator) {
	for s in app.owned_strs {
		delete(s, alloc)
	}
	delete(app.owned_strs)
	delete(app.files, alloc)
	delete(app.roots, alloc)
	app^ = {}
}

@(private = "file", require_results)
_count_lines :: proc "contextless" (s: string) -> int {
	lines := 1
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			lines += 1
		}
	}
	return lines
}

@(private = "file", require_results)
_read_vm_hwm_kib :: proc(alloc: mem.Allocator) -> f64 {
	when ODIN_OS == .Linux {
		data, err := os.read_entire_file("/proc/self/status", alloc)
		if err != nil {
			return 0
		}
		defer delete(data, alloc)
		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, "VmHWM:") {
				rest := strings.trim_space(line[6:])
				fields := strings.fields(rest, alloc)
				defer delete(fields, alloc)
				if len(fields) > 0 {
					if v, ok := strconv.parse_f64(fields[0]); ok {
						return v
					}
				}
			}
		}
	}
	_ = alloc
	return 0
}

// Generate a realistic Svelte 5 + TypeScript app:
// - File 0: shared.ts (domain interfaces, discriminated unions, helpers)
// - File 1: state.svelte.ts (Svelte 5 runes module with $state + $derived)
// - File 2: GenericList.svelte (<script lang="ts" generics="T extends Item"> + Snippet<[T]>)
// - Files 3..N-1: interconnected Svelte 5 components ($props, $bindable, $state, $derived,
//   $effect, {#if} CFA narrowing, {#each}, {#await}, {#snippet}, {@render}, {const}, scoped CSS)
@(private = "file", require_results)
_generate_svelte5_app :: proc(file_count: int, alloc: mem.Allocator) -> Generated_Svelte_App {
	n := max(file_count, 4)
	app: Generated_Svelte_App
	app.files, _ = make([]program.Memory_File, n, alloc)
	app.roots, _ = make([]string, n, alloc)
	app.owned_strs, _ = make([dynamic]string, 0, n * 2, alloc)

	shared_path := strings.clone("/bench/shared.ts", alloc)
	shared_src := strings.clone(`export interface Item {
	readonly id: number;
	label: string;
	score: number;
	active: boolean;
}

export type Status =
	| { kind: "idle" }
	| { kind: "ready"; count: number }
	| { kind: "error"; message: string };

export function formatScore(item: Item): string {
	return item.label + ":" + item.score.toFixed();
}

export function describeStatus(s: Status): string {
	switch (s.kind) {
		case "idle":
			return "idle";
		case "ready":
			return "ready:" + s.count.toFixed();
		case "error":
			return "err:" + s.message;
	}
}
`, alloc)
	_, _ = append(&app.owned_strs, shared_path, shared_src)
	app.files[0] = program.Memory_File{path = shared_path, content = shared_src}
	app.roots[0] = shared_path
	app.total_bytes += len(shared_src)
	app.total_lines += _count_lines(shared_src)

	state_path := strings.clone("/bench/state.svelte.ts", alloc)
	state_src := strings.clone(`import type { Item } from "./shared";

export function createSelection(initial: Item[]) {
	let items = $state(initial);
	let activeCount = $derived(items.filter((it) => it.active).length);
	return {
		get items() { return items; },
		get activeCount() { return activeCount; },
		add(item: Item) { items = [...items, item]; },
	};
}
`, alloc)
	_, _ = append(&app.owned_strs, state_path, state_src)
	app.files[1] = program.Memory_File{path = state_path, content = state_src}
	app.roots[1] = state_path
	app.total_bytes += len(state_src)
	app.total_lines += _count_lines(state_src)

	list_path := strings.clone("/bench/GenericList.svelte", alloc)
	list_src := strings.clone(`<script lang="ts" generics="T extends { id: number }">
	import type { Snippet } from "svelte";

	interface Props {
		items: T[];
		row: Snippet<[item: T]>;
		emptyLabel?: string;
	}

	let { items, row, emptyLabel = "none" }: Props = $props();
</script>

<ul class="list">
	{#each items as item (item.id)}
		<li class="row">{@render row(item)}</li>
	{:else}
		<li class="empty">{emptyLabel}</li>
	{/each}
</ul>

<style>
	.list { list-style: none; padding: 0; }
	.row { margin: 0.25rem 0; }
	.empty { opacity: 0.6; }
</style>
`, alloc)
	_, _ = append(&app.owned_strs, list_path, list_src)
	app.files[2] = program.Memory_File{path = list_path, content = list_src}
	app.roots[2] = list_path
	app.total_bytes += len(list_src)
	app.total_lines += _count_lines(list_src)

	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	defer strings.builder_destroy(&sb)

	for i in 3 ..< n {
		path := fmt.aprintf("/bench/Comp%03d.svelte", i, allocator = alloc)
		strings.builder_reset(&sb)

		has_prev := i > 3
		fmt.sbprint(&sb, "<script module lang=\"ts\">\n")
		fmt.sbprintf(&sb, "\texport const COMP_ID_%d = %d;\n", i, i)
		fmt.sbprint(&sb, "</script>\n\n<script lang=\"ts\">\n")
		fmt.sbprint(&sb, "\timport type { Snippet } from \"svelte\";\n")
		fmt.sbprint(&sb, "\timport type { Item, Status } from \"./shared\";\n")
		fmt.sbprint(&sb, "\timport { describeStatus, formatScore } from \"./shared\";\n")
		fmt.sbprint(&sb, "\timport { createSelection } from \"./state.svelte\";\n")
		fmt.sbprint(&sb, "\timport GenericList from \"./GenericList.svelte\";\n")
		if has_prev {
			fmt.sbprintf(&sb, "\timport PrevComp from \"./Comp%03d.svelte\";\n", i - 1)
		}
		fmt.sbprint(&sb, `
	interface Props {
		title: string;
		items: Item[];
		selected?: string;
		status?: Status;
		footer?: Snippet<[count: number]>;
	}

	let {
		title,
		items,
		selected = $bindable(""),
		status = { kind: "idle" } as Status,
		footer,
	}: Props = $props();

	const sel = createSelection(items);
	let counter = $state(0);
	let doubled = $derived(counter * 2);
	let summary = $derived.by(() => describeStatus(status) + ":" + doubled.toFixed());
	let focusedItem: Item | null = $state(null);

	$effect(() => {
		const n: number = sel.activeCount + doubled;
		void n;
	});

	export function reset(): void {
		counter = 0;
	}

	function onBump(e: MouseEvent): void {
		void e.clientX;
		counter += 1;
	}

	const asyncNote = Promise.resolve("synced");
</script>

{#snippet badge(text: string)}
	<span class="badge">{text}</span>
{/snippet}

<section class="card">
	<header class="head">
		<h2>{title} ({summary})</h2>
		{@render badge(selected)}
	</header>

	{#if focusedItem !== null}
		<p class="focused">{formatScore(focusedItem)}</p>
	{/if}

	<GenericList items={sel.items}>
		{#snippet row(it)}
			{const label = formatScore(it)}
			<span class="item">{label}</span>
		{/snippet}
	</GenericList>

	{#await asyncNote then note}
		<p class="note">{note.toUpperCase()}</p>
	{/await}

	<button class="btn" onclick={onBump}>Bump {counter}</button>
	{@render footer?.(sel.activeCount)}
`)
		if has_prev {
			fmt.sbprint(&sb, "\t<PrevComp title={title} items={items} bind:selected={selected} />\n")
		}
		fmt.sbprint(&sb, `</section>

<style>
	.card { padding: 1rem; border: 1px solid #ddd; }
	.head { display: flex; gap: 0.5rem; }
	.badge { font-weight: 600; }
	.focused { color: #059669; }
	.item { font-family: monospace; }
	.note { font-size: 0.875rem; }
	.btn { cursor: pointer; }
</style>
`)

		src := strings.clone(strings.to_string(sb), alloc)
		_, _ = append(&app.owned_strs, path, src)
		app.files[i] = program.Memory_File{path = path, content = src}
		app.roots[i] = path
		app.total_bytes += len(src)
		app.total_lines += _count_lines(src)
	}
	return app
}

@(private = "file")
_write_fixture_to_disk :: proc(dir: string, count: int, alloc: mem.Allocator) {
	app := _generate_svelte5_app(count, alloc)
	defer _destroy_app(&app, alloc)

	src_dir, _ := filepath.join({dir, "src"}, alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	for f in app.files {
		rel := strings.trim_prefix(f.path, "/bench/")
		out_path, _ := filepath.join({src_dir, rel}, alloc)
		defer delete(out_path, alloc)
		_ = os.write_entire_file(out_path, f.content)
	}

	tc_path, _ := filepath.join({dir, "tsconfig.json"}, alloc)
	defer delete(tc_path, alloc)
	_ = os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "skipLibCheck": true,
    "noEmit": true
  },
  "include": ["src/**/*"]
}
`)

	fmt.printf("Wrote %d svelte5 fixture (%d files, %d LOC, %.1f KB) to %s\n",
		count, len(app.files), app.total_lines, f64(app.total_bytes) / 1024.0, dir)
}

@(private = "file")
_run_one_shot_tsconfig :: proc(tc_path: string, lib_dir: string, print_diags: bool, alloc: mem.Allocator) {
	opts := svelte_check.default_svelte_check_options()
	if len(lib_dir) > 0 {
		opts.load.lib_dir = lib_dir
		opts.load.use_builtin_prelude = false
	}

	t0 := time.tick_now()
	res := svelte_check.check_svelte_tsconfig(tc_path, opts, alloc)
	total_ms := time.duration_milliseconds(time.tick_since(t0))

	rss_mib := _read_vm_hwm_kib(alloc) / 1024.0
	file_cnt := program.program_file_count(res.prog)
	diag_cnt := len(res.diags.items)
	fmt.printf("mimir-svelte-check: files=%d (checked=%d, workers=%d) total=%.2fms diags=%d rss=%.1fMiB\n",
		file_cnt, res.stats.files_checked, res.stats.workers_used, total_ms, diag_cnt, rss_mib)
	if print_diags {
		for d in res.diags.items {
			path, text, ok := svelte_check.svelte_original_source(res.prog, d.source_id)
			snip := ""
			if ok && int(d.span.end) <= len(text) && d.span.start <= d.span.end {
				snip = text[d.span.start:d.span.end]
			}
			fmt.printf("  [%v] %s %s (%d..%d) snip=%q expected=%q found=%q\n",
				d.code, d.tag, path, d.span.start, d.span.end, snip, d.expected, d.found)
		}
	}

	exit_code := 0 if res.ok else 1
	os.exit(exit_code)
}

@(private = "file")
_bench_memory_case :: proc(label: string, count: int, iters: int, alloc: mem.Allocator) {
	app := _generate_svelte5_app(count, alloc)
	defer _destroy_app(&app, alloc)

	opts_1t := svelte_check.default_svelte_check_options()
	opts_1t.pool.worker_count = 1

	opts_mt := svelte_check.default_svelte_check_options()
	opts_mt.pool.worker_count = 0

	// Warmup.
	w := svelte_check.check_svelte_memory(app.files, app.roots, opts_mt, alloc)
	svelte_check.svelte_check_result_destroy(&w)

	best_1t := max(f64)
	diags_1t := 0
	for _ in 0 ..< iters {
		t0 := time.tick_now()
		r := svelte_check.check_svelte_memory(app.files, app.roots, opts_1t, alloc)
		dt := time.duration_milliseconds(time.tick_since(t0))
		diags_1t = len(r.diags.items)
		svelte_check.svelte_check_result_destroy(&r)
		if dt < best_1t {
			best_1t = dt
		}
	}

	best_mt := max(f64)
	diags_mt := 0
	workers := 0
	for _ in 0 ..< iters {
		t0 := time.tick_now()
		r := svelte_check.check_svelte_memory(app.files, app.roots, opts_mt, alloc)
		dt := time.duration_milliseconds(time.tick_since(t0))
		diags_mt = len(r.diags.items)
		workers = r.stats.workers_used
		svelte_check.svelte_check_result_destroy(&r)
		if dt < best_mt {
			best_mt = dt
		}
	}

	mb := f64(app.total_bytes) / (1000.0 * 1000.0)
	mb_s := mb / (best_mt / 1000.0) if best_mt > 0 else 0
	loc_s := f64(app.total_lines) / (best_mt / 1000.0) if best_mt > 0 else 0
	speedup := best_1t / best_mt if best_mt > 0 else 1.0

	fmt.printf("%-14s | %4d files (%6d LOC, %6.1f KB) | E2E 1T: %7.2f ms | E2E %dT: %7.2f ms (%4.2fx) | %6.1f MB/s | %8.0f LOC/s | diags=%d/%d\n",
		label, len(app.files), app.total_lines, f64(app.total_bytes) / 1024.0,
		best_1t, workers, best_mt, speedup, mb_s, loc_s, diags_1t, diags_mt)
}

main :: proc() {
	alloc := context.allocator
	args := os.args

	if len(args) >= 3 && args[1] == "--write-fixture" {
		dir := args[2]
		count := 100
		if len(args) >= 4 {
			if parsed, ok := strconv.parse_int(args[3]); ok && parsed >= 4 {
				count = parsed
			}
		}
		_write_fixture_to_disk(dir, count, alloc)
		return
	}

	if len(args) >= 3 && args[1] == "--check-tsconfig" {
		tc_path := args[2]
		lib_dir := ""
		print_diags := false
		for a in args[3:] {
			if a == "--print-diags" {
				print_diags = true
			} else if len(lib_dir) == 0 {
				lib_dir = a
			}
		}
		_run_one_shot_tsconfig(tc_path, lib_dir, print_diags, alloc)
		return
	}

	fmt.println("=== MIMIR SVELTE 5 CHECK BENCHMARK (-o:speed) ===")
	_bench_memory_case("svelte_24", 24, 5, alloc)
	_bench_memory_case("svelte_100", 100, 3, alloc)
	_bench_memory_case("svelte_500", 500, 2, alloc)
	fmt.printf("Peak RSS (VmHWM): %.2f MiB\n", _read_vm_hwm_kib(alloc) / 1024.0)
}
