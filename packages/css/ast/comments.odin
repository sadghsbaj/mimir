#+vet explicit-allocators
package css_ast

import sp "mimir:span"

// Syntactic form of a CSS comment.
Comment_Kind :: enum u8 {
	Block = 0, // /* ... */
	Line  = 1, // // ... (opt-in .Allow_Line_Comments dialect)
}

// Metadata flags on a CSS comment.
Comment_Flag :: enum u8 {
	Has_Newline      = 0,
	Leading_Newline  = 1,
	Trailing_Newline = 2,
	Is_Important     = 3, // /*! ... */ license/preserve comment
}

Comment_Flags :: bit_set[Comment_Flag; u8]

// Attachment position of a comment relative to an AST node.
Comment_Placement :: enum u8 {
	Leading  = 0,
	Trailing = 1,
	Inner    = 2,
}

// Compact 24-byte comment descriptor stored in Stylesheet.comments.
Comment :: struct {
	span:         sp.Span,
	content_span: sp.Span,
	attached_to:  u32,
	kind:         Comment_Kind,
	flags:        Comment_Flags,
	_pad:         u16,
}

#assert(size_of(Comment) == 24 && align_of(Comment) == 8)

// Half-open slice range [start, start + len) into Comment_Table.indices.
Comment_Range :: struct {
	start: u32,
	len:   u32,
}

#assert(size_of(Comment_Range) == 8 && align_of(Comment_Range) == 4)

// Sorted lookup entry associating an AST node pointer with its leading, trailing, and inner comments.
Node_Comment_Entry :: struct {
	node_ptr: rawptr,
	leading:  Comment_Range,
	trailing: Comment_Range,
	inner:    Comment_Range,
}

#assert(size_of(Node_Comment_Entry) == 32 && align_of(Node_Comment_Entry) == 8)

// Arena-backed immutable comment attachment table (zero map / [dynamic] containers).
// Invariant: `entries` is sorted strictly ascending by `uintptr(node_ptr)`.
Comment_Table :: struct {
	entries: []Node_Comment_Entry,
	indices: []u32,
}

#assert(size_of(Comment_Table) == 32 && align_of(Comment_Table) == 8)

// O(log K) lookup of comment indices into Stylesheet.comments for a given AST node pointer and placement.
@(require_results)
node_comments :: proc "contextless" (
	tbl: ^Comment_Table,
	ptr: rawptr,
	placement: Comment_Placement,
) -> []u32 {
	if tbl == nil || ptr == nil || len(tbl.entries) == 0 {
		return nil
	}

	target := uintptr(ptr)
	lo := 0
	hi := len(tbl.entries)

	for lo < hi {
		mid := lo + (hi - lo) / 2
		mid_ptr := uintptr(tbl.entries[mid].node_ptr)
		if mid_ptr < target {
			lo = mid + 1
		} else if mid_ptr > target {
			hi = mid
		} else {
			entry := &tbl.entries[mid]
			r: Comment_Range
			switch placement {
			case .Leading:
				r = entry.leading
			case .Trailing:
				r = entry.trailing
			case .Inner:
				r = entry.inner
			}
			if r.len == 0 {
				return nil
			}
			end := u64(r.start) + u64(r.len)
			if end > u64(len(tbl.indices)) {
				return nil
			}
			return tbl.indices[r.start:u32(end)]
		}
	}

	return nil
}

// O(log K) lookup of leading comment indices attached to ptr.
@(require_results)
leading_comments :: #force_inline proc "contextless" (tbl: ^Comment_Table, ptr: rawptr) -> []u32 {
	return node_comments(tbl, ptr, .Leading)
}

// O(log K) lookup of trailing comment indices attached to ptr.
@(require_results)
trailing_comments :: #force_inline proc "contextless" (tbl: ^Comment_Table, ptr: rawptr) -> []u32 {
	return node_comments(tbl, ptr, .Trailing)
}

// O(log K) lookup of inner (dangling) comment indices attached to ptr.
@(require_results)
inner_comments :: #force_inline proc "contextless" (tbl: ^Comment_Table, ptr: rawptr) -> []u32 {
	return node_comments(tbl, ptr, .Inner)
}
