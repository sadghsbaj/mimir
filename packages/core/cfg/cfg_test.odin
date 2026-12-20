package cfg

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:syntax"

@(test)
test_sentinels_and_predicates :: proc(t: ^testing.T) {
	testing.expect(t, block_id_is_none(BLOCK_ID_NONE))
	testing.expect(t, !block_id_is_none(Block_Id(0)))
	testing.expect(t, edge_id_is_none(EDGE_ID_NONE))
	testing.expect(t, !edge_id_is_none(Edge_Id(0)))
	testing.expect(t, instruction_id_is_none(INSTRUCTION_ID_NONE))
	testing.expect(t, !instruction_id_is_none(Instruction_Id(0)))

	testing.expect(t, edge_kind_is_error(.Error_Explicit))
	testing.expect(t, edge_kind_is_error(.Error_Implicit))
	testing.expect(t, !edge_kind_is_error(.Normal))

	testing.expect(t, edge_kind_is_conditional(.True_Branch))
	testing.expect(t, edge_kind_is_conditional(.False_Branch))
	testing.expect(t, edge_kind_is_conditional(.Case_Match))
	testing.expect(t, edge_kind_is_conditional(.Case_Default))
	testing.expect(t, edge_kind_is_conditional(.Nullish_Short_Circuit))
	testing.expect(t, edge_kind_is_conditional(.Logical_Short_Circuit))
	testing.expect(t, !edge_kind_is_conditional(.Normal))
	testing.expect(t, !edge_kind_is_conditional(.Jump))

	testing.expect(t, edge_kind_is_backedge(.Backedge))
	testing.expect(t, !edge_kind_is_backedge(.Jump))

	testing.expect(t, edge_kind_is_jump(.Jump))
	testing.expect(t, !edge_kind_is_jump(.Normal))

	testing.expect(t, edge_kind_is_pruned_for_reachability(.New_Function))
	testing.expect(t, edge_kind_is_pruned_for_reachability(.Unreachable))
	testing.expect(t, !edge_kind_is_pruned_for_reachability(.Normal))
	testing.expect(t, !edge_kind_is_pruned_for_reachability(.Error_Explicit))
}

@(test)
test_graph_lifecycle_and_intrusive_lists :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	testing.expect_value(t, block_count(&g), u32(0))
	testing.expect_value(t, edge_count(&g), u32(0))
	testing.expect_value(t, instruction_count(&g), u32(0))
	testing.expect(t, block_id_is_none(g.entry_block))

	b0 := add_block(&g, syntax.Node_Id(10))
	b1 := add_block(&g, syntax.Node_Id(20), {.Implicit_Else})
	b2 := add_block(&g, syntax.Node_Id(30))

	// Interleave instruction appends across blocks to verify per-block FIFO intrusive chaining.
	_ = add_instruction(&g, b0, .Statement, syntax.Node_Id(101))
	_ = add_instruction(&g, b1, .Condition, syntax.Node_Id(201))
	_ = add_instruction(&g, b0, .Return_Value, syntax.Node_Id(102))
	_ = add_instruction(&g, b1, .Implicit_Return)

	testing.expect_value(t, block_count(&g), u32(3))
	testing.expect_value(t, instruction_count(&g), u32(4))
	testing.expect_value(t, g.blocks.instr_count[b0], u32(2))
	testing.expect_value(t, g.blocks.instr_count[b1], u32(2))
	testing.expect_value(t, g.blocks.instr_count[b2], u32(0))

	// Check FIFO order on b0.
	i0 := first_instruction(&g, b0)
	testing.expect(t, !instruction_id_is_none(i0))
	testing.expect_value(t, g.instructions.kind[i0], Instruction_Kind.Statement)
	testing.expect_value(t, g.instructions.node_id[i0], syntax.Node_Id(101))

	i1 := next_instruction(&g, i0)
	testing.expect(t, !instruction_id_is_none(i1))
	testing.expect_value(t, g.instructions.kind[i1], Instruction_Kind.Return_Value)
	testing.expect_value(t, g.instructions.node_id[i1], syntax.Node_Id(102))
	testing.expect(t, instruction_id_is_none(next_instruction(&g, i1)))

	last_kind, last_node, has_last := block_last_instruction(&g, b0)
	testing.expect(t, has_last)
	testing.expect_value(t, last_kind, Instruction_Kind.Return_Value)
	testing.expect_value(t, last_node, syntax.Node_Id(102))

	_, _, has_last_empty := block_last_instruction(&g, b2)
	testing.expect(t, !has_last_empty)

	// Check outgoing and incoming edge iteration + degrees.
	e0 := add_edge(&g, b0, b1, .True_Branch, syntax.Node_Id(99))
	e1 := add_edge(&g, b0, b2, .False_Branch, syntax.Node_Id(99))
	_ = add_edge(&g, b1, b2, .Normal)

	testing.expect_value(t, edge_count(&g), u32(3))
	testing.expect_value(t, g.blocks.out_degree[b0], u32(2))
	testing.expect_value(t, g.blocks.in_degree[b2], u32(2))
	testing.expect_value(t, g.edges.branch_node_id[e0], syntax.Node_Id(99))
	testing.expect_value(t, g.edges.branch_node_id[e1], syntax.Node_Id(99))

	out_count: u32 = 0
	for e := first_out_edge(&g, b0); !edge_id_is_none(e); e = next_out_edge(&g, e) {
		testing.expect_value(t, g.edges.from[e], b0)
		out_count += 1
	}
	testing.expect_value(t, out_count, u32(2))

	in_count: u32 = 0
	for e := first_in_edge(&g, b2); !edge_id_is_none(e); e = next_in_edge(&g, e) {
		testing.expect_value(t, g.edges.to[e], b2)
		in_count += 1
	}
	testing.expect_value(t, in_count, u32(2))

	// Reset clears counts while preserving capacity for reuse.
	reset(&g)
	testing.expect_value(t, block_count(&g), u32(0))
	testing.expect_value(t, edge_count(&g), u32(0))
	testing.expect_value(t, instruction_count(&g), u32(0))
	testing.expect(t, block_id_is_none(g.entry_block))
}

