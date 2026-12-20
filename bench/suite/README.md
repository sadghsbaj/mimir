# Mimir Unified Benchmark Suite (`bench/suite/`)

Cross-machine, interleaved A/B benchmark platform covering all 14 Mimir suites. Python 3 stdlib only; persistent caches live in `~/.cache/mimir-bench/`.

## Quick Start

```bash
# 1. Verify toolchains, references, cache, and peer SSH
make bench-doctor

# 2. List all 14 suites and 58 cases
python3 bench/suite/runner.py list -v

# 3. Run selected suite(s) locally
make bench-suite SUITE=core,json HOSTS=local

# 4. Run full suite across local + configured SSH peer in parallel
make bench-all

# 5. Update and diff per-host baselines (flags >5% speed drop or >10% RSS rise)
python3 bench/suite/runner.py run --suite core --hosts local --update-baseline
make bench-diff
```

## Bidirectional Host Configuration

Write `~/.config/mimir/bench-hosts.json` on each machine:

```bash
python3 bench/suite/runner.py init-host \
  --self-id pi5-arm64 \
  --peer-id ryzen5-7600-x86_64 \
  --peer-ssh fedora \
  --peer-repo /home/colin/Main/01_programming/01_projects/01_current_projects/mimir
```

Override ad-hoc via `MIMIR_BENCH_PEER="ssh_alias:/remote/repo[:peer_id]"`.
If the peer is unreachable (`ConnectTimeout=2`), the runner logs offline status and completes locally.
When the local working tree is dirty or HEAD differs from peer HEAD (or `--sync` is passed), tracked sources (`packages/`, `bench/suite/`, `Makefile`, `scripts/`) are tar-streamed to `~/.cache/mimir-bench/work` on the peer without mutating the peer's git working tree.

## Architecture & Contracts

| File | Role |
| --- | --- |
| `suites.py` | Declarative registry of all 14 suites, exact case names, competitors, trial counts, and fairness notes |
| `fixtures.py` | Deterministic corpus generator writing into `~/.cache/mimir-bench/fixtures/<sha256_prefix>/` with SHA-256 `manifest.json` |
| `schema.py` | `DriverSample`, `TrialSummary`, `ComparisonRow`, `CombinedReport`, SSH JSON framing, and baseline diff gate |
| `runner.py` | Lazy driver auto-builder, `os.wait4` cold-CLI & Peak RSS timer, interleaved A/B executor, parallel SSH orchestrator |
| `test_runner.py` | Unit + determinism + syntax validation tests (`python3 -m unittest bench/suite/test_runner.py`) |

### Driver CLI & JSON Line Contract

Every driver subprocess emits ONE JSON object line to stdout:

```json
{"tool":"mimir","competitor":"mimir","suite":"core","case":"e2e_compiler_ts_500k","bytes":525398,"rounds":20,"median_ms":8.191,"min_ms":8.050,"max_ms":8.420,"mb_s":64.15,"peak_rss_mib":14.20,"arena_mib":6.87,"diags":0,"sink":375260}
```

Invocations:
- Mimir: `~/.cache/mimir-bench/bin/mimir-bench-driver <suite> <case> <fixture_path> <rounds> [extra_arg]`
- Rust: `~/.cache/mimir-bench/cargo-target/release/rust-competitor-driver <suite> <case> <fixture_path> <rounds> [competitor_or_workers]`
- Astro-RS: `~/.cache/mimir-bench/astro-rs-target/release/astro-rs-driver <case> <fixture_path> <rounds>`
- `tsgo`: `~/.cache/mimir-bench/bin/tsgo --project <tsconfig_path> --noEmit` (cold-CLI via `os.wait4`)
- Node: `node bench/suite/competitors/node/run.mjs <suite> <case> <fixture_path> <rounds> [node_modules_dir]`

## Suites (14)

| Suite | Competitor(s) | Mode | Cases |
| --- | --- | --- | ---: |
| `core` | `oxc` | in-process | 17 |
| `check` | `tsgo` | cold-CLI (`os.wait4`) | 2 |
| `svelte` | `svelte` | in-process (Node) | 2 |
| `svelte-check` | `svelte-check` | cold-CLI (`os.wait4`) | 1 |
| `astro` | `astro-compiler-rs` | in-process | 2 |
| `astro-check` | `astro-check` | cold-CLI (`os.wait4`) | 1 |
| `css` | `cssparser`, `lightningcss` | in-process | 6 |
| `html` | `html5ever` | in-process | 3 |
| `json` | `serde_json`, `simd_json`, `jsonc_parser` | in-process | 4 |
| `yaml` | `saphyr`, `libyaml` | in-process | 3 |
| `xml` | `roxmltree` | in-process | 4 |
| `md` | `pulldown_cmark` | in-process | 4 |
| `toml` | `toml` | in-process | 2 |
| `fmt` | `biome`, `lightningcss`, `serde_json`, `toml` | in-process | 7 |

## Outputs & Gates

- Results: `bench/results/latest.json` and `bench/results/latest.md` (gitignored) + timestamped copies.
- Baselines: `bench/baselines/<host_id>.json` (versioned per host).
- Regression gate: `⚠️ REGRESSION` on speed drop `> 5%` or Peak RSS rise `> 10%`; `✅ IMPROVED` on speed gain `> 5%`. Exit code `2` with `--fail-on-regression`.
