#+vet explicit-allocators
package ast

import sp "mimir:span"
import "mimir:syntax"

// --- TypeScript Enums & Flags ---

Ts_Accessibility :: enum u8 {
	None      = 0,
	Public    = 1,
	Protected = 2,
	Private   = 3,
}

Ts_Module_Decl_Kind :: enum u8 {
	Namespace = 0,
	Module    = 1,
	Global    = 2,
}

Ts_Type_Param_Flag :: enum u8 {
	In    = 0,
	Out   = 1,
	Const = 2,
}

Ts_Type_Param_Flags :: bit_set[Ts_Type_Param_Flag; u8]

Ts_Type_Operator_Op :: enum u8 {
	Keyof    = 0,
	Unique   = 1,
	Readonly = 2,
}

Ts_Mapped_Type_Modifier :: enum u8 {
	None  = 0,
	True  = 1,
	Plus  = 2,
	Minus = 3,
}

Ts_Method_Signature_Kind :: enum u8 {
	Method = 0,
	Get    = 1,
	Set    = 2,
}

// =============================================================================
// 110..=129: TS Decls & Sigs (20)
// =============================================================================

Ts_Enum_Declaration :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	name:     ^Binding_Ident,
	body:     ^Ts_Enum_Body,
	is_const: bool,
	declare:  bool,
}

Ts_Enum_Body :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	members:  []^Ts_Enum_Member,
}

Ts_Enum_Member :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	computed:    bool,
	_pad:        [3]u8,
	name:        Ts_Enum_Member_Name,
	initializer: Expr,
}

Ts_Type_Alias_Declaration :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	name:            ^Binding_Ident,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	type_annotation: Ts_Type,
	declare:         bool,
}

Ts_Interface_Declaration :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	name:            ^Binding_Ident,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	extends:         []^Ts_Interface_Heritage,
	body:            ^Ts_Interface_Body,
	declare:         bool,
}

Ts_Interface_Body :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	lazy: bool,
	_pad: [3]u8,
	body: []Ts_Signature,
}

Ts_Interface_Heritage :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	expression:     Expr,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

Ts_Class_Implements :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	expression:     Ts_Type_Name,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

Ts_Module_Declaration :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	scope_id:   syntax.Scope_Id,
	name:       Ts_Module_Decl_Name,
	body:       Ts_Module_Decl_Body,
	attributes: ^With_Clause,
	kind:       Ts_Module_Decl_Kind,
	declare:    bool,
}

Ts_Module_Block :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	directives: []^Directive,
	body:       []Stmt,
}

Ts_Import_Equals_Declaration :: struct {
	span:             sp.Span,
	id:               syntax.Node_Id,
	import_kind:      Import_Or_Export_Kind,
	_pad:             [3]u8,
	name:             ^Binding_Ident,
	module_reference: Ts_Module_Ref,
}

Ts_External_Module_Reference :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: ^String_Literal,
}

Ts_Export_Assignment :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

Ts_Namespace_Export_Declaration :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	name: ^Ident_Name,
}

Ts_Property_Signature :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	computed:        bool,
	optional:        bool,
	readonly:        bool,
	ident_key:       Ident_Name,   // valid iff key == nil (inline — zero extra alloc)
	key:             Property_Key, // non-nil for computed / literal / non-Ident_Name keys
	type_annotation: Ts_Type,
}

Ts_Index_Signature :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	readonly:        bool,
	static:          bool,
	_pad:            u16,
	parameters:      []^Ts_Index_Signature_Name,
	type_annotation: Ts_Type,
}

Ts_Index_Signature_Name :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	name:            string,
	type_annotation: Ts_Type,
}

Ts_Call_Signature_Declaration :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	this_param:      ^Ts_This_Parameter,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
}

Ts_Method_Signature :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	key:             Property_Key,
	this_param:      ^Ts_This_Parameter,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
	kind:            Ts_Method_Signature_Kind,
	computed:        bool,
	optional:        bool,
}

Ts_Construct_Signature_Declaration :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
}

// =============================================================================
// 130..=138: TS Exprs & Params (9)
// =============================================================================

Ts_This_Parameter :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	this_span:       sp.Span,
	type_annotation: Ts_Type,
}

Ts_Type_Parameter_Declaration :: struct {
	span:   sp.Span,
	id:     syntax.Node_Id,
	_pad:   u32,
	params: []Ts_Type_Parameter,
}

Ts_Type_Parameter :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	flags:        Ts_Type_Param_Flags,
	name:         ^Binding_Ident,
	constraint:   Ts_Type,
	default_type: Ts_Type,
}

Ts_Type_Parameter_Instantiation :: struct {
	span:   sp.Span,
	id:     syntax.Node_Id,
	_pad:   u32,
	params: []Ts_Type,
}

Ts_As_Expr :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	expression:      Expr,
	type_annotation: Ts_Type,
}

Ts_Satisfies_Expr :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	expression:      Expr,
	type_annotation: Ts_Type,
}

