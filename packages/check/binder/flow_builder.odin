#+vet explicit-allocators
package binder

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:syntax"

// Intrusive linked-list node used temporarily during CFG construction before flattening into CSR flow_edges.
@(private = "package")
Flow_Edge_Link :: struct {
	flow: Flow_Id,
	next: u32, // 0 = end, otherwise 1-based index into Flow_Builder.edge_links
}

// Active labeled statement tracking for labeled `break` / `continue` target wiring.
@(private = "package")
Active_Label :: struct {
	name:            string,
	break_target:    Flow_Id,
	continue_target: Flow_Id,
	referenced:      bool,
}

// Single-pass TypeScript Control Flow Graph builder producing flat 16-byte Flow_Nodes + CSR flow_edges.
Flow_Builder :: struct {
	nodes:                   [dynamic]Flow_Node,
	edge_links:              [dynamic]Flow_Edge_Link,
	reduce_labels:           [dynamic]Flow_Reduce_Data,
	active_labels:           [dynamic]Active_Label,
	unreachable_flow:        Flow_Id,
	current_flow:            Flow_Id,
	break_target:            Flow_Id,
	continue_target:         Flow_Id,
	return_target:           Flow_Id,
	exception_target:        Flow_Id,
	pre_switch_case_flow:    Flow_Id,
	true_target:             Flow_Id,
	false_target:            Flow_Id,
	in_assignment_statement: bool,
	has_flow_effects:        bool,
	oom:                     bool,
	scratch_alloc:           mem.Allocator,
}

@(require_results)
flow_builder_init :: proc(
	fb: ^Flow_Builder,
	scratch_alloc: mem.Allocator,
	initial_nodes: int = 64,
) -> mem.Allocator_Error {
	fb^ = {}
	fb.scratch_alloc = scratch_alloc

	nodes, n_err := make([dynamic]Flow_Node, 2, max(initial_nodes, 8), scratch_alloc)
	if n_err != nil {
		return n_err
	}
	// Index 0 = FLOW_ID_NONE sentinel; Index 1 = shared Unreachable node.
	nodes[0] = Flow_Node{node = syntax.NODE_ID_NONE}
	nodes[1] = Flow_Node{
		flags = {.Unreachable},
		node  = syntax.NODE_ID_NONE,
	}

	links, l_err := make([dynamic]Flow_Edge_Link, 1, max(initial_nodes / 2, 8), scratch_alloc)
	if l_err != nil {
		delete(nodes)
		return l_err
	}
	// Index 0 = empty list sentinel.
	links[0] = {}

	reduces, r_err := make([dynamic]Flow_Reduce_Data, 0, 4, scratch_alloc)
	if r_err != nil {
		delete(nodes)
		delete(links)
		return r_err
	}

	labels, lb_err := make([dynamic]Active_Label, 0, 4, scratch_alloc)
	if lb_err != nil {
		delete(nodes)
		delete(links)
		delete(reduces)
		return lb_err
	}

	fb.nodes = nodes
	fb.edge_links = links
	fb.reduce_labels = reduces
	fb.active_labels = labels
	fb.unreachable_flow = Flow_Id(1)
	fb.current_flow = fb.unreachable_flow
	return nil
}

flow_builder_destroy :: proc(fb: ^Flow_Builder) {
	if fb == nil {
		return
	}
	if fb.scratch_alloc.procedure != nil {
		delete(fb.nodes)
		delete(fb.edge_links)
		delete(fb.reduce_labels)
		delete(fb.active_labels)
	}
	fb^ = {}
}

