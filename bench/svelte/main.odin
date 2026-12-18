#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import svelte "../../packages/svelte"

TARGET_CORPUS_BYTES :: 512 * 1024
WARMUP_ROUNDS       :: 3
TRIALS              :: 5
ITERS_PER_TRIAL     :: 8

Workload :: struct {
	name:           string,
	filename:       string,
	text:           string,
	expect_clean:   bool,
	iters:          int,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
	best_ms:     f64,
}

Workload_Summary :: struct {
	name:              string,
	bytes:             int,
	nodes:             u32,
	tpl_arena_x:       f64,
	full_arena_x:      f64,
	e2e_arena_x:       f64,
	template_only:     Trial_Stats,
	full_polyglot:     Trial_Stats,
	full_e2e_semantic: Trial_Stats,
}

@(require_results)
compute_trial_stats :: proc(durations_sec: [TRIALS]f64, bytes_per_iter: int, iters_per_trial: int) -> Trial_Stats {
	sorted := durations_sec
	slice.sort(sorted[:])
	best_sec := sorted[0]
	median_sec := sorted[TRIALS / 2]

	total_mb := (f64(bytes_per_iter) * f64(iters_per_trial)) / 1e6
	return Trial_Stats{
		median_mb_s = total_mb / median_sec,
		best_mb_s   = total_mb / best_sec,
		median_ms   = (median_sec * 1000.0) / f64(iters_per_trial),
		best_ms     = (best_sec * 1000.0) / f64(iters_per_trial),
	}
}

