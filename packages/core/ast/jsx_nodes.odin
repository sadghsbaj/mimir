#+vet explicit-allocators
package ast

import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// 196..=201: JSX / TSX Nodes (6 Concrete Ast_Node Structs + Value-Inlined Sub-Structs)
// =============================================================================

// --- Value-Inlined JSX Sub-Structs (NOT boxed, NOT in Ast_Node) ---

// JSX identifier (intrinsic tag name, attribute name, member property, or namespace segment).
// Never creates a JS/TS variable reference.
Jsx_Identifier :: struct {
	span: sp.Span,
	name: string,
}

// Raw JSX string attribute value (`foo="bar"` or `foo='bar'`).
Jsx_Attr_String :: struct {
	span:  sp.Span,
	flags: String_Lit_Flags,
	_pad:  [7]u8,
	value: str.JS_String,
}

// JSX expression container (`{expr}` or `{/* comment */}`) in attributes or children.
// `expression == nil` represents an empty expression `{}` / `{/* comment */}` with `inner_span`
// covering the interior span between `{` and `}`.
Jsx_Expression_Container :: struct {
	span:       sp.Span,
	inner_span: sp.Span,
	expression: Expr,
}

// Raw text child inside a JSX element or fragment.
// `contains_only_trivia_whitespaces` is true iff all characters are whitespace and at least one
// line terminator (`\n`, `\r`, U+2028, U+2029) appears (matching TypeScript's JSX trivia rule).
// `value` is the exact source slice (no duplicate `raw` field).
Jsx_Text :: struct {
	span:                             sp.Span,
	contains_only_trivia_whitespaces: bool,
	_pad:                             [7]u8,
	value:                            string,
}

// JSX attribute (`foo="bar"`, `foo={x}`, or boolean shorthand `disabled` with value == nil).
Jsx_Attribute :: struct {
	span:  sp.Span,
	name:  Jsx_Attribute_Name,
	value: Jsx_Attribute_Value, // nil for boolean shorthand attributes
}

// JSX opening tag (`<Foo<T> bar="1" />` or `<div className={c}>`).
Jsx_Opening_Element :: struct {
	span:           sp.Span,
	self_closing:   bool,
	_pad:           [7]u8,
	name:           Jsx_Element_Name,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	attributes:     []Jsx_Attribute_Item,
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

// Value-inlined JSX attribute name (2 variants, 32B).
Jsx_Attribute_Name :: union {
	Jsx_Identifier,
	^Jsx_Namespaced_Name,
}

// Value-inlined JSX attribute value (4 variants, 40B).
Jsx_Attribute_Value :: union {
	Jsx_Attr_String,
	Jsx_Expression_Container,
	^Jsx_Element,
	^Jsx_Fragment,
}

// Value-inlined JSX opening-element attribute item (2 variants, 88B).
Jsx_Attribute_Item :: union {
	Jsx_Attribute,
	^Jsx_Spread_Attribute,
}

// Value-inlined JSX child node (5 variants, 40B).
Jsx_Child :: union {
	Jsx_Text,
	^Jsx_Element,
	^Jsx_Fragment,
	Jsx_Expression_Container,
	^Jsx_Spread_Child,
}
