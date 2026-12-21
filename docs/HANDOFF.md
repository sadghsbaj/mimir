# Mimir Project Handoff (`docs/HANDOFF.md`)

**Date:** 2026-12-21
**HEAD Reference:** `cb0c31c` (`main` on private GitHub repo `sadghsbaj/mimir`)
**Scale:** ~424k LOC across 65 Odin packages (`dev-2026-12`, strict `-vet -strict-style -warnings-as-errors`)

---

## 1. Host Topology & Pi 5 Directory Migration Checklist

### Active Hosts (Bidirectional SSH)
| Host | Hardware | Target Repo Path | Installed Binary & Templates |
| --- | --- | --- | --- |
| **Fedora 43** (`fedora`) | Ryzen 5 7600 (6P/12L x86_64, 30.5 GiB RAM) | `/home/colin/Main/01_programming/01_projects/01_current_projects/mimir` | `/home/colin/.local/bin/mimir`, `/home/colin/.config/mimir/` |
| **Pi 5** (`pi5` / `raspiserver`) | ARM64 Linux (4C/4L, 7.8 GiB RAM) | **New:** `/home/Schaefer/apps/mimir` *(migrating from `/home/Schaefer/lab/fast-lint`)* | `/home/Schaefer/.local/bin/mimir`, `/home/Schaefer/.config/mimir/` |

### Exact Places Referencing `/home/Schaefer/lab/fast-lint` (Action Items After Migration)

1. **Fedora benchmark peer config (outside Git — MUST update for cross-machine benchmarks):**
   - File on Fedora: `~/.config/mimir/bench-hosts.json` (currently has `"repo": "/home/Schaefer/lab/fast-lint"`).
   - Update on Fedora:
     ```bash
     python3 bench/suite/runner.py init-host \
       --self-id ryzen5-7600-x86_64 \
       --peer-id pi5-arm64 \
       --peer-ssh pi5 \
       --peer-repo /home/Schaefer/apps/mimir
     ```
   - Pi 5's `~/.config/mimir/bench-hosts.json` already points to Fedora's correct path (`/home/colin/Main/01_programming/01_projects/01_current_projects/mimir`) and needs no change.
   - Verify with `make bench-doctor` on both hosts.

2. **7 Odin test files with hardcoded worktree fallback paths to `references/` (inside Git):**
   - `packages/astro/astro_test.odin:895`
   - `packages/astro/fuzz_test.odin:305`
   - `packages/check/astro/check_test.odin:750`
   - `packages/check/astro/lower_test.odin:436`
   - `packages/check/binder/binder_test.odin:782`
   - `packages/check/checker/algebra_test.odin:75`
   - `packages/lint/unused/unused_test.odin:1003`
   - *Recommended cleanup:* Replace `/home/Schaefer/lab/fast-lint/...` fallbacks with portable `MIMIR_REFERENCES_DIR` env lookup + relative `references/...` / repo-root discovery (no user-specific absolute paths).

3. **2 Odin compiler fallback paths (harmless if `odin` is in `PATH`, worth making `$HOME`-relative):**
   - `packages/lint/plugin/cache.odin:321` (`FALLBACK :: "/home/Schaefer/.local/bin/odin"`)
   - `scripts/common.sh:14-17` (`/home/Schaefer/.local/bin/odin`)

4. **Gitignored `references/` directory (for benchmarks & optional conformance tests):**
   - Not tracked in Git (`.gitignore`). After cloning into `~/apps/mimir`, either move/copy `references/` from the old checkout or re-fetch via `make refs REFS=all`.

5. **Path-independent items (require NO changes):**
   - `~/.local/bin/mimir` and `~/.config/mimir/{mimir.toml,fmt/css-order.toml,fmt/import-order.toml}`
   - `~/.cache/mimir-bench/` (benchmark fixtures, compiled competitor drivers, and tar-sync work dir)
   - `Makefile`, `scripts/build.sh`, `scripts/check.sh`, `scripts/test.sh`, `scripts/asan.sh` (all relative to repo root).

