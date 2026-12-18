#+vet explicit-allocators
package semantic

import "base:intrinsics"
import "core:mem"
import "mimir:ast"
import "mimir:cfg"
import "mimir:syntax"

// Sentinel index stored in Ast_Nodes.id_to_index for unindexed Node_Ids.
AST_NODE_INDEX_NONE :: max(u32)
#assert(AST_NODE_INDEX_NONE == 0xFFFF_FFFF)

// Compact 32-byte SoA record linking a visited AST node to its parent, scope, and CFG basic block.
Ast_Node_Entry :: struct {
	node:         ast.Ast_Node,
	parent_id:    syntax.Node_Id,
	scope_id:     syntax.Scope_Id,
	cfg_block_id: cfg.Block_Id,
	flags:        syntax.Node_Flags,
	_pad:         [3]u8,
}

#assert(size_of(Ast_Node_Entry) == 32 && align_of(Ast_Node_Entry) == 8)

// Opt-in Structure-of-Arrays AST node table with O(1) lookup by parser-assigned Node_Id.
Ast_Nodes :: struct {
	entries:       #soa[dynamic]Ast_Node_Entry,
	id_to_index:   []u32,
	present_kinds: ast.Ast_Kind_Set,
	allocator:     mem.Allocator,
}

// Lightweight ancestor frame maintained on the stack during semantic traversal even when
// opt-in Ast_Nodes storage is disabled.
@(private)
Ancestor_Frame :: struct {
	node:     ast.Ast_Node,
	node_id:  syntax.Node_Id,
	scope_id: syntax.Scope_Id,
}

// Inline 64-frame ancestry stack (0 heap allocations for depth <= 64) with seamless arena spill.
@(private)
Ancestry_Stack :: struct {
	inline_frames: [dynamic; 64]Ancestor_Frame,
	spill_frames:  [dynamic]Ancestor_Frame,
	allocator:     mem.Allocator,
}

// =============================================================================
// Ast_Nodes Lifecycle, Mutation & O(1) Queries
// =============================================================================

@(require_results)
ast_nodes_init :: proc(
	n: ^Ast_Nodes,
	node_count: u32,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	n^ = {}
	n.allocator = allocator

	cap_hint := int(node_count)
	entries, entries_err := make(#soa[dynamic]Ast_Node_Entry, 0, cap_hint, allocator)
	if entries_err != nil {
		return entries_err
	}
	n.entries = entries

	if cap_hint > 0 {
		id_map, map_err := non_zero_make([]u32, cap_hint, allocator)
		if map_err != nil {
			delete_soa(n.entries)
			n^ = {}
			return map_err
		}
		mem.set(raw_data(id_map), 0xFF, cap_hint * size_of(u32))
		n.id_to_index = id_map
	}

	return nil
}

ast_nodes_destroy :: proc(n: ^Ast_Nodes) {
	if n == nil {
		return
	}
	delete_soa(n.entries)
	if len(n.id_to_index) > 0 && n.allocator.procedure != nil {
		delete(n.id_to_index, n.allocator)
	}
	n^ = {}
}

@(private)
ast_nodes_push :: #force_inline proc(
	n: ^Ast_Nodes,
	node: ast.Ast_Node,
	node_id: syntax.Node_Id,
	parent_id: syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	cfg_block_id: cfg.Block_Id,
	flags: syntax.Node_Flags,
) {
	ast_nodes_push_kind(n, node, ast.node_kind(node), node_id, parent_id, scope_id, cfg_block_id, flags)
}

@(private)
ast_nodes_push_kind :: #force_inline proc(
	n: ^Ast_Nodes,
	node: ast.Ast_Node,
	kind: ast.Ast_Kind,
	node_id: syntax.Node_Id,
	parent_id: syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	cfg_block_id: cfg.Block_Id,
	flags: syntax.Node_Flags,
) {
	idx := u32(len(n.entries))
	_, err := append_soa(
		&n.entries,
		Ast_Node_Entry{
			node         = node,
			parent_id    = parent_id,
			scope_id     = scope_id,
			cfg_block_id = cfg_block_id,
			flags        = flags,
		},
	)
	if err != nil {
		return
	}

	if !syntax.node_id_is_none(node_id) && int(node_id) < len(n.id_to_index) {
		n.id_to_index[node_id] = idx
	}
	if kind != .Invalid {
		n.present_kinds += {kind}
	}
}

@(private = "file", require_results)
_ast_nodes_index :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> (
	u32,
	bool,
) {
	if n == nil || syntax.node_id_is_none(id) || int(id) >= len(n.id_to_index) {
		return AST_NODE_INDEX_NONE, false
	}
	idx := n.id_to_index[id]
	if idx == AST_NODE_INDEX_NONE || int(idx) >= len(n.entries) {
		return AST_NODE_INDEX_NONE, false
	}
	return idx, true
}

// Return the total number of indexed AST nodes stored in n.
@(require_results)
ast_nodes_len :: #force_inline proc "contextless" (n: ^Ast_Nodes) -> u32 {
	if n == nil {
		return 0
	}
	return u32(len(n.entries))
}

// Look up an AST node in O(1) by its parser-assigned Node_Id.
@(require_results)
ast_nodes_get :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> (
	ast.Ast_Node,
	bool,
) {
	idx, ok := _ast_nodes_index(n, id)
	if !ok {
		return nil, false
	}
	return n.entries.node[idx], true
}

