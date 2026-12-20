#+vet explicit-allocators
package ast

import "core:mem"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// --- JS / Shared Enums & Lossless Literal Flags ---

Ident_Flag :: enum u8 {
	Has_Escapes = 0,
}

Ident_Flags :: bit_set[Ident_Flag; u8]

Numeric_Base :: enum u8 {
	Decimal       = 0,
	Binary        = 1,
	Octal         = 2,
	Hex           = 3,
	Legacy_Octal  = 4,
	Decimal_Float = 5,
}

Numeric_Lit_Flag :: enum u8 {
	Has_Separator    = 0,
	Has_Exponent     = 1,
	Has_Leading_Zero = 2,
}

Numeric_Lit_Flags :: bit_set[Numeric_Lit_Flag; u8]

BigInt_Lit_Flag :: enum u8 {
	Has_Separator = 0,
}

BigInt_Lit_Flags :: bit_set[BigInt_Lit_Flag; u8]

String_Lit_Flag :: enum u8 {
	Single_Quote       = 0,
	Has_Escapes        = 1,
	Has_Lone_Surrogate = 2,
	Has_Legacy_Octal   = 3,
}

String_Lit_Flags :: bit_set[String_Lit_Flag; u8]

RegExp_Flag :: enum u8 {
	Global       = 0, // g
	Ignore_Case  = 1, // i
	Multiline    = 2, // m
	Dot_All      = 3, // s
	Unicode      = 4, // u
	Sticky       = 5, // y
	Has_Indices  = 6, // d
	Unicode_Sets = 7, // v
}

RegExp_Flags :: bit_set[RegExp_Flag; u8]

RegExp_Lit_Flag :: enum u8 {
	Has_Invalid_Flags   = 0,
	Has_Invalid_Pattern = 1,
}

RegExp_Lit_Flags :: bit_set[RegExp_Lit_Flag; u8]

Template_Element_Flag :: enum u8 {
	Tail               = 0,
	Cooked_Invalid     = 1,
	Has_Lone_Surrogate = 2,
	Has_Escapes        = 3,
}

Template_Element_Flags :: bit_set[Template_Element_Flag; u8]

Property_Kind :: enum u8 {
	Init = 0,
	Get  = 1,
	Set  = 2,
}

Object_Property_Flag :: enum u8 {
	Computed  = 0,
	Shorthand = 1,
	Method    = 2,
}

Object_Property_Flags :: bit_set[Object_Property_Flag; u8]

Variable_Decl_Kind :: enum u8 {
	Var         = 0,
	Let         = 1,
	Const       = 2,
	Using       = 3,
	Await_Using = 4,
}

Import_Phase :: enum u8 {
	None   = 0,
	Source = 1,
	Defer  = 2,
}

Import_Or_Export_Kind :: enum u8 {
	Value = 0,
	Type  = 1,
}

With_Clause_Keyword :: enum u8 {
	With   = 0,
	Assert = 1,
}

Function_Kind :: enum u8 {
	Declaration            = 0,
	Expression             = 1,
	TS_Declare_Function    = 2,
	TS_Empty_Body_Function = 3,
}

Function_Flag :: enum u8 {
	Async     = 0,
	Generator = 1,
	Declare   = 2,
	Pure      = 3,
}

Function_Flags :: bit_set[Function_Flag; u8]

Arrow_Flag :: enum u8 {
	Expression = 0,
	Async      = 1,
	Pure       = 2,
}

Arrow_Flags :: bit_set[Arrow_Flag; u8]

Formal_Param_Kind :: enum u8 {
	Formal        = 0,
	Unique_Formal = 1,
	Arrow_Formal  = 2,
	Signature     = 3,
}

Param_Flag :: enum u8 {
	Readonly = 0,
	Override = 1,
	Optional = 2,
}

Param_Flags :: bit_set[Param_Flag; u8]

Class_Kind :: enum u8 {
	Declaration = 0,
	Expression  = 1,
}

Class_Flag :: enum u8 {
	Abstract = 0,
	Declare  = 1,
}

Class_Flags :: bit_set[Class_Flag; u8]

Method_Definition_Kind :: enum u8 {
	Method      = 0,
	Constructor = 1,
	Get         = 2,
	Set         = 3,
}

Class_Member_Flag :: enum u8 {
	Static   = 0,
	Computed = 1,
	Optional = 2,
	Override = 3,
	Abstract = 4,
	Declare  = 5,
	Readonly = 6,
	Definite = 7,
}

