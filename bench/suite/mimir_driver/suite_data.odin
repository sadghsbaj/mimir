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
import mimir_json "../../../packages/json"
import md "../../../packages/md"
import mimir_toml "../../../packages/toml"
import mimir_xml "../../../packages/xml"
import mimir_yaml "../../../packages/yaml"

@(private = "file", require_results)
_count_json_values :: proc "contextless" (v: ^mimir_json.Value) -> u64 {
	if v == nil {
		return 0
	}
	count: u64 = 1
	#partial switch v.kind {
	case .Array:
		if arr, ok := mimir_json.value_array(v); ok {
			for &elem in arr {
				count += _count_json_values(&elem)
			}
		}
	case .Object:
		if obj, ok := mimir_json.value_object(v); ok {
			for &m in obj.members {
				count += _count_json_values(&m.value)
			}
		}
	}
	return count
}

@(private = "file", require_results)
_count_yaml_values :: proc "contextless" (v: ^mimir_yaml.Value) -> u64 {
	if v == nil {
		return 0
	}
	count: u64 = 1
	#partial switch v.kind {
	case .Sequence:
		if v._len > 0 && v.payload.seq_ptr != nil {
			seq := v.payload.seq_ptr[:v._len]
			for &elem in seq {
				count += _count_yaml_values(&elem)
			}
		}
	case .Mapping:
		if v.payload.map_ptr != nil {
			for &e in v.payload.map_ptr.entries {
				count += _count_yaml_values(&e.key)
				count += _count_yaml_values(&e.value)
			}
		}
	}
	return count
}

@(private = "file", require_results)
_count_yaml_stream_nodes :: proc "contextless" (stream: ^mimir_yaml.Stream) -> u64 {
	if stream == nil {
		return 0
	}
	total: u64
	for &doc in stream.documents {
		if doc.has_root {
			total += _count_yaml_values(&doc.root)
		}
	}
	return total
}

@(private = "file", require_results)
_count_xml_elements_node :: proc "contextless" (node: mimir_xml.Node) -> u64 {
	elem, ok := node.(^mimir_xml.Element)
	if !ok || elem == nil {
		return 0
	}
	total: u64 = 1
	for child in elem.children {
		total += _count_xml_elements_node(child)
	}
	return total
}

@(private = "file", require_results)
_count_xml_elements :: proc "contextless" (doc: ^mimir_xml.Document) -> u64 {
	if doc == nil {
		return 0
	}
	total: u64
	for child in doc.children {
		total += _count_xml_elements_node(child)
	}
	return total
}

@(private = "file", require_results)
_count_toml_entries :: proc "contextless" (tbl: ^mimir_toml.Table) -> u64 {
	if tbl == nil {
		return 0
	}
	total: u64 = u64(len(tbl.entries))
	for &entry in tbl.entries {
		#partial switch entry.value.kind {
		case .Table:
			total += _count_toml_entries(entry.value.table)
		case .Array:
			for &elem in entry.value.array {
				if elem.kind == .Table {
					total += _count_toml_entries(elem.table)
				}
			}
		}
	}
	return total
}

@(private = "file", require_results)
_run_json :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for json/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	is_jsonc := strings.contains(case_name, "jsonc") || strings.has_suffix(fixture_path, ".jsonc")
	opts := mimir_json.JSON_OPTIONS_JSONC if is_jsonc else mimir_json.JSON_OPTIONS_STRICT

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for json/%s: %v", case_name, err)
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
		res := mimir_json.parse(&ar, &sf, &bag, opts)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if res.doc != nil && res.doc.has_root {
			anti_dce ~= u64(res.doc.root.kind) ~ u64(res.doc.root._len)
		}
		if i == total_runs - 1 {
			if res.doc != nil && res.doc.has_root {
				sink = _count_json_values(&res.doc.root)
			}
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
		suite     = "json",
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
_run_yaml :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for yaml/%s: %v", case_name, sf_err)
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
		fail("arena.init failed for yaml/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	opts := mimir_yaml.Parse_Options{
		max_alias_expansions = 100_000,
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
		arena.reset(&ar)
		t0 := time.tick_now()
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := mimir_yaml.parse(&ar, &sf, &bag, opts)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if res.stream != nil {
			anti_dce ~= u64(len(res.stream.documents))
		}
		if i == total_runs - 1 {
			sink = _count_yaml_stream_nodes(res.stream)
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
		suite     = "yaml",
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
_run_xml :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for xml/%s: %v", case_name, sf_err)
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
		fail("arena.init failed for xml/%s: %v", case_name, err)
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
		res := mimir_xml.parse(&ar, &sf, &bag, mimir_xml.XML_OPTIONS_DEFAULT)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if res.doc != nil {
			anti_dce ~= u64(res.doc.node_count)
		}
		if i == total_runs - 1 {
			sink = _count_xml_elements(res.doc)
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
		suite     = "xml",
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
_run_md :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	render_html := strings.has_prefix(case_name, "html_")
	is_parse := strings.has_prefix(case_name, "parse_")
	if !render_html && !is_parse {
		fail("unknown md benchmark case %q", case_name)
	}

	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for md/%s: %v", case_name, sf_err)
	}
	defer source.destroy(&sf)

	opts := md.MD_OPTIONS_DOCS if strings.contains(case_name, "gfm_docs") else md.MD_OPTIONS_GFM

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 64 * mem.Megabyte,
			commit_size  = 4 * mem.Megabyte,
		},
	); err != nil {
		fail("arena.init failed for md/%s: %v", case_name, err)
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
		res := md.parse(&ar, &sf, &bag, opts)

		cur_sink: u64
		if render_html {
			if res.doc != nil {
				html_out, _ := md.render_html(res.doc, arena.allocator(&ar))
				cur_sink = u64(len(html_out))
			}
		} else if res.doc != nil {
			cur_sink = u64(len(res.doc.blocks))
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
		suite     = "md",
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
_run_toml :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, {})
	if sf_err != nil {
		fail("source.from_string failed for toml/%s: %v", case_name, sf_err)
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
		fail("arena.init failed for toml/%s: %v", case_name, err)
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
		res := mimir_toml.parse(&ar, &sf, &bag, {})
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if res.doc != nil && res.doc.root != nil {
			anti_dce ~= u64(len(res.doc.root.entries))
		}
		if i == total_runs - 1 {
			if res.doc != nil && res.doc.root != nil {
				sink = _count_toml_entries(res.doc.root)
			}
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
		suite     = "toml",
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
run_suite_data :: proc(
	suite: string,
	case_name: string,
	fixture_path: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	switch suite {
	case "json":
		return _run_json(case_name, fixture_path, rounds, alloc)
	case "yaml":
		return _run_yaml(case_name, fixture_path, rounds, alloc)
	case "xml":
		return _run_xml(case_name, fixture_path, rounds, alloc)
	case "md":
		return _run_md(case_name, fixture_path, rounds, alloc)
	case "toml":
		return _run_toml(case_name, fixture_path, rounds, alloc)
	}
	fail("unknown data suite %q", suite)
}
