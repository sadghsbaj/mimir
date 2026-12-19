#+vet explicit-allocators
package parser

import "core:mem"
import "core:slice"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// Inline stack buffer capacity for comment records before spilling into the parse arena.
@(private = "file")
_INLINE_RECORDS :: 64

// Maximum AST recursion depth during comment attachment; comments below this depth fall back to .Dangling on the node.
// Kept at 256 so even AddressSanitizer stack instrumentation on large switch frames stays well within an 8 MiB stack.
@(private = "file")
_MAX_WALK_DEPTH :: u32(256)

@(private = "file")
_Comment_Record :: struct {
	node_ptr:    rawptr,
	comment_idx: u32,
	placement:   ast.Comment_Placement,
}

@(private = "file")
_Frame :: struct {
	node_ptr:      rawptr,
	node:          ast.Ast_Node,
	cursor:        u32, // Next unassigned comment index in prog.comments
	end:           u32, // Exclusive end comment index inside this frame
	next_start:    u32, // comments[cursor].span.start, or max(u32) when cursor == end
	preceding_ptr: rawptr,
	preceding_end: u32,
}

@(private = "file")
_Comment_Walker :: struct {
	comments:    []ast.Comment,
	text:        string,
	base_offset: u32,
	records:     []_Comment_Record,
	record_len:  int,
	depth:       u32,
	a:           ^arena.Arena,
	alloc:       mem.Allocator,
}

@(private = "file")
_Gap_Kind :: enum u8 {
	Whitespace      = 0,
	Same_Line_Comma = 1,
	Other           = 2,
}

// Build an arena-backed immutable ast.Comment_Table attaching prog.comments to AST nodes in prog.
// Populates prog.comment_table directly (entries sorted strictly ascending by uintptr(node_ptr)).
// Uses zero persistent maps or dynamic arrays in prog.comment_table.
attach_program_comments :: proc(a: ^arena.Arena, sf: ^source.Source_File, prog: ^ast.Program) {
	if prog == nil {
		return
	}
	n := len(prog.comments)
	if n == 0 {
		prog.comment_table = {}
		return
	}

	// Fast path: empty program (ignoring hashbang) -> all comments are Dangling on Program.
	if len(prog.body) == 0 && len(prog.directives) == 0 {
		entries, e_err := arena.alloc_slice(a, ast.Node_Comment_Entry, 1)
		indices, i_err := arena.alloc_slice(a, u32, n)
		if e_err != nil || i_err != nil {
			prog.comment_table = {}
			return
		}
		for i in 0 ..< n {
			indices[i] = u32(i)
		}
		entries[0] = ast.Node_Comment_Entry{
			node_ptr = rawptr(prog),
			dangling = ast.Comment_Range{start = 0, len = u32(n)},
		}
		prog.comment_table = ast.Comment_Table{
			entries = entries,
			indices = indices,
		}
		return
	}

	inline_records: [_INLINE_RECORDS]_Comment_Record = ---
	records: []_Comment_Record
	if n <= _INLINE_RECORDS {
		records = inline_records[:n]
	} else {
		var_records, r_err := arena.alloc_slice(a, _Comment_Record, n)
		if r_err != nil {
			prog.comment_table = {}
			return
		}
		records = var_records
	}

	w := _Comment_Walker{
		comments    = prog.comments,
		text        = sf.text if sf != nil else "",
		base_offset = sf.desc.base_offset if sf != nil else 0,
		records     = records,
		record_len  = 0,
		a           = a,
		alloc       = arena.allocator(a),
	}

	root_frame := _Frame{
		node_ptr      = rawptr(prog),
		node          = prog,
		cursor        = 0,
		end           = u32(n),
		next_start    = prog.comments[0].span.start,
		preceding_ptr = nil,
		preceding_end = prog.span.start if sp.is_valid(prog.span) else w.base_offset,
	}
	_walk_node_children(&w, &root_frame, prog)
	if root_frame.cursor < root_frame.end {
		_assign_gap(&w, root_frame.cursor, root_frame.end, &root_frame, nil, nil, 0)
	}

	_build_comment_table(a, prog, w.records[:w.record_len])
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

@(private = "file")
_build_comment_table :: proc(a: ^arena.Arena, prog: ^ast.Program, records: []_Comment_Record) {
	if len(records) == 0 {
		prog.comment_table = {}
		return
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

	entries, e_err := arena.alloc_slice(a, ast.Node_Comment_Entry, unique_nodes)
	indices, i_err := arena.alloc_slice(a, u32, len(records))
	if e_err != nil || i_err != nil {
		prog.comment_table = {}
		return
	}

	entry_idx := -1
	cur_ptr: rawptr = nil
	for rec, i in records {
		indices[i] = rec.comment_idx
		if rec.node_ptr != cur_ptr {
			entry_idx += 1
			cur_ptr = rec.node_ptr
			entries[entry_idx] = ast.Node_Comment_Entry{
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
		case .Dangling:
			if entry.dangling.len == 0 {
				entry.dangling.start = u32(i)
			}
			entry.dangling.len += 1
		}
	}

	prog.comment_table = ast.Comment_Table{
		entries = entries,
		indices = indices,
	}
}

// =============================================================================
// Core Pruned Frame Mechanics & Gap Attachment
// =============================================================================

@(private = "file")
_push_record :: #force_inline proc "contextless" (
	w: ^_Comment_Walker,
	node_ptr: rawptr,
	placement: ast.Comment_Placement,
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
}

@(private = "file", require_results)
_next_comment_start :: #force_inline proc "contextless" (
	comments: []ast.Comment,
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
	comments: []ast.Comment,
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
_advance_gap_before :: proc "contextless" (
	w: ^_Comment_Walker,
	frame: ^_Frame,
	target_start: u32,
	target_ptr: rawptr,
	target_node: ast.Ast_Node,
) {
	before_start := frame.cursor
	for frame.cursor < frame.end {
		if w.comments[frame.cursor].span.end > target_start {
			break
		}
		frame.cursor += 1
	}
	if before_start < frame.cursor {
		_assign_gap(w, before_start, frame.cursor, frame, target_ptr, target_node, target_start)
	}
}

@(private = "file")
_visit_child :: proc(w: ^_Comment_Walker, frame: ^_Frame, child: ast.Ast_Node) {
	if frame.cursor == frame.end {
		return
	}
	ptr := ast.node_rawptr(child)
	if ptr == nil {
		return
	}
	span := ast.node_span(child)
	if !sp.is_valid(span) {
		return
	}
	if span.start < frame.preceding_end {
		return
	}
	if span.end <= frame.next_start {
		frame.preceding_ptr = ptr
		frame.preceding_end = span.end
		return
	}

	_advance_gap_before(w, frame, span.start, ptr, child)
	start := frame.cursor
	end := _find_span_end(w.comments, start, frame.end, span.end)
	frame.cursor = end
	frame.next_start = _next_comment_start(w.comments, end, frame.end)
	frame.preceding_ptr = ptr
	frame.preceding_end = span.end
	if start == end {
		return
	}

	child_frame := _Frame{
		node_ptr      = ptr,
		node          = child,
		cursor        = start,
		end           = end,
		next_start    = w.comments[start].span.start,
		preceding_ptr = nil,
		preceding_end = span.start,
	}
	_walk_node_children(w, &child_frame, child)
	if child_frame.cursor < child_frame.end {
		_assign_gap(w, child_frame.cursor, child_frame.end, &child_frame, nil, nil, 0)
	}
}

@(private = "file")
_visit_decorator_before_stmt :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	dec: ^ast.Decorator,
	stmt_ptr: rawptr,
	stmt_node: ast.Ast_Node,
) {
	if dec == nil || frame.cursor == frame.end || !sp.is_valid(dec.span) {
		return
	}
	_advance_gap_before(w, frame, dec.span.start, stmt_ptr, stmt_node)
	start := frame.cursor
	end := _find_span_end(w.comments, start, frame.end, dec.span.end)
	frame.cursor = end
	frame.next_start = _next_comment_start(w.comments, end, frame.end)
	if start == end {
		return
	}

	dec_frame := _Frame{
		node_ptr      = rawptr(dec),
		node          = dec,
		cursor        = start,
		end           = end,
		next_start    = w.comments[start].span.start,
		preceding_ptr = nil,
		preceding_end = dec.span.start,
	}
	_walk_node_children(w, &dec_frame, dec)
	if dec_frame.cursor < dec_frame.end {
		_assign_gap(w, dec_frame.cursor, dec_frame.end, &dec_frame, nil, nil, 0)
	}
}

@(private = "file")
_visit_formal_parameters :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	params: ^ast.Formal_Parameters,
	this_param: ^ast.Ts_This_Parameter,
) {
	if params == nil {
		if this_param != nil {
			_visit_child(w, frame, this_param)
		}
		return
	}
	if this_param == nil {
		_visit_child(w, frame, params)
		return
	}
	if sp.is_valid(this_param.span) && sp.is_valid(params.span) && this_param.span.start < params.span.start {
		_visit_child(w, frame, this_param)
		_visit_child(w, frame, params)
		return
	}
	if frame.cursor == frame.end || !sp.is_valid(params.span) {
		return
	}
	if params.span.start < frame.preceding_end {
		return
	}
	ptr := rawptr(params)
	if params.span.end <= frame.next_start {
		frame.preceding_ptr = ptr
		frame.preceding_end = params.span.end
		return
	}

	_advance_gap_before(w, frame, params.span.start, ptr, params)
	start := frame.cursor
	end := _find_span_end(w.comments, start, frame.end, params.span.end)
	frame.cursor = end
	frame.next_start = _next_comment_start(w.comments, end, frame.end)
	frame.preceding_ptr = ptr
	frame.preceding_end = params.span.end
	if start == end {
		return
	}

	child_frame := _Frame{
		node_ptr      = ptr,
		node          = params,
		cursor        = start,
		end           = end,
		next_start    = w.comments[start].span.start,
		preceding_ptr = nil,
		preceding_end = params.span.start,
	}
	if w.depth < _MAX_WALK_DEPTH {
		w.depth += 1
		defer w.depth -= 1
		_visit_child(w, &child_frame, this_param)
		for p in params.items {
			if child_frame.cursor == child_frame.end {
				break
			}
			if p != nil {
				_visit_child(w, &child_frame, p)
			}
		}
		if params.rest != nil && child_frame.cursor < child_frame.end {
			_visit_child(w, &child_frame, params.rest)
		}
	}
	if child_frame.cursor < child_frame.end {
		_assign_gap(w, child_frame.cursor, child_frame.end, &child_frame, nil, nil, 0)
	}
}

