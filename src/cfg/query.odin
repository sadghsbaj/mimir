#+vet explicit-allocators
package cfg

import "core:mem"
import "mimir:syntax"

// Callback evaluating whether a Condition instruction's AST node is a known compile-time boolean.
Eval_Const_Fn :: #type proc(node_id: syntax.Node_Id, user_data: rawptr) -> (val: bool, known: bool)

// Return true iff block to is intra-procedurally reachable from block from.
// Iteratively traverses g with zero recursion, pruning transitions whose parallel edges are all
// .New_Function or .Unreachable.
@(require_results)
is_reachable :: proc(g: ^Graph, from, to: Block_Id, scratch_alloc: mem.Allocator) -> bool {
	assert(g != nil, "cfg.is_reachable: nil graph")
	n := len(g.blocks)
	assert(int(from) < n, "cfg.is_reachable: source block out of bounds")
	assert(int(to) < n, "cfg.is_reachable: target block out of bounds")

	if from == to {
		return true
	}

	words := (n + 63) / 64
	visited, v_err := make([]u64, words, scratch_alloc)
	assert(v_err == nil, "cfg.is_reachable: out of memory")
	defer delete(visited, scratch_alloc)

	stack, s_err := make([dynamic]Block_Id, 0, min(n, 64), scratch_alloc)
	assert(s_err == nil, "cfg.is_reachable: out of memory")
	defer delete(stack)

	bitset_set(visited, u32(from))
	_, push_err := append(&stack, from)
	assert(push_err == nil, "cfg.is_reachable: out of memory")

	for len(stack) > 0 {
		u := pop(&stack)
		for e := g.blocks.first_out[u]; !edge_id_is_none(e); e = g.edges.next_out[e] {
			if edge_kind_is_pruned_for_reachability(g.edges.kind[e]) {
				continue
			}
			v := g.edges.to[e]
			if v == to {
				return true
			}
			if !bitset_test_and_set(visited, u32(v)) {
				_, p_err := append(&stack, v)
				assert(p_err == nil, "cfg.is_reachable: out of memory")
			}
		}
	}

	return false
}

// Return true iff there exists a non-empty directed cycle starting and ending at target.
// Uses an iterative traversal with zero recursion.
@(require_results)
is_cyclic :: proc(g: ^Graph, target: Block_Id, scratch_alloc: mem.Allocator) -> bool {
	assert(g != nil, "cfg.is_cyclic: nil graph")
	n := len(g.blocks)
	assert(int(target) < n, "cfg.is_cyclic: target block out of bounds")

	words := (n + 63) / 64
	visited, v_err := make([]u64, words, scratch_alloc)
	assert(v_err == nil, "cfg.is_cyclic: out of memory")
	defer delete(visited, scratch_alloc)

	stack, s_err := make([dynamic]Block_Id, 0, min(n, 64), scratch_alloc)
	assert(s_err == nil, "cfg.is_cyclic: out of memory")
	defer delete(stack)

	bitset_set(visited, u32(target))
	_, push_err := append(&stack, target)
	assert(push_err == nil, "cfg.is_cyclic: out of memory")

	for len(stack) > 0 {
		u := pop(&stack)
		for e := g.blocks.first_out[u]; !edge_id_is_none(e); e = g.edges.next_out[e] {
			v := g.edges.to[e]
			if v == target {
				return true
			}
			if !bitset_test_and_set(visited, u32(v)) {
				_, p_err := append(&stack, v)
				assert(p_err == nil, "cfg.is_cyclic: out of memory")
			}
		}
	}

	return false
}

// Detect whether header is the entry/cyclic point of a statically infinite loop:
// - `for (;;)`: empty header block with incoming Backedge and no outgoing Backedge
// - `while (true)` / `for (; true; )`: header has a single Condition evaluating to true
// - `do { ... } while (true)`: backedge source has a single Condition evaluating to true
// Returns (backedge_source, true) when infinite, or (BLOCK_ID_NONE, false) otherwise.
@(require_results)
is_infinite_loop_start :: proc(
	g: ^Graph,
	header: Block_Id,
	eval_fn: Eval_Const_Fn,
	user_data: rawptr,
) -> (
	loop_end: Block_Id,
	is_inf: bool,
) {
	assert(g != nil, "cfg.is_infinite_loop_start: nil graph")
	assert(int(header) < len(g.blocks), "cfg.is_infinite_loop_start: header out of bounds")

	backedge_source := BLOCK_ID_NONE
	for e := g.blocks.first_in[header]; !edge_id_is_none(e); e = g.edges.next_in[e] {
		if g.edges.kind[e] == .Backedge {
			assert(
				block_id_is_none(backedge_source),
				"cfg.is_infinite_loop_start: at most one incoming backedge per basic block",
			)
			backedge_source = g.edges.from[e]
		}
	}

	if block_id_is_none(backedge_source) {
		return BLOCK_ID_NONE, false
	}

	// Case 1: `for (;;)` — empty header block with no outgoing Backedge (excludes empty `for` update blocks).
	if g.blocks.instr_count[header] == 0 {
		has_out_backedge := false
		has_out_flow := false
		for e := g.blocks.first_out[header]; !edge_id_is_none(e); e = g.edges.next_out[e] {
			kind := g.edges.kind[e]
			if kind == .Backedge {
				has_out_backedge = true
				break
			}
			if !edge_kind_is_error(kind) && kind != .Finalize {
				has_out_flow = true
			}
		}
		if !has_out_backedge && has_out_flow {
			return backedge_source, true
		}
	}

	// Case 2: `while (true)` / `for (; true; )` — header contains a single const-true Condition instruction.
	if is_const_true_condition_block(g, header, eval_fn, user_data) {
		return backedge_source, true
	}

	// Case 3: `do { ... } while (true)` — backedge source contains a single const-true Condition instruction.
	if is_const_true_condition_block(g, backedge_source, eval_fn, user_data) {
		return backedge_source, true
	}

	return BLOCK_ID_NONE, false
}

@(private = "file")
is_const_true_condition_block :: proc(
	g: ^Graph,
	block: Block_Id,
	eval_fn: Eval_Const_Fn,
	user_data: rawptr,
) -> bool {
	if eval_fn == nil || g.blocks.instr_count[block] != 1 {
		return false
	}
	instr_id := g.blocks.instr_head[block]
	if instruction_id_is_none(instr_id) || g.instructions.kind[instr_id] != .Condition {
		return false
	}
	val, known := eval_fn(g.instructions.node_id[instr_id], user_data)
	return known && val
}

@(private = "file")
bitset_set :: #force_inline proc "contextless" (bits: []u64, idx: u32) {
	bits[idx >> 6] |= u64(1) << (idx & 63)
}

@(private = "file")
bitset_test_and_set :: #force_inline proc "contextless" (bits: []u64, idx: u32) -> bool {
	word_idx := idx >> 6
	mask := u64(1) << (idx & 63)
	was_set := (bits[word_idx] & mask) != 0
	bits[word_idx] |= mask
	return was_set
}
