#+vet explicit-allocators
package check_types

import binder "mimir_check:binder"

// Dense 32-bit handle into a Type_Store.
// IDs 0..=23 are reserved for intrinsic singletons; dynamic types start at TYPE_FIRST_DYNAMIC (24).
Type_Id :: distinct u32
#assert(size_of(Type_Id) == 4 && align_of(Type_Id) == 4)

// Dense 1-based signature handle into Type_Store.signatures; 0 is reserved as SIG_ID_NONE.
Sig_Id :: distinct u32
#assert(size_of(Sig_Id) == 4 && align_of(Sig_Id) == 4)

SIG_ID_NONE :: Sig_Id(0)

// Dense 1-based type-mapper handle into Type_Store.mappers; 0 is reserved as identity / none.
Mapper_Id :: distinct u32
#assert(size_of(Mapper_Id) == 4 && align_of(Mapper_Id) == 4)

MAPPER_ID_NONE :: Mapper_Id(0)

// Dense 32-bit handle for an interned immutable []Type_Id:
//   - 0 (`TYPE_LIST_NONE`): empty list
//   - bit 31 set (`TYPE_LIST_INLINE_BIT | u32(t0)`): inline 1-element list `[t0]` (0 hashing, 0 probing)
//   - bit 31 clear (1..): 1-based index into Type_Store.type_lists.meta (len >= 2)
Type_List_Id :: distinct u32
#assert(size_of(Type_List_Id) == 4 && align_of(Type_List_Id) == 4)

TYPE_LIST_NONE        :: Type_List_Id(0)
TYPE_LIST_INLINE_BIT  :: u32(0x8000_0000)
TYPE_LIST_INLINE_MASK :: u32(0x7FFF_FFFF)

// Dense 1-based handle into Type_Store.members; 0 is reserved as empty / unresolved.
Members_Id :: distinct u32
#assert(size_of(Members_Id) == 4 && align_of(Members_Id) == 4)

MEMBERS_ID_NONE :: Members_Id(0)

// Reserved intrinsic singleton Type_Ids (0..=23).
TYPE_NONE                 :: Type_Id(0)
TYPE_ERROR                :: Type_Id(1)
TYPE_ANY                  :: Type_Id(2)
TYPE_UNKNOWN              :: Type_Id(3)
TYPE_NEVER                :: Type_Id(4)
TYPE_VOID                 :: Type_Id(5)
TYPE_UNDEFINED            :: Type_Id(6)
TYPE_NULL                 :: Type_Id(7)
TYPE_STRING               :: Type_Id(8)
TYPE_NUMBER               :: Type_Id(9)
TYPE_BIGINT               :: Type_Id(10)
TYPE_BOOLEAN              :: Type_Id(11)
TYPE_TRUE                 :: Type_Id(12)
TYPE_FALSE                :: Type_Id(13)
TYPE_ES_SYMBOL            :: Type_Id(14)
TYPE_NON_PRIMITIVE_OBJECT :: Type_Id(15) // `object`
TYPE_EMPTY_OBJECT         :: Type_Id(16) // `{}`
TYPE_SILENT_NEVER         :: Type_Id(17)
TYPE_AUTO                 :: Type_Id(18) // evolving array placeholder
TYPE_WILDCARD             :: Type_Id(19) // permissive conditional checks
TYPE_MARKER_SUPER         :: Type_Id(20) // empirical variance probing: supertype marker
TYPE_MARKER_SUB           :: Type_Id(21) // empirical variance probing: subtype marker
TYPE_MARKER_OTHER         :: Type_Id(22) // empirical variance probing: unrelated marker
// Slot 23 is reserved for future intrinsic singleton growth.
TYPE_FIRST_DYNAMIC        :: Type_Id(24)

// Type classification flags ordered by increasing structural/evaluation complexity
// so canonical sorting places cheap primitives before objects, indexed, and conditional types.
Type_Flag :: enum u32 {
	Any              = 0,
	Unknown          = 1,
	Undefined        = 2,
	Null             = 3,
	Void             = 4,
	String           = 5,
	Number           = 6,
	BigInt           = 7,
	Boolean          = 8,
	ES_Symbol        = 9,
	Unique_ES_Symbol = 10,
	String_Literal   = 11,
	Number_Literal   = 12,
	BigInt_Literal   = 13,
	Boolean_Literal  = 14,
	Enum_Literal     = 15,
	Enum             = 16,
	Non_Primitive    = 17,
	Never            = 18,
	Type_Parameter   = 19,
	Object           = 20,
	Index            = 21,
	Template_Literal = 22,
	String_Mapping   = 23,
	Substitution     = 24,
	Indexed_Access   = 25,
	Conditional      = 26,
	Union            = 27,
	Intersection     = 28,
	Error_Flag       = 29,
}

Type_Flags :: bit_set[Type_Flag; u32]
#assert(size_of(Type_Flags) == 4 && align_of(Type_Flags) == 4)

// Composite Type_Flags masks.
TYPE_FLAGS_LITERAL :: Type_Flags{
	.String_Literal,
	.Number_Literal,
	.BigInt_Literal,
	.Boolean_Literal,
}

TYPE_FLAGS_UNIT :: TYPE_FLAGS_LITERAL | Type_Flags{
	.Enum_Literal,
	.Unique_ES_Symbol,
	.Undefined,
	.Null,
}

