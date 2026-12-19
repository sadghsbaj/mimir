#+vet explicit-allocators
package ast

// Concrete AST node kind discriminant (1..=180 active JS+TS, 0 = Invalid).
// Reserved ranges:
//   181..=195: future JS/TS nodes
//   196..=223: JSX/TSX nodes
//   224..=255: embedded host formats (Svelte/Vue/etc.)
// Active enum values 1..=180 match the 1-based variant tag order of `Ast_Node` exactly.
Ast_Kind :: enum u8 {
	Invalid = 0,

	// 1..=7: Root, Meta & Error Recovery
	Program         = 1,
	Hashbang        = 2,
	Directive       = 3,
	Invalid_Expr    = 4,
	Invalid_Stmt    = 5,
	Invalid_Binding = 6,
	Invalid_Ts_Type = 7,

	// 8..=12: Identifiers
	Ident_Name    = 8,
	Ident_Ref     = 9,
	Binding_Ident = 10,
	Label_Ident   = 11,
	Private_Ident = 12,

	// 13..=18: Literals
	Boolean_Literal = 13,
	Null_Literal    = 14,
	Numeric_Literal = 15,
	BigInt_Literal  = 16,
	String_Literal  = 17,
	RegExp_Literal  = 18,

	// 19..=57: JS Exprs & Assign Targets (39)
	This_Expr                       = 19,
	Super_Expr                      = 20,
	Array_Expr                      = 21,
	Elision                         = 22,
	Object_Expr                     = 23,
	Object_Property                 = 24,
	Object_Method_Property          = 25,
	Template_Literal                = 26,
	Tagged_Template_Expr            = 27,
	Template_Element                = 28,
	Computed_Member_Expr            = 29,
	Static_Member_Expr              = 30,
	Private_Field_Expr              = 31,
	Call_Expr                       = 32,
	New_Expr                        = 33,
	Import_Meta                     = 34,
	New_Target                      = 35,
	Spread_Element                  = 36,
	Update_Expr                     = 37,
	Unary_Expr                      = 38,
	Binary_Expr                     = 39,
	Private_In_Expr                 = 40,
	Logical_Expr                    = 41,
	Conditional_Expr                = 42,
	Assignment_Expr                 = 43,
	Sequence_Expr                   = 44,
	Await_Expr                      = 45,
	Chain_Expr                      = 46,
	Paren_Expr                      = 47,
	Yield_Expr                      = 48,
	Import_Expr                     = 49,
	Arrow_Function_Expr             = 50,
	V8_Intrinsic_Expr               = 51,
	Array_Assign_Target             = 52,
	Object_Assign_Target            = 53,
	Assign_Target_Rest              = 54,
	Assign_Target_With_Default      = 55,
	Assign_Target_Property_Ident    = 56,
	Assign_Target_Property_Property = 57,

	// 58..=80: JS Stmts & Clauses (23)
	Block_Stmt           = 58,
	Variable_Declaration = 59,
	Variable_Declarator  = 60,
	Empty_Stmt           = 61,
	Expr_Stmt            = 62,
	If_Stmt              = 63,
	Do_While_Stmt        = 64,
	While_Stmt           = 65,
	For_Stmt             = 66,
	For_In_Stmt          = 67,
	For_Of_Stmt          = 68,
	Continue_Stmt        = 69,
	Break_Stmt           = 70,
	Return_Stmt          = 71,
	With_Stmt            = 72,
	Switch_Stmt          = 73,
	Switch_Case          = 74,
	Labeled_Stmt         = 75,
	Throw_Stmt           = 76,
	Try_Stmt             = 77,
	Catch_Clause         = 78,
	Catch_Param          = 79,
	Debugger_Stmt        = 80,

	// 81..=85: Patterns (5)
	Assignment_Pattern   = 81,
	Object_Pattern       = 82,
	Binding_Property     = 83,
	Array_Pattern        = 84,
	Binding_Rest_Element = 85,

	// 86..=90: Functions (5)
	Function_Node         = 86,
	Formal_Parameters     = 87,
	Formal_Parameter      = 88,
	Formal_Parameter_Rest = 89,
	Function_Body         = 90,

	// 91..=97: Classes & Decorators (7)
	Class_Node          = 91,
	Class_Body          = 92,
	Method_Definition   = 93,
	Property_Definition = 94,
	Accessor_Property   = 95,
	Static_Block        = 96,
	Decorator           = 97,

	// 98..=109: ES Modules (12)
	Import_Declaration         = 98,
	Import_Specifier           = 99,
	Import_Default_Specifier   = 100,
	Import_Namespace_Specifier = 101,
	With_Clause                = 102,
	Import_Attribute           = 103,
	Export_Declaration         = 104,
	Export_Named_Declaration   = 105,
	Export_From_Declaration    = 106,
	Export_Default_Declaration = 107,
	Export_All_Declaration     = 108,
	Export_Specifier           = 109,

	// 110..=129: TS Decls & Sigs (20)
	Ts_Enum_Declaration              = 110,
	Ts_Enum_Body                     = 111,
	Ts_Enum_Member                   = 112,
	Ts_Type_Alias_Declaration        = 113,
	Ts_Interface_Declaration         = 114,
	Ts_Interface_Body                = 115,
	Ts_Interface_Heritage            = 116,
	Ts_Class_Implements              = 117,
	Ts_Module_Declaration            = 118,
	Ts_Module_Block                  = 119,
	Ts_Import_Equals_Declaration     = 120,
	Ts_External_Module_Reference     = 121,
	Ts_Export_Assignment             = 122,
	Ts_Namespace_Export_Declaration  = 123,
	Ts_Property_Signature            = 124,
	Ts_Index_Signature               = 125,
	Ts_Index_Signature_Name          = 126,
	Ts_Call_Signature_Declaration    = 127,
	Ts_Method_Signature              = 128,
	Ts_Construct_Signature_Declaration = 129,

	// 130..=139: TS Exprs, Params & Annotations (10)
	Ts_This_Parameter               = 130,
	Ts_Type_Annotation              = 131,
	Ts_Type_Parameter_Declaration   = 132,
	Ts_Type_Parameter               = 133,
	Ts_Type_Parameter_Instantiation = 134,
	Ts_As_Expr                      = 135,
	Ts_Satisfies_Expr               = 136,
	Ts_Type_Assertion               = 137,
	Ts_Non_Null_Expr                = 138,
	Ts_Instantiation_Expr           = 139,

	// 140..=153: TS Keyword Types (14)
	Ts_Any_Keyword       = 140,
	Ts_BigInt_Keyword    = 141,
	Ts_Boolean_Keyword   = 142,
	Ts_Intrinsic_Keyword = 143,
	Ts_Never_Keyword     = 144,
	Ts_Null_Keyword      = 145,
	Ts_Number_Keyword    = 146,
	Ts_Object_Keyword    = 147,
	Ts_String_Keyword    = 148,
	Ts_Symbol_Keyword    = 149,
	Ts_This_Type         = 150,
	Ts_Undefined_Keyword = 151,
	Ts_Unknown_Keyword   = 152,
	Ts_Void_Keyword      = 153,

	// 154..=180: TS Compound, Named & JSDoc Types (27)
	Ts_Array_Type                 = 154,
	Ts_Conditional_Type           = 155,
	Ts_Constructor_Type           = 156,
	Ts_Function_Type              = 157,
	Ts_Import_Type                = 158,
	Ts_Import_Type_Qualified_Name = 159,
	Ts_Indexed_Access_Type        = 160,
	Ts_Infer_Type                 = 161,
	Ts_Intersection_Type          = 162,
	Ts_Literal_Type               = 163,
	Ts_Mapped_Type                = 164,
	Ts_Named_Tuple_Member         = 165,
	Ts_Optional_Type              = 166,
	Ts_Rest_Type                  = 167,
	Ts_Parenthesized_Type         = 168,
	Ts_Template_Literal_Type      = 169,
	Ts_Tuple_Type                 = 170,
	Ts_Type_Literal               = 171,
	Ts_Type_Operator              = 172,
	Ts_Type_Predicate             = 173,
	Ts_Type_Query                 = 174,
	Ts_Type_Reference             = 175,
	Ts_Qualified_Name             = 176,
	Ts_Union_Type                 = 177,
	Jsdoc_Nullable_Type           = 178,
	Jsdoc_Non_Nullable_Type       = 179,
	Jsdoc_Unknown_Type            = 180,

	// 196..=210: JSX / TSX Nodes (15)
	Jsx_Element              = 196,
	Jsx_Opening_Element      = 197,
	Jsx_Closing_Element      = 198,
	Jsx_Fragment             = 199,
	Jsx_Opening_Fragment     = 200,
	Jsx_Closing_Fragment     = 201,
	Jsx_Identifier           = 202,
	Jsx_Namespaced_Name      = 203,
	Jsx_Member_Expression    = 204,
	Jsx_Expression_Container = 205,
	Jsx_Empty_Expression     = 206,
	Jsx_Attribute            = 207,
	Jsx_Spread_Attribute     = 208,
	Jsx_Spread_Child         = 209,
	Jsx_Text                 = 210,

	// 224..=255: Host Format Extensions
	Host_Expr = 224,
}