---

## 2. Current Project Status (What Is Built & Verified)

### Core & Multi-Format Frontends (`packages/core/*`, `packages/*`)
- **JS/TS/JSX/TSX compiler core:** `arena` (VM growing arenas + scratch arenas), `span`, `source`, `str` (layered O(1) interner), `diag` (AI-first token-efficient diagnostic codes + byte spans + `exp`/`got`/`hint`/`fix`), `syntax`, `ecmascript`, `lexer`, `ast`, `parser`, `semantic`, `cfg`, `regex`, `batch`.
- **Web & Data Formats:** `css` (+ `css/props`: 816-property W3C/CSS4/Interop 2025–2026 SSOT, 12 groups, 55 subgroups, 171 shorthands, zero-alloc verified), `html`, `svelte` (Svelte 5 + 5.56/5.57 `{const}`/`{let}` template declarations), `astro`, `json` (JSON/JSONC/JSON5), `toml`, `yaml`, `xml`, `md`, `workspace`.

### Typechecker (`packages/check/*` -> `mimir check`)
- Full TypeScript typechecker (`types`, `tsconfig`, `resolver`, `libs`, `program`, `binder`, `checker`) + `svelte` and `astro` SFC lowering/checking.
- **Verified against real `create-vite` (`svelte-ts`) + Svelte 5.62 + real `lib.dom.d.ts`:**
  - Solution-style `tsconfig.json` `references` (`tsc -b` style) supported automatically.
  - `skip_lib_check = true` suppresses `.d.ts` diagnostics in `node_modules/` and skips wasted diagnostic constraint checks on lib `.d.ts` files.
  - 2-phase `.Members_Resolving` / `.Members_Resolved` + transitive `pending_heritage_merges` + deferred constraint checks + cache-poisoning guard (fixes mutually recursive DOM interfaces like `Element` <-> `HTMLElement` <-> `HTMLInputElement`).
  - Virtual `<mimir-*>` ambient preludes yield to real `node_modules` declarations in linker Pass 3b.
  - Structural `Indexed_Access` subtyping (`S[K1] <: T[K2]`), Svelte 5.62 `mount(App, { target })`, and tag-typed `use:action` & `{@attach}` (`<input use:autofocus />` -> `HTMLInputElement`, `<div use:autofocus />` -> `E[T3132]`).

### Formatter (`packages/fmt/*` -> `mimir fmt`)
- Unified Wadler-Lindig Doc IR (`packages/fmt/ir`) with scratch-arena hot-path reuse (massively outperforms Biome / oxfmt / LightningCSS / serde_json).
- Covers **JS/TS/JSX/TSX, CSS, HTML, Svelte, Astro, JSON, TOML, YAML, XML, Markdown**.
- **Explicit, cascade-safe & side-effect-safe sorting:**
  - `.mimir/fmt/css-order.toml` (816 logical CSS properties, cascade-safe shorthand/longhand & logical/physical barrier preservation).
  - `.mimir/fmt/import-order.toml` (JS/TS import grouping & sorting, side-effect barriers preserved).
  - Self-verifying `# mimir-template-sha256:` headers + `mimir fmt order diff|sync [--merge|--reset|--dry-run|--yes]` + non-fatal `notice[X9201]` drift notifications.
- **Recent ergonomics polish (`cb0c31c`):**
  - JS/TS: Symmetrical breaking for equal-precedence `&&`/`||`/`??`/binary chains, `return (...)` / `throw (...)` parens when multi-line, single-arg & trailing-callback argument hugging (`arr.sort((a, b) => { ... })`, `fn({ ... })`, `addEventListener("click", (e) => { ... })`).
  - HTML/Svelte/Astro: Boundary newline trimming for collapsed UI (`<button>Add</button>`) and standalone inline elements (`<span>...</span>`) while keeping prose CSS-safe; uniform blank-line preservation (0 -> 0, >=1 -> 1) across all siblings; uniform self-closing void elements (`<input ... />`, `<br />`).
  - CSS: `line_width`-based selector lists (short lists single-line, long lists symmetrical 1 selector per line, own-line post-comma comments preserved); non-empty rules always multi-line.

