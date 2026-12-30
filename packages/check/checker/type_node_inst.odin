#+vet explicit-allocators
// Generic type and signature instantiation, Wave B memo caches, and boundary re-flattening.
package checker

import "core:mem"
import "mimir:ast"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Instantiation Memoization Cache (`(Type_Id, Mapper_Id) -> Type_Id`)
// =============================================================================

@(private = "file")
INST_MEMO_INIT_CAP :: u32(64)

@(private = "file")
INST_MEMO_MAX_CAP :: u32(1) << 21

@(private = "package")
_inst_memo_init :: proc(m: ^Inst_Memo_Cache, allocator: mem.Allocator) {
	m^ = {}
	m.alloc = allocator
}

@(private = "package")
_inst_memo_destroy :: proc(m: ^Inst_Memo_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

// =============================================================================
// Wave B Caches: Canonical Boundary Inst, Signature Inst & Steady Memos
// (All lazily allocated on first write; zero startup cost on flat files!)
// =============================================================================

@(private = "package", require_results)
_can_cache_canonical :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32, circ_before: u32 = max(u32)) -> bool {
	return c.instantiation_limit_hits == hits_before &&
		(circ_before == max(u32) || c.circular_alias_hits == circ_before) &&
		!c.oom &&
		!c.file_aborted &&
		!c.store.budget_exceeded &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		len(c.pending_deferred_types) == 0 &&
		c.unpopulated_inst_shells == 0
}

@(private = "package", require_results)
_can_steady_cache :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	return c.instantiation_limit_hits == hits_before &&
		!c.oom &&
		!c.file_aborted &&
		!c.store.budget_exceeded &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		len(c.pending_deferred_types) == 0 &&
		c.unpopulated_inst_shells == 0 &&
		c.members_resolving_depth == 0 &&
		len(c.pending_heritage_merges) == 0 &&
		len(c.variance_cache.stack) == 0
}

@(private = "file")
_inst_front_put :: #force_inline proc(c: ^Checker, type_id: ct.Type_Id, mapper_id: ct.Mapper_Id, result: ct.Type_Id) {
	if type_id == ct.TYPE_NONE || mapper_id == ct.MAPPER_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if c.inst_front_cache == nil {
		buf, err := make([]Inst_Memo_Entry, INST_FRONT_CACHE_SIZE, c.heap_alloc)
		if err != nil {
			return
		}
		c.inst_front_cache = buf
	}
	slot := _inst_memo_hash(type_id, mapper_id) & INST_FRONT_CACHE_MASK
	c.inst_front_cache[slot] = Inst_Memo_Entry{
		type_id   = type_id,
		mapper_id = mapper_id,
		result    = result,
	}
}

@(private = "package")
_canonical_inst_cache_destroy :: proc(m: ^Canonical_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "file", require_results)
_canonical_inst_hash :: #force_inline proc "contextless" (origin: ct.Type_Id, args: ct.Type_List_Id) -> u32 {
	return (u32(origin) * 2654435761) ~ (u32(args) * 2246822519)
}

