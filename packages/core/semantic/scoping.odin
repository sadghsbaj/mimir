#+vet explicit-allocators
package semantic

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Compact 12-byte SoA record representing a lexical scope in the scope tree.
Scope_Entry :: struct {
	parent_id:     syntax.Scope_Id,
	node_id:       syntax.Node_Id,
	flags:         syntax.Scope_Flags,
	binding_count: u16,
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

// Sentinel key for empty slots in Scope_Binding_Map (neither SCOPE_ID_NONE nor ATOM_NONE is ever inserted).
SCOPE_BINDING_EMPTY_KEY :: max(u64)
#assert(SCOPE_BINDING_EMPTY_KEY == 0xFFFF_FFFF_FFFF_FFFF)

@(private = "file")
SCOPE_BINDING_FIB_MUL :: u64(11400714819323198485)

@(private = "file")
SCOPE_BINDING_MIN_BITS :: u32(4) // 16 slots

@(private = "file")
SCOPE_BINDING_MAX_BITS :: u32(28)

// Flat, zero-Type_Info open-addressed hash table mapping packed `(scope_id << 32 | atom)` -> `Symbol_Id`.
// Uses Fibonacci multiplicative hashing, power-of-2 capacity, linear probing, and Knuth backward-shift deletion.
Scope_Binding_Map :: struct {
	keys:      []u64,
	vals:      []syntax.Symbol_Id,
	count:     u32,
	max_load:  u32,
	mask:      u32,
	shift:     u32,
	allocator: mem.Allocator,
}

@(private, require_results)
_pack_scope_atom :: #force_inline proc "contextless" (
	scope_id: syntax.Scope_Id,
	name: str.Atom,
) -> u64 {
	return (u64(scope_id) << 32) | u64(name)
}

@(private = "file", require_results)
_scope_binding_hash :: #force_inline proc "contextless" (key: u64, shift: u32) -> u32 {
	return u32((key * SCOPE_BINDING_FIB_MUL) >> shift)
}

@(private, require_results)
scope_binding_map_init :: proc(
	m: ^Scope_Binding_Map,
	expected_entries: int,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	m^ = Scope_Binding_Map{
		allocator = allocator,
	}
	if expected_entries <= 0 {
		return nil
	}
	bits := SCOPE_BINDING_MIN_BITS
	cap_val := u64(1) << bits
	needed := u64(expected_entries) * 10
	for cap_val * 7 < needed {
		if bits >= SCOPE_BINDING_MAX_BITS {
			return .Out_Of_Memory
		}
		bits += 1
		cap_val <<= 1
	}
	return _scope_binding_map_alloc_table(m, bits)
}

@(private)
scope_binding_map_destroy :: proc(m: ^Scope_Binding_Map) {
	if m == nil {
		return
	}
	if m.allocator.procedure != nil {
		if len(m.keys) > 0 {
			delete(m.keys, m.allocator)
		}
		if len(m.vals) > 0 {
			delete(m.vals, m.allocator)
		}
	}
	m^ = {}
}

@(private = "file", require_results)
_scope_binding_map_alloc_table :: proc(
	m: ^Scope_Binding_Map,
	bits: u32,
) -> mem.Allocator_Error {
	cap_val := int(u32(1) << bits)
	keys, k_err := non_zero_make([]u64, cap_val, m.allocator)
	if k_err != nil {
		return k_err
	}
	vals, v_err := non_zero_make([]syntax.Symbol_Id, cap_val, m.allocator)
	if v_err != nil {
		delete(keys, m.allocator)
		return v_err
	}
	mem.set(raw_data(keys), 0xFF, cap_val * size_of(u64))
	m.keys = keys
	m.vals = vals
	m.max_load = u32((u64(cap_val) * 7) / 10)
	m.mask = u32(cap_val - 1)
	m.shift = 64 - bits
	return nil
}

