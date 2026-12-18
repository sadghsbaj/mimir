#+vet explicit-allocators
package mimir_svelte

import sp "mimir:span"

// Compile-time toggle for exhaustive-switch differential header extraction.
MIMIR_SAFE_AST_HEADER :: #config(MIMIR_SAFE_AST_HEADER, false)

// Memory representation of the 16-byte all-pointer Svelte AST union (`!no_nil`, `!shared_nil`, tag @ +8).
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

@(private = "file", require_results)
_header_flags :: #force_inline proc "contextless" (hdr: ^Node_Header) -> Node_Flags {
	if hdr == nil {
		return {}
	}
	return hdr.flags
}

// =============================================================================
// Node O(1) Header Accessors
// =============================================================================

@(require_results)
node_header :: #force_inline proc "contextless" (n: Node) -> ^Node_Header {
	when MIMIR_SAFE_AST_HEADER {
		return _node_header_safe(n)
	} else {
		return _primary_header(n)
	}
}

@(require_results)
node_rawptr :: #force_inline proc "contextless" (n: Node) -> rawptr {
	return rawptr(node_header(n))
}

@(require_results)
node_span :: #force_inline proc "contextless" (n: Node) -> sp.Span {
	return _header_span(node_header(n))
}

@(require_results)
node_id :: #force_inline proc "contextless" (n: Node) -> Node_Id {
	return _header_id(node_header(n))
}

@(require_results)
node_kind :: #force_inline proc "contextless" (n: Node) -> Node_Kind {
	return _header_kind(node_header(n))
}

@(require_results)
node_flags :: #force_inline proc "contextless" (n: Node) -> Node_Flags {
	return _header_flags(node_header(n))
}

// Return the host-file Span of an Attr_Item (or SPAN_NONE for nil / typed-nil).
@(require_results)
attr_item_span :: proc "contextless" (item: Attr_Item) -> sp.Span {
	switch a in item {
	case ^Attribute:
		return a.span if a != nil else sp.SPAN_NONE
	case ^Directive:
		return a.span if a != nil else sp.SPAN_NONE
	case ^Spread_Attr:
		return a.span if a != nil else sp.SPAN_NONE
	case ^Attach_Tag:
		return a.span if a != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

// =============================================================================
// Safe Exhaustive-Switch Extraction (`-define:MIMIR_SAFE_AST_HEADER=true` & differential tests)
// =============================================================================

@(private = "package", require_results)
_node_header_safe :: proc "contextless" (n: Node) -> ^Node_Header {
	switch v in n {
	case ^Document:
		return (^Node_Header)(v)
	case ^Script_Block:
		return (^Node_Header)(v)
	case ^Style_Block:
		return (^Node_Header)(v)
	case ^Element:
		return (^Node_Header)(v)
	case ^Component:
		return (^Node_Header)(v)
	case ^Svelte_Element:
		return (^Node_Header)(v)
	case ^Slot_Element:
		return (^Node_Header)(v)
	case ^Text:
		return (^Node_Header)(v)
	case ^Comment:
		return (^Node_Header)(v)
	case ^Expression_Tag:
		return (^Node_Header)(v)
	case ^Html_Tag:
		return (^Node_Header)(v)
	case ^Const_Tag:
		return (^Node_Header)(v)
	case ^Let_Tag:
		return (^Node_Header)(v)
	case ^Render_Tag:
		return (^Node_Header)(v)
	case ^Debug_Tag:
		return (^Node_Header)(v)
	case ^Attach_Tag:
		return (^Node_Header)(v)
	case ^If_Block:
		return (^Node_Header)(v)
	case ^Each_Block:
		return (^Node_Header)(v)
	case ^Await_Block:
		return (^Node_Header)(v)
	case ^Key_Block:
		return (^Node_Header)(v)
	case ^Snippet_Block:
		return (^Node_Header)(v)
	case ^Bogus:
		return (^Node_Header)(v)
	}
	return nil
}