Ts_Type_Assertion :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	type_annotation: Ts_Type,
	expression:      Expr,
}

Ts_Non_Null_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

Ts_Instantiation_Expr :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	expression:     Expr,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

// =============================================================================
// 140..=153: TS Keyword Types (14)
// =============================================================================

Ts_Any_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_BigInt_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Boolean_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Intrinsic_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Never_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Null_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Number_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Object_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_String_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Symbol_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_This_Type :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Undefined_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Unknown_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Ts_Void_Keyword :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// =============================================================================
// 154..=180: TS Compound, Named & JSDoc Types (27)
// =============================================================================

Ts_Array_Type :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	_pad:         u32,
	element_type: Ts_Type,
}

Ts_Conditional_Type :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	scope_id:     syntax.Scope_Id,
	check_type:   Ts_Type,
	extends_type: Ts_Type,
	true_type:    Ts_Type,
	false_type:   Ts_Type,
}

Ts_Constructor_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
	is_abstract:     bool,
}

Ts_Function_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	this_param:      ^Ts_This_Parameter,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
}

Ts_Import_Type :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	source:         ^String_Literal,
	options:        ^Object_Expr,
	qualifier:      Ts_Import_Type_Qualifier,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

Ts_Import_Type_Qualified_Name :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	left:  Ts_Import_Type_Qualifier,
	right: ^Ident_Name,
}

Ts_Indexed_Access_Type :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	_pad:        u32,
	object_type: Ts_Type,
	index_type:  Ts_Type,
}

Ts_Infer_Type :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	type_parameter: ^Ts_Type_Parameter,
}

Ts_Intersection_Type :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	types: []Ts_Type,
}

Ts_Literal_Type :: struct {
	span:    sp.Span,
	id:      syntax.Node_Id,
	_pad:    u32,
	literal: Ts_Literal,
}

Ts_Mapped_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	type_parameter:  ^Ts_Type_Parameter,
	name_type:       Ts_Type,
	type_annotation: Ts_Type,
	optional:        Ts_Mapped_Type_Modifier,
	readonly:        Ts_Mapped_Type_Modifier,
}

Ts_Named_Tuple_Member :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	optional:     bool,
	_pad:         [3]u8,
	label:        ^Ident_Name,
	element_type: Ts_Tuple_Elem,
}

Ts_Optional_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	type_annotation: Ts_Type,
}

Ts_Rest_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	type_annotation: Ts_Type,
}

Ts_Parenthesized_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	type_annotation: Ts_Type,
}

Ts_Template_Literal_Type :: struct {
	span:   sp.Span,
	id:     syntax.Node_Id,
	_pad:   u32,
	quasis: []Template_Element,
	types:  []Ts_Type,
}

Ts_Tuple_Type :: struct {
	span:          sp.Span,
	id:            syntax.Node_Id,
	_pad:          u32,
	element_types: []Ts_Tuple_Elem,
}

Ts_Type_Literal :: struct {
	span:    sp.Span,
	id:      syntax.Node_Id,
	lazy:    bool,
	_pad:    [3]u8,
	members: []Ts_Signature,
}

Ts_Type_Operator :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	op:              Ts_Type_Operator_Op,
	_pad:            [3]u8,
	type_annotation: Ts_Type,
}

Ts_Type_Predicate :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	asserts:         bool,
	_pad:            [3]u8,
	parameter_name:  Ts_Type_Predicate_Name,
	type_annotation: Ts_Type,
}

Ts_Type_Query :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	expr_name:      Ts_Type_Query_Expr_Name,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

Ts_Type_Reference :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	ident:          Ident_Ref,          // valid iff qualified == nil (inline — zero extra alloc)
	qualified:      ^Ts_Qualified_Name, // non-nil for `A.B` qualified type names
	type_arguments: ^Ts_Type_Parameter_Instantiation,
}

Ts_Qualified_Name :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	left:  Ts_Type_Name,
	right: ^Ident_Name,
}

Ts_Union_Type :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	types: []Ts_Type,
}

Jsdoc_Nullable_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	postfix:         bool,
	_pad:            [3]u8,
	type_annotation: Ts_Type,
}

Jsdoc_Non_Nullable_Type :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	postfix:         bool,
	_pad:            [3]u8,
	type_annotation: Ts_Type,
}

Jsdoc_Unknown_Type :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// =============================================================================
// Primary 16B All-Pointer Unions (TS)
// =============================================================================

