package main

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import "mimir:span"
import "mimir:str"

Fake_Ast_Node :: struct {
	span:  span.Span,
	id:    u32,
	flags: u32,
	left:  rawptr,
	right: rawptr,
}
#assert(size_of(Fake_Ast_Node) == 32)

bench_arena :: proc() {
	a: arena.Arena
	assert(arena.init(&a) == nil)
	defer arena.destroy(&a)

	NODES_PER_ROUND :: 10_000
	opts := time.Benchmark_Options{
		rounds         = 200,
		bytes          = NODES_PER_ROUND * size_of(Fake_Ast_Node),
		user_data      = &a,
		bench          = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			ar := (^arena.Arena)(o.user_data)
			for _ in 0 ..< o.rounds {
				for i in 0 ..< NODES_PER_ROUND {
					n, err := arena.alloc(ar, Fake_Ast_Node)
					if err != nil {
						return .Allocation_Error
					}
					n.id = u32(i)
				}
				arena.reset(ar)
			}
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	fmt.printf("arena_bump_32B_10k_reset : %8.1f MB/s  (%v / %d rounds)\n", opts.megabytes_per_second, opts.duration, opts.rounds)
}

bench_interner :: proc() {
	sample_idents := [16]string{
		"value", "index", "result", "config", "handleEvent", "createElement",
		"response", "callback", "undefined", "constructor", "prototype",
		"userProfile", "isEnabled", "maxRetries", "parseExpression", "nodeId",
	}
	total_bytes := 0
	for s in sample_idents {
		total_bytes += len(s)
	}

	a: arena.Arena
	assert(arena.init(&a) == nil)
	defer arena.destroy(&a)

	REPS :: 1000
	State :: struct {
		ar:     ^arena.Arena,
		idents: []string,
	}
	st := State{ar = &a, idents = sample_idents[:]}

	opts := time.Benchmark_Options{
		rounds    = 100,
		bytes     = REPS * total_bytes,
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^State)(o.user_data)
			for _ in 0 ..< o.rounds {
				it: str.Interner
				if str.interner_init(&it, {}, arena.allocator(s.ar)) != nil {
					return .Allocation_Error
				}
				for _ in 0 ..< REPS {
					for id in s.idents {
						_, err := str.interner_intern_slice(&it, id)
						if err != nil {
							return .Allocation_Error
						}
					}
				}
				arena.reset(s.ar)
			}
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	fmt.printf("str_interner_slice_16k   : %8.1f MB/s  (%v / %d rounds)\n", opts.megabytes_per_second, opts.duration, opts.rounds)
}

bench_line_index_and_hash :: proc() {
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 4000 {
		fmt.sbprintf(&sb, "export const item_%d: number = computeValue(%d, \"hello world\");\n", i, i)
	}
	src_text := strings.to_string(sb)

	a: arena.Arena
	assert(arena.init(&a) == nil)
	defer arena.destroy(&a)

	State :: struct {
		ar:   ^arena.Arena,
		text: string,
	}
	st := State{ar = &a, text = src_text}

	li_opts := time.Benchmark_Options{
		rounds    = 200,
		bytes     = len(src_text),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^State)(o.user_data)
			for _ in 0 ..< o.rounds {
				li: source.Line_Index
				if source.line_index_build(&li, s.text, .Standard_CRLF, arena.allocator(s.ar)) != nil {
					return .Allocation_Error
				}
				arena.reset(s.ar)
			}
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&li_opts) == nil)
	fmt.printf("source_line_index_4kloc  : %8.1f MB/s  (%v / %d rounds)\n", li_opts.megabytes_per_second, li_opts.duration, li_opts.rounds)

	hash_opts := time.Benchmark_Options{
		rounds    = 500,
		bytes     = len(src_text),
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^State)(o.user_data)
			acc: u64
			for _ in 0 ..< o.rounds {
				sf, err := source.from_string(span.SOURCE_ID_FIRST, "bench.ts", s.text, source.descriptor_ts())
				if err != nil {
					return .Allocation_Error
				}
				acc ~= source.content_hash(&sf)
			}
			if acc == 1 {
				fmt.println(acc)
			}
			o.processed = o.rounds * o.bytes
			return nil
		},
	}
	assert(time.benchmark(&hash_opts) == nil)
	fmt.printf("source_xxh3_hash_4kloc   : %8.1f MB/s  (%v / %d rounds)\n", hash_opts.megabytes_per_second, hash_opts.duration, hash_opts.rounds)
}

bench_diag_format :: proc() {
	sf, err := source.from_string(span.SOURCE_ID_FIRST, "src/app.ts", "const a = 1;\nconst b = 2;\nconst c = 3;\n", source.descriptor_ts())
	assert(err == nil)
	assert(source.line_index_ensure(&sf, context.allocator) == nil)
	defer source.destroy(&sf)

	d := diag.Diagnostic{
		span      = span.from_bounds(13, 18),
		source_id = span.SOURCE_ID_FIRST,
		code      = diag.DIAG_P_EXPECTED_TOKEN,
		severity  = .Error,
		tag       = "expected_token",
		expected  = ";",
		found     = "const",
	}
	diag.diag_set_fix(&d, diag.Fix_Edit{span = span.empty_at(13), replacement = ";"}, .Safe)

	sb := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb)
	w := strings.to_writer(&sb)

	State :: struct {
		sf: ^source.Source_File,
		d:  ^diag.Diagnostic,
		sb: ^strings.Builder,
		w:  ^strings.Builder,
	}
	_ = w
	DIAGS_PER_ROUND :: 1000
	opts := time.Benchmark_Options{
		rounds    = 100,
		bytes     = DIAGS_PER_ROUND * 80,
		user_data = &State{sf = &sf, d = &d, sb = &sb},
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^State)(o.user_data)
			wr := strings.to_writer(s.sb)
			total_out := 0
			for _ in 0 ..< o.rounds {
				strings.builder_reset(s.sb)
				for _ in 0 ..< DIAGS_PER_ROUND {
					_ = diag.format_compact(wr, s.d, s.sf)
				}
				total_out += strings.builder_len(s.sb^)
			}
			o.processed = total_out
			return nil
		},
	}
	assert(time.benchmark(&opts) == nil)
	fmt.printf("diag_format_compact_1k   : %8.1f MB/s  (%v / %d rounds)\n", opts.megabytes_per_second, opts.duration, opts.rounds)
}

main :: proc() {
	fmt.println("=== mimir Phase 1 (L0-L1) ARM64 Benchmarks (-o:speed) ===")
	bench_arena()
	bench_interner()
	bench_line_index_and_hash()
	bench_diag_format()
}