@(private = "file", cold, require_results)
_scope_binding_map_grow :: #force_no_inline proc "contextless" (m: ^Scope_Binding_Map) -> mem.Allocator_Error {
	context = runtime.default_context()
	if len(m.keys) == 0 {
		return _scope_binding_map_alloc_table(m, SCOPE_BINDING_MIN_BITS)
	}
	old_bits := 64 - m.shift
	if old_bits >= SCOPE_BINDING_MAX_BITS {
		return .Out_Of_Memory
	}
	new_bits := old_bits + 1
	new_cap := int(u32(1) << new_bits)

	new_keys, k_err := non_zero_make([]u64, new_cap, m.allocator)
	if k_err != nil {
		return k_err
	}
	new_vals, v_err := non_zero_make([]syntax.Symbol_Id, new_cap, m.allocator)
	if v_err != nil {
		delete(new_keys, m.allocator)
		return v_err
	}
	mem.set(raw_data(new_keys), 0xFF, new_cap * size_of(u64))

	new_mask := u32(new_cap - 1)
	new_shift := 64 - new_bits
	nk_ptr := raw_data(new_keys)
	nv_ptr := raw_data(new_vals)
	ok_ptr := raw_data(m.keys)
	ov_ptr := raw_data(m.vals)
	old_len := len(m.keys)
	for i in 0 ..< old_len {
		k := ok_ptr[i]
		if k == SCOPE_BINDING_EMPTY_KEY {
			continue
		}
		slot := _scope_binding_hash(k, new_shift)
		for nk_ptr[slot] != SCOPE_BINDING_EMPTY_KEY {
			slot = (slot + 1) & new_mask
		}
		nk_ptr[slot] = k
		nv_ptr[slot] = ov_ptr[i]
	}

	delete(m.keys, m.allocator)
	delete(m.vals, m.allocator)
	m.keys = new_keys
	m.vals = new_vals
	m.max_load = u32((u64(new_cap) * 7) / 10)
	m.mask = new_mask
	m.shift = new_shift
	return nil
}

@(private, require_results)
scope_binding_map_get :: #force_inline proc "contextless" (
	m: ^Scope_Binding_Map,
	key: u64,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	if intrinsics.unlikely(len(m.keys) == 0) {
		return syntax.SYMBOL_ID_NONE, false
	}
	mask := m.mask
	keys := raw_data(m.keys)
	slot := _scope_binding_hash(key, m.shift)
	for {
		k := keys[slot]
		if k == key {
			return raw_data(m.vals)[slot], true
		}
		if k == SCOPE_BINDING_EMPTY_KEY {
			return syntax.SYMBOL_ID_NONE, false
		}
		slot = (slot + 1) & mask
	}
}

@(private)
scope_binding_map_put :: #force_inline proc "contextless" (
	m: ^Scope_Binding_Map,
	key: u64,
	val: syntax.Symbol_Id,
) -> (
	inserted: bool,
	err: mem.Allocator_Error,
) {
	if intrinsics.unlikely(m.count >= m.max_load) {
		if grow_err := _scope_binding_map_grow(m); grow_err != nil {
			return false, grow_err
		}
	}
	mask := m.mask
	keys := raw_data(m.keys)
	vals := raw_data(m.vals)
	slot := _scope_binding_hash(key, m.shift)
	for {
		k := keys[slot]
		if k == SCOPE_BINDING_EMPTY_KEY {
			keys[slot] = key
			vals[slot] = val
			m.count += 1
			return true, nil
		}
		if k == key {
			vals[slot] = val
			return false, nil
		}
		slot = (slot + 1) & mask
	}
}

