# `mimir`

High-performance, AI-agent-first JavaScript, TypeScript, Modern CSS & TOML compiler and tooling foundation in **Odin** (`dev-2026-12`).  
Import collections:
- `-collection:mimir=packages/core` — 14 JS/TS core packages (L0–L6: `import "mimir:parser"`, `import "mimir:semantic"`)
- `-collection:mimir_css=packages/css` — 7 modern CSS packages (`import "mimir_css:parser"`, `import "mimir_css:semantic"`)
- `packages/toml/` (`package mimir_toml`) — standalone, config-agnostic TOML v1.0.0 arena parser & zero-alloc query API

## Monorepo Layout

```text
packages/
  core/        # L0–L6 JS/TS compiler & tooling foundation (-collection:mimir=packages/core)
  css/         # Modern CSS engine: 7 packages (-collection:mimir_css=packages/css)
  toml/        # Standalone TOML v1.0.0 arena parser & query API (package mimir_toml)
  # Future sibling packages (e.g. lint/, fmt/, check/, html/, cli/) depend strictly downward on core/css/toml.
examples/      # Runnable AI-agent downstream smoke templates (JS/TS, CSS, Svelte)
bench/         # -o:speed benchmark suites (JS/TS + CSS)
docs/          # Architecture, contracts & modern CSS reference
```

## Core JS/TS Package DAG (14 Packages, L0–L6)

| Layer | Package | Contract |
|---|---|---|
| L0 | `mimir:arena` | Custom single-threaded 5-instruction VM bump arena (`Static_VM`/`Growing_VM`), in-place `trim`, `Arena_Pool`, ASan shadow poisoning. |
| L0 | `mimir:span` | 8-byte `Span{start, end}` (`u32`), `Source_Id`, `SPAN_NONE`/`SPAN_EMPTY`, safe shift/unshift/slice helpers. |
| L0 | `mimir:str` | Canonical WTF-8 `JS_String`, per-file arena `Interner` (`Atom` = 4B), 16B prehashed `Ident` (`XXH3_64`). |
| L1 | `mimir:source` | `Source_File`, `Source_Descriptor` (JS/TS/JSX/Svelte/Vue), SIMD `Line_Index` (UTF-8/16/32), `has_blank_line_between`, `Text_Edit` + `apply_edits`. |
| L1 | `mimir:diag` | Flat 120B `Diagnostic`, domain-partitioned `Diag_Code` (`L`/`P`/`S`/`T`/`R`/`M`/`C`/`X`), 0-alloc inline & multi-edit fixes, Compact 1-line & RFC 8259 JSONL formatters. |
| L2 | `mimir:syntax` | `Node_Id`/`Scope_Id`/`Symbol_Id`/`Reference_Id` (`*_NONE = max(u32)`), `Program_Flags`, `Symbol_Flags` merging matrix, `Reference_Flags`, operator/precedence LUTs, `Module_Record`. |
| L3 | `mimir:ast` | 180-node JS+TS AST, 16B primary pointer unions, O(1) header extraction, 256-bit `Ast_Kind_Set`, `walk_program`/`traverse_program`, O(depth) `node_at_offset`, `Comment_Table`. |
| L3 | `mimir:ecmascript` | ECMA-262 numeric/string coercions (`to_int32`, `to_uint32`), constant-value folding, bound-name extractors. |
| L3 | `mimir:regex` | Full ECMA-262 / ES2025 RegExp parser (`/u`, `/v` Unicode sets, named groups, modifiers), validator, and walker. |
| L4 | `mimir:lexer` | 256-entry dispatch, 64B NEON/SIMD scanners, 512-slot PHF keywords, WTF-8 strings/templates, checkpoint/rewind, `Host_Stop_Set` for embedded SFCs. |
| L4 | `mimir:parser` | Full JS + TS recursive-descent parser, linear `<` generic lookahead, TLA `Unambiguous` reparse, `Module_Record`, `Comment_Attacher`, `parse_section` / `parse_expression_until`. |
| L4 | `mimir:cfg` | `#soa` Control-Flow Graph (`Basic_Block`, intrusive `Edge` with `branch_node_id`, `.Implicit_Else`), iterative queries, DOT renderer. |
| L5 | `mimir:semantic` | Single-pass `#soa` `Scoping` + CSR `resolved_refs`, TS redeclaration chains, `Ast_Nodes`, `Class_Table`, `Enum_Data`, CFG construction, 29 JS + 14 TS early checkers, `Dialect_Hooks`. |
| L6 | `mimir:batch` | Multi-threaded worker-pool orchestrator with thread-local `@(align=64)` arenas for zero-contention multi-file pipelines. |

## Modern CSS Package DAG (7 Packages, `-collection:mimir_css=packages/css`)