@(private = "package", require_results)
_canonical_inst_cache_get :: #force_inline proc "contextless" (
	m: ^Canonical_Inst_Cache,
	origin: ct.Type_Id,
	args: ct.Type_List_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || origin == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := _canonical_inst_hash(origin, args) & mask
	for {
		e := m.entries[slot]
		if e.origin == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.origin == origin && e.args == args {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_canonical_inst_cache_grow :: proc(m: ^Canonical_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Canonical_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.origin == ct.TYPE_NONE {
			continue
		}
		slot := _canonical_inst_hash(e.origin, e.args) & new_mask
		for new_entries[slot].origin != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "package")
_canonical_inst_cache_put :: proc(
	m: ^Canonical_Inst_Cache,
	origin: ct.Type_Id,
	args: ct.Type_List_Id,
	result: ct.Type_Id,
) {
	if origin == ct.TYPE_NONE || result == ct.TYPE_NONE || result == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_canonical_inst_cache_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _canonical_inst_hash(origin, args) & mask
	for {
		e := &m.entries[slot]
		if e.origin == ct.TYPE_NONE {
			e^ = Canonical_Inst_Entry{origin = origin, args = args, result = result}
			m.count += 1
			return
		}
		if e.origin == origin && e.args == args {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_sig_inst_cache_destroy :: proc(m: ^Sig_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_sig_inst_pack_key :: #force_inline proc "contextless" (
	raw_id: u32,
	is_arg_list: bool,
	erase_tp: bool,
) -> u32 {
	k := raw_id & 0x1FFF_FFFF
	if is_arg_list {
		k |= u32(1) << 30
		if (raw_id & ct.TYPE_LIST_INLINE_BIT) != 0 {
			k |= u32(1) << 29
		}
	}
	if erase_tp {
		k |= u32(1) << 31
	}
	return k
}

@(private = "file", require_results)
_sig_inst_hash :: #force_inline proc "contextless" (sig_id: ct.Sig_Id, key_tag: u32) -> u32 {
	return (u32(sig_id) * 2654435761) ~ (key_tag * 2246822519)
}

@(private = "file", require_results)
_sig_inst_cache_get :: #force_inline proc "contextless" (
	m: ^Sig_Inst_Cache,
	sig_id: ct.Sig_Id,
	key_tag: u32,
) -> (ct.Sig_Id, bool) {
	if len(m.entries) == 0 || sig_id == ct.SIG_ID_NONE {
		return ct.SIG_ID_NONE, false
	}
	mask := m.mask
	slot := _sig_inst_hash(sig_id, key_tag) & mask
	for {
		e := m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			return ct.SIG_ID_NONE, false
		}
		if e.sig_id == sig_id && e.key_tag == key_tag {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_sig_inst_cache_grow :: proc(m: ^Sig_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Sig_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.sig_id == ct.SIG_ID_NONE {
			continue
		}
		slot := _sig_inst_hash(e.sig_id, e.key_tag) & new_mask
		for new_entries[slot].sig_id != ct.SIG_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "file")
_sig_inst_cache_put :: proc(
	m: ^Sig_Inst_Cache,
	sig_id: ct.Sig_Id,
	key_tag: u32,
	result: ct.Sig_Id,
) {
	if sig_id == ct.SIG_ID_NONE || result == ct.SIG_ID_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_sig_inst_cache_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _sig_inst_hash(sig_id, key_tag) & mask
	for {
		e := &m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			e^ = Sig_Inst_Entry{sig_id = sig_id, key_tag = key_tag, result = result}
			m.count += 1
			return
		}
		if e.sig_id == sig_id && e.key_tag == key_tag {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_type_map_destroy :: proc(m: ^Steady_Type_Map) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_steady_type_map_get :: #force_inline proc "contextless" (
	m: ^Steady_Type_Map,
	key: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || key == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := (u32(key) * 2654435761) & mask
	for {
		e := m.entries[slot]
		if e.key == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.key == key {
			return e.val, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_type_map_put :: proc(
	m: ^Steady_Type_Map,
	key: ct.Type_Id,
	val: ct.Type_Id,
) {
	if key == ct.TYPE_NONE || val == ct.TYPE_NONE || val == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
		if new_cap > INST_MEMO_MAX_CAP {
			return
		}
		new_entries, err := make([]Steady_Type_Entry, int(new_cap), m.alloc)
		if err != nil {
			return
		}
		new_mask := new_cap - 1
		for e in m.entries {
			if e.key == ct.TYPE_NONE {
				continue
			}
			s := (u32(e.key) * 2654435761) & new_mask
			for new_entries[s].key != ct.TYPE_NONE {
				s = (s + 1) & new_mask
			}
			new_entries[s] = e
		}
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		m.entries = new_entries
		m.mask = new_mask
	}
	mask := m.mask
	slot := (u32(key) * 2654435761) & mask
	for {
		e := &m.entries[slot]
		if e.key == ct.TYPE_NONE {
			e^ = Steady_Type_Entry{key = key, val = val}
			m.count += 1
			return
		}
		if e.key == key {
			e.val = val
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_pair_map_destroy :: proc(m: ^Steady_Pair_Map) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_steady_pair_map_get :: #force_inline proc "contextless" (
	m: ^Steady_Pair_Map,
	a, b: u32,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || a == 0 {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := ((a * 2654435761) ~ (b * 2246822519)) & mask
	for {
		e := m.entries[slot]
		if e.a == 0 {
			return ct.TYPE_NONE, false
		}
		if e.a == a && e.b == b {
			return e.val, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_pair_map_put :: proc(
	m: ^Steady_Pair_Map,
	a, b: u32,
	val: ct.Type_Id,
) {
	if a == 0 || val == ct.TYPE_NONE || val == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
		if new_cap > INST_MEMO_MAX_CAP {
			return
		}
		new_entries, err := make([]Steady_Pair_Entry, int(new_cap), m.alloc)
		if err != nil {
			return
		}
		new_mask := new_cap - 1
		for e in m.entries {
			if e.a == 0 {
				continue
			}
			s := ((e.a * 2654435761) ~ (e.b * 2246822519)) & new_mask
			for new_entries[s].a != 0 {
				s = (s + 1) & new_mask
			}
			new_entries[s] = e
		}
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		m.entries = new_entries
		m.mask = new_mask
	}
	mask := m.mask
	slot := ((a * 2654435761) ~ (b * 2246822519)) & mask
	for {
		e := &m.entries[slot]
		if e.a == 0 {
			e^ = Steady_Pair_Entry{a = a, b = b, val = val}
			m.count += 1
			return
		}
		if e.a == a && e.b == b {
			e.val = val
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_inst_memo_hash :: #force_inline proc "contextless" (type_id: ct.Type_Id, mapper_id: ct.Mapper_Id) -> u32 {
	return (u32(type_id) * 2654435761) ~ (u32(mapper_id) * 2246822519)
}

@(private = "file", require_results)
_inst_memo_get :: #force_inline proc "contextless" (
	m: ^Inst_Memo_Cache,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := _inst_memo_hash(type_id, mapper_id) & mask
	for {
		e := m.entries[slot]
		if e.type_id == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.type_id == type_id && e.mapper_id == mapper_id {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_inst_memo_grow :: proc(m: ^Inst_Memo_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Inst_Memo_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.type_id == ct.TYPE_NONE {
			continue
		}
		slot := _inst_memo_hash(e.type_id, e.mapper_id) & new_mask
		for new_entries[slot].type_id != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "file")
_inst_memo_put :: proc(
	m: ^Inst_Memo_Cache,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	result: ct.Type_Id,
) {
	if type_id == ct.TYPE_NONE || mapper_id == ct.MAPPER_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_inst_memo_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _inst_memo_hash(type_id, mapper_id) & mask
	for {
		e := &m.entries[slot]
		if e.type_id == ct.TYPE_NONE {
			e^ = Inst_Memo_Entry{
				type_id   = type_id,
				mapper_id = mapper_id,
				result    = result,
			}
			m.count += 1
			return
		}
		if e.type_id == type_id && e.mapper_id == mapper_id {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

// =============================================================================
// Generic Type Alias Instantiation Cache (`(Symbol_Id, []Type_Id) -> Type_Id`)
// =============================================================================

@(private = "package")
_alias_inst_cache_init :: proc(m: ^Alias_Inst_Cache, allocator: mem.Allocator) {
	m^ = {}
	m.alloc = allocator
}

@(private = "package")
_alias_inst_cache_destroy :: proc(m: ^Alias_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_type_slices_equal :: #force_inline proc "contextless" (a, b: []ct.Type_Id) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alias_inst_hash :: #force_inline proc "contextless" (sym: binder.Symbol_Id, args: []ct.Type_Id) -> u32 {
	h := u32(sym) * 2654435761
	for a in args {
		h = (h ~ u32(a)) * 2246822519
	}
	return h
}

@(private = "package", require_results)
_alias_inst_cache_get :: proc "contextless" (
	m: ^Alias_Inst_Cache,
	sym: binder.Symbol_Id,
	args: []ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	h := _alias_inst_hash(sym, args)
	mask := m.mask
	slot := h & mask
	for {
		e := m.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return ct.TYPE_NONE, false
		}
		if e.hash == h && e.sym == sym && _type_slices_equal(e.args, args) {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_alias_inst_cache_grow :: proc(m: ^Alias_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Alias_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.sym == binder.SYMBOL_ID_NONE {
			continue
		}
		slot := e.hash & new_mask
		for new_entries[slot].sym != binder.SYMBOL_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "package")
_alias_inst_cache_put :: proc(
	m: ^Alias_Inst_Cache,
	arena_alloc: mem.Allocator,
	sym: binder.Symbol_Id,
	args: []ct.Type_Id,
	result: ct.Type_Id,
) {
	if sym == binder.SYMBOL_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_alias_inst_cache_grow(m) {
			return
		}
	}
	h := _alias_inst_hash(sym, args)
	mask := m.mask
	slot := h & mask
	for {
		e := &m.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			args_copy: []ct.Type_Id
			if len(args) > 0 {
				buf, a_err := make([]ct.Type_Id, len(args), arena_alloc)
				if a_err != nil {
					return
				}
				copy(buf, args)
				args_copy = buf
			}
			e^ = Alias_Inst_Entry{
				sym    = sym,
				hash   = h,
				result = result,
				args   = args_copy,
			}
			m.count += 1
			return
		}
		if e.hash == h && e.sym == sym && _type_slices_equal(e.args, args) {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

// =============================================================================
// Generic Type Instantiation (`instantiate_type`, `instantiate_signature`)
// =============================================================================

@(private = "package", require_results)
_should_abort_instantiation :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		return true
	}
	delta := c.instantiation_limit_hits - hits_before
	if delta == 0 {
		return false
	}
	return delta >= 1 if c.instantiation_depth >= 6 else delta >= 2
}

@(require_results)
instantiate_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> ct.Type_Id {
	if c == nil || type_id < ct.TYPE_FIRST_DYNAMIC || mapper_id == ct.MAPPER_ID_NONE {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}

	kind := h.kind
	// Fast exit for primitives, literals, unique symbols, and direct Type_Parameter lookup
	// (avoids `could_contain_type_variables`, `inst_front_cache`, and `inst_memo` bloat!).
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return type_id
	case .Type_Parameter:
		if c.oom || c.file_aborted || c.store.budget_exceeded {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ERROR
		}
		if !_bump_instantiation_budget(c) {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ERROR
		}
		if m := ct.store_mapper(&c.store, mapper_id); m != nil {
			switch m.kind {
			case .Identity:
				return type_id
			case .Simple:
				return ct.Type_Id(m.b) if ct.Type_Id(m.a) == type_id else type_id
			case .Array:
				srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
				for src, idx in srcs {
					if src == type_id {
						tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
						return tgts[idx] if idx < len(tgts) else ct.TYPE_ANY
					}
				}
				return type_id
			case .Merged:
				if c.structural_inst_depth < 128 {
					c.structural_inst_depth += 1
					res := _apply_mapper_to_type_param(c, type_id, mapper_id)
					c.structural_inst_depth -= 1
					return res
				}
			case .Composite:
			}
		}
	}

	// O(1) cached fast exit when `type_id` contains NO free type variables.
	// (Exception: `.Substitution` with `is_no_infer` must still unwrap `NoInfer<T>` -> `T`.)
	if kind != .Substitution && !could_contain_type_variables(c, type_id) {
		return type_id
	}

	// O(1) L2-resident re-entrant-safe front-cache lookup for `(type_id, mapper_id)`.
	if c.inst_front_cache != nil {
		fe := c.inst_front_cache[_inst_memo_hash(type_id, mapper_id) & INST_FRONT_CACHE_MASK]
		if fe.type_id == type_id && fe.mapper_id == mapper_id {
			return fe.result
		}
	}

	// O(1) memoization lookup for `(type_id, mapper_id)`.
	if cached, ok := _inst_memo_get(&c.inst_memo, type_id, mapper_id); ok {
		_inst_front_put(c, type_id, mapper_id, cached)
		return cached
	}

	// Separate structural vs generative instantiation depth (X-1):
	// - Pure structural kinds (`.Union`, `.Intersection`, `.Tuple`, `.Type_Parameter`,
	//   `.Substitution`, `.Index`, `.Object`/`.Reference` argument mapping) use
	//   `c.structural_inst_depth` so deep non-recursive generic hierarchies never
	//   double-count `instantiation_depth` on top of `_instantiate_type_alias_body`.
	// - Generative kinds (`.Conditional`, `.Mapped`, `.Indexed_Access`, `.Template_Literal`,
	//   `.String_Mapping`) use `c.instantiation_depth` capped at `INSTANTIATION_DEPTH_LIMIT`,
	//   suppressing T3156 during silent relater probes.
	is_generative := false
	#partial switch kind {
	case .Conditional, .Mapped, .Indexed_Access, .Template_Literal, .String_Mapping:
		is_generative = true
	}

	if c.oom || c.file_aborted || c.store.budget_exceeded {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}
	if is_generative {
		if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
			c.instantiation_limit_hits += 1
			if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
				err_span := c.active_check_site_span if (c.active_check_site_file == c.cur_file && c.active_check_site_span != sp.SPAN_EMPTY) else sp.SPAN_EMPTY
				_emit_complexity_limit_once(c, err_span, "instantiation_depth_limit")
			}
			return ct.TYPE_ERROR
		}
	} else {
		if c.structural_inst_depth >= 128 {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ANY
		}
	}
	if !_bump_instantiation_budget(c) {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits
	circ_before := c.circular_alias_hits
	if is_generative {
		c.instantiation_depth += 1
	} else {
		c.structural_inst_depth += 1
	}
	res, hit_cycle := _instantiate_type_body(c, type_id, kind, mapper_id)
	if is_generative {
		c.instantiation_depth -= 1
	} else {
		c.structural_inst_depth -= 1
	}

	// Strict cache-poisoning invariant: never persist while a cycle hit, deferred types
	// are pending, unpopulated instantiation shells are live, or a type-level member
	// query (`.Index` / `.Indexed_Access` / `.Mapped` / `.Conditional`) ran while an object
	// was mid-member/heritage resolution (D-3 + X-1).
	mid_member_eval := (c.members_resolving_depth > 0 || len(c.pending_heritage_merges) > 0) &&
		(kind == .Index || kind == .Indexed_Access || kind == .Mapped || kind == .Conditional)
	can_cache := !hit_cycle &&
		!mid_member_eval &&
		_can_cache_canonical(c, hits_before, circ_before) &&
		kind != .Type_Parameter
	if can_cache {
		_inst_front_put(c, type_id, mapper_id, res)
		_inst_memo_put(&c.inst_memo, type_id, mapper_id, res)
	}

	// Propagate generic type-alias origin (`(alias_sym, args)`) across subsequent instantiations
	// AFTER caching `(type_id, mapper_id) -> res` and under `structural_inst_depth` guard so
	// recursive aliases can never re-enter infinitely!
	if !hit_cycle && res != type_id && res >= ct.TYPE_FIRST_DYNAMIC &&
		c.variance_cache.alias_origins.count > 0 && c.relater.probe_inst_limit == 0 &&
		c.structural_inst_depth < 64 && c.instantiation_depth < INSTANTIATION_DEPTH_LIMIT - 4 {
		if orig_sym, orig_args, has_orig := _alias_origin_get(&c.variance_cache, type_id); has_orig && len(orig_args) > 0 {
			args_stack: [8]ct.Type_Id = ---
			new_args, na_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], len(orig_args), c.heap_alloc)
			if len(new_args) == len(orig_args) {
				defer if na_heap {
					delete(new_args, c.heap_alloc)
				}
				c.structural_inst_depth += 1
				for a, i in orig_args {
					new_args[i] = res if a == type_id else instantiate_type(c, a, mapper_id)
				}
				c.structural_inst_depth -= 1
				_record_alias_origin(c, res, orig_sym, new_args)
			}
		}
	}
	return res
}

@(private = "file", require_results)
_instantiate_type_body :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	kind: ct.Type_Kind,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return type_id, false

	case .Type_Parameter:
		return _apply_mapper_to_type_param(c, type_id, mapper_id), false

	case .Union:
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id, false
		}
		orig_stack: [16]ct.Type_Id = ---
		orig, orig_heap := _stack_or_heap_copy(u.types, orig_stack[:], c.heap_alloc)
		defer if orig_heap {
			delete(orig, c.heap_alloc)
		}
		changed := false
		hits_before := c.instantiation_limit_hits
		for m, i in orig {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR, false
			}
			im := instantiate_type(c, m, mapper_id)
			if im != m {
				changed = true
			}
			orig[i] = im
		}
		if !changed {
			return type_id, false
		}
		res, _ := ct.make_union(&c.store, orig)
		return res, false

	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return type_id, false
		}
		orig_stack: [16]ct.Type_Id = ---
		orig, orig_heap := _stack_or_heap_copy(inter.types, orig_stack[:], c.heap_alloc)
		defer if orig_heap {
			delete(orig, c.heap_alloc)
		}
		changed := false
		hits_before := c.instantiation_limit_hits
		for m, i in orig {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR, false
			}
			im := instantiate_type(c, m, mapper_id)
			if im != m {
				changed = true
			}
			orig[i] = im
		}
		if !changed {
			return type_id, false
		}
		return make_reduced_intersection(c, orig), false

	case .Tuple:
		tup := ct.store_tuple(&c.store, type_id)
		if tup == nil {
			return type_id, false
		}
		if len(tup.elem_types) == 0 {
			if len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0 {
				if pend, found := _find_pending_deferred_entry(c, type_id); found {
					root_src := type_id
					eff_mapper := mapper_id
					if pend.kind == .Instantiated_Tuple && pend.src_type != ct.TYPE_NONE {
						root_src = pend.src_type
						eff_mapper = _compose_flat_mapper(c, pend.mapper, mapper_id)
					} else {
						eff_mapper = _compose_flat_mapper(c, ct.MAPPER_ID_NONE, mapper_id)
					}
					if eff_mapper == ct.MAPPER_ID_NONE {
						return root_src, true
					}
					if src_tup := ct.store_tuple(&c.store, root_src); src_tup != nil && len(src_tup.elem_types) > 0 {
						return instantiate_type(c, root_src, eff_mapper), true
					}
					if existing, ex_ok := _find_pending_instantiated_entry(c, .Instantiated_Tuple, root_src, eff_mapper); ex_ok {
						return existing, true
					}
					shell, s_err := ct.make_deferred_tuple_shell(&c.store, tup.is_readonly)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
						type_id  = shell,
						kind     = .Instantiated_Tuple,
						readonly = tup.is_readonly,
						src_type = root_src,
						mapper   = eff_mapper,
					})
					return shell, true
				}
			}
			return type_id, false
		}
		// Coinductive cycle guard for recursive generic tuple aliases (e.g. `type Tree<T> = T | [Tree<T>, Tree<T>]`).
		for &entry in c.instantiating_objects {
			if entry.src == type_id && entry.mapper == mapper_id {
				if entry.dst == ct.TYPE_NONE {
					shell, s_err := ct.make_deferred_tuple_shell(&c.store, tup.is_readonly)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					entry.dst = shell
					c.unpopulated_inst_shells += 1
				}
				return entry.dst, true
			}
		}
		elems_stack: [8]ct.Type_Id = ---
		elems, elems_heap := _stack_or_heap_copy(tup.elem_types, elems_stack[:], c.heap_alloc)
		defer if elems_heap {
			delete(elems, c.heap_alloc)
		}
		flags_stack: [8]ct.Tuple_Elem_Flags = ---
		flags, flags_heap := _stack_or_heap_copy(tup.elem_flags, flags_stack[:], c.heap_alloc)
		defer if flags_heap {
			delete(flags, c.heap_alloc)
		}
		names_stack: [8]str.Atom = ---
		names, names_heap := _stack_or_heap_copy(tup.elem_names, names_stack[:], c.heap_alloc)
		defer if names_heap {
			delete(names, c.heap_alloc)
		}
		is_ro := tup.is_readonly

		_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})
		changed := false
		hits_before := c.instantiation_limit_hits
		aborted := false
		for et, i in elems {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			iet := instantiate_type(c, et, mapper_id)
			if iet != et {
				changed = true
			}
			elems[i] = iet
		}
		popped := pop(&c.instantiating_objects)
		if aborted {
			if popped.dst != ct.TYPE_NONE {
				c.unpopulated_inst_shells -= 1
			}
			return ct.TYPE_ERROR, false
		}
		if popped.dst != ct.TYPE_NONE {
			_ = ct.populate_deferred_tuple_shell(&c.store, popped.dst, elems, flags, names)
			c.unpopulated_inst_shells -= 1
			return popped.dst, false
		}
		if !changed {
			return type_id, false
		}
		return eval_tuple_type(c, elems, flags, names, is_ro), false

	case .Object:
		return _instantiate_object_type(c, type_id, mapper_id)

	case .Index:
		idx := ct.store_index_type(&c.store, type_id)
		if idx == nil {
			return type_id, false
		}
		orig_target := idx.target
		it := instantiate_type(c, orig_target, mapper_id)
		if it == orig_target {
			return type_id, false
		}
		return get_index_type_of(c, it), false

	case .Indexed_Access:
		ia := ct.store_indexed_access(&c.store, type_id)
		if ia == nil {
			return type_id, false
		}
		orig_obj := ia.object_type
		orig_idx := ia.index_type
		hits_before := c.instantiation_limit_hits
		io := instantiate_type(c, orig_obj, mapper_id)
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR, false
		}
		ii := io if orig_idx == orig_obj else instantiate_type(c, orig_idx, mapper_id)
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR, false
		}
		if io == orig_obj && ii == orig_idx {
			return type_id, false
		}
		return get_indexed_access_type(c, io, ii), false

	case .Conditional:
		cd := ct.store_conditional(&c.store, type_id)
		if cd == nil {
			return type_id, false
		}
		data := cd^
		origin := data.origin if data.origin != ct.TYPE_NONE else type_id
		hits_before := c.instantiation_limit_hits
		circ_before := c.circular_alias_hits
		flat_mapper := mapper_id
		arg_list := ct.TYPE_LIST_NONE
		use_canonical := false

		// Fast path: unchained conditional (`data.mapper == NONE`) with a `.Simple` mapper whose
		// mapped param IS `data.check_type` is guaranteed referenced & already depth-1 flat —
		// skip `_flatten_boundary_mapper` / AST outer-param scans! (Unrelated `.Simple` mappers
		// where `m.a != data.check_type` still go through `_flatten_boundary_mapper` so `!fl_changed`
		// avoids cloning deferred conditionals with irrelevant mappers!)
		skip_flatten := false
		if data.mapper == ct.MAPPER_ID_NONE {
			if m := ct.store_mapper(&c.store, mapper_id); m != nil && m.kind == .Simple && data.check_type == ct.Type_Id(m.a) {
				skip_flatten = true
				if c.cond_inst_cache.count > 0 && _has_real_decl(data.decl) {
					if cached_op, op_hit := _steady_pair_map_get(&c.outer_params_cache, u32(data.decl.file) + 1, u32(data.decl.node)); op_hit && cached_op != ct.TYPE_NONE {
						op_list := ct.Type_List_Id(u32(cached_op) - 1)
						if op_list == ct.Type_List_Id(ct.TYPE_LIST_INLINE_BIT | m.a) {
							inline_args := ct.Type_List_Id(ct.TYPE_LIST_INLINE_BIT | m.b)
							if cached_res, c_hit := _canonical_inst_cache_get(&c.cond_inst_cache, origin, inline_args); c_hit {
								return cached_res, false
							}
						}
					}
				}
			}
		}

		if !skip_flatten && _has_real_decl(data.decl) {
			fl_args, fl_mapper, fl_cached, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
				c,
				data.decl,
				data.mapper,
				mapper_id,
				nil,
				&c.cond_inst_cache,
				origin,
			)
			if fl_ok {
				if fl_cached != ct.TYPE_NONE {
					return fl_cached, false
				}
				if !fl_changed {
					if fl_canon {
						return type_id, false
					}
					// Extra/synthetic params exist: also verify direct stored operands.
					chk_same := instantiate_type(c, data.check_type, mapper_id) == data.check_type
					ext_same := chk_same && instantiate_type(c, data.extends_type, mapper_id) == data.extends_type
					t_same := ext_same && (data.true_type == ct.TYPE_NONE || instantiate_type(c, data.true_type, mapper_id) == data.true_type)
					f_same := t_same && (data.false_type == ct.TYPE_NONE || instantiate_type(c, data.false_type, mapper_id) == data.false_type)
					if f_same {
						return type_id, false
					}
				} else {
					flat_mapper = fl_mapper
					arg_list = fl_args
					use_canonical = fl_canon
				}
			} else if data.mapper != ct.MAPPER_ID_NONE {
				remapped, changed, handled := _remap_mapper_targets(c, data.mapper, mapper_id)
				if handled {
					if !changed && !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
						return type_id, false
					}
					if !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
						flat_mapper = remapped
					} else {
						flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
					}
				} else {
					flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
				}
			}
		} else if data.mapper != ct.MAPPER_ID_NONE {
			flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
		}

		new_data := data
		new_data.origin = origin
		new_data.mapper = flat_mapper
		new_data.resolved_true = ct.TYPE_NONE
		new_data.resolved_false = ct.TYPE_NONE
		// Lazy conditional evaluation (`lazy_cond_mapper`): evaluate directly without
		// eagerly allocating a `Conditional_Data` unless the conditional actually stays deferred!
		res := _eval_conditional_loop(c, ct.TYPE_NONE, new_data, flat_mapper, 0)
		if use_canonical && _can_cache_canonical(c, hits_before, circ_before) {
			_canonical_inst_cache_put(&c.cond_inst_cache, origin, arg_list, res)
		}
		return res, false

	case .Mapped:
		if cached, hit := _steady_pair_map_get(&c.generic_mapped_memo, u32(type_id), u32(mapper_id)); hit {
			return cached, false
		}
		md := ct.store_mapped(&c.store, type_id)
		if md != nil && md.template_type == ct.TYPE_NONE {
			skip_populate := false
			if c.resolving_type_alias_depth > 0 {
				orig_id := md.origin if md.origin != ct.TYPE_NONE else type_id
				if omd := ct.store_mapped(&c.store, orig_id); omd != nil && omd.decl != binder.NODE_REF_NONE {
					if mf := binder.get_file(c.pb, omd.decl.file); mf != nil && int(omd.decl.node) < len(mf.nodes) {
						if mn, is_mn := mf.nodes[omd.decl.node].(^ast.Ts_Mapped_Type); is_mn && mn != nil &&
							_type_node_refs_resolving_alias(c, omd.decl.file, mn.type_annotation) {
							skip_populate = true
						}
					}
				}
			}
			if !skip_populate {
				md = _ensure_mapped_template_populated(c, type_id)
			}
		}
		if md == nil {
			return type_id, false
		}
		// If still unpopulated (actively `.Members_Resolving` re-entrantly during recursive
		// mapped alias resolution like `type DeepReadonly<T> = { readonly [P in keyof T]: DeepReadonly<T[P]> }`),
		// STILL build the deferred instantiated mapped shell with `origin` and `flat_mapper` so
		// `DeepReadonly<T[P]>` captures `{ T -> T[P] }`, while skipping eager evaluation and
		// cache writes so neither `mapped_inst_cache` nor `generic_mapped_memo` is poisoned!
		is_reentrant_unpopulated := md.template_type == ct.TYPE_NONE
		data := md^
		origin := data.origin if data.origin != ct.TYPE_NONE else type_id
		hits_before := c.instantiation_limit_hits
		circ_before := c.circular_alias_hits
		flat_mapper := mapper_id
		arg_list := ct.TYPE_LIST_NONE
		use_canonical := false
		used_flattened := false

		if _has_real_decl(data.decl) {
			fl_args, fl_mapper, fl_cached, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
				c,
				data.decl,
				data.mapper,
				mapper_id,
				nil,
				&c.mapped_inst_cache,
				origin,
			)
			if fl_ok {
				if fl_cached != ct.TYPE_NONE {
					if _can_steady_cache(c, hits_before) {
						_steady_pair_map_put(&c.generic_mapped_memo, u32(type_id), u32(mapper_id), fl_cached)
					}
					return fl_cached, false
				}
				if !fl_changed {
					if fl_canon {
						return type_id, false
					}
					new_con_check := instantiate_type(c, data.constraint_type, mapper_id)
					if new_con_check == data.constraint_type &&
						(data.name_type == ct.TYPE_NONE || instantiate_type(c, data.name_type, mapper_id) == data.name_type) &&
						(data.template_type == ct.TYPE_NONE || instantiate_type(c, data.template_type, mapper_id) == data.template_type) {
						return type_id, false
					}
				}
				flat_mapper = fl_mapper
				arg_list = fl_args
				use_canonical = fl_canon
				used_flattened = true
			}
		}

		// Determine homomorphicity STRICTLY from the uninstantiated `origin` mapped type
		// (matching `tsgo`'s `getModifiersTypeFromMappedType` / `getHomomorphicTypeVariable`):
		//   - Direct `keyof T` (`{ [P in keyof T]: ... }`): direct homomorphic (`direct_keyof = true`)
		//   - `P in K` where declared `K` is a Type_Parameter constrained to `keyof T` (`Pick<T, K>`,
		//     `Omit<T, K>`): indirect homomorphic (`direct_keyof = false`, preserves `?`/`readonly`)
		//   - Non-homomorphic `Record<K extends keyof any, V>` (`{ [P in K]: V }`): NEVER hijacked
		//     as homomorphic even when instantiated with `K = keyof Foo` or `K2 extends keyof Foo`!
		decl_homo_src, decl_direct_keyof := _get_mapped_origin_homomorphic_info(c, origin)

		homomorphic_src := ct.TYPE_NONE
		direct_keyof := false
		new_con := ct.TYPE_NONE
		if decl_direct_keyof {
			direct_keyof = true
			idx_t := ct.store_index_type(&c.store, data.constraint_type)
			// When a homomorphic mapped type wraps another mapped type (e.g. `Flatten<Partial<...>>`
			// or `{ [k in keyof Omit<T, ...>]: T[k] }`), `eval_keyof_type` may have simplified
			// `data.constraint_type` to `Index(inner)` stripping the outer `Partial`/`Omit` modifier
			// wrapper. Only check `decl_homo_src` when `idx_t` isn't already pointing to a `.Mapped`
			// target and `decl_homo_src` differs from `idx_t.target`.
			used_mapped_decl_src := false
			if decl_homo_src != ct.TYPE_NONE && data.mapper != ct.MAPPER_ID_NONE &&
				(idx_t == nil || (idx_t.target != decl_homo_src && ct.store_kind(&c.store, idx_t.target) != .Mapped)) {
				s1: ct.Type_Id
				if ct.store_kind(&c.store, decl_homo_src) == .Type_Parameter {
					s1 = _apply_mapper_to_type_param(c, decl_homo_src, data.mapper)
				} else {
					s1 = instantiate_type(c, decl_homo_src, data.mapper)
				}
				if ct.store_kind(&c.store, _unwrap_algebra_wrapper_pkg(c, s1)) == .Mapped {
					homomorphic_src = instantiate_type(c, s1, mapper_id)
					used_mapped_decl_src = true
				}
			}
			if !used_mapped_decl_src {
				if idx_t != nil {
					// `data.constraint_type` is already in `data.mapper`'s target space, so `mapper_id`
					// advances it cleanly without double-applying swap mappers!
					homomorphic_src = instantiate_type(c, idx_t.target, mapper_id)
				} else if decl_homo_src != ct.TYPE_NONE {
					s1 := instantiate_type(c, decl_homo_src, data.mapper) if data.mapper != ct.MAPPER_ID_NONE else decl_homo_src
					homomorphic_src = instantiate_type(c, s1, mapper_id)
				}
			}
			if homomorphic_src != ct.TYPE_NONE {
				if data.name_type == ct.TYPE_NONE {
					hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
					hk := ct.store_kind(&c.store, hs)
					if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
						new_con, _ = ct.make_index_type(&c.store, hs)
					} else {
						new_con = get_index_type_of(c, homomorphic_src)
					}
				} else {
					new_con = get_index_type_of(c, homomorphic_src)
				}
			} else {
				new_con = instantiate_type(c, data.constraint_type, mapper_id)
			}
		} else {
			if decl_homo_src != ct.TYPE_NONE {
				s1 := instantiate_type(c, decl_homo_src, data.mapper) if data.mapper != ct.MAPPER_ID_NONE else decl_homo_src
				homomorphic_src = instantiate_type(c, s1, mapper_id)
			}
			new_con = instantiate_type(c, data.constraint_type, mapper_id)
			if ct.store_kind(&c.store, new_con) == .Conditional {
				new_con = get_simplified_conditional_type(c, new_con)
			}
		}

		if !used_flattened {
			if data.decl != binder.NODE_REF_NONE && !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
				if data.mapper == ct.MAPPER_ID_NONE {
					if new_con == data.constraint_type &&
						(data.name_type == ct.TYPE_NONE || instantiate_type(c, data.name_type, mapper_id) == data.name_type) &&
						(data.template_type == ct.TYPE_NONE || instantiate_type(c, data.template_type, mapper_id) == data.template_type) {
						return type_id, false
					}
				} else {
					remapped, changed, handled := _remap_mapper_targets(c, data.mapper, mapper_id)
					if handled {
						if !changed && new_con == data.constraint_type {
							return type_id, false
						}
						flat_mapper = remapped
						used_flattened = true
					} else {
						flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
					}
				}
			} else if data.mapper != ct.MAPPER_ID_NONE {
				flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
			}
		}

		new_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
			decl            = data.decl,
			origin          = origin,
			type_param      = data.type_param,
			constraint_type = new_con,
			name_type       = data.name_type,
			template_type   = data.template_type,
			mapper          = flat_mapper,
			readonly_mod    = data.readonly_mod,
			optional_mod    = data.optional_mod,
			is_recursive    = data.is_recursive,
		})
		// For non-homomorphic mapped types (`Record<K, V>`) whose instantiated constraint is still
		// an instantiable `Type_Parameter` or `Index` (`keyof T`), keep `new_id` deferred directly
		// so `eval_mapped_type_or_defer` never records a spurious `mapped_homomorphic_src` entry!
		new_con_kind := ct.store_kind(&c.store, new_con)
		res: ct.Type_Id
		if is_reentrant_unpopulated {
			res = new_id
		} else if decl_homo_src == ct.TYPE_NONE && !decl_direct_keyof &&
			(new_con_kind == .Type_Parameter || new_con_kind == .Index) {
			res = new_id
		} else {
			res = eval_mapped_type_or_defer(c, new_id, homomorphic_src, direct_keyof)
		}
		if !is_reentrant_unpopulated {
			if use_canonical && _can_cache_canonical(c, hits_before, circ_before) {
				_canonical_inst_cache_put(&c.mapped_inst_cache, origin, arg_list, res)
			}
			if _can_steady_cache(c, hits_before) {
				_steady_pair_map_put(&c.generic_mapped_memo, u32(type_id), u32(mapper_id), res)
			}
		}
		return res, false

	case .Template_Literal:
		if cached, hit := _steady_pair_map_get(&c.template_literal_results, u32(type_id), u32(mapper_id)); hit {
			return cached, false
		}
		tpl := ct.store_template_literal(&c.store, type_id)
		if tpl == nil || len(tpl.types) == 0 {
			return type_id, false
		}
		hits_before := c.instantiation_limit_hits
		t_stack: [8]ct.Type_Id = ---
		t_copy, t_heap := _stack_or_heap_copy(tpl.types, t_stack[:], c.heap_alloc)
		defer if t_heap {
			delete(t_copy, c.heap_alloc)
		}
		texts_stack: [9]string = ---
		texts_copy, texts_heap := _stack_or_heap_copy(tpl.texts, texts_stack[:], c.heap_alloc)
		defer if texts_heap {
			delete(texts_copy, c.heap_alloc)
		}
		changed := false
		for t, i in t_copy {
			it := instantiate_type(c, t, mapper_id)
			if it != t {
				changed = true
			}
			t_copy[i] = it
		}
		if !changed {
			return type_id, false
		}
		res := eval_template_literal_type(c, texts_copy, t_copy)
		if _can_steady_cache(c, hits_before) {
			_steady_pair_map_put(&c.template_literal_results, u32(type_id), u32(mapper_id), res)
		}
		return res, false

	case .String_Mapping:
		sm := ct.store_string_mapping(&c.store, type_id)
		if sm == nil {
			return type_id, false
		}
		kind_sm := sm.kind
		orig_target := sm.target
		it := instantiate_type(c, orig_target, mapper_id)
		if it == orig_target {
			return type_id, false
		}
		return _eval_string_mapping(c, kind_sm, it), false

	case .Substitution:
		sub := ct.store_substitution(&c.store, type_id)
		if sub == nil {
			return type_id, false
		}
		orig_base := sub.base_type
		orig_con := sub.constraint
		is_ni := sub.is_no_infer
		ib := instantiate_type(c, orig_base, mapper_id)
		ic := instantiate_type(c, orig_con, mapper_id)
		if is_ni && !could_contain_type_variables(c, ib) {
			return ib, false
		}
		if ib == orig_base && ic == orig_con {
			return type_id, false
		}
		res, _ := ct.make_substitution_type(&c.store, ib, ic, is_ni)
		return res, false
	}
	return type_id, false
}

