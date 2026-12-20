#+vet explicit-allocators
package cfg

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:syntax"

// Control-flow jump context capabilities matching Oxc CtxFlags.
Ctx_Flag :: enum u8 {
	Function = 0, // Barrier: break/continue cannot cross function boundaries.
	Break    = 1,
	Continue = 2,
}

Ctx_Flags :: bit_set[Ctx_Flag; u8]
#assert(size_of(Ctx_Flags) == 1)

// Active error handler target on the Builder's exception unwinding stack.
Error_Harness :: struct {
	kind:  Edge_Kind,
	block: Block_Id,
}

@(private = "file")
CTX_ENTRY_NONE :: max(u32)

// Intrusive node in Builder.ctx_entries avoiding per-context dynamic array allocations.
@(private = "file")
Ctx_Entry_Node :: struct {
	block: Block_Id,
	next:  u32,
	kind:  Ctx_Flag,
}

// Control-flow jump resolution frame for loops, switches, labeled statements, and functions.
Ctx :: struct {
	label:        string,
	break_jmp:    Block_Id,
	continue_jmp: Block_Id,
	entries_head: u32,
	entries_tail: u32,
	flags:        Ctx_Flags,
	has_label:    bool,
}

// Stateful CFG builder mirroring Oxc's ControlFlowGraphBuilder semantics.
Builder :: struct {
	graph:            ^Graph,
	current_block:    Block_Id,
	ctx_stack:        [dynamic]Ctx,
	ctx_entries:      [dynamic]Ctx_Entry_Node,
	error_path:       [dynamic]Error_Harness,
	finalizers:       [dynamic]Block_Id, // BLOCK_ID_NONE marks a function-boundary sentinel.
	ast_node_records: [dynamic]syntax.Node_Id,
	oom:              bool,
	allocator:        mem.Allocator,
}

@(private = "file", cold)
_builder_assert_fail :: #force_no_inline proc "contextless" (msg: string) -> ! {
	context = runtime.default_context()
	panic(msg)
}

@(private = "file")
_builder_assert :: #force_inline proc "contextless" (cond: bool, msg: string) {
	when !ODIN_DISABLE_ASSERT {
		if intrinsics.unlikely(!cond) {
			_builder_assert_fail(msg)
		}
	}
}

@(private = "file", cold, require_results)
_builder_grow_dyn :: #force_no_inline proc "contextless" (b: ^Builder, arr: ^[dynamic]$T) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(arr^) + 8, 8)
	if non_zero_reserve(arr, new_cap) != nil {
		b.oom = true
		return false
	}
	return true
}

@(private = "file")
_builder_push :: #force_inline proc "contextless" (b: ^Builder, arr: ^[dynamic]$T, val: T) -> bool {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	n := raw.len
	if intrinsics.unlikely(n >= raw.cap) {
		if !_builder_grow_dyn(b, arr) {
			return false
		}
	}
	#no_bounds_check (([^]T)(raw.data))[n] = val
	raw.len = n + 1
	return true
}

@(private = "file")
_builder_pop :: #force_inline proc "contextless" (arr: ^[dynamic]$T) -> T {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	n := raw.len - 1
	raw.len = n
	#no_bounds_check return (([^]T)(raw.data))[n]
}

// Initialize b to build into g using allocator for builder stacks (g remains owned by caller).
builder_init :: proc(b: ^Builder, g: ^Graph, allocator: mem.Allocator = context.allocator) {
	builder_init_with_capacity(b, g, 0, 0, 0, 0, 0, allocator)
}

