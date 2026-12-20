"""Deterministic fixture generator and SHA-256 manifest cache for all 13 Mimir suites.

Generates reproducible, spec-valid corpora into ~/.cache/mimir-bench/fixtures/<sha256_prefix>/
with a manifest.json storing SHA-256 + byte size of every fixture. Skips regeneration
whenever the manifest and on-disk SHA-256 digests match.

Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import sys
from typing import Callable, Optional

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from suites import SUITES, SuiteSpec, resolve_suites  # noqa: E402

MANIFEST_SCHEMA_VERSION = "1.0"
DEFAULT_CACHE_DIR = Path.home() / ".cache" / "mimir-bench"


@dataclass(frozen=True)
class FixtureEntry:
    """One fixture entry tracked in manifest.json."""

    rel_path: str
    kind: str  # "file" | "dir" | "project"
    bytes: int
    sha256: str
    file_count: int = 1
    project_dir: str = ""


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_file(path: Path) -> tuple[int, str]:
    h = hashlib.sha256()
    total = 0
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            total += len(chunk)
            h.update(chunk)
    return total, h.hexdigest()


def _sha256_tree(root_dir: Path) -> tuple[int, int, str]:
    """Deterministic SHA-256 over a directory tree sorted by relative POSIX path."""
    h = hashlib.sha256()
    total_bytes = 0
    file_count = 0
    files = sorted(p for p in root_dir.rglob("*") if p.is_file())
    for p in files:
        rel = p.relative_to(root_dir).as_posix()
        size, digest = _sha256_file(p)
        total_bytes += size
        file_count += 1
        h.update(f"{rel}:{size}:{digest}\n".encode("utf-8"))
    return total_bytes, file_count, h.hexdigest()


def generator_fingerprint() -> str:
    """Compute a stable SHA-256 fingerprint of this fixture generator."""
    src = Path(__file__).read_bytes()
    h = hashlib.sha256()
    h.update(MANIFEST_SCHEMA_VERSION.encode("utf-8"))
    h.update(b"\n")
    h.update(src)
    return h.hexdigest()


def _write_text(path: Path, text: str) -> bytes:
    data = text.encode("utf-8")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return data


# ---------------------------------------------------------------------------
# 1. Core (JS / Minified JS / TS / TSX / JSX / 2MB TS / Batch 1000)
# ---------------------------------------------------------------------------


def _gen_js_corpus(target_bytes: int) -> str:
    parts: list[str] = [
        "// Mimir benchmark fixture: realistic ES2022 JavaScript\n",
        "export const BENCH_VERSION = '2026.12';\n\n",
    ]
    size = sum(len(p) for p in parts)
    idx = 0
    while size < target_bytes:
        chunk = f"""/**
 * Pipeline executor #{idx} for incremental module processing.
 */
export class PipelineExecutor_{idx} {{
  #cache = new Map();
  #activeCount = 0;
  static defaultTimeout = {3000 + (idx % 5) * 500};
  static #registry = new Set();

  static {{
    this.#registry.add("executor_{idx}");
  }}

  constructor(config, logger = null) {{
    const {{ id = "exec_{idx}", timeoutMs = PipelineExecutor_{idx}.defaultTimeout, tags = [] }} = config ?? {{}};
    this.id = id;
    this.timeoutMs = timeoutMs;
    this.tags = [...tags, "v2", "slot_{idx % 8}"];
    this.logger = logger;
  }}

  get active() {{
    return this.#activeCount;
  }}

  set active(value) {{
    this.#activeCount = value >= 0 ? value : 0;
  }}

  async execute(key, input, transform = (v) => v) {{
    const cached = this.#cache.get(key);
    if (cached !== undefined && !/^bypass:[a-z0-9_-]+$/i.test(key)) {{
      return cached;
    }}
    this.#activeCount += 1;
    try {{
      const startedAt = Date.now();
      const result = await transform(input);
      const elapsed = Date.now() - startedAt;
      if (elapsed > this.timeoutMs) {{
        this.logger?.warn?.(`Slow pipeline ${{this.id}} for ${{key}}: ${{elapsed}}ms`);
      }}
      this.#cache.set(key, result);
      return result;
    }} catch (err) {{
      const msg = err instanceof Error ? err.message : String(err);
      throw new Error(`Pipeline ${{this.id}} failed for ${{key}}: ${{msg}}`);
    }} finally {{
      this.#activeCount -= 1;
    }}
  }}

  *entries(filterPattern = /^[a-z_][a-z0-9_]*$/u) {{
    for (const [k, v] of this.#cache.entries()) {{
      if (filterPattern.test(k)) {{
        yield {{ key: k, value: v, owner: this.id }};
      }}
    }}
  }}
}}

export function computeScore_{idx}(items, weight = 1.5) {{
  let total = 0;
  for (let i = 0; i < items.length; i += 1) {{
    const current = items[i] ?? 0;
    total += current > 0 ? current * weight : 0;
  }}
  return total >= 1000 ? 1000 : total;
}}

"""
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    return "".join(parts)


def _gen_minified_js_corpus(target_bytes: int) -> str:
    parts: list[str] = ["export const _V=1;"]
    size = len(parts[0])
    idx = 0
    while size < target_bytes:
        chunk = (
            f"export class C{idx}{{#m=new Map();#n=0;constructor(a={{}}){{const{{k='k{idx}',t=5e3}}=a;"
            f"this.k=k;this.t=t}}get n(){{return this.#n}}run(x,f=v=>v){{const c=this.#m.get(x);"
            f"if(c!==void 0&&!/^skip:[a-z0-9_]+$/i.test(x))return c;this.#n++;try{{const r=f(x);"
            f"this.#m.set(x,r);return r}}finally{{this.#n--}}}}}}"
            f"export const f{idx}=(a,w=1.25)=>{{let s=0;for(let i=0;i<a.length;i++)s+=(a[i]??0)*w;"
            f"return s>999?999:s}};"
        )
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    parts.append("\n")
    return "".join(parts)


def _gen_ts_corpus(target_bytes: int) -> str:
    parts: list[str] = [
        "// Mimir benchmark fixture: realistic strict TypeScript\n",
        "export type BrandId<B extends string> = string & { readonly __brand?: B };\n",
        "export type DeepReadonly<T> = { readonly [K in keyof T]: T[K] };\n",
        "export type EventKey<K extends string> = `on${Capitalize<K>}`;\n",
        "export type Result<T, E = string> = { ok: true; value: T } | { ok: false; error: E };\n\n",
    ]
    size = sum(len(p) for p in parts)
    idx = 0
    while size < target_bytes:
        chunk = f"""export interface Entity_{idx} {{
  readonly id: BrandId<"entity_{idx}">;
  label: string;
  score: number;
  tags: readonly string[];
  meta?: {{ owner: string; priority: 1 | 2 | 3 }};
}}

export type Action_{idx} =
  | {{ kind: "create"; entity: Entity_{idx}; at: number }}
  | {{ kind: "update"; id: string; delta: number }}
  | {{ kind: "delete"; id: string; reason: string }};

export type Patch_{idx} = Partial<Pick<Entity_{idx}, "label" | "score" | "tags">>;
export type Frozen_{idx} = DeepReadonly<Entity_{idx}>;
export type Ev_{idx} = EventKey<"change" | "save">;

export class Store_{idx}<T extends Entity_{idx}> {{
  readonly #items: Map<string, T> = new Map();
  private version = {idx};

  public upsert(item: T): this {{
    this.#items.set(item.id, item);
    this.version += 1;
    return this;
  }}

  public find(id: string): Result<T, string> {{
    const found = this.#items.get(id);
    if (found !== undefined) {{
      return {{ ok: true, value: found }};
    }}
    return {{ ok: false, error: `missing:${{id}}` }};
  }}

  public dispatch(action: Action_{idx}): string {{
    switch (action.kind) {{
      case "create":
        return `${{action.entity.label}}@${{action.at}}`;
      case "update":
        return `${{action.id}}+${{action.delta}}`;
      case "delete":
        return `${{action.id}}:${{action.reason}}`;
    }}
  }}
}}

export function normalize_{idx}(input: string | number | null | undefined): string {{
  if (typeof input === "string") {{
    return input.trim().toUpperCase();
  }}
  if (input == null) {{
    return "empty_{idx}";
  }}
  return input.toFixed(2);
}}

"""
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    return "".join(parts)


def _gen_tsx_corpus(target_bytes: int) -> str:
    parts: list[str] = [
        "// Mimir benchmark fixture: realistic TypeScript + JSX (TSX)\n",
        "export interface BaseProps { id: string; className?: string; disabled?: boolean; }\n",
        "export interface MetricRow { id: string; label: string; value: number; healthy: boolean; }\n\n",
    ]
    size = sum(len(p) for p in parts)
    idx = 0
    while size < target_bytes:
        chunk = f"""export interface PanelProps_{idx} extends BaseProps {{
  title: string;
  rows: readonly MetricRow[];
  threshold?: number;
  onSelect?: (id: string) => void;
}}

export function Panel_{idx}({{ id, title, rows, threshold = 0.95, className = "", onSelect }}: PanelProps_{idx}) {{
  const healthy = rows.filter((r) => r.healthy && r.value >= threshold);
  const ratio = rows.length > 0 ? ((healthy.length / rows.length) * 100).toFixed(1) : "0.0";
  return (
    <section id={{id}} data-panel="p_{idx}" className={{`panel ${{className}}`}}>
      <header className="panel-head">
        <h2>{{title}}</h2>
        <span className="ratio">{{ratio}}%</span>
      </header>
      <ul className="metric-list">
        {{rows.map((row) => (
          <li key={{row.id}} data-healthy={{row.healthy ? "yes" : "no"}}>
            <button type="button" onClick={{() => onSelect?.(row.id)}}>
              <span>{{row.label}}</span>
              <strong>{{row.value.toFixed(2)}}</strong>
            </button>
          </li>
        ))}}
      </ul>
    </section>
  );
}}

