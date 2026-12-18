#+vet explicit-allocators
package css_parser

import "core:slice"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"

// Inline stack buffer capacity for comment attachment records before spilling into the parse arena.
@(private = "file")
_INLINE_RECORDS :: 64

// Maximum AST walk depth during comment attachment (comments below this depth attach as .Inner).
@(private = "file")
_MAX_WALK_DEPTH :: u32(256)

@(private = "file")
_Comment_Record :: struct {
	node_ptr:    rawptr,
	comment_idx: u32,
	placement:   css_ast.Comment_Placement,
}

@(private = "file")
_Frame :: struct {
	node_ptr:      rawptr,
	node_id:       u32,
	cursor:        u32, // Next unassigned comment index in sheet.comments
	end:           u32, // Exclusive end comment index inside this frame
	next_start:    u32, // comments[cursor].span.start, or max(u32) when cursor == end
	preceding_ptr: rawptr,
	preceding_id:  u32,
	preceding_end: u32,
}

@(private = "file")
_Comment_Walker :: struct {
	comments:   []css_ast.Comment,
	records:    []_Comment_Record,
	record_len: int,
	depth:      u32,
}

// Convert collected lexer Css_Trivia_Comments into arena-allocated []css_ast.Comment.
@(private, require_results)
to_ast_comments :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	trivia: []css_lexer.Css_Trivia_Comment,
) -> (
	[]css_ast.Comment,
	bool,
) {
	if a == nil || len(trivia) == 0 {
		return nil, true
	}
	out, err := arena.alloc_slice(a, css_ast.Comment, len(trivia))
	if err != nil {
		return nil, false
	}

	text := sf.text if sf != nil else ""
	base := sf.desc.base_offset if sf != nil else 0
	bytes := transmute([]u8)text

	for tc, i in trivia {
		flags: css_ast.Comment_Flags
		if tc.preceded_by_newline {
			flags += {.Leading_Newline}
		}

		// Inspect comment content for /*! important */ and internal newlines.
		if local_content, ok := sp.unshift(tc.content_span, base); ok && sp.is_valid(local_content) && uint(local_content.end) <= uint(len(bytes)) {
			content := bytes[local_content.start:local_content.end]
			if tc.kind == .Block && len(content) > 0 && content[0] == '!' {
				flags += {.Is_Important}
			}
			for b in content {
				if b == '\n' || b == '\r' || b == '\f' {
					flags += {.Has_Newline}
					break
				}
			}
		}

		// Check if only horizontal whitespace precedes the next newline or EOF after the comment.
		if local_span, ok := sp.unshift(tc.span, base); ok && sp.is_valid(local_span) && uint(local_span.end) <= uint(len(bytes)) {
			pos := int(local_span.end)
			for pos < len(bytes) && (bytes[pos] == ' ' || bytes[pos] == '\t') {
				pos += 1
			}
			if pos >= len(bytes) || bytes[pos] == '\n' || bytes[pos] == '\r' || bytes[pos] == '\f' {
				flags += {.Trailing_Newline}
			}
		}

		out[i] = css_ast.Comment{
			span         = tc.span,
			content_span = tc.content_span,
			attached_to  = max(u32),
			kind         = .Block if tc.kind == .Block else .Line,
			flags        = flags,
		}
	}

	return out, true
}

