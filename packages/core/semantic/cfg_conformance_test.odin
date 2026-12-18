package semantic

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:cfg"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// CFG Structural & Reachability Invariant Verifier
// =============================================================================

@(private = "file")
_resolve_oxc_cfg_fixtures_dir :: proc() -> (string, bool) {
	candidates := [2]string{
		"references/oxc/crates/oxc_semantic/tests/integration/cfg_fixtures",
		"../../references/oxc/crates/oxc_semantic/tests/integration/cfg_fixtures",
	}
	for dir in candidates {
		if os.is_directory(dir) {
			return dir, true
		}
	}
	return "", false
}

@(private = "file")
_verify_cfg_invariants :: proc(
	t: ^testing.T,
	sem: ^Semantic,
	label: string,
	scratch_alloc: runtime.Allocator,
) {
	testing.expectf(t, sem.has_cfg, "[%s] sem.has_cfg must be true", label)
	if !sem.has_cfg {
		return
	}

	g := &sem.cfg_graph
	n_blocks := cfg.block_count(g)
	n_edges := cfg.edge_count(g)
	n_instrs := cfg.instruction_count(g)

	testing.expectf(t, n_blocks > 0, "[%s] CFG must have at least 1 block", label)
	testing.expectf(
		t,
		!cfg.block_id_is_none(g.entry_block) && u32(g.entry_block) < n_blocks,
		"[%s] invalid entry_block=%d (block_count=%d)",
		label,
		g.entry_block,
		n_blocks,
	)
	if n_blocks == 0 {
		return
	}

	// 1. Validate every edge endpoint is in bounds.
	for e_idx in 0 ..< int(n_edges) {
		from := g.edges.from[e_idx]
		to := g.edges.to[e_idx]
		testing.expectf(
			t,
			u32(from) < n_blocks,
			"[%s] edge[%d].from=%d >= block_count=%d",
			label,
			e_idx,
			from,
			n_blocks,
		)
		testing.expectf(
			t,
			u32(to) < n_blocks,
			"[%s] edge[%d].to=%d >= block_count=%d",
			label,
			e_idx,
			to,
			n_blocks,
		)
	}

	// 2. Validate intrusive edge chains (first_out/next_out, first_in/next_in) and instruction chains.
	total_out_walked: u32 = 0
	total_in_walked: u32 = 0
	total_instrs_walked: u32 = 0

	for b_idx in 0 ..< int(n_blocks) {
		b_id := cfg.Block_Id(b_idx)

		out_deg := g.blocks.out_degree[b_idx]
		out_walked: u32 = 0
		for e := cfg.first_out_edge(g, b_id); !cfg.edge_id_is_none(e); e = cfg.next_out_edge(g, e) {
			testing.expectf(
				t,
				u32(e) < n_edges,
				"[%s] bb%d out-edge id=%d >= edge_count=%d",
				label,
				b_idx,
				e,
				n_edges,
			)
			if u32(e) >= n_edges || out_walked > n_edges {
				testing.expectf(t, false, "[%s] bb%d out-edge chain corrupt/cyclic", label, b_idx)
				break
			}
			testing.expectf(
				t,
				g.edges.from[e] == b_id,
				"[%s] bb%d out-edge %d has from=%d",
				label,
				b_idx,
				e,
				g.edges.from[e],
			)
			out_walked += 1
		}
		testing.expectf(
			t,
			out_walked == out_deg,
			"[%s] bb%d out_walked=%d != out_degree=%d",
			label,
			b_idx,
			out_walked,
			out_deg,
		)
		total_out_walked += out_walked

		in_deg := g.blocks.in_degree[b_idx]
		in_walked: u32 = 0
		for e := cfg.first_in_edge(g, b_id); !cfg.edge_id_is_none(e); e = cfg.next_in_edge(g, e) {
			testing.expectf(
				t,
				u32(e) < n_edges,
				"[%s] bb%d in-edge id=%d >= edge_count=%d",
				label,
				b_idx,
				e,
				n_edges,
			)
			if u32(e) >= n_edges || in_walked > n_edges {
				testing.expectf(t, false, "[%s] bb%d in-edge chain corrupt/cyclic", label, b_idx)
				break
			}
			testing.expectf(
				t,
				g.edges.to[e] == b_id,
				"[%s] bb%d in-edge %d has to=%d",
				label,
				b_idx,
				e,
				g.edges.to[e],
			)
			in_walked += 1
		}
		testing.expectf(
			t,
			in_walked == in_deg,
			"[%s] bb%d in_walked=%d != in_degree=%d",
			label,
			b_idx,
			in_walked,
			in_deg,
		)
		total_in_walked += in_walked

		instr_cnt := g.blocks.instr_count[b_idx]
		instr_walked: u32 = 0
		last_instr := cfg.INSTRUCTION_ID_NONE
		for ins := cfg.first_instruction(g, b_id); !cfg.instruction_id_is_none(ins); ins = cfg.next_instruction(g, ins) {
			testing.expectf(
				t,
				u32(ins) < n_instrs,
				"[%s] bb%d instruction id=%d >= instruction_count=%d",
				label,
				b_idx,
				ins,
				n_instrs,
			)
			if u32(ins) >= n_instrs || instr_walked > n_instrs {
				testing.expectf(t, false, "[%s] bb%d instruction chain corrupt/cyclic", label, b_idx)
				break
			}
			last_instr = ins
			instr_walked += 1
		}
		testing.expectf(
			t,
			instr_walked == instr_cnt,
			"[%s] bb%d instr_walked=%d != instr_count=%d",
			label,
			b_idx,
			instr_walked,
			instr_cnt,
		)
		testing.expectf(
			t,
			last_instr == g.blocks.instr_tail[b_idx],
			"[%s] bb%d last_instr=%d != instr_tail=%d",
			label,
			b_idx,
			last_instr,
			g.blocks.instr_tail[b_idx],
		)
		total_instrs_walked += instr_walked
	}

	testing.expectf(
		t,
		total_out_walked == n_edges,
		"[%s] total out-edges walked=%d != edge_count=%d",
		label,
		total_out_walked,
		n_edges,
	)
	testing.expectf(
		t,
		total_in_walked == n_edges,
		"[%s] total in-edges walked=%d != edge_count=%d",
		label,
		total_in_walked,
		n_edges,
	)
	testing.expectf(
		t,
		total_instrs_walked == n_instrs,
		"[%s] total instructions walked=%d != instruction_count=%d",
		label,
		total_instrs_walked,
		n_instrs,
	)

	// 3. Graphviz DOT output succeeds and produces non-empty digraph.
	sb: strings.Builder
	strings.builder_init(&sb, scratch_alloc)
	defer strings.builder_destroy(&sb)
	dot_err := cfg.format_dot(strings.to_writer(&sb), g)
	testing.expectf(t, dot_err == nil, "[%s] cfg.format_dot failed: %v", label, dot_err)
	dot := strings.to_string(sb)
	testing.expectf(
		t,
		len(dot) > 0 && strings.has_prefix(dot, "digraph {\n") && strings.has_suffix(dot, "}\n"),
		"[%s] cfg.format_dot produced malformed output (len=%d)",
		label,
		len(dot),
	)

	// 4. Reachability & cycle queries terminate cleanly across all blocks without crash/leak.
	testing.expectf(
		t,
		cfg.is_reachable(g, g.entry_block, g.entry_block, scratch_alloc),
		"[%s] entry_block must be reachable from itself",
		label,
	)
	for b_idx in 0 ..< int(n_blocks) {
		b_id := cfg.Block_Id(b_idx)
		_ = cfg.is_reachable(g, g.entry_block, b_id, scratch_alloc)
		_ = cfg.is_cyclic(g, b_id, scratch_alloc)
	}

	// 5. Ast_Nodes cfg_block_id invariants.
	if sem.has_nodes {
		n_nodes := ast_nodes_len(&sem.nodes)
		for idx in 0 ..< int(n_nodes) {
			bb := sem.nodes.entries.cfg_block_id[idx]
			if !cfg.block_id_is_none(bb) {
				testing.expectf(
					t,
					u32(bb) < n_blocks,
					"[%s] Ast_Nodes[%d].cfg_block_id=%d >= block_count=%d",
					label,
					idx,
					bb,
					n_blocks,
				)
			}
		}
	}
}

