# `mimir` — Architecture & Contract Specification

**Project:** `mimir` — High-performance, AI-agent-first **JavaScript, TypeScript (+ Typechecker), Modern CSS, Svelte 5, HTML5, Markdown, XML, JSON/JSONC, YAML & TOML** compiler & tooling foundation in **Odin** (`dev-2026-12`) — **35 workspace packages**.  
**Collections & Standalone/SFC Packages:**
- `-collection:mimir=packages/core` — 14 JS/TS core packages, L0–L6 (`import "mimir:span"`, `import "mimir:ast"`, `import "mimir:parser"`, `import "mimir:semantic"`, ...)
- `-collection:mimir_css=packages/css` — 7 Modern CSS 2023–2026 packages (`import "mimir_css:syntax"`, `import "mimir_css:lexer"`, `import "mimir_css:ast"`, `import "mimir_css:parser"`, `import "mimir_css:values"`, `import "mimir_css:semantic"`, `import "mimir_css:batch"`)
- `-collection:mimir_check=packages/check` — 7 strict-first TypeScript typechecker packages (`tsconfig`, `libs`, `resolver`, `binder`, `types`, `program`, `checker`; diagnostics `T3101..T3160`, zero-lock FENNEL multi-worker pool)
- Standalone data & markup packages (6 packages, strictly downward on `mimir:{arena,span,source,diag}`):
  - `packages/toml/` (`package mimir_toml`) — TOML v1.0.0 (`M7001..M7299`)
  - `packages/json/` (`package mimir_json`) — RFC 8259 JSON + JSONC (`M7300..M7499`)
  - `packages/md/` (`package mimir_md`) — CommonMark 0.31.2 + GFM + Frontmatter (`M7500..M7649`)
  - `packages/xml/` (`package mimir_xml`) — XML 1.0 Fifth Ed + Namespaces 1.0 (`M7650..M7699`)
  - `packages/html/` (`package mimir_html`) — WHATWG HTML5 tokenizer + lossless tooling parser (`M7700..M7849`)
  - `packages/yaml/` (`package mimir_yaml`) — YAML 1.2.2 Core Schema + pointer-graph aliases (`M7850..M7999`)
- Polyglot SFC package (1 package, composing `mimir:{parser,semantic}` + `mimir_css:{parser,semantic}` + `mimir_html`):
  - `packages/svelte/` (`package mimir_svelte`) — Svelte 5.61.1 SFC + `.svelte.ts`/`.svelte.js` engine (`H5000..=H5299`)

**Monorepo Layout:** `packages/core/` (14 JS/TS packages, L0–L6), `packages/css/` (7 Modern CSS packages), `packages/check/` (7 strict-first TypeScript typechecker packages), and 7 standalone/SFC engines (`packages/{toml,json,md,xml,html,yaml,svelte}/`) form isolated downward-only DAGs (**35 total workspace packages**); future higher-level tools (`packages/config/`, `packages/lint/`, `packages/fmt/`, `packages/test/`, `packages/cli/`, etc.) live as sibling directories under `packages/` and depend strictly downward.  
**Scope:** Pure JS/TS (`js`, `mjs`, `cjs`, `ts`, `mts`, `cts`), Modern CSS (Syntax L3, Selectors L4/L5, Nesting L1, 2023–2026 specs + embedded SFCs/dialects), **Svelte 5.61.1** SFCs (`.svelte`) & rune modules (`.svelte.ts`/`.svelte.js`), HTML5 (WHATWG + SVG/MathML + template `{expr}` hooks), Markdown (CommonMark 0.31.2 + GFM + Frontmatter), XML 1.0 + Namespaces 1.0 (`allow_fragment`), JSON/JSONC, YAML 1.2.2, and TOML v1.0.0; architected day-1 for **JSX, TSX, Svelte, Vue**, and downstream platform tools (linter, formatter, minifier, incremental TS typechecker, test runner/coverage, LSP).  
**Quality Gate:** `Makefile` + `scripts/` enforcing strict `-vet -vet-using-param -vet-tabs -vet-uninitialized -vet-nil-deref -vet-atomic-access -strict-style -disallow-do -warnings-as-errors`, `#+vet explicit-allocators`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and `-sanitize:address` (`make verify`, `make verify PKG={core,css,toml,json,md,xml,html,yaml,svelte,examples}`, `make bench PKG={css,json,md,xml,html,yaml,svelte}`).

---

## 1. Package Maps & Acyclic DAGs

### 1.1 Core JS/TS DAG (`-collection:mimir=packages/core`, 14 Packages, L0 -> L6)

```mermaid
flowchart TD
    subgraph L0["L0: Zero-Dep Primitives"]
        arena["mimir:arena"]
        span["mimir:span"]
        str["mimir:str"]
    end
    subgraph L1["L1: Source & Diagnostics"]
        source["mimir:source"]
        diag["mimir:diag"]
    end
    subgraph L2["L2: Syntax Metadata"]
        syntax["mimir:syntax"]
    end
    subgraph L3["L3: AST & Sub-Grammars"]
        ast["mimir:ast"]
        regex["mimir:regex"]
        ecmascript["mimir:ecmascript"]
    end
    subgraph L4["L4: Frontends & CFG"]
        lexer["mimir:lexer"]
        parser["mimir:parser"]
        cfg["mimir:cfg"]
    end
    subgraph L5["L5: Semantic Engine"]
        semantic["mimir:semantic"]
    end

    span --> source
    span --> diag
    source --> diag
    span --> syntax
    str --> syntax

    span --> ast
    source --> ast
    str --> ast
    syntax --> ast
    span --> regex
    diag --> regex
    ast --> ecmascript
    syntax --> ecmascript

    span --> lexer
    source --> lexer
    str --> lexer
    diag --> lexer
    syntax --> lexer

    arena --> parser
    lexer --> parser
    ast --> parser
    diag --> parser
    ecmascript --> parser
    regex --> parser

    syntax --> cfg
    span --> cfg

    arena --> semantic
    ast --> semantic
    diag --> semantic
    ecmascript --> semantic
    cfg --> semantic
```

*Direct composition + optional L6 `mimir:batch`:* Consumers compose `mimir:source`, `mimir:parser`, `mimir:semantic`, and `mimir:diag` directly for a single unambiguous API path; `mimir:batch` (added in Phase 7) provides an optional multi-threaded worker-pool orchestrator with thread-local `@(align=64)` arenas without wrapping lower-layer options.

### 1.2 Modern CSS DAG (`-collection:mimir_css=packages/css`, 7 Packages)

```mermaid
flowchart TD
    core_l01["mimir: arena, span, str, source, diag"]
    css_syntax["mimir_css:syntax"]
    css_lexer["mimir_css:lexer"]
    css_ast["mimir_css:ast"]
    css_parser["mimir_css:parser"]
    css_values["mimir_css:values"]
    css_semantic["mimir_css:semantic"]
    css_batch["mimir_css:batch"]

    core_l01 --> css_syntax
    css_syntax --> css_lexer
    css_syntax --> css_ast
    css_lexer --> css_parser
    css_ast --> css_parser
    css_lexer --> css_values
    css_ast --> css_values
    css_ast --> css_semantic
    css_values --> css_semantic
    css_parser --> css_batch
    css_semantic --> css_batch
```

### 1.3 Standalone Data & Markup Packages (6 Packages: `packages/{toml,json,md,xml,html,yaml}/`)
Each standalone package (`mimir_toml`, `mimir_json`, `mimir_md`, `mimir_xml`, `mimir_html`, `mimir_yaml`) depends **strictly downward** on `mimir:{arena, span, source, diag}` with **zero coupling** to JS/TS (`mimir:lexer`/`parser`/`semantic`), CSS (`mimir_css:*`), or sibling standalone packages. Polyglot composition (HTML `<script>`/`<style>`/`style=""`, Markdown fenced code blocks, YAML/TOML/JSON frontmatter, XML AI-prompt fragments) happens zero-copy in callers over shared `source.Source_File` byte spans + `base_offset`.

### 1.4 Polyglot SFC Engine (1 Package: `packages/svelte/`, `package mimir_svelte`)
`packages/svelte/` sits strictly above and composes **`mimir:{parser, semantic}`** + **`mimir_css:{parser, semantic}`** + **`mimir_html`** (zero HTML entity-table or NEON-SIMD duplication) over a single host `source.Source_File`, unifying `<script module>`, `<script>`, template markup/blocks/expressions, `<style>`, inline `style=""`, 18 Svelte 5.61.1 runes, and scoped CSS selector matching into one arena-backed document & semantic model.

