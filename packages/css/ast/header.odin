#+vet explicit-allocators
package css_ast

import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Common prefix shared by every concrete CSS AST struct (verified by core:reflect tests).
// Note: sp.Span is 8-byte aligned, so Node_Header has size 16 and align 8;
// bytes +12..+15 belong to each concrete struct's packed flags/kind/metadata slot and are never accessed via Node_Header.
Node_Header :: struct {
	span: sp.Span,
	id:   css_syntax.Node_Id,
}

#assert(size_of(Node_Header) == 16 && align_of(Node_Header) == 8)
#assert(offset_of(Node_Header, span) == 0 && offset_of(Node_Header, id) == 8)

// Compile-time toggle for exhaustive-switch differential header extraction.
MIMIR_SAFE_AST_HEADER :: #config(MIMIR_SAFE_AST_HEADER, false)

// Memory representation of every 16-byte all-pointer primary CSS AST union (`!no_nil`, `!shared_nil`, tag @ +8).
Raw_Ptr_Union :: struct {
	ptr:  ^Node_Header,
	_tag: uintptr,
}

#assert(size_of(Raw_Ptr_Union) == 16 && align_of(Raw_Ptr_Union) == 8)

// Extract ^Node_Header from any 16-byte primary all-pointer union in O(1).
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
_header_id :: #force_inline proc "contextless" (hdr: ^Node_Header) -> css_syntax.Node_Id {
	if hdr == nil {
		return css_syntax.NODE_ID_NONE
	}
	return hdr.id
}

// =============================================================================
// Css_Node O(1) Header & Kind Accessors
// =============================================================================

@(require_results)
node_rawptr :: #force_inline proc "contextless" (n: Css_Node) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return rawptr(_node_header_safe(n))
	} else {
		return rawptr(_primary_header(n))
	}
}

@(require_results)
node_span :: #force_inline proc "contextless" (n: Css_Node) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return _header_span(_node_header_safe(n))
	} else {
		return _header_span(_primary_header(n))
	}
}

@(require_results)
node_id :: #force_inline proc "contextless" (n: Css_Node) -> css_syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return _header_id(_node_header_safe(n))
	} else {
		return _header_id(_primary_header(n))
	}
}

set_node_id :: #force_inline proc "contextless" (n: Css_Node, id: css_syntax.Node_Id) {
	when MIMIR_SAFE_AST_HEADER {
		hdr := _node_header_safe(n)
	} else {
		hdr := _primary_header(n)
	}
	if hdr != nil {
		hdr.id = id
	}
}

// Return the concrete Css_Node_Kind of n, or .Invalid if n is nil or typed-nil.
@(require_results)
node_kind :: #force_inline proc "contextless" (n: Css_Node) -> Css_Node_Kind {
	when MIMIR_SAFE_AST_HEADER {
		return _node_kind_safe(n)
	} else {
		if n == nil {
			return .Invalid
		}
		raw := transmute(Raw_Ptr_Union)n
		if raw.ptr == nil {
			return .Invalid
		}
		return Css_Node_Kind(raw._tag)
	}
}

// =============================================================================
// Primary 16B Union O(1) Accessors
// =============================================================================

@(require_results)
block_item_rawptr :: #force_inline proc "contextless" (item: Block_Item) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(block_item_to_node(item))
	} else {
		return rawptr(_primary_header(item))
	}
}

@(require_results)
block_item_span :: #force_inline proc "contextless" (item: Block_Item) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(block_item_to_node(item))
	} else {
		return _header_span(_primary_header(item))
	}
}

@(require_results)
block_item_id :: #force_inline proc "contextless" (item: Block_Item) -> css_syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(block_item_to_node(item))
	} else {
		return _header_id(_primary_header(item))
	}
}

@(require_results)
sub_selector_rawptr :: #force_inline proc "contextless" (sub: Sub_Selector) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(sub_selector_to_node(sub))
	} else {
		return rawptr(_primary_header(sub))
	}
}

@(require_results)
sub_selector_span :: #force_inline proc "contextless" (sub: Sub_Selector) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(sub_selector_to_node(sub))
	} else {
		return _header_span(_primary_header(sub))
	}
}

