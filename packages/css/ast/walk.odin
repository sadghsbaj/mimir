#+vet explicit-allocators
package css_ast

import "core:mem"
import sp "mimir:span"

// Flow control returned from enter_node / visit_component_value visitor callbacks.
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

// Maximum call-stack recursion depth during AST traversal and offset lookups.
// Prevents stack overflow on deeply nested synthetic/malicious ASTs while left-leaning
// Supports_Binary / Container_Binary spines are walked iteratively with O(1) stack frames.
MAX_WALK_DEPTH :: 512

// Traversal state with zero-allocation 64-deep inline ancestor stack and dynamic overflow.
Walk_Ctx :: struct {
	user_data:          rawptr,
	allocator:          mem.Allocator,
	inline_ancestors:   [dynamic; 64]Css_Node,
	overflow_ancestors: [dynamic]Css_Node,
	depth:              int,
	stack_depth:        int,
	stopped:            bool,
}

// Initialize a Walk_Ctx with explicit allocator and optional user_data (zero eager heap allocations).
walk_ctx_init :: proc(ctx: ^Walk_Ctx, allocator: mem.Allocator, user_data: rawptr = nil) {
	ctx.user_data = user_data
	ctx.allocator = allocator
	clear(&ctx.inline_ancestors)
	ctx.overflow_ancestors = make([dynamic]Css_Node, 0, 0, allocator)
	ctx.depth = 0
	ctx.stack_depth = 0
	ctx.stopped = false
}

// Free any overflow ancestor buffer owned by ctx and reset ctx.
walk_ctx_destroy :: proc(ctx: ^Walk_Ctx) {
	delete(ctx.overflow_ancestors)
	ctx^ = {}
}

// Current ancestor depth above the active node (0 at Stylesheet root).
@(require_results)
walk_ctx_depth :: #force_inline proc "contextless" (ctx: ^Walk_Ctx) -> int {
	if ctx == nil {
		return 0
	}
	return ctx.depth
}

// Return the immediate parent of the currently visited node, or (nil, false) at root.
@(require_results)
walk_ctx_parent :: #force_inline proc "contextless" (ctx: ^Walk_Ctx) -> (Css_Node, bool) {
	return walk_ctx_ancestor(ctx, 0)
}