Class_Member_Flags :: bit_set[Class_Member_Flag; u16]

// Allocate an AST node on allocator and initialize it with val.
@(require_results)
alloc_node :: proc(val: $T, allocator: mem.Allocator) -> (^T, mem.Allocator_Error) {
	p, err := new(T, allocator)
	if err != nil {
		return nil, err
	}
	p^ = val
	return p, nil
}

// =============================================================================
// 1..=7: Root, Meta & Error Recovery
// =============================================================================

Program :: struct {
	span:          sp.Span,
	id:            syntax.Node_Id,
	scope_id:      syntax.Scope_Id,
	node_count:    u32,
	flags:         syntax.Program_Flags,
	_pad:          u16,
	source_desc:   source.Source_Descriptor,
	source_id:     sp.Source_Id,
	present_kinds: Ast_Kind_Set,
	hashbang:      ^Hashbang,
	directives:    []^Directive,
	body:          []Stmt,
	comments:      []Comment,
	comment_table: Comment_Table,
}

Hashbang :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	value: string,
}

Directive :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: ^String_Literal,
	directive:  string,
}

Invalid_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	diag_index: u32,
}

Invalid_Stmt :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	diag_index: u32,
}

Invalid_Binding :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	diag_index: u32,
}

Invalid_Ts_Type :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	diag_index: u32,
}

// Opaque host-language primary expression (e.g. embedded Astro/JSX/Vue/MDX markup).
Host_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	kind_tag: u32,
	payload:  rawptr,
}

// =============================================================================
// 8..=12: Identifiers
// =============================================================================

Ident_Name :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	flags: Ident_Flags,
	name:  string,
}

Ident_Ref :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	reference_id: syntax.Reference_Id,
	name:         string,
}

Binding_Ident :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	symbol_id: syntax.Symbol_Id,
	name:      string,
}

Label_Ident :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	label_id: syntax.Label_Id,
	name:     string,
}

Private_Ident :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	flags: Ident_Flags,
	_pad:  [3]u8,
	name:  string,
}

// =============================================================================
// 13..=18: Literals
// =============================================================================

Boolean_Literal :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	value: bool,
	_pad:  [3]u8,
}

Null_Literal :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Numeric_Literal :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	base:  Numeric_Base,
	flags: Numeric_Lit_Flags,
	_pad:  u16,
	value: f64,
	raw:   string,
}

BigInt_Literal :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	base:  Numeric_Base,
	flags: BigInt_Lit_Flags,
	_pad:  u16,
	value: string,
	raw:   string,
}

String_Literal :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	flags: String_Lit_Flags,
	_pad:  [3]u8,
	value: str.JS_String,
	raw:   string,
}

RegExp_Literal :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	flags:     RegExp_Flags,
	lit_flags: RegExp_Lit_Flags,
	_pad:      u16,
	pattern:   string,
	raw:       string,
}

// =============================================================================
// 19..=57: JS Exprs & Assign Targets (39)
// =============================================================================

This_Expr :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Super_Expr :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Array_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	elements: []Array_Elem,
}

Elision :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Object_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	properties: []Object_Property_Kind,
}

Object_Property :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	kind:      Property_Kind,
	flags:     Object_Property_Flags,
	ident_key: Ident_Name,   // valid iff key == nil (inline — zero extra alloc)
	key:       Property_Key, // non-nil for computed / literal / non-Ident_Name keys
	value:     Expr,
}

Object_Method_Property :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	kind:  Property_Kind,
	flags: Object_Property_Flags,
	_pad:  u16,
	key:   Property_Key,
	value: ^Function_Node,
}

Template_Literal :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	_pad:        u32,
	quasis:      []Template_Element,
	expressions: []Expr,
}

Tagged_Template_Expr :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	_pad:           u32,
	tag:            Expr,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	quasi:          ^Template_Literal,
}

Template_Element :: struct {
	span:   sp.Span,
	id:     syntax.Node_Id,
	flags:  Template_Element_Flags,
	raw:    string,
	cooked: str.JS_String,
}

Computed_Member_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	optional:   bool,
	_pad:       [3]u8,
	object:     Expr,
	expression: Expr,
}

Static_Member_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	optional: bool,
	_pad:     [3]u8,
	object:   Expr,
	property: Ident_Name,
}

Private_Field_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	optional: bool,
	_pad:     [3]u8,
	object:   Expr,
	field:    ^Private_Ident,
}

Call_Expr :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	optional:       bool,
	pure:           bool,
	_pad:           u16,
	callee:         Expr,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	arguments:      []Argument,
}

