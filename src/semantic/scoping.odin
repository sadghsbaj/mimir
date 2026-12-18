#+vet explicit-allocators
package semantic

import "core:mem"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Compact 12-byte SoA record representing a lexical scope in the scope tree.
Scope_Entry :: struct {
	parent_id: syntax.Scope_Id,
	node_id:   syntax.Node_Id,
	flags:     syntax.Scope_Flags,
	_pad:      u16,
}

#assert(size_of(Scope_Entry) == 12 && align_of(Scope_Entry) == 4)

// SoA record for a declared semantic symbol. `#soa_split` decomposes `span` into
// parallel `start`/`end` u32 columns for cache-dense scans.
Symbol_Entry :: struct {
	#soa_split span:     sp.Span,
	name:                str.Atom,
	scope_id:            syntax.Scope_Id,
	declaration_node_id: syntax.Node_Id,
	flags:               syntax.Symbol_Flags,
	redecl_head:         syntax.Redeclaration_Id,
	ref_start:           u32,
	ref_len:             u32,
}

// Flat arena-backed linked-chain node recording merged/overloaded declarations of a symbol.
Redeclaration_Entry :: struct {
	span:                sp.Span,
	declaration_node_id: syntax.Node_Id,
	flags:               syntax.Symbol_Flags,
	next:                syntax.Redeclaration_Id,
}

#assert(size_of(Redeclaration_Entry) == 24 && align_of(Redeclaration_Entry) == 8)

// Compact 16-byte SoA record representing a single identifier reference.
Reference_Entry :: struct {
	node_id:   syntax.Node_Id,
	symbol_id: syntax.Symbol_Id,
	scope_id:  syntax.Scope_Id,
	flags:     syntax.Reference_Flags,
	_pad:      [3]u8,
}

#assert(size_of(Reference_Entry) == 16 && align_of(Reference_Entry) == 4)

// Dense 8-byte composite key indexing scope bindings without per-scope sub-maps.
Scope_Atom_Key :: struct {
	scope_id: syntax.Scope_Id,
	name:     str.Atom,
}

#assert(size_of(Scope_Atom_Key) == 8 && align_of(Scope_Atom_Key) == 4)

// Compact 8-byte entry for unresolved identifier stacks during reference resolution.
Unresolved_Ref_Entry :: struct {
	name:   str.Atom,
	ref_id: syntax.Reference_Id,
}

#assert(size_of(Unresolved_Ref_Entry) == 8 && align_of(Unresolved_Ref_Entry) == 4)

// Data-oriented scope tree, symbol table, redeclaration chains, and CSR reference table.
Scoping :: struct {
	interner:                str.Interner,
	scopes:                  #soa[dynamic]Scope_Entry,
	symbols:                 #soa[dynamic]Symbol_Entry,
	redeclarations:          [dynamic]Redeclaration_Entry,
	references:              #soa[dynamic]Reference_Entry,
	bindings:                map[Scope_Atom_Key]syntax.Symbol_Id,
	resolved_refs:           []syntax.Reference_Id,
	root_unresolved_refs:    map[str.Atom][dynamic]syntax.Reference_Id,
	no_side_effects_symbols: map[syntax.Symbol_Id]struct{},
	catch_var_bindings:      map[syntax.Symbol_Id]syntax.Symbol_Id,
	allocator:               mem.Allocator,
}

// =============================================================================
// Lifecycle & Interning
// =============================================================================

