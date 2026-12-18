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
import css_batch "mimir_css:batch"
import css_lexer "mimir_css:lexer"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"

TARGET_CORPUS_BYTES :: 384 * 1024
WARMUP_ROUNDS :: 2
TRIALS :: 5
ITERS_PER_TRIAL :: 10
BATCH_FILE_COUNT :: 2000
BATCH_TEMPLATE_VARIANTS :: 256
BATCH_FILE_TARGET_BYTES :: 16 * 1024
BATCH_TRIALS :: 3

Corpus_Spec :: struct {
	name:           string,
	text:           string,
	strict_no_errs: bool,
	has_comments:   bool,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
	best_ms:     f64,
}

Workload_Summary :: struct {
	name:            string,
	bytes:           int,
	tokens:          u64,
	nodes:           u32,
	rules:           u32,
	comments:        int,
	parse_arena_x:   f64,
	e2e_arena_x:     f64,
	lexer:           Trial_Stats,
	lexer_mtok_s:    f64,
	parser_def:      Trial_Stats,
	parser_comments: Trial_Stats,
	semantic:        Trial_Stats,
	e2e:             Trial_Stats,
}

write_template_with_id :: proc(sb: ^strings.Builder, tmpl: string, id_str: string) {
	rem := tmpl
	for {
		pos := strings.index(rem, "__ID__")
		if pos < 0 {
			strings.write_string(sb, rem)
			return
		}
		strings.write_string(sb, rem[:pos])
		strings.write_string(sb, id_str)
		rem = rem[pos + 6:]
	}
}

// -----------------------------------------------------------------------------
// 1. Realistic Modern Design System CSS
// -----------------------------------------------------------------------------
make_realistic_modern_css :: proc(allocator: mem.Allocator) -> string {
	return make_realistic_modern_css_sized(TARGET_CORPUS_BYTES, 0, allocator)
}

