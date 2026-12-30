#+vet explicit-allocators
package check_types

import "mimir:str"
import binder "mimir_check:binder"

Literal_Kind :: enum u8 {
	String  = 0,
	Number  = 1,
	BigInt  = 2,
	Boolean = 3,
}

Literal_Data :: struct {
	raw_text:          string,
	num_val:           f64,
	str_atom:          str.Atom,
	fresh_type:        Type_Id,
	regular_type:      Type_Id,
	enum_symbol:       binder.Symbol_Id,
	enum_parent:       binder.Symbol_Id,
	enum_member_count: u16,
	kind:              Literal_Kind,
	bool_val:          bool,
}
#assert(size_of(Literal_Data) == 48 && align_of(Literal_Data) == 8)

Unique_Symbol_Data :: struct {
	name:   str.Atom,
	symbol: binder.Symbol_Id,
}
#assert(size_of(Unique_Symbol_Data) == 8 && align_of(Unique_Symbol_Data) == 4)

Prop_Flag :: enum u16 {
	Optional     = 0,
	Readonly     = 1,
	Private      = 2,
	Protected    = 3,
	Public       = 4,
	Static       = 5,
	Method       = 6,
	Get_Accessor = 7,
	Set_Accessor = 8,
	Abstract     = 9,
	Override     = 10,
	Computed     = 11,
	Late_Bound   = 12,
	Inherited    = 13,
	Numeric_Key  = 14,
}

Prop_Flags :: bit_set[Prop_Flag; u16]
#assert(size_of(Prop_Flags) == 2 && align_of(Prop_Flags) == 2)

Prop_Info :: struct {
	name:          str.Atom,
	type_id:       Type_Id,
	write_type_id: Type_Id, // TYPE_NONE means same as type_id
	symbol:        binder.Symbol_Id,
	decl:          binder.Node_Ref,
	flags:         Prop_Flags,
	_pad:          u16,
}
#assert(size_of(Prop_Info) == 28 && align_of(Prop_Info) == 4)

Index_Info :: struct {
	key_type:    Type_Id,
	value_type:  Type_Id,
	decl:        binder.Node_Ref,
	is_readonly: bool,
}

Param_Info :: struct {
	name:        str.Atom,
	type_id:     Type_Id,
	symbol:      binder.Symbol_Id,
	is_optional: bool,
	is_rest:     bool,
}

Type_Predicate_Kind :: enum u8 {
	None               = 0,
	Identifier         = 1,
	This               = 2,
	Asserts_Identifier = 3,
	Asserts_This       = 4,
}

Type_Predicate_Info :: struct {
	param_index: i32,
	param_name:  str.Atom,
	type_id:     Type_Id,
	kind:        Type_Predicate_Kind,
}

Literal_Param_State :: enum u8 {
	Unknown = 0,
	False   = 1,
	True    = 2,
}

Signature :: struct {
	type_params:         []Type_Id,
	params:              []Param_Info,
	decl:                binder.Node_Ref,
	predicate:           Type_Predicate_Info,
	id:                  Sig_Id,
	this_param:          Type_Id,
	return_type:         Type_Id,
	min_arg_count:       u32,
	target:              Sig_Id,
	mapper:              Mapper_Id,
	has_rest:            bool,
	is_abstract:         bool,
	is_method:           bool, // method signatures use bivariant parameter checking
	literal_param_state: Literal_Param_State,
}
#assert(size_of(Signature) == 88 && align_of(Signature) == 8)

// Compact 44-byte object shell; members live out-of-line in Type_Store.members only when present,
// and rare (<2%) cold fields live in Type_Store.object_cold.
Object_Type_Data :: struct {
	members_id:             Members_Id,
	decl:                   binder.Node_Ref,
	name:                   str.Atom,
	target:                 Type_Id,
	mapper:                 Mapper_Id,
	type_params:            Type_List_Id,
	type_args:              Type_List_Id,
	this_type:              Type_Id,
	regular_type:           Type_Id, // for fresh object literals
	outer_type_param_count: u16,
	_pad:                   u16,
}
#assert(size_of(Object_Type_Data) == 44 && align_of(Object_Type_Data) == 4)
#assert(size_of(Object_Type_Data) <= 48 && align_of(Object_Type_Data) == 4)

Member_Heap_Flag :: enum u8 {
	Props          = 0,
	Prop_Buckets   = 1,
	Call_Sigs      = 2,
	Construct_Sigs = 3,
	Index_Infos    = 4,
	Base_Types     = 5,
}

Member_Heap_Flags :: bit_set[Member_Heap_Flag; u8]
#assert(size_of(Member_Heap_Flags) == 1 && align_of(Member_Heap_Flags) == 1)

