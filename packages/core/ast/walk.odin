#+vet explicit-allocators
package ast

import "core:mem"
import sp "mimir:span"

// Flow control returned from enter_* visitor callbacks.
Walk_Control :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Boundary match mode for cursor-offset lookups.
Span_Match_Mode :: enum u8 {
	Inclusive_End = 0, // start <= offset && offset <= end (LSP cursor at token end)
	Exclusive_End = 1, // start <= offset && offset < end
}

// Hard OS-stack recursion guard for non-spine nested traversal.
@(private = "file")
MAX_WALK_CALL_DEPTH :: 1024

// Traversal state with zero-allocation 64-deep inline ancestor stack and dynamic overflow.
Walk_Ctx :: struct {
	user_data:          rawptr,
	allocator:          mem.Allocator,
	inline_ancestors:   [dynamic; 64]Ast_Node,
	overflow_ancestors: [dynamic]Ast_Node,
	depth:              int,
	call_depth:         int,
	stopped:            bool,
}

// Initialize a Walk_Ctx with explicit allocator and optional user_data (zero eager heap allocations).
walk_ctx_init :: proc(ctx: ^Walk_Ctx, allocator: mem.Allocator, user_data: rawptr = nil) {
	ctx.user_data = user_data
	ctx.allocator = allocator
	clear(&ctx.inline_ancestors)
	ctx.overflow_ancestors = make([dynamic]Ast_Node, 0, 0, allocator)
	ctx.depth = 0
	ctx.call_depth = 0
	ctx.stopped = false
}

// Free any overflow ancestor buffer owned by ctx and reset ctx.
walk_ctx_destroy :: proc(ctx: ^Walk_Ctx) {
	delete(ctx.overflow_ancestors)
	ctx^ = {}
}

// Current ancestor depth above the active node (0 at Program root).
@(require_results)
walk_ctx_depth :: #force_inline proc "contextless" (ctx: ^Walk_Ctx) -> int {
	if ctx == nil {
		return 0
	}
	return ctx.depth
}

// Return the immediate parent of the currently visited node, or (nil, false) at root.
@(require_results)
walk_ctx_parent :: #force_inline proc "contextless" (ctx: ^Walk_Ctx) -> (Ast_Node, bool) {
	return walk_ctx_ancestor(ctx, 0)
}

// Return the ancestor `levels_up` above the currently visited node (0 = parent, 1 = grandparent).
@(require_results)
walk_ctx_ancestor :: proc "contextless" (ctx: ^Walk_Ctx, levels_up: int) -> (Ast_Node, bool) {
	if ctx == nil || levels_up < 0 {
		return nil, false
	}
	stored := len(ctx.inline_ancestors) + len(ctx.overflow_ancestors)
	if levels_up >= stored {
		return nil, false
	}
	idx := stored - 1 - levels_up
	if idx < len(ctx.inline_ancestors) {
		return ctx.inline_ancestors[idx], true
	}
	return ctx.overflow_ancestors[idx - len(ctx.inline_ancestors)], true
}

// Read-only AST visitor.
// When `kind_filter` is non-empty, `walk_program` skips the entire file in O(1) if
// `(prog.present_kinds & v.kind_filter) == {}`, and only invokes callbacks for matching kinds.
Visitor :: struct {
	kind_filter: Ast_Kind_Set,
	enter_node:  proc(ctx: ^Walk_Ctx, node: Ast_Node) -> Walk_Control,
	leave_node:  proc(ctx: ^Walk_Ctx, node: Ast_Node),
}

// Mutable AST traversal visitor supporting in-place expression, statement, and statement-list rewrites.
Traverse_Visitor :: struct {
	using base:  Visitor,
	enter_expr:  proc(ctx: ^Walk_Ctx, slot: ^Expr) -> Walk_Control,
	leave_expr:  proc(ctx: ^Walk_Ctx, slot: ^Expr),
	enter_stmt:  proc(ctx: ^Walk_Ctx, slot: ^Stmt) -> Walk_Control,
	leave_stmt:  proc(ctx: ^Walk_Ctx, slot: ^Stmt),
	enter_stmts: proc(ctx: ^Walk_Ctx, stmts: ^[]Stmt),
	leave_stmts: proc(ctx: ^Walk_Ctx, stmts: ^[]Stmt),
}

// =============================================================================
// Public Read-Only Walk Entrypoints
// =============================================================================

walk_program :: proc(prog: ^Program, v: ^Visitor, ctx: ^Walk_Ctx) {
	if prog == nil || v == nil || ctx == nil {
		return
	}
	if v.kind_filter != {} && (prog.present_kinds & v.kind_filter) == {} {
		return
	}
	ctx.stopped = false
	_visit_node(prog, v, nil, ctx)
}

walk_node :: proc(node: Ast_Node, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil || node_rawptr(node) == nil {
		return
	}
	ctx.stopped = false
	_visit_node(node, v, nil, ctx)
}

walk_stmt :: proc(stmt: Stmt, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := stmt_to_node(stmt)
	if node == nil {
		return
	}
	ctx.stopped = false
	_visit_node(node, v, nil, ctx)
}

walk_expr :: proc(expr: Expr, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil || expr_rawptr(expr) == nil {
		return
	}
	ctx.stopped = false
	slot := expr
	_visit_expr(&slot, v, nil, ctx)
}

walk_ts_type :: proc(t: Ts_Type, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := ts_type_to_node(t)
	if node == nil {
		return
	}
	ctx.stopped = false
	_visit_node(node, v, nil, ctx)
}

walk_binding_pattern :: proc(p: Binding_Pattern, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := pattern_to_node(p)
	if node == nil {
		return
	}
	ctx.stopped = false
	_visit_node(node, v, nil, ctx)
}

walk_assign_target :: proc(a: Assign_Target, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := assign_target_to_node(a)
	if node == nil {
		return
	}
	ctx.stopped = false
	_visit_node(node, v, nil, ctx)
}

// =============================================================================
// Public Mutable Traverse Entrypoints
// =============================================================================

traverse_program :: proc(prog: ^Program, v: ^Traverse_Visitor, ctx: ^Walk_Ctx) {
	if prog == nil || v == nil || ctx == nil {
		return
	}
	if v.kind_filter != {} && (prog.present_kinds & v.kind_filter) == {} {
		return
	}
	ctx.stopped = false
	_visit_node(prog, &v.base, v, ctx)
}

traverse_stmt :: proc(slot: ^Stmt, v: ^Traverse_Visitor, ctx: ^Walk_Ctx) {
	if slot == nil || v == nil || ctx == nil {
		return
	}
	ctx.stopped = false
	_visit_stmt(slot, &v.base, v, ctx)
}

traverse_expr :: proc(slot: ^Expr, v: ^Traverse_Visitor, ctx: ^Walk_Ctx) {
	if slot == nil || v == nil || ctx == nil {
		return
	}
	ctx.stopped = false
	_visit_expr(slot, &v.base, v, ctx)
}

// =============================================================================
// O(log N_siblings + depth) Span-Pruned Cursor Lookup
// =============================================================================

@(private = "file")
_Offset_Ctx :: struct {
	offset:        u32,
	match_mode:    Span_Match_Mode,
	best:          Ast_Node,
	best_depth:    int,
	depth:         int,
	call_depth:    int,
	stopped:       bool,
	out_ancestors: ^[dynamic]Ast_Node,
	walk_ctx:      ^Walk_Ctx,
}

@(private = "file", require_results)
_span_matches_offset :: #force_inline proc "contextless" (
	s: sp.Span,
	offset: u32,
	mode: Span_Match_Mode,
) -> bool {
	return sp.contains_offset(s, offset, inclusive_end = (mode == .Inclusive_End))
}

@(private = "file")
_record_offset_ancestors :: proc(out: ^[dynamic]Ast_Node, wctx: ^Walk_Ctx) {
	clear(out)
	if len(wctx.inline_ancestors) > 0 {
		_, _ = append(out, ..wctx.inline_ancestors[:])
	}
	if len(wctx.overflow_ancestors) > 0 {
		_, _ = append(out, ..wctx.overflow_ancestors[:])
	}
}

