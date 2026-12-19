# `packages/check` — Mimir TypeScript Typechecker

AI-agent-first, strict-mode-first, high-performance TypeScript typechecker in Odin (`-collection:mimir_check=packages/check`, diagnostics `T3101..T3160`).

## Package Architecture (8 Packages, Downward DAG)

- `tsconfig/` — JSONC `tsconfig.json` parser (`packages/json`), TS 5.0 array `extends`, TS 5.5 `${configDir}`, strict-first modern `Compiler_Options`, zero-regex glob matcher with extra-extension support.
- `libs/` — Built-in Core ES+DOM prelude + official `lib.*.d.ts` canonical DAG expansion (`/// <reference lib>`) & arena-cached parsed-AST reuse.
- `resolver/` — Modern `Bundler` / `Node16` / `NodeNext` / `Node10` module resolver, `package.json` conditional `exports`/`#imports`, `typesVersions`, `paths`, `rootDirs`, `@types/*` mangling, ambient wildcards, triple-slash directives, extra source extensions.
- `binder/` — Single-pass `Node_Id`-indexed parent/symbol/flow tables, 16-byte immutable `Flow_Node` CFG + CSR edges, cross-file declaration merging, import/export alias linker, frozen read-only boundary.
- `types/` — 32-bit `Type_Id` SoA type store, 24B `Type_Header`, intrinsic singletons `0..23`, canonical union/intersection interning, composable `Type_Mapper`, 8-byte bit-packed `Relation_Cache` (5 relations), cycle-safe AI `type_to_string`.
- `program/` — Deterministic multi-file `Program` driver wiring `tsconfig` + `resolver` + `libs` + `binder` (disk or zero-disk `Memory_File` VFS), with language-agnostic `Preprocess_File_Proc` and `extra_ambient_sources` hooks for embedded SFC dialects.
- `checker/` — Isolated per-worker VM-arena `Checker` with O(1) zero-seed layered interner, coinductive structural `Relater`, empirical variance, full CFA narrowing (`flowmemo`, loops, closures, destructured unions, TS 5.5 inferred predicates, evolving arrays), type-level algebra (`keyof`/`T[K]`/mapped/conditional/template-literals/variadic tuples + 1000-step tail loop + complexity caps), 2-pass bidirectional generic inference (`NoInfer`/`<const T>`/reverse-mapped/template/`infermemo`), 2-phase overloads, polymorphic `this`/`ThisType<T>`, and zero-lock multi-threaded **FENNEL** pool (`check_program_parallel`).
- `svelte/` — Native Svelte 5 typechecker (`svelte2ts` pure-TS lowering with zero JSX, embedded Svelte 5 ambient prelude for runes/snippets/components/stores/DOM events, O(log N) flat `Span_Map` + `Ignore_Range` diagnostic remapping, cross-file `.svelte` ↔ `.ts` ↔ `.svelte.ts` checking, merged `H5xxx` + `T3xxx` diagnostics).

## Verified Cold-CLI Performance vs Official `tsgo 7.1.0-dev` (Go 1.26)

- **Ryzen 5 7600 (x86_64, 6C/12T):** `100` files `10.4 ms` vs `28.3 ms` (**2.73×**), `500` files `27.3 ms` vs `93.9 ms` (**3.44×**), `1000` files `47.6 ms` vs `169.0 ms` (**3.55×**), with 20–46% lower Peak RSS.
- **Raspberry Pi 5 (ARM64, 4C):** `100` files `21.9 ms` vs `75.5 ms` (**3.45×**), `500` files `79.7 ms` vs `259.5 ms` (**3.26×**), with 36–48% lower Peak RSS.

## Verification

```bash
make verify PKG=check       # check + 170 test suites + ASan (0 leaks)
make bench  PKG=check       # -o:speed multi-file 1T vs FENNEL TS benchmark
make bench  PKG=svelte_check # -o:speed multi-file Svelte 5 check benchmark
```
