# Odin & Mimir Empirically Verified Performance Patterns

- **Verified Against:** `odin dev-2026-12` on ARM64 Linux (Raspberry Pi 5, 4C) and x86_64 Linux (Ryzen 5 7600, 6C/12T) across `packages/core`, `packages/check`, `packages/astro`, `packages/html`, `packages/css`, `packages/json`, `packages/xml`, `packages/yaml`.
- **Policy (Zero Folklore):** Every pattern below was verified by `perf`, `objdump`, and A/B benchmarks on real workloads and conformance corpora. Do **not** add speculative advice, unmeasured heuristics, or stale absolute throughput numbers here. Always record **Applicability & Caveats** alongside every pattern so later work never misapplies a shortcut.

---

## 1. Engineering Discipline: Correctness First, Profile-Guided Tuning Second

1. **Good defaults from line 1 (low-risk, high-value, keep code clean):**
   - Arena-backed AST/IR (`mimir:arena`), zero-copy source slices, `skip_module_record = true` for embedded parsers, `Embedded_Session` reuse for embedded JS/TS expressions, stack-backed `Scratch` buffers for recursive parser children/attrs, and packed struct field ordering.
2. **Micro-optimizations ONLY after correctness gates pass:**
   - Do **not** complicate a new parser/pass with `= ---`, manual uninit writes, or tricky fused SIMD before unit, conformance, fuzz, leak-tracking, and ASan tests are green.
   - Once green, profile with `perf` + `objdump` and target the actual top hotspots. Re-run the full verification gate (including ASan + tight-arena OOM + corpus tests) after every optimization round.

---

## 2. Verified Hot-Path Patterns

### P1. Avoid Hidden Stack `memset` from `map` Fields or Large Cold Locals
- **Symptom:** Unexpected `__memset_*` samples (3–6%+) inside hot per-tag or per-node procedures, even when a local struct is declared with `= ---`.
- **Root cause:** Embedding a `map[K]V` value directly inside a stack struct (e.g., an inline-plus-overflow duplicate tracker like `Seen_Attrs`) causes LLVM/Odin to emit a full-struct `memset` on entry (observed: 304 B `memset` on every tag in `parse_tag_attrs`). Similarly, large cold option/diagnostic structs initialized inside a hot loop inflate stack setup.
- **Pattern:**
  - Keep overflow maps as a cold pointer (`overflow: ^map[K]V = nil`) allocated in the arena only when the inline capacity is exceeded, and move the overflow/map logic to `@(cold) #force_no_inline` helpers.
  - Keep `inline_buf: [N]T` in a plain POD struct (`= ---`, explicitly setting `inline_len = 0` and `overflow = nil`).
  - Move cold fallback/diagnostic paths into `@(cold) #force_no_inline` procs.
- **Caveats & when NOT to apply:**
  - **Never** rely on `= ---` without verifying via `objdump` that no `memset` was emitted AND that no uninitialized slot can ever be read before `inline_len` advances.
  - If the procedure can be called recursively (e.g., nested JSX inside attribute expressions), keep the inline buffer on the stack (not as a single shared field on `Parser`) so re-entrancy stays sound.

### P2. Stack-Backed `Scratch($T)` Instead of `[dynamic]T` for Recursive Parser Buffers
- **Symptom:** High samples in `runtime::_resize_dynamic_array`, `runtime::append_elem`, and `arena::_allocator_proc` inside recursive element/attribute/list parsers.
- **Root cause:** Calling `resize(&dyn_arr, base)` to pop back to a frame watermark invokes `runtime::_resize_dynamic_array` on every node; `append(&dyn_arr, x)` routes through `mem.Allocator` (`_allocator_proc`) on growth and emits runtime call overhead even when capacity suffices.
- **Pattern:**
  - Use a lightweight `Scratch($T) :: struct { data: [^]T, len: int, cap: int }` backed initially by an uninitialized stack array (`[32]Open_Entry = ---`, `[64]Node = ---`, `[16]Attr_Item = ---`) in the top-level `parse()` entry point.
  - `#force_inline scratch_push`: `if intrinsics.likely(n < s.cap) { s.data[n] = val; s.len = n + 1; return true }` with `@(cold) #force_no_inline _scratch_push_grow` spilling to `arena.alloc_slice(p.a, T, max(s.cap * 2, 32))`.
  - `#force_inline scratch_truncate`: `s.len = base` (single store, zero runtime call).