---

## 2. Global AI-Agent-First API Grammar

### 2.1 Naming & Lifecycle Conventions
- **Anti-stutter:** Single-type packages use bare verbs (`arena.init/reset/destroy`, `cfg.init/destroy`, `parser.parse`, `semantic.analyze`); multi-type packages use `<type_short>_<verb>` (`diag.bag_init`, `source.line_index_build`, `str.interner_init`).
- **Disjoint lifecycle verbs:**
  - `init(&x, ...)` / `reset(&x)` / `destroy(&x)` — stateful address-stable owners (arenas, pools, bags, interners, source files, CFG, semantic).
  - `from_*(...) -> T` — zero-alloc pure views (`source.from_string`, `source.descriptor_from_path`, `span.from_bounds`).
  - `load_*(..., alloc) -> (T, Error)` — OS I/O + owning buffer (`source.load_file`).
  - `alloc_*(..., alloc) -> ^T / []T` — arena-allocated IR/AST constructors.
  - **`make_*` / `delete_*` banned** for custom procs (reserved for Odin built-ins).
- **Unified Sentinel Rule (`<TYPE>_NONE` everywhere; `NO_*` banned):**
  - `span.SPAN_NONE :: Span{max(u32), max(u32)}` (absent/synthesized) vs `span.SPAN_EMPTY :: Span{0, 0}` (zero-width at byte 0).
  - All `distinct u32` IDs use `max(u32)` as `*_NONE`, keeping `0` as a valid dense `#soa` array index (`SOURCE_ID_NONE`, `ATOM_NONE`, `NODE_ID_NONE`, `SCOPE_ID_NONE`, `SYMBOL_ID_NONE`, `REFERENCE_ID_NONE`, `LABEL_ID_NONE`, `BLOCK_ID_NONE`, `EDGE_ID_NONE`, `CLASS_ID_NONE`, `ENUM_ID_NONE`).
  - `diag.DIAG_NONE :: Diag_Code(0)`.

### 2.2 Parameter Order, Return Values & File Tags
1. **Parameter order:** `(target/mutated ^T or ^arena.Arena, required inputs, opts: *_Options = {}, allocator: mem.Allocator, loc := #caller_location)`.
   - Zero value `{}` of every `*_Options` struct is ALWAYS the safe standard default.
   - Where `opts = {}` precedes `allocator`, `allocator: mem.Allocator = context.allocator` is guarded by top-of-file **`#+vet explicit-allocators`** (mandatory on line 1 of EVERY non-test file in `packages/*`).
   - Internal implementation files carry `#+private` so `odin doc mimir:<pkg> -short` stays compact.
2. **Return conventions:**
   - Lookups/searches/iterators: `(val: T, ok: bool)` (zero/`*_NONE` on `!ok`).
   - Fallible infrastructure (I/O, VM, OOM, edit conflict): `(val, err: Error)` using `union #shared_nil` (`size_of == 8`).
   - Frontend passes (`parser.parse`, `semantic.analyze`, `regex.parse`): JS/TS user errors go into `bag: ^diag.Diag_Bag`, NEVER Odin `Error` returns.
   - `@(require_results)` mandatory on all error/result/alloc/getter procs.

---

## 3. Memory Lifecycle, `dev-2026-12` Layouts & ASan Contract

### 3.1 `mimir:arena` (Custom Single-Threaded 5-Instruction VM Bump Arena + ASan Poisoning)
```odin
Arena :: struct {
	cur:                 uintptr,    // hot bump cursor (always 8B-aligned; +0..+7)
	end:                 uintptr,    // committed block end (64B-aligned; +8..+15)
	curr_block:          ^Block,     // active OS virtual-memory reservation block
	prev_blocks_used:    uint,
	default_commit_size: uint,       // default 1 MiB
	min_block_size:      uint,       // default 64 MiB (.Static_VM) / 4 MiB (.Growing_VM)
	trim_threshold:      uint,       // default 16 MiB
	trim_keep:           uint,       // default  4 MiB
	temp_count:          uint,
	mode:                Arena_Mode, // .Static_VM (default) or .Growing_VM
}
```
- **5-instruction bump fast path:** Hot `cur`/`end` pointers occupy bytes `0..15` with an 8-byte alignment invariant on `cur`, eliminating atomic CAS and runtime alignment instructions for `align_of(T) <= 8` (`alloc`, `alloc_uninit`, `alloc_clone`, `alloc_slice`, `alloc_slice_clone_fast`).
- **Default mode:** `.Static_VM` (`64 MiB` virtual reserve, `1 MiB` initial commit via `core:mem/virtual`). `.Growing_VM` chains OS reservations when unbounded growth is required.
- **Live usage & in-place trim:** `arena.total_used(&a)` computes live bytes directly from `a.cur - uintptr(a.curr_block.base)`. On `arena.reset(&a)`, if usage or commit exceeded `trim_threshold`, `arena.trim(&a, a.trim_keep)` calls `virtual.decommit` in place without releasing the 64 MiB VM reservation.
- **ASan shadow poisoning (`ASAN_ENABLED :: .Address in ODIN_SANITIZER_FLAGS` — 0 cycles in non-ASan builds):**
  - Unpoison blocks before reset / `temp_end` / `trim` / `destroy` (preventing poisoned alignment-gap traps during `mem.zero` and stale shadow bytes across `linux.munmap`) and poison free tails after init/reset/`temp_end`.

### 3.2 Ownership & 10,000-File Parallel Execution
| Artifact | Owner | Lifetime Invariant |
|---|---|---|
| `Source_File.text` | `File_Arena` (`<= 4 MiB`), `virtual.map_file` (`> 4 MiB`), or caller heap | Must outlive both `Parse_Result` and `Semantic`. |
| `File_Arena` | Per-file pipeline / `@(align=64)` worker slot / `Arena_Pool` | Owns Lexer buffers, AST nodes & `[]T` slices, `Comment`s, optional `[]Token`, `Module_Record`, `Line_Index`, parser `Diag_Bag`. |
| `Semantic_Arena` | Aliased to `File_Arena` (Shared Mode, default) or separate `Arena` (Split Mode for transforms) | Owns `#soa` `Scoping`, `str.Interner`, opt-in `Ast_Nodes`, `CFG`, `Class_Table`, `Enum_Data`. `lifetime(File_Arena) >= lifetime(Semantic_Arena)`. |
| Escaping Diagnostics | Persistent worker `out_buf` or `diag.bag_merge_cloned(&global, &local, heap)` | Deep-cloned or formatted **before** `arena.reset()` / `arena.pool_release()`. |

- **10k-file batch runs:** `core:thread.Pool` with worker-local persistent `@(align=64)` arenas (initialized in `init_proc` for NUMA first-touch) -> zero mutex contention on arenas.
- **Cross-thread ownership (LSP/bundler):** `arena.Arena_Pool` LIFO free-list resetting/trimming *outside* the mutex lock.

### 3.3 Locked `string` / `JS_String` / `Atom` / `Ident` Boundary
| Layer | Type | Size | Backing | Rationale |
|---|---|---|---|---|
| **Lexer `Token`** | `span.Span` only (`Token` = 12B) | 12B | N/A | Fits in 2 registers; 0 allocs on unescaped tokens. |
| **AST Identifiers** (`Binding_Ident`, `Ident_Ref`, `Ident_Name`, `Label_Ident`, `Private_Ident`) | **`string`** (native UTF-8) | 16B (node = 32B, 0 pad) | Zero-copy `Source_File.text` (or `File_Arena` if escaped) | Direct `ident.name == "eval"`; avoids ~12-18% parser interning overhead. |
| **AST String/Template Lit** | **`str.JS_String`** (`distinct string`, canonical WTF-8) | 16B | Zero-copy or `File_Arena` | `string(lit.value) == "foo"` works natively; 1-bit `has_lone_surrogate` in node flags. |
| **Semantic `Scoping`** | **`str.Atom`** (`distinct u32`) via per-file `str.Interner` owned by `Scoping` | 4B | `Semantic_Arena` | Hashed once ONLY for bindings & refs; 8B `{Scope_Id, Atom}` map key; 4x denser `Symbol_Entry.name`; `semantic.find_binding_str(sem, scope, "foo")` for callers. |
| **Non-Interned Tables** | **`str.Ident`** (`{ptr, len: u32, hash: u32}`, `XXH3_64`) | 16B | Non-owning view | Transient prehashed key for `Module_Record` / linter global sets (never stored in AST). |

