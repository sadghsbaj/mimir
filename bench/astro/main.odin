#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import astro "../../packages/astro"

TARGET_CORPUS_BYTES :: 512 * 1024
WARMUP_ROUNDS       :: 3
TRIALS              :: 5
ITERS_PER_TRIAL     :: 8

Workload :: struct {
	name:         string,
	filename:     string,
	text:         string,
	expect_clean: bool,
	iters:        int,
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
	tpl_arena_x:       f64,
	full_arena_x:      f64,
	e2e_arena_x:       f64,
	template_only:     Trial_Stats,
	full_polyglot:     Trial_Stats,
	full_e2e_semantic: Trial_Stats,
}

@(require_results)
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
// 1. Realistic Astro 5/6/7 Dashboard Page (~512 KiB: TS frontmatter + template + CSS)
// -----------------------------------------------------------------------------
@(require_results)
make_dashboard_astro_ts :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, `---
import Layout from '../layouts/Layout.astro';
import StatusBadge from '../components/StatusBadge.astro';
import LiveChart from '../components/LiveChart.svelte';
import UserMenu from '../components/UserMenu.astro';

export interface ServiceMetric {
  id: string;
  service: string;
  region: string;
  p99Ms: number;
  errorRate: number;
  active: boolean;
}

export interface Props {
  title?: string;
  metrics: ServiceMetric[];
  accentColor?: string;
}

export const prerender = false;
const { title = 'Mimir Telemetry', metrics, accentColor = '#2563eb' } = Astro.props;
const healthyCount = metrics.filter((m) => m.active && m.errorRate < 0.01).length;
const summary = { total: metrics.length, healthy: healthyCount };
---
<!DOCTYPE html>
<Layout title={title}>
  <header class="topbar" transition:name="header">
    <h1>{title}</h1>
    <UserMenu server:defer>
      <span slot="fallback" class="skeleton">Loading user...</span>
    </UserMenu>
  </header>
  <main class:list={["dashboard", { healthy: healthyCount > 0 }]}>
    <LiveChart client:visible={{ rootMargin: "120px" }} data={metrics} />
`)

	for i := 0; strings.builder_len(sb) < TARGET_CORPUS_BYTES - 12000; i += 1 {
		strings.write_string(&sb, `    <section class="panel" data-panel="p`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, `" transition:name="panel-`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, `">
      <div class="panel-head">
        <h2>Cluster `)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, ` &mdash; {summary.healthy}/{summary.total}</h2>
        <StatusBadge ok={healthyCount > 0} label=` + "`cluster-")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, "-${title}`" + ` />
      </div>
      <ul class="metric-list">
        {metrics.map((m) => (
          <li class="metric-row" data-id={m.id}>
            <span class="svc">{m.service}</span>
            <span class="reg">{m.region}</span>
            <strong class="p99">{m.p99Ms}ms</strong>
          </li>
        ))}
      </ul>
      {healthyCount === 0 && <p class="alert">All services degraded</p>}
    </section>
`)
	}

	strings.write_string(&sb, `  </main>
</Layout>
<script>
  const panels = document.querySelectorAll('.panel');
  for (const el of panels) {
    el.addEventListener('click', () => {
      el.classList.toggle('expanded');
    });
  }
</script>
<style define:vars={{ accentColor }}>
  .topbar { display: flex; align-items: center; justify-content: space-between; border-bottom: 1px solid #e5e7eb; }
  .dashboard { display: grid; gap: 1rem; padding: 1.5rem; }
  .panel {
    border: 1px solid #d1d5db;
    border-radius: 8px;
    padding: 1rem;
    & > .panel-head { display: flex; justify-content: space-between; }
    .metric-list { list-style: none; margin: 0; padding: 0; }
    .metric-row { display: grid; grid-template-columns: 2fr 1fr 1fr; gap: 0.5rem; }
    .metric-row + .metric-row { border-top: 1px solid #f3f4f6; }
    .p99 { color: var(--accentColor); font-weight: 700; }
  }
  .alert { color: #dc2626; font-weight: 600; }
  :global(.dark) .panel { background: #111827; border-color: #374151; }
</style>
`)
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 2. Template-Heavy Astro Markup (~512 KiB)
// -----------------------------------------------------------------------------
@(require_results)
make_template_heavy_astro :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, "---\nconst label = 'Item';\nconst active = true;\nconst extra = { 'data-ok': '1' };\n---\n<div class=\"root\">\n")
	for i := 0; strings.builder_len(sb) < TARGET_CORPUS_BYTES - 128; i += 1 {
		strings.write_string(&sb, `  <article class:list={["card", { active }]} id="c-`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, `" data-idx=`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, ` {...extra}>
    <header><h3 class="title">{label} #`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, `</h3><time datetime="2026-12-19">Today</time></header>
    <p class="desc">Fast native Astro template parsing &amp; diagnostics for node `)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, `.</p>
    <a href=https://example.com/item/`)
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, ` data-astro-prefetch="hover">Open</a>
  </article>
`)
	}
	strings.write_string(&sb, "</div>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 3. Script + Style Heavy Polyglot (~240 KB TS + ~240 KB CSS)
// -----------------------------------------------------------------------------
@(require_results)
make_script_style_heavy_astro :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	strings.write_string(&sb, "---\ninterface Row { id: number; score: number; tag: string; }\n")
	for i := 0; strings.builder_len(sb) < 180 * 1024; i += 1 {
		strings.write_string(&sb, "function computeMetric")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, "(rows: Row[], bias: number): number {\n  let acc = bias;\n  for (const r of rows) { acc += r.score * ")
		fmt.sbprint(&sb, (i % 7) + 1)
		strings.write_string(&sb, "; }\n  return acc;\n}\n")
	}
	strings.write_string(&sb, "const total = computeMetric0([{ id: 1, score: 10, tag: 'a' }], 1);\n---\n<main class=\"heavy\"><h1>{total}</h1><p class=\"lead\">Polyglot</p></main>\n<script>\n")
	for i := 0; strings.builder_len(sb) < 250 * 1024; i += 1 {
		strings.write_string(&sb, "const handler")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, " = (v: number): number => v + ")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, ";\n")
	}
	strings.write_string(&sb, "</script>\n<style>\n")
	for i := 0; strings.builder_len(sb) < TARGET_CORPUS_BYTES - 128; i += 1 {
		strings.write_string(&sb, ".heavy { --tok-")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, ": ")
		fmt.sbprint(&sb, (i % 16) + 1)
		strings.write_string(&sb, "px; padding: var(--tok-")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, "); }\n.heavy > .lead { margin-top: ")
		fmt.sbprint(&sb, (i % 8) + 1)
		strings.write_string(&sb, "px; opacity: 0.9; }\n")
	}
	strings.write_string(&sb, "</style>\n")
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 4. Pathological Malformed Input (~512 KiB Recovery Stress)
// -----------------------------------------------------------------------------
@(require_results)
make_pathological_malformed_astro :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 16384, allocator)
	for i := 0; strings.builder_len(sb) < TARGET_CORPUS_BYTES - 256; i += 1 {
		strings.write_string(&sb, "<div class=\"unclosed-")
		fmt.sbprint(&sb, i)
		strings.write_string(&sb, "\" attr={unclosedExpr + (1 + 2><span>mismatched</p><!-- broken ")
		fmt.sbprint(&sb, i)
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// Runner
// -----------------------------------------------------------------------------
main :: proc() {
	corpus_ar: arena.Arena
	if err := arena.init(&corpus_ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 16 * mem.Megabyte}); err != nil {
		fmt.eprintln("corpus arena init failed")
		os.exit(1)
	}
	defer arena.destroy(&corpus_ar)
	calloc := arena.allocator(&corpus_ar)

	workloads := [4]Workload{
		{
			name         = "dashboard_astro_ts",
			filename     = "Dashboard.astro",
			text         = make_dashboard_astro_ts(calloc),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "template_heavy_astro",
			filename     = "TemplateHeavy.astro",
			text         = make_template_heavy_astro(calloc),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "script_style_heavy_astro",
			filename     = "ScriptStyleHeavy.astro",
			text         = make_script_style_heavy_astro(calloc),
			expect_clean = true,
			iters        = ITERS_PER_TRIAL,
		},
		{
			name         = "pathological_malformed_astro",
			filename     = "Malformed.astro",
			text         = make_pathological_malformed_astro(calloc),
			expect_clean = false,
			iters        = ITERS_PER_TRIAL,
		},
	}

	// Optional CLI mode: `--dump-workloads <dir>` writes the 3 clean synthetic ~512 KiB `.astro`
	// workloads to disk so external compilers (`withastro/compiler-rs`, Go `withastro/compiler`)
	// can benchmark the exact same byte inputs.
	if len(os.args) >= 3 && os.args[1] == "--dump-workloads" {
		out_dir := os.args[2]
		_ = os.make_directory_all(out_dir)
		for w in workloads {
			if !w.expect_clean {
				continue
			}
			out_path := fmt.aprintf("%s/%s.astro", out_dir, w.name, allocator = calloc)
			if werr := os.write_entire_file(out_path, transmute([]u8)w.text); werr != nil {
				fmt.eprintf("failed to write %s\n", out_path)
				os.exit(1)
			}
			fmt.printf("wrote %s (%d bytes)\n", out_path, len(w.text))
		}
		return
	}

	ar: arena.Arena
	if err := arena.init(&ar, arena.Arena_Options{mode = .Static_VM, reserve_size = 64 * mem.Megabyte}); err != nil {
		fmt.eprintln("parse arena init failed")
		os.exit(1)
	}
	defer arena.destroy(&ar)

	tpl_opts := astro.Parse_Options{
		parse_frontmatter   = false,
		parse_expressions   = false,
		parse_scripts       = false,
		parse_styles        = false,
		parse_inline_styles = false,
	}

	checksum: u64 = 0
	summaries: [4]Workload_Summary

	for w, wi in workloads {
		desc, _ := source.descriptor_from_path(w.filename)
		sf := source.Source_File{id = sp.Source_Id(0), path = w.filename, text = w.text, desc = desc}

		// Warmup & strict verification
		nodes: u32 = 0
		tpl_used: uint = 0
		full_used: uint = 0
		e2e_used: uint = 0
		for _ in 0 ..< WARMUP_ROUNDS {
			arena.reset(&ar)
			r_tpl := astro.parse(&ar, &sf, nil, tpl_opts)
			if r_tpl.doc == nil || r_tpl.oom_hit {
				fmt.eprintf("FATAL: template_only failed on %s\n", w.name)
				os.exit(1)
			}
			tpl_used = arena.total_used(&ar)

			arena.reset(&ar)
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			r_full := astro.parse(&ar, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
			if r_full.doc == nil || r_full.oom_hit {
				fmt.eprintf("FATAL: full_polyglot failed on %s\n", w.name)
				os.exit(1)
			}
			if w.expect_clean && r_full.has_errors {
				sp0 := bag.items[0].span if len(bag.items) > 0 else sp.SPAN_NONE
				lo := max(0, int(sp0.start) - 40)
				hi := min(len(w.text), int(sp0.end) + 40)
				fmt.eprintf("FATAL: expected clean parse on %s, got %d diags (first=%v %s span=%v ctx=%q)\n", w.name, len(bag.items), bag.items[0].code if len(bag.items) > 0 else diag.DIAG_NONE, bag.items[0].tag if len(bag.items) > 0 else "", sp0, w.text[lo:hi])
				os.exit(1)
			}
			nodes = r_full.doc.node_count
			full_used = arena.total_used(&ar)

			sres := astro.analyze(&ar, r_full.doc, &sf, nil, astro.ASTRO_SEMANTIC_OPTIONS_DEFAULT)
			if sres.model == nil || sres.oom_hit {
				fmt.eprintf("FATAL: semantic failed on %s\n", w.name)
				os.exit(1)
			}
			e2e_used = arena.total_used(&ar)
		}

		// 1. template_only
		tpl_durs: [TRIALS]f64
		for tr in 0 ..< TRIALS {
			t0 := time.tick_now()
			for _ in 0 ..< w.iters {
				arena.reset(&ar)
				r := astro.parse(&ar, &sf, nil, tpl_opts)
				checksum ~= u64(r.doc.node_count)
			}
			tpl_durs[tr] = time.duration_seconds(time.tick_since(t0))
		}

		// 2. full_polyglot
		full_durs: [TRIALS]f64
		for tr in 0 ..< TRIALS {
			t0 := time.tick_now()
			for _ in 0 ..< w.iters {
				arena.reset(&ar)
				r := astro.parse(&ar, &sf, nil, astro.ASTRO_OPTIONS_DEFAULT)
				checksum ~= u64(r.doc.node_count)
			}
			full_durs[tr] = time.duration_seconds(time.tick_since(t0))
		}

		// 3. full_e2e_semantic
		e2e_durs: [TRIALS]f64
		for tr in 0 ..< TRIALS {
			t0 := time.tick_now()
			for _ in 0 ..< w.iters {
				arena.reset(&ar)
				r := astro.parse(&ar, &sf, nil, astro.ASTRO_OPTIONS_DEFAULT)
				s := astro.analyze(&ar, r.doc, &sf, nil, astro.ASTRO_SEMANTIC_OPTIONS_DEFAULT)
				checksum ~= u64(r.doc.node_count) ~ u64(len(s.model.unused_css))
			}
			e2e_durs[tr] = time.duration_seconds(time.tick_since(t0))
		}

		summaries[wi] = Workload_Summary{
			name              = w.name,
			bytes             = len(w.text),
			nodes             = nodes,
			tpl_arena_x       = f64(tpl_used) / f64(len(w.text)),
			full_arena_x      = f64(full_used) / f64(len(w.text)),
			e2e_arena_x       = f64(e2e_used) / f64(len(w.text)),
			template_only     = compute_trial_stats(tpl_durs, len(w.text), w.iters),
			full_polyglot     = compute_trial_stats(full_durs, len(w.text), w.iters),
			full_e2e_semantic = compute_trial_stats(e2e_durs, len(w.text), w.iters),
		}
	}

	fmt.println("=== MIMIR ASTRO BENCHMARK (-o:speed) ===")
	fmt.println("Workload                     | Size KB |  Nodes | Tpl Med (Best) MB/s | Full Med (Best) MB/s | E2E Med (Best) MB/s  | ArenaX (T/F/E)")
	fmt.println("-----------------------------+---------+--------+---------------------+----------------------+----------------------+---------------")
	for s in summaries {
		fmt.printf(
			"%-28s | %7.1f | %6d | %7.2f (%7.2f)   | %7.2f (%7.2f)    | %7.2f (%7.2f)    | %.1f/%.1f/%.1f\n",
			s.name,
			f64(s.bytes) / 1024.0,
			s.nodes,
			s.template_only.median_mb_s,
			s.template_only.best_mb_s,
			s.full_polyglot.median_mb_s,
			s.full_polyglot.best_mb_s,
			s.full_e2e_semantic.median_mb_s,
			s.full_e2e_semantic.best_mb_s,
			s.tpl_arena_x,
			s.full_arena_x,
			s.e2e_arena_x,
		)
	}
	fmt.printf("checksum=%d\n", checksum)
}
