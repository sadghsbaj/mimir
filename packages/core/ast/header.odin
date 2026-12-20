#+vet explicit-allocators
package ast

import "base:intrinsics"
import sp "mimir:span"
import "mimir:syntax"

// Common prefix shared by every concrete AST struct (verified by core:reflect tests).
// Note: sp.Span is 8-byte aligned, so Node_Header has size 16 and align 8;
// bytes +12..+15 belong to each concrete struct's packed metadata slot and are never accessed via Node_Header.
Node_Header :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
}

#assert(size_of(Node_Header) == 16 && align_of(Node_Header) == 8)
#assert(offset_of(Node_Header, span) == 0 && offset_of(Node_Header, id) == 8)

// Compile-time toggle for exhaustive-switch differential header extraction.
MIMIR_SAFE_AST_HEADER :: #config(MIMIR_SAFE_AST_HEADER, false)

// Memory representation of every 16-byte all-pointer primary AST union (`!no_nil`, `!shared_nil`, tag @ +8).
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
_header_id :: #force_inline proc "contextless" (hdr: ^Node_Header) -> syntax.Node_Id {
	if hdr == nil {
		return syntax.NODE_ID_NONE
	}
	return hdr.id
}

// =============================================================================
// Ast_Node O(1) Header & Kind Accessors
// =============================================================================

@(require_results)
node_rawptr :: #force_inline proc "contextless" (n: Ast_Node) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return rawptr(_node_header_safe(n))
	} else {
		return rawptr(_primary_header(n))
	}
}

@(require_results)
node_span :: #force_inline proc "contextless" (n: Ast_Node) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return _header_span(_node_header_safe(n))
	} else {
		return _header_span(_primary_header(n))
	}
}

@(require_results)
node_id :: #force_inline proc "contextless" (n: Ast_Node) -> syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return _header_id(_node_header_safe(n))
	} else {
		return _header_id(_primary_header(n))
	}
}

set_node_id :: #force_inline proc "contextless" (n: Ast_Node, id: syntax.Node_Id) {
	when MIMIR_SAFE_AST_HEADER {
		hdr := _node_header_safe(n)
	} else {
		hdr := _primary_header(n)
	}
	if hdr != nil {
		hdr.id = id
	}
}

// 1-based Ast_Node union tag for ^Host_Expr (appended after the 179 contiguous JS/TS variants)
// and the 6 contiguous JSX/TSX variants (tags 181..=186 -> Ast_Kind 196..=201).
@(private = "file")
AST_NODE_TAG_HOST_EXPR :: uintptr(180)
@(private = "file")
AST_NODE_TAG_JSX_START :: uintptr(181)
@(private = "file")
AST_NODE_JSX_KIND_OFFSET :: uintptr(u8(Ast_Kind.Jsx_Element)) - AST_NODE_TAG_JSX_START

// Return the concrete Ast_Kind of n, or .Invalid if n is nil or typed-nil.
@(require_results)
node_kind :: #force_inline proc "contextless" (n: Ast_Node) -> Ast_Kind {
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
		if intrinsics.likely(raw._tag < AST_NODE_TAG_HOST_EXPR) {
			return Ast_Kind(raw._tag)
		}
		if raw._tag == AST_NODE_TAG_HOST_EXPR {
			return .Host_Expr
		}
		return Ast_Kind(raw._tag + AST_NODE_JSX_KIND_OFFSET)
	}
}

// =============================================================================
// Primary 16B Union O(1) Accessors
// =============================================================================

@(require_results)
expr_rawptr :: #force_inline proc "contextless" (e: Expr) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(expr_to_node(e))
	} else {
		return rawptr(_primary_header(e))
	}
}

@(require_results)
expr_span :: #force_inline proc "contextless" (e: Expr) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(expr_to_node(e))
	} else {
		return _header_span(_primary_header(e))
	}
}

@(require_results)
expr_id :: #force_inline proc "contextless" (e: Expr) -> syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(expr_to_node(e))
	} else {
		return _header_id(_primary_header(e))
	}
}

@(require_results)
stmt_rawptr :: #force_inline proc "contextless" (s: Stmt) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(stmt_to_node(s))
	} else {
		return rawptr(_primary_header(s))
	}
}

@(require_results)
stmt_span :: #force_inline proc "contextless" (s: Stmt) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(stmt_to_node(s))
	} else {
		return _header_span(_primary_header(s))
	}
}

@(require_results)
stmt_id :: #force_inline proc "contextless" (s: Stmt) -> syntax.Node_Id {
	when MIMIR_SAFE_AST_HEADER {
		return node_id(stmt_to_node(s))
	} else {
		return _header_id(_primary_header(s))
	}
}

@(require_results)
decl_span :: #force_inline proc "contextless" (d: Decl) -> sp.Span {
	return _header_span(_primary_header(d))
}

@(require_results)
module_decl_span :: #force_inline proc "contextless" (m: Module_Decl) -> sp.Span {
	return _header_span(_primary_header(m))
}

@(require_results)
ts_type_rawptr :: #force_inline proc "contextless" (t: Ts_Type) -> rawptr {
	when MIMIR_SAFE_AST_HEADER {
		return node_rawptr(ts_type_to_node(t))
	} else {
		return rawptr(_primary_header(t))
	}
}

@(require_results)
ts_type_span :: #force_inline proc "contextless" (t: Ts_Type) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		return node_span(ts_type_to_node(t))
	} else {
		return _header_span(_primary_header(t))
	}
}

// Return the Ts_Type_Name of a Ts_Type_Reference (`^Ts_Qualified_Name` if qualified, else `&r.ident`).
@(require_results)
ts_type_ref_name :: #force_inline proc "contextless" (r: ^Ts_Type_Reference) -> Ts_Type_Name {
	if r == nil {
		return nil
	}
	if r.qualified != nil {
		return r.qualified
	}
	return &r.ident
}

// Return the Property_Key of a Ts_Property_Signature (`n.key` if non-nil, else `&n.ident_key`).
@(require_results)
ts_property_signature_key :: #force_inline proc "contextless" (n: ^Ts_Property_Signature) -> Property_Key {
	if n == nil {
		return nil
	}
	if n.key != nil {
		return n.key
	}
	return &n.ident_key
}

// Return the Property_Key of an Object_Property (`n.key` if non-nil, else `&n.ident_key`).
@(require_results)
object_property_key :: #force_inline proc "contextless" (n: ^Object_Property) -> Property_Key {
	if n == nil {
		return nil
	}
	if n.key != nil {
		return n.key
	}
	return &n.ident_key
}

// Return the Property_Key of a Binding_Property (`n.key` if non-nil, else `&n.ident_key`).
@(require_results)
binding_property_key :: #force_inline proc "contextless" (n: ^Binding_Property) -> Property_Key {
	if n == nil {
		return nil
	}
	if n.key != nil {
		return n.key
	}
	return &n.ident_key
}

@(require_results)
pattern_span :: #force_inline proc "contextless" (p: Binding_Pattern) -> sp.Span {
	return _header_span(_primary_header(p))
}

@(require_results)
assign_target_span :: #force_inline proc "contextless" (a: Assign_Target) -> sp.Span {
	return _header_span(_primary_header(a))
}

@(require_results)
simple_assign_target_span :: #force_inline proc "contextless" (a: Simple_Assign_Target) -> sp.Span {
	return _header_span(_primary_header(a))
}

@(require_results)
class_element_span :: #force_inline proc "contextless" (c: Class_Element) -> sp.Span {
	return _header_span(_primary_header(c))
}

@(require_results)
object_property_kind_span :: #force_inline proc "contextless" (p: Object_Property_Kind) -> sp.Span {
	return _header_span(_primary_header(p))
}

@(require_results)
member_expr_span :: #force_inline proc "contextless" (m: Member_Expr) -> sp.Span {
	return _header_span(_primary_header(m))
}

@(require_results)
chain_elem_span :: #force_inline proc "contextless" (c: Chain_Elem) -> sp.Span {
	return _header_span(_primary_header(c))
}

@(require_results)
ts_signature_span :: #force_inline proc "contextless" (s: Ts_Signature) -> sp.Span {
	return _header_span(_primary_header(s))
}

@(require_results)
jsx_member_expr_object_span :: #force_inline proc "contextless" (o: Jsx_Member_Expression_Object) -> sp.Span {
	return _header_span(_primary_header(o))
}

// 1-based union tag count of `Expr` variants (tags 1..=46), shared identically as the prefix
// of `Argument` (tag 47 = ^Spread_Element), `Array_Elem` (tag 47 = ^Spread_Element, 48 = ^Elision),
// and `Property_Key` (tag 47 = ^Ident_Name, 48 = ^Private_Ident).
@(private = "package")
EXPR_VARIANT_COUNT :: uintptr(46)

// 1-based union tag count of `Ts_Type` variants (tags 1..=38), shared identically as the prefix
// of `Ts_Tuple_Elem` (tag 39 = ^Ts_Optional_Type, 40 = ^Ts_Rest_Type).
@(private = "package")
TS_TYPE_VARIANT_COUNT :: uintptr(38)

@(require_results)
property_key_span :: #force_inline proc "contextless" (k: Property_Key) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		if id, ok := k.(^Ident_Name); ok {
			return id.span if id != nil else sp.SPAN_NONE
		}
		if priv, ok := k.(^Private_Ident); ok {
			return priv.span if priv != nil else sp.SPAN_NONE
		}
		if e, ok := property_key_as_expr(k); ok {
			return expr_span(e)
		}
		return sp.SPAN_NONE
	} else {
		return _header_span(_primary_header(k))
	}
}

