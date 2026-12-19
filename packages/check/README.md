# `packages/check` — Mimir TypeScript Typechecker

AI-agent-first, strict-mode-first, high-performance TypeScript typechecker in Odin (`-collection:mimir_check=packages/check`, diagnostics `T3101..T3160`).

## Package Architecture (7 Packages, Downward DAG)

- `tsconfig/` — JSONC `tsconfig.json` parser (`packages/json`), TS 5.0 array `extends`, TS 5.5 `${configDir}`, strict-first modern `Compiler_Options`, zero-regex glob matcher.
- `libs/` — Built-in Core ES+DOM prelude + official `lib.*.d.ts` canonical DAG expansion (`/// <reference lib>`) & arena-cached parsed-AST reuse.
- `resolver/` — Modern `Bundler` / `Node16` / `NodeNext` / `Node10` module resolver, `package.json` conditional `exports`/`#imports`, `typesVersions`, `paths`, `rootDirs`, `@types/*` mangling, ambient wildcards, triple-slash directives.
- `binder/` — Single-pass `Node_Id`-indexed parent/symbol/flow tables, 16-byte immutable `Flow_Node` CFG + CSR edges, cross-file declaration merging, import/export alias linker, frozen read-only boundary.
- `types/` — 32-bit `Type_Id` SoA type store, 24B `Type_Header`, intrinsic singletons `0..23`, canonical union/intersection interning, composable `Type_Mapper`, 8-byte bit-packed `Relation_Cache` (5 relations), cycle-safe AI `type_to_string`.
- `program/` — Deterministic multi-file `Program` driver wiring `tsconfig` + `resolver` + `libs` + `binder` (disk or zero-disk `Memory_File` VFS).
- `checker/` — Isolated per-worker VM-arena `Checker` with O(1) zero-seed layered interner, coinductive structural `Relater`, empirical variance, full CFA narrowing (`flowmemo`, loops, closures, destructured unions, TS 5.5 inferred predicates, evolving arrays), type-level algebra (`keyof`/`T[K]`/mapped/conditional/template-literals/variadic tuples + 1000-step tail loop + complexity caps), 2-pass bidirectional generic inference (`NoInfer`/`<const T>`/reverse-mapped/template/`infermemo`), 2-phase overloads, polymorphic `this`/`ThisType<T>`, and zero-lock multi-threaded **FENNEL** pool (`check_program_parallel`).

## Verified ARM64 Cold-CLI Performance vs Official `tsgo 7.1.0-dev` (Go 1.26)

- **100 strict TS files (`10.5k LOC` + official `lib.es2022.d.ts`, 157 total):** `30.0 ms` vs `95.2 ms` (**3.17× faster**), `21.6 MiB` vs `44.5 MiB` Peak RSS (**2.06× less RAM**).
- **500 strict TS files (`52.9k LOC` + official `lib.es2022.d.ts`, 557 total):** `114.1 ms` vs `353.0 ms` (**3.09× faster**), `75.2 MiB` vs `113.5 MiB` Peak RSS (**1.51× less RAM**).

## Verification

```bash
make verify PKG=check   # check + 122 test suites + ASan (0 leaks)
make bench  PKG=check   # -o:speed multi-file 1T vs 4T FENNEL benchmark
```