@(test)
test_add_edge_reachability_propagation :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	// 1. Unreachable edge marks fresh target (in_degree == 0) unreachable.
	a := add_block(&g)
	b := add_block(&g)
	_ = add_edge(&g, a, b, .Unreachable)
	testing.expect(t, block_is_unreachable(&g, b))

	// 2. Unreachable source propagates unreachability to fresh target c (in_degree == 0).
	c := add_block(&g)
	_ = add_edge(&g, b, c, .Normal)
	testing.expect(t, block_is_unreachable(&g, c))

	// 3. A reachable incoming edge revives c (since c has no .Unreachable instruction).
	_ = add_edge(&g, a, c, .Normal)
	testing.expect(t, !block_is_unreachable(&g, c))

	// 4. An unreachable edge into an already-connected reachable block does NOT mark it unreachable.
	d := add_block(&g)
	_ = add_edge(&g, a, d, .Normal)
	testing.expect(t, !block_is_unreachable(&g, d))
	_ = add_edge(&g, b, d, .Unreachable)
	testing.expect(t, !block_is_unreachable(&g, d))

	// 5. Block carrying an explicit .Unreachable instruction stays unreachable on normal edges...
	u := add_block(&g)
	_ = add_instruction(&g, u, .Unreachable)
	block_mark_unreachable(&g, u)
	_ = add_edge(&g, a, u, .Normal)
	testing.expect(t, block_is_unreachable(&g, u))

	// 6. ...except .New_Function always marks its target reachable.
	fn_entry := add_block(&g)
	block_mark_unreachable(&g, fn_entry)
	_ = add_edge(&g, b, fn_entry, .New_Function)
	testing.expect(t, !block_is_unreachable(&g, fn_entry))
}

// Port of oxc_cfg/tests/builder.rs::labeled_statement_with_multiple_loops_continue_and_break
@(test)
test_labeled_statement_with_multiple_loops_continue_and_break :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)

	// labeled block start
	labeled := new_basic_block_normal(&b)
	ctx_new(&b, {.Break, .Continue}, "A", true)

	// loop context 1
	c1 := new_basic_block_normal(&b)
	ctx_new(&b, {.Break, .Continue})
	ctx_set_break_jmp(&b, c1)
	ctx_set_continue_jmp(&b, c1)
	ctx_resolve_with_upper_label(&b)

	// loop context 2 (must not panic even though upper label "A" already received continue_jmp = c1)
	c2 := new_basic_block_normal(&b)
	ctx_new(&b, {.Break, .Continue})
	ctx_set_break_jmp(&b, c2)
	ctx_set_continue_jmp(&b, c2)
	ctx_resolve_with_upper_label(&b)

	break_src := b.current_block
	append_break(&b, syntax.NODE_ID_NONE, "A", true)

	// labeled block end
	ctx_set_break_jmp(&b, labeled, "A", true)
	ctx_resolve(&b)

	testing.expect(t, has_edge(&g, break_src, labeled, .Jump))
	testing.expect_value(t, len(b.ctx_stack), 0)
}