// Reset fb for reuse on a subsequent file while retaining all scratch heap capacities.
flow_builder_reset :: proc "contextless" (fb: ^Flow_Builder) {
	if fb == nil {
		return
	}
	if cap(fb.nodes) >= 2 {
		(^runtime.Raw_Dynamic_Array)(&fb.nodes).len = 2
		fb.nodes[0] = Flow_Node{node = syntax.NODE_ID_NONE}
		fb.nodes[1] = Flow_Node{
			flags = {.Unreachable},
			node  = syntax.NODE_ID_NONE,
		}
	} else {
		(^runtime.Raw_Dynamic_Array)(&fb.nodes).len = 0
	}
	if cap(fb.edge_links) >= 1 {
		(^runtime.Raw_Dynamic_Array)(&fb.edge_links).len = 1
		fb.edge_links[0] = {}
	} else {
		(^runtime.Raw_Dynamic_Array)(&fb.edge_links).len = 0
	}
	(^runtime.Raw_Dynamic_Array)(&fb.reduce_labels).len = 0
	(^runtime.Raw_Dynamic_Array)(&fb.active_labels).len = 0

	fb.unreachable_flow = Flow_Id(1)
	fb.current_flow = fb.unreachable_flow
	fb.break_target = FLOW_ID_NONE
	fb.continue_target = FLOW_ID_NONE
	fb.return_target = FLOW_ID_NONE
	fb.exception_target = FLOW_ID_NONE
	fb.pre_switch_case_flow = FLOW_ID_NONE
	fb.true_target = FLOW_ID_NONE
	fb.false_target = FLOW_ID_NONE
	fb.in_assignment_statement = false
	fb.has_flow_effects = false
	fb.oom = false
}

@(private = "file", require_results)
_flow_builder_count_edges :: proc "contextless" (fb: ^Flow_Builder) -> u32 {
	total_edges: u32 = 0
	for i in 1 ..< len(fb.nodes) {
		if (fb.nodes[i].flags & FLOW_FLAGS_LABEL) != {} {
			total_edges += fb.nodes[i].edge_count
		}
	}
	for rd in fb.reduce_labels {
		total_edges += rd.edge_count
	}
	return total_edges
}

@(private = "file")
_flow_builder_fill_csr :: proc "contextless" (
	fb: ^Flow_Builder,
	out_nodes: []Flow_Node,
	out_edges: []Flow_Id,
	out_reduces: []Flow_Reduce_Data,
) {
	copy(out_nodes, fb.nodes[:])
	if len(out_reduces) > 0 {
		copy(out_reduces, fb.reduce_labels[:])
	}

	cursor: u32 = 0
	for i in 1 ..< len(out_nodes) {
		if (out_nodes[i].flags & FLOW_FLAGS_LABEL) == {} {
			continue
		}
		head := out_nodes[i].antecedent_or_edge_start
		out_nodes[i].antecedent_or_edge_start = cursor
		written: u32 = 0
		for cur := head; cur != 0; cur = fb.edge_links[cur].next {
			out_edges[cursor + written] = fb.edge_links[cur].flow
			written += 1
		}
		out_nodes[i].edge_count = written
		cursor += written
	}

	for &rd in out_reduces {
		head := rd.edge_start
		rd.edge_start = cursor
		written: u32 = 0
		for cur := head; cur != 0; cur = fb.edge_links[cur].next {
			out_edges[cursor + written] = fb.edge_links[cur].flow
			written += 1
		}
		rd.edge_count = written
		cursor += written
	}
}

// Finalize all Branch_Label / Loop_Label / Reduce_Label antecedent lists into immutable contiguous CSR slices.
@(require_results)
flow_builder_finish :: proc(
	fb: ^Flow_Builder,
	out_alloc: mem.Allocator,
) -> (
	flow_nodes: []Flow_Node,
	flow_edges: []Flow_Id,
	reduce_labels: []Flow_Reduce_Data,
	err: mem.Allocator_Error,
) {
	if fb.oom {
		return nil, nil, nil, .Out_Of_Memory
	}

	total_edges := _flow_builder_count_edges(fb)

	out_nodes, n_err := make([]Flow_Node, len(fb.nodes), out_alloc)
	if n_err != nil {
		return nil, nil, nil, n_err
	}

	out_edges: []Flow_Id
	if total_edges > 0 {
		e_err: mem.Allocator_Error
		out_edges, e_err = make([]Flow_Id, int(total_edges), out_alloc)
		if e_err != nil {
			delete(out_nodes, out_alloc)
			return nil, nil, nil, e_err
		}
	}

	out_reduces: []Flow_Reduce_Data
	if len(fb.reduce_labels) > 0 {
		r_err: mem.Allocator_Error
		out_reduces, r_err = make([]Flow_Reduce_Data, len(fb.reduce_labels), out_alloc)
		if r_err != nil {
			delete(out_nodes, out_alloc)
			if out_edges != nil {
				delete(out_edges, out_alloc)
			}
			return nil, nil, nil, r_err
		}
	}

	_flow_builder_fill_csr(fb, out_nodes, out_edges, out_reduces)
	return out_nodes, out_edges, out_reduces, nil
}