"""
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    return "".join(parts)


def _gen_jsx_corpus(target_bytes: int) -> str:
    parts: list[str] = [
        "// Mimir benchmark fixture: realistic JavaScript + JSX\n",
        "export const THEME = { accent: '#2563eb', muted: '#64748b' };\n\n",
    ]
    size = sum(len(p) for p in parts)
    idx = 0
    while size < target_bytes:
        chunk = f"""export function Card_{idx}({{ id, title, items = [], active = true, onPick }}) {{
  const visible = items.filter((it) => it && it.enabled !== false);
  return (
    <article id={{id}} data-card="{idx}" className={{active ? "card active" : "card"}}>
      <div className="card-header">
        <h3>{{title}}</h3>
        <span className="count">{{visible.length}}</span>
      </div>
      <div className="card-body">
        {{visible.length > 0 ? (
          <ul>
            {{visible.map((item, k) => (
              <li key={{item.id ?? k}}>
                <button type="button" onClick={{() => onPick?.(item.id)}}>
                  <span>{{item.name}}</span>
                  <em>{{item.score ?? 0}}</em>
                </button>
              </li>
            ))}}
          </ul>
        ) : (
          <p className="empty">No items in card {idx}</p>
        )}}
      </div>
    </article>
  );
}}

"""
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    return "".join(parts)


def _gen_batch_1000(batch_dir: Path) -> None:
    """Generate 1000 realistic .ts/.tsx files: mod_0000.ts .. mod_0999.tsx."""
    batch_dir.mkdir(parents=True, exist_ok=True)
    for i in range(1000):
        is_tsx = (i % 2) == 1
        ext = "tsx" if is_tsx else "ts"
        filename = f"mod_{i:04d}.{ext}"
        cluster = i % 16
        if not is_tsx:
            content = f"""// Batch module {i:04d} (cluster {cluster})
export interface BatchRecord_{i} {{
  readonly id: string;
  cluster: number;
  label: string;
  weight: number;
  flags: readonly string[];
  meta?: {{ owner: string; rev: number }};
}}

export type BatchEvent_{i} =
  | {{ kind: "ingest"; record: BatchRecord_{i}; ts: number }}
  | {{ kind: "prune"; id: string; reason: string }}
  | {{ kind: "flush"; count: number }};

export class BatchWorker_{i} {{
  readonly #records: Map<string, BatchRecord_{i}> = new Map();
  private processed = 0;

  public add(rec: BatchRecord_{i}): number {{
    this.#records.set(rec.id, rec);
    this.processed += 1;
    return this.#records.size;
  }}

  public summarize(pattern = /^[a-z0-9_-]+$/i): string[] {{
    const out: string[] = [];
    for (const [k, rec] of this.#records.entries()) {{
      if (pattern.test(k) && rec.weight > 0) {{
        out.push(`${{rec.label}}:${{rec.weight.toFixed(2)}}`);
      }}
    }}
    return out;
  }}

  public handle(ev: BatchEvent_{i}): string {{
    switch (ev.kind) {{
      case "ingest":
        this.add(ev.record);
        return `in:${{ev.record.id}}@${{ev.ts}}`;
      case "prune":
        this.#records.delete(ev.id);
        return `rm:${{ev.id}}:${{ev.reason}}`;
      case "flush":
        return `flush:${{ev.count}}/${{this.processed}}`;
    }}
  }}
}}

export function scoreBatch_{i}(records: readonly BatchRecord_{i}[], factor = 1.{i % 9 + 1}): number {{
  let sum = 0;
  for (const r of records) {{
    sum += r.weight * factor + (r.meta ? r.meta.rev : 0);
  }}
  return sum;
}}
"""
        else:
            content = f"""// Batch TSX module {i:04d} (cluster {cluster})
export interface WidgetItem_{i} {{
  id: string;
  name: string;
  score: number;
  active: boolean;
}}

export interface WidgetProps_{i} {{
  heading: string;
  items: readonly WidgetItem_{i}[];
  onActivate?: (id: string) => void;
}}

export function WidgetView_{i}({{ heading, items, onActivate }}: WidgetProps_{i}) {{
  const active = items.filter((it) => it.active);
  const total = active.reduce((acc, it) => acc + it.score, 0);
  return (
    <section data-widget="w_{i:04d}" data-cluster="{cluster}" className="widget">
      <header className="widget-head">
        <h2>{{heading}}</h2>
        <span className="total">{{total.toFixed(1)}}</span>
      </header>
      <ul className="widget-list">
        {{active.map((it) => (
          <li key={{it.id}} className="widget-row">
            <button type="button" onClick={{() => onActivate?.(it.id)}}>
              <span>{{it.name}}</span>
              <strong>{{it.score}}</strong>
            </button>
          </li>
        ))}}
      </ul>
    </section>
  );
}}
"""
        _write_text(batch_dir / filename, content)


# ---------------------------------------------------------------------------
# 2. Check (Strict ES2022 TS Projects: 100 and 500 files)
# ---------------------------------------------------------------------------


def _gen_ts_check_project(project_dir: Path, file_count: int) -> None:
    """Generate a strict ES2022 multi-file TypeScript project with 0 diagnostics."""
    project_dir.mkdir(parents=True, exist_ok=True)
    tsconfig = """{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "Bundler",
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true,
    "lib": ["ES2022"]
  },
  "include": ["**/*.ts"]
}
"""
    _write_text(project_dir / "tsconfig.json", tsconfig)

    shared_ts = """export type Id<Brand extends string> = string & { readonly __brand?: Brand };
export type Nullable<T> = T | null | undefined;
export type DeepReadonly<T> = { readonly [K in keyof T]: T[K] };
export type EventName<K extends string> = `on${Capitalize<K>}`;

export interface Entity {
  readonly id: string;
  readonly createdAt: number;
  version: number;
}

export interface User extends Entity {
  name: string;
  email: string;
  role: "admin" | "member" | "guest";
  active: boolean;
}

export type AppAction =
  | { kind: "login"; user: User; at: number }
  | { kind: "logout"; reason: string }
  | { kind: "rename"; id: string; nextName: string }
  | { kind: "bump"; delta: number };

export interface ResultOk<T> { ok: true; value: T; }
export interface ResultErr<E> { ok: false; error: E; }
export type Result<T, E = string> = ResultOk<T> | ResultErr<E>;

export function ok<T>(value: T): Result<T, never> {
  return { ok: true, value };
}

export function err<E>(error: E): Result<never, E> {
  return { ok: false, error };
}

export function mapResult<T, U, E>(r: Result<T, E>, fn: (v: T) => U): Result<U, E> {
  if (r.ok) {
    return ok(fn(r.value));
  }
  return r;
}

export function isString(v: unknown): v is string {
  return typeof v === "string";
}

export function describeAction(a: AppAction): string {
  switch (a.kind) {
    case "login":
      return a.user.name + ":" + a.at.toFixed();
    case "logout":
      return "bye:" + a.reason;
    case "rename":
      return a.id + "->" + a.nextName;
    case "bump":
      return a.delta.toFixed();
    default: {
      const _exhaustive: never = a;
      return _exhaustive;
    }
  }
}

export class Repository<T extends Entity> {
  protected items: T[] = [];
  public add(item: T): this {
    this.items.push(item);
    return this;
  }
  public count(): number {
    return this.items.length;
  }
  public mapItems<U>(fn: (item: T) => U): U[] {
    return this.items.map(fn);
  }
}
"""
    _write_text(project_dir / "shared.ts", shared_ts)

    for i in range(1, file_count):
        cluster = (i - 1) % 4
        prev_import = ""
        bridge_fn = ""
        if i > 4:
            prev = i - 4
            prev_import = (
                f'import {{ Service{prev:03d}, createRecord{prev:03d}, type Record{prev:03d} }} '
                f'from "./mod_{prev:03d}";\n'
            )
            bridge_fn = f"""
export function bridgePrev{i:03d}(p: Record{prev:03d}): string {{
  const ps = new Service{prev:03d}();
  const fresh = createRecord{prev:03d}(p.id, p.label, p.score + 1);
  ps.add(fresh);
  return ps.labels().join(",");
}}
"""
        mod_src = f"""import {{
  Repository,
  ok,
  err,
  mapResult,
  isString,
  describeAction,
  type Entity,
  type User,
  type AppAction,
  type Result,
  type DeepReadonly,
  type EventName,
}} from "../shared";
{prev_import}
export interface Record{i:03d} extends Entity {{
  label: string;
  score: number;
  tags: string[];
  meta?: {{ owner: string; priority: 1 | 2 | 3 }};
}}

export type Patch{i:03d} = Partial<Pick<Record{i:03d}, "label" | "score" | "tags">>;
export type Frozen{i:03d} = DeepReadonly<Record{i:03d}>;
export type Ev{i:03d} = EventName<"change" | "save">;

export function createRecord{i:03d}(id: string, label: string, score: number): Record{i:03d} {{
  return {{
    id,
    createdAt: score * 10,
    version: 1,
    label,
    score,
    tags: [label],
    meta: {{ owner: id, priority: 2 }},
  }};
}}

export function normalizeInput{i:03d}(v: string | number | null | undefined): string {{
  if (isString(v)) {{
    return v.toUpperCase();
  }}
  if (v == null) {{
    return "empty";
  }}
  return v.toFixed();
}}

export function scoreSummary{i:03d}(r: Record{i:03d}, fallback: number): number {{
  const owner = r.meta ? r.meta.owner.length : 0;
  let total: number = r.score + owner + fallback;
  if (r.tags.length > 0) {{
    total = total + r.tags.length;
  }}
  return total;
}}

