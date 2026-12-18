#+vet explicit-allocators
package mimir_md

import sp "mimir:span"

// Compile-time toggle for exhaustive-switch differential header extraction.
MIMIR_SAFE_AST_HEADER :: #config(MIMIR_SAFE_AST_HEADER, false)

// Memory representation of every 16-byte all-pointer Markdown AST union (`!no_nil`, `!shared_nil`, tag @ +8).
Raw_Ptr_Union :: struct {
	ptr:  ^Node_Header,
	_tag: uintptr,
}

#assert(size_of(Raw_Ptr_Union) == 16 && align_of(Raw_Ptr_Union) == 8)

// Extract ^Node_Header from any 16-byte all-pointer union in O(1).
// Returns nil for both untyped nil and typed-nil `(^T)(nil)`.
@(private = "file", require_results)
_primary_header :: #force_inline proc "contextless" (u: $U) -> ^Node_Header {
	if u == nil {
		return nil
	}
	raw := transmute(Raw_Ptr_Union)u
	return raw.ptr
}

@(private = "file", require_results)
_header_span :: #force_inline proc "contextless" (hdr: ^Node_Header) -> sp.Span {
	if hdr == nil {
		return sp.SPAN_NONE
	}
	return hdr.span
}

@(private = "file", require_results)
_header_id :: #force_inline proc "contextless" (hdr: ^Node_Header) -> Node_Id {
	if hdr == nil {
		return NODE_ID_NONE
	}
	return hdr.id
}

@(private = "file", require_results)
_header_kind :: #force_inline proc "contextless" (hdr: ^Node_Header) -> Node_Kind {
	if hdr == nil {
		return .Invalid
	}
	return hdr.kind
}

// =============================================================================
// Block_Node O(1) Header Accessors
// =============================================================================

@(require_results)
block_header :: #force_inline proc "contextless" (b: Block_Node) -> ^Node_Header {
	when MIMIR_SAFE_AST_HEADER {
		return _block_header_safe(b)
	} else {
		return _primary_header(b)
	}
}

@(require_results)
block_rawptr :: #force_inline proc "contextless" (b: Block_Node) -> rawptr {
	return rawptr(block_header(b))
}

@(require_results)
block_span :: #force_inline proc "contextless" (b: Block_Node) -> sp.Span {
	return _header_span(block_header(b))
}

@(require_results)
block_id :: #force_inline proc "contextless" (b: Block_Node) -> Node_Id {
	return _header_id(block_header(b))
}

@(require_results)
block_kind :: #force_inline proc "contextless" (b: Block_Node) -> Node_Kind {
	return _header_kind(block_header(b))
}

// =============================================================================
// Inline_Node O(1) Header Accessors
// =============================================================================

@(require_results)
inline_header :: #force_inline proc "contextless" (n: Inline_Node) -> ^Node_Header {
	when MIMIR_SAFE_AST_HEADER {
		return _inline_header_safe(n)
	} else {
		return _primary_header(n)
	}
}

@(require_results)
inline_rawptr :: #force_inline proc "contextless" (n: Inline_Node) -> rawptr {
	return rawptr(inline_header(n))
}

@(require_results)
inline_span :: #force_inline proc "contextless" (n: Inline_Node) -> sp.Span {
	return _header_span(inline_header(n))
}

@(require_results)
inline_id :: #force_inline proc "contextless" (n: Inline_Node) -> Node_Id {
	return _header_id(inline_header(n))
}

@(require_results)
inline_kind :: #force_inline proc "contextless" (n: Inline_Node) -> Node_Kind {
	return _header_kind(inline_header(n))
}

// =============================================================================
// Safe Exhaustive-Switch Extraction (`-define:MIMIR_SAFE_AST_HEADER=true` & differential tests)
// =============================================================================

@(private = "package", require_results)
_block_header_safe :: proc "contextless" (b: Block_Node) -> ^Node_Header {
	switch v in b {
	case ^Document:
		return (^Node_Header)(v)
	case ^Heading:
		return (^Node_Header)(v)
	case ^Paragraph:
		return (^Node_Header)(v)
	case ^Block_Quote:
		return (^Node_Header)(v)
	case ^List:
		return (^Node_Header)(v)
	case ^List_Item:
		return (^Node_Header)(v)
	case ^Code_Block:
		return (^Node_Header)(v)
	case ^Html_Block:
		return (^Node_Header)(v)
	case ^Thematic_Break:
		return (^Node_Header)(v)
	case ^Link_Ref_Def:
		return (^Node_Header)(v)
	case ^Frontmatter:
		return (^Node_Header)(v)
	case ^Table:
		return (^Node_Header)(v)
	case ^Table_Row:
		return (^Node_Header)(v)
	case ^Table_Cell:
		return (^Node_Header)(v)
	case ^Footnote_Def:
		return (^Node_Header)(v)
	}
	return nil
}

@(private = "package", require_results)
_inline_header_safe :: proc "contextless" (n: Inline_Node) -> ^Node_Header {
	switch v in n {
	case ^Text:
		return (^Node_Header)(v)
	case ^Soft_Break:
		return (^Node_Header)(v)
	case ^Hard_Break:
		return (^Node_Header)(v)
	case ^Code_Span:
		return (^Node_Header)(v)
	case ^Emphasis:
		return (^Node_Header)(v)
	case ^Strong:
		return (^Node_Header)(v)
	case ^Link:
		return (^Node_Header)(v)
	case ^Image:
		return (^Node_Header)(v)
	case ^Autolink:
		return (^Node_Header)(v)
	case ^Html_Inline:
		return (^Node_Header)(v)
	case ^Strikethrough:
		return (^Node_Header)(v)
	case ^Footnote_Ref:
		return (^Node_Header)(v)
	case ^Task_Marker:
		return (^Node_Header)(v)
	}
	return nil
}