// O(N + C) comment attachment pass building sheet.comments and sorted arena-backed sheet.comment_table.
// Returns false if an arena allocation failed (OOM).
attach_comments :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	sheet: ^css_ast.Stylesheet,
	trivia: []css_lexer.Css_Trivia_Comment,
) -> bool {
	if a == nil || sheet == nil {
		return true
	}

	if len(sheet.comments) == 0 && len(trivia) > 0 {
		converted, ok := to_ast_comments(a, sf, trivia)
		if !ok {
			sheet.comment_table = {}
			return false
		}
		sheet.comments = converted
	}

	n := len(sheet.comments)
	if n == 0 {
		sheet.comment_table = {}
		return true
	}

	// Fast path: empty stylesheet -> all comments are Inner on Stylesheet.
	if len(sheet.items) == 0 {
		entries, e_err := arena.alloc_slice(a, css_ast.Node_Comment_Entry, 1)
		indices, i_err := arena.alloc_slice(a, u32, n)
		if e_err != nil || i_err != nil {
			sheet.comment_table = {}
			return false
		}
		for i in 0 ..< n {
			indices[i] = u32(i)
			sheet.comments[i].attached_to = u32(sheet.id)
		}
		entries[0] = css_ast.Node_Comment_Entry{
			node_ptr = rawptr(sheet),
			inner    = css_ast.Comment_Range{start = 0, len = u32(n)},
		}
		sheet.comment_table = css_ast.Comment_Table{
			entries = entries,
			indices = indices,
		}
		return true
	}

	inline_records: [_INLINE_RECORDS]_Comment_Record = ---
	records: []_Comment_Record
	if n <= _INLINE_RECORDS {
		records = inline_records[:n]
	} else {
		var_records, r_err := arena.alloc_slice(a, _Comment_Record, n)
		if r_err != nil {
			sheet.comment_table = {}
			return false
		}
		records = var_records
	}

	w := _Comment_Walker{
		comments   = sheet.comments,
		records    = records,
		record_len = 0,
		depth      = 0,
	}

	root_frame := _Frame{
		node_ptr      = rawptr(sheet),
		node_id       = u32(sheet.id),
		cursor        = 0,
		end           = u32(n),
		next_start    = sheet.comments[0].span.start,
		preceding_ptr = nil,
		preceding_id  = max(u32),
		preceding_end = sheet.span.start if sp.is_valid(sheet.span) else 0,
	}

	_walk_css_node_children(&w, &root_frame, sheet)
	if root_frame.cursor < root_frame.end {
		_assign_gap(&w, root_frame.cursor, root_frame.end, &root_frame, nil, max(u32))
	}

	return _build_comment_table(a, sheet, w.records[:w.record_len])
}

// =============================================================================
// Table Compaction (Sort + Single-Pass CSR Build)
// =============================================================================

@(private = "file", require_results)
_record_less :: proc(a, b: _Comment_Record) -> bool {
	pa := uintptr(a.node_ptr)
	pb := uintptr(b.node_ptr)
	if pa != pb {
		return pa < pb
	}
	if a.placement != b.placement {
		return a.placement < b.placement
	}
	return a.comment_idx < b.comment_idx
}

@(private = "file", require_results)
_build_comment_table :: proc(a: ^arena.Arena, sheet: ^css_ast.Stylesheet, records: []_Comment_Record) -> bool {
	if len(records) == 0 {
		sheet.comment_table = {}
		return true
	}

	slice.sort_by(records, _record_less)

	unique_nodes := 0
	prev_ptr: rawptr = nil
	for rec in records {
		if rec.node_ptr != prev_ptr {
			unique_nodes += 1
			prev_ptr = rec.node_ptr
		}
	}

	entries, e_err := arena.alloc_slice(a, css_ast.Node_Comment_Entry, unique_nodes)
	indices, i_err := arena.alloc_slice(a, u32, len(records))
	if e_err != nil || i_err != nil {
		sheet.comment_table = {}
		return false
	}

	entry_idx := -1
	cur_ptr: rawptr = nil
	for rec, i in records {
		indices[i] = rec.comment_idx
		if rec.node_ptr != cur_ptr {
			entry_idx += 1
			cur_ptr = rec.node_ptr
			entries[entry_idx] = css_ast.Node_Comment_Entry{
				node_ptr = rec.node_ptr,
			}
		}
		entry := &entries[entry_idx]
		switch rec.placement {
		case .Leading:
			if entry.leading.len == 0 {
				entry.leading.start = u32(i)
			}
			entry.leading.len += 1
		case .Trailing:
			if entry.trailing.len == 0 {
				entry.trailing.start = u32(i)
			}
			entry.trailing.len += 1
		case .Inner:
			if entry.inner.len == 0 {
				entry.inner.start = u32(i)
			}
			entry.inner.len += 1
		}
	}

	sheet.comment_table = css_ast.Comment_Table{
		entries = entries,
		indices = indices,
	}
	return true
}