@(require_results)
sub_selector_id :: #force_inline proc "contextless" (sub: Sub_Selector) -> css_syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(sub_selector_to_node(sub))
	} else {
		return _header_id(_primary_header(sub))
	}
}

@(require_results)
supports_condition_rawptr :: #force_inline proc "contextless" (c: Supports_Condition) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(supports_condition_to_node(c))
	} else {
		return rawptr(_primary_header(c))
	}
}

@(require_results)
supports_condition_span :: #force_inline proc "contextless" (c: Supports_Condition) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(supports_condition_to_node(c))
	} else {
		return _header_span(_primary_header(c))
	}
}

@(require_results)
supports_condition_id :: #force_inline proc "contextless" (c: Supports_Condition) -> css_syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(supports_condition_to_node(c))
	} else {
		return _header_id(_primary_header(c))
	}
}

@(require_results)
container_condition_rawptr :: #force_inline proc "contextless" (c: Container_Condition) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(container_condition_to_node(c))
	} else {
		return rawptr(_primary_header(c))
	}
}

@(require_results)
container_condition_span :: #force_inline proc "contextless" (c: Container_Condition) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(container_condition_to_node(c))
	} else {
		return _header_span(_primary_header(c))
	}
}

@(require_results)
container_condition_id :: #force_inline proc "contextless" (c: Container_Condition) -> css_syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(container_condition_to_node(c))
	} else {
		return _header_id(_primary_header(c))
	}
}

// =============================================================================
// Typed Upcast Helpers (nil & typed-nil safe)
// =============================================================================

