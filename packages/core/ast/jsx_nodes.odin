#+vet explicit-allocators
package ast

import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// 196..=210: JSX / TSX Nodes (15 Concrete Structs, 6 Primary Unions, 1 Wrapper Union)
// =============================================================================

// JSX element (`<Foo a="1">bar</Foo>` or `<Foo />`).
Jsx_Element :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	opening_element: ^Jsx_Opening_Element,
	closing_element: ^Jsx_Closing_Element, // nil when opening_element.self_closing == true
	children:        []Jsx_Child,
}

// JSX opening tag (`<Foo<T> bar="1" />` or `<div className={c}>`).
Jsx_Opening_Element :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	self_closing:   bool,
	_pad:           [3]u8,
	name:           Jsx_Element_Name,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	attributes:     []Jsx_Attribute_Item,
}

// JSX closing tag (`</Foo>`).
Jsx_Closing_Element :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	name: Jsx_Element_Name,
}

// JSX fragment (`<>...</>`).
Jsx_Fragment :: struct {
	span:             sp.Span,
	id:               syntax.Node_Id,
	_pad:             u32,
	opening_fragment: ^Jsx_Opening_Fragment,
	closing_fragment: ^Jsx_Closing_Fragment,
	children:         []Jsx_Child,
}

// JSX opening fragment (`<>`).
Jsx_Opening_Fragment :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// JSX closing fragment (`</>`).
Jsx_Closing_Fragment :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// JSX identifier (intrinsic tag name, attribute name, member property, or namespace segment).
// Never creates a JS/TS variable reference.
Jsx_Identifier :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	name: string,
}

// JSX namespaced name (`ns:name` in element tag or attribute name).
Jsx_Namespaced_Name :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	_pad:      u32,
	namespace: ^Jsx_Identifier,
	name:      ^Jsx_Identifier,
}

// JSX member expression (`<Foo.Bar />`, `<a.b.c />`, `<this.Item />`).
Jsx_Member_Expression :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	object:   Jsx_Member_Expression_Object,
	property: ^Jsx_Identifier,
}

// JSX expression container (`{expr}` or `{/* comment */}`) in attributes or children.
Jsx_Expression_Container :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Jsx_Expression,
}

// Empty JSX expression (`{}` or `{/* comment */}`).
Jsx_Empty_Expression :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// JSX attribute (`foo="bar"`, `foo={x}`, or boolean shorthand `disabled` with value == nil).
Jsx_Attribute :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	name:  Jsx_Attribute_Name,
	value: Jsx_Attribute_Value, // nil for boolean shorthand attributes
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

// Raw text child inside a JSX element or fragment.
// `contains_only_trivia_whitespaces` is true iff all characters are whitespace and at least one
// line terminator (`\n`, `\r`, U+2028, U+2029) appears (matching TypeScript's JSX trivia rule).
Jsx_Text :: struct {
	span:                             sp.Span,
	id:                               syntax.Node_Id,
	contains_only_trivia_whitespaces: bool,
	_pad:                             [3]u8,
	value:                            string,
	raw:                              string,
}

// =============================================================================
// Primary 16B All-Pointer Unions (JSX)
// =============================================================================

// JSX element tag name (5 variants).
Jsx_Element_Name :: union {
	^Jsx_Identifier,
	^Ident_Ref,
	^Jsx_Namespaced_Name,
	^Jsx_Member_Expression,
	^This_Expr,
}

// Object portion of a JSX member expression (3 variants).
Jsx_Member_Expression_Object :: union {
	^Ident_Ref,
	^Jsx_Member_Expression,
	^This_Expr,
}

// JSX opening-element attribute item (2 variants).
Jsx_Attribute_Item :: union {
	^Jsx_Attribute,
	^Jsx_Spread_Attribute,
}

// JSX attribute name (2 variants).
Jsx_Attribute_Name :: union {
	^Jsx_Identifier,
	^Jsx_Namespaced_Name,
}

// JSX attribute value (4 variants).
Jsx_Attribute_Value :: union {
	^String_Literal,
	^Jsx_Expression_Container,
	^Jsx_Element,
	^Jsx_Fragment,
}

// JSX child node (5 variants).
Jsx_Child :: union {
	^Jsx_Text,
	^Jsx_Element,
	^Jsx_Fragment,
	^Jsx_Expression_Container,
	^Jsx_Spread_Child,
}

// =============================================================================
// Wrapper 24B Union (JSX)
// =============================================================================

// Expression inside a Jsx_Expression_Container (either Jsx_Empty_Expression or any Expr).
Jsx_Expression :: union {
	^Jsx_Empty_Expression,
	Expr,
}
