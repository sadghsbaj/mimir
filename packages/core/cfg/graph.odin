#+vet explicit-allocators
package cfg

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:syntax"

// Structure-of-Arrays directed control-flow graph with intrusive edge and instruction lists.
Graph :: struct {
	blocks:       #soa[dynamic]Basic_Block,
	edges:        #soa[dynamic]Edge,
	instructions: #soa[dynamic]Instruction,
	entry_block:  Block_Id,
	oom:          bool,
	allocator:    mem.Allocator,
}

@(private = "file", cold)
_cfg_assert_fail :: #force_no_inline proc "contextless" (msg: string) -> ! {
	context = runtime.default_context()
	panic(msg)
}

@(private = "file")
_cfg_assert :: #force_inline proc "contextless" (cond: bool, msg: string) {
	when !ODIN_DISABLE_ASSERT {
		if intrinsics.unlikely(!cond) {
			_cfg_assert_fail(msg)
		}
	}
}

@(private = "file", cold, require_results)
_grow_blocks :: #force_no_inline proc "contextless" (g: ^Graph) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(g.blocks) + 8, 16)
	if non_zero_reserve_soa(&g.blocks, new_cap) != nil {
		g.oom = true
		return false
	}
	return true
}

@(private = "file", cold, require_results)
_grow_edges :: #force_no_inline proc "contextless" (g: ^Graph) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(g.edges) + 8, 32)
	if non_zero_reserve_soa(&g.edges, new_cap) != nil {
		g.oom = true
		return false
	}
	return true
}

@(private = "file", cold, require_results)
_grow_instructions :: #force_no_inline proc "contextless" (g: ^Graph) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(g.instructions) + 8, 16)
	if non_zero_reserve_soa(&g.instructions, new_cap) != nil {
		g.oom = true
		return false
	}
	return true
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
	g^ = Graph{
		entry_block = BLOCK_ID_NONE,
		allocator   = allocator,
	}
	g.blocks.allocator = allocator
	g.edges.allocator = allocator
	g.instructions.allocator = allocator
	if block_cap > 0 {
		_ = non_zero_reserve_soa(&g.blocks, block_cap)
	}
	if edge_cap > 0 {
		_ = non_zero_reserve_soa(&g.edges, edge_cap)
	}
	if instr_cap > 0 {
		_ = non_zero_reserve_soa(&g.instructions, instr_cap)
	}
}

// Clear all blocks, edges, and instructions while preserving allocated backing capacity.
reset :: proc "contextless" (g: ^Graph) {
	if g == nil {
		return
	}
	runtime.raw_soa_footer(&g.blocks).len = 0
	runtime.raw_soa_footer(&g.edges).len = 0
	runtime.raw_soa_footer(&g.instructions).len = 0
	g.entry_block = BLOCK_ID_NONE
	g.oom = false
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
add_block :: proc "contextless" (
	g: ^Graph,
	ast_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
	flags: Block_Flags = {},
) -> Block_Id {
	_cfg_assert(g != nil, "cfg.add_block: nil graph")
	footer := runtime.raw_soa_footer(&g.blocks)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_grow_blocks(g) {
			return BLOCK_ID_NONE
		}
	}
	#no_bounds_check {
		g.blocks[idx] = Basic_Block{
			ast_node_id = ast_node_id,
			first_out   = EDGE_ID_NONE,
			first_in    = EDGE_ID_NONE,
			instr_head  = INSTRUCTION_ID_NONE,
			instr_tail  = INSTRUCTION_ID_NONE,
			in_degree   = 0,
			out_degree  = 0,
			instr_count = 0,
			flags       = flags,
		}
	}
	footer.len = idx + 1
	return Block_Id(idx)
}