// Arena-direct finalization bypassing generic mem.Allocator dispatch.
@(private = "package", require_results)
_flow_builder_finish_arena :: proc(
	fb: ^Flow_Builder,
	out_arena: ^arena.Arena,
) -> (
	flow_nodes: []Flow_Node,
	flow_edges: []Flow_Id,
	reduce_labels: []Flow_Reduce_Data,
	err: mem.Allocator_Error,
) {
	if fb.oom {
		return nil, nil, nil, .Out_Of_Memory
	}

	total_edges := _flow_builder_count_edges(fb)

	out_nodes, n_err := arena.alloc_slice(out_arena, Flow_Node, len(fb.nodes))
	if n_err != nil {
		return nil, nil, nil, n_err
	}

	out_edges: []Flow_Id
	if total_edges > 0 {
		e_err: mem.Allocator_Error
		out_edges, e_err = arena.alloc_slice(out_arena, Flow_Id, int(total_edges))
		if e_err != nil {
			return nil, nil, nil, e_err
		}
	}

	out_reduces: []Flow_Reduce_Data
	if len(fb.reduce_labels) > 0 {
		r_err: mem.Allocator_Error
		out_reduces, r_err = arena.alloc_slice(out_arena, Flow_Reduce_Data, len(fb.reduce_labels))
		if r_err != nil {
			return nil, nil, nil, r_err
		}
	}

	_flow_builder_fill_csr(fb, out_nodes, out_edges, out_reduces)
	return out_nodes, out_edges, out_reduces, nil
}

@(require_results)
flow_is_unreachable :: #force_inline proc "contextless" (fb: ^Flow_Builder, id: Flow_Id) -> bool {
	if id == FLOW_ID_NONE || id == fb.unreachable_flow || int(id) >= len(fb.nodes) {
		return true
	}
	return .Unreachable in fb.nodes[id].flags
}

flow_mark_referenced :: #force_inline proc "contextless" (fb: ^Flow_Builder, id: Flow_Id) {
	if id == FLOW_ID_NONE || int(id) >= len(fb.nodes) {
		return
	}
	if .Referenced not_in fb.nodes[id].flags {
		fb.nodes[id].flags += {.Referenced}
	} else {
		fb.nodes[id].flags += {.Shared}
	}
}

@(private = "file", cold, require_results)
_flow_push_node_grow :: #force_no_inline proc "contextless" (fb: ^Flow_Builder, fn: Flow_Node) -> Flow_Id {
	context = runtime.default_context()
	id := Flow_Id(len(fb.nodes))
	_, err := append(&fb.nodes, fn)
	if err != nil {
		fb.oom = true
		return fb.unreachable_flow
	}
	return id
}

@(private = "file", require_results)
_flow_push_node :: #force_inline proc "contextless" (fb: ^Flow_Builder, fn: Flow_Node) -> Flow_Id {
	n := len(fb.nodes)
	if intrinsics.likely(n < cap(fb.nodes)) {
		(^runtime.Raw_Dynamic_Array)(&fb.nodes).len = n + 1
		raw_data(fb.nodes)[n] = fn
		return Flow_Id(n)
	}
	return _flow_push_node_grow(fb, fn)
}

@(private = "file", cold, require_results)
_flow_push_edge_link_grow :: #force_no_inline proc "contextless" (fb: ^Flow_Builder, link: Flow_Edge_Link) -> (u32, bool) {
	context = runtime.default_context()
	idx := u32(len(fb.edge_links))
	_, err := append(&fb.edge_links, link)
	if err != nil {
		fb.oom = true
		return 0, false
	}
	return idx, true
}

@(private = "file", require_results)
_flow_push_edge_link :: #force_inline proc "contextless" (fb: ^Flow_Builder, link: Flow_Edge_Link) -> (u32, bool) {
	n := len(fb.edge_links)
	if intrinsics.likely(n < cap(fb.edge_links)) {
		(^runtime.Raw_Dynamic_Array)(&fb.edge_links).len = n + 1
		raw_data(fb.edge_links)[n] = link
		return u32(n), true
	}
	return _flow_push_edge_link_grow(fb, link)
}

