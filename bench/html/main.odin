package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import html "../../packages/html"

TARGET_CORPUS_BYTES :: 512 * 1024
WARMUP_ROUNDS       :: 3
TRIALS              :: 5
ITERS_PER_TRIAL     :: 8

Workload :: struct {
	name:     string,
	filename: string,
	text:     string,
	opts:     html.Parse_Options,
	iters:    int,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
	best_ms:     f64,
}

Workload_Summary :: struct {
	name:              string,
	bytes:             int,
	nodes:             u32,
	embedded_sections: int,
	arena_ratio:       f64,
	tokenize_only:     Trial_Stats,
	parse_html_only:   Trial_Stats,
	full_polyglot_e2e: Trial_Stats,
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
// 1. Real-world SPA HTML (~512 KiB)
// -----------------------------------------------------------------------------
make_realworld_spa_html :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Mimir Studio &mdash; Compiler Dashboard</title>
  <link rel="stylesheet" href="/assets/app.css">
  <style>
    :root { --bg: #0b1020; --fg: #e2e8f0; --accent: #38bdf8; }
    body { margin: 0; background: var(--bg); color: var(--fg); font-family: system-ui, sans-serif; }
    .card { border: 1px solid #1e293b; border-radius: 12px; padding: 16px; }
  </style>
</head>
<body>
  <header class="topbar" role="banner">
    <nav aria-label="Main Navigation"><a href="/">Home</a><a href="/docs">Docs</a><a href="/bench">Bench</a></nav>
  </header>
  <main id="app">
`)

	card := `    <article class="card" data-module="html" data-status="ready">
      <header class="card-head" style="display: flex; gap: 12px; align-items: center">
        <svg viewBox="0 0 24 24" width="20" height="20" aria-hidden="true"><path d="M4 12h16" stroke="currentColor" /><circle cx="12" cy="12" r="8" /></svg>
        <h2 class="title">Zero-Copy Arena AST &amp; NEON Scanning</h2>
      </header>
      <p class="desc">Compact 16-byte <code>Node_Header</code> structs keep hot traversal cache-resident while preserving exact host byte spans.</p>
      <ul class="metrics">
        <li><strong>Throughput:</strong> &gt; 250 MB/s on ARM64</li>
        <li><strong>Memory:</strong> single bump arena, zero leaks</li>
        <li><strong>Conformance:</strong> 6,820 html5lib cases</li>
      </ul>
      <footer class="actions"><button type="button" disabled>Inspect</button><input type="checkbox" checked></footer>
    </article>
`
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 512 {
		strings.write_string(&sb, card)
	}
	strings.write_string(&sb, `  </main>
  <script type="module">
    const cards = document.querySelectorAll(".card");
    export const totalCards = cards.length;
  </script>
</body>
</html>
`)
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 2. Entity-Heavy HTML (~512 KiB)
// -----------------------------------------------------------------------------
make_entity_heavy_html :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "<!DOCTYPE html><html><body><section>\n")
	chunk := `<p title="Copyright &copy; 2026 &mdash; A &amp; B &lt;C&gt; &quot;quoted&quot; &#x2713; &#128;">` +
		`Math &amp; Logic: &forall;x &isin; &reals;, &not;(&alpha; &and; &beta;) &hArr; (&not;&alpha; &or; &not;&beta;); ` +
		`contour &CounterClockwiseContourIntegral; f(z) dz = 2&pi;i &middot; &sum; Res &mdash; legacy &copy &reg &nbsp ` +
		`numeric &#65; &#x42; &#8594; &#x1F680; &notin; &notit; &apos;done&apos;.</p>` + "\n"
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 64 {
		strings.write_string(&sb, chunk)
	}
	strings.write_string(&sb, "</section></body></html>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 3. Table & List Implicit-Close HTML (~512 KiB)
// -----------------------------------------------------------------------------
make_table_implicit_close :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "<!DOCTYPE html><html><head><title>Implicit Tables</title><body>\n<table><thead><tr><th>ID<th>Package<th>Throughput<th>ArenaX<tbody>\n")
	row := "<tr><td>001<td>packages/html<td>412.5 MB/s<td>2.4x\n<tr><td>002<td>packages/css<td>298.1 MB/s<td>3.1x\n"
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 4096 {
		strings.write_string(&sb, row)
	}
	strings.write_string(&sb, "</table>\n<ul><li>Item A<li>Item B<li>Item C</ul>\n<p>First implicit paragraph<p>Second implicit paragraph\n<select><option>One<option>Two<optgroup label=\"G\"><option>Three</select>\n</body></html>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 4. Embedded-Heavy Polyglot HTML (~512 KiB: JS + CSS + inline style)
// -----------------------------------------------------------------------------
make_embedded_heavy_html :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Polyglot Bench</title></head><body>\n")
	block := `<section class="widget" style="display: grid; gap: 0.75rem; padding: 1rem">
  <style>
    .widget { --radius: 8px; border-radius: var(--radius); background: #0f172a; }
    .widget > h3 { color: #f8fafc; font-weight: 600; margin: 0; }
  </style>
  <h3 style="letter-spacing: 0.02em; color: #38bdf8">Embedded Component</h3>
  <script type="module">
    export function computeScore(items, weight) {
      let acc = 0;
      for (let i = 0; i < items.length; i++) {
        acc += items[i] * weight;
      }
      return acc;
    }
  </script>
</section>
`
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 64 {
		strings.write_string(&sb, block)
	}
	strings.write_string(&sb, "</body></html>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 5. Pathological Malformed HTML (~512 KiB)
// -----------------------------------------------------------------------------
make_pathological_malformed :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	unit := `<div a=1"2 b=><span>unclosed</bogus></br><!bad comment><!-- nested <!-- --!>a < 1 &unknown; <p>x</div></span><123 <>` + "\n"
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		strings.write_string(&sb, unit)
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

	// 1. Tokenize-only warmup & trials
	for _ in 0 ..< WARMUP_ROUNDS {
		tok: html.Tokenizer
		html.tokenizer_init(&tok, &ar, sf.text, 0, 0, sf.id, nil, html.Tokenizer_Options{decode_text = true})
		for {
			tk := html.tokenizer_next(&tok)
			if tk.kind == .Eof {
				break
			}
			checksum ~= u64(tk.kind)
		}
		arena.reset(&ar)
	}

	tok_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			tok: html.Tokenizer
			html.tokenizer_init(&tok, &ar, sf.text, 0, 0, sf.id, nil, html.Tokenizer_Options{decode_text = true})
			for {
				tk := html.tokenizer_next(&tok)
				if tk.kind == .Eof {
					break
				}
				checksum ~= u64(tk.span.end)
			}
			arena.reset(&ar)
		}
		tok_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.tokenize_only = compute_trial_stats(tok_trials, len(w.text), w.iters)

	// 2. Parse-HTML-only warmup & arena ratio
	parse_arena_bytes: uint
	for round in 0 ..< WARMUP_ROUNDS {
		res := html.parse(&ar, &sf, nil, w.opts)
		if res.oom_hit || res.doc == nil {
			fmt.eprintf("ERROR: workload %s failed parse (oom=%v)\n", w.name, res.oom_hit)
			os.exit(1)
		}
		if round == 0 {
			summary.nodes = res.doc.node_count
			parse_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}
	summary.arena_ratio = f64(parse_arena_bytes) / f64(len(w.text))

	parse_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			res := html.parse(&ar, &sf, nil, w.opts)
			checksum ~= u64(res.doc.node_count)
			arena.reset(&ar)
		}
		parse_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.parse_html_only = compute_trial_stats(parse_trials, len(w.text), w.iters)

	// 3. Full Polyglot E2E (HTML + embedded JS + embedded CSS + inline style="...")
	run_polyglot_once :: proc(ar: ^arena.Arena, sf: ^source.Source_File, opts: html.Parse_Options) -> (int, u64) {
		res := html.parse(ar, sf, nil, opts)
		if res.doc == nil {
			return 0, 0
		}
		secs, _ := html.find_embedded_sections(res.doc, arena.allocator(ar))
		acc := u64(res.doc.node_count)
		for sec in secs {
			switch sec.kind {
			case .Script:
				if sec.script_kind == .Classic_Js || sec.script_kind == .Module_Js {
					mk := source.Module_Kind.Module if sec.script_kind == .Module_Js else .Script
					jres := js_parser.parse_section(ar, sf, sec.span, source.descriptor_js(mk), nil)
					if jres.program != nil {
						acc ~= u64(len(jres.program.body))
					}
				}
			case .Style:
				cres := css_parser.parse_section(ar, sf, sec.span, nil, css_parser.Css_Parse_Options{
					source_opts = css_syntax.Css_Source_Options{embedding = .Embedded_Style},
				})
				if cres.sheet != nil {
					acc ~= u64(len(cres.sheet.items))
				}
			case .Inline_Style:
				ires := css_parser.parse_section(ar, sf, sec.span, nil, css_parser.Css_Parse_Options{
					source_opts = css_syntax.Css_Source_Options{embedding = .Inline_Declarations},
				})
				if ires.sheet != nil {
					acc ~= u64(len(ires.sheet.items))
				}
			}
		}
		return len(secs), acc
	}

	for round in 0 ..< WARMUP_ROUNDS {
		n_secs, acc := run_polyglot_once(&ar, &sf, w.opts)
		if round == 0 {
			summary.embedded_sections = n_secs
		}
		checksum ~= acc
		arena.reset(&ar)
	}

	poly_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< w.iters {
			_, acc := run_polyglot_once(&ar, &sf, w.opts)
			checksum ~= acc
			arena.reset(&ar)
		}
		poly_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.full_polyglot_e2e = compute_trial_stats(poly_trials, len(w.text), w.iters)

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

	workloads := [5]Workload{
		{
			name     = "realworld_spa_html",
			filename = "spa.html",
			text     = make_realworld_spa_html(ca),
			opts     = html.HTML_OPTIONS_DEFAULT,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "entity_heavy_html",
			filename = "entities.html",
			text     = make_entity_heavy_html(ca),
			opts     = html.HTML_OPTIONS_DEFAULT,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "table_implicit_close",
			filename = "table.html",
			text     = make_table_implicit_close(ca),
			opts     = html.HTML_OPTIONS_DEFAULT,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "embedded_heavy_html",
			filename = "embedded.html",
			text     = make_embedded_heavy_html(ca),
			opts     = html.HTML_OPTIONS_DEFAULT,
			iters    = ITERS_PER_TRIAL,
		},
		{
			name     = "pathological_malformed",
			filename = "malformed.html",
			text     = make_pathological_malformed(ca),
			opts     = html.HTML_OPTIONS_DEFAULT,
			iters    = ITERS_PER_TRIAL,
		},
	}

	fmt.println("==========================================================================================================================")
	fmt.println(" mimir_html Benchmark Suite (-o:speed, 5 trials, Median & Best-of-5 MB/s)")
	fmt.println("==========================================================================================================================")
	fmt.printf(
		"%-24s %7s %7s %5s | %9s %9s | %9s %9s | %9s %9s | %6s\n",
		"Workload",
		"Size",
		"Nodes",
		"Embed",
		"Tok Med",
		"Tok Best",
		"HTML Med",
		"HTML Best",
		"E2E Med",
		"E2E Best",
		"ArenaX",
	)
	fmt.println("--------------------------------------------------------------------------------------------------------------------------")

	for w in workloads {
		s := run_workload(w)
		fmt.printf(
			"%-24s %5.1fKB %7d %5d | %6.1fMB/s %6.1fMB/s | %6.1fMB/s %6.1fMB/s | %6.1fMB/s %6.1fMB/s | %5.2fx\n",
			s.name,
			f64(s.bytes) / 1024.0,
			s.nodes,
			s.embedded_sections,
			s.tokenize_only.median_mb_s,
			s.tokenize_only.best_mb_s,
			s.parse_html_only.median_mb_s,
			s.parse_html_only.best_mb_s,
			s.full_polyglot_e2e.median_mb_s,
			s.full_polyglot_e2e.best_mb_s,
			s.arena_ratio,
		)
	}
	fmt.println("==========================================================================================================================")
}