make_realistic_modern_css_sized :: proc(target_bytes: int, start_id: int, allocator: mem.Allocator) -> string {
	preamble := `/* Mimir Synthetic Modern Design System Stylesheet */
@layer reset, tokens, layout, components, overrides;

@property --surface-hue {
	syntax: "<number>";
	inherits: true;
	initial-value: 245;
}

@property --panel-elevation {
	syntax: "<length>";
	inherits: false;
	initial-value: 0px;
}

@layer tokens {
	:root {
		--surface-hue: 245;
		--brand-primary: oklch(62% 0.19 var(--surface-hue));
		--brand-muted: oklch(88% 0.04 var(--surface-hue));
		--ink-strong: oklch(18% 0.02 var(--surface-hue));
		--ink-soft: oklch(44% 0.03 var(--surface-hue));
		--space-unit: 0.25rem;
		--radius-md: 0.75rem;
		--border-hairline: 1px solid oklch(82% 0.02 var(--surface-hue) / 60%);
	}
}

@keyframes fade-slide-in {
	from {
		opacity: 0;
		transform: translateY(6px);
	}
	to {
		opacity: 1;
		transform: translateY(0);
	}
}

`

	chunk := `/* Component family #__ID__: adaptive card with container queries & nesting */
@layer components {
	.panel-__ID__ {
		container-type: inline-size;
		container-name: panel-__ID__;
		display: grid;
		gap: calc(var(--space-unit) * 4);
		padding: calc(var(--space-unit) * 5);
		border-radius: var(--radius-md);
		border: var(--border-hairline);
		background-color: oklch(98% 0.01 var(--surface-hue));
		color: var(--ink-strong);
		animation: fade-slide-in 180ms ease-out both;

		&:is(:hover, :focus-within) {
			border-color: var(--brand-primary);
			--panel-elevation: 4px;
			box-shadow: 0 var(--panel-elevation) 18px oklch(25% 0.05 var(--surface-hue) / 16%);
		}

		&:has(> .panel-__ID__-alert[data-severity="high"]) {
			background-color: oklch(95% 0.05 28);
			border-color: oklch(58% 0.22 28);
		}

		& > .panel-__ID__-header {
			display: flex;
			align-items: center;
			justify-content: space-between;
			gap: calc(var(--space-unit) * 3);

			& .panel-__ID__-title {
				margin: 0;
				font-size: clamp(1rem, 1.5cqi + 0.85rem, 1.375rem);
				line-height: 1.25;
				color: var(--ink-strong);
			}
		}

		& > .panel-__ID__-body {
			display: grid;
			grid-template-columns: minmax(0, 1fr);
			gap: calc(var(--space-unit) * 3);
			color: var(--ink-soft);
		}
	}

	@container panel-__ID__ (inline-size >= 36rem) {
		.panel-__ID__ > .panel-__ID__-body {
			grid-template-columns: repeat(2, minmax(0, 1fr));
			gap: calc(var(--space-unit) * 5);
		}
	}

	@scope (.panel-__ID__) to (.panel-__ID__-slot) {
		a:is(.action, .secondary) {
			color: var(--brand-primary);
			text-decoration-thickness: 1.5px;
			text-underline-offset: 0.18em;
		}
	}

	@supports (color: oklch(60% 0.15 240)) and (selector(:has(*))) {
		.panel-__ID__[data-accent="vivid"] {
			--brand-primary: oklch(64% 0.23 262);
			background: oklch(97% 0.02 262);
		}
	}
}

`

	sb := strings.builder_make(0, target_bytes + 4096, allocator)
	strings.write_string(&sb, preamble)

	id_buf: [32]u8
	idx := start_id
	for strings.builder_len(sb) < target_bytes {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunk, id_str)
		idx += 1
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 2. Tailwind-Style Utility-Heavy CSS
// -----------------------------------------------------------------------------
make_utility_heavy_css :: proc(allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "/* High-rule-count atomic utility sheet */\n")

	spacings := [?]struct {
		key: string,
		val: string,
	}{
		{"0", "0px"},
		{"1", "0.25rem"},
		{"2", "0.5rem"},
		{"3", "0.75rem"},
		{"4", "1rem"},
		{"5", "1.25rem"},
		{"6", "1.5rem"},
		{"8", "2rem"},
		{"10", "2.5rem"},
		{"12", "3rem"},
		{"16", "4rem"},
		{"20", "5rem"},
	}

	prefixes := [?]struct {
		cls:  string,
		prop: string,
	}{
		{"p", "padding"},
		{"px", "padding-inline"},
		{"py", "padding-block"},
		{"pt", "padding-top"},
		{"pb", "padding-bottom"},
		{"m", "margin"},
		{"mx", "margin-inline"},
		{"my", "margin-block"},
		{"mt", "margin-top"},
		{"gap", "gap"},
		{"w", "width"},
		{"h", "height"},
	}

	breakpoints := [?]struct {
		bp:  string,
		min: string,
	}{
		{"sm", "40rem"},
		{"md", "48rem"},
		{"lg", "64rem"},
		{"xl", "80rem"},
	}

	buf: [128]u8
	group := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		for pr in prefixes {
			for spc in spacings {
				line := fmt.bprintf(
					buf[:],
					".u%d-%s-%s {{ %s: %s; }}\n",
					group,
					pr.cls,
					spc.key,
					pr.prop,
					spc.val,
				)
				strings.write_string(&sb, line)
			}
		}

		bp := breakpoints[group % len(breakpoints)]
		hdr := fmt.bprintf(buf[:], "@media (min-width: %s) {{\n", bp.min)
		strings.write_string(&sb, hdr)
		for i in 0 ..< 8 {
			spc := spacings[(group + i) % len(spacings)]
			pr := prefixes[(group + i) % len(prefixes)]
			line := fmt.bprintf(
				buf[:],
				"  .%s\\:u%d-%s-%s {{ %s: %s; }}\n",
				bp.bp,
				group,
				pr.cls,
				spc.key,
				pr.prop,
				spc.val,
			)
			strings.write_string(&sb, line)
		}
		strings.write_string(&sb, "}\n")

		group += 1
	}

	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 3. Dense Minified Production CSS (zero unnecessary whitespace)