@(private = "file")
_enter_matched_offset_node :: proc(node: Ast_Node, ctx: ^_Offset_Ctx) {
	if ctx.call_depth >= MAX_WALK_CALL_DEPTH {
		return
	}
	depth := ctx.depth
	if depth > ctx.best_depth {
		ctx.best = node
		ctx.best_depth = depth
		if ctx.out_ancestors != nil {
			_record_offset_ancestors(ctx.out_ancestors, ctx.walk_ctx)
		}
	}
	if ctx.walk_ctx != nil {
		_push_ancestor(ctx.walk_ctx, node)
	}
	ctx.depth += 1
	ctx.call_depth += 1
	_walk_children(node, nil, nil, ctx)
	ctx.call_depth -= 1
	ctx.depth -= 1
	if ctx.walk_ctx != nil {
		_pop_ancestor(ctx.walk_ctx)
	}
}

@(private = "file")
_visit_stmts_offset :: proc(list: []Stmt, ctx: ^_Offset_Ctx) {
	n := len(list)
	if n == 0 {
		return
	}
	offset := ctx.offset
	mode := ctx.match_mode

	if n <= 4 {
		for i in 0 ..< n {
			s := stmt_span(list[i])
			if !sp.is_valid(s) {
				continue
			}
			if s.start > offset {
				break
			}
			if _span_matches_offset(s, offset, mode) {
				_enter_matched_offset_node(stmt_to_node(list[i]), ctx)
			}
		}
		return
	}

	// Binary search for the first index `hi` with span.start > offset.
	// If any probed statement has an invalid/SPAN_NONE span (partial/synthetic AST),
	// fall back to a linear scan so no valid statement is skipped.
	lo_b := 0
	hi_b := n
	saw_invalid := false
	for lo_b < hi_b {
		mid := lo_b + (hi_b - lo_b) >> 1
		s := stmt_span(list[mid])
		if !sp.is_valid(s) {
			saw_invalid = true
			break
		}
		if s.start <= offset {
			lo_b = mid + 1
		} else {
			hi_b = mid
		}
	}
	if saw_invalid {
		for i in 0 ..< n {
			s := stmt_span(list[i])
			if _span_matches_offset(s, offset, mode) {
				_enter_matched_offset_node(stmt_to_node(list[i]), ctx)
			}
		}
		return
	}

	hi := lo_b
	if hi == 0 {
		return
	}
	first := hi - 1
	if !_span_matches_offset(stmt_span(list[first]), offset, mode) {
		return
	}
	for first > 0 && _span_matches_offset(stmt_span(list[first - 1]), offset, mode) {
		first -= 1
	}
	for i in first ..< hi {
		_enter_matched_offset_node(stmt_to_node(list[i]), ctx)
	}
}

@(private = "file")
_node_at_offset_with_ancestors :: proc(
	prog: ^Program,
	offset: u32,
	match_mode: Span_Match_Mode,
	out_ancestors: ^[dynamic]Ast_Node,
) -> (
	node: Ast_Node,
	ok: bool,
) {
	// Avoid zero-initializing the 1 KB inline_ancestors backing array on every lookup.
	wctx: Walk_Ctx = ---
	has_alloc := out_ancestors.allocator.procedure != nil
	wctx.user_data = nil
	wctx.allocator = out_ancestors.allocator if has_alloc else {}
	clear(&wctx.inline_ancestors)
	wctx.overflow_ancestors = {}
	if has_alloc {
		wctx.overflow_ancestors.allocator = out_ancestors.allocator
	}
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	defer if has_alloc {
		delete(wctx.overflow_ancestors)
	}

	octx := _Offset_Ctx{
		offset        = offset,
		match_mode    = match_mode,
		best_depth    = -1,
		out_ancestors = out_ancestors,
		walk_ctx      = &wctx,
	}
	_enter_matched_offset_node(prog, &octx)
	return octx.best, octx.best_depth >= 0
}

// Locate the deepest AST node whose span contains `offset`, using O(log N) binary search
// over ordered statement lists and span-based subtree pruning in O(log N_siblings + depth).
// When `out_ancestors` is non-nil, populates it with the ancestor chain from Program down to node's parent.
@(require_results)
node_at_offset :: proc(
	prog: ^Program,
	offset: u32,
	match_mode: Span_Match_Mode = .Inclusive_End,
	out_ancestors: ^[dynamic]Ast_Node = nil,
) -> (
	node: Ast_Node,
	ok: bool,
) {
	if out_ancestors != nil {
		clear(out_ancestors)
	}
	if prog == nil || !_span_matches_offset(prog.span, offset, match_mode) {
		return nil, false
	}
	if out_ancestors != nil {
		return _node_at_offset_with_ancestors(prog, offset, match_mode, out_ancestors)
	}

	octx := _Offset_Ctx{
		offset     = offset,
		match_mode = match_mode,
		best_depth = -1,
	}
	_enter_matched_offset_node(prog, &octx)
	return octx.best, octx.best_depth >= 0
}

// =============================================================================
// Internal Stack & Dispatch Helpers
// =============================================================================

@(private = "file")
_push_ancestor :: proc(ctx: ^Walk_Ctx, node: Ast_Node) {
	ctx.depth += 1
	if len(ctx.overflow_ancestors) == 0 && append(&ctx.inline_ancestors, node) > 0 {
		return
	}
	if ctx.overflow_ancestors.allocator.procedure == nil {
		if ctx.allocator.procedure == nil {
			return
		}
		ctx.overflow_ancestors.allocator = ctx.allocator
	}
	_, _ = append(&ctx.overflow_ancestors, node)
}

@(private = "file")
_pop_ancestor :: proc(ctx: ^Walk_Ctx) {
	if ctx.depth > 0 {
		ctx.depth -= 1
	}
	if len(ctx.overflow_ancestors) > 0 {
		if ctx.depth < len(ctx.inline_ancestors) + len(ctx.overflow_ancestors) {
			_, _ = pop_safe(&ctx.overflow_ancestors)
		}
		return
	}
	if ctx.depth < len(ctx.inline_ancestors) {
		_, _ = pop_safe(&ctx.inline_ancestors)
	}
}

@(private = "file")
_visit_node :: proc(node: Ast_Node, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		if node_rawptr(node) == nil {
			return
		}
		if !_span_matches_offset(node_span(node), ctx.offset, ctx.match_mode) {
			return
		}
		_enter_matched_offset_node(node, ctx)
	} else {
		if ctx.stopped || node_rawptr(node) == nil || ctx.call_depth >= MAX_WALK_CALL_DEPTH {
			return
		}
		matches := v.kind_filter == {} || (node_kind(node) in v.kind_filter)
		ctrl := Walk_Control.Continue
		if matches && v.enter_node != nil {
			ctrl = v.enter_node(ctx, node)
			if ctrl == .Stop {
				ctx.stopped = true
				return
			}
		}
		if ctrl == .Continue {
			_push_ancestor(ctx, node)
			ctx.call_depth += 1
			_walk_children(node, v, tv, ctx)
			ctx.call_depth -= 1
			_pop_ancestor(ctx)
		}
		if !ctx.stopped && matches && v.leave_node != nil {
			v.leave_node(ctx, node)
		}
	}
}

// Return the left-recursive child `^Expr` slot for expression forms that parsers build iteratively
// (which can legitimately reach 20k+ depth without hitting parser recursion limits).
@(private = "file", require_results)
_left_spine_child_slot :: #force_inline proc "contextless" (expr: Expr) -> ^Expr {
	#partial switch e in expr {
	case ^Binary_Expr:
		return &e.left if e != nil else nil
	case ^Logical_Expr:
		return &e.left if e != nil else nil
	case ^Static_Member_Expr:
		return &e.object if e != nil else nil
	case ^Computed_Member_Expr:
		return &e.object if e != nil else nil
	case ^Private_Field_Expr:
		return &e.object if e != nil else nil
	case ^Call_Expr:
		return &e.callee if e != nil else nil
	case ^Tagged_Template_Expr:
		return &e.tag if e != nil else nil
	case ^Paren_Expr:
		return &e.expression if e != nil else nil
	case ^Ts_As_Expr:
		return &e.expression if e != nil else nil
	case ^Ts_Satisfies_Expr:
		return &e.expression if e != nil else nil
	case ^Ts_Non_Null_Expr:
		return &e.expression if e != nil else nil
	case ^Ts_Instantiation_Expr:
		return &e.expression if e != nil else nil
	}
	return nil
}

