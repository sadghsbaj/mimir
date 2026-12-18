#+vet explicit-allocators
package css_ast

import "core:mem"
import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Whole-stylesheet summary flags.
Stylesheet_Flag :: enum u8 {
	Has_Bom          = 0,
	Has_Charset      = 1,
	Has_Nesting      = 2,
	Has_Layers       = 3,
	Has_Custom_Props = 4,
	Has_Errors       = 5,
}

Stylesheet_Flags :: bit_set[Stylesheet_Flag; u16]

// Flags on Style_Rule.
Style_Rule_Flag :: enum u8 {
	Has_Nested_Rules = 0,
	Has_Nesting_Sel  = 1,
	Has_Declarations = 2,
	Has_Bogus_Sel    = 3,
}

Style_Rule_Flags :: bit_set[Style_Rule_Flag; u8]

// Flags on Nested_Declarations.
Nested_Decl_Flag :: enum u8 {
	Implicit = 0, // Implicit CSSNestedDeclarations interleaved after nested rules
}

Nested_Decl_Flags :: bit_set[Nested_Decl_Flag; u8]

// Compact 2-byte metadata flags on Declaration.
Decl_Flag :: enum u8 {
	Is_Important         = 0,
	Is_Custom_Property   = 1, // `--foo: ...`
	Has_Var_Ref          = 2, // contains `var(--...)`
	Has_Calc             = 3, // contains `calc(...)` or math function
	Has_If_Func          = 4, // contains `if(...)`
	Name_Escaped         = 5, // property name contains CSS escapes
	Has_Semicolon        = 6, // terminated by explicit `;`
	Is_Composes          = 7, // CSS Modules `composes: ...`
	Is_Result_Descriptor = 8, // `result: ...` inside `@function`
}

Decl_Flags :: bit_set[Decl_Flag; u16]

// Allocate a CSS AST node on allocator and initialize it with val.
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
// Root, Rules, Declarations & Error Recovery Nodes
// =============================================================================

// Root AST node representing a CSS stylesheet or embedded style fragment.
Stylesheet :: struct {
	span:          sp.Span,
	id:            css_syntax.Node_Id,
	node_count:    u32,
	source_id:     sp.Source_Id,
	embedding:     css_syntax.Css_Embedding_Kind,
	_pad0:         u8,
	flags:         Stylesheet_Flags,
	present_kinds: Css_Node_Kind_Set,
	items:         []Block_Item,
	comments:      []Comment,
	comment_table: Comment_Table,
}

// Qualified CSS style rule `<selector-list> { <block-contents> }`.
// Preserves exact source-order interleaving of declarations, Nested_Declarations, nested Style_Rules, and conditional at-rules.
Style_Rule :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        Style_Rule_Flags,
	_pad:         [3]u8,
	prelude_span: sp.Span,
	block_span:   sp.Span,
	selectors:    []Complex_Selector,
	items:        []Block_Item,
}

// Explicit/implicit CSSNestedDeclarations wrapper preserving source-order declarations interleaved after nested rules.
Nested_Declarations :: struct {
	span:         sp.Span,
	id:           css_syntax.Node_Id,
	flags:        Nested_Decl_Flags,
	_pad:         [3]u8,
	declarations: []^Declaration,
}

// Single CSS property or descriptor declaration `name: values [!important] [;]`.
Declaration :: struct {
	span:           sp.Span,
	id:             css_syntax.Node_Id,
	flags:          Decl_Flags,
	_pad:           u16,
	name_span:      sp.Span,
	important_span: sp.Span,
	name:           string,
	values:         []Component_Value,
}

// Stray/empty semicolon statement `;` inside a rule or stylesheet.
Empty_Stmt :: struct {
	span: sp.Span,
	id:   css_syntax.Node_Id,
	_pad: u32,
}

// Error-recovery placeholder for a malformed qualified rule.
Bogus_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	diag_index: u32,
}

// Error-recovery placeholder for a malformed declaration.
Bogus_Decl :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	diag_index: u32,
}

// Error-recovery placeholder for a malformed complex/relative selector.
Bogus_Selector :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	diag_index: u32,
}

// Error-recovery placeholder for a malformed sub-selector inside a Compound_Selector.
Bogus_Sub_Selector :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	diag_index: u32,
}

// Error-recovery placeholder for a malformed at-rule.
Bogus_At_Rule :: struct {
	span:       sp.Span,
	id:         css_syntax.Node_Id,
	diag_index: u32,
}
