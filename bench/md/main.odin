package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import md "../../packages/md"

TARGET_CORPUS_BYTES :: 512 * 1024
PATHOLOGICAL_BYTES :: 128 * 1024
WARMUP_ROUNDS :: 3
TRIALS :: 5
ITERS_PER_TRIAL :: 10

Workload :: struct {
	name:     string,
	filename: string,
	text:     string,
	opts:     md.Parse_Options,
	iters:    int,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
	best_ms:     f64,
}

Workload_Summary :: struct {
	name:             string,
	bytes:            int,
	blocks:           int,
	html_bytes:       int,
	parse_arena_x:    f64,
	parse_only:       Trial_Stats,
	parse_plus_html:  Trial_Stats,
}

compute_trial_stats :: proc(durations_sec: [TRIALS]f64, bytes_per_iter: int, iters_per_trial: int) -> Trial_Stats {
	sorted := durations_sec
	slice.sort(sorted[:])
	best_sec := sorted[0]
	median_sec := sorted[TRIALS / 2]

	total_mb := (f64(bytes_per_iter) * f64(iters_per_trial)) / 1e6
	return Trial_Stats{
		median_mb_s = total_mb / median_sec,
		best_mb_s   = total_mb / best_sec,
		median_ms   = (median_sec * 1000.0) / f64(iters_per_trial),
		best_ms     = (best_sec * 1000.0) / f64(iters_per_trial),
	}
}

// -----------------------------------------------------------------------------
// 1. CommonMark 0.31.2 spec.txt (~350 KiB if present, else synthetic spec fallback)
// -----------------------------------------------------------------------------
load_or_make_commonmark_spec :: proc(allocator: mem.Allocator) -> string {
	candidates := [?]string{
		"references/commonmark-spec/spec.txt",
		"../../references/commonmark-spec/spec.txt",
		"../../../references/commonmark-spec/spec.txt",
	}
	for path in candidates {
		data, err := os.read_entire_file(path, allocator)
		if err == nil && len(data) > 0 {
			return string(data)
		}
	}

	// Deterministic ~350 KiB CommonMark fallback corpus when references/ is absent.
	sb := strings.builder_make(0, 360 * 1024, allocator)
	chunk := `# Section Heading

Paragraph with *emphasis*, **strong emphasis**, ` + "`inline code`" + `, and [reference link][ref1].

> Blockquote containing a nested list:
>
> - First item with &amp; and &#42; entities
> - Second item with <https://commonmark.org>

1. Ordered step one
2. Ordered step two

` + "```markdown\n# Example inside fenced block\n*not parsed*\n```\n\n[ref1]: https://spec.commonmark.org/0.31.2/ \"CommonMark\"\n\n---\n\n"

	for strings.builder_len(sb) < 350 * 1024 {
		strings.write_string(&sb, chunk)
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 2. Docs GFM-Heavy (~500 KiB: frontmatter, tables, tasklists, alerts, footnotes, TS/CSS blocks)
// -----------------------------------------------------------------------------
make_docs_gfm_heavy :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `---
title: "Mimir Compiler Foundation Documentation"
author: "Mimir Team"
version: 2 # stable release
tags: odin, compiler, markdown, gfm
---

# Mimir Documentation Suite

`)

	chunk := `## Engine Subsystem Overview

> [!NOTE]
> All AST nodes live in a single bump-allocated virtual arena with zero implicit heap allocations.

The pipeline parses **Markdown**, ~~legacy regex hacks~~, and embedded ` + "`TypeScript`" + ` / ` + "`CSS`" + ` blocks[^arch].
See https://mimir.dev/docs/architecture(v2) or www.example.org/spec for details, or mail team+docs@mimir.dev.

| Module | Align Left | Centered | Throughput | Notes |
| :--- | :--- | :---: | ---: | --- |
| ` + "`packages/md`" + ` | CommonMark + GFM | 655/655 | > 100 MB/s | Zero-copy ` + "`a | b`" + ` & c\|d |
| ` + "`packages/css`" + ` | CSS4 + Nesting | 100% | > 150 MB/s | Host spans preserved |
| ` + "`packages/toml`" + ` | TOML v1.0.0 | 100% | > 200 MB/s | Frontmatter handoff |

### Verification Checklist

- [x] Zero-regression CommonMark 0.31.2 compliance
- [x] GFM tables, task lists, strikethrough, autolinks, footnotes, alerts
- [ ] Downstream linter rule integration

` + "```ts filename=\"engine.ts\"\nexport interface Span {\n\treadonly start: number;\n\treadonly end: number;\n}\nexport const spanLen = (s: Span): number => s.end - s.start;\n```\n\n" +
		"```css\n.doc-card {\n\tdisplay: grid;\n\tgap: 1rem;\n\tcolor: #0f172a;\n}\n```\n\n"

	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		strings.write_string(&sb, chunk)
	}
	strings.write_string(&sb, "[^arch]: Arena-backed AST nodes guarantee O(1) teardown via single `arena.reset(&a)`.\n\n    Multi-paragraph footnote continuation with **formatting**.\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 3. Prose & Links-Heavy (~500 KiB: emphasis, strong, links, autolinks, entities)
// -----------------------------------------------------------------------------
make_prose_links_heavy :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	chunk := `In modern compiler tooling, *predictable latency* and **cache-friendly layouts** matter far more than micro-benchmarks on trivial inputs. When processing [technical prose](https://example.com/prose "Technical Prose") alongside [reference links][ref-doc] and bare URLs like https://spec.commonmark.org/0.31.2/#emphasis-and-strong-emphasis or www.github.com/features, a parser must decode HTML5 entities such as &copy;, &mdash;, &amp;, &#x2713;, and &#8594; without quadratic backtracking.

Developers frequently combine ` + "`inline_code`" + `, *italic **nested bold***, ~~deprecated APIs~~, and contact addresses like maintainers@compiler-tooling.dev inside dense paragraphs. Even with punctuation like (https://example.org/wiki/Markdown_(markup_language))! or www.google.com/search?q=odin&hl;, extended autolinks must trim cleanly while preserving exact byte offsets.

`

	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		strings.write_string(&sb, chunk)
	}
	strings.write_string(&sb, "[ref-doc]: https://mimir.dev/reference \"Reference Guide\"\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 4. Pathological Stress (~128 KiB: unmatched *, _, [, `, <!--, ~)
// -----------------------------------------------------------------------------
make_pathological_stress :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, PATHOLOGICAL_BYTES + 4096, allocator)
	unit := "*a _b [c `d ``e <!-- f ~g ~~h ~~~i <span a=1 "
	for strings.builder_len(sb) < PATHOLOGICAL_BYTES {
		strings.write_string(&sb, unit)
		if strings.builder_len(sb) % 256 < len(unit) {
			strings.write_string(&sb, "\n\n")
		}
	}
	return strings.to_string(sb)
}