// Visit the non-left-spine children of a spine node after its left spine child has been traversed.
@(private = "file")
_walk_expr_spine_rest :: proc(node: Ast_Node, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	#partial switch n in node {
	case ^Binary_Expr:
		_visit_expr(&n.right, v, tv, ctx)
	case ^Logical_Expr:
		_visit_expr(&n.right, v, tv, ctx)
	case ^Static_Member_Expr:
		_visit_node(&n.property, v, tv, ctx)
	case ^Computed_Member_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Private_Field_Expr:
		if n.field != nil {
			_visit_node(n.field, v, tv, ctx)
		}
	case ^Call_Expr:
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.arguments) {
				s := argument_span(n.arguments[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_argument(&n.arguments[i], nil, nil, ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.arguments) {
				if ctx.stopped {
					return
				}
				_visit_argument(&n.arguments[i], v, tv, ctx)
			}
		}
	case ^Tagged_Template_Expr:
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
		if n.quasi != nil {
			_visit_node(n.quasi, v, tv, ctx)
		}
	case ^Paren_Expr:
	case ^Ts_As_Expr:
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Satisfies_Expr:
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Non_Null_Expr:
	case ^Ts_Instantiation_Expr:
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	}
}

@(private = "file")
_Expr_Spine_Frame :: struct {
	slot:    ^Expr,
	node:    Ast_Node,
	matches: bool,
}

// Iterative left-spine traversal preventing OS stack overflow on deep left-recursive expression chains
// (`a+a+a+...`, `a.b.c...`, `f()()()...`, `a.b().c()...`) while preserving exact callback/ancestor order.
@(private = "file", cold)
_visit_expr_spine :: #force_no_inline proc(slot: ^Expr, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	inline_frames: [dynamic; 32]_Expr_Spine_Frame
	spill_frames: [dynamic]_Expr_Spine_Frame
	defer delete(spill_frames)

	when C == _Offset_Ctx {
		alloc := ctx.walk_ctx.allocator if (ctx.walk_ctx != nil && ctx.walk_ctx.allocator.procedure != nil) else context.allocator
	} else {
		alloc := ctx.allocator if ctx.allocator.procedure != nil else context.allocator
	}

	cur_slot := slot
	for cur_slot != nil {
		when C == _Offset_Ctx {
			if expr_rawptr(cur_slot^) == nil {
				break
			}
			if !_span_matches_offset(expr_span(cur_slot^), ctx.offset, ctx.match_mode) {
				break
			}
			node := expr_to_node(cur_slot^)
			depth := ctx.depth
			if depth > ctx.best_depth {
				ctx.best = node
				ctx.best_depth = depth
				if ctx.out_ancestors != nil {
					_record_offset_ancestors(ctx.out_ancestors, ctx.walk_ctx)
				}
			}
			if ctx.walk_ctx != nil {
				_push_ancestor(ctx.walk_ctx, node)
			}
			ctx.depth += 1

			next_slot := _left_spine_child_slot(cur_slot^)
			if next_slot == nil {
				ctx.call_depth += 1
				_walk_children(node, nil, nil, ctx)
				ctx.call_depth -= 1
				ctx.depth -= 1
				if ctx.walk_ctx != nil {
					_pop_ancestor(ctx.walk_ctx)
				}
				break
			}

			frame := _Expr_Spine_Frame{slot = cur_slot, node = node}
			pushed := false
			if len(spill_frames) == 0 {
				if append(&inline_frames, frame) > 0 {
					pushed = true
				} else {
					sf, make_err := make([dynamic]_Expr_Spine_Frame, 0, 64, alloc)
					if make_err == nil {
						if _, e1 := append(&sf, ..inline_frames[:]); e1 == nil {
							if _, e2 := append(&sf, frame); e2 == nil {
								spill_frames = sf
								pushed = true
							}
						}
					}
				}
			} else {
				if _, err := append(&spill_frames, frame); err == nil {
					pushed = true
				}
			}
			if !pushed {
				ctx.depth -= 1
				if ctx.walk_ctx != nil {
					_pop_ancestor(ctx.walk_ctx)
				}
				break
			}
			cur_slot = next_slot
		} else {
			if ctx.stopped || expr_rawptr(cur_slot^) == nil {
				break
			}
			if tv != nil && tv.enter_expr != nil {
				ctrl := tv.enter_expr(ctx, cur_slot)
				if ctrl == .Stop {
					ctx.stopped = true
					break
				}
				if expr_rawptr(cur_slot^) == nil {
					break
				}
				if ctrl == .Skip_Children {
					if tv.leave_expr != nil {
						tv.leave_expr(ctx, cur_slot)
					}
					break
				}
			}

			node := expr_to_node(cur_slot^)
			if node_rawptr(node) == nil {
				if !ctx.stopped && tv != nil && tv.leave_expr != nil {
					tv.leave_expr(ctx, cur_slot)
				}
				break
			}
			matches := v.kind_filter == {} || (node_kind(node) in v.kind_filter)
			ctrl := Walk_Control.Continue
			if matches && v.enter_node != nil {
				ctrl = v.enter_node(ctx, node)
				if ctrl == .Stop {
					ctx.stopped = true
					break
				}
			}
			if ctrl != .Continue {
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, node)
				}
				if !ctx.stopped && tv != nil && tv.leave_expr != nil {
					tv.leave_expr(ctx, cur_slot)
				}
				break
			}

			_push_ancestor(ctx, node)
			next_slot := _left_spine_child_slot(cur_slot^)
			if next_slot == nil {
				ctx.call_depth += 1
				_walk_children(node, v, tv, ctx)
				ctx.call_depth -= 1
				_pop_ancestor(ctx)
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, node)
				}
				if !ctx.stopped && tv != nil && tv.leave_expr != nil {
					tv.leave_expr(ctx, cur_slot)
				}
				break
			}

			frame := _Expr_Spine_Frame{slot = cur_slot, node = node, matches = matches}
			pushed := false
			if len(spill_frames) == 0 {
				if append(&inline_frames, frame) > 0 {
					pushed = true
				} else {
					sf, make_err := make([dynamic]_Expr_Spine_Frame, 0, 64, alloc)
					if make_err == nil {
						if _, e1 := append(&sf, ..inline_frames[:]); e1 == nil {
							if _, e2 := append(&sf, frame); e2 == nil {
								spill_frames = sf
								pushed = true
							}
						}
					}
				}
			} else {
				if _, err := append(&spill_frames, frame); err == nil {
					pushed = true
				}
			}
			if !pushed {
				_pop_ancestor(ctx)
				break
			}
			cur_slot = next_slot
		}
	}

	frames := spill_frames[:] if len(spill_frames) > 0 else inline_frames[:]
	for i := len(frames) - 1; i >= 0; i -= 1 {
		f := frames[i]
		when C == _Offset_Ctx {
			_walk_expr_spine_rest(f.node, nil, nil, ctx)
			ctx.depth -= 1
			if ctx.walk_ctx != nil {
				_pop_ancestor(ctx.walk_ctx)
			}
		} else {
			if !ctx.stopped {
				_walk_expr_spine_rest(f.node, v, tv, ctx)
			}
			_pop_ancestor(ctx)
			if !ctx.stopped && f.matches && v.leave_node != nil {
				v.leave_node(ctx, f.node)
			}
			if !ctx.stopped && tv != nil && tv.leave_expr != nil {
				tv.leave_expr(ctx, f.slot)
			}
		}
	}
}

@(private = "file")
_visit_expr :: proc(slot: ^Expr, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if slot == nil || expr_rawptr(slot^) == nil {
		return
	}
	if first_left := _left_spine_child_slot(slot^); first_left != nil && _left_spine_child_slot(first_left^) != nil {
		_visit_expr_spine(slot, v, tv, ctx)
		return
	}
	when C == _Offset_Ctx {
		if !_span_matches_offset(expr_span(slot^), ctx.offset, ctx.match_mode) {
			return
		}
		_enter_matched_offset_node(expr_to_node(slot^), ctx)
	} else {
		if ctx.stopped {
			return
		}
		if tv != nil && tv.enter_expr != nil {
			ctrl := tv.enter_expr(ctx, slot)
			if ctrl == .Stop {
				ctx.stopped = true
				return
			}
			if expr_rawptr(slot^) == nil {
				return
			}
			if ctrl == .Skip_Children {
				if tv.leave_expr != nil {
					tv.leave_expr(ctx, slot)
				}
				return
			}
		}
		_visit_node(expr_to_node(slot^), v, tv, ctx)
		if !ctx.stopped && tv != nil && tv.leave_expr != nil {
			tv.leave_expr(ctx, slot)
		}
	}
}

