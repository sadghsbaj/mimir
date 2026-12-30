#!/usr/bin/env python3
"""Non-negotiable performance speed-gate for `mimir check`.

Generates deterministic, realistic modern TypeScript multi-file projects in a
temporary directory (automatically cleaned up), benchmarks `mimir check`
(auto-threads and `--threads 1`, plus optional `--compare-tsgo`) over median of
5 warm runs with Peak RSS measurement via `os.posix_spawnp` + `os.wait4`
(falling back to `/usr/bin/time -v`), and gates regressions against
`bench/baselines/check_modern_baseline.json`.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MIMIR_BIN = REPO_ROOT / "bin" / "mimir"
DEFAULT_BASELINE_PATH = REPO_ROOT / "bench" / "baselines" / "check_modern_baseline.json"
DEFAULT_TSGO_CACHE = Path.home() / ".cache" / "mimir-bench" / "bin" / "tsgo"
DEFAULT_TSRS_CACHE = Path.home() / ".cache" / "mimir-bench" / "bin" / "tsrs"
DEFAULT_OXLINT_PATHS = (
    Path.home() / ".bun" / "bin" / "oxlint",
    Path.home() / ".local" / "bin" / "oxlint",
)

WALL_REGRESSION_PCT = 5.0
WALL_FLOOR_MS = 1.5
RSS_REGRESSION_PCT = 8.0

ALL_WORKLOADS = ("modern_50", "modern_200", "ts_project_500")


@dataclass
class WorkloadStats:
    name: str
    files: int
    loc: int
    total_bytes: int


@dataclass
class RunMeasurement:
    median_ms: float
    min_ms: float
    max_ms: float
    trial_ms: list[float]
    median_rss_mib: float
    trial_rss_mib: list[float]


def _write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def _write_mimir_toml(project_dir: Path) -> None:
    content = """[workspace]
include = ["**/*"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = false
threads = 0

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false
"""
    _write_text(project_dir / "mimir.toml", content)


def _count_project_stats(project_dir: Path, name: str) -> WorkloadStats:
    files = 0
    loc = 0
    total_bytes = 0
    for p in sorted(project_dir.rglob("*")):
        if not p.is_file():
            continue
        if p.suffix not in (".ts", ".tsx", ".mts", ".cts"):
            continue
        data = p.read_bytes()
        files += 1
        total_bytes += len(data)
        loc += data.count(b"\n") + (0 if data.endswith(b"\n") or len(data) == 0 else 1)
    return WorkloadStats(name=name, files=files, loc=loc, total_bytes=total_bytes)


# ---------------------------------------------------------------------------
# Generator 1: modern_50 & modern_200 (~245 LOC/file -> ~12k / ~49k LOC)
# ---------------------------------------------------------------------------


def _gen_modern_ts_project(project_dir: Path, file_count: int) -> None:
    """Generate a realistic modern TS 5.x multi-file project with 0 diagnostics."""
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
    _write_mimir_toml(project_dir)

    # File 1: ambient declarations (.d.ts)
    env_dts = """declare const __BUILD_TARGET__: "edge" | "node" | "browser";
declare const __RELEASE_EPOCH__: number;

declare namespace Telemetry {
  export interface SpanContext {
    readonly traceId: string;
    readonly spanId: string;
    readonly sampled: boolean;
  }
  export type Severity = "debug" | "info" | "warn" | "error";
}
"""
    _write_text(project_dir / "env.d.ts", env_dts)

    # File 2: shared modern type algebra, generics, classes, and helpers
    core_ts = """export type DeepReadonly<T> = {
  readonly [K in keyof T]: T[K];
};

export type DeepPartial<T> = {
  [K in keyof T]?: T[K];
};

export type Mutable<T> = { -readonly [K in keyof T]: T[K] };
export type Concrete<T> = { [K in keyof T]-?: T[K] };

export type UnionToIntersection<U> = (
  U extends unknown ? (k: U) => void : never
) extends (k: infer I) => void
  ? I
  : never;

export type UnwrapPromise<T> = T extends Promise<infer U> ? U : T;
export type FirstIfString<T> = T extends [infer S extends string, ...unknown[]] ? S : never;
export type NonDistIsString<T> = [T] extends [string] ? true : false;

export type EventChannel<Domain extends string, Verb extends string> = `${Domain}:${Verb}`;
export type GetterMap<T> = {
  [K in keyof T as `get${Capitalize<string & K>}`]: () => T[K];
};
export type KeysOfType<T, V> = {
  [K in keyof T as T[K] extends V ? K : never]: T[K];
};

export type JsonValue =
  | string
  | number
  | boolean
  | null
  | JsonValue[]
  | { [key: string]: JsonValue };

export interface Identifiable {
  readonly id: string;
  readonly tenantId: string;
  version: number;
  updatedAt: number;
}

export interface AuditMeta {
  readonly actor: string;
  readonly source: "api" | "worker" | "cli";
  readonly tags: readonly string[];
  trace?: Telemetry.SpanContext;
}

export type Outcome<T, E = string> =
  | { readonly ok: true; readonly value: T; readonly latencyMs: number }
  | { readonly ok: false; readonly error: E; readonly retryable: boolean };

export type DomainEvent =
  | { readonly kind: "created"; readonly id: string; readonly at: number; readonly actor: string }
  | { readonly kind: "updated"; readonly id: string; readonly delta: number; readonly version: number }
  | { readonly kind: "archived"; readonly id: string; readonly reason: string }
  | { readonly kind: "failed"; readonly id: string; readonly code: number; readonly detail: string };

export function ok<T>(value: T, latencyMs: number = 1): Outcome<T, never> {
  return { ok: true, value, latencyMs };
}

export function fail<E>(error: E, retryable: boolean = false): Outcome<never, E> {
  return { ok: false, error, retryable };
}

export function mapOutcome<T, U, E>(o: Outcome<T, E>, fn: (v: T) => U): Outcome<U, E> {
  if (o.ok) {
    return { ok: true, value: fn(o.value), latencyMs: o.latencyMs };
  }
  return o;
}

export function chainOutcome<T, U, E1, E2>(
  o: Outcome<T, E1>,
  fn: (v: T) => Outcome<U, E2>,
): Outcome<U, E1 | E2> {
  return o.ok ? fn(o.value) : o;
}

export function isNonEmptyString(v: unknown): v is string {
  return typeof v === "string" && v.length > 0;
}

export function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null;
}