// Out-of-line object member table allocated in Type_Store.members ONLY when an object
// has properties, signatures, index signatures, or base types.
// Frozen builders allocate exact-sized slices in arena_alloc (heap_mask == {}); rare post-freeze
// or incremental appends grow geometrically in pool_alloc and mark their bit in heap_mask.
Structured_Members :: struct {
	props:          []Prop_Info,
	prop_buckets:   []u32, // promoted open-addressed index (0 = empty, else idx + 1)
	call_sigs:      []Sig_Id,
	construct_sigs: []Sig_Id,
	index_infos:    []Index_Info,
	base_types:     []Type_Id,
	prop_mask:      u32,
	prop_cap:       u32,
	call_cap:       u32,
	construct_cap:  u32,
	index_cap:      u32,
	base_cap:       u32,
	prop_shift:     u8,
	heap_mask:      Member_Heap_Flags,
	frozen:         bool,
	_pad:           u8,
}

// Sparse cold metadata for <2% of Object types (alias args, evolving arrays, reverse-mapped).
Object_Cold_Data :: struct {
	obj_id:                Type_Id, // TYPE_NONE == empty slot
	alias_type_args:       Type_List_Id,
	evolving_element_type: Type_Id,
	reverse_mapped_source: Type_Id,
	reverse_mapped_target: Type_Id,
}
#assert(size_of(Object_Cold_Data) == 20 && align_of(Object_Cold_Data) == 4)

Object_Cold_Table :: struct {
	entries: []Object_Cold_Data,
	count:   u32,
	mask:    u32,
}

Tuple_Elem_Flag :: enum u8 {
	Required = 0,
	Optional = 1,
	Rest     = 2,
	Variadic = 3,
}

Tuple_Elem_Flags :: bit_set[Tuple_Elem_Flag; u8]
#assert(size_of(Tuple_Elem_Flags) == 1 && align_of(Tuple_Elem_Flags) == 1)

Tuple_Data :: struct {
	elem_types:     []Type_Id,
	elem_flags:     []Tuple_Elem_Flags,
	elem_names:     []str.Atom,
	min_length:     u32,
	fixed_length:   u32,
	is_readonly:    bool,
	combined_flags: Tuple_Elem_Flags,
}

Union_Data :: struct {
	types:        []Type_Id,
	origin:       Type_Id,
	key_prop:     str.Atom,
	regular_type: Type_Id,
}

Intersection_Data :: struct {
	types: []Type_Id,
}

Type_Param_Data :: struct {
	name:         str.Atom,
	symbol:       binder.Symbol_Id,
	decl:         binder.Node_Ref,
	constraint:   Type_Id,
	default_type: Type_Id,
	target:       Type_Id,
	mapper:       Mapper_Id,
	is_this_type: bool,
	is_const:     bool,
	has_default:  bool,
}

Index_Type_Data :: struct {
	target:       Type_Id,
	strings_only: bool,
}

Indexed_Access_Data :: struct {
	object_type:            Type_Id,
	index_type:             Type_Id,
	simplified_for_reading: Type_Id,
	simplified_for_writing: Type_Id,
}

Conditional_Data :: struct {
	infer_params:   []Type_Id,
	decl:           binder.Node_Ref,
	origin:         Type_Id,
	check_type:     Type_Id,
	extends_type:   Type_Id,
	true_type:      Type_Id,
	false_type:     Type_Id,
	mapper:         Mapper_Id,
	resolved_true:  Type_Id,
	resolved_false: Type_Id,
	is_distributive: bool,
}

Mapped_Mod_Kind :: enum u8 {
	None   = 0,
	Add    = 1,
	Remove = 2,
}

Mapped_Data :: struct {
	decl:            binder.Node_Ref,
	origin:          Type_Id,
	type_param:      Type_Id,
	constraint_type: Type_Id,
	name_type:       Type_Id,
	template_type:   Type_Id,
	mapper:          Mapper_Id,
	resolved_object: Type_Id,
	readonly_mod:    Mapped_Mod_Kind,
	optional_mod:    Mapped_Mod_Kind,
	is_recursive:    bool,
}

Template_Literal_Data :: struct {
	texts: []string,
	types: []Type_Id,
}

String_Mapping_Kind :: enum u8 {
	Uppercase    = 0,
	Lowercase    = 1,
	Capitalize   = 2,
	Uncapitalize = 3,
}

String_Mapping_Data :: struct {
	target: Type_Id,
	kind:   String_Mapping_Kind,
}

Substitution_Data :: struct {
	base_type:   Type_Id,
	constraint:  Type_Id,
	is_no_infer: bool,
}