// Return the ancestor `levels_up` above the currently visited node (0 = parent, 1 = grandparent).
@(require_results)
walk_ctx_ancestor :: proc "contextless" (ctx: ^Walk_Ctx, levels_up: int) -> (Css_Node, bool) {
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

// Read-only CSS AST visitor.
// When `kind_filter` is non-empty and `visit_component_value == nil`, `walk_stylesheet` skips the
// entire stylesheet in O(1) if `(sheet.present_kinds & v.kind_filter) == {}`.
Visitor :: struct {
	kind_filter:           Css_Node_Kind_Set,
	enter_node:            proc(ctx: ^Walk_Ctx, node: Css_Node) -> Walk_Control,
	leave_node:            proc(ctx: ^Walk_Ctx, node: Css_Node),
	visit_component_value: proc(ctx: ^Walk_Ctx, cv: ^Component_Value) -> Walk_Control,
}

// =============================================================================
// Public Walk Entrypoints
// =============================================================================

walk_stylesheet :: proc(sheet: ^Stylesheet, v: ^Visitor, ctx: ^Walk_Ctx) {
	if sheet == nil || v == nil || ctx == nil {
		return
	}
	if v.kind_filter != {} && v.visit_component_value == nil && (sheet.present_kinds & v.kind_filter) == {} {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_node(sheet, v, ctx)
}

walk_node :: proc(node: Css_Node, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil || node_rawptr(node) == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_node(node, v, ctx)
}

walk_block_item :: proc(item: Block_Item, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := block_item_to_node(item)
	if node == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_node(node, v, ctx)
}

walk_selector :: proc(sel: ^Complex_Selector, v: ^Visitor, ctx: ^Walk_Ctx) {
	if sel == nil || v == nil || ctx == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_node(sel, v, ctx)
}

walk_sub_selector :: proc(sub: Sub_Selector, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	node := sub_selector_to_node(sub)
	if node == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_node(node, v, ctx)
}

walk_component_value :: proc(cv: ^Component_Value, v: ^Visitor, ctx: ^Walk_Ctx) {
	if cv == nil || v == nil || ctx == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_component_value(cv, v, ctx)
}

walk_component_values :: proc(values: []Component_Value, v: ^Visitor, ctx: ^Walk_Ctx) {
	if v == nil || ctx == nil {
		return
	}
	ctx.stack_depth = 0
	ctx.stopped = false
	_visit_component_values(values, v, ctx)
}

// =============================================================================
// O(log N_siblings + depth) Span-Pruned Cursor Lookup
// =============================================================================

@(private = "file")
_Offset_Ctx :: struct {
	offset:        u32,
	match_mode:    Span_Match_Mode,
	best:          Css_Node,
	best_depth:    int,
	depth:         int,
	stack_depth:   int,
	stopped:       bool,
	out_ancestors: ^[dynamic]Css_Node,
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
_record_offset_ancestors :: proc(out: ^[dynamic]Css_Node, wctx: ^Walk_Ctx) {
	clear(out)
	if len(wctx.inline_ancestors) > 0 {
		_, _ = append(out, ..wctx.inline_ancestors[:])
	}
	if len(wctx.overflow_ancestors) > 0 {
		_, _ = append(out, ..wctx.overflow_ancestors[:])
	}
}

@(private = "file")
_enter_matched_offset_node :: proc(node: Css_Node, ctx: ^_Offset_Ctx) {
	depth := ctx.depth
	if depth > ctx.best_depth {
		ctx.best = node
		ctx.best_depth = depth
		if ctx.out_ancestors != nil {
			_record_offset_ancestors(ctx.out_ancestors, ctx.walk_ctx)
		}
	}
	if ctx.stack_depth >= MAX_WALK_DEPTH {
		return
	}
	ctx.stack_depth += 1
	if ctx.walk_ctx != nil {
		_push_ancestor(ctx.walk_ctx, node)
	}
	ctx.depth += 1
	_walk_children(node, nil, ctx)
	ctx.depth -= 1
	if ctx.walk_ctx != nil {
		_pop_ancestor(ctx.walk_ctx)
	}
	ctx.stack_depth -= 1
}

@(private = "file")
_visit_block_items_offset :: proc(list: []Block_Item, ctx: ^_Offset_Ctx) {
	n := len(list)
	if n == 0 {
		return
	}
	offset := ctx.offset
	mode := ctx.match_mode

	if n <= 4 {
		for i in 0 ..< n {
			s := block_item_span(list[i])
			if !sp.is_valid(s) {
				continue
			}
			if s.start > offset {
				break
			}
			if _span_matches_offset(s, offset, mode) {
				_enter_matched_offset_node(block_item_to_node(list[i]), ctx)
			}
		}
		return
	}

	// Binary search for the first index `hi` with span.start > offset.
	// If any probed item has an invalid/SPAN_NONE span (partial/synthetic AST),
	// fall back to a linear scan so no valid item is skipped.
	lo_b := 0
	hi_b := n
	saw_invalid := false
	for lo_b < hi_b {
		mid := lo_b + (hi_b - lo_b) >> 1
		s := block_item_span(list[mid])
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
			s := block_item_span(list[i])
			if _span_matches_offset(s, offset, mode) {
				_enter_matched_offset_node(block_item_to_node(list[i]), ctx)
			}
		}
		return
	}

	hi := lo_b
	if hi == 0 {
		return
	}
	first := hi - 1
	if !_span_matches_offset(block_item_span(list[first]), offset, mode) {
		return
	}
	for first > 0 && _span_matches_offset(block_item_span(list[first - 1]), offset, mode) {
		first -= 1
	}
	for i in first ..< hi {
		_enter_matched_offset_node(block_item_to_node(list[i]), ctx)
	}
}

@(private = "file")
_node_at_offset_with_ancestors :: proc(
	sheet: ^Stylesheet,
	offset: u32,
	match_mode: Span_Match_Mode,
	out_ancestors: ^[dynamic]Css_Node,
) -> (
	node: Css_Node,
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
	wctx.stack_depth = 0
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
	_enter_matched_offset_node(sheet, &octx)
	return octx.best, octx.best_depth >= 0
}

// Locate the deepest CSS AST node whose span contains `offset`, using O(log N) binary search
// over ordered Block_Item lists and span-based subtree pruning in O(log N_siblings + depth).
// When `out_ancestors` is non-nil, populates it with the ancestor chain from Stylesheet down to node's parent.
@(require_results)
node_at_offset :: proc(
	sheet: ^Stylesheet,
	offset: u32,
	match_mode: Span_Match_Mode = .Inclusive_End,
	out_ancestors: ^[dynamic]Css_Node = nil,
) -> (
	node: Css_Node,
	ok: bool,
) {
	if out_ancestors != nil {
		clear(out_ancestors)
	}
	if sheet == nil || !_span_matches_offset(sheet.span, offset, match_mode) {
		return nil, false
	}
	if out_ancestors != nil {
		return _node_at_offset_with_ancestors(sheet, offset, match_mode, out_ancestors)
	}

	octx := _Offset_Ctx{
		offset     = offset,
		match_mode = match_mode,
		best_depth = -1,
	}
	_enter_matched_offset_node(sheet, &octx)
	return octx.best, octx.best_depth >= 0
}

// =============================================================================
// Internal Stack & Dispatch Helpers
// =============================================================================

@(private = "file")
_push_ancestor :: proc(ctx: ^Walk_Ctx, node: Css_Node) {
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
_visit_node :: proc(node: Css_Node, v: ^Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		if node_rawptr(node) == nil {
			return
		}
		if !_span_matches_offset(node_span(node), ctx.offset, ctx.match_mode) {
			return
		}
		_enter_matched_offset_node(node, ctx)
	} else {
		if ctx.stopped || node_rawptr(node) == nil {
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
		if ctrl == .Continue && ctx.stack_depth < MAX_WALK_DEPTH {
			ctx.stack_depth += 1
			_push_ancestor(ctx, node)
			_walk_children(node, v, ctx)
			_pop_ancestor(ctx)
			ctx.stack_depth -= 1
		}
		if !ctx.stopped && matches && v.leave_node != nil {
			v.leave_node(ctx, node)
		}
	}
}

@(private = "file")
_visit_block_items :: proc(items: []Block_Item, v: ^Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		_visit_block_items_offset(items, ctx)
	} else {
		for item in items {
			if ctx.stopped {
				return
			}
			_visit_node(block_item_to_node(item), v, ctx)
		}
	}
}

@(private = "file")
_visit_declarations :: proc(decls: []^Declaration, v: ^Visitor, ctx: ^$C) {
	for d in decls {
		if ctx.stopped {
			return
		}
		if d != nil {
			_visit_node(d, v, ctx)
		}
	}
}

@(private = "file")
_visit_selectors :: proc(sels: []Complex_Selector, v: ^Visitor, ctx: ^$C) {
	for i in 0 ..< len(sels) {
		if ctx.stopped {
			return
		}
		_visit_node(&sels[i], v, ctx)
	}
}

@(private = "file")
_visit_pseudo_arg :: proc(arg: ^Pseudo_Arg, v: ^Visitor, ctx: ^$C) {
	if arg == nil || ctx.stopped {
		return
	}
	when C == _Offset_Ctx {
		if sp.is_valid(arg.span) && !_span_matches_offset(arg.span, ctx.offset, ctx.match_mode) {
			return
		}
	}
	switch arg.form {
	case .None:
	case .Selector_List:
		_visit_selectors(arg.data.selectors, v, ctx)
	case .Nth:
		if arg.data.nth != nil {
			_visit_node(arg.data.nth, v, ctx)
		}
	case .Values:
		_visit_component_values(arg.data.values, v, ctx)
	}
}

@(private = "file")
_visit_component_value :: proc(cv: ^Component_Value, v: ^Visitor, ctx: ^$C) {
	if cv == nil || ctx.stopped {
		return
	}
	when C == _Offset_Ctx {
		if !_span_matches_offset(cv.span, ctx.offset, ctx.match_mode) {
			return
		}
		#partial switch cv.kind {
		case .Function:
			if cv.payload.func != nil {
				_visit_node(cv.payload.func, v, ctx)
			}
		case .Simple_Block:
			if cv.payload.block != nil {
				_visit_node(cv.payload.block, v, ctx)
			}
		case .If_Function:
			if cv.payload.if_fn != nil {
				_visit_node(cv.payload.if_fn, v, ctx)
			}
		case .Attr_Function:
			if cv.payload.attr_fn != nil {
				_visit_node(cv.payload.attr_fn, v, ctx)
			}
		}
	} else {
		ctrl := Walk_Control.Continue
		if v != nil && v.visit_component_value != nil {
			ctrl = v.visit_component_value(ctx, cv)
			if ctrl == .Stop {
				ctx.stopped = true
				return
			}
			if ctrl == .Skip_Children {
				return
			}
		}
		#partial switch cv.kind {
		case .Function:
			if cv.payload.func != nil {
				_visit_node(cv.payload.func, v, ctx)
			}
		case .Simple_Block:
			if cv.payload.block != nil {
				_visit_node(cv.payload.block, v, ctx)
			}
		case .If_Function:
			if cv.payload.if_fn != nil {
				_visit_node(cv.payload.if_fn, v, ctx)
			}
		case .Attr_Function:
			if cv.payload.attr_fn != nil {
				_visit_node(cv.payload.attr_fn, v, ctx)
			}
		}
	}
}