// -----------------------------------------------------------------------------
// 1. Realistic Svelte 5.61.1 Dashboard SFC (~512 KiB, TS runes + snippets + CSS)
// -----------------------------------------------------------------------------
@(require_results)
make_dashboard_svelte5_ts :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, `<script module lang="ts">
export interface ServiceMetric {
  id: string;
  service: string;
  region: string;
  p99Ms: number;
  errorRate: number;
  active: boolean;
}
export type SortField = 'service' | 'p99Ms' | 'errorRate';
</script>
<script lang="ts">
interface Props {
  title?: string;
  metrics: ServiceMetric[];
  onSelect?: (id: string) => void;
}
let { title = 'Mimir Telemetry', metrics, onSelect }: Props = $props();
let search = $state('');
let sortBy = $state<SortField>('p99Ms');
let selectedId = $state<string | null>(null);
let liveTick = $state(0);

const filtered = $derived(
  metrics
    .filter((m) => m.service.toLowerCase().includes(search.trim().toLowerCase()))
    .sort((a, b) => (sortBy === 'service' ? a.service.localeCompare(b.service) : b[sortBy] - a[sortBy]))
);
const healthyCount = $derived(filtered.filter((m) => m.active && m.errorRate < 0.01).length);
const statusPromise = $derived(Promise.resolve({ ok: healthyCount > 0, count: filtered.length }));

$effect(() => {
  if (selectedId && !filtered.some((m) => m.id === selectedId)) {
    selectedId = null;
  }
});

function pickService(id: string): void {
  selectedId = id;
  liveTick += 1;
  onSelect?.(id);
}
</script>

{#snippet metricCell<T>(label: string, val: T, alert: boolean)}
  <div class={{ cell: true, alert }} style="display: flex; align-items: center; gap: 6px">
    <span class="label">{label}</span>
    <strong class="value">{val}</strong>
  </div>
{/snippet}

<svelte:head>
  <title>{title} ({healthyCount}/{filtered.length})</title>
</svelte:head>

<main class="dashboard" style="display: grid; gap: 16px; padding: 20px">
  <header class="topbar" style="display: flex; justify-content: space-between; align-items: center">
    <h1>{title}</h1>
    <input bind:value={() => search, (v) => (search = v)} placeholder="Filter services..." />
  </header>
`)

	card := `  <section class={['card', { selected: selectedId !== null }]} {@attach tooltip('service-panel')}>
    {const ratio = filtered.length > 0 ? Math.round((healthyCount / filtered.length) * 100) : 100}
    {let expanded = $state(false)}
    <header class="card-head" style="display: flex; gap: 10px; align-items: center">
      <h2>Cluster Overview ({ratio}% healthy)</h2>
      <button type="button" class={{ toggle: true, active: expanded }} on:click|preventDefault={() => (expanded = !expanded)}>
        {expanded ? 'Collapse' : 'Expand'}
      </button>
    </header>
    {#if filtered.length > 0}
      <div class="grid" style="display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px">
        {#each filtered as { id, service, region, p99Ms, errorRate, active }, idx (id)}
          {@const hot = p99Ms > 120 || errorRate > 0.02}
          <article
            class={{ tile: true, hot, active }}
            class:picked={selectedId === id}
            style="padding: 12px; border-radius: 8px"
            style:opacity={active ? '1' : '0.6'}
            on:click|stopPropagation={() => pickService(id)}
          >
            <span class="badge">#{idx} {service} ({region})</span>
            {@render metricCell('p99', p99Ms, hot)}
            {@render metricCell('err', errorRate, errorRate > 0.02)}
          </article>
        {:else}
          <p class="empty">No matching services.</p>
        {/each}
      </div>
    {:else}
      {#await statusPromise}
        <p class="loading">Syncing cluster telemetry...</p>
      {:then summary}
        <p class="ready">Cluster ready: {summary.count} nodes (tick {liveTick})</p>
      {:catch err}
        <p class="error">Sync error: {err}</p>
      {/await}
    {/if}
  </section>
`
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 2048 {
		strings.write_string(&sb, card)
	}

	strings.write_string(&sb, `</main>
<style>
  :global(:root) {
    --bg: #0b1020;
    --surface: #111827;
    --border: #1e293b;
    --accent: #38bdf8;
    --warn: #f59e0b;
  }
  .dashboard {
    background: var(--bg);
    color: #e2e8f0;
    font-family: system-ui, sans-serif;
    & > .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 16px;
      & .tile {
        border: 1px solid var(--border);
        transition: border-color 120ms ease;
        &:hover { border-color: var(--accent); }
        &.hot { border-color: var(--warn); }
      }
    }
  }
  :global(.dark) .dashboard .label { color: #94a3b8; font-size: 0.75rem; }
  @media (width <= 48rem) {
    .dashboard { padding: 10px; }
  }
</style>
`)
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 2. Template-Heavy Svelte 5 SFC (~512 KiB, markup + control flow + directives)
// -----------------------------------------------------------------------------
@(require_results)
make_template_heavy_svelte :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, `<script lang="ts">
let rows = $state([{ id: 1, name: 'alpha', flag: true, score: 98 }]);
let active = $state(0);
let filter = $state('');
</script>
{#snippet rowBadge(name: string, score: number)}
  <span class={{ badge: true, high: score > 90 }}>{name}: {score}</span>
{/snippet}
<div class="sheet">
`)

	unit := `  {#key active}
    <section class={['group', { open: active >= 0 }]} {@attach observeResize(active)} transition:fade|global={{ duration: 100 }}>
      {const title = 'Group ' + active}
      {let localOpen = $state(true)}
      {#if localOpen && rows.length > 0}
        <ul class="list" use:keyboardNav={{ wrap: true }}>
          {#each rows as { id, name, flag, score }, i (id)}
            {@const weighted = score * (i + 1)}
            <li
              class:active={active === id}
              class:flagged={flag}
              style:order={i}
              on:click|preventDefault|stopPropagation={() => (active = id)}
              animate:flip={{ duration: 150 }}
            >
              <input type="text" bind:value={filter} />
              {@render rowBadge(name, weighted)}
              <span>{title} - {flag ? 'ON' : 'OFF'}</span>
            </li>
          {:else}
            <li>No rows available</li>
          {/each}
        </ul>
      {:else if filter.length > 0}
        <p>Filtered out: {filter}</p>
      {:else}
        {#await Promise.resolve(rows.length) then count}
          <p>Count: {count}</p>
        {:catch err}
          <p>Err: {err}</p>
        {/await}
      {/if}
    </section>
  {/key}
`
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 64 {
		strings.write_string(&sb, unit)
	}
	strings.write_string(&sb, "</div>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 3. Script + Style Heavy Polyglot Svelte 5 SFC (~512 KiB: ~240KB TS + ~240KB CSS)
// -----------------------------------------------------------------------------
@(require_results)
make_script_style_heavy_svelte :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, "<script lang=\"ts\">\n")
	strings.write_string(&sb, `export interface PipelineNode<T> {
  id: string;
  stage: 'lex' | 'parse' | 'analyze' | 'emit';
  payload: T;
  cost: number;
}
let totalProcessed = $state(0);
let activeStage = $state<'lex' | 'parse' | 'analyze' | 'emit'>('parse');
`)

	ts_chunk := `function computeBatchScore<T extends { cost: number }>(items: readonly PipelineNode<T>[], weight: number): number {
  let sum = 0;
  let peak = 0;
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    const scaled = item.cost * weight + (item.stage === 'parse' ? 2.5 : 1.0);
    sum += scaled;
    if (scaled > peak) {
      peak = scaled;
    }
  }
  return items.length > 0 ? (sum / items.length) + peak * 0.25 : 0;
}
async function syncStageMetrics(endpoint: string, batch: readonly number[]): Promise<number> {
  const normalized = batch.map((v, idx) => (v > 0 ? v + idx : 0));
  const acc = normalized.reduce((a, b) => a + b, 0);
  return endpoint.length > 0 ? acc : 0;
}
`
	half_target := TARGET_CORPUS_BYTES / 2 - 4096
	for i := 0; strings.builder_len(sb) < half_target; i += 1 {
		strings.write_string(&sb, "const _batch_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = $derived(totalProcessed + ")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ");\n")
		strings.write_string(&sb, ts_chunk)
	}

	strings.write_string(&sb, "</script>\n")
	strings.write_string(&sb, `<main class="polyglot-root" style="display: grid; gap: 1rem; padding: 1.5rem">
  <h1>Polyglot Compiler Workbench ({activeStage}: {totalProcessed})</h1>
  {#if totalProcessed >= 0}
    <section class="panel" style="display: flex; gap: 12px; align-items: center">
      <button type="button" on:click={() => (totalProcessed += 1)}>Run Stage</button>
    </section>
  {/if}
</main>
<style>
`)

	for i := 0; strings.builder_len(sb) < TARGET_CORPUS_BYTES - 128; i += 1 {
		strings.write_string(&sb, "@media (width >= 40rem) {\n  .panel-")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " {\n    --gap: calc(0.5rem + 4px);\n    display: grid;\n    gap: var(--gap);\n")
		strings.write_string(&sb, "    background: oklch(22% 0.03 260 / 95%);\n    border: 1px solid #1e293b;\n")
		strings.write_string(&sb, "    & > .title { font-weight: 700; color: #f8fafc; }\n")
		strings.write_string(&sb, "    & :global(.badge) { padding: 2px 8px; border-radius: 999px; }\n  }\n}\n")
	}

	strings.write_string(&sb, "</style>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 4. Pathological Malformed Svelte (~512 KiB, linear O(N) recovery verification)
// -----------------------------------------------------------------------------
@(require_results)
make_pathological_malformed_svelte :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	// Deeply nested unclosed blocks/tags + mismatched closings + broken expressions/comments.
	for _ in 0 ..< 160 {
		strings.write_string(&sb, "{#if a}{#each xs as x}<div><span>")
	}
	unit := `<div a=1"2 class={{ broken: 1 bind: on:|><span>{#if x}{:else if }{:then y}</bogus>{/await}{/snippet}` +
		`<!-- bad comment <p>{a + {b}</div></span>{/each}{/if}<123 <>` + "\n"
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		strings.write_string(&sb, unit)
	}
	return strings.to_string(sb)
}