| Package | Contract |
|---|---|
| `mimir_css:syntax` | 12B `Token`, `Css_Source_Options` (4 embedding modes + 7 dialect flags), dense `*_Id` sentinels, at-rule/unit/pseudo/property LUTs, `C8001..C8999` diag codes. |
| `mimir_css:lexer` | CSS Syntax L3 + modern CSS NEON/SIMD lexer, escape decoding, contextual modes (`Unicode_Range`, `Nth`, `Tailwind_Utility`), comment trivia, checkpoint/rewind, `host_stop_tag`. |
| `mimir_css:ast` | 64-node CSS AST (16B primary pointer unions, O(1) `Node_Header`, 128-bit `Css_Node_Kind_Set`, 5 `Bogus_*` recovery nodes), `walk_stylesheet`, `node_at_offset`, `Comment_Table`. |
| `mimir_css:parser` | Recursive-descent CSS Syntax L3 + Selectors L4/L5 + CSS Nesting L1 (`Nested_Declarations`) + modern 2023–2026 grammar, `parse_section`, `parse_selector_list_string`, `parse_declaration_list_string`. |
| `mimir_css:values` | Typed micro-grammars: Color L4/L5 (hex, `oklch`/`color()`/`color-mix()`/relative/`alpha()`/`light-dark()`), dimensions/unit conversion, `calc()` math AST + simplifier, `An+B`, `@property` `<syntax>` validator, `@media`/`@container`/`@supports` lowering & evaluation. |
| `mimir_css:semantic` | Single-pass `#soa` rule tree + O(log R) `rule_at_offset`, nesting expansion & specificity, custom properties / `@property` / `var()` resolution, `@layer`/`@keyframes`/`@container`/`@function` registries. |
| `mimir_css:batch` | Multi-threaded CSS worker-pool orchestrator with per-worker arenas, optional semantic pass, escaping diag collection, and `File_Callback`. |

- **Modern 2023–2026 CSS coverage** ([docs/CSS_MODERN_FEATURES.md](docs/CSS_MODERN_FEATURES.md)): `if()`, typed `attr()`, `@function`, `@container` (name-only, `scroll-state()`, `anchored()`, `style()` ranges), `@supports` (`at-rule()`, `named-feature()`), `@scope`, `@starting-style`, `@layer`, `@property`, `@keyframes scroll 50%`, `::scroll-button(*)`, `:heading()`, chained pseudos, `revert-rule`.
- **Embedding & dialects:** 4 embedding modes (`Stylesheet`, `Embedded_Style`, `Inline_Declarations`, `Styled_Snippet`) + 7 dialect flags (`Css_Modules`, `Vue_Scoped`, `Svelte_Compat`, `Tailwind_V4`, `Allow_Line_Comments`, `Custom_Media`, `Html_Quote_Entities`).

## Standalone TOML Package (`packages/toml/`, `package mimir_toml`)

- Standalone, config-agnostic **TOML v1.0.0** arena parser (`parse`, `parse_string`) depending strictly on `mimir:{arena,span,source,diag}`.
- Compact 32B `Value` + 16B `Date_Time`, ordered `Table` with arena open-addressing index (`>16` keys), zero-alloc query API (`table_get`, `table_has_key`, `table_get_path`, `table_get_{string,int,float,bool,table,array,datetime}`), `M7001..M7999` diagnostics, UTF-8 BOM & host `base_offset` support.

## Build, Verification & Benchmarks

```bash
make check               # Strict odin check across packages/* (-vet*, -strict-style, -disallow-do, -warnings-as-errors)
make test                # All package tests with ODIN_TEST_FAIL_ON_BAD_MEMORY=true
make asan                # All package tests under -sanitize:address
make verify              # Full gate: check + test + asan
make bench               # Run -o:speed benchmarks under bench/

# Scope to a single package, group, or examples:
make check  PKG=parser
make test   PKG=semantic
make asan   PKG=arena
make verify PKG=core
make verify PKG=css
make verify PKG=toml
make verify PKG=examples
make bench  PKG=css
```

## Verified ARM64 Performance (Raspberry Pi 5)

### JS/TS vs Oxc `0.139.0` (fat-LTO)

| Layer | Head-to-Head vs Oxc `0.139.0` | Peak / Representative Throughput | Conformance Gate |
|---|---|---|---|
| **Lexer** (`mimir:lexer`) | **10 : 0** (5:0 Pull + 5:0 Collect) | Up to **291 MB/s** | Oxc lexer diagnostics, keywords, CRLF templates, module goal |
| **Parser** (`mimir:parser`) | **18 : 0** (JS + TS + comments + tokens) | **98 MB/s** (`realistic_js`), **92 MB/s** (`realistic_ts`) | **110/110** Oxc JS pass, **87/87** TS pass, **185/185** TS fail |
| **Semantic & E2E** (`mimir:semantic` + `cfg`) | **6 : 0** (JS + TS + CFG) | Up to **142 MB/s** (**1.46×** vs Oxc) | **43/43** CFG, **302/302** semantic, **197/197** pass, 0 leaks, ASan clean |