// Initialize b to build into g with pre-reserved capacities for its transient builder stacks.
builder_init_with_capacity :: proc(
	b: ^Builder,
	g: ^Graph,
	ctx_cap: int,
	entry_cap: int,
	error_cap: int,
	fin_cap: int,
	record_cap: int,
	allocator: mem.Allocator = context.allocator,
) {
	assert(b != nil, "cfg.builder_init: nil builder")
	assert(g != nil, "cfg.builder_init: nil graph")
	b^ = Builder{
		graph         = g,
		current_block = BLOCK_ID_NONE,
		allocator     = allocator,
	}
	b.ctx_stack.allocator = allocator
	b.ctx_entries.allocator = allocator
	b.error_path.allocator = allocator
	b.finalizers.allocator = allocator
	b.ast_node_records.allocator = allocator
	if ctx_cap > 0 {
		_ = non_zero_reserve(&b.ctx_stack, ctx_cap)
	}
	if entry_cap > 0 {
		_ = non_zero_reserve(&b.ctx_entries, entry_cap)
	}
	if error_cap > 0 {
		_ = non_zero_reserve(&b.error_path, error_cap)
	}
	if fin_cap > 0 {
		_ = non_zero_reserve(&b.finalizers, fin_cap)
	}
	if record_cap > 0 {
		_ = non_zero_reserve(&b.ast_node_records, record_cap)
	}
}

// Release builder stack memory without destroying the target Graph.
builder_destroy :: proc(b: ^Builder) {
	if b == nil {
		return
	}
	delete(b.ctx_stack)
	delete(b.ctx_entries)
	delete(b.error_path)
	delete(b.finalizers)
	delete(b.ast_node_records)
	b^ = Builder{
		current_block = BLOCK_ID_NONE,
	}
}

// Create a normal executable basic block, switch current_block to it, and wire active error harness + finalizer edges.
@(require_results)
new_basic_block_normal :: proc "contextless" (
	b: ^Builder,
	ast_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
	flags: Block_Flags = {},
) -> Block_Id {
	_builder_assert(b != nil && b.graph != nil, "cfg.new_basic_block_normal: uninitialized builder")
	if intrinsics.unlikely(len(b.error_path) == 0) {
		if b.oom || b.graph.oom {
			b.current_block = BLOCK_ID_NONE
			return BLOCK_ID_NONE
		}
		_builder_assert(false, "cfg.new_basic_block_normal: normal basic blocks require an active error harness")
	}

	g := b.graph
	id := add_block(g, ast_node_id, flags)
	b.current_block = id
	if intrinsics.unlikely(block_id_is_none(id)) {
		b.oom = true
		return BLOCK_ID_NONE
	}
	if intrinsics.unlikely(block_id_is_none(g.entry_block)) {
		g.entry_block = id
	}

	#no_bounds_check {
		harness := b.error_path[len(b.error_path) - 1]
		_ = add_edge(g, id, harness.block, harness.kind)

		fin_len := len(b.finalizers)
		if fin_len > 0 {
			fin := b.finalizers[fin_len - 1]
			if !block_id_is_none(fin) {
				_ = add_edge(g, id, fin, .Finalize)
			}
		}
	}

	return id
}

// Create a function entry basic block with the Function_Entry flag set.
@(require_results)
new_basic_block_function :: #force_inline proc "contextless" (
	b: ^Builder,
	ast_node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> Block_Id {
	return new_basic_block_normal(b, ast_node_id, {.Function_Entry})
}

// Create an error harness block and push it onto the exception unwinding stack.
@(require_results)
attach_error_harness :: proc "contextless" (b: ^Builder, kind: Edge_Kind) -> Block_Id {
	_builder_assert(b != nil && b.graph != nil, "cfg.attach_error_harness: uninitialized builder")
	_builder_assert(edge_kind_is_error(kind), "cfg.attach_error_harness: kind must be Error_Explicit or Error_Implicit")

	id := add_block(b.graph, syntax.NODE_ID_NONE, {.Error_Harness})
	if intrinsics.unlikely(block_id_is_none(id)) {
		b.oom = true
		return BLOCK_ID_NONE
	}
	if !_builder_push(b, &b.error_path, Error_Harness{kind = kind, block = id}) {
		return BLOCK_ID_NONE
	}
	return id
}