New_Expr :: struct {
	span:           sp.Span,
	id:             syntax.Node_Id,
	pure:           bool,
	_pad:           [3]u8,
	callee:         Expr,
	type_arguments: ^Ts_Type_Parameter_Instantiation,
	arguments:      []Argument,
}

Import_Meta :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

New_Target :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Spread_Element :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Expr,
}

Update_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	op:       syntax.Update_Op,
	prefix:   bool,
	_pad:     u16,
	argument: Simple_Assign_Target,
}

Unary_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	op:       syntax.Unary_Op,
	_pad:     [3]u8,
	argument: Expr,
}

Binary_Expr :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	op:    syntax.Binary_Op,
	_pad:  [3]u8,
	left:  Expr,
	right: Expr,
}

Private_In_Expr :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	left:  ^Private_Ident,
	right: Expr,
}

Logical_Expr :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	op:    syntax.Logical_Op,
	_pad:  [3]u8,
	left:  Expr,
	right: Expr,
}

Conditional_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	test:       Expr,
	consequent: Expr,
	alternate:  Expr,
}

Assignment_Expr :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	op:    syntax.Assignment_Op,
	_pad:  [3]u8,
	left:  Assign_Target,
	right: Expr,
}

Sequence_Expr :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	_pad:        u32,
	expressions: []Expr,
}

Await_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Expr,
}

Chain_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Chain_Elem,
}

Paren_Expr :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

Yield_Expr :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	delegate: bool,
	_pad:     [3]u8,
	argument: Expr,
}

Import_Expr :: struct {
	span:    sp.Span,
	id:      syntax.Node_Id,
	phase:   Import_Phase,
	_pad:    [3]u8,
	source:  Expr,
	options: Expr,
}

Arrow_Function_Expr :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
	body:            Arrow_Function_Body,
	flags:           Arrow_Flags,
}

V8_Intrinsic_Expr :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	_pad:      u32,
	name:      ^Ident_Name,
	arguments: []Argument,
}

Array_Assign_Target :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	elements: []Array_Assign_Target_Elem,
	rest:     ^Assign_Target_Rest,
}

Object_Assign_Target :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	properties: []Assign_Target_Property,
	rest:       ^Assign_Target_Rest,
}

Assign_Target_Rest :: struct {
	span:   sp.Span,
	id:     syntax.Node_Id,
	_pad:   u32,
	target: Assign_Target,
}

Assign_Target_With_Default :: struct {
	span:    sp.Span,
	id:      syntax.Node_Id,
	_pad:    u32,
	binding: Assign_Target,
	init:    Expr,
}

Assign_Target_Property_Ident :: struct {
	span:    sp.Span,
	id:      syntax.Node_Id,
	_pad:    u32,
	binding: ^Ident_Ref,
	init:    Expr,
}

Assign_Target_Property_Property :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	computed: bool,
	_pad:     [3]u8,
	name:     Property_Key,
	binding:  Assign_Target_Maybe_Default,
}

// =============================================================================
// 58..=80: JS Stmts & Clauses (23)
// =============================================================================

Block_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	body:     []Stmt,
}

Variable_Declaration :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	kind:         Variable_Decl_Kind,
	declare:      bool,
	_pad:         u16,
	declarations: []Variable_Declarator,
}

Variable_Declarator :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	kind:            Variable_Decl_Kind,
	definite:        bool,
	binding:         Binding_Pattern,
	type_annotation: Ts_Type,
	init:            Expr,
}

Empty_Stmt :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

Expr_Stmt :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

If_Stmt :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	test:       Expr,
	consequent: Stmt,
	alternate:  Stmt,
}

Do_While_Stmt :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	body: Stmt,
	test: Expr,
}

While_Stmt :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	test: Expr,
	body: Stmt,
}

For_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	init:     For_Init,
	test:     Expr,
	update:   Expr,
	body:     Stmt,
}

For_In_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	left:     For_Left,
	right:    Expr,
	body:     Stmt,
}

For_Of_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	left:     For_Left,
	right:    Expr,
	body:     Stmt,
	await:    bool,
}

Continue_Stmt :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	label: ^Label_Ident,
}

Break_Stmt :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	label: ^Label_Ident,
}

Return_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Expr,
}

With_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	object:   Expr,
	body:     Stmt,
}

Switch_Stmt :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	scope_id:     syntax.Scope_Id,
	discriminant: Expr,
	cases:        []^Switch_Case,
}