@(require_results)
scoping_init :: proc(
	s: ^Scoping,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	s^ = {}
	s.allocator = allocator

	if err := str.interner_init(&s.interner, {}, allocator); err != nil {
		s^ = {}
		return err
	}

	scopes, scopes_err := make(#soa[dynamic]Scope_Entry, 0, 0, allocator)
	if scopes_err != nil {
		scoping_destroy(s)
		return scopes_err
	}
	s.scopes = scopes

	symbols, symbols_err := make(#soa[dynamic]Symbol_Entry, 0, 0, allocator)
	if symbols_err != nil {
		scoping_destroy(s)
		return symbols_err
	}
	s.symbols = symbols

	redeclarations, redecl_err := make([dynamic]Redeclaration_Entry, 0, 0, allocator)
	if redecl_err != nil {
		scoping_destroy(s)
		return redecl_err
	}
	s.redeclarations = redeclarations

	references, refs_err := make(#soa[dynamic]Reference_Entry, 0, 0, allocator)
	if refs_err != nil {
		scoping_destroy(s)
		return refs_err
	}
	s.references = references

	bindings, bindings_err := make(map[Scope_Atom_Key]syntax.Symbol_Id, 0, allocator)
	if bindings_err != nil {
		scoping_destroy(s)
		return bindings_err
	}
	s.bindings = bindings

	unresolved, unresolved_err := make(map[str.Atom][dynamic]syntax.Reference_Id, 0, allocator)
	if unresolved_err != nil {
		scoping_destroy(s)
		return unresolved_err
	}
	s.root_unresolved_refs = unresolved

	no_se, no_se_err := make(map[syntax.Symbol_Id]struct{}, 0, allocator)
	if no_se_err != nil {
		scoping_destroy(s)
		return no_se_err
	}
	s.no_side_effects_symbols = no_se

	catch_vars, catch_err := make(map[syntax.Symbol_Id]syntax.Symbol_Id, 0, allocator)
	if catch_err != nil {
		scoping_destroy(s)
		return catch_err
	}
	s.catch_var_bindings = catch_vars

	return nil
}

scoping_destroy :: proc(s: ^Scoping) {
	if s == nil {
		return
	}
	str.interner_destroy(&s.interner)
	delete_soa(s.scopes)
	delete_soa(s.symbols)
	delete(s.redeclarations)
	delete_soa(s.references)
	delete(s.bindings)
	if len(s.resolved_refs) > 0 && s.allocator.procedure != nil {
		delete(s.resolved_refs, s.allocator)
	}
	for _, &refs in s.root_unresolved_refs {
		delete(refs)
	}
	delete(s.root_unresolved_refs)
	delete(s.no_side_effects_symbols)
	delete(s.catch_var_bindings)
	s^ = {}
}

// Intern a source-backed identifier slice without copying its bytes.
@(require_results)
scoping_intern :: #force_inline proc(s: ^Scoping, name: string) -> (str.Atom, mem.Allocator_Error) {
	return str.interner_intern_slice(&s.interner, name)
}

// Resolve an interned atom back to its UTF-8 string slice.
@(require_results)
scoping_atom_str :: #force_inline proc "contextless" (s: ^Scoping, atom: str.Atom) -> string {
	return str.interner_str(&s.interner, atom)
}

// =============================================================================
// Mutators (Scopes, Symbols, Redeclarations, References, CSR Finalization)
// =============================================================================

// Create a new lexical scope, automatically inheriting `.Strict_Mode` from `parent_id`.
@(require_results)
scoping_add_scope :: proc(
	s: ^Scoping,
	parent_id: syntax.Scope_Id,
	node_id: syntax.Node_Id,
	flags: syntax.Scope_Flags,
) -> syntax.Scope_Id {
	eff_flags := flags
	if !syntax.scope_id_is_none(parent_id) && int(parent_id) < len(s.scopes) {
		if .Strict_Mode in s.scopes.flags[parent_id] {
			eff_flags |= {.Strict_Mode}
		}
	}

	id := syntax.Scope_Id(len(s.scopes))
	append_soa(
		&s.scopes,
		Scope_Entry{
			parent_id = parent_id,
			node_id   = node_id,
			flags     = eff_flags,
		},
	)
	return id
}

// Create a symbol in `scope_id` and bind `bindings[{scope_id, name}] = sym_id`.
@(require_results)
scoping_add_binding :: proc(
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	sym_id := syntax.Symbol_Id(len(s.symbols))
	append_soa(
		&s.symbols,
		Symbol_Entry{
			span                = span,
			name                = name,
			scope_id            = scope_id,
			declaration_node_id = decl_node_id,
			flags               = flags,
			redecl_head         = syntax.REDECLARATION_ID_NONE,
			ref_start           = 0,
			ref_len             = 0,
		},
	)
	s.bindings[Scope_Atom_Key{scope_id = scope_id, name = name}] = sym_id
	return sym_id
}

// Create a symbol in `scope_id`, inserting into `bindings` only if no binding for
// `{scope_id, name}` already exists (preserving the existing primary binding).
@(require_results)
scoping_add_shadow_symbol :: proc(
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	sym_id := syntax.Symbol_Id(len(s.symbols))
	append_soa(
		&s.symbols,
		Symbol_Entry{
			span                = span,
			name                = name,
			scope_id            = scope_id,
			declaration_node_id = decl_node_id,
			flags               = flags,
			redecl_head         = syntax.REDECLARATION_ID_NONE,
			ref_start           = 0,
			ref_len             = 0,
		},
	)
	key := Scope_Atom_Key{scope_id = scope_id, name = name}
	if _, exists := s.bindings[key]; !exists {
		s.bindings[key] = sym_id
	}
	return sym_id
}

// Record a merged or duplicate declaration on `sym_id`, preserving the original
// declaration at the head of the flat `redeclarations` chain and unioning `flags`.
scoping_add_redeclaration :: proc(
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return
	}

	head := s.symbols.redecl_head[sym_id]
	if syntax.redeclaration_id_is_none(head) {
		orig_id := syntax.Redeclaration_Id(len(s.redeclarations))
		new_id := syntax.Redeclaration_Id(len(s.redeclarations) + 1)
		orig_span := sp.Span{
			start = s.symbols.span.start[sym_id],
			end   = s.symbols.span.end[sym_id],
		}
		append(
			&s.redeclarations,
			Redeclaration_Entry{
				span                = orig_span,
				declaration_node_id = s.symbols.declaration_node_id[sym_id],
				flags               = s.symbols.flags[sym_id],
				next                = new_id,
			},
		)
		append(
			&s.redeclarations,
			Redeclaration_Entry{
				span                = span,
				declaration_node_id = decl_node_id,
				flags               = flags,
				next                = syntax.REDECLARATION_ID_NONE,
			},
		)
		s.symbols.redecl_head[sym_id] = orig_id
	} else {
		tail := head
		for !syntax.redeclaration_id_is_none(s.redeclarations[tail].next) {
			tail = s.redeclarations[tail].next
		}
		new_id := syntax.Redeclaration_Id(len(s.redeclarations))
		append(
			&s.redeclarations,
			Redeclaration_Entry{
				span                = span,
				declaration_node_id = decl_node_id,
				flags               = flags,
				next                = syntax.REDECLARATION_ID_NONE,
			},
		)
		s.redeclarations[tail].next = new_id
	}

	s.symbols.flags[sym_id] |= flags
}

