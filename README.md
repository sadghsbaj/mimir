# `mimir`

High-performance, AI-agent-first JavaScript & TypeScript compiler and tooling foundation in **Odin** (`dev-2026-12`).  
Import collection: `-collection:mimir=packages/core` (e.g. `import "mimir:parser"`, `import "mimir:semantic"`).

## Monorepo Layout

```text
packages/
  core/        # L0–L6 compiler & tooling foundation (-collection:mimir=packages/core)
  # Future sibling packages (e.g. lint/, fmt/, check/, html/, css/, cli/) depend strictly downward on packages/core.
examples/      # Runnable AI-agent downstream smoke templates
bench/         # -o:speed benchmark suites
docs/          # Architecture & contracts
```

## Package DAG (14 Packages, L0–L6)

| Layer | Package | Contract |
|---|---|---|
| L0 | `mimir:arena` | Custom single-threaded 5-instruction VM bump arena (`Static_VM`/`Growing_VM`), in-place `trim`, `Arena_Pool`, ASan shadow poisoning. |
| L0 | `mimir:span` | 8-byte `Span{start, end}` (`u32`), `Source_Id`, `SPAN_NONE`/`SPAN_EMPTY`, safe shift/unshift/slice helpers. |
| L0 | `mimir:str` | Canonical WTF-8 `JS_String`, per-file arena `Interner` (`Atom` = 4B), 16B prehashed `Ident` (`XXH3_64`). |
| L1 | `mimir:source` | `Source_File`, `Source_Descriptor` (JS/TS/JSX/Svelte/Vue), SIMD `Line_Index` (UTF-8/16/32), `has_blank_line_between`, `Text_Edit` + `apply_edits`. |
| L1 | `mimir:diag` | Flat 120B `Diagnostic`, domain-partitioned `Diag_Code` (`L`/`P`/`S`/`T`/`R`/`X`), 0-alloc inline & multi-edit fixes, Compact 1-line & RFC 8259 JSONL formatters. |
| L2 | `mimir:syntax` | `Node_Id`/`Scope_Id`/`Symbol_Id`/`Reference_Id` (`*_NONE = max(u32)`), `Program_Flags`, `Symbol_Flags` merging matrix, `Reference_Flags`, operator/precedence LUTs, `Module_Record`. |
| L3 | `mimir:ast` | 180-node JS+TS AST, 16B primary pointer unions, O(1) header extraction, 256-bit `Ast_Kind_Set`, `walk_program`/`traverse_program`, O(depth) `node_at_offset`, `Comment_Table`. |
| L3 | `mimir:ecmascript` | ECMA-262 numeric/string coercions (`to_int32`, `to_uint32`), constant-value folding, bound-name extractors. |
| L3 | `mimir:regex` | Full ECMA-262 / ES2025 RegExp parser (`/u`, `/v` Unicode sets, named groups, modifiers), validator, and walker. |
| L4 | `mimir:lexer` | 256-entry dispatch, 64B NEON/SIMD scanners, 512-slot PHF keywords, WTF-8 strings/templates, checkpoint/rewind, `Host_Stop_Set` for embedded SFCs. |
| L4 | `mimir:parser` | Full JS + TS recursive-descent parser, linear `<` generic lookahead, TLA `Unambiguous` reparse, `Module_Record`, `Comment_Attacher`, `parse_section` / `parse_expression_until`. |
| L4 | `mimir:cfg` | `#soa` Control-Flow Graph (`Basic_Block`, intrusive `Edge` with `branch_node_id`, `.Implicit_Else`), iterative queries, DOT renderer. |
| L5 | `mimir:semantic` | Single-pass `#soa` `Scoping` + CSR `resolved_refs`, TS redeclaration chains, `Ast_Nodes`, `Class_Table`, `Enum_Data`, CFG construction, 29 JS + 14 TS early checkers, `Dialect_Hooks`. |
| L6 | `mimir:batch` | Multi-threaded worker-pool orchestrator with thread-local `@(align=64)` arenas for zero-contention multi-file pipelines. |

## Build, Verification & Benchmarks