// =============================================================================
// Oxc CFG Conformance Suite (All 43 Pure .js Fixtures)
// =============================================================================

@(test)
test_oxc_cfg_fixtures_all_pure_js :: proc(t: ^testing.T) {
	cfg_dir, found := _resolve_oxc_cfg_fixtures_dir()
	if !found {
		log.info("Skipping test_oxc_cfg_fixtures_all_pure_js: references/oxc/crates/oxc_semantic/tests/integration/cfg_fixtures not present")
		return
	}

	entries, dir_err := os.read_all_directory_by_path(cfg_dir, context.allocator)
	testing.expectf(t, dir_err == nil, "read_all_directory_by_path(%s) failed: %v", cfg_dir, dir_err)
	if dir_err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	arena_err := arena.init(&a)
	testing.expect_value(t, arena_err, runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	tested_count := 0
	for fi in entries {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".js") {
			continue
		}

		data, read_err := os.read_entire_file(fi.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read CFG fixture %s: %v", fi.name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fi.name)
		testing.expectf(t, desc_ok, "descriptor_from_path failed for %s", fi.name)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "from_string failed for %s: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		tested_count += 1

		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		parse_res := parser.parse(&a, &sf, &bag)
		sem_res := analyze(&a, parse_res.program, &bag, Semantic_Options{
			build_cfg   = true,
			build_nodes = true,
		})
		context.allocator = prev_alloc

		testing.expectf(
			t,
			!parse_res.has_errors && !parse_res.has_fatal_error,
			"[%s] Oxc CFG fixture failed to parse (errors=%d)",
			fi.name,
			bag.error_count,
		)
		_verify_cfg_invariants(t, &sem_res.semantic, fi.name, context.allocator)
	}

	testing.expectf(
		t,
		tested_count >= 43,
		"expected >= 43 pure .js Oxc CFG fixtures tested, got %d",
		tested_count,
	)
}