@(require_results)
run_workload :: proc(w: Workload) -> Workload_Summary {
	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, w.filename, w.text, desc)
	assert(sf_err == nil)
	defer source.destroy(&sf)

	ar: arena.Arena
	assert(arena.init(&ar, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 64 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&ar)

	tpl_opts := svelte.Parse_Options{
		allow_async         = true,
		loose               = false,
		parse_scripts       = false,
		parse_styles        = false,
		parse_inline_styles = false,
	}
	full_opts := svelte.SVELTE_OPTIONS_DEFAULT

	summary := Workload_Summary{
		name  = w.name,
		bytes = len(w.text),
	}
	checksum: u64

	// 1. svelte:template_only warmup, arena ratio & trials
	tpl_arena_bytes: uint
	for round in 0 ..< WARMUP_ROUNDS {
		res := svelte.parse(&ar, &sf, nil, tpl_opts)
		if res.oom_hit || res.doc == nil {
			fmt.eprintf("ERROR: workload %s failed template_only parse (oom=%v)\n", w.name, res.oom_hit)
			os.exit(1)
		}
		if w.expect_clean && res.has_errors {
			fmt.eprintf("ERROR: workload %s had unexpected template_only parse errors\n", w.name)
			os.exit(1)
		}
		if round == 0 {
			summary.nodes = res.doc.node_count
			tpl_arena_bytes = arena.total_used(&ar)
		}
		checksum ~= u64(res.doc.node_count)
		arena.reset(&ar)
	}
	summary.tpl_arena_x = f64(tpl_arena_bytes) / f64(len(w.text))

	tpl_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := svelte.parse(&ar, &sf, nil, tpl_opts)
			checksum ~= u64(res.doc.node_count)
			arena.reset(&ar)
		}
		tpl_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.template_only = compute_trial_stats(tpl_trials, len(w.text), w.iters)

	// 2. svelte:full_polyglot warmup, arena ratio & trials
	full_arena_bytes: uint
	for round in 0 ..< WARMUP_ROUNDS {
		res := svelte.parse(&ar, &sf, nil, full_opts)
		if res.oom_hit || res.doc == nil {
			fmt.eprintf("ERROR: workload %s failed full_polyglot parse (oom=%v)\n", w.name, res.oom_hit)
			os.exit(1)
		}
		if w.expect_clean && res.has_errors {
			fmt.eprintf("ERROR: workload %s had unexpected full_polyglot parse errors\n", w.name)
			os.exit(1)
		}
		if round == 0 {
			full_arena_bytes = arena.total_used(&ar)
		}
		checksum ~= u64(res.doc.node_count)
		arena.reset(&ar)
	}
	summary.full_arena_x = f64(full_arena_bytes) / f64(len(w.text))

	full_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := svelte.parse(&ar, &sf, nil, full_opts)
			checksum ~= u64(res.doc.node_count)
			arena.reset(&ar)
		}
		full_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.full_polyglot = compute_trial_stats(full_trials, len(w.text), w.iters)

	// 3. svelte:full_e2e_semantic (parse + semantic.analyze: runes + CSS semantic + scoped CSS matching)
	e2e_arena_bytes: uint
	for round in 0 ..< WARMUP_ROUNDS {
		res := svelte.parse(&ar, &sf, nil, full_opts)
		if res.oom_hit || res.doc == nil {
			fmt.eprintf("ERROR: workload %s failed full_e2e_semantic parse (oom=%v)\n", w.name, res.oom_hit)
			os.exit(1)
		}
		sem := svelte.analyze(&ar, res.doc, &sf, nil, svelte.SVELTE_SEMANTIC_OPTIONS_DEFAULT)
		if sem.oom_hit || sem.model == nil {
			fmt.eprintf("ERROR: workload %s failed full_e2e_semantic analyze (oom=%v)\n", w.name, sem.oom_hit)
			os.exit(1)
		}
		if round == 0 {
			e2e_arena_bytes = arena.total_used(&ar)
		}
		checksum ~= u64(res.doc.node_count) ~ u64(len(sem.model.runes))
		arena.reset(&ar)
	}
	summary.e2e_arena_x = f64(e2e_arena_bytes) / f64(len(w.text))

	e2e_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := svelte.parse(&ar, &sf, nil, full_opts)
			sem := svelte.analyze(&ar, res.doc, &sf, nil, svelte.SVELTE_SEMANTIC_OPTIONS_DEFAULT)
			checksum ~= u64(res.doc.node_count) ~ u64(len(sem.model.runes) if sem.model != nil else 0)
			arena.reset(&ar)
		}
		e2e_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.full_e2e_semantic = compute_trial_stats(e2e_trials, len(w.text), w.iters)

	if checksum == 0xFFFFFFFFFFFFFFFF {
		fmt.eprintln("unreachable", checksum)
	}
	return summary
}

