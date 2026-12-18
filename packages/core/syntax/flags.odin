#+vet explicit-allocators
package syntax

// Per-AST-node metadata flags.
Node_Flag :: enum u8 {
	Has_JSDoc = 0,
}

Node_Flags :: bit_set[Node_Flag; u8]
#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Per-comment classification and surrounding-newline flags.
Comment_Flag :: enum u8 {
	Is_Jsdoc            = 0,
	Is_Triple_Slash     = 1,
	Preceded_By_Newline = 2,
	Followed_By_Newline = 3,
}

Comment_Flags :: bit_set[Comment_Flag; u8]
#assert(size_of(Comment_Flags) == 1 && align_of(Comment_Flags) == 1)

// Whole-program summary flags populated by the parser for fast downstream dispatch.
Program_Flag :: enum u8 {
	Is_Module           = 0,
	Has_Top_Level_Await = 1,
	Has_Dynamic_Import  = 2,
	Has_Jsdoc           = 3,
	Has_Triple_Slash    = 4,
	Has_Non_Erasable_Ts = 5,
	Has_Hashbang        = 6,
}

Program_Flags :: bit_set[Program_Flag; u16]
#assert(size_of(Program_Flags) == 2 && align_of(Program_Flags) == 2)

// Lexical scope classification flags (JS + TS + embedded host scopes).
Scope_Flag :: enum u8 {
	Strict_Mode        = 0,
	Top                = 1,
	Function           = 2,
	Arrow              = 3,
	Class_Static_Block = 4,
	TS_Module_Block    = 5,
	Constructor        = 6,
	Get_Accessor       = 7,
	Set_Accessor       = 8,
	Catch_Clause       = 9,
	Direct_Eval        = 10,
	TS_Conditional     = 11,
	With               = 12,
	Template_Scope     = 13,
	Script_Setup       = 14,
}

Scope_Flags :: bit_set[Scope_Flag; u16]
#assert(size_of(Scope_Flags) == 2 && align_of(Scope_Flags) == 2)

// Scopes that host function-scoped `var` bindings.
SCOPE_FLAGS_VAR :: Scope_Flags{.Top, .Function, .Class_Static_Block, .TS_Module_Block}

// Return true iff scope hosts `var` declarations.
@(require_results)
scope_flags_is_var :: #force_inline proc "contextless" (f: Scope_Flags) -> bool {
	return (f & SCOPE_FLAGS_VAR) != {}
}

// Return true iff scope is a plain block scope (ignoring Strict_Mode and Direct_Eval qualifiers).
@(require_results)
scope_flags_is_block :: #force_inline proc "contextless" (f: Scope_Flags) -> bool {
	return (f - {.Strict_Mode, .Direct_Eval}) == {}
}

// Return true iff scope is in strict mode.
@(require_results)
scope_flags_is_strict_mode :: #force_inline proc "contextless" (f: Scope_Flags) -> bool {
	return .Strict_Mode in f
}

// Return f with Strict_Mode set when yes is true.
@(require_results)
scope_flags_with_strict_mode :: #force_inline proc "contextless" (
	f: Scope_Flags,
	yes: bool,
) -> Scope_Flags {
	return (f | {.Strict_Mode}) if yes else f
}

// Semantic symbol declaration flags covering ECMAScript, TypeScript, and host bindings.
Symbol_Flag :: enum u8 {
	Function_Scoped_Variable    = 0,
	Block_Scoped_Variable       = 1,
	Const_Variable              = 2,
	Class                       = 3,
	Catch_Variable              = 4,
	Function                    = 5,
	Import                      = 6,
	Type_Import                 = 7,
	Type_Alias                  = 8,
	Interface                   = 9,
	Regular_Enum                = 10,
	Const_Enum                  = 11,
	Enum_Member                 = 12,
	Type_Parameter              = 13,
	Namespace_Module            = 14,
	Value_Module                = 15,
	Ambient                     = 16,
	Function_Expression         = 17,
	Async_Or_Generator_Function = 18,
	No_Side_Effects             = 19,
	Reactive_Binding            = 20,
	Host_Global                 = 21,
}

Symbol_Flags :: bit_set[Symbol_Flag; u32]
#assert(size_of(Symbol_Flags) == 4 && align_of(Symbol_Flags) == 4)

// Composite symbol space masks (ECMAScript + TypeScript).
SYMBOL_FLAGS_ENUM         :: Symbol_Flags{.Const_Enum, .Regular_Enum}
SYMBOL_FLAGS_VARIABLE     :: Symbol_Flags{.Function_Scoped_Variable, .Block_Scoped_Variable}
SYMBOL_FLAGS_BLOCK_SCOPED :: Symbol_Flags{.Block_Scoped_Variable, .Class} | SYMBOL_FLAGS_ENUM
SYMBOL_FLAGS_VALUE        :: SYMBOL_FLAGS_VARIABLE | Symbol_Flags{.Class, .Function, .Enum_Member, .Value_Module} | SYMBOL_FLAGS_ENUM
SYMBOL_FLAGS_TYPE         :: Symbol_Flags{.Class, .Interface, .Enum_Member, .Type_Parameter, .Type_Alias} | SYMBOL_FLAGS_ENUM
SYMBOL_FLAGS_NAMESPACE    :: Symbol_Flags{.Value_Module, .Namespace_Module} | SYMBOL_FLAGS_ENUM

