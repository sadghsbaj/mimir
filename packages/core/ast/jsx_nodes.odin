#+vet explicit-allocators
package ast

import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// 196..=201: JSX / TSX Nodes (6 Concrete Ast_Node Structs + Value-Inlined Sub-Structs)
// =============================================================================

// --- Value-Inlined JSX Sub-Structs (NOT boxed, NOT in Ast_Node) ---

// JSX identifier (intrinsic tag name, member property, or namespace segment).
// Never creates a JS/TS variable reference.
Jsx_Identifier :: struct {
	span: sp.Span,
	name: string,
}

// Flat 32-byte value-inlined JSX child discriminant.
Jsx_Child_Kind :: enum u8 {
	Text                 = 0,
	Element              = 1,
	Fragment             = 2,
	Expression_Container = 3,
	Spread_Child         = 4,
}

// Raw-union payload for Jsx_Child (16 bytes, align 8).
Jsx_Child_Payload :: struct #raw_union {
	text:     string,
	expr:     Expr,
	element:  ^Jsx_Element,
	fragment: ^Jsx_Fragment,
	spread:   ^Jsx_Spread_Child,
}

// Flat 32-byte value-inlined JSX child inside a Jsx_Element or Jsx_Fragment.
// - `.Text`: `payload.text` is the exact source slice; `only_trivia` is true iff all characters
//   are whitespace and at least one line terminator (`\n`, `\r`, U+2028, U+2029) appears.
// - `.Expression_Container`: `payload.expr == nil` represents an empty expression `{}` / `{/* comment */}`;
//   use `jsx_empty_expr_inner_span(c.span)` for the interior span.
Jsx_Child :: struct {
	span:        sp.Span,
	payload:     Jsx_Child_Payload,
	kind:        Jsx_Child_Kind,
	only_trivia: bool, // used iff kind == .Text
}

// Flat 56-byte value-inlined JSX attribute discriminant.
Jsx_Attr_Kind :: enum u8 {
	Boolean  = 0, // `disabled` (no value)
	String   = 1, // `className="btn"` (value.str, str_flags, value_span)
	Expr     = 2, // `onClick={fn}` (value.expr, value_span; value.expr == nil for empty `{}`)
	Element  = 3, // `icon={<Icon />}` (value.element, value_span)
	Fragment = 4, // `icon={<>...</>}` (value.fragment, value_span)
	Spread   = 5, // `{...props}` (value.spread)
}

// Raw-union attribute name payload for Jsx_Attribute_Item (16 bytes, align 8).
Jsx_Attr_Name_Payload :: struct #raw_union {
	ident:      string,               // valid iff kind != .Spread && !is_namespaced
	namespaced: ^Jsx_Namespaced_Name, // valid iff kind != .Spread && is_namespaced
}

// Raw-union attribute value payload for Jsx_Attribute_Item (16 bytes, align 8).
Jsx_Attr_Value_Payload :: struct #raw_union {
	str:      str.JS_String,
	expr:     Expr,
	element:  ^Jsx_Element,
	fragment: ^Jsx_Fragment,
	spread:   ^Jsx_Spread_Attribute,
}

// Flat 56-byte value-inlined JSX opening-element attribute or spread attribute.
Jsx_Attribute_Item :: struct {
	span:          sp.Span,
	name:          Jsx_Attr_Name_Payload,
	value:         Jsx_Attr_Value_Payload,
	value_span:    sp.Span,
	kind:          Jsx_Attr_Kind,
	is_namespaced: bool,
	str_flags:     String_Lit_Flags,
}

// JSX opening tag (`<Foo<T> bar="1" />` or `<div className={c}>`).
Jsx_Opening_Element :: struct {
	span:           sp.Span,
	name:           Jsx_Element_Name,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	attributes:     []Jsx_Attribute_Item,
	self_closing:   bool,
}

// JSX closing tag (`</Foo>`).
Jsx_Closing_Element :: struct {
	span: sp.Span,
	name: Jsx_Element_Name,
}

// --- 6 Concrete Arena-Allocated JSX Ast_Node Structs (16B Node_Header Prefix) ---

// JSX element (`<Foo a="1">bar</Foo>` or `<Foo />`).
Jsx_Element :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	has_closing:     bool,
	_pad:            [3]u8,
	opening_element: Jsx_Opening_Element,
	closing_element: Jsx_Closing_Element, // valid iff has_closing == true
	children:        []Jsx_Child,
}

// JSX fragment (`<>...</>`).
Jsx_Fragment :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	_pad:         u32,
	opening_span: sp.Span,
	closing_span: sp.Span,
	children:     []Jsx_Child,
}

// JSX namespaced name (`ns:name` in element tag or attribute name).
Jsx_Namespaced_Name :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	_pad:      u32,
	namespace: Jsx_Identifier,
	name:      Jsx_Identifier,
}

// JSX member expression (`<Foo.Bar />`, `<a.b.c />`, `<this.Item />`).
Jsx_Member_Expression :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	object:   Jsx_Member_Expression_Object,
	property: Jsx_Identifier,
}

// JSX spread attribute (`{...props}`).
Jsx_Spread_Attribute :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Expr,
}

// JSX spread child (`{...children}`).
Jsx_Spread_Child :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

// =============================================================================
// JSX Unions
// =============================================================================

// Primary 16B all-pointer union: object portion of a JSX member expression (3 variants).
Jsx_Member_Expression_Object :: union {
	^Ident_Ref,
	^Jsx_Member_Expression,
	^This_Expr,
}

// Value-inlined JSX element tag name (5 variants, 32B).
Jsx_Element_Name :: union {
	Jsx_Identifier,
	^Ident_Ref,
	^Jsx_Namespaced_Name,
	^Jsx_Member_Expression,
	^This_Expr,
}