@(private = "file", cold)
_flow_push_active_label_grow :: #force_no_inline proc "contextless" (fb: ^Flow_Builder, lbl: Active_Label) {
	context = runtime.default_context()
	_, err := append(&fb.active_labels, lbl)
	if err != nil {
		fb.oom = true
	}
}

@(require_results)
flow_create_start :: proc "contextless" (
	fb: ^Flow_Builder,
	node_id: syntax.Node_Id,
	enclosing_flow: Flow_Id = FLOW_ID_NONE,
) -> Flow_Id {
	ant := enclosing_flow
	if ant != FLOW_ID_NONE && flow_is_unreachable(fb, ant) {
		ant = FLOW_ID_NONE
	}
	if ant != FLOW_ID_NONE {
		flow_mark_referenced(fb, ant)
	}
	return _flow_push_node(fb, Flow_Node{
		flags                    = {.Start},
		node                     = node_id,
		antecedent_or_edge_start = u32(ant),
		edge_count               = 1 if ant != FLOW_ID_NONE else 0,
	})
}

@(require_results)
flow_create_branch_label :: #force_inline proc "contextless" (fb: ^Flow_Builder) -> Flow_Id {
	return _flow_push_node(fb, Flow_Node{
		flags = {.Branch_Label},
		node  = syntax.NODE_ID_NONE,
	})
}

@(require_results)
flow_create_loop_label :: #force_inline proc "contextless" (fb: ^Flow_Builder) -> Flow_Id {
	return _flow_push_node(fb, Flow_Node{
		flags = {.Loop_Label},
		node  = syntax.NODE_ID_NONE,
	})
}

flow_add_antecedent :: proc "contextless" (fb: ^Flow_Builder, label_id: Flow_Id, antecedent: Flow_Id) {
	if label_id == FLOW_ID_NONE || int(label_id) >= len(fb.nodes) {
		return
	}
	if flow_is_unreachable(fb, antecedent) {
		return
	}
	lbl := &fb.nodes[label_id]
	if (lbl.flags & FLOW_FLAGS_LABEL) == {} {
		return
	}

	// Deduplicate and preserve insertion order.
	last: u32 = 0
	for cur := lbl.antecedent_or_edge_start; cur != 0; cur = fb.edge_links[cur].next {
		if fb.edge_links[cur].flow == antecedent {
			return
		}
		last = cur
	}

	link_idx, ok := _flow_push_edge_link(fb, Flow_Edge_Link{flow = antecedent, next = 0})
	if !ok {
		return
	}

	// Re-acquire pointer after potential growth (nodes didn't grow, only edge_links did).
	if last == 0 {
		lbl.antecedent_or_edge_start = link_idx
	} else {
		fb.edge_links[last].next = link_idx
	}
	lbl.edge_count += 1
	flow_mark_referenced(fb, antecedent)
}

// Copy all antecedents from src_label into dst_label (deduplicated).
flow_copy_antecedents :: proc "contextless" (fb: ^Flow_Builder, dst_label: Flow_Id, src_label: Flow_Id) {
	if src_label == FLOW_ID_NONE || int(src_label) >= len(fb.nodes) {
		return
	}
	cur := fb.nodes[src_label].antecedent_or_edge_start
	for cur != 0 {
		ant := fb.edge_links[cur].flow
		next := fb.edge_links[cur].next
		flow_add_antecedent(fb, dst_label, ant)
		cur = next
	}
}

// Collapse a finalized Branch_Label: 0 antecedents -> unreachable, 1 antecedent -> that flow, >=2 -> label.
@(require_results)
flow_finish_label :: #force_inline proc "contextless" (fb: ^Flow_Builder, label_id: Flow_Id) -> Flow_Id {
	if label_id == FLOW_ID_NONE || int(label_id) >= len(fb.nodes) {
		return fb.unreachable_flow
	}
	lbl := fb.nodes[label_id]
	if lbl.edge_count == 0 {
		return fb.unreachable_flow
	}
	if lbl.edge_count == 1 {
		return fb.edge_links[lbl.antecedent_or_edge_start].flow
	}
	return label_id
}