// -----------------------------------------------------------------------------
make_minified_css :: proc(allocator: mem.Allocator) -> string {
	chunks := [?]string{
		`.box-__ID__{display:flex;flex-direction:column;gap:8px;padding:12px 16px;margin:0;border:1px solid #d4d8e2;border-radius:6px;background:#fff;color:#1b2432;box-shadow:0 1px 2px rgba(15,23,42,.08)}`,
		`.box-__ID__:hover,.box-__ID__:focus-visible{border-color:#2563eb;outline:2px solid rgba(37,99,235,.25);outline-offset:1px}`,
		`.btn-__ID__{display:inline-flex;align-items:center;justify-content:center;height:36px;padding:0 14px;font:600 14px/1.2 system-ui,sans-serif;color:#fff;background:#1d4ed8;border:0;border-radius:6px;cursor:pointer;transition:background-color .15s ease,transform .12s ease}`,
		`.btn-__ID__[disabled]{opacity:.45;pointer-events:none}.btn-__ID__.ghost{background:transparent;color:#1d4ed8;border:1px solid currentColor}`,
		`.grid-__ID__{display:grid;grid-template-columns:repeat(12,minmax(0,1fr));column-gap:16px;row-gap:12px;width:100%;max-width:1280px;margin-inline:auto}`,
		`.badge-__ID__{display:inline-block;padding:2px 8px;border-radius:9999px;font-size:12px;font-weight:700;letter-spacing:.02em;text-transform:uppercase;background:#eff6ff;color:#1e40af}`,
		`@media (min-width:768px){.grid-__ID__{column-gap:24px;row-gap:20px}.box-__ID__{flex-direction:row;align-items:center;padding:16px 20px}}`,
		`@media (prefers-reduced-motion:reduce){.btn-__ID__{transition:none}}`,
	}

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 4096, allocator)
	strings.write_string(&sb, `:root{--bg:#f8fafc;--fg:#0f172a;--accent:#2563eb;--radius:6px}`)
	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunks[idx % len(chunks)], id_str)
		idx += 1
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 4. Selectors Level 4 & Deep Nesting Heavy CSS
// -----------------------------------------------------------------------------
make_selector_heavy_css :: proc(allocator: mem.Allocator) -> string {
	chunk := `main.workspace-__ID__ > section:is(.primary, .secondary, [data-zone^="core" i])
	> article.card:where(:not([hidden]), :not([aria-disabled="true"])):has(> header > h2.title) {
	color: #102030;
	border-color: #cbd5e1;

	& > ul.items > li.row:nth-child(2n+1 of .visible, .pinned):not(:last-child) {
		background-color: #f8fafc;

		& > a[href^="https://"][data-kind~="external" i]:is(:hover, :focus-visible)::after {
			content: "->";
			margin-inline-start: 0.25rem;
		}
	}

	& > div.controls:has(input[type="checkbox"]:checked) + div.preview:where(.live, .staged) {
		opacity: 1;

		& > button[data-action$="-submit" s]:enabled:not(:active)::before {
			display: inline-block;
			width: 0.5rem;
			height: 0.5rem;
		}
	}
}

table.matrix-__ID__ > tbody > tr:nth-last-child(-n+3 of .active):has(> td[data-status|="ok"]) > td:first-of-type + td ~ td:not(:empty) {
	font-variant-numeric: tabular-nums;
	padding-inline: 0.75rem;
}

form#editor-__ID__ :is(input, select, textarea):where([required], [aria-invalid="true"]):user-invalid:not(:placeholder-shown) {
	border-color: #dc2626;
	outline-offset: 2px;
}

`

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "/* Complex Selectors Level 4 and nested selector chains */\n")
	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunk, id_str)
		idx += 1
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 5. Value-Heavy CSS (Color 5, Calc, Gradients, Custom Props, if(), url())
// -----------------------------------------------------------------------------
make_value_heavy_css :: proc(allocator: mem.Allocator) -> string {
	preamble := `:root {
	--base-color: oklch(60% 0.18 250);
	--accent-color: oklch(72% 0.21 155);
	--density: comfortable;
	--scale-ratio: 1.25;
	--gutter: 1rem;
}

`

	chunk := `.surface-__ID__ {
	--local-tint: color-mix(in oklch, var(--base-color) 68%, var(--accent-color) 32%);
	--local-shade: oklch(from var(--local-tint) calc(l - 0.14) calc(c * 0.92) calc(h + 12) / 92%);
	--local-glow: color-mix(in oklab, var(--local-tint) 40%, white);
	color: oklch(from var(--local-shade) clamp(0.15, l - 0.25, 0.45) c h);
	background-image:
		radial-gradient(circle at calc(50% + 12px) calc(20% - 4px), var(--local-glow) 0%, transparent 62%),
		linear-gradient(135deg, color-mix(in srgb, var(--local-tint) 82%, transparent) 0%, var(--local-shade) 48%, oklch(42% 0.16 268 / 88%) 100%),
		url("https://assets.example.test/textures/grain-__ID__.svg");
	background-size: calc(100% + 2rem) calc(100% + 2rem), cover, 128px 128px;
	padding: if(style(--density: compact): calc(var(--gutter) * 0.5); style(--density: spacious): calc(var(--gutter) * 1.75); else: var(--gutter));
	border-radius: calc(clamp(4px, 0.5vw + 2px, 16px) * var(--scale-ratio));
	box-shadow:
		0 calc(2px * var(--scale-ratio)) calc(8px + 0.25rem) oklch(20% 0.04 250 / 18%),
		inset 0 1px 0 color-mix(in oklch, white 55%, var(--local-tint));
	transform: translate3d(calc(10% - 6px), calc(sin(30deg) * 12px), 0) scale(calc(1 + 0.02 * var(--scale-ratio)));
	filter: drop-shadow(0 4px 10px color-mix(in srgb, var(--local-shade) 45%, transparent)) saturate(112%);
}

`

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, preamble)
	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunk, id_str)
		idx += 1
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// 6. Comments-Heavy CSS
// -----------------------------------------------------------------------------
make_comments_heavy_css :: proc(allocator: mem.Allocator) -> string {
	chunk := `/* ============================================================================
 * Section #__ID__: Layout Container & Typography Token Mapping
 *
 * Maintains predictable vertical rhythm, contrast ratios, and focus indicators
 * across light and dark surface elevations without relying on magic numbers.
 * ============================================================================ */

/* Primary wrapper rule: establishes isolation context and baseline spacing */
.doc-block-__ID__ {
	/* Create a new stacking context for anchored popovers and badges */
	isolation: isolate;
	/* Grid layout keeps header, body, and footer aligned across viewports */
	display: grid;
	/* Fixed vertical cadence based on 4px baseline grid */
	gap: /* row */ 1rem /* col */ 1.5rem;
	/* Horizontal padding scales cleanly within narrow containers */
	padding: 1.25rem 1.5rem;
	/* Hairline border improves visual separation on high-DPI displays */
	border: 1px solid /* neutral-300 */ #cbd5e1;
	border-radius: /* radius-lg */ 0.75rem;
	background-color: /* surface-canvas */ #ffffff;
	color: /* ink-primary */ #0f172a;
}

/**
 * Interactive state styling for section #__ID__.
 * Ensures WCAG AA focus visibility for keyboard navigation.
 */
.doc-block-__ID__:focus-within {
	/* High-contrast focus ring offset outside the border box */
	outline: 2px solid /* focus-ring */ #2563eb;
	outline-offset: 2px;
	/* Subtle elevation bump on active interaction */
	box-shadow: 0 4px 14px /* shadow-md */ rgba(15, 23, 42, 0.12);
}

`

	sb := strings.builder_make(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, "/* Mimir Comments-Heavy Documentation Benchmark Corpus */\n\n")
	id_buf: [32]u8
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		id_str := fmt.bprintf(id_buf[:], "%d", idx)
		write_template_with_id(&sb, chunk, id_str)
		idx += 1
	}
	return strings.to_string(sb)
}

