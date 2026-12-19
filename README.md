# mimir

Compiler and language-tooling foundation in **Odin** (`dev-2026-12`).  
Arena-allocated, zero-copy source slices, explicit allocators, and structured diagnostics across JavaScript, TypeScript, CSS, Svelte 5, HTML, and common data/markup formats.

## Packages (35 workspace packages)

| Path | Collection / Package | Scope |
|---|---|---|
| `packages/core/` | `-collection:mimir=packages/core` | 14 JS/TS core packages: arena, span, str, source, diag, syntax, ast, ecmascript, regex, lexer, parser, cfg, semantic, batch |
| `packages/check/` | `-collection:mimir_check=packages/check` | 7 TypeScript typechecker packages: tsconfig, libs, resolver, binder, types, program, checker |
| `packages/css/` | `-collection:mimir_css=packages/css` | 7 CSS packages: syntax, lexer, ast, parser, values, semantic, batch |
| `packages/svelte/` | `mimir_svelte` | Svelte 5 SFC + `.svelte.ts` parser, runes, scopes, and scoped CSS matcher |
| `packages/html/` | `mimir_html` | HTML5 tokenizer & parser with embedded `<script>`/`<style>` section extraction |
| `packages/json/` | `mimir_json` | JSON / JSONC parser and query API |
| `packages/toml/` | `mimir_toml` | TOML v1.0 parser and query API |
| `packages/yaml/` | `mimir_yaml` | YAML 1.2.2 Core Schema parser and query API |
| `packages/md/` | `mimir_md` | CommonMark 0.31.2 + GFM + frontmatter parser and HTML renderer |
| `packages/xml/` | `mimir_xml` | XML 1.0 + Namespaces 1.0 parser |

## Commands

```bash
make check               # strict odin check across all 35 packages
make test                # run unit/conformance/fuzz tests (bad-memory fail gate)
make asan                # run tests under AddressSanitizer
make verify              # check + test + asan
make bench               # run -o:speed benchmark suites under bench/

# Scope any target to a package or group:
make verify PKG=check
make bench  PKG=svelte

# Optional reference repos (gitignored under references/) & tsgo comparison:
make refs REFS=check     # sparse-fetch pinned TypeScript / tsgo / tsrs refs (or REFS=all / --list)
make bench-tsgo          # cold-CLI Mimir vs tsgo benchmark (--files 100,500)
```

## Minimal Example

```odin
a: arena.Arena
_ = arena.init(&a)
defer arena.destroy(&a)

bag: diag.Diag_Bag
_ = diag.bag_init(&bag, {}, arena.allocator(&a))

desc, _ := source.descriptor_from_path("app.ts")
sf, _   := source.from_string(span.SOURCE_ID_FIRST, "app.ts", src, desc)

parsed := parser.parse(&a, &sf, &bag)
sem    := semantic.analyze(&a, parsed.program, &bag)
```

More runnable examples (mini JS/CSS linters, TS stripper, formatter, minifier, Svelte adapter) live in [examples/](examples/).

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — package DAGs, memory/ASan contracts, AST & diagnostic layout
- [docs/CSS_MODERN_FEATURES.md](docs/CSS_MODERN_FEATURES.md) — modern CSS syntax coverage
- [docs/SVELTE_MODERN_SYNTAX.md](docs/SVELTE_MODERN_SYNTAX.md) — Svelte 5 syntax & runes coverage
- [AGENTS.md](AGENTS.md) — project conventions and git workflow