// Append a directed edge from -> to with Oxc reachability propagation semantics.
@(require_results)
add_edge :: proc "contextless" (
	g: ^Graph,
	from, to: Block_Id,
	kind: Edge_Kind,
	branch_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Edge_Id {
	_cfg_assert(g != nil, "cfg.add_edge: nil graph")
	if intrinsics.unlikely(block_id_is_none(from) || block_id_is_none(to)) {
		return EDGE_ID_NONE
	}
	_cfg_assert(int(from) < len(g.blocks), "cfg.add_edge: source block out of bounds")
	_cfg_assert(int(to) < len(g.blocks), "cfg.add_edge: target block out of bounds")

	footer := runtime.raw_soa_footer(&g.edges)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_grow_edges(g) {
			return EDGE_ID_NONE
		}
	}

	// Oxc reachability propagation on edge insertion:
	// 1. New_Function always starts a reachable subgraph.
	// 2. Unreachable edge or unreachable source marks target unreachable only if it had no prior incoming edges.
	// 3. Otherwise, any reachable incoming edge revives target unless it carries an explicit Unreachable instruction.
	#no_bounds_check {
		if kind == .New_Function {
			g.blocks.flags[to] -= {.Unreachable}
		} else if kind == .Unreachable || (.Unreachable in g.blocks.flags[from]) {
			if g.blocks.in_degree[to] == 0 {
				g.blocks.flags[to] += {.Unreachable}
			}
		} else if (.Unreachable in g.blocks.flags[to]) && !block_has_unreachable_instr(g, to) {
			g.blocks.flags[to] -= {.Unreachable}
		}
	}

	edge_id := Edge_Id(idx)
	#no_bounds_check {
		g.edges[idx] = Edge{
			from           = from,
			to             = to,
			next_out       = g.blocks.first_out[from],
			next_in        = g.blocks.first_in[to],
			branch_node_id = branch_node_id,
			kind           = kind,
		}
		footer.len = idx + 1

		g.blocks.first_out[from] = edge_id
		g.blocks.out_degree[from] += 1
		g.blocks.first_in[to] = edge_id
		g.blocks.in_degree[to] += 1
	}
	return edge_id
}

// Append an instruction to block in FIFO order in O(1) time with zero per-block allocations.
@(require_results)
add_instruction :: proc "contextless" (
	g: ^Graph,
	block: Block_Id,
	kind: Instruction_Kind,
	node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Instruction_Id {
	_cfg_assert(g != nil, "cfg.add_instruction: nil graph")
	if intrinsics.unlikely(block_id_is_none(block)) {
		return INSTRUCTION_ID_NONE
	}
	_cfg_assert(int(block) < len(g.blocks), "cfg.add_instruction: block out of bounds")

	footer := runtime.raw_soa_footer(&g.instructions)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_grow_instructions(g) {
			return INSTRUCTION_ID_NONE
		}
	}
	instr_id := Instruction_Id(idx)
	#no_bounds_check {
		g.instructions[idx] = Instruction{
			node_id       = node_id,
			next_in_block = INSTRUCTION_ID_NONE,
			kind          = kind,
		}
		footer.len = idx + 1

		tail := g.blocks.instr_tail[block]
		if instruction_id_is_none(tail) {
			g.blocks.instr_head[block] = instr_id
			g.blocks.instr_tail[block] = instr_id
		} else {
			g.instructions.next_in_block[tail] = instr_id
			g.blocks.instr_tail[block] = instr_id
		}
		g.blocks.instr_count[block] += 1
	}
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
block_is_unreachable :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) -> bool {
	if intrinsics.unlikely(block_id_is_none(id)) {
		return false
	}
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.block_is_unreachable: invalid block")
	#no_bounds_check return .Unreachable in g.blocks.flags[id]
}

// Mark block id as unreachable.
block_mark_unreachable :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) {
	if intrinsics.unlikely(block_id_is_none(id)) {
		return
	}
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.block_mark_unreachable: invalid block")
	#no_bounds_check g.blocks.flags[id] += {.Unreachable}
}