### 3.4 `dev-2026-12` Native Container & Optimizer Map
- **Native 256-bit `Ast_Kind_Set`:** `Ast_Kind_Set :: bit_set[Ast_Kind; [4]u64]` (`size_of == 32`, `align_of == 8`). `Visitor.kind_filter == {}` means unfiltered; `kind_filter != {}` enables O(1) whole-file skip via `(prog.present_kinds & v.kind_filter) == {}`.
- **Native `[dynamic; N]T` & `#soa[dynamic; N]T` + same-line `#soa_split`:**
  - `ast.Walk_Ctx.inline_ancestors: [dynamic; 64]Ast_Node` (spills cleanly via `if append(&buf, v) == 0`).
  - `parser` stack-local `[dynamic; 16]T` for `args`/`params`/`props`/`decls` -> 1 exact arena `alloc_slice` + `copy`.
  - `lexer.Trivia_Builder.pending_comments: #soa[dynamic; 8]Comment_Entry` with `#soa_split span: span.Span,`.
  - `semantic.Scoping`: `#soa[dynamic]Scope_Entry`, `#soa[dynamic]Symbol_Entry` (`#soa_split span: span.Span,`), `#soa[dynamic]Reference_Entry`, `#soa[dynamic]Ast_Node_Entry`, flat `map[{Scope_Id, Atom}]Symbol_Id`, CSR `resolved_refs: []Reference_Id`.
  - `cfg.Graph`: `#soa[dynamic]Basic_Block`, `#soa[dynamic]Edge` (intrusive `first_out`/`first_in`), `#soa[dynamic]Instruction`.
- **`#no_alias`:** Applied on provably disjoint lexer/parser/semantic hot parameters (`src: string` vs `scratch: ^[dynamic]u8`, `dst: []T` vs `src: []T`).

---

## 4. Source, Span & Text-Edit Layer (`mimir:span`, `mimir:source`)

- **`Source_File` metadata:**
  - Lazy `content_hash: u64` (`XXH3_64`, computed on first query, `0` = uncomputed / cached sentinel flag), `version: u32` (LSP/incremental revision), `has_bom: bool` (UTF-8 BOM detected at byte 0).
- **Unified text edits (`source.Text_Edit`):**
  - `Text_Edit :: struct { replacement: string, span: span.Span }` (`size_of == 24`, `align_of == 8`), directly aliased by `diag.Fix_Edit :: source.Text_Edit`.
  - `source.apply_edits(text: string, edits: []Text_Edit, allocator: mem.Allocator) -> (string, Error)` validates non-overlapping spans, sorts/applies edits in a single pass, and powers autofix, TS erasure, codegen, and instrumentation.
- **Line/column & layout helpers:**
  - `source.line_col_to_offset(sf, line, col, encoding: Position_Encoding) -> (u32, bool)` supporting `.Utf8`, `.Utf16` (LSP), and `.Utf32` (inverse of `offset_to_line_col`).
  - `source.has_blank_line_between(sf, a: span.Span, b: span.Span) -> bool` (O(1) via `Line_Index` or direct scan) for formatter blank-line preservation and comment grouping.

---

## 5. AST Layout, O(1) Header Access, Parser Options & `core:reflect` Invariants

### 5.1 Concrete Header, Dense `Node_Id` & Lossless Metadata
Every concrete AST struct begins with:
- `+0..+7`: `span: span.Span` (8B)
- `+8..+11`: `id: syntax.Node_Id` (4B) — **assigned densely by the parser** (`Program.id == 0`, strictly monotonic `0 ..< Program.node_count`), enabling O(1) external side tables (`[]Type_Id`, `[]Fmt_Note`, `[]Cov_Hit`) without running `semantic`.
- `+12..+15`: 4B zero-padding slot packing `Symbol_Id` / `Reference_Id` / operator tags / **lossless literal flags** (e.g., numeric radix/separator/bigint/legacy-octal, string quote style/escapes/lone-surrogate, regex flags, template cooked-validity) for zero-overhead formatters & codemods.

### 5.2 Program & Comment Flags
- **`Program`:**
  - `node_count: u32` (total parser-assigned `Node_Id` count).
  - `hashbang: ^Hashbang` (`nil` if absent).
  - `flags: Program_Flags` (`bit_set`): `.Is_Module`, `.Has_Top_Level_Await`, `.Has_Dynamic_Import`, `.Has_Jsdoc`, `.Has_Triple_Slash`, `.Has_Non_Erasable_Ts`, `.Has_Hashbang`.
- **`Comment_Flags` (`bit_set`):** `.Is_Jsdoc`, `.Is_Triple_Slash`, `.Preceded_By_Newline`, `.Followed_By_Newline`.
- **Formatter comment table:** Opt-in `Parse_Options.attach_comments: bool` populates `Program.comment_table` keyed by AST node `rawptr` (`ast.node_comments(&prog.comment_table, ptr, .Leading/.Trailing/.Dangling)`), usable without `semantic`.

### 5.3 `Parse_Options` Defaults & Token Retention
Zero value `Parse_Options{}` is the canonical default:
- `omit_parens: bool = false` — **parenthesized expressions/types are preserved by default** (required by formatters, typecheckers, and precedence-sensitive lint rules; set `true` only when callers explicitly opt out).
- `retain_tokens: bool = false` — when `true`, populates `Parse_Result.tokens: []lexer.Token` in `File_Arena` (0 overhead when `false`).
- `attach_comments: bool = false` — opt-in formatter comment attachment.
- `skip_module_record: bool = false` — `Module_Record` is built by default; set `true` to opt out on script-only micro-parses.

### 5.4 Hybrid O(1) Header Extraction & LSP Offset Lookup
- **16B primary all-pointer unions** (`Ast_Node`, `Expr`, `Stmt`, `Ts_Type`, `Binding_Pattern`, `Assign_Target`, `Class_Element`, `Object_Property_Kind`, `Module_Decl`, `Module_Export_Name`, `Ts_Signature`, `Member_Expr`):
  - `if u == nil { return nil }; raw := transmute(Raw_Ptr_Union)u; return raw.ptr` (handles typed-nil safely; `#config(MIMIR_SAFE_AST_HEADER, false)` enables exhaustive-`switch` differential mode).
  - Explicit getters: `node_span(n)` (`SPAN_NONE` on nil), `node_id(n)` (`NODE_ID_NONE` on nil), `node_rawptr(n)`, `set_node_id`, `expr_span`, `stmt_span`, etc.
- **24B wrapper unions** (`Property_Key`, `Argument`, `Array_Elem`, `For_Init`, `For_Left`, `Export_Default_Decl_Kind`): small 2-5 arm `switch`.
- **O(depth) span-pruned LSP lookup:** `ast.node_at_offset(prog: ^Program, offset: u32, match_mode: Offset_Match_Mode, out_ancestors: ^[dynamic]Ast_Node = nil) -> (Ast_Node, bool)` — prunes subtrees outside `span` in O(depth) time, guaranteed sound by the Parent-Encloses-Child Span Monotonicity invariant.

### 5.5 Structural & Span Invariants (`packages/core/ast/invariants_test.odin`)
1. **Primary union layout (`core:reflect`):** Every primary union has `size == 16`, `!no_nil`, `!shared_nil`, `tag_offset == 8`, all variants `^Struct`, and is a subset of `Ast_Node`.
2. **Concrete header layout (`core:reflect`):** Every `Ast_Node` struct has `span: span.Span` at offset `0`, `id: syntax.Node_Id` at offset `8`, non-packed, size `<= 160` (except `Program`).
3. **Zero heap containers in AST (`core:reflect`):** No `[dynamic]T`, `map[K]V`, `[dynamic; N]T`, or `#soa[dynamic]` anywhere in the reachable AST type graph.
4. **Bijection (`core:reflect`):** Exact 1-to-1 match between active `Ast_Kind` enum names (`1..=180`) and `Ast_Node` union variants (`181..=195` reserved future JS/TS, `196..=223` reserved JSX, `224..=255` reserved Host).
5. **Parent-Encloses-Child Span Monotonicity:** For every non-`Invalid_*` parent `P` and child `C`, `P.span.start <= C.span.start && C.span.end <= P.span.end` (enables sound O(depth) `node_at_offset` pruning).
6. **Erasable-TS Span Invariants:** Every erasable TypeScript construct (`Ts_Type_Annotation`, `Ts_Type_Param_Decl`, `Ts_Type_Param_Instantiation`, `Ts_As_Expr` type tail, `Ts_Satisfies_Expr` type tail, `Ts_Non_Null_Expr` `!`, `Ts_Interface_Decl`, `Ts_Type_Alias_Decl`, `import type` / `export type` specifiers, `declare` decls, modifiers) carries exact byte spans covering its full erasable source range (including leading `:` / `as` / `satisfies` where owned by the node) so zero-codegen TS stripping maps 1:1 to `[]source.Text_Edit`.

