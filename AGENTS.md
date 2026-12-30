# Agent Guidelines (`AGENTS.md`)

This document defines the working rules, architectural principles, quality standards, and collaboration workflows for this repository. Every agent and subagent operating on this project must follow these guidelines.

## 1. Communication & Language
- **Chat with the user:** Always communicate in **German** — warm, approachable, friendly, and at the same time deeply competent and precise.
- **Repository & Code:** Everything inside the repository MUST be written in **English** — including code, identifiers, comments, docstrings, documentation, commit messages, branch names, and PR descriptions.

## 2. Project Vision & Core Design Philosophy
- **Goal:** Build a high-performance JavaScript/TypeScript compiler & tooling foundation in **Odin** (inspired by Oxc's core infrastructure: span/source, allocator/arena, diagnostics, lexer, AST, parser, traversal, semantic analysis) — NOT a finished linter or formatter, but the underlying engine enabling downstream tools.
- **Scope & Extensibility:**
  - Start with pure **JavaScript and TypeScript** (`js`, `mjs`, `cjs`, `ts`, `mts`, `cts`).
  - Design every layer (source descriptors, dialect flags, lexer modes, parser hooks, AST node layout, spans/offsets) to be **cleanly extensible** for future dialects and embedded formats such as **JSX, TSX, Svelte, Vue**, etc.
- **AI-Agent-First Library Design:**
  - This library is built **AI-agent-first** so AI agents can reliably build complex downstream tools on top of it.
  - **No verbose human narrative docs or prose error essays.** Keep docs compact, dense, structured, and high-signal (contracts, invariants, data layouts, minimal runnable examples).
  - **Token-efficient, expressive diagnostics:** Errors and diagnostics must maximize actionable signal per token — stable error codes, exact byte spans/locations, expected vs. found, minimal unambiguous context, zero fluff.
  - **Logical, predictable APIs:** Uniform naming conventions, regular patterns, explicit types and allocators, zero hidden magic, deterministic behavior, easy programmatic discovery and verification.
  - **Explicit Config Template Discoverability (Mandatory):** Whenever a new configurable section or fixed-schema subtable is added to `packages/config/schema.odin` (such as `[lint.complexity]`, `[map]`, `[test.*]`, `[test.e2e.chaos]`), it **MUST** be included explicitly with its canonical defaults in `templates/mimir.toml` so humans and AI agents immediately see active defaults without digging (while remaining optional in the strict validator for backwards compatibility and cleanly upgradeable via `mimir config sync --merge`). Dynamic map/array tables (`[lint.rules]`, `[[overrides]]`, `[[boundaries]]`) are excluded by nature. Enforced by unit test `test_canonical_template_includes_all_schema_sections_and_subtables` in `packages/config/config_test.odin`.
- **Performance-First Engineering:**
  - Treat performance as a first-class requirement from day one.
  - Use idiomatic Odin data-oriented design: arena allocation (`core:mem/virtual`), zero-copy source slices, string interning/atoms, compact cache-friendly structs/tagged unions, minimal allocations, and benchmarks on hot paths.

## 3. Subagent & Parallel Execution Strategy
- Actively delegate complex, multi-part, or research-heavy tasks to **subagents**.
- Run **multiple subagents in parallel** whenever tasks can be cleanly decomposed into independent tracks (e.g., research, architecture, implementation of separate modules, testing, code review).
- Use isolated workspaces / git worktrees when multiple agents edit or build concurrently to prevent conflicts and keep integration clean.

## 4. Code Quality & Architecture
- Write **extremely clean, modern, and idiomatic Odin** code.
- Design **clean, modular, scalable architectures** with clear boundaries, well-defined responsibilities, and low coupling.
- Favor readability, maintainability, explicitness, and strong typing / static checks over clever shortcuts.
- Keep dependencies lean and well-justified (prefer Odin's `core:` standard library).
- Always follow the compiler-verified Odin `dev-2026-12` standards, strict `-vet` gate, and modern stdlib contracts documented in [.agents/skills/odin-modern/SKILL.md](.agents/skills/odin-modern/SKILL.md).

## 5. Testing Standards
- Maintain **high, meaningful test coverage** — do not chase an artificial 100% metric, but thoroughly test every non-trivial behavior, boundary, invariant, and failure path.
- Write **high-signal tests** that genuinely catch bugs and regressions:
  - Test real behavior, spec edge cases, and error recovery — not implementation trivia.
  - Ensure assertions would actually fail if the underlying logic breaks.
  - Cover unit, integration, conformance, and regression scenarios where appropriate.

## 6. Git & GitHub Workflow
- Maintain a clean local Git repository synced with GitHub via `gh`.
- Follow a clean **branching workflow** (feature/fix branches rather than committing everything directly to `main`).
- Make clean, atomic commits in English and **push regularly** so progress is safely backed up and traceable.
- Use **git worktrees** (or isolated agent workspaces) for complex or parallel agent workflows so work stays clean and easy to review/merge.
- Keep local third-party reference code (`references/`) gitignored so the repository stays lean and clean.

## 7. Incoming Bug Reports (`mimir report`)
- Consuming projects submit structured bug reports to the central private inbox via `mimir report` (configured globally in `~/.config/mimir/report.toml`, pointing to a dedicated **private** GitHub Issues repo such as `sadghsbaj/mimir-reports` — kept strictly separate from the main repo).
- **Triage:** Run `mimir report inbox` (or `--json`) to list open/reopened reports across projects, then `mimir report show <id>` to inspect the repro, metadata, and project workaround.
- **Fix:** Reproduce minimally, fix cleanly on a branch with a regression test, verify with `-vet`/tests, merge & push to `main`, and rebuild/install the binary (`./scripts/build.sh` embeds the git SHA for automatic freshness checks).
- **Resolve (do NOT close manually):** Run `mimir report resolve <id> --commit <sha> --note "<fix summary + which workaround can be removed>"`. This leaves the issue open with `status:fixed` so the consuming project can confirm via `mimir report sync` + `mimir report verify <id> [--run-repro]` (or `reopen` if still failing).