@(private = "file")
_assign_gap :: proc "contextless" (
	w: ^_Comment_Walker,
	range_start, range_end: u32,
	frame: ^_Frame,
	following_ptr: rawptr,
	following_node: ast.Ast_Node,
	following_start: u32,
) {
	first_comment := int(range_start)
	last_comment := int(range_end) - 1

	follows_start := first_comment
	follows_end := first_comment
	if frame.preceding_ptr != nil {
		follows_start, follows_end = _follows_range(w, first_comment, last_comment, frame.preceding_end)
	}

	precedes_start := max(int)
	after_end := last_comment + 1
	if following_ptr != nil {
		precedes_start, after_end = _precedes_range(w, first_comment, last_comment, following_start)
	}

	trailing_end := 0
	if frame.preceding_ptr != nil && following_ptr != nil && precedes_start < follows_end {
		trailing_end = _trailing_prefix_end(w.comments, follows_start, after_end)
	}

	for idx in first_comment ..= last_comment {
		c := w.comments[idx]
		has_preceding := frame.preceding_ptr != nil && idx < follows_end
		has_following := following_ptr != nil && idx >= precedes_start

		// Applied /*@__PURE__*/ and /*#__NO_SIDE_EFFECTS__*/ annotations always lead
		// the call/new/function/arrow node they apply to.
		if has_following && (c.annotation == .Pure || c.annotation == .No_Side_Effects) {
			if target_ptr, applied := _resolve_annotation_target(following_node, c.annotation); applied {
				_push_record(w, target_ptr, .Leading, u32(idx))
				continue
			}
		}

		if has_preceding && has_following {
			if idx < trailing_end {
				_push_record(w, frame.preceding_ptr, .Trailing, u32(idx))
			} else {
				_push_record(w, following_ptr, .Leading, u32(idx))
			}
		} else if has_preceding {
			_push_record(w, frame.preceding_ptr, .Trailing, u32(idx))
		} else if has_following {
			_push_record(w, following_ptr, .Leading, u32(idx))
		} else {
			_push_record(w, frame.node_ptr, .Dangling, u32(idx))
		}
	}
}

// Resolve the target AST node for an applied @__PURE__ or @__NO_SIDE_EFFECTS__ annotation
// immediately preceding `node`. Returns (nil, false) if `node` does not carry the applied flag.
@(private = "file", require_results)
_resolve_annotation_target :: proc "contextless" (
	node: ast.Ast_Node,
	ann: ast.Comment_Annotation,
) -> (
	target: rawptr,
	applied: bool,
) {
	cur := node
	for cur != nil {
		switch ann {
		case .Pure:
			#partial switch n in cur {
			case ^ast.Call_Expr:
				if n == nil {
					return nil, false
				}
				if n.pure {
					return rawptr(n), true
				}
				cur = ast.expr_to_node(n.callee)
			case ^ast.New_Expr:
				if n == nil {
					return nil, false
				}
				if n.pure {
					return rawptr(n), true
				}
				return nil, false
			case ^ast.Expr_Stmt:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.expression)
			case ^ast.Paren_Expr:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.expression)
			case ^ast.Chain_Expr:
				if n == nil {
					return nil, false
				}
				cur = _chain_elem_to_node(n.expression)
			case ^ast.Static_Member_Expr:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.object)
			case ^ast.Computed_Member_Expr:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.object)
			case ^ast.Private_Field_Expr:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.object)
			case:
				return nil, false
			}
		case .No_Side_Effects:
			#partial switch n in cur {
			case ^ast.Function_Node:
				if n != nil && (.Pure in n.flags) {
					return rawptr(n), true
				}
				return nil, false
			case ^ast.Arrow_Function_Expr:
				if n != nil && (.Pure in n.flags) {
					return rawptr(n), true
				}
				return nil, false
			case ^ast.Expr_Stmt:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.expression)
			case ^ast.Paren_Expr:
				if n == nil {
					return nil, false
				}
				cur = ast.expr_to_node(n.expression)
			case ^ast.Export_Default_Declaration:
				if n == nil {
					return nil, false
				}
				cur = _export_default_decl_kind_to_node(n.declaration)
			case ^ast.Export_Declaration:
				if n == nil {
					return nil, false
				}
				cur = ast.stmt_to_node(ast.decl_to_stmt(n.declaration))
			case:
				return nil, false
			}
		case .None:
			return nil, false
		}
	}
	return nil, false
}

// Return (follows_start, follows_end) where follows_end is the exclusive end (<= last_comment + 1)
// of comments separated from preceding_end by only whitespace/comments, or also a single same-line comma
// (with optional closing parentheses before the comma when parens are omitted).
@(private = "file", require_results)
_follows_range :: proc "contextless" (
	w: ^_Comment_Walker,
	first_comment, last_comment: int,
	preceding_end: u32,
) -> (
	follows_start: int,
	follows_end: int,
) {
	if w.comments[first_comment].span.start < preceding_end {
		return first_comment, first_comment
	}
	follows_start = first_comment
	pos := preceding_end
	saw_comma := false
	follows_end = follows_start

	for idx in follows_start ..= last_comment {
		c := w.comments[idx]
		gap, ok := _source_slice(w.text, w.base_offset, pos, c.span.start)
		if !ok {
			return follows_start, follows_end
		}
		if saw_comma {
			if !_is_horizontal_whitespace_str(gap) {
				return follows_start, follows_end
			}
			follows_end = idx + 1
			if .Followed_By_Newline in c.flags {
				return follows_start, follows_end
			}
		} else {
			switch _classify_gap_before_comment(gap) {
			case .Whitespace:
				follows_end = idx + 1
			case .Same_Line_Comma:
				saw_comma = true
				follows_end = idx + 1
				if .Followed_By_Newline in c.flags {
					return follows_start, follows_end
				}
			case .Other:
				return follows_start, follows_end
			}
		}
		pos = c.span.end
	}
	return follows_start, follows_end
}