// -----------------------------------------------------------------------------
// Optional Real-World Biome CSS OK Test Suite Concat
// -----------------------------------------------------------------------------
collect_css_files_recursive :: proc(dir: string, sb: ^strings.Builder, file_count: ^int, allocator: mem.Allocator) {
	entries, err := os.read_all_directory_by_path(dir, allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	// Sort deterministically by filename.
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for entry in entries {
		name := entry.name
		if entry.type == .Directory {
			// Skip non-standard-CSS dialect suites (SCSS, Tailwind, styled snippets, etc.).
			if name == "scss" || name == "tailwind" || name == "style_attribute" || name == "styled" || name == "grit_metavariable" {
				continue
			}
			collect_css_files_recursive(entry.fullpath, sb, file_count, allocator)
		} else if entry.type == .Regular && strings.has_suffix(name, ".css") {
			if strings.contains(name, "scss") || strings.contains(name, "tailwind") || strings.contains(name, "legacy_ie") {
				continue
			}
			data, rerr := os.read_entire_file(entry.fullpath, allocator)
			if rerr == nil {
				if len(data) > 0 {
					strings.write_string(sb, "\n/* biome: ")
					strings.write_string(sb, name)
					strings.write_string(sb, " */\n")
					strings.write_bytes(sb, data)
					strings.write_byte(sb, '\n')
					file_count^ += 1
				}
				delete(data, allocator)
			}
		}
	}
}

try_load_biome_corpus :: proc(allocator: mem.Allocator) -> (text: string, files: int, ok: bool) {
	candidates := [?]string{
		"references/biome-css/crates/biome_css_parser/tests/css_test_suite/ok",
		"../../references/biome-css/crates/biome_css_parser/tests/css_test_suite/ok",
	}
	root := ""
	for c in candidates {
		if os.exists(c) {
			root = c
			break
		}
	}
	if len(root) == 0 {
		return "", 0, false
	}

	sb := strings.builder_make(0, 64 * 1024, allocator)
	count := 0
	collect_css_files_recursive(root, &sb, &count, allocator)
	if strings.builder_len(sb) == 0 {
		strings.builder_destroy(&sb)
		return "", 0, false
	}

	// Repeat concatenated real-world Biome fixtures until ~256 KiB so timing is stable.
	base := strings.to_string(sb)
	if len(base) < 256 * 1024 {
		rep := strings.builder_make(0, 260 * 1024, allocator)
		for strings.builder_len(rep) < 256 * 1024 {
			strings.write_string(&rep, base)
		}
		delete(base, allocator)
		return strings.to_string(rep), count, true
	}
	return base, count, true
}

// -----------------------------------------------------------------------------
// Trial Statistics Helper (Median & Best-of-5)
// -----------------------------------------------------------------------------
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
// Benchmark Runner for One CSS Corpus
// -----------------------------------------------------------------------------
run_css_workload :: proc(spec: Corpus_Spec) -> Workload_Summary {
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "bench.css", spec.text, {})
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
		name  = spec.name,
		bytes = len(spec.text),
	}
	checksum: u64

	// -------------------------------------------------------------------------
	// 1. mimir_css:lexer
	// -------------------------------------------------------------------------
	lex_tokens: u64
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		lex: css_lexer.Lexer
		css_lexer.init(&lex, &sf, &bag, {}, arena.allocator(&ar))
		tok_count: u64
		for {
			tok := css_lexer.next_token(&lex)
			tok_count += 1
			if tok.kind == .Eof {
				break
			}
		}
		if w == 0 {
			lex_tokens = tok_count
		}
		arena.reset(&ar)
	}
	assert(lex_tokens > 10)
	summary.tokens = lex_tokens

	lex_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			lex: css_lexer.Lexer
			css_lexer.init(&lex, &sf, &bag, {}, arena.allocator(&ar))
			tok_count: u64
			for {
				tok := css_lexer.next_token(&lex)
				tok_count += 1
				if tok.kind == .Eof {
					break
				}
			}
			checksum ~= tok_count
			arena.reset(&ar)
		}
		lex_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.lexer = compute_trial_stats(lex_trials, len(spec.text), ITERS_PER_TRIAL)
	{
		sorted := lex_trials
		slice.sort(sorted[:])
		summary.lexer_mtok_s = (f64(lex_tokens) * f64(ITERS_PER_TRIAL) / 1e6) / sorted[TRIALS / 2]
	}

	// -------------------------------------------------------------------------
	// 2. mimir_css:parser (default options)
	// -------------------------------------------------------------------------
	parse_nodes: u32
	parse_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		pres := css_parser.parse(&ar, &sf, &bag, {})
		if pres.oom_hit || pres.sheet == nil || (spec.strict_no_errs && (pres.has_errors || pres.has_fatal_error || len(bag.items) != 0)) {
			fmt.eprintf(
				"ERROR: corpus %s failed parser verification (has_errors=%v fatal=%v oom=%v diags=%d)\n",
				spec.name,
				pres.has_errors,
				pres.has_fatal_error,
				pres.oom_hit,
				len(bag.items),
			)
			for i in 0 ..< min(len(bag.items), 5) {
				d := bag.items[i]
				s0 := max(int(d.span.start) - 40, 0)
				s1 := min(int(d.span.end) + 40, len(spec.text))
				fmt.eprintf(
					"  diag[%d]: code=%v span=%d..%d tag=%q expected=%q found=%q ctx=%q\n",
					i, d.code, d.span.start, d.span.end, d.tag, d.expected, d.found, spec.text[s0:s1],
				)
			}
			os.exit(1)
		}
		if w == 0 {
			parse_nodes = pres.sheet.node_count
			parse_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}
	summary.nodes = parse_nodes
	summary.parse_arena_x = f64(parse_arena_bytes) / f64(len(spec.text))

	parse_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			pres := css_parser.parse(&ar, &sf, &bag, {})
			checksum ~= u64(pres.sheet.node_count) ~ u64(len(pres.sheet.items))
			arena.reset(&ar)
		}
		parse_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.parser_def = compute_trial_stats(parse_trials, len(spec.text), ITERS_PER_TRIAL)

	// -------------------------------------------------------------------------
	// 3. mimir_css:parser (attach_comments = true)
	// -------------------------------------------------------------------------
	attach_opts := css_parser.Css_Parse_Options{attach_comments = true}
	attached_comments: int
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		pres := css_parser.parse(&ar, &sf, &bag, attach_opts)
		if pres.oom_hit || pres.sheet == nil || (spec.strict_no_errs && pres.has_errors) {
			fmt.eprintf("ERROR: corpus %s failed parser (attach_comments) verification\n", spec.name)
			os.exit(1)
		}
		if spec.has_comments && len(pres.sheet.comments) == 0 {
			fmt.eprintf("ERROR: corpus %s expected attached comments but got 0\n", spec.name)
			os.exit(1)
		}
		if w == 0 {
			attached_comments = len(pres.sheet.comments)
		}
		arena.reset(&ar)
	}
	summary.comments = attached_comments

	parse_cmt_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			pres := css_parser.parse(&ar, &sf, &bag, attach_opts)
			checksum ~= u64(pres.sheet.node_count) ~ u64(len(pres.sheet.comments))
			arena.reset(&ar)
		}
		parse_cmt_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.parser_comments = compute_trial_stats(parse_cmt_trials, len(spec.text), ITERS_PER_TRIAL)

	// -------------------------------------------------------------------------
	// 4. mimir_css:semantic (standalone over pre-parsed AST)
	// -------------------------------------------------------------------------
	parse_ar: arena.Arena
	assert(arena.init(&parse_ar, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 32 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&parse_ar)

	pbag: diag.Diag_Bag
	assert(diag.bag_init(&pbag, {}, arena.allocator(&parse_ar)) == .None)
	base_pres := css_parser.parse(&parse_ar, &sf, &pbag, {})
	assert(!base_pres.oom_hit && base_pres.sheet != nil)
	sheet := base_pres.sheet

	sem_rules: u32
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		sres := css_semantic.analyze(&ar, sheet, &sf, &bag, {})
		if sres.oom_hit || sres.sem == nil || (spec.strict_no_errs && (sres.has_errors || len(bag.items) != 0)) {
			fmt.eprintf("ERROR: corpus %s failed semantic verification (has_errors=%v oom=%v diags=%d)\n", spec.name, sres.has_errors, sres.oom_hit, len(bag.items))
			os.exit(1)
		}
		if w == 0 {
			sem_rules = css_semantic.rule_count(sres.sem)
		}
		arena.reset(&ar)
	}
	summary.rules = sem_rules

	sem_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			sres := css_semantic.analyze(&ar, sheet, &sf, &bag, {})
			checksum ~= u64(css_semantic.rule_count(sres.sem)) ~ u64(len(sres.sem.selectors)) ~ u64(len(sres.sem.var_refs))
			arena.reset(&ar)
		}
		sem_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.semantic = compute_trial_stats(sem_trials, len(spec.text), ITERS_PER_TRIAL)

	// -------------------------------------------------------------------------
	// 5. mimir_css:e2e (parse + semantic in one shared arena)
	// -------------------------------------------------------------------------
	e2e_arena_bytes: uint
	for w in 0 ..< WARMUP_ROUNDS {
		bag: diag.Diag_Bag
		assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
		pres := css_parser.parse(&ar, &sf, &bag, {})
		sres := css_semantic.analyze(&ar, pres.sheet, &sf, &bag, {})
		assert(!pres.oom_hit && !sres.oom_hit)
		if w == 0 {
			e2e_arena_bytes = arena.total_used(&ar)
		}
		arena.reset(&ar)
	}
	summary.e2e_arena_x = f64(e2e_arena_bytes) / f64(len(spec.text))

	e2e_trials: [TRIALS]f64
	for t in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
			pres := css_parser.parse(&ar, &sf, &bag, {})
			sres := css_semantic.analyze(&ar, pres.sheet, &sf, &bag, {})
			checksum ~= u64(pres.sheet.node_count) ~ u64(css_semantic.rule_count(sres.sem))
			arena.reset(&ar)
		}
		e2e_trials[t] = time.duration_seconds(time.tick_since(t0))
	}
	summary.e2e = compute_trial_stats(e2e_trials, len(spec.text), ITERS_PER_TRIAL)

	if checksum == max(u64) {
		fmt.println(checksum)
	}

	// Detailed per-workload output
	fmt.printf("\n[%s] %d B (%.1f KiB) | %d tokens | %d nodes | %d rules | %d comments | arena: %.2fx parse / %.2fx e2e\n",
		summary.name,
		summary.bytes,
		f64(summary.bytes) / 1024.0,
		summary.tokens,
		summary.nodes,
		summary.rules,
		summary.comments,
		summary.parse_arena_x,
		summary.e2e_arena_x,
	)
	fmt.printf("  %-26s | median: %7.2f MB/s (%6.3f ms) | best: %7.2f MB/s (%6.3f ms) | %6.2f M tok/s\n",
		"mimir_css:lexer",
		summary.lexer.median_mb_s, summary.lexer.median_ms,
		summary.lexer.best_mb_s, summary.lexer.best_ms,
		summary.lexer_mtok_s,
	)
	fmt.printf("  %-26s | median: %7.2f MB/s (%6.3f ms) | best: %7.2f MB/s (%6.3f ms)\n",
		"mimir_css:parser",
		summary.parser_def.median_mb_s, summary.parser_def.median_ms,
		summary.parser_def.best_mb_s, summary.parser_def.best_ms,
	)
	fmt.printf("  %-26s | median: %7.2f MB/s (%6.3f ms) | best: %7.2f MB/s (%6.3f ms)\n",
		"mimir_css:parser+comments",
		summary.parser_comments.median_mb_s, summary.parser_comments.median_ms,
		summary.parser_comments.best_mb_s, summary.parser_comments.best_ms,
	)
	fmt.printf("  %-26s | median: %7.2f MB/s (%6.3f ms) | best: %7.2f MB/s (%6.3f ms)\n",
		"mimir_css:semantic",
		summary.semantic.median_mb_s, summary.semantic.median_ms,
		summary.semantic.best_mb_s, summary.semantic.best_ms,
	)
	fmt.printf("  %-26s | median: %7.2f MB/s (%6.3f ms) | best: %7.2f MB/s (%6.3f ms)\n",
		"mimir_css:e2e (parse+sem)",
		summary.e2e.median_mb_s, summary.e2e.median_ms,
		summary.e2e.best_mb_s, summary.e2e.best_ms,
	)

	return summary
}

