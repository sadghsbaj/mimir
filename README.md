# mimir

High-performance, AI-agent-first JavaScript/TypeScript compiler & tooling foundation written in **Odin** (`dev-2026-12`).

## Scope
- **Core engine (L0-L5):** arenas, spans, strings/interning, source files & text edits, token-efficient diagnostics, syntax metadata, AST + traversal, RegExp, ECMAScript semantics, lexer, JS/TS parser, CFG, and semantic analysis.
- **Languages:** JS / TS (`js`, `mjs`, `cjs`, `ts`, `mts`, `cts`) first; designed day-1 for JSX, TSX, Svelte, Vue, and downstream tools (linters, formatters, typecheckers, test runners, LSPs).
- **Collection import:** `-collection:mimir=src` (e.g., `import "mimir:span"`, `import "mimir:ast"`, `import "mimir:parser"`, `import "mimir:semantic"`).

## Quality Gates & Commands

```bash
make check               # Strict odin check across src/* (-vet*, -strict-style, -warnings-as-errors)
make test                # Run all package tests (ODIN_TEST_FAIL_ON_BAD_MEMORY=true)
make asan                # Run all package tests under -sanitize:address
make bench               # Run -o:speed benchmarks under bench/
make verify              # Full gate: check + test + asan

# Filter to a single package under src/<pkg>:
make check PKG=span
make test  PKG=span
make asan  PKG=span
```

## Documentation
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Package DAG, memory/ASan contracts, AST invariants, diagnostics, platform hooks, and roadmap.
- [AGENTS.md](AGENTS.md) — Engineering standards, testing discipline, and Git workflow.
- [.agents/skills/odin-modern/SKILL.md](.agents/skills/odin-modern/SKILL.md) — Compiler-verified Odin `dev-2026-12` flags and stdlib runbook.
