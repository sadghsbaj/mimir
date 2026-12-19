# `mimir`

High-performance, AI-agent-first **JavaScript, TypeScript (+ Typechecker), Modern CSS, Svelte 5, HTML5, Markdown, XML, JSON/JSONC, YAML & TOML** compiler and tooling foundation in **Odin** (`dev-2026-12`) — **35 workspace packages**.  
Import collections & standalone/SFC packages:
- `-collection:mimir=packages/core` — 14 JS/TS core packages (L0–L6: `import "mimir:parser"`, `import "mimir:semantic"`)
- `-collection:mimir_css=packages/css` — 7 Modern CSS 2023–2026 packages (`import "mimir_css:parser"`, `import "mimir_css:semantic"`)
- `-collection:mimir_check=packages/check` — 7 strict-first TypeScript typechecker packages (`tsconfig`, `libs`, `resolver`, `binder`, `types`, `program`, `checker`)
- Standalone data & markup engines (6 packages, strictly downward on `mimir:{arena,span,source,diag}`): `packages/toml/` (`mimir_toml`), `packages/json/` (`mimir_json`), `packages/md/` (`mimir_md`), `packages/xml/` (`mimir_xml`), `packages/html/` (`mimir_html`), `packages/yaml/` (`mimir_yaml`)
- Polyglot SFC engine (1 package, composing `mimir:{parser,semantic}` + `mimir_css:{parser,semantic}` + `mimir_html`): `packages/svelte/` (`mimir_svelte`, Svelte 5.61.1 + `.svelte.ts`)

## Monorepo Layout (35 Workspace Packages)

```text
packages/
  core/        # 14 JS/TS compiler & tooling packages, L0–L6 (-collection:mimir=packages/core)
  css/         #  7 Modern CSS 2023–2026 packages (-collection:mimir_css=packages/css)
  check/       #  7 Strict-first TypeScript typechecker packages (-collection:mimir_check=packages/check)
  toml/        #  1 Standalone TOML v1.0.0 arena parser & query API (package mimir_toml)
  json/        #  1 Standalone RFC 8259 JSON + JSONC NEON-SIMD engine (package mimir_json)
  md/          #  1 Standalone CommonMark 0.31.2 + GFM + Frontmatter engine (package mimir_md)
  xml/         #  1 Standalone XML 1.0 Fifth Ed + Namespaces 1.0 engine (package mimir_xml)
  html/        #  1 Standalone WHATWG HTML5 tokenizer + lossless tooling parser (package mimir_html)
  yaml/        #  1 Standalone YAML 1.2.2 Core Schema + pointer-graph engine (package mimir_yaml)
  svelte/      #  1 Polyglot Svelte 5.61.1 SFC + .svelte.ts engine (package mimir_svelte)
  # Future sibling tools (e.g. lint/, fmt/, config/, cli/) depend strictly downward on packages/*.
examples/      # Runnable AI-agent downstream smoke templates (JS/TS, CSS, Svelte)
bench/         # -o:speed benchmark suites (JS/TS, Typechecker, CSS, JSON, MD, XML, HTML, YAML, Svelte)
docs/          # Architecture, contracts, modern CSS & Svelte 5.61.1 specs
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

## Standalone Data & Markup Packages (6 Packages, `mimir:{arena,span,source,diag}` Only)

| Package | Spec & Capabilities | Diag Bucket | Layouts, Safety & Zero-Copy Bridges |
|---|---|---|---|
| `packages/toml/` (`mimir_toml`) | Config-agnostic **TOML v1.0.0** arena parser (`parse`, `parse_string`), UTF-8 BOM & host `base_offset`. | `M7001..M7299` | 32B `Value` + 16B `Date_Time`, ordered `Table` with arena open-addressing index (`>16` keys), zero-alloc `table_get*` / `table_get_path`. |
| `packages/json/` (`mimir_json`) | **RFC 8259 JSON + JSONC** (`//`, `/* */`, trailing commas, comment retention, optional duplicate-key rejection), NEON SIMD scanning + Clinger float fast path. | `M7300..M7499` | 24B `Value`, 56B `Member`, 24B `Comment`, ordered `Object` with FNV-1a index (`>=16` keys), zero-alloc `object_get*` / `object_get_path`, depth/OOM guards. |
| `packages/md/` (`mimir_md`) | **CommonMark 0.31.2 + GFM** (tables, task lists, strikethrough, autolinks, footnotes, blockquote alerts) + YAML/TOML/JSON **Frontmatter**, HTML renderer (`render_html`), NEON SIMD. | `M7500..M7649` | 16B `Node_Header` + 16B pointer unions, `parse`/`parse_string`/`parse_section`, `walk_document`, `document_frontmatter`, `find_code_blocks_by_lang` cross-engine handoff. |
| `packages/xml/` (`mimir_xml`) | **XML 1.0 (Fifth Ed) + Namespaces 1.0**, NEON SIMD scanning, `allow_fragment` AI-prompt Markdown handoff, XXE/billion-laughs safe by default. | `M7650..M7699` | 16B `Node_Header` + 16B `Node` union, `parse`/`parse_string`/`parse_section`, `walk_document`, namespace-aware `element_attr*_ns` / `element_first_child*_ns`. |
| `packages/html/` (`mimir_html`) | **WHATWG HTML5** tokenizer (`tokenizer_init`/`tokenizer_next_into`) + lossless tooling parser (`parse`/`parse_string`/`parse_section`), SVG/MathML foreign content, `{expr}`/`{{expr}}` template hooks. | `M7700..M7849` | 16B `Node_Header` + 16B `Node` union, `Known_Tag` bitsets, `find_embedded_sections` zero-copy `<script>`/`<style>`/`style=""` handoff to `mimir:parser` & `mimir_css:parser`. |
| `packages/yaml/` (`mimir_yaml`) | **YAML 1.2.2 Core Schema** multi-document parser (`parse`/`parse_string`/`parse_document`/`parse_embedded`), Markdown `---`-Frontmatter bridge, zero-copy pointer-graph aliases. | `M7850..M7999` | 32B `Value` + optional `^Node_Props`, 72B `Mapping_Entry`, seeded hash index (`>=16` keys), `resolve_alias` + billion-laughs/cycle DoS guards, `map_get*` / `map_get_path`. |