// Determine whether an uninstantiated origin Mapped type is declared homomorphic
// (`tsgo`'s `getModifiersTypeFromMappedType` / `getHomomorphicTypeVariable`):
//   1. Direct `keyof T` (`{ [P in keyof T]: ... }` or `origin.constraint_type == Index(T)`):
//      returns `(T, true)`.
//   2. Type parameter constrained to `keyof T` (`Pick<T, K extends keyof T>` / `Omit<T, K>`):
//      returns `(T, false)`.
//   3. Anything else (including `Record<K extends keyof any, V>`): returns `(TYPE_NONE, false)`.
@(private = "file", require_results)
_get_mapped_origin_homomorphic_info :: proc(
	c: ^Checker,
	origin_id: ct.Type_Id,
) -> (declared_src: ct.Type_Id, is_direct_keyof: bool) {
	omd := ct.store_mapped(&c.store, origin_id)
	if omd == nil {
		return ct.TYPE_NONE, false
	}
	orig_con := omd.constraint_type
	if idx_t := ct.store_index_type(&c.store, orig_con); idx_t != nil {
		return idx_t.target, true
	}
	if ct.store_kind(&c.store, orig_con) == .Type_Parameter {
		tp_h := ct.store_header(&c.store, orig_con)
		tp_sym := binder.get_canonical_symbol(c.pb, tp_h.symbol) if (tp_h != nil && tp_h.symbol != binder.SYMBOL_ID_NONE) else binder.SYMBOL_ID_NONE
		if _is_mapped_direct_rhs_of_alias_declaring_tparam(c, omd.decl, tp_sym) {
			if base_con := get_base_constraint_type(c, orig_con); base_con != ct.TYPE_NONE {
				if con_idx_t := ct.store_index_type(&c.store, base_con); con_idx_t != nil {
					return con_idx_t.target, false
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	// Check syntactic `keyof X` AST constraint in case `orig_con` was eagerly resolved.
	if _has_real_decl(omd.decl) {
		if f := binder.get_file(c.pb, omd.decl.file); f != nil && int(omd.decl.node) < len(f.nodes) {
			if mnode, is_m := f.nodes[omd.decl.node].(^ast.Ts_Mapped_Type); is_m && mnode != nil &&
				mnode.type_parameter != nil && mnode.type_parameter.constraint != nil {
				cnode := mnode.type_parameter.constraint
				for {
					if par, is_p := cnode.(^ast.Ts_Parenthesized_Type); is_p && par != nil && par.type_annotation != nil {
						cnode = par.type_annotation
						continue
					}
					break
				}
				if op, is_op := cnode.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
					saved_diags := c.diags
					c.diags = nil
					src_t := get_type_from_type_node(c, omd.decl.file, op.type_annotation)
					c.diags = saved_diags
					return src_t, true
				}
			}
		}
	}
	return ct.TYPE_NONE, false
}

// Return true iff `decl` (`Ts_Mapped_Type`) is the direct RHS (unwrapping parentheses) of a
// `Ts_Type_Alias_Declaration` that declares type parameter `tp_sym_id`.
// Matches TypeScript's `getModifiersTypeFromMappedType`: `{ [P in K]: ... }` where `K extends keyof T`
// is ONLY homomorphic when it is the direct body of the type alias declaring `K` (`Pick<T, K>`),
// NOT when nested inside an intersection or other type (`WithRequired<T, K> = T & { [_ in K]: {} }`).
@(private = "package", require_results)
_is_mapped_direct_rhs_of_alias_declaring_tparam :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	tp_sym_id: binder.Symbol_Id,
) -> bool {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE || tp_sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.parents) {
		return false
	}
	cur := f.parents[decl.node]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 16; steps += 1 {
		#partial switch p in f.nodes[cur] {
		case ^ast.Ts_Parenthesized_Type:
			if int(cur) >= len(f.parents) {
				return false
			}
			cur = f.parents[cur]
			continue
		case ^ast.Ts_Type_Alias_Declaration:
			if p == nil || p.type_parameters == nil {
				return false
			}
			for &tp in p.type_parameters.params {
				if binder.get_canonical_symbol(c.pb, _node_symbol(c, decl.file, tp.id)) == tp_sym_id {
					return true
				}
			}
			return false
		case:
			return false
		}
	}
	return false
}

