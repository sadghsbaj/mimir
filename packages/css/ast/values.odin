#+vet explicit-allocators
package css_ast

import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Discriminant for flat inline Component_Value items.
Value_Kind :: enum u8 {
	Bogus         = 0,
	Ident         = 1,
	Dashed_Ident  = 2,
	String        = 3,
	Number        = 4,
	Percentage    = 5,
	Dimension     = 6,
	Hash          = 7,
	Url           = 8,
	Unicode_Range = 9,
	Delim         = 10,
	At_Keyword    = 11, // e.g., `@supports at-rule(@starting-style)`
	Function      = 12,
	Simple_Block  = 13,
	If_Function   = 14, // CSS Values L5 `if(...)`
	Attr_Function = 15, // CSS Values L5 typed `attr(...)`
}

// Per-value lexical and semantic flags packed into 1 byte.
Value_Flag :: enum u8 {
	Preceding_Whitespace = 0,
	Escaped              = 1,
	Hash_Id_Type         = 2,
	Number_Is_Float      = 3,
	Number_Has_Sign      = 4,
	Is_Custom_Func       = 5, // `--name(...)` custom CSS function call
}

Value_Flags :: bit_set[Value_Flag; u8]

// Opening delimiter of a Simple_Block_Value (`()`, `[]`, `{}`).
Block_Delim :: enum u8 {
	None  = 0,
	Paren = 1,
	Brack = 2,
	Curly = 3,
}

// Arena-allocated decoded string payload; allocated ONLY when .Escaped is set on a Component_Value.
Decoded_String :: struct {
	span: sp.Span,
	text: string,
}

// 8-byte untagged payload union stored inline inside Component_Value.
Value_Payload :: struct #raw_union {
	func:    ^Function_Value,
	block:   ^Simple_Block_Value,
	if_fn:   ^If_Function_Value,
	attr_fn: ^Attr_Function_Value,
	num:     f64,
	decoded: ^Decoded_String,
}

// Flat 24-byte inline CSS component value (zero heap containers, zero pointer chasing for leaf tokens).
// Leaf text is zero-copy sliced from source via `span` unless `.Escaped in flags`, in which case
// `payload.decoded` holds the unescaped text.
// For `.Dimension`, `unit` stores the classified Unit_Kind, `aux` stores the unit byte offset within
// `span`, and `payload.num` holds the parsed f64. For `.Delim`, `delim` holds the ASCII byte.
Component_Value :: struct {
	span:    sp.Span,
	kind:    Value_Kind,
	flags:   Value_Flags,
	unit:    css_syntax.Unit_Kind,
	delim:   u8,
	aux:     u32,
	payload: Value_Payload,
}

// Generic CSS function call `name(args...)`, including `--custom-fn(...)`, `calc(...)`, `color-mix(...)`, `shape(...)`, `random(...)`.
Function_Value :: struct {
	span:      sp.Span,
	id:        css_syntax.Node_Id,
	flags:     Value_Flags,
	_pad:      [3]u8,
	name_span: sp.Span,
	name:      string,
	args:      []Component_Value,
}

// Parenthesized/bracketed/braced simple block `( ... )`, `[ ... ]`, `{ ... }`.
Simple_Block_Value :: struct {
	span:   sp.Span,
	id:     css_syntax.Node_Id,
	delim:  Block_Delim,
	_pad:   [3]u8,
	values: []Component_Value,
}

// Branch condition classification inside CSS Values L5 `if(...)`.
If_Test_Kind :: enum u8 {
	Unknown      = 0,
	Style        = 1, // `style(<style-query>)`
	Media        = 2, // `media(<media-query>)`
	Supports     = 3, // `supports(<supports-condition> | <declaration>)`
	Else         = 4, // `else`
	Boolean_Expr = 5, // compound `not` / `and` / `or` over `<if-test>`
}

// Single `<if-branch> = [ <boolean-expr[<if-test>]> | else ] : <declaration-value>?` inside `If_Function_Value`.
If_Branch :: struct {
	span:          sp.Span,
	test_span:     sp.Span,
	test_kind:     If_Test_Kind,
	_pad:          [7]u8,
	test_values:   []Component_Value,
	result_values: []Component_Value,
}

// Dedicated AST node for CSS Values L5 inline conditional `if( [ <if-branch> ; ]* <if-branch> ;? )`.
If_Function_Value :: struct {
	span:     sp.Span,
	id:       css_syntax.Node_Id,
	flags:    Value_Flags,
	_pad:     [3]u8,
	branches: []If_Branch,
}

// Type coercion form inside CSS Values L5 typed `attr()`.
Attr_Type_Kind :: enum u8 {
	None        = 0, // legacy `attr(data-x)`
	Raw_String  = 1, // `attr(data-x raw-string)`
	Number      = 2, // `attr(data-x number)`
	Unit        = 3, // `attr(data-x px)` or `attr(data-x %)`
	Type_Syntax = 4, // `attr(data-x type(<length> | <percentage>))`
}

// Dedicated AST node for CSS Values L5 typed `attr( <attr-name> <attr-type>? [, <fallback>]? )`.
Attr_Function_Value :: struct {
	span:        sp.Span,
	id:          css_syntax.Node_Id,
	flags:       Value_Flags,
	type_kind:   Attr_Type_Kind,
	unit_kind:   css_syntax.Unit_Kind,
	_pad:        u8,
	ns_span:     sp.Span,
	name_span:   sp.Span,
	name:        string,
	type_values: []Component_Value,
	fallback:    []Component_Value,
}