@(private)
scope_binding_map_put_if_absent :: #force_inline proc "contextless" (
	m: ^Scope_Binding_Map,
	key: u64,
	val: syntax.Symbol_Id,
) -> (
	inserted: bool,
	err: mem.Allocator_Error,
) {
	if intrinsics.unlikely(m.count >= m.max_load) {
		if grow_err := _scope_binding_map_grow(m); grow_err != nil {
			return false, grow_err
		}
	}
	mask := m.mask
	keys := raw_data(m.keys)
	vals := raw_data(m.vals)
	slot := _scope_binding_hash(key, m.shift)
	for {
		k := keys[slot]
		if k == SCOPE_BINDING_EMPTY_KEY {
			keys[slot] = key
			vals[slot] = val
			m.count += 1
			return true, nil
		}
		if k == key {
			return false, nil
		}
		slot = (slot + 1) & mask
	}
}

// Delete key from open-addressed table using Knuth backward-shift deletion (zero tombstones).
@(private)
scope_binding_map_delete :: proc "contextless" (m: ^Scope_Binding_Map, key: u64) -> bool {
	if len(m.keys) == 0 {
		return false
	}
	mask := m.mask
	shift := m.shift
	keys := raw_data(m.keys)
	vals := raw_data(m.vals)
	slot := _scope_binding_hash(key, shift)
	for {
		k := keys[slot]
		if k == SCOPE_BINDING_EMPTY_KEY {
			return false
		}
		if k == key {
			break
		}
		slot = (slot + 1) & mask
	}

	m.count -= 1
	hole := slot
	cur := (hole + 1) & mask
	for {
		k := keys[cur]
		if k == SCOPE_BINDING_EMPTY_KEY {
			keys[hole] = SCOPE_BINDING_EMPTY_KEY
			return true
		}
		home := _scope_binding_hash(k, shift)
		dist_cur := (cur - home) & mask
		dist_hole := (hole - home) & mask
		if dist_hole < dist_cur {
			keys[hole] = k
			vals[hole] = vals[cur]
			hole = cur
		}
		cur = (cur + 1) & mask
	}
}

// O(1) tail/summary metadata for symbols with >= 2 declarations (stored lazily in Scoping.redecl_meta).
@(private)
_Redecl_Meta :: struct {
	tail:               syntax.Redeclaration_Id,
	prev:               syntax.Redeclaration_Id,
	first_async_or_gen: syntax.Redeclaration_Id,
	count:              u32,
}

// Data-oriented scope tree, symbol table, redeclaration chains, and CSR reference table.
Scoping :: struct {
	interner:                str.Interner,
	scopes:                  #soa[dynamic]Scope_Entry,
	symbols:                 #soa[dynamic]Symbol_Entry,
	redeclarations:          [dynamic]Redeclaration_Entry,
	redecl_meta:             map[syntax.Symbol_Id]_Redecl_Meta,
	references:              #soa[dynamic]Reference_Entry,
	bindings:                Scope_Binding_Map,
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
	return scoping_init_with_capacity(s, 0, 0, 0, 0, allocator)
}

@(require_results)
scoping_init_with_capacity :: proc(
	s: ^Scoping,
	scope_cap: int,
	sym_cap: int,
	ref_cap: int,
	interner_buckets: u32,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	s^ = {}
	s.allocator = allocator

	if err := str.interner_init(&s.interner, {initial_cap = interner_buckets}, allocator); err != nil {
		s^ = {}
		return err
	}

	s.scopes.allocator = allocator
	if scope_cap > 0 {
		if scopes_err := non_zero_reserve_soa(&s.scopes, scope_cap); scopes_err != nil {
			scoping_destroy(s)
			return scopes_err
		}
	}

	s.symbols.allocator = allocator
	if sym_cap > 0 {
		if symbols_err := non_zero_reserve_soa(&s.symbols, sym_cap); symbols_err != nil {
			scoping_destroy(s)
			return symbols_err
		}
	}

	s.redeclarations.allocator = allocator
	s.redecl_meta.allocator = allocator

	s.references.allocator = allocator
	if ref_cap > 0 {
		if refs_err := non_zero_reserve_soa(&s.references, ref_cap); refs_err != nil {
			scoping_destroy(s)
			return refs_err
		}
	}

	if bindings_err := scope_binding_map_init(&s.bindings, sym_cap, allocator); bindings_err != nil {
		scoping_destroy(s)
		return bindings_err
	}

	s.root_unresolved_refs.allocator = allocator
	s.no_side_effects_symbols.allocator = allocator
	s.catch_var_bindings.allocator = allocator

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
	delete(s.redecl_meta)
	delete_soa(s.references)
	scope_binding_map_destroy(&s.bindings)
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

@(private = "file", cold)
_scoping_grow_scopes :: #force_no_inline proc "contextless" (s: ^Scoping) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(s.scopes) + 8, 16)
	return non_zero_reserve_soa(&s.scopes, new_cap) == nil
}