// Create an unresolved identifier reference record in `scope_id`.
@(require_results)
scoping_add_reference :: proc(
	s: ^Scoping,
	node_id: syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	flags: syntax.Reference_Flags,
) -> syntax.Reference_Id {
	ref_id := syntax.Reference_Id(len(s.references))
	append_soa(
		&s.references,
		Reference_Entry{
			node_id   = node_id,
			symbol_id = syntax.SYMBOL_ID_NONE,
			scope_id  = scope_id,
			flags     = flags,
		},
	)
	return ref_id
}

// Bind an existing reference `ref_id` to its resolved target symbol `sym_id`.
scoping_resolve_reference :: #force_inline proc "contextless" (
	s: ^Scoping,
	ref_id: syntax.Reference_Id,
	sym_id: syntax.Symbol_Id,
) {
	if !syntax.reference_id_is_none(ref_id) && int(ref_id) < len(s.references) {
		s.references.symbol_id[ref_id] = sym_id
	}
}

// Build the compact CSR `resolved_refs` table and populate `ref_start`/`ref_len`
// for every symbol in O(S + R) time with a single exact allocation.
scoping_finalize_resolved_refs :: proc(s: ^Scoping) {
	if len(s.resolved_refs) > 0 && s.allocator.procedure != nil {
		delete(s.resolved_refs, s.allocator)
	}
	s.resolved_refs = nil

	sym_count := len(s.symbols)
	ref_count := len(s.references)
	if sym_count == 0 {
		return
	}

	for i in 0 ..< sym_count {
		s.symbols.ref_start[i] = 0
		s.symbols.ref_len[i] = 0
	}

	total_resolved: u32 = 0
	for i in 0 ..< ref_count {
		sym_id := s.references.symbol_id[i]
		if !syntax.symbol_id_is_none(sym_id) && int(sym_id) < sym_count {
			s.symbols.ref_len[sym_id] += 1
			total_resolved += 1
		}
	}

	offset: u32 = 0
	for i in 0 ..< sym_count {
		count := s.symbols.ref_len[i]
		s.symbols.ref_start[i] = offset
		s.symbols.ref_len[i] = 0
		offset += count
	}

	if total_resolved == 0 {
		return
	}

	buf, err := non_zero_make([]syntax.Reference_Id, int(total_resolved), s.allocator)
	if err != nil {
		return
	}

	for i in 0 ..< ref_count {
		sym_id := s.references.symbol_id[i]
		if !syntax.symbol_id_is_none(sym_id) && int(sym_id) < sym_count {
			pos := s.symbols.ref_start[sym_id] + s.symbols.ref_len[sym_id]
			buf[pos] = syntax.Reference_Id(i)
			s.symbols.ref_len[sym_id] += 1
		}
	}

	s.resolved_refs = buf
}