dump_fixtures :: proc(dir: string, specs: []Corpus_Spec) {
	_ = os.make_directory_all(dir)
	for spec in specs {
		path := fmt.aprintf("%s/%s.css", dir, spec.name)
		err := os.write_entire_file(path, transmute([]u8)spec.text)
		if err != nil {
			fmt.eprintf("ERROR: failed to write fixture %s: %v\n", path, err)
			delete(path)
			os.exit(1)
		}
		fmt.printf("Dumped %s (%d bytes)\n", path, len(spec.text))
		delete(path)
	}
}

main :: proc() {
	dump_dir := ""
	dump_only := false
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--dump-fixtures" && i + 1 < len(os.args) {
			dump_dir = os.args[i + 1]
			i += 1
		} else if os.args[i] == "--dump-only" {
			dump_only = true
		}
	}

	modern := make_realistic_modern_css(context.allocator)
	defer delete(modern)
	utility := make_utility_heavy_css(context.allocator)
	defer delete(utility)
	minified := make_minified_css(context.allocator)
	defer delete(minified)
	selector := make_selector_heavy_css(context.allocator)
	defer delete(selector)
	value := make_value_heavy_css(context.allocator)
	defer delete(value)
	comments := make_comments_heavy_css(context.allocator)
	defer delete(comments)

	specs := make([dynamic]Corpus_Spec, 0, 8, context.allocator)
	defer delete(specs)

	append(&specs, Corpus_Spec{name = "realistic_modern_css", text = modern, strict_no_errs = true, has_comments = true})
	append(&specs, Corpus_Spec{name = "utility_heavy_css", text = utility, strict_no_errs = true, has_comments = true})
	append(&specs, Corpus_Spec{name = "minified_css", text = minified, strict_no_errs = true, has_comments = false})
	append(&specs, Corpus_Spec{name = "selector_heavy_css", text = selector, strict_no_errs = true, has_comments = true})
	append(&specs, Corpus_Spec{name = "value_heavy_css", text = value, strict_no_errs = true, has_comments = false})
	append(&specs, Corpus_Spec{name = "comments_heavy_css", text = comments, strict_no_errs = true, has_comments = true})

	biome_text, biome_files, has_biome := try_load_biome_corpus(context.allocator)
	defer if has_biome {
		delete(biome_text)
	}
	if has_biome {
		append(&specs, Corpus_Spec{name = "biome_real_world_css", text = biome_text, strict_no_errs = false, has_comments = true})
	}

	if len(dump_dir) > 0 {
		dump_fixtures(dump_dir, specs[:])
		if dump_only {
			return
		}
	}

	cores := os.get_processor_core_count()
	fmt.printf(
		"=== mimir_css ARM64 Benchmark Suite (%d CPU cores, -o:speed, %d trials x %d iters, reused arena) ===\n",
		cores,
		TRIALS,
		ITERS_PER_TRIAL,
	)
	if has_biome {
		fmt.printf("Loaded optional Biome CSS ok corpus: %d files concatenated -> %d B\n", biome_files, len(biome_text))
	}

	summaries := make([dynamic]Workload_Summary, 0, len(specs), context.allocator)
	defer delete(summaries)

	for spec in specs {
		append(&summaries, run_css_workload(spec))
	}

	fmt.println("\n=== Summary Table (Median MB/s | Best-of-5 MB/s) ===")
	fmt.printf(
		"%-22s | %7s | %-15s | %-15s | %-15s | %-15s | %-15s\n",
		"Workload", "Size", "Lexer", "Parser", "Parser+Cmt", "Semantic", "E2E (P+S)",
	)
	fmt.println("-----------------------+---------+-----------------+-----------------+-----------------+-----------------+----------------")
	for s in summaries {
		fmt.printf(
			"%-22s | %5.0f K | %6.1f / %6.1f | %6.1f / %6.1f | %6.1f / %6.1f | %6.1f / %6.1f | %6.1f / %6.1f\n",
			s.name,
			f64(s.bytes) / 1024.0,
			s.lexer.median_mb_s, s.lexer.best_mb_s,
			s.parser_def.median_mb_s, s.parser_def.best_mb_s,
			s.parser_comments.median_mb_s, s.parser_comments.best_mb_s,
			s.semantic.median_mb_s, s.semantic.best_mb_s,
			s.e2e.median_mb_s, s.e2e.best_mb_s,
		)
	}

	run_batch_e2e_benchmark(cores)
}

