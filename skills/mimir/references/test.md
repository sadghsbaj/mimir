# Mimir Testing Platform Reference (`mimir test`)

Unified, AI-agent-first testing engine: unit test execution (Vitest / `node --test` / custom), git + `mimir map` `--changed` blast-radius scoping, informative dual-path `--coverage` with uncovered-export joins, native Chrome-CDP E2E (`mimir test e2e`), AST mutation testing (`mimir test mutate`), and property/fuzz testing (`mimir test fuzz`).

## 1. Core Contracts

- **Default scope = all tests:** `mimir test` runs the full unit test suite unless explicit `[paths...]` or `--changed` is provided.
- **Informative-only coverage (zero threshold failures):** `--coverage` ALWAYS reports metrics + uncovered lines/functions/exports and NEVER fails a passing test run due to coverage percentage (Vitest coverage thresholds are explicitly forced to `0` / stripped).
- **Zero-shell PGID isolation:** Every test subprocess runs in its own process group (`PGID == child PID`) with file-redirected stdio (zero pipe-buffer deadlocks) and `SIGTERM` -> grace -> `SIGKILL` teardown of `-PGID` on timeout (zero orphan/zombie grandchildren).
- **Config optionality:** Uses `mimir.toml` (`[test]`, `[test.mutate]`, `[test.fuzz]`, `[test.e2e]`) when present (strictly validated; invalid `mimir.toml` exits `1`); falls back to canonical zero-allocation defaults if absent and `--config` was not passed.
- **Target path fidelity:** Positional paths passed to Vitest are normalized relative paths (NEVER regex-escaped; SvelteKit `[slug]`, `(group)`, `$` routes work verbatim).

## 2. Subcommands & Flags

### Unit Tests: `mimir test [paths...] [flags]`
| Flag | Values / Default | Meaning |
|---|---|---|
| `[paths...]` | files / dirs | Optional test targets (cannot combine with `--changed`; use `--` before `-`-prefixed paths). |
| `--changed` | bool | Collect git-changed files (`escalate_on_test_configs = true`, `skip_workspace_include = true`) + `mimir map` reverse-dependent blast radius, filtered by `[test].test_patterns` (or `[map].test_patterns`). Escalates to full suite on config/manifest/lockfile/`.env*`/setup-file edits, deletions/renames, or unavailable map cache (`escalated=true`). Exits `0` with `test: pass (0 affected test files)` when 0 tests are affected. |
| `--base <ref>` | git ref | Include committed changes in `<ref>...HEAD` (requires `--changed`; must not start with `-`). |
| `--coverage` | bool | Emit informative coverage report immediately after test summary (never alters exit code). |
| `--coverage-provider <p>` | `auto\|v8\|istanbul\|mimir-v8` | Coverage engine override (`auto`: `@vitest/coverage-v8` -> `@vitest/coverage-istanbul` -> zero-dep `mimir-v8`). |
| `--filter`, `-t <pat>` | string | Forward test name filter (`-t` for Vitest, `--test-name-pattern` for `node --test`). |
| `--bail` | bool | Stop on first failure (`--bail=1` for Vitest). |
| `--timeout-ms <N>` | `1..3600000` (def `30000`) | Hard wall-clock timeout per test run. |
| `--runner <r>` | `auto\|vitest\|node\|custom` | Runner selection (`auto` walks upward for `node_modules/.bin/vitest`, then `pnpm exec`/`yarn`/`npm exec --no`/`bunx --no-install`). |
| `--config <path>` | file path | Explicit `mimir.toml` path. |
| `--json` | bool | Emit strict RFC 8259 minified JSONL on `stdout`. |
| `-h`, `--help` | bool | Print usage and exit `0`. |

### Dual-Path `--coverage` Contract
1. **Path A (`vitest-v8` / `vitest-istanbul`):** Used automatically when `@vitest/coverage-v8` or `@vitest/coverage-istanbul` is installed in `node_modules`. Runs Vitest with `--coverage.enabled=true --coverage.reporter=json --coverage.thresholds.*=0` and parses `coverage-final.json`.
2. **Path B (`mimir-v8`, zero-dep):** Used automatically when neither Vitest coverage plugin is installed (or explicitly via `--coverage-provider mimir-v8`). Generates ephemeral `<cache>/test/run-*/vitest.cov.mjs` + `setup-cov.mjs` capturing V8 `Profiler.takePreciseCoverage` + `Debugger.getScriptSource` post-transform source maps, then remaps UTF-16 offsets back to original TS/Svelte/Astro lines natively in Odin.
3. **Read-only Map Export Join:** Both paths open `<cache_dir>/index.v1.sqlite` strictly read-only (silently degrading if absent/stale) to attach `uncovered_export` entries (`qualname@L<line>`) for 0-hit exported value symbols and class methods.
4. **Output sorting:** Files sorted lowest `line_pct` first; files at 100% across lines, branches, and functions are folded into `(+N files at 100%)` in compact mode.