```bash
make check               # Strict odin check across packages/* (-vet*, -strict-style, -disallow-do, -warnings-as-errors)
make test                # All package tests with ODIN_TEST_FAIL_ON_BAD_MEMORY=true
make asan                # All package tests under -sanitize:address
make verify              # Full gate: check + test + asan
make bench               # Run -o:speed benchmarks under bench/

# Scope to a single package, group, or examples:
make check PKG=parser
make test  PKG=semantic
make asan  PKG=arena
make verify PKG=core
make verify PKG=examples
```

## Verified ARM64 Performance vs Oxc `0.139.0` (fat-LTO, Raspberry Pi 5)

| Layer | Head-to-Head vs Oxc `0.139.0` | Peak / Representative Throughput | Conformance Gate |
|---|---|---|---|
| **Lexer** (`mimir:lexer`) | **10 : 0** (5:0 Pull + 5:0 Collect) | Up to **291 MB/s** | Oxc lexer diagnostics, keywords, CRLF templates, module goal |
| **Parser** (`mimir:parser`) | **18 : 0** (JS + TS + comments + tokens) | **98 MB/s** (`realistic_js`), **92 MB/s** (`realistic_ts`) | **110/110** Oxc JS pass, **87/87** TS pass, **185/185** TS fail |
| **Semantic & E2E** (`mimir:semantic` + `cfg`) | **6 : 0** (JS + TS + CFG) | Up to **142 MB/s** (**1.46×** vs Oxc) | **43/43** CFG, **302/302** semantic, **197/197** pass, 0 leaks, ASan clean |

## Canonical Pipeline

```odin
a: arena.Arena
_ = arena.init(&a)
defer arena.destroy(&a)

bag: diag.Diag_Bag
_ = diag.bag_init(&bag, {}, arena.allocator(&a))

desc, _ := source.descriptor_from_path("app.ts")
sf, _   := source.from_string(span.SOURCE_ID_FIRST, "app.ts", src, desc)

parse_res := parser.parse(&a, &sf, &bag)
sem_res   := semantic.analyze(&a, parse_res.program, &bag)
_ = source.line_index_ensure(&sf, arena.allocator(&a))
_ = diag.format_bag_compact(writer, &bag, &sf)

arena.reset(&a) // O(1) reclaim + automatic page trim above trim_threshold
```

## Downstream Smoke Examples (`examples/`)

Copy-paste templates verified under `runtime.panic_allocator()` + `-sanitize:address`:

| File | Demonstrates |
|---|---|
| [examples/mini_linter.odin](examples/mini_linter.odin) | Tier-1 `Ast_Kind_Set` whole-file skip, `X9001`/`X9002`/`X9003` (`no_debugger`, `no_var`, `no_unused_vars` via CSR refs), inline Safe/Suggestion autofixes, Compact + JSONL output, `source.apply_edits`. |
| [examples/ts_stripper.odin](examples/ts_stripper.odin) | Zero-codegen TypeScript erasure via `Has_Non_Erasable_Ts` guard + AST erasable spans + `source.apply_edits` -> valid pure JS. |
| [examples/mini_formatter.odin](examples/mini_formatter.odin) | Formatter ergonomics: `omit_parens = false`, `attach_comments = true`, `ast.node_comments` (`.Leading`/`.Trailing`/`.Dangling`), `source.has_blank_line_between`, lossless `String_Lit_Flags` / `Numeric_Base`. |
| [examples/svelte_adapter.odin](examples/svelte_adapter.odin) | Svelte 5 SFC integration: `parser.parse_section` + `parser.parse_expression_until(..., {.R_Curly})`, `semantic.Dialect_Hooks` (`$state`/`$derived` + template expr resolution), exact `.svelte` host `line:col` errors. |
| [examples/examples_test.odin](examples/examples_test.odin) | End-to-end test suite for all 4 tools under `panic_allocator` + ASan. |

## Specifications
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Package DAG, memory/ASan contracts, AST invariants, diagnostics, platform hooks, and completed Phase 0–7 roadmap.
- [AGENTS.md](AGENTS.md) — Engineering standards, testing discipline, and Git workflow.
- [.agents/skills/odin-modern/SKILL.md](.agents/skills/odin-modern/SKILL.md) — Compiler-verified Odin `dev-2026-12` flags and stdlib runbook.