// Primary TypeScript type union (38 variants).
Ts_Type :: union {
	^Invalid_Ts_Type,
	^Ts_Any_Keyword,
	^Ts_BigInt_Keyword,
	^Ts_Boolean_Keyword,
	^Ts_Intrinsic_Keyword,
	^Ts_Never_Keyword,
	^Ts_Null_Keyword,
	^Ts_Number_Keyword,
	^Ts_Object_Keyword,
	^Ts_String_Keyword,
	^Ts_Symbol_Keyword,
	^Ts_This_Type,
	^Ts_Undefined_Keyword,
	^Ts_Unknown_Keyword,
	^Ts_Void_Keyword,
	^Ts_Array_Type,
	^Ts_Conditional_Type,
	^Ts_Constructor_Type,
	^Ts_Function_Type,
	^Ts_Import_Type,
	^Ts_Indexed_Access_Type,
	^Ts_Infer_Type,
	^Ts_Intersection_Type,
	^Ts_Literal_Type,
	^Ts_Mapped_Type,
	^Ts_Named_Tuple_Member,
	^Ts_Parenthesized_Type,
	^Ts_Template_Literal_Type,
	^Ts_Tuple_Type,
	^Ts_Type_Literal,
	^Ts_Type_Operator,
	^Ts_Type_Predicate,
	^Ts_Type_Query,
	^Ts_Type_Reference,
	^Ts_Union_Type,
	^Jsdoc_Nullable_Type,
	^Jsdoc_Non_Nullable_Type,
	^Jsdoc_Unknown_Type,
}

// TypeScript interface / type-literal signature union (5 variants).
Ts_Signature :: union {
	^Ts_Index_Signature,
	^Ts_Property_Signature,
	^Ts_Call_Signature_Declaration,
	^Ts_Construct_Signature_Declaration,
	^Ts_Method_Signature,
}

// TypeScript type reference name union (3 variants).
Ts_Type_Name :: union {
	^Ident_Ref,
	^Ts_Qualified_Name,
	^This_Expr,
}

// TypeScript `typeof` query target union (4 variants).
Ts_Type_Query_Expr_Name :: union {
	^Ident_Ref,
	^Ts_Qualified_Name,
	^This_Expr,
	^Ts_Import_Type,
}

// TypeScript `import("...").a.b` qualifier union (2 variants).
Ts_Import_Type_Qualifier :: union {
	^Ident_Name,
	^Ts_Import_Type_Qualified_Name,
}

// TypeScript type predicate target union (2 variants).
Ts_Type_Predicate_Name :: union {
	^Ident_Name,
	^Ts_This_Type,
}

// TypeScript literal type payload union (6 variants).
Ts_Literal :: union {
	^Boolean_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^Template_Literal,
	^Unary_Expr,
}

// TypeScript enum member name union (3 variants).
Ts_Enum_Member_Name :: union {
	^Ident_Name,
	^String_Literal,
	^Template_Literal,
}

// TypeScript module / namespace declaration name union (3 variants).
Ts_Module_Decl_Name :: union {
	^Binding_Ident,
	^String_Literal,
	^Ident_Name,
}

// TypeScript module / namespace declaration body union (2 variants).
Ts_Module_Decl_Body :: union {
	^Ts_Module_Declaration,
	^Ts_Module_Block,
}

// TypeScript `import X = ...` module reference union (3 variants).
Ts_Module_Ref :: union {
	^Ident_Ref,
	^Ts_Qualified_Name,
	^Ts_External_Module_Reference,
}

// TypeScript tuple element union (40 variants: exact 38 `Ts_Type` variants in identical order + `^Ts_Optional_Type`, `^Ts_Rest_Type`).
// Kept 16B all-pointer so `ts_type_to_tuple_elem` / `ts_tuple_elem_as_type` are zero-cost O(1).
Ts_Tuple_Elem :: union {
	^Invalid_Ts_Type,
	^Ts_Any_Keyword,
	^Ts_BigInt_Keyword,
	^Ts_Boolean_Keyword,
	^Ts_Intrinsic_Keyword,
	^Ts_Never_Keyword,
	^Ts_Null_Keyword,
	^Ts_Number_Keyword,
	^Ts_Object_Keyword,
	^Ts_String_Keyword,
	^Ts_Symbol_Keyword,
	^Ts_This_Type,
	^Ts_Undefined_Keyword,
	^Ts_Unknown_Keyword,
	^Ts_Void_Keyword,
	^Ts_Array_Type,
	^Ts_Conditional_Type,
	^Ts_Constructor_Type,
	^Ts_Function_Type,
	^Ts_Import_Type,
	^Ts_Indexed_Access_Type,
	^Ts_Infer_Type,
	^Ts_Intersection_Type,
	^Ts_Literal_Type,
	^Ts_Mapped_Type,
	^Ts_Named_Tuple_Member,
	^Ts_Parenthesized_Type,
	^Ts_Template_Literal_Type,
	^Ts_Tuple_Type,
	^Ts_Type_Literal,
	^Ts_Type_Operator,
	^Ts_Type_Predicate,
	^Ts_Type_Query,
	^Ts_Type_Reference,
	^Ts_Union_Type,
	^Jsdoc_Nullable_Type,
	^Jsdoc_Non_Nullable_Type,
	^Jsdoc_Unknown_Type,
	^Ts_Optional_Type,
	^Ts_Rest_Type,
}