export function assertPositive(n: number, label: string): asserts n is number {
  if (n < 0) {
    throw new Error(`negative ${label}`);
  }
}

export function formatEvent(ev: DomainEvent): string {
  switch (ev.kind) {
    case "created":
      return `create:${ev.id}@${ev.at.toFixed()}:${ev.actor}`;
    case "updated":
      return `update:${ev.id}:v${ev.version.toFixed()}(${ev.delta.toFixed()})`;
    case "archived":
      return `archive:${ev.id}:${ev.reason}`;
    case "failed":
      return `fail:${ev.id}#${ev.code.toFixed()}:${ev.detail}`;
    default: {
      const _never: never = ev;
      return _never;
    }
  }
}

export function coalesceInput(input: string): string;
export function coalesceInput(input: number): number;
export function coalesceInput(input: string | number): string | number {
  return typeof input === "string" ? input.trim() : input + 1;
}

export function pipe3<A, B, C, D>(
  value: A,
  f1: (a: A) => B,
  f2: (b: B) => C,
  f3: (c: C) => D,
): D {
  return f3(f2(f1(value)));
}

export function pickField<T, K extends keyof T>(obj: T, key: K): T[K] {
  return obj[key];
}

export function defineConfigList<const T extends readonly { key: string; weight: number }[]>(
  items: T,
): T {
  return items;
}

export abstract class BaseStore<T extends Identifiable> {
  #writes = 0;
  protected readonly entries: T[] = [];
  protected readonly namespace: string;

  constructor(namespace: string) {
    this.namespace = namespace;
  }

  public abstract score(item: T): number;

  public insert(item: T): this {
    this.entries.push(item);
    this.#writes += 1;
    return this;
  }

  public totalWrites(): number {
    return this.#writes;
  }

  public size(): number {
    return this.entries.length;
  }

  public project<U>(fn: (item: T, index: number) => U): U[] {
    return this.entries.map(fn);
  }

  public findById(id: string): T | undefined {
    for (const item of this.entries) {
      if (item.id === id) {
        return item;
      }
    }
    return undefined;
  }

  public totalScore(): number {
    let acc = 0;
    for (const item of this.entries) {
      acc += this.score(item);
    }
    return acc;
  }

  public describe(): string {
    return `${this.namespace}:${this.entries.length.toFixed()}`;
  }
}
"""
    _write_text(project_dir / "src" / "core.ts", core_ts)

    # Remaining file_count - 2 domain/service modules across 5 layered buckets
    module_count = max(1, file_count - 2)
    for i in range(1, module_count + 1):
        bucket = (i - 1) % 5
        prev_import = ""
        bridge_block = ""
        if i > 5:
            prev = i - 5
            prev_import = (
                f'import {{ DomainStore{prev:03d}, buildEntity{prev:03d}, '
                f'summarizeEntity{prev:03d}, type Entity{prev:03d} }} from "./mod_{prev:03d}";\n'
            )
            bridge_block = f"""
export function bridgeFromPrev{i:03d}(upstream: Entity{prev:03d}, extra: number): Outcome<string, string> {{
  const prevStore = new DomainStore{prev:03d}("bridge-{i:03d}");
  const cloned = buildEntity{prev:03d}(upstream.id, upstream.title, upstream.priority + extra);
  prevStore.insert(cloned);
  const score = summarizeEntity{prev:03d}(cloned, extra);
  if (score < 0) {{
    return fail("invalid_upstream_score", false);
  }}
  return ok(`${{prevStore.describe()}}=${{score.toFixed(1)}}`, 2);
}}
"""
        mod_src = f"""import {{
  BaseStore,
  ok,
  fail,
  mapOutcome,
  chainOutcome,
  isNonEmptyString,
  isRecord,
  assertPositive,
  formatEvent,
  coalesceInput,
  pipe3,
  pickField,
  defineConfigList,
  type Identifiable,
  type AuditMeta,
  type Outcome,
  type DomainEvent,
  type DeepReadonly,
  type DeepPartial,
  type Mutable,
  type Concrete,
  type UnionToIntersection,
  type UnwrapPromise,
  type FirstIfString,
  type NonDistIsString,
  type EventChannel,
  type GetterMap,
  type KeysOfType,
  type JsonValue,
}} from "../core";
{prev_import}
export type Mode{i:03d} = "sync" | "async" | "batch";
export type Channel{i:03d} = EventChannel<"svc{i:03d}", "ingest" | "flush" | "prune">;

export interface Metrics{i:03d} {{
  readonly p50Ms: number;
  readonly p99Ms: number;
  errorRate: number;
  samples?: number;
}}

export interface Entity{i:03d} extends Identifiable {{
  title: string;
  priority: number;
  mode: Mode{i:03d};
  tags: string[];
  metrics: Metrics{i:03d};
  audit?: AuditMeta;
}}

