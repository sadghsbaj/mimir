#+vet explicit-allocators
package cfg

import "core:mem"
import "mimir:syntax"

// Structure-of-Arrays directed control-flow graph with intrusive edge and instruction lists.
Graph :: struct {
	blocks:       #soa[dynamic]Basic_Block,
	edges:        #soa[dynamic]Edge,
	instructions: #soa[dynamic]Instruction,
	entry_block:  Block_Id,
	allocator:    mem.Allocator,
}

// Initialize g on allocator with empty block, edge, and instruction tables.
init :: proc(g: ^Graph, allocator: mem.Allocator = context.allocator) {
	init_with_capacity(g, 0, 0, 0, allocator)
}

// Initialize g on allocator with pre-reserved block, edge, and instruction capacities.
init_with_capacity :: proc(
	g: ^Graph,
	block_cap: int,
	edge_cap: int,
	instr_cap: int,
	allocator: mem.Allocator = context.allocator,
) {
	if g == nil {
		return
	}
	g.blocks = make_soa(#soa[dynamic]Basic_Block, 0, max(block_cap, 0), allocator)
	g.edges = make_soa(#soa[dynamic]Edge, 0, max(edge_cap, 0), allocator)
	g.instructions = make_soa(#soa[dynamic]Instruction, 0, max(instr_cap, 0), allocator)
	g.entry_block = BLOCK_ID_NONE
	g.allocator = allocator
}

// Clear all blocks, edges, and instructions while preserving allocated backing capacity.
reset :: proc(g: ^Graph) {
	if g == nil {
		return
	}
	clear_soa(&g.blocks)
	clear_soa(&g.edges)
	clear_soa(&g.instructions)
	g.entry_block = BLOCK_ID_NONE
}

// Release all backing memory owned by g and reset it to the empty sentinel state.
destroy :: proc(g: ^Graph) {
	if g == nil {
		return
	}
	delete_soa(g.blocks)
	delete_soa(g.edges)
	delete_soa(g.instructions)
	g^ = Graph{
		entry_block = BLOCK_ID_NONE,
	}
}

// Append a new Basic_Block to g and return its dense Block_Id.
@(require_results)
add_block :: proc(
	g: ^Graph,
	ast_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
	flags: Block_Flags = {},
) -> Block_Id {
	assert(g != nil, "cfg.add_block: nil graph")
	id := Block_Id(len(g.blocks))
	_, err := append_soa(
		&g.blocks,
		Basic_Block{
			ast_node_id = ast_node_id,
			first_out   = EDGE_ID_NONE,
			first_in    = EDGE_ID_NONE,
			instr_head  = INSTRUCTION_ID_NONE,
			instr_tail  = INSTRUCTION_ID_NONE,
			in_degree   = 0,
			out_degree  = 0,
			instr_count = 0,
			flags       = flags,
		},
	)
	assert(err == nil, "cfg.add_block: out of memory")
	return id
}

// Append a directed edge from -> to with Oxc reachability propagation semantics.
@(require_results)
add_edge :: proc(
	g: ^Graph,
	from, to: Block_Id,
	kind: Edge_Kind,
	branch_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Edge_Id {
	assert(g != nil, "cfg.add_edge: nil graph")
	assert(int(from) < len(g.blocks), "cfg.add_edge: source block out of bounds")
	assert(int(to) < len(g.blocks), "cfg.add_edge: target block out of bounds")

	// Oxc reachability propagation on edge insertion:
	// 1. New_Function always starts a reachable subgraph.
	// 2. Unreachable edge or unreachable source marks target unreachable only if it had no prior incoming edges.
	// 3. Otherwise, any reachable incoming edge revives target unless it carries an explicit Unreachable instruction.
	if kind == .New_Function {
		block_mark_reachable(g, to)
	} else if kind == .Unreachable || block_is_unreachable(g, from) {
		if g.blocks.in_degree[to] == 0 {
			block_mark_unreachable(g, to)
		}
	} else if !block_has_unreachable_instr(g, to) {
		block_mark_reachable(g, to)
	}

	edge_id := Edge_Id(len(g.edges))
	_, err := append_soa(
		&g.edges,
		Edge{
			from           = from,
			to             = to,
			next_out       = g.blocks.first_out[from],
			next_in        = g.blocks.first_in[to],
			branch_node_id = branch_node_id,
			kind           = kind,
		},
	)
	assert(err == nil, "cfg.add_edge: out of memory")

	g.blocks.first_out[from] = edge_id
	g.blocks.out_degree[from] += 1
	g.blocks.first_in[to] = edge_id
	g.blocks.in_degree[to] += 1
	return edge_id
}

// Append an instruction to block in FIFO order in O(1) time with zero per-block allocations.
@(require_results)
add_instruction :: proc(
	g: ^Graph,
	block: Block_Id,
	kind: Instruction_Kind,
	node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Instruction_Id {
	assert(g != nil, "cfg.add_instruction: nil graph")
	assert(int(block) < len(g.blocks), "cfg.add_instruction: block out of bounds")

	instr_id := Instruction_Id(len(g.instructions))
	_, err := append_soa(
		&g.instructions,
		Instruction{
			node_id       = node_id,
			next_in_block = INSTRUCTION_ID_NONE,
			kind          = kind,
		},
	)
	assert(err == nil, "cfg.add_instruction: out of memory")

	tail := g.blocks.instr_tail[block]
	if instruction_id_is_none(tail) {
		g.blocks.instr_head[block] = instr_id
		g.blocks.instr_tail[block] = instr_id
	} else {
		g.instructions.next_in_block[tail] = instr_id
		g.blocks.instr_tail[block] = instr_id
	}
	g.blocks.instr_count[block] += 1
	return instr_id
}

// Return the number of basic blocks in g.
@(require_results)
block_count :: #force_inline proc "contextless" (g: ^Graph) -> u32 {
	if g == nil {
		return 0
	}
	return u32(len(g.blocks))
}

// Return the number of directed edges in g.
@(require_results)
edge_count :: #force_inline proc "contextless" (g: ^Graph) -> u32 {
	if g == nil {
		return 0
	}
	return u32(len(g.edges))
}

// Return the total number of instructions across all blocks in g.
@(require_results)
instruction_count :: #force_inline proc "contextless" (g: ^Graph) -> u32 {
	if g == nil {
		return 0
	}
	return u32(len(g.instructions))
}

// Return true iff block id has the Unreachable flag set.
@(require_results)
block_is_unreachable :: #force_inline proc(g: ^Graph, id: Block_Id) -> bool {
	assert(g != nil && int(id) < len(g.blocks), "cfg.block_is_unreachable: invalid block")
	return .Unreachable in g.blocks.flags[id]
}

// Mark block id as unreachable.
block_mark_unreachable :: #force_inline proc(g: ^Graph, id: Block_Id) {
	assert(g != nil && int(id) < len(g.blocks), "cfg.block_mark_unreachable: invalid block")
	g.blocks.flags[id] += {.Unreachable}
}