@(require_results)
ts_tuple_elem_span :: #force_inline proc "contextless" (e: Ts_Tuple_Elem) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		if opt, ok := e.(^Ts_Optional_Type); ok {
			return opt.span if opt != nil else sp.SPAN_NONE
		}
		if rest, ok := e.(^Ts_Rest_Type); ok {
			return rest.span if rest != nil else sp.SPAN_NONE
		}
		if t, ok := ts_tuple_elem_as_type(e); ok {
			return ts_type_span(t)
		}
		return sp.SPAN_NONE
	} else {
		return _header_span(_primary_header(e))
	}
}

// Zero-cost O(1) conversion from `Expr` to flattened 16B `Property_Key`.
@(require_results)
expr_to_property_key :: #force_inline proc "contextless" (e: Expr) -> Property_Key {
	when MIMIR_SAFE_AST_HEADER {
		return _expr_to_property_key_safe(e)
	} else {
		return transmute(Property_Key)e
	}
}

// Zero-cost O(1) narrowing from flattened 16B `Property_Key` to `Expr`.
// Returns `(nil, false)` for `nil`, `^Ident_Name`, or `^Private_Ident`.
@(require_results)
property_key_as_expr :: #force_inline proc "contextless" (k: Property_Key) -> (Expr, bool) {
	when MIMIR_SAFE_AST_HEADER {
		return _property_key_as_expr_safe(k)
	} else {
		raw := transmute(Raw_Ptr_Union)k
		if raw._tag == 0 || raw._tag > EXPR_VARIANT_COUNT {
			return nil, false
		}
		return transmute(Expr)k, true
	}
}

// Zero-cost O(1) conversion from `Ts_Type` to flattened 16B `Ts_Tuple_Elem`.
@(require_results)
ts_type_to_tuple_elem :: #force_inline proc "contextless" (t: Ts_Type) -> Ts_Tuple_Elem {
	when MIMIR_SAFE_AST_HEADER {
		return _ts_type_to_tuple_elem_safe(t)
	} else {
		return transmute(Ts_Tuple_Elem)t
	}
}

// Zero-cost O(1) narrowing from flattened 16B `Ts_Tuple_Elem` to `Ts_Type`.
// Returns `(nil, false)` for `nil`, `^Ts_Optional_Type`, or `^Ts_Rest_Type`.
@(require_results)
ts_tuple_elem_as_type :: #force_inline proc "contextless" (e: Ts_Tuple_Elem) -> (Ts_Type, bool) {
	when MIMIR_SAFE_AST_HEADER {
		return _ts_tuple_elem_as_type_safe(e)
	} else {
		raw := transmute(Raw_Ptr_Union)e
		if raw._tag == 0 || raw._tag > TS_TYPE_VARIANT_COUNT {
			return nil, false
		}
		return transmute(Ts_Type)e, true
	}
}

@(require_results)
argument_span :: #force_inline proc "contextless" (a: Argument) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		if spread, ok := a.(^Spread_Element); ok {
			return spread.span if spread != nil else sp.SPAN_NONE
		}
		if e, ok := argument_as_expr(a); ok {
			return expr_span(e)
		}
		return sp.SPAN_NONE
	} else {
		return _header_span(_primary_header(a))
	}
}

@(require_results)
array_elem_span :: #force_inline proc "contextless" (e: Array_Elem) -> sp.Span {
	when MIMIR_SAFE_AST_HEADER {
		if spread, ok := e.(^Spread_Element); ok {
			return spread.span if spread != nil else sp.SPAN_NONE
		}
		if el, ok := e.(^Elision); ok {
			return el.span if el != nil else sp.SPAN_NONE
		}
		if ex, ok := array_elem_as_expr(e); ok {
			return expr_span(ex)
		}
		return sp.SPAN_NONE
	} else {
		return _header_span(_primary_header(e))
	}
}

// Zero-cost O(1) conversion from `Expr` to flattened 16B `Argument`.
@(require_results)
expr_to_argument :: #force_inline proc "contextless" (e: Expr) -> Argument {
	when MIMIR_SAFE_AST_HEADER {
		return _expr_to_argument_safe(e)
	} else {
		return transmute(Argument)e
	}
}

// Zero-cost O(1) narrowing from flattened 16B `Argument` to `Expr`.
// Returns `(nil, false)` for `nil` or `^Spread_Element`.
@(require_results)
argument_as_expr :: #force_inline proc "contextless" (a: Argument) -> (Expr, bool) {
	when MIMIR_SAFE_AST_HEADER {
		return _argument_as_expr_safe(a)
	} else {
		raw := transmute(Raw_Ptr_Union)a
		if raw._tag == 0 || raw._tag > EXPR_VARIANT_COUNT {
			return nil, false
		}
		return transmute(Expr)a, true
	}
}

// Zero-cost O(1) conversion from `Expr` to flattened 16B `Array_Elem`.
@(require_results)
expr_to_array_elem :: #force_inline proc "contextless" (e: Expr) -> Array_Elem {
	when MIMIR_SAFE_AST_HEADER {
		return _expr_to_array_elem_safe(e)
	} else {
		return transmute(Array_Elem)e
	}
}

// Zero-cost O(1) narrowing from flattened 16B `Array_Elem` to `Expr`.
// Returns `(nil, false)` for `nil`, `^Spread_Element`, or `^Elision`.
@(require_results)
array_elem_as_expr :: #force_inline proc "contextless" (el: Array_Elem) -> (Expr, bool) {
	when MIMIR_SAFE_AST_HEADER {
		return _array_elem_as_expr_safe(el)
	} else {
		raw := transmute(Raw_Ptr_Union)el
		if raw._tag == 0 || raw._tag > EXPR_VARIANT_COUNT {
			return nil, false
		}
		return transmute(Expr)el, true
	}
}

// =============================================================================
// Flat & Value-Inlined JSX Span Accessors
// =============================================================================

@(require_results)
jsx_element_name_span :: proc "contextless" (n: Jsx_Element_Name) -> sp.Span {
	switch v in n {
	case Jsx_Identifier:
		return v.span
	case ^Ident_Ref:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Jsx_Namespaced_Name:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Jsx_Member_Expression:
		return v.span if v != nil else sp.SPAN_NONE
	case ^This_Expr:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

@(require_results)
jsx_attribute_item_span :: #force_inline proc "contextless" (a: Jsx_Attribute_Item) -> sp.Span {
	return a.span
}

@(require_results)
jsx_attribute_name_span :: #force_inline proc "contextless" (a: Jsx_Attribute_Item) -> sp.Span {
	if a.kind == .Spread {
		return sp.SPAN_NONE
	}
	if a.is_namespaced {
		return a.name.namespaced.span if a.name.namespaced != nil else sp.SPAN_NONE
	}
	return sp.from_bounds(a.span.start, a.span.start + u32(len(a.name.ident)))
}

@(require_results)
jsx_child_span :: #force_inline proc "contextless" (c: Jsx_Child) -> sp.Span {
	return c.span
}

// Interior span between `{` and `}` for an empty JSX expression container `{}` / `{/* comment */}`.
@(require_results)
jsx_empty_expr_inner_span :: #force_inline proc "contextless" (container_span: sp.Span) -> sp.Span {
	inner_start := min(container_span.start + 1, container_span.end)
	inner_end := container_span.end - 1 if container_span.end > inner_start else inner_start
	return sp.from_bounds(inner_start, inner_end)
}

// =============================================================================
// Wrapper 24B Union Span Accessors
// =============================================================================