// Port of oxc_cfg/tests/builder.rs::unlabeled_break_skips_labeled_context
@(test)
test_unlabeled_break_skips_labeled_context :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)
	ctx_new(&b, {.Break})
	ctx_new(&b, {.Break}, "B", true)

	before_break := new_basic_block_normal(&b)
	append_break(&b, syntax.NODE_ID_NONE)

	after_label := new_basic_block_normal(&b)
	ctx_set_break_jmp(&b, after_label, "B", true)
	ctx_resolve(&b)

	after_loop := new_basic_block_normal(&b)
	ctx_set_break_jmp(&b, after_loop)
	ctx_resolve(&b)

	testing.expect(t, is_reachable(&g, before_break, after_loop, context.allocator))
	testing.expect(t, !is_reachable(&g, before_break, after_label, context.allocator))
}

// Port of oxc_cfg/tests/builder.rs::stacked_loop_labels_share_continue_target
@(test)
test_stacked_loop_labels_share_continue_target :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)
	target := new_basic_block_normal(&b)

	labels := [?]string{"a", "b", "c"}
	for label in labels {
		ctx_new(&b, {.Break}, label, true)
	}
	ctx_new(&b, {.Break, .Continue})

	sources: [3]Block_Id
	for label, idx in labels {
		src := new_basic_block_normal(&b)
		append_continue(&b, syntax.NODE_ID_NONE, label, true)
		sources[idx] = src
	}

	ctx_set_continue_jmp(&b, target)
	ctx_resolve_with_upper_label(&b)

	// Verify all stacked outer labels also received continue_jmp == target.
	for i in 0 ..< len(labels) {
		testing.expect_value(t, b.ctx_stack[i].continue_jmp, target)
	}
	for _ in 0 ..< len(labels) {
		ctx_resolve(&b)
	}

	for src in sources {
		testing.expect(t, has_edge(&g, src, target, .Jump))
	}
}

@(test)
test_try_catch_finally_and_nested_function_isolation :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	outer_err := attach_error_harness(&b, .Error_Implicit)
	prog_entry := new_basic_block_normal(&b, syntax.Node_Id(0))
	testing.expect_value(t, g.entry_block, prog_entry)
	testing.expect(t, has_edge(&g, prog_entry, outer_err, .Error_Implicit))
	testing.expect(t, .Error_Harness in g.blocks.flags[outer_err])

	// Enter try { ... } catch { ... } finally { ... }
	fin := attach_finalizer(&b)
	testing.expect(t, .Finalizer in g.blocks.flags[fin])
	catch_harness := attach_error_harness(&b, .Error_Explicit)

	try_block := new_basic_block_normal(&b, syntax.Node_Id(1))
	testing.expect(t, has_edge(&g, try_block, catch_harness, .Error_Explicit))
	testing.expect(t, has_edge(&g, try_block, fin, .Finalize))

	// Enter nested function inside try: finalizer stack must be isolated by sentinel.
	push_finalization_stack(&b)
	ctx_new(&b, {.Function})
	fn_err := attach_error_harness(&b, .Error_Implicit)
	fn_entry := new_basic_block_function(&b, syntax.Node_Id(2))
	_ = add_edge(&g, try_block, fn_entry, .New_Function)

	testing.expect(t, .Function_Entry in g.blocks.flags[fn_entry])
	testing.expect(t, has_edge(&g, fn_entry, fn_err, .Error_Implicit))
	testing.expect(t, !has_edge(&g, fn_entry, catch_harness, .Error_Explicit))
	testing.expect(t, !has_edge(&g, fn_entry, fin, .Finalize))
	testing.expect(t, !is_reachable(&g, try_block, fn_entry, context.allocator))

	// Leave nested function.
	release_error_harness(&b, fn_err)
	ctx_resolve_expect(&b, {.Function})
	pop_finalization_stack(&b)

	// Subsequent block in try still sees catch_harness and fin.
	try_after_fn := new_basic_block_normal(&b, syntax.Node_Id(3))
	testing.expect(t, has_edge(&g, try_after_fn, catch_harness, .Error_Explicit))
	testing.expect(t, has_edge(&g, try_after_fn, fin, .Finalize))

	// Leave try -> catch sees outer_err and fin.
	release_error_harness(&b, catch_harness)
	catch_block := new_basic_block_normal(&b, syntax.Node_Id(4))
	testing.expect(t, has_edge(&g, catch_block, outer_err, .Error_Implicit))
	testing.expect(t, has_edge(&g, catch_block, fin, .Finalize))

	// Leave catch -> finally sees outer_err and no fin.
	release_finalizer(&b, fin)
	fin_body := new_basic_block_normal(&b, syntax.Node_Id(5))
	testing.expect(t, has_edge(&g, fin_body, outer_err, .Error_Implicit))
	testing.expect(t, !has_edge(&g, fin_body, fin, .Finalize))

	release_error_harness(&b, outer_err)
	testing.expect_value(t, len(b.error_path), 0)
	testing.expect_value(t, len(b.finalizers), 0)
}