Switch_Case :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	test:       Expr,
	consequent: []Stmt,
}

Labeled_Stmt :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	label: ^Label_Ident,
	body:  Stmt,
}

Throw_Stmt :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Expr,
}

Try_Stmt :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	_pad:      u32,
	block:     ^Block_Stmt,
	handler:   ^Catch_Clause,
	finalizer: ^Block_Stmt,
}

Catch_Clause :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	param:    ^Catch_Param,
	body:     ^Block_Stmt,
}

Catch_Param :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	pattern:         Binding_Pattern,
	type_annotation: Ts_Type,
}

Debugger_Stmt :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
}

// =============================================================================
// 81..=85: Patterns (5)
// =============================================================================

Assignment_Pattern :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	left:  Binding_Pattern,
	right: Expr,
}

Object_Pattern :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	properties: []Binding_Property,
	rest:       ^Binding_Rest_Element,
}

Binding_Property :: struct {
	span:      sp.Span,
	id:        syntax.Node_Id,
	shorthand: bool,
	computed:  bool,
	ident_key: Ident_Name,      // valid iff key == nil (inline — zero extra alloc)
	key:       Property_Key,    // non-nil for computed / literal / non-Ident_Name keys
	value:     Binding_Pattern,
}

Array_Pattern :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	elements: []Array_Pattern_Elem,
	rest:     ^Binding_Rest_Element,
}

Binding_Rest_Element :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	_pad:     u32,
	argument: Binding_Pattern,
}

// =============================================================================
// 86..=90: Functions (5)
// =============================================================================

Function_Node :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	scope_id:        syntax.Scope_Id,
	name:            ^Binding_Ident,
	this_param:      ^Ts_This_Parameter,
	type_parameters: ^Ts_Type_Parameter_Declaration,
	params:          ^Formal_Parameters,
	return_type:     Ts_Type,
	body:            ^Function_Body,
	kind:            Function_Kind,
	flags:           Function_Flags,
}

Formal_Parameters :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	kind:  Formal_Param_Kind,
	_pad:  [3]u8,
	items: []Formal_Parameter,
	rest:  ^Formal_Parameter_Rest,
}

Formal_Parameter :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	accessibility:   Ts_Accessibility,
	flags:           Param_Flags,
	decorators:      []^Decorator,
	pattern:         Binding_Pattern,
	type_annotation: Ts_Type,
	initializer:     Expr,
}

Formal_Parameter_Rest :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	_pad:            u32,
	decorators:      []^Decorator,
	rest:            ^Binding_Rest_Element,
	type_annotation: Ts_Type,
}

Function_Body :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	directives: []^Directive,
	statements: []Stmt,
}

// =============================================================================
// 91..=97: Classes & Decorators (7)
// =============================================================================

Class_Node :: struct {
	span:                 sp.Span,
	id:                   syntax.Node_Id,
	scope_id:             syntax.Scope_Id,
	class_id:             syntax.Class_Id,
	kind:                 Class_Kind,
	flags:                Class_Flags,
	_pad:                 u16,
	decorators:           []^Decorator,
	name:                 ^Binding_Ident,
	type_parameters:      ^Ts_Type_Parameter_Declaration,
	super_class:          Expr,
	super_type_arguments: ^Ts_Type_Parameter_Instantiation,
	implements:           []^Ts_Class_Implements,
	body:                 ^Class_Body,
}

Class_Body :: struct {
	span: sp.Span,
	id:   syntax.Node_Id,
	_pad: u32,
	body: []Class_Element,
}

Method_Definition :: struct {
	span:          sp.Span,
	id:            syntax.Node_Id,
	kind:          Method_Definition_Kind,
	accessibility: Ts_Accessibility,
	flags:         Class_Member_Flags,
	decorators:    []^Decorator,
	key:           Property_Key,
	value:         ^Function_Node,
}

Property_Definition :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	flags:           Class_Member_Flags,
	accessibility:   Ts_Accessibility,
	_pad:            u8,
	decorators:      []^Decorator,
	key:             Property_Key,
	type_annotation: Ts_Type,
	value:           Expr,
}

Accessor_Property :: struct {
	span:            sp.Span,
	id:              syntax.Node_Id,
	flags:           Class_Member_Flags,
	accessibility:   Ts_Accessibility,
	_pad:            u8,
	decorators:      []^Decorator,
	key:             Property_Key,
	type_annotation: Ts_Type,
	value:           Expr,
}

Static_Block :: struct {
	span:     sp.Span,
	id:       syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	body:     []Stmt,
}