// Create a .Reduce_Label flow node that restricts target_label to the antecedents currently in source_label.
@(require_results)
flow_create_reduce_label :: proc(
	fb: ^Flow_Builder,
	target_label: Flow_Id,
	source_label: Flow_Id,
	antecedent: Flow_Id,
) -> Flow_Id {
	if flow_is_unreachable(fb, antecedent) {
		return fb.unreachable_flow
	}

	// Clone source_label's linked list into fresh links so future mutations cannot alias it.
	head: u32 = 0
	tail: u32 = 0
	count: u32 = 0
	src_cur := fb.nodes[source_label].antecedent_or_edge_start
	for src_cur != 0 {
		ant := fb.edge_links[src_cur].flow
		next := fb.edge_links[src_cur].next
		link_idx := u32(len(fb.edge_links))
		_, err := append(&fb.edge_links, Flow_Edge_Link{flow = ant, next = 0})
		if err != nil {
			fb.oom = true
			return fb.unreachable_flow
		}
		if tail == 0 {
			head = link_idx
		} else {
			fb.edge_links[tail].next = link_idx
		}
		tail = link_idx
		count += 1
		src_cur = next
	}

	reduce_idx := u32(len(fb.reduce_labels))
	_, r_err := append(&fb.reduce_labels, Flow_Reduce_Data{
		target     = target_label,
		edge_start = head,
		edge_count = count,
	})
	if r_err != nil {
		fb.oom = true
		return fb.unreachable_flow
	}

	flow_mark_referenced(fb, antecedent)
	return _flow_push_node(fb, Flow_Node{
		flags                    = {.Reduce_Label},
		node                     = syntax.NODE_ID_NONE,
		antecedent_or_edge_start = u32(antecedent),
		edge_count               = reduce_idx,
	})
}

@(require_results)
flow_create_condition :: proc "contextless" (
	fb: ^Flow_Builder,
	flags: Flow_Flags,
	antecedent: Flow_Id,
	expr: ast.Expr,
	in_nullish_lhs: bool = false,
) -> Flow_Id {
	if flow_is_unreachable(fb, antecedent) {
		return fb.unreachable_flow
	}
	if expr == nil {
		if .True_Condition in flags {
			return antecedent
		}
		return fb.unreachable_flow
	}

	unwrapped := ast.expr_without_parens(expr)
	if bl, is_bool := unwrapped.(^ast.Boolean_Literal); is_bool && bl != nil && !in_nullish_lhs {
		if (bl.value && .False_Condition in flags) || (!bl.value && .True_Condition in flags) {
			return fb.unreachable_flow
		}
	}

	if !is_narrowing_expression(expr) {
		return antecedent
	}

	flow_mark_referenced(fb, antecedent)
	return _flow_push_node(fb, Flow_Node{
		flags                    = flags,
		node                     = ast.expr_id(expr),
		antecedent_or_edge_start = u32(antecedent),
		edge_count               = 1,
	})
}

@(require_results)
flow_create_mutation :: proc "contextless" (
	fb: ^Flow_Builder,
	flags: Flow_Flags,
	antecedent: Flow_Id,
	node_id: syntax.Node_Id,
) -> Flow_Id {
	if flow_is_unreachable(fb, antecedent) {
		return fb.unreachable_flow
	}
	flow_mark_referenced(fb, antecedent)
	fb.has_flow_effects = true
	res := _flow_push_node(fb, Flow_Node{
		flags                    = flags,
		node                     = node_id,
		antecedent_or_edge_start = u32(antecedent),
		edge_count               = 1,
	})
	if fb.exception_target != FLOW_ID_NONE {
		flow_add_antecedent(fb, fb.exception_target, res)
	}
	return res
}

@(require_results)
flow_create_switch_clause :: proc "contextless" (
	fb: ^Flow_Builder,
	antecedent: Flow_Id,
	switch_node_id: syntax.Node_Id,
	clause_start, clause_end: int,
) -> Flow_Id {
	if flow_is_unreachable(fb, antecedent) {
		return fb.unreachable_flow
	}
	flow_mark_referenced(fb, antecedent)
	cs := u16(min(clause_start, int(max(u16))))
	ce := u16(min(clause_end, int(max(u16))))
	return _flow_push_node(fb, Flow_Node{
		flags                    = {.Switch_Clause},
		node                     = switch_node_id,
		antecedent_or_edge_start = u32(antecedent),
		edge_count               = flow_pack_switch_clause_range(cs, ce),
	})
}