// Record an unresolved root-level identifier reference under `name`.
scoping_add_root_unresolved :: proc(s: ^Scoping, name: str.Atom, ref_id: syntax.Reference_Id) {
	_, val_ptr, just_inserted, err := map_entry(&s.root_unresolved_refs, name)
	if err != nil {
		return
	}
	if just_inserted {
		val_ptr^ = make([dynamic]syntax.Reference_Id, 0, 1, s.allocator)
	}
	append(val_ptr, ref_id)
}

// =============================================================================
// Query Helpers
// =============================================================================

@(require_results)
scoping_scope_count :: #force_inline proc "contextless" (s: ^Scoping) -> u32 {
	return u32(len(s.scopes))
}

@(require_results)
scoping_symbol_count :: #force_inline proc "contextless" (s: ^Scoping) -> u32 {
	return u32(len(s.symbols))
}

@(require_results)
scoping_reference_count :: #force_inline proc "contextless" (s: ^Scoping) -> u32 {
	return u32(len(s.references))
}

@(require_results)
scoping_scope_parent :: #force_inline proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
) -> syntax.Scope_Id {
	if syntax.scope_id_is_none(scope_id) || int(scope_id) >= len(s.scopes) {
		return syntax.SCOPE_ID_NONE
	}
	return s.scopes.parent_id[scope_id]
}

@(require_results)
scoping_scope_flags :: #force_inline proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
) -> syntax.Scope_Flags {
	if syntax.scope_id_is_none(scope_id) || int(scope_id) >= len(s.scopes) {
		return {}
	}
	return s.scopes.flags[scope_id]
}

@(require_results)
scoping_scope_node_id :: #force_inline proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
) -> syntax.Node_Id {
	if syntax.scope_id_is_none(scope_id) || int(scope_id) >= len(s.scopes) {
		return syntax.NODE_ID_NONE
	}
	return s.scopes.node_id[scope_id]
}

@(require_results)
scoping_scope_is_strict :: #force_inline proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
) -> bool {
	return .Strict_Mode in scoping_scope_flags(s, scope_id)
}

@(require_results)
scoping_find_binding :: #force_inline proc(
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	if syntax.scope_id_is_none(scope_id) || name == str.ATOM_NONE {
		return syntax.SYMBOL_ID_NONE, false
	}
	sym_id, ok := s.bindings[Scope_Atom_Key{scope_id = scope_id, name = name}]
	if !ok {
		return syntax.SYMBOL_ID_NONE, false
	}
	return sym_id, true
}

// Zero-allocation string-keyed binding lookup using read-only interner probe.
@(require_results)
find_binding_str :: #force_inline proc(
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: string,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	atom, ok := str.interner_lookup(&s.interner, name)
	if !ok {
		return syntax.SYMBOL_ID_NONE, false
	}
	return scoping_find_binding(s, scope_id, atom)
}

@(require_results)
scoping_symbol_name :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> string {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return ""
	}
	return str.interner_str(&s.interner, s.symbols.name[sym_id])
}

@(require_results)
scoping_symbol_span :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> sp.Span {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return sp.SPAN_NONE
	}
	return sp.Span{
		start = s.symbols.span.start[sym_id],
		end   = s.symbols.span.end[sym_id],
	}
}

@(require_results)
scoping_symbol_flags :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> syntax.Symbol_Flags {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return {}
	}
	return s.symbols.flags[sym_id]
}