Decorator :: struct {
	span:       sp.Span,
	id:         syntax.Node_Id,
	_pad:       u32,
	expression: Expr,
}

// =============================================================================
// 98..=109: ES Modules (12)
// =============================================================================

Import_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	import_kind: Import_Or_Export_Kind,
	phase:       Import_Phase,
	_pad:        u16,
	specifiers:  []Import_Decl_Spec,
	source:      ^String_Literal,
	with_clause: ^With_Clause,
}

Import_Specifier :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	import_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	imported:    Module_Export_Name,
	local:       ^Binding_Ident,
}

Import_Default_Specifier :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	local: ^Binding_Ident,
}

Import_Namespace_Specifier :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	local: ^Binding_Ident,
}

With_Clause :: struct {
	span:         sp.Span,
	id:           syntax.Node_Id,
	keyword:      With_Clause_Keyword,
	_pad:         [3]u8,
	with_entries: []^Import_Attribute,
}

Import_Attribute :: struct {
	span:  sp.Span,
	id:    syntax.Node_Id,
	_pad:  u32,
	key:   Import_Attribute_Key,
	value: ^String_Literal,
}

Export_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	export_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	declaration: Decl,
}

Export_Named_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	export_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	specifiers:  []^Export_Specifier,
}

Export_From_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	export_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	specifiers:  []^Export_Specifier,
	source:      ^String_Literal,
	with_clause: ^With_Clause,
}

Export_Default_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	_pad:        u32,
	declaration: Export_Default_Decl_Kind,
}

Export_All_Declaration :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	export_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	exported:    Module_Export_Name,
	source:      ^String_Literal,
	with_clause: ^With_Clause,
}

Export_Specifier :: struct {
	span:        sp.Span,
	id:          syntax.Node_Id,
	export_kind: Import_Or_Export_Kind,
	_pad:        [3]u8,
	local:       Module_Export_Name,
	exported:    Module_Export_Name,
}

// =============================================================================
// Primary 16B All-Pointer Unions (JS + Root `Ast_Node`)
// =============================================================================