### Linter (`packages/lint/*` -> `mimir lint`)
- **Strict-by-default, zero presets** (disable individual rules explicitly in `[lint.rules]` / `[[overrides]]`).
- **89 built-in rules:**
  - Core JS/TS Correctness, Security, Suspicious, Performance (`X10xxx`..`X12xxx`, incl. `no-non-null-assertion`, `prefer-const` [Svelte-5-rune-safe], `no-console`, `explicit-function-return-type`, `no-invalid-remove-event-listener`, `throw-new-error`, `prefer-node-protocol`, `no-useless-promise-resolve-reject`).
  - Web: HTML, CSS, Astro, and **17 Svelte 5 rules** (`X14401..X14417`, covering `no-class-directive`, `no-use-action`, `no-legacy-context`, `no-document-query`, `no-const-tag`, `no-reactive-template-const`, `require-rune-in-template-let`, `no-event-directive`, `no-let-directive`, `no-script-context-module` [`.Safe` fix], `no-legacy-slots`, `no-svelte-component`, `no-svelte-self`, `no-legacy-options`).
  - **Type-Aware (`ts/*`, `X15xxx`):** Enabled by default (`type_aware = true`), wired into `--fix` & `--fix-unsafe` multi-pass convergence.
  - **Zero-FP Typos (`X16001`):** `.Safe` fix in comments, `.Suggestion` on identifiers.
  - **State-of-the-Art Knip (`unused/*`, `X17001..X17005`):** Project-wide unused files, exports, types, dependencies, devDependencies — follows solution-style `tsconfig.json` `references`, JSONC, array `extends`, and `compilerOptions.types`.
  - **Native Odin Plugins (`core:dynlib`, C-ABI v1, `X18xxx`):** Auto-compiled with SHA-256 cache, `[lint.rules]` `plugin/*` & `plugin/<name>` overrides, fail-fast `X17101` for unregistered `.odin` files in `.mimir/plugins/` (`*_test.odin` exempted), `#load`-locked 13-dialect contract test against `skills/mimir/references/plugins.md`.

### Config, CLI & Embedded Agent Skills (`packages/config`, `packages/cli`, `templates/`, `skills/`)
- Explicit fail-fast `mimir.toml` (zero hidden magic defaults).
- Commands: `mimir init`, `mimir validate`, `mimir check`, `mimir fmt`, `mimir fmt order diff|sync`, `mimir lint`, `mimir skill [sync] [--no-odin]`, `mimir version`.
- `mimir skill` / `mimir skill sync` non-destructively writes `.agents/skills/mimir/` **and** `.agents/skills/odin-modern/` (preserving any existing user-authored `odin*` skill).

### Unified Benchmark Suite (`bench/suite/`)
- 15 cross-machine suites (`core`, `check`, `svelte`, `svelte-check`, `astro`, `astro-check`, `css`, `html`, `json`, `yaml`, `xml`, `md`, `toml`, `fmt`, `lint`), interleaved A/B execution, `os.wait4` Peak RSS, baseline regression gate.
- `SUITE=lint` swept 22/22 cases across Ryzen & Pi 5 (1.84x–2.91x vs `oxlint`, 43x–71x vs `Biome`, 5.2x–7.0x vs Rust `typos`).

---

## 3. Critical Engineering & Operational Lessons Learned

1. **Pi 5 RAM / Hardware Watchdog Safety (CRITICAL):**
   - Pi 5 has 7.8 GiB RAM, 4 GiB zram swap, and a 30 s BCM hardware watchdog (`RuntimeWatchdogSec=30s`).
   - Unbounded parallel `cargo build --release` (with `lto = "thin"`, `codegen-units = 1`) causes zram thrashing and a hard watchdog reboot (`0x20`).
   - **Rule:** ALWAYS run Rust release builds on Pi 5 with `CARGO_BUILD_JOBS=1` (now enforced automatically in `bench/suite/runner.py` for hosts with `<= 12 GiB` RAM). Benchmarks themselves stay 100% unthrottled.