@(require_results)
scoping_symbol_scope :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> syntax.Scope_Id {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return syntax.SCOPE_ID_NONE
	}
	return s.symbols.scope_id[sym_id]
}

@(require_results)
scoping_symbol_declaration :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> syntax.Node_Id {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return syntax.NODE_ID_NONE
	}
	return s.symbols.declaration_node_id[sym_id]
}

@(require_results)
scoping_symbol_resolved_references :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> []syntax.Reference_Id {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return nil
	}
	count := s.symbols.ref_len[sym_id]
	if count == 0 {
		return nil
	}
	start := s.symbols.ref_start[sym_id]
	end := start + count
	if int(end) > len(s.resolved_refs) {
		return nil
	}
	return s.resolved_refs[start:end]
}

@(require_results)
scoping_symbol_has_redeclarations :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> bool {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return false
	}
	return !syntax.redeclaration_id_is_none(s.symbols.redecl_head[sym_id])
}

@(require_results)
scoping_symbol_redecl_head :: #force_inline proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> syntax.Redeclaration_Id {
	if syntax.symbol_id_is_none(sym_id) || int(sym_id) >= len(s.symbols) {
		return syntax.REDECLARATION_ID_NONE
	}
	return s.symbols.redecl_head[sym_id]
}

@(require_results)
scoping_redeclaration :: #force_inline proc "contextless" (
	s: ^Scoping,
	id: syntax.Redeclaration_Id,
) -> (
	Redeclaration_Entry,
	bool,
) {
	if syntax.redeclaration_id_is_none(id) || int(id) >= len(s.redeclarations) {
		return {}, false
	}
	return s.redeclarations[id], true
}

@(require_results)
scoping_reference_symbol :: #force_inline proc "contextless" (
	s: ^Scoping,
	ref_id: syntax.Reference_Id,
) -> syntax.Symbol_Id {
	if syntax.reference_id_is_none(ref_id) || int(ref_id) >= len(s.references) {
		return syntax.SYMBOL_ID_NONE
	}
	return s.references.symbol_id[ref_id]
}

@(require_results)
scoping_reference_node_id :: #force_inline proc "contextless" (
	s: ^Scoping,
	ref_id: syntax.Reference_Id,
) -> syntax.Node_Id {
	if syntax.reference_id_is_none(ref_id) || int(ref_id) >= len(s.references) {
		return syntax.NODE_ID_NONE
	}
	return s.references.node_id[ref_id]
}

@(require_results)
scoping_reference_scope :: #force_inline proc "contextless" (
	s: ^Scoping,
	ref_id: syntax.Reference_Id,
) -> syntax.Scope_Id {
	if syntax.reference_id_is_none(ref_id) || int(ref_id) >= len(s.references) {
		return syntax.SCOPE_ID_NONE
	}
	return s.references.scope_id[ref_id]
}

@(require_results)
scoping_reference_flags :: #force_inline proc "contextless" (
	s: ^Scoping,
	ref_id: syntax.Reference_Id,
) -> syntax.Reference_Flags {
	if syntax.reference_id_is_none(ref_id) || int(ref_id) >= len(s.references) {
		return {}
	}
	return s.references.flags[ref_id]
}

// Zero-allocation lookup of root-level unresolved references by identifier string.
@(require_results)
scoping_root_unresolved_str :: proc(s: ^Scoping, name: string) -> []syntax.Reference_Id {
	atom, ok := str.interner_lookup(&s.interner, name)
	if !ok {
		return nil
	}
	refs, found := s.root_unresolved_refs[atom]
	if !found {
		return nil
	}
	return refs[:]
}

// =============================================================================
// Oxc-Accurate JS / TypeScript Declaration-Merging Matrix
// =============================================================================