export type FrozenEntity{i:03d} = DeepReadonly<Entity{i:03d}>;
export type PatchEntity{i:03d} = DeepPartial<Pick<Entity{i:03d}, "title" | "priority" | "mode" | "metrics">>;
export type EditableMetrics{i:03d} = Concrete<Mutable<Metrics{i:03d}>>;
export type NumericKeys{i:03d} = KeysOfType<Entity{i:03d}, number>;
export type EntityGetters{i:03d} = GetterMap<Pick<Entity{i:03d}, "title" | "priority">>;
export type CombinedMeta{i:03d} = UnionToIntersection<{{ zone: string }} | {{ tier: number }}>;
export type HeadTag{i:03d} = FirstIfString<["m{i:03d}", number]>;
export type IsPureStr{i:03d} = NonDistIsString<string | number>;

export type Command{i:03d} =
  | {{ readonly op: "create"; readonly title: string; readonly priority: number }}
  | {{ readonly op: "retag"; readonly id: string; readonly tags: readonly string[] }}
  | {{ readonly op: "scale"; readonly id: string; readonly factor: number }}
  | {{ readonly op: "purge"; readonly id: string; readonly force: boolean }};

const DEFAULT_WEIGHTS_{i:03d} = defineConfigList([
  {{ key: "latency", weight: 3 }},
  {{ key: "throughput", weight: 2 }},
  {{ key: "stability", weight: 5 }},
]);

const STATIC_PROFILE_{i:03d} = {{
  channel: "svc{i:03d}:ingest",
  mode: "batch",
  limits: [16, 64, 256],
}} as const satisfies {{
  readonly channel: Channel{i:03d};
  readonly mode: Mode{i:03d};
  readonly limits: readonly [number, number, number];
}};

export function parseToken{i:03d}(raw: string): string;
export function parseToken{i:03d}(raw: number): number;
export function parseToken{i:03d}(raw: string | number): string | number {{
  return typeof raw === "string" ? coalesceInput(raw) : coalesceInput(raw);
}}

export function buildEntity{i:03d}(id: string, title: string, priority: number): Entity{i:03d} {{
  assertPositive(priority, "priority");
  const normalizedTitle = parseToken{i:03d}(title);
  const baseWeight = DEFAULT_WEIGHTS_{i:03d}[0].weight;
  return {{
    id,
    tenantId: "tenant-{bucket}",
    version: 1,
    updatedAt: __RELEASE_EPOCH__ + {i},
    title: normalizedTitle,
    priority: priority + baseWeight,
    mode: STATIC_PROFILE_{i:03d}.mode,
    tags: [STATIC_PROFILE_{i:03d}.channel, `b{bucket}`],
    metrics: {{
      p50Ms: 4 + ({i} % 7),
      p99Ms: 18 + ({i} % 13),
      errorRate: 0.001,
      samples: STATIC_PROFILE_{i:03d}.limits[1],
    }},
    audit: {{
      actor: "system-{i:03d}",
      source: __BUILD_TARGET__ === "node" ? "worker" : "api",
      tags: ["auto", "m{i:03d}"],
    }},
  }};
}}

export function summarizeEntity{i:03d}(e: Entity{i:03d}, bonus: number): number {{
  const actorLen = e.audit?.actor.length ?? 0;
  const sampleCount = e.metrics.samples ?? 0;
  const weight = pickField(e, "priority");
  const computed = pipe3(
    weight + bonus + actorLen,
    (n) => n * 2,
    (n) => n + sampleCount + e.tags.length,
    (n) => n - e.metrics.p50Ms,
  );
  return computed;
}}

export function inspectPayload{i:03d}(raw: unknown): Outcome<string, string> {{
  if (isNonEmptyString(raw)) {{
    return ok(raw.toUpperCase());
  }}
  if (typeof raw === "number") {{
    return ok(raw.toFixed(2));
  }}
  if (isRecord(raw) && "label" in raw && typeof raw.label === "string") {{
    return ok(raw.label.trim());
  }}
  return fail("unsupported_payload", false);
}}

export function describeCommand{i:03d}(cmd: Command{i:03d}): string {{
  switch (cmd.op) {{
    case "create":
      return `create:${{cmd.title}}#${{cmd.priority.toFixed()}}`;
    case "retag":
      return `retag:${{cmd.id}}:${{cmd.tags.join(",")}}`;
    case "scale":
      return `scale:${{cmd.id}}*${{cmd.factor.toFixed(1)}}`;
    case "purge":
      return cmd.force ? `purge!:${{cmd.id}}` : `purge:${{cmd.id}}`;
    default: {{
      const _done: never = cmd;
      return _done;
    }}
  }}
}}

export function makeGetters{i:03d}(e: Entity{i:03d}): EntityGetters{i:03d} {{
  return {{
    getTitle: () => e.title,
    getPriority: () => e.priority,
  }};
}}

export function toSnapshotJson{i:03d}(e: Entity{i:03d}): JsonValue {{
  return {{
    id: e.id,
    title: e.title,
    priority: e.priority,
    mode: e.mode,
    tags: e.tags,
    metrics: {{
      p50: e.metrics.p50Ms,
      p99: e.metrics.p99Ms,
      ok: e.metrics.errorRate < 0.05,
    }},
  }};
}}

export class DomainStore{i:03d} extends BaseStore<Entity{i:03d}> {{
  #seq = 0;
  public readonly channel: Channel{i:03d} = STATIC_PROFILE_{i:03d}.channel;