@(test)
test_function_barrier_blocks_outer_break_and_continue :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)

	// Outer loop context.
	ctx_new(&b, {.Break, .Continue})
	loop_cond := new_basic_block_normal(&b)
	// Nested function barrier.
	ctx_new(&b, {.Function})
	fn_block := new_basic_block_function(&b)
	append_break(&b, syntax.Node_Id(1))
	append_continue(&b, syntax.Node_Id(2))
	ctx_resolve_expect(&b, {.Function})

	after_loop := new_basic_block_normal(&b)
	ctx_set_break_jmp(&b, after_loop)
	ctx_set_continue_jmp(&b, loop_cond)
	ctx_resolve(&b)

	testing.expect(t, !has_edge(&g, fn_block, after_loop, .Jump))
	testing.expect(t, !has_edge(&g, fn_block, loop_cond, .Jump))
}

@(test)
test_rich_branch_edges_and_builder_instructions :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)

	// AST node recording (first-write-wins + nesting).
	record_ast_nodes(&b)
	record_ast_node(&b, syntax.Node_Id(42))
	record_ast_node(&b, syntax.Node_Id(99))
	record_ast_nodes(&b)
	record_ast_node(&b, syntax.Node_Id(77))
	testing.expect_value(t, retrieve_recorded_ast_node(&b), syntax.Node_Id(77))
	testing.expect_value(t, retrieve_recorded_ast_node(&b), syntax.Node_Id(42))

	cond_block := new_basic_block_normal(&b, syntax.Node_Id(10))
	append_condition_to(&b, cond_block, syntax.Node_Id(11))

	then_block := new_basic_block_normal(&b, syntax.Node_Id(12))
	push_statement(&b, syntax.Node_Id(13))
	push_return(&b, true, syntax.Node_Id(14))

	implicit_else := new_basic_block_normal(&b, syntax.Node_Id(10), {.Implicit_Else})
	push_return(&b, false, syntax.Node_Id(15))
	push_implicit_return(&b)

	nullish_rhs := new_basic_block_normal(&b, syntax.Node_Id(16))
	append_iteration(&b, syntax.Node_Id(17), true)
	append_iteration(&b, syntax.Node_Id(18), false)
	throw_block := b.current_block
	append_throw(&b, syntax.Node_Id(19))

	e_true := add_edge(&g, cond_block, then_block, .True_Branch, syntax.Node_Id(11))
	e_false := add_edge(&g, cond_block, implicit_else, .False_Branch, syntax.Node_Id(11))
	e_null := add_edge(&g, implicit_else, nullish_rhs, .Nullish_Short_Circuit, syntax.Node_Id(16))

	testing.expect(t, .Implicit_Else in g.blocks.flags[implicit_else])
	testing.expect_value(t, g.edges.branch_node_id[e_true], syntax.Node_Id(11))
	testing.expect_value(t, g.edges.branch_node_id[e_false], syntax.Node_Id(11))
	testing.expect_value(t, g.edges.branch_node_id[e_null], syntax.Node_Id(16))
	testing.expect(t, block_is_unreachable(&g, b.current_block))
	testing.expect(t, block_has_unreachable_instr(&g, b.current_block))
	testing.expect(t, has_edge(&g, throw_block, b.current_block, .Unreachable))

	testing.expect(t, is_reachable(&g, cond_block, then_block, context.allocator))
	testing.expect(t, is_reachable(&g, cond_block, nullish_rhs, context.allocator))
	testing.expect(t, !is_reachable(&g, throw_block, b.current_block, context.allocator))
}

