#+vet explicit-allocators
package ast

import sp "mimir:span"
import "mimir:syntax"

// Syntactic form of a JavaScript/TypeScript comment.
Comment_Kind :: enum u8 {
	Line  = 0, // // ...
	Block = 1, // /* ... */
}

// Attachment position of a comment relative to an AST node.
Comment_Placement :: enum u8 {
	Leading  = 0,
	Trailing = 1,
	Dangling = 2,
}

// Recognized bundler/minifier annotation embedded in a comment.
Comment_Annotation :: enum u8 {
	None            = 0,
	Pure            = 1, // /*#__PURE__*/ / /*@__PURE__*/
	No_Side_Effects = 2, // /*#__NO_SIDE_EFFECTS__*/ / /*@__NO_SIDE_EFFECTS__*/
}

// Compact 24-byte comment descriptor stored in Program.comments.
Comment :: struct {
	span:         sp.Span,
	content_span: sp.Span,
	attached_to:  u32,
	kind:         Comment_Kind,
	flags:        syntax.Comment_Flags,
	annotation:   Comment_Annotation,
	_pad:         u8,
}

#assert(size_of(Comment) == 24 && align_of(Comment) == 8)

// Half-open slice range [start, start + len) into Comment_Table.indices.
Comment_Range :: struct {
	start: u32,
	len:   u32,
}

#assert(size_of(Comment_Range) == 8 && align_of(Comment_Range) == 4)

// Sorted lookup entry associating an AST node pointer with its leading, trailing, and dangling comments.
Node_Comment_Entry :: struct {
	node_ptr: rawptr,
	leading:  Comment_Range,
	trailing: Comment_Range,
	dangling: Comment_Range,
}

#assert(size_of(Node_Comment_Entry) == 32 && align_of(Node_Comment_Entry) == 8)

// Arena-backed immutable comment attachment table (zero map / [dynamic] containers).
// Invariant: `entries` is sorted strictly ascending by `uintptr(node_ptr)`.
Comment_Table :: struct {
	entries: []Node_Comment_Entry,
	indices: []u32,
}

#assert(size_of(Comment_Table) == 32 && align_of(Comment_Table) == 8)

// O(log K) lookup of comment indices into Program.comments for a given AST node pointer and placement.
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
			case .Dangling:
				r = entry.dangling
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
