# fast-lint

High-performance JavaScript/TypeScript compiler & tooling foundation written in **Odin** (inspired by Oxc's core architecture).

## Scope
- **Core engine only** (not a linter or formatter): spans, source metadata, arena allocation, structured diagnostics, lexer, AST, parser, AST traversal, and semantic analysis.
- **Initial language support:** JS / TS (`js`, `mjs`, `cjs`, `ts`, `mts`, `cts`).
- **Extensible by design:** architected to support future dialects and embedded formats (`jsx`, `tsx`, `svelte`, `vue`, etc.).
- **AI-agent-first:** predictable regular APIs, compact structured contracts, token-efficient high-signal diagnostics.
- **Performance-first:** arena-allocated data-oriented structures, zero-copy source slices, string interning, benchmarked hot paths.

## Guidelines
See [AGENTS.md](AGENTS.md) for engineering standards, testing rules, and workflow conventions.
