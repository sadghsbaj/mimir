package css_batch

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

@(private = "file")
SAMPLE_MODERN_CSS :: `@layer base, components;
@property --accent {
	syntax: "<color>";
	inherits: true;
	initial-value: #09f;
}
:root {
	--accent: #0a7;
	--gap: 1rem;
}
@layer components {
	.card {
		display: grid;
		gap: var(--gap);
		color: var(--accent);
		&:hover {
			color: color-mix(in oklch, var(--accent) 80%, white);
		}
		@media (min-width: 64rem) {
			padding: calc(var(--gap) * 2);
		}
	}
}
@keyframes fade-in {
	from { opacity: 0; }
	to { opacity: 1; }
}
.fade {
	animation: fade-in 200ms ease-out;
}
`

@(private = "file")
SAMPLE_MODULE_CSS :: `:global(:root) {
	--theme-bg: #111;
}
.button {
	background: var(--theme-bg);
	composes: base from "./base.module.css";
	&:focus-visible {
		outline: 2px solid var(--theme-bg);
	}
}
`

@(private = "file")
SAMPLE_PCSS :: `// PostCSS line comment
@custom-media --narrow (max-width: 48rem);
:root {
	--pad: 8px;
}
@media (--narrow) {
	.panel {
		padding: var(--pad);
	}
}
`

@(private = "file")
SAMPLE_TAILWIND_V4 :: `@theme {
	--color-brand: #3b82f6;
}
.hero {
	color: var(--color-brand);
}
`

@(private = "file")
SAMPLE_INLINE_DECLS :: `--x: 12px; margin: var(--x); padding: 4px 8px !important;`

@(test)
test_css_batch_empty_and_single_worker :: proc(t: ^testing.T) {
	// Empty input returns zeroed Batch_Summary cleanly; double destroy is a safe no-op.
	empty_res, empty_err := run_batch(nil, {}, context.allocator)
	testing.expect_value(t, empty_err, mem.Allocator_Error.None)
	testing.expect_value(t, empty_res.files_total, u64(0))
	testing.expect_value(t, empty_res.bytes_total, u64(0))
	testing.expect_value(t, len(empty_res.results), 0)
	testing.expect_value(t, len(empty_res.diags), 0)
	destroy_summary(&empty_res, context.allocator)
	destroy_summary(&empty_res, context.allocator)
	destroy_summary(nil, context.allocator)

	inputs := [2]Batch_File_Input{
		{
			path    = "modern.css",
			text    = SAMPLE_MODERN_CSS,
			id      = sp.Source_Id(10),
			options = css_syntax.css_options_from_path("modern.css"),
		},
		{
			path    = "button.module.css",
			text    = SAMPLE_MODULE_CSS,
			id      = sp.Source_Id(20),
			options = css_syntax.css_options_from_path("button.module.css"),
		},
	}

	expected_bytes := u64(len(SAMPLE_MODERN_CSS) + len(SAMPLE_MODULE_CSS))

	// Parse-only single worker.
	parse_sum, parse_err := run_batch(inputs[:], Batch_Options{
		num_workers  = 1,
		run_semantic = false,
	}, context.allocator)
	defer destroy_summary(&parse_sum, context.allocator)

	testing.expect_value(t, parse_err, mem.Allocator_Error.None)
	testing.expect_value(t, parse_sum.files_total, u64(2))
	testing.expect_value(t, parse_sum.bytes_total, expected_bytes)
	testing.expect_value(t, parse_sum.errors_total, u64(0))
	testing.expect_value(t, parse_sum.fatal_errors_total, u64(0))
	testing.expect_value(t, parse_sum.oom_files, u64(0))
	testing.expect_value(t, len(parse_sum.results), 2)
	testing.expect_value(t, len(parse_sum.diags), 0)
	testing.expect(t, parse_sum.nodes_total > 20, "expected parsed CSS AST nodes")
	testing.expect(t, parse_sum.rules_total >= 4, "expected top-level items counted in parse-only mode")
	testing.expect_value(t, parse_sum.results[0].path, "modern.css")
	testing.expect_value(t, parse_sum.results[0].source_id, sp.Source_Id(10))
	testing.expect_value(t, parse_sum.results[0].var_ref_count, u32(0))
	testing.expect_value(t, parse_sum.results[1].path, "button.module.css")
	testing.expect_value(t, parse_sum.results[1].source_id, sp.Source_Id(20))

	// Parse + semantic single worker.
	sem_sum, sem_err := run_batch(inputs[:], Batch_Options{
		num_workers  = 1,
		run_semantic = true,
	}, context.allocator)
	defer destroy_summary(&sem_sum, context.allocator)

	testing.expect_value(t, sem_err, mem.Allocator_Error.None)
	testing.expect_value(t, sem_sum.files_total, u64(2))
	testing.expect_value(t, sem_sum.bytes_total, expected_bytes)
	testing.expect_value(t, sem_sum.nodes_total, parse_sum.nodes_total)
	testing.expect_value(t, sem_sum.errors_total, u64(0))
	testing.expect(t, sem_sum.results[0].rule_count >= 5, "expected nested semantic rules in modern.css")
	testing.expect_value(t, sem_sum.results[0].var_ref_count, u32(4))
	testing.expect(t, sem_sum.results[1].rule_count >= 3, "expected semantic rules in button.module.css")
	testing.expect_value(t, sem_sum.results[1].var_ref_count, u32(2))
	testing.expect_value(
		t,
		sem_sum.rules_total,
		u64(sem_sum.results[0].rule_count + sem_sum.results[1].rule_count),
	)

	// Auto-core mode (num_workers <= 0) must match single-worker summary exactly.
	auto_sum, auto_err := run_batch(inputs[:], Batch_Options{
		num_workers  = 0,
		run_semantic = true,
	}, context.allocator)
	defer destroy_summary(&auto_sum, context.allocator)

	testing.expect_value(t, auto_err, mem.Allocator_Error.None)
	testing.expect_value(t, auto_sum.files_total, sem_sum.files_total)
	testing.expect_value(t, auto_sum.bytes_total, sem_sum.bytes_total)
	testing.expect_value(t, auto_sum.rules_total, sem_sum.rules_total)
	testing.expect_value(t, auto_sum.nodes_total, sem_sum.nodes_total)
	testing.expect_value(t, auto_sum.errors_total, sem_sum.errors_total)
	testing.expect_value(t, auto_sum.results[0], sem_sum.results[0])
	testing.expect_value(t, auto_sum.results[1], sem_sum.results[1])
}