// =============================================================================
// Wave B Boundary Re-Flattening (`get_outer_type_params` + Conservative Ref Check)
// =============================================================================

@(private = "file")
_append_unique_tp :: #force_inline proc(out: ^[dynamic]ct.Type_Id, tp: ct.Type_Id) {
	if tp == ct.TYPE_NONE {
		return
	}
	for existing in out {
		if existing == tp {
			return
		}
	}
	_, _ = append(out, tp)
}

@(private = "file")
_collect_decl_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
	out: ^[dynamic]ct.Type_Id,
) {
	if tp_decl == nil {
		return
	}
	for &p in tp_decl.params {
		tp_id: ct.Type_Id
		if c.resolving_type_alias_depth > 0 {
			tp_id, _ = _get_or_make_type_param_shell(c, file_id, &p)
		} else {
			tp_id = _get_or_make_type_param(c, file_id, &p)
		}
		_append_unique_tp(out, tp_id)
	}
}

// Return true iff `decl` points to a real non-root AST declaration (excludes both
// `NODE_REF_NONE` and zero-initialized `Node_Ref{0, 0}` on synthetic types/signatures).
@(private = "package", require_results)
_has_real_decl :: #force_inline proc "contextless" (decl: binder.Node_Ref) -> bool {
	return decl.file != binder.FILE_ID_NONE && decl.node != syntax.NODE_ID_NONE && decl.node != 0
}

// Collect all enclosing generic type parameters (and optionally enclosing class/interface
// hierarchy `this_type` parameters) visible at `decl`.
@(private = "package", require_results)
get_outer_type_params :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	out: ^[dynamic]ct.Type_Id,
	include_this_types: bool = true,
) -> bool {
	if c == nil || !_has_real_decl(decl) {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.parents) || int(decl.node) >= len(f.nodes) {
		return false
	}
	cur := f.parents[decl.node]
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 256; step += 1 {
		#partial switch n in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Interface_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
				if include_this_types && int(cur) < len(f.node_symbol) {
					sym := f.node_symbol[cur]
					if sym != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym)
						if int(canon) < len(c.declared_types) && c.declared_types[canon] != ct.TYPE_NONE {
							this_tps: [dynamic; 32]ct.Type_Id
							_collect_hierarchy_this_types_wide(c, c.declared_types[canon], &this_tps)
							for ttp in this_tps {
								_append_unique_tp(out, ttp)
							}
						} else if c.cur_this_type != ct.TYPE_NONE {
							_append_unique_tp(out, c.cur_this_type)
						}
					}
				}
			}
		case ^ast.Class_Node:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
				if include_this_types {
					collected := false
					if int(cur) < len(f.node_symbol) {
						sym := f.node_symbol[cur]
						if sym != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, sym)
							if int(canon) < len(c.declared_types) && c.declared_types[canon] != ct.TYPE_NONE {
								this_tps: [dynamic; 32]ct.Type_Id
								_collect_hierarchy_this_types_wide(c, c.declared_types[canon], &this_tps)
								for ttp in this_tps {
									_append_unique_tp(out, ttp)
									collected = true
								}
							}
						}
					}
					if !collected && c.cur_this_type != ct.TYPE_NONE {
						_append_unique_tp(out, c.cur_this_type)
					}
				}
			}
		case ^ast.Function_Node:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Arrow_Function_Expr:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Method_Definition:
			if n != nil && n.value != nil {
				_collect_decl_tparams(c, decl.file, n.value.type_parameters, out)
			}
		case ^ast.Ts_Method_Signature:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Call_Signature_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Construct_Signature_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Function_Type:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Constructor_Type:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Mapped_Type:
			if n != nil && n.type_parameter != nil {
				tp_id := _get_or_make_type_param(c, decl.file, n.type_parameter)
				_append_unique_tp(out, tp_id)
			}
		case ^ast.Ts_Conditional_Type:
			if n != nil && n.extends_type != nil {
				inf_buf, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
				_collect_infer_params_from_ast(c, decl.file, n.extends_type, &inf_buf)
				for ip in inf_buf {
					_append_unique_tp(out, ip)
				}
				delete(inf_buf)
			}
		}
		cur = f.parents[cur]
	}
	return true
}

@(private = "file")
_Tp_Ref_Walk_State :: struct {
	tp_name: string,
	is_this: bool,
	found:   bool,
}