@(private = "file")
_visit_stmt :: proc(slot: ^Stmt, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		if slot == nil || stmt_rawptr(slot^) == nil {
			return
		}
		if !_span_matches_offset(stmt_span(slot^), ctx.offset, ctx.match_mode) {
			return
		}
		_enter_matched_offset_node(stmt_to_node(slot^), ctx)
	} else {
		if slot == nil || ctx.stopped || stmt_rawptr(slot^) == nil {
			return
		}
		if tv != nil && tv.enter_stmt != nil {
			ctrl := tv.enter_stmt(ctx, slot)
			if ctrl == .Stop {
				ctx.stopped = true
				return
			}
			if stmt_rawptr(slot^) == nil {
				return
			}
			if ctrl == .Skip_Children {
				if tv.leave_stmt != nil {
					tv.leave_stmt(ctx, slot)
				}
				return
			}
		}
		_visit_node(stmt_to_node(slot^), v, tv, ctx)
		if !ctx.stopped && tv != nil && tv.leave_stmt != nil {
			tv.leave_stmt(ctx, slot)
		}
	}
}

@(private = "file")
_visit_stmts :: proc(stmts: ^[]Stmt, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		if stmts == nil {
			return
		}
		_visit_stmts_offset(stmts^, ctx)
	} else {
		if stmts == nil || ctx.stopped {
			return
		}
		if tv != nil && tv.enter_stmts != nil {
			tv.enter_stmts(ctx, stmts)
			if ctx.stopped {
				return
			}
		}
		for i in 0 ..< len(stmts^) {
			_visit_stmt(&stmts^[i], v, tv, ctx)
			if ctx.stopped {
				return
			}
		}
		if !ctx.stopped && tv != nil && tv.leave_stmts != nil {
			tv.leave_stmts(ctx, stmts)
		}
	}
}

// =============================================================================
// Wrapper & Secondary Union Helpers
// =============================================================================

@(private = "file")
_visit_property_key :: proc(k: ^Property_Key, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if k == nil || ctx.stopped {
		return
	}
	if id, is_id := k^.(^Ident_Name); is_id {
		if id != nil {
			_visit_node(id, v, tv, ctx)
		}
		return
	}
	if priv, is_priv := k^.(^Private_Ident); is_priv {
		if priv != nil {
			_visit_node(priv, v, tv, ctx)
		}
		return
	}
	if expr, ok := property_key_as_expr(k^); ok {
		slot := expr
		_visit_expr(&slot, v, tv, ctx)
		if tv != nil {
			k^ = expr_to_property_key(slot)
		}
	}
}

@(private = "file")
_visit_argument :: proc(a: ^Argument, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if a == nil || ctx.stopped {
		return
	}
	if spread, is_spread := a^.(^Spread_Element); is_spread {
		if spread != nil {
			_visit_node(spread, v, tv, ctx)
		}
		return
	}
	if expr, ok := argument_as_expr(a^); ok {
		slot := expr
		_visit_expr(&slot, v, tv, ctx)
		if tv != nil {
			a^ = expr_to_argument(slot)
		}
	}
}

@(private = "file")
_visit_array_elem :: proc(e: ^Array_Elem, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if e == nil || ctx.stopped {
		return
	}
	if spread, is_spread := e^.(^Spread_Element); is_spread {
		if spread != nil {
			_visit_node(spread, v, tv, ctx)
		}
		return
	}
	if el, is_el := e^.(^Elision); is_el {
		if el != nil {
			_visit_node(el, v, tv, ctx)
		}
		return
	}
	if expr, ok := array_elem_as_expr(e^); ok {
		slot := expr
		_visit_expr(&slot, v, tv, ctx)
		if tv != nil {
			e^ = expr_to_array_elem(slot)
		}
	}
}

@(private = "file")
_visit_for_init :: proc(i: ^For_Init, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if i == nil || ctx.stopped {
		return
	}
	switch &x in i^ {
	case ^Variable_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Expr:
		_visit_expr(&x, v, tv, ctx)
	}
}

@(private = "file")
_visit_for_left :: proc(l: ^For_Left, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if l == nil || ctx.stopped {
		return
	}
	switch x in l^ {
	case ^Variable_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Assign_Target:
		_visit_node(assign_target_to_node(x), v, tv, ctx)
	}
}

@(private = "file")
_visit_export_default_decl_kind :: proc(
	d: ^Export_Default_Decl_Kind,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if d == nil || ctx.stopped {
		return
	}
	switch &x in d^ {
	case ^Function_Node:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Class_Node:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Interface_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Expr:
		_visit_expr(&x, v, tv, ctx)
	}
}

@(private = "file")
_visit_arrow_body :: proc(
	b: ^Arrow_Function_Body,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if b == nil || ctx.stopped {
		return
	}
	switch &x in b^ {
	case ^Function_Body:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Expr:
		_visit_expr(&x, v, tv, ctx)
	}
}

@(private = "file")
_visit_array_pattern_elem :: proc(
	e: Array_Pattern_Elem,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if ctx.stopped {
		return
	}
	switch x in e {
	case ^Elision:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Binding_Pattern:
		_visit_node(pattern_to_node(x), v, tv, ctx)
	}
}

@(private = "file")
_visit_assign_target_maybe_default :: proc(
	t: Assign_Target_Maybe_Default,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if ctx.stopped {
		return
	}
	switch x in t {
	case ^Assign_Target_With_Default:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Assign_Target:
		_visit_node(assign_target_to_node(x), v, tv, ctx)
	}
}

@(private = "file")
_visit_array_assign_target_elem :: proc(
	e: Array_Assign_Target_Elem,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if ctx.stopped {
		return
	}
	switch x in e {
	case ^Elision:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Assign_Target_With_Default:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case Assign_Target:
		_visit_node(assign_target_to_node(x), v, tv, ctx)
	}
}

@(private = "file")
_visit_ts_tuple_elem :: proc(e: Ts_Tuple_Elem, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if ctx.stopped {
		return
	}
	if opt, is_opt := e.(^Ts_Optional_Type); is_opt {
		if opt != nil {
			_visit_node(opt, v, tv, ctx)
		}
		return
	}
	if rest, is_rest := e.(^Ts_Rest_Type); is_rest {
		if rest != nil {
			_visit_node(rest, v, tv, ctx)
		}
		return
	}
	if t, ok := ts_tuple_elem_as_type(e); ok {
		_visit_node(ts_type_to_node(t), v, tv, ctx)
	}
}