run_workload :: proc(w: Workload) -> Workload_Summary {
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, w.filename, w.text, {})
	assert(sf_err == nil)
	defer source.destroy(&sf)

	ar: arena.Arena
	assert(arena.init(&ar, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 64 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&ar)

	summary := Workload_Summary{
		name  = w.name,
		bytes = len(w.text),
	}
	checksum: u64

	// 1. Parse-Only warmup + arena expansion measurement
	parse_arena_bytes: uint
	for round in 0 ..< WARMUP_ROUNDS {
		res := md.parse(&ar, &sf, nil, w.opts)
		if res.oom_hit || res.doc == nil {
			fmt.eprintf("ERROR: workload %s failed parse (oom=%v)\n", w.name, res.oom_hit)
			os.exit(1)
		}
		if round == 0 {
			summary.blocks = len(res.doc.blocks)
			parse_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}
	summary.parse_arena_x = f64(parse_arena_bytes) / f64(len(w.text))

	parse_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := md.parse(&ar, &sf, nil, w.opts)
			checksum ~= u64(len(res.doc.blocks)) ~ u64(res.doc.header.id)
			arena.reset(&ar)
		}
		parse_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.parse_only = compute_trial_stats(parse_trials, len(w.text), w.iters)

	// 2. Parse + HTML render warmup & trials
	for round in 0 ..< WARMUP_ROUNDS {
		res := md.parse(&ar, &sf, nil, w.opts)
		html, herr := md.render_html(res.doc, arena.allocator(&ar))
		if herr != .None {
			fmt.eprintf("ERROR: workload %s failed render_html (%v)\n", w.name, herr)
			os.exit(1)
		}
		if round == 0 {
			summary.html_bytes = len(html)
		}
		arena.reset(&ar)
	}

	html_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := md.parse(&ar, &sf, nil, w.opts)
			html, _ := md.render_html(res.doc, arena.allocator(&ar))
			checksum ~= u64(len(html))
			arena.reset(&ar)
		}
		html_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.parse_plus_html = compute_trial_stats(html_trials, len(w.text), w.iters)

	if checksum == 0xFFFFFFFFFFFFFFFF {
		fmt.eprintln("unreachable", checksum)
	}
	return summary
}

main :: proc() {
	corpus_arena: arena.Arena
	assert(arena.init(&corpus_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 16 * mem.Megabyte,
		commit_size  = 2 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&corpus_arena)

	ca := arena.allocator(&corpus_arena)

	workloads := [4]Workload{
		{
			name     = "commonmark_spec_txt",
			filename = "spec.txt",
			text     = load_or_make_commonmark_spec(ca),
			opts     = md.MD_OPTIONS_COMMONMARK,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "docs_gfm_heavy",
			filename = "docs.md",
			text     = make_docs_gfm_heavy(ca),
			opts     = md.MD_OPTIONS_DOCS,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "prose_links_heavy",
			filename = "prose.md",
			text     = make_prose_links_heavy(ca),
			opts     = md.MD_OPTIONS_GFM,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "pathological_stress",
			filename = "stress.md",
			text     = make_pathological_stress(ca),
			opts     = md.MD_OPTIONS_GFM,
			iters    = ITERS_PER_TRIAL,
		},
	}

	fmt.println("=====================================================================================================")
	fmt.println(" mimir_md Benchmark Suite (-o:speed, 5 trials, Median & Best-of-5 MB/s)")
	fmt.println("=====================================================================================================")
	fmt.printf(
		"%-22s %8s %7s | %10s %10s | %10s %10s | %7s\n",
		"Workload",
		"Size",
		"Blocks",
		"Parse Med",
		"Parse Best",
		"HTML Med",
		"HTML Best",
		"ArenaX",
	)
	fmt.println("-----------------------------------------------------------------------------------------------------")

	for w in workloads {
		s := run_workload(w)
		fmt.printf(
			"%-22s %6.1fKB %7d | %7.1fMB/s %7.1fMB/s | %7.1fMB/s %7.1fMB/s | %6.2fx\n",
			s.name,
			f64(s.bytes) / 1024.0,
			s.blocks,
			s.parse_only.median_mb_s,
			s.parse_only.best_mb_s,
			s.parse_plus_html.median_mb_s,
			s.parse_plus_html.best_mb_s,
			s.parse_arena_x,
		)
	}
	fmt.println("=====================================================================================================")
}
