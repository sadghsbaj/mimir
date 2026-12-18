#+vet explicit-allocators
package cfg

import "mimir:syntax"

// Dense 0-based CFG basic block identifier; max(u32) is BLOCK_ID_NONE.
Block_Id :: distinct u32
#assert(size_of(Block_Id) == 4 && align_of(Block_Id) == 4)

BLOCK_ID_NONE :: Block_Id(max(u32))

// Dense 0-based CFG directed edge identifier; max(u32) is EDGE_ID_NONE.
Edge_Id :: distinct u32
#assert(size_of(Edge_Id) == 4 && align_of(Edge_Id) == 4)

EDGE_ID_NONE :: Edge_Id(max(u32))

// Dense 0-based CFG instruction identifier; max(u32) is INSTRUCTION_ID_NONE.
Instruction_Id :: distinct u32
#assert(size_of(Instruction_Id) == 4 && align_of(Instruction_Id) == 4)

INSTRUCTION_ID_NONE :: Instruction_Id(max(u32))

// Return true iff id is BLOCK_ID_NONE.
@(require_results)
block_id_is_none :: #force_inline proc "contextless" (id: Block_Id) -> bool {
	return id == BLOCK_ID_NONE
}

// Return true iff id is EDGE_ID_NONE.
@(require_results)
edge_id_is_none :: #force_inline proc "contextless" (id: Edge_Id) -> bool {
	return id == EDGE_ID_NONE
}

// Return true iff id is INSTRUCTION_ID_NONE.
@(require_results)
instruction_id_is_none :: #force_inline proc "contextless" (id: Instruction_Id) -> bool {
	return id == INSTRUCTION_ID_NONE
}

// Per-block semantic and reachability flags.
Block_Flag :: enum u8 {
	Unreachable    = 0,
	Implicit_Else  = 1,
	Error_Harness  = 2,
	Finalizer      = 3,
	Function_Entry = 4,
}

Block_Flags :: bit_set[Block_Flag; u8]
#assert(size_of(Block_Flags) == 1 && align_of(Block_Flags) == 1)

// Control-flow transition kind between basic blocks.
Edge_Kind :: enum u8 {
	Normal                = 0,
	Jump                  = 1,
	Backedge              = 2,
	Error_Explicit        = 3,
	Error_Implicit        = 4,
	Finalize              = 5,
	New_Function          = 6,
	Unreachable           = 7,
	Join                  = 8,
	True_Branch           = 9,
	False_Branch          = 10,
	Case_Match            = 11,
	Case_Default          = 12,
	Nullish_Short_Circuit = 13,
	Logical_Short_Circuit = 14,
}
#assert(size_of(Edge_Kind) == 1)

// Return true iff kind represents an explicit or implicit exception edge.
@(require_results)
edge_kind_is_error :: #force_inline proc "contextless" (kind: Edge_Kind) -> bool {
	return kind == .Error_Explicit || kind == .Error_Implicit
}

// Return true iff kind represents a conditional, switch-case, or short-circuit branch.
@(require_results)
edge_kind_is_conditional :: #force_inline proc "contextless" (kind: Edge_Kind) -> bool {
	#partial switch kind {
	case .True_Branch, .False_Branch, .Case_Match, .Case_Default, .Nullish_Short_Circuit, .Logical_Short_Circuit:
		return true
	case:
		return false
	}
}

// Return true iff kind is a loop backedge.
@(require_results)
edge_kind_is_backedge :: #force_inline proc "contextless" (kind: Edge_Kind) -> bool {
	return kind == .Backedge
}

// Return true iff kind is an unconditional jump edge (break, continue, loop entry).
@(require_results)
edge_kind_is_jump :: #force_inline proc "contextless" (kind: Edge_Kind) -> bool {
	return kind == .Jump
}

// Return true iff kind is pruned when testing intra-procedural reachability.
@(require_results)
edge_kind_is_pruned_for_reachability :: #force_inline proc "contextless" (kind: Edge_Kind) -> bool {
	return kind == .New_Function || kind == .Unreachable
}

// Return a canonical short label for kind (used by Graphviz DOT and diagnostics).
@(require_results)
edge_kind_name :: proc "contextless" (kind: Edge_Kind) -> string {
	switch kind {
	case .Normal:
		return "Normal"
	case .Jump:
		return "Jump"
	case .Backedge:
		return "Backedge"
	case .Error_Explicit:
		return "Error(Explicit)"
	case .Error_Implicit:
		return "Error(Implicit)"
	case .Finalize:
		return "Finalize"
	case .New_Function:
		return "NewFunction"
	case .Unreachable:
		return "Unreachable"
	case .Join:
		return "Join"
	case .True_Branch:
		return "TrueBranch"
	case .False_Branch:
		return "FalseBranch"
	case .Case_Match:
		return "CaseMatch"
	case .Case_Default:
		return "CaseDefault"
	case .Nullish_Short_Circuit:
		return "NullishShortCircuit"
	case .Logical_Short_Circuit:
		return "LogicalShortCircuit"
	}
	return "Unknown"
}

// Linear CFG instruction kind stored inside a Basic_Block.
Instruction_Kind :: enum u8 {
	Statement                 = 0,
	Unreachable               = 1,
	Implicit_Return           = 2,
	Return_Value              = 3,
	Return_Implicit_Undefined = 4,
	Break                     = 5,
	Break_Labeled             = 6,
	Continue                  = 7,
	Continue_Labeled          = 8,
	Throw                     = 9,
	Condition                 = 10,
	Iteration_Of              = 11,
	Iteration_In              = 12,
}
#assert(size_of(Instruction_Kind) == 1)

// Return a canonical short label for kind (used by Graphviz DOT).
@(require_results)
instruction_kind_name :: proc "contextless" (kind: Instruction_Kind) -> string {
	switch kind {
	case .Statement:
		return "statement"
	case .Unreachable:
		return "unreachable"
	case .Implicit_Return:
		return "return"
	case .Return_Value:
		return "return <value>"
	case .Return_Implicit_Undefined:
		return "return <implicit undefined>"
	case .Break:
		return "break"
	case .Break_Labeled:
		return "break <label>"
	case .Continue:
		return "continue"
	case .Continue_Labeled:
		return "continue <label>"
	case .Throw:
		return "throw"
	case .Condition:
		return "condition"
	case .Iteration_Of:
		return "iteration <of>"
	case .Iteration_In:
		return "iteration <in>"
	}
	return "unknown"
}

// SoA-friendly CFG basic block node with intrusive edge and instruction lists (0 per-block heap vectors).
Basic_Block :: struct {
	ast_node_id: syntax.Node_Id,
	first_out:   Edge_Id,
	first_in:    Edge_Id,
	instr_head:  Instruction_Id,
	instr_tail:  Instruction_Id,
	in_degree:   u32,
	out_degree:  u32,
	instr_count: u32,
	flags:       Block_Flags,
}

// SoA-friendly directed CFG edge with intrusive outgoing/incoming adjacency links.
Edge :: struct {
	from:           Block_Id,
	to:             Block_Id,
	next_out:       Edge_Id,
	next_in:        Edge_Id,
	branch_node_id: syntax.Node_Id,
	kind:           Edge_Kind,
}

// SoA-friendly CFG instruction linked intrusively within its owning Basic_Block in FIFO order.
Instruction :: struct {
	node_id:       syntax.Node_Id,
	next_in_block: Instruction_Id,
	kind:          Instruction_Kind,
}