export class Service{i:03d} extends Repository<Record{i:03d}> {{
  public readonly namespace: string = "c{cluster}_m{i:03d}";

  public ingest(id: string, label: string, raw: string | number): Result<Record{i:03d}, string> {{
    const score = typeof raw === "number" ? raw : raw.length;
    if (score < 0) {{
      return err("negative_score");
    }}
    const rec = createRecord{i:03d}(id, label, score);
    this.add(rec);
    return ok(rec);
  }}

  public dispatch(action: AppAction): string {{
    const summary = describeAction(action);
    if (action.kind === "login") {{
      return summary + ":" + action.user.email;
    }}
    if (action.kind === "bump") {{
      return summary + ":" + (action.delta + this.count()).toFixed();
    }}
    return summary;
  }}

  public labels(): string[] {{
    return this.mapItems((item) => item.label);
  }}
}}

export async function runPipeline{i:03d}(user: User, input: string | number | null): Promise<Result<number, string>> {{
  const svc = new Service{i:03d}();
  const norm = normalizeInput{i:03d}(input);
  const res = svc.ingest(user.id, norm, user.version + {i});
  const mapped = mapResult(res, (rec) => scoreSummary{i:03d}(rec, {i}));
  const ev: Ev{i:03d} = "onSave";
  const _d = svc.dispatch({{ kind: "login", user, at: {i} }});
  if (ev === "onSave" && _d.length > 0) {{
    return mapped;
  }}
  return err("unreachable");
}}
{bridge_fn}"""
        _write_text(project_dir / f"c{cluster}" / f"mod_{i:03d}.ts", mod_src)


# ---------------------------------------------------------------------------
# 3. Svelte 5 SFCs (parse_dashboard_500k, parse_template_heavy_500k)
# ---------------------------------------------------------------------------


def _gen_svelte_dashboard(target_bytes: int) -> str:
    head = """<script module lang="ts">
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