---

## 6. Module Record, Semantic Scoping & CFG Contracts

### 6.1 Full `Module_Record` (Built by Default; Opt-Out `skip_module_record`)
Populated during parse (unless `Parse_Options.skip_module_record == true`) to power bundlers, module graphs, typecheckers, and lint import rules without re-walking the AST:
- `requested_modules`: specifier string + span + **import attributes** (`with { type: "json" }`) + `is_type: bool` (`import type` / `export type`).
- `import_entries`, `local_export_entries`, `indirect_export_entries`, `star_export_entries` (each carrying `is_type: bool`).
- `dynamic_imports`: slice of dynamic `import(...)` spans & static-string specifiers when literal.
- `ts_import_equals`: `import X = require("...")` / `import X = NS.Y` entries.
- `has_ts_export_assignment: bool`: `export = expr`.

### 6.2 `mimir:semantic` (`Scoping`, Merging & Type/Value References)
- **TS declaration merging & overloads:** `Symbol_Entry.redecl_head: u32` (`max(u32)` = none) indexes a flat arena-allocated `redeclarations` chain storing all merged declarations (interfaces, namespaces, function/method overloads, `var` redeclarations, value+type pairs) in O(1) extra space per symbol.
- **Typed reference classification:** `Reference_Flags :: bit_set[Reference_Flag; u8]` includes `{.Read, .Write, .Type, .Value_As_Type}` (distinguishing value reads/writes, pure type-position refs, and `typeof x` value-as-type queries for unused-var linting, TS erasure, and typechecking).
- **`Ast_Node_Entry.cfg_block_id: cfg.Block_Id`:** Direct O(1) mapping from every indexed AST node to its owning CFG basic block (`BLOCK_ID_NONE` if CFG disabled or non-executable).

### 6.3 `mimir:cfg` (Control-Flow Narrowing & Coverage)
- **`Basic_Block`:** Carries `ast_node_id: syntax.Node_Id` (originating statement/branch node) and `flags: Block_Flags` including `.Implicit_Else` (synthesized fallthrough branch for `if` without `else`, short-circuit RHS skip, defaultless `switch`, optional chaining) to enable exact branch coverage and TS narrowing.
- **`Edge`:** Carries `branch_node_id: syntax.Node_Id` (condition/discriminant/guard AST node) and rich `Edge_Kind` (`.Normal`, `.Jump`, `.Error`, `.Finalize`, `.New_Function`, `.Unreachable`, `.True_Branch`, `.False_Branch`, `.Case_Match`, `.Case_Default`, `.Nullish_Short_Circuit`, `.Logical_Short_Circuit`).

---

## 7. AI-Agent-First Diagnostics (`mimir:diag`)

### 7.1 Domain-Partitioned `Diag_Code` (`distinct u16`, prefix = `code / 1000`)
| Range | Prefix | Owner |
|---|---|---|
| `0` | — | `DIAG_NONE` sentinel |
| `1..=999` | `L` | Lexer (`L0001..L0999`) |
| `1000..=1999` | `P` | Parser JS Core (`P1001..P1999`; `P1601..` JSX, `P1701..` SFC, `P1801..` fatal guards) |
| `2000..=2999` | `S` | Semantic JS (`S2001..S2999`) |
| `3000..=3999` | `T` | TypeScript Parser & Semantic (`T3001..T3999`, static LUT to `TSxxxx`) |
| `4000..=4999` | `R` | RegExp (`R4001..R4999`) |
| `5000..=5299` | `H` | Svelte 5.61.1 SFC (`H5000..H5049` Lexer/Tag/Attr/Directive, `H5050..H5149` Template Blocks/Structure, `H5150..H5249` Semantic & Runes, `H5250..H5299` Scoped CSS Matcher; `packages/svelte`) |
| `5300..=6999` | `H` / `F` | Reserved future core (`H5300..H5999` other Host/SFC, `F6xxx` Fmt) |
| `7001..=7299` | `M` | TOML v1.0.0 (`M7001..M7099` Lexer, `M7200..M7299` Parser/Semantic; `packages/toml`) |
| `7300..=7499` | `M` | JSON / JSONC (`M7300..M7309` Lexer/Literals, `M7400..M7407` Parser/Structure; `packages/json`) |
| `7500..=7649` | `M` | Markdown CommonMark + GFM (`M7500..M7649`; `packages/md`) |
| `7650..=7699` | `M` | XML 1.0 + Namespaces 1.0 (`M7650..M7699`; `packages/xml`) |
| `7700..=7849` | `M` | HTML5 (`M7700..M7749` Tokenizer, `M7750..M7849` Tree Builder/Structure; `packages/html`) |
| `7850..=7999` | `M` | YAML 1.2.2 (`M7850..M7899` Scanner, `M7900..M7949` Parser/Semantic; `packages/yaml`) |
| `8000..=8999` | `C` | Modern CSS (`C8001..C8199` Lexer, `C8200..C8599` Parser, `C8600..C8799` Values, `C8800..C8999` Semantic; `mimir_css:syntax`) |
| `9000..=65535` | `X` | Downstream / custom lint rules (`X9000` generic custom + `tag` rule slug, or `X9001..`) |

### 7.2 Flat 120-Byte `Diagnostic` & Hybrid 0-Alloc/Multi-Edit Fixes
- `Diagnostic` (`size_of == 120`, `align_of == 8`, **0 padding**): 16B hot header (`span`, `source_id`, `code`, `severity`, `flags`) + `tag`, `expected`, `found`, `hint` (`string`s) + `labels: []Diag_Label` (32B each) + 24B `#raw_union` `Fix_Payload`:
  - `Fix_Edit :: source.Text_Edit` (24B, `{replacement: string, span: span.Span}`).
  - `.Fix_Inline`: single `Fix_Edit` stored inline (**0 allocations**).
  - `.Fix_Multi`: `[]Fix_Edit` strictly ordered & non-overlapping (`edits[i].span.end <= edits[i+1].span.start`).
  - Safety levels: `.Fix_Safe` (`fix=`), `.Fix_Suggestion` (`fix?=`), `.Fix_Dangerous` (`fix!=`).

### 7.3 Token-Efficient Output Formats (~5x Fewer Tokens Than `miette`)
- **Compact Single-Line (default):**
  ```text
  app.ts:14:9-14:14 E![P1002] expected_token exp=";" got="const" at=214..219 fix=214..214:";"
  src/store.ts:19:7-19:12 E[S2001] redeclaration got="count" at=412..417 rel=prev_decl@5:7-5:12(88..93)
  src/api.ts:28:12-28:23 W[X9012] prefer_grouped_nullish got="??_with_||" at=610..621 hint="parenthesize_lhs" fix=610..610:"(",616..616:")"
  ```
- **Compact JSONL (`format_jsonl`):** Strict RFC 8259, deterministic key order (`f`, `s`, `c`, `t`, `at`, `loc`, optional `fatal`, `exp`, `got`, `hint`, `rel`, `fix`), omits empty/false keys, replaces invalid UTF-8 with `\uFFFD`.

---

## 8. Error Recovery, Partial-AST Safety & Embedded Host Contract

### 8.1 Explicit 16-Byte `Invalid_*` Nodes
Four explicit error nodes (`Invalid_Expr`, `Invalid_Stmt`, `Invalid_Binding`, `Invalid_Ts_Type`, 16B each with `diag_index: u32`) replace empty-name dummy identifiers.
- `.Fail_Fast` (default): recoverable errors produce full AST; fatal errors unwind via shared placeholder and return a non-nil empty `^Program` with `has_fatal_error = true`.
- `.Sync_Statements` (LSP mode, 0 hot-path cost — checked only in `@(cold)` error paths): syncs at `;`, `}`, `EOF`, or newline-preceded statement keywords (cap `max_recoveries = 64`), emitting `Invalid_*` placeholders.