@(test)
test_is_reachable_parallel_edges_and_deep_chain :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	// Parallel edges: if ONLY pruned edges exist -> unreachable; if any non-pruned edge exists -> reachable.
	a := add_block(&g)
	b := add_block(&g)
	c := add_block(&g)

	_ = add_edge(&g, a, b, .Unreachable)
	_ = add_edge(&g, a, b, .New_Function)
	testing.expect(t, !is_reachable(&g, a, b, context.allocator))

	_ = add_edge(&g, a, c, .Unreachable)
	_ = add_edge(&g, a, c, .Normal)
	testing.expect(t, is_reachable(&g, a, c, context.allocator))
	testing.expect(t, is_reachable(&g, a, a, context.allocator))

	// Deep 5,000-block chain verifies iterative traversal (zero recursion).
	prev := add_block(&g)
	start := prev
	for _ in 0 ..< 5000 {
		next := add_block(&g)
		_ = add_edge(&g, prev, next, .Normal)
		prev = next
	}
	testing.expect(t, is_reachable(&g, start, prev, context.allocator))
	testing.expect(t, !is_reachable(&g, prev, start, context.allocator))
}

@(test)
test_is_cyclic :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	pre := add_block(&g)
	h := add_block(&g)
	body := add_block(&g)
	exit := add_block(&g)
	self_loop := add_block(&g)

	_ = add_edge(&g, pre, h, .Normal)
	_ = add_edge(&g, h, body, .Jump)
	_ = add_edge(&g, body, h, .Backedge)
	_ = add_edge(&g, h, exit, .Normal)
	_ = add_edge(&g, self_loop, self_loop, .Backedge)

	testing.expect(t, !is_cyclic(&g, pre, context.allocator))
	testing.expect(t, is_cyclic(&g, h, context.allocator))
	testing.expect(t, is_cyclic(&g, body, context.allocator))
	testing.expect(t, !is_cyclic(&g, exit, context.allocator))
	testing.expect(t, is_cyclic(&g, self_loop, context.allocator))

	// Deep 2,000-node cycle verifies zero recursion.
	c_start := add_block(&g)
	prev := c_start
	for _ in 0 ..< 2000 {
		next := add_block(&g)
		_ = add_edge(&g, prev, next, .Normal)
		prev = next
	}
	_ = add_edge(&g, prev, c_start, .Backedge)
	testing.expect(t, is_cyclic(&g, c_start, context.allocator))
}