### Modern CSS vs Rust `cssparser v0.37.0` & `lightningcss v1.0.0-alpha.72` (**21 : 0** Sweep)

| Layer | Head-to-Head Speedup | Conformance & Hardening Gate |
|---|---|---|
| **Lexer** (`mimir_css:lexer`) | **1.48× – 1.92×** vs `cssparser v0.37.0` | CSS Syntax L3 escapes, NEON SIMD, contextual modes, 0 leaks |
| **Parser** (`mimir_css:parser`) | **2.02× – 4.38×** vs `lightningcss v1.0.0-alpha.72` | Biome `ok/` **181/181** pure CSS (100%), `error/` **150/150** safe recovery, **1,200-case** deterministic fuzzer |
| **Parse + Semantic E2E** (`mimir_css:parser` + `semantic`) | **1.58× – 3.55×** vs `lightningcss` parse alone | Biome `analyze/` **215/215**, 4–32 KiB `.Static_VM` OOM suite, ASan clean |

## Canonical Pipelines

```odin
// JS/TS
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

```odin
// Modern CSS
css_sf, _ := source.from_string(span.SOURCE_ID_FIRST, "app.css", css_src, {})
css_res   := css_parser.parse(&a, &css_sf, &bag, {source_opts = css_syntax.css_options_from_path("app.css")})
css_sem   := css_semantic.analyze(&a, css_res.sheet, &css_sf, &bag)
```

## Downstream Smoke Examples (`examples/`)

Copy-paste templates verified under `runtime.panic_allocator()` + `-sanitize:address`:

| File | Demonstrates |
|---|---|
| [examples/mini_linter.odin](examples/mini_linter.odin) | Tier-1 `Ast_Kind_Set` whole-file skip, `X9001`/`X9002`/`X9003` (`no_debugger`, `no_var`, `no_unused_vars` via CSR refs), inline Safe/Suggestion autofixes, Compact + JSONL output, `source.apply_edits`. |
| [examples/ts_stripper.odin](examples/ts_stripper.odin) | Zero-codegen TypeScript erasure via `Has_Non_Erasable_Ts` guard + AST erasable spans + `source.apply_edits` -> valid pure JS. |
| [examples/mini_formatter.odin](examples/mini_formatter.odin) | Formatter ergonomics: `omit_parens = false`, `attach_comments = true`, `ast.node_comments` (`.Leading`/`.Trailing`/`.Dangling`), `source.has_blank_line_between`, lossless `String_Lit_Flags` / `Numeric_Base`. |
| [examples/css_linter.odin](examples/css_linter.odin) | 5 CSS lint rules (`C8800`/`C8801`/`C8804`/`C8805`/`C8806`): duplicate selectors, descending specificity, undefined custom properties (with synthetic props), invalid `@property`, unknown `@keyframes`. |
| [examples/css_minifier.odin](examples/css_minifier.odin) | Comment/whitespace stripping, constant `calc(...)` folding (`css_values.parse_math_expr` + `simplify_math_expr`), and `#aabbcc` hex shortening (`css_values.parse_color`). |
| [examples/svelte_adapter.odin](examples/svelte_adapter.odin) | Full-stack Svelte 5 SFC in one host `Source_File`: `<script lang="ts">` + template `{expr}` (`Dialect_Hooks` for `$state`/`$derived`) + `<style>` (`.Embedded_Style` + `.Svelte_Compat`) + inline `style=""` (`.Inline_Declarations` + `.Html_Quote_Entities`), all anchored to exact `.svelte` host `line:col`. |
| [examples/examples_test.odin](examples/examples_test.odin) | End-to-end test suite for all 6 tools under `panic_allocator` + ASan. |

## Specifications
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Package DAGs (JS/TS, CSS, TOML), memory/ASan contracts, AST invariants, diagnostics, platform hooks, and completed roadmap.
- [docs/CSS_MODERN_FEATURES.md](docs/CSS_MODERN_FEATURES.md) — 2023–2026 modern CSS syntax, `@`-rules, selectors, functions, values, and parser impact matrix.
- [AGENTS.md](AGENTS.md) — Engineering standards, testing discipline, and Git workflow.
- [.agents/skills/odin-modern/SKILL.md](.agents/skills/odin-modern/SKILL.md) — Compiler-verified Odin `dev-2026-12` flags and stdlib runbook.