@(require_results)
block_item_to_node :: proc "contextless" (item: Block_Item) -> Css_Node {
	switch v in item {
	case ^Declaration:
		return v if v != nil else nil
	case ^Nested_Declarations:
		return v if v != nil else nil
	case ^Style_Rule:
		return v if v != nil else nil
	case ^Media_Rule:
		return v if v != nil else nil
	case ^Supports_Rule:
		return v if v != nil else nil
	case ^Container_Rule:
		return v if v != nil else nil
	case ^Scope_Rule:
		return v if v != nil else nil
	case ^Starting_Style_Rule:
		return v if v != nil else nil
	case ^Layer_Block_Rule:
		return v if v != nil else nil
	case ^Document_Rule:
		return v if v != nil else nil
	case ^Layer_Statement_Rule:
		return v if v != nil else nil
	case ^Import_Rule:
		return v if v != nil else nil
	case ^Namespace_Rule:
		return v if v != nil else nil
	case ^Charset_Rule:
		return v if v != nil else nil
	case ^Custom_Media_Rule:
		return v if v != nil else nil
	case ^Keyframes_Rule:
		return v if v != nil else nil
	case ^Property_Rule:
		return v if v != nil else nil
	case ^Position_Try_Rule:
		return v if v != nil else nil
	case ^View_Transition_Rule:
		return v if v != nil else nil
	case ^Font_Face_Rule:
		return v if v != nil else nil
	case ^Counter_Style_Rule:
		return v if v != nil else nil
	case ^Color_Profile_Rule:
		return v if v != nil else nil
	case ^Font_Palette_Values_Rule:
		return v if v != nil else nil
	case ^Font_Feature_Values_Rule:
		return v if v != nil else nil
	case ^Font_Feature_Block_Rule:
		return v if v != nil else nil
	case ^Page_Rule:
		return v if v != nil else nil
	case ^Page_Margin_Rule:
		return v if v != nil else nil
	case ^Viewport_Rule:
		return v if v != nil else nil
	case ^Function_Rule:
		return v if v != nil else nil
	case ^Css_Module_Value_Rule:
		return v if v != nil else nil
	case ^Tailwind_At_Rule:
		return v if v != nil else nil
	case ^Unknown_At_Rule:
		return v if v != nil else nil
	case ^Empty_Stmt:
		return v if v != nil else nil
	case ^Bogus_Rule:
		return v if v != nil else nil
	case ^Bogus_Decl:
		return v if v != nil else nil
	case ^Bogus_At_Rule:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
sub_selector_to_node :: proc "contextless" (sub: Sub_Selector) -> Css_Node {
	switch v in sub {
	case ^Type_Selector:
		return v if v != nil else nil
	case ^Id_Selector:
		return v if v != nil else nil
	case ^Class_Selector:
		return v if v != nil else nil
	case ^Attr_Selector:
		return v if v != nil else nil
	case ^Pseudo_Class_Selector:
		return v if v != nil else nil
	case ^Pseudo_Element_Selector:
		return v if v != nil else nil
	case ^Nesting_Selector:
		return v if v != nil else nil
	case ^Bogus_Sub_Selector:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
supports_condition_to_node :: proc "contextless" (c: Supports_Condition) -> Css_Node {
	switch v in c {
	case ^Supports_Not:
		return v if v != nil else nil
	case ^Supports_Binary:
		return v if v != nil else nil
	case ^Supports_Decl:
		return v if v != nil else nil
	case ^Supports_Feature_Test:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
container_condition_to_node :: proc "contextless" (c: Container_Condition) -> Css_Node {
	switch v in c {
	case ^Container_Not:
		return v if v != nil else nil
	case ^Container_Binary:
		return v if v != nil else nil
	case ^Container_Size_Query:
		return v if v != nil else nil
	case ^Container_Style_Query:
		return v if v != nil else nil
	case ^Container_Scroll_State_Query:
		return v if v != nil else nil
	case ^Container_Anchored_Query:
		return v if v != nil else nil
	}
	return nil
}

// =============================================================================
// Safe Exhaustive-Switch Extraction (`-define:MIMIR_SAFE_AST_HEADER=true` & differential tests)
// =============================================================================

@(private = "package", require_results)
_node_header_safe :: proc "contextless" (n: Css_Node) -> ^Node_Header {
	switch v in n {
	case ^Stylesheet:
		return (^Node_Header)(v)
	case ^Style_Rule:
		return (^Node_Header)(v)
	case ^Nested_Declarations:
		return (^Node_Header)(v)
	case ^Declaration:
		return (^Node_Header)(v)
	case ^Empty_Stmt:
		return (^Node_Header)(v)
	case ^Bogus_Rule:
		return (^Node_Header)(v)
	case ^Bogus_Decl:
		return (^Node_Header)(v)
	case ^Bogus_Selector:
		return (^Node_Header)(v)
	case ^Bogus_Sub_Selector:
		return (^Node_Header)(v)
	case ^Bogus_At_Rule:
		return (^Node_Header)(v)
	case ^Function_Value:
		return (^Node_Header)(v)
	case ^Simple_Block_Value:
		return (^Node_Header)(v)
	case ^If_Function_Value:
		return (^Node_Header)(v)
	case ^Attr_Function_Value:
		return (^Node_Header)(v)
	case ^Complex_Selector:
		return (^Node_Header)(v)
	case ^Compound_Selector:
		return (^Node_Header)(v)
	case ^Type_Selector:
		return (^Node_Header)(v)
	case ^Id_Selector:
		return (^Node_Header)(v)
	case ^Class_Selector:
		return (^Node_Header)(v)
	case ^Nesting_Selector:
		return (^Node_Header)(v)
	case ^Attr_Selector:
		return (^Node_Header)(v)
	case ^Nth_Selector:
		return (^Node_Header)(v)
	case ^Pseudo_Class_Selector:
		return (^Node_Header)(v)
	case ^Pseudo_Element_Selector:
		return (^Node_Header)(v)
	case ^Media_Rule:
		return (^Node_Header)(v)
	case ^Supports_Rule:
		return (^Node_Header)(v)
	case ^Container_Rule:
		return (^Node_Header)(v)
	case ^Scope_Rule:
		return (^Node_Header)(v)
	case ^Starting_Style_Rule:
		return (^Node_Header)(v)
	case ^Layer_Block_Rule:
		return (^Node_Header)(v)
	case ^Document_Rule:
		return (^Node_Header)(v)
	case ^Layer_Statement_Rule:
		return (^Node_Header)(v)
	case ^Import_Rule:
		return (^Node_Header)(v)
	case ^Namespace_Rule:
		return (^Node_Header)(v)
	case ^Charset_Rule:
		return (^Node_Header)(v)
	case ^Custom_Media_Rule:
		return (^Node_Header)(v)
	case ^Keyframes_Rule:
		return (^Node_Header)(v)
	case ^Keyframe_Block:
		return (^Node_Header)(v)
	case ^Property_Rule:
		return (^Node_Header)(v)
	case ^Position_Try_Rule:
		return (^Node_Header)(v)
	case ^View_Transition_Rule:
		return (^Node_Header)(v)
	case ^Font_Face_Rule:
		return (^Node_Header)(v)
	case ^Counter_Style_Rule:
		return (^Node_Header)(v)
	case ^Color_Profile_Rule:
		return (^Node_Header)(v)
	case ^Font_Palette_Values_Rule:
		return (^Node_Header)(v)
	case ^Font_Feature_Values_Rule:
		return (^Node_Header)(v)
	case ^Font_Feature_Block_Rule:
		return (^Node_Header)(v)
	case ^Page_Rule:
		return (^Node_Header)(v)
	case ^Page_Margin_Rule:
		return (^Node_Header)(v)
	case ^Viewport_Rule:
		return (^Node_Header)(v)
	case ^Function_Rule:
		return (^Node_Header)(v)
	case ^Css_Module_Value_Rule:
		return (^Node_Header)(v)
	case ^Tailwind_At_Rule:
		return (^Node_Header)(v)
	case ^Unknown_At_Rule:
		return (^Node_Header)(v)
	case ^Supports_Not:
		return (^Node_Header)(v)
	case ^Supports_Binary:
		return (^Node_Header)(v)
	case ^Supports_Decl:
		return (^Node_Header)(v)
	case ^Supports_Feature_Test:
		return (^Node_Header)(v)
	case ^Container_Not:
		return (^Node_Header)(v)
	case ^Container_Binary:
		return (^Node_Header)(v)
	case ^Container_Size_Query:
		return (^Node_Header)(v)
	case ^Container_Style_Query:
		return (^Node_Header)(v)
	case ^Container_Scroll_State_Query:
		return (^Node_Header)(v)
	case ^Container_Anchored_Query:
		return (^Node_Header)(v)
	}
	return nil
}

@(private = "package", require_results)
_node_kind_safe :: proc "contextless" (n: Css_Node) -> Css_Node_Kind {
	switch v in n {
	case ^Stylesheet:
		return .Stylesheet if v != nil else .Invalid
	case ^Style_Rule:
		return .Style_Rule if v != nil else .Invalid
	case ^Nested_Declarations:
		return .Nested_Declarations if v != nil else .Invalid
	case ^Declaration:
		return .Declaration if v != nil else .Invalid
	case ^Empty_Stmt:
		return .Empty_Stmt if v != nil else .Invalid
	case ^Bogus_Rule:
		return .Bogus_Rule if v != nil else .Invalid
	case ^Bogus_Decl:
		return .Bogus_Decl if v != nil else .Invalid
	case ^Bogus_Selector:
		return .Bogus_Selector if v != nil else .Invalid
	case ^Bogus_Sub_Selector:
		return .Bogus_Sub_Selector if v != nil else .Invalid
	case ^Bogus_At_Rule:
		return .Bogus_At_Rule if v != nil else .Invalid
	case ^Function_Value:
		return .Function_Value if v != nil else .Invalid
	case ^Simple_Block_Value:
		return .Simple_Block_Value if v != nil else .Invalid
	case ^If_Function_Value:
		return .If_Function_Value if v != nil else .Invalid
	case ^Attr_Function_Value:
		return .Attr_Function_Value if v != nil else .Invalid
	case ^Complex_Selector:
		return .Complex_Selector if v != nil else .Invalid
	case ^Compound_Selector:
		return .Compound_Selector if v != nil else .Invalid
	case ^Type_Selector:
		return .Type_Selector if v != nil else .Invalid
	case ^Id_Selector:
		return .Id_Selector if v != nil else .Invalid
	case ^Class_Selector:
		return .Class_Selector if v != nil else .Invalid
	case ^Nesting_Selector:
		return .Nesting_Selector if v != nil else .Invalid
	case ^Attr_Selector:
		return .Attr_Selector if v != nil else .Invalid
	case ^Nth_Selector:
		return .Nth_Selector if v != nil else .Invalid
	case ^Pseudo_Class_Selector:
		return .Pseudo_Class_Selector if v != nil else .Invalid
	case ^Pseudo_Element_Selector:
		return .Pseudo_Element_Selector if v != nil else .Invalid
	case ^Media_Rule:
		return .Media_Rule if v != nil else .Invalid
	case ^Supports_Rule:
		return .Supports_Rule if v != nil else .Invalid
	case ^Container_Rule:
		return .Container_Rule if v != nil else .Invalid
	case ^Scope_Rule:
		return .Scope_Rule if v != nil else .Invalid
	case ^Starting_Style_Rule:
		return .Starting_Style_Rule if v != nil else .Invalid
	case ^Layer_Block_Rule:
		return .Layer_Block_Rule if v != nil else .Invalid
	case ^Document_Rule:
		return .Document_Rule if v != nil else .Invalid
	case ^Layer_Statement_Rule:
		return .Layer_Statement_Rule if v != nil else .Invalid
	case ^Import_Rule:
		return .Import_Rule if v != nil else .Invalid
	case ^Namespace_Rule:
		return .Namespace_Rule if v != nil else .Invalid
	case ^Charset_Rule:
		return .Charset_Rule if v != nil else .Invalid
	case ^Custom_Media_Rule:
		return .Custom_Media_Rule if v != nil else .Invalid
	case ^Keyframes_Rule:
		return .Keyframes_Rule if v != nil else .Invalid
	case ^Keyframe_Block:
		return .Keyframe_Block if v != nil else .Invalid
	case ^Property_Rule:
		return .Property_Rule if v != nil else .Invalid
	case ^Position_Try_Rule:
		return .Position_Try_Rule if v != nil else .Invalid
	case ^View_Transition_Rule:
		return .View_Transition_Rule if v != nil else .Invalid
	case ^Font_Face_Rule:
		return .Font_Face_Rule if v != nil else .Invalid
	case ^Counter_Style_Rule:
		return .Counter_Style_Rule if v != nil else .Invalid
	case ^Color_Profile_Rule:
		return .Color_Profile_Rule if v != nil else .Invalid
	case ^Font_Palette_Values_Rule:
		return .Font_Palette_Values_Rule if v != nil else .Invalid
	case ^Font_Feature_Values_Rule:
		return .Font_Feature_Values_Rule if v != nil else .Invalid
	case ^Font_Feature_Block_Rule:
		return .Font_Feature_Block_Rule if v != nil else .Invalid
	case ^Page_Rule:
		return .Page_Rule if v != nil else .Invalid
	case ^Page_Margin_Rule:
		return .Page_Margin_Rule if v != nil else .Invalid
	case ^Viewport_Rule:
		return .Viewport_Rule if v != nil else .Invalid
	case ^Function_Rule:
		return .Function_Rule if v != nil else .Invalid
	case ^Css_Module_Value_Rule:
		return .Css_Module_Value_Rule if v != nil else .Invalid
	case ^Tailwind_At_Rule:
		return .Tailwind_At_Rule if v != nil else .Invalid
	case ^Unknown_At_Rule:
		return .Unknown_At_Rule if v != nil else .Invalid
	case ^Supports_Not:
		return .Supports_Not if v != nil else .Invalid
	case ^Supports_Binary:
		return .Supports_Binary if v != nil else .Invalid
	case ^Supports_Decl:
		return .Supports_Decl if v != nil else .Invalid
	case ^Supports_Feature_Test:
		return .Supports_Feature_Test if v != nil else .Invalid
	case ^Container_Not:
		return .Container_Not if v != nil else .Invalid
	case ^Container_Binary:
		return .Container_Binary if v != nil else .Invalid
	case ^Container_Size_Query:
		return .Container_Size_Query if v != nil else .Invalid
	case ^Container_Style_Query:
		return .Container_Style_Query if v != nil else .Invalid
	case ^Container_Scroll_State_Query:
		return .Container_Scroll_State_Query if v != nil else .Invalid
	case ^Container_Anchored_Query:
		return .Container_Anchored_Query if v != nil else .Invalid
	}
	return .Invalid
}