// Declaration-merging / redeclaration exclusion masks.
SYMBOL_EXCLUDES_FUNCTION_SCOPED_VARIABLE :: (SYMBOL_FLAGS_VALUE | {.Import}) - {.Function_Scoped_Variable, .Function}
SYMBOL_EXCLUDES_BLOCK_SCOPED_VARIABLE    :: SYMBOL_FLAGS_VALUE | {.Import}
SYMBOL_EXCLUDES_FUNCTION                 :: (SYMBOL_FLAGS_VALUE | {.Import}) - {.Function, .Function_Scoped_Variable, .Value_Module}
SYMBOL_EXCLUDES_CLASS                    :: (SYMBOL_FLAGS_VALUE | SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}) - {.Value_Module, .Interface}
SYMBOL_EXCLUDES_IMPORT_BINDING           :: SYMBOL_FLAGS_VALUE | SYMBOL_FLAGS_TYPE | SYMBOL_FLAGS_NAMESPACE | {.Import, .Type_Import}
SYMBOL_EXCLUDES_TYPE_IMPORT              :: SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}
SYMBOL_EXCLUDES_TYPE_ALIAS               :: SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}
SYMBOL_EXCLUDES_INTERFACE                :: (SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}) - {.Interface, .Class}
SYMBOL_EXCLUDES_TYPE_PARAMETER           :: (SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}) - {.Type_Parameter}
SYMBOL_EXCLUDES_CONST_ENUM               :: (SYMBOL_FLAGS_TYPE | SYMBOL_FLAGS_VALUE | {.Import, .Type_Import}) - {.Const_Enum}
SYMBOL_EXCLUDES_VALUE_MODULE             :: (SYMBOL_FLAGS_VALUE | {.Import}) - {.Function, .Class, .Regular_Enum, .Value_Module}
SYMBOL_EXCLUDES_NAMESPACE_MODULE         :: Symbol_Flags{}
SYMBOL_EXCLUDES_REGULAR_ENUM             :: (SYMBOL_FLAGS_VALUE | SYMBOL_FLAGS_TYPE | {.Import, .Type_Import}) - {.Regular_Enum, .Value_Module}
SYMBOL_EXCLUDES_ENUM_MEMBER              :: Symbol_Flags{.Enum_Member}

// Return the combined exclusion mask for all declaration kinds set in f.
@(require_results)
symbol_flags_excludes :: proc "contextless" (f: Symbol_Flags) -> Symbol_Flags {
	excludes: Symbol_Flags
	if .Function_Scoped_Variable in f {
		excludes |= SYMBOL_EXCLUDES_FUNCTION_SCOPED_VARIABLE
	}
	if .Block_Scoped_Variable in f {
		excludes |= SYMBOL_EXCLUDES_BLOCK_SCOPED_VARIABLE
	}
	if .Class in f {
		excludes |= SYMBOL_EXCLUDES_CLASS
	}
	if .Function in f {
		excludes |= SYMBOL_EXCLUDES_FUNCTION
	}
	if .Import in f {
		excludes |= SYMBOL_EXCLUDES_IMPORT_BINDING
	}
	if .Type_Import in f {
		excludes |= SYMBOL_EXCLUDES_TYPE_IMPORT
	}
	if .Type_Alias in f {
		excludes |= SYMBOL_EXCLUDES_TYPE_ALIAS
	}
	if .Interface in f {
		excludes |= SYMBOL_EXCLUDES_INTERFACE
	}
	if .Regular_Enum in f {
		excludes |= SYMBOL_EXCLUDES_REGULAR_ENUM
	}
	if .Const_Enum in f {
		excludes |= SYMBOL_EXCLUDES_CONST_ENUM
	}
	if .Enum_Member in f {
		excludes |= SYMBOL_EXCLUDES_ENUM_MEMBER
	}
	if .Type_Parameter in f {
		excludes |= SYMBOL_EXCLUDES_TYPE_PARAMETER
	}
	if .Value_Module in f {
		excludes |= SYMBOL_EXCLUDES_VALUE_MODULE
	}
	if .Namespace_Module in f {
		excludes |= SYMBOL_EXCLUDES_NAMESPACE_MODULE
	}
	return excludes
}

// Return true iff an incoming declaration may legally merge with an existing symbol's flags
// in the same scope under JS/TS declaration-merging rules.
@(require_results)
symbol_flags_can_merge :: proc "contextless" (existing, incoming: Symbol_Flags) -> bool {
	return (existing & symbol_flags_excludes(incoming)) == {} &&
		(incoming & symbol_flags_excludes(existing)) == {}
}