  constructor(namespace: string = "store-{i:03d}") {{
    super(namespace);
  }}

  public override score(item: Entity{i:03d}): number {{
    return summarizeEntity{i:03d}(item, this.#seq);
  }}

  public ingestRaw(id: string, input: unknown, priority: number): Outcome<Entity{i:03d}, string> {{
    const inspected = inspectPayload{i:03d}(input);
    return chainOutcome(inspected, (title) => {{
      this.#seq += 1;
      const entity = buildEntity{i:03d}(id, title, priority);
      this.insert(entity);
      return ok(entity, this.#seq);
    }});
  }}

  public applyPatch(id: string, patch: PatchEntity{i:03d}): Outcome<Entity{i:03d}, string> {{
    const found = this.findById(id);
    if (!found) {{
      return fail("not_found", false);
    }}
    if (patch.title !== undefined) {{
      found.title = patch.title;
    }}
    if (patch.priority !== undefined) {{
      found.priority = patch.priority;
    }}
    if (patch.mode !== undefined) {{
      found.mode = patch.mode;
    }}
    found.version += 1;
    return ok(found, 1);
  }}

  public emitEvent(ev: DomainEvent): string {{
    const text = formatEvent(ev);
    if (ev.kind === "updated") {{
      return `${{this.channel}}:${{text}}:${{ev.version.toFixed()}}`;
    }}
    return `${{this.channel}}:${{text}}`;
  }}

  public titles(): string[] {{
    return this.project((item) => item.title);
  }}
}}

export async function runWorkflow{i:03d}(
  id: string,
  raw: unknown,
  cmd: Command{i:03d},
): Promise<Outcome<{{ score: number; summary: string; snapshot: JsonValue }}, string>> {{
  const store = new DomainStore{i:03d}();
  const ingested = store.ingestRaw(id, raw, {i} % 10);
  const patched = chainOutcome(ingested, (entity) =>
    store.applyPatch(entity.id, {{ priority: entity.priority + 1, mode: "async" }}),
  );
  const meta: CombinedMeta{i:03d} = {{ zone: "eu-central", tier: {bucket} }};
  const head: HeadTag{i:03d} = "m{i:03d}";
  const pureFlag: IsPureStr{i:03d} = false;
  const cmdText = describeCommand{i:03d}(cmd);
  const evText = store.emitEvent({{ kind: "updated", id, delta: 2, version: 2 }});
  const unwrapped: UnwrapPromise<Promise<number>> = await Promise.resolve(meta.tier + (pureFlag ? 1 : 0));
  const editable: EditableMetrics{i:03d} = {{ p50Ms: 1, p99Ms: 2, errorRate: 0, samples: 10 }};
  editable.p50Ms = unwrapped + head.length;

  return mapOutcome(patched, (entity) => {{
    const getters = makeGetters{i:03d}(entity);
    const frozen: FrozenEntity{i:03d} = entity;
    const score = store.totalScore() + getters.getPriority() + editable.p50Ms;
    return {{
      score,
      summary: `${{getters.getTitle()}}|${{frozen.mode}}|${{cmdText}}|${{evText}}`,
      snapshot: toSnapshotJson{i:03d}(entity),
    }};
  }});
}}
{bridge_block}"""
        _write_text(project_dir / "src" / f"b{bucket}" / f"mod_{i:03d}.ts", mod_src)


# ---------------------------------------------------------------------------
# Generator 2: ts_project_500 (matching bench/suite/fixtures.py)
# ---------------------------------------------------------------------------


def _gen_ts_project_500(project_dir: Path, file_count: int = 500) -> None:
    """Generate strict ES2022 500-file TS project matching bench/suite/fixtures.py."""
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
    _write_mimir_toml(project_dir)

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


def generate_workload(name: str, dest: Path) -> WorkloadStats:
    if name == "modern_50":
        _gen_modern_ts_project(dest, 50)
    elif name == "modern_200":
        _gen_modern_ts_project(dest, 200)
    elif name == "ts_project_500":
        _gen_ts_project_500(dest, 500)
    else:
        raise ValueError(f"unknown workload '{name}' (expected one of {', '.join(ALL_WORKLOADS)})")
    return _count_project_stats(dest, name)


# ---------------------------------------------------------------------------
# Subprocess timing + Peak RSS measurement
# ---------------------------------------------------------------------------


def _run_once_timed(
    cmd: list[str],
    cwd: Path,
    env: dict[str, str] | None = None,
    allow_exit_codes: tuple[int, ...] = (0,),
) -> tuple[float, float]:
    """Run cmd in cwd, assert exit code in allow_exit_codes, return (wall_ms, peak_rss_mib)."""
    sys_name = platform.system()
    run_env = env if env is not None else os.environ
    if hasattr(os, "posix_spawnp") and hasattr(os, "wait4"):
        with tempfile.NamedTemporaryFile(prefix="mimir-gate-out-", delete=True) as out_f:
            fd = out_f.fileno()
            prev_cwd = os.getcwd()
            os.chdir(cwd)
            try:
                t0 = time.perf_counter_ns()
                pid = os.posix_spawnp(
                    cmd[0],
                    cmd,
                    run_env,
                    file_actions=[
                        (os.POSIX_SPAWN_DUP2, fd, 1),
                        (os.POSIX_SPAWN_DUP2, fd, 2),
                    ],
                )
                _, status, ru = os.wait4(pid, 0)
                t1 = time.perf_counter_ns()
            finally:
                os.chdir(prev_cwd)

            rc = os.waitstatus_to_exitcode(status)
            if rc not in allow_exit_codes:
                out_f.seek(0)
                snippet = out_f.read(2048).decode("utf-8", errors="replace")
                raise RuntimeError(
                    f"command failed (rc={rc}): {' '.join(cmd)}\n{snippet}"
                )
            wall_ms = (t1 - t0) / 1_000_000.0
            rss_mib = (ru.ru_maxrss / 1_048_576.0) if sys_name == "Darwin" else (ru.ru_maxrss / 1024.0)
            return wall_ms, rss_mib

    # Fallback via /usr/bin/time -v
    time_bin = Path("/usr/bin/time")
    if time_bin.is_file() and sys_name == "Linux":
        t0 = time.perf_counter_ns()
        proc = subprocess.run(
            [str(time_bin), "-v", *cmd],
            cwd=cwd,
            env=run_env,
            capture_output=True,
            text=True,
        )
        t1 = time.perf_counter_ns()
        if proc.returncode not in allow_exit_codes:
            raise RuntimeError(
                f"command failed (rc={proc.returncode}): {' '.join(cmd)}\n{proc.stdout}\n{proc.stderr}"
            )
        m = re.search(r"Maximum resident set size.*?:\s*(\d+)", proc.stderr)
        rss_mib = (int(m.group(1)) / 1024.0) if m else 0.0
        return (t1 - t0) / 1_000_000.0, rss_mib

    t0 = time.perf_counter_ns()
    proc = subprocess.run(cmd, cwd=cwd, env=run_env, capture_output=True, text=True)
    t1 = time.perf_counter_ns()
    if proc.returncode not in allow_exit_codes:
        raise RuntimeError(
            f"command failed (rc={proc.returncode}): {' '.join(cmd)}\n{proc.stdout}\n{proc.stderr}"
        )
    return (t1 - t0) / 1_000_000.0, 0.0


def benchmark_command(
    cmd: list[str],
    cwd: Path,
    warmup: int,
    runs: int,
    env: dict[str, str] | None = None,
    allow_exit_codes: tuple[int, ...] = (0,),
) -> RunMeasurement:
    for _ in range(max(0, warmup)):
        _run_once_timed(cmd, cwd, env=env, allow_exit_codes=allow_exit_codes)

    trial_ms: list[float] = []
    trial_rss: list[float] = []
    for _ in range(runs):
        ms, rss = _run_once_timed(cmd, cwd, env=env, allow_exit_codes=allow_exit_codes)
        trial_ms.append(round(ms, 3))
        trial_rss.append(round(rss, 2))

    return RunMeasurement(
        median_ms=round(statistics.median(trial_ms), 3),
        min_ms=round(min(trial_ms), 3),
        max_ms=round(max(trial_ms), 3),
        trial_ms=trial_ms,
        median_rss_mib=round(statistics.median(trial_rss), 2),
        trial_rss_mib=trial_rss,
    )


def resolve_mimir(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg)
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: mimir binary not found or not executable: {p}")
        return p
    for c in (Path.cwd() / "bin" / "mimir", DEFAULT_MIMIR_BIN):
        if c.is_file() and os.access(c, os.X_OK):
            return c.resolve()
    which = shutil.which("mimir")
    if which:
        return Path(which).resolve()
    raise SystemExit(f"error: mimir binary not found (tried {DEFAULT_MIMIR_BIN})")


def resolve_tsgo(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg).expanduser().resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: tsgo binary not found or not executable: {p}")
        return p
    if DEFAULT_TSGO_CACHE.is_file() and os.access(DEFAULT_TSGO_CACHE, os.X_OK):
        return DEFAULT_TSGO_CACHE
    which = shutil.which("tsgo")
    if which:
        return Path(which).resolve()
    raise SystemExit(f"error: tsgo binary not found (checked {DEFAULT_TSGO_CACHE} and PATH)")


def resolve_tsrs(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg).expanduser().resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: tsrs binary not found or not executable: {p}")
        return p
    if DEFAULT_TSRS_CACHE.is_file() and os.access(DEFAULT_TSRS_CACHE, os.X_OK):
        return DEFAULT_TSRS_CACHE
    which = shutil.which("tsrs")
    if which:
        return Path(which).resolve()
    raise SystemExit(f"error: tsrs binary not found (checked {DEFAULT_TSRS_CACHE} and PATH)")


def resolve_oxlint(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg).expanduser().resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: oxlint binary not found or not executable: {p}")
        return p
    which = shutil.which("oxlint")
    if which:
        return Path(which).resolve()
    for c in DEFAULT_OXLINT_PATHS:
        if c.is_file() and os.access(c, os.X_OK):
            return c.resolve()
    raise SystemExit("error: oxlint binary not found (checked PATH and ~/.bun/bin/oxlint)")


def detect_host_meta() -> dict[str, Any]:
    cpu_model = platform.processor() or ""
    cpuinfo = Path("/proc/cpuinfo")
    if cpuinfo.is_file():
        for line in cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.lower().startswith("model name"):
                cpu_model = line.split(":", 1)[1].strip()
                break
    git_sha = ""
    try:
        gp = subprocess.run(
            ["git", "rev-parse", "--short=12", "HEAD"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=3,
        )
        if gp.returncode == 0:
            git_sha = gp.stdout.strip()
    except Exception:
        pass
    return {
        "os": platform.system().lower(),
        "arch": platform.machine(),
        "cpu_model": cpu_model,
        "logical_cores": os.cpu_count() or 1,
        "git_sha": git_sha,
    }


def measurement_to_dict(m: RunMeasurement) -> dict[str, Any]:
    return {
        "median_ms": m.median_ms,
        "min_ms": m.min_ms,
        "max_ms": m.max_ms,
        "median_rss_mib": m.median_rss_mib,
        "trial_ms": m.trial_ms,
        "trial_rss_mib": m.trial_rss_mib,
    }


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Modern TypeScript performance speed-gate for `mimir check`."
    )
    p.add_argument("--mimir", default=None, help="Path to mimir binary (default: ./bin/mimir)")
    p.add_argument(
        "--baseline",
        default=str(DEFAULT_BASELINE_PATH),
        help="Path to baseline JSON file",
    )
    p.add_argument(
        "--workloads",
        default=",".join(ALL_WORKLOADS),
        help=f"Comma-separated workloads (default: {','.join(ALL_WORKLOADS)})",
    )
    p.add_argument("--warmup", type=int, default=1, help="Warmup runs per measurement (default: 1)")
    p.add_argument("--runs", type=int, default=5, help="Measured warm runs (default: 5)")
    p.add_argument(
        "--compare-tsgo",
        action="store_true",
        help="Also benchmark tsgo on each workload for speedup comparison",
    )
    p.add_argument("--tsgo", default=None, help="Explicit path to tsgo binary")
    p.add_argument(
        "--compare-tsrs",
        action="store_true",
        help="Also benchmark tsrs (default Go-compatible and --fast modes) on each workload",
    )
    p.add_argument("--tsrs", default=None, help="Explicit path to tsrs binary")
    p.add_argument(
        "--compare-oxlint",
        action="store_true",
        help="Also benchmark type-aware linting/checking: mimir lint/verify vs oxlint --type-aware [--type-check] backed by tsrs --lint",
    )
    p.add_argument("--oxlint", default=None, help="Explicit path to oxlint binary")
    p.add_argument(
        "--compare-all",
        action="store_true",
        help="Enable --compare-tsgo, --compare-tsrs, and --compare-oxlint",
    )
    p.add_argument(
        "--gate",
        action="store_true",
        help="Compare against baseline JSON and exit non-zero on wall (>5%% / 1.5ms floor) or RSS (>8%%) regression",
    )
    p.add_argument(
        "--update-baseline",
        action="store_true",
        help="Write measured results to the baseline JSON file",
    )
    p.add_argument("--json", action="store_true", help="Output JSON report to stdout")
    return p


def evaluate_gate(
    current: dict[str, Any],
    baseline: dict[str, Any],
    workloads: list[str],
) -> tuple[bool, list[dict[str, Any]]]:
    checks: list[dict[str, Any]] = []
    all_ok = True
    base_wl = baseline.get("workloads", {})

    for wl in workloads:
        if wl not in base_wl:
            all_ok = False
            checks.append(
                {"workload": wl, "mode": "-", "status": "FAIL", "reason": "missing from baseline"}
            )
            continue

        for mode in ("mimir_auto", "mimir_t1"):
            cur_m = current["workloads"][wl][mode]
            base_m = base_wl[wl].get(mode)
            if not base_m:
                all_ok = False
                checks.append(
                    {"workload": wl, "mode": mode, "status": "FAIL", "reason": "mode missing in baseline"}
                )
                continue

            base_ms = float(base_m["median_ms"])
            cur_ms = float(cur_m["median_ms"])
            max_allowed_ms = max(base_ms * (1.0 + WALL_REGRESSION_PCT / 100.0), base_ms + WALL_FLOOR_MS)
            wall_delta_pct = ((cur_ms - base_ms) / base_ms * 100.0) if base_ms > 0 else 0.0
            wall_ok = cur_ms <= max_allowed_ms

            base_rss = float(base_m["median_rss_mib"])
            cur_rss = float(cur_m["median_rss_mib"])
            max_allowed_rss = base_rss * (1.0 + RSS_REGRESSION_PCT / 100.0)
            rss_delta_pct = ((cur_rss - base_rss) / base_rss * 100.0) if base_rss > 0 else 0.0
            rss_ok = (base_rss <= 0) or (cur_rss <= max_allowed_rss)

            ok = wall_ok and rss_ok
            if not ok:
                all_ok = False
            reasons: list[str] = []
            if not wall_ok:
                reasons.append(
                    f"wall {cur_ms:.2f}ms > limit {max_allowed_ms:.2f}ms ({wall_delta_pct:+.1f}%)"
                )
            if not rss_ok:
                reasons.append(
                    f"rss {cur_rss:.1f}MiB > limit {max_allowed_rss:.1f}MiB ({rss_delta_pct:+.1f}%)"
                )
            checks.append(
                {
                    "workload": wl,
                    "mode": mode,
                    "status": "PASS" if ok else "FAIL",
                    "cur_ms": cur_ms,
                    "base_ms": base_ms,
                    "wall_delta_pct": round(wall_delta_pct, 2),
                    "cur_rss_mib": cur_rss,
                    "base_rss_mib": base_rss,
                    "rss_delta_pct": round(rss_delta_pct, 2),
                    "reason": "; ".join(reasons) if reasons else "within budget",
                }
            )
    return all_ok, checks


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    compare_tsgo = args.compare_tsgo or args.compare_all
    compare_tsrs = args.compare_tsrs or args.compare_all
    compare_oxlint = args.compare_oxlint or args.compare_all

    mimir_bin = resolve_mimir(args.mimir)
    tsgo_bin = resolve_tsgo(args.tsgo) if compare_tsgo else None
    tsrs_bin = resolve_tsrs(args.tsrs) if (compare_tsrs or compare_oxlint) else None
    oxlint_bin = resolve_oxlint(args.oxlint) if compare_oxlint else None
    baseline_path = Path(args.baseline)

    workloads = [w.strip() for w in args.workloads.split(",") if w.strip()]
    for w in workloads:
        if w not in ALL_WORKLOADS:
            raise SystemExit(f"error: unknown workload '{w}' (choose from {', '.join(ALL_WORKLOADS)})")

    report: dict[str, Any] = {
        "schema_version": "1.0",
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "host": detect_host_meta(),
        "config": {
            "warmup": args.warmup,
            "runs": args.runs,
            "wall_regression_pct": WALL_REGRESSION_PCT,
            "wall_floor_ms": WALL_FLOOR_MS,
            "rss_regression_pct": RSS_REGRESSION_PCT,
        },
        "workloads": {},
    }

    with tempfile.TemporaryDirectory(prefix="mimir-modern-ts-gate-") as tmp_root:
        root = Path(tmp_root)
        oxlint_env: dict[str, str] | None = None
        if oxlint_bin is not None and tsrs_bin is not None:
            shim_path = root / "tsgolint"
            shim_path.write_text(
                f"#!/usr/bin/env sh\nexec \"{tsrs_bin}\" --lint \"$@\"\n",
                encoding="utf-8",
            )
            shim_path.chmod(0o755)
            oxlint_env = dict(os.environ)
            oxlint_env["OXLINT_TSGOLINT_PATH"] = str(shim_path)
            oxlint_env["PATH"] = f"{root}:{oxlint_env.get('PATH', '')}"

        for wl in workloads:
            proj_dir = root / wl
            stats = generate_workload(wl, proj_dir)

            m_auto = benchmark_command([str(mimir_bin), "check"], proj_dir, args.warmup, args.runs)
            m_t1 = benchmark_command(
                [str(mimir_bin), "check", "--threads", "1"], proj_dir, args.warmup, args.runs
            )
            entry: dict[str, Any] = {
                "files": stats.files,
                "loc": stats.loc,
                "bytes": stats.total_bytes,
                "mimir_auto": measurement_to_dict(m_auto),
                "mimir_t1": measurement_to_dict(m_t1),
            }
            if tsgo_bin is not None:
                m_tsgo = benchmark_command(
                    [str(tsgo_bin), "--project", str(proj_dir / "tsconfig.json"), "--noEmit"],
                    proj_dir,
                    args.warmup,
                    args.runs,
                )
                entry["tsgo"] = measurement_to_dict(m_tsgo)
                entry["speedup_vs_tsgo_auto"] = (
                    round(m_tsgo.median_ms / m_auto.median_ms, 2) if m_auto.median_ms > 0 else None
                )
            if compare_tsrs and tsrs_bin is not None:
                m_tsrs = benchmark_command(
                    [str(tsrs_bin), "--project", str(proj_dir / "tsconfig.json"), "--noEmit"],
                    proj_dir,
                    args.warmup,
                    args.runs,
                )
                m_tsrs_fast = benchmark_command(
                    [str(tsrs_bin), "--fast", "--project", str(proj_dir / "tsconfig.json"), "--noEmit"],
                    proj_dir,
                    args.warmup,
                    args.runs,
                )
                m_tsrs_fast_t1 = benchmark_command(
                    [
                        str(tsrs_bin),
                        "--fast",
                        "--singleThreaded",
                        "--project",
                        str(proj_dir / "tsconfig.json"),
                        "--noEmit",
                    ],
                    proj_dir,
                    args.warmup,
                    args.runs,
                )
                entry["tsrs"] = measurement_to_dict(m_tsrs)
                entry["tsrs_fast"] = measurement_to_dict(m_tsrs_fast)
                entry["tsrs_fast_t1"] = measurement_to_dict(m_tsrs_fast_t1)
                entry["speedup_vs_tsrs_auto"] = (
                    round(m_tsrs.median_ms / m_auto.median_ms, 2) if m_auto.median_ms > 0 else None
                )
                entry["speedup_vs_tsrs_fast_auto"] = (
                    round(m_tsrs_fast.median_ms / m_auto.median_ms, 2) if m_auto.median_ms > 0 else None
                )
            if oxlint_bin is not None and oxlint_env is not None:
                tmpl_path = REPO_ROOT / "templates" / "mimir.toml"
                lint_toml_txt = tmpl_path.read_text(encoding="utf-8")
                lint_toml_txt = re.sub(r'include\s*=\s*\[[^\]]*\]', 'include = ["**/*.ts"]', lint_toml_txt, count=1)
                lint_toml_txt = re.sub(r'respect_gitignore\s*=\s*\w+', 'respect_gitignore = false', lint_toml_txt, count=1)
                lint_toml_txt = re.sub(r'svelte\s*=\s*\w+', 'svelte = false', lint_toml_txt, count=1)
                lint_toml_txt = re.sub(r'astro\s*=\s*\w+', 'astro = false', lint_toml_txt, count=1)
                fmt_dir = proj_dir / ".mimir" / "fmt"
                fmt_dir.mkdir(parents=True, exist_ok=True)
                for fn in ("css-order.toml", "import-order.toml"):
                    src_f = REPO_ROOT / "templates" / "fmt" / fn
                    if src_f.is_file():
                        shutil.copyfile(src_f, fmt_dir / fn)
                lint_toml = proj_dir / "mimir.lint.toml"
                lint_toml.write_text(lint_toml_txt, encoding="utf-8")

                m_lint = benchmark_command(
                    [str(mimir_bin), "lint", "--config", str(lint_toml)],
                    proj_dir,
                    args.warmup,
                    args.runs,
                    allow_exit_codes=(0, 1),
                )
                m_verify = benchmark_command(
                    [str(mimir_bin), "verify", "--config", str(lint_toml)],
                    proj_dir,
                    args.warmup,
                    args.runs,
                    allow_exit_codes=(0, 1),
                )
                m_oxlint_ta = benchmark_command(
                    [str(oxlint_bin), "--type-aware", "."],
                    proj_dir,
                    args.warmup,
                    args.runs,
                    env=oxlint_env,
                    allow_exit_codes=(0, 1),
                )
                m_oxlint_tc = benchmark_command(
                    [str(oxlint_bin), "--type-aware", "--type-check", "."],
                    proj_dir,
                    args.warmup,
                    args.runs,
                    env=oxlint_env,
                    allow_exit_codes=(0, 1),
                )
                entry["mimir_lint"] = measurement_to_dict(m_lint)
                entry["mimir_verify"] = measurement_to_dict(m_verify)
                entry["oxlint_type_aware_tsrs"] = measurement_to_dict(m_oxlint_ta)
                entry["oxlint_type_check_tsrs"] = measurement_to_dict(m_oxlint_tc)
            report["workloads"][wl] = entry

    if args.update_baseline:
        baseline_path.parent.mkdir(parents=True, exist_ok=True)
        baseline_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    gate_ok = True
    gate_checks: list[dict[str, Any]] = []
    if args.gate:
        if not baseline_path.is_file():
            raise SystemExit(
                f"error: baseline file not found: {baseline_path} (run with --update-baseline first)"
            )
        baseline_data = json.loads(baseline_path.read_text(encoding="utf-8"))
        gate_ok, gate_checks = evaluate_gate(report, baseline_data, workloads)
        report["gate"] = {"passed": gate_ok, "checks": gate_checks}

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        hdr = f"modern_ts_gate | runs={args.runs} warmup={args.warmup} | host={report['host']['arch']} ({report['host']['logical_cores']}c)"
        print(hdr)
        for wl in workloads:
            w = report["workloads"][wl]
            ma = w["mimir_auto"]
            m1 = w["mimir_t1"]
            line = (
                f"  {wl:<15} {w['files']:>3} files {w['loc']:>6} LOC | "
                f"auto: {ma['median_ms']:>6.2f}ms ({ma['median_rss_mib']:>5.1f} MiB) | "
                f"t1: {m1['median_ms']:>6.2f}ms ({m1['median_rss_mib']:>5.1f} MiB)"
            )
            if "tsgo" in w:
                ts = w["tsgo"]
                sp = w["speedup_vs_tsgo_auto"]
                line += f" | tsgo: {ts['median_ms']:>6.2f}ms ({ts['median_rss_mib']:>5.1f} MiB) [{sp:.2f}x]"
            if "tsrs" in w:
                tr = w["tsrs"]
                tf = w["tsrs_fast"]
                tf1 = w["tsrs_fast_t1"]
                sr = w["speedup_vs_tsrs_auto"]
                sf = w["speedup_vs_tsrs_fast_auto"]
                line += (
                    f"\n{'':18}tsrs: {tr['median_ms']:>6.2f}ms ({tr['median_rss_mib']:>5.1f} MiB) [{sr:.2f}x] | "
                    f"tsrs --fast: {tf['median_ms']:>6.2f}ms ({tf['median_rss_mib']:>5.1f} MiB) [{sf:.2f}x] | "
                    f"tsrs --fast -t1: {tf1['median_ms']:>6.2f}ms ({tf1['median_rss_mib']:>5.1f} MiB)"
                )
            if "oxlint_type_aware_tsrs" in w:
                ml = w["mimir_lint"]
                mv = w["mimir_verify"]
                oa = w["oxlint_type_aware_tsrs"]
                oc = w["oxlint_type_check_tsrs"]
                line += (
                    f"\n{'':18}mimir lint: {ml['median_ms']:>6.2f}ms ({ml['median_rss_mib']:>5.1f} MiB) | "
                    f"oxlint+tsrs (--type-aware): {oa['median_ms']:>6.2f}ms ({oa['median_rss_mib']:>5.1f} MiB)"
                    f"\n{'':18}mimir verify: {mv['median_ms']:>6.2f}ms ({mv['median_rss_mib']:>5.1f} MiB) | "
                    f"oxlint+tsrs (--type-check): {oc['median_ms']:>6.2f}ms ({oc['median_rss_mib']:>5.1f} MiB)"
                )
            print(line)

        if args.update_baseline:
            print(f"baseline written -> {baseline_path}")

        if args.gate:
            status_word = "PASS" if gate_ok else "FAIL"
            print(
                f"speed-gate: {status_word} (budget: wall <= +{WALL_REGRESSION_PCT:.0f}% / +{WALL_FLOOR_MS:.1f}ms floor, rss <= +{RSS_REGRESSION_PCT:.0f}%)"
            )
            for c in gate_checks:
                if "wall_delta_pct" in c:
                    print(
                        f"  [{c['status']}] {c['workload']}:{c['mode']} "
                        f"wall={c['cur_ms']:.2f}ms vs {c['base_ms']:.2f}ms ({c['wall_delta_pct']:+.1f}%) "
                        f"rss={c['cur_rss_mib']:.1f}MiB vs {c['base_rss_mib']:.1f}MiB ({c['rss_delta_pct']:+.1f}%) "
                        f"-- {c['reason']}"
                    )
                else:
                    print(f"  [{c['status']}] {c['workload']}:{c['mode']} -- {c['reason']}")

    return 0 if gate_ok else 1


if __name__ == "__main__":
    sys.exit(main())