## Polyglot Svelte 5.61.1 SFC Engine (`packages/svelte/`, `package mimir_svelte`, `H5000..=H5299`)

- **Zero-duplication composition:** Composes `mimir:{parser,semantic}` + `mimir_css:{parser,semantic}` + `mimir_html` (zero HTML entity/SIMD duplication) over a single host `Source_File` with exact host byte spans.
- **Compact AST & parser (`parse`, `parse_string`, `walk_document`):** 16B `Node_Header`, 16B `Node` & `Attr_Item` pointer unions, zero heap containers, `DEFAULT_MAX_DEPTH = 256` (`MAX_HARD_DEPTH = 1024`), `DEFAULT_MAX_RECOVERIES = 64`, strict & `loose` IDE recovery mode.
- **Modern 2025–2026 Svelte 5.61.1 syntax** ([docs/SVELTE_MODERN_SYNTAX.md](docs/SVELTE_MODERN_SYNTAX.md)): inline `{const}` / `{let}` declaration tags (+ legacy `{@const}`), `{@attach}`, Async Svelte `await` in scripts/templates, generic snippets `{#snippet name<T>(x: T)}`, `<script generics="...">`, opening-tag JS `//` & `/* */` comments, clsx `class={{...}}`/`class={[...]}`, function bindings `bind:prop={get, set}`, DSD `<template shadowrootmode><slot>`, `<svelte:boundary>`, and `<svelte:options customRenderer=...>`.
- **Unified cross-section semantic layer & runes (`analyze`, `analyze_svelte_module`):**
  - All **18 compiler-recognized runes**: `$state`[`.raw`/`.snapshot`/`.eager`], `$derived`[`.by`], `$effect`[`.pre`/`.tracking`/`.root`/`.pending`], `$props`[`.id`], `$bindable`, `$inspect`[`.with`/`.trace`], `$host` — plus standalone `.svelte.ts` / `.svelte.js` module analysis (`analyze_svelte_module`).
  - Unified `<script module>` -> `<script>` -> template scope & reference tracking (including `$store` auto-subscriptions).
  - **Template-vs-CSS Scoped Unused Selector Matcher** (`match_scoped_css`): supports `:global`, CSS nesting `&`, `class:` / `{...spread}`, `{#each}` self-sibling combinators, and bounded step/frontier DoS caps.

