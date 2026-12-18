#+vet explicit-allocators
package syntax

// Dense 0-based AST node identifier assigned by the parser; max(u32) is NODE_ID_NONE.
Node_Id :: distinct u32
#assert(size_of(Node_Id) == 4 && align_of(Node_Id) == 4)

NODE_ID_ROOT :: Node_Id(0)
NODE_ID_NONE :: Node_Id(max(u32))

// Dense 0-based lexical scope identifier; max(u32) is SCOPE_ID_NONE.
Scope_Id :: distinct u32
#assert(size_of(Scope_Id) == 4 && align_of(Scope_Id) == 4)

SCOPE_ID_ROOT :: Scope_Id(0)
SCOPE_ID_NONE :: Scope_Id(max(u32))

// Dense 0-based semantic symbol identifier; max(u32) is SYMBOL_ID_NONE.
Symbol_Id :: distinct u32
#assert(size_of(Symbol_Id) == 4 && align_of(Symbol_Id) == 4)

SYMBOL_ID_NONE :: Symbol_Id(max(u32))

// Dense 0-based identifier reference identifier; max(u32) is REFERENCE_ID_NONE.
Reference_Id :: distinct u32
#assert(size_of(Reference_Id) == 4 && align_of(Reference_Id) == 4)

REFERENCE_ID_NONE :: Reference_Id(max(u32))

// Dense 0-based statement label identifier; max(u32) is LABEL_ID_NONE.
Label_Id :: distinct u32
#assert(size_of(Label_Id) == 4 && align_of(Label_Id) == 4)

LABEL_ID_NONE :: Label_Id(max(u32))

// Dense 0-based redeclaration chain entry identifier; max(u32) is REDECLARATION_ID_NONE.
Redeclaration_Id :: distinct u32
#assert(size_of(Redeclaration_Id) == 4 && align_of(Redeclaration_Id) == 4)

REDECLARATION_ID_NONE :: Redeclaration_Id(max(u32))

// Dense 0-based class table identifier; max(u32) is CLASS_ID_NONE.
Class_Id :: distinct u32
#assert(size_of(Class_Id) == 4 && align_of(Class_Id) == 4)

CLASS_ID_NONE :: Class_Id(max(u32))

// Dense 0-based class element identifier; max(u32) is CLASS_ELEMENT_ID_NONE.
Class_Element_Id :: distinct u32
#assert(size_of(Class_Element_Id) == 4 && align_of(Class_Element_Id) == 4)

CLASS_ELEMENT_ID_NONE :: Class_Element_Id(max(u32))

// Return true iff id is NODE_ID_NONE.
@(require_results)
node_id_is_none :: #force_inline proc "contextless" (id: Node_Id) -> bool {
	return id == NODE_ID_NONE
}

// Return true iff id is SCOPE_ID_NONE.
@(require_results)
scope_id_is_none :: #force_inline proc "contextless" (id: Scope_Id) -> bool {
	return id == SCOPE_ID_NONE
}

// Return true iff id is SYMBOL_ID_NONE.
@(require_results)
symbol_id_is_none :: #force_inline proc "contextless" (id: Symbol_Id) -> bool {
	return id == SYMBOL_ID_NONE
}

// Return true iff id is REFERENCE_ID_NONE.
@(require_results)
reference_id_is_none :: #force_inline proc "contextless" (id: Reference_Id) -> bool {
	return id == REFERENCE_ID_NONE
}

// Return true iff id is LABEL_ID_NONE.
@(require_results)
label_id_is_none :: #force_inline proc "contextless" (id: Label_Id) -> bool {
	return id == LABEL_ID_NONE
}

// Return true iff id is REDECLARATION_ID_NONE.
@(require_results)
redeclaration_id_is_none :: #force_inline proc "contextless" (id: Redeclaration_Id) -> bool {
	return id == REDECLARATION_ID_NONE
}

// Return true iff id is CLASS_ID_NONE.
@(require_results)
class_id_is_none :: #force_inline proc "contextless" (id: Class_Id) -> bool {
	return id == CLASS_ID_NONE
}

// Return true iff id is CLASS_ELEMENT_ID_NONE.
@(require_results)
class_element_id_is_none :: #force_inline proc "contextless" (id: Class_Element_Id) -> bool {
	return id == CLASS_ELEMENT_ID_NONE
}