- **Caveats & when NOT to apply:**
  - Stack-backed slices must **never escape** `parse()` — always clone the final slice into the arena (`clone_nodes` / `clone_attrs`) before truncating.
  - Keep initial stack arrays modest (a few KiB total) so deeply nested host calls or constrained stacks stay safe; rely on the arena spill for deep/huge inputs (verify with 1500+ nesting depth fuzz tests + ASan).
  - For tiny files (e.g., 100–200 B fixtures), stack backing beats `non_zero_reserve` in the arena because it avoids per-file upfront arena allocations.

### P3. Reuse Heavy Embedded Parser Sessions (`Embedded_Session` + Re-Entrancy Chaining)
- **Symptom:** Heavy stack zeroing / init overhead when a host language (Astro, Svelte, Vue, HTML) parses many short `{expr}` snippets via `js_parser.parse_expression_prefix`.
- **Root cause:** Each standalone `parse_expression_prefix` call initializes a full ~1.8 KB `Parser` + `Lexer` (`Module_Record_Builder`, `Trivia_Builder`, `Parse_State`). Worse, a single non-reentrant reusable session falls back to full stack-local `Parser` init whenever a `host_primary_expr_hook` nests markup inside `{items.map(() => <Card .../>)}`.
- **Pattern:**
  - Use `mimir:parser.Embedded_Session` (`embedded_session_init` lazily once per file, `embedded_session_parse_expression_prefix` per expression) with `skip_module_record = true`.
  - Rely on `Embedded_Session.nested` lazy chaining so nested markup-in-JS-in-markup expressions also reuse arena-allocated sessions.
  - Gate lexer host-stop checks on the rare trigger bytes (e.g., `'{'`, `'}'`, `'<'`) so ~98% of tokens stay on the inlined fast path.
- **Caveats & when NOT to apply:**
  - `Embedded_Session` is strictly **single-threaded per file** and owns a reference to `host_sf` and `arena` — never share one across threads or across arena resets.
  - `embedded_session_parse_expression_prefix` intentionally skips resetting/returning `present_kinds` because `Prefix_Expr_Result` does not expose `Program.present_kinds`. Do **not** reuse this shortcut for full-program parsing where `Program.present_kinds` invariants are required.
  - When resetting a reused `Parse_State`, conditionally clear only containers with `len(c) > 0` to avoid empty-map clearing overhead while never leaking stale state between expressions.

### P4. Direct In-Place Arena Writes (`alloc_uninit`) & Inline Small-Slice Copy
- **Symptom:** High `__memmove_*` overhead in AST-heavy parsers even with bump arena allocation.
- **Root cause:**
  1. Constructing an 80–128 B struct literal on the stack and passing it by value to a generic `alloc_node(p, Foo{...})` causes stack construction + copy into the arena.
  2. Calling `copy(dst, src)` (`memmove@GLIBC` via PLT) for 1–4 element slices (the ~90% common case for HTML/Astro/Svelte `attrs` and `children`) pays PLT + dispatch overhead for 16–64 bytes.
- **Pattern:**
  - Allocate with `arena.alloc_uninit(p.a, T)` via a `#force_inline` helper and write every field directly onto the returned `^T`.
  - For tiny slice clones (`n <= 4`), use a direct `for i in 0 ..< n { dst[i] = items[i] }` loop; use `copy(dst, items)` for `n > 4`.
- **Caveats & when NOT to apply:**
  - **CRITICAL (`arena.reset` dirty memory):** `arena.alloc_uninit` does **NOT** zero memory after `arena.reset()`. Every single field of `T` **MUST** be explicitly assigned on every code path; forgetting even one `bool` or pointer field introduces silent state-reuse bugs that only surface on arena reuse! Verify by running multi-iteration arena-reuse tests and fuzzing with `arena.reset()`.
  - If a struct has many rarely-set optional fields (e.g., `Document`, `Script_Block`, `Style_Block` parsed once per file), prefer zero-initialized `arena.alloc` / `alloc_clone` for safety — only use `alloc_uninit` field-by-field on proven high-frequency nodes (`Text`, `Element`, `Component`, `Attribute`, `Directive`, `Expression`).

