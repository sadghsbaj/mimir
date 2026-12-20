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
import css_lexer "mimir_css:lexer"
import css_parser "mimir_css:parser"
import astro "../../../packages/astro"
import html "../../../packages/html"
import svelte "../../../packages/svelte"

@(private = "file", require_results)
_run_svelte :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	desc := source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, desc)
	if sf_err != nil {
		fail("source.from_string failed for svelte/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for svelte/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&ar)
		t0 := time.tick_now()
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := svelte.parse(&ar, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		cur_sink := u64(res.doc.node_count) if res.doc != nil else 0
		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= cur_sink
		if i == total_runs - 1 {
			sink = cur_sink
			diags = u64(len(bag.items))
			arena_used = arena.total_used(&ar)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "svelte",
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

@(private = "file", require_results)
_run_astro :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	desc, ok := source.descriptor_from_path(fixture_path)
	if !ok {
		desc = source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		}
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, desc)
	if sf_err != nil {
		fail("source.from_string failed for astro/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for astro/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&ar)
		t0 := time.tick_now()
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := astro.parse(&ar, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		cur_sink := u64(res.doc.node_count) if res.doc != nil else 0
		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= cur_sink
		if i == total_runs - 1 {
			sink = cur_sink
			diags = u64(len(bag.items))
			arena_used = arena.total_used(&ar)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "astro",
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

@(private = "file", require_results)
_run_css :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	is_lex := strings.has_prefix(case_name, "lex_")
	is_parse := strings.has_prefix(case_name, "parse_")
	if !is_lex && !is_parse {
		fail("unknown css benchmark case %q", case_name)
	}

	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for css/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for css/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&ar)
		t0 := time.tick_now()
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))

		cur_sink: u64
		if is_lex {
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
			cur_sink = tok_count
		} else {
			pres := css_parser.parse(&ar, &sf, &bag, {})
			if pres.sheet != nil {
				cur_sink = u64(len(pres.sheet.items))
			}
		}

		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= cur_sink
		if i == total_runs - 1 {
			sink = cur_sink
			diags = u64(len(bag.items))
			arena_used = arena.total_used(&ar)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "css",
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

@(private = "file", require_results)
_run_html :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for html/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for html/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&ar)
		t0 := time.tick_now()
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := html.parse(&ar, &sf, &bag, html.HTML_OPTIONS_DEFAULT)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		cur_sink := u64(res.doc.node_count) if res.doc != nil else 0
		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= cur_sink
		if i == total_runs - 1 {
			sink = cur_sink
			diags = u64(len(bag.items))
			arena_used = arena.total_used(&ar)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "html",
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

@(require_results)
run_suite_web :: proc(
	suite: string,
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	switch suite {
	case "svelte":
		return _run_svelte(case_name, fixture_path, rounds, alloc)
	case "astro":
		return _run_astro(case_name, fixture_path, rounds, alloc)
	case "css":
		return _run_css(case_name, fixture_path, rounds, alloc)
	case "html":
		return _run_html(case_name, fixture_path, rounds, alloc)
	}
	fail("unknown web suite %q", suite)
}
