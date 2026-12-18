#+vet explicit-allocators
package css_ast

// Concrete CSS AST node kind discriminant (1..=64 active, 0 = Invalid).
// Reserved range 65..=127: future CSS drafts (@mixin, @when/@else, SCSS/host extensions).
// Active enum values 1..=64 match the 1-based variant tag order of `Css_Node` exactly.
Css_Node_Kind :: enum u8 {
	Invalid = 0,

	// 1..=10: Root, Rules, Declarations & Error Recovery
	Stylesheet          = 1,
	Style_Rule          = 2,
	Nested_Declarations = 3,
	Declaration         = 4,
	Empty_Stmt          = 5,
	Bogus_Rule          = 6,
	Bogus_Decl          = 7,
	Bogus_Selector      = 8,
	Bogus_Sub_Selector  = 9,
	Bogus_At_Rule       = 10,

	// 11..=14: Dedicated Value AST Nodes
	Function_Value      = 11,
	Simple_Block_Value  = 12,
	If_Function_Value   = 13,
	Attr_Function_Value = 14,

	// 15..=24: Selectors
	Complex_Selector        = 15,
	Compound_Selector       = 16,
	Type_Selector           = 17,
	Id_Selector             = 18,
	Class_Selector          = 19,
	Nesting_Selector        = 20,
	Attr_Selector           = 21,
	Nth_Selector            = 22,
	Pseudo_Class_Selector   = 23,
	Pseudo_Element_Selector = 24,

	// 25..=31: Conditional / Grouping At-Rules
	Media_Rule          = 25,
	Supports_Rule       = 26,
	Container_Rule      = 27,
	Scope_Rule          = 28,
	Starting_Style_Rule = 29,
	Layer_Block_Rule    = 30,
	Document_Rule       = 31,

	// 32..=54: Statement, Descriptor, Modern & Dialect At-Rules
	Layer_Statement_Rule     = 32,
	Import_Rule              = 33,
	Namespace_Rule           = 34,
	Charset_Rule             = 35,
	Custom_Media_Rule        = 36,
	Keyframes_Rule           = 37,
	Keyframe_Block           = 38,
	Property_Rule            = 39,
	Position_Try_Rule        = 40,
	View_Transition_Rule     = 41,
	Font_Face_Rule           = 42,
	Counter_Style_Rule       = 43,
	Color_Profile_Rule       = 44,
	Font_Palette_Values_Rule = 45,
	Font_Feature_Values_Rule = 46,
	Font_Feature_Block_Rule  = 47,
	Page_Rule                = 48,
	Page_Margin_Rule         = 49,
	Viewport_Rule            = 50,
	Function_Rule            = 51,
	Css_Module_Value_Rule    = 52,
	Tailwind_At_Rule         = 53,
	Unknown_At_Rule          = 54,

	// 55..=64: Structured `@supports` & `@container` Condition Nodes
	Supports_Not                 = 55,
	Supports_Binary              = 56,
	Supports_Decl                = 57,
	Supports_Feature_Test        = 58,
	Container_Not                = 59,
	Container_Binary             = 60,
	Container_Size_Query         = 61,
	Container_Style_Query        = 62,
	Container_Scroll_State_Query = 63,
	Container_Anchored_Query     = 64,
}

CSS_NODE_KIND_ACTIVE_MIN :: u8(1)
CSS_NODE_KIND_ACTIVE_MAX :: u8(64)
CSS_NODE_KIND_RESERVED_MIN :: u8(65)
CSS_NODE_KIND_RESERVED_MAX :: u8(127)

// Native 128-bit set of CSS AST node kinds for O(1) whole-stylesheet filtering.
Css_Node_Kind_Set :: bit_set[Css_Node_Kind; [2]u64]

#assert(size_of(Css_Node_Kind) == 1 && align_of(Css_Node_Kind) == 1)
#assert(size_of(Css_Node_Kind_Set) == 16 && align_of(Css_Node_Kind_Set) == 8)

// Set of all error-recovery placeholder node kinds.
BOGUS_KINDS :: Css_Node_Kind_Set{
	.Bogus_Rule,
	.Bogus_Decl,
	.Bogus_Selector,
	.Bogus_Sub_Selector,
	.Bogus_At_Rule,
}

// Return true iff sheet contains at least one bogus error-recovery node.
@(require_results)
has_bogus_nodes :: #force_inline proc "contextless" (sheet: ^Stylesheet) -> bool {
	if sheet == nil {
		return false
	}
	return (sheet.present_kinds & BOGUS_KINDS) != {}
}

// =============================================================================
// Primary 16B All-Pointer Unions (`!no_nil`, `!shared_nil`, tag @ +8)
// =============================================================================