@(test)
test_css_batch_parallel_4_workers_bit_identical :: proc(t: ^testing.T) {
	NUM_FILES :: 64
	inputs := make([]Batch_File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	for i in 0 ..< NUM_FILES {
		switch i % 5 {
		case 0:
			inputs[i] = Batch_File_Input{
				path    = "modern.css",
				text    = SAMPLE_MODERN_CSS,
				id      = sp.Source_Id(i),
				options = css_syntax.css_options_from_path("modern.css"),
			}
		case 1:
			inputs[i] = Batch_File_Input{
				path    = "btn.module.css",
				text    = SAMPLE_MODULE_CSS,
				id      = sp.Source_Id(i),
				options = css_syntax.css_options_from_path("btn.module.css"),
			}
		case 2:
			inputs[i] = Batch_File_Input{
				path    = "layout.pcss",
				text    = SAMPLE_PCSS,
				id      = sp.Source_Id(i),
				options = css_syntax.css_options_from_path("layout.pcss"),
			}
		case 3:
			inputs[i] = Batch_File_Input{
				path    = "tw.css",
				text    = SAMPLE_TAILWIND_V4,
				id      = sp.Source_Id(i),
				options = css_syntax.Css_Source_Options{dialects = {.Tailwind_V4}},
			}
		case 4:
			inputs[i] = Batch_File_Input{
				path    = "inline.style",
				text    = SAMPLE_INLINE_DECLS,
				id      = sp.Source_Id(i),
				options = css_syntax.Css_Source_Options{embedding = .Inline_Declarations},
			}
		}
	}

	sum_1, err_1 := run_batch(inputs, Batch_Options{
		num_workers         = 1,
		run_semantic        = true,
		collect_diagnostics = true,
	}, context.allocator)
	defer destroy_summary(&sum_1, context.allocator)
	testing.expect_value(t, err_1, mem.Allocator_Error.None)

	sum_4, err_4 := run_batch(inputs, Batch_Options{
		num_workers         = 4,
		run_semantic        = true,
		worker_arena_bytes  = 2 * mem.Megabyte,
		collect_diagnostics = true,
	}, context.allocator)
	defer destroy_summary(&sum_4, context.allocator)
	testing.expect_value(t, err_4, mem.Allocator_Error.None)

	testing.expect_value(t, sum_4.files_total, u64(NUM_FILES))
	testing.expect_value(t, sum_4.files_total, sum_1.files_total)
	testing.expect_value(t, sum_4.bytes_total, sum_1.bytes_total)
	testing.expect_value(t, sum_4.rules_total, sum_1.rules_total)
	testing.expect_value(t, sum_4.nodes_total, sum_1.nodes_total)
	testing.expect_value(t, sum_4.errors_total, sum_1.errors_total)
	testing.expect_value(t, sum_4.fatal_errors_total, sum_1.fatal_errors_total)
	testing.expect_value(t, sum_4.oom_files, sum_1.oom_files)
	testing.expect_value(t, len(sum_4.results), NUM_FILES)
	testing.expect_value(t, len(sum_4.diags), len(sum_1.diags))

	for i in 0 ..< NUM_FILES {
		testing.expect_value(t, sum_4.results[i], sum_1.results[i])
	}
}

@(test)
test_css_batch_deterministic_diagnostics_input_order :: proc(t: ^testing.T) {
	NUM_FILES :: 36
	inputs := make([]Batch_File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	// Deliberately assign descending and duplicate Source_Ids to prove diagnostic ordering
	// is keyed by input index (not merely source_id).
	for i in 0 ..< NUM_FILES {
		src_id := sp.Source_Id(1000 - i)
		if i % 6 == 4 {
			src_id = sp.Source_Id(7) // Intentional duplicate Source_Id across distinct files.
		}
		switch i % 3 {
		case 0:
			// Clean CSS.
			inputs[i] = Batch_File_Input{
				path = "ok.css",
				text = SAMPLE_MODERN_CSS,
				id   = src_id,
			}
		case 1:
			// Syntax errors (missing closing brace & broken declaration).
			inputs[i] = Batch_File_Input{
				path = "syntax_err.css",
				text = ".broken { color: ; : bad; .unclosed { width: 10px;",
				id   = src_id,
			}
		case 2:
			// Semantic diagnostics (unresolved var() + invalid @property syntax).
			inputs[i] = Batch_File_Input{
				path = "sem_err.css",
				text = `@property --bad { syntax: "<not-a-type>"; inherits: true; }
.card { color: var(--undefined-token); }`,
				id   = src_id,
			}
		}
	}

	opts_1 := Batch_Options{
		num_workers         = 1,
		run_semantic        = true,
		semantic_opts       = css_semantic.Css_Semantic_Options{check_diagnostics = true},
		collect_diagnostics = true,
	}
	sum_1, err_1 := run_batch(inputs, opts_1, context.allocator)
	defer destroy_summary(&sum_1, context.allocator)
	testing.expect_value(t, err_1, mem.Allocator_Error.None)

	opts_4 := opts_1
	opts_4.num_workers = 4
	sum_4, err_4 := run_batch(inputs, opts_4, context.allocator)
	defer destroy_summary(&sum_4, context.allocator)
	testing.expect_value(t, err_4, mem.Allocator_Error.None)

	testing.expect_value(t, sum_4.files_total, u64(NUM_FILES))
	testing.expect_value(t, sum_4.bytes_total, sum_1.bytes_total)
	testing.expect_value(t, sum_4.rules_total, sum_1.rules_total)
	testing.expect_value(t, sum_4.nodes_total, sum_1.nodes_total)
	testing.expect_value(t, sum_4.errors_total, sum_1.errors_total)
	testing.expect_value(t, sum_4.fatal_errors_total, sum_1.fatal_errors_total)
	testing.expect_value(t, sum_4.oom_files, u64(0))
	testing.expect(t, sum_4.errors_total >= 24, "expected diagnostics from syntax and semantic error files")
	testing.expect_value(t, len(sum_4.diags), len(sum_1.diags))
	testing.expect(t, len(sum_4.diags) >= 24, "expected collected diagnostics from failing files")

	for i in 0 ..< NUM_FILES {
		testing.expect_value(t, sum_4.results[i], sum_1.results[i])
	}

	// Verify bit-identical cloned diagnostics between 1-worker and 4-worker runs.
	for i in 0 ..< min(len(sum_1.diags), len(sum_4.diags)) {
		d1 := sum_1.diags[i]
		d4 := sum_4.diags[i]
		testing.expect_value(t, d4.source_id, d1.source_id)
		testing.expect_value(t, d4.span, d1.span)
		testing.expect_value(t, d4.code, d1.code)
		testing.expect_value(t, d4.severity, d1.severity)
		testing.expect_value(t, d4.flags, d1.flags)
		testing.expect_value(t, d4.tag, d1.tag)
		testing.expect_value(t, d4.expected, d1.expected)
		testing.expect_value(t, d4.found, d1.found)
		testing.expect_value(t, d4.hint, d1.hint)
		testing.expect_value(t, len(d4.labels), len(d1.labels))
	}

	// Verify diagnostics appear in exact input file index order (descending Source_Id proves input index wins!).
	diag_cursor := 0
	for i in 0 ..< NUM_FILES {
		cnt := int(sum_4.results[i].diag_count)
		expected_id := inputs[i].id
		for k in 0 ..< cnt {
			testing.expect(t, diag_cursor < len(sum_4.diags), "diag cursor must stay within bounds")
			if diag_cursor < len(sum_4.diags) {
				testing.expect_value(t, sum_4.diags[diag_cursor].source_id, expected_id)
				if k > 0 {
					prev := sum_4.diags[diag_cursor - 1]
					cur := sum_4.diags[diag_cursor]
					testing.expect(t, prev.span.start <= cur.span.start, "within-file diagnostics sorted by span.start")
				}
			}
			diag_cursor += 1
		}
	}
	testing.expect_value(t, diag_cursor, len(sum_4.diags))
}

@(test)
test_css_batch_file_callback_live_ast_and_semantic :: proc(t: ^testing.T) {
	Callback_State :: struct {
		seen:            []int,
		total_hits:      int,
		bad_args:        int,
		ast_nodes_sum:   u64,
		sem_rules_sum:   u64,
		sem_var_ref_sum: u64,
		keyframes_found: int,
		layers_found:    int,
		custom_resolved: int,
	}

	NUM_FILES :: 48
	inputs := make([]Batch_File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)
	seen := make([]int, NUM_FILES, context.allocator)
	defer delete(seen, context.allocator)

	for i in 0 ..< NUM_FILES {
		inputs[i] = Batch_File_Input{
			path = "cb.css",
			text = SAMPLE_MODERN_CSS,
			id   = sp.Source_Id(i),
		}
	}

	state := Callback_State{seen = seen}
	cb :: proc(
		input: ^Batch_File_Input,
		parse_res: ^css_parser.Parse_Result,
		sem_res: ^css_semantic.Semantic_Result,
		user_data: rawptr,
	) {
		st := (^Callback_State)(user_data)
		if input == nil || parse_res == nil || parse_res.sheet == nil || sem_res == nil || sem_res.sem == nil {
			sync.atomic_add(&st.bad_args, 1)
			return
		}

		idx := int(input.id)
		if idx < 0 || idx >= len(st.seen) || parse_res.sheet.source_id != input.id {
			sync.atomic_add(&st.bad_args, 1)
			return
		}

		// Inspect live AST & Semantic_Model inside the worker's arena before reset.
		sem := sem_res.sem
		sync.atomic_add(&st.ast_nodes_sum, u64(parse_res.sheet.node_count))
		sync.atomic_add(&st.sem_rules_sum, u64(css_semantic.rule_count(sem)))
		sync.atomic_add(&st.sem_var_ref_sum, u64(css_semantic.var_ref_count(sem)))

		if _, ok := css_semantic.lookup_keyframes(sem, "fade-in"); ok {
			sync.atomic_add(&st.keyframes_found, 1)
		}
		if _, ok := css_semantic.lookup_layer(sem, "components"); ok {
			sync.atomic_add(&st.layers_found, 1)
		}
		if _, ok := css_semantic.resolve_custom_property(sem, css_syntax.Rule_Id(0), "--accent"); ok {
			sync.atomic_add(&st.custom_resolved, 1)
		}

		sync.atomic_add(&st.seen[idx], 1)
		sync.atomic_add(&st.total_hits, 1)
	}

	sum, err := run_batch(inputs, Batch_Options{
		num_workers   = 4,
		run_semantic  = true,
		file_callback = cb,
		user_data     = &state,
	}, context.allocator)
	defer destroy_summary(&sum, context.allocator)

	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect_value(t, sum.files_total, u64(NUM_FILES))
	testing.expect_value(t, sync.atomic_load(&state.bad_args), 0)
	testing.expect_value(t, sync.atomic_load(&state.total_hits), NUM_FILES)
	testing.expect_value(t, sync.atomic_load(&state.ast_nodes_sum), sum.nodes_total)
	testing.expect_value(t, sync.atomic_load(&state.sem_rules_sum), sum.rules_total)
	testing.expect_value(t, sync.atomic_load(&state.sem_var_ref_sum), u64(NUM_FILES * 4))
	testing.expect_value(t, sync.atomic_load(&state.keyframes_found), NUM_FILES)
	testing.expect_value(t, sync.atomic_load(&state.layers_found), NUM_FILES)
	testing.expect_value(t, sync.atomic_load(&state.custom_resolved), NUM_FILES)
	for i in 0 ..< NUM_FILES {
		testing.expect_value(t, sync.atomic_load(&state.seen[i]), 1)
	}

	// Verify parse-only callback passes sem_res == nil.
	nil_sem_hits: int
	parse_only_cb :: proc(
		input: ^Batch_File_Input,
		parse_res: ^css_parser.Parse_Result,
		sem_res: ^css_semantic.Semantic_Result,
		user_data: rawptr,
	) {
		hits := (^int)(user_data)
		if input != nil && parse_res != nil && parse_res.sheet != nil && sem_res == nil {
			sync.atomic_add(hits, 1)
		}
	}

	po_sum, po_err := run_batch(inputs[:4], Batch_Options{
		num_workers   = 2,
		run_semantic  = false,
		file_callback = parse_only_cb,
		user_data     = &nil_sem_hits,
	}, context.allocator)
	defer destroy_summary(&po_sum, context.allocator)

	testing.expect_value(t, po_err, mem.Allocator_Error.None)
	testing.expect_value(t, sync.atomic_load(&nil_sem_hits), 4)
}

@(test)
test_css_batch_oom_and_fatal_recovery :: proc(t: ^testing.T) {
	// Build a large stylesheet (~80 KB) that exceeds a tiny Static_VM worker arena budget,
	// alongside tiny stylesheets that fit easily in the same worker arena after arena.reset().
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 1200 {
		fmt.sbprintf(&sb, ".cls-%d {{ color: #123456; margin: %dpx; padding: %dpx; }}\n", i, i, i + 1)
	}
	huge_css := strings.to_string(sb)

	oom_inputs := [4]Batch_File_Input{
		{path = "huge.css", text = huge_css, id = sp.Source_Id(0)},
		{path = "tiny_a.css", text = ".a { color: red; }", id = sp.Source_Id(1)},
		{path = "tiny_b.css", text = ".b { color: blue; }", id = sp.Source_Id(2)},
		{path = "tiny_c.css", text = ".c { color: green; }", id = sp.Source_Id(3)},
	}

	// Single worker guarantees huge.css hits OOM first, then tiny_*.css run on the exact same reset arena.
	oom_sum, oom_err := run_batch(oom_inputs[:], Batch_Options{
		num_workers         = 1,
		run_semantic        = true,
		worker_arena_bytes  = 4 * mem.Kilobyte,
		collect_diagnostics = true,
	}, context.allocator)
	defer destroy_summary(&oom_sum, context.allocator)

	testing.expect_value(t, oom_err, mem.Allocator_Error.None)
	testing.expect_value(t, oom_sum.files_total, u64(4))
	testing.expect_value(t, oom_sum.oom_files, u64(1))
	testing.expect_value(t, oom_sum.fatal_errors_total, u64(1))
	testing.expect_value(t, oom_sum.results[0].oom_hit, true)
	testing.expect_value(t, oom_sum.results[0].has_fatal_error, true)
	testing.expect_value(t, oom_sum.results[0].has_errors, true)
	for i in 1 ..< 4 {
		testing.expect_value(t, oom_sum.results[i].oom_hit, false)
		testing.expect_value(t, oom_sum.results[i].has_errors, false)
		testing.expect_value(t, oom_sum.results[i].rule_count, u32(1))
	}

	// Fatal recovery-limit guard skips semantic analysis and reports fatal_errors_total.
	fatal_sem_was_nil: int
	fatal_cb :: proc(
		input: ^Batch_File_Input,
		parse_res: ^css_parser.Parse_Result,
		sem_res: ^css_semantic.Semantic_Result,
		user_data: rawptr,
	) {
		_ = input
		_ = parse_res
		if sem_res == nil {
			sync.atomic_add((^int)(user_data), 1)
		}
	}

	fatal_inputs := [2]Batch_File_Input{
		{path = "many_errors.css", text = "} } } } } }", id = sp.Source_Id(0)},
		{path = "clean.css", text = "a { color: red; }", id = sp.Source_Id(1)},
	}

	fatal_sum, fatal_err := run_batch(fatal_inputs[:], Batch_Options{
		num_workers         = 2,
		parse_opts          = css_parser.Css_Parse_Options{max_recoveries = 2},
		run_semantic        = true,
		collect_diagnostics = true,
		file_callback       = fatal_cb,
		user_data           = &fatal_sem_was_nil,
	}, context.allocator)
	defer destroy_summary(&fatal_sum, context.allocator)

	testing.expect_value(t, fatal_err, mem.Allocator_Error.None)
	testing.expect_value(t, fatal_sum.files_total, u64(2))
	testing.expect_value(t, fatal_sum.fatal_errors_total, u64(1))
	testing.expect_value(t, fatal_sum.oom_files, u64(0))
	testing.expect_value(t, fatal_sum.results[0].has_fatal_error, true)
	testing.expect_value(t, fatal_sum.results[1].has_fatal_error, false)
	testing.expect_value(t, fatal_sum.results[1].has_errors, false)
	testing.expect_value(t, sync.atomic_load(&fatal_sem_was_nil), 1)
}

@(test)
test_css_batch_10000_files_zero_leak_stress :: proc(t: ^testing.T) {
	NUM_FILES :: 10_000
	inputs := make([]Batch_File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	// Build 16 distinct modern CSS variants exercising nesting, layers, custom properties,
	// @property, @keyframes, @container, @media, and CSS Modules.
	variants := make([]string, 16, context.allocator)
	defer {
		for v in variants {
			delete(v, context.allocator)
		}
		delete(variants, context.allocator)
	}

	for i in 0 ..< 16 {
		if i % 2 == 0 {
			variants[i] = fmt.aprintf(
				`@layer tokens, ui;
@property --c-%d {{ syntax: "<color>"; inherits: true; initial-value: #336699; }}
:root {{ --c-%d: #12%02x56; --sp-%d: %dpx; }}
@layer ui {{
	.box-%d {{
		color: var(--c-%d);
		padding: calc(var(--sp-%d) * 2);
		&:hover {{
			background: var(--c-%d);
		}}
		@media (min-width: %drem) {{
			gap: var(--sp-%d);
		}}
	}}
}}
@keyframes spin-%d {{ from {{ opacity: 0; }} to {{ opacity: 1; }} }}
.anim-%d {{ animation: spin-%d 150ms linear; }}
`,
				i, i, (i * 15) & 0xff, i, 4 + i, i, i, i, i, 30 + i, i, i, i, i,
				allocator = context.allocator,
			)
		} else {
			variants[i] = fmt.aprintf(
				`:global(:root) {{ --m-%d: %dpx; --fg-%d: #222; }}
@container card (min-width: %dpx) {{
	.item-%d {{
		margin: var(--m-%d);
		color: var(--fg-%d);
		&:is(.active, :focus-visible) {{
			outline-offset: var(--m-%d);
		}}
	}}
}}
`,
				i, 8 + i, i, 200 + i * 20, i, i, i, i,
				allocator = context.allocator,
			)
		}
	}

	expected_bytes: u64 = 0
	for i in 0 ..< NUM_FILES {
		v := i & 15
		is_module := (v & 1) == 1
		path := "stress.module.css" if is_module else "stress.css"
		text := variants[v]
		expected_bytes += u64(len(text))
		inputs[i] = Batch_File_Input{
			path    = path,
			text    = text,
			id      = sp.Source_Id(i),
			options = css_syntax.css_options_from_path(path),
		}
	}

	sum, err := run_batch(inputs, Batch_Options{
		num_workers         = 4,
		run_semantic        = true,
		semantic_opts       = css_semantic.Css_Semantic_Options{check_diagnostics = true},
		collect_diagnostics = true,
	}, context.allocator)
	defer destroy_summary(&sum, context.allocator)

	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect_value(t, sum.files_total, u64(NUM_FILES))
	testing.expect_value(t, sum.bytes_total, expected_bytes)
	testing.expect_value(t, sum.errors_total, u64(0))
	testing.expect_value(t, sum.fatal_errors_total, u64(0))
	testing.expect_value(t, sum.oom_files, u64(0))
	testing.expect_value(t, len(sum.results), NUM_FILES)
	testing.expect_value(t, len(sum.diags), 0)

	// Verify exact per-file invariants and aggregate consistency across all 10,000 files.
	rules_acc: u64 = 0
	nodes_acc: u64 = 0
	vars_acc: u64 = 0
	for i in 0 ..< NUM_FILES {
		r := sum.results[i]
		testing.expect_value(t, r.source_id, sp.Source_Id(i))
		testing.expect_value(t, r.has_errors, false)
		testing.expect_value(t, r.has_fatal_error, false)
		testing.expect_value(t, r.oom_hit, false)
		testing.expect_value(t, r.diag_count, u32(0))
		rules_acc += u64(r.rule_count)
		nodes_acc += u64(r.node_count)
		vars_acc += u64(r.var_ref_count)
	}

	testing.expect_value(t, rules_acc, sum.rules_total)
	testing.expect_value(t, nodes_acc, sum.nodes_total)
	// Even variants have 6 semantic rules & 4 var refs; odd variants have 4 semantic rules & 3 var refs.
	testing.expect(t, sum.rules_total >= u64(NUM_FILES * 4), "expected >= 40,000 semantic rules across 10k CSS files")
	testing.expect(t, sum.nodes_total > u64(NUM_FILES * 20), "expected substantial AST node count across 10k CSS files")
	testing.expect_value(t, vars_acc, u64((NUM_FILES / 2) * 4 + (NUM_FILES / 2) * 3))
}

@(test)
test_css_batch_zero_implicit_context_allocator :: proc(t: ^testing.T) {
	explicit_alloc := context.allocator

	inputs := [2]Batch_File_Input{
		{path = "ok.css", text = SAMPLE_MODERN_CSS, id = sp.Source_Id(0)},
		{path = "err.css", text = ".bad { color: var(--missing); }", id = sp.Source_Id(1)},
	}

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	sum, err := run_batch(inputs[:], Batch_Options{
		num_workers         = 1,
		run_semantic        = true,
		semantic_opts       = css_semantic.Css_Semantic_Options{check_diagnostics = true},
		collect_diagnostics = true,
	}, explicit_alloc)
	destroy_summary(&sum, explicit_alloc)
	context.allocator = prev_alloc

	testing.expect_value(t, err, mem.Allocator_Error.None)
	testing.expect_value(t, sum.files_total, u64(0))
}