@(test)
test_is_infinite_loop_start :: proc(t: ^testing.T) {
	NODE_TRUE :: syntax.Node_Id(100)
	NODE_FALSE :: syntax.Node_Id(101)
	NODE_UNKNOWN :: syntax.Node_Id(102)

	eval_fn :: proc(node_id: syntax.Node_Id, _: rawptr) -> (val: bool, known: bool) {
		switch node_id {
		case NODE_TRUE:
			return true, true
		case NODE_FALSE:
			return false, true
		case:
			return false, false
		}
	}

	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	// 1. `for (;;)`: empty test header + empty update with outgoing Backedge.
	for_test := add_block(&g)
	for_body := add_block(&g)
	for_update := add_block(&g)
	for_after := add_block(&g)
	_ = add_edge(&g, for_test, for_body, .Jump)
	_ = add_edge(&g, for_body, for_update, .Backedge)
	_ = add_edge(&g, for_update, for_test, .Backedge)
	_ = add_edge(&g, for_test, for_after, .Normal)

	end1, inf1 := is_infinite_loop_start(&g, for_test, eval_fn, nil)
	testing.expect(t, inf1)
	testing.expect_value(t, end1, for_update)

	// Empty update block has an outgoing Backedge, so it is NOT a loop header.
	end_upd, inf_upd := is_infinite_loop_start(&g, for_update, eval_fn, nil)
	testing.expect(t, !inf_upd)
	testing.expect(t, block_id_is_none(end_upd))

	// 2. `while (true)`
	w_cond := add_block(&g)
	w_body := add_block(&g)
	w_after := add_block(&g)
	_ = add_instruction(&g, w_cond, .Condition, NODE_TRUE)
	_ = add_edge(&g, w_cond, w_body, .True_Branch, NODE_TRUE)
	_ = add_edge(&g, w_body, w_cond, .Backedge)
	_ = add_edge(&g, w_cond, w_after, .False_Branch, NODE_TRUE)

	end2, inf2 := is_infinite_loop_start(&g, w_cond, eval_fn, nil)
	testing.expect(t, inf2)
	testing.expect_value(t, end2, w_body)

	// 3. `while (false)` and `while (unknown)` -> not infinite.
	wf_cond := add_block(&g)
	wf_body := add_block(&g)
	_ = add_instruction(&g, wf_cond, .Condition, NODE_FALSE)
	_ = add_edge(&g, wf_cond, wf_body, .Jump)
	_ = add_edge(&g, wf_body, wf_cond, .Backedge)
	_, inf_f := is_infinite_loop_start(&g, wf_cond, eval_fn, nil)
	testing.expect(t, !inf_f)

	wu_cond := add_block(&g)
	wu_body := add_block(&g)
	_ = add_instruction(&g, wu_cond, .Condition, NODE_UNKNOWN)
	_ = add_edge(&g, wu_cond, wu_body, .Jump)
	_ = add_edge(&g, wu_body, wu_cond, .Backedge)
	_, inf_u := is_infinite_loop_start(&g, wu_cond, eval_fn, nil)
	testing.expect(t, !inf_u)

	// 4. `do { s1; s2; } while (true)`
	do_body := add_block(&g)
	do_cond := add_block(&g)
	do_after := add_block(&g)
	_ = add_instruction(&g, do_body, .Statement, syntax.Node_Id(1))
	_ = add_instruction(&g, do_body, .Statement, syntax.Node_Id(2))
	_ = add_instruction(&g, do_cond, .Condition, NODE_TRUE)
	_ = add_edge(&g, do_body, do_cond, .Normal)
	_ = add_edge(&g, do_cond, do_body, .Backedge)
	_ = add_edge(&g, do_cond, do_after, .Normal)

	end4, inf4 := is_infinite_loop_start(&g, do_body, eval_fn, nil)
	testing.expect(t, inf4)
	testing.expect_value(t, end4, do_cond)

	// 5. `for-of` loop -> not infinite.
	fof_iter := add_block(&g)
	fof_body := add_block(&g)
	_ = add_instruction(&g, fof_iter, .Iteration_Of, syntax.Node_Id(5))
	_ = add_edge(&g, fof_iter, fof_body, .Jump)
	_ = add_edge(&g, fof_body, fof_iter, .Backedge)
	_, inf_fof := is_infinite_loop_start(&g, fof_iter, eval_fn, nil)
	testing.expect(t, !inf_fof)

	// 6. Non-loop block -> not infinite.
	_, inf_none := is_infinite_loop_start(&g, for_after, eval_fn, nil)
	testing.expect(t, !inf_none)

	// 7. Block with >1 incoming Backedge returns (BLOCK_ID_NONE, false) without panicking.
	multi_hdr := add_block(&g)
	multi_b1 := add_block(&g)
	multi_b2 := add_block(&g)
	_ = add_edge(&g, multi_b1, multi_hdr, .Backedge)
	_ = add_edge(&g, multi_b2, multi_hdr, .Backedge)
	multi_end, multi_inf := is_infinite_loop_start(&g, multi_hdr, eval_fn, nil)
	testing.expect(t, !multi_inf)
	testing.expect_value(t, multi_end, BLOCK_ID_NONE)
}