@(require_results)
flow_create_call :: proc "contextless" (
	fb: ^Flow_Builder,
	antecedent: Flow_Id,
	call_node_id: syntax.Node_Id,
) -> Flow_Id {
	if flow_is_unreachable(fb, antecedent) {
		return fb.unreachable_flow
	}
	flow_mark_referenced(fb, antecedent)
	fb.has_flow_effects = true
	res := _flow_push_node(fb, Flow_Node{
		flags                    = {.Call},
		node                     = call_node_id,
		antecedent_or_edge_start = u32(antecedent),
		edge_count               = 1,
	})
	if fb.exception_target != FLOW_ID_NONE {
		flow_add_antecedent(fb, fb.exception_target, res)
	}
	return res
}

flow_push_active_label :: proc "contextless" (fb: ^Flow_Builder, name: string, break_target: Flow_Id) {
	lbl := Active_Label{
		name         = name,
		break_target = break_target,
	}
	n := len(fb.active_labels)
	if intrinsics.likely(n < cap(fb.active_labels)) {
		(^runtime.Raw_Dynamic_Array)(&fb.active_labels).len = n + 1
		raw_data(fb.active_labels)[n] = lbl
		return
	}
	_flow_push_active_label_grow(fb, lbl)
}

flow_pop_active_label :: #force_inline proc "contextless" (fb: ^Flow_Builder) {
	n := len(fb.active_labels)
	if n > 0 {
		(^runtime.Raw_Dynamic_Array)(&fb.active_labels).len = n - 1
	}
}

// Associate continue_target with the immediately enclosing labeled statement(s) of a loop.
flow_set_labeled_continue_target :: proc "contextless" (
	fb: ^Flow_Builder,
	loop_node_id: syntax.Node_Id,
	parents: []syntax.Node_Id,
	nodes: []ast.Ast_Node,
	target: Flow_Id,
) {
	if len(fb.active_labels) == 0 {
		return
	}
	idx := len(fb.active_labels) - 1
	cur := loop_node_id
	for idx >= 0 && cur != syntax.NODE_ID_NONE && int(cur) < len(parents) {
		par := parents[cur]
		if par == syntax.NODE_ID_NONE || int(par) >= len(nodes) {
			break
		}
		if _, is_labeled := nodes[par].(^ast.Labeled_Stmt); !is_labeled {
			break
		}
		fb.active_labels[idx].continue_target = target
		idx -= 1
		cur = par
	}
}

@(require_results)
flow_find_active_label :: proc "contextless" (fb: ^Flow_Builder, name: string) -> ^Active_Label {
	for i := len(fb.active_labels) - 1; i >= 0; i -= 1 {
		if fb.active_labels[i].name == name {
			return &fb.active_labels[i]
		}
	}
	return nil
}

// =============================================================================
// Narrowing & Mutation Predicates (aligned with TypeScript binder)
// =============================================================================

@(require_results)
is_narrowing_expression :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr:
		return e != nil
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		return contains_narrowable_reference(expr)
	case ^ast.Call_Expr:
		return e != nil && _has_narrowable_argument(e)
	case ^ast.Paren_Expr:
		return e != nil && is_narrowing_expression(e.expression)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && is_narrowing_expression(e.expression)
	case ^ast.Unary_Expr:
		if e == nil {
			return false
		}
		if e.op == .Logical_Not || e.op == .Typeof {
			return is_narrowing_expression(e.argument)
		}
		return false
	case ^ast.Binary_Expr:
		return e != nil && _is_narrowing_binary_expr(e)
	case ^ast.Private_In_Expr:
		return e != nil && is_narrowing_expression(e.right)
	case ^ast.Assignment_Expr:
		if e == nil {
			return false
		}
		if e.op == .Assign || syntax.assignment_op_is_logical(e.op) {
			return _contains_narrowable_assign_target(e.left)
		}
		return false
	case ^ast.Sequence_Expr:
		if e == nil || len(e.expressions) == 0 {
			return false
		}
		return is_narrowing_expression(e.expressions[len(e.expressions) - 1])
	case ^ast.Chain_Expr:
		if e == nil {
			return false
		}
		return _is_narrowing_chain_elem(e.expression)
	}
	return false
}

