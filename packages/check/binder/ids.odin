#+vet explicit-allocators
package binder

import "mimir:str"
import "mimir:syntax"

// Dense 0-based source file handle within a Program_Binder.
File_Id :: distinct u32
#assert(size_of(File_Id) == 4 && align_of(File_Id) == 4)

FILE_ID_NONE :: File_Id(max(u32))

// Dense 1-based typechecker symbol handle; 0 is reserved as SYMBOL_ID_NONE so
// zero-initialized slices automatically represent "no symbol".
Symbol_Id :: distinct u32
#assert(size_of(Symbol_Id) == 4 && align_of(Symbol_Id) == 4)

SYMBOL_ID_NONE :: Symbol_Id(0)

// Dense 1-based control-flow node handle; 0 is reserved as FLOW_ID_NONE.
Flow_Id :: distinct u32
#assert(size_of(Flow_Id) == 4 && align_of(Flow_Id) == 4)

FLOW_ID_NONE :: Flow_Id(0)

// Dense 1-based binder scope handle; 0 is reserved as SCOPE_ID_NONE.
Scope_Id :: distinct u32
#assert(size_of(Scope_Id) == 4 && align_of(Scope_Id) == 4)

SCOPE_ID_NONE :: Scope_Id(0)

// Dense 1-based Symbol_Table handle inside a Symbol_Table_Pool; 0 is reserved as empty.
Symbol_Table_Id :: distinct u32
#assert(size_of(Symbol_Table_Id) == 4 && align_of(Symbol_Table_Id) == 4)

SYMBOL_TABLE_ID_NONE :: Symbol_Table_Id(0)

// Cross-file AST node reference.
Node_Ref :: struct {
	file: File_Id,
	node: syntax.Node_Id,
}
#assert(size_of(Node_Ref) == 8 && align_of(Node_Ref) == 4)

NODE_REF_NONE :: Node_Ref{
	file = FILE_ID_NONE,
	node = syntax.NODE_ID_NONE,
}

// Control-flow graph node classification flags.
Flow_Flag :: enum u16 {
	Unreachable     = 0,
	Start           = 1,
	Branch_Label    = 2,
	Loop_Label      = 3,
	Assignment      = 4,
	True_Condition  = 5,
	False_Condition = 6,
	Switch_Clause   = 7,
	Array_Mutation  = 8,
	Call            = 9,
	Reduce_Label    = 10,
	Referenced      = 11,
	Shared          = 12,
}

Flow_Flags :: bit_set[Flow_Flag; u16]
#assert(size_of(Flow_Flags) == 2 && align_of(Flow_Flags) == 2)

FLOW_FLAGS_LABEL     :: Flow_Flags{.Branch_Label, .Loop_Label}
FLOW_FLAGS_CONDITION :: Flow_Flags{.True_Condition, .False_Condition}

// Compact 16-byte immutable control-flow graph node.
//
// Encoding by node kind:
// - Non-label nodes (Start, Unreachable, Assignment, True/False_Condition, Array_Mutation, Call):
//     node                     = associated AST Node_Id (or NODE_ID_NONE)
//     antecedent_or_edge_start = u32(antecedent Flow_Id)
//     edge_count               = 1 if antecedent != FLOW_ID_NONE else 0
// - Switch_Clause:
//     node                     = Switch_Stmt Node_Id
//     antecedent_or_edge_start = u32(pre_switch_case_flow)
//     edge_count               = packed (u32(clause_start) | (u32(clause_end) << 16))
// - Branch_Label / Loop_Label (after finalization):
//     node                     = NODE_ID_NONE
//     antecedent_or_edge_start = start index in File_Bind_Result.flow_edges
//     edge_count               = number of merged antecedent edges
// - Reduce_Label (after finalization):
//     node                     = NODE_ID_NONE
//     antecedent_or_edge_start = u32(antecedent Flow_Id)
//     edge_count               = index into File_Bind_Result.reduce_labels
Flow_Node :: struct {
	flags:                    Flow_Flags,
	_pad:                     u16,
	node:                     syntax.Node_Id,
	antecedent_or_edge_start: u32,
	edge_count:               u32,
}
#assert(size_of(Flow_Node) == 16 && align_of(Flow_Node) == 4)