// -----------------------------------------------------------------------------
// 4-Core mimir_css:batch E2E Benchmark (2,000 realistic modern CSS files)
// -----------------------------------------------------------------------------
Batch_Bench_Stats :: struct {
	median_ms:   f64,
	best_ms:     f64,
	median_mb_s: f64,
	best_mb_s:   f64,
	nodes_total: u64,
	rules_total: u64,
}

bench_batch_run :: proc(
	files: []css_batch.Batch_File_Input,
	total_bytes: u64,
	num_workers: int,
	run_semantic: bool,
) -> Batch_Bench_Stats {
	opts := css_batch.Batch_Options{
		num_workers  = num_workers,
		run_semantic = run_semantic,
	}

	// Warmup + correctness verification
	warm_sum, warm_err := css_batch.run_batch(files, opts, context.allocator)
	if warm_err != .None || warm_sum.errors_total != 0 || warm_sum.oom_files != 0 || warm_sum.files_total != u64(len(files)) {
		fmt.eprintf(
			"ERROR: batch benchmark verification failed (workers=%d sem=%v err=%v files=%d errors=%d oom=%d)\n",
			num_workers, run_semantic, warm_err, warm_sum.files_total, warm_sum.errors_total, warm_sum.oom_files,
		)
		css_batch.destroy_summary(&warm_sum, context.allocator)
		os.exit(1)
	}
	nodes_total := warm_sum.nodes_total
	rules_total := warm_sum.rules_total
	css_batch.destroy_summary(&warm_sum, context.allocator)

	trials: [BATCH_TRIALS]f64
	for t in 0 ..< BATCH_TRIALS {
		t0 := time.tick_now()
		sum, err := css_batch.run_batch(files, opts, context.allocator)
		elapsed := time.duration_seconds(time.tick_since(t0))
		assert(err == .None && sum.errors_total == 0 && sum.oom_files == 0)
		css_batch.destroy_summary(&sum, context.allocator)
		trials[t] = elapsed
	}

	slice.sort(trials[:])
	best_sec := trials[0]
	median_sec := trials[BATCH_TRIALS / 2]
	total_mb := f64(total_bytes) / 1e6

	return Batch_Bench_Stats{
		median_ms   = median_sec * 1000.0,
		best_ms     = best_sec * 1000.0,
		median_mb_s = total_mb / median_sec,
		best_mb_s   = total_mb / best_sec,
		nodes_total = nodes_total,
		rules_total = rules_total,
	}
}

