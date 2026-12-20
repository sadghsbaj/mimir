#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import mimir_fmt "../../../packages/fmt"
import ir "mimir_fmt:ir"
import workspace "../../../packages/workspace"

@(private = "file", require_results)
_resolve_fmt_kind :: proc(case_name: string, fixture_path: string) -> workspace.File_Kind {
	kind := workspace.classify_path(fixture_path)
	if mimir_fmt.is_formattable_kind(kind) {
		return kind
	}
	if strings.contains(case_name, "_tsx_") || strings.has_suffix(case_name, "_tsx") {
		return .TSX
	}
	if strings.contains(case_name, "_jsx_") || strings.has_suffix(case_name, "_jsx") {
		return .JSX
	}
	if strings.contains(case_name, "_ts_") || strings.has_suffix(case_name, "_ts") {
		return .TS
	}
	if strings.contains(case_name, "_js_") || strings.has_suffix(case_name, "_js") {
		return .JS
	}
	if strings.contains(case_name, "_css_") || strings.has_suffix(case_name, "_css") {
		return .CSS
	}
	if strings.contains(case_name, "_jsonc_") || strings.has_suffix(case_name, "_jsonc") {
		return .JSONC
	}
	if strings.contains(case_name, "_json_") || strings.has_suffix(case_name, "_json") {
		return .JSON
	}
	if strings.contains(case_name, "_toml_") || strings.has_suffix(case_name, "_toml") {
		return .TOML
	}
	if strings.contains(case_name, "_yaml_") || strings.has_suffix(case_name, "_yaml") {
		return .YAML
	}
	if strings.contains(case_name, "_xml_") || strings.has_suffix(case_name, "_xml") {
		return .XML
	}
	if strings.contains(case_name, "_html_") || strings.has_suffix(case_name, "_html") {
		return .HTML
	}
	if strings.contains(case_name, "_svelte_") || strings.has_suffix(case_name, "_svelte") {
		return .Svelte
	}
	if strings.contains(case_name, "_astro_") || strings.has_suffix(case_name, "_astro") {
		return .Astro
	}
	if strings.contains(case_name, "_md_") || strings.has_suffix(case_name, "_md") {
		return .MD
	}
	fail("cannot determine formattable dialect for fmt/%s (%q)", case_name, fixture_path)
}

@(require_results)
run_suite_fmt :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	kind := _resolve_fmt_kind(case_name, fixture_path)
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	out_arena: arena.Arena
	if err := arena.init(
		&out_arena,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 8 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for fmt/%s: %v", case_name, err)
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
		fail("arena.init(scratch_arena) failed for fmt/%s: %v", case_name, err)
	}
	defer arena.destroy(&scratch_arena)

	// Standardized formatting options matching competitors:
	// line_width=100, indent_width=2, Space, Double, Always, All, html_whitespace=Css.
	opts := ir.DEFAULT_FORMAT_OPTIONS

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
		_ = diag.bag_init(&bag, {}, arena.allocator(&out_arena))
		fres := mimir_fmt.format_source(
			text,
			kind,
			opts,
			out_arena     = &out_arena,
			diags         = &bag,
			alloc         = alloc,
			scratch_arena = &scratch_arena,
		)

		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}

		out_len := u64(len(fres.output))
		if fres.ok && out_len > 0 {
			anti_dce ~= out_len ~ u64(fres.output[0]) ~ u64(fres.output[len(fres.output) - 1])
		}

		if i == total_runs - 1 {
			sink = out_len
			cur_diags := u64(len(bag.items))
			if !fres.ok || out_len == 0 {
				cur_diags = max(cur_diags, 1)
			}
			diags = cur_diags
			arena_used = arena.total_used(&out_arena)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "fmt",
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