@(private = "file")
_tp_ref_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Tp_Ref_Walk_State)(ctx.user_data)
	if st.found {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Ts_This_Type:
		if st.is_this {
			st.found = true
			return .Stop
		}
		return .Skip_Children
	case ^ast.This_Expr:
		if st.is_this {
			st.found = true
			return .Stop
		}
		return .Skip_Children
	case ^ast.Ts_Type_Reference:
		if n != nil && !st.is_this && n.qualified == nil && n.type_arguments == nil && n.ident.name == st.tp_name {
			st.found = true
			return .Stop
		}
	case ^ast.Ts_Type_Query:
		// Strictly conservative on `typeof ...` queries.
		st.found = true
		return .Stop
	case ^ast.Method_Definition:
		if n != nil && n.value != nil {
			if n.value.return_type == nil && n.value.body != nil {
				st.found = true
				return .Stop
			}
			// Annotated method: inspect signature parts only, skipping body statements.
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.value.type_parameters != nil {
				ast.walk_node(n.value.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.value.this_param != nil {
				ast.walk_node(n.value.this_param, &sub_v, ctx)
			}
			if !st.found && n.value.params != nil {
				ast.walk_node(n.value.params, &sub_v, ctx)
			}
			if !st.found && n.value.return_type != nil {
				ast.walk_ts_type(n.value.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Function_Node:
		if n != nil {
			if n.return_type == nil && n.body != nil {
				st.found = true
				return .Stop
			}
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.type_parameters != nil {
				ast.walk_node(n.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.this_param != nil {
				ast.walk_node(n.this_param, &sub_v, ctx)
			}
			if !st.found && n.params != nil {
				ast.walk_node(n.params, &sub_v, ctx)
			}
			if !st.found && n.return_type != nil {
				ast.walk_ts_type(n.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Arrow_Function_Expr:
		if n != nil {
			if n.return_type == nil {
				st.found = true
				return .Stop
			}
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.type_parameters != nil {
				ast.walk_node(n.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.params != nil {
				ast.walk_node(n.params, &sub_v, ctx)
			}
			if !st.found && n.return_type != nil {
				ast.walk_ts_type(n.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Block_Stmt, ^ast.Function_Body:
		// Intervening block statements are conservatively assumed to possibly reference any outer param.
		st.found = true
		return .Stop
	}
	return .Continue
}

@(private = "file", require_results)
_node_possibly_refs_param :: proc(
	c: ^Checker,
	node: ast.Ast_Node,
	tp_name: string,
	is_this: bool,
) -> bool {
	if node == nil {
		return false
	}
	state := _Tp_Ref_Walk_State{
		tp_name = tp_name,
		is_this = is_this,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	clear(&wctx.inline_ancestors)
	clear(&wctx.overflow_ancestors)
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	v := ast.Visitor{enter_node = _tp_ref_enter_node}
	ast.walk_node(node, &v, wctx)
	return state.found
}

@(private = "file", require_results)
_ts_type_possibly_refs_param :: proc(
	c: ^Checker,
	tn: ast.Ts_Type,
	tp_name: string,
	is_this: bool,
) -> bool {
	if tn == nil {
		return false
	}
	state := _Tp_Ref_Walk_State{
		tp_name = tp_name,
		is_this = is_this,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	clear(&wctx.inline_ancestors)
	clear(&wctx.overflow_ancestors)
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	v := ast.Visitor{enter_node = _tp_ref_enter_node}
	ast.walk_ts_type(tn, &v, wctx)
	return state.found
}

// Strictly conservative check mirroring tsgo's `isTypeParameterPossiblyReferenced`:
// returns `true` on any ambiguity (`typeof`, `this`, unannotated method bodies,
// intervening blocks, conditional `extends` clauses, multi-decl params, synthetic params).
@(private = "package", require_results)
is_type_param_possibly_referenced :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	if c == nil || tp_id == ct.TYPE_NONE || !_has_real_decl(decl) {
		return true
	}
	tpd := ct.store_type_param(&c.store, tp_id)
	if tpd == nil || tpd.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tpd.symbol))
	if sym == nil || binder.symbol_decl_count(c.pb, sym) != 1 {
		return true
	}
	tp_decl := binder.symbol_first_decl(sym)
	if tp_decl.file != decl.file {
		return true
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) || int(tp_decl.node) >= len(f.parents) {
		return true
	}

	tp_name := atom_str(c, sym.name)
	is_this := tpd.is_this_type

	container := tp_decl.node
	if !is_this {
		container = f.parents[tp_decl.node]
		if container != syntax.NODE_ID_NONE && int(container) < len(f.nodes) {
			if _, is_tpd := f.nodes[container].(^ast.Ts_Type_Parameter_Declaration); is_tpd {
				container = f.parents[container]
			}
		}
	}

	// Walk from `decl.node` up to `container`: bail true on missing container,
	// intervening statement blocks, or enclosing conditional `extends` clauses referencing `tp`.
	cur := decl.node
	reached := false
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 256; step += 1 {
		if cur == container {
			reached = true
			break
		}
		if cur != decl.node {
			#partial switch n in f.nodes[cur] {
			case ^ast.Block_Stmt, ^ast.Function_Body:
				return true
			case ^ast.Ts_Conditional_Type:
				if n != nil && _ts_type_possibly_refs_param(c, n.extends_type, tp_name, is_this) {
					return true
				}
			}
		}
		cur = f.parents[cur]
	}
	if !reached {
		return true
	}

	return _node_possibly_refs_param(c, f.nodes[decl.node], tp_name, is_this)
}

// Collect any source `Type_Id` bound in `mapper_id` into a stack/heap buffer.
@(private = "file")
_collect_mapper_source_params_buf :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	stack_buf: ^[32]ct.Type_Id,
	stack_len: ^int,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	depth: int = 0,
) {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
	case .Simple:
		_push_unique_param_buf(c.heap_alloc, stack_buf, stack_len, heap_buf, use_heap, ct.Type_Id(m.a))
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		for s in srcs {
			_push_unique_param_buf(c.heap_alloc, stack_buf, stack_len, heap_buf, use_heap, s)
		}
	case .Merged, .Composite:
		_collect_mapper_source_params_buf(c, ct.Mapper_Id(m.a), stack_buf, stack_len, heap_buf, use_heap, depth + 1)
		_collect_mapper_source_params_buf(c, ct.Mapper_Id(m.b), stack_buf, stack_len, heap_buf, use_heap, depth + 1)
	}
}

@(private = "file")
_push_unique_param_buf :: proc(
	alloc: mem.Allocator,
	stack_buf: ^[32]ct.Type_Id,
	stack_len: ^int,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	tp: ct.Type_Id,
) {
	if tp == ct.TYPE_NONE {
		return
	}
	if !use_heap^ {
		for i in 0 ..< stack_len^ {
			if stack_buf[i] == tp {
				return
			}
		}
		if stack_len^ < len(stack_buf^) {
			stack_buf[stack_len^] = tp
			stack_len^ += 1
			return
		}
		hb, err := make([dynamic]ct.Type_Id, stack_len^, 64, alloc)
		if err != nil {
			return
		}
		copy(hb[:], stack_buf[:stack_len^])
		heap_buf^ = hb
		use_heap^ = true
	} else {
		for existing in heap_buf^ {
			if existing == tp {
				return
			}
		}
	}
	_, _ = append(heap_buf, tp)
}

// Compute (and cache per AST `decl`) the list of referenced outer type parameters
// (including enclosing class/interface hierarchy `this_type`s).
@(private = "file", require_results)
_get_cached_referenced_outer_params :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (ct.Type_List_Id, bool) {
	if !_has_real_decl(decl) {
		return ct.TYPE_LIST_NONE, false
	}
	cache_a := u32(decl.file) + 1
	cache_b := u32(decl.node)
	if cached, hit := _steady_pair_map_get(&c.outer_params_cache, cache_a, cache_b); hit {
		return ct.Type_List_Id(u32(cached) - 1), true
	}

	raw_outer, r_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if r_err != nil {
		return ct.TYPE_LIST_NONE, false
	}
	defer delete(raw_outer)

	if !get_outer_type_params(c, decl, &raw_outer, include_this_types = true) {
		return ct.TYPE_LIST_NONE, false
	}

	kept_slice := raw_outer[:]
	kept_stack: [32]ct.Type_Id = ---
	kept_len := 0
	kept_heap: [dynamic]ct.Type_Id
	use_kept_heap := false
	defer if use_kept_heap {
		delete(kept_heap)
	}

	has_this_tp := false
	for tp in raw_outer {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_this_type {
			has_this_tp = true
		}
	}

	// Fast path: 0 or 1 outer type param needs zero AST walk (100% conservative & sound:
	// `instantiate_type` already proved `could_contain_type_variables == true`).
	if len(raw_outer) >= 2 {
		for tp in raw_outer {
			if is_type_param_possibly_referenced(c, tp, decl) {
				_push_unique_param_buf(c.heap_alloc, &kept_stack, &kept_len, &kept_heap, &use_kept_heap, tp)
			}
		}
		kept_slice = kept_heap[:] if use_kept_heap else kept_stack[:kept_len]
	}
	list_id, l_err := ct.intern_type_list(&c.store, kept_slice)
	if l_err != nil {
		return ct.TYPE_LIST_NONE, false
	}

	// Only cache when no enclosing class/interface hierarchy is still resolving base types.
	can_cache_decl := !has_this_tp || (c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0)
	if can_cache_decl {
		_steady_pair_map_put(&c.outer_params_cache, cache_a, cache_b, ct.Type_Id(u32(list_id) + 1))
	}
	return list_id, true
}

// Flatten `(inner_mapper, outer_mapper)` at AST boundary `decl` onto referenced outer
// type parameters (plus optional `own_params` for signatures).
// Zero heap allocations on the common path (`<= 16` params) via `outer_params_cache`!
@(private = "file", require_results)
_flatten_boundary_mapper :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	inner_mapper: ct.Mapper_Id,
	outer_mapper: ct.Mapper_Id,
	own_params: []ct.Type_Id,
	canon_cache: ^Canonical_Inst_Cache = nil,
	cache_origin: ct.Type_Id = ct.TYPE_NONE,
	need_unchanged_args: bool = false,
) -> (arg_list: ct.Type_List_Id, flat_mapper: ct.Mapper_Id, cached_res: ct.Type_Id, changed: bool, can_use_canonical: bool, ok: bool) {
	// Guard against nested eager boundary-flattening cascades (e.g. 14^k instantiation explosion
	// on deeply parameterized state machines): allow depth 2 for low-arity mappers (`zod-v4` `v3`,
	// `type-fest`), while bailing at depth 2 for high-arity mappers (`>= 6` params) so callers fall
	// back to O(1) lazy `ct.combine_mappers`.
	if c.flatten_mapper_depth >= 3 || c.instantiation_depth >= 12 {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}
	c.flatten_mapper_depth += 1
	defer c.flatten_mapper_depth -= 1

	outer_list, outer_ok := _get_cached_referenced_outer_params(c, decl)
	if !outer_ok {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}

	outer_slice := ct.store_type_list(&c.store, outer_list)
	if c.flatten_mapper_depth >= 3 && (len(outer_slice) >= 6 || len(own_params) >= 6) {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}

	params_stack: [32]ct.Type_Id = ---
	params_len := 0
	params_heap: [dynamic]ct.Type_Id
	use_params_heap := false
	defer if use_params_heap {
		delete(params_heap)
	}

	// Fast path (Perf-6): `outer_slice` from `_get_cached_referenced_outer_params` is already
	// deduplicated — avoid O(N^2) `_push_unique_param_buf` completely when `own_params` is empty
	// and `inner_mapper == NONE`, and bulk-copy `outer_slice` in O(N) otherwise.
	params: []ct.Type_Id
	canon_count: int
	if len(own_params) == 0 && inner_mapper == ct.MAPPER_ID_NONE {
		params = outer_slice
		canon_count = len(outer_slice)
	} else {
		if len(outer_slice) <= len(params_stack) {
			copy(params_stack[:len(outer_slice)], outer_slice)
			params_len = len(outer_slice)
		} else {
			hb, hb_err := make([dynamic]ct.Type_Id, len(outer_slice), max(len(outer_slice) + len(own_params), 64), c.heap_alloc)
			if hb_err != nil {
				return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
			}
			copy(hb[:], outer_slice)
			params_heap = hb
			use_params_heap = true
		}
		for tp in own_params {
			_push_unique_param_buf(c.heap_alloc, &params_stack, &params_len, &params_heap, &use_params_heap, tp)
		}
		canon_count = len(params_heap) if use_params_heap else params_len
		// Preserve any extra/synthetic source params already bound in `inner_mapper`.
		if inner_mapper != ct.MAPPER_ID_NONE {
			_collect_mapper_source_params_buf(c, inner_mapper, &params_stack, &params_len, &params_heap, &use_params_heap)
		}
		params = params_heap[:] if use_params_heap else params_stack[:params_len]
	}
	has_extra := len(params) > canon_count

	n := len(params)
	if n == 0 {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, true, true
	}

	args_stack: [32]ct.Type_Id = ---
	args, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n, c.heap_alloc)
	if len(args) != n {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}
	defer if args_heap {
		delete(args, c.heap_alloc)
	}

	outer_m := ct.store_mapper(&c.store, outer_mapper)
	outer_m_kind := outer_m.kind if outer_m != nil else ct.Mapper_Kind.Identity
	outer_m_a := outer_m.a if outer_m != nil else 0
	outer_m_b := outer_m.b if outer_m != nil else 0

	any_changed := false
	non_id_count := 0
	if inner_mapper == ct.MAPPER_ID_NONE && outer_m != nil {
		#partial switch outer_m_kind {
		case .Identity:
			for p, i in params {
				args[i] = p
			}
		case .Simple:
			src_tp := ct.Type_Id(outer_m_a)
			tgt_tp := ct.Type_Id(outer_m_b)
			for p, i in params {
				mapped_t := tgt_tp if p == src_tp else p
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		case .Array:
			o_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(outer_m_a))
			o_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(outer_m_b))
			for p, i in params {
				mapped_t := p
				for os, oi in o_srcs {
					if os == p {
						mapped_t = o_tgts[oi] if oi < len(o_tgts) else ct.TYPE_ANY
						break
					}
				}
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		case:
			for p, i in params {
				mapped_t := _apply_mapper_to_type_param(c, p, outer_mapper)
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		}
	} else {
		for p, i in params {
			prev_t := p
			mapped_t: ct.Type_Id
			if inner_mapper != ct.MAPPER_ID_NONE {
				if t1, bound := _apply_mapper_lookup(c, p, inner_mapper, 0); bound {
					prev_t = t1
					if _mapper_affects_type(c, t1, outer_mapper) {
						mapped_t = instantiate_type(c, t1, outer_mapper)
					} else {
						mapped_t = t1
					}
				} else {
					mapped_t = _apply_mapper_to_type_param(c, p, outer_mapper)
				}
			} else {
				mapped_t = _apply_mapper_to_type_param(c, p, outer_mapper)
			}
			args[i] = mapped_t
			if mapped_t != prev_t {
				any_changed = true
			}
			if mapped_t != p {
				non_id_count += 1
			}
		}
	}

	can_canon := !has_extra
	if !any_changed && !need_unchanged_args {
		return ct.TYPE_LIST_NONE, inner_mapper, ct.TYPE_NONE, false, can_canon, true
	}

	al := ct.TYPE_LIST_NONE
	if can_canon {
		al_res, al_err := ct.intern_type_list(&c.store, args[:canon_count])
		if al_err == nil {
			al = al_res
		} else {
			can_canon = false
		}
	}

	if !any_changed {
		return al, inner_mapper, ct.TYPE_NONE, false, can_canon, true
	}

	// Probe caller's canonical cache BEFORE allocating `flat_mapper` (`_intern_mapper` + 2x `intern_type_list`).
	if can_canon && canon_cache != nil && cache_origin != ct.TYPE_NONE {
		if cached, hit := _canonical_inst_cache_get(canon_cache, cache_origin, al); hit {
			return al, ct.MAPPER_ID_NONE, cached, true, true, true
		}
	}

	// Construct depth-1 flat mapper containing only non-identity bindings (so `Array` collapses to
	// `Simple` or `MAPPER_ID_NONE` whenever possible!).
	fm := ct.MAPPER_ID_NONE
	if non_id_count == 1 {
		for p, i in params {
			if args[i] != p {
				if outer_m_kind == .Simple && ct.Type_Id(outer_m_a) == p && ct.Type_Id(outer_m_b) == args[i] {
					fm = outer_mapper
				} else {
					fm, _ = ct.make_simple_mapper(&c.store, p, args[i])
				}
				break
			}
		}
	} else if non_id_count > 1 {
		if non_id_count == canon_count && !has_extra && len(own_params) == 0 &&
			outer_m_kind == .Array && ct.Type_List_Id(outer_m_a) == outer_list && ct.Type_List_Id(outer_m_b) == al {
			fm = outer_mapper
		} else {
			f_srcs_stack: [32]ct.Type_Id = ---
			f_tgts_stack: [32]ct.Type_Id = ---
			f_srcs, fs_heap := _stack_or_heap_alloc(ct.Type_Id, f_srcs_stack[:], non_id_count, c.heap_alloc)
			f_tgts, ft_heap := _stack_or_heap_alloc(ct.Type_Id, f_tgts_stack[:], non_id_count, c.heap_alloc)
			defer {
				if fs_heap {
					delete(f_srcs, c.heap_alloc)
				}
				if ft_heap {
					delete(f_tgts, c.heap_alloc)
				}
			}
			if len(f_srcs) == non_id_count && len(f_tgts) == non_id_count {
				wi := 0
				for p, i in params {
					if args[i] != p {
						f_srcs[wi] = p
						f_tgts[wi] = args[i]
						wi += 1
					}
				}
				fm, _ = ct.make_array_mapper(&c.store, f_srcs, f_tgts)
			}
		}
	}

	return al, fm, ct.TYPE_NONE, true, can_canon, true
}

// Return true iff any source `Type_Parameter` in `mapper_id` belongs to a lexical scope
// that encloses `decl` (or cannot be proven disjoint from `decl`).
// Because TypeScript is strictly lexically scoped, a deferred conditional or mapped AST node
// at `decl` can ONLY directly reference type parameters whose declaring scope encloses `decl`.
@(private = "file", require_results)
_mapper_sources_enclose_decl :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	mapper_id: ct.Mapper_Id,
	depth: int,
) -> bool {
	if !_has_real_decl(decl) || mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return true
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return true
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_param_encloses_decl(c, ct.Type_Id(m.a), decl)
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		for src in srcs {
			if _type_param_encloses_decl(c, src, decl) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_sources_enclose_decl(c, decl, ct.Mapper_Id(m.a), depth + 1) ||
			_mapper_sources_enclose_decl(c, decl, ct.Mapper_Id(m.b), depth + 1)
	}
	return true
}

@(private = "file", require_results)
_type_param_encloses_decl :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	tpd := ct.store_type_param(&c.store, tp_id)
	if tpd == nil || tpd.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tpd.symbol))
	if sym == nil || !binder.symbol_has_decls(sym) {
		return true
	}
	decl_file := binder.get_file(c.pb, decl.file)
	if decl_file == nil || int(decl.node) >= len(decl_file.nodes) {
		return true
	}
	// For `this` type params, `tpd.symbol` is the enclosing class/interface symbol itself.
	if tpd.is_this_type {
		decl_span := ast.node_span(decl_file.nodes[decl.node])
		it := binder.symbol_decl_iter(c.pb, sym)
		for dref in binder.symbol_decl_next(&it) {
			if dref.file != decl.file {
				continue
			}
			if int(dref.node) >= len(decl_file.nodes) {
				return true
			}
			p_span := ast.node_span(decl_file.nodes[dref.node])
			if p_span.start <= decl_span.start && decl_span.end <= p_span.end {
				return true
			}
		}
		return false
	}
	// Regular type parameters: `dref` is the `Ts_Type_Parameter` AST node, whose `node_scope`
	// is the lexical scope owning that type parameter. `decl` can only reference `tp_id` if
	// `tp_scope` lies on `decl`'s lexical scope ancestor chain (same file + ancestor scope).
	if int(decl.node) >= len(decl_file.node_scope) {
		return true
	}
	decl_scope := decl_file.node_scope[decl.node]
	it := binder.symbol_decl_iter(c.pb, sym)
	for dref in binder.symbol_decl_next(&it) {
		if dref.file != decl.file {
			continue
		}
		if int(dref.node) >= len(decl_file.node_scope) {
			return true
		}
		tp_scope := decl_file.node_scope[dref.node]
		if tp_scope == 0 {
			return true
		}
		cur := decl_scope
		for step := 0; cur != 0 && int(cur) < len(decl_file.scopes) && step < 128; step += 1 {
			if cur == tp_scope {
				return true
			}
			cur = decl_file.scopes[cur].parent
		}
	}
	return false
}

// Instantiate the target types of a flat `inner_mapper` under `outer_mapper`.
// Returns `(new_mapper, changed, handled)`: when `handled && !changed`, composing
// `inner_mapper` with `outer_mapper` is a guaranteed no-op for closed deferred types!
@(private = "file", require_results)
_remap_mapper_targets :: proc(
	c: ^Checker,
	inner_mapper: ct.Mapper_Id,
	outer_mapper: ct.Mapper_Id,
	depth: int = 0,
) -> (ct.Mapper_Id, bool, bool) {
	if inner_mapper == ct.MAPPER_ID_NONE || depth >= 16 || c.flatten_mapper_depth >= 3 || c.instantiation_depth >= 12 {
		return inner_mapper, false, false
	}
	if depth == 0 {
		c.flatten_mapper_depth += 1
	}
	defer if depth == 0 {
		c.flatten_mapper_depth -= 1
	}
	m_ptr := ct.store_mapper(&c.store, inner_mapper)
	if m_ptr == nil {
		return inner_mapper, false, false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return inner_mapper, false, true
	case .Simple:
		src := ct.Type_Id(m.a)
		tgt := ct.Type_Id(m.b)
		if !_mapper_affects_type(c, tgt, outer_mapper) {
			return inner_mapper, false, true
		}
		nt := instantiate_type(c, tgt, outer_mapper)
		if nt == tgt {
			return inner_mapper, false, true
		}
		nm, err := ct.make_simple_mapper(&c.store, src, nt)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Array:
		m_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		if c.flatten_mapper_depth >= 2 && len(m_srcs) >= 6 {
			return inner_mapper, false, false
		}
		m_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		srcs_stack: [8]ct.Type_Id = ---
		tgts_stack: [8]ct.Type_Id = ---
		srcs, srcs_heap := _stack_or_heap_copy(m_srcs, srcs_stack[:], c.heap_alloc)
		tgts, tgts_heap := _stack_or_heap_copy(m_tgts, tgts_stack[:], c.heap_alloc)
		defer {
			if srcs_heap {
				delete(srcs, c.heap_alloc)
			}
			if tgts_heap {
				delete(tgts, c.heap_alloc)
			}
		}
		if len(srcs) != len(m_srcs) || len(tgts) != len(m_tgts) {
			return inner_mapper, false, false
		}
		changed := false
		for &t in tgts {
			if !_mapper_affects_type(c, t, outer_mapper) {
				continue
			}
			nt := instantiate_type(c, t, outer_mapper)
			if nt != t {
				t = nt
				changed = true
			}
		}
		if !changed {
			return inner_mapper, false, true
		}
		nm, err := ct.make_array_mapper(&c.store, srcs, tgts)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		nm1, ch1, ok1 := _remap_mapper_targets(c, m1, outer_mapper, depth + 1)
		if !ok1 {
			return inner_mapper, false, false
		}
		nm2, ch2, ok2 := _remap_mapper_targets(c, m2, outer_mapper, depth + 1)
		if !ok2 {
			return inner_mapper, false, false
		}
		if !ch1 && !ch2 {
			return inner_mapper, false, true
		}
		nm, err := ct.merge_mappers(&c.store, nm1, nm2)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Composite:
		return inner_mapper, false, false
	}
	return inner_mapper, false, false
}

// Resolve a Type_Parameter through any composable mapper (Simple, Array, Merged, Composite),
// properly instantiating composite results (e.g. `T -> U[]` followed by `U -> number` => `number[]`).
@(private = "package", require_results)
_apply_mapper_to_type_param :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int = 0,
) -> ct.Type_Id {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 64 {
		return tp_id
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return tp_id
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return tp_id
	case .Simple:
		if tp_id == ct.Type_Id(m.a) {
			return ct.Type_Id(m.b)
		}
		return tp_id
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, i in srcs {
			if src == tp_id {
				return tgts[i] if i < len(tgts) else ct.TYPE_ANY
			}
		}
		return tp_id
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return t1
		}
		return _apply_mapper_to_type_param(c, tp_id, m2, depth + 1)
	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return instantiate_type(c, t1, m2)
		}
		return _apply_mapper_to_type_param(c, tp_id, m2, depth + 1)
	}
	return tp_id
}

@(private = "file", require_results)
_apply_mapper_lookup :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 64 {
		return ct.TYPE_NONE, false
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return ct.TYPE_NONE, false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return ct.TYPE_NONE, false
	case .Simple:
		if tp_id == ct.Type_Id(m.a) {
			return ct.Type_Id(m.b), true
		}
		return ct.TYPE_NONE, false
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, i in srcs {
			if src == tp_id {
				return (tgts[i] if i < len(tgts) else ct.TYPE_ANY), true
			}
		}
		return ct.TYPE_NONE, false
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return t1, true
		}
		return _apply_mapper_lookup(c, tp_id, m2, depth + 1)
	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return instantiate_type(c, t1, m2), true
		}
		return _apply_mapper_lookup(c, tp_id, m2, depth + 1)
	}
	return ct.TYPE_NONE, false
}