// Return true iff f represents a runtime value binding (including value imports).
@(require_results)
symbol_flags_is_value :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & (SYMBOL_FLAGS_VALUE | {.Import})) != {}
}

// Return true iff f represents a type binding (including classes, enums, interfaces, type aliases, type params, type imports).
@(require_results)
symbol_flags_is_type :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & (SYMBOL_FLAGS_TYPE | {.Type_Import})) != {}
}

// Return true iff f represents a namespace binding (instantiated/uninstantiated module or enum).
@(require_results)
symbol_flags_is_namespace :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & SYMBOL_FLAGS_NAMESPACE) != {}
}

// Return true iff f represents a `var`, `let`, or `const` variable binding.
@(require_results)
symbol_flags_is_variable :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & SYMBOL_FLAGS_VARIABLE) != {}
}

// Return true iff f represents a block-scoped lexical binding with TDZ (`let`/`const`, `class`, `enum`).
@(require_results)
symbol_flags_is_block_scoped :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & SYMBOL_FLAGS_BLOCK_SCOPED) != {}
}

// Return true iff a symbol with flags f can be referenced from a type position.
@(require_results)
symbol_flags_can_be_referenced_by_type :: #force_inline proc "contextless" (f: Symbol_Flags) -> bool {
	return (f & (SYMBOL_FLAGS_TYPE | SYMBOL_FLAGS_NAMESPACE | {.Import, .Type_Import})) != {}
}

// Return true iff a symbol with flags f can be referenced from a `typeof` value-as-type query.
@(require_results)
symbol_flags_can_be_referenced_by_value_as_type :: #force_inline proc "contextless" (
	f: Symbol_Flags,
) -> bool {
	return (f & (SYMBOL_FLAGS_VALUE | {.Import, .Type_Import})) != {}
}

// Return true iff a symbol with flags f can appear on the LHS of a qualified type name (`NS.T`).
@(require_results)
symbol_flags_can_be_referenced_as_namespace :: #force_inline proc "contextless" (
	f: Symbol_Flags,
) -> bool {
	return (f & (SYMBOL_FLAGS_NAMESPACE | {.Import, .Type_Import})) != {}
}

// How an identifier reference uses its target symbol (value read/write, type, value-as-type, namespace).
Reference_Flag :: enum u8 {
	Read                = 0,
	Write               = 1,
	Type                = 2,
	Value_As_Type       = 3,
	Namespace           = 4,
	Member_Write_Target = 5,
}

Reference_Flags :: bit_set[Reference_Flag; u8]
#assert(size_of(Reference_Flags) == 1 && align_of(Reference_Flags) == 1)

REFERENCE_FLAGS_VALUE :: Reference_Flags{.Read, .Write}

// Return true iff reference reads the symbol as a value.
@(require_results)
reference_flags_is_read :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return .Read in f
}

// Return true iff reference writes to the symbol as a value.
@(require_results)
reference_flags_is_write :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return .Write in f
}

// Return true iff reference accesses the symbol in a value context (read or write).
@(require_results)
reference_flags_is_value :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return (f & REFERENCE_FLAGS_VALUE) != {}
}

// Return true iff reference occurs in a type position.
@(require_results)
reference_flags_is_type :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return .Type in f
}

// Return true iff reference reads the symbol without writing to it.
@(require_results)
reference_flags_is_read_only :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return (.Read in f) && !(.Write in f)
}

// Return true iff reference writes to the symbol without reading it.
@(require_results)
reference_flags_is_write_only :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return (.Write in f) && !(.Read in f)
}

// Return true iff reference both reads and writes the symbol (e.g. `a += 1`, `++a`).
@(require_results)
reference_flags_is_read_write :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return (.Read in f) && (.Write in f)
}

// Return true iff reference is a value queried in a type context (e.g. `typeof x`).
@(require_results)
reference_flags_is_value_as_type :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return .Value_As_Type in f
}

// Return true iff reference resolves in namespace position (e.g. `NS.T`).
@(require_results)
reference_flags_is_namespace :: #force_inline proc "contextless" (f: Reference_Flags) -> bool {
	return .Namespace in f
}

// Return true iff reference is the object base of a property write/delete target (`a.x = 1`).
@(require_results)
reference_flags_is_member_write_target :: #force_inline proc "contextless" (
	f: Reference_Flags,
) -> bool {
	return .Member_Write_Target in f
}

// Class member element kind flags.
Class_Element_Flag :: enum u8 {
	Accessor = 0,
	Method   = 1,
	Property = 2,
	Setter   = 3,
	Getter   = 4,
}

Class_Element_Flags :: bit_set[Class_Element_Flag; u8]
#assert(size_of(Class_Element_Flags) == 1 && align_of(Class_Element_Flags) == 1)

// Compact 16-byte resolved or unresolved identifier reference record.
Reference :: struct {
	node_id:   Node_Id,
	symbol_id: Symbol_Id,
	scope_id:  Scope_Id,
	flags:     Reference_Flags,
	_pad:      [3]u8,
}

#assert(size_of(Reference) == 16 && align_of(Reference) == 4)