// Pop the top error harness from the stack and verify it matches expect.
release_error_harness :: proc "contextless" (b: ^Builder, expect: Block_Id) {
	_builder_assert(b != nil, "cfg.release_error_harness: nil builder")
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		if len(b.error_path) > 0 && b.error_path[len(b.error_path) - 1].block == expect {
			_ = _builder_pop(&b.error_path)
		}
		return
	}
	_builder_assert(len(b.error_path) > 0, "cfg.release_error_harness: error harness stack is empty")
	harness := _builder_pop(&b.error_path)
	_builder_assert(harness.block == expect, "cfg.release_error_harness: mismatched harness block")
}

// Create a finalizer block and push it onto the finalizer stack.
@(require_results)
attach_finalizer :: proc "contextless" (b: ^Builder) -> Block_Id {
	_builder_assert(b != nil && b.graph != nil, "cfg.attach_finalizer: uninitialized builder")

	id := add_block(b.graph, syntax.NODE_ID_NONE, {.Finalizer})
	if intrinsics.unlikely(block_id_is_none(id)) {
		b.oom = true
		return BLOCK_ID_NONE
	}
	if !_builder_push(b, &b.finalizers, id) {
		return BLOCK_ID_NONE
	}
	return id
}

// Pop the top finalizer from the stack (no-op if empty) and verify it matches expect.
release_finalizer :: proc "contextless" (b: ^Builder, expect: Block_Id) {
	_builder_assert(b != nil, "cfg.release_finalizer: nil builder")
	if len(b.finalizers) == 0 {
		return
	}
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		if b.finalizers[len(b.finalizers) - 1] == expect {
			_ = _builder_pop(&b.finalizers)
		}
		return
	}
	fin := _builder_pop(&b.finalizers)
	_builder_assert(fin == expect, "cfg.release_finalizer: mismatched finalizer block")
}

// Push a BLOCK_ID_NONE sentinel isolating nested function finalizers from enclosing try/finally blocks.
push_finalization_stack :: proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil, "cfg.push_finalization_stack: nil builder")
	_ = _builder_push(b, &b.finalizers, BLOCK_ID_NONE)
}

// Pop the function-boundary sentinel pushed by push_finalization_stack.
pop_finalization_stack :: proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil, "cfg.pop_finalization_stack: nil builder")
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		if len(b.finalizers) > 0 && block_id_is_none(b.finalizers[len(b.finalizers) - 1]) {
			_ = _builder_pop(&b.finalizers)
		}
		return
	}
	_builder_assert(len(b.finalizers) > 0, "cfg.pop_finalization_stack: finalizer stack is empty")
	fin := _builder_pop(&b.finalizers)
	_builder_assert(block_id_is_none(fin), "cfg.pop_finalization_stack: expected function-boundary sentinel")
}

// Begin recording the first entered AST node ID for a condition or sub-expression.
record_ast_nodes :: #force_inline proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil, "cfg.record_ast_nodes: nil builder")
	_ = _builder_push(b, &b.ast_node_records, syntax.NODE_ID_NONE)
}

// Record node_id into the active recording slot if it has not yet been populated.
record_ast_node :: #force_inline proc "contextless" (b: ^Builder, node_id: syntax.Node_Id) {
	_builder_assert(b != nil, "cfg.record_ast_node: nil builder")
	n := len(b.ast_node_records)
	if intrinsics.unlikely(n > 0) {
		#no_bounds_check if syntax.node_id_is_none(b.ast_node_records[n - 1]) {
			b.ast_node_records[n - 1] = node_id
		}
	}
}

// Pop and return the recorded AST node ID from the active recording slot.
@(require_results)
retrieve_recorded_ast_node :: #force_inline proc "contextless" (b: ^Builder) -> syntax.Node_Id {
	_builder_assert(b != nil, "cfg.retrieve_recorded_ast_node: nil builder")
	if intrinsics.unlikely(len(b.ast_node_records) == 0) {
		if b.oom || (b.graph != nil && b.graph.oom) {
			return syntax.NODE_ID_NONE
		}
		_builder_assert(false, "cfg.retrieve_recorded_ast_node: no active recording slot")
	}
	return _builder_pop(&b.ast_node_records)
}