### 8.2 Unconditional Partial-AST Safety Invariants
Even on malformed or fatal input, `Parse_Result` guarantees:
1. `res.program != nil` ALWAYS.
2. Dense unique `Node_Id`s (`Program.id == 0`, `< Program.node_count`).
3. Every required AST child is non-nil; every span satisfies `base_offset <= start <= end <= base_offset + len(source)`.
4. Every slice/string lives in `source` or `arena`; `present_kinds` is a sound superset.
5. `ast.walk_program`, `ast.traverse_program`, `ast.node_at_offset`, and `semantic.analyze` are **total** (never nil-deref or loop infinitely; `semantic` skips `Invalid_*` cleanly with balanced scopes).

### 8.3 Embedded Host Contract (Svelte / Vue / JSX)
1. **Single host `Source_File`:** `source.slice(sf, s)` universally subtracts `sf.descriptor.base_offset`.
2. **`parser.parse_section(a, &host_sf, range, section_desc, bag)`:** Slices `host_sf.text[range.start:range.end]` internally and anchors all spans in host-file offsets (exact `.svelte`/`.vue` line:col in `Line_Index` & `mimir:diag`).
3. **`parser.parse_expression_until(a, &host_sf, start_offset, stop_set, section_desc, bag)`:** Returns `Expr_Parse_Result{expr, end_offset, stop_token, has_errors, panicked}` so template scanners resume at the exact byte offset.
4. **`css_parser.parse_section(a, &host_sf, range, bag, opts)`:** Anchors embedded `<style>` (`.Embedded_Style` + `.Svelte_Compat`/`.Vue_Scoped`, optional `host_stop_tag`) and inline `style=""` (`.Inline_Declarations` + `.Html_Quote_Entities`) directly in the same host `Source_File` byte coordinates (demonstrated full-stack in `examples/svelte_adapter.odin`).
5. **`semantic.Dialect_Hooks`:** Optional `{user_data, on_enter_root, on_exit_root}` + `declare_synthetic_symbol` (`$state`, `$derived`, `defineProps`), `push_scope`/`pop_scope`, and `visit_extra_expr` — zero cost when `dialect_hooks == nil`.
6. **Zero-copy polyglot handoff across standalone markup/data engines:**
   - **HTML5 (`mimir_html`):** `find_embedded_sections` / `script_kind` extract exact host spans for `<script>` (`mimir:parser.parse_section`), `<style>` (`mimir_css:parser.parse_section` `.Embedded_Style`), and inline `style=""` (`.Inline_Declarations` + `.Html_Quote_Entities`), plus `{expr}`/`{{expr}}` `Interpolation` nodes (`Html_Dialect_Flags`).
   - **Markdown (`mimir_md`):** `document_frontmatter` hands off `---` / `+++` / `{...}` spans directly to `mimir_yaml.parse_embedded`, `mimir_toml`, or `mimir_json`; `find_code_blocks_by_lang` hands off fenced code blocks to `mimir:parser`, `mimir_css:parser`, `mimir_json`, `mimir_html`, or `mimir_xml`.
   - **XML (`mimir_xml`):** `parse_section` with `XML_OPTIONS_FRAGMENT` (`allow_fragment = true`) parses multi-root/mixed-text AI-prompt XML tags embedded inside Markdown documents in host byte coordinates.

---

## 9. Day-1 Platform Extensibility Hooks & Downstream Plugin Boundary

### 9.1 Eleven Zero-Overhead Platform Hooks (Built Into `mimir` L0-L5)
| # | Layer | Contract | Downstream Consumers |
|---|---|---|---|
| 1 | `source`, `diag` | `source.Text_Edit` (`{replacement: string, span: span.Span}`, 24B, aliased by `diag.Fix_Edit`) + `source.apply_edits` | Linter autofix, TS erasure, formatter, test instrumentation |
| 2 | `source` | `source.line_col_to_offset` (`.Utf8`/`.Utf16`/`.Utf32`) + `source.has_blank_line_between` | LSP position mapping, formatter blank lines |
| 3 | `source` | `Source_File` lazy `content_hash: u64` (`XXH3_64`), `version: u32`, `has_bom: bool` | Incremental typechecker, LSP document sync, cache invalidation |
| 4 | `syntax`, `ast` | `Comment_Flags` (`.Is_Jsdoc`, `.Is_Triple_Slash`, `.Preceded_By_Newline`, `.Followed_By_Newline`), `Program_Flags` (`.Is_Module`, `.Has_Top_Level_Await`, `.Has_Dynamic_Import`, `.Has_Jsdoc`, `.Has_Triple_Slash`, `.Has_Non_Erasable_Ts`, `.Has_Hashbang`), `Program.hashbang: ^Hashbang` | Typechecker, formatter, bundler, lint fast-paths, TS runner |
| 5 | `parser` | `Parse_Options.omit_parens: bool` (default `false`, parens preserved) + `Parse_Options.retain_tokens: bool` (default `false` -> `Parse_Result.tokens: []lexer.Token`) | Formatter, typechecker, token-based lint rules, LSP semantic tokens |
| 6 | `ast`, `parser` | Lossless literal flags packed into `+12..+15` header bytes + Erasable-TS span invariants + Parent-Encloses-Child Span Monotonicity | Formatter, zero-codegen TS runner, codemods, LSP lookup |
| 7 | `ast`, `parser` | Parser-assigned dense `Node_Id` + `Program.node_count: u32` | Incremental TS typechecker (`[]Type_Id`), coverage/fmt O(1) side tables |
| 8 | `ast` | `ast.node_at_offset(prog, offset, match_mode, out_ancestors)` (O(depth) span-pruned) | LSP hover, go-to-def, rename, completions, code actions |
| 9 | `parser`, `ast` | Full `Module_Record` (`requested_modules` + import attributes, `is_type`, `dynamic_imports`, `ts_import_equals`, `has_ts_export_assignment`; opt-out `Parse_Options.skip_module_record`) | Bundler, TS module resolution, test runner, import lint rules |
| 10 | `semantic` | `Symbol_Entry.redecl_head: u32` + flat `redeclarations` chain + `Reference_Flags` `{.Read, .Write, .Type, .Value_As_Type}` | TS declaration merging/overloads, unused-symbol linting, TS erasure |
| 11 | `cfg`, `semantic` | `cfg.Edge.branch_node_id: Node_Id` + rich `Edge_Kind` + `Basic_Block.ast_node_id` / `Block_Flags.Implicit_Else` + `Ast_Node_Entry.cfg_block_id` | TS control-flow narrowing, branch coverage instrumentation |

### 9.2 Downstream Platform & Two-Tier Plugin Boundary
Plugin hosting, rule runners, formatters, typecheckers, test runners, and LSP servers **explicitly live downstream** outside `mimir` L0-L5. `mimir` exposes stable data layouts and dispatch primitives to support two downstream Odin plugin tiers without polluting core packages:

- **Tier 1 — Compile-Time Odin Plugins (`-collection:`):**
  - Downstream tools import rule packages via Odin `-collection:` flags.
  - Rules register static `Rule_Descriptor` structs declaring their `Ast_Kind_Set` interest bitmask and callback hooks.
  - Runner compiles active rules into a **CSR single-pass `Ast_Kind` dispatch table**, combining `Program.present_kinds` whole-file skipping with zero-indirect-allocation traversal.
- **Tier 2 — Runtime Dynamic Plugins (`core:dynlib`):**
  - Downstream hosts load shared libraries with `RTLD_LOCAL` (plugin libraries linked with `-Wl,-Bsymbolic` to isolate symbols).
  - Handshake validates a fixed **64-byte `Plugin_Abi_Header`** containing ABI version, compiler/target tag, and a compile-time **`layout_hash`** covering shared AST/Semantic/Diag struct layouts (rejecting any ABI mismatch before execution).
  - Host passes a versioned **`Plugin_Host_VTable`** (allocators, diagnostic emission, read-only AST/Semantic/Source queries) so plugins remain sandboxed from host allocator internals.

---