@(private = "file")
_visit_jsx_element_name :: proc(name: Jsx_Element_Name, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if ctx.stopped {
		return
	}
	switch x in name {
	case Jsx_Identifier:
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Jsx_Namespaced_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Jsx_Member_Expression:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^This_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_jsx_member_expr_object :: proc(
	obj: Jsx_Member_Expression_Object,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if ctx.stopped {
		return
	}
	switch x in obj {
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Jsx_Member_Expression:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^This_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_jsx_attribute_item :: proc(
	item: ^Jsx_Attribute_Item,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	if item == nil || ctx.stopped {
		return
	}
	if item.kind == .Spread {
		if item.value.spread != nil {
			_visit_node(item.value.spread, v, tv, ctx)
		}
		return
	}
	if item.is_namespaced && item.name.namespaced != nil {
		_visit_node(item.name.namespaced, v, tv, ctx)
		if ctx.stopped {
			return
		}
	}
	switch item.kind {
	case .Boolean, .String, .Spread:
	case .Expr:
		if item.value.expr != nil {
			_visit_expr(&item.value.expr, v, tv, ctx)
		}
	case .Element:
		if item.value.element != nil {
			_visit_node(item.value.element, v, tv, ctx)
		}
	case .Fragment:
		if item.value.fragment != nil {
			_visit_node(item.value.fragment, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_jsx_child :: proc(child: ^Jsx_Child, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	if child == nil || ctx.stopped {
		return
	}
	switch child.kind {
	case .Text:
	case .Element:
		if child.payload.element != nil {
			_visit_node(child.payload.element, v, tv, ctx)
		}
	case .Fragment:
		if child.payload.fragment != nil {
			_visit_node(child.payload.fragment, v, tv, ctx)
		}
	case .Expression_Container:
		if child.payload.expr != nil {
			_visit_expr(&child.payload.expr, v, tv, ctx)
		}
	case .Spread_Child:
		if child.payload.spread != nil {
			_visit_node(child.payload.spread, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_object_property_kind :: proc(
	p: Object_Property_Kind,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in p {
	case ^Object_Property:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Object_Method_Property:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Spread_Element:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_chain_elem :: proc(c: Chain_Elem, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in c {
	case ^Call_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Non_Null_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Computed_Member_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Static_Member_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Private_Field_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_assign_target_property :: proc(
	p: Assign_Target_Property,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in p {
	case ^Assign_Target_Property_Ident:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Assign_Target_Property_Property:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_class_element :: proc(c: Class_Element, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in c {
	case ^Static_Block:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Method_Definition:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Property_Definition:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Accessor_Property:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Index_Signature:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_module_export_name :: proc(
	m: Module_Export_Name,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in m {
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^String_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_import_decl_spec :: proc(
	s: Import_Decl_Spec,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in s {
	case ^Import_Specifier:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Import_Default_Specifier:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Import_Namespace_Specifier:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_import_attribute_key :: proc(
	k: Import_Attribute_Key,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in k {
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^String_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_signature :: proc(s: Ts_Signature, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in s {
	case ^Ts_Index_Signature:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Property_Signature:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Call_Signature_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Construct_Signature_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Method_Signature:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_type_name :: proc(n: Ts_Type_Name, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in n {
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Qualified_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^This_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_type_query_expr_name :: proc(
	n: Ts_Type_Query_Expr_Name,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in n {
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Qualified_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^This_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Import_Type:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_import_type_qualifier :: proc(
	q: Ts_Import_Type_Qualifier,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in q {
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Import_Type_Qualified_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_type_predicate_name :: proc(
	n: Ts_Type_Predicate_Name,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in n {
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_This_Type:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_literal :: proc(l: Ts_Literal, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in l {
	case ^Boolean_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Numeric_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^BigInt_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^String_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Template_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Unary_Expr:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_enum_member_name :: proc(
	n: Ts_Enum_Member_Name,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in n {
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^String_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Template_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_module_decl_name :: proc(
	n: Ts_Module_Decl_Name,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in n {
	case ^Binding_Ident:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^String_Literal:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ident_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_module_decl_body :: proc(
	b: Ts_Module_Decl_Body,
	v: ^Visitor,
	tv: ^Traverse_Visitor,
	ctx: ^$C,
) {
	switch x in b {
	case ^Ts_Module_Declaration:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Module_Block:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

@(private = "file")
_visit_ts_module_ref :: proc(r: Ts_Module_Ref, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch x in r {
	case ^Ident_Ref:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_Qualified_Name:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	case ^Ts_External_Module_Reference:
		if x != nil {
			_visit_node(x, v, tv, ctx)
		}
	}
}

// =============================================================================
// Authoritative ECMAScript Evaluation-Order Child Traversal (All 179 JS/TS + 6 JSX + Host Kinds)
// =============================================================================

@(private = "file")
_walk_children :: proc(node: Ast_Node, v: ^Visitor, tv: ^Traverse_Visitor, ctx: ^$C) {
	switch n in node {
	// --- 1..=7: Root, Meta & Error Recovery ---
	case ^Program:
		if n.hashbang != nil {
			_visit_node(n.hashbang, v, tv, ctx)
		}
		for d in n.directives {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_stmts(&n.body, v, tv, ctx)
	case ^Hashbang:
	case ^Directive:
		if n.expression != nil {
			_visit_node(n.expression, v, tv, ctx)
		}
	case ^Invalid_Expr, ^Invalid_Stmt, ^Invalid_Binding, ^Invalid_Ts_Type, ^Host_Expr:

	// --- 8..=12: Identifiers ---
	case ^Ident_Name, ^Ident_Ref, ^Binding_Ident, ^Label_Ident, ^Private_Ident:

	// --- 13..=18: Literals ---
	case ^Boolean_Literal, ^Null_Literal, ^Numeric_Literal, ^BigInt_Literal, ^String_Literal, ^RegExp_Literal:

	// --- 19..=57: JS Exprs & Assign Targets ---
	case ^This_Expr, ^Super_Expr, ^Elision, ^Import_Meta, ^New_Target, ^Template_Element:
	case ^Array_Expr:
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.elements) {
				s := array_elem_span(n.elements[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_array_elem(&n.elements[i], nil, nil, ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.elements) {
				if ctx.stopped {
					return
				}
				_visit_array_elem(&n.elements[i], v, tv, ctx)
			}
		}
	case ^Object_Expr:
		when C == _Offset_Ctx {
			for p in n.properties {
				s := object_property_kind_span(p)
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_object_property_kind(p, nil, nil, ctx)
					}
				}
			}
		} else {
			for p in n.properties {
				if ctx.stopped {
					return
				}
				_visit_object_property_kind(p, v, tv, ctx)
			}
		}
	case ^Object_Property:
		if n.key != nil {
			_visit_property_key(&n.key, v, tv, ctx)
		} else {
			_visit_node(&n.ident_key, v, tv, ctx)
		}
		_visit_expr(&n.value, v, tv, ctx)
	case ^Object_Method_Property:
		_visit_property_key(&n.key, v, tv, ctx)
		if n.value != nil {
			_visit_node(n.value, v, tv, ctx)
		}
	case ^Template_Literal:
		// ECMAScript evaluation order: interleaved quasis[0], expressions[0], quasis[1], ...
		max_len := max(len(n.quasis), len(n.expressions))
		for i in 0 ..< max_len {
			if ctx.stopped {
				return
			}
			if i < len(n.quasis) {
				_visit_node(&n.quasis[i], v, tv, ctx)
			}
			if ctx.stopped {
				return
			}
			if i < len(n.expressions) {
				_visit_expr(&n.expressions[i], v, tv, ctx)
			}
		}
	case ^Tagged_Template_Expr:
		_visit_expr(&n.tag, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
		if n.quasi != nil {
			_visit_node(n.quasi, v, tv, ctx)
		}
	case ^Computed_Member_Expr:
		_visit_expr(&n.object, v, tv, ctx)
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Static_Member_Expr:
		_visit_expr(&n.object, v, tv, ctx)
		_visit_node(&n.property, v, tv, ctx)
	case ^Private_Field_Expr:
		_visit_expr(&n.object, v, tv, ctx)
		if n.field != nil {
			_visit_node(n.field, v, tv, ctx)
		}
	case ^Call_Expr:
		_visit_expr(&n.callee, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.arguments) {
				s := argument_span(n.arguments[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_argument(&n.arguments[i], nil, nil, ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.arguments) {
				if ctx.stopped {
					return
				}
				_visit_argument(&n.arguments[i], v, tv, ctx)
			}
		}
	case ^New_Expr:
		_visit_expr(&n.callee, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.arguments) {
				s := argument_span(n.arguments[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_argument(&n.arguments[i], nil, nil, ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.arguments) {
				if ctx.stopped {
					return
				}
				_visit_argument(&n.arguments[i], v, tv, ctx)
			}
		}
	case ^Spread_Element:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Update_Expr:
		_visit_node(simple_assign_target_to_node(n.argument), v, tv, ctx)
	case ^Unary_Expr:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Binary_Expr:
		_visit_expr(&n.left, v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
	case ^Private_In_Expr:
		if n.left != nil {
			_visit_node(n.left, v, tv, ctx)
		}
		_visit_expr(&n.right, v, tv, ctx)
	case ^Logical_Expr:
		_visit_expr(&n.left, v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
	case ^Conditional_Expr:
		_visit_expr(&n.test, v, tv, ctx)
		_visit_expr(&n.consequent, v, tv, ctx)
		_visit_expr(&n.alternate, v, tv, ctx)
	case ^Assignment_Expr:
		_visit_node(assign_target_to_node(n.left), v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
	case ^Sequence_Expr:
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.expressions) {
				s := expr_span(n.expressions[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_enter_matched_offset_node(expr_to_node(n.expressions[i]), ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.expressions) {
				if ctx.stopped {
					return
				}
				_visit_expr(&n.expressions[i], v, tv, ctx)
			}
		}
	case ^Await_Expr:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Chain_Expr:
		_visit_chain_elem(n.expression, v, tv, ctx)
	case ^Paren_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Yield_Expr:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Import_Expr:
		_visit_expr(&n.source, v, tv, ctx)
		_visit_expr(&n.options, v, tv, ctx)
	case ^Arrow_Function_Expr:
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
		_visit_arrow_body(&n.body, v, tv, ctx)
	case ^V8_Intrinsic_Expr:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		for i in 0 ..< len(n.arguments) {
			if ctx.stopped {
				return
			}
			_visit_argument(&n.arguments[i], v, tv, ctx)
		}
	case ^Array_Assign_Target:
		for e in n.elements {
			if ctx.stopped {
				return
			}
			_visit_array_assign_target_elem(e, v, tv, ctx)
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
	case ^Object_Assign_Target:
		for p in n.properties {
			if ctx.stopped {
				return
			}
			_visit_assign_target_property(p, v, tv, ctx)
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
	case ^Assign_Target_Rest:
		_visit_node(assign_target_to_node(n.target), v, tv, ctx)
	case ^Assign_Target_With_Default:
		_visit_node(assign_target_to_node(n.binding), v, tv, ctx)
		_visit_expr(&n.init, v, tv, ctx)
	case ^Assign_Target_Property_Ident:
		if n.binding != nil {
			_visit_node(n.binding, v, tv, ctx)
		}
		_visit_expr(&n.init, v, tv, ctx)
	case ^Assign_Target_Property_Property:
		_visit_property_key(&n.name, v, tv, ctx)
		_visit_assign_target_maybe_default(n.binding, v, tv, ctx)

	// --- 58..=80: JS Stmts & Clauses ---
	case ^Block_Stmt:
		_visit_stmts(&n.body, v, tv, ctx)
	case ^Variable_Declaration:
		when C == _Offset_Ctx {
			for &d in n.declarations {
				if sp.is_valid(d.span) {
					if d.span.start > ctx.offset {
						break
					}
					if _span_matches_offset(d.span, ctx.offset, ctx.match_mode) {
						_enter_matched_offset_node(&d, ctx)
					}
				}
			}
		} else {
			for &d in n.declarations {
				if ctx.stopped {
					return
				}
				_visit_node(&d, v, tv, ctx)
			}
		}
	case ^Variable_Declarator:
		_visit_node(pattern_to_node(n.binding), v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
		_visit_expr(&n.init, v, tv, ctx)
	case ^Empty_Stmt, ^Debugger_Stmt:
	case ^Expr_Stmt:
		_visit_expr(&n.expression, v, tv, ctx)
	case ^If_Stmt:
		_visit_expr(&n.test, v, tv, ctx)
		_visit_stmt(&n.consequent, v, tv, ctx)
		_visit_stmt(&n.alternate, v, tv, ctx)
	case ^Do_While_Stmt:
		_visit_stmt(&n.body, v, tv, ctx)
		_visit_expr(&n.test, v, tv, ctx)
	case ^While_Stmt:
		_visit_expr(&n.test, v, tv, ctx)
		_visit_stmt(&n.body, v, tv, ctx)
	case ^For_Stmt:
		_visit_for_init(&n.init, v, tv, ctx)
		_visit_expr(&n.test, v, tv, ctx)
		_visit_expr(&n.update, v, tv, ctx)
		_visit_stmt(&n.body, v, tv, ctx)
	case ^For_In_Stmt:
		_visit_for_left(&n.left, v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
		_visit_stmt(&n.body, v, tv, ctx)
	case ^For_Of_Stmt:
		_visit_for_left(&n.left, v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
		_visit_stmt(&n.body, v, tv, ctx)
	case ^Continue_Stmt:
		if n.label != nil {
			_visit_node(n.label, v, tv, ctx)
		}
	case ^Break_Stmt:
		if n.label != nil {
			_visit_node(n.label, v, tv, ctx)
		}
	case ^Return_Stmt:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^With_Stmt:
		_visit_expr(&n.object, v, tv, ctx)
		_visit_stmt(&n.body, v, tv, ctx)
	case ^Switch_Stmt:
		_visit_expr(&n.discriminant, v, tv, ctx)
		when C == _Offset_Ctx {
			for c in n.cases {
				if c == nil {
					continue
				}
				if sp.is_valid(c.span) {
					if c.span.start > ctx.offset {
						break
					}
					if _span_matches_offset(c.span, ctx.offset, ctx.match_mode) {
						_enter_matched_offset_node(c, ctx)
					}
				}
			}
		} else {
			for c in n.cases {
				if ctx.stopped {
					return
				}
				if c != nil {
					_visit_node(c, v, tv, ctx)
				}
			}
		}
	case ^Switch_Case:
		_visit_expr(&n.test, v, tv, ctx)
		_visit_stmts(&n.consequent, v, tv, ctx)
	case ^Labeled_Stmt:
		if n.label != nil {
			_visit_node(n.label, v, tv, ctx)
		}
		_visit_stmt(&n.body, v, tv, ctx)
	case ^Throw_Stmt:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Try_Stmt:
		if n.block != nil {
			_visit_node(n.block, v, tv, ctx)
		}
		if n.handler != nil {
			_visit_node(n.handler, v, tv, ctx)
		}
		if n.finalizer != nil {
			_visit_node(n.finalizer, v, tv, ctx)
		}
	case ^Catch_Clause:
		if n.param != nil {
			_visit_node(n.param, v, tv, ctx)
		}
		if n.body != nil {
			_visit_node(n.body, v, tv, ctx)
		}
	case ^Catch_Param:
		_visit_node(pattern_to_node(n.pattern), v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}

	// --- 81..=85: Patterns ---
	case ^Assignment_Pattern:
		_visit_node(pattern_to_node(n.left), v, tv, ctx)
		_visit_expr(&n.right, v, tv, ctx)
	case ^Object_Pattern:
		for &p in n.properties {
			if ctx.stopped {
				return
			}
			_visit_node(&p, v, tv, ctx)
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
	case ^Binding_Property:
		if n.key != nil {
			_visit_property_key(&n.key, v, tv, ctx)
		} else {
			_visit_node(&n.ident_key, v, tv, ctx)
		}
		_visit_node(pattern_to_node(n.value), v, tv, ctx)
	case ^Array_Pattern:
		for e in n.elements {
			if ctx.stopped {
				return
			}
			_visit_array_pattern_elem(e, v, tv, ctx)
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
	case ^Binding_Rest_Element:
		_visit_node(pattern_to_node(n.argument), v, tv, ctx)

	// --- 86..=90: Functions ---
	case ^Function_Node:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.this_param != nil {
			_visit_node(n.this_param, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
		if n.body != nil {
			_visit_node(n.body, v, tv, ctx)
		}
	case ^Formal_Parameters:
		when C == _Offset_Ctx {
			for &p in n.items {
				if sp.is_valid(p.span) {
					if p.span.start > ctx.offset {
						break
					}
					if _span_matches_offset(p.span, ctx.offset, ctx.match_mode) {
						_enter_matched_offset_node(&p, ctx)
					}
				}
			}
		} else {
			for &p in n.items {
				if ctx.stopped {
					return
				}
				_visit_node(&p, v, tv, ctx)
			}
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
	case ^Formal_Parameter:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_node(pattern_to_node(n.pattern), v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
		_visit_expr(&n.initializer, v, tv, ctx)
	case ^Formal_Parameter_Rest:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		if n.rest != nil {
			_visit_node(n.rest, v, tv, ctx)
		}
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Function_Body:
		for d in n.directives {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_stmts(&n.statements, v, tv, ctx)

	// --- 91..=97: Classes & Decorators ---
	case ^Class_Node:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		_visit_expr(&n.super_class, v, tv, ctx)
		if n.super_type_arguments != nil {
			_visit_node(n.super_type_arguments, v, tv, ctx)
		}
		for imp in n.implements {
			if ctx.stopped {
				return
			}
			if imp != nil {
				_visit_node(imp, v, tv, ctx)
			}
		}
		if n.body != nil {
			_visit_node(n.body, v, tv, ctx)
		}
	case ^Class_Body:
		when C == _Offset_Ctx {
			for elem in n.body {
				s := class_element_span(elem)
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_class_element(elem, nil, nil, ctx)
					}
				}
			}
		} else {
			for elem in n.body {
				if ctx.stopped {
					return
				}
				_visit_class_element(elem, v, tv, ctx)
			}
		}
	case ^Method_Definition:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_property_key(&n.key, v, tv, ctx)
		if n.value != nil {
			_visit_node(n.value, v, tv, ctx)
		}
	case ^Property_Definition:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_property_key(&n.key, v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
		_visit_expr(&n.value, v, tv, ctx)
	case ^Accessor_Property:
		for d in n.decorators {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_property_key(&n.key, v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
		_visit_expr(&n.value, v, tv, ctx)
	case ^Static_Block:
		_visit_stmts(&n.body, v, tv, ctx)
	case ^Decorator:
		_visit_expr(&n.expression, v, tv, ctx)

	// --- 98..=109: ES Modules ---
	case ^Import_Declaration:
		for spec in n.specifiers {
			if ctx.stopped {
				return
			}
			_visit_import_decl_spec(spec, v, tv, ctx)
		}
		if n.source != nil {
			_visit_node(n.source, v, tv, ctx)
		}
		if n.with_clause != nil {
			_visit_node(n.with_clause, v, tv, ctx)
		}
	case ^Import_Specifier:
		_visit_module_export_name(n.imported, v, tv, ctx)
		if n.local != nil {
			_visit_node(n.local, v, tv, ctx)
		}
	case ^Import_Default_Specifier:
		if n.local != nil {
			_visit_node(n.local, v, tv, ctx)
		}
	case ^Import_Namespace_Specifier:
		if n.local != nil {
			_visit_node(n.local, v, tv, ctx)
		}
	case ^With_Clause:
		for entry in n.with_entries {
			if ctx.stopped {
				return
			}
			if entry != nil {
				_visit_node(entry, v, tv, ctx)
			}
		}
	case ^Import_Attribute:
		_visit_import_attribute_key(n.key, v, tv, ctx)
		if n.value != nil {
			_visit_node(n.value, v, tv, ctx)
		}
	case ^Export_Declaration:
		decl_stmt := decl_to_stmt(n.declaration)
		if decl_stmt != nil {
			_visit_node(stmt_to_node(decl_stmt), v, tv, ctx)
		}
	case ^Export_Named_Declaration:
		for spec in n.specifiers {
			if ctx.stopped {
				return
			}
			if spec != nil {
				_visit_node(spec, v, tv, ctx)
			}
		}
	case ^Export_From_Declaration:
		for spec in n.specifiers {
			if ctx.stopped {
				return
			}
			if spec != nil {
				_visit_node(spec, v, tv, ctx)
			}
		}
		if n.source != nil {
			_visit_node(n.source, v, tv, ctx)
		}
		if n.with_clause != nil {
			_visit_node(n.with_clause, v, tv, ctx)
		}
	case ^Export_Default_Declaration:
		_visit_export_default_decl_kind(&n.declaration, v, tv, ctx)
	case ^Export_All_Declaration:
		_visit_module_export_name(n.exported, v, tv, ctx)
		if n.source != nil {
			_visit_node(n.source, v, tv, ctx)
		}
		if n.with_clause != nil {
			_visit_node(n.with_clause, v, tv, ctx)
		}
	case ^Export_Specifier:
		_visit_module_export_name(n.local, v, tv, ctx)
		_visit_module_export_name(n.exported, v, tv, ctx)

	// --- 110..=129: TS Decls & Sigs ---
	case ^Ts_Enum_Declaration:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		if n.body != nil {
			_visit_node(n.body, v, tv, ctx)
		}
	case ^Ts_Enum_Body:
		when C == _Offset_Ctx {
			for m in n.members {
				if m == nil {
					continue
				}
				if sp.is_valid(m.span) {
					if m.span.start > ctx.offset {
						break
					}
					if _span_matches_offset(m.span, ctx.offset, ctx.match_mode) {
						_enter_matched_offset_node(m, ctx)
					}
				}
			}
		} else {
			for m in n.members {
				if ctx.stopped {
					return
				}
				if m != nil {
					_visit_node(m, v, tv, ctx)
				}
			}
		}
	case ^Ts_Enum_Member:
		_visit_ts_enum_member_name(n.name, v, tv, ctx)
		_visit_expr(&n.initializer, v, tv, ctx)
	case ^Ts_Type_Alias_Declaration:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Interface_Declaration:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		for ext in n.extends {
			if ctx.stopped {
				return
			}
			if ext != nil {
				_visit_node(ext, v, tv, ctx)
			}
		}
		if n.body != nil {
			_visit_node(n.body, v, tv, ctx)
		}
	case ^Ts_Interface_Body:
		when C == _Offset_Ctx {
			for sig in n.body {
				s := ts_signature_span(sig)
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_ts_signature(sig, nil, nil, ctx)
					}
				}
			}
		} else {
			for sig in n.body {
				if ctx.stopped {
					return
				}
				_visit_ts_signature(sig, v, tv, ctx)
			}
		}
	case ^Ts_Interface_Heritage:
		_visit_expr(&n.expression, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	case ^Ts_Class_Implements:
		_visit_ts_type_name(n.expression, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	case ^Ts_Module_Declaration:
		_visit_ts_module_decl_name(n.name, v, tv, ctx)
		_visit_ts_module_decl_body(n.body, v, tv, ctx)
		if n.attributes != nil {
			_visit_node(n.attributes, v, tv, ctx)
		}
	case ^Ts_Module_Block:
		for d in n.directives {
			if ctx.stopped {
				return
			}
			if d != nil {
				_visit_node(d, v, tv, ctx)
			}
		}
		_visit_stmts(&n.body, v, tv, ctx)
	case ^Ts_Import_Equals_Declaration:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		_visit_ts_module_ref(n.module_reference, v, tv, ctx)
	case ^Ts_External_Module_Reference:
		if n.expression != nil {
			_visit_node(n.expression, v, tv, ctx)
		}
	case ^Ts_Export_Assignment:
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Ts_Namespace_Export_Declaration:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
	case ^Ts_Property_Signature:
		if n.key != nil {
			_visit_property_key(&n.key, v, tv, ctx)
		} else {
			_visit_node(&n.ident_key, v, tv, ctx)
		}
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Index_Signature:
		for p in n.parameters {
			if ctx.stopped {
				return
			}
			if p != nil {
				_visit_node(p, v, tv, ctx)
			}
		}
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Index_Signature_Name:
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Call_Signature_Declaration:
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.this_param != nil {
			_visit_node(n.this_param, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
	case ^Ts_Method_Signature:
		_visit_property_key(&n.key, v, tv, ctx)
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.this_param != nil {
			_visit_node(n.this_param, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
	case ^Ts_Construct_Signature_Declaration:
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}

	// --- 130..=138: TS Exprs & Params ---
	case ^Ts_This_Parameter:
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Type_Parameter_Declaration:
		for &p in n.params {
			if ctx.stopped {
				return
			}
			_visit_node(&p, v, tv, ctx)
		}
	case ^Ts_Type_Parameter:
		if n.name != nil {
			_visit_node(n.name, v, tv, ctx)
		}
		_visit_node(ts_type_to_node(n.constraint), v, tv, ctx)
		_visit_node(ts_type_to_node(n.default_type), v, tv, ctx)
	case ^Ts_Type_Parameter_Instantiation:
		for t in n.params {
			if ctx.stopped {
				return
			}
			_visit_node(ts_type_to_node(t), v, tv, ctx)
		}
	case ^Ts_As_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Satisfies_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Type_Assertion:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Ts_Non_Null_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
	case ^Ts_Instantiation_Expr:
		_visit_expr(&n.expression, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}

	// --- 140..=153: TS Keyword Types ---
	case ^Ts_Any_Keyword,
	     ^Ts_BigInt_Keyword,
	     ^Ts_Boolean_Keyword,
	     ^Ts_Intrinsic_Keyword,
	     ^Ts_Never_Keyword,
	     ^Ts_Null_Keyword,
	     ^Ts_Number_Keyword,
	     ^Ts_Object_Keyword,
	     ^Ts_String_Keyword,
	     ^Ts_Symbol_Keyword,
	     ^Ts_This_Type,
	     ^Ts_Undefined_Keyword,
	     ^Ts_Unknown_Keyword,
	     ^Ts_Void_Keyword:

	// --- 154..=180: TS Compound, Named & JSDoc Types ---
	case ^Ts_Array_Type:
		_visit_node(ts_type_to_node(n.element_type), v, tv, ctx)
	case ^Ts_Conditional_Type:
		_visit_node(ts_type_to_node(n.check_type), v, tv, ctx)
		_visit_node(ts_type_to_node(n.extends_type), v, tv, ctx)
		_visit_node(ts_type_to_node(n.true_type), v, tv, ctx)
		_visit_node(ts_type_to_node(n.false_type), v, tv, ctx)
	case ^Ts_Constructor_Type:
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
	case ^Ts_Function_Type:
		if n.type_parameters != nil {
			_visit_node(n.type_parameters, v, tv, ctx)
		}
		if n.this_param != nil {
			_visit_node(n.this_param, v, tv, ctx)
		}
		if n.params != nil {
			_visit_node(n.params, v, tv, ctx)
		}
		if n.return_type != nil {
			_visit_node(ts_type_to_node(n.return_type), v, tv, ctx)
		}
	case ^Ts_Import_Type:
		if n.source != nil {
			_visit_node(n.source, v, tv, ctx)
		}
		if n.options != nil {
			_visit_node(n.options, v, tv, ctx)
		}
		_visit_ts_import_type_qualifier(n.qualifier, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	case ^Ts_Import_Type_Qualified_Name:
		_visit_ts_import_type_qualifier(n.left, v, tv, ctx)
		if n.right != nil {
			_visit_node(n.right, v, tv, ctx)
		}
	case ^Ts_Indexed_Access_Type:
		_visit_node(ts_type_to_node(n.object_type), v, tv, ctx)
		_visit_node(ts_type_to_node(n.index_type), v, tv, ctx)
	case ^Ts_Infer_Type:
		if n.type_parameter != nil {
			_visit_node(n.type_parameter, v, tv, ctx)
		}
	case ^Ts_Intersection_Type:
		for t in n.types {
			if ctx.stopped {
				return
			}
			_visit_node(ts_type_to_node(t), v, tv, ctx)
		}
	case ^Ts_Literal_Type:
		_visit_ts_literal(n.literal, v, tv, ctx)
	case ^Ts_Mapped_Type:
		if n.type_parameter != nil {
			_visit_node(n.type_parameter, v, tv, ctx)
		}
		_visit_node(ts_type_to_node(n.name_type), v, tv, ctx)
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Named_Tuple_Member:
		if n.label != nil {
			_visit_node(n.label, v, tv, ctx)
		}
		_visit_ts_tuple_elem(n.element_type, v, tv, ctx)
	case ^Ts_Optional_Type:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Rest_Type:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Parenthesized_Type:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Template_Literal_Type:
		// Interleaved evaluation order: quasis[0], types[0], quasis[1], ...
		max_len := max(len(n.quasis), len(n.types))
		for i in 0 ..< max_len {
			if ctx.stopped {
				return
			}
			if i < len(n.quasis) {
				_visit_node(&n.quasis[i], v, tv, ctx)
			}
			if ctx.stopped {
				return
			}
			if i < len(n.types) {
				_visit_node(ts_type_to_node(n.types[i]), v, tv, ctx)
			}
		}
	case ^Ts_Tuple_Type:
		for e in n.element_types {
			if ctx.stopped {
				return
			}
			_visit_ts_tuple_elem(e, v, tv, ctx)
		}
	case ^Ts_Type_Literal:
		when C == _Offset_Ctx {
			for m in n.members {
				s := ts_signature_span(m)
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_ts_signature(m, nil, nil, ctx)
					}
				}
			}
		} else {
			for m in n.members {
				if ctx.stopped {
					return
				}
				_visit_ts_signature(m, v, tv, ctx)
			}
		}
	case ^Ts_Type_Operator:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Ts_Type_Predicate:
		_visit_ts_type_predicate_name(n.parameter_name, v, tv, ctx)
		if n.type_annotation != nil {
			_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
		}
	case ^Ts_Type_Query:
		_visit_ts_type_query_expr_name(n.expr_name, v, tv, ctx)
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	case ^Ts_Type_Reference:
		if n.qualified != nil {
			_visit_node(n.qualified, v, tv, ctx)
		} else {
			_visit_node(&n.ident, v, tv, ctx)
		}
		if n.type_arguments != nil {
			_visit_node(n.type_arguments, v, tv, ctx)
		}
	case ^Ts_Qualified_Name:
		_visit_ts_type_name(n.left, v, tv, ctx)
		if n.right != nil {
			_visit_node(n.right, v, tv, ctx)
		}
	case ^Ts_Union_Type:
		for t in n.types {
			if ctx.stopped {
				return
			}
			_visit_node(ts_type_to_node(t), v, tv, ctx)
		}
	case ^Jsdoc_Nullable_Type:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Jsdoc_Non_Nullable_Type:
		_visit_node(ts_type_to_node(n.type_annotation), v, tv, ctx)
	case ^Jsdoc_Unknown_Type:

	// --- 196..=201: JSX / TSX Nodes ---
	case ^Jsx_Element:
		open := &n.opening_element
		when C == _Offset_Ctx {
			if _span_matches_offset(open.span, ctx.offset, ctx.match_mode) {
				_visit_jsx_element_name(open.name, nil, nil, ctx)
				if open.type_arguments != nil {
					_visit_node(open.type_arguments, nil, nil, ctx)
				}
				for i in 0 ..< len(open.attributes) {
					s := jsx_attribute_item_span(open.attributes[i])
					if sp.is_valid(s) {
						if s.start > ctx.offset {
							break
						}
						if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
							_visit_jsx_attribute_item(&open.attributes[i], nil, nil, ctx)
						}
					}
				}
			}
			for i in 0 ..< len(n.children) {
				s := jsx_child_span(n.children[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_jsx_child(&n.children[i], nil, nil, ctx)
					}
				}
			}
			if n.has_closing && _span_matches_offset(n.closing_element.span, ctx.offset, ctx.match_mode) {
				_visit_jsx_element_name(n.closing_element.name, nil, nil, ctx)
			}
		} else {
			_visit_jsx_element_name(open.name, v, tv, ctx)
			if open.type_arguments != nil {
				_visit_node(open.type_arguments, v, tv, ctx)
			}
			for i in 0 ..< len(open.attributes) {
				if ctx.stopped {
					return
				}
				_visit_jsx_attribute_item(&open.attributes[i], v, tv, ctx)
			}
			for i in 0 ..< len(n.children) {
				if ctx.stopped {
					return
				}
				_visit_jsx_child(&n.children[i], v, tv, ctx)
			}
			if n.has_closing {
				_visit_jsx_element_name(n.closing_element.name, v, tv, ctx)
			}
		}
	case ^Jsx_Fragment:
		when C == _Offset_Ctx {
			for i in 0 ..< len(n.children) {
				s := jsx_child_span(n.children[i])
				if sp.is_valid(s) {
					if s.start > ctx.offset {
						break
					}
					if _span_matches_offset(s, ctx.offset, ctx.match_mode) {
						_visit_jsx_child(&n.children[i], nil, nil, ctx)
					}
				}
			}
		} else {
			for i in 0 ..< len(n.children) {
				if ctx.stopped {
					return
				}
				_visit_jsx_child(&n.children[i], v, tv, ctx)
			}
		}
	case ^Jsx_Namespaced_Name:
	case ^Jsx_Member_Expression:
		_visit_jsx_member_expr_object(n.object, v, tv, ctx)
	case ^Jsx_Spread_Attribute:
		_visit_expr(&n.argument, v, tv, ctx)
	case ^Jsx_Spread_Child:
		_visit_expr(&n.expression, v, tv, ctx)
	}
}