{#snippet metricCell(label: string, val: string, alert: boolean)}
  <div class="cell" class:alert style="display: flex; align-items: center; gap: 6px">
    <span class="label">{label}</span>
    <strong class="value">{val}</strong>
  </div>
{/snippet}

<svelte:head>
  <title>{title}</title>
</svelte:head>

<main class="dashboard">
  <header class="topbar">
    <h1>{title} ({healthyCount}/{filtered.length})</h1>
    <input type="search" bind:value={search} placeholder="Filter services" />
    <span class="tick">Tick #{liveTick}</span>
  </header>
"""
    tail = """</main>

<style>
  .dashboard { display: grid; gap: 1rem; padding: 1.5rem; font-family: system-ui, sans-serif; }
  .topbar { display: flex; align-items: center; justify-content: space-between; gap: 1rem; }
  .panel { border: 1px solid #e2e8f0; border-radius: 0.75rem; padding: 1rem; background: #fff; }
  .panel-head { display: flex; justify-content: space-between; margin-bottom: 0.75rem; }
  .cell { font-size: 0.875rem; }
  .cell.alert { color: #dc2626; font-weight: 600; }
  .row { display: flex; gap: 0.75rem; padding: 0.375rem 0; border-bottom: 1px solid #f1f5f9; }
</style>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""  <section class="panel" data-panel="p{idx}">
    <div class="panel-head">
      <h2>Cluster {idx} &mdash; {{healthyCount}} healthy</h2>
      {{@render metricCell('Region {idx % 6}', 'us-east-{idx % 4}', healthyCount === 0)}}
    </div>
    {{#await statusPromise}}
      <p class="loading">Syncing cluster {idx}...</p>
    {{:then info}}
      {{#if info.ok}}
        <ul class="rows">
          {{#each filtered as item (item.id)}}
            {{@const bad = item.errorRate >= 0.01}}
            <li class="row">
              <button type="button" onclick={{() => pickService(item.id)}}>
                <span>{{item.service}}</span>
                {{@render metricCell('p99', item.p99Ms.toFixed(1) + 'ms', bad)}}
              </button>
            </li>
          {{:else}}
            <li class="empty">No matching services in cluster {idx}</li>
          {{/each}}
        </ul>
      {{:else}}
        <p class="degraded">Cluster {idx} degraded</p>
      {{/if}}
    {{/await}}
  </section>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_svelte_template_heavy(target_bytes: int) -> str:
    head = """<script lang="ts">
interface NodeItem {
  id: string;
  name: string;
  status: 'ok' | 'warn' | 'err';
  score: number;
}
let { items = [] }: { items?: NodeItem[] } = $props();
let filter = $state<'all' | 'ok' | 'warn' | 'err'>('all');
let expanded = $state(true);
</script>

{#snippet badge(status: string, score: number)}
  <span class="badge" data-status={status}>{status}:{score}</span>
{/snippet}

<div class="grid">
"""
    tail = """</div>

<style>
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(240px, 1fr)); gap: 0.75rem; }
  .tile { border: 1px solid #cbd5e1; border-radius: 0.5rem; padding: 0.75rem; }
  .badge { font-family: monospace; font-size: 0.75rem; }
</style>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""  <article class="tile" data-tile="{idx}">
    <header>
      <h3>Tile {idx}</h3>
      <span>{{filter}}</span>
    </header>
    {{#if expanded}}
      <ul>
        {{#each items as item (item.id)}}
          {{@const elevated = item.score > {50 + (idx % 40)}}}
          <li class="item" class:elevated>
            <span class="name">{{item.name}}</span>
            {{@render badge(item.status, item.score)}}
          </li>
        {{:else}}
          <li class="none">Empty tile {idx}</li>
        {{/each}}
      </ul>
    {{:else}}
      <p>Collapsed tile {idx}</p>
    {{/if}}
  </article>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


# ---------------------------------------------------------------------------
# 4. Svelte-Check Project (50 strict Svelte 5 + TS files, 0 diags)
# ---------------------------------------------------------------------------


def _gen_svelte_check_project(project_dir: Path, file_count: int = 50) -> None:
    """Generate a 50-file Svelte 5 + TS project valid in both Mimir and svelte-check."""
    src_dir = project_dir / "src"
    src_dir.mkdir(parents=True, exist_ok=True)

    _write_text(
        project_dir / "tsconfig.json",
        """{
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
""",
    )

    _write_text(
        src_dir / "shared.ts",
        """export interface Item {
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
""",
    )

    _write_text(
        src_dir / "state.svelte.ts",
        """import type { Item } from "./shared";

export function createSelection(initial: Item[]) {
  let items = $state(initial);
  let activeCount = $derived(items.filter((it) => it.active).length);
  return {
    get items() { return items; },
    get activeCount() { return activeCount; },
    add(item: Item) { items = [...items, item]; },
  };
}
""",
    )

    _write_text(
        src_dir / "GenericList.svelte",
        """<script lang="ts" generics="T extends { id: number }">
  interface Props {
    items: T[];
    format: (item: T) => string;
    emptyLabel?: string;
  }

  let { items, format, emptyLabel = "none" }: Props = $props();
</script>

<ul class="list">
  {#each items as item (item.id)}
    <li class="row">{format(item)}</li>
  {:else}
    <li class="empty">{emptyLabel}</li>
  {/each}
</ul>

<style>
  .list { list-style: none; padding: 0; }
  .row { margin: 0.25rem 0; }
  .empty { opacity: 0.6; }
</style>
""",
    )

    for i in range(3, max(file_count, 4)):
        has_prev = i > 3
        prev_import = f'  import PrevComp from "./Comp{i - 1:03d}.svelte";\n' if has_prev else ""
        prev_tag = '  <PrevComp title={title} items={items} bind:selected={selected} />\n' if has_prev else ""
        comp_src = f"""<script module lang="ts">
  export const COMP_ID_{i} = {i};
</script>

<script lang="ts">
  import type {{ Item, Status }} from "./shared";
  import {{ describeStatus, formatScore }} from "./shared";
  import {{ createSelection }} from "./state.svelte";
  import GenericList from "./GenericList.svelte";
{prev_import}
  interface Props {{
    title: string;
    items: Item[];
    selected?: string;
    status?: Status;
  }}

  let {{
    title,
    items,
    selected = $bindable(""),
    status = {{ kind: "idle" }} as Status,
  }}: Props = $props();

  const sel = createSelection(items);
  let counter = $state(0);
  let doubled = $derived(counter * 2);
  let summary = $derived.by(() => describeStatus(status) + ":" + doubled.toFixed());
  let focusedItem: Item | null = $state(null);

  $effect(() => {{
    const n: number = sel.activeCount + doubled;
    void n;
  }});

  export function reset(): void {{
    counter = 0;
  }}

  function onBump(): void {{
    counter += 1;
  }}

  const asyncNote = Promise.resolve("synced");
</script>

{{#snippet badge(text: string)}}
  <span class="badge">{{text}}</span>
{{/snippet}}

<section class="card" data-comp={{COMP_ID_{i}}}>
  <header class="head">
    <h2>{{title}} ({{summary}})</h2>
    {{@render badge(selected)}}
  </header>

  {{#if focusedItem !== null}}
    <p class="focused">{{formatScore(focusedItem)}}</p>
  {{/if}}

  <GenericList items={{sel.items}} format={{formatScore}} />

  {{#each sel.items as it (it.id)}}
    {{@const label = formatScore(it)}}
    <span class="item">{{label}}</span>
  {{/each}}

  {{#await asyncNote then note}}
    <p class="note">{{note.toUpperCase()}}</p>
  {{/await}}

  <button type="button" class="btn" onclick={{onBump}}>Bump {{counter}}</button>
{prev_tag}</section>

<style>
  .card {{ padding: 1rem; border: 1px solid #ddd; }}
  .head {{ display: flex; gap: 0.5rem; }}
  .badge {{ font-weight: 600; }}
  .focused {{ color: #059669; }}
  .item {{ font-family: monospace; }}
  .note {{ font-size: 0.875rem; }}
  .btn {{ cursor: pointer; }}
</style>
"""
        _write_text(src_dir / f"Comp{i:03d}.svelte", comp_src)


# ---------------------------------------------------------------------------
# 5. Astro Pages (parse_dashboard_500k, parse_component_heavy_500k)
# ---------------------------------------------------------------------------


def _gen_astro_dashboard(target_bytes: int) -> str:
    head = """---
import Layout from '../layouts/Layout.astro';
import StatusBadge from '../components/StatusBadge.astro';
import LiveChart from '../components/LiveChart.svelte';
import UserMenu from '../components/UserMenu.astro';

export interface ServiceMetric {
  id: string;
  service: string;
  region: string;
  p99Ms: number;
  errorRate: number;
  active: boolean;
}

export interface Props {
  title?: string;
  metrics: ServiceMetric[];
  accentColor?: string;
}

export const prerender = false;
const { title = 'Mimir Telemetry', metrics, accentColor = '#2563eb' } = Astro.props;
const healthyCount = metrics.filter((m) => m.active && m.errorRate < 0.01).length;
const summary = { total: metrics.length, healthy: healthyCount };
---
<!DOCTYPE html>
<Layout title={title}>
  <header class="topbar" transition:name="header">
    <h1>{title}</h1>
    <UserMenu server:defer>
      <span slot="fallback" class="skeleton">Loading user...</span>
    </UserMenu>
  </header>
  <main class:list={["dashboard", { healthy: healthyCount > 0 }]}>
    <LiveChart client:visible={{ rootMargin: "120px" }} data={metrics} />
"""
    tail = """  </main>
</Layout>

<script>
  const panels = document.querySelectorAll('.panel');
  panels.forEach((el) => el.setAttribute('data-hydrated', 'true'));
</script>

<style define:vars={{ accentColor }}>
  .dashboard { display: grid; gap: 1rem; padding: 1.5rem; }
  .topbar { display: flex; justify-content: space-between; align-items: center; }
  .panel { border: 1px solid #e2e8f0; border-left: 3px solid var(--accentColor); padding: 1rem; }
  .panel-head { display: flex; justify-content: space-between; align-items: center; }
  .metric-row { display: flex; gap: 0.75rem; font-family: monospace; }
</style>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""    <section class="panel" data-panel="p{idx}" transition:name="panel-{idx}">
      <div class="panel-head">
        <h2>Cluster {idx} &mdash; {{summary.healthy}}/{{summary.total}}</h2>
        <StatusBadge ok={{healthyCount > 0}} label={{`cluster-{idx}-${{title}}`}} />
      </div>
      <ul class="metric-list">
        {{metrics.map((m) => (
          <li class="metric-row" data-region={{m.region}}>
            <span>{{m.service}}</span>
            <strong>{{m.p99Ms.toFixed(1)}}ms</strong>
            <em>{{(m.errorRate * 100).toFixed(2)}}%</em>
          </li>
        ))}}
      </ul>
    </section>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_astro_component_heavy(target_bytes: int) -> str:
    head = """---
import Card from '../components/Card.astro';
import Badge from '../components/Badge.astro';
import ActionBar from '../components/ActionBar.astro';

interface Entry {
  id: string;
  title: string;
  category: string;
  rating: number;
}

const { entries = [], env = 'prod' } = Astro.props as { entries?: Entry[]; env?: string };
---
<section class="catalog" data-env={env}>
"""
    tail = """</section>

<style>
  .catalog { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 1rem; }
  .slot-body { display: flex; flex-direction: column; gap: 0.5rem; }
</style>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""  <Card id="card-{idx}" elevation={{{idx % 4}}} featured={{{str(idx % 5 == 0).lower()}}}>
    <Badge slot="badge" tone="info" label="slot-{idx}" />
    <div class="slot-body">
      <h3>Component Group {idx}</h3>
      {{entries.map((entry) => (
        <ActionBar id={{entry.id}} title={{entry.title}} category={{entry.category}} rating={{entry.rating}} />
      ))}}
    </div>
  </Card>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


# ---------------------------------------------------------------------------
# 6. Astro-Check Project (50 strict Astro + TS files, 0 diags)
# ---------------------------------------------------------------------------


def _gen_astro_check_project(project_dir: Path, file_count: int = 50) -> None:
    """Generate a 50-file Astro + TS project valid in both Mimir and @astrojs/check."""
    src_dir = project_dir / "src"
    src_dir.mkdir(parents=True, exist_ok=True)

    _write_text(
        project_dir / "tsconfig.json",
        """{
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
""",
    )

    _write_text(
        src_dir / "shared.ts",
        """export interface Item {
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
""",
    )

    _write_text(
        src_dir / "GenericList.astro",
        """---
import type { Item } from "./shared";

export interface Props {
  items: Item[];
  format: (item: Item) => string;
  emptyLabel?: string;
}

const { items, format, emptyLabel = "none" } = Astro.props;
---

<ul class="list">
  {items.length > 0 ? (
    items.map((item: Item) => (
      <li class="row" data-id={item.id}>{format(item)}</li>
    ))
  ) : (
    <li class="empty">{emptyLabel}</li>
  )}
</ul>

<style>
  .list { list-style: none; padding: 0; }
  .row { margin: 0.25rem 0; }
  .empty { opacity: 0.6; }
</style>
""",
    )

    _write_text(
        src_dir / "[slug].astro",
        """---
import type { Item } from "./shared";
import { formatScore } from "./shared";

export async function getStaticPaths() {
  const seed: Item = { id: 1, label: "welcome", score: 99, active: true };
  return [
    { params: { slug: "welcome" }, props: { title: "Welcome", featured: seed } },
    { params: { slug: "docs" }, props: { title: "Docs", featured: seed } },
  ];
}

const { slug } = Astro.params;
const { title, featured } = Astro.props;
const heading: string = slug.toUpperCase() + " — " + title;
---

<article class="post">
  <h1>{heading}</h1>
  <p class="score">{formatScore(featured)}</p>
</article>

<style>
  .post { max-width: 65ch; margin: 0 auto; }
  .score { font-family: monospace; }
</style>
""",
    )

    for i in range(3, max(file_count, 4)):
        has_prev = i > 3
        prev_import = f'import PrevComp from "./Comp{i - 1:03d}.astro";\n' if has_prev else ""
        prev_tag = '  <PrevComp title={title} items={items} />\n' if has_prev else ""
        comp_src = f"""---
import type {{ Item, Status }} from "./shared";
import {{ describeStatus, formatScore }} from "./shared";
import GenericList from "./GenericList.astro";
{prev_import}
export const COMP_ID_{i} = {i};

export interface Props {{
  title: string;
  items: Item[];
  status?: Status;
  accent?: string;
}}

const {{
  title,
  items,
  status = {{ kind: "idle" }} as Status,
  accent = "#2563eb",
}} = Astro.props;

const activeItems: Item[] = items.filter((it: Item) => it.active);
const maybeLead: Item | null = activeItems.length > 0 ? activeItems[0] : null;
if (!title) return Astro.redirect("/404");

const summary = describeStatus(status) + ":" + activeItems.length.toFixed();
const totalCount = activeItems.length;
---

<section class="card" data-comp={{COMP_ID_{i}}}>
  <header class="head">
    <h2 data-transition-name="title-{i}" data-transition-animate="fade">{{title}} ({{summary}})</h2>
    <span class="badge">{{totalCount}}</span>
  </header>

  {{maybeLead !== null && (
    <p class="focused">{{formatScore(maybeLead)}}</p>
  )}}

  <GenericList items={{activeItems}} format={{(it: Item) => formatScore(it)}} />

  <div class="notes">
    {{activeItems.map((it: Item) => (
      <span class="item">{{it.label}}</span>
    ))}}
  </div>

  <slot name="footer">
    <p class="note">Synced via {{Astro.url.pathname}}</p>
  </slot>
{prev_tag}</section>

<script define:vars={{{{ totalCount }}}}>
  const doubled = totalCount * 2;
  void doubled;
</script>

<style define:vars={{{{ accent }}}}>
  .card {{ padding: 1rem; border: 1px solid var(--accent); }}
  .head {{ display: flex; gap: 0.5rem; }}
  .badge {{ font-weight: 600; }}
  .focused {{ color: #059669; }}
  .notes {{ display: flex; gap: 0.25rem; }}
  .item {{ font-family: monospace; }}
  .note {{ font-size: 0.875rem; }}
</style>
"""
        _write_text(src_dir / f"Comp{i:03d}.astro", comp_src)


# ---------------------------------------------------------------------------
# 7. CSS (modern, minified, utility, selector — ~400 KiB each)
# ---------------------------------------------------------------------------


def _gen_css_modern(target_bytes: int) -> str:
    head = """@layer reset, tokens, components, utilities;

@layer tokens {
  :root {
    --surface-0: oklch(98% 0.005 240);
    --surface-1: oklch(94% 0.01 240);
    --ink-0: oklch(20% 0.02 250);
    --accent: oklch(58% 0.21 260);
    --radius-md: clamp(0.375rem, 0.5vw, 0.75rem);
  }
}

@keyframes fade-slide {
  from { opacity: 0; transform: translateY(6px); }
  to { opacity: 1; transform: translateY(0); }
}

"""
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = f"""@layer components {{
  .card-{idx} {{
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    gap: calc(0.75rem + {idx % 4}px);
    padding: clamp(0.75rem, 1.5vw, 1.5rem);
    background: var(--surface-0);
    color: var(--ink-0);
    border: 1px solid color-mix(in oklch, var(--accent) {15 + (idx % 30)}%, transparent);
    border-radius: var(--radius-md);
    box-shadow: 0 2px 8px rgb(15 23 42 / 0.08);
    animation: fade-slide 220ms ease-out both;
  }}

  .card-{idx}:is(:hover, :focus-within) {{
    border-color: var(--accent);
    transform: translateY(-1px);
  }}

  @media (min-width: 64rem) {{
    .card-{idx} {{
      grid-template-columns: repeat(3, minmax(0, 1fr));
    }}
  }}
}}

"""
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


def _gen_css_minified(target_bytes: int) -> str:
    parts: list[str] = [":root{--a:#2563eb;--b:#0f172a;--r:8px}"]
    size = len(parts[0])
    idx = 0
    while size < target_bytes:
        chunk = (
            f".m{idx}{{display:flex;align-items:center;gap:{4 + (idx % 12)}px;padding:{8 + (idx % 8)}px 16px;"
            f"color:var(--b);background:#fff;border:1px solid #e2e8f0;border-radius:var(--r)}}"
            f".m{idx}:hover{{border-color:var(--a);box-shadow:0 1px 4px rgb(0 0 0/.1)}}"
            f"@media(min-width:48rem){{.m{idx}{{grid-column:span {(idx % 3) + 1}}}}}"
        )
        parts.append(chunk)
        size += len(chunk)
        idx += 1
    parts.append("\n")
    return "".join(parts)


def _gen_css_utility(target_bytes: int) -> str:
    parts: list[str] = ["/* Generated utility stylesheet */\n"]
    size = len(parts[0])
    idx = 0
    while size < target_bytes:
        rem = (idx % 32) * 0.25
        block = (
            f".p-{idx} {{ padding: {rem:.2f}rem; }}\n"
            f".m-{idx} {{ margin: {rem:.2f}rem; }}\n"
            f".gap-{idx} {{ gap: {rem:.2f}rem; }}\n"
            f".w-{idx} {{ width: {min(100, (idx % 20 + 1) * 5)}%; }}\n"
            f".bg-tone-{idx} {{ background-color: rgb({(idx * 17) % 256} {(idx * 31) % 256} {(idx * 47) % 256}); }}\n"
            f"@media (min-width: 48rem) {{ .md-p-{idx} {{ padding: {rem + 0.5:.2f}rem; }} }}\n"
        )
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


def _gen_css_selector(target_bytes: int) -> str:
    parts: list[str] = ["/* Selector-heavy stylesheet */\n"]
    size = len(parts[0])
    idx = 0
    while size < target_bytes:
        block = (
            f"main.app > section[data-group=\"g{idx % 16}\"] > article.item-{idx}:not(.hidden):nth-child(2n+1) "
            f"+ div.meta > a[href^=\"https://\"][data-rank=\"{idx % 10}\"]:is(:hover, :focus-visible) {{\n"
            f"  color: #1d4ed8;\n"
            f"  text-decoration-thickness: {(idx % 3) + 1}px;\n"
            f"}}\n"
            f"ul.nav-list li.slot-{idx}:where(.active, .current) > button[aria-expanded=\"true\"]::after {{\n"
            f"  content: \"\";\n"
            f"  display: inline-block;\n"
            f"  width: 6px;\n"
            f"  height: 6px;\n"
            f"}}\n"
        )
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


# ---------------------------------------------------------------------------
# 8. HTML5 (spa, entity_heavy, table — ~500 KiB each)
# ---------------------------------------------------------------------------


def _gen_html_spa(target_bytes: int) -> str:
    head = """<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Mimir Studio &mdash; Compiler Dashboard</title>
  <link rel="stylesheet" href="/assets/app.css">
  <style>
    :root { --bg: #0b1020; --fg: #e2e8f0; --accent: #38bdf8; }
    body { margin: 0; background: var(--bg); color: var(--fg); font-family: system-ui, sans-serif; }
    .card { border: 1px solid #1e293b; border-radius: 12px; padding: 16px; }
  </style>
</head>
<body>
  <div id="app" class="shell">
    <header class="topbar">
      <nav aria-label="Primary">
        <a href="/overview">Overview</a>
        <a href="/diagnostics">Diagnostics</a>
        <a href="/benchmarks">Benchmarks</a>
      </nav>
    </header>
    <main class="content">
"""
    tail = """    </main>
  </div>
  <script type="module">
    const cards = document.querySelectorAll('.card');
    console.log('Mounted cards:', cards.length);
  </script>
</body>
</html>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""      <article class="card" id="node-{idx}" data-region="r{idx % 6}" data-healthy="true">
        <header class="card-head">
          <h2>Service Node #{idx}</h2>
          <span class="pill">p99: {12 + (idx % 45)}.{idx % 10}ms</span>
        </header>
        <p>Incremental workspace graph worker <code>worker_{idx:04d}</code> processed <strong>{100 + idx}</strong> modules with 0 errors.</p>
        <ul class="tags">
          <li>odin</li>
          <li>arm64</li>
          <li>x86_64</li>
        </ul>
      </article>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_html_entity_heavy(target_bytes: int) -> str:
    head = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Character References &amp; Entities &mdash; Test Corpus</title>
</head>
<body>
  <main>
"""
    tail = """  </main>
</body>
</html>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = (
            f'    <p id="e-{idx}" data-label="A &amp; B &lt;C&gt; &quot;Q{idx}&quot;">'
            f'Entry #{idx}: &laquo;Mimir&raquo; &mdash; &copy; 2026 &middot; &euro;19.99 &ne; &infin; '
            f'&rarr; &#8212; &#x2022; &#x2713; &lt;tag attr=&quot;val&quot;&gt; &amp; &apos;ok&apos;.</p>\n'
        )
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_html_table(target_bytes: int) -> str:
    head = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Telemetry Data Grid</title>
</head>
<body>
  <table class="grid" data-sortable="true">
    <thead>
      <tr>
        <th scope="col">ID</th>
        <th scope="col">Module</th>
        <th scope="col">Bytes</th>
        <th scope="col">Throughput</th>
        <th scope="col">Peak RSS</th>
        <th scope="col">Status</th>
      </tr>
    </thead>
    <tbody>
"""
    tail = """    </tbody>
    <tfoot>
      <tr>
        <td colspan="6">End of telemetry snapshot</td>
      </tr>
    </tfoot>
  </table>
</body>
</html>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = (
            f'      <tr data-row="{idx}">'
            f'<td>{idx:05d}</td>'
            f'<td><code>pkg/mod_{idx:04d}.ts</code></td>'
            f'<td>{4096 + (idx % 8192)}</td>'
            f'<td>{120 + (idx % 240)}.{(idx * 7) % 100:02d} MB/s</td>'
            f'<td>{8 + (idx % 16)}.{(idx * 3) % 10} MiB</td>'
            f'<td class="ok">PASS</td>'
            f'</tr>\n'
        )
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


# ---------------------------------------------------------------------------
# 9. JSON & JSONC (api_objects, geo_floats, minified_ast, tsconfig_jsonc)
# ---------------------------------------------------------------------------


def _gen_json_api_objects(target_bytes: int) -> str:
    items: list[dict[str, object]] = []
    # Estimate ~280 bytes per object in pretty JSON
    count = max(100, target_bytes // 290)
    for i in range(count):
        items.append(
            {
                "id": f"evt_{i:06d}",
                "service": f"compiler-worker-{i % 16}",
                "region": ("eu-central-1", "us-east-1", "ap-northeast-1")[i % 3],
                "ok": (i % 11) != 0,
                "duration_ms": round(1.25 + (i % 97) * 0.13, 3),
                "retries": i % 4,
                "error": None if (i % 11) != 0 else f"timeout on shard \"s{i % 8}\"",
                "tags": ["mimir", f"tier-{i % 3}", f"batch-{i % 12}"],
                "meta": {"bytes": 4096 + (i % 50000), "cached": (i % 2) == 0},
            }
        )
    payload = {"version": "2026.12", "total": len(items), "items": items}
    return json.dumps(payload, indent=2) + "\n"


def _gen_json_geo_floats(target_bytes: int) -> str:
    features: list[dict[str, object]] = []
    count = max(100, target_bytes // 340)
    for i in range(count):
        lon = round(-122.4194 + (i % 500) * 0.00137, 6)
        lat = round(37.7749 + (i // 500) * 0.00191, 6)
        ring = [
            [lon, lat],
            [round(lon + 0.0042, 6), lat],
            [round(lon + 0.0042, 6), round(lat + 0.0031, 6)],
            [lon, round(lat + 0.0031, 6)],
            [lon, lat],
        ]
        features.append(
            {
                "type": "Feature",
                "id": i,
                "properties": {
                    "elevation": round(14.5 + (i % 300) * 0.75, 2),
                    "density": round(0.125 + (i % 100) * 0.0091, 4),
                    "zone": f"Z{i % 24:02d}",
                },
                "geometry": {"type": "Polygon", "coordinates": [ring]},
            }
        )
    payload = {"type": "FeatureCollection", "features": features}
    return json.dumps(payload, separators=(",", ":")) + "\n"


def _gen_json_minified_ast(target_bytes: int) -> str:
    body: list[dict[str, object]] = []
    count = max(100, target_bytes // 260)
    for i in range(count):
        body.append(
            {
                "type": "VariableDeclaration",
                "kind": "const",
                "start": i * 48,
                "end": i * 48 + 42,
                "declarations": [
                    {
                        "type": "VariableDeclarator",
                        "id": {"type": "Identifier", "name": f"node_{i}"},
                        "init": {
                            "type": "BinaryExpression",
                            "operator": "+",
                            "left": {"type": "NumericLiteral", "value": i},
                            "right": {"type": "NumericLiteral", "value": (i % 17) + 1},
                        },
                    }
                ],
            }
        )
    payload = {"type": "Program", "sourceType": "module", "body": body}
    return json.dumps(payload, separators=(",", ":")) + "\n"


def _gen_jsonc_tsconfig(target_bytes: int) -> str:
    parts: list[str] = [
        """/* ============================================================================
 * Monorepo TypeScript Workspace Configuration (JSONC)
 * Contains line comments, block comments, and trailing commas.
 * ============================================================================ */
{
  // Shared compiler options
  "compilerOptions": {
    "target": "ES2024",
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "lib": [
      "ES2024",
      "DOM",
      "DOM.Iterable", // trailing comma
    ],
    "strict": true,
    "skipLibCheck": true,
    "noEmit": true,
    /* Workspace path mappings */
    "paths": {
"""
    ]
    size = len(parts[0])
    idx = 0
    while size < target_bytes // 2:
        entry = (
            f'      // Package alias #{idx}\n'
            f'      "@workspace/pkg-{idx:04d}/*": [\n'
            f'        "./packages/pkg-{idx:04d}/src/*",\n'
            f'        "./packages/pkg-{idx:04d}/types/*", // fallback\n'
            f'      ],\n'
        )
        parts.append(entry)
        size += len(entry)
        idx += 1

    mid = """    },
  },
  /* Project references across the monorepo */
  "references": [
"""
    parts.append(mid)
    size += len(mid)

    ref_idx = 0
    while size < target_bytes - 256:
        entry = (
            f'    // Reference #{ref_idx}\n'
            f'    {{ "path": "./packages/pkg-{ref_idx:04d}" }},\n'
        )
        parts.append(entry)
        size += len(entry)
        ref_idx += 1

    parts.append("  ],\n}\n")
    return "".join(parts)


# ---------------------------------------------------------------------------
# 10. YAML 1.2 (github_actions, k8s_multidoc, openapi — ~400 KiB each)
# ---------------------------------------------------------------------------


def _gen_yaml_github_actions(target_bytes: int) -> str:
    head = """# Monorepo CI/CD Verification Workflow
name: Mimir Full CI Matrix
on:
  push:
    branches: [main, "release/*"]
  pull_request:
    branches: [main]
  workflow_dispatch:
    inputs:
      profile:
        description: "Build optimization profile"
        default: "speed"
        required: false

concurrency:
  group: "ci-${{ github.ref }}"
  cancel-in-progress: true

env:
  ODIN_VERSION: "dev-2026-12"
  CARGO_TERM_COLOR: always
  CI_TIMEOUT_SECONDS: 900
  ENABLE_ASAN: true

jobs:
"""
    runners = ("ubuntu-24.04", "ubuntu-24.04-arm", "macos-15")
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        runner = runners[idx % len(runners)]
        block = f"""  # Verification job #{idx:03d}
  verify_pkg_{idx:03d}:
    name: "Verify package-{idx:03d} ({runner})"
    runs-on: {runner}
    timeout-minutes: 20
    permissions:
      contents: read
      checks: write
    strategy:
      fail-fast: false
      matrix:
        mode: [check, test, asan]
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
        with:
          fetch-depth: 1
      - name: Run verification suite
        env:
          PKG_ID: "pkg_{idx:03d}"
          RETRY_LIMIT: {(idx % 3) + 1}
        run: |
          make check PKG=core
          make test PKG=core
"""
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


def _gen_yaml_k8s_multidoc(target_bytes: int) -> str:
    parts: list[str] = []
    size = 0
    idx = 0
    while size < target_bytes:
        doc = f"""---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mimir-worker-{idx:04d}
  namespace: compiler-prod
  labels:
    app: mimir-worker
    shard: "s{idx % 16:02d}"
    tier: compute
spec:
  replicas: {(idx % 5) + 1}
  selector:
    matchLabels:
      app: mimir-worker
      shard: "s{idx % 16:02d}"
  template:
    metadata:
      labels:
        app: mimir-worker
        shard: "s{idx % 16:02d}"
    spec:
      containers:
        - name: engine
          image: "ghcr.io/mimir/engine:2026.12.{idx % 20}"
          ports:
            - containerPort: {8080 + (idx % 100)}
              protocol: TCP
          env:
            - name: WORKER_THREADS
              value: "{(idx % 8) + 2}"
            - name: LOG_LEVEL
              value: info
          resources:
            requests:
              cpu: "250m"
              memory: "128Mi"
            limits:
              cpu: "1000m"
              memory: "512Mi"
"""
        parts.append(doc)
        size += len(doc)
        idx += 1
    return "".join(parts)


def _gen_yaml_openapi(target_bytes: int) -> str:
    head = """openapi: "3.1.0"
info:
  title: Mimir Compiler Service API
  version: "2026.12.0"
  description: "High-performance JS/TS and polyglot analysis API."
servers:
  - url: "https://api.mimir.local/v1"
paths:
"""
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = f"""  "/v1/workspaces/ws-{idx:04d}/analyze":
    post:
      operationId: analyzeWorkspace{idx:04d}
      summary: "Analyze workspace {idx:04d}"
      tags:
        - analysis
        - "shard-{idx % 8}"
      parameters:
        - name: strict
          in: query
          required: false
          schema:
            type: boolean
            default: true
      responses:
        "200":
          description: "Analysis succeeded"
          content:
            application/json:
              schema:
                type: object
                properties:
                  diagnostics:
                    type: integer
                  elapsedMs:
                    type: number
        "400":
          description: "Invalid request payload"
"""
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


# ---------------------------------------------------------------------------
# 11. XML 1.0 (svg_icons, maven_pom, rss_feed, cdata — ~400 KiB each)
# ---------------------------------------------------------------------------


def _gen_xml_svg_icons(target_bytes: int) -> str:
    head = """<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" version="1.1" style="display:none">
  <defs>
    <linearGradient id="accent-grad" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#38bdf8"/>
      <stop offset="100%" stop-color="#2563eb"/>
    </linearGradient>
  </defs>
"""
    tail = "</svg>\n"
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""  <symbol id="icon-{idx:04d}" viewBox="0 0 24 24">
    <title>Icon #{idx:04d}</title>
    <g fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">
      <rect x="2" y="2" width="20" height="20" rx="4" data-slot="{idx % 12}"/>
      <path d="M6 12 L10 16 L18 8 M4 {4 + (idx % 10)} H20"/>
      <circle cx="17.5" cy="7.5" r="1.5" fill="url(#accent-grad)"/>
      <use xlink:href="#accent-grad" x="0" y="0"/>
    </g>
  </symbol>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_xml_maven_pom(target_bytes: int) -> str:
    head = """<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>dev.mimir</groupId>
  <artifactId>mimir-benchmark-reactor</artifactId>
  <version>2026.12.0</version>
  <packaging>pom</packaging>
  <properties>
    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>
    <maven.compiler.release>21</maven.compiler.release>
  </properties>
  <dependencies>
"""
    tail = """  </dependencies>
</project>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        scope = ("compile", "runtime", "test")[idx % 3]
        block = f"""    <dependency>
      <groupId>dev.mimir.modules</groupId>
      <artifactId>mimir-pkg-{idx:04d}</artifactId>
      <version>1.{idx % 12}.{idx % 30}</version>
      <scope>{scope}</scope>
      <exclusions>
        <exclusion>
          <groupId>commons-logging</groupId>
          <artifactId>commons-logging</artifactId>
        </exclusion>
      </exclusions>
    </dependency>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_xml_rss_feed(target_bytes: int) -> str:
    head = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Mimir Engineering Feed &amp; Benchmarks</title>
    <link>https://mimir.local/feed</link>
    <description>Release notes, parser benchmarks &amp; compiler telemetry.</description>
    <language>en-us</language>
"""
    tail = """  </channel>
</rss>
"""
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""    <item>
      <title>Release Note #{idx:04d}: Parser &amp; Arena Improvements</title>
      <link>https://mimir.local/posts/{idx:04d}</link>
      <guid isPermaLink="true">https://mimir.local/posts/{idx:04d}</guid>
      <dc:creator>mimir-bot-{idx % 5}</dc:creator>
      <category>compiler</category>
      <description>Reduced Peak RSS by {5 + (idx % 25)}% on &lt;strict&gt; TypeScript workloads &amp; improved throughput.</description>
    </item>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


def _gen_xml_cdata(target_bytes: int) -> str:
    head = """<?xml version="1.0" encoding="UTF-8"?>
<?mimir-processor version="1.0"?>
<!-- XML CDATA stress fixture -->
<bundle version="2026.12">
"""
    tail = "</bundle>\n"
    parts = [head]
    size = len(head) + len(tail)
    idx = 0
    while size < target_bytes:
        block = f"""  <snippet id="s-{idx:04d}" lang="ts">
    <!-- Embedded raw payload #{idx} -->
    <code><![CDATA[function compute_{idx}(a: number, b: number): boolean {{ return a < b && b > 0 && (a & 1) === 0; }}]]></code>
    <template><![CDATA[<div class="box" data-id="{idx}"><span>a < b & c > d</span></div>]]></template>
  </snippet>
"""
        parts.append(block)
        size += len(block)
        idx += 1
    parts.append(tail)
    return "".join(parts)


# ---------------------------------------------------------------------------
# 12. Markdown / GFM (gfm_docs, prose_links — ~500 KiB each)
# ---------------------------------------------------------------------------


def _gen_md_gfm_docs(target_bytes: int) -> str:
    head = """# Mimir Architecture & GFM Reference

> Zero-copy arena-allocated compiler infrastructure written in Odin.

"""
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = f"""## Section {idx}: Incremental Pass Pipeline

This section documents **pass `{idx}`** with *strict invariants*, ~~deprecated hooks~~, and [API specs](https://mimir.local/docs/pass-{idx}).

- [x] Lexer fast path for ASCII identifiers
- [x] Arena checkpoint/restore for speculative parsing
- [ ] Extended incremental invalidation for cluster `{idx % 8}`

| Metric | Target | Observed | Notes |
| --- | ---: | ---: | --- |
| Parse throughput | 450 MB/s | {460 + (idx % 90)} MB/s | Zero-copy slices |
| Peak RSS | 16.0 MiB | {10 + (idx % 6)}.{(idx * 3) % 10} MiB | Virtual arena |
| Diagnostics | 0 | 0 | Deterministic |

```ts
export function runPass_{idx}(input: string): number {{
  return input.length + {idx};
}}
```

"""
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


def _gen_md_prose_links(target_bytes: int) -> str:
    head = "# Compiler Engineering Notes & Cross-References\n\n"
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = (
            f"Paragraph {idx}: Modern *incremental* compilers rely on **compact arenas**, "
            f"`u32` node indices, and [deterministic spans](https://mimir.local/spec/{idx} \"Spec {idx}\") "
            f"rather than pointer-heavy object graphs. See also [reference {idx}][ref-{idx}] and "
            f"<https://mimir.local/bench/{idx}> for live cross-architecture results on ARM64 and x86_64.\n\n"
            f"[ref-{idx}]: https://mimir.local/ref/{idx} \"Reference {idx}\"\n\n"
        )
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


# ---------------------------------------------------------------------------
# 13. TOML 1.0 (cargo_workspace, nested_config — ~400 KiB each)
# ---------------------------------------------------------------------------


def _gen_toml_cargo_workspace(target_bytes: int) -> str:
    head = """[workspace]
resolver = "2"
members = [
  "crates/core",
  "crates/lexer",
  "crates/parser",
  "crates/semantic",
]

[workspace.package]
version = "2026.12.0"
edition = "2024"
license = "MIT"
repository = "https://github.com/mimir/mimir"
published_at = 2026-12-20T12:00:00Z

[workspace.dependencies]
"""
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = (
            f'crate_{idx:04d} = {{ version = "1.{idx % 15}.{idx % 25}", '
            f'default-features = false, features = ["std", "simd", "tier_{idx % 4}"] }}\n'
        )
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


def _gen_toml_nested_config(target_bytes: int) -> str:
    head = """# Mimir Cluster Service Configuration (TOML 1.0)
title = "mimir-cluster"
schema_version = 1
enabled = true
updated_at = 2026-12-20T15:00:00Z

[global]
max_workers = 16
memory_limit_mib = 512.0
mask = 0xFF00_AA55
umask = 0o755
flags = 0b1010_0101

"""
    parts = [head]
    size = len(head)
    idx = 0
    while size < target_bytes:
        block = f"""[[services]]
id = "svc-{idx:04d}"
region = "{('eu-central', 'us-east', 'ap-south')[idx % 3]}"
port = {8000 + (idx % 1000)}
weight = {round(0.5 + (idx % 20) * 0.25, 2)}
tls = {str((idx % 2) == 0).lower()}
tags = ["core", "shard-{idx % 16}", "v2"]
limits = {{ cpu = {(idx % 8) + 1}, mem_mib = {128 + (idx % 4) * 64}, timeout_ms = {1500 + (idx % 5) * 250} }}
banner = \"\"\"
Service svc-{idx:04d} ready for incremental analysis.
\"\"\"

"""
        parts.append(block)
        size += len(block)
        idx += 1
    return "".join(parts)


# ---------------------------------------------------------------------------
# Fixture Builders Registry (maps suite fixture rel_path -> builder)
# ---------------------------------------------------------------------------


def _build_single_file(root: Path, rel_path: str, gen: Callable[[], str]) -> FixtureEntry:
    full = root / rel_path
    data = _write_text(full, gen())
    return FixtureEntry(
        rel_path=rel_path,
        kind="file",
        bytes=len(data),
        sha256=_sha256_bytes(data),
        file_count=1,
    )


def _build_dir_fixture(root: Path, rel_path: str, gen: Callable[[Path], None]) -> FixtureEntry:
    full = root / rel_path
    gen(full)
    total_bytes, file_count, digest = _sha256_tree(full)
    return FixtureEntry(
        rel_path=rel_path,
        kind="dir",
        bytes=total_bytes,
        sha256=digest,
        file_count=file_count,
    )


def _build_project_fixture(root: Path, rel_tsconfig: str, gen: Callable[[Path], None]) -> FixtureEntry:
    tsconfig_path = root / rel_tsconfig
    project_dir = tsconfig_path.parent
    gen(project_dir)
    total_bytes, file_count, digest = _sha256_tree(project_dir)
    return FixtureEntry(
        rel_path=rel_tsconfig,
        kind="project",
        bytes=total_bytes,
        sha256=digest,
        file_count=file_count,
        project_dir=project_dir.relative_to(root).as_posix(),
    )


FIXTURE_BUILDERS: dict[str, Callable[[Path], FixtureEntry]] = {
    # 1. core
    "core/sample_500k.js": lambda r: _build_single_file(r, "core/sample_500k.js", lambda: _gen_js_corpus(500 * 1024)),
    "core/minified_500k.js": lambda r: _build_single_file(r, "core/minified_500k.js", lambda: _gen_minified_js_corpus(500 * 1024)),
    "core/sample_500k.ts": lambda r: _build_single_file(r, "core/sample_500k.ts", lambda: _gen_ts_corpus(500 * 1024)),
    "core/sample_500k.tsx": lambda r: _build_single_file(r, "core/sample_500k.tsx", lambda: _gen_tsx_corpus(500 * 1024)),
    "core/sample_500k.jsx": lambda r: _build_single_file(r, "core/sample_500k.jsx", lambda: _gen_jsx_corpus(500 * 1024)),
    "core/large_2mb.ts": lambda r: _build_single_file(r, "core/large_2mb.ts", lambda: _gen_ts_corpus(2 * 1024 * 1024)),
    "core/batch_1000": lambda r: _build_dir_fixture(r, "core/batch_1000", _gen_batch_1000),
    # 2. check
    "check/ts_project_100/tsconfig.json": lambda r: _build_project_fixture(
        r, "check/ts_project_100/tsconfig.json", lambda d: _gen_ts_check_project(d, 100)
    ),
    "check/ts_project_500/tsconfig.json": lambda r: _build_project_fixture(
        r, "check/ts_project_500/tsconfig.json", lambda d: _gen_ts_check_project(d, 500)
    ),
    # 3. svelte
    "svelte/dashboard_500k.svelte": lambda r: _build_single_file(
        r, "svelte/dashboard_500k.svelte", lambda: _gen_svelte_dashboard(500 * 1024)
    ),
    "svelte/template_heavy_500k.svelte": lambda r: _build_single_file(
        r, "svelte/template_heavy_500k.svelte", lambda: _gen_svelte_template_heavy(500 * 1024)
    ),
    # 4. svelte-check
    "svelte-check/svelte_project_50/tsconfig.json": lambda r: _build_project_fixture(
        r, "svelte-check/svelte_project_50/tsconfig.json", lambda d: _gen_svelte_check_project(d, 50)
    ),
    # 5. astro
    "astro/dashboard_500k.astro": lambda r: _build_single_file(
        r, "astro/dashboard_500k.astro", lambda: _gen_astro_dashboard(500 * 1024)
    ),
    "astro/component_heavy_500k.astro": lambda r: _build_single_file(
        r, "astro/component_heavy_500k.astro", lambda: _gen_astro_component_heavy(500 * 1024)
    ),
    # 6. astro-check
    "astro-check/astro_project_50/tsconfig.json": lambda r: _build_project_fixture(
        r, "astro-check/astro_project_50/tsconfig.json", lambda d: _gen_astro_check_project(d, 50)
    ),
    # 7. css
    "css/modern_400k.css": lambda r: _build_single_file(r, "css/modern_400k.css", lambda: _gen_css_modern(400 * 1024)),
    "css/minified_400k.css": lambda r: _build_single_file(r, "css/minified_400k.css", lambda: _gen_css_minified(400 * 1024)),
    "css/utility_400k.css": lambda r: _build_single_file(r, "css/utility_400k.css", lambda: _gen_css_utility(400 * 1024)),
    "css/selector_400k.css": lambda r: _build_single_file(r, "css/selector_400k.css", lambda: _gen_css_selector(400 * 1024)),
    # 8. html
    "html/spa_500k.html": lambda r: _build_single_file(r, "html/spa_500k.html", lambda: _gen_html_spa(500 * 1024)),
    "html/entity_heavy_500k.html": lambda r: _build_single_file(
        r, "html/entity_heavy_500k.html", lambda: _gen_html_entity_heavy(500 * 1024)
    ),
    "html/table_500k.html": lambda r: _build_single_file(r, "html/table_500k.html", lambda: _gen_html_table(500 * 1024)),
    # 9. json
    "json/api_objects_400k.json": lambda r: _build_single_file(
        r, "json/api_objects_400k.json", lambda: _gen_json_api_objects(400 * 1024)
    ),
    "json/geo_floats_400k.json": lambda r: _build_single_file(
        r, "json/geo_floats_400k.json", lambda: _gen_json_geo_floats(400 * 1024)
    ),
    "json/minified_ast_400k.json": lambda r: _build_single_file(
        r, "json/minified_ast_400k.json", lambda: _gen_json_minified_ast(400 * 1024)
    ),
    "json/tsconfig_jsonc_400k.jsonc": lambda r: _build_single_file(
        r, "json/tsconfig_jsonc_400k.jsonc", lambda: _gen_jsonc_tsconfig(400 * 1024)
    ),
    # 10. yaml
    "yaml/github_actions_400k.yaml": lambda r: _build_single_file(
        r, "yaml/github_actions_400k.yaml", lambda: _gen_yaml_github_actions(400 * 1024)
    ),
    "yaml/k8s_multidoc_400k.yaml": lambda r: _build_single_file(
        r, "yaml/k8s_multidoc_400k.yaml", lambda: _gen_yaml_k8s_multidoc(400 * 1024)
    ),
    "yaml/openapi_400k.yaml": lambda r: _build_single_file(
        r, "yaml/openapi_400k.yaml", lambda: _gen_yaml_openapi(400 * 1024)
    ),
    # 11. xml
    "xml/svg_icons_400k.xml": lambda r: _build_single_file(
        r, "xml/svg_icons_400k.xml", lambda: _gen_xml_svg_icons(400 * 1024)
    ),
    "xml/maven_pom_400k.xml": lambda r: _build_single_file(
        r, "xml/maven_pom_400k.xml", lambda: _gen_xml_maven_pom(400 * 1024)
    ),
    "xml/rss_feed_400k.xml": lambda r: _build_single_file(
        r, "xml/rss_feed_400k.xml", lambda: _gen_xml_rss_feed(400 * 1024)
    ),
    "xml/cdata_400k.xml": lambda r: _build_single_file(r, "xml/cdata_400k.xml", lambda: _gen_xml_cdata(400 * 1024)),
    # 12. md
    "md/gfm_docs_500k.md": lambda r: _build_single_file(r, "md/gfm_docs_500k.md", lambda: _gen_md_gfm_docs(500 * 1024)),
    "md/prose_links_500k.md": lambda r: _build_single_file(
        r, "md/prose_links_500k.md", lambda: _gen_md_prose_links(500 * 1024)
    ),
    # 13. toml
    "toml/cargo_workspace_400k.toml": lambda r: _build_single_file(
        r, "toml/cargo_workspace_400k.toml", lambda: _gen_toml_cargo_workspace(400 * 1024)
    ),
    "toml/nested_config_400k.toml": lambda r: _build_single_file(
        r, "toml/nested_config_400k.toml", lambda: _gen_toml_nested_config(400 * 1024)
    ),
}


def required_fixtures_for_suites(suites: list[SuiteSpec]) -> list[str]:
    """Return ordered unique fixture keys required by the given suites."""
    out: list[str] = []
    seen: set[str] = set()
    for s in suites:
        for c in s.cases:
            if c.fixture not in seen:
                seen.add(c.fixture)
                out.append(c.fixture)
    return out


def _verify_entry_on_disk(fixture_root: Path, entry_dict: dict[str, object]) -> bool:
    rel_path = str(entry_dict.get("path", ""))
    kind = str(entry_dict.get("kind", "file"))
    expected_bytes = int(entry_dict.get("bytes", -1))
    expected_sha = str(entry_dict.get("sha256", ""))
    target = fixture_root / rel_path
    if not target.exists():
        return False
    if kind == "file":
        if not target.is_file():
            return False
        actual_bytes, actual_sha = _sha256_file(target)
        return actual_bytes == expected_bytes and actual_sha == expected_sha
    if kind == "dir":
        if not target.is_dir():
            return False
        actual_bytes, actual_count, actual_sha = _sha256_tree(target)
        return (
            actual_bytes == expected_bytes
            and actual_count == int(entry_dict.get("file_count", -1))
            and actual_sha == expected_sha
        )
    if kind == "project":
        project_rel = str(entry_dict.get("project_dir", ""))
        project_dir = fixture_root / project_rel if project_rel else target.parent
        if not target.is_file() or not project_dir.is_dir():
            return False
        actual_bytes, actual_count, actual_sha = _sha256_tree(project_dir)
        return (
            actual_bytes == expected_bytes
            and actual_count == int(entry_dict.get("file_count", -1))
            and actual_sha == expected_sha
        )
    return False


def _compute_manifest_sha(fixtures_map: dict[str, dict[str, object]]) -> str:
    h = hashlib.sha256()
    for key in sorted(fixtures_map.keys()):
        entry = fixtures_map[key]
        h.update(f"{key}:{entry['bytes']}:{entry['sha256']}\n".encode("utf-8"))
    return h.hexdigest()


@dataclass
class MaterializedFixtures:
    """Resolved on-disk fixture directory and verified manifest metadata."""

    root: Path
    manifest_path: Path
    generator_sha256: str
    manifest_sha256: str
    entries: dict[str, FixtureEntry]
    regenerated: list[str]
    reused: list[str]

    def path_for(self, rel_path: str) -> Path:
        return self.root / rel_path

    def bytes_for(self, rel_path: str) -> int:
        entry = self.entries.get(rel_path)
        return entry.bytes if entry is not None else 0


def ensure_fixtures(
    *,
    cache_dir: Path = DEFAULT_CACHE_DIR,
    suites: Optional[list[SuiteSpec]] = None,
    force: bool = False,
) -> MaterializedFixtures:
    """Ensure all fixtures for `suites` exist and match SHA-256 manifest.

    Stores fixtures under `<cache_dir>/fixtures/<sha256_prefix>/` with `manifest.json`.
    """
    selected_suites = list(SUITES) if suites is None else suites
    needed = required_fixtures_for_suites(selected_suites)

    gen_sha = generator_fingerprint()
    prefix = gen_sha[:12]
    fixture_root = cache_dir / "fixtures" / prefix
    fixture_root.mkdir(parents=True, exist_ok=True)
    manifest_path = fixture_root / "manifest.json"

    existing_fixtures: dict[str, dict[str, object]] = {}
    if manifest_path.is_file() and not force:
        try:
            raw = json.loads(manifest_path.read_text(encoding="utf-8"))
            if (
                isinstance(raw, dict)
                and raw.get("schema_version") == MANIFEST_SCHEMA_VERSION
                and raw.get("generator_sha256") == gen_sha
                and isinstance(raw.get("fixtures"), dict)
            ):
                existing_fixtures = raw["fixtures"]
        except (OSError, json.JSONDecodeError):
            existing_fixtures = {}

    updated_map: dict[str, dict[str, object]] = dict(existing_fixtures)
    entries: dict[str, FixtureEntry] = {}
    regenerated: list[str] = []
    reused: list[str] = []

    for rel_path in needed:
        if rel_path not in FIXTURE_BUILDERS:
            raise KeyError(f"No fixture builder registered for '{rel_path}'")

        existing_entry = existing_fixtures.get(rel_path)
        if (
            not force
            and isinstance(existing_entry, dict)
            and _verify_entry_on_disk(fixture_root, existing_entry)
        ):
            entries[rel_path] = FixtureEntry(
                rel_path=rel_path,
                kind=str(existing_entry["kind"]),
                bytes=int(existing_entry["bytes"]),
                sha256=str(existing_entry["sha256"]),
                file_count=int(existing_entry.get("file_count", 1)),
                project_dir=str(existing_entry.get("project_dir", "")),
            )
            reused.append(rel_path)
            continue

        built = FIXTURE_BUILDERS[rel_path](fixture_root)
        entries[rel_path] = built
        updated_map[rel_path] = {
            "kind": built.kind,
            "path": built.rel_path,
            "bytes": built.bytes,
            "file_count": built.file_count,
            "sha256": built.sha256,
            **({"project_dir": built.project_dir} if built.project_dir else {}),
        }
        regenerated.append(rel_path)

    manifest_sha = _compute_manifest_sha(updated_map)
    manifest_obj = {
        "schema_version": MANIFEST_SCHEMA_VERSION,
        "generator_sha256": gen_sha,
        "manifest_sha256": manifest_sha,
        "fixtures": updated_map,
    }
    if regenerated or not manifest_path.is_file():
        manifest_path.write_text(json.dumps(manifest_obj, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    return MaterializedFixtures(
        root=fixture_root,
        manifest_path=manifest_path,
        generator_sha256=gen_sha,
        manifest_sha256=manifest_sha,
        entries=entries,
        regenerated=regenerated,
        reused=reused,
    )


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Generate and verify deterministic Mimir benchmark fixtures.")
    parser.add_argument("--suite", default="all", help="Comma-separated suite names or 'all' (default: all)")
    parser.add_argument("--cache-dir", default=str(DEFAULT_CACHE_DIR), help="Persistent cache root directory")
    parser.add_argument("--force", action="store_true", help="Force regeneration even if SHA-256 matches")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit summary as JSON")
    args = parser.parse_args(argv)

    selected = resolve_suites(args.suite)
    mat = ensure_fixtures(cache_dir=Path(args.cache_dir).expanduser(), suites=selected, force=args.force)

    if args.as_json:
        out = {
            "root": str(mat.root),
            "manifest": str(mat.manifest_path),
            "generator_sha256": mat.generator_sha256,
            "manifest_sha256": mat.manifest_sha256,
            "fixture_count": len(mat.entries),
            "regenerated": len(mat.regenerated),
            "reused": len(mat.reused),
            "total_bytes": sum(e.bytes for e in mat.entries.values()),
        }
        print(json.dumps(out, indent=2))
    else:
        total_mib = sum(e.bytes for e in mat.entries.values()) / (1024.0 * 1024.0)
        print(f"Fixture root: {mat.root}")
        print(f"Manifest SHA: {mat.manifest_sha256}")
        print(
            f"Fixtures:     {len(mat.entries)} total "
            f"({len(mat.reused)} cached, {len(mat.regenerated)} generated, {total_mib:.2f} MiB)"
        )
        for key in sorted(mat.entries.keys()):
            e = mat.entries[key]
            print(f"  {key:<46} {e.bytes:>10,} B  files={e.file_count:<4}  sha={e.sha256[:12]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
