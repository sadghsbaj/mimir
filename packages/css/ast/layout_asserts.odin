#+vet explicit-allocators
package css_ast

// Compile-time layout, header-offset & hot-node size budget assertions.

// --- Core Header, Kinds & Comments ---
#assert(size_of(Node_Header) == 16 && align_of(Node_Header) == 8)
#assert(offset_of(Node_Header, span) == 0 && offset_of(Node_Header, id) == 8)
#assert(size_of(Raw_Ptr_Union) == 16 && align_of(Raw_Ptr_Union) == 8)
#assert(size_of(Css_Node_Kind) == 1 && align_of(Css_Node_Kind) == 1)
#assert(size_of(Css_Node_Kind_Set) == 16 && align_of(Css_Node_Kind_Set) == 8)
#assert(size_of(Comment) == 24 && align_of(Comment) == 8)
#assert(size_of(Comment_Range) == 8 && align_of(Comment_Range) == 4)
#assert(size_of(Node_Comment_Entry) == 32 && align_of(Node_Comment_Entry) == 8)
#assert(size_of(Comment_Table) == 32 && align_of(Comment_Table) == 8)

// --- Primary 16B All-Pointer Unions ---
#assert(size_of(Css_Node) == 16 && align_of(Css_Node) == 8)
#assert(size_of(Block_Item) == 16 && align_of(Block_Item) == 8)
#assert(size_of(Sub_Selector) == 16 && align_of(Sub_Selector) == 8)
#assert(size_of(Supports_Condition) == 16 && align_of(Supports_Condition) == 8)
#assert(size_of(Container_Condition) == 16 && align_of(Container_Condition) == 8)

// --- Flat Inline Value Layouts ---
#assert(size_of(Value_Payload) == 8 && align_of(Value_Payload) == 8)
#assert(size_of(Component_Value) <= 24 && align_of(Component_Value) == 8)
#assert(size_of(Component_Value) == 24)
#assert(size_of(Decoded_String) == 24 && align_of(Decoded_String) == 8)
#assert(size_of(If_Branch) == 56 && align_of(If_Branch) == 8)
#assert(size_of(Keyframe_Selector) == 24 && align_of(Keyframe_Selector) == 8)
#assert(size_of(Pseudo_Arg) == 32 && align_of(Pseudo_Arg) == 8)
#assert(size_of(Function_Param) == 64 && align_of(Function_Param) == 8)

// --- Hot Concrete Node Size Budgets & Header Offsets ---
#assert(size_of(Style_Rule) <= 64 && align_of(Style_Rule) == 8)
#assert(offset_of(Style_Rule, span) == 0 && offset_of(Style_Rule, id) == 8)

#assert(size_of(Declaration) <= 64 && align_of(Declaration) == 8)
#assert(offset_of(Declaration, span) == 0 && offset_of(Declaration, id) == 8)

#assert(size_of(Nested_Declarations) == 32 && align_of(Nested_Declarations) == 8)
#assert(offset_of(Nested_Declarations, span) == 0 && offset_of(Nested_Declarations, id) == 8)

#assert(size_of(Empty_Stmt) == 16 && align_of(Empty_Stmt) == 8)
#assert(offset_of(Empty_Stmt, span) == 0 && offset_of(Empty_Stmt, id) == 8)

#assert(size_of(Bogus_Rule) == 16 && align_of(Bogus_Rule) == 8)
#assert(offset_of(Bogus_Rule, span) == 0 && offset_of(Bogus_Rule, id) == 8)

#assert(size_of(Bogus_Decl) == 16 && align_of(Bogus_Decl) == 8)
#assert(offset_of(Bogus_Decl, span) == 0 && offset_of(Bogus_Decl, id) == 8)

#assert(size_of(Bogus_Selector) == 16 && align_of(Bogus_Selector) == 8)
#assert(offset_of(Bogus_Selector, span) == 0 && offset_of(Bogus_Selector, id) == 8)

#assert(size_of(Bogus_Sub_Selector) == 16 && align_of(Bogus_Sub_Selector) == 8)
#assert(offset_of(Bogus_Sub_Selector, span) == 0 && offset_of(Bogus_Sub_Selector, id) == 8)

#assert(size_of(Bogus_At_Rule) == 16 && align_of(Bogus_At_Rule) == 8)
#assert(offset_of(Bogus_At_Rule, span) == 0 && offset_of(Bogus_At_Rule, id) == 8)

#assert(size_of(Nesting_Selector) == 16 && align_of(Nesting_Selector) == 8)
#assert(size_of(Complex_Selector) == 32 && align_of(Complex_Selector) == 8)
#assert(size_of(Compound_Selector) == 40 && align_of(Compound_Selector) == 8)
#assert(size_of(Id_Selector) == 40 && align_of(Id_Selector) == 8)
#assert(size_of(Class_Selector) == 40 && align_of(Class_Selector) == 8)
#assert(size_of(Nth_Selector) == 40 && align_of(Nth_Selector) == 8)
#assert(size_of(Function_Value) == 56 && align_of(Function_Value) == 8)
#assert(size_of(Simple_Block_Value) == 32 && align_of(Simple_Block_Value) == 8)
#assert(size_of(If_Function_Value) == 32 && align_of(If_Function_Value) == 8)
#assert(size_of(Attr_Function_Value) == 80 && align_of(Attr_Function_Value) == 8)
#assert(size_of(Stylesheet) == 104 && align_of(Stylesheet) == 8)
#assert(offset_of(Stylesheet, span) == 0 && offset_of(Stylesheet, id) == 8)