@(private = "file")
_visit_component_values :: proc(values: []Component_Value, v: ^Visitor, ctx: ^$C) {
	for i in 0 ..< len(values) {
		if ctx.stopped {
			return
		}
		_visit_component_value(&values[i], v, ctx)
	}
}

// =============================================================================
// Exhaustive Child Dispatch Across All 64 Css_Node Variants
// =============================================================================

@(private = "file")
_walk_children :: proc(node: Css_Node, v: ^Visitor, ctx: ^$C) {
	switch n in node {
	case ^Stylesheet:
		_visit_block_items(n.items, v, ctx)

	case ^Style_Rule:
		_visit_selectors(n.selectors, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Nested_Declarations:
		_visit_declarations(n.declarations, v, ctx)

	case ^Declaration:
		_visit_component_values(n.values, v, ctx)

	case ^Empty_Stmt,
	     ^Bogus_Rule,
	     ^Bogus_Decl,
	     ^Bogus_Selector,
	     ^Bogus_Sub_Selector,
	     ^Bogus_At_Rule:

	// --- Value AST Nodes ---
	case ^Function_Value:
		_visit_component_values(n.args, v, ctx)

	case ^Simple_Block_Value:
		_visit_component_values(n.values, v, ctx)

	case ^If_Function_Value:
		for i in 0 ..< len(n.branches) {
			if ctx.stopped {
				return
			}
			br := &n.branches[i]
			when C == _Offset_Ctx {
				if sp.is_valid(br.span) && !_span_matches_offset(br.span, ctx.offset, ctx.match_mode) {
					continue
				}
			}
			_visit_component_values(br.test_values, v, ctx)
			_visit_component_values(br.result_values, v, ctx)
		}

	case ^Attr_Function_Value:
		_visit_component_values(n.type_values, v, ctx)
		_visit_component_values(n.fallback, v, ctx)

	// --- Selectors ---
	case ^Complex_Selector:
		for i in 0 ..< len(n.compounds) {
			if ctx.stopped {
				return
			}
			_visit_node(&n.compounds[i], v, ctx)
		}

	case ^Compound_Selector:
		if n.type_sel != nil {
			_visit_node(n.type_sel, v, ctx)
		}
		for sub in n.sub_selectors {
			if ctx.stopped {
				return
			}
			_visit_node(sub_selector_to_node(sub), v, ctx)
		}

	case ^Type_Selector,
	     ^Id_Selector,
	     ^Class_Selector,
	     ^Nesting_Selector,
	     ^Attr_Selector:

	case ^Nth_Selector:
		_visit_selectors(n.of_selectors, v, ctx)

	case ^Pseudo_Class_Selector:
		_visit_pseudo_arg(&n.arg, v, ctx)

	case ^Pseudo_Element_Selector:
		_visit_pseudo_arg(&n.arg, v, ctx)

	// --- Conditional / Grouping At-Rules ---
	case ^Media_Rule:
		_visit_component_values(n.prelude, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Supports_Rule:
		if supports_condition_rawptr(n.condition) != nil {
			_visit_node(supports_condition_to_node(n.condition), v, ctx)
		} else {
			_visit_component_values(n.prelude, v, ctx)
		}
		_visit_block_items(n.items, v, ctx)

	case ^Container_Rule:
		if container_condition_rawptr(n.condition) != nil {
			_visit_node(container_condition_to_node(n.condition), v, ctx)
		} else {
			_visit_component_values(n.query, v, ctx)
		}
		_visit_block_items(n.items, v, ctx)

	case ^Scope_Rule:
		_visit_selectors(n.from_selectors, v, ctx)
		_visit_selectors(n.to_selectors, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Starting_Style_Rule:
		_visit_block_items(n.items, v, ctx)

	case ^Layer_Block_Rule:
		_visit_block_items(n.items, v, ctx)

	case ^Document_Rule:
		_visit_component_values(n.prelude, v, ctx)
		_visit_block_items(n.items, v, ctx)

	// --- Statement, Descriptor, Modern & Dialect At-Rules ---
	case ^Layer_Statement_Rule,
	     ^Namespace_Rule,
	     ^Charset_Rule:

	case ^Import_Rule:
		if supports_condition_rawptr(n.supports_condition) != nil {
			_visit_node(supports_condition_to_node(n.supports_condition), v, ctx)
		} else {
			_visit_component_values(n.supports_values, v, ctx)
		}
		_visit_component_values(n.media_values, v, ctx)

	case ^Custom_Media_Rule:
		_visit_component_values(n.query, v, ctx)

	case ^Keyframes_Rule:
		for i in 0 ..< len(n.blocks) {
			if ctx.stopped {
				return
			}
			_visit_node(&n.blocks[i], v, ctx)
		}

	case ^Keyframe_Block:
		_visit_declarations(n.declarations, v, ctx)

	case ^Property_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Position_Try_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^View_Transition_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Font_Face_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Counter_Style_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Color_Profile_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Font_Palette_Values_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Font_Feature_Values_Rule:
		_visit_component_values(n.families, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Font_Feature_Block_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Page_Rule:
		_visit_component_values(n.prelude, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Page_Margin_Rule:
		_visit_block_items(n.items, v, ctx)

	case ^Viewport_Rule:
		_visit_declarations(n.declarations, v, ctx)

	case ^Function_Rule:
		for i in 0 ..< len(n.params) {
			if ctx.stopped {
				return
			}
			param := &n.params[i]
			when C == _Offset_Ctx {
				if sp.is_valid(param.span) && !_span_matches_offset(param.span, ctx.offset, ctx.match_mode) {
					continue
				}
			}
			_visit_component_values(param.type_values, v, ctx)
			_visit_component_values(param.default_value, v, ctx)
		}
		_visit_component_values(n.return_type, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Css_Module_Value_Rule:
		_visit_component_values(n.prelude, v, ctx)

	case ^Tailwind_At_Rule:
		_visit_component_values(n.prelude, v, ctx)
		_visit_block_items(n.items, v, ctx)

	case ^Unknown_At_Rule:
		_visit_component_values(n.prelude, v, ctx)
		_visit_block_items(n.items, v, ctx)
		_visit_component_values(n.raw_block, v, ctx)

	// --- Structured `@supports` & `@container` Condition Nodes ---
	case ^Supports_Not:
		_visit_node(supports_condition_to_node(n.inner), v, ctx)

	case ^Supports_Binary:
		_walk_supports_binary_spine(n, v, ctx)

	case ^Supports_Decl:
		if n.decl != nil {
			_visit_node(n.decl, v, ctx)
		}

	case ^Supports_Feature_Test:
		if n.selector != nil {
			_visit_node(n.selector, v, ctx)
		}
		_visit_component_values(n.values, v, ctx)

	case ^Container_Not:
		_visit_node(container_condition_to_node(n.inner), v, ctx)

	case ^Container_Binary:
		_walk_container_binary_spine(n, v, ctx)

	case ^Container_Size_Query:
		_visit_component_values(n.values, v, ctx)

	case ^Container_Style_Query:
		if n.decl != nil {
			_visit_node(n.decl, v, ctx)
		}
		_visit_component_values(n.values, v, ctx)

	case ^Container_Scroll_State_Query:
		_visit_component_values(n.values, v, ctx)

	case ^Container_Anchored_Query:
		_visit_component_values(n.values, v, ctx)
	}
}

// =============================================================================
// Iterative Left-Spine Traversal for Flat Supports_Binary / Container_Binary Chains
// =============================================================================

@(private = "file")
_walk_supports_binary_spine :: proc(n: ^Supports_Binary, v: ^Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		cur := n
		pushed := 0
		for {
			left_node := supports_condition_to_node(cur.left)
			right_node := supports_condition_to_node(cur.right)
			if left_bin, is_bin := left_node.(^Supports_Binary); is_bin && left_bin != nil {
				if _span_matches_offset(left_bin.span, ctx.offset, ctx.match_mode) {
					if ctx.depth > ctx.best_depth {
						ctx.best = left_bin
						ctx.best_depth = ctx.depth
						if ctx.out_ancestors != nil {
							_record_offset_ancestors(ctx.out_ancestors, ctx.walk_ctx)
						}
					}
					if ctx.walk_ctx != nil {
						_push_ancestor(ctx.walk_ctx, left_bin)
					}
					ctx.depth += 1
					pushed += 1
					cur = left_bin
					continue
				}
				_visit_node(right_node, v, ctx)
				break
			}
			_visit_node(left_node, v, ctx)
			_visit_node(right_node, v, ctx)
			break
		}
		for _ in 0 ..< pushed {
			ctx.depth -= 1
			if ctx.walk_ctx != nil {
				_pop_ancestor(ctx.walk_ctx)
			}
		}
	} else {
		Spine_Entry :: struct {
			node:    ^Supports_Binary,
			matched: bool,
		}
		inline_spine: [64]Spine_Entry = ---
		inline_len := 0
		overflow_spine: [dynamic]Spine_Entry
		if ctx.allocator.procedure != nil {
			overflow_spine.allocator = ctx.allocator
		}
		defer delete(overflow_spine)

		cur_left := n.left
		visit_leaf := true
		for !ctx.stopped {
			left_bin, is_bin := cur_left.(^Supports_Binary)
			if !is_bin || left_bin == nil {
				break
			}
			matches := v.kind_filter == {} || (.Supports_Binary in v.kind_filter)
			ctrl := Walk_Control.Continue
			if matches && v.enter_node != nil {
				ctrl = v.enter_node(ctx, left_bin)
				if ctrl == .Stop {
					ctx.stopped = true
					visit_leaf = false
					break
				}
			}
			if ctrl == .Skip_Children {
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, left_bin)
				}
				visit_leaf = false
				break
			}
			entry := Spine_Entry{node = left_bin, matched = matches}
			if len(overflow_spine) == 0 && inline_len < len(inline_spine) {
				inline_spine[inline_len] = entry
				inline_len += 1
			} else if ctx.allocator.procedure != nil {
				if _, err := append(&overflow_spine, entry); err != .None {
					if !ctx.stopped && matches && v.leave_node != nil {
						v.leave_node(ctx, left_bin)
					}
					visit_leaf = false
					break
				}
			} else {
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, left_bin)
				}
				visit_leaf = false
				break
			}
			_push_ancestor(ctx, left_bin)
			cur_left = left_bin.left
		}

		if !ctx.stopped && visit_leaf {
			_visit_node(supports_condition_to_node(cur_left), v, ctx)
		}

		for i := len(overflow_spine) - 1; i >= 0; i -= 1 {
			entry := overflow_spine[i]
			if !ctx.stopped {
				_visit_node(supports_condition_to_node(entry.node.right), v, ctx)
			}
			_pop_ancestor(ctx)
			if !ctx.stopped && entry.matched && v.leave_node != nil {
				v.leave_node(ctx, entry.node)
			}
		}
		for i := inline_len - 1; i >= 0; i -= 1 {
			entry := inline_spine[i]
			if !ctx.stopped {
				_visit_node(supports_condition_to_node(entry.node.right), v, ctx)
			}
			_pop_ancestor(ctx)
			if !ctx.stopped && entry.matched && v.leave_node != nil {
				v.leave_node(ctx, entry.node)
			}
		}

		if !ctx.stopped {
			_visit_node(supports_condition_to_node(n.right), v, ctx)
		}
	}
}

@(private = "file")
_walk_container_binary_spine :: proc(n: ^Container_Binary, v: ^Visitor, ctx: ^$C) {
	when C == _Offset_Ctx {
		cur := n
		pushed := 0
		for {
			left_node := container_condition_to_node(cur.left)
			right_node := container_condition_to_node(cur.right)
			if left_bin, is_bin := left_node.(^Container_Binary); is_bin && left_bin != nil {
				if _span_matches_offset(left_bin.span, ctx.offset, ctx.match_mode) {
					if ctx.depth > ctx.best_depth {
						ctx.best = left_bin
						ctx.best_depth = ctx.depth
						if ctx.out_ancestors != nil {
							_record_offset_ancestors(ctx.out_ancestors, ctx.walk_ctx)
						}
					}
					if ctx.walk_ctx != nil {
						_push_ancestor(ctx.walk_ctx, left_bin)
					}
					ctx.depth += 1
					pushed += 1
					cur = left_bin
					continue
				}
				_visit_node(right_node, v, ctx)
				break
			}
			_visit_node(left_node, v, ctx)
			_visit_node(right_node, v, ctx)
			break
		}
		for _ in 0 ..< pushed {
			ctx.depth -= 1
			if ctx.walk_ctx != nil {
				_pop_ancestor(ctx.walk_ctx)
			}
		}
	} else {
		Spine_Entry :: struct {
			node:    ^Container_Binary,
			matched: bool,
		}
		inline_spine: [64]Spine_Entry = ---
		inline_len := 0
		overflow_spine: [dynamic]Spine_Entry
		if ctx.allocator.procedure != nil {
			overflow_spine.allocator = ctx.allocator
		}
		defer delete(overflow_spine)

		cur_left := n.left
		visit_leaf := true
		for !ctx.stopped {
			left_bin, is_bin := cur_left.(^Container_Binary)
			if !is_bin || left_bin == nil {
				break
			}
			matches := v.kind_filter == {} || (.Container_Binary in v.kind_filter)
			ctrl := Walk_Control.Continue
			if matches && v.enter_node != nil {
				ctrl = v.enter_node(ctx, left_bin)
				if ctrl == .Stop {
					ctx.stopped = true
					visit_leaf = false
					break
				}
			}
			if ctrl == .Skip_Children {
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, left_bin)
				}
				visit_leaf = false
				break
			}
			entry := Spine_Entry{node = left_bin, matched = matches}
			if len(overflow_spine) == 0 && inline_len < len(inline_spine) {
				inline_spine[inline_len] = entry
				inline_len += 1
			} else if ctx.allocator.procedure != nil {
				if _, err := append(&overflow_spine, entry); err != .None {
					if !ctx.stopped && matches && v.leave_node != nil {
						v.leave_node(ctx, left_bin)
					}
					visit_leaf = false
					break
				}
			} else {
				if !ctx.stopped && matches && v.leave_node != nil {
					v.leave_node(ctx, left_bin)
				}
				visit_leaf = false
				break
			}
			_push_ancestor(ctx, left_bin)
			cur_left = left_bin.left
		}

		if !ctx.stopped && visit_leaf {
			_visit_node(container_condition_to_node(cur_left), v, ctx)
		}

		for i := len(overflow_spine) - 1; i >= 0; i -= 1 {
			entry := overflow_spine[i]
			if !ctx.stopped {
				_visit_node(container_condition_to_node(entry.node.right), v, ctx)
			}
			_pop_ancestor(ctx)
			if !ctx.stopped && entry.matched && v.leave_node != nil {
				v.leave_node(ctx, entry.node)
			}
		}
		for i := inline_len - 1; i >= 0; i -= 1 {
			entry := inline_spine[i]
			if !ctx.stopped {
				_visit_node(container_condition_to_node(entry.node.right), v, ctx)
			}
			_pop_ancestor(ctx)
			if !ctx.stopped && entry.matched && v.leave_node != nil {
				v.leave_node(ctx, entry.node)
			}
		}

		if !ctx.stopped {
			_visit_node(container_condition_to_node(n.right), v, ctx)
		}
	}
}
