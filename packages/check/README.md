# `packages/check` — Mimir TypeScript Typechecker

AI-agent-first, strict-mode-first, high-performance TypeScript typechecker in Odin (`-collection:mimir_check=packages/check`).

## Package Architecture

- `tsconfig/` — JSONC `tsconfig.json` parser (`packages/json`), `extends` chains, `${configDir}`, modern strict `Compiler_Options`, glob matcher.
- `resolver/` — Modern `Bundler` / `Node16` / `NodeNext` module resolver, `package.json` `exports`/`imports`, `paths`, `rootDirs`, `@types/*`, triple-slash directives.
- `libs/` — Built-in core ES+DOM prelude + `lib.*.d.ts` dependency DAG loader & parsed-AST cache.
- `binder/` — Single-pass AST parent/node indexer, 16-byte `Flow_Node` CFG builder, `Check_Symbol` tables, cross-file declaration merging & import/export alias linker.
- `types/` — 32-bit `Type_Id` SoA type store, interning tables, 8-byte bit-packed relation cache, compact AI-first `type_to_string`. *(Phase 2+)*
- `checker/` — Isolated per-worker `Checker` arenas, structural `Relater`, CFA narrowing, bidirectional generic inference, parallel FENNEL pool. *(Phase 2+)*
