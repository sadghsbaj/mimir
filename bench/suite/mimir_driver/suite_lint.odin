#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import lint_js "mimir_lint:js"
import lint_typos "mimir_lint:typos"
import lint_web "mimir_lint:web"

@(private = "file")
_Lint_Case_Kind :: enum u8 {
	JS,
	CSS,
	Typos,
}

@(private = "file", require_results)
_classify_lint_case :: proc(case_name: string) -> (_Lint_Case_Kind, source.Source_Descriptor, lint_typos.Source_Dialect) {
	if strings.has_prefix(case_name, "lint_typos_") {
		if strings.contains(case_name, "_md") {
			return .Typos, source.Source_Descriptor{}, .Markdown
		}
		if strings.contains(case_name, "_tsx") {
			return .Typos, source.descriptor_tsx(.Unambiguous), .TSX
		}
		if strings.contains(case_name, "_jsx") {
			return .Typos, source.descriptor_jsx(.Unambiguous), .JSX
		}
		if strings.contains(case_name, "_js") {
			return .Typos, source.descriptor_js(.Unambiguous), .JS
		}
		return .Typos, source.descriptor_ts(.Unambiguous), .TS
	}
	if strings.has_prefix(case_name, "lint_css") {
		return .CSS, source.Source_Descriptor{}, .CSS
	}
	if strings.contains(case_name, "_tsx") {
		return .JS, source.descriptor_tsx(.Unambiguous), .TSX
	}
	if strings.contains(case_name, "_jsx") {
		return .JS, source.descriptor_jsx(.Unambiguous), .JSX
	}
	if strings.contains(case_name, "_ts") {
		return .JS, source.descriptor_ts(.Unambiguous), .TS
	}
	if strings.contains(case_name, "_js") {
		return .JS, source.descriptor_js(.Unambiguous), .JS
	}
	fail("unknown lint benchmark case %q", case_name)
}

@(require_results)
run_suite_lint :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	kind, desc, typos_dialect := _classify_lint_case(case_name)
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, desc)
	if sf_err != nil {
		fail("source.from_string failed for lint/%s: %v", case_name, sf_err)
	}

	out_arena: arena.Arena
	if err := arena.init(
		&out_arena,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 32 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init(out_arena) failed for lint/%s: %v", case_name, err)
	}
	defer arena.destroy(&out_arena)

	scratch_arena: arena.Arena
	if err := arena.init(
		&scratch_arena,
		arena.Arena_Options{
			mode           = .Growing_VM,
			reserve_size   = 64 * mem.Megabyte,
			commit_size    = 8 * mem.Megabyte,
			trim_threshold = 64 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init(scratch_arena) failed for lint/%s: %v", case_name, err)
	}
	defer arena.destroy(&scratch_arena)

	// Strict default rule configuration (all 38 JS/TS/JSX/TSX rules, all CSS rules).
	rules := lint_core.default_rule_config()
	js_opts := lint_js.JS_Lint_Options{
		rules  = &rules,
		is_ts  = source.descriptor_is_ts(desc),
		is_jsx = source.descriptor_is_jsx(desc),
	}
	web_opts := lint_web.Web_Lint_Options{
		rules = &rules,
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&out_arena)
		arena.reset(&scratch_arena)
		t0 := time.tick_now()

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, arena.allocator(&out_arena))
		bag.owns_cloned_strings = true

		switch kind {
		case .JS:
			lint_js.lint_source(text, desc, &sf, js_opts, &bag, &scratch_arena, alloc)
			_ = lint_core.apply_suppressions(text, &sf, &bag, {.Rules}, &rules, &scratch_arena, alloc)
		case .CSS:
			lint_web.lint_css_source(text, &sf, web_opts, &bag, &scratch_arena, alloc)
			_ = lint_core.apply_suppressions(text, &sf, &bag, {.Rules}, &rules, &scratch_arena, alloc)
		case .Typos:
			lint_typos.lint_typos(text, typos_dialect, &sf, lint_typos.DEFAULT_TYPOS_OPTIONS, &bag, &scratch_arena, alloc)
		}

		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}

		n_diags := u64(len(bag.items))
		obs := n_diags ~ u64(bag.error_count) ~ (u64(bag.warning_count) << 16)
		if len(bag.items) > 0 {
			obs ~= u64(bag.items[0].span.start) ~ (u64(bag.items[len(bag.items) - 1].span.end) << 8)
		}
		anti_dce ~= obs

		if i == total_runs - 1 {
			sink = n_diags + 1
			diags = n_diags
			arena_used = arena.total_used(&out_arena)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "lint",
		case_name = case_name,
		bytes     = total_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = f64(arena_used) / (1024.0 * 1024.0),
		diags     = diags,
		sink      = sink,
	}
}