### P5. Single-Pass Scanning, `@(rodata)` 256-Byte LUTs & Fused SIMD Flags
- **Symptom:** Repeated rescans of the same bytes (tag/attr name scan + uppercase scan + colon/hyphen scan; text scan + entity decode scan; closing-tag peek + closing-tag re-consume; regex-vs-division state tracking on every identifier).
- **Root cause:** Multiple linear passes over short slices add branch mispredictions, function calls, and extra memory reads.
- **Pattern:**
  - Combine stop checks and character-class flags (`TAG_STOP`, `ATTR_STOP`, `UPPER`, `COLON`, `DOT`, `HYPHEN`) into a single compile-time `@(rodata) [256]u8` LUT (`'A' ..= 'Z' = FLAG_UPPER`, etc. — note `@(rodata)` requires a constant initializer in Odin, not a proc call).
  - Track rare-path triggers (`&` or `\r` for HTML entity decoding, `\` for string escapes) inside the same 16-byte SIMD scan loop using masked `extract_msbs` before the stop lane (`(u16(1) << tz) - 1`), skipping entity decoding completely when clean.
  - Consume matching top-of-stack closing tags directly when detected instead of rewinding and re-scanning.
  - For rare disambiguations (e.g., JS regex vs division `/` in frontmatter/`<script>` scanners), use **lazy backward inspection** only when a lone `/` is actually encountered instead of tracking token state on every identifier.
  - Guard common fast exits (`>` / `/>` with zero attrs, immediate `=` after attr name, immediate `"` / `'` / `{` after `=`, immediate `>` after attr value) to bypass whitespace-skipping calls.
- **Caveats & when NOT to apply:**
  - Double-check SIMD boundary handling for the **exact stop byte** vs bytes *before* the stop byte (when `tz == 0`, `(u16(1) << 0) - 1 == 0`, so never mask in the stop byte itself!).
  - When a fast path skips `decode_html_entities`, verify that **both** `&` and `\r` (CRLF normalization per WHATWG HTML spec) trigger the decode path!
  - Always handle EOF and `< 16` trailing bytes identically in the scalar tail loop.

### P6. Struct Field Packing & Padding Hygiene
- **Symptom:** Bloated arena footprint and lower L1/L2 cache density for high-frequency AST/IR structs.
- **Root cause:** Mixing `bool`/`u8` flags between 8-byte pointers/slices/strings wastes 7 bytes per gap.
- **Pattern:** Order fields descending by alignment (16 B slices/strings → 8 B pointers/spans → 4 B IDs/u32 → 2 B → 1 B enums/bools/bit_sets) and pin hot header/union layouts with compile-time `#assert(size_of(...) == ...)` and `#assert(offset_of(...) == ...)`.
- **Caveats:** Only pack fields that belong together logically; avoid sacrificing clarity on cold once-per-program config structs.

### P7. OS I/O, Resolver Caching & Concurrency Scaling (`packages/check` & CLI Tools)
- **Symptom:** Cold-CLI wall time dominated by serial syscalls (`statx`, `readlink`, `open`+`fstat`+`alloc`), directory traversal, or dynamic array growth in binder/symbol tables; diminishing or negative returns from spawning SMT worker threads.
- **Pattern:**
  - **Small-file stack read buffer (8 KiB):** Read typical source files into an 8 KiB buffer first to avoid an extra `stat` + exact-size allocation syscall pair, with a clean fallback loop for files `>= 8 KiB` and short reads/errors.
  - **Linux `getdents` + `d_type`:** Avoid per-entry `stat` during directory globbing when `d_type` is known (`DT_REG`/`DT_DIR`).
  - **Positive path / VFS caching:** Reuse discovered project file paths during module resolution when bound to the same immutable snapshot/VFS.
  - **Pre-reserve binder/checker arrays** using bounded heuristics from file/AST size.
  - **Linux Arena THP (`MADV_HUGEPAGE`):** Opt-in only on large arenas (`>= 2 MiB` committed), automatically disabled under ASan.
  - **Physical-core worker sizing:** For memory-/cache-bound passes (like multi-file typechecking), cap default worker count near physical cores rather than logical SMT threads when scaling saturates.
- **Caveats & when NOT to apply:**
  - **`getdents` / `d_type`:** Filesystems like XFS/OverlayFS return `DT_UNKNOWN`, and symlinks return `DT_LNK` — **always** fall back to `stat` for `DT_UNKNOWN` and `DT_LNK`, and keep portable `core:os` implementations for non-Linux targets (verify `darwin_arm64` cross-check!).
  - **Path caching:** Only valid within a single immutable compilation snapshot / VFS generation; invalidate in watch/LSP mode on FS changes.
  - **THP (`MADV_HUGEPAGE`):** Can increase RSS on small/short-lived CLI runs — keep opt-in and check RSS bounds on 100-file and 500-file workloads.
  - **Worker counts:** Do **not** assume one worker formula fits every pass (CPU-bound parsing scales differently from memory-bound checking). Always measure 1 / 2 / 4 / physical / logical workers on real multi-core hardware.

---

## 3. Verified Non-Wins & Anti-Patterns (Do Not Repeat)

| Temptation | Empirical Finding in Mimir | Policy |
|---|---|---|
| Switching default builds to `-microarch:native` or `-o:aggressive` | Across all 16 benchmark suites on x86_64 Ryzen 5 7600, median native/speed ratio was **~1.00×** (slight regressions in `regex` 0.93×, `xml` 0.96×, `md` 0.97×; check CLI 500-file neutral). Both `-o:speed` and `-microarch:native` already emit true SIMD (`pmovmskb` / AVX-512 masks) with zero scalarization. | Keep `-o:speed` as the standard benchmark & release baseline. |
| Passing `-no-bounds-check` globally to boost benchmark scores | Unfair comparison against bounds-checked references (Rust/Go) and measured delta on `check` CLI was <1%. | **Never** disable global bounds checks for benchmarks; use scoped `#no_bounds_check` only on small, provably bounds-safe inner scan loops. |
| Benchmarking only on ARM64 (Pi 5) or only on synthetic fixtures | Architecture ratios differ significantly between 4C ARM64 and 6C/12T x86_64 (different IPC, cache, SMT, Go `GOMAXPROCS` scaling). Synthetic workloads can also hide small-file startup/per-file init costs. | Always benchmark on **both** Pi 5 and x86_64 when tuning hot paths, and include real-world multi-file / conformance corpora (e.g., 408 official `.astro` fixtures) alongside 512 KiB throughput workloads. |
| Asymmetric reference benchmarks (e.g., comparing Mimir CSS+JS+HTML against a parser that skips CSS) | Misleads optimization priorities and invalidates comparisons. | Always match feature flags 1:1 with the reference tool in comparison harnesses, and clearly label any asymmetric E2E numbers. |

---

## 4. Profiling & Binary Audit Commands (Linux)

```bash
# 1. Cycle hotspot profile (works even under perf_event_paranoid=2)
perf record -e cycles:u -c 100000 -o /tmp/probe.perf.data /tmp/my-bench
perf report -i /tmp/probe.perf.data --stdio --no-children --sort=symbol --percent-limit=0.5 | head -n 40

# 2. User-space callchains (under perf_event_paranoid=2)
perf record -g --user-callchains -e cycles:u -c 100000 -o /tmp/probe-cg.perf.data /tmp/my-bench
perf report -i /tmp/probe-cg.perf.data --stdio --no-children -g graph,0.4,caller --percent-limit=1.0 | head -n 100

# 3. Audit hot functions for hidden memset / memmove / dynamic-array resize calls
objdump -d /tmp/my-bench | awk '
/^0000.*<.*>:/ { fn = $0 }
/call.*<memset|call.*<memmove|call.*<memcpy|call.*_resize_dynamic_array/ {
    if (fn ~ /TARGET_PKG_OR_PROC/) { print fn "  -->  " $0 }
}'
```

---

## 5. Maintaining This Document

When future optimization work uncovers a new reusable Odin/Mimir performance pattern (e.g., in `packages/svelte`, formatter, linter, bundler, or `check/astro`):
1. Verify the root cause via `perf` / `objdump` / `strace` and confirm an A/B win without weakening correctness, spans, diagnostics, or memory safety.
2. Append a compact entry using the **Symptom → Root cause → Pattern → Caveats & when NOT to apply** format.
3. If a suspected optimization turned out to be neutral or harmful, record it in **Section 3 (Verified Non-Wins)** so future agents do not waste cycles rediscovering it.