@(test)
test_format_dot :: proc(t: ^testing.T) {
	g: Graph
	init(&g, context.allocator)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, context.allocator)
	defer builder_destroy(&b)

	_ = attach_error_harness(&b, .Error_Implicit)
	entry := new_basic_block_normal(&b)
	push_statement(&b, syntax.Node_Id(1))
	push_return(&b, true, syntax.Node_Id(2))
	append_unreachable(&b)

	loop_body := new_basic_block_normal(&b)
	_ = add_edge(&g, entry, loop_body, .True_Branch)
	_ = add_edge(&g, loop_body, entry, .Backedge)

	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	err := format_dot(strings.to_writer(&sb), &g)
	testing.expect_value(t, err, nil)

	dot := strings.to_string(sb)
	testing.expect(t, strings.contains(dot, "digraph {\n"))
	testing.expect(t, strings.contains(dot, "bb0 ["))
	testing.expect(t, strings.contains(dot, "bb1 [ label = \"statement\\nreturn <value>\", color=\"green\" ];"))
	testing.expect(t, strings.contains(dot, "label = \"unreachable\", style=\"dotted\""))
	testing.expect(t, strings.contains(dot, "color=\"red\""))
	testing.expect(t, strings.contains(dot, "color=\"green\""))
	testing.expect(t, strings.contains(dot, "color=\"grey\""))
	testing.expect(t, strings.contains(dot, "style=\"dotted\""))
	testing.expect(t, strings.has_suffix(dot, "}\n"))
}

@(test)
test_zero_implicit_context_allocator :: proc(t: ^testing.T) {
	ar: virtual.Arena
	ar.flags = {.Single_Thread}
	init_err := virtual.arena_init_growing(&ar)
	testing.expect_value(t, init_err, nil)
	defer virtual.arena_destroy(&ar)

	alloc := virtual.arena_allocator(&ar)

	// Poison context.allocator to prove zero hidden allocations in Graph, Builder, queries, and DOT formatting.
	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = saved_alloc

	g: Graph
	init(&g, alloc)
	defer destroy(&g)

	b: Builder
	builder_init(&b, &g, alloc)
	defer builder_destroy(&b)

	err_h := attach_error_harness(&b, .Error_Implicit)
	bb0 := new_basic_block_normal(&b, syntax.Node_Id(0))
	ctx_new(&b, {.Break, .Continue})
	bb1 := new_basic_block_normal(&b, syntax.Node_Id(1))
	_ = add_edge(&g, bb0, bb1, .Jump)
	_ = add_edge(&g, bb1, bb0, .Backedge)
	append_break(&b, syntax.Node_Id(2))
	bb2 := new_basic_block_normal(&b, syntax.Node_Id(3))
	ctx_set_break_jmp(&b, bb2)
	ctx_set_continue_jmp(&b, bb0)
	ctx_resolve(&b)
	release_error_harness(&b, err_h)

	testing.expect(t, is_reachable(&g, bb0, bb2, alloc))
	testing.expect(t, is_cyclic(&g, bb0, alloc))

	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	defer strings.builder_destroy(&sb)
	dot_err := format_dot(strings.to_writer(&sb), &g)
	testing.expect_value(t, dot_err, nil)
	testing.expect(t, len(strings.to_string(sb)) > 0)
}

@(test)
test_cfg_tight_arena_oom_no_panic :: proc(t: ^testing.T) {
	tight: arena.Arena
	testing.expect_value(
		t,
		arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = 4096, commit_size = 4096}),
		nil,
	)
	defer arena.destroy(&tight)

	alloc := arena.allocator(&tight)
	g: Graph
	init(&g, alloc)

	b: Builder
	builder_init(&b, &g, alloc)

	err_h := attach_error_harness(&b, .Error_Implicit)
	saw_block_oom := false
	for i in 0 ..< 500 {
		bb := new_basic_block_normal(&b, syntax.Node_Id(i))
		if block_id_is_none(bb) {
			saw_block_oom = true
			break
		}
		push_statement(&b, syntax.Node_Id(i))
		ctx_new(&b, {.Break, .Continue})
		append_break(&b, syntax.Node_Id(i))
	}
	// Unwinding builder stacks after OOM must not panic either.
	for _ in 0 ..< 10 {
		ctx_resolve_expect(&b, {.Break, .Continue})
	}
	release_error_harness(&b, err_h)

	testing.expect(t, saw_block_oom || g.oom || b.oom, "expected tight 4 KiB Static_VM arena to hit CFG OOM cleanly")
	testing.expect(t, g.oom || b.oom, "expected OOM flag recorded on Graph or Builder")
}