// Return (precedes_start, after_end) where precedes_start is the earliest index in
// [first_comment, last_comment + 1] separated from following_start by only whitespace and comments.
@(private = "file", require_results)
_precedes_range :: proc "contextless" (
	w: ^_Comment_Walker,
	first_comment, last_comment: int,
	following_start: u32,
) -> (
	precedes_start: int,
	after_end: int,
) {
	after_end = last_comment + 1
	pos := following_start
	precedes_start = after_end
	for precedes_start > first_comment {
		c := w.comments[precedes_start - 1]
		if c.span.end > pos {
			break
		}
		gap, ok := _source_slice(w.text, w.base_offset, c.span.end, pos)
		if !ok || !_is_whitespace_str(gap) {
			break
		}
		pos = c.span.start
		precedes_start -= 1
	}
	return precedes_start, after_end
}

// Return the exclusive end of the prefix of comments[range_start:range_end] that trails
// the preceding node: no comment from range_start through it is preceded by a newline,
// and some comment from it through range_end is followed by a newline.
@(private = "file", require_results)
_trailing_prefix_end :: proc "contextless" (
	comments: []ast.Comment,
	range_start, range_end: int,
) -> int {
	same_line_end := range_start
	for same_line_end < range_end && !(.Preceded_By_Newline in comments[same_line_end].flags) {
		same_line_end += 1
	}
	if same_line_end == range_start {
		return range_start
	}
	for i in same_line_end ..< range_end {
		if .Followed_By_Newline in comments[i].flags {
			return same_line_end
		}
	}
	end := same_line_end
	for end > range_start && !(.Followed_By_Newline in comments[end - 1].flags) {
		end -= 1
	}
	return end
}

// =============================================================================
// Source Text & Whitespace Classification Helpers
// =============================================================================

@(private = "file", require_results)
_source_slice :: #force_inline proc "contextless" (
	text: string,
	base_offset: u32,
	start, end: u32,
) -> (
	string,
	bool,
) {
	if start < base_offset || end < start {
		return "", false
	}
	lo := start - base_offset
	hi := end - base_offset
	if int(hi) > len(text) {
		return "", false
	}
	return text[lo:hi], true
}

@(private = "file", require_results)
_is_horizontal_whitespace_str :: proc "contextless" (s: string) -> bool {
	raw := transmute([]u8)s
	for i := 0; i < len(raw); {
		b := raw[i]
		if b < 0x80 {
			if b != ' ' && b != '\t' && b != '\v' && b != '\f' {
				return false
			}
			i += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if !syntax.is_white_space(r) {
				return false
			}
			i += w
		}
	}
	return true
}

@(private = "file", require_results)
_is_whitespace_str :: proc "contextless" (s: string) -> bool {
	raw := transmute([]u8)s
	for i := 0; i < len(raw); {
		b := raw[i]
		if b < 0x80 {
			if b != ' ' && b != '\t' && b != '\n' && b != '\r' && b != '\v' && b != '\f' {
				return false
			}
			i += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if !syntax.is_white_space(r) && !syntax.is_line_terminator(r) {
				return false
			}
			i += w
		}
	}
	return true
}

@(private = "file", require_results)
_classify_gap_before_comment :: proc "contextless" (s: string) -> _Gap_Kind {
	raw := transmute([]u8)s
	saw_paren := false
	for i := 0; i < len(raw); {
		b := raw[i]
		switch b {
		case ' ', '\t', '\n', '\r', '\v', '\f':
			i += 1
		case ')':
			saw_paren = true
			i += 1
		case ',':
			if _is_horizontal_whitespace_str(s[i + 1:]) {
				return .Same_Line_Comma
			}
			return .Other
		case:
			if b < 0x80 {
				return .Other
			}
			r, w := utf8.decode_rune_in_string(s[i:])
			if !syntax.is_white_space(r) && !syntax.is_line_terminator(r) {
				return .Other
			}
			i += w
		}
	}
	return .Other if saw_paren else .Whitespace
}

// Return decorators preceding a statement's span (e.g. `@dec export class C {}` when
// Export_Declaration.span starts at `export` rather than `@dec`).
@(private = "file", require_results)
_decorators_before_stmt :: proc "contextless" (stmt: ast.Stmt) -> []^ast.Decorator {
	cls: ^ast.Class_Node = nil
	#partial switch s in stmt {
	case ^ast.Export_Declaration:
		if s != nil {
			if c, ok := s.declaration.(^ast.Class_Node); ok {
				cls = c
			}
		}
	case ^ast.Export_Default_Declaration:
		if s != nil {
			if c, ok := s.declaration.(^ast.Class_Node); ok {
				cls = c
			}
		}
	}
	if cls == nil || len(cls.decorators) == 0 {
		return nil
	}
	stmt_span := ast.stmt_span(stmt)
	if !sp.is_valid(stmt_span) {
		return nil
	}
	count := 0
	for dec in cls.decorators {
		if dec != nil && sp.is_valid(dec.span) && dec.span.start < stmt_span.start {
			count += 1
		} else {
			break
		}
	}
	return cls.decorators[:count]
}

// =============================================================================
// Union Dispatch Helpers
// =============================================================================

@(private = "file")
_visit_expr :: #force_inline proc(w: ^_Comment_Walker, frame: ^_Frame, e: ast.Expr) {
	if frame.cursor == frame.end {
		return
	}
	if node := ast.expr_to_node(e); node != nil {
		_visit_child(w, frame, node)
	}
}

@(private = "file")
_visit_stmt :: proc(w: ^_Comment_Walker, frame: ^_Frame, s: ast.Stmt) {
	if frame.cursor == frame.end {
		return
	}
	node := ast.stmt_to_node(s)
	if node == nil {
		return
	}
	decs := _decorators_before_stmt(s)
	if len(decs) > 0 {
		stmt_ptr := ast.node_rawptr(node)
		for dec in decs {
			if frame.cursor == frame.end {
				break
			}
			_visit_decorator_before_stmt(w, frame, dec, stmt_ptr, node)
		}
	}
	_visit_child(w, frame, node)
}

@(private = "file")
_visit_stmts :: proc(w: ^_Comment_Walker, frame: ^_Frame, stmts: []ast.Stmt) {
	for s in stmts {
		if frame.cursor == frame.end {
			break
		}
		_visit_stmt(w, frame, s)
	}
}

@(private = "file")
_visit_ts_type :: #force_inline proc(w: ^_Comment_Walker, frame: ^_Frame, t: ast.Ts_Type) {
	if frame.cursor == frame.end {
		return
	}
	if node := ast.ts_type_to_node(t); node != nil {
		_visit_child(w, frame, node)
	}
}

@(private = "file")
_visit_binding_pattern :: #force_inline proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	p: ast.Binding_Pattern,
) {
	if frame.cursor == frame.end {
		return
	}
	if node := ast.pattern_to_node(p); node != nil {
		_visit_child(w, frame, node)
	}
}

@(private = "file")
_visit_assign_target :: #force_inline proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	a: ast.Assign_Target,
) {
	if frame.cursor == frame.end {
		return
	}
	if node := ast.assign_target_to_node(a); node != nil {
		_visit_child(w, frame, node)
	}
}

@(private = "file")
_visit_property_key :: proc(w: ^_Comment_Walker, frame: ^_Frame, k: ast.Property_Key) {
	if frame.cursor == frame.end {
		return
	}
	switch x in k {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Private_Ident:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Expr:
		_visit_expr(w, frame, x)
	}
}

@(private = "file")
_visit_argument :: proc(w: ^_Comment_Walker, frame: ^_Frame, a: ast.Argument) {
	if frame.cursor == frame.end {
		return
	}
	switch x in a {
	case ^ast.Spread_Element:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Expr:
		_visit_expr(w, frame, x)
	}
}

@(private = "file")
_visit_array_elem :: proc(w: ^_Comment_Walker, frame: ^_Frame, e: ast.Array_Elem) {
	if frame.cursor == frame.end {
		return
	}
	switch x in e {
	case ^ast.Spread_Element:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Elision:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Expr:
		_visit_expr(w, frame, x)
	}
}