// Append a Statement instruction to current_block.
push_statement :: #force_inline proc "contextless" (b: ^Builder, node_id: syntax.Node_Id) {
	_builder_assert(b != nil && b.graph != nil, "cfg.push_statement: uninitialized builder")
	_ = add_instruction(b.graph, b.current_block, .Statement, node_id)
}

// Append a Return_Value or Return_Implicit_Undefined instruction to current_block.
push_return :: #force_inline proc "contextless" (b: ^Builder, has_value: bool, node_id: syntax.Node_Id = syntax.NODE_ID_NONE) {
	_builder_assert(b != nil && b.graph != nil, "cfg.push_return: uninitialized builder")
	kind: Instruction_Kind = .Return_Value if has_value else .Return_Implicit_Undefined
	_ = add_instruction(b.graph, b.current_block, kind, node_id)
}

// Append an Implicit_Return instruction to current_block.
push_implicit_return :: #force_inline proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil && b.graph != nil, "cfg.push_implicit_return: uninitialized builder")
	_ = add_instruction(b.graph, b.current_block, .Implicit_Return, syntax.NODE_ID_NONE)
}

// Append a Condition instruction to the specified block.
append_condition_to :: #force_inline proc "contextless" (
	b: ^Builder,
	block: Block_Id,
	node_id: syntax.Node_Id = syntax.NODE_ID_NONE,
) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_condition_to: uninitialized builder")
	_ = add_instruction(b.graph, block, .Condition, node_id)
}

// Append an Iteration_Of (is_of == true) or Iteration_In (is_of == false) instruction to current_block.
append_iteration :: #force_inline proc "contextless" (b: ^Builder, node_id: syntax.Node_Id, is_of: bool) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_iteration: uninitialized builder")
	kind: Instruction_Kind = .Iteration_Of if is_of else .Iteration_In
	_ = add_instruction(b.graph, b.current_block, kind, node_id)
}

// Append a Throw instruction to current_block and transition to a fresh unreachable block.
append_throw :: proc "contextless" (b: ^Builder, node_id: syntax.Node_Id) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_throw: uninitialized builder")
	_ = add_instruction(b.graph, b.current_block, .Throw, node_id)
	append_unreachable(b)
}

// Append a Break (or Break_Labeled) instruction, transition to an unreachable block, and register the break jump.
append_break :: proc "contextless" (
	b: ^Builder,
	node_id: syntax.Node_Id,
	label: string = "",
	has_label: bool = false,
) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_break: uninitialized builder")
	kind: Instruction_Kind = .Break_Labeled if has_label else .Break
	bb := b.current_block
	_ = add_instruction(b.graph, bb, kind, node_id)
	append_unreachable(b)

	if idx, ok := find_ctx(b, .Break, label, has_label); ok {
		ctx_push_entry(b, idx, .Break, bb)
	}
}

// Append a Continue (or Continue_Labeled) instruction, transition to an unreachable block, and register the continue jump.
append_continue :: proc "contextless" (
	b: ^Builder,
	node_id: syntax.Node_Id,
	label: string = "",
	has_label: bool = false,
) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_continue: uninitialized builder")
	kind: Instruction_Kind = .Continue_Labeled if has_label else .Continue
	bb := b.current_block
	_ = add_instruction(b.graph, bb, kind, node_id)
	append_unreachable(b)

	if has_label {
		append_labeled_continue(b, label, bb)
	} else if idx, ok := find_ctx(b, .Continue, "", false); ok {
		ctx_push_entry(b, idx, .Continue, bb)
	}
}