// Mark block id as reachable (clear the Unreachable flag).
block_mark_reachable :: #force_inline proc(g: ^Graph, id: Block_Id) {
	assert(g != nil && int(id) < len(g.blocks), "cfg.block_mark_reachable: invalid block")
	g.blocks.flags[id] -= {.Unreachable}
}

// Return true iff any instruction in block id has kind .Unreachable.
@(require_results)
block_has_unreachable_instr :: proc(g: ^Graph, id: Block_Id) -> bool {
	assert(g != nil && int(id) < len(g.blocks), "cfg.block_has_unreachable_instr: invalid block")
	if g.blocks.instr_count[id] == 0 {
		return false
	}
	for instr_id := g.blocks.instr_head[id];
	    !instruction_id_is_none(instr_id);
	    instr_id = g.instructions.next_in_block[instr_id] {
		if g.instructions.kind[instr_id] == .Unreachable {
			return true
		}
	}
	return false
}

// Return the last instruction appended to block id in O(1) time.
@(require_results)
block_last_instruction :: proc(
	g: ^Graph,
	id: Block_Id,
) -> (
	kind: Instruction_Kind,
	node_id: syntax.Node_Id,
	ok: bool,
) {
	assert(g != nil && int(id) < len(g.blocks), "cfg.block_last_instruction: invalid block")
	tail := g.blocks.instr_tail[id]
	if instruction_id_is_none(tail) {
		return {}, syntax.NODE_ID_NONE, false
	}
	return g.instructions.kind[tail], g.instructions.node_id[tail], true
}

// Return the first outgoing Edge_Id for block id (or EDGE_ID_NONE if out_degree == 0).
@(require_results)
first_out_edge :: #force_inline proc(g: ^Graph, id: Block_Id) -> Edge_Id {
	assert(g != nil && int(id) < len(g.blocks), "cfg.first_out_edge: invalid block")
	return g.blocks.first_out[id]
}

// Return the next outgoing Edge_Id in the intrusive adjacency list (or EDGE_ID_NONE at end).
@(require_results)
next_out_edge :: #force_inline proc(g: ^Graph, id: Edge_Id) -> Edge_Id {
	assert(g != nil && int(id) < len(g.edges), "cfg.next_out_edge: invalid edge")
	return g.edges.next_out[id]
}

// Return the first incoming Edge_Id for block id (or EDGE_ID_NONE if in_degree == 0).
@(require_results)
first_in_edge :: #force_inline proc(g: ^Graph, id: Block_Id) -> Edge_Id {
	assert(g != nil && int(id) < len(g.blocks), "cfg.first_in_edge: invalid block")
	return g.blocks.first_in[id]
}

// Return the next incoming Edge_Id in the intrusive adjacency list (or EDGE_ID_NONE at end).
@(require_results)
next_in_edge :: #force_inline proc(g: ^Graph, id: Edge_Id) -> Edge_Id {
	assert(g != nil && int(id) < len(g.edges), "cfg.next_in_edge: invalid edge")
	return g.edges.next_in[id]
}

// Return the first Instruction_Id in block id in FIFO order (or INSTRUCTION_ID_NONE if empty).
@(require_results)
first_instruction :: #force_inline proc(g: ^Graph, id: Block_Id) -> Instruction_Id {
	assert(g != nil && int(id) < len(g.blocks), "cfg.first_instruction: invalid block")
	return g.blocks.instr_head[id]
}

// Return the next Instruction_Id in the block's intrusive FIFO list (or INSTRUCTION_ID_NONE at tail).
@(require_results)
next_instruction :: #force_inline proc(g: ^Graph, id: Instruction_Id) -> Instruction_Id {
	assert(g != nil && int(id) < len(g.instructions), "cfg.next_instruction: invalid instruction")
	return g.instructions.next_in_block[id]
}

// Return true iff g contains a directed edge from -> to with the given kind.
@(require_results)
has_edge :: proc(g: ^Graph, from, to: Block_Id, kind: Edge_Kind) -> bool {
	assert(g != nil && int(from) < len(g.blocks), "cfg.has_edge: invalid source block")
	for e := g.blocks.first_out[from]; !edge_id_is_none(e); e = g.edges.next_out[e] {
		if g.edges.to[e] == to && g.edges.kind[e] == kind {
			return true
		}
	}
	return false
}