// Universal AST node union: all 179 concrete `^Struct` types in exact `Ast_Kind` (1..=179) order.
Ast_Node :: union {
	// 1..=7
	^Program,
	^Hashbang,
	^Directive,
	^Invalid_Expr,
	^Invalid_Stmt,
	^Invalid_Binding,
	^Invalid_Ts_Type,
	// 8..=12
	^Ident_Name,
	^Ident_Ref,
	^Binding_Ident,
	^Label_Ident,
	^Private_Ident,
	// 13..=18
	^Boolean_Literal,
	^Null_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^RegExp_Literal,
	// 19..=57
	^This_Expr,
	^Super_Expr,
	^Array_Expr,
	^Elision,
	^Object_Expr,
	^Object_Property,
	^Object_Method_Property,
	^Template_Literal,
	^Tagged_Template_Expr,
	^Template_Element,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Call_Expr,
	^New_Expr,
	^Import_Meta,
	^New_Target,
	^Spread_Element,
	^Update_Expr,
	^Unary_Expr,
	^Binary_Expr,
	^Private_In_Expr,
	^Logical_Expr,
	^Conditional_Expr,
	^Assignment_Expr,
	^Sequence_Expr,
	^Await_Expr,
	^Chain_Expr,
	^Paren_Expr,
	^Yield_Expr,
	^Import_Expr,
	^Arrow_Function_Expr,
	^V8_Intrinsic_Expr,
	^Array_Assign_Target,
	^Object_Assign_Target,
	^Assign_Target_Rest,
	^Assign_Target_With_Default,
	^Assign_Target_Property_Ident,
	^Assign_Target_Property_Property,
	// 58..=80
	^Block_Stmt,
	^Variable_Declaration,
	^Variable_Declarator,
	^Empty_Stmt,
	^Expr_Stmt,
	^If_Stmt,
	^Do_While_Stmt,
	^While_Stmt,
	^For_Stmt,
	^For_In_Stmt,
	^For_Of_Stmt,
	^Continue_Stmt,
	^Break_Stmt,
	^Return_Stmt,
	^With_Stmt,
	^Switch_Stmt,
	^Switch_Case,
	^Labeled_Stmt,
	^Throw_Stmt,
	^Try_Stmt,
	^Catch_Clause,
	^Catch_Param,
	^Debugger_Stmt,
	// 81..=85
	^Assignment_Pattern,
	^Object_Pattern,
	^Binding_Property,
	^Array_Pattern,
	^Binding_Rest_Element,
	// 86..=90
	^Function_Node,
	^Formal_Parameters,
	^Formal_Parameter,
	^Formal_Parameter_Rest,
	^Function_Body,
	// 91..=97
	^Class_Node,
	^Class_Body,
	^Method_Definition,
	^Property_Definition,
	^Accessor_Property,
	^Static_Block,
	^Decorator,
	// 98..=109
	^Import_Declaration,
	^Import_Specifier,
	^Import_Default_Specifier,
	^Import_Namespace_Specifier,
	^With_Clause,
	^Import_Attribute,
	^Export_Declaration,
	^Export_Named_Declaration,
	^Export_From_Declaration,
	^Export_Default_Declaration,
	^Export_All_Declaration,
	^Export_Specifier,
	// 110..=129
	^Ts_Enum_Declaration,
	^Ts_Enum_Body,
	^Ts_Enum_Member,
	^Ts_Type_Alias_Declaration,
	^Ts_Interface_Declaration,
	^Ts_Interface_Body,
	^Ts_Interface_Heritage,
	^Ts_Class_Implements,
	^Ts_Module_Declaration,
	^Ts_Module_Block,
	^Ts_Import_Equals_Declaration,
	^Ts_External_Module_Reference,
	^Ts_Export_Assignment,
	^Ts_Namespace_Export_Declaration,
	^Ts_Property_Signature,
	^Ts_Index_Signature,
	^Ts_Index_Signature_Name,
	^Ts_Call_Signature_Declaration,
	^Ts_Method_Signature,
	^Ts_Construct_Signature_Declaration,
	// 130..=138
	^Ts_This_Parameter,
	^Ts_Type_Parameter_Declaration,
	^Ts_Type_Parameter,
	^Ts_Type_Parameter_Instantiation,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Type_Assertion,
	^Ts_Non_Null_Expr,
	^Ts_Instantiation_Expr,
	// 139..=152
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
	// 153..=179
	^Ts_Array_Type,
	^Ts_Conditional_Type,
	^Ts_Constructor_Type,
	^Ts_Function_Type,
	^Ts_Import_Type,
	^Ts_Import_Type_Qualified_Name,
	^Ts_Indexed_Access_Type,
	^Ts_Infer_Type,
	^Ts_Intersection_Type,
	^Ts_Literal_Type,
	^Ts_Mapped_Type,
	^Ts_Named_Tuple_Member,
	^Ts_Optional_Type,
	^Ts_Rest_Type,
	^Ts_Parenthesized_Type,
	^Ts_Template_Literal_Type,
	^Ts_Tuple_Type,
	^Ts_Type_Literal,
	^Ts_Type_Operator,
	^Ts_Type_Predicate,
	^Ts_Type_Query,
	^Ts_Type_Reference,
	^Ts_Qualified_Name,
	^Ts_Union_Type,
	^Jsdoc_Nullable_Type,
	^Jsdoc_Non_Nullable_Type,
	^Jsdoc_Unknown_Type,
	// 224 (union tag 180): Host Format Extensions
	^Host_Expr,
	// 196..=201 (union tags 181..=186): JSX / TSX Nodes
	^Jsx_Element,
	^Jsx_Fragment,
	^Jsx_Namespaced_Name,
	^Jsx_Member_Expression,
	^Jsx_Spread_Attribute,
	^Jsx_Spread_Child,
}

// Primary expression union (46 variants).
Expr :: union {
	^Invalid_Expr,
	^Host_Expr,
	^Boolean_Literal,
	^Null_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^RegExp_Literal,
	^Ident_Ref,
	^This_Expr,
	^Super_Expr,
	^Array_Expr,
	^Object_Expr,
	^Function_Node,
	^Arrow_Function_Expr,
	^Class_Node,
	^Template_Literal,
	^Tagged_Template_Expr,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Call_Expr,
	^New_Expr,
	^Import_Meta,
	^New_Target,
	^Update_Expr,
	^Unary_Expr,
	^Binary_Expr,
	^Private_In_Expr,
	^Logical_Expr,
	^Conditional_Expr,
	^Assignment_Expr,
	^Sequence_Expr,
	^Await_Expr,
	^Chain_Expr,
	^Paren_Expr,
	^Yield_Expr,
	^Import_Expr,
	^V8_Intrinsic_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Type_Assertion,
	^Ts_Non_Null_Expr,
	^Ts_Instantiation_Expr,
	^Jsx_Element,
	^Jsx_Fragment,
}