// TypeScript-mode exclusion masks matching Oxc (`oxc_syntax::symbol::SymbolFlags`).
// Differs from strict JS masks by allowing:
// - `import type { X }` + `const X = 1` / `import { X }` + `interface X {}` (imports only exclude other imports)
// - `declare function F()` + `class F {}` (function and class may merge in TS)
// - `interface` + `interface`/`class`, `namespace` + `function`/`class`/`enum`/`namespace`
TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE :: syntax.SYMBOL_FLAGS_VALUE - {.Function_Scoped_Variable, .Function}
TS_EXCLUDES_BLOCK_SCOPED_VARIABLE    :: syntax.SYMBOL_FLAGS_VALUE
TS_EXCLUDES_FUNCTION                 :: syntax.SYMBOL_FLAGS_VALUE - {.Function, .Value_Module, .Class}
TS_EXCLUDES_CLASS                    :: (syntax.SYMBOL_FLAGS_VALUE | syntax.SYMBOL_FLAGS_TYPE) - {.Value_Module, .Function, .Interface}
TS_EXCLUDES_IMPORT_BINDING           :: syntax.Symbol_Flags{.Import, .Type_Import}
TS_EXCLUDES_TYPE_ALIAS               :: syntax.SYMBOL_FLAGS_TYPE
TS_EXCLUDES_INTERFACE                :: syntax.SYMBOL_FLAGS_TYPE - {.Interface, .Class}
TS_EXCLUDES_TYPE_PARAMETER           :: syntax.SYMBOL_FLAGS_TYPE - {.Type_Parameter}
TS_EXCLUDES_CONST_ENUM               :: (syntax.SYMBOL_FLAGS_TYPE | syntax.SYMBOL_FLAGS_VALUE) - {.Const_Enum}
TS_EXCLUDES_VALUE_MODULE             :: syntax.SYMBOL_FLAGS_VALUE - {.Function, .Class, .Regular_Enum, .Value_Module}
TS_EXCLUDES_NAMESPACE_MODULE         :: syntax.Symbol_Flags{}
TS_EXCLUDES_REGULAR_ENUM             :: (syntax.SYMBOL_FLAGS_VALUE | syntax.SYMBOL_FLAGS_TYPE) - {.Regular_Enum, .Value_Module}
TS_EXCLUDES_ENUM_MEMBER              :: syntax.Symbol_Flags{.Enum_Member}

// Return the combined exclusion mask for `f` under either TypeScript (`is_ts = true`)
// or strict JavaScript (`is_ts = false`) rules.
@(require_results)
symbol_flags_excludes_in_mode :: proc "contextless" (
	f: syntax.Symbol_Flags,
	is_ts: bool,
) -> syntax.Symbol_Flags {
	if !is_ts {
		return syntax.symbol_flags_excludes(f)
	}

	excludes: syntax.Symbol_Flags
	if .Function_Scoped_Variable in f {
		excludes |= TS_EXCLUDES_FUNCTION_SCOPED_VARIABLE
	}
	if .Block_Scoped_Variable in f {
		excludes |= TS_EXCLUDES_BLOCK_SCOPED_VARIABLE
	}
	if .Class in f {
		excludes |= TS_EXCLUDES_CLASS
	}
	if .Function in f {
		excludes |= TS_EXCLUDES_FUNCTION
	}
	if .Import in f || .Type_Import in f {
		excludes |= TS_EXCLUDES_IMPORT_BINDING
	}
	if .Type_Alias in f {
		excludes |= TS_EXCLUDES_TYPE_ALIAS
	}
	if .Interface in f {
		excludes |= TS_EXCLUDES_INTERFACE
	}
	if .Regular_Enum in f {
		excludes |= TS_EXCLUDES_REGULAR_ENUM
	}
	if .Const_Enum in f {
		excludes |= TS_EXCLUDES_CONST_ENUM
	}
	if .Enum_Member in f {
		excludes |= TS_EXCLUDES_ENUM_MEMBER
	}
	if .Type_Parameter in f {
		excludes |= TS_EXCLUDES_TYPE_PARAMETER
	}
	if .Value_Module in f {
		excludes |= TS_EXCLUDES_VALUE_MODULE
	}
	if .Namespace_Module in f {
		excludes |= TS_EXCLUDES_NAMESPACE_MODULE
	}
	return excludes
}

// Return true iff `incoming` may legally merge with `existing` in the same scope
// under JS (`is_ts = false`) or Oxc-accurate TS (`is_ts = true`) rules.
@(require_results)
symbol_flags_can_merge_in_mode :: proc "contextless" (
	existing, incoming: syntax.Symbol_Flags,
	is_ts: bool,
) -> bool {
	if !is_ts {
		return syntax.symbol_flags_can_merge(existing, incoming)
	}
	return (existing & symbol_flags_excludes_in_mode(incoming, true)) == {} &&
		(incoming & symbol_flags_excludes_in_mode(existing, true)) == {}
}
