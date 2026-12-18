#+vet explicit-allocators
package css_syntax

// Dense 0-based CSS AST node identifier; max(u32) is NODE_ID_NONE.
Node_Id :: distinct u32
#assert(size_of(Node_Id) == 4 && align_of(Node_Id) == 4)

NODE_ID_ROOT :: Node_Id(0)
NODE_ID_NONE :: Node_Id(max(u32))

// Dense 0-based CSS rule identifier; max(u32) is RULE_ID_NONE.
Rule_Id :: distinct u32
#assert(size_of(Rule_Id) == 4 && align_of(Rule_Id) == 4)

RULE_ID_NONE :: Rule_Id(max(u32))

// Dense 0-based cascade `@layer` identifier; max(u32) is LAYER_ID_NONE.
Layer_Id :: distinct u32
#assert(size_of(Layer_Id) == 4 && align_of(Layer_Id) == 4)

LAYER_ID_NONE :: Layer_Id(max(u32))

// Dense 0-based `@property` registration identifier; max(u32) is AT_PROPERTY_ID_NONE.
At_Property_Id :: distinct u32
#assert(size_of(At_Property_Id) == 4 && align_of(At_Property_Id) == 4)

AT_PROPERTY_ID_NONE :: At_Property_Id(max(u32))

// Dense 0-based custom property (`--*`) symbol identifier; max(u32) is CUSTOM_PROP_ID_NONE.
Custom_Prop_Id :: distinct u32
#assert(size_of(Custom_Prop_Id) == 4 && align_of(Custom_Prop_Id) == 4)

CUSTOM_PROP_ID_NONE :: Custom_Prop_Id(max(u32))

// Dense 0-based `var(--*)` reference identifier; max(u32) is VAR_REF_ID_NONE.
Var_Ref_Id :: distinct u32
#assert(size_of(Var_Ref_Id) == 4 && align_of(Var_Ref_Id) == 4)

VAR_REF_ID_NONE :: Var_Ref_Id(max(u32))

// Dense 0-based `@keyframes` table identifier; max(u32) is KEYFRAME_ID_NONE.
Keyframe_Id :: distinct u32
#assert(size_of(Keyframe_Id) == 4 && align_of(Keyframe_Id) == 4)

KEYFRAME_ID_NONE :: Keyframe_Id(max(u32))

// Dense 0-based named `@container` identifier; max(u32) is CONTAINER_ID_NONE.
Container_Id :: distinct u32
#assert(size_of(Container_Id) == 4 && align_of(Container_Id) == 4)

CONTAINER_ID_NONE :: Container_Id(max(u32))

// Return true iff id is NODE_ID_NONE.
@(require_results)
node_id_is_none :: #force_inline proc "contextless" (id: Node_Id) -> bool {
	return id == NODE_ID_NONE
}

// Return true iff id is RULE_ID_NONE.
@(require_results)
rule_id_is_none :: #force_inline proc "contextless" (id: Rule_Id) -> bool {
	return id == RULE_ID_NONE
}

// Return true iff id is LAYER_ID_NONE.
@(require_results)
layer_id_is_none :: #force_inline proc "contextless" (id: Layer_Id) -> bool {
	return id == LAYER_ID_NONE
}

// Return true iff id is AT_PROPERTY_ID_NONE.
@(require_results)
at_property_id_is_none :: #force_inline proc "contextless" (id: At_Property_Id) -> bool {
	return id == AT_PROPERTY_ID_NONE
}

// Return true iff id is CUSTOM_PROP_ID_NONE.
@(require_results)
custom_prop_id_is_none :: #force_inline proc "contextless" (id: Custom_Prop_Id) -> bool {
	return id == CUSTOM_PROP_ID_NONE
}

// Return true iff id is VAR_REF_ID_NONE.
@(require_results)
var_ref_id_is_none :: #force_inline proc "contextless" (id: Var_Ref_Id) -> bool {
	return id == VAR_REF_ID_NONE
}

// Return true iff id is KEYFRAME_ID_NONE.
@(require_results)
keyframe_id_is_none :: #force_inline proc "contextless" (id: Keyframe_Id) -> bool {
	return id == KEYFRAME_ID_NONE
}

// Return true iff id is CONTAINER_ID_NONE.
@(require_results)
container_id_is_none :: #force_inline proc "contextless" (id: Container_Id) -> bool {
	return id == CONTAINER_ID_NONE
}
