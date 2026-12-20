#+vet explicit-allocators
package main

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import mimir_fmt "../../packages/fmt"
import ir "mimir_fmt:ir"
import workspace "../../packages/workspace"

WARMUP_ROUNDS :: 2
TIMED_ROUNDS :: 7

Workload_Spec :: struct {
	name:         string,
	dialect_name: string,
	kind:         workspace.File_Kind,
	text:         string,
}

Workload_Result :: struct {
	name:         string,
	dialect_name: string,
	input_bytes:  int,
	output_bytes: int,
	median_ms:    f64,
	min_ms:       f64,
	median_mb_s:  f64,
	arena_mib:    f64,
	idempotent:   bool,
}

@(private = "file")
_write_template_with_id :: proc(sb: ^strings.Builder, tmpl: string, id_str: string) {
	rem := tmpl
	for {
		pos := strings.index(rem, "__ID__")
		if pos < 0 {
			strings.write_string(sb, rem)
			return
		}
		strings.write_string(sb, rem[:pos])
		strings.write_string(sb, id_str)
		rem = rem[pos + 6:]
	}
}

@(private = "file", require_results)
_generate_repeated :: proc(
	preamble: string,
	chunk: string,
	epilogue: string,
	target_bytes: int,
	alloc: mem.Allocator,
) -> string {
	sb, _ := strings.builder_make_len_cap(0, target_bytes + len(chunk) + len(epilogue) + 256, alloc)
	strings.write_string(&sb, preamble)

	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < target_bytes {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		_write_template_with_id(&sb, chunk, id_str)
		idx += 1
	}

	strings.write_string(&sb, epilogue)
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 1. JavaScript (~320 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_js :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `// Mimir formatter benchmark: realistic ES2022 JavaScript
export const FORMAT_BENCH_VERSION = '2026.12'

`
	chunk := `/** Pipeline worker #__ID__ with async batching and retry policy. */
export class WorkerPipeline___ID__ {
  #queue = new Map()
  static maxRetries = 4
  constructor(config = { timeout: 5000, concurrency: 8, region: 'eu-central-1', retryBackoffMs: 125 }) {
    this.config = { ...config, workerId: 'worker___ID__' }
  }
  async executeBatch(items, options = { strict: true, dryRun: false, traceId: 'trace-__ID__' }) {
    const results = [];
    for (const [index, entry] of items.entries()) {
      const normalized = { id: entry.id ?? index, score: Math.round((entry.weight || 1) * 100) / 100, tags: ['tier-1', 'worker-__ID__', options.traceId] }
      if (normalized.score > 0 && !options.dryRun) {
        this.#queue.set(normalized.id, normalized)
        results.push(await Promise.resolve({ ok: true, item: normalized, attempt: 1 }))
      } else {
        results.push({ ok: false, skipped: true, reason: options.strict ? 'invalid-score' : 'dry-run' })
      }
    }
    return { worker: 'worker___ID__', count: results.length, completedAt: '2026-12-20T12:00:00Z', results }
  }
}

export function summarizeWorker___ID__(payload, filterFn = (x) => x.ok && x.item.score >= 10) {
  const passed = payload.results.filter(filterFn).map((entry, i) => ({ idx: i, id: entry.item.id, label: ` + "`worker-__ID__:${entry.item.id}`" + ` }))
  return { total: payload.count, passed: passed.length, items: passed }
}

`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 2. TypeScript (~320 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_ts :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `// Mimir formatter benchmark: realistic TypeScript with generics & unions
export type TelemetryLevel = 'debug' | 'info' | 'warn' | 'error'

`
	chunk := `export interface ServiceConfig___ID__<TMetadata extends Record<string, unknown> = Record<string, string>> {
  readonly serviceId: string
  readonly endpoint: string
  readonly timeoutMs: number
  readonly level: TelemetryLevel
  readonly metadata: TMetadata
  readonly retries?: { maxAttempts: number; backoffMs: number; jitter: boolean }
}

export type ServiceOutcome___ID__<T> =
  | { readonly ok: true; readonly value: T; readonly latencyMs: number; readonly cached: boolean }
  | { readonly ok: false; readonly code: string; readonly message: string; readonly retryable: boolean }

export class TelemetryClient___ID__<TState extends { id: string; score: number }> {
  private readonly records: Map<string, TState> = new Map()
  public constructor(private readonly config: ServiceConfig___ID__) {}
  public upsert(record: TState, tags: readonly string[] = ['core', 'svc-__ID__']): ServiceOutcome___ID__<TState> {
    if (record.score < 0 || tags.length === 0) {
      return { ok: false, code: 'ERR_INVALID_RECORD', message: 'score must be non-negative', retryable: false }
    }
    const merged: TState = { ...record, score: Math.min(record.score, 1000) }
    this.records.set(merged.id, merged)
    return { ok: true, value: merged, latencyMs: 1.25, cached: this.records.size > 16 }
  }
  public snapshot(): ReadonlyArray<readonly [string, TState]> {
    return Array.from(this.records.entries()).sort(([a], [b]) => a.localeCompare(b))
  }
}

`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 3. TSX (~320 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_tsx :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `// Mimir formatter benchmark: realistic React TSX components
export interface CardMetric { id: string; label: string; value: number; trend: 'up' | 'down' | 'flat' }

`
	chunk := `export interface PanelProps___ID__ {
  title: string
  subtitle?: string
  metrics: readonly CardMetric[]
  highlighted?: boolean
  onSelect: (id: string, index: number) => void
}

export function MetricPanel___ID__({ title, subtitle, metrics, highlighted = false, onSelect }: PanelProps___ID__) {
  const total = metrics.reduce((acc, item) => acc + item.value, 0)
  return (
    <section className={highlighted ? 'panel panel-highlighted' : 'panel'} data-panel-id="panel-__ID__" aria-label={title}>
      <header className="panel-header">
        <h2 className="panel-title">{title}</h2>
        {subtitle ? <p className="panel-subtitle">{subtitle}</p> : null}
        <span className="panel-total" data-total={total}>Total: {total}</span>
      </header>
      <ul className="metric-list">
        {metrics.map((metric, idx) => (
          <li key={metric.id} className="metric-row" data-trend={metric.trend}>
            <button type="button" className="metric-btn" onClick={() => onSelect(metric.id, idx)}>
              <span className="metric-label">{metric.label}</span>
              <strong className="metric-value">{metric.value}</strong>
            </button>
          </li>
        ))}
      </ul>
    </section>
  )
}

`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 4. CSS (~300 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_css :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `/* Mimir formatter benchmark: modern CSS with layers, container queries, nesting */
@layer reset, tokens, components;
:root{--hue:245;--primary:oklch(62% 0.19 var(--hue));--ink:oklch(18% 0.02 var(--hue));--space:0.25rem}

`
	chunk := `/* Component block #__ID__ */
@layer components {
.card-__ID__{container-type:inline-size;container-name:card-__ID__;display:grid;gap:calc(var(--space) * 4);padding:1rem 1.25rem;border:1px solid oklch(82% 0.02 var(--hue) / 60%);border-radius:0.75rem;color:var(--ink);background:oklch(98% 0.01 var(--hue))}
.card-__ID__:is(:hover,:focus-within){border-color:var(--primary);box-shadow:0 4px 18px oklch(25% 0.05 var(--hue) / 16%)}
@container card-__ID__ (inline-size >= 36rem) {
.card-__ID__ > .card-__ID__-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:1.25rem}
}
@media (prefers-reduced-motion: reduce) {
.card-__ID__{transition:none;animation:none}
}
}

`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 5. HTML5 with embedded <style> and <script> (~240 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_html :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mimir HTML5 Formatter Benchmark</title>
<style>
:root{--brand:#2563eb;--ink:#0f172a}
body{margin:0;font-family:system-ui,sans-serif;color:var(--ink)}
.section-card{display:grid;gap:0.75rem;padding:1rem;border:1px solid #cbd5e1;border-radius:8px}
</style>
</head>
<body>
<main id="app" data-theme="light">
`
	chunk := `<!-- Section #__ID__ -->
<section class="section-card" id="sec-__ID__" data-index="__ID__">
<header class="section-header"><h2>Release Cluster #__ID__</h2><p>Status: <strong>healthy</strong> in <a href="https://example.test/cluster/__ID__" rel="noopener">eu-central-1</a> with <code>v2026.12.__ID__</code>.</p></header>
<div class="metrics-grid"><article class="metric"><h3>Throughput</h3><p>420.5 MB/s</p></article><article class="metric"><h3>Latency</h3><p>1.14 ms</p></article></div>
<form action="/api/clusters/__ID__" method="post"><label for="note-__ID__">Note</label><input id="note-__ID__" name="note" type="text" value="ready" required><button type="submit">Update</button></form>
</section>
`
	epilogue := `<script>
const clusters = document.querySelectorAll('.section-card')
for (const el of clusters) { el.dataset.hydrated = 'true' }
</script>
</main>
</body>
</html>
`
	return _generate_repeated(preamble, chunk, epilogue, target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 6. Svelte 5 with runes <script lang="ts"> & <style> (~240 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_svelte :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `<script lang="ts">
interface NodeItem { id: number; name: string; active: boolean; load: number }
let { title = 'Cluster Monitor', initialLimit = 25 }: { title?: string; initialLimit?: number } = $props()
let query = $state('')
let limit = $state(initialLimit)
let items = $state<NodeItem[]>([{ id: 1, name: 'alpha', active: true, load: 0.42 }, { id: 2, name: 'beta', active: false, load: 0.81 }])
let visible = $derived(items.filter((item) => item.name.includes(query)).slice(0, limit))
$effect(() => { if (visible.length === 0) { limit = initialLimit } })
</script>

<main class="dashboard">
<h1>{title}</h1>
`
	chunk := `<section class="panel" data-panel="__ID__">
{#if visible.length > 0}
<ul class="node-list">
{#each visible as node (node.id)}
<li class="node-row" data-active={node.active}>
<span class="node-name">{node.name} (#__ID__)</span>
<strong class="node-load">{node.load}</strong>
</li>
{/each}
</ul>
{:else}
<p class="empty">No matching nodes for panel __ID__.</p>
{/if}
</section>
`
	epilogue := `</main>

<style>
.dashboard{display:grid;gap:1rem;padding:1.5rem}
.panel{border:1px solid #cbd5e1;border-radius:0.5rem;padding:1rem;background:#ffffff}
.node-list{list-style:none;margin:0;padding:0;display:grid;gap:0.5rem}
.node-row{display:flex;justify-content:space-between;align-items:center}
</style>
`
	return _generate_repeated(preamble, chunk, epilogue, target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 7. Astro with TS frontmatter, template expressions, <style> & <script> (~240 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_astro :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `---
export interface Props { title: string; region?: string; entries: Array<{ id: string; label: string; score: number }> }
const { title, region = 'eu-central-1', entries } = Astro.props
const sortedEntries = [...entries].sort((a, b) => b.score - a.score)
const summaryLabel = ` + "`${title} (${region})`" + `
---

<main class="astro-page" data-region={region}>
<header class="hero"><h1>{summaryLabel}</h1><p>Total items: {sortedEntries.length}</p></header>
`
	chunk := `<section class="astro-card" data-card="__ID__">
<h2>Cluster Section #__ID__</h2>
<ul class="entry-list">
{sortedEntries.map((entry) => (
<li class="entry-row" data-id={entry.id}>
<span class="entry-label">{entry.label}</span>
<strong class="entry-score">{entry.score}</strong>
</li>
))}
</ul>
</section>
`
	epilogue := `</main>

<style>
.astro-page{display:grid;gap:1.25rem;max-width:72rem;margin:0 auto;padding:1.5rem}
.astro-card{border:1px solid #e2e8f0;border-radius:0.75rem;padding:1rem;background:#f8fafc}
.entry-row{display:flex;justify-content:space-between;padding:0.25rem 0}
</style>

<script>
const cards = document.querySelectorAll('.astro-card')
for (const card of cards) { card.setAttribute('data-ready', 'true') }
</script>
`
	return _generate_repeated(preamble, chunk, epilogue, target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 8. JSON (~300 KiB, compact input so formatting expands & indents)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_json :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `{"apiVersion":"2026-12-01","status":"ok","items":[`
	chunk_first := `{"id":__ID__,"name":"service-__ID__","region":"eu-central-1","active":true,"score":98.75,"tags":["edge","tier-1","svc-__ID__"],"limits":{"cpu":4,"memoryMb":2048,"retries":3}}`
	chunk_rest := `,{"id":__ID__,"name":"service-__ID__","region":"eu-central-1","active":true,"score":98.75,"tags":["edge","tier-1","svc-__ID__"],"limits":{"cpu":4,"memoryMb":2048,"retries":3}}`
	epilogue := `],"meta":{"generator":"mimir-fmt-bench"}}`

	sb, _ := strings.builder_make_len_cap(0, target_bytes + 512, alloc)
	strings.write_string(&sb, preamble)
	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < target_bytes {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		if idx == 0 {
			_write_template_with_id(&sb, chunk_first, id_str)
		} else {
			_write_template_with_id(&sb, chunk_rest, id_str)
		}
		idx += 1
	}
	strings.write_string(&sb, epilogue)
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 9. TOML (~260 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_toml :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `# Mimir formatter benchmark: Cargo-style workspace TOML
[workspace]
resolver="2"
members=["crates/core","crates/fmt","crates/cli"]

`
	chunk := `# Service package #__ID__
[packages.svc___ID__]
name="mimir-svc-__ID__"
version="1.4.__ID__"
edition="2024"
publish=false
features=["simd","arena","strict","diagnostics"]
limits={timeout_ms=2500,max_retries=3,concurrency=8}

[[packages.svc___ID__.targets]]
name="worker-__ID__"
path="src/worker___ID__.rs"
enabled=true

`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 10. YAML (~260 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_yaml :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `# Mimir formatter benchmark: CI workflow YAML
name: mimir-ci
on:
  push:
    branches: [main, release]
jobs:
`
	chunk := `  # Job group #__ID__
  verify___ID__:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    env:
      RUST_LOG: info
      JOB_INDEX: "__ID__"
      STRICT_MODE: true
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
      - name: Run suite __ID__
        run: make verify PKG=core
        continue-on-error: false
`
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 11. XML (~260 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_xml :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
<modelVersion>4.0.0</modelVersion>
<groupId>dev.mimir</groupId>
<artifactId>mimir-workspace</artifactId>
<version>1.0.0</version>
<dependencies>
`
	chunk := `<!-- Dependency #__ID__ -->
<dependency scope="compile" optional="false"><groupId>dev.mimir.pkg</groupId><artifactId>module-__ID__</artifactId><version>2.1.__ID__</version><exclusions><exclusion><groupId>org.legacy</groupId><artifactId>unused-__ID__</artifactId></exclusion></exclusions></dependency>
`
	epilogue := `</dependencies>
</project>
`
	return _generate_repeated(preamble, chunk, epilogue, target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// 12. Markdown with GFM tables, lists, and fenced code blocks (~240 KiB)
// -----------------------------------------------------------------------------
@(private = "file", require_results)
_gen_md :: proc(target_bytes: int, alloc: mem.Allocator) -> string {
	preamble := `# Mimir Formatter Benchmark Specification

This document exercises **CommonMark**, _GFM tables_, task lists, links, and embedded fenced code blocks.

`
	chunk := `## Section __ID__: Incremental Pipeline

The pipeline processes source buffers with deterministic arenas and zero-copy slices in [Mimir](https://example.test/docs/__ID__).

- [x] Lex and parse module __ID__
- [x] Build Wadler-Lindig Doc IR
- [ ] Verify idempotency gate

| Metric | Target | Observed |
| :--- | ---: | ---: |
| Throughput | 100 MB/s | 185 MB/s |
| Latency | 5.0 ms | 1.8 ms |

` + "```ts\n" + `export const metric___ID__ = { id: __ID__, ok: true, tags: ['fast', 'deterministic'] }
` + "```\n\n" + "```json\n" + `{"section":__ID__,"strict":true,"lineWidth":100}
` + "```\n\n" + "```css\n" + `.badge-__ID__{display:inline-flex;gap:0.5rem;color:#0f172a}
` + "```\n\n"
	return _generate_repeated(preamble, chunk, "", target_bytes, alloc)
}

// -----------------------------------------------------------------------------
// Metrics & Execution
// -----------------------------------------------------------------------------

@(private = "file", require_results)
_read_peak_rss_mib :: proc(alloc: mem.Allocator) -> f64 {
	when ODIN_OS == .Linux {
		data, err := os.read_entire_file("/proc/self/status", alloc)
		if err != nil {
			return 0.0
		}
		defer delete(data, alloc)

		text := string(data)
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, "VmHWM:") {
				rest := strings.trim_space(line[len("VmHWM:"):])
				fields := strings.fields(rest, alloc)
				defer delete(fields, alloc)
				if len(fields) > 0 {
					if kib, ok := strconv.parse_f64(fields[0]); ok {
						return kib / 1024.0
					}
				}
				break
			}
		}
		return 0.0
	} else {
		_ = alloc
		return 0.0
	}
}

@(private = "file", require_results)
_run_workload :: proc(
	spec: Workload_Spec,
	opts: ir.Format_Options,
	out_arena: ^arena.Arena,
	check_arena: ^arena.Arena,
	scratch_arena: ^arena.Arena,
	alloc: mem.Allocator,
) -> Workload_Result {
	output_bytes := 0
	idempotent := false
	anti_dce: u64 = 0

	// Warmup + correctness + strict idempotency verification.
	for w in 0 ..< WARMUP_ROUNDS {
		arena.reset(out_arena)
		arena.reset(scratch_arena)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(out_arena))

		res := mimir_fmt.format_source(
			spec.text,
			spec.kind,
			opts,
			out_arena     = out_arena,
			diags         = &bag,
			alloc         = alloc,
			scratch_arena = scratch_arena,
		)
		if !res.ok || len(res.output) == 0 || len(bag.items) != 0 {
			fmt.eprintfln(
				"ERROR: workload %s (%s) failed format (ok=%v out_len=%d diags=%d skipped=%v)",
				spec.name,
				spec.dialect_name,
				res.ok,
				len(res.output),
				len(bag.items),
				res.skipped_syntax_error,
			)
			for i in 0 ..< min(len(bag.items), 5) {
				d := bag.items[i]
				fmt.eprintfln(
					"  diag[%d]: code=%v span=%d..%d tag=%q hint=%q",
					i,
					d.code,
					d.span.start,
					d.span.end,
					d.tag,
					d.hint,
				)
			}
			os.exit(1)
		}

		if w == 0 {
			output_bytes = len(res.output)
			arena.reset(check_arena)
			arena.reset(scratch_arena)
			bag2: diag.Diag_Bag
			_ = diag.bag_init(&bag2, {}, arena.allocator(check_arena))
			res2 := mimir_fmt.format_source(
				res.output,
				spec.kind,
				opts,
				out_arena     = check_arena,
				diags         = &bag2,
				alloc         = alloc,
				scratch_arena = scratch_arena,
			)
			if !res2.ok || res2.output != res.output || res2.changed || len(bag2.items) != 0 {
				fmt.eprintfln(
					"ERROR: workload %s (%s) failed idempotency check (ok=%v changed=%v len1=%d len2=%d diags=%d)",
					spec.name,
					spec.dialect_name,
					res2.ok,
					res2.changed,
					len(res.output),
					len(res2.output),
					len(bag2.items),
				)
				os.exit(1)
			}
			idempotent = true
		}

		anti_dce ~= u64(len(res.output)) ~ u64(res.output[0]) ~ u64(res.output[len(res.output) - 1])
	}

	durations: [TIMED_ROUNDS]f64
	arena_used: uint = 0

	for r in 0 ..< TIMED_ROUNDS {
		arena.reset(out_arena)
		arena.reset(scratch_arena)
		t0 := time.tick_now()

		res := mimir_fmt.format_source(
			spec.text,
			spec.kind,
			opts,
			out_arena     = out_arena,
			diags         = nil,
			alloc         = alloc,
			scratch_arena = scratch_arena,
		)

		dt_ms := time.duration_milliseconds(time.tick_since(t0))
		durations[r] = dt_ms

		if !res.ok || len(res.output) == 0 {
			fmt.eprintfln("ERROR: workload %s failed during timed round %d", spec.name, r)
			os.exit(1)
		}
		anti_dce ~= u64(len(res.output)) ~ u64(res.output[0]) ~ u64(res.output[len(res.output) - 1])
		if r == TIMED_ROUNDS - 1 {
			arena_used = arena.total_used(out_arena)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	slice.sort(durations[:])
	min_ms := durations[0]
	median_ms := durations[TIMED_ROUNDS / 2]
	median_mb_s := (f64(len(spec.text)) / 1e6) / (median_ms / 1000.0) if median_ms > 0.0 else 0.0

	return Workload_Result{
		name         = spec.name,
		dialect_name = spec.dialect_name,
		input_bytes  = len(spec.text),
		output_bytes = output_bytes,
		median_ms    = median_ms,
		min_ms       = min_ms,
		median_mb_s  = median_mb_s,
		arena_mib    = f64(arena_used) / (1024.0 * 1024.0),
		idempotent   = idempotent,
	}
}

main :: proc() {
	alloc := context.allocator
	opts := ir.DEFAULT_FORMAT_OPTIONS

	workloads := [12]Workload_Spec{
		{name = "js_es2022", dialect_name = "JS", kind = .JS, text = _gen_js(320 * 1024, alloc)},
		{name = "ts_generics", dialect_name = "TS", kind = .TS, text = _gen_ts(320 * 1024, alloc)},
		{name = "tsx_components", dialect_name = "TSX", kind = .TSX, text = _gen_tsx(320 * 1024, alloc)},
		{name = "css_modern", dialect_name = "CSS", kind = .CSS, text = _gen_css(300 * 1024, alloc)},
		{name = "html5_embedded", dialect_name = "HTML5", kind = .HTML, text = _gen_html(240 * 1024, alloc)},
		{name = "svelte5_runes", dialect_name = "Svelte 5", kind = .Svelte, text = _gen_svelte(240 * 1024, alloc)},
		{name = "astro_sfc", dialect_name = "Astro", kind = .Astro, text = _gen_astro(240 * 1024, alloc)},
		{name = "json_compact", dialect_name = "JSON", kind = .JSON, text = _gen_json(300 * 1024, alloc)},
		{name = "toml_workspace", dialect_name = "TOML", kind = .TOML, text = _gen_toml(260 * 1024, alloc)},
		{name = "yaml_workflow", dialect_name = "YAML", kind = .YAML, text = _gen_yaml(260 * 1024, alloc)},
		{name = "xml_maven", dialect_name = "XML", kind = .XML, text = _gen_xml(260 * 1024, alloc)},
		{name = "md_gfm_fenced", dialect_name = "Markdown", kind = .MD, text = _gen_md(240 * 1024, alloc)},
	}
	defer {
		for w in workloads {
			delete(w.text, alloc)
		}
	}

	out_arena: arena.Arena
	if err := arena.init(
		&out_arena,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 8 * mem.Megabyte,
		},
	); err != nil {
		fmt.eprintfln("ERROR: arena.init(out_arena) failed: %v", err)
		os.exit(1)
	}
	defer arena.destroy(&out_arena)

	check_arena: arena.Arena
	if err := arena.init(
		&check_arena,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 8 * mem.Megabyte,
		},
	); err != nil {
		fmt.eprintfln("ERROR: arena.init(check_arena) failed: %v", err)
		os.exit(1)
	}
	defer arena.destroy(&check_arena)

	scratch_arena: arena.Arena
	if err := arena.init(
		&scratch_arena,
		arena.Arena_Options{
			mode           = .Growing_VM,
			reserve_size   = 64 * mem.Megabyte,
			commit_size    = 8 * mem.Megabyte,
			trim_threshold = 64 * mem.Megabyte,
		},
	); err != nil {
		fmt.eprintfln("ERROR: arena.init(scratch_arena) failed: %v", err)
		os.exit(1)
	}
	defer arena.destroy(&scratch_arena)

	fmt.println("=====================================================================================================")
	fmt.printfln(
		"Mimir Unified Formatter Benchmark (-o:speed, line_width=%d, indent=%d spaces, %d warmup + %d rounds)",
		opts.line_width,
		opts.indent_width,
		WARMUP_ROUNDS,
		TIMED_ROUNDS,
	)
	fmt.println("=====================================================================================================")
	fmt.printfln(
		"%-16s %-8s %10s %10s | %9s %9s | %11s | %8s | %s",
		"Workload",
		"Dialect",
		"In Bytes",
		"Out Bytes",
		"Median ms",
		"Min ms",
		"Throughput",
		"Arena",
		"Idemp",
	)
	fmt.println("-----------------------------------------------------------------------------------------------------")

	total_in_bytes: i64 = 0
	total_median_ms: f64 = 0.0
	log_sum_mb_s: f64 = 0.0

	for w in workloads {
		r := _run_workload(w, opts, &out_arena, &check_arena, &scratch_arena, alloc)
		total_in_bytes += i64(r.input_bytes)
		total_median_ms += r.median_ms
		if r.median_mb_s > 0.0 {
			log_sum_mb_s += math.ln(r.median_mb_s)
		}
		fmt.printfln(
			"%-16s %-8s %10d %10d | %7.3f ms %7.3f ms | %6.2f MB/s | %5.2f MiB | %s",
			r.name,
			r.dialect_name,
			r.input_bytes,
			r.output_bytes,
			r.median_ms,
			r.min_ms,
			r.median_mb_s,
			r.arena_mib,
			"PASS" if r.idempotent else "FAIL",
		)
	}

	agg_mb_s := (f64(total_in_bytes) / 1e6) / (total_median_ms / 1000.0) if total_median_ms > 0.0 else 0.0
	geomean_mb_s := math.exp(log_sum_mb_s / f64(len(workloads)))
	peak_rss := _read_peak_rss_mib(alloc)

	fmt.println("-----------------------------------------------------------------------------------------------------")
	fmt.printfln(
		"Total: %d bytes across %d dialects | Sum median: %.2f ms | Aggregate: %.2f MB/s | Geomean: %.2f MB/s | Peak RSS: %.2f MiB",
		total_in_bytes,
		len(workloads),
		total_median_ms,
		agg_mb_s,
		geomean_mb_s,
		peak_rss,
	)
	fmt.println("=====================================================================================================")
}