AST_KIND_ACTIVE_MIN :: u8(1)
AST_KIND_ACTIVE_MAX :: u8(180)
AST_KIND_FUTURE_MIN :: u8(181)
AST_KIND_FUTURE_MAX :: u8(195)
AST_KIND_JSX_MIN :: u8(196)
AST_KIND_JSX_ACTIVE_MAX :: u8(210)
AST_KIND_JSX_MAX :: u8(223)
AST_KIND_HOST_MIN :: u8(224)
AST_KIND_HOST_MAX :: u8(255)

// Native 256-bit set of AST node kinds for O(1) whole-file and per-node filtering.
Ast_Kind_Set :: bit_set[Ast_Kind; [4]u64]

#assert(size_of(Ast_Kind) == 1 && align_of(Ast_Kind) == 1)
#assert(size_of(Ast_Kind_Set) == 32 && align_of(Ast_Kind_Set) == 8)

// Set of all error-recovery placeholder node kinds.
INVALID_KINDS :: Ast_Kind_Set{.Invalid_Expr, .Invalid_Stmt, .Invalid_Binding, .Invalid_Ts_Type}

// Return true iff prog contains at least one error-recovery placeholder node.
@(require_results)
has_invalid_nodes :: #force_inline proc "contextless" (prog: ^Program) -> bool {
	if prog == nil {
		return false
	}
	return (prog.present_kinds & INVALID_KINDS) != {}
}