## TypeScript Typechecker Package DAG (7 Packages, `-collection:mimir_check=packages/check`, `T3101..T3160`)

| Package | Contract |
|---|---|
| `mimir_check:tsconfig` | JSONC `tsconfig.json` loader (`packages/json`), TS 5.0 array `extends`, TS 5.5 `${configDir}`, strict-first modern `Compiler_Options`, zero-regex glob matcher. |
| `mimir_check:libs` | Built-in Core ES+DOM prelude + official `lib.*.d.ts` canonical DAG expansion (`/// <reference lib>`), arena-cached parsed AST reuse. |
| `mimir_check:resolver` | Modern `Bundler` / `Node16` / `NodeNext` / `Node10` resolver: `package.json` conditional `exports`/`#imports`, `typesVersions`, `paths`, `rootDirs`, `@types/*` mangling, ambient wildcards, triple-slash directives. |
| `mimir_check:binder` | Single-pass `Node_Id`-indexed parent/symbol/flow tables, 16-byte immutable `Flow_Node` CFG + CSR edges, cross-file declaration merging, import/re-export/`export *` alias linker, frozen read-only boundary. |
| `mimir_check:types` | 32-bit `Type_Id` SoA type store, 24B `Type_Header`, intrinsic singletons `0..23`, canonical union/intersection interning, composable `Type_Mapper`, 8-byte bit-packed `Relation_Cache` (all 5 relations), cycle-safe AI `type_to_string`. |
| `mimir_check:program` | Deterministic multi-file `Program` driver wiring `tsconfig` + `resolver` + `libs` + `binder` (disk or zero-disk `Memory_File` VFS). |
| `mimir_check:checker` | Isolated per-worker VM-arena checker, O(1) zero-seed layered interner, coinductive structural `Relater` + empirical variance + 4-level mismatch paths, full CFA narrowing (`flowmemo`, loops, closures, destructured unions, TS 5.5 inferred predicates, evolving arrays), type-level algebra (`keyof`/`T[K]`/mapped/conditional/template-literals/variadic tuples + 1000-step tail loop + complexity caps), 2-pass bidirectional generic inference (`NoInfer`/`<const T>`/reverse-mapped/template/`infermemo`), 2-phase overloads, polymorphic `this`/`ThisType<T>`, and zero-lock multi-threaded **FENNEL** pool (`check_program_parallel`). |

## Build, Verification & Benchmarks

```bash
make check               # Strict odin check across all 35 packages (-vet*, -strict-style, -disallow-do, -warnings-as-errors)
make test                # All package tests with ODIN_TEST_FAIL_ON_BAD_MEMORY=true
make asan                # All package tests under -sanitize:address
make verify              # Full gate: check + test + asan
make bench               # Run -o:speed benchmarks under bench/

# Scope to a single package, group, or examples:
make check  PKG=parser
make test   PKG=semantic
make asan   PKG=arena
make verify PKG=core
make verify PKG=check
make verify PKG=css
make verify PKG=toml
make verify PKG=json
make verify PKG=md
make verify PKG=xml
make verify PKG=html
make verify PKG=yaml
make verify PKG=svelte
make verify PKG=examples
make bench  PKG=check    # Also: PKG=css | PKG=json | PKG=md | PKG=xml | PKG=html | PKG=yaml | PKG=svelte
```