// Primary statement union (35 variants).
Stmt :: union {
	^Invalid_Stmt,
	^Block_Stmt,
	^Empty_Stmt,
	^Expr_Stmt,
	^If_Stmt,
	^Do_While_Stmt,
	^While_Stmt,
	^For_Stmt,
	^For_In_Stmt,
	^For_Of_Stmt,
	^Continue_Stmt,
	^Break_Stmt,
	^Return_Stmt,
	^With_Stmt,
	^Switch_Stmt,
	^Labeled_Stmt,
	^Throw_Stmt,
	^Try_Stmt,
	^Debugger_Stmt,
	^Variable_Declaration,
	^Function_Node,
	^Class_Node,
	^Ts_Enum_Declaration,
	^Ts_Type_Alias_Declaration,
	^Ts_Interface_Declaration,
	^Ts_Module_Declaration,
	^Ts_Import_Equals_Declaration,
	^Import_Declaration,
	^Export_Declaration,
	^Export_Named_Declaration,
	^Export_From_Declaration,
	^Export_Default_Declaration,
	^Export_All_Declaration,
	^Ts_Export_Assignment,
	^Ts_Namespace_Export_Declaration,
}

// Declaration subset of Stmt (8 variants).
Decl :: union {
	^Variable_Declaration,
	^Function_Node,
	^Class_Node,
	^Ts_Enum_Declaration,
	^Ts_Type_Alias_Declaration,
	^Ts_Interface_Declaration,
	^Ts_Module_Declaration,
	^Ts_Import_Equals_Declaration,
}

// Module declaration subset of Stmt (8 variants).
Module_Decl :: union {
	^Import_Declaration,
	^Export_Declaration,
	^Export_Named_Declaration,
	^Export_From_Declaration,
	^Export_Default_Declaration,
	^Export_All_Declaration,
	^Ts_Export_Assignment,
	^Ts_Namespace_Export_Declaration,
}

// Binding pattern union (5 variants).
Binding_Pattern :: union {
	^Invalid_Binding,
	^Binding_Ident,
	^Object_Pattern,
	^Array_Pattern,
	^Assignment_Pattern,
}

// Assignment target union (11 variants).
Assign_Target :: union {
	^Invalid_Expr,
	^Ident_Ref,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Non_Null_Expr,
	^Ts_Type_Assertion,
	^Array_Assign_Target,
	^Object_Assign_Target,
}

// Simple (non-destructuring) assignment target union (9 variants).
Simple_Assign_Target :: union {
	^Invalid_Expr,
	^Ident_Ref,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Non_Null_Expr,
	^Ts_Type_Assertion,
}

// Object destructuring assignment target property (2 variants).
Assign_Target_Property :: union {
	^Assign_Target_Property_Ident,
	^Assign_Target_Property_Property,
}

// Class body element union (5 variants).
Class_Element :: union {
	^Static_Block,
	^Method_Definition,
	^Property_Definition,
	^Accessor_Property,
	^Ts_Index_Signature,
}

// Object literal property union (3 variants).
Object_Property_Kind :: union {
	^Object_Property,
	^Object_Method_Property,
	^Spread_Element,
}

// Member expression union (3 variants).
Member_Expr :: union {
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
}

// Optional chaining expression element union (5 variants).
Chain_Elem :: union {
	^Call_Expr,
	^Ts_Non_Null_Expr,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
}

// ES module import/export specifier name union (3 variants).
Module_Export_Name :: union {
	^Ident_Name,
	^Ident_Ref,
	^String_Literal,
}

// Import declaration specifier union (3 variants).
Import_Decl_Spec :: union {
	^Import_Specifier,
	^Import_Default_Specifier,
	^Import_Namespace_Specifier,
}

// Import attribute key union (2 variants).
Import_Attribute_Key :: union {
	^Ident_Name,
	^String_Literal,
}

// Call/new argument union (47 variants: exact 46 `Expr` variants in identical order + `^Spread_Element`).
// Kept 16B all-pointer so `expr_to_argument` / `argument_as_expr` are zero-cost O(1).
Argument :: union {
	^Invalid_Expr,
	^Host_Expr,
	^Boolean_Literal,
	^Null_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^RegExp_Literal,
	^Ident_Ref,
	^This_Expr,
	^Super_Expr,
	^Array_Expr,
	^Object_Expr,
	^Function_Node,
	^Arrow_Function_Expr,
	^Class_Node,
	^Template_Literal,
	^Tagged_Template_Expr,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Call_Expr,
	^New_Expr,
	^Import_Meta,
	^New_Target,
	^Update_Expr,
	^Unary_Expr,
	^Binary_Expr,
	^Private_In_Expr,
	^Logical_Expr,
	^Conditional_Expr,
	^Assignment_Expr,
	^Sequence_Expr,
	^Await_Expr,
	^Chain_Expr,
	^Paren_Expr,
	^Yield_Expr,
	^Import_Expr,
	^V8_Intrinsic_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Type_Assertion,
	^Ts_Non_Null_Expr,
	^Ts_Instantiation_Expr,
	^Jsx_Element,
	^Jsx_Fragment,
	^Spread_Element,
}