@(private = "package", require_results)
_is_local_class_symbol :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	if sym == nil || sym.name == str.ATOM_NONE {
		return true
	}
	ref := sym.value_declaration if sym.value_declaration != binder.NODE_REF_NONE else sym.first_decl
	if ref == binder.NODE_REF_NONE {
		return false
	}
	f := binder.get_file(c.pb, ref.file)
	if f == nil || int(ref.node) >= len(f.nodes) {
		return false
	}
	if cls, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cls != nil && cls.kind == .Expression {
		return true
	}
	if int(ref.node) < len(f.parents) {
		cur := f.parents[ref.node]
		for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 64; step += 1 {
			#partial switch _ in f.nodes[cur] {
			case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Method_Definition, ^ast.Class_Node:
				return true
			}
			cur = f.parents[cur]
		}
	}
	return false
}

@(private = "package", require_results)
_is_local_class_object :: proc(c: ^Checker, h: ^ct.Type_Header) -> bool {
	if h == nil || (.Class not_in h.object_flags) {
		return false
	}
	if (.Anonymous in h.object_flags) || h.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	return _is_local_class_symbol(c, binder.get_symbol(c.pb, h.symbol))
}

@(private = "file", require_results)
_instantiate_object_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	h := ct.store_header(&c.store, type_id)
	obj := ct.store_object(&c.store, type_id)
	if h == nil || obj == nil {
		return type_id, false
	}

	// Generic type reference `Foo<T, U>` -> instantiate its type arguments and intern via `make_type_reference`!
	// Uses lazy deferred shell allocation on cycle detection so non-cyclic refs stay 100% canonically interned
	// with zero extra allocation, while recursive generic refs (e.g. `type Tree<T> = T | Tree<T>[] | Promise<Tree<T>>`)
	// instantiate in O(N) with exact cyclic structure.
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		obj_type_args := ct.object_type_args(&c.store, obj)
		if len(obj_type_args) > 0 {
			if obj_type_args[0] == ct.TYPE_NONE && (len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0) {
				if pend, found := _find_pending_deferred_entry(c, type_id); found &&
					(pend.kind == .Array_Type || pend.kind == .Type_Ref_Args || pend.kind == .Instantiated_Ref) {
					root_src := type_id
					eff_mapper := mapper_id
					if pend.kind == .Instantiated_Ref && pend.src_type != ct.TYPE_NONE {
						root_src = pend.src_type
						eff_mapper = _compose_flat_mapper(c, pend.mapper, mapper_id)
					} else {
						eff_mapper = _compose_flat_mapper(c, ct.MAPPER_ID_NONE, mapper_id)
					}
					if eff_mapper == ct.MAPPER_ID_NONE {
						return root_src, true
					}
					if src_obj := ct.store_object(&c.store, root_src); src_obj != nil {
						src_args := ct.object_type_args(&c.store, src_obj)
						if len(src_args) > 0 && src_args[0] != ct.TYPE_NONE {
							return instantiate_type(c, root_src, eff_mapper), true
						}
					}
					if existing, ex_ok := _find_pending_instantiated_entry(c, .Instantiated_Ref, root_src, eff_mapper); ex_ok {
						return existing, true
					}
					target := obj.target
					arity := len(obj_type_args)
					shell, s_err := ct.make_deferred_type_reference(&c.store, target, arity)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
						type_id  = shell,
						kind     = .Instantiated_Ref,
						src_type = root_src,
						mapper   = eff_mapper,
					})
					return shell, true
				}
			}
			target := obj.target
			arity := len(obj_type_args)
			for &entry in c.instantiating_objects {
				if entry.src == type_id && entry.mapper == mapper_id {
					if entry.dst == ct.TYPE_NONE {
						shell, s_err := ct.make_deferred_type_reference(&c.store, target, arity)
						if s_err != nil {
							return ct.TYPE_ERROR, true
						}
						entry.dst = shell
						c.unpopulated_inst_shells += 1
					}
					return entry.dst, true
				}
			}

			args_stack: [8]ct.Type_Id = ---
			args, args_heap := _stack_or_heap_copy(obj_type_args, args_stack[:], c.heap_alloc)
			defer if args_heap {
				delete(args, c.heap_alloc)
			}

			_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})
			changed := false
			hits_before := c.instantiation_limit_hits
			aborted := false
			for a, i in args {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ia := instantiate_type(c, a, mapper_id)
				if ia != a {
					changed = true
				}
				args[i] = ia
			}
			popped := pop(&c.instantiating_objects)
			if aborted {
				if popped.dst != ct.TYPE_NONE {
					c.unpopulated_inst_shells -= 1
				}
				return ct.TYPE_ERROR, false
			}
			if popped.dst != ct.TYPE_NONE {
				_ = ct.object_set_type_args(&c.store, popped.dst, args)
				c.unpopulated_inst_shells -= 1
				return popped.dst, false
			}
			if !changed {
				return type_id, false
			}
			res, _ := ct.make_type_reference(&c.store, target, args)
			return res, false
		}
	}

	// Nominal class/interface: non-generic top-level class/interface has no free type params;
	// generic (`this` on `Array<T>`, `Map<K, V>`, etc.) maps cleanly to an interned `Type_Reference`!
	// Local/anonymous class expressions inside generic functions (`function foo<T>(x = class { prop!: T })`)
	// may capture outer type parameters even with 0 own type params, so let them instantiate members.
	if (.Class in h.object_flags) || (.Interface in h.object_flags) {
		obj_tparams := ct.object_type_params(&c.store, obj)
		if len(obj_tparams) == 0 {
			if !_is_local_class_object(c, h) {
				return type_id, false
			}
		} else {
			tp_stack: [8]ct.Type_Id = ---
			tparams, tp_heap := _stack_or_heap_copy(obj_tparams, tp_stack[:], c.heap_alloc)
			defer if tp_heap {
				delete(tparams, c.heap_alloc)
			}
			changed := false
			for tp, i in tparams {
				mapped := _apply_mapper_to_type_param(c, tp, mapper_id)
				if mapped != tp {
					tparams[i] = mapped
					changed = true
				}
			}
			if !changed {
				return type_id, false
			}
			res, _ := ct.make_type_reference(&c.store, type_id, tparams)
			return res, false
		}
	}

	// Anonymous object / function / type literal: lazy deferred shell matching `tsgo`
	// `instantiateAnonymousType` (`checker.go:22572-22595`), deferring member & signature
	// instantiation until accessed so recursive generic type aliases with generic fluent
	// overloads (e.g. Vitest `TestAPI<ExtraContext>.extend` / `.override`) never eagerly
	// blow up exponentially or observe half-populated cyclic targets!
	if type_id == ct.TYPE_EMPTY_OBJECT {
		return type_id, false
	}
	if (.Anonymous in h.object_flags) && (.Class not_in h.object_flags) && (.Interface not_in h.object_flags) &&
		(.Reference not_in h.object_flags) && (.Is_Constructor_Type not_in h.object_flags) {
		if (.Members_Resolved in h.object_flags) &&
			len(ct.object_props(&c.store, obj)) == 0 &&
			len(ct.object_call_sigs(&c.store, obj)) == 0 &&
			len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
			len(ct.object_index_infos(&c.store, obj)) == 0 {
			return type_id, false
		}
		orig_flags := h.object_flags
		orig_sym := h.symbol
		orig_name := obj.name
		orig_decl := obj.decl
		// Fast identity skip: if `type_id` does not mention ANY source type parameter of
		// `mapper_id` (e.g. generic method constraint `BodyData<Options>` under outer class
		// mapper `[P -> any, I -> {}]`), return `type_id` unchanged without allocating a
		// redundant lazy shell!
		if !_mapper_affects_type(c, type_id, mapper_id) {
			return type_id, false
		}
		circ_before := c.circular_alias_hits
		base_target := type_id
		eff_mapper := mapper_id
		if (.Instantiated in orig_flags) && (.Members_Resolved not_in orig_flags) &&
			obj.target != ct.TYPE_NONE && obj.mapper != ct.MAPPER_ID_NONE {
			base_target = obj.target
			combined, c_err := ct.combine_mappers(&c.store, obj.mapper, mapper_id)
			if c_err != nil || combined == ct.MAPPER_ID_NONE {
				return ct.TYPE_ERROR, false
			}
			eff_mapper = combined
		}
		if cached, hit := _inst_memo_get(&c.inst_memo, base_target, eff_mapper); hit {
			return cached, false
		}
		new_flags := (orig_flags - {.Fresh_Literal, .Members_Resolved, .Members_Resolving, .Contains_Type_Variables_Computed, .Contains_Type_Variables}) | {.Instantiated, .Base_Types_Resolved}
		new_id, err := ct.make_object_type(&c.store, new_flags, orig_sym, orig_name)
		if err != nil {
			return type_id, false
		}
		nobj := ct.store_object(&c.store, new_id)
		nobj.decl = orig_decl
		nobj.target = base_target
		nobj.mapper = eff_mapper
		if base_target != type_id && !c.oom && !c.file_aborted && !c.store.budget_exceeded &&
			c.circular_alias_hits == circ_before && len(c.pending_deferred_types) == 0 && c.unpopulated_inst_shells == 0 {
			_inst_memo_put(&c.inst_memo, base_target, eff_mapper, new_id)
		}
		return new_id, false
	}
	for &entry in c.instantiating_objects {
		if entry.src == type_id && entry.mapper == mapper_id {
			if entry.dst == ct.TYPE_NONE {
				ch := ct.store_header(&c.store, type_id)
				cobj := ct.store_object(&c.store, type_id)
				if ch == nil || cobj == nil {
					return type_id, true
				}
				c_flags := ch.object_flags
				c_sym := ch.symbol
				c_name := cobj.name
				c_decl := cobj.decl
				shell, s_err := ct.make_object_type(&c.store, (c_flags - {.Fresh_Literal}) | {.Instantiated, .Members_Resolved, .Base_Types_Resolved}, c_sym, c_name)
				if s_err != nil {
					return ct.TYPE_ERROR, true
				}
				ct.store_object(&c.store, shell).decl = c_decl
				entry.dst = shell
				c.unpopulated_inst_shells += 1
			}
			return entry.dst, true
		}
	}

	ensure_object_members_resolved(c, type_id)
	h = ct.store_header(&c.store, type_id)
	obj = ct.store_object(&c.store, type_id)
	obj_props := ct.object_props(&c.store, obj)
	obj_calls := ct.object_call_sigs(&c.store, obj)
	obj_ctors := ct.object_construct_sigs(&c.store, obj)
	obj_idxs := ct.object_index_infos(&c.store, obj)
	if h == nil || obj == nil || (len(obj_props) == 0 && len(obj_calls) == 0 && len(obj_ctors) == 0 && len(obj_idxs) == 0) {
		return type_id, false
	}

	// Snapshot members before instantiating (store may grow).
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(obj_props, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}

	calls_stack: [8]ct.Sig_Id = ---
	calls_snap, calls_heap := _stack_or_heap_copy(obj_calls, calls_stack[:], c.heap_alloc)
	defer if calls_heap {
		delete(calls_snap, c.heap_alloc)
	}

	ctors_stack: [8]ct.Sig_Id = ---
	ctors_snap, ctors_heap := _stack_or_heap_copy(obj_ctors, ctors_stack[:], c.heap_alloc)
	defer if ctors_heap {
		delete(ctors_snap, c.heap_alloc)
	}

	idx_stack: [4]ct.Index_Info = ---
	idx_snap, idx_heap := _stack_or_heap_copy(obj_idxs, idx_stack[:], c.heap_alloc)
	defer if idx_heap {
		delete(idx_snap, c.heap_alloc)
	}

	orig_flags := h.object_flags
	orig_sym := h.symbol
	orig_name := obj.name
	orig_decl := obj.decl

	_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})

	changed := false
	hits_before := c.instantiation_limit_hits
	aborted := false
	for &p in props_snap {
		if _should_abort_instantiation(c, hits_before) {
			aborted = true
			break
		}
		nt := instantiate_type(c, p.type_id, mapper_id)
		if nt != p.type_id {
			p.type_id = nt
			changed = true
		}
		if p.write_type_id != ct.TYPE_NONE {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nw := instantiate_type(c, p.write_type_id, mapper_id)
			if nw != p.write_type_id {
				p.write_type_id = nw
				changed = true
			}
		}
	}
	if !aborted {
		for &sid in calls_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nsig := instantiate_signature(c, sid, mapper_id)
			if nsig != sid {
				sid = nsig
				changed = true
			}
		}
	}
	if !aborted {
		for &sid in ctors_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nsig := instantiate_signature(c, sid, mapper_id)
			if nsig != sid {
				sid = nsig
				changed = true
			}
		}
	}
	if !aborted {
		for &ii in idx_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nk := instantiate_type(c, ii.key_type, mapper_id)
			nv := instantiate_type(c, ii.value_type, mapper_id)
			if nk != ii.key_type || nv != ii.value_type {
				ii.key_type = nk
				ii.value_type = nv
				changed = true
			}
		}
	}

	popped := pop(&c.instantiating_objects)
	if aborted {
		if popped.dst != ct.TYPE_NONE {
			c.unpopulated_inst_shells -= 1
		}
		return ct.TYPE_ERROR, false
	}
	if popped.dst == ct.TYPE_NONE && !changed {
		return type_id, false
	}

	out_id := popped.dst
	if out_id == ct.TYPE_NONE {
		new_id, err := ct.make_object_type(&c.store, (orig_flags - {.Fresh_Literal}) | {.Instantiated, .Members_Resolved, .Base_Types_Resolved}, orig_sym, orig_name)
		if err != nil {
			return type_id, false
		}
		ct.store_object(&c.store, new_id).decl = orig_decl
		out_id = new_id
	}

	_ = ct.object_freeze_members(&c.store, out_id, props_snap, calls_snap, ctors_snap, idx_snap, nil)
	if popped.dst != ct.TYPE_NONE {
		c.unpopulated_inst_shells -= 1
	}
	return out_id, false
}