@(private = "file")
_visit_for_init :: proc(w: ^_Comment_Walker, frame: ^_Frame, init: ast.For_Init) {
	if frame.cursor == frame.end {
		return
	}
	switch x in init {
	case ^ast.Variable_Declaration:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Expr:
		_visit_expr(w, frame, x)
	}
}

@(private = "file")
_visit_for_left :: proc(w: ^_Comment_Walker, frame: ^_Frame, left: ast.For_Left) {
	if frame.cursor == frame.end {
		return
	}
	switch x in left {
	case ^ast.Variable_Declaration:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Assign_Target:
		_visit_assign_target(w, frame, x)
	}
}

@(private = "file", require_results)
_export_default_decl_kind_to_node :: proc "contextless" (
	d: ast.Export_Default_Decl_Kind,
) -> ast.Ast_Node {
	switch x in d {
	case ^ast.Function_Node:
		return x if x != nil else nil
	case ^ast.Class_Node:
		return x if x != nil else nil
	case ^ast.Ts_Interface_Declaration:
		return x if x != nil else nil
	case ast.Expr:
		return ast.expr_to_node(x)
	}
	return nil
}

@(private = "file")
_visit_arrow_body :: proc(w: ^_Comment_Walker, frame: ^_Frame, b: ast.Arrow_Function_Body) {
	if frame.cursor == frame.end {
		return
	}
	switch x in b {
	case ^ast.Function_Body:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Expr:
		_visit_expr(w, frame, x)
	}
}

@(private = "file")
_visit_array_pattern_elem :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	e: ast.Array_Pattern_Elem,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in e {
	case ^ast.Elision:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Binding_Pattern:
		_visit_binding_pattern(w, frame, x)
	}
}

@(private = "file")
_visit_assign_target_maybe_default :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	t: ast.Assign_Target_Maybe_Default,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in t {
	case ^ast.Assign_Target_With_Default:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Assign_Target:
		_visit_assign_target(w, frame, x)
	}
}

@(private = "file")
_visit_array_assign_target_elem :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	e: ast.Array_Assign_Target_Elem,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in e {
	case ^ast.Elision:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Assign_Target_With_Default:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Assign_Target:
		_visit_assign_target(w, frame, x)
	}
}

@(private = "file")
_visit_ts_tuple_elem :: proc(w: ^_Comment_Walker, frame: ^_Frame, e: ast.Ts_Tuple_Elem) {
	if frame.cursor == frame.end {
		return
	}
	switch x in e {
	case ^ast.Ts_Optional_Type:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Rest_Type:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ast.Ts_Type:
		_visit_ts_type(w, frame, x)
	}
}