### Other Subcommands
| Subcommand | Contract |
|---|---|
| `mimir test e2e [files\|dirs...] [flags]` | Native Chrome-CDP declarative E2E runner. See [browser.md](./browser.md) for all flags, 27 step kinds, 18 assertions, and locator grammar. |
| `mimir test mutate [paths...] [flags]` | AST mutation testing engine (`[test.mutate]`: `include`, `exclude`, `mutators`, `budget`, `timeout_ms`, `timeout_factor`, `workers`, `type_check`, `cache`, `dry_run_timeout_ms`). Mutator groups: `all`, `arithmetic`, `comparison`, `logical`, `boolean`, `unary`, `update`, `conditional`, `nullish`, `block`, `return`, `array`, `string`, `method`. |
| `mimir test fuzz [paths...] [flags]` | Property & fuzz testing engine (`[test.fuzz]`: `patterns` default `["**/*.fuzz.*", "**/*.prop.*"]`, `default_time_ms` 5000, `default_runs` 5000, `timeout_ms` 250, `allow_throws` `"custom"|"none"|"error"|"all"|CSV`, `loader` `auto|native|tsx|esbuild`, `stub_assets`). |

## 3. Output Formats

### Compact (`stdout`)
```text
scope: changed changed=1 impacted=2
FAIL src/math.test.ts:14:5 math > adds numbers
  msg: expected 3 to be 4
  expected: 4 | got: 3
  at src/math.test.ts:14:5
test: fail passed=1 failed=1 skipped=0 total=2 suites=0/1 duration=184ms
coverage (mimir-v8): lines=18/20 (90.0%) branches=4/6 (66.7%) funcs=3/4 (75.0%) files=2
src/math.ts  L:80.0% (8/10)  B:50.0% (2/4)  F:66.7% (2/3)
  uncovered: L22-23
  uncovered_fn: divide@L21
  uncovered_export: divide@L21
(+1 file at 100%)
```

### JSONL (`--json` on `stdout`)
- Unit test record types: `test_failure`, `test_diagnostic`, `test_summary` (includes `status`, `runner`, `exit_code`, `timed_out`, `duration_ms`, `passed`, `failed`, `skipped`, `total`, `suites_*`, `report_valid`, optional `scope`).
- Coverage record types (appended when `--coverage`): `coverage_file` (lowest `line_pct` first: `file`, `lines`, `branches`, `functions`, `uncovered_lines`, `uncovered_functions`, `uncovered_exports`), `coverage_summary` (`provider`, `files_total`, `files_at_100`, `map_joined`, `lines`, `branches`, `functions`).

## 4. Exit Codes & Diagnostic Codes

### Exit Codes
| Code | Meaning |
|---|---|
| `0` | All tests passed (or `--changed` found 0 affected test files). Coverage never causes non-zero exit. |
| `1` | Test failure, timeout, runner execution/report error, or invalid `mimir.toml`. |
| `2` | CLI usage/flag error, missing explicit `--config`, missing target path, or runner not found (`X9401`). |
| `3` | Filesystem/sandbox I/O error or OOM. |

### Diagnostic Code Table (`X9400..X9499` & `X19100..X19199`)
| Code | Domain | Meaning |
|---|---|---|
| `X9401` | `test_core` | Test runner not found (`vitest` / `node` / empty `runner_cmd`). |
| `X9402` | `test_core` | Test runner spawn/execution failure or missing JSON report. |
| `X9403` | `test_core` | Test run exceeded wall-clock `--timeout-ms` (entire PGID terminated). |
| `X9404` | `test_core` | Runner JSON report malformed or missing expected fields. |
| `X9405` | `test_coverage` | Informative coverage collection/parse warning (non-fatal). |
| `X9450..X9479` | `browser` / `e2e` | Native Chrome-CDP launch, locator, actionability, DSL, expect, console, network errors (see [browser.md](./browser.md)). |
| `X19100..X19149` | `test_mutate` | Mutation engine diagnostics (baseline failure, dry-run timeout, mutator config/type-check errors, surviving mutants). |
| `X19150..X19199` | `test_fuzz` | Fuzz/property engine diagnostics (target load error, shrinking failure, input timeout, disallowed exception, crash reproduction). |

## 5. Minimal Recipes & Config Example

```bash
mimir test                              # Run full unit suite
mimir test --changed --base main        # Run only tests impacted by main...HEAD + working tree
mimir test --coverage --json            # Run tests + informative coverage + uncovered exports (JSONL)
mimir test src/auth.test.ts -t "login"  # Targeted file + test name filter
mimir test --runner node tests/a.test.mjs
```

```toml
[test]
runner = "auto"                         # auto|vitest|node|custom
test_patterns = ["**/*.test.*", "**/*.spec.*", "**/__tests__/**"]
timeout_ms = 30000
coverage_provider = "auto"              # auto|v8|istanbul|mimir-v8
setup_files = ["tests/setup.ts"]

[test.mutate]
include = ["src/**"]
mutators = ["all"]
budget = 100
type_check = true

[test.fuzz]
patterns = ["**/*.fuzz.*", "**/*.prop.*"]
default_time_ms = 5000
allow_throws = "custom"
```