@(require_results)
is_narrowable_reference :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.New_Target, ^ast.Import_Meta:
		return e != nil
	case ^ast.Static_Member_Expr:
		return e != nil && is_narrowable_reference(e.object)
	case ^ast.Private_Field_Expr:
		return e != nil && is_narrowable_reference(e.object)
	case ^ast.Paren_Expr:
		return e != nil && is_narrowable_reference(e.expression)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && is_narrowable_reference(e.expression)
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return false
		}
		return is_narrowable_reference(e.object) &&
			(_is_string_or_numeric_literal(e.expression) || _is_entity_name_expr(e.expression))
	case ^ast.Sequence_Expr:
		if e == nil || len(e.expressions) == 0 {
			return false
		}
		return is_narrowable_reference(e.expressions[len(e.expressions) - 1])
	case ^ast.Assignment_Expr:
		return e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) && _contains_narrowable_assign_target(e.left)
	}
	return false
}

@(require_results)
is_narrowable_simple_target :: proc "contextless" (t: ast.Simple_Assign_Target) -> bool {
	if t == nil {
		return false
	}
	#partial switch v in t {
	case ^ast.Ident_Ref:
		return v != nil
	case ^ast.Static_Member_Expr:
		return v != nil && is_narrowable_reference(v.object)
	case ^ast.Private_Field_Expr:
		return v != nil && is_narrowable_reference(v.object)
	case ^ast.Computed_Member_Expr:
		if v == nil {
			return false
		}
		return is_narrowable_reference(v.object) &&
			(_is_string_or_numeric_literal(v.expression) || _is_entity_name_expr(v.expression))
	case ^ast.Ts_Non_Null_Expr:
		return v != nil && is_narrowable_reference(v.expression)
	}
	return false
}

@(require_results)
contains_narrowable_reference :: proc "contextless" (expr: ast.Expr) -> bool {
	if is_narrowable_reference(expr) {
		return true
	}
	#partial switch e in expr {
	case ^ast.Super_Expr:
		return e != nil
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			return _contains_narrowable_assign_target(e.left)
		}
	case ^ast.Paren_Expr:
		if e != nil {
			return contains_narrowable_reference(e.expression)
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return contains_narrowable_reference(e.expressions[len(e.expressions) - 1])
		}
	case ^ast.Chain_Expr:
		if e != nil {
			return _contains_narrowable_chain_elem(e.expression)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			return contains_narrowable_reference(e.object)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil && (e.optional || _is_string_or_numeric_literal(e.expression) || _is_entity_name_expr(e.expression)) {
			return contains_narrowable_reference(e.object)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			return contains_narrowable_reference(e.object)
		}
	case ^ast.Call_Expr:
		if e != nil && e.optional {
			return contains_narrowable_reference(e.callee)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			return contains_narrowable_reference(e.expression)
		}
	}
	return false
}

@(require_results)
is_narrowable_operand :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return e != nil && is_narrowable_operand(e.expression)
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			return _contains_narrowable_assign_target(e.left)
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return is_narrowable_operand(e.expressions[len(e.expressions) - 1])
		}
	}
	return contains_narrowable_reference(expr)
}

// Return true iff expr is a dotted call target eligible for assertion / never-returning Call flow nodes.
@(require_results)
is_dotted_callee :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr:
		return e != nil
	case ^ast.Static_Member_Expr:
		return e != nil && is_dotted_callee(e.object)
	case ^ast.Private_Field_Expr:
		return e != nil && is_dotted_callee(e.object)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && is_dotted_callee(e.expression)
	}
	return false
}

// Return true iff call is `arr.push(...)` or `arr.unshift(...)` on a narrowable operand.
@(require_results)
is_array_mutation_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	unwrapped := ast.expr_without_parens(call.callee)
	mem_expr, ok := unwrapped.(^ast.Static_Member_Expr)
	if !ok || mem_expr == nil {
		return false
	}
	prop := mem_expr.property.name
	if prop != "push" && prop != "unshift" {
		return false
	}
	return is_narrowable_operand(mem_expr.object)
}

// Return true iff assign is `arr[i] = val` on a narrowable operand.
@(require_results)
is_array_mutation_assign :: proc "contextless" (assign: ^ast.Assignment_Expr) -> bool {
	if assign == nil || assign.op != .Assign {
		return false
	}
	cm, ok := assign.left.(^ast.Computed_Member_Expr)
	if !ok || cm == nil {
		return false
	}
	return is_narrowable_operand(cm.object)
}