@(require_results)
for_init_span :: proc "contextless" (i: For_Init) -> sp.Span {
	switch v in i {
	case ^Variable_Declaration:
		return v.span if v != nil else sp.SPAN_NONE
	case Expr:
		return expr_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
for_left_span :: proc "contextless" (l: For_Left) -> sp.Span {
	switch v in l {
	case ^Variable_Declaration:
		return v.span if v != nil else sp.SPAN_NONE
	case Assign_Target:
		return assign_target_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
export_default_decl_kind_span :: proc "contextless" (d: Export_Default_Decl_Kind) -> sp.Span {
	switch v in d {
	case ^Function_Node:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Class_Node:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Ts_Interface_Declaration:
		return v.span if v != nil else sp.SPAN_NONE
	case Expr:
		return expr_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
arrow_body_span :: proc "contextless" (b: Arrow_Function_Body) -> sp.Span {
	switch v in b {
	case ^Function_Body:
		return v.span if v != nil else sp.SPAN_NONE
	case Expr:
		return expr_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
array_pattern_elem_span :: proc "contextless" (e: Array_Pattern_Elem) -> sp.Span {
	switch v in e {
	case ^Elision:
		return v.span if v != nil else sp.SPAN_NONE
	case Binding_Pattern:
		return pattern_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
assign_target_maybe_default_span :: proc "contextless" (t: Assign_Target_Maybe_Default) -> sp.Span {
	switch v in t {
	case ^Assign_Target_With_Default:
		return v.span if v != nil else sp.SPAN_NONE
	case Assign_Target:
		return assign_target_span(v)
	}
	return sp.SPAN_NONE
}

@(require_results)
array_assign_target_elem_span :: proc "contextless" (e: Array_Assign_Target_Elem) -> sp.Span {
	switch v in e {
	case ^Elision:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Assign_Target_With_Default:
		return v.span if v != nil else sp.SPAN_NONE
	case Assign_Target:
		return assign_target_span(v)
	}
	return sp.SPAN_NONE
}

// Unwrap any nested Paren_Expr wrappers around e, returning the innermost expression.
@(require_results)
expr_without_parens :: proc "contextless" (e: Expr) -> Expr {
	cur := e
	for {
		p, ok := cur.(^Paren_Expr)
		if !ok || p == nil {
			return cur
		}
		cur = p.expression
	}
}

// =============================================================================
// Typed Upcast Helpers (nil & typed-nil safe)
// =============================================================================

@(require_results)
expr_to_node :: proc "contextless" (e: Expr) -> Ast_Node {
	switch v in e {
	case ^Invalid_Expr:
		return v if v != nil else nil
	case ^Host_Expr:
		return v if v != nil else nil
	case ^Boolean_Literal:
		return v if v != nil else nil
	case ^Null_Literal:
		return v if v != nil else nil
	case ^Numeric_Literal:
		return v if v != nil else nil
	case ^BigInt_Literal:
		return v if v != nil else nil
	case ^String_Literal:
		return v if v != nil else nil
	case ^RegExp_Literal:
		return v if v != nil else nil
	case ^Ident_Ref:
		return v if v != nil else nil
	case ^This_Expr:
		return v if v != nil else nil
	case ^Super_Expr:
		return v if v != nil else nil
	case ^Array_Expr:
		return v if v != nil else nil
	case ^Object_Expr:
		return v if v != nil else nil
	case ^Function_Node:
		return v if v != nil else nil
	case ^Arrow_Function_Expr:
		return v if v != nil else nil
	case ^Class_Node:
		return v if v != nil else nil
	case ^Template_Literal:
		return v if v != nil else nil
	case ^Tagged_Template_Expr:
		return v if v != nil else nil
	case ^Computed_Member_Expr:
		return v if v != nil else nil
	case ^Static_Member_Expr:
		return v if v != nil else nil
	case ^Private_Field_Expr:
		return v if v != nil else nil
	case ^Call_Expr:
		return v if v != nil else nil
	case ^New_Expr:
		return v if v != nil else nil
	case ^Import_Meta:
		return v if v != nil else nil
	case ^New_Target:
		return v if v != nil else nil
	case ^Update_Expr:
		return v if v != nil else nil
	case ^Unary_Expr:
		return v if v != nil else nil
	case ^Binary_Expr:
		return v if v != nil else nil
	case ^Private_In_Expr:
		return v if v != nil else nil
	case ^Logical_Expr:
		return v if v != nil else nil
	case ^Conditional_Expr:
		return v if v != nil else nil
	case ^Assignment_Expr:
		return v if v != nil else nil
	case ^Sequence_Expr:
		return v if v != nil else nil
	case ^Await_Expr:
		return v if v != nil else nil
	case ^Chain_Expr:
		return v if v != nil else nil
	case ^Paren_Expr:
		return v if v != nil else nil
	case ^Yield_Expr:
		return v if v != nil else nil
	case ^Import_Expr:
		return v if v != nil else nil
	case ^V8_Intrinsic_Expr:
		return v if v != nil else nil
	case ^Ts_As_Expr:
		return v if v != nil else nil
	case ^Ts_Satisfies_Expr:
		return v if v != nil else nil
	case ^Ts_Type_Assertion:
		return v if v != nil else nil
	case ^Ts_Non_Null_Expr:
		return v if v != nil else nil
	case ^Ts_Instantiation_Expr:
		return v if v != nil else nil
	case ^Jsx_Element:
		return v if v != nil else nil
	case ^Jsx_Fragment:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
stmt_to_node :: proc "contextless" (s: Stmt) -> Ast_Node {
	switch v in s {
	case ^Invalid_Stmt:
		return v if v != nil else nil
	case ^Block_Stmt:
		return v if v != nil else nil
	case ^Empty_Stmt:
		return v if v != nil else nil
	case ^Expr_Stmt:
		return v if v != nil else nil
	case ^If_Stmt:
		return v if v != nil else nil
	case ^Do_While_Stmt:
		return v if v != nil else nil
	case ^While_Stmt:
		return v if v != nil else nil
	case ^For_Stmt:
		return v if v != nil else nil
	case ^For_In_Stmt:
		return v if v != nil else nil
	case ^For_Of_Stmt:
		return v if v != nil else nil
	case ^Continue_Stmt:
		return v if v != nil else nil
	case ^Break_Stmt:
		return v if v != nil else nil
	case ^Return_Stmt:
		return v if v != nil else nil
	case ^With_Stmt:
		return v if v != nil else nil
	case ^Switch_Stmt:
		return v if v != nil else nil
	case ^Labeled_Stmt:
		return v if v != nil else nil
	case ^Throw_Stmt:
		return v if v != nil else nil
	case ^Try_Stmt:
		return v if v != nil else nil
	case ^Debugger_Stmt:
		return v if v != nil else nil
	case ^Variable_Declaration:
		return v if v != nil else nil
	case ^Function_Node:
		return v if v != nil else nil
	case ^Class_Node:
		return v if v != nil else nil
	case ^Ts_Enum_Declaration:
		return v if v != nil else nil
	case ^Ts_Type_Alias_Declaration:
		return v if v != nil else nil
	case ^Ts_Interface_Declaration:
		return v if v != nil else nil
	case ^Ts_Module_Declaration:
		return v if v != nil else nil
	case ^Ts_Import_Equals_Declaration:
		return v if v != nil else nil
	case ^Import_Declaration:
		return v if v != nil else nil
	case ^Export_Declaration:
		return v if v != nil else nil
	case ^Export_Named_Declaration:
		return v if v != nil else nil
	case ^Export_From_Declaration:
		return v if v != nil else nil
	case ^Export_Default_Declaration:
		return v if v != nil else nil
	case ^Export_All_Declaration:
		return v if v != nil else nil
	case ^Ts_Export_Assignment:
		return v if v != nil else nil
	case ^Ts_Namespace_Export_Declaration:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
decl_to_stmt :: proc "contextless" (d: Decl) -> Stmt {
	switch v in d {
	case ^Variable_Declaration:
		return v if v != nil else nil
	case ^Function_Node:
		return v if v != nil else nil
	case ^Class_Node:
		return v if v != nil else nil
	case ^Ts_Enum_Declaration:
		return v if v != nil else nil
	case ^Ts_Type_Alias_Declaration:
		return v if v != nil else nil
	case ^Ts_Interface_Declaration:
		return v if v != nil else nil
	case ^Ts_Module_Declaration:
		return v if v != nil else nil
	case ^Ts_Import_Equals_Declaration:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
module_decl_to_stmt :: proc "contextless" (m: Module_Decl) -> Stmt {
	switch v in m {
	case ^Import_Declaration:
		return v if v != nil else nil
	case ^Export_Declaration:
		return v if v != nil else nil
	case ^Export_Named_Declaration:
		return v if v != nil else nil
	case ^Export_From_Declaration:
		return v if v != nil else nil
	case ^Export_Default_Declaration:
		return v if v != nil else nil
	case ^Export_All_Declaration:
		return v if v != nil else nil
	case ^Ts_Export_Assignment:
		return v if v != nil else nil
	case ^Ts_Namespace_Export_Declaration:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
member_to_expr :: proc "contextless" (m: Member_Expr) -> Expr {
	switch v in m {
	case ^Computed_Member_Expr:
		return v if v != nil else nil
	case ^Static_Member_Expr:
		return v if v != nil else nil
	case ^Private_Field_Expr:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
ts_type_to_node :: proc "contextless" (t: Ts_Type) -> Ast_Node {
	switch v in t {
	case ^Invalid_Ts_Type:
		return v if v != nil else nil
	case ^Ts_Any_Keyword:
		return v if v != nil else nil
	case ^Ts_BigInt_Keyword:
		return v if v != nil else nil
	case ^Ts_Boolean_Keyword:
		return v if v != nil else nil
	case ^Ts_Intrinsic_Keyword:
		return v if v != nil else nil
	case ^Ts_Never_Keyword:
		return v if v != nil else nil
	case ^Ts_Null_Keyword:
		return v if v != nil else nil
	case ^Ts_Number_Keyword:
		return v if v != nil else nil
	case ^Ts_Object_Keyword:
		return v if v != nil else nil
	case ^Ts_String_Keyword:
		return v if v != nil else nil
	case ^Ts_Symbol_Keyword:
		return v if v != nil else nil
	case ^Ts_This_Type:
		return v if v != nil else nil
	case ^Ts_Undefined_Keyword:
		return v if v != nil else nil
	case ^Ts_Unknown_Keyword:
		return v if v != nil else nil
	case ^Ts_Void_Keyword:
		return v if v != nil else nil
	case ^Ts_Array_Type:
		return v if v != nil else nil
	case ^Ts_Conditional_Type:
		return v if v != nil else nil
	case ^Ts_Constructor_Type:
		return v if v != nil else nil
	case ^Ts_Function_Type:
		return v if v != nil else nil
	case ^Ts_Import_Type:
		return v if v != nil else nil
	case ^Ts_Indexed_Access_Type:
		return v if v != nil else nil
	case ^Ts_Infer_Type:
		return v if v != nil else nil
	case ^Ts_Intersection_Type:
		return v if v != nil else nil
	case ^Ts_Literal_Type:
		return v if v != nil else nil
	case ^Ts_Mapped_Type:
		return v if v != nil else nil
	case ^Ts_Named_Tuple_Member:
		return v if v != nil else nil
	case ^Ts_Parenthesized_Type:
		return v if v != nil else nil
	case ^Ts_Template_Literal_Type:
		return v if v != nil else nil
	case ^Ts_Tuple_Type:
		return v if v != nil else nil
	case ^Ts_Type_Literal:
		return v if v != nil else nil
	case ^Ts_Type_Operator:
		return v if v != nil else nil
	case ^Ts_Type_Predicate:
		return v if v != nil else nil
	case ^Ts_Type_Query:
		return v if v != nil else nil
	case ^Ts_Type_Reference:
		return v if v != nil else nil
	case ^Ts_Union_Type:
		return v if v != nil else nil
	case ^Jsdoc_Nullable_Type:
		return v if v != nil else nil
	case ^Jsdoc_Non_Nullable_Type:
		return v if v != nil else nil
	case ^Jsdoc_Unknown_Type:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
pattern_to_node :: proc "contextless" (p: Binding_Pattern) -> Ast_Node {
	switch v in p {
	case ^Invalid_Binding:
		return v if v != nil else nil
	case ^Binding_Ident:
		return v if v != nil else nil
	case ^Object_Pattern:
		return v if v != nil else nil
	case ^Array_Pattern:
		return v if v != nil else nil
	case ^Assignment_Pattern:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
assign_target_to_node :: proc "contextless" (a: Assign_Target) -> Ast_Node {
	switch v in a {
	case ^Invalid_Expr:
		return v if v != nil else nil
	case ^Ident_Ref:
		return v if v != nil else nil
	case ^Computed_Member_Expr:
		return v if v != nil else nil
	case ^Static_Member_Expr:
		return v if v != nil else nil
	case ^Private_Field_Expr:
		return v if v != nil else nil
	case ^Ts_As_Expr:
		return v if v != nil else nil
	case ^Ts_Satisfies_Expr:
		return v if v != nil else nil
	case ^Ts_Non_Null_Expr:
		return v if v != nil else nil
	case ^Ts_Type_Assertion:
		return v if v != nil else nil
	case ^Array_Assign_Target:
		return v if v != nil else nil
	case ^Object_Assign_Target:
		return v if v != nil else nil
	}
	return nil
}

@(require_results)
simple_assign_target_to_node :: proc "contextless" (a: Simple_Assign_Target) -> Ast_Node {
	switch v in a {
	case ^Invalid_Expr:
		return v if v != nil else nil
	case ^Ident_Ref:
		return v if v != nil else nil
	case ^Computed_Member_Expr:
		return v if v != nil else nil
	case ^Static_Member_Expr:
		return v if v != nil else nil
	case ^Private_Field_Expr:
		return v if v != nil else nil
	case ^Ts_As_Expr:
		return v if v != nil else nil
	case ^Ts_Satisfies_Expr:
		return v if v != nil else nil
	case ^Ts_Non_Null_Expr:
		return v if v != nil else nil
	case ^Ts_Type_Assertion:
		return v if v != nil else nil
	}
	return nil
}

// =============================================================================
// Safe Exhaustive-Switch Differential Mode (`-define:MIMIR_SAFE_AST_HEADER=true`)
// =============================================================================

when MIMIR_SAFE_AST_HEADER {
	@(private = "file", require_results)
	_node_header_safe :: proc "contextless" (n: Ast_Node) -> ^Node_Header {
		switch v in n {
		case ^Program:
			return (^Node_Header)(v)
		case ^Hashbang:
			return (^Node_Header)(v)
		case ^Directive:
			return (^Node_Header)(v)
		case ^Invalid_Expr:
			return (^Node_Header)(v)
		case ^Invalid_Stmt:
			return (^Node_Header)(v)
		case ^Invalid_Binding:
			return (^Node_Header)(v)
		case ^Invalid_Ts_Type:
			return (^Node_Header)(v)
		case ^Ident_Name:
			return (^Node_Header)(v)
		case ^Ident_Ref:
			return (^Node_Header)(v)
		case ^Binding_Ident:
			return (^Node_Header)(v)
		case ^Label_Ident:
			return (^Node_Header)(v)
		case ^Private_Ident:
			return (^Node_Header)(v)
		case ^Boolean_Literal:
			return (^Node_Header)(v)
		case ^Null_Literal:
			return (^Node_Header)(v)
		case ^Numeric_Literal:
			return (^Node_Header)(v)
		case ^BigInt_Literal:
			return (^Node_Header)(v)
		case ^String_Literal:
			return (^Node_Header)(v)
		case ^RegExp_Literal:
			return (^Node_Header)(v)
		case ^This_Expr:
			return (^Node_Header)(v)
		case ^Super_Expr:
			return (^Node_Header)(v)
		case ^Array_Expr:
			return (^Node_Header)(v)
		case ^Elision:
			return (^Node_Header)(v)
		case ^Object_Expr:
			return (^Node_Header)(v)
		case ^Object_Property:
			return (^Node_Header)(v)
		case ^Object_Method_Property:
			return (^Node_Header)(v)
		case ^Template_Literal:
			return (^Node_Header)(v)
		case ^Tagged_Template_Expr:
			return (^Node_Header)(v)
		case ^Template_Element:
			return (^Node_Header)(v)
		case ^Computed_Member_Expr:
			return (^Node_Header)(v)
		case ^Static_Member_Expr:
			return (^Node_Header)(v)
		case ^Private_Field_Expr:
			return (^Node_Header)(v)
		case ^Call_Expr:
			return (^Node_Header)(v)
		case ^New_Expr:
			return (^Node_Header)(v)
		case ^Import_Meta:
			return (^Node_Header)(v)
		case ^New_Target:
			return (^Node_Header)(v)
		case ^Spread_Element:
			return (^Node_Header)(v)
		case ^Update_Expr:
			return (^Node_Header)(v)
		case ^Unary_Expr:
			return (^Node_Header)(v)
		case ^Binary_Expr:
			return (^Node_Header)(v)
		case ^Private_In_Expr:
			return (^Node_Header)(v)
		case ^Logical_Expr:
			return (^Node_Header)(v)
		case ^Conditional_Expr:
			return (^Node_Header)(v)
		case ^Assignment_Expr:
			return (^Node_Header)(v)
		case ^Sequence_Expr:
			return (^Node_Header)(v)
		case ^Await_Expr:
			return (^Node_Header)(v)
		case ^Chain_Expr:
			return (^Node_Header)(v)
		case ^Paren_Expr:
			return (^Node_Header)(v)
		case ^Yield_Expr:
			return (^Node_Header)(v)
		case ^Import_Expr:
			return (^Node_Header)(v)
		case ^Arrow_Function_Expr:
			return (^Node_Header)(v)
		case ^V8_Intrinsic_Expr:
			return (^Node_Header)(v)
		case ^Array_Assign_Target:
			return (^Node_Header)(v)
		case ^Object_Assign_Target:
			return (^Node_Header)(v)
		case ^Assign_Target_Rest:
			return (^Node_Header)(v)
		case ^Assign_Target_With_Default:
			return (^Node_Header)(v)
		case ^Assign_Target_Property_Ident:
			return (^Node_Header)(v)
		case ^Assign_Target_Property_Property:
			return (^Node_Header)(v)
		case ^Block_Stmt:
			return (^Node_Header)(v)
		case ^Variable_Declaration:
			return (^Node_Header)(v)
		case ^Variable_Declarator:
			return (^Node_Header)(v)
		case ^Empty_Stmt:
			return (^Node_Header)(v)
		case ^Expr_Stmt:
			return (^Node_Header)(v)
		case ^If_Stmt:
			return (^Node_Header)(v)
		case ^Do_While_Stmt:
			return (^Node_Header)(v)
		case ^While_Stmt:
			return (^Node_Header)(v)
		case ^For_Stmt:
			return (^Node_Header)(v)
		case ^For_In_Stmt:
			return (^Node_Header)(v)
		case ^For_Of_Stmt:
			return (^Node_Header)(v)
		case ^Continue_Stmt:
			return (^Node_Header)(v)
		case ^Break_Stmt:
			return (^Node_Header)(v)
		case ^Return_Stmt:
			return (^Node_Header)(v)
		case ^With_Stmt:
			return (^Node_Header)(v)
		case ^Switch_Stmt:
			return (^Node_Header)(v)
		case ^Switch_Case:
			return (^Node_Header)(v)
		case ^Labeled_Stmt:
			return (^Node_Header)(v)
		case ^Throw_Stmt:
			return (^Node_Header)(v)
		case ^Try_Stmt:
			return (^Node_Header)(v)
		case ^Catch_Clause:
			return (^Node_Header)(v)
		case ^Catch_Param:
			return (^Node_Header)(v)
		case ^Debugger_Stmt:
			return (^Node_Header)(v)
		case ^Assignment_Pattern:
			return (^Node_Header)(v)
		case ^Object_Pattern:
			return (^Node_Header)(v)
		case ^Binding_Property:
			return (^Node_Header)(v)
		case ^Array_Pattern:
			return (^Node_Header)(v)
		case ^Binding_Rest_Element:
			return (^Node_Header)(v)
		case ^Function_Node:
			return (^Node_Header)(v)
		case ^Formal_Parameters:
			return (^Node_Header)(v)
		case ^Formal_Parameter:
			return (^Node_Header)(v)
		case ^Formal_Parameter_Rest:
			return (^Node_Header)(v)
		case ^Function_Body:
			return (^Node_Header)(v)
		case ^Class_Node:
			return (^Node_Header)(v)
		case ^Class_Body:
			return (^Node_Header)(v)
		case ^Method_Definition:
			return (^Node_Header)(v)
		case ^Property_Definition:
			return (^Node_Header)(v)
		case ^Accessor_Property:
			return (^Node_Header)(v)
		case ^Static_Block:
			return (^Node_Header)(v)
		case ^Decorator:
			return (^Node_Header)(v)
		case ^Import_Declaration:
			return (^Node_Header)(v)
		case ^Import_Specifier:
			return (^Node_Header)(v)
		case ^Import_Default_Specifier:
			return (^Node_Header)(v)
		case ^Import_Namespace_Specifier:
			return (^Node_Header)(v)
		case ^With_Clause:
			return (^Node_Header)(v)
		case ^Import_Attribute:
			return (^Node_Header)(v)
		case ^Export_Declaration:
			return (^Node_Header)(v)
		case ^Export_Named_Declaration:
			return (^Node_Header)(v)
		case ^Export_From_Declaration:
			return (^Node_Header)(v)
		case ^Export_Default_Declaration:
			return (^Node_Header)(v)
		case ^Export_All_Declaration:
			return (^Node_Header)(v)
		case ^Export_Specifier:
			return (^Node_Header)(v)
		case ^Ts_Enum_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Enum_Body:
			return (^Node_Header)(v)
		case ^Ts_Enum_Member:
			return (^Node_Header)(v)
		case ^Ts_Type_Alias_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Interface_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Interface_Body:
			return (^Node_Header)(v)
		case ^Ts_Interface_Heritage:
			return (^Node_Header)(v)
		case ^Ts_Class_Implements:
			return (^Node_Header)(v)
		case ^Ts_Module_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Module_Block:
			return (^Node_Header)(v)
		case ^Ts_Import_Equals_Declaration:
			return (^Node_Header)(v)
		case ^Ts_External_Module_Reference:
			return (^Node_Header)(v)
		case ^Ts_Export_Assignment:
			return (^Node_Header)(v)
		case ^Ts_Namespace_Export_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Property_Signature:
			return (^Node_Header)(v)
		case ^Ts_Index_Signature:
			return (^Node_Header)(v)
		case ^Ts_Index_Signature_Name:
			return (^Node_Header)(v)
		case ^Ts_Call_Signature_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Method_Signature:
			return (^Node_Header)(v)
		case ^Ts_Construct_Signature_Declaration:
			return (^Node_Header)(v)
		case ^Ts_This_Parameter:
			return (^Node_Header)(v)
		case ^Ts_Type_Parameter_Declaration:
			return (^Node_Header)(v)
		case ^Ts_Type_Parameter:
			return (^Node_Header)(v)
		case ^Ts_Type_Parameter_Instantiation:
			return (^Node_Header)(v)
		case ^Ts_As_Expr:
			return (^Node_Header)(v)
		case ^Ts_Satisfies_Expr:
			return (^Node_Header)(v)
		case ^Ts_Type_Assertion:
			return (^Node_Header)(v)
		case ^Ts_Non_Null_Expr:
			return (^Node_Header)(v)
		case ^Ts_Instantiation_Expr:
			return (^Node_Header)(v)
		case ^Ts_Any_Keyword:
			return (^Node_Header)(v)
		case ^Ts_BigInt_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Boolean_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Intrinsic_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Never_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Null_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Number_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Object_Keyword:
			return (^Node_Header)(v)
		case ^Ts_String_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Symbol_Keyword:
			return (^Node_Header)(v)
		case ^Ts_This_Type:
			return (^Node_Header)(v)
		case ^Ts_Undefined_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Unknown_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Void_Keyword:
			return (^Node_Header)(v)
		case ^Ts_Array_Type:
			return (^Node_Header)(v)
		case ^Ts_Conditional_Type:
			return (^Node_Header)(v)
		case ^Ts_Constructor_Type:
			return (^Node_Header)(v)
		case ^Ts_Function_Type:
			return (^Node_Header)(v)
		case ^Ts_Import_Type:
			return (^Node_Header)(v)
		case ^Ts_Import_Type_Qualified_Name:
			return (^Node_Header)(v)
		case ^Ts_Indexed_Access_Type:
			return (^Node_Header)(v)
		case ^Ts_Infer_Type:
			return (^Node_Header)(v)
		case ^Ts_Intersection_Type:
			return (^Node_Header)(v)
		case ^Ts_Literal_Type:
			return (^Node_Header)(v)
		case ^Ts_Mapped_Type:
			return (^Node_Header)(v)
		case ^Ts_Named_Tuple_Member:
			return (^Node_Header)(v)
		case ^Ts_Optional_Type:
			return (^Node_Header)(v)
		case ^Ts_Rest_Type:
			return (^Node_Header)(v)
		case ^Ts_Parenthesized_Type:
			return (^Node_Header)(v)
		case ^Ts_Template_Literal_Type:
			return (^Node_Header)(v)
		case ^Ts_Tuple_Type:
			return (^Node_Header)(v)
		case ^Ts_Type_Literal:
			return (^Node_Header)(v)
		case ^Ts_Type_Operator:
			return (^Node_Header)(v)
		case ^Ts_Type_Predicate:
			return (^Node_Header)(v)
		case ^Ts_Type_Query:
			return (^Node_Header)(v)
		case ^Ts_Type_Reference:
			return (^Node_Header)(v)
		case ^Ts_Qualified_Name:
			return (^Node_Header)(v)
		case ^Ts_Union_Type:
			return (^Node_Header)(v)
		case ^Jsdoc_Nullable_Type:
			return (^Node_Header)(v)
		case ^Jsdoc_Non_Nullable_Type:
			return (^Node_Header)(v)
		case ^Jsdoc_Unknown_Type:
			return (^Node_Header)(v)
		case ^Host_Expr:
			return (^Node_Header)(v)
		case ^Jsx_Element:
			return (^Node_Header)(v)
		case ^Jsx_Fragment:
			return (^Node_Header)(v)
		case ^Jsx_Namespaced_Name:
			return (^Node_Header)(v)
		case ^Jsx_Member_Expression:
			return (^Node_Header)(v)
		case ^Jsx_Spread_Attribute:
			return (^Node_Header)(v)
		case ^Jsx_Spread_Child:
			return (^Node_Header)(v)
		}
		return nil
	}

	@(private = "file", require_results)
	_node_kind_safe :: proc "contextless" (n: Ast_Node) -> Ast_Kind {
		if _node_header_safe(n) == nil {
			return .Invalid
		}
		switch _ in n {
		case ^Program:
			return .Program
		case ^Hashbang:
			return .Hashbang
		case ^Directive:
			return .Directive
		case ^Invalid_Expr:
			return .Invalid_Expr
		case ^Invalid_Stmt:
			return .Invalid_Stmt
		case ^Invalid_Binding:
			return .Invalid_Binding
		case ^Invalid_Ts_Type:
			return .Invalid_Ts_Type
		case ^Ident_Name:
			return .Ident_Name
		case ^Ident_Ref:
			return .Ident_Ref
		case ^Binding_Ident:
			return .Binding_Ident
		case ^Label_Ident:
			return .Label_Ident
		case ^Private_Ident:
			return .Private_Ident
		case ^Boolean_Literal:
			return .Boolean_Literal
		case ^Null_Literal:
			return .Null_Literal
		case ^Numeric_Literal:
			return .Numeric_Literal
		case ^BigInt_Literal:
			return .BigInt_Literal
		case ^String_Literal:
			return .String_Literal
		case ^RegExp_Literal:
			return .RegExp_Literal
		case ^This_Expr:
			return .This_Expr
		case ^Super_Expr:
			return .Super_Expr
		case ^Array_Expr:
			return .Array_Expr
		case ^Elision:
			return .Elision
		case ^Object_Expr:
			return .Object_Expr
		case ^Object_Property:
			return .Object_Property
		case ^Object_Method_Property:
			return .Object_Method_Property
		case ^Template_Literal:
			return .Template_Literal
		case ^Tagged_Template_Expr:
			return .Tagged_Template_Expr
		case ^Template_Element:
			return .Template_Element
		case ^Computed_Member_Expr:
			return .Computed_Member_Expr
		case ^Static_Member_Expr:
			return .Static_Member_Expr
		case ^Private_Field_Expr:
			return .Private_Field_Expr
		case ^Call_Expr:
			return .Call_Expr
		case ^New_Expr:
			return .New_Expr
		case ^Import_Meta:
			return .Import_Meta
		case ^New_Target:
			return .New_Target
		case ^Spread_Element:
			return .Spread_Element
		case ^Update_Expr:
			return .Update_Expr
		case ^Unary_Expr:
			return .Unary_Expr
		case ^Binary_Expr:
			return .Binary_Expr
		case ^Private_In_Expr:
			return .Private_In_Expr
		case ^Logical_Expr:
			return .Logical_Expr
		case ^Conditional_Expr:
			return .Conditional_Expr
		case ^Assignment_Expr:
			return .Assignment_Expr
		case ^Sequence_Expr:
			return .Sequence_Expr
		case ^Await_Expr:
			return .Await_Expr
		case ^Chain_Expr:
			return .Chain_Expr
		case ^Paren_Expr:
			return .Paren_Expr
		case ^Yield_Expr:
			return .Yield_Expr
		case ^Import_Expr:
			return .Import_Expr
		case ^Arrow_Function_Expr:
			return .Arrow_Function_Expr
		case ^V8_Intrinsic_Expr:
			return .V8_Intrinsic_Expr
		case ^Array_Assign_Target:
			return .Array_Assign_Target
		case ^Object_Assign_Target:
			return .Object_Assign_Target
		case ^Assign_Target_Rest:
			return .Assign_Target_Rest
		case ^Assign_Target_With_Default:
			return .Assign_Target_With_Default
		case ^Assign_Target_Property_Ident:
			return .Assign_Target_Property_Ident
		case ^Assign_Target_Property_Property:
			return .Assign_Target_Property_Property
		case ^Block_Stmt:
			return .Block_Stmt
		case ^Variable_Declaration:
			return .Variable_Declaration
		case ^Variable_Declarator:
			return .Variable_Declarator
		case ^Empty_Stmt:
			return .Empty_Stmt
		case ^Expr_Stmt:
			return .Expr_Stmt
		case ^If_Stmt:
			return .If_Stmt
		case ^Do_While_Stmt:
			return .Do_While_Stmt
		case ^While_Stmt:
			return .While_Stmt
		case ^For_Stmt:
			return .For_Stmt
		case ^For_In_Stmt:
			return .For_In_Stmt
		case ^For_Of_Stmt:
			return .For_Of_Stmt
		case ^Continue_Stmt:
			return .Continue_Stmt
		case ^Break_Stmt:
			return .Break_Stmt
		case ^Return_Stmt:
			return .Return_Stmt
		case ^With_Stmt:
			return .With_Stmt
		case ^Switch_Stmt:
			return .Switch_Stmt
		case ^Switch_Case:
			return .Switch_Case
		case ^Labeled_Stmt:
			return .Labeled_Stmt
		case ^Throw_Stmt:
			return .Throw_Stmt
		case ^Try_Stmt:
			return .Try_Stmt
		case ^Catch_Clause:
			return .Catch_Clause
		case ^Catch_Param:
			return .Catch_Param
		case ^Debugger_Stmt:
			return .Debugger_Stmt
		case ^Assignment_Pattern:
			return .Assignment_Pattern
		case ^Object_Pattern:
			return .Object_Pattern
		case ^Binding_Property:
			return .Binding_Property
		case ^Array_Pattern:
			return .Array_Pattern
		case ^Binding_Rest_Element:
			return .Binding_Rest_Element
		case ^Function_Node:
			return .Function_Node
		case ^Formal_Parameters:
			return .Formal_Parameters
		case ^Formal_Parameter:
			return .Formal_Parameter
		case ^Formal_Parameter_Rest:
			return .Formal_Parameter_Rest
		case ^Function_Body:
			return .Function_Body
		case ^Class_Node:
			return .Class_Node
		case ^Class_Body:
			return .Class_Body
		case ^Method_Definition:
			return .Method_Definition
		case ^Property_Definition:
			return .Property_Definition
		case ^Accessor_Property:
			return .Accessor_Property
		case ^Static_Block:
			return .Static_Block
		case ^Decorator:
			return .Decorator
		case ^Import_Declaration:
			return .Import_Declaration
		case ^Import_Specifier:
			return .Import_Specifier
		case ^Import_Default_Specifier:
			return .Import_Default_Specifier
		case ^Import_Namespace_Specifier:
			return .Import_Namespace_Specifier
		case ^With_Clause:
			return .With_Clause
		case ^Import_Attribute:
			return .Import_Attribute
		case ^Export_Declaration:
			return .Export_Declaration
		case ^Export_Named_Declaration:
			return .Export_Named_Declaration
		case ^Export_From_Declaration:
			return .Export_From_Declaration
		case ^Export_Default_Declaration:
			return .Export_Default_Declaration
		case ^Export_All_Declaration:
			return .Export_All_Declaration
		case ^Export_Specifier:
			return .Export_Specifier
		case ^Ts_Enum_Declaration:
			return .Ts_Enum_Declaration
		case ^Ts_Enum_Body:
			return .Ts_Enum_Body
		case ^Ts_Enum_Member:
			return .Ts_Enum_Member
		case ^Ts_Type_Alias_Declaration:
			return .Ts_Type_Alias_Declaration
		case ^Ts_Interface_Declaration:
			return .Ts_Interface_Declaration
		case ^Ts_Interface_Body:
			return .Ts_Interface_Body
		case ^Ts_Interface_Heritage:
			return .Ts_Interface_Heritage
		case ^Ts_Class_Implements:
			return .Ts_Class_Implements
		case ^Ts_Module_Declaration:
			return .Ts_Module_Declaration
		case ^Ts_Module_Block:
			return .Ts_Module_Block
		case ^Ts_Import_Equals_Declaration:
			return .Ts_Import_Equals_Declaration
		case ^Ts_External_Module_Reference:
			return .Ts_External_Module_Reference
		case ^Ts_Export_Assignment:
			return .Ts_Export_Assignment
		case ^Ts_Namespace_Export_Declaration:
			return .Ts_Namespace_Export_Declaration
		case ^Ts_Property_Signature:
			return .Ts_Property_Signature
		case ^Ts_Index_Signature:
			return .Ts_Index_Signature
		case ^Ts_Index_Signature_Name:
			return .Ts_Index_Signature_Name
		case ^Ts_Call_Signature_Declaration:
			return .Ts_Call_Signature_Declaration
		case ^Ts_Method_Signature:
			return .Ts_Method_Signature
		case ^Ts_Construct_Signature_Declaration:
			return .Ts_Construct_Signature_Declaration
		case ^Ts_This_Parameter:
			return .Ts_This_Parameter
		case ^Ts_Type_Parameter_Declaration:
			return .Ts_Type_Parameter_Declaration
		case ^Ts_Type_Parameter:
			return .Ts_Type_Parameter
		case ^Ts_Type_Parameter_Instantiation:
			return .Ts_Type_Parameter_Instantiation
		case ^Ts_As_Expr:
			return .Ts_As_Expr
		case ^Ts_Satisfies_Expr:
			return .Ts_Satisfies_Expr
		case ^Ts_Type_Assertion:
			return .Ts_Type_Assertion
		case ^Ts_Non_Null_Expr:
			return .Ts_Non_Null_Expr
		case ^Ts_Instantiation_Expr:
			return .Ts_Instantiation_Expr
		case ^Ts_Any_Keyword:
			return .Ts_Any_Keyword
		case ^Ts_BigInt_Keyword:
			return .Ts_BigInt_Keyword
		case ^Ts_Boolean_Keyword:
			return .Ts_Boolean_Keyword
		case ^Ts_Intrinsic_Keyword:
			return .Ts_Intrinsic_Keyword
		case ^Ts_Never_Keyword:
			return .Ts_Never_Keyword
		case ^Ts_Null_Keyword:
			return .Ts_Null_Keyword
		case ^Ts_Number_Keyword:
			return .Ts_Number_Keyword
		case ^Ts_Object_Keyword:
			return .Ts_Object_Keyword
		case ^Ts_String_Keyword:
			return .Ts_String_Keyword
		case ^Ts_Symbol_Keyword:
			return .Ts_Symbol_Keyword
		case ^Ts_This_Type:
			return .Ts_This_Type
		case ^Ts_Undefined_Keyword:
			return .Ts_Undefined_Keyword
		case ^Ts_Unknown_Keyword:
			return .Ts_Unknown_Keyword
		case ^Ts_Void_Keyword:
			return .Ts_Void_Keyword
		case ^Ts_Array_Type:
			return .Ts_Array_Type
		case ^Ts_Conditional_Type:
			return .Ts_Conditional_Type
		case ^Ts_Constructor_Type:
			return .Ts_Constructor_Type
		case ^Ts_Function_Type:
			return .Ts_Function_Type
		case ^Ts_Import_Type:
			return .Ts_Import_Type
		case ^Ts_Import_Type_Qualified_Name:
			return .Ts_Import_Type_Qualified_Name
		case ^Ts_Indexed_Access_Type:
			return .Ts_Indexed_Access_Type
		case ^Ts_Infer_Type:
			return .Ts_Infer_Type
		case ^Ts_Intersection_Type:
			return .Ts_Intersection_Type
		case ^Ts_Literal_Type:
			return .Ts_Literal_Type
		case ^Ts_Mapped_Type:
			return .Ts_Mapped_Type
		case ^Ts_Named_Tuple_Member:
			return .Ts_Named_Tuple_Member
		case ^Ts_Optional_Type:
			return .Ts_Optional_Type
		case ^Ts_Rest_Type:
			return .Ts_Rest_Type
		case ^Ts_Parenthesized_Type:
			return .Ts_Parenthesized_Type
		case ^Ts_Template_Literal_Type:
			return .Ts_Template_Literal_Type
		case ^Ts_Tuple_Type:
			return .Ts_Tuple_Type
		case ^Ts_Type_Literal:
			return .Ts_Type_Literal
		case ^Ts_Type_Operator:
			return .Ts_Type_Operator
		case ^Ts_Type_Predicate:
			return .Ts_Type_Predicate
		case ^Ts_Type_Query:
			return .Ts_Type_Query
		case ^Ts_Type_Reference:
			return .Ts_Type_Reference
		case ^Ts_Qualified_Name:
			return .Ts_Qualified_Name
		case ^Ts_Union_Type:
			return .Ts_Union_Type
		case ^Jsdoc_Nullable_Type:
			return .Jsdoc_Nullable_Type
		case ^Jsdoc_Non_Nullable_Type:
			return .Jsdoc_Non_Nullable_Type
		case ^Jsdoc_Unknown_Type:
			return .Jsdoc_Unknown_Type
		case ^Host_Expr:
			return .Host_Expr
		case ^Jsx_Element:
			return .Jsx_Element
		case ^Jsx_Fragment:
			return .Jsx_Fragment
		case ^Jsx_Namespaced_Name:
			return .Jsx_Namespaced_Name
		case ^Jsx_Member_Expression:
			return .Jsx_Member_Expression
		case ^Jsx_Spread_Attribute:
			return .Jsx_Spread_Attribute
		case ^Jsx_Spread_Child:
			return .Jsx_Spread_Child
		}
		return .Invalid
	}

	@(private = "file", require_results)
	_expr_to_argument_safe :: proc "contextless" (e: Expr) -> Argument {
		switch v in e {
		case ^Invalid_Expr:          return v
		case ^Host_Expr:             return v
		case ^Boolean_Literal:       return v
		case ^Null_Literal:          return v
		case ^Numeric_Literal:       return v
		case ^BigInt_Literal:        return v
		case ^String_Literal:        return v
		case ^RegExp_Literal:        return v
		case ^Ident_Ref:             return v
		case ^This_Expr:             return v
		case ^Super_Expr:            return v
		case ^Array_Expr:            return v
		case ^Object_Expr:           return v
		case ^Function_Node:         return v
		case ^Arrow_Function_Expr:   return v
		case ^Class_Node:            return v
		case ^Template_Literal:      return v
		case ^Tagged_Template_Expr:  return v
		case ^Computed_Member_Expr:  return v
		case ^Static_Member_Expr:    return v
		case ^Private_Field_Expr:    return v
		case ^Call_Expr:             return v
		case ^New_Expr:              return v
		case ^Import_Meta:           return v
		case ^New_Target:            return v
		case ^Update_Expr:           return v
		case ^Unary_Expr:            return v
		case ^Binary_Expr:           return v
		case ^Private_In_Expr:       return v
		case ^Logical_Expr:          return v
		case ^Conditional_Expr:      return v
		case ^Assignment_Expr:       return v
		case ^Sequence_Expr:         return v
		case ^Await_Expr:            return v
		case ^Chain_Expr:            return v
		case ^Paren_Expr:            return v
		case ^Yield_Expr:            return v
		case ^Import_Expr:           return v
		case ^V8_Intrinsic_Expr:     return v
		case ^Ts_As_Expr:            return v
		case ^Ts_Satisfies_Expr:     return v
		case ^Ts_Type_Assertion:     return v
		case ^Ts_Non_Null_Expr:      return v
		case ^Ts_Instantiation_Expr: return v
		case ^Jsx_Element:           return v
		case ^Jsx_Fragment:          return v
		}
		return nil
	}

	@(private = "file", require_results)
	_argument_as_expr_safe :: proc "contextless" (a: Argument) -> (Expr, bool) {
		switch v in a {
		case ^Spread_Element:        return nil, false
		case ^Invalid_Expr:          return v, true
		case ^Host_Expr:             return v, true
		case ^Boolean_Literal:       return v, true
		case ^Null_Literal:          return v, true
		case ^Numeric_Literal:       return v, true
		case ^BigInt_Literal:        return v, true
		case ^String_Literal:        return v, true
		case ^RegExp_Literal:        return v, true
		case ^Ident_Ref:             return v, true
		case ^This_Expr:             return v, true
		case ^Super_Expr:            return v, true
		case ^Array_Expr:            return v, true
		case ^Object_Expr:           return v, true
		case ^Function_Node:         return v, true
		case ^Arrow_Function_Expr:   return v, true
		case ^Class_Node:            return v, true
		case ^Template_Literal:      return v, true
		case ^Tagged_Template_Expr:  return v, true
		case ^Computed_Member_Expr:  return v, true
		case ^Static_Member_Expr:    return v, true
		case ^Private_Field_Expr:    return v, true
		case ^Call_Expr:             return v, true
		case ^New_Expr:              return v, true
		case ^Import_Meta:           return v, true
		case ^New_Target:            return v, true
		case ^Update_Expr:           return v, true
		case ^Unary_Expr:            return v, true
		case ^Binary_Expr:           return v, true
		case ^Private_In_Expr:       return v, true
		case ^Logical_Expr:          return v, true
		case ^Conditional_Expr:      return v, true
		case ^Assignment_Expr:       return v, true
		case ^Sequence_Expr:         return v, true
		case ^Await_Expr:            return v, true
		case ^Chain_Expr:            return v, true
		case ^Paren_Expr:            return v, true
		case ^Yield_Expr:            return v, true
		case ^Import_Expr:           return v, true
		case ^V8_Intrinsic_Expr:     return v, true
		case ^Ts_As_Expr:            return v, true
		case ^Ts_Satisfies_Expr:     return v, true
		case ^Ts_Type_Assertion:     return v, true
		case ^Ts_Non_Null_Expr:      return v, true
		case ^Ts_Instantiation_Expr: return v, true
		case ^Jsx_Element:           return v, true
		case ^Jsx_Fragment:          return v, true
		}
		return nil, false
	}

	@(private = "file", require_results)
	_expr_to_array_elem_safe :: proc "contextless" (e: Expr) -> Array_Elem {
		switch v in e {
		case ^Invalid_Expr:          return v
		case ^Host_Expr:             return v
		case ^Boolean_Literal:       return v
		case ^Null_Literal:          return v
		case ^Numeric_Literal:       return v
		case ^BigInt_Literal:        return v
		case ^String_Literal:        return v
		case ^RegExp_Literal:        return v
		case ^Ident_Ref:             return v
		case ^This_Expr:             return v
		case ^Super_Expr:            return v
		case ^Array_Expr:            return v
		case ^Object_Expr:           return v
		case ^Function_Node:         return v
		case ^Arrow_Function_Expr:   return v
		case ^Class_Node:            return v
		case ^Template_Literal:      return v
		case ^Tagged_Template_Expr:  return v
		case ^Computed_Member_Expr:  return v
		case ^Static_Member_Expr:    return v
		case ^Private_Field_Expr:    return v
		case ^Call_Expr:             return v
		case ^New_Expr:              return v
		case ^Import_Meta:           return v
		case ^New_Target:            return v
		case ^Update_Expr:           return v
		case ^Unary_Expr:            return v
		case ^Binary_Expr:           return v
		case ^Private_In_Expr:       return v
		case ^Logical_Expr:          return v
		case ^Conditional_Expr:      return v
		case ^Assignment_Expr:       return v
		case ^Sequence_Expr:         return v
		case ^Await_Expr:            return v
		case ^Chain_Expr:            return v
		case ^Paren_Expr:            return v
		case ^Yield_Expr:            return v
		case ^Import_Expr:           return v
		case ^V8_Intrinsic_Expr:     return v
		case ^Ts_As_Expr:            return v
		case ^Ts_Satisfies_Expr:     return v
		case ^Ts_Type_Assertion:     return v
		case ^Ts_Non_Null_Expr:      return v
		case ^Ts_Instantiation_Expr: return v
		case ^Jsx_Element:           return v
		case ^Jsx_Fragment:          return v
		}
		return nil
	}

	@(private = "file", require_results)
	_array_elem_as_expr_safe :: proc "contextless" (el: Array_Elem) -> (Expr, bool) {
		switch v in el {
		case ^Spread_Element:        return nil, false
		case ^Elision:               return nil, false
		case ^Invalid_Expr:          return v, true
		case ^Host_Expr:             return v, true
		case ^Boolean_Literal:       return v, true
		case ^Null_Literal:          return v, true
		case ^Numeric_Literal:       return v, true
		case ^BigInt_Literal:        return v, true
		case ^String_Literal:        return v, true
		case ^RegExp_Literal:        return v, true
		case ^Ident_Ref:             return v, true
		case ^This_Expr:             return v, true
		case ^Super_Expr:            return v, true
		case ^Array_Expr:            return v, true
		case ^Object_Expr:           return v, true
		case ^Function_Node:         return v, true
		case ^Arrow_Function_Expr:   return v, true
		case ^Class_Node:            return v, true
		case ^Template_Literal:      return v, true
		case ^Tagged_Template_Expr:  return v, true
		case ^Computed_Member_Expr:  return v, true
		case ^Static_Member_Expr:    return v, true
		case ^Private_Field_Expr:    return v, true
		case ^Call_Expr:             return v, true
		case ^New_Expr:              return v, true
		case ^Import_Meta:           return v, true
		case ^New_Target:            return v, true
		case ^Update_Expr:           return v, true
		case ^Unary_Expr:            return v, true
		case ^Binary_Expr:           return v, true
		case ^Private_In_Expr:       return v, true
		case ^Logical_Expr:          return v, true
		case ^Conditional_Expr:      return v, true
		case ^Assignment_Expr:       return v, true
		case ^Sequence_Expr:         return v, true
		case ^Await_Expr:            return v, true
		case ^Chain_Expr:            return v, true
		case ^Paren_Expr:            return v, true
		case ^Yield_Expr:            return v, true
		case ^Import_Expr:           return v, true
		case ^V8_Intrinsic_Expr:     return v, true
		case ^Ts_As_Expr:            return v, true
		case ^Ts_Satisfies_Expr:     return v, true
		case ^Ts_Type_Assertion:     return v, true
		case ^Ts_Non_Null_Expr:      return v, true
		case ^Ts_Instantiation_Expr: return v, true
		case ^Jsx_Element:           return v, true
		case ^Jsx_Fragment:          return v, true
		}
		return nil, false
	}

	@(private = "file", require_results)
	_expr_to_property_key_safe :: proc "contextless" (e: Expr) -> Property_Key {
		switch v in e {
		case ^Invalid_Expr:          return v
		case ^Host_Expr:             return v
		case ^Boolean_Literal:       return v
		case ^Null_Literal:          return v
		case ^Numeric_Literal:       return v
		case ^BigInt_Literal:        return v
		case ^String_Literal:        return v
		case ^RegExp_Literal:        return v
		case ^Ident_Ref:             return v
		case ^This_Expr:             return v
		case ^Super_Expr:            return v
		case ^Array_Expr:            return v
		case ^Object_Expr:           return v
		case ^Function_Node:         return v
		case ^Arrow_Function_Expr:   return v
		case ^Class_Node:            return v
		case ^Template_Literal:      return v
		case ^Tagged_Template_Expr:  return v
		case ^Computed_Member_Expr:  return v
		case ^Static_Member_Expr:    return v
		case ^Private_Field_Expr:    return v
		case ^Call_Expr:             return v
		case ^New_Expr:              return v
		case ^Import_Meta:           return v
		case ^New_Target:            return v
		case ^Update_Expr:           return v
		case ^Unary_Expr:            return v
		case ^Binary_Expr:           return v
		case ^Private_In_Expr:       return v
		case ^Logical_Expr:          return v
		case ^Conditional_Expr:      return v
		case ^Assignment_Expr:       return v
		case ^Sequence_Expr:         return v
		case ^Await_Expr:            return v
		case ^Chain_Expr:            return v
		case ^Paren_Expr:            return v
		case ^Yield_Expr:            return v
		case ^Import_Expr:           return v
		case ^V8_Intrinsic_Expr:     return v
		case ^Ts_As_Expr:            return v
		case ^Ts_Satisfies_Expr:     return v
		case ^Ts_Type_Assertion:     return v
		case ^Ts_Non_Null_Expr:      return v
		case ^Ts_Instantiation_Expr: return v
		case ^Jsx_Element:           return v
		case ^Jsx_Fragment:          return v
		}
		return nil
	}

	@(private = "file", require_results)
	_property_key_as_expr_safe :: proc "contextless" (k: Property_Key) -> (Expr, bool) {
		switch v in k {
		case ^Ident_Name:            return nil, false
		case ^Private_Ident:         return nil, false
		case ^Invalid_Expr:          return v, true
		case ^Host_Expr:             return v, true
		case ^Boolean_Literal:       return v, true
		case ^Null_Literal:          return v, true
		case ^Numeric_Literal:       return v, true
		case ^BigInt_Literal:        return v, true
		case ^String_Literal:        return v, true
		case ^RegExp_Literal:        return v, true
		case ^Ident_Ref:             return v, true
		case ^This_Expr:             return v, true
		case ^Super_Expr:            return v, true
		case ^Array_Expr:            return v, true
		case ^Object_Expr:           return v, true
		case ^Function_Node:         return v, true
		case ^Arrow_Function_Expr:   return v, true
		case ^Class_Node:            return v, true
		case ^Template_Literal:      return v, true
		case ^Tagged_Template_Expr:  return v, true
		case ^Computed_Member_Expr:  return v, true
		case ^Static_Member_Expr:    return v, true
		case ^Private_Field_Expr:    return v, true
		case ^Call_Expr:             return v, true
		case ^New_Expr:              return v, true
		case ^Import_Meta:           return v, true
		case ^New_Target:            return v, true
		case ^Update_Expr:           return v, true
		case ^Unary_Expr:            return v, true
		case ^Binary_Expr:           return v, true
		case ^Private_In_Expr:       return v, true
		case ^Logical_Expr:          return v, true
		case ^Conditional_Expr:      return v, true
		case ^Assignment_Expr:       return v, true
		case ^Sequence_Expr:         return v, true
		case ^Await_Expr:            return v, true
		case ^Chain_Expr:            return v, true
		case ^Paren_Expr:            return v, true
		case ^Yield_Expr:            return v, true
		case ^Import_Expr:           return v, true
		case ^V8_Intrinsic_Expr:     return v, true
		case ^Ts_As_Expr:            return v, true
		case ^Ts_Satisfies_Expr:     return v, true
		case ^Ts_Type_Assertion:     return v, true
		case ^Ts_Non_Null_Expr:      return v, true
		case ^Ts_Instantiation_Expr: return v, true
		case ^Jsx_Element:           return v, true
		case ^Jsx_Fragment:          return v, true
		}
		return nil, false
	}

	@(private = "file", require_results)
	_ts_type_to_tuple_elem_safe :: proc "contextless" (t: Ts_Type) -> Ts_Tuple_Elem {
		switch v in t {
		case ^Invalid_Ts_Type:          return v
		case ^Ts_Any_Keyword:           return v
		case ^Ts_BigInt_Keyword:        return v
		case ^Ts_Boolean_Keyword:       return v
		case ^Ts_Intrinsic_Keyword:     return v
		case ^Ts_Never_Keyword:         return v
		case ^Ts_Null_Keyword:          return v
		case ^Ts_Number_Keyword:        return v
		case ^Ts_Object_Keyword:        return v
		case ^Ts_String_Keyword:        return v
		case ^Ts_Symbol_Keyword:        return v
		case ^Ts_This_Type:             return v
		case ^Ts_Undefined_Keyword:     return v
		case ^Ts_Unknown_Keyword:       return v
		case ^Ts_Void_Keyword:          return v
		case ^Ts_Array_Type:            return v
		case ^Ts_Conditional_Type:      return v
		case ^Ts_Constructor_Type:      return v
		case ^Ts_Function_Type:         return v
		case ^Ts_Import_Type:           return v
		case ^Ts_Indexed_Access_Type:   return v
		case ^Ts_Infer_Type:            return v
		case ^Ts_Intersection_Type:     return v
		case ^Ts_Literal_Type:          return v
		case ^Ts_Mapped_Type:           return v
		case ^Ts_Named_Tuple_Member:    return v
		case ^Ts_Parenthesized_Type:    return v
		case ^Ts_Template_Literal_Type: return v
		case ^Ts_Tuple_Type:            return v
		case ^Ts_Type_Literal:          return v
		case ^Ts_Type_Operator:         return v
		case ^Ts_Type_Predicate:        return v
		case ^Ts_Type_Query:            return v
		case ^Ts_Type_Reference:        return v
		case ^Ts_Union_Type:            return v
		case ^Jsdoc_Nullable_Type:      return v
		case ^Jsdoc_Non_Nullable_Type:  return v
		case ^Jsdoc_Unknown_Type:       return v
		}
		return nil
	}

	@(private = "file", require_results)
	_ts_tuple_elem_as_type_safe :: proc "contextless" (e: Ts_Tuple_Elem) -> (Ts_Type, bool) {
		switch v in e {
		case ^Ts_Optional_Type:         return nil, false
		case ^Ts_Rest_Type:             return nil, false
		case ^Invalid_Ts_Type:          return v, true
		case ^Ts_Any_Keyword:           return v, true
		case ^Ts_BigInt_Keyword:        return v, true
		case ^Ts_Boolean_Keyword:       return v, true
		case ^Ts_Intrinsic_Keyword:     return v, true
		case ^Ts_Never_Keyword:         return v, true
		case ^Ts_Null_Keyword:          return v, true
		case ^Ts_Number_Keyword:        return v, true
		case ^Ts_Object_Keyword:        return v, true
		case ^Ts_String_Keyword:        return v, true
		case ^Ts_Symbol_Keyword:        return v, true
		case ^Ts_This_Type:             return v, true
		case ^Ts_Undefined_Keyword:     return v, true
		case ^Ts_Unknown_Keyword:       return v, true
		case ^Ts_Void_Keyword:          return v, true
		case ^Ts_Array_Type:            return v, true
		case ^Ts_Conditional_Type:      return v, true
		case ^Ts_Constructor_Type:      return v, true
		case ^Ts_Function_Type:         return v, true
		case ^Ts_Import_Type:           return v, true
		case ^Ts_Indexed_Access_Type:   return v, true
		case ^Ts_Infer_Type:            return v, true
		case ^Ts_Intersection_Type:     return v, true
		case ^Ts_Literal_Type:          return v, true
		case ^Ts_Mapped_Type:           return v, true
		case ^Ts_Named_Tuple_Member:    return v, true
		case ^Ts_Parenthesized_Type:    return v, true
		case ^Ts_Template_Literal_Type: return v, true
		case ^Ts_Tuple_Type:            return v, true
		case ^Ts_Type_Literal:          return v, true
		case ^Ts_Type_Operator:         return v, true
		case ^Ts_Type_Predicate:        return v, true
		case ^Ts_Type_Query:            return v, true
		case ^Ts_Type_Reference:        return v, true
		case ^Ts_Union_Type:            return v, true
		case ^Jsdoc_Nullable_Type:      return v, true
		case ^Jsdoc_Non_Nullable_Type:  return v, true
		case ^Jsdoc_Unknown_Type:       return v, true
		}
		return nil, false
	}
}