## 10. Modern CSS (`packages/css/`), Standalone Data/Markup (`packages/{toml,json,md,xml,html,yaml}/`) & Polyglot Svelte 5 (`packages/svelte/`)

### 10.1 Modern CSS Architecture (`-collection:mimir_css=packages/css`, 7 Packages)

| Package | Key Types & Contracts |
|---|---|
| `mimir_css:syntax` | 12B `Token` (`Token_Kind`, `Token_Flags`, `aux`), 4B `Css_Source_Options` (`Css_Embedding_Kind` + `Css_Dialect_Flags`, `css_options_from_path`), dense `u32` IDs (`Node_Id`, `Rule_Id`, `Layer_Id`, `At_Property_Id`, `Custom_Prop_Id`, `Var_Ref_Id`, `Keyframe_Id`, `Container_Id`, all `*_NONE = max(u32)`), ASCII case-insensitive LUTs (at-rules, units, pseudos, properties), `C8001..C8999` diag codes. |
| `mimir_css:lexer` | CSS Syntax L3 + modern CSS NEON/SIMD lexer, CSS escape decoding, 5 `Lex_Context` modes (`Regular`, `Unicode_Range`, `Nth`, `Tailwind_Utility`, `Tailwind_Utility_Name`), lazy comment trivia side-table, POD `Lexer_Checkpoint` rewind, `host_stop_tag` (e.g. `</style>`). |
| `mimir_css:ast` | **64 concrete AST nodes** (`Css_Node_Kind` `1..=64`; `65..=127` reserved), 16B primary pointer unions (`!no_nil`, `!shared_nil`, tag `@ +8`), O(1) `Node_Header{span, id}`, 128-bit `Css_Node_Kind_Set`, 5 explicit `Bogus_*` recovery nodes (`Bogus_Rule`/`Decl`/`Selector`/`Sub_Selector`/`At_Rule`), `core:reflect` layout/bijection/zero-heap invariant suite, `walk_stylesheet`, `node_at_offset`, `Comment_Table`. |
| `mimir_css:parser` | Stack-allocated cache-line-packed recursive-descent parser (`DEFAULT_MAX_RECURSION_DEPTH = 512`, `DEFAULT_MAX_RECOVERIES = 64`), `parse`, `parse_section`, `parse_selector_list_string`, `parse_declaration_list_string`, opt-in `retain_tokens` & `attach_comments`, total partial-AST & `.Static_VM` OOM safety. |
| `mimir_css:values` | Typed micro-grammar parsers & evaluators: Color L4/L5 (hex, named/system, `rgb`/`hsl`/`oklch`/`oklab`/`lab`/`lch`/`hwb`/`color()`, relative colors, `alpha()`, `light-dark()`, multi-color `color-mix()`), dimensions/ratios & canonical unit conversions, `calc()`/`Math_Expr` parser + constant-folding `simplify_math_expr`, `An+B` (`an_plus_b_matches`), `@property` `<syntax>` parser & `validate_property_value`, `@media`/`@container`/`@supports` condition lowering & `evaluate_supports`. |
| `mimir_css:semantic` | Single-pass arena `Semantic_Model`: `#soa` `Rule_Entry` tree (`#soa_split span`) + O(log R) `rule_at_offset`, CSS Nesting L1 selector resolution & specificity (`compute_selector_specificity`, `specificity_cmp`), custom properties / `@property` / `var()` resolution (`unresolved_var_refs` + `synthetic_custom_properties` + `custom_properties_open`), `@layer`/`@keyframes`/`@container`/`@function` registries. |
| `mimir_css:batch` | Multi-threaded worker pool (`run_batch`, `destroy_summary`) with per-worker arenas, optional `run_semantic`, deterministic input-order `Batch_File_Result`, escaping diag cloning, and worker-thread `File_Callback`. |

- **Embedding modes (`Css_Embedding_Kind`):** `Stylesheet`, `Embedded_Style`, `Inline_Declarations`, `Styled_Snippet`.
- **Dialect flags (`Css_Dialect_Flags`):** `Css_Modules`, `Vue_Scoped`, `Svelte_Compat`, `Tailwind_V4`, `Allow_Line_Comments`, `Custom_Media`, `Html_Quote_Entities`.
- **Modern 2023–2026 CSS coverage** (detailed matrix in [CSS_MODERN_FEATURES.md](CSS_MODERN_FEATURES.md)): Full CSS Syntax L3, Selectors L4/L5, CSS Nesting L1 (`Nested_Declarations` interleaved order), `if()`, typed `attr()`, `@function`, `@container` (name-only, `scroll-state()`, `anchored()`, `style()` ranges), `@supports` (`at-rule()`, `named-feature()`), `@scope`, `@starting-style`, `@layer`, `@property`, `@keyframes scroll 50%`, `::scroll-button(*)`, `:heading()`, chained pseudos, `revert-rule`.
- **Verified conformance & ARM64 Pi 5 benchmarks:**
  - Conformance: Biome `ok/` **181/181** pure CSS (100%), Biome `error/` **150/150** safe recovery, Biome `analyze/` **215/215**, **1,200-case** deterministic fuzzer, **4–32 KiB `.Static_VM`** OOM suite.
  - Benchmarks (`make bench PKG=css`): **21 : 0** sweep vs Rust `cssparser v0.37.0` (**1.48×–1.92×** lexer) and `lightningcss v1.0.0-alpha.72` (**2.02×–4.38×** parser, **1.58×–3.55×** full Parse+Semantic E2E vs `lightningcss` parse alone).

### 10.2 Standalone TOML v1.0.0 (`packages/toml/`, `package mimir_toml`, `M7001..M7299`)
- **Contract:** Config-agnostic TOML v1.0.0 arena parser (`parse`, `parse_string`) with zero heap containers in the document graph, UTF-8 BOM stripping, host `base_offset` spans, `DEFAULT_MAX_DEPTH = 128`, `DEFAULT_MAX_ERRORS = 64`, `M7001..M7299` diagnostics, and graceful OOM reporting (`oom_hit`).
- **Compact data layout:** 32B `Value` (16B `#raw_union` `Value_Payload` + 8B `Span` + `Value_Kind` + `is_array_of_tables`), 16B `Date_Time` (all 4 RFC 3339 / TOML v1.0.0 temporal forms), ordered `Table` with automatic arena-allocated open-addressing hash index above 16 keys (`Table_Kind` enforces strict redefinition & inline-table/static-array immutability rules).
- **Zero-alloc query API:** `table_get`, `table_has_key`, `table_get_path(root, "a", "b", ...)`, and typed accessors `table_get_{string,int,float,bool,table,array,datetime}`.

### 10.3 Standalone JSON / JSONC (`packages/json/`, `package mimir_json`, `M7300..M7499`)
- **Contract:** Strict RFC 8259 JSON (`JSON_OPTIONS_STRICT = Parse_Options{}`) + JSONC (`JSON_OPTIONS_JSONC`: `//` & `/* */` comments, trailing commas, opt-in `retain_comments` / `reject_duplicate_keys` / `allow_lone_surrogates`), `parse` / `parse_string`, `DEFAULT_MAX_DEPTH = 128` (`MAX_ALLOWED_DEPTH = 1024`), `DEFAULT_MAX_ERRORS = 64`, graceful `oom_hit`.
- **Compact layout & hot path:** 24B `Value` (8B `#raw_union` payload + 8B `Span` + `_len: u32` + `kind` + `flags`), 56B `Member`, 24B `Comment`, ordered `Object` with FNV-1a open-addressing index (`>=16` members, last-write-wins); NEON SIMD chunk-0 peel string/whitespace scanning, Clinger float fast path, and staging stack. Zero-alloc query API: `object_get`, `object_has_key`, `object_get_path`, `object_get_{string,int,float,number,bool,object,array}`, `array_get`, `value_*`.
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=json`):** `JSONTestSuite` **95/95 `y_*`**, **188/188 `n_*`**, **35/35 `i_*`** (318/318); up to **561 MB/s** — beats `serde_json` **2.2×–4.1×**, `simd-json` borrowed **1.8×–2.3×**, and `jsonc-parser` **3.6×–6.1×**.

### 10.4 Standalone Markdown (`packages/md/`, `package mimir_md`, `M7500..M7649`)
- **Contract:** CommonMark 0.31.2 (`MD_OPTIONS_COMMONMARK`) + GFM (`MD_OPTIONS_GFM`: `.Tables`, `.Task_Lists`, `.Strikethrough`, `.Autolinks`, `.Footnotes`, `.Blockquote_Alerts`) + Frontmatter (`MD_OPTIONS_DOCS`: YAML/TOML/JSON frontmatter) via `parse`, `parse_string`, `parse_section`; NEON SIMD scanning, `DEFAULT_MAX_DEPTH = 128` (`MAX_HARD_DEPTH = 512`), `DEFAULT_MAX_LINK_PAREN_DEPTH = 32`, `DEFAULT_MAX_REF_EXPANSION_BYTES = 16 MiB` DoS guard.
- **AST & cross-engine bridges:** 16B `Node_Header{span, id, kind, flags, meta}` + 16B all-pointer `Block_Node`/`Inline_Node` unions, O(1) header getters, `walk_document`, `render_html`, `extract_plain_text`, `find_headings`/`find_links`/`find_autolinks`, `document_frontmatter`, and `find_code_blocks` / `find_code_blocks_by_lang` for zero-copy code-block handoff to `mimir:parser`, `mimir_css:parser`, `mimir_json`, `mimir_html`, `mimir_xml`, `mimir_yaml`, `mimir_toml`.
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=md`):** **655/655** CommonMark 0.31.2 spec tests, GFM + Frontmatter + fuzzer + DoS/OOM hardening; **96–159 MB/s**.