@(private = "file", cold)
_scoping_grow_symbols :: #force_no_inline proc "contextless" (s: ^Scoping) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(s.symbols) + 8, 16)
	return non_zero_reserve_soa(&s.symbols, new_cap) == nil
}

@(private = "file", cold)
_scoping_grow_references :: #force_no_inline proc "contextless" (s: ^Scoping) -> bool {
	context = runtime.default_context()
	new_cap := max(2 * cap(s.references) + 8, 32)
	return non_zero_reserve_soa(&s.references, new_cap) == nil
}

// Create a new lexical scope, automatically inheriting `.Strict_Mode` from `parent_id`.
@(require_results)
scoping_add_scope :: proc "contextless" (
	s: ^Scoping,
	parent_id: syntax.Scope_Id,
	node_id: syntax.Node_Id,
	flags: syntax.Scope_Flags,
) -> syntax.Scope_Id {
	eff_flags := flags
	if !syntax.scope_id_is_none(parent_id) && int(parent_id) < len(s.scopes) {
		#no_bounds_check if .Strict_Mode in s.scopes.flags[parent_id] {
			eff_flags |= {.Strict_Mode}
		}
	}

	footer := runtime.raw_soa_footer(&s.scopes)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_scoping_grow_scopes(s) {
			return syntax.SCOPE_ID_NONE
		}
	}
	#no_bounds_check {
		s.scopes[idx] = Scope_Entry{
			parent_id     = parent_id,
			node_id       = node_id,
			flags         = eff_flags,
			binding_count = 0,
		}
	}
	footer.len = idx + 1
	return syntax.Scope_Id(idx)
}

@(private)
_scoping_inc_binding_count :: #force_inline proc "contextless" (s: ^Scoping, scope_id: syntax.Scope_Id) {
	if !syntax.scope_id_is_none(scope_id) && int(scope_id) < len(s.scopes) {
		cnt := s.scopes.binding_count[scope_id]
		if cnt < max(u16) {
			s.scopes.binding_count[scope_id] = cnt + 1
		}
	}
}

@(private)
_scoping_dec_binding_count :: #force_inline proc "contextless" (s: ^Scoping, scope_id: syntax.Scope_Id) {
	if !syntax.scope_id_is_none(scope_id) && int(scope_id) < len(s.scopes) {
		cnt := s.scopes.binding_count[scope_id]
		if cnt > 0 && cnt < max(u16) {
			s.scopes.binding_count[scope_id] = cnt - 1
		}
	}
}

