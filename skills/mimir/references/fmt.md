# Mimir Formatter Reference (`mimir fmt`)

## 1. Preconditions, Modes & Flags

```bash
mimir fmt [paths...] [--check] [--write] [--diff] [--stdin <filename>] [--config <path>] [--threads <N>] [--json]
```

- Requires a valid `mimir.toml` containing a `[fmt]` section (missing config or missing `[fmt]` exits `2` on `stderr`).
- **Execution modes (mutually exclusive — combining any two exits `2`):**
  - `--write` (default when omitted): formats changed files in place, skipping unchanged files so `mtime` is preserved. Prints `ok: formatted <N> files (<C> changed, <U> unchanged)` (omitted with `--json`).
  - `--check`: never writes disk. Emits `F6006` (`fmt.not_formatted`) for each unformatted file (plus any parse errors) and exits `1`; prints `ok: checked <N> files (all formatted)` (omitted with `--json`) and exits `0` when all files are already formatted.
  - `--diff`: never writes disk. Emits line-level unified diff (`--- a/<path>`, `+++ b/<path>`, `@@ ... @@`) for each changed file and exits `1`; exits `0` when no files changed.
- **Input & control flags:**
  - `--stdin <filename>`: reads source from `stdin`, infers dialect and `[[overrides]]` from `<filename>` (cannot be combined with positional `[paths...]`; unsupported extension exits `2`). In default/`--write` mode, writes formatted output to `stdout`; honors `--check` and `--diff`.
  - `--config <path>`: explicit `mimir.toml` path (skips upward discovery).
  - `--threads <N>`: worker threads (`0..=256`; `0 = auto`, capped at `min(files, clamp(cores, 1, 8))`).
  - `--json`: emits strict RFC 8259 minified JSONL diagnostics on `stdout` (same schema as `mimir check --json`).
  - `--`: ends flag parsing so subsequent positional paths starting with `-` are treated as file paths.

## 2. Target Resolution & Safety Guarantees

- **Positional `[paths...]`:** resolved relative to `cwd` (missing path fails fast with exit `2`). Directories are walked honoring `[workspace].ignore` and `respect_gitignore` (not `workspace.include`). Filtered to the 19 supported dialects, deduplicated, and sorted lexicographically.
- **Workspace mode (no positional paths):** walks `<project_root>` using `[workspace]` (`include`, `ignore`, `respect_gitignore`) and filters to the 19 supported dialects.
- **Per-file `[[overrides]]`:** `[overrides.fmt]` rules apply in declaration order against `/`-normalized project-root-relative paths; later matching rules win per overridden key.
- **Syntax-error safety:** files with syntax errors are **never** modified on disk. Parse diagnostics are emitted to `stdout` and `mimir fmt` exits `1`.
- **Comment preservation & idempotency:** formatting preserves 100% of comments (guarded by `F6003`) and is strictly idempotent (`fmt(fmt(x)) == fmt(x)`).

## 3. Supported Dialects (19 Formats)

| Category | Extensions | Notes |
|---|---|---|
| JavaScript | `.js`, `.mjs`, `.cjs`, `.jsx` | `.js`/`.mjs`/`.jsx` parsed as ES Module; `.cjs` as Script. |
| TypeScript | `.ts`, `.mts`, `.cts`, `.tsx`, `.d.ts`, `.d.mts`, `.d.cts` | `.ts`/`.mts`/`.tsx`/`.d.*` as Module; `.cts` as Script. |
| Frameworks | `.svelte`, `.astro` | Svelte 5 runes/snippets + Astro frontmatter/directives. |
| Web / Styles | `.html`, `.htm`, `.css` | HTML5 + modern CSS (CSS Modules, Tailwind v4, scoped CSS). |
| Data / Config | `.json`, `.jsonc`, `.toml`, `.yaml`, `.yml`, `.xml` | Strict JSON never emits trailing commas; YAML always uses spaces per YAML 1.2; XML preserves `xml:space="preserve"`, CDATA, PIs. |
| Docs | `.md`, `.markdown` | CommonMark + GFM tables, YAML/TOML frontmatter, fenced code blocks. |

## 4. Recursive Embedded Formatting

Host formats automatically delegate embedded blocks to Mimir's real language formatters (depth-bounded at `4`; broken embedded blocks fall back safely to verbatim without corrupting the host file):

- **HTML (`.html`, `.htm`):** `<script>` (JS/TS/JSON) and `<style>` (CSS) with indent-adjusted `line_width`.
- **Svelte 5 (`.svelte`):** `<script>` (JS/TS), `<style>` (CSS), and template `{expr}` / `{@const}` expressions.
- **Astro (`.astro`):** `---` frontmatter (TS/TSX), `<script>`, and `<style>` (CSS).
- **Markdown (`.md`, `.markdown`):** YAML/TOML frontmatter (`---`/`+++`) and fenced code blocks (`js`, `ts`, `jsx`, `tsx`, `css`, `html`, `json`, `jsonc`, `toml`, `yaml`, `xml`, `svelte`, `astro`).

## 5. HTML Whitespace Sensitivity & Ignore Directives

### `html_whitespace` Modes (HTML / Svelte / Astro)
- `"css"` (default): respects CSS `display` semantics (breaks freely around block elements, hugs tags around inline elements to avoid introducing visual spaces).
- `"strict"`: treats all elements as whitespace-sensitive (never inserts or removes significant boundary spaces).
- `"ignore"`: treats all whitespace around tags as insignificant (maximum line-wrapping freedom).
- `<pre>`, `<textarea>`, and Astro `is:raw` subtrees are always preserved verbatim.

### `mimir-fmt-ignore` Directive
Place `mimir-fmt-ignore` as a standalone token in a leading comment to preserve the immediately following statement, declaration, rule, element, or block verbatim:
- JS/TS/JSONC: `// mimir-fmt-ignore` or `/* mimir-fmt-ignore */`
- CSS: `/* mimir-fmt-ignore */`
- HTML/Svelte/Astro/XML/Markdown: `<!-- mimir-fmt-ignore -->`
- TOML/YAML: `# mimir-fmt-ignore`

## 6. Formatter Diagnostic Codes (`F6001..F6006`) & Exit Codes

Underlying language syntax errors emit their native domain codes (`L0xxx`, `P1xxx`, `T3xxx`, `H5xxx`, `M7xxx`, `C8xxx`). Formatter-specific codes occupy `F6001..F6006`:

| Code | Tag | Meaning |
|---|---|---|
| `F6001` | `fmt.parse_error` | Input could not be parsed or exceeded max source size; file left untouched. |
| `F6002` | `fmt.unsupported_dialect` | Unsupported file extension / dialect. |
| `F6003` | `fmt.comment_loss` | Internal comment-preservation invariant tripped; file left untouched. |
| `F6004` | `fmt.depth_limit` | Maximum AST/nesting depth exceeded. |
| `F6005` | `fmt.oom` | Out of memory during formatting. |
| `F6006` | `fmt.not_formatted` | File differs from formatted output (`--check` mode). |

| Exit Code | Meaning |
|---|---|
| `0` | Success (all files formatted cleanly, or already formatted under `--check`/`--diff`). |
| `1` | Unformatted files (`--check`/`--diff`), syntax/parse errors, or invalid `mimir.toml`. |
| `2` | CLI usage error (mutually exclusive flags, invalid `--threads`), missing `mimir.toml`, missing `[fmt]`, missing positional path, or unsupported `--stdin` dialect. |
| `3` | Filesystem I/O error or internal OOM. |