### 10.5 Standalone XML 1.0 + Namespaces 1.0 (`packages/xml/`, `package mimir_xml`, `M7650..M7699`)
- **Contract:** XML 1.0 (Fifth Edition) + XML Namespaces 1.0 (`XML_OPTIONS_DEFAULT`, `XML_OPTIONS_COMPACT`, `XML_OPTIONS_FRAGMENT` with `allow_fragment = true` for AI-prompt Markdown handoff) via `parse`, `parse_string`, `parse_section`; NEON SIMD scanning; XXE/billion-laughs safe by default (`allow_dtd_entities = false`, `DEFAULT_MAX_ENTITY_EXPANSIONS = 10_000`, entity cycle detection, `DEFAULT_MAX_DEPTH = 256`, `MAX_HARD_DEPTH = 1024`).
- **AST & query API:** 16B `Node_Header{span, id, kind, flags, meta}` + 16B all-pointer `Node` union (`Document`, `Element`, `Text`, `Cdata`, `Comment`, `Processing_Instruction`, `Doctype`, `Xml_Decl`), `walk_document`, `doc_root_element`, `element_attr*`, namespace-aware `element_attr*_ns` / `element_first_child*_ns`, `element_text` / `extract_element_text`.
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=xml`):** **153–476 MB/s**, **5 : 0 sweep** vs Rust `roxmltree 0.21.1` fat-LTO by **1.30×–2.64×**.

### 10.6 Standalone HTML5 (`packages/html/`, `package mimir_html`, `M7700..M7849`)
- **Contract:** WHATWG HTML5 state-machine tokenizer (`tokenizer_init`, `tokenizer_next`, `tokenizer_next_into`, full HTML5 named entity table) + lossless tooling parser (`parse`, `parse_string`, `parse_section`; `HTML_OPTIONS_DEFAULT`, `HTML_OPTIONS_STRICT`, `HTML_OPTIONS_TEMPLATE`), SVG & MathML foreign-content namespaces, `Known_Tag` bitsets, NEON SIMD scanning, `DEFAULT_MAX_DEPTH = 256` (`MAX_HARD_DEPTH = 1024`), `DEFAULT_MAX_RECOVERIES = 64`.
- **AST, template hooks & polyglot handoff:** 16B `Node_Header{span, id, kind, flags, meta}` + 16B all-pointer `Node` union (`Document`, `Doctype`, `Element`, `Text`, `Comment`, `Cdata`, `Processing_Instruction`, `Bogus`, `Interpolation`, `Directive_Block`), `{expr}`/`.Template_Expressions` & `{{expr}}`/`.Double_Mustache` hooks, `walk_document`, `attr_get`/`attr_value`, `query_elements_by_tag`, `script_kind`, and `find_embedded_sections` for zero-copy `<script>`/`<style>`/`style=""` handoff.
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=html`):** **6,820/6,820** `html5lib-tests`, **86/86** Biome HTML `ok/`; **76–344 MB/s** HTML parse, **186–456 MB/s** tokenize, **77 MB/s** polyglot E2E (HTML + JS/TS + CSS).