@(private = "file", require_results)
_is_narrowing_binary_expr :: proc "contextless" (e: ^ast.Binary_Expr) -> bool {
	#partial switch e.op {
	case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality:
		left := ast.expr_without_parens(e.left)
		right := ast.expr_without_parens(e.right)
		return is_narrowable_operand(left) ||
			is_narrowable_operand(right) ||
			_is_narrowing_typeof_operands(left, right) ||
			_is_narrowing_typeof_operands(right, left) ||
			(_is_boolean_literal(right) && is_narrowing_expression(left)) ||
			(_is_boolean_literal(left) && is_narrowing_expression(right))
	case .Instanceof:
		return is_narrowable_operand(e.left)
	case .In:
		return is_narrowing_expression(e.right)
	}
	return false
}

@(private = "file", require_results)
_is_narrowing_typeof_operands :: proc "contextless" (e1, e2: ast.Expr) -> bool {
	u, is_u := e1.(^ast.Unary_Expr)
	if !is_u || u == nil || u.op != .Typeof {
		return false
	}
	return is_narrowable_operand(u.argument) && _is_string_literal_like(e2)
}

@(private = "file", require_results)
_has_narrowable_argument :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	for arg in call.arguments {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil && contains_narrowable_reference(a.argument) {
				return true
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			if contains_narrowable_reference(a) {
				return true
			}
		}
	}
	if sm, ok := call.callee.(^ast.Static_Member_Expr); ok && sm != nil {
		if contains_narrowable_reference(sm.object) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_contains_narrowable_assign_target :: proc "contextless" (t: ast.Assign_Target) -> bool {
	if t == nil {
		return false
	}
	#partial switch v in t {
	case ^ast.Ident_Ref:
		return v != nil
	case ^ast.Static_Member_Expr:
		return v != nil && is_narrowable_reference(v.object)
	case ^ast.Private_Field_Expr:
		return v != nil && is_narrowable_reference(v.object)
	case ^ast.Computed_Member_Expr:
		return v != nil && is_narrowable_reference(v.object)
	case ^ast.Ts_Non_Null_Expr:
		return v != nil && contains_narrowable_reference(v.expression)
	}
	return false
}

@(private = "file", require_results)
_is_narrowing_chain_elem :: proc "contextless" (c: ast.Chain_Elem) -> bool {
	switch v in c {
	case ^ast.Call_Expr:
		return v != nil && (_has_narrowable_argument(v) || contains_narrowable_reference(v.callee))
	case ^ast.Ts_Non_Null_Expr:
		return v != nil && is_narrowing_expression(v.expression)
	case ^ast.Computed_Member_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	case ^ast.Static_Member_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	case ^ast.Private_Field_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	}
	return false
}

@(private = "file", require_results)
_contains_narrowable_chain_elem :: proc "contextless" (c: ast.Chain_Elem) -> bool {
	switch v in c {
	case ^ast.Call_Expr:
		return v != nil && contains_narrowable_reference(v.callee)
	case ^ast.Ts_Non_Null_Expr:
		return v != nil && contains_narrowable_reference(v.expression)
	case ^ast.Computed_Member_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	case ^ast.Static_Member_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	case ^ast.Private_Field_Expr:
		return v != nil && contains_narrowable_reference(v.object)
	}
	return false
}

@(private = "file", require_results)
_is_boolean_literal :: proc "contextless" (e: ast.Expr) -> bool {
	bl, ok := e.(^ast.Boolean_Literal)
	return ok && bl != nil
}

@(private = "file", require_results)
_is_string_literal_like :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch v in e {
	case ^ast.String_Literal:
		return v != nil
	case ^ast.Template_Literal:
		return v != nil && len(v.expressions) == 0
	}
	return false
}

@(private = "file", require_results)
_is_string_or_numeric_literal :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch v in e {
	case ^ast.String_Literal, ^ast.Numeric_Literal:
		return v != nil
	case ^ast.Template_Literal:
		return v != nil && len(v.expressions) == 0
	case ^ast.Unary_Expr:
		if v != nil && (v.op == .Unary_Plus || v.op == .Unary_Negation) {
			nl, ok := v.argument.(^ast.Numeric_Literal)
			return ok && nl != nil
		}
	}
	return false
}

@(private = "file", require_results)
_is_entity_name_expr :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch v in e {
	case ^ast.Ident_Ref:
		return v != nil
	case ^ast.Static_Member_Expr:
		return v != nil && _is_entity_name_expr(v.object)
	}
	return false
}