## Verified ARM64 Performance (Raspberry Pi 5)

### TypeScript Typechecker (`mimir_check`) vs Official Microsoft `tsgo 7.1.0-dev` (Go 1.26, Cold CLI from Disk)

| Workload (Strict TS + Official `lib.es2022.d.ts`, 0 Diags) | `tsgo 7.1.0-dev` (Go 1.26) | `mimir` (Odin `-o:speed`, 4T FENNEL) | Speedup vs `tsgo` | Peak RSS |
|---|---|---|---|---|
| **100 files** (`10.5k LOC`, 157 total incl. libs) | `95.2 ms` median (`84.9 ms` best) | **`30.0 ms`** median (`29.9 ms` best; check `9.5 ms`) | **3.17× faster** | **21.6 MiB** vs `44.5 MiB` (**2.06× less**) |
| **500 files** (`52.9k LOC`, 557 total incl. libs) | `353.0 ms` median (`336.4 ms` best) | **`114.1 ms`** median (`111.9 ms` best; check `39.2 ms`) | **3.09× faster** | **75.2 MiB** vs `113.5 MiB` (**1.51× less**) |

- **Verification gate (`make verify PKG=check`):** **122 / 122** test suites across all 7 `packages/check/` packages green under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` + AddressSanitizer (0 leaks), incl. 1/2/4-worker FENNEL parity, memory-budget resets, real official `es5`+`es2015`+`es2022`+`dom.generated.d.ts`, type-bomb suite, 55 malformed recovery snippets, and 150 seeded fuzz programs.

### JS/TS vs Oxc `0.139.0` (fat-LTO, **34 : 0** Sweep)

| Layer | Head-to-Head vs Oxc `0.139.0` | Peak / Representative Throughput | Conformance Gate |
|---|---|---|---|
| **Lexer** (`mimir:lexer`) | **10 : 0** (5:0 Pull + 5:0 Collect) | Up to **291 MB/s** | Oxc lexer diagnostics, keywords, CRLF templates, module goal |
| **Parser** (`mimir:parser`) | **18 : 0** (JS + TS + comments + tokens) | **98 MB/s** (`realistic_js`), **92 MB/s** (`realistic_ts`) | **110/110** Oxc JS pass, **87/87** TS pass, **185/185** TS fail |
| **Semantic & E2E** (`mimir:semantic` + `cfg`) | **6 : 0** (JS + TS + CFG) | Up to **142 MB/s** (**1.46×** vs Oxc) | **43/43** CFG, **302/302** semantic, **197/197** pass, 0 leaks, ASan clean |

### Modern CSS vs Rust `cssparser v0.37.0` & `lightningcss v1.0.0-alpha.72` (fat-LTO, **21 : 0** Sweep)

| Layer | Head-to-Head Speedup | Conformance & Hardening Gate |
|---|---|---|
| **Lexer** (`mimir_css:lexer`) | **1.48× – 1.92×** vs `cssparser v0.37.0` | CSS Syntax L3 escapes, NEON SIMD, contextual modes, 0 leaks |
| **Parser** (`mimir_css:parser`) | **2.02× – 4.38×** vs `lightningcss v1.0.0-alpha.72` | Biome `ok/` **181/181** pure CSS (100%), `error/` **150/150** safe recovery, **1,200-case** deterministic fuzzer |
| **Parse + Semantic E2E** (`mimir_css:parser` + `semantic`) | **1.58× – 3.55×** vs `lightningcss` parse alone | Biome `analyze/` **215/215**, 4–32 KiB `.Static_VM` OOM suite, ASan clean |

### Standalone Data, Markup & Polyglot SFC Engines

| Engine | Peak / Representative Throughput | Head-to-Head / Pipeline Highlights | Conformance & Hardening Gate |
|---|---|---|---|
| **JSON / JSONC** (`mimir_json`) | Up to **561 MB/s** | **2.2×–4.1×** vs `serde_json`, **1.8×–2.3×** vs `simd-json` borrowed, **3.6×–6.1×** vs `jsonc-parser` | `JSONTestSuite` **95/95 `y_*`**, **188/188 `n_*`**, **35/35 `i_*`**, 0 leaks, ASan clean |
| **Markdown** (`mimir_md`) | **96 – 159 MB/s** | NEON-SIMD single-arena block + inline pipeline | **655/655** CommonMark 0.31.2 spec tests, GFM + Frontmatter + fuzzer, ASan clean |
| **XML 1.0 + NS** (`mimir_xml`) | **153 – 476 MB/s** | **5 : 0** sweep vs Rust `roxmltree 0.21.1` fat-LTO (**1.30×–2.64×**) | XML 1.0 Fifth Ed + Namespaces 1.0, `allow_fragment` MD handoff, XXE/DoS guards, ASan clean |
| **HTML5** (`mimir_html`) | **76 – 344 MB/s** parse / **186 – 456 MB/s** tokenize / **77 MB/s** polyglot E2E | Zero-copy `<script>`/`<style>`/`style=""` cross-engine pipeline | **6,820/6,820** `html5lib-tests`, **86/86** Biome HTML `ok/`, SVG/MathML, template hooks, ASan clean |
| **YAML 1.2.2** (`mimir_yaml`) | **59 – 217 MB/s** | **15× – 41×** vs C `libyaml` | **402/402** `yaml-test-suite`, **126/126** Biome YAML, billion-laughs/cycle guards, ASan clean |
| **Svelte 5.61.1 SFC** (`mimir_svelte`) | **55.5 – 64.4 MB/s** polyglot parse / **28.8 – 32.7 MB/s** polyglot E2E / **635 MB/s** malformed recovery | Full Svelte + TS + CSS parse + TS Semantic + 18 Runes + CSS Semantic + Scoped CSS Matcher | **32/32** `svelte@5.61.1` `parser-modern/samples`, **129/131** Biome `ok/svelte` (+2 strict JS-invalid rejects), **60/60** Biome `error/svelte`, **600/600** PRNG fuzz, **10/10** 4–64 KiB `.Static_VM` OOM, ASan clean |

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

```odin
// Svelte 5.61.1 SFC + standalone .svelte.ts module
sv_sf, _  := source.from_string(span.SOURCE_ID_FIRST, "App.svelte", svelte_src, {})
sv_parse  := svelte.parse(&a, &sv_sf, &bag)                  // SFC + <script> TS + <style> CSS + inline style=""
sv_sem    := svelte.analyze(&a, sv_parse.doc, &sv_sf, &bag)  // Unified scopes + 18 runes + $store + Scoped CSS Matcher
mod_sem   := svelte.analyze_svelte_module(&a, &mod_sf, &bag) // Standalone .svelte.ts / .svelte.js runes analysis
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
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Package DAGs (28 packages: JS/TS, CSS, Svelte 5.61.1, TOML, JSON/JSONC, Markdown, XML, HTML5, YAML), memory/ASan contracts, AST invariants, diagnostics (`H5000..=H5299` Svelte, `M7001..M7999` standalone, `C8001..C8999` CSS), platform hooks, and completed roadmap.
- [docs/CSS_MODERN_FEATURES.md](docs/CSS_MODERN_FEATURES.md) — 2023–2026 modern CSS syntax, `@`-rules, selectors, functions, values, and parser impact matrix.
- [docs/SVELTE_MODERN_SYNTAX.md](docs/SVELTE_MODERN_SYNTAX.md) — 2025–2026 `svelte@5.61.1` modern SFC syntax, runes, grammar traps, loose recovery, and parser specification.
- [AGENTS.md](AGENTS.md) — Engineering standards, testing discipline, and Git workflow.
- [.agents/skills/odin-modern/SKILL.md](.agents/skills/odin-modern/SKILL.md) — Compiler-verified Odin `dev-2026-12` flags and stdlib runbook.