2. **Odin `dev-2026-12` Standards & Performance Patterns:**
   - Always consult `.agents/skills/odin-modern/SKILL.md`, `references/dev-2026-12.md`, and `references/perf-patterns.md` before writing/refactoring Odin code.
   - Core speed levers that produced our wins: scratch-arena reuse across files/passes, flat direct-indexed pools, zero-copy source slices, layered O(1) interners, skipping diagnostic-only work when `c.diags == nil`.
   - Always verify with `make check`, `make test PKG=...`, `make asan PKG=...`, and `darwin_arm64` cross-check before pushing.
3. **Real-World Testing Beats Synthetic Tests Alone:**
   - Testing on a real `create-vite` (`svelte-ts`) + Svelte 5.62 project with real `node_modules` & `lib.dom.d.ts` caught high-impact edge cases (solution `tsconfig`, `skip_lib_check`, mutually recursive DOM heritage freezing, `ts/*` auto-fix wiring, formatter ergonomics) that isolated synthetic tests missed. Repeat this real-world validation loop after every major subsystem.
4. **Non-Negotiable Product & Collaboration Rules (`AGENTS.md`):**
   - **Chat language:** German (warm, honest, concise, technically precise). **Repo/Code/Docs/Commits:** English.
   - **AI-Agent-First:** High-signal, compact docs & diagnostics; zero prose fluff; explicit, predictable, zero-magic APIs & configs; no presets.
   - **Parallelism:** Actively orchestrate independent subagents in isolated `branch` worktrees when work splits cleanly across disjoint files/packages.
   - **Shell hygiene:** Avoid destructive/approval-triggering commands (`rm`, `cp`, `mv`, `sudo`); use `install -m 755` for installing `bin/mimir`.

---

## 4. Backlog & Future Roadmap (Not Yet Built)

### Immediate Post-Migration Hygiene (Small, High Value)
- [ ] Update Fedora `~/.config/mimir/bench-hosts.json` to `/home/Schaefer/apps/mimir` and verify `make bench-doctor`.
- [ ] Replace the 7 hardcoded `/home/Schaefer/lab/fast-lint/...` test fallback paths and 2 `/home/Schaefer/.local/bin/odin` fallbacks with portable relative / `$HOME` / `MIMIR_REFERENCES_DIR` lookup.
- [ ] Re-run real-world validation on the Svelte 5 test project for `mimir check` (`e2c5b99`) and `mimir fmt` (`cb0c31c`).
- [ ] Refresh per-host benchmark baselines (`bench/baselines/*.json`) after the recent `check`, `fmt`, and `lint` upgrades.

### Planned Major Subsystems
1. **Lean Testing Framework (`mimir test`):**
   - Ultra-fast native test runner for JS/TS/Svelte projects combining:
     - **Unit / integration tests**
     - **Mutation testing** (built directly on Mimir's fast AST + incremental re-run architecture)
     - **Fuzzing / property-based testing**
   - Consider `mimir plugin test` to run `.mimir/plugins/*_test.odin` cleanly with one command.
2. **Bundler / Build Pipeline (`mimir build`):**
   - High-performance JS/TS/CSS/Svelte/Astro transform, tree-shaking, and bundling built on Mimir's arena AST, module resolver, and semantic/unused graph.
3. **Additional Frameworks & Ecosystem Extensions:**
   - **Vue SFC (`.vue`)** parsing, formatting, linting, and typechecking (architecture already designed for dialect extensibility).
   - **Watch / Daemon / Incremental Cache / LSP** (evaluate only when multi-thousand-file repos make cold-CLI latency noticeable; currently 100-file full lint+type-aware runs in ~49 ms on Pi 5).
   - **Config-format linting** (JSON/TOML/YAML/XML/Markdown structural lint rules if needed later).
