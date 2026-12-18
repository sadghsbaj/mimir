package main

import "core:fmt"
import "core:mem"
import "core:time"
import "mimir:arena"
import "mimir:cfg"
import "mimir:syntax"

BLOCKS_PER_GRAPH :: 10_000
BUILD_ROUNDS :: 100
QUERY_ROUNDS :: 100

Build_Bench_State :: struct {
	ar:           ^arena.Arena,
	total_blocks: u64,
	total_edges:  u64,
	checksum:     u64,
}

Query_Bench_State :: struct {
	g:            ^cfg.Graph,
	ar:           ^arena.Arena,
	sources:      []cfg.Block_Id,
	targets:      []cfg.Block_Id,
	total_queries: u64,
	reachable_hits: u64,
}

// Build a structured 10,000-block CFG with branches, joins, backedges, and an error harness.
build_10k_cfg :: proc(g: ^cfg.Graph, alloc: mem.Allocator) -> (first_block, last_block: cfg.Block_Id) {
	cfg.init(g, alloc)

	b: cfg.Builder
	cfg.builder_init(&b, g, alloc)
	defer cfg.builder_destroy(&b)

	err_h := cfg.attach_error_harness(&b, .Error_Implicit)
	first_block = cfg.new_basic_block_normal(&b, syntax.Node_Id(0))
	prev := first_block

	// 2,499 diamond/loop groups * 4 blocks + 2 initial + 2 tail = exact 10,000 blocks.
	groups := (BLOCKS_PER_GRAPH - 4) / 4
	node_id := u32(1)
	for i in 0 ..< groups {
		cond := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id))
		cfg.append_condition_to(&b, cond, syntax.Node_Id(node_id))
		node_id += 1
		_ = cfg.add_edge(g, prev, cond, .Normal)

		then_bb := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id))
		cfg.push_statement(&b, syntax.Node_Id(node_id))
		node_id += 1

		else_bb := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id), {.Implicit_Else})
		cfg.push_statement(&b, syntax.Node_Id(node_id))
		node_id += 1

		join_bb := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id))
		node_id += 1

		_ = cfg.add_edge(g, cond, then_bb, .True_Branch, syntax.Node_Id(node_id - 3))
		_ = cfg.add_edge(g, cond, else_bb, .False_Branch, syntax.Node_Id(node_id - 3))
		_ = cfg.add_edge(g, then_bb, join_bb, .Normal)
		_ = cfg.add_edge(g, else_bb, join_bb, .Normal)

		// Add periodic backedges to model realistic loops.
		if i % 8 == 0 {
			_ = cfg.add_edge(g, then_bb, cond, .Backedge)
		}
		prev = join_bb
	}

	tail_a := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id))
	_ = cfg.add_edge(g, prev, tail_a, .Normal)
	tail_b := cfg.new_basic_block_normal(&b, syntax.Node_Id(node_id + 1))
	_ = cfg.add_edge(g, tail_a, tail_b, .Normal)
	cfg.push_implicit_return(&b)

	cfg.release_error_harness(&b, err_h)
	last_block = tail_b
	return first_block, last_block
}

main :: proc() {
	fmt.println("=== mimir Phase 6 (cfg) Benchmarks (-o:speed) ===")

	// 1. CFG construction benchmark (10,000-block graph on mimir:arena).
	build_ar: arena.Arena
	assert(arena.init(&build_ar) == nil)
	defer arena.destroy(&build_ar)

	build_state := Build_Bench_State{
		ar = &build_ar,
	}

	build_opts := time.Benchmark_Options{
		rounds    = BUILD_ROUNDS,
		bytes     = BLOCKS_PER_GRAPH * size_of(cfg.Basic_Block),
		user_data = &build_state,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Build_Bench_State)(o.user_data)
			total_blocks: u64
			total_edges: u64
			checksum: u64

			for _ in 0 ..< o.rounds {
				g: cfg.Graph
				first_b, last_b := build_10k_cfg(&g, arena.allocator(s.ar))
				total_blocks += u64(cfg.block_count(&g))
				total_edges += u64(cfg.edge_count(&g))
				checksum ~= u64(first_b) + u64(last_b) + u64(cfg.instruction_count(&g))
				arena.reset(s.ar)
			}

			s.total_blocks = total_blocks
			s.total_edges = total_edges
			s.checksum = checksum
			o.processed = o.rounds * o.bytes
			return nil
		},
	}

	assert(time.benchmark(&build_opts) == nil)
	if build_state.checksum == max(u64) {
		fmt.println(build_state.checksum)
	}

	build_secs := time.duration_seconds(build_opts.duration)
	m_blocks_per_sec := (f64(build_state.total_blocks) / build_secs) / 1e6
	m_edges_per_sec := (f64(build_state.total_edges) / build_secs) / 1e6
	fmt.printf(
		"%-28s : %6.2f M blocks/s | %6.2f M edges/s  (%d blocks, %d edges / graph, %v / %d rounds)\n",
		"cfg_build_10k",
		m_blocks_per_sec,
		m_edges_per_sec,
		build_state.total_blocks / u64(BUILD_ROUNDS),
		build_state.total_edges / u64(BUILD_ROUNDS),
		build_opts.duration,
		BUILD_ROUNDS,
	)

	// 2. Reachability query benchmark on a 10,000-block CFG.
	graph_ar: arena.Arena
	assert(arena.init(&graph_ar) == nil)
	defer arena.destroy(&graph_ar)

	g: cfg.Graph
	first_b, last_b := build_10k_cfg(&g, arena.allocator(&graph_ar))
	n := cfg.block_count(&g)

	sources := [?]cfg.Block_Id{
		first_b,
		cfg.Block_Id(n / 4),
		cfg.Block_Id(n / 2),
		cfg.Block_Id((3 * n) / 4),
		last_b,
	}
	targets := [?]cfg.Block_Id{
		last_b,
		cfg.Block_Id((3 * n) / 4),
		cfg.Block_Id(n / 2),
		first_b,
		cfg.Block_Id(n / 4),
	}

	scratch_ar: arena.Arena
	assert(arena.init(&scratch_ar) == nil)
	defer arena.destroy(&scratch_ar)

	query_state := Query_Bench_State{
		g       = &g,
		ar      = &scratch_ar,
		sources = sources[:],
		targets = targets[:],
	}

	query_opts := time.Benchmark_Options{
		rounds    = QUERY_ROUNDS,
		bytes     = int(n) * len(sources),
		user_data = &query_state,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Query_Bench_State)(o.user_data)
			queries: u64
			hits: u64

			for _ in 0 ..< o.rounds {
				for i in 0 ..< len(s.sources) {
					if cfg.is_reachable(s.g, s.sources[i], s.targets[i], arena.allocator(s.ar)) {
						hits += 1
					}
					queries += 1
					arena.reset(s.ar)
				}
			}

			s.total_queries = queries
			s.reachable_hits = hits
			o.processed = o.rounds * o.bytes
			return nil
		},
	}

	assert(time.benchmark(&query_opts) == nil)
	query_secs := time.duration_seconds(query_opts.duration)
	k_queries_per_sec := (f64(query_state.total_queries) / query_secs) / 1e3
	m_traversed_blocks_per_sec := (f64(query_state.total_queries) * f64(n) / query_secs) / 1e6
	fmt.printf(
		"%-28s : %6.2f K queries/s | %6.1f M blk-vis/s  (%d queries, %d hits, %v)\n",
		"cfg_is_reachable_10k",
		k_queries_per_sec,
		m_traversed_blocks_per_sec,
		query_state.total_queries,
		query_state.reachable_hits,
		query_opts.duration,
	)
}