// Return the parent Node_Id of node id, or NODE_ID_NONE if not found.
@(require_results)
ast_nodes_parent_id :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> syntax.Node_Id {
	idx, ok := _ast_nodes_index(n, id)
	if !ok {
		return syntax.NODE_ID_NONE
	}
	return n.entries.parent_id[idx]
}

// Return the lexical Scope_Id active at node id, or SCOPE_ID_NONE if not found.
@(require_results)
ast_nodes_scope_id :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> syntax.Scope_Id {
	idx, ok := _ast_nodes_index(n, id)
	if !ok {
		return syntax.SCOPE_ID_NONE
	}
	return n.entries.scope_id[idx]
}

// Return the owning CFG Block_Id for node id, or BLOCK_ID_NONE if CFG is disabled or not found.
@(require_results)
ast_nodes_cfg_block_id :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> cfg.Block_Id {
	idx, ok := _ast_nodes_index(n, id)
	if !ok {
		return cfg.BLOCK_ID_NONE
	}
	return n.entries.cfg_block_id[idx]
}

// Return the Node_Flags associated with node id, or {} if not found.
@(require_results)
ast_nodes_flags :: #force_inline proc "contextless" (
	n: ^Ast_Nodes,
	id: syntax.Node_Id,
) -> syntax.Node_Flags {
	idx, ok := _ast_nodes_index(n, id)
	if !ok {
		return {}
	}
	return n.entries.flags[idx]
}

// =============================================================================
// Internal Ancestry_Stack Helpers
// =============================================================================

@(private)
ancestry_init :: proc(s: ^Ancestry_Stack, allocator: mem.Allocator) {
	s^ = Ancestry_Stack{
		allocator = allocator,
	}
}

@(private)
ancestry_destroy :: proc(s: ^Ancestry_Stack) {
	if s == nil {
		return
	}
	delete(s.spill_frames)
	s^ = {}
}

@(private)
ancestry_push :: #force_inline proc(s: ^Ancestry_Stack, frame: Ancestor_Frame) {
	if intrinsics.likely(len(s.spill_frames) == 0) {
		if intrinsics.likely(append(&s.inline_frames, frame) > 0) {
			return
		}
		if s.spill_frames.allocator.procedure == nil {
			s.spill_frames = make([dynamic]Ancestor_Frame, 0, 32, s.allocator)
		}
	}
	_, _ = append(&s.spill_frames, frame)
}

@(private)
ancestry_pop :: #force_inline proc(s: ^Ancestry_Stack) {
	if intrinsics.unlikely(len(s.spill_frames) > 0) {
		_ = pop(&s.spill_frames)
	} else if intrinsics.likely(len(s.inline_frames) > 0) {
		_ = pop(&s.inline_frames)
	}
}

@(private, require_results)
ancestry_len :: #force_inline proc "contextless" (s: ^Ancestry_Stack) -> int {
	return len(s.inline_frames) + len(s.spill_frames)
}

// Access ancestor frame by 0-based bottom-up stack index (0 = Program root, len-1 = current node).
@(private, require_results)
ancestry_index :: #force_inline proc "contextless" (
	s: ^Ancestry_Stack,
	idx: int,
) -> (
	Ancestor_Frame,
	bool,
) {
	if idx < 0 {
		return {}, false
	}
	inline_n := len(s.inline_frames)
	if idx < inline_n {
		return s.inline_frames[idx], true
	}
	spill_idx := idx - inline_n
	if spill_idx < len(s.spill_frames) {
		return s.spill_frames[spill_idx], true
	}
	return {}, false
}

// Access ancestor frame by distance from the top (0 = current node, 1 = parent, 2 = grandparent, ...).
@(private, require_results)
ancestry_from_top :: #force_inline proc "contextless" (
	s: ^Ancestry_Stack,
	dist: int,
) -> (
	Ancestor_Frame,
	bool,
) {
	n := ancestry_len(s)
	if dist < 0 || dist >= n {
		return {}, false
	}
	return ancestry_index(s, n - 1 - dist)
}

@(private, require_results)
ancestry_current :: #force_inline proc "contextless" (s: ^Ancestry_Stack) -> (Ancestor_Frame, bool) {
	return ancestry_from_top(s, 0)
}

@(private, require_results)
ancestry_parent :: #force_inline proc "contextless" (s: ^Ancestry_Stack) -> (Ancestor_Frame, bool) {
	return ancestry_from_top(s, 1)
}

@(private, require_results)
ancestry_current_node_id :: #force_inline proc "contextless" (s: ^Ancestry_Stack) -> syntax.Node_Id {
	if f, ok := ancestry_current(s); ok {
		return f.node_id
	}
	return syntax.NODE_ID_NONE
}

@(private, require_results)
ancestry_parent_node_id :: #force_inline proc "contextless" (s: ^Ancestry_Stack) -> syntax.Node_Id {
	if f, ok := ancestry_parent(s); ok {
		return f.node_id
	}
	return syntax.NODE_ID_NONE
}

// Find the stack index of the nearest active ancestor matching node_id (searching top-down).
@(private, require_results)
ancestry_find_index_by_node_id :: proc "contextless" (
	s: ^Ancestry_Stack,
	node_id: syntax.Node_Id,
) -> (
	int,
	bool,
) {
	if syntax.node_id_is_none(node_id) {
		return -1, false
	}
	n := ancestry_len(s)
	for i := n - 1; i >= 0; i -= 1 {
		f, _ := ancestry_index(s, i)
		if f.node_id == node_id {
			return i, true
		}
	}
	return -1, false
}