// Single-probe fresh binding fast path: probes `s.bindings` once; if absent, allocates the
// symbol and inserts directly into the discovered empty slot; if present, returns `(existing, true)`
// without allocating a symbol.
@(private, require_results)
scoping_declare_fresh_binding :: #force_inline proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) -> (
	sym_id: syntax.Symbol_Id,
	existed: bool,
) {
	m := &s.bindings
	if intrinsics.unlikely(m.count >= m.max_load) {
		if _scope_binding_map_grow(m) != nil {
			return scoping_add_binding(s, scope_id, name, span, decl_node_id, flags), false
		}
	}

	key := _pack_scope_atom(scope_id, name)
	mask := m.mask
	keys := raw_data(m.keys)
	slot := _scope_binding_hash(key, m.shift)
	for {
		k := keys[slot]
		if intrinsics.likely(k == SCOPE_BINDING_EMPTY_KEY) {
			footer := runtime.raw_soa_footer(&s.symbols)
			idx := footer.len
			if intrinsics.unlikely(idx >= footer.cap) {
				if !_scoping_grow_symbols(s) {
					return syntax.SYMBOL_ID_NONE, false
				}
			}
			new_id := syntax.Symbol_Id(idx)
			#no_bounds_check {
				s.symbols[idx] = Symbol_Entry{
					span                = span,
					name                = name,
					scope_id            = scope_id,
					declaration_node_id = decl_node_id,
					flags               = flags,
					redecl_head         = syntax.REDECLARATION_ID_NONE,
					ref_start           = 0,
					ref_len             = 0,
				}
			}
			footer.len = idx + 1
			keys[slot] = key
			raw_data(m.vals)[slot] = new_id
			m.count += 1
			_scoping_inc_binding_count(s, scope_id)
			return new_id, false
		}
		if k == key {
			return raw_data(m.vals)[slot], true
		}
		slot = (slot + 1) & mask
	}
}

// Create a symbol in `scope_id` and bind `bindings[{scope_id, name}] = sym_id`.
@(require_results)
scoping_add_binding :: proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	footer := runtime.raw_soa_footer(&s.symbols)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_scoping_grow_symbols(s) {
			return syntax.SYMBOL_ID_NONE
		}
	}
	sym_id := syntax.Symbol_Id(idx)
	#no_bounds_check {
		s.symbols[idx] = Symbol_Entry{
			span                = span,
			name                = name,
			scope_id            = scope_id,
			declaration_node_id = decl_node_id,
			flags               = flags,
			redecl_head         = syntax.REDECLARATION_ID_NONE,
			ref_start           = 0,
			ref_len             = 0,
		}
	}
	footer.len = idx + 1
	if inserted, err := scope_binding_map_put(&s.bindings, _pack_scope_atom(scope_id, name), sym_id); err == nil && inserted {
		_scoping_inc_binding_count(s, scope_id)
	}
	return sym_id
}

// Create a symbol in `scope_id`, inserting into `bindings` only if no binding for
// `{scope_id, name}` already exists (preserving the existing primary binding).
@(require_results)
scoping_add_shadow_symbol :: proc "contextless" (
	s: ^Scoping,
	scope_id: syntax.Scope_Id,
	name: str.Atom,
	span: sp.Span,
	decl_node_id: syntax.Node_Id,
	flags: syntax.Symbol_Flags,
) -> syntax.Symbol_Id {
	footer := runtime.raw_soa_footer(&s.symbols)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_scoping_grow_symbols(s) {
			return syntax.SYMBOL_ID_NONE
		}
	}
	sym_id := syntax.Symbol_Id(idx)
	#no_bounds_check {
		s.symbols[idx] = Symbol_Entry{
			span                = span,
			name                = name,
			scope_id            = scope_id,
			declaration_node_id = decl_node_id,
			flags               = flags,
			redecl_head         = syntax.REDECLARATION_ID_NONE,
			ref_start           = 0,
			ref_len             = 0,
		}
	}
	footer.len = idx + 1
	if inserted, err := scope_binding_map_put_if_absent(&s.bindings, _pack_scope_atom(scope_id, name), sym_id); err == nil && inserted {
		_scoping_inc_binding_count(s, scope_id)
	}
	return sym_id
}