run_batch_e2e_benchmark :: proc(cores: int) {
	templates := make([]string, BATCH_TEMPLATE_VARIANTS, context.allocator)
	defer {
		for s in templates {
			delete(s)
		}
		delete(templates)
	}
	for v in 0 ..< BATCH_TEMPLATE_VARIANTS {
		templates[v] = make_realistic_modern_css_sized(BATCH_FILE_TARGET_BYTES, v * 16, context.allocator)
	}

	files := make([]css_batch.Batch_File_Input, BATCH_FILE_COUNT, context.allocator)
	paths := make([]string, BATCH_FILE_COUNT, context.allocator)
	defer {
		for p in paths {
			delete(p)
		}
		delete(paths)
		delete(files)
	}

	total_bytes: u64 = 0
	for i in 0 ..< BATCH_FILE_COUNT {
		paths[i] = fmt.aprintf("src/components/panel-%04d.css", i)
		text := templates[i % BATCH_TEMPLATE_VARIANTS]
		files[i] = css_batch.Batch_File_Input{
			path = paths[i],
			text = text,
			id   = sp.SOURCE_ID_FIRST + sp.Source_Id(i),
		}
		total_bytes += u64(len(text))
	}

	par_workers := max(min(cores, 4), 1)
	parse_1w := bench_batch_run(files, total_bytes, 1, run_semantic = false)
	parse_nw := bench_batch_run(files, total_bytes, par_workers, run_semantic = false)
	e2e_1w := bench_batch_run(files, total_bytes, 1, run_semantic = true)
	e2e_nw := bench_batch_run(files, total_bytes, par_workers, run_semantic = true)

	parse_speedup := parse_1w.median_ms / parse_nw.median_ms
	e2e_speedup := e2e_1w.median_ms / e2e_nw.median_ms

	fmt.printf(
		"\n=== mimir_css:batch Multi-Core E2E Benchmark (%d files, %.2f MB total, %.1f KiB/file, %d nodes, %d rules, %d trials) ===\n",
		BATCH_FILE_COUNT,
		f64(total_bytes) / 1e6,
		(f64(total_bytes) / f64(BATCH_FILE_COUNT)) / 1024.0,
		e2e_nw.nodes_total,
		e2e_nw.rules_total,
		BATCH_TRIALS,
	)
	fmt.printf(
		"%-24s | %-10s | %10s | %12s | %12s | %8s\n",
		"Pipeline", "Workers", "Median ms", "Median MB/s", "Best MB/s", "Speedup",
	)
	fmt.println("-------------------------+------------+------------+--------------+--------------+---------")
	fmt.printf(
		"%-24s | %-10s | %7.2f ms | %7.2f MB/s | %7.2f MB/s | %7.2fx\n",
		"batch:parse-only", "1 worker", parse_1w.median_ms, parse_1w.median_mb_s, parse_1w.best_mb_s, 1.0,
	)
	fmt.printf(
		"%-24s | %d workers  | %7.2f ms | %7.2f MB/s | %7.2f MB/s | %7.2fx\n",
		"batch:parse-only", par_workers, parse_nw.median_ms, parse_nw.median_mb_s, parse_nw.best_mb_s, parse_speedup,
	)
	fmt.printf(
		"%-24s | %-10s | %7.2f ms | %7.2f MB/s | %7.2f MB/s | %7.2fx\n",
		"batch:parse+semantic", "1 worker", e2e_1w.median_ms, e2e_1w.median_mb_s, e2e_1w.best_mb_s, 1.0,
	)
	fmt.printf(
		"%-24s | %d workers  | %7.2f ms | %7.2f MB/s | %7.2f MB/s | %7.2fx\n",
		"batch:parse+semantic", par_workers, e2e_nw.median_ms, e2e_nw.median_mb_s, e2e_nw.best_mb_s, e2e_speedup,
	)
}