@(private = "file")
_visit_object_property_kind :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	p: ast.Object_Property_Kind,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in p {
	case ^ast.Object_Property:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Object_Method_Property:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Spread_Element:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file", require_results)
_chain_elem_to_node :: proc "contextless" (c: ast.Chain_Elem) -> ast.Ast_Node {
	switch x in c {
	case ^ast.Call_Expr:
		return x if x != nil else nil
	case ^ast.Ts_Non_Null_Expr:
		return x if x != nil else nil
	case ^ast.Computed_Member_Expr:
		return x if x != nil else nil
	case ^ast.Static_Member_Expr:
		return x if x != nil else nil
	case ^ast.Private_Field_Expr:
		return x if x != nil else nil
	}
	return nil
}

@(private = "file")
_visit_assign_target_property :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	p: ast.Assign_Target_Property,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in p {
	case ^ast.Assign_Target_Property_Ident:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Assign_Target_Property_Property:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_class_element :: proc(w: ^_Comment_Walker, frame: ^_Frame, c: ast.Class_Element) {
	if frame.cursor == frame.end {
		return
	}
	switch x in c {
	case ^ast.Static_Block:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Method_Definition:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Property_Definition:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Accessor_Property:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Index_Signature:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_module_export_name :: proc(w: ^_Comment_Walker, frame: ^_Frame, m: ast.Module_Export_Name) {
	if frame.cursor == frame.end {
		return
	}
	switch x in m {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.String_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_import_decl_spec :: proc(w: ^_Comment_Walker, frame: ^_Frame, s: ast.Import_Decl_Spec) {
	if frame.cursor == frame.end {
		return
	}
	switch x in s {
	case ^ast.Import_Specifier:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Import_Default_Specifier:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Import_Namespace_Specifier:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_import_attribute_key :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	k: ast.Import_Attribute_Key,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in k {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.String_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_signature :: proc(w: ^_Comment_Walker, frame: ^_Frame, s: ast.Ts_Signature) {
	if frame.cursor == frame.end {
		return
	}
	switch x in s {
	case ^ast.Ts_Index_Signature:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Property_Signature:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Call_Signature_Declaration:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Construct_Signature_Declaration:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Method_Signature:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_type_name :: proc(w: ^_Comment_Walker, frame: ^_Frame, n: ast.Ts_Type_Name) {
	if frame.cursor == frame.end {
		return
	}
	switch x in n {
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Qualified_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.This_Expr:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_type_query_expr_name :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	n: ast.Ts_Type_Query_Expr_Name,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in n {
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Qualified_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.This_Expr:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Import_Type:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_import_type_qualifier :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	q: ast.Ts_Import_Type_Qualifier,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in q {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Import_Type_Qualified_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_type_predicate_name :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	n: ast.Ts_Type_Predicate_Name,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in n {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_This_Type:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_literal :: proc(w: ^_Comment_Walker, frame: ^_Frame, l: ast.Ts_Literal) {
	if frame.cursor == frame.end {
		return
	}
	switch x in l {
	case ^ast.Boolean_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Numeric_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.BigInt_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.String_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Template_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Unary_Expr:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_enum_member_name :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	n: ast.Ts_Enum_Member_Name,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in n {
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.String_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Template_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_module_decl_name :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	n: ast.Ts_Module_Decl_Name,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in n {
	case ^ast.Binding_Ident:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.String_Literal:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ident_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_module_decl_body :: proc(
	w: ^_Comment_Walker,
	frame: ^_Frame,
	b: ast.Ts_Module_Decl_Body,
) {
	if frame.cursor == frame.end {
		return
	}
	switch x in b {
	case ^ast.Ts_Module_Declaration:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Module_Block:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_ts_module_ref :: proc(w: ^_Comment_Walker, frame: ^_Frame, r: ast.Ts_Module_Ref) {
	if frame.cursor == frame.end {
		return
	}
	switch x in r {
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_Qualified_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ts_External_Module_Reference:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

// =============================================================================
// Iterative Left-Spine Unwinding (O(1) Call Stack on Deep Pratt Chains)
// =============================================================================

@(private = "file", require_results)
_left_spine_first_child :: #force_inline proc "contextless" (node: ast.Ast_Node) -> (ast.Ast_Node, bool) {
	#partial switch n in node {
	case ^ast.Binary_Expr:
		return ast.expr_to_node(n.left), true
	case ^ast.Logical_Expr:
		return ast.expr_to_node(n.left), true
	case ^ast.Static_Member_Expr:
		return ast.expr_to_node(n.object), true
	case ^ast.Computed_Member_Expr:
		return ast.expr_to_node(n.object), true
	case ^ast.Call_Expr:
		return ast.expr_to_node(n.callee), true
	}
	return nil, false
}

@(private = "file")
_walk_left_spine_rest :: proc(w: ^_Comment_Walker, frame: ^_Frame, node: ast.Ast_Node) {
	if frame.cursor == frame.end {
		return
	}
	#partial switch n in node {
	case ^ast.Binary_Expr:
		_visit_expr(w, frame, n.right)
	case ^ast.Logical_Expr:
		_visit_expr(w, frame, n.right)
	case ^ast.Static_Member_Expr:
		if n.property != nil {
			_visit_child(w, frame, n.property)
		}
	case ^ast.Computed_Member_Expr:
		_visit_expr(w, frame, n.expression)
	case ^ast.Call_Expr:
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
		for arg in n.arguments {
			if frame.cursor == frame.end {
				return
			}
			_visit_argument(w, frame, arg)
		}
	}
}

@(private = "file")
_walk_left_spine :: proc(w: ^_Comment_Walker, root_frame: ^_Frame, root_node: ast.Ast_Node) {
	pending: Small_Buf(_Frame, 8) = ---
	small_buf_init(&pending)

	cur_frame := root_frame^
	cur_node := root_node
	is_root := true
	root_needs_rest := false

	for {
		left_child, is_spine := _left_spine_first_child(cur_node)
		if !is_spine {
			_walk_node_children(w, &cur_frame, cur_node)
			if cur_frame.cursor < cur_frame.end {
				_assign_gap(w, cur_frame.cursor, cur_frame.end, &cur_frame, nil, nil, 0)
			}
			break
		}

		if cur_frame.cursor == cur_frame.end {
			if is_root {
				root_frame^ = cur_frame
			}
			break
		}

		left_ptr := ast.node_rawptr(left_child)
		left_span := ast.node_span(left_child) if left_ptr != nil else sp.SPAN_NONE

		if left_ptr == nil || !sp.is_valid(left_span) || left_span.start < cur_frame.preceding_end {
			_walk_left_spine_rest(w, &cur_frame, cur_node)
			if is_root {
				root_frame^ = cur_frame
			} else if cur_frame.cursor < cur_frame.end {
				_assign_gap(w, cur_frame.cursor, cur_frame.end, &cur_frame, nil, nil, 0)
			}
			break
		}

		if left_span.end <= cur_frame.next_start {
			cur_frame.preceding_ptr = left_ptr
			cur_frame.preceding_end = left_span.end
			_walk_left_spine_rest(w, &cur_frame, cur_node)
			if is_root {
				root_frame^ = cur_frame
			} else if cur_frame.cursor < cur_frame.end {
				_assign_gap(w, cur_frame.cursor, cur_frame.end, &cur_frame, nil, nil, 0)
			}
			break
		}

		_advance_gap_before(w, &cur_frame, left_span.start, left_ptr, left_child)
		start := cur_frame.cursor
		end := _find_span_end(w.comments, start, cur_frame.end, left_span.end)
		cur_frame.cursor = end
		cur_frame.next_start = _next_comment_start(w.comments, end, cur_frame.end)
		cur_frame.preceding_ptr = left_ptr
		cur_frame.preceding_end = left_span.end

		if start == end {
			_walk_left_spine_rest(w, &cur_frame, cur_node)
			if is_root {
				root_frame^ = cur_frame
			} else if cur_frame.cursor < cur_frame.end {
				_assign_gap(w, cur_frame.cursor, cur_frame.end, &cur_frame, nil, nil, 0)
			}
			break
		}

		if is_root {
			root_frame^ = cur_frame
			root_needs_rest = cur_frame.cursor < cur_frame.end
			is_root = false
		} else if cur_frame.cursor < cur_frame.end {
			small_buf_push(&pending, cur_frame, w.a)
		}

		cur_frame = _Frame{
			node_ptr      = left_ptr,
			node          = left_child,
			cursor        = start,
			end           = end,
			next_start    = w.comments[start].span.start,
			preceding_ptr = nil,
			preceding_end = left_span.start,
		}
		cur_node = left_child
	}

	pending_slice := small_buf_slice(&pending)
	for i := len(pending_slice) - 1; i >= 0; i -= 1 {
		pf := pending_slice[i]
		_walk_left_spine_rest(w, &pf, pf.node)
		if pf.cursor < pf.end {
			_assign_gap(w, pf.cursor, pf.end, &pf, nil, nil, 0)
		}
	}

	if root_needs_rest {
		_walk_left_spine_rest(w, root_frame, root_node)
	}
}

// =============================================================================
// Exhaustive Source-Order Child Traversal (All 180 Ast_Kind Variants)
// =============================================================================

@(private = "file")
_walk_node_children :: proc(w: ^_Comment_Walker, frame: ^_Frame, node: ast.Ast_Node) {
	if w.depth >= _MAX_WALK_DEPTH {
		return
	}
	w.depth += 1
	defer w.depth -= 1

	switch n in node {
	// --- 1..=7: Root, Meta & Error Recovery ---
	case ^ast.Program:
		// Intentionally skip n.hashbang so Hashbang is never entered in Comment_Table.
		for d in n.directives {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_stmts(w, frame, n.body)
	case ^ast.Hashbang:
	case ^ast.Directive:
		if n.expression != nil {
			_visit_child(w, frame, n.expression)
		}
	case ^ast.Invalid_Expr, ^ast.Invalid_Stmt, ^ast.Invalid_Binding, ^ast.Invalid_Ts_Type, ^ast.Host_Expr:

	// --- 8..=12: Identifiers ---
	case ^ast.Ident_Name, ^ast.Ident_Ref, ^ast.Binding_Ident, ^ast.Label_Ident, ^ast.Private_Ident:

	// --- 13..=18: Literals ---
	case ^ast.Boolean_Literal, ^ast.Null_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal, ^ast.RegExp_Literal:

	// --- 19..=57: JS Exprs & Assign Targets ---
	case ^ast.This_Expr, ^ast.Super_Expr, ^ast.Elision, ^ast.Import_Meta, ^ast.New_Target, ^ast.Template_Element:
	case ^ast.Array_Expr:
		for e in n.elements {
			if frame.cursor == frame.end {
				return
			}
			_visit_array_elem(w, frame, e)
		}
	case ^ast.Object_Expr:
		for p in n.properties {
			if frame.cursor == frame.end {
				return
			}
			_visit_object_property_kind(w, frame, p)
		}
	case ^ast.Object_Property:
		if .Shorthand in n.flags {
			_visit_expr(w, frame, n.value)
		} else {
			_visit_property_key(w, frame, n.key)
			_visit_expr(w, frame, n.value)
		}
	case ^ast.Object_Method_Property:
		_visit_property_key(w, frame, n.key)
		if n.value != nil {
			_visit_child(w, frame, n.value)
		}
	case ^ast.Template_Literal:
		max_len := max(len(n.quasis), len(n.expressions))
		for i in 0 ..< max_len {
			if frame.cursor == frame.end {
				return
			}
			if i < len(n.quasis) && n.quasis[i] != nil {
				_visit_child(w, frame, n.quasis[i])
			}
			if frame.cursor == frame.end {
				return
			}
			if i < len(n.expressions) {
				_visit_expr(w, frame, n.expressions[i])
			}
		}
	case ^ast.Tagged_Template_Expr:
		_visit_expr(w, frame, n.tag)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
		if n.quasi != nil {
			_visit_child(w, frame, n.quasi)
		}
	case ^ast.Computed_Member_Expr:
		_walk_left_spine(w, frame, node)
	case ^ast.Static_Member_Expr:
		_walk_left_spine(w, frame, node)
	case ^ast.Private_Field_Expr:
		_visit_expr(w, frame, n.object)
		if n.field != nil {
			_visit_child(w, frame, n.field)
		}
	case ^ast.Call_Expr:
		_walk_left_spine(w, frame, node)
	case ^ast.New_Expr:
		_visit_expr(w, frame, n.callee)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
		for arg in n.arguments {
			if frame.cursor == frame.end {
				return
			}
			_visit_argument(w, frame, arg)
		}
	case ^ast.Spread_Element:
		_visit_expr(w, frame, n.argument)
	case ^ast.Update_Expr:
		if arg := ast.simple_assign_target_to_node(n.argument); arg != nil {
			_visit_child(w, frame, arg)
		}
	case ^ast.Unary_Expr:
		_visit_expr(w, frame, n.argument)
	case ^ast.Binary_Expr:
		_walk_left_spine(w, frame, node)
	case ^ast.Private_In_Expr:
		if n.left != nil {
			_visit_child(w, frame, n.left)
		}
		_visit_expr(w, frame, n.right)
	case ^ast.Logical_Expr:
		_walk_left_spine(w, frame, node)
	case ^ast.Conditional_Expr:
		_visit_expr(w, frame, n.test)
		_visit_expr(w, frame, n.consequent)
		_visit_expr(w, frame, n.alternate)
	case ^ast.Assignment_Expr:
		_visit_assign_target(w, frame, n.left)
		_visit_expr(w, frame, n.right)
	case ^ast.Sequence_Expr:
		for expr in n.expressions {
			if frame.cursor == frame.end {
				return
			}
			_visit_expr(w, frame, expr)
		}
	case ^ast.Await_Expr:
		_visit_expr(w, frame, n.argument)
	case ^ast.Chain_Expr:
		if elem := _chain_elem_to_node(n.expression); elem != nil {
			_visit_child(w, frame, elem)
		}
	case ^ast.Paren_Expr:
		_visit_expr(w, frame, n.expression)
	case ^ast.Yield_Expr:
		_visit_expr(w, frame, n.argument)
	case ^ast.Import_Expr:
		_visit_expr(w, frame, n.source)
		_visit_expr(w, frame, n.options)
	case ^ast.Arrow_Function_Expr:
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		if n.params != nil {
			_visit_child(w, frame, n.params)
		}
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
		_visit_arrow_body(w, frame, n.body)
	case ^ast.V8_Intrinsic_Expr:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		for arg in n.arguments {
			if frame.cursor == frame.end {
				return
			}
			_visit_argument(w, frame, arg)
		}
	case ^ast.Array_Assign_Target:
		for e in n.elements {
			if frame.cursor == frame.end {
				return
			}
			_visit_array_assign_target_elem(w, frame, e)
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
	case ^ast.Object_Assign_Target:
		for p in n.properties {
			if frame.cursor == frame.end {
				return
			}
			_visit_assign_target_property(w, frame, p)
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
	case ^ast.Assign_Target_Rest:
		_visit_assign_target(w, frame, n.target)
	case ^ast.Assign_Target_With_Default:
		_visit_assign_target(w, frame, n.binding)
		_visit_expr(w, frame, n.init)
	case ^ast.Assign_Target_Property_Ident:
		if n.binding != nil {
			_visit_child(w, frame, n.binding)
		}
		_visit_expr(w, frame, n.init)
	case ^ast.Assign_Target_Property_Property:
		_visit_property_key(w, frame, n.name)
		_visit_assign_target_maybe_default(w, frame, n.binding)

	// --- 58..=80: JS Stmts & Clauses ---
	case ^ast.Block_Stmt:
		_visit_stmts(w, frame, n.body)
	case ^ast.Variable_Declaration:
		for d in n.declarations {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
	case ^ast.Variable_Declarator:
		_visit_binding_pattern(w, frame, n.binding)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
		_visit_expr(w, frame, n.init)
	case ^ast.Empty_Stmt, ^ast.Debugger_Stmt:
	case ^ast.Expr_Stmt:
		_visit_expr(w, frame, n.expression)
	case ^ast.If_Stmt:
		_visit_expr(w, frame, n.test)
		_visit_stmt(w, frame, n.consequent)
		_visit_stmt(w, frame, n.alternate)
	case ^ast.Do_While_Stmt:
		_visit_stmt(w, frame, n.body)
		_visit_expr(w, frame, n.test)
	case ^ast.While_Stmt:
		_visit_expr(w, frame, n.test)
		_visit_stmt(w, frame, n.body)
	case ^ast.For_Stmt:
		_visit_for_init(w, frame, n.init)
		_visit_expr(w, frame, n.test)
		_visit_expr(w, frame, n.update)
		_visit_stmt(w, frame, n.body)
	case ^ast.For_In_Stmt:
		_visit_for_left(w, frame, n.left)
		_visit_expr(w, frame, n.right)
		_visit_stmt(w, frame, n.body)
	case ^ast.For_Of_Stmt:
		_visit_for_left(w, frame, n.left)
		_visit_expr(w, frame, n.right)
		_visit_stmt(w, frame, n.body)
	case ^ast.Continue_Stmt:
		if n.label != nil {
			_visit_child(w, frame, n.label)
		}
	case ^ast.Break_Stmt:
		if n.label != nil {
			_visit_child(w, frame, n.label)
		}
	case ^ast.Return_Stmt:
		_visit_expr(w, frame, n.argument)
	case ^ast.With_Stmt:
		_visit_expr(w, frame, n.object)
		_visit_stmt(w, frame, n.body)
	case ^ast.Switch_Stmt:
		_visit_expr(w, frame, n.discriminant)
		for c in n.cases {
			if frame.cursor == frame.end {
				return
			}
			if c != nil {
				_visit_child(w, frame, c)
			}
		}
	case ^ast.Switch_Case:
		_visit_expr(w, frame, n.test)
		_visit_stmts(w, frame, n.consequent)
	case ^ast.Labeled_Stmt:
		if n.label != nil {
			_visit_child(w, frame, n.label)
		}
		_visit_stmt(w, frame, n.body)
	case ^ast.Throw_Stmt:
		_visit_expr(w, frame, n.argument)
	case ^ast.Try_Stmt:
		if n.block != nil {
			_visit_child(w, frame, n.block)
		}
		if n.handler != nil {
			_visit_child(w, frame, n.handler)
		}
		if n.finalizer != nil {
			_visit_child(w, frame, n.finalizer)
		}
	case ^ast.Catch_Clause:
		if n.param != nil {
			_visit_child(w, frame, n.param)
		}
		if n.body != nil {
			_visit_child(w, frame, n.body)
		}
	case ^ast.Catch_Param:
		_visit_binding_pattern(w, frame, n.pattern)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}

	// --- 81..=85: Patterns ---
	case ^ast.Assignment_Pattern:
		_visit_binding_pattern(w, frame, n.left)
		_visit_expr(w, frame, n.right)
	case ^ast.Object_Pattern:
		for p in n.properties {
			if frame.cursor == frame.end {
				return
			}
			if p != nil {
				_visit_child(w, frame, p)
			}
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
	case ^ast.Binding_Property:
		if n.shorthand {
			_visit_binding_pattern(w, frame, n.value)
		} else {
			_visit_property_key(w, frame, n.key)
			_visit_binding_pattern(w, frame, n.value)
		}
	case ^ast.Array_Pattern:
		for e in n.elements {
			if frame.cursor == frame.end {
				return
			}
			_visit_array_pattern_elem(w, frame, e)
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
	case ^ast.Binding_Rest_Element:
		_visit_binding_pattern(w, frame, n.argument)

	// --- 86..=90: Functions ---
	case ^ast.Function_Node:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		_visit_formal_parameters(w, frame, n.params, n.this_param)
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
		if n.body != nil {
			_visit_child(w, frame, n.body)
		}
	case ^ast.Formal_Parameters:
		for p in n.items {
			if frame.cursor == frame.end {
				return
			}
			if p != nil {
				_visit_child(w, frame, p)
			}
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
	case ^ast.Formal_Parameter:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_binding_pattern(w, frame, n.pattern)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
		_visit_expr(w, frame, n.initializer)
	case ^ast.Formal_Parameter_Rest:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		if n.rest != nil {
			_visit_child(w, frame, n.rest)
		}
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Function_Body:
		for d in n.directives {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_stmts(w, frame, n.statements)

	// --- 91..=97: Classes & Decorators ---
	case ^ast.Class_Node:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		implements_before_super := false
		if n.super_class != nil && len(n.implements) > 0 && n.implements[0] != nil {
			super_span := ast.expr_span(n.super_class)
			if sp.is_valid(super_span) && sp.is_valid(n.implements[0].span) {
				implements_before_super = n.implements[0].span.start < super_span.start
			}
		}
		if implements_before_super {
			for imp in n.implements {
				if frame.cursor == frame.end {
					return
				}
				if imp != nil {
					_visit_child(w, frame, imp)
				}
			}
			_visit_expr(w, frame, n.super_class)
			if n.super_type_arguments != nil {
				_visit_child(w, frame, n.super_type_arguments)
			}
		} else {
			_visit_expr(w, frame, n.super_class)
			if n.super_type_arguments != nil {
				_visit_child(w, frame, n.super_type_arguments)
			}
			for imp in n.implements {
				if frame.cursor == frame.end {
					return
				}
				if imp != nil {
					_visit_child(w, frame, imp)
				}
			}
		}
		if n.body != nil {
			_visit_child(w, frame, n.body)
		}
	case ^ast.Class_Body:
		for elem in n.body {
			if frame.cursor == frame.end {
				return
			}
			_visit_class_element(w, frame, elem)
		}
	case ^ast.Method_Definition:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_property_key(w, frame, n.key)
		if n.value != nil {
			_visit_child(w, frame, n.value)
		}
	case ^ast.Property_Definition:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_property_key(w, frame, n.key)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
		_visit_expr(w, frame, n.value)
	case ^ast.Accessor_Property:
		for d in n.decorators {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_property_key(w, frame, n.key)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
		_visit_expr(w, frame, n.value)
	case ^ast.Static_Block:
		_visit_stmts(w, frame, n.body)
	case ^ast.Decorator:
		_visit_expr(w, frame, n.expression)

	// --- 98..=109: ES Modules ---
	case ^ast.Import_Declaration:
		for spec in n.specifiers {
			if frame.cursor == frame.end {
				return
			}
			_visit_import_decl_spec(w, frame, spec)
		}
		if n.source != nil {
			_visit_child(w, frame, n.source)
		}
		if n.with_clause != nil {
			_visit_child(w, frame, n.with_clause)
		}
	case ^ast.Import_Specifier:
		_visit_module_export_name(w, frame, n.imported)
		if n.local != nil {
			_visit_child(w, frame, n.local)
		}
	case ^ast.Import_Default_Specifier:
		if n.local != nil {
			_visit_child(w, frame, n.local)
		}
	case ^ast.Import_Namespace_Specifier:
		if n.local != nil {
			_visit_child(w, frame, n.local)
		}
	case ^ast.With_Clause:
		for entry in n.with_entries {
			if frame.cursor == frame.end {
				return
			}
			if entry != nil {
				_visit_child(w, frame, entry)
			}
		}
	case ^ast.Import_Attribute:
		_visit_import_attribute_key(w, frame, n.key)
		if n.value != nil {
			_visit_child(w, frame, n.value)
		}
	case ^ast.Export_Declaration:
		if decl_stmt := ast.decl_to_stmt(n.declaration); decl_stmt != nil {
			if decl_node := ast.stmt_to_node(decl_stmt); decl_node != nil {
				_visit_child(w, frame, decl_node)
			}
		}
	case ^ast.Export_Named_Declaration:
		for spec in n.specifiers {
			if frame.cursor == frame.end {
				return
			}
			if spec != nil {
				_visit_child(w, frame, spec)
			}
		}
	case ^ast.Export_From_Declaration:
		for spec in n.specifiers {
			if frame.cursor == frame.end {
				return
			}
			if spec != nil {
				_visit_child(w, frame, spec)
			}
		}
		if n.source != nil {
			_visit_child(w, frame, n.source)
		}
		if n.with_clause != nil {
			_visit_child(w, frame, n.with_clause)
		}
	case ^ast.Export_Default_Declaration:
		if decl_node := _export_default_decl_kind_to_node(n.declaration); decl_node != nil {
			_visit_child(w, frame, decl_node)
		}
	case ^ast.Export_All_Declaration:
		_visit_module_export_name(w, frame, n.exported)
		if n.source != nil {
			_visit_child(w, frame, n.source)
		}
		if n.with_clause != nil {
			_visit_child(w, frame, n.with_clause)
		}
	case ^ast.Export_Specifier:
		_visit_module_export_name(w, frame, n.local)
		_visit_module_export_name(w, frame, n.exported)

	// --- 110..=129: TS Decls & Sigs ---
	case ^ast.Ts_Enum_Declaration:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		if n.body != nil {
			_visit_child(w, frame, n.body)
		}
	case ^ast.Ts_Enum_Body:
		for m in n.members {
			if frame.cursor == frame.end {
				return
			}
			if m != nil {
				_visit_child(w, frame, m)
			}
		}
	case ^ast.Ts_Enum_Member:
		_visit_ts_enum_member_name(w, frame, n.name)
		_visit_expr(w, frame, n.initializer)
	case ^ast.Ts_Type_Alias_Declaration:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Interface_Declaration:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		for ext in n.extends {
			if frame.cursor == frame.end {
				return
			}
			if ext != nil {
				_visit_child(w, frame, ext)
			}
		}
		if n.body != nil {
			_visit_child(w, frame, n.body)
		}
	case ^ast.Ts_Interface_Body:
		for sig in n.body {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_signature(w, frame, sig)
		}
	case ^ast.Ts_Interface_Heritage:
		_visit_expr(w, frame, n.expression)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
	case ^ast.Ts_Class_Implements:
		_visit_ts_type_name(w, frame, n.expression)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
	case ^ast.Ts_Module_Declaration:
		_visit_ts_module_decl_name(w, frame, n.name)
		_visit_ts_module_decl_body(w, frame, n.body)
		if n.attributes != nil {
			_visit_child(w, frame, n.attributes)
		}
	case ^ast.Ts_Module_Block:
		for d in n.directives {
			if frame.cursor == frame.end {
				return
			}
			if d != nil {
				_visit_child(w, frame, d)
			}
		}
		_visit_stmts(w, frame, n.body)
	case ^ast.Ts_Import_Equals_Declaration:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		_visit_ts_module_ref(w, frame, n.module_reference)
	case ^ast.Ts_External_Module_Reference:
		if n.expression != nil {
			_visit_child(w, frame, n.expression)
		}
	case ^ast.Ts_Export_Assignment:
		_visit_expr(w, frame, n.expression)
	case ^ast.Ts_Namespace_Export_Declaration:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
	case ^ast.Ts_Property_Signature:
		_visit_property_key(w, frame, n.key)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Ts_Index_Signature:
		for p in n.parameters {
			if frame.cursor == frame.end {
				return
			}
			if p != nil {
				_visit_child(w, frame, p)
			}
		}
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Ts_Index_Signature_Name:
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Ts_Call_Signature_Declaration:
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		_visit_formal_parameters(w, frame, n.params, n.this_param)
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
	case ^ast.Ts_Method_Signature:
		_visit_property_key(w, frame, n.key)
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		_visit_formal_parameters(w, frame, n.params, n.this_param)
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
	case ^ast.Ts_Construct_Signature_Declaration:
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		if n.params != nil {
			_visit_child(w, frame, n.params)
		}
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}

	// --- 130..=139: TS Exprs, Params & Annotations ---
	case ^ast.Ts_This_Parameter:
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Ts_Type_Annotation:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Type_Parameter_Declaration:
		for p in n.params {
			if frame.cursor == frame.end {
				return
			}
			if p != nil {
				_visit_child(w, frame, p)
			}
		}
	case ^ast.Ts_Type_Parameter:
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
		_visit_ts_type(w, frame, n.constraint)
		_visit_ts_type(w, frame, n.default_type)
	case ^ast.Ts_Type_Parameter_Instantiation:
		for t in n.params {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_type(w, frame, t)
		}
	case ^ast.Ts_As_Expr:
		_visit_expr(w, frame, n.expression)
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Satisfies_Expr:
		_visit_expr(w, frame, n.expression)
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Type_Assertion:
		_visit_ts_type(w, frame, n.type_annotation)
		_visit_expr(w, frame, n.expression)
	case ^ast.Ts_Non_Null_Expr:
		_visit_expr(w, frame, n.expression)
	case ^ast.Ts_Instantiation_Expr:
		_visit_expr(w, frame, n.expression)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}

	// --- 140..=153: TS Keyword Types ---
	case ^ast.Ts_Any_Keyword,
	     ^ast.Ts_BigInt_Keyword,
	     ^ast.Ts_Boolean_Keyword,
	     ^ast.Ts_Intrinsic_Keyword,
	     ^ast.Ts_Never_Keyword,
	     ^ast.Ts_Null_Keyword,
	     ^ast.Ts_Number_Keyword,
	     ^ast.Ts_Object_Keyword,
	     ^ast.Ts_String_Keyword,
	     ^ast.Ts_Symbol_Keyword,
	     ^ast.Ts_This_Type,
	     ^ast.Ts_Undefined_Keyword,
	     ^ast.Ts_Unknown_Keyword,
	     ^ast.Ts_Void_Keyword:

	// --- 154..=180: TS Compound, Named & JSDoc Types ---
	case ^ast.Ts_Array_Type:
		_visit_ts_type(w, frame, n.element_type)
	case ^ast.Ts_Conditional_Type:
		_visit_ts_type(w, frame, n.check_type)
		_visit_ts_type(w, frame, n.extends_type)
		_visit_ts_type(w, frame, n.true_type)
		_visit_ts_type(w, frame, n.false_type)
	case ^ast.Ts_Constructor_Type:
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		if n.params != nil {
			_visit_child(w, frame, n.params)
		}
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
	case ^ast.Ts_Function_Type:
		if n.type_parameters != nil {
			_visit_child(w, frame, n.type_parameters)
		}
		_visit_formal_parameters(w, frame, n.params, n.this_param)
		if n.return_type != nil {
			_visit_child(w, frame, n.return_type)
		}
	case ^ast.Ts_Import_Type:
		if n.source != nil {
			_visit_child(w, frame, n.source)
		}
		if n.options != nil {
			_visit_child(w, frame, n.options)
		}
		_visit_ts_import_type_qualifier(w, frame, n.qualifier)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
	case ^ast.Ts_Import_Type_Qualified_Name:
		_visit_ts_import_type_qualifier(w, frame, n.left)
		if n.right != nil {
			_visit_child(w, frame, n.right)
		}
	case ^ast.Ts_Indexed_Access_Type:
		_visit_ts_type(w, frame, n.object_type)
		_visit_ts_type(w, frame, n.index_type)
	case ^ast.Ts_Infer_Type:
		if n.type_parameter != nil {
			_visit_child(w, frame, n.type_parameter)
		}
	case ^ast.Ts_Intersection_Type:
		for t in n.types {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_type(w, frame, t)
		}
	case ^ast.Ts_Literal_Type:
		_visit_ts_literal(w, frame, n.literal)
	case ^ast.Ts_Mapped_Type:
		if n.type_parameter != nil {
			_visit_child(w, frame, n.type_parameter)
		}
		_visit_ts_type(w, frame, n.name_type)
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Named_Tuple_Member:
		if n.label != nil {
			_visit_child(w, frame, n.label)
		}
		_visit_ts_tuple_elem(w, frame, n.element_type)
	case ^ast.Ts_Optional_Type:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Rest_Type:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Parenthesized_Type:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Template_Literal_Type:
		max_len := max(len(n.quasis), len(n.types))
		for i in 0 ..< max_len {
			if frame.cursor == frame.end {
				return
			}
			if i < len(n.quasis) && n.quasis[i] != nil {
				_visit_child(w, frame, n.quasis[i])
			}
			if frame.cursor == frame.end {
				return
			}
			if i < len(n.types) {
				_visit_ts_type(w, frame, n.types[i])
			}
		}
	case ^ast.Ts_Tuple_Type:
		for e in n.element_types {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_tuple_elem(w, frame, e)
		}
	case ^ast.Ts_Type_Literal:
		for m in n.members {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_signature(w, frame, m)
		}
	case ^ast.Ts_Type_Operator:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Ts_Type_Predicate:
		_visit_ts_type_predicate_name(w, frame, n.parameter_name)
		if n.type_annotation != nil {
			_visit_child(w, frame, n.type_annotation)
		}
	case ^ast.Ts_Type_Query:
		_visit_ts_type_query_expr_name(w, frame, n.expr_name)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
	case ^ast.Ts_Type_Reference:
		_visit_ts_type_name(w, frame, n.type_name)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
	case ^ast.Ts_Qualified_Name:
		_visit_ts_type_name(w, frame, n.left)
		if n.right != nil {
			_visit_child(w, frame, n.right)
		}
	case ^ast.Ts_Union_Type:
		for t in n.types {
			if frame.cursor == frame.end {
				return
			}
			_visit_ts_type(w, frame, t)
		}
	case ^ast.Jsdoc_Nullable_Type:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Jsdoc_Non_Nullable_Type:
		_visit_ts_type(w, frame, n.type_annotation)
	case ^ast.Jsdoc_Unknown_Type:

	// --- 196..=210: JSX / TSX Nodes ---
	case ^ast.Jsx_Element:
		if n.opening_element != nil {
			_visit_child(w, frame, n.opening_element)
		}
		for ch in n.children {
			if frame.cursor == frame.end {
				return
			}
			_visit_jsx_child_comment(w, frame, ch)
		}
		if n.closing_element != nil {
			_visit_child(w, frame, n.closing_element)
		}
	case ^ast.Jsx_Opening_Element:
		_visit_jsx_element_name_comment(w, frame, n.name)
		if n.type_arguments != nil {
			_visit_child(w, frame, n.type_arguments)
		}
		for attr in n.attributes {
			if frame.cursor == frame.end {
				return
			}
			_visit_jsx_attr_item_comment(w, frame, attr)
		}
	case ^ast.Jsx_Closing_Element:
		_visit_jsx_element_name_comment(w, frame, n.name)
	case ^ast.Jsx_Fragment:
		if n.opening_fragment != nil {
			_visit_child(w, frame, n.opening_fragment)
		}
		for ch in n.children {
			if frame.cursor == frame.end {
				return
			}
			_visit_jsx_child_comment(w, frame, ch)
		}
		if n.closing_fragment != nil {
			_visit_child(w, frame, n.closing_fragment)
		}
	case ^ast.Jsx_Opening_Fragment, ^ast.Jsx_Closing_Fragment, ^ast.Jsx_Identifier, ^ast.Jsx_Empty_Expression, ^ast.Jsx_Text:
	case ^ast.Jsx_Namespaced_Name:
		if n.namespace != nil {
			_visit_child(w, frame, n.namespace)
		}
		if n.name != nil {
			_visit_child(w, frame, n.name)
		}
	case ^ast.Jsx_Member_Expression:
		_visit_jsx_member_obj_comment(w, frame, n.object)
		if n.property != nil {
			_visit_child(w, frame, n.property)
		}
	case ^ast.Jsx_Expression_Container:
		switch e in n.expression {
		case ^ast.Jsx_Empty_Expression:
			if e != nil {
				_visit_child(w, frame, e)
			}
		case ast.Expr:
			_visit_expr(w, frame, e)
		}
	case ^ast.Jsx_Attribute:
		switch nm in n.name {
		case ^ast.Jsx_Identifier:
			if nm != nil {
				_visit_child(w, frame, nm)
			}
		case ^ast.Jsx_Namespaced_Name:
			if nm != nil {
				_visit_child(w, frame, nm)
			}
		}
		switch val in n.value {
		case ^ast.String_Literal:
			if val != nil {
				_visit_child(w, frame, val)
			}
		case ^ast.Jsx_Expression_Container:
			if val != nil {
				_visit_child(w, frame, val)
			}
		case ^ast.Jsx_Element:
			if val != nil {
				_visit_child(w, frame, val)
			}
		case ^ast.Jsx_Fragment:
			if val != nil {
				_visit_child(w, frame, val)
			}
		}
	case ^ast.Jsx_Spread_Attribute:
		_visit_expr(w, frame, n.argument)
	case ^ast.Jsx_Spread_Child:
		_visit_expr(w, frame, n.expression)
	}
}

@(private = "file")
_visit_jsx_element_name_comment :: proc(w: ^_Comment_Walker, frame: ^_Frame, name: ast.Jsx_Element_Name) {
	switch x in name {
	case ^ast.Jsx_Identifier:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Namespaced_Name:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Member_Expression:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.This_Expr:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_jsx_member_obj_comment :: proc(w: ^_Comment_Walker, frame: ^_Frame, obj: ast.Jsx_Member_Expression_Object) {
	switch x in obj {
	case ^ast.Ident_Ref:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Member_Expression:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.This_Expr:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_jsx_attr_item_comment :: proc(w: ^_Comment_Walker, frame: ^_Frame, item: ast.Jsx_Attribute_Item) {
	switch x in item {
	case ^ast.Jsx_Attribute:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Spread_Attribute:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}

@(private = "file")
_visit_jsx_child_comment :: proc(w: ^_Comment_Walker, frame: ^_Frame, ch: ast.Jsx_Child) {
	switch x in ch {
	case ^ast.Jsx_Text:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Element:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Fragment:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Expression_Container:
		if x != nil {
			_visit_child(w, frame, x)
		}
	case ^ast.Jsx_Spread_Child:
		if x != nil {
			_visit_child(w, frame, x)
		}
	}
}