// =============================================================================
// Core Pruned-Frame Mechanics & Gap Assignment
// =============================================================================

@(private = "file")
_push_record :: #force_inline proc "contextless" (
	w: ^_Comment_Walker,
	node_ptr: rawptr,
	node_id: u32,
	placement: css_ast.Comment_Placement,
	comment_idx: u32,
) {
	if node_ptr == nil || w.record_len >= len(w.records) {
		return
	}
	w.records[w.record_len] = _Comment_Record{
		node_ptr    = node_ptr,
		comment_idx = comment_idx,
		placement   = placement,
	}
	w.record_len += 1
	if int(comment_idx) < len(w.comments) {
		w.comments[comment_idx].attached_to = node_id
	}
}

@(private = "file", require_results)
_next_comment_start :: #force_inline proc "contextless" (
	comments: []css_ast.Comment,
	cursor: u32,
	frame_end: u32,
) -> u32 {
	if cursor < frame_end {
		return comments[cursor].span.start
	}
	return max(u32)
}

@(private = "file", require_results)
_find_span_end :: proc "contextless" (
	comments: []css_ast.Comment,
	start: u32,
	frame_end: u32,
	span_end: u32,
) -> u32 {
	end := start
	if end >= frame_end || comments[end].span.start >= span_end {
		return end
	}

	linear_limit := min(end + 8, frame_end)
	end += 1
	for end < linear_limit && comments[end].span.start < span_end {
		end += 1
	}
	if end < linear_limit || end == frame_end {
		return end
	}
	if comments[frame_end - 1].span.start < span_end {
		return frame_end
	}

	jump := u32(8)
	for frame_end - end > jump && comments[end + jump].span.start < span_end {
		end += jump
		if jump <= (max(u32) >> 1) {
			jump <<= 1
		}
	}
	lo := end
	hi := frame_end if (frame_end - end <= jump) else (end + jump)
	for lo < hi {
		mid := lo + ((hi - lo) >> 1)
		if comments[mid].span.start < span_end {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

@(private = "file")
_assign_gap :: proc "contextless" (
	w: ^_Comment_Walker,
	range_start, range_end: u32,
	frame: ^_Frame,
	following_ptr: rawptr,
	following_id: u32,
) {
	if range_start >= range_end {
		return
	}

	// Trailing same-line comments right after preceding_ptr attach as .Trailing;
	// subsequent comments starting on a new line attach as .Leading to following_ptr.
	seen_newline := false
	for idx in range_start ..< range_end {
		c := w.comments[idx]
		if .Leading_Newline in c.flags {
			seen_newline = true
		}

		if frame.preceding_ptr != nil && following_ptr != nil {
			if !seen_newline {
				_push_record(w, frame.preceding_ptr, frame.preceding_id, .Trailing, idx)
				if .Trailing_Newline in c.flags {
					seen_newline = true
				}
			} else {
				_push_record(w, following_ptr, following_id, .Leading, idx)
			}
		} else if following_ptr != nil {
			_push_record(w, following_ptr, following_id, .Leading, idx)
		} else if frame.preceding_ptr != nil {
			_push_record(w, frame.preceding_ptr, frame.preceding_id, .Trailing, idx)
		} else {
			_push_record(w, frame.node_ptr, frame.node_id, .Inner, idx)
		}
	}
}

@(private = "file")
_advance_gap_before :: proc "contextless" (
	w: ^_Comment_Walker,
	frame: ^_Frame,
	target_start: u32,
	target_ptr: rawptr,
	target_id: u32,
) {
	before_start := frame.cursor
	for frame.cursor < frame.end {
		if w.comments[frame.cursor].span.end > target_start {
			break
		}
		frame.cursor += 1
	}
	if before_start < frame.cursor {
		_assign_gap(w, before_start, frame.cursor, frame, target_ptr, target_id)
	}
}

@(private = "file")
_enter_block_body :: proc "contextless" (w: ^_Comment_Walker, frame: ^_Frame, block_span: sp.Span) {
	if !sp.is_valid(block_span) || frame.cursor == frame.end {
		return
	}
	// Comments strictly before `{` attach to the preceding prelude/selector node.
	_advance_gap_before(w, frame, block_span.start, nil, max(u32))
	frame.next_start = _next_comment_start(w.comments, frame.cursor, frame.end)
	// Inside `{ ... }`, comments do not trail the outer prelude; reset preceding state.
	frame.preceding_ptr = nil
	frame.preceding_id = max(u32)
	frame.preceding_end = block_span.start
}

@(private = "file")
_visit_child :: proc(w: ^_Comment_Walker, frame: ^_Frame, child: css_ast.Css_Node) {
	if frame.cursor == frame.end {
		return
	}
	ptr := css_ast.node_rawptr(child)
	if ptr == nil {
		return
	}
	span := css_ast.node_span(child)
	if !sp.is_valid(span) {
		return
	}
	if span.start < frame.preceding_end {
		return
	}
	cid := u32(css_ast.node_id(child))
	if span.end <= frame.next_start {
		frame.preceding_ptr = ptr
		frame.preceding_id = cid
		frame.preceding_end = span.end
		return
	}

	_advance_gap_before(w, frame, span.start, ptr, cid)
	start := frame.cursor
	end := _find_span_end(w.comments, start, frame.end, span.end)
	frame.cursor = end
	frame.next_start = _next_comment_start(w.comments, end, frame.end)
	frame.preceding_ptr = ptr
	frame.preceding_id = cid
	frame.preceding_end = span.end
	if start == end {
		return
	}

	if w.depth >= _MAX_WALK_DEPTH {
		for idx in start ..< end {
			_push_record(w, ptr, cid, .Inner, idx)
		}
		return
	}

	w.depth += 1
	defer w.depth -= 1

	child_frame := _Frame{
		node_ptr      = ptr,
		node_id       = cid,
		cursor        = start,
		end           = end,
		next_start    = w.comments[start].span.start,
		preceding_ptr = nil,
		preceding_id  = max(u32),
		preceding_end = span.start,
	}
	_walk_css_node_children(w, &child_frame, child)
	if child_frame.cursor < child_frame.end {
		_assign_gap(w, child_frame.cursor, child_frame.end, &child_frame, nil, max(u32))
	}
}

@(private = "file")
_visit_block_items :: proc(w: ^_Comment_Walker, frame: ^_Frame, items: []css_ast.Block_Item) {
	for item in items {
		if frame.cursor == frame.end {
			return
		}
		_visit_child(w, frame, css_ast.block_item_to_node(item))
	}
}

@(private = "file")
_visit_declarations :: proc(w: ^_Comment_Walker, frame: ^_Frame, decls: []^css_ast.Declaration) {
	for d in decls {
		if frame.cursor == frame.end {
			return
		}
		if d != nil {
			_visit_child(w, frame, d)
		}
	}
}

@(private = "file")
_visit_selectors :: proc(w: ^_Comment_Walker, frame: ^_Frame, sels: []css_ast.Complex_Selector) {
	for i in 0 ..< len(sels) {
		if frame.cursor == frame.end {
			return
		}
		_visit_child(w, frame, &sels[i])
	}
}

@(private = "file")
_visit_component_values :: proc(w: ^_Comment_Walker, frame: ^_Frame, values: []css_ast.Component_Value) {
	for i in 0 ..< len(values) {
		if frame.cursor == frame.end {
			return
		}
		cv := &values[i]
		#partial switch cv.kind {
		case .Function:
			if cv.payload.func != nil {
				_visit_child(w, frame, cv.payload.func)
			}
		case .Simple_Block:
			if cv.payload.block != nil {
				_visit_child(w, frame, cv.payload.block)
			}
		case .If_Function:
			if cv.payload.if_fn != nil {
				_visit_child(w, frame, cv.payload.if_fn)
			}
		case .Attr_Function:
			if cv.payload.attr_fn != nil {
				_visit_child(w, frame, cv.payload.attr_fn)
			}
		}
	}
}

@(private = "file")
_visit_pseudo_arg :: proc(w: ^_Comment_Walker, frame: ^_Frame, arg: ^css_ast.Pseudo_Arg) {
	if arg == nil || frame.cursor == frame.end {
		return
	}
	switch arg.form {
	case .None:
	case .Selector_List:
		_visit_selectors(w, frame, arg.data.selectors)
	case .Nth:
		if arg.data.nth != nil {
			_visit_child(w, frame, arg.data.nth)
		}
	case .Values:
		_visit_component_values(w, frame, arg.data.values)
	}
}

// Exhaustive child walker across all 64 Css_Node variants in exact source order.
@(private = "file")
_walk_css_node_children :: proc(w: ^_Comment_Walker, frame: ^_Frame, node: css_ast.Css_Node) {
	switch n in node {
	case ^css_ast.Stylesheet:
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Style_Rule:
		_visit_selectors(w, frame, n.selectors)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Nested_Declarations:
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Declaration:
		_visit_component_values(w, frame, n.values)

	case ^css_ast.Empty_Stmt,
	     ^css_ast.Bogus_Rule,
	     ^css_ast.Bogus_Decl,
	     ^css_ast.Bogus_Selector,
	     ^css_ast.Bogus_Sub_Selector,
	     ^css_ast.Bogus_At_Rule:

	case ^css_ast.Function_Value:
		_visit_component_values(w, frame, n.args)

	case ^css_ast.Simple_Block_Value:
		_visit_component_values(w, frame, n.values)

	case ^css_ast.If_Function_Value:
		for i in 0 ..< len(n.branches) {
			if frame.cursor == frame.end {
				return
			}
			_visit_component_values(w, frame, n.branches[i].test_values)
			_visit_component_values(w, frame, n.branches[i].result_values)
		}

	case ^css_ast.Attr_Function_Value:
		_visit_component_values(w, frame, n.type_values)
		_visit_component_values(w, frame, n.fallback)

	case ^css_ast.Complex_Selector:
		for i in 0 ..< len(n.compounds) {
			if frame.cursor == frame.end {
				return
			}
			_visit_child(w, frame, &n.compounds[i])
		}

	case ^css_ast.Compound_Selector:
		if n.type_sel != nil {
			_visit_child(w, frame, n.type_sel)
		}
		for sub in n.sub_selectors {
			if frame.cursor == frame.end {
				return
			}
			_visit_child(w, frame, css_ast.sub_selector_to_node(sub))
		}

	case ^css_ast.Type_Selector,
	     ^css_ast.Id_Selector,
	     ^css_ast.Class_Selector,
	     ^css_ast.Nesting_Selector,
	     ^css_ast.Attr_Selector:

	case ^css_ast.Nth_Selector:
		_visit_selectors(w, frame, n.of_selectors)

	case ^css_ast.Pseudo_Class_Selector:
		_visit_pseudo_arg(w, frame, &n.arg)

	case ^css_ast.Pseudo_Element_Selector:
		_visit_pseudo_arg(w, frame, &n.arg)

	case ^css_ast.Media_Rule:
		_visit_component_values(w, frame, n.prelude)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Supports_Rule:
		if css_ast.supports_condition_rawptr(n.condition) != nil {
			_visit_child(w, frame, css_ast.supports_condition_to_node(n.condition))
		} else {
			_visit_component_values(w, frame, n.prelude)
		}
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Container_Rule:
		if css_ast.container_condition_rawptr(n.condition) != nil {
			_visit_child(w, frame, css_ast.container_condition_to_node(n.condition))
		} else {
			_visit_component_values(w, frame, n.query)
		}
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Scope_Rule:
		_visit_selectors(w, frame, n.from_selectors)
		_visit_selectors(w, frame, n.to_selectors)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Starting_Style_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Layer_Block_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Document_Rule:
		_visit_component_values(w, frame, n.prelude)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Layer_Statement_Rule,
	     ^css_ast.Namespace_Rule,
	     ^css_ast.Charset_Rule:

	case ^css_ast.Import_Rule:
		if css_ast.supports_condition_rawptr(n.supports_condition) != nil {
			_visit_child(w, frame, css_ast.supports_condition_to_node(n.supports_condition))
		} else {
			_visit_component_values(w, frame, n.supports_values)
		}
		_visit_component_values(w, frame, n.media_values)

	case ^css_ast.Custom_Media_Rule:
		_visit_component_values(w, frame, n.query)

	case ^css_ast.Keyframes_Rule:
		_enter_block_body(w, frame, n.block_span)
		for i in 0 ..< len(n.blocks) {
			if frame.cursor == frame.end {
				return
			}
			_visit_child(w, frame, &n.blocks[i])
		}

	case ^css_ast.Keyframe_Block:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Property_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Position_Try_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.View_Transition_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Font_Face_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Counter_Style_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Color_Profile_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Font_Palette_Values_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Font_Feature_Values_Rule:
		_visit_component_values(w, frame, n.families)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Font_Feature_Block_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Page_Rule:
		_visit_component_values(w, frame, n.prelude)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Page_Margin_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Viewport_Rule:
		_enter_block_body(w, frame, n.block_span)
		_visit_declarations(w, frame, n.declarations)

	case ^css_ast.Function_Rule:
		for i in 0 ..< len(n.params) {
			if frame.cursor == frame.end {
				return
			}
			_visit_component_values(w, frame, n.params[i].type_values)
			_visit_component_values(w, frame, n.params[i].default_value)
		}
		_visit_component_values(w, frame, n.return_type)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Css_Module_Value_Rule:
		_visit_component_values(w, frame, n.prelude)

	case ^css_ast.Tailwind_At_Rule:
		_visit_component_values(w, frame, n.prelude)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)

	case ^css_ast.Unknown_At_Rule:
		_visit_component_values(w, frame, n.prelude)
		_enter_block_body(w, frame, n.block_span)
		_visit_block_items(w, frame, n.items)
		_visit_component_values(w, frame, n.raw_block)

	case ^css_ast.Supports_Not:
		_visit_child(w, frame, css_ast.supports_condition_to_node(n.inner))

	case ^css_ast.Supports_Binary:
		_visit_child(w, frame, css_ast.supports_condition_to_node(n.left))
		_visit_child(w, frame, css_ast.supports_condition_to_node(n.right))

	case ^css_ast.Supports_Decl:
		if n.decl != nil {
			_visit_child(w, frame, n.decl)
		}

	case ^css_ast.Supports_Feature_Test:
		if n.selector != nil {
			_visit_child(w, frame, n.selector)
		}
		_visit_component_values(w, frame, n.values)

	case ^css_ast.Container_Not:
		_visit_child(w, frame, css_ast.container_condition_to_node(n.inner))

	case ^css_ast.Container_Binary:
		_visit_child(w, frame, css_ast.container_condition_to_node(n.left))
		_visit_child(w, frame, css_ast.container_condition_to_node(n.right))

	case ^css_ast.Container_Size_Query:
		_visit_component_values(w, frame, n.values)

	case ^css_ast.Container_Style_Query:
		if n.decl != nil {
			_visit_child(w, frame, n.decl)
		} else {
			_visit_component_values(w, frame, n.values)
		}

	case ^css_ast.Container_Scroll_State_Query:
		_visit_component_values(w, frame, n.values)

	case ^css_ast.Container_Anchored_Query:
		_visit_component_values(w, frame, n.values)
	}
}