// Side-table entry for Flow_Flag.Reduce_Label (try/finally antecedent reduction).
Flow_Reduce_Data :: struct {
	target:     Flow_Id,
	edge_start: u32,
	edge_count: u32,
}
#assert(size_of(Flow_Reduce_Data) == 12 && align_of(Flow_Reduce_Data) == 4)

// Pack a [start, end) switch clause range into Flow_Node.edge_count.
@(require_results)
flow_pack_switch_clause_range :: #force_inline proc "contextless" (start, end: u16) -> u32 {
	return u32(start) | (u32(end) << 16)
}

// Unpack the [start, end) switch clause range from a .Switch_Clause Flow_Node.
@(require_results)
flow_switch_clause_range :: #force_inline proc "contextless" (fn: Flow_Node) -> (start, end: u16) {
	return u16(fn.edge_count & 0xFFFF), u16(fn.edge_count >> 16)
}

// Return the direct antecedent Flow_Id for any non-label Flow_Node.
@(require_results)
flow_node_antecedent :: #force_inline proc "contextless" (fn: Flow_Node) -> Flow_Id {
	if (fn.flags & FLOW_FLAGS_LABEL) != {} {
		return FLOW_ID_NONE
	}
	return Flow_Id(fn.antecedent_or_edge_start)
}

// Return the antecedent Flow_Id slice for a finalized Branch_Label or Loop_Label.
@(require_results)
flow_node_edges :: #force_inline proc "contextless" (fn: Flow_Node, edges: []Flow_Id) -> []Flow_Id {
	if (fn.flags & FLOW_FLAGS_LABEL) == {} || fn.edge_count == 0 {
		return nil
	}
	start := int(fn.antecedent_or_edge_start)
	end := start + int(fn.edge_count)
	if start < 0 || end > len(edges) {
		return nil
	}
	return edges[start:end]
}

// TypeScript binder symbol flags (value, type, namespace, modifier, and transient meanings).
Check_Symbol_Flag :: enum u32 {
	Function_Scoped_Variable = 0,
	Block_Scoped_Variable    = 1,
	Property                 = 2,
	Enum_Member              = 3,
	Function                 = 4,
	Class                    = 5,
	Interface                = 6,
	Const_Enum               = 7,
	Regular_Enum             = 8,
	Value_Module             = 9,
	Namespace_Module         = 10,
	Type_Literal             = 11,
	Method                   = 12,
	Type_Alias               = 13,
	Get_Accessor             = 14,
	Set_Accessor             = 15,
	Type_Parameter           = 16,
	Alias                    = 17,
	Export_Value             = 18,
	Optional                 = 19,
	Readonly                 = 20,
	Static                   = 21,
	Private                  = 22,
	Protected                = 23,
	Public                   = 24,
	Abstract                 = 25,
	Ambient                  = 26,
	Transient                = 27,
	Const_Variable           = 28,
	Type_Only_Alias          = 29,
	Shorthand_Ambient_Module = 30,
}

Check_Symbol_Flags :: bit_set[Check_Symbol_Flag; u32]
#assert(size_of(Check_Symbol_Flags) == 4 && align_of(Check_Symbol_Flags) == 4)

// Composite meaning masks.
SYMBOL_VARIABLE_MASK  :: Check_Symbol_Flags{.Function_Scoped_Variable, .Block_Scoped_Variable}
SYMBOL_ENUM_MASK      :: Check_Symbol_Flags{.Regular_Enum, .Const_Enum}
SYMBOL_ACCESSOR_MASK  :: Check_Symbol_Flags{.Get_Accessor, .Set_Accessor}
SYMBOL_MODULE_MASK    :: Check_Symbol_Flags{.Value_Module, .Namespace_Module}
SYMBOL_CLASS_MEMBER   :: Check_Symbol_Flags{.Property, .Method} | SYMBOL_ACCESSOR_MASK

SYMBOL_VALUE_MASK :: SYMBOL_VARIABLE_MASK |
	SYMBOL_ENUM_MASK |
	SYMBOL_ACCESSOR_MASK |
	Check_Symbol_Flags{.Property, .Enum_Member, .Function, .Class, .Value_Module, .Method, .Export_Value}

SYMBOL_TYPE_MASK :: SYMBOL_ENUM_MASK |
	Check_Symbol_Flags{.Class, .Interface, .Enum_Member, .Type_Literal, .Type_Parameter, .Type_Alias}