// Collect all non-identity source type parameters bound by `mapper_id` into `out`.
// Returns `false` if the mapper exceeds `cap(out)` (caller must assume affected).
@(private = "file", require_results)
_collect_mapper_sources :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	out: []ct.Type_Id,
	n: ^int,
	depth: int = 0,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return true
	}
	if depth >= 16 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return true
	}
	switch m.kind {
	case .Identity:
		return true
	case .Simple:
		src := ct.Type_Id(m.a)
		tgt := ct.Type_Id(m.b)
		if src == tgt {
			return true
		}
		for i in 0 ..< n^ {
			if out[i] == src {
				return true
			}
		}
		if n^ >= len(out) {
			return false
		}
		out[n^] = src
		n^ += 1
		return true
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, idx in srcs {
			if idx < len(tgts) && src == tgts[idx] {
				continue
			}
			dup := false
			for i in 0 ..< n^ {
				if out[i] == src {
					dup = true
					break
				}
			}
			if dup {
				continue
			}
			if n^ >= len(out) {
				return false
			}
			out[n^] = src
			n^ += 1
		}
		return true
	case .Composite, .Merged:
		if !_collect_mapper_sources(c, ct.Mapper_Id(m.a), out, n, depth + 1) {
			return false
		}
		return _collect_mapper_sources(c, ct.Mapper_Id(m.b), out, n, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_mapper_affects_type :: proc(c: ^Checker, tid: ct.Type_Id, mapper_id: ct.Mapper_Id) -> bool {
	srcs_buf: [16]ct.Type_Id = ---
	n := 0
	if !_collect_mapper_sources(c, mapper_id, srcs_buf[:], &n) {
		return true
	}
	if n == 0 {
		return false
	}
	return _type_mentions_any_tp(c, tid, srcs_buf[:n])
}

// Fast read-only check whether `tid` mentions any type parameter in `tps` (used by
// `instantiate_signature` so outer-only parts like `TestAPI<ExtraContext>` keep `mapper_id`
// directly instead of wrapping a dead `[K -> K']` shadow mapper around recursive types!).
@(private = "file", require_results)
_type_mentions_any_tp :: proc(c: ^Checker, tid: ct.Type_Id, tps: []ct.Type_Id) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || len(tps) == 0 {
		return false
	}
	if !could_contain_type_variables(c, tid) {
		return false
	}
	for tp in tps {
		if tid == tp {
			return true
		}
	}
	visited: _Type_Visit_Set = ---
	visited.len = 0
	return _type_mentions_any_tp_walk(c, tid, tps, 0, &visited)
}

@(private = "file", require_results)
_type_mentions_any_tp_walk :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	tps: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	for tp in tps {
		if tid == tp {
			return true
		}
	}
	if depth >= 16 {
		return true
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	kind := h.kind
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return false
	}
	if !could_contain_type_variables(c, tid) {
		return false
	}
	if !_type_visit_enter(visited, tid) {
		return false
	}
	#partial switch kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_mentions_any_tp_walk(c, m, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_mentions_any_tp_walk(c, m, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_any_tp_walk(c, el, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_tp_walk(c, a, tps, depth + 1, visited) {
					return true
				}
			}
			return false
		}
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		if (.Members_Resolved not_in h.object_flags) {
			if (.Instantiated in h.object_flags) && obj.target != ct.TYPE_NONE {
				return _type_mentions_any_tp_walk(c, obj.target, tps, depth + 1, visited) ||
					_mapper_targets_mention_any_tp(c, obj.mapper, tps, depth + 1, visited)
			}
			return true
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_mentions_any_tp_walk(c, p.type_id, tps, depth + 1, visited) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, p.write_type_id, tps, depth + 1, visited) {
				return true
			}
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if _sig_mentions_any_free_tp_walk(c, sig, tps, depth + 1, visited) {
					return true
				}
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if _sig_mentions_any_free_tp_walk(c, sig, tps, depth + 1, visited) {
					return true
				}
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_mentions_any_tp_walk(c, ii.key_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, ii.value_type, tps, depth + 1, visited) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_mentions_any_tp_walk(c, idx.target, tps, depth + 1, visited)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_mentions_any_tp_walk(c, ia.object_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, ia.index_type, tps, depth + 1, visited)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			cd_copy := cd^
			if cd_copy.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_any_tp(c, cd_copy.mapper, tps, depth + 1, visited) {
				return true
			}
			// Use cached outer-param analysis when available to determine EXACT free type params
			// of a lazy conditional without false-positiving on unrelated outer mappers!
			if _has_real_decl(cd_copy.decl) {
				if outer_list, outer_ok := _get_cached_referenced_outer_params(c, cd_copy.decl); outer_ok {
					for otp in ct.store_type_list(&c.store, outer_list) {
						if cd_copy.mapper != ct.MAPPER_ID_NONE {
							if _, bound := ct.mapper_lookup(&c.store, cd_copy.mapper, otp); bound {
								continue
							}
						}
						for tp in tps {
							if otp == tp {
								return true
							}
						}
					}
					return false
				}
			}
			if _type_mentions_any_tp_walk(c, cd_copy.check_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, cd_copy.extends_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.true_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, cd_copy.true_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.false_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, cd_copy.false_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.true_type == ct.TYPE_NONE || cd_copy.false_type == ct.TYPE_NONE {
				return true
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			md_copy := md^
			if md_copy.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_any_tp(c, md_copy.mapper, tps, depth + 1, visited) {
				return true
			}
			if _has_real_decl(md_copy.decl) {
				if outer_list, outer_ok := _get_cached_referenced_outer_params(c, md_copy.decl); outer_ok {
					for otp in ct.store_type_list(&c.store, outer_list) {
						if md_copy.mapper != ct.MAPPER_ID_NONE {
							if _, bound := ct.mapper_lookup(&c.store, md_copy.mapper, otp); bound {
								continue
							}
						}
						for tp in tps {
							if otp == tp {
								return true
							}
						}
					}
					return false
				}
			}
			if _type_mentions_any_tp_walk(c, md_copy.constraint_type, tps, depth + 1, visited) {
				return true
			}
			if md_copy.name_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, md_copy.name_type, tps, depth + 1, visited) {
				return true
			}
			if md_copy.template_type == ct.TYPE_NONE || _type_mentions_any_tp_walk(c, md_copy.template_type, tps, depth + 1, visited) {
				return true
			}
		}
	case .Template_Literal:
		if tl := ct.store_template_literal(&c.store, tid); tl != nil {
			for sub in tl.types {
				if _type_mentions_any_tp_walk(c, sub, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_mentions_any_tp_walk(c, sm.target, tps, depth + 1, visited)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_mentions_any_tp_walk(c, sub.base_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, sub.constraint, tps, depth + 1, visited)
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_any_tp :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tps: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	if depth >= 16 {
		return true
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_any_tp_walk(c, ct.Type_Id(m.b), tps, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_tp_walk(c, tgt, tps, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_tp(c, ct.Mapper_Id(m.a), tps, depth + 1, visited) ||
			_mapper_targets_mention_any_tp(c, ct.Mapper_Id(m.b), tps, depth + 1, visited)
	}
	return true
}

@(private = "file", require_results)
_sig_mentions_any_free_tp_walk :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	tps: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	eff_tps := tps
	eff_visited := visited
	free_stack: [16]ct.Type_Id = ---
	free_heap := false
	free_buf: []ct.Type_Id
	local_visited: _Type_Visit_Set
	if len(sig.type_params) > 0 {
		any_bound := false
		for tp in tps {
			for stp in sig.type_params {
				if tp == stp {
					any_bound = true
					break
				}
			}
			if any_bound {
				break
			}
		}
		if any_bound {
			free_buf, free_heap = _stack_or_heap_alloc(ct.Type_Id, free_stack[:], len(tps), c.heap_alloc)
			if len(free_buf) == len(tps) {
				n_free := 0
				for tp in tps {
					is_bound := false
					for stp in sig.type_params {
						if tp == stp {
							is_bound = true
							break
						}
					}
					if !is_bound {
						free_buf[n_free] = tp
						n_free += 1
					}
				}
				if n_free == 0 {
					if free_heap {
						delete(free_buf, c.heap_alloc)
					}
					return false
				}
				eff_tps = free_buf[:n_free]
				eff_visited = &local_visited
			}
		}
	}
	defer if free_heap {
		delete(free_buf, c.heap_alloc)
	}

	for tp_id in sig.type_params {
		if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
			if tp.constraint != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.constraint, eff_tps, depth, eff_visited) {
				return true
			}
			if tp.default_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.default_type, eff_tps, depth, eff_visited) {
				return true
			}
		}
	}
	if _type_mentions_any_tp_walk(c, sig.return_type, eff_tps, depth, eff_visited) {
		return true
	}
	if sig.this_param != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, sig.this_param, eff_tps, depth, eff_visited) {
		return true
	}
	if sig.predicate.type_id != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, sig.predicate.type_id, eff_tps, depth, eff_visited) {
		return true
	}
	for prm in sig.params {
		if _type_mentions_any_tp_walk(c, prm.type_id, eff_tps, depth, eff_visited) {
			return true
		}
	}
	return false
}