### 10.7 Standalone YAML 1.2.2 (`packages/yaml/`, `package mimir_yaml`, `M7850..M7999`)
- **Contract:** YAML 1.2.2 Core Schema multi-document stream & single-document parser (`parse`, `parse_string`, `parse_document`, `parse_embedded` for Markdown `---`-Frontmatter bridge), 32B token stream + NEON SIMD scanning, `DEFAULT_MAX_DEPTH = 128` (`MAX_ALLOWED_DEPTH = 1024`), `DEFAULT_MAX_ERRORS = 64`, `DEFAULT_MAX_ALIAS_EXPANSIONS = 10_000`.
- **Compact layout & zero-copy pointer-graph aliases:** 32B `Value` (8B `#raw_union` payload + optional `^Node_Props` anchor/tag/raw metadata + 8B `Span` + `_len: u32` + `kind`/`style`/`flags`), 72B `Mapping_Entry`, 16B `Comment`, seeded open-addressing hash index (`>=16` string keys); `*alias` resolves to zero-copy `Alias_Ref{target: ^Value, is_cycle}` with cycle detection and billion-laughs expansion budgets (`resolve_alias`, `map_get*`, `map_get_path`, `seq_get`, `value_*`).
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=yaml`):** **402/402** `yaml-test-suite`, **126/126** Biome YAML; **59–217 MB/s** — **15×–41×** vs C `libyaml`.

### 10.8 Polyglot Svelte 5.61.1 SFC & `.svelte.ts` Engine (`packages/svelte/`, `package mimir_svelte`, `H5000..=H5299`)
- **Composition & parser contract:** Full **Svelte 5.61.1** SFC parser (`parse`, `parse_string`, `SVELTE_OPTIONS_DEFAULT`, `SVELTE_OPTIONS_LOOSE`) composing `mimir:{parser,semantic}` + `mimir_css:{parser,semantic}` + `mimir_html` (zero HTML entity-table or NEON-SIMD duplication) over one host `Source_File` with exact `.svelte` host byte spans, `DEFAULT_MAX_DEPTH = 256` (`MAX_HARD_DEPTH = 1024`), `DEFAULT_MAX_RECOVERIES = 64`, and graceful `.Static_VM` OOM handling (`oom_hit`).
- **Compact AST & traversal:** **16B `Node_Header`** + **16B `Node` / `Attr_Item` pointer unions**, zero heap containers in the AST graph, `walk_document`/`walk_node`, `attr_get`, `find_components`, `find_directives`, `find_snippets`, `find_elements`.
- **Modern 2025–2026 Svelte 5.61.1 syntax** (full grammar & traps spec in [SVELTE_MODERN_SYNTAX.md](SVELTE_MODERN_SYNTAX.md)): inline `{const}` / `{let}` declaration tags (+ legacy `{@const}`), `{@attach}`, Async Svelte `await` in scripts/templates (`allow_async`), generic snippets `{#snippet name<T>(x: T)}`, `<script generics="...">`, opening-tag JS `//` & `/* */` comments, clsx `class={{...}}`/`class={[...]}`, function bindings `bind:prop={get, set}`, Declarative Shadow DOM `<template shadowrootmode><slot>`, `<svelte:boundary>`, `<svelte:options customRenderer=...>` & `loose` IDE error-recovery mode.
- **Unified cross-section semantic layer & runes (`analyze`, `analyze_svelte_module`):**
  - Recognizes and validates all **18 compiler-recognized runes** (`$state`[`.raw`/`.snapshot`/`.eager`], `$derived`[`.by`], `$effect`[`.pre`/`.tracking`/`.root`/`.pending`], `$props`[`.id`], `$bindable`, `$inspect`[`.with`/`.trace`], `$host`), plus standalone `.svelte.ts` / `.svelte.js` rune module analysis (`analyze_svelte_module`).
  - Builds a unified `<script module>` -> `<script>` -> template scope and reference chain (`module_scope`, `instance_scope`, `template_scope`, `is_script_symbol_used_in_template`, `find_runes_by_kind`) including `$store` auto-subscriptions (`Store_Sub`).
  - **Template-vs-CSS Scoped Unused Selector Matcher** (`match_scoped_css`, `H5250`/`H5251`): evaluates `<style>` rules against the template element graph with `:global(...)`/`:global`, CSS nesting `&`, dynamic `class:` / `{...spread}` over-approximation, `{#each}` self-sibling combinators, and bounded step/frontier DoS caps.
- **Verified conformance & ARM64 Pi 5 benchmarks (`make bench PKG=svelte`, `-o:speed`):**
  - Conformance & hardening: **32/32** official `svelte@5.61.1` `parser-modern/samples`, **129/131** Biome `ok/svelte` (+2 strict JS-invalid rejects), **60/60** Biome `error/svelte`, **600/600** deterministic PRNG fuzz, **10/10** tight 4–64 KiB `.Static_VM` OOM sweep, ASan clean.
  - Throughput: **55.5–64.4 MB/s** Full Polyglot Parse (Svelte + TS + CSS), **28.8–32.7 MB/s** Full Polyglot E2E (Parse + TS Semantic + Runes + CSS Semantic + Scoped CSS Matcher), **635 MB/s** pathological malformed recovery.

---

## 11. Build & Execution Roadmap

| Phase | Status | Branch & Packages | Exit Gate (Verified) |
|---|---|---|---|
| **Phase 0** | **Done** | `feat/phase0-scaffolding`: Repo rename (`mimir`), `docs/ARCHITECTURE.md`, `Makefile`, `scripts/`, `ols.json`, `odinfmt.json` | `make check`, `make test`, `make asan`, `make bench`, `make verify` green. |
| **Phase 1 (L0-L1)** | **Done** | `mimir:arena`, `mimir:span`, `mimir:str`, `mimir:source`, `mimir:diag` | `#assert` layouts, 0 leaks, ASan arena poisoning, UTF-16/WTF-8/JSONL/`apply_edits` golden tests pass. |
| **Phase 2 (L2-L3)** | **Done** | `mimir:syntax`, `mimir:ast` (180 JS+TS nodes, `Walk_Ctx`/`Visitor`/`Traverse_Visitor`, `node_at_offset`), `mimir:ecmascript` | Full `core:reflect` invariant suite + `Symbol_Flags` merging matrix + exhaustive op/prec LUT tests. |
| **Phase 3 (L4 Lexer)** | **Done** | `mimir:lexer` (256-dispatch, 64B NEON/SIMD, 512-slot PHF keywords, WTF-8 strings/templates, `Trivia_Builder`) | Oxc lexer suites pass; **10:0** vs Oxc `0.139.0` fat-LTO (up to 291 MB/s ARM64). |
| **Phase 4 (L4 JS Parser)** | **Done** | `mimir:parser` (`js_*.odin`, cover grammar, arrows, classes, modules, `Module_Record_Builder`) | `regex_div`, JS `misc/{pass,fail}`, `node_ids`, span monotonicity & partial-AST safety fuzz tests pass. |
| **Phase 5 (L4 TS + Regex)** | **Done** | `mimir:parser` (`ts_*.odin`, `ts_type_args.odin`, TLA `Unambiguous`, `Comment_Attacher`, `parse_section`), `mimir:regex` | **110/110** JS pass, **87/87** TS pass + **185/185** TS fail, **18:0** vs Oxc `0.139.0` (98 MB/s JS / 92 MB/s TS). |
| **Phase 6 (L4 CFG + L5 Semantic)** | **Done** | `mimir:cfg`, `mimir:semantic` (`Scoping`, `Ast_Nodes`, `Class_Table`, `Enum_Data`, 29 JS + 14 TS early checkers, `Dialect_Hooks`) | **43/43** CFG, **302/302** semantic + **197/197** pass, **6:0** vs Oxc `0.139.0` (142 MB/s, 1.46×), 0 leaks + ASan green. |
| **Phase 7 (Hardening & Smoke Tools)** | **Done** | `mimir:batch`, cross-layer benchmarks, JS/TS smoke tools (`examples/{mini_linter,ts_stripper,mini_formatter,svelte_adapter}.odin`), compact `README.md` | Smoke tools pass `panic_allocator` + ASan + strict `-vet*`; documented ARM64 benchmarks vs Oxc `0.139.0`. |
| **Phase 8 (TOML & Modern CSS Foundation)** | **Done** | `feat/css-foundation`: `packages/toml/` (`package mimir_toml`), `packages/css/` (`mimir_css:{syntax,lexer,ast,parser,values,semantic,batch}`), `examples/{css_linter,css_minifier}.odin`, full-stack `examples/svelte_adapter.odin`, `docs/CSS_MODERN_FEATURES.md` | Biome `ok/` **181/181**, `error/` **150/150**, `analyze/` **215/215**, 1,200-case fuzzer, 4–32 KiB `.Static_VM` OOM suite, **21:0** ARM64 Pi 5 sweep vs `cssparser v0.37.0` & `lightningcss v1.0.0-alpha.72`, `make verify` green across `core`/`css`/`toml`/`examples`. |
| **Phase 9 (JSON / JSONC)** | **Done** | `packages/json/` (`package mimir_json`, `M7300..M7499`), `bench/json/` | `JSONTestSuite` **95/95 `y_*`**, **188/188 `n_*`**, **35/35 `i_*`**, up to **561 MB/s** (**2.2×–4.1×** vs `serde_json`, **1.8×–2.3×** vs `simd-json` borrowed, **3.6×–6.1×** vs `jsonc-parser`), 0 leaks + ASan green. |
| **Phase 10 (Markdown CommonMark + GFM)** | **Done** | `packages/md/` (`package mimir_md`, `M7500..M7649`), `bench/md/` | **655/655** CommonMark 0.31.2 spec tests, GFM + Frontmatter + cross-engine code-block handoff + DoS/fuzzer hardening, **96–159 MB/s**, 0 leaks + ASan green. |
| **Phase 11 (WHATWG HTML5)** | **Done** | `packages/html/` (`package mimir_html`, `M7700..M7849`), `bench/html/` | **6,820/6,820** `html5lib-tests`, **86/86** Biome HTML `ok/`, SVG/MathML, `{expr}` template hooks, zero-copy `<script>`/`<style>`/`style=""` handoff, **76–344 MB/s** parse / **186–456 MB/s** tokenize / **77 MB/s** polyglot E2E, ASan green. |
| **Phase 12 (YAML 1.2.2 Core Schema)** | **Done** | `packages/yaml/` (`package mimir_yaml`, `M7850..M7999`), `bench/yaml/` | **402/402** `yaml-test-suite`, **126/126** Biome YAML, Markdown `---`-Frontmatter bridge, zero-copy pointer-graph aliases + billion-laughs/cycle guards, **59–217 MB/s** (**15×–41×** vs C `libyaml`), ASan green. |
| **Phase 13 (XML 1.0 + Namespaces 1.0)** | **Done** | `packages/xml/` (`package mimir_xml`, `M7650..M7699`), `bench/xml/` | XML 1.0 Fifth Ed + Namespaces 1.0 + `allow_fragment` AI-prompt MD handoff, **153–476 MB/s**, **5:0 sweep** vs Rust `roxmltree 0.21.1` fat-LTO (**1.30×–2.64×**), `make verify` green across 27 packages. |
| **Phase 14 (Svelte 5.61.1 SFC Engine)** | **Done** | `feat/svelte-package`: `packages/svelte/` (`package mimir_svelte`, `H5000..=H5299`), `bench/svelte/`, `docs/SVELTE_MODERN_SYNTAX.md` | Full Svelte 5.61.1 SFC + `.svelte.ts` engine composing `mimir:{parser,semantic}` + `mimir_css:{parser,semantic}` + `mimir_html` (all 18 runes, unified scopes + `$store`, Scoped CSS Matcher); **32/32** `svelte@5.61.1` `parser-modern/samples`, **129/131** Biome `ok/svelte` (+2 strict JS-invalid rejects), **60/60** Biome `error/svelte`, **600/600** PRNG fuzz, **10/10** 4–64 KiB `.Static_VM` OOM; **55.5–64.4 MB/s** Polyglot Parse, **28.8–32.7 MB/s** Polyglot E2E, **635 MB/s** malformed recovery; `make verify` green across all **28 packages**. |