SYMBOL_NAMESPACE_MASK :: SYMBOL_MODULE_MASK | SYMBOL_ENUM_MASK

SYMBOL_ALL_MASK :: SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK | SYMBOL_NAMESPACE_MASK | Check_Symbol_Flags{.Alias}

// Declaration-merging exclusion masks (aligned with TypeScript's binder rules).
SYMBOL_EXCLUDES_FUNCTION_SCOPED_VAR :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Function_Scoped_Variable}
SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR    :: SYMBOL_VALUE_MASK
SYMBOL_EXCLUDES_PARAMETER           :: SYMBOL_VALUE_MASK
SYMBOL_EXCLUDES_PROPERTY            :: SYMBOL_VALUE_MASK - (Check_Symbol_Flags{.Property} | SYMBOL_ACCESSOR_MASK)
SYMBOL_EXCLUDES_ENUM_MEMBER         :: SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK
SYMBOL_EXCLUDES_FUNCTION            :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Function, .Value_Module, .Class}
SYMBOL_EXCLUDES_CLASS               :: (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK) - Check_Symbol_Flags{.Value_Module, .Interface, .Function}
SYMBOL_EXCLUDES_INTERFACE           :: SYMBOL_TYPE_MASK - Check_Symbol_Flags{.Interface, .Class}
SYMBOL_EXCLUDES_REGULAR_ENUM        :: (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK) - Check_Symbol_Flags{.Regular_Enum, .Value_Module}
SYMBOL_EXCLUDES_CONST_ENUM          :: (SYMBOL_VALUE_MASK | SYMBOL_TYPE_MASK) - Check_Symbol_Flags{.Const_Enum}
SYMBOL_EXCLUDES_VALUE_MODULE        :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Function, .Class, .Regular_Enum, .Value_Module}
SYMBOL_EXCLUDES_NAMESPACE_MODULE    :: Check_Symbol_Flags{}
SYMBOL_EXCLUDES_METHOD              :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Method}
SYMBOL_EXCLUDES_GET_ACCESSOR        :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Set_Accessor, .Property}
SYMBOL_EXCLUDES_SET_ACCESSOR        :: SYMBOL_VALUE_MASK - Check_Symbol_Flags{.Get_Accessor, .Property}
SYMBOL_EXCLUDES_TYPE_PARAMETER      :: SYMBOL_TYPE_MASK - Check_Symbol_Flags{.Type_Parameter}
SYMBOL_EXCLUDES_TYPE_ALIAS          :: SYMBOL_TYPE_MASK
SYMBOL_EXCLUDES_ALIAS               :: Check_Symbol_Flags{.Alias}

SYMBOL_MERGABLE_INTERFACE :: Check_Symbol_Flags{.Interface, .Class}

// Return the combined exclusion mask for all declaration flags set in f.
@(require_results)
check_symbol_flags_excludes :: proc "contextless" (f: Check_Symbol_Flags) -> Check_Symbol_Flags {
	ex: Check_Symbol_Flags
	if .Function_Scoped_Variable in f {
		ex |= SYMBOL_EXCLUDES_FUNCTION_SCOPED_VAR
	}
	if .Block_Scoped_Variable in f {
		ex |= SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR
	}
	if .Property in f {
		ex |= SYMBOL_EXCLUDES_PROPERTY
	}
	if .Enum_Member in f {
		ex |= SYMBOL_EXCLUDES_ENUM_MEMBER
	}
	if .Function in f {
		ex |= SYMBOL_EXCLUDES_FUNCTION
	}
	if .Class in f {
		ex |= SYMBOL_EXCLUDES_CLASS
	}
	if .Interface in f {
		ex |= SYMBOL_EXCLUDES_INTERFACE
	}
	if .Regular_Enum in f {
		ex |= SYMBOL_EXCLUDES_REGULAR_ENUM
	}
	if .Const_Enum in f {
		ex |= SYMBOL_EXCLUDES_CONST_ENUM
	}
	if .Value_Module in f {
		ex |= SYMBOL_EXCLUDES_VALUE_MODULE
	}
	if .Method in f {
		ex |= SYMBOL_EXCLUDES_METHOD
	}
	if .Get_Accessor in f {
		ex |= SYMBOL_EXCLUDES_GET_ACCESSOR
	}
	if .Set_Accessor in f {
		ex |= SYMBOL_EXCLUDES_SET_ACCESSOR
	}
	if .Type_Parameter in f {
		ex |= SYMBOL_EXCLUDES_TYPE_PARAMETER
	}
	if .Type_Alias in f {
		ex |= SYMBOL_EXCLUDES_TYPE_ALIAS
	}
	if .Alias in f {
		ex |= SYMBOL_EXCLUDES_ALIAS
	}
	return ex
}