// Array literal element union (48 variants: exact 46 `Expr` variants in identical order + `^Spread_Element`, `^Elision`).
// Kept 16B all-pointer so `expr_to_array_elem` / `array_elem_as_expr` are zero-cost O(1).
Array_Elem :: union {
	^Invalid_Expr,
	^Host_Expr,
	^Boolean_Literal,
	^Null_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^RegExp_Literal,
	^Ident_Ref,
	^This_Expr,
	^Super_Expr,
	^Array_Expr,
	^Object_Expr,
	^Function_Node,
	^Arrow_Function_Expr,
	^Class_Node,
	^Template_Literal,
	^Tagged_Template_Expr,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Call_Expr,
	^New_Expr,
	^Import_Meta,
	^New_Target,
	^Update_Expr,
	^Unary_Expr,
	^Binary_Expr,
	^Private_In_Expr,
	^Logical_Expr,
	^Conditional_Expr,
	^Assignment_Expr,
	^Sequence_Expr,
	^Await_Expr,
	^Chain_Expr,
	^Paren_Expr,
	^Yield_Expr,
	^Import_Expr,
	^V8_Intrinsic_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Type_Assertion,
	^Ts_Non_Null_Expr,
	^Ts_Instantiation_Expr,
	^Jsx_Element,
	^Jsx_Fragment,
	^Spread_Element,
	^Elision,
}

// Object/class/property key union (48 variants: exact 46 `Expr` variants in identical order + `^Ident_Name`, `^Private_Ident`).
// Kept 16B all-pointer so `expr_to_property_key` / `property_key_as_expr` are zero-cost O(1).
Property_Key :: union {
	^Invalid_Expr,
	^Host_Expr,
	^Boolean_Literal,
	^Null_Literal,
	^Numeric_Literal,
	^BigInt_Literal,
	^String_Literal,
	^RegExp_Literal,
	^Ident_Ref,
	^This_Expr,
	^Super_Expr,
	^Array_Expr,
	^Object_Expr,
	^Function_Node,
	^Arrow_Function_Expr,
	^Class_Node,
	^Template_Literal,
	^Tagged_Template_Expr,
	^Computed_Member_Expr,
	^Static_Member_Expr,
	^Private_Field_Expr,
	^Call_Expr,
	^New_Expr,
	^Import_Meta,
	^New_Target,
	^Update_Expr,
	^Unary_Expr,
	^Binary_Expr,
	^Private_In_Expr,
	^Logical_Expr,
	^Conditional_Expr,
	^Assignment_Expr,
	^Sequence_Expr,
	^Await_Expr,
	^Chain_Expr,
	^Paren_Expr,
	^Yield_Expr,
	^Import_Expr,
	^V8_Intrinsic_Expr,
	^Ts_As_Expr,
	^Ts_Satisfies_Expr,
	^Ts_Type_Assertion,
	^Ts_Non_Null_Expr,
	^Ts_Instantiation_Expr,
	^Jsx_Element,
	^Jsx_Fragment,
	^Ident_Name,
	^Private_Ident,
}

// =============================================================================
// Wrapper 24B Unions (JS)
// =============================================================================

For_Init :: union {
	^Variable_Declaration,
	Expr,
}

For_Left :: union {
	^Variable_Declaration,
	Assign_Target,
}

Export_Default_Decl_Kind :: union {
	^Function_Node,
	^Class_Node,
	^Ts_Interface_Declaration,
	Expr,
}

Arrow_Function_Body :: union {
	^Function_Body,
	Expr,
}

Array_Pattern_Elem :: union {
	^Elision,
	Binding_Pattern,
}

Assign_Target_Maybe_Default :: union {
	^Assign_Target_With_Default,
	Assign_Target,
}

Array_Assign_Target_Elem :: union {
	^Elision,
	^Assign_Target_With_Default,
	Assign_Target,
}
