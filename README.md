# mimir

Compiler, typechecker, linter, formatter, and tooling engine in **Odin** (`dev-2026-12`).  
Arena-allocated, zero-copy source slices, explicit allocators, and compact structured diagnostics across JS/TS/JSX/TSX, React 19, Svelte 5, Astro, CSS, HTML, and common data/markup formats.

> Personal toolchain built primarily for my own projects. Shared as-is under the [MIT License](LICENSE) with no support or stability guarantees.

## CLI (`cmd/mimir`)

```bash
./scripts/build.sh                   # build -o:speed binary at bin/mimir
./bin/mimir init                     # scaffold mimir.toml and .mimir/
./bin/mimir verify                   # run fmt + check + lint
```

Core commands:

| Command | Scope |
|---|---|
| `mimir check` | TypeScript, JSX/TSX, Svelte 5, and Astro typechecker |
| `mimir fmt` | Formatter for JS/TS/JSX/TSX, Svelte, Astro, CSS, HTML, JSON/JSONC, TOML, YAML, XML, Markdown |
| `mimir lint` | 113 built-in rules (correctness, security, complexity, React 19, Svelte 5, Astro, HTML/CSS, type-aware `ts/*`, typos, unused/Knip, arch cycles/boundaries, native Odin plugins) |
| `mimir verify` | Unified `fmt` + `check` + `lint` pipeline (`--fix`, `--changed`) |
| `mimir map` | SQLite-backed codebase symbol, call, dependency, and complexity index |
| `mimir refactor` | Syntax-verified atomic multi-file `rename` and `move` |
| `mimir test` | Unit test wrapper (`--changed`, `--coverage`), Chrome-CDP E2E scenarios, UI chaos testing, mutation testing, and V8 fuzzing |
| `mimir browser` | Persistent Chrome-CDP browser daemon for DOM/CSS inspection, screenshots, and audits |
| `mimir perf` | V8 CPU/allocation/leak profiling, browser Web Vitals, and SQLite baselines |
| `mimir config` / `validate` / `schema` / `report` / `skill` | Config management, bug report workflow, and embedded agent skill sync |

## Workspace Layout (84 packages)

| Path | Scope |
|---|---|
| `packages/core/` | 15 JS/TS core packages: arena, span, str, source, diag, syntax, ast, ecmascript, regex, lexer, parser, cfg, complexity, semantic, batch |
| `packages/check/` | TypeScript, JSX/TSX, Svelte, and Astro typechecker (`tsconfig`, embedded `libs`, `resolver`, `binder`, `types`, `program`, `checker`) |
| `packages/css/` | Modern CSS syntax, lexer, ast, parser, props, values, semantic, batch |
| `packages/fmt/` | IR + formatters across all supported web and data dialects |
| `packages/lint/` | Core registry/suppressions, JS/TS, React, Web (HTML/CSS/Svelte/Astro), type-aware, typos, unused, arch, native plugins |
| `packages/svelte/`, `packages/astro/`, `packages/html/` | Svelte 5, Astro, and HTML5 parsers and analyzers |
| `packages/json/`, `packages/toml/`, `packages/yaml/`, `packages/md/`, `packages/xml/` | Data and markup parsers |
| `packages/map/`, `packages/refactor/`, `packages/sqlite/` | SQLite symbol/call/dependency graph and atomic refactorings |
| `packages/test/`, `packages/browser/`, `packages/perf/`, `packages/report/` | Testing, Chrome-CDP automation/chaos, profiling, and report tracking |
| `packages/config/`, `packages/workspace/`, `packages/cli/`, `cmd/mimir/` | Strict `mimir.toml` schema, workspace discovery, and CLI |

## Development Commands

```bash
make check               # strict odin check across all 84 packages
make test                # unit, conformance, and fuzz tests (bad-memory fail gate)
make asan                # run tests under AddressSanitizer
make verify              # check + test + asan
make bench               # run -o:speed benchmark suites under bench/

# Scope any target to a package or group:
make verify PKG=check
make test   PKG=lint/react

# Optional third-party reference repos (gitignored under references/):
make refs REFS=check     # sparse-fetch pinned TypeScript / tsgo / tsrs refs
```

## Documentation & Licensing

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — package DAGs, memory/ASan contracts, AST & diagnostic layout
- [docs/CSS_MODERN_FEATURES.md](docs/CSS_MODERN_FEATURES.md) — modern CSS syntax coverage
- [docs/SVELTE_MODERN_SYNTAX.md](docs/SVELTE_MODERN_SYNTAX.md) — Svelte 5 syntax & runes coverage
- [examples/](examples/) — minimal runnable Odin library examples
- [LICENSE](LICENSE) — MIT License
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — bundled TypeScript `lib.*.d.ts` (Apache-2.0) and SQLite C amalgamation (Public Domain)