// Return true iff incoming declaration flags may legally merge with existing symbol flags.
@(require_results)
check_symbol_flags_can_merge :: proc "contextless" (existing, incoming: Check_Symbol_Flags) -> bool {
	return (existing & check_symbol_flags_excludes(incoming)) == {} &&
		(incoming & check_symbol_flags_excludes(existing)) == {}
}

// Alias target resolution kind for .Alias symbols.
Alias_Kind :: enum u8 {
	None                 = 0,
	Named_Import         = 1, // import { a as b } from "spec"
	Default_Import       = 2, // import a from "spec"
	Namespace_Import     = 3, // import * as ns from "spec"
	Require_Import       = 4, // import x = require("spec")
	Entity_Import_Equals = 5, // import x = A.B
	Local_Export         = 6, // export { a as b }
	Re_Export            = 7, // export { a as b } from "spec"
	Namespace_Export     = 8, // export * as ns from "spec"
	Default_Export_Ident = 9, // export default ident
	Export_Assignment    = 10, // export = ident
}

// Compact 16-byte compressed lexical scope node used by `resolve_name` to jump
// directly across non-empty lexical containers without walking intermediate AST parents.
@(private = "package")
Lexical_Scope :: struct {
	parent:      u32,             // 0 = none (jump directly to globals)
	locals:      Symbol_Table_Id, // SYMBOL_TABLE_ID_NONE if none/empty
	exports_sym: Symbol_Id,       // Program / Ts_Module_Declaration symbol (SYMBOL_ID_NONE otherwise)
	node_id:     syntax.Node_Id,  // AST node owning this scope (populated during bind_file)
}
#assert(size_of(Lexical_Scope) == 16 && align_of(Lexical_Scope) == 4)

// Intrusive linked-list node for secondary declarations on a merged Check_Symbol.
// Stored in Program_Binder.extra_decls (1-based; index 0 is reserved as empty/end sentinel).
Extra_Decl_Node :: struct {
	ref:  Node_Ref,
	next: u32,
}
#assert(size_of(Extra_Decl_Node) == 12 && align_of(Extra_Decl_Node) == 4)

// Sparse alias metadata stored in Program_Binder.alias_infos (1-based; 0 = not an alias).
Alias_Info :: struct {
	specifier:    string,
	file:         File_Id,
	export_name:  str.Atom,
	kind:         Alias_Kind,
	is_type_only: bool,
	_pad:         [2]u8,
}
#assert(size_of(Alias_Info) == 32 && align_of(Alias_Info) == 8)

// Compact 56-byte binder symbol record fitting cleanly inside a single 64-byte cache line.
// Hot lookup fields (flags, merged_into, exports, members, alias_idx) plus inline first_decl
// avoid per-symbol dynamic array headers and keep `resolve_name` single-cache-line.
Check_Symbol :: struct {
	id:                Symbol_Id,
	name:              str.Atom,
	flags:             Check_Symbol_Flags,
	merged_into:       Symbol_Id,
	exports:           Symbol_Table_Id,
	members:           Symbol_Table_Id,
	parent:            Symbol_Id,
	alias_idx:         u32,      // 0 = not an alias; else 1-based index into pb.alias_infos
	value_declaration: Node_Ref,
	first_decl:        Node_Ref, // NODE_REF_NONE if symbol has no declarations
	extra_decl_head:   u32,      // 0 = none; else 1-based index into pb.extra_decls
	extra_decl_tail:   u32,
}
#assert(size_of(Check_Symbol) == 56 && align_of(Check_Symbol) == 4)
#assert(size_of(Check_Symbol) <= 64 && align_of(Check_Symbol) <= 8)
#assert(offset_of(Check_Symbol, flags) < 64)
#assert(offset_of(Check_Symbol, merged_into) < 64)
#assert(offset_of(Check_Symbol, exports) < 64)
#assert(offset_of(Check_Symbol, alias_idx) < 64)