// Mark block id as reachable (clear the Unreachable flag).
block_mark_reachable :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) {
	if intrinsics.unlikely(block_id_is_none(id)) {
		return
	}
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.block_mark_reachable: invalid block")
	#no_bounds_check g.blocks.flags[id] -= {.Unreachable}
}

// Return true iff any instruction in block id has kind .Unreachable.
@(require_results)
block_has_unreachable_instr :: proc "contextless" (g: ^Graph, id: Block_Id) -> bool {
	if intrinsics.unlikely(block_id_is_none(id)) {
		return false
	}
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.block_has_unreachable_instr: invalid block")
	#no_bounds_check {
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
	}
	return false
}

// Return the last instruction appended to block id in O(1) time.
@(require_results)
block_last_instruction :: proc "contextless" (
	g: ^Graph,
	id: Block_Id,
) -> (
	kind: Instruction_Kind,
	node_id: syntax.Node_Id,
	ok: bool,
) {
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.block_last_instruction: invalid block")
	#no_bounds_check {
		tail := g.blocks.instr_tail[id]
		if instruction_id_is_none(tail) {
			return {}, syntax.NODE_ID_NONE, false
		}
		return g.instructions.kind[tail], g.instructions.node_id[tail], true
	}
}

// Return the first outgoing Edge_Id for block id (or EDGE_ID_NONE if out_degree == 0).
@(require_results)
first_out_edge :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) -> Edge_Id {
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.first_out_edge: invalid block")
	#no_bounds_check return g.blocks.first_out[id]
}

// Return the next outgoing Edge_Id in the intrusive adjacency list (or EDGE_ID_NONE at end).
@(require_results)
next_out_edge :: #force_inline proc "contextless" (g: ^Graph, id: Edge_Id) -> Edge_Id {
	_cfg_assert(g != nil && int(id) < len(g.edges), "cfg.next_out_edge: invalid edge")
	#no_bounds_check return g.edges.next_out[id]
}

// Return the first incoming Edge_Id for block id (or EDGE_ID_NONE if in_degree == 0).
@(require_results)
first_in_edge :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) -> Edge_Id {
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.first_in_edge: invalid block")
	#no_bounds_check return g.blocks.first_in[id]
}

// Return the next incoming Edge_Id in the intrusive adjacency list (or EDGE_ID_NONE at end).
@(require_results)
next_in_edge :: #force_inline proc "contextless" (g: ^Graph, id: Edge_Id) -> Edge_Id {
	_cfg_assert(g != nil && int(id) < len(g.edges), "cfg.next_in_edge: invalid edge")
	#no_bounds_check return g.edges.next_in[id]
}

// Return the first Instruction_Id in block id in FIFO order (or INSTRUCTION_ID_NONE if empty).
@(require_results)
first_instruction :: #force_inline proc "contextless" (g: ^Graph, id: Block_Id) -> Instruction_Id {
	_cfg_assert(g != nil && int(id) < len(g.blocks), "cfg.first_instruction: invalid block")
	#no_bounds_check return g.blocks.instr_head[id]
}

// Return the next Instruction_Id in the block's intrusive FIFO list (or INSTRUCTION_ID_NONE at tail).
@(require_results)
next_instruction :: #force_inline proc "contextless" (g: ^Graph, id: Instruction_Id) -> Instruction_Id {
	_cfg_assert(g != nil && int(id) < len(g.instructions), "cfg.next_instruction: invalid instruction")
	#no_bounds_check return g.instructions.next_in_block[id]
}

// Return true iff g contains a directed edge from -> to with the given kind.
@(require_results)
has_edge :: proc "contextless" (g: ^Graph, from, to: Block_Id, kind: Edge_Kind) -> bool {
	_cfg_assert(g != nil && int(from) < len(g.blocks), "cfg.has_edge: invalid source block")
	#no_bounds_check {
		for e := g.blocks.first_out[from]; !edge_id_is_none(e); e = g.edges.next_out[e] {
			if g.edges.to[e] == to && g.edges.kind[e] == kind {
				return true
			}
		}
	}
	return false
}