main :: proc() {
	corpus_arena: arena.Arena
	assert(arena.init(&corpus_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 2 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&corpus_arena)

	ca := arena.allocator(&corpus_arena)

	workloads := [4]Workload{
		{
			name         = "dashboard_svelte5_ts",
			filename     = "Dashboard.svelte",
			text         = make_dashboard_svelte5_ts(ca),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "template_heavy_svelte",
			filename     = "TemplateHeavy.svelte",
			text         = make_template_heavy_svelte(ca),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "script_style_heavy_svelte",
			filename     = "ScriptStyleHeavy.svelte",
			text         = make_script_style_heavy_svelte(ca),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "pathological_malformed_svelte",
			filename     = "Malformed.svelte",
			text         = make_pathological_malformed_svelte(ca),
			expect_clean = false,
			iters        = ITERS_PER_TRIAL,
		},
	}

	fmt.println("=========================================================================================================================================================================")
	fmt.println(" mimir_svelte Benchmark Suite (-o:speed, 5 trials, Median & Best-of-5 MB/s, ArenaX)")
	fmt.println("=========================================================================================================================================================================")
	fmt.printf(
		"%-30s %7s %7s | %10s %10s %7s | %10s %10s %7s | %10s %10s %7s\n",
		"Workload",
		"Size",
		"Nodes",
		"Tpl Med",
		"Tpl Best",
		"TplX",
		"Full Med",
		"Full Best",
		"FullX",
		"E2E Med",
		"E2E Best",
		"E2EX",
	)
	fmt.println("-------------------------------------------------------------------------------------------------------------------------------------------------------------------------")

	for w in workloads {
		s := run_workload(w)
		fmt.printf(
			"%-30s %5.1fKB %7d | %7.1fMB/s %7.1fMB/s %6.2fx | %7.1fMB/s %7.1fMB/s %6.2fx | %7.1fMB/s %7.1fMB/s %6.2fx\n",
			s.name,
			f64(s.bytes) / 1024.0,
			s.nodes,
			s.template_only.median_mb_s,
			s.template_only.best_mb_s,
			s.tpl_arena_x,
			s.full_polyglot.median_mb_s,
			s.full_polyglot.best_mb_s,
			s.full_arena_x,
			s.full_e2e_semantic.median_mb_s,
			s.full_e2e_semantic.best_mb_s,
			s.e2e_arena_x,
		)
	}
	fmt.println("=========================================================================================================================================================================")
}