// Create a fresh normal block marked unreachable with an Unreachable instruction and edge from current_block.
append_unreachable :: proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil && b.graph != nil, "cfg.append_unreachable: uninitialized builder")
	prev := b.current_block
	next := new_basic_block_normal(b)
	if intrinsics.unlikely(block_id_is_none(next)) {
		return
	}
	_ = add_instruction(b.graph, next, .Unreachable, syntax.NODE_ID_NONE)
	block_mark_unreachable(b.graph, next)
	_ = add_edge(b.graph, prev, next, .Unreachable)
}

// Push a new jump-resolution context frame onto b.ctx_stack.
ctx_new :: proc "contextless" (
	b: ^Builder,
	flags: Ctx_Flags,
	label: string = "",
	has_label: bool = false,
) {
	_builder_assert(b != nil, "cfg.ctx_new: nil builder")
	_ = _builder_push(
		b,
		&b.ctx_stack,
		Ctx{
			label        = label,
			break_jmp    = BLOCK_ID_NONE,
			continue_jmp = BLOCK_ID_NONE,
			entries_head = CTX_ENTRY_NONE,
			entries_tail = CTX_ENTRY_NONE,
			flags        = flags,
			has_label    = has_label,
		},
	)
}

// Record the break jump target on the matching breakable context frame.
ctx_set_break_jmp :: proc "contextless" (
	b: ^Builder,
	target: Block_Id,
	label: string = "",
	has_label: bool = false,
) {
	_builder_assert(b != nil, "cfg.ctx_set_break_jmp: nil builder")
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		return
	}
	if idx, ok := find_ctx(b, .Break, label, has_label); ok {
		#no_bounds_check {
			_builder_assert(block_id_is_none(b.ctx_stack[idx].break_jmp), "cfg.ctx_set_break_jmp: break target already set")
			b.ctx_stack[idx].break_jmp = target
		}
	}
}

// Record the continue jump target on the matching continuable context frame.
ctx_set_continue_jmp :: proc "contextless" (
	b: ^Builder,
	target: Block_Id,
	label: string = "",
	has_label: bool = false,
) {
	_builder_assert(b != nil, "cfg.ctx_set_continue_jmp: nil builder")
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		return
	}
	if idx, ok := find_ctx(b, .Continue, label, has_label); ok {
		#no_bounds_check {
			_builder_assert(block_id_is_none(b.ctx_stack[idx].continue_jmp), "cfg.ctx_set_continue_jmp: continue target already set")
			b.ctx_stack[idx].continue_jmp = target
		}
	}
}

// Pop the top context frame (if any) and emit Jump edges for its recorded break/continue entries.
ctx_resolve :: proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil, "cfg.ctx_resolve: nil builder")
	if len(b.ctx_stack) == 0 {
		return
	}
	ctx := _builder_pop(&b.ctx_stack)
	resolve_ctx(b, ctx)
}

// Pop the top context frame, assert its flags are a subset of expect, and emit its Jump edges.
ctx_resolve_expect :: proc "contextless" (b: ^Builder, expect: Ctx_Flags) {
	_builder_assert(b != nil, "cfg.ctx_resolve_expect: nil builder")
	if intrinsics.unlikely(b.oom || (b.graph != nil && b.graph.oom)) {
		if len(b.ctx_stack) > 0 {
			ctx := _builder_pop(&b.ctx_stack)
			resolve_ctx(b, ctx)
		}
		return
	}
	_builder_assert(len(b.ctx_stack) > 0, "cfg.ctx_resolve_expect: empty ctx stack")
	ctx := _builder_pop(&b.ctx_stack)
	_builder_assert((ctx.flags - expect) == {}, "cfg.ctx_resolve_expect: unexpected ctx flags")
	resolve_ctx(b, ctx)
}