// Universal CSS AST node union (64 variants, exact 1-to-1 order bijection with Css_Node_Kind).
Css_Node :: union {
	// 1..=10: Root, Rules, Declarations & Error Recovery
	^Stylesheet,
	^Style_Rule,
	^Nested_Declarations,
	^Declaration,
	^Empty_Stmt,
	^Bogus_Rule,
	^Bogus_Decl,
	^Bogus_Selector,
	^Bogus_Sub_Selector,
	^Bogus_At_Rule,

	// 11..=14: Dedicated Value AST Nodes
	^Function_Value,
	^Simple_Block_Value,
	^If_Function_Value,
	^Attr_Function_Value,

	// 15..=24: Selectors
	^Complex_Selector,
	^Compound_Selector,
	^Type_Selector,
	^Id_Selector,
	^Class_Selector,
	^Nesting_Selector,
	^Attr_Selector,
	^Nth_Selector,
	^Pseudo_Class_Selector,
	^Pseudo_Element_Selector,

	// 25..=31: Conditional / Grouping At-Rules
	^Media_Rule,
	^Supports_Rule,
	^Container_Rule,
	^Scope_Rule,
	^Starting_Style_Rule,
	^Layer_Block_Rule,
	^Document_Rule,

	// 32..=54: Statement, Descriptor, Modern & Dialect At-Rules
	^Layer_Statement_Rule,
	^Import_Rule,
	^Namespace_Rule,
	^Charset_Rule,
	^Custom_Media_Rule,
	^Keyframes_Rule,
	^Keyframe_Block,
	^Property_Rule,
	^Position_Try_Rule,
	^View_Transition_Rule,
	^Font_Face_Rule,
	^Counter_Style_Rule,
	^Color_Profile_Rule,
	^Font_Palette_Values_Rule,
	^Font_Feature_Values_Rule,
	^Font_Feature_Block_Rule,
	^Page_Rule,
	^Page_Margin_Rule,
	^Viewport_Rule,
	^Function_Rule,
	^Css_Module_Value_Rule,
	^Tailwind_At_Rule,
	^Unknown_At_Rule,

	// 55..=64: Structured `@supports` & `@container` Condition Nodes
	^Supports_Not,
	^Supports_Binary,
	^Supports_Decl,
	^Supports_Feature_Test,
	^Container_Not,
	^Container_Binary,
	^Container_Size_Query,
	^Container_Style_Query,
	^Container_Scroll_State_Query,
	^Container_Anchored_Query,
}

// Statement / declaration / rule item appearing inside Stylesheet.items or any rule block body.
Block_Item :: union {
	^Declaration,
	^Nested_Declarations,
	^Style_Rule,
	^Media_Rule,
	^Supports_Rule,
	^Container_Rule,
	^Scope_Rule,
	^Starting_Style_Rule,
	^Layer_Block_Rule,
	^Document_Rule,
	^Layer_Statement_Rule,
	^Import_Rule,
	^Namespace_Rule,
	^Charset_Rule,
	^Custom_Media_Rule,
	^Keyframes_Rule,
	^Property_Rule,
	^Position_Try_Rule,
	^View_Transition_Rule,
	^Font_Face_Rule,
	^Counter_Style_Rule,
	^Color_Profile_Rule,
	^Font_Palette_Values_Rule,
	^Font_Feature_Values_Rule,
	^Font_Feature_Block_Rule,
	^Page_Rule,
	^Page_Margin_Rule,
	^Viewport_Rule,
	^Function_Rule,
	^Css_Module_Value_Rule,
	^Tailwind_At_Rule,
	^Unknown_At_Rule,
	^Empty_Stmt,
	^Bogus_Rule,
	^Bogus_Decl,
	^Bogus_At_Rule,
}

// Simple selector attached inside Compound_Selector.sub_selectors.
Sub_Selector :: union {
	^Type_Selector,
	^Id_Selector,
	^Class_Selector,
	^Attr_Selector,
	^Pseudo_Class_Selector,
	^Pseudo_Element_Selector,
	^Nesting_Selector,
	^Bogus_Sub_Selector,
}

// Structured boolean condition tree for `@supports` and `@import supports(...)`.
Supports_Condition :: union {
	^Supports_Not,
	^Supports_Binary,
	^Supports_Decl,
	^Supports_Feature_Test,
}

// Structured boolean query tree for `@container` (size, style, scroll-state, anchored).
Container_Condition :: union {
	^Container_Not,
	^Container_Binary,
	^Container_Size_Query,
	^Container_Style_Query,
	^Container_Scroll_State_Query,
	^Container_Anchored_Query,
}