TYPE_FLAGS_STRING_LIKE :: Type_Flags{
	.String,
	.String_Literal,
	.Template_Literal,
	.String_Mapping,
}

TYPE_FLAGS_NUMBER_LIKE :: Type_Flags{
	.Number,
	.Number_Literal,
	.Enum,
}

TYPE_FLAGS_BIGINT_LIKE :: Type_Flags{
	.BigInt,
	.BigInt_Literal,
}

TYPE_FLAGS_BOOLEAN_LIKE :: Type_Flags{
	.Boolean,
	.Boolean_Literal,
}

TYPE_FLAGS_ES_SYMBOL_LIKE :: Type_Flags{
	.ES_Symbol,
	.Unique_ES_Symbol,
}

TYPE_FLAGS_VOID_LIKE :: Type_Flags{
	.Void,
	.Undefined,
}

TYPE_FLAGS_NULLABLE :: Type_Flags{
	.Undefined,
	.Null,
}

TYPE_FLAGS_PRIMITIVE :: TYPE_FLAGS_LITERAL | Type_Flags{
	.String,
	.Number,
	.BigInt,
	.Boolean,
	.ES_Symbol,
	.Unique_ES_Symbol,
	.Void,
	.Undefined,
	.Null,
	.Enum,
	.Enum_Literal,
}

TYPE_FLAGS_INSTANTIABLE :: Type_Flags{
	.Type_Parameter,
	.Index,
	.Template_Literal,
	.String_Mapping,
	.Substitution,
	.Indexed_Access,
	.Conditional,
}

TYPE_FLAGS_UNION_OR_INTERSECTION :: Type_Flags{
	.Union,
	.Intersection,
}

TYPE_FLAGS_STRUCTURED :: Type_Flags{
	.Object,
	.Union,
	.Intersection,
}

// Fine-grained object, tuple, literal, and resolution state flags.
Object_Flag :: enum u32 {
	Class                            = 0,
	Interface                        = 1,
	Reference                        = 2,
	Tuple                            = 3,
	Anonymous                        = 4,
	Mapped                           = 5,
	Instantiated                     = 6,
	Object_Literal                   = 7,
	Evolving_Array                   = 8,
	Reverse_Mapped                   = 9,
	Fresh_Literal                    = 10,
	Array_Literal                    = 11,
	Members_Resolved                 = 12,
	Base_Types_Resolved              = 13,
	Contains_Widening_Type           = 14,
	Contains_Type_Variables_Computed = 15,
	Contains_Type_Variables          = 16,
	Is_Constrained_Type_Var          = 17,
	Contains_Spread                  = 18,
	Readonly_Tuple                   = 19,
	Is_Generic_Object_Type           = 20,
	Is_Class_Instance                = 21,
	Is_Constructor_Type              = 22,
	Jsx_Attributes                   = 23,
	Members_Resolving                = 24,
	Has_Polymorphic_This             = 25,
	Polymorphic_This_Checked         = 26,
	Instantiable_Checked             = 27,
	Is_Instantiable                  = 28,
}

Object_Flags :: bit_set[Object_Flag; u32]
#assert(size_of(Object_Flags) == 4 && align_of(Object_Flags) == 4)

// Discriminator identifying which payload pool `Type_Header.payload_idx` addresses.
Type_Kind :: enum u8 {
	Intrinsic        = 0,
	Literal          = 1,
	Unique_Symbol    = 2,
	Object           = 3,
	Tuple            = 4,
	Union            = 5,
	Intersection     = 6,
	Type_Parameter   = 7,
	Index            = 8,
	Indexed_Access   = 9,
	Conditional      = 10,
	Mapped           = 11,
	Template_Literal = 12,
	String_Mapping   = 13,
	Substitution     = 14,
}

// Variance probing flags cached per type parameter or generic target.
Variance_Flag :: enum u8 {
	Covariant     = 0,
	Contravariant = 1,
	Independent   = 2,
	Unmeasurable  = 3,
	Unreliable    = 4,
}

Variance_Flags :: bit_set[Variance_Flag; u8]
#assert(size_of(Variance_Flags) == 1 && align_of(Variance_Flags) == 1)

// Compact 24-byte hot type header stored contiguously in Type_Store.headers.
Type_Header :: struct {
	flags:        Type_Flags,
	object_flags: Object_Flags,
	payload_idx:  u32,
	symbol:       binder.Symbol_Id,
	alias_symbol: binder.Symbol_Id,
	kind:         Type_Kind,
	variance:     Variance_Flags,
	_pad:         u16,
}
#assert(size_of(Type_Header) == 24 && align_of(Type_Header) == 4)

// Four-valued Kleene-style ternary logic matching tsgo/tsc bit encoding:
//   False = 0 (0x00), Unknown = 1 (0x01), Maybe = 3 (0x03), True = -1 (0xFF).
// Bitwise `&` implements logical AND and bitwise `|` implements logical OR.
Ternary :: enum i8 {
	False   = 0,
	Unknown = 1,
	Maybe   = 3,
	True    = -1,
}
#assert(size_of(Ternary) == 1 && align_of(Ternary) == 1)

@(require_results)
ternary_and :: #force_inline proc "contextless" (a, b: Ternary) -> Ternary {
	return Ternary(i8(u8(a) & u8(b)))
}

@(require_results)
ternary_or :: #force_inline proc "contextless" (a, b: Ternary) -> Ternary {
	return Ternary(i8(u8(a) | u8(b)))
}