// Pop and resolve the top context frame, propagating its continue_jmp to stacked outer labeled contexts.
ctx_resolve_with_upper_label :: proc "contextless" (b: ^Builder) {
	_builder_assert(b != nil, "cfg.ctx_resolve_with_upper_label: nil builder")
	if len(b.ctx_stack) == 0 {
		return
	}
	ctx := _builder_pop(&b.ctx_stack)
	continue_jmp := ctx.continue_jmp
	resolve_ctx(b, ctx)

	if !block_id_is_none(continue_jmp) {
		for i := len(b.ctx_stack) - 1; i >= 0; i -= 1 {
			#no_bounds_check upper := &b.ctx_stack[i]
			if !upper.has_label || !block_id_is_none(upper.continue_jmp) {
				break
			}
			upper.continue_jmp = continue_jmp
		}
	}
}

@(private = "file")
ctx_push_entry :: proc "contextless" (b: ^Builder, ctx_idx: int, kind: Ctx_Flag, block: Block_Id) {
	node_idx := u32(len(b.ctx_entries))
	if !_builder_push(
		b,
		&b.ctx_entries,
		Ctx_Entry_Node{
			block = block,
			next  = CTX_ENTRY_NONE,
			kind  = kind,
		},
	) {
		return
	}

	#no_bounds_check {
		ctx := &b.ctx_stack[ctx_idx]
		if ctx.entries_tail == CTX_ENTRY_NONE {
			ctx.entries_head = node_idx
			ctx.entries_tail = node_idx
		} else {
			b.ctx_entries[ctx.entries_tail].next = node_idx
			ctx.entries_tail = node_idx
		}
	}
}

@(private = "file")
resolve_ctx :: proc "contextless" (b: ^Builder, ctx: Ctx) {
	if ctx.entries_head != CTX_ENTRY_NONE {
		has_break := !block_id_is_none(ctx.break_jmp)
		has_continue := !block_id_is_none(ctx.continue_jmp)
		if has_break || has_continue {
			#no_bounds_check for idx := ctx.entries_head; idx != CTX_ENTRY_NONE; idx = b.ctx_entries[idx].next {
				entry := b.ctx_entries[idx]
				if entry.kind == .Break && has_break {
					_ = add_edge(b.graph, entry.block, ctx.break_jmp, .Jump)
				} else if entry.kind == .Continue && has_continue {
					_ = add_edge(b.graph, entry.block, ctx.continue_jmp, .Jump)
				}
			}
		}
	}

	if len(b.ctx_stack) == 0 {
		((^runtime.Raw_Dynamic_Array)(&b.ctx_entries)).len = 0
	}
}

@(private = "file")
find_ctx :: proc "contextless" (
	b: ^Builder,
	flag: Ctx_Flag,
	label: string,
	has_label: bool,
) -> (
	idx: int,
	ok: bool,
) {
	#no_bounds_check for i := len(b.ctx_stack) - 1; i >= 0; i -= 1 {
		ctx := &b.ctx_stack[i]
		if .Function in ctx.flags {
			break
		}
		if flag not_in ctx.flags {
			continue
		}
		if has_label {
			if ctx.has_label && ctx.label == label {
				return i, true
			}
		} else {
			if !ctx.has_label {
				return i, true
			}
		}
	}
	return -1, false
}

@(private = "file")
append_labeled_continue :: proc "contextless" (b: ^Builder, label: string, source: Block_Id) {
	label_index := -1
	#no_bounds_check for i := len(b.ctx_stack) - 1; i >= 0; i -= 1 {
		ctx := &b.ctx_stack[i]
		if .Function in ctx.flags {
			break
		}
		if ctx.has_label && ctx.label == label {
			label_index = i
			break
		}
	}
	if label_index < 0 {
		return
	}

	// Match Oxc: attach to the first unlabeled context immediately following the label stack if it allows continue.
	#no_bounds_check for i := label_index + 1; i < len(b.ctx_stack); i += 1 {
		ctx := &b.ctx_stack[i]
		if !ctx.has_label {
			if .Continue in ctx.flags {
				ctx_push_entry(b, i, .Continue, source)
			}
			return
		}
	}
}