@(require_results)
instantiate_signature :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	mapper_id: ct.Mapper_Id,
	erase_type_params: bool = false,
) -> ct.Sig_Id {
	if sig_id == ct.SIG_ID_NONE || mapper_id == ct.MAPPER_ID_NONE {
		return sig_id
	}

	// Fast O(1) lookup by `(sig_id, interned mapper_id, erase_type_params)` — zero AST walk!
	direct_key := _sig_inst_pack_key(u32(mapper_id), false, erase_type_params)
	if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, sig_id, direct_key); hit {
		return cached
	}

	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return sig_id
	}
	s := sig^

	hits_before := c.instantiation_limit_hits
	circ_before := c.circular_alias_hits
	origin_sig := sig_id
	origin_tparams := s.type_params
	if s.target != ct.SIG_ID_NONE {
		cur_t := s.target
		for step := 0; cur_t != ct.SIG_ID_NONE && step < 16; step += 1 {
			if osig := ct.store_signature(&c.store, cur_t); osig != nil {
				origin_sig = cur_t
				origin_tparams = osig.type_params
				cur_t = osig.target
			} else {
				break
			}
		}
	}

	// Boundary re-flattening for chained signature instantiations (`s.mapper != NONE` or `s.target != NONE`):
	// flattens `(s.mapper, mapper_id)` to depth-1 `flat_mapper` and checks canonical `(origin_sig, arg_list)`
	// AND `(origin_sig, flat_mapper)` hits without penalizing unchained first-time instantiations!
	canon_key := u32(0)
	flat_direct_key := u32(0)
	use_canonical := false
	stored_mapper := mapper_id
	if (s.mapper != ct.MAPPER_ID_NONE || s.target != ct.SIG_ID_NONE) && _has_real_decl(s.decl) {
		fl_args, fl_mapper, _, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
			c,
			s.decl,
			s.mapper,
			mapper_id,
			origin_tparams,
			need_unchanged_args = erase_type_params && len(s.type_params) > 0,
		)
		if fl_ok {
			if !fl_changed && fl_canon && (!erase_type_params || len(s.type_params) == 0) {
				if _can_cache_canonical(c, hits_before, circ_before) {
					_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, sig_id)
				}
				return sig_id
			}
			stored_mapper = fl_mapper
			if fl_mapper != ct.MAPPER_ID_NONE {
				flat_direct_key = _sig_inst_pack_key(u32(fl_mapper), false, erase_type_params)
				if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, origin_sig, flat_direct_key); hit {
					if _can_cache_canonical(c, hits_before, circ_before) {
						_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, cached)
					}
					return cached
				}
			}
			if fl_canon {
				use_canonical = true
				canon_key = _sig_inst_pack_key(u32(fl_args), true, erase_type_params)
				if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, origin_sig, canon_key); hit {
					if _can_cache_canonical(c, hits_before, circ_before) {
						_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, cached)
					}
					return cached
				}
			}
		} else if s.mapper != ct.MAPPER_ID_NONE {
			stored_mapper, _ = ct.combine_mappers(&c.store, s.mapper, mapper_id)
		}
	} else if s.mapper != ct.MAPPER_ID_NONE {
		stored_mapper, _ = ct.combine_mappers(&c.store, s.mapper, mapper_id)
	}

	// When keeping generic type parameters (`!erase_type_params`), check if any type parameter's
	// constraint or default references an outer mapped parameter (e.g. `<TProp extends this>` when
	// instantiating `Base.this_type -> Test.this_type`!). Only clone `s.type_params` when needed.
	sig_mapper := mapper_id
	new_tparams := s.type_params
	orig_tp_stack: [8]ct.Type_Id = ---
	orig_tps_for_sig: []ct.Type_Id
	orig_tp_heap := false
	defer if orig_tp_heap {
		delete(orig_tps_for_sig, c.heap_alloc)
	}
	new_tp_stack: [8]ct.Type_Id = ---
	cloned_tparams_heap := false
	cloned_tparams: []ct.Type_Id
	defer if cloned_tparams_heap {
		delete(cloned_tparams, c.heap_alloc)
	}
	changed := false

	if erase_type_params && len(s.type_params) > 0 {
		new_tparams = nil
		changed = true
	} else if !erase_type_params && len(s.type_params) > 0 {
		// 1. Bound-variable shadowing: if `mapper_id` maps any of `s.type_params`, prepend an
		//    identity shadow mapper for `s.type_params` ahead of `mapper_id` so outer mappers
		//    NEVER substitute this signature's own bound type parameters!
		// 2. Clone `s.type_params` whenever a bound type parameter's constraint/default changes under
		//    the shadowed mapper OR when `mapper_id`'s targets mention a bound type parameter in
		//    `s.type_params` (capture-avoiding substitution, e.g. `Cons<U>.map<U>`).
		has_tp_con_or_target := false
		mapper_shadows_tp := false
		for tp in s.type_params {
			if tpd := ct.store_type_param(&c.store, tp); tpd != nil &&
				(tpd.constraint != ct.TYPE_NONE || tpd.default_type != ct.TYPE_NONE || tpd.target != ct.TYPE_NONE) {
				has_tp_con_or_target = true
			}
			if !mapper_shadows_tp && _apply_mapper_to_type_param(c, tp, mapper_id) != tp {
				mapper_shadows_tp = true
			}
		}
		cap_visited: _Type_Visit_Set
		mapper_captures_tp := _mapper_targets_mention_any_tp(c, mapper_id, s.type_params, 0, &cap_visited)
		if has_tp_con_or_target || mapper_captures_tp || mapper_shadows_tp {
			orig_tps_for_sig, orig_tp_heap = _stack_or_heap_copy(s.type_params, orig_tp_stack[:], c.heap_alloc)
			orig_tps := orig_tps_for_sig
			if mapper_shadows_tp {
				if sm, sm_err := ct.make_shadow_array_mapper(&c.store, orig_tps, orig_tps); sm_err == nil && sm != ct.MAPPER_ID_NONE {
					sig_mapper, _ = ct.merge_mappers(&c.store, sm, mapper_id)
				}
			}
			tp_needs_clone := mapper_captures_tp
			if !tp_needs_clone && has_tp_con_or_target {
				for tp in orig_tps {
					con := get_type_param_constraint(c, tp)
					if con != ct.TYPE_NONE && instantiate_type(c, con, sig_mapper) != con {
						tp_needs_clone = true
						break
					}
					if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE &&
						instantiate_type(c, tpd.default_type, sig_mapper) != tpd.default_type {
						tp_needs_clone = true
						break
					}
				}
			}
			if tp_needs_clone {
				cloned_tparams, cloned_tparams_heap = _stack_or_heap_alloc(ct.Type_Id, new_tp_stack[:], len(orig_tps), c.heap_alloc)
				if len(cloned_tparams) == len(orig_tps) {
					for tp, i in orig_tps {
						tpd := ct.store_type_param(&c.store, tp)
						tname := tpd.name if tpd != nil else str.ATOM_NONE
						tsym := tpd.symbol if tpd != nil else binder.SYMBOL_ID_NONE
						tconst := tpd.is_const if tpd != nil else false
						tthis := tpd.is_this_type if tpd != nil else false
						nt, _ := ct.make_type_param(&c.store, tsym, tname, ct.TYPE_NONE, ct.TYPE_NONE, tthis, tconst)
						cloned_tparams[i] = nt
					}
					if sm, sm_err := ct.make_shadow_array_mapper(&c.store, orig_tps, cloned_tparams); sm_err == nil && sm != ct.MAPPER_ID_NONE {
						sig_mapper, _ = ct.merge_mappers(&c.store, sm, mapper_id)
					}
					for tp, i in orig_tps {
						con := get_type_param_constraint(c, tp)
						inst_con := instantiate_type(c, con, sig_mapper) if con != ct.TYPE_NONE else ct.TYPE_NONE
						inst_def := ct.TYPE_NONE
						if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE {
							inst_def = instantiate_type(c, tpd.default_type, sig_mapper)
						}
						if ntpd := ct.store_type_param(&c.store, cloned_tparams[i]); ntpd != nil {
							ntpd.constraint = inst_con
							ntpd.default_type = inst_def
						}
					}
					new_tparams = cloned_tparams
					changed = true
				}
			}
		}
	}

	params_stack: [8]ct.Param_Info = ---
	params_copy, params_heap := _stack_or_heap_copy(s.params, params_stack[:], c.heap_alloc)
	defer if params_heap {
		delete(params_copy, c.heap_alloc)
	}
	has_sig_shadow := sig_mapper != mapper_id && len(orig_tps_for_sig) > 0
	for &p in params_copy {
		if _should_abort_instantiation(c, hits_before) {
			return sig_id
		}
		pm := sig_mapper if (!has_sig_shadow || _type_mentions_any_tp(c, p.type_id, orig_tps_for_sig)) else mapper_id
		nt := instantiate_type(c, p.type_id, pm)
		if nt != p.type_id {
			p.type_id = nt
			changed = true
		}
	}

	this_m := sig_mapper if (!has_sig_shadow || _type_mentions_any_tp(c, s.this_param, orig_tps_for_sig)) else mapper_id
	new_this := instantiate_type(c, s.this_param, this_m) if s.this_param != ct.TYPE_NONE else ct.TYPE_NONE
	if new_this != s.this_param {
		changed = true
	}
	ret_m := sig_mapper if (!has_sig_shadow || _type_mentions_any_tp(c, s.return_type, orig_tps_for_sig)) else mapper_id
	new_ret := instantiate_type(c, s.return_type, ret_m)
	if new_ret != s.return_type {
		changed = true
	}
	new_pred := s.predicate
	if new_pred.type_id != ct.TYPE_NONE {
		pred_m := sig_mapper if (!has_sig_shadow || _type_mentions_any_tp(c, new_pred.type_id, orig_tps_for_sig)) else mapper_id
		nt := instantiate_type(c, new_pred.type_id, pred_m)
		if nt != new_pred.type_id {
			new_pred.type_id = nt
			changed = true
		}
	}

	res_id := sig_id
	if changed {
		// If we cloned `type_params` into fresh Type_Ids OR applied a bound-variable shadow mapper,
		// clear `target`/`mapper` to prevent `_flatten_boundary_mapper` from dropping the shadowing!
		has_custom_mapper := len(cloned_tparams) > 0 || sig_mapper != mapper_id
		res_target := ct.SIG_ID_NONE if has_custom_mapper else origin_sig
		res_mapper := ct.MAPPER_ID_NONE if has_custom_mapper else stored_mapper
		new_id, _ := ct.store_add_signature(&c.store, ct.Signature{
			type_params         = new_tparams,
			params              = params_copy,
			decl                = s.decl,
			predicate           = new_pred,
			this_param          = new_this,
			return_type         = new_ret,
			min_arg_count       = s.min_arg_count,
			target              = res_target,
			mapper              = res_mapper,
			has_rest            = s.has_rest,
			is_abstract         = s.is_abstract,
			is_method           = s.is_method,
			literal_param_state = s.literal_param_state,
		})
		res_id = new_id
	}

	if _can_cache_canonical(c, hits_before, circ_before) {
		_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, res_id)
		if flat_direct_key != 0 {
			_sig_inst_cache_put(&c.sig_inst_cache, origin_sig, flat_direct_key, res_id)
		}
		if use_canonical {
			_sig_inst_cache_put(&c.sig_inst_cache, origin_sig, canon_key, res_id)
		}
	}
	return res_id
}
