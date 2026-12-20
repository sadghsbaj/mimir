---
name: mimir
description: >-
  High-signal reference for operating the Mimir CLI (`mimir`), `mimir.toml`, and
  Mimir's TypeScript/JavaScript/JSX/TSX/Svelte/Astro typechecker. Use whenever
  initializing, configuring, validating, or running `mimir`, `mimir.toml`,
  `mimir check`, `mimir validate`, `mimir init`, `mimir schema`, or `mimir skill`.
---

# Mimir CLI & Configuration Runbook

## 1. Core Contracts (Non-Negotiable)

- **100% explicit, fail-fast, zero silent runtime defaults:** `mimir.toml` is strictly required for `validate` and `check`. Every required key in an enabled section must be specified; unknown sections or keys fail immediately.
- **Modular opt-in sections:** `[workspace]` is always required. `[check]` is optional and only required when running `mimir check`.
- **`.mimir/` is version-controlled:** Holds project assets/plugins (`mimir init` creates `.mimir/` with no `.gitignore` inside). **NEVER** add `.mimir/` to `.gitignore`.
- **AI-first deterministic output:**
  - Default `stdout`: ultra-compact single-line diagnostics (or `ok: ...` summary).
  - Optional `--json`: strict RFC 8259 minified JSONL on `stdout` (`mimir check --json` emits empty `stdout` on 0 diagnostics; `mimir validate --json` emits `{"ok":true,"config":"..."}` on valid config).
  - CLI usage errors, missing config/section, and I/O errors always write to `stderr`.
- **Implemented scope only:** Only `check`, `validate`, `init`, `schema`, `skill`, `version`, and `help` exist. Do not invent or assume unimplemented commands or config sections (`fmt`, `lint`, `build`, `test`).

## 2. Commands & Exit Codes

| Command | Summary |
|---|---|
| `mimir init [--force] [--template <path>]` | Validate template, copy verbatim to `./mimir.toml`, create `.mimir/`. |
| `mimir validate [--config <path>] [--json]` | Strictly validate `mimir.toml` (never walks workspace or loads TS libs). |
| `mimir schema [section]` | Print strict `mimir.toml` schema (`workspace`, `check`, `overrides`, or omit for all). |
| `mimir check [paths...] [--config <path>] [--threads <N>] [--json]` | Type-check JS/TS/JSX/TSX/Svelte/Astro (`--threads`: `0..=256`, `0 = auto`; use `--` before paths starting with `-`). |
| `mimir skill [sync] [--dir <path>]` | Install or update this embedded skill in `<dir>/mimir` (default `<dir>`: `.agents/skills`). Never touches sibling skills or untracked user files. |
| `mimir version` / `-V` / `--version` | Print `mimir <version> (<os>/<arch>)`. |
| `mimir help [command]` / `-h` / `--help` | Print top-level or per-command usage and flags. |

| Exit Code | Meaning |
|---|---|
| `0` | Success (no errors; `mimir check` may still print warnings when `warnings_as_errors = false`). |
| `1` | Diagnostics or validation errors (type/syntax/framework errors, or invalid/oversized `mimir.toml`). |
| `2` | CLI usage error, missing `mimir.toml`, missing `[check]` section, missing target path/`tsconfig`/`lib_dir`, or missing/invalid/existing template during `init`. |
| `3` | I/O or internal error (filesystem read/write failure, OOM). |

## 3. Standard Agent Recipes

### New Project Setup
```bash
mimir init                    # Copies central template -> ./mimir.toml and creates ./.mimir/
mimir schema                  # Inspect exact allowed sections and required keys
# Edit mimir.toml to match project dialects (tsconfig, svelte, astro, jsx, overrides)
mimir validate                # Verify strict schema compliance (exit 0)
```

### Discovering Exact Schema Before Editing `mimir.toml`
```bash
mimir schema                  # Full schema: [workspace], [check], [[overrides]]
mimir schema check            # Single section schema
mimir schema overrides        # Override table rules
```

### Checking & Fixing Diagnostics
```bash
mimir check                   # Compact single-line diagnostics on stdout
mimir check src/app.ts        # Check specific file(s) or directory(s)
mimir check --json            # Machine-readable RFC 8259 JSONL on stdout
mimir check --threads 4       # Override workspace.threads for this run
```

### Updating Skill After Upgrading `mimir`
```bash
mimir skill sync                      # Syncs into .agents/skills/mimir (idempotent)
mimir skill sync --dir .claude/skills # Syncs into custom skills directory
```

## 4. Detailed References

- [Configuration & Schema Reference](./references/config.md): `mimir.toml` discovery, complete field schema, glob and `.gitignore` rules, working examples, `mimir init` template contract, `X9101..X9113` config diagnostics.
- [Typechecker & Diagnostics Reference](./references/check.md): `mimir check` target-resolution modes, TS stdlib lookup order, Svelte/Astro/JSX multi-host checking & overrides, exact compact and JSONL diagnostic formats, code domain prefixes.