// Record a merged or duplicate declaration on `sym_id` in O(1), preserving the original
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
		orig_flags := s.symbols.flags[sym_id]
		if reserve_err := reserve(&s.redeclarations, len(s.redeclarations) + 2); reserve_err != nil {
			s.symbols.flags[sym_id] |= flags
			return
		}
		if _, err1 := append(
			&s.redeclarations,
			Redeclaration_Entry{
				span                = orig_span,
				declaration_node_id = s.symbols.declaration_node_id[sym_id],
				flags               = orig_flags,
				next                = new_id,
			},
		); err1 != nil {
			s.symbols.flags[sym_id] |= flags
			return
		}
		if _, err2 := append(
			&s.redeclarations,
			Redeclaration_Entry{
				span                = span,
				declaration_node_id = decl_node_id,
				flags               = flags,
				next                = syntax.REDECLARATION_ID_NONE,
			},
		); err2 != nil {
			s.redeclarations[orig_id].next = syntax.REDECLARATION_ID_NONE
			s.symbols.redecl_head[sym_id] = orig_id
			s.symbols.flags[sym_id] |= flags
			return
		}
		s.symbols.redecl_head[sym_id] = orig_id

		first_async := syntax.REDECLARATION_ID_NONE
		if .Async_Or_Generator_Function in orig_flags {
			first_async = orig_id
		} else if .Async_Or_Generator_Function in flags {
			first_async = new_id
		}
		_, _ = map_insert(&s.redecl_meta, sym_id, _Redecl_Meta{
			tail               = new_id,
			prev               = orig_id,
			first_async_or_gen = first_async,
			count              = 2,
		})
	} else if int(head) < len(s.redeclarations) {
		new_id := syntax.Redeclaration_Id(len(s.redeclarations))
		if meta, has_meta := &s.redecl_meta[sym_id]; has_meta && int(meta.tail) < len(s.redeclarations) {
			if _, err := append(
				&s.redeclarations,
				Redeclaration_Entry{
					span                = span,
					declaration_node_id = decl_node_id,
					flags               = flags,
					next                = syntax.REDECLARATION_ID_NONE,
				},
			); err != nil {
				s.symbols.flags[sym_id] |= flags
				return
			}
			s.redeclarations[meta.tail].next = new_id
			meta.prev = meta.tail
			meta.tail = new_id
			if syntax.redeclaration_id_is_none(meta.first_async_or_gen) && (.Async_Or_Generator_Function in flags) {
				meta.first_async_or_gen = new_id
			}
			meta.count += 1
		} else {
			// OOM fallback when redecl_meta map could not insert: insert right after head in O(1).
			if _, err := append(
				&s.redeclarations,
				Redeclaration_Entry{
					span                = span,
					declaration_node_id = decl_node_id,
					flags               = flags,
					next                = s.redeclarations[head].next,
				},
			); err != nil {
				s.symbols.flags[sym_id] |= flags
				return
			}
			s.redeclarations[head].next = new_id
		}
	}

	s.symbols.flags[sym_id] |= flags
}

// Create an unresolved identifier reference record in `scope_id`.
@(require_results)
scoping_add_reference :: proc "contextless" (
	s: ^Scoping,
	node_id: syntax.Node_Id,
	scope_id: syntax.Scope_Id,
	flags: syntax.Reference_Flags,
) -> syntax.Reference_Id {
	footer := runtime.raw_soa_footer(&s.references)
	idx := footer.len
	if intrinsics.unlikely(idx >= footer.cap) {
		if !_scoping_grow_references(s) {
			return syntax.REFERENCE_ID_NONE
		}
	}
	#no_bounds_check {
		s.references[idx] = Reference_Entry{
			node_id   = node_id,
			symbol_id = syntax.SYMBOL_ID_NONE,
			scope_id  = scope_id,
			flags     = flags,
		}
	}
	footer.len = idx + 1
	return syntax.Reference_Id(idx)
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

	mem.zero_slice(s.symbols.ref_len[:sym_count])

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
scoping_find_binding :: #force_inline proc "contextless" (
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
	if int(scope_id) < len(s.scopes) && s.scopes.binding_count[scope_id] == 0 {
		return syntax.SYMBOL_ID_NONE, false
	}
	return scope_binding_map_get(&s.bindings, _pack_scope_atom(scope_id, name))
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
