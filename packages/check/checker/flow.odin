#+vet explicit-allocators
// Control-flow analysis state, caches, public API, core CFG walker, reachability, and definite assignment.
package checker

import "core:mem"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Phase 3A: Control-Flow Analysis (CFA) & Type Narrowing
// =============================================================================

FLOW_DEPTH_LIMIT          :: 2000
FLOW_TOTAL_STEPS_LIMIT    :: 65_536
MAX_FLOW_PROP_CHAIN       :: 4
MAX_FLOW_EVAL_DEPTH       :: 4
MAX_CONST_ALIAS_DEPTH     :: 2
MAX_LOOP_FIXED_POINT_PASS :: 4

FLOW_MEMO_UNTAINTED      :: max(u32)
FLOW_MEMO_SLOT_COUNT     :: 4096 // power of 2; 32B * 4096 = 128 KB + 4 KB tags (lazy arena alloc)
FLOW_TARGET_CACHE_SLOTS  :: 2048 // power of 2; 52B * 2048 = 104 KiB (lazy heap alloc)
FLOW_SHARED_LINEAR_LIMIT :: 16
FLOW_SHARED_INDEX_INIT   :: u32(64)

// Base root kind for a `Flow_Target`.
Flow_Target_Base_Kind :: enum u8 {
	Symbol      = 0,
	This        = 1,
	Super       = 2,
	Import_Meta = 3,
	New_Target  = 4,
}

// Normalized target identity for narrowing:
// - Identifier reference: `base_kind = .Symbol`, `base_sym = sym`, `prop_len = 0`
// - `this` reference:     `base_kind = .This`, `prop_len = 0`
// - `super` reference:    `base_kind = .Super`, `prop_len = 0`
// - `import.meta`:        `base_kind = .Import_Meta`, `prop_len = 0`
// - `new.target`:         `base_kind = .New_Target`, `prop_len = 0`
// - Member chain:         `obj.a.b`, `obj["a"]`, `this.x`, `this.#x`, `import.meta.foo`
// - Destructured pattern: `is_destr_pattern = true`, `destr_pattern = Object_Pattern/Array_Pattern Node_Id`
Flow_Target :: struct {
	base_sym:         binder.Symbol_Id,
	destr_pattern:    syntax.Node_Id,
	prop_chain:       [MAX_FLOW_PROP_CHAIN]str.Atom,
	prop_syms:        [MAX_FLOW_PROP_CHAIN]binder.Symbol_Id,
	prop_len:         u8,
	base_kind:        Flow_Target_Base_Kind,
	is_destr_pattern: bool,
	valid:            bool,
}

@(private = "package", require_results)
_flow_target_is_this :: #force_inline proc "contextless" (t: Flow_Target) -> bool {
	return t.valid && !t.is_destr_pattern && t.base_kind == .This
}

@(private = "file", require_results)
_flow_target_is_super :: #force_inline proc "contextless" (t: Flow_Target) -> bool {
	return t.valid && !t.is_destr_pattern && t.base_kind == .Super
}

@(private = "package", require_results)
_flow_target_is_symbol :: #force_inline proc "contextless" (t: Flow_Target) -> bool {
	return t.valid && !t.is_destr_pattern && t.base_kind == .Symbol && t.base_sym != binder.SYMBOL_ID_NONE
}

Flow_Result :: struct {
	type_id:    ct.Type_Id,
	incomplete: bool,
}

Flow_Shared_Entry :: struct {
	flow_id:    binder.Flow_Id,
	type_id:    ct.Type_Id,
	incomplete: bool,
}

Flow_Bool_Entry :: struct {
	flow_id: binder.Flow_Id,
	value:   bool,
}

Flow_Loop_Entry :: struct {
	flow_id: binder.Flow_Id,
	target:  Flow_Target,
	type_id: ct.Type_Id,
	serial:  u32,
}

// Per-file lazy compact list of symbols that have at least one write/assignment/update target.
// Stored sorted & deduplicated in c.arena (nil when zero symbols are mutated in the file!).
File_Mutated_Symbols :: struct {
	syms:     []binder.Symbol_Id,
	computed: bool,
}

// Direct-mapped 32-byte checkpoint memo slot (zero Type_Info, arena-backed).
Flow_Memo_Slot :: struct {
	h1:      u64, // 0 = empty; always odd when occupied
	h2:      u64, // secondary 64-bit hash (128-bit total key fingerprint)
	file_id: binder.File_Id,
	flow_id: binder.Flow_Id,
	type_id: ct.Type_Id,
	_pad:    u32,
}
#assert(size_of(Flow_Memo_Slot) == 32 && align_of(Flow_Memo_Slot) == 8)

Flow_Memo_Frame :: struct {
	start:       u32,
	saved_taint: u32,
}

// Persistent cross-walk CFA checkpoint cache at `.Shared` / `.Branch_Label` / `.Loop_Label` nodes,
// guarded by serial-number tainting so loop/resolution cycles can never poison cached entries.
Flow_Memo_Cache :: struct {
	slots:     []Flow_Memo_Slot,
	tags:      []u8, // 1-byte non-zero fingerprint per slot (4 KB stays L1-resident)
	alloc:     mem.Allocator,
	serial:    u32,
	cur_taint: u32,
	hits:      u64,
	stores:    u64,
	disabled:  bool,
}

Flow_Target_Cache_Entry :: struct {
	file_id:       binder.File_Id,
	node_id_plus1: u32, // 0 = empty; otherwise u32(expr_node_id) + 1
	target:        Flow_Target,
}
#assert(size_of(Flow_Target_Cache_Entry) == 52 && align_of(Flow_Target_Cache_Entry) == 4)

Flow_Shared_Index_Slot :: struct {
	gen:       u32, // 0 = empty; matches Flow_State.shared_index_gen when live
	flow_id:   binder.Flow_Id,
	entry_idx: u32,
}
#assert(size_of(Flow_Shared_Index_Slot) == 12 && align_of(Flow_Shared_Index_Slot) == 4)

Flow_Call_Key :: struct {
	file_id:      binder.File_Id,
	node_id:      syntax.Node_Id,
	is_flow_call: bool,
}

// Reusable per-Checker CFA scratch state (zero per-lookup heap churn).
Flow_State :: struct {
	allocator:          mem.Allocator,
	shared_flows:       [dynamic]Flow_Shared_Entry,
	shared_index:       []Flow_Shared_Index_Slot, // lazy open-addressed index when active shared_flows > 16
	shared_index_gen:   u32,
	shared_index_count: u32,
	shared_index_start: int,
	shared_index_len:   int,
	target_cache:       []Flow_Target_Cache_Entry, // lazy direct-mapped cache keyed by (file_id, expr_node_id)
	call_effects_cache: map[Flow_Call_Key]ct.Sig_Id, // lazy memoized Call_Expr effects sig (SIG_ID_NONE = no effect)
	active_loops:       [dynamic]Flow_Loop_Entry,
	reduce_labels:      [dynamic]u32, // indices into File_Bind_Result.reduce_labels
	bool_memo:          [dynamic]Flow_Bool_Entry,
	mutated_by_file:    []File_Mutated_Symbols, // lazily allocated in c.arena
	eval_depth:          int,
	eval_hit_incomplete: bool,
	in_typeof:           bool,
	disabled:            bool,
}

// Per-walk immutable context threaded down recursive CFG traversal.
@(private = "package")
_Flow_Walk :: struct {
	c:                    ^Checker,
	file_id:              binder.File_Id,
	f:                    ^binder.File_Bind_Result,
	target:               Flow_Target,
	declared_type:        ct.Type_Id,
	initial_type:         ct.Type_Id,
	target_h1:            u64,
	target_h2:            u64,
	cur_flow:             binder.Flow_Id,
	class_field_boundary: syntax.Node_Id,
	has_field_boundary:   bool,
	shared_start:         int,
	depth:         int,
	total_steps:     int,
	alias_depth:     u8,
	is_evolving:     bool,
	is_evolving_any: bool,
	crossed_closure: bool,
	hit_closure_any: bool,
	bailed:          bool,
	hard_never:      bool,
}

// =============================================================================
// Lifecycle
// =============================================================================

@(private = "package")
_flow_state_init :: proc(fs: ^Flow_State, allocator: mem.Allocator) {
	fs^ = {}
	fs.allocator = allocator
	fs.shared_index_start = -1
	fs.shared_flows, _ = make([dynamic]Flow_Shared_Entry, 0, 64, allocator)
	fs.active_loops, _ = make([dynamic]Flow_Loop_Entry, 0, 16, allocator)
	fs.reduce_labels, _ = make([dynamic]u32, 0, 8, allocator)
	fs.bool_memo, _ = make([dynamic]Flow_Bool_Entry, 0, 64, allocator)
}

@(private = "package")
_flow_state_destroy :: proc(fs: ^Flow_State) {
	if fs == nil {
		return
	}
	if fs.allocator.procedure != nil {
		if fs.shared_index != nil {
			delete(fs.shared_index, fs.allocator)
		}
		if fs.target_cache != nil {
			delete(fs.target_cache, fs.allocator)
		}
	}
	delete(fs.call_effects_cache)
	delete(fs.shared_flows)
	delete(fs.active_loops)
	delete(fs.reduce_labels)
	delete(fs.bool_memo)
	fs^ = {}
}

@(private = "file")
_flow_shared_index_grow :: proc(fs: ^Flow_State, min_cap: u32) -> bool {
	if fs.allocator.procedure == nil {
		return false
	}
	new_cap := u32(len(fs.shared_index))
	if new_cap == 0 {
		new_cap = FLOW_SHARED_INDEX_INIT
	}
	for new_cap < min_cap {
		next_cap := new_cap << 1
		if next_cap == 0 {
			return false
		}
		new_cap = next_cap
	}
	new_slots, err := make([]Flow_Shared_Index_Slot, int(new_cap), fs.allocator)
	if err != nil {
		return false
	}
	if fs.shared_index != nil {
		delete(fs.shared_index, fs.allocator)
	}
	fs.shared_index = new_slots
	fs.shared_index_gen = 1
	fs.shared_index_count = 0
	return true
}

@(private = "file")
_flow_shared_index_put_no_grow :: #force_inline proc "contextless" (
	slots: []Flow_Shared_Index_Slot,
	gen: u32,
	count: ^u32,
	flow_id: binder.Flow_Id,
	entry_idx: u32,
) {
	mask := u32(len(slots)) - 1
	slot := (u32(flow_id) * 2654435769) & mask
	for {
		s := &slots[slot]
		if s.gen != gen {
			s^ = Flow_Shared_Index_Slot{
				gen       = gen,
				flow_id   = flow_id,
				entry_idx = entry_idx,
			}
			count^ += 1
			return
		}
		if s.flow_id == flow_id {
			s.entry_idx = entry_idx
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_flow_shared_index_rebuild :: proc(fs: ^Flow_State, shared_start: int) -> bool {
	total := len(fs.shared_flows) - shared_start
	if total <= 0 {
		fs.shared_index_start = -1
		fs.shared_index_len = 0
		return false
	}
	needed_cap := u32(total) * 2
	if needed_cap < FLOW_SHARED_INDEX_INIT {
		needed_cap = FLOW_SHARED_INDEX_INIT
	}
	if u32(len(fs.shared_index)) < needed_cap || (u64(total) * 10 > u64(len(fs.shared_index)) * 7) {
		if !_flow_shared_index_grow(fs, needed_cap) {
			fs.shared_index_start = -1
			fs.shared_index_len = 0
			return false
		}
	} else {
		fs.shared_index_gen += 1
		if fs.shared_index_gen == 0 {
			mem.zero_slice(fs.shared_index)
			fs.shared_index_gen = 1
		}
		fs.shared_index_count = 0
	}

	gen := fs.shared_index_gen
	for i in shared_start ..< len(fs.shared_flows) {
		_flow_shared_index_put_no_grow(fs.shared_index, gen, &fs.shared_index_count, fs.shared_flows[i].flow_id, u32(i))
	}
	fs.shared_index_start = shared_start
	fs.shared_index_len = len(fs.shared_flows)
	return true
}

@(private = "package", require_results)
_flow_shared_lookup :: proc(
	fs: ^Flow_State,
	shared_start: int,
	flow_id: binder.Flow_Id,
) -> (Flow_Shared_Entry, bool) {
	n := len(fs.shared_flows)
	active := n - shared_start
	if active <= 0 {
		return {}, false
	}
	if active <= FLOW_SHARED_LINEAR_LIMIT {
		for i := n - 1; i >= shared_start; i -= 1 {
			if fs.shared_flows[i].flow_id == flow_id {
				return fs.shared_flows[i], true
			}
		}
		return {}, false
	}

	if fs.shared_index_gen != 0 && fs.shared_index_start == shared_start && fs.shared_index_len < n {
		added := u64(n - fs.shared_index_len)
		if (u64(fs.shared_index_count) + added) * 10 <= u64(len(fs.shared_index)) * 7 {
			gen := fs.shared_index_gen
			for i in fs.shared_index_len ..< n {
				_flow_shared_index_put_no_grow(fs.shared_index, gen, &fs.shared_index_count, fs.shared_flows[i].flow_id, u32(i))
			}
			fs.shared_index_len = n
		} else if !_flow_shared_index_rebuild(fs, shared_start) {
			for i := n - 1; i >= shared_start; i -= 1 {
				if fs.shared_flows[i].flow_id == flow_id {
					return fs.shared_flows[i], true
				}
			}
			return {}, false
		}
	} else if fs.shared_index_gen == 0 || fs.shared_index_start != shared_start || fs.shared_index_len != n {
		if !_flow_shared_index_rebuild(fs, shared_start) {
			for i := n - 1; i >= shared_start; i -= 1 {
				if fs.shared_flows[i].flow_id == flow_id {
					return fs.shared_flows[i], true
				}
			}
			return {}, false
		}
	}

	slots := fs.shared_index
	mask := u32(len(slots)) - 1
	gen := fs.shared_index_gen
	slot := (u32(flow_id) * 2654435769) & mask
	for {
		s := slots[slot]
		if s.gen != gen {
			return {}, false
		}
		if s.flow_id == flow_id {
			return fs.shared_flows[s.entry_idx], true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_flow_shared_push :: proc(fs: ^Flow_State, shared_start: int, entry: Flow_Shared_Entry) {
	idx := len(fs.shared_flows)
	_, err := append(&fs.shared_flows, entry)
	if err != nil {
		return
	}
	if fs.shared_index_gen != 0 && fs.shared_index_start == shared_start && fs.shared_index_len == idx {
		if (u64(fs.shared_index_count) + 1) * 10 <= u64(len(fs.shared_index)) * 7 {
			_flow_shared_index_put_no_grow(fs.shared_index, fs.shared_index_gen, &fs.shared_index_count, entry.flow_id, u32(idx))
			fs.shared_index_len = idx + 1
		}
	}
}

@(private = "package")
_flow_shared_truncate :: #force_inline proc(fs: ^Flow_State, new_len: int) {
	if len(fs.shared_flows) != new_len {
		resize(&fs.shared_flows, new_len)
		if fs.shared_index_len > new_len {
			fs.shared_index_start = -1
			fs.shared_index_len = 0
		}
	}
}

@(private = "package")
_flow_memo_init :: proc(m: ^Flow_Memo_Cache, alloc: mem.Allocator) {
	m^ = Flow_Memo_Cache{
		alloc     = alloc,
		serial    = 1,
		cur_taint = FLOW_MEMO_UNTAINTED,
	}
}

@(private = "package")
_flow_memo_destroy :: proc(m: ^Flow_Memo_Cache) {
	if m == nil {
		return
	}
	// Slots and tags live in c.arena; simply clear header.
	m^ = {}
}

@(private = "file", require_results)
_flow_memo_next_serial :: #force_inline proc "contextless" (m: ^Flow_Memo_Cache) -> u32 {
	s := m.serial
	m.serial += 1
	if m.serial == FLOW_MEMO_UNTAINTED {
		m.disabled = true
		m.serial = 1
	}
	return s
}

@(private = "file", require_results)
_flow_memo_begin :: #force_inline proc "contextless" (m: ^Flow_Memo_Cache) -> Flow_Memo_Frame {
	frame := Flow_Memo_Frame{
		start       = _flow_memo_next_serial(m),
		saved_taint = m.cur_taint,
	}
	m.cur_taint = FLOW_MEMO_UNTAINTED
	return frame
}

@(private = "file")
_flow_memo_taint :: #force_inline proc "contextless" (m: ^Flow_Memo_Cache, source: u32) {
	if source < m.cur_taint {
		m.cur_taint = source
	}
}

@(private = "file", require_results)
_flow_memo_end :: #force_inline proc "contextless" (m: ^Flow_Memo_Cache, frame: Flow_Memo_Frame) -> bool {
	r_taint := m.cur_taint
	frame_taint := r_taint if r_taint < frame.start else FLOW_MEMO_UNTAINTED
	m.cur_taint = min(r_taint, frame.saved_taint)
	return frame_taint == FLOW_MEMO_UNTAINTED
}

@(private = "package", require_results)
_flow_mix64 :: #force_inline proc "contextless" (x_in: u64) -> u64 {
	x := x_in
	x ~= x >> 30
	x *= 0xBF58476D1CE4E5B9
	x ~= x >> 27
	x *= 0x94D049BB133111EB
	x ~= x >> 31
	return x
}

@(private = "file", require_results)
_flow_walk_base_hash :: proc "contextless" (
	file_id: binder.File_Id,
	target: Flow_Target,
	declared_t, initial_t: ct.Type_Id,
	is_evolving: bool,
) -> (h1: u64, h2: u64) {
	a := (u64(file_id) << 32) | u64(target.base_sym)
	b := (u64(declared_t) << 32) | u64(initial_t)
	flags_bits := u64(target.prop_len) |
		(u64(target.base_kind) << 8) |
		(u64(1 if target.is_destr_pattern else 0) << 12) |
		(u64(1 if is_evolving else 0) << 13)
	c := (u64(target.destr_pattern) << 32) | flags_bits

	h1 = _flow_mix64(a ~ 0x9E3779B97F4A7C15) ~ _flow_mix64(b ~ 0x517CC1B727220A95) ~ _flow_mix64(c)
	h2 = _flow_mix64(a + 0xA0761D6478BD642F) ~ _flow_mix64(b * 0xE7037ED1A0B428DB) ~ _flow_mix64(c + 0x8EBC6AF09C88C6E3)

	for i in 0 ..< int(target.prop_len) {
		p := u64(target.prop_chain[i]) | (u64(target.prop_syms[i]) << 32)
		h1 = _flow_mix64(h1 ~ (p * 0x9E3779B97F4A7C15 + u64(i + 1)))
		h2 = _flow_mix64(h2 + (p * 0x517CC1B727220A95 ~ u64(i + 7)))
	}
	return h1, h2
}

@(private = "file", require_results)
_flow_memo_slot_and_tag :: #force_inline proc "contextless" (
	base_h1, base_h2: u64,
	flow_id: binder.Flow_Id,
) -> (slot_idx: u32, tag: u8, k1: u64, k2: u64) {
	f64_bits := u64(flow_id)
	k1 = _flow_mix64(base_h1 ~ (f64_bits * 0x9E3779B97F4A7C15)) | 1
	k2 = _flow_mix64(base_h2 + (f64_bits * 0xFF51AFD7ED558CCD))
	raw_tag := u8(k1 >> 56)
	tag = raw_tag if raw_tag != 0 else 1
	slot_idx = u32(k1 >> 32) & (FLOW_MEMO_SLOT_COUNT - 1)
	return
}

@(private = "file", require_results)
_flow_memo_lookup :: #force_inline proc "contextless" (
	m: ^Flow_Memo_Cache,
	file_id: binder.File_Id,
	flow_id: binder.Flow_Id,
	base_h1, base_h2: u64,
) -> (ct.Type_Id, bool) {
	if m.disabled || len(m.slots) == 0 {
		return ct.TYPE_NONE, false
	}
	idx, tag, k1, k2 := _flow_memo_slot_and_tag(base_h1, base_h2, flow_id)
	if m.tags[idx] != tag {
		return ct.TYPE_NONE, false
	}
	s := m.slots[idx]
	if s.h1 == k1 && s.h2 == k2 && s.file_id == file_id && s.flow_id == flow_id {
		m.hits += 1
		return s.type_id, true
	}
	return ct.TYPE_NONE, false
}

@(private = "file")
_flow_memo_store :: proc(
	m: ^Flow_Memo_Cache,
	file_id: binder.File_Id,
	flow_id: binder.Flow_Id,
	base_h1, base_h2: u64,
	type_id: ct.Type_Id,
) {
	if m.disabled || m.alloc.procedure == nil {
		return
	}
	if len(m.slots) == 0 {
		slots, s_err := make([]Flow_Memo_Slot, FLOW_MEMO_SLOT_COUNT, m.alloc)
		if s_err != nil {
			m.disabled = true
			return
		}
		tags, t_err := make([]u8, FLOW_MEMO_SLOT_COUNT, m.alloc)
		if t_err != nil {
			m.disabled = true
			return
		}
		m.slots = slots
		m.tags = tags
	}
	idx, tag, k1, k2 := _flow_memo_slot_and_tag(base_h1, base_h2, flow_id)
	m.slots[idx] = Flow_Memo_Slot{
		h1      = k1,
		h2      = k2,
		file_id = file_id,
		flow_id = flow_id,
		type_id = type_id,
	}
	m.tags[idx] = tag
	m.stores += 1
}

// =============================================================================
// Public Narrowing & Reachability Entry Points
// =============================================================================

// Compute the control-flow-narrowed type of an identifier reference at `node_id`.
// Also enforces definite assignment checking (`DIAG_T_DEFINITE_ASSIGNMENT`) for
// uninitialized local `let`/`var` variables whose declared type excludes `undefined`.
@(require_results)
get_flow_type_of_reference :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	sym_id_in: binder.Symbol_Id,
	declared_t: ct.Type_Id,
	check_da: bool = true,
) -> ct.Type_Id {
	if c == nil || c.pb == nil || c.flow_state.disabled || c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return declared_t
	}
	if declared_t == ct.TYPE_NONE || declared_t == ct.TYPE_ERROR {
		return declared_t
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.node_flow) {
		return declared_t
	}
	flow_id := f.node_flow[node_id]
	if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
		return declared_t
	}

	canon_sym := binder.get_canonical_symbol(c.pb, sym_id_in)
	if canon_sym == binder.SYMBOL_ID_NONE {
		return declared_t
	}

	// Definite assignment check on uninitialized local variables before reading.
	if check_da && c.diags != nil && c.flow_state.eval_depth == 0 {
		_check_definite_assignment(c, file_id, f, node_id, flow_id, canon_sym, declared_t)
		_check_static_block_tdz(c, file_id, f, node_id, canon_sym)
	}

	// Evolving `any[]` arrays (`const arr = []; arr.push(1); arr.push("x");`):
	// keep evolving `Array<any>` at mutation targets (`arr.push`, `arr.unshift`, `arr[i] = ...`),
	// and compute the evolved element union at read sites!
	if .Evolving_Array in ct.store_object_flags(&c.store, declared_t) {
		if _is_evolving_array_mutation_target(f, node_id) {
			return declared_t
		}
		ev_arr_t, ev_undetermined := _run_evolving_array_walk_checked(c, file_id, f, flow_id, canon_sym)
		if ev_undetermined && check_da && c.diags != nil && c.flow_state.eval_depth == 0 &&
			c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && !_is_evolving_array_length_access(f, node_id) {
			if node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.nodes) {
				if ir, is_ir := f.nodes[node_id].(^ast.Ident_Ref); is_ir && ir != nil {
					emit_diag(c, file_id, ir.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_evolving_array", "type annotation", "any[]")
				}
			}
		}
		return ev_arr_t
	}

	// Evolving `any` locals (`let x;` / `let x = undefined;` / `let x = null;` without type annotation):
	// track assigned types via CFA when the symbol is mutated in this file!
	if declared_t == ct.TYPE_ANY && c.opts.strict_null_checks {
		if init_t, is_ev_any := _is_evolving_any_local(c, file_id, f, canon_sym); is_ev_any {
			ev_t, hit_closure := _run_evolving_any_walk_checked(c, file_id, f, flow_id, canon_sym, init_t)
			if hit_closure && ev_t == ct.TYPE_ANY && check_da && c.diags != nil && c.flow_state.eval_depth == 0 &&
				c.opts.no_implicit_any && !_is_js_file_id(c, file_id) {
				if node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.nodes) {
					if ir, is_ir := f.nodes[node_id].(^ast.Ident_Ref); is_ir && ir != nil {
						emit_diag(c, file_id, ir.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_var", "type annotation", "any")
					}
				}
			}
			return ev_t
		}
	}

	// Fast-path: at an isolated `.Start` node (no preceding statements/conditions and no enclosing
	// closure/class-expression flow), neither destructured-union narrowing nor direct CFA can refine `declared_t`
	// (except formal parameters with a non-undefined default initializer, whose entry type strips `undefined`).
	param_init_t := _formal_param_default_initial_type(c, file_id, f, canon_sym, declared_t)
	start_fn := f.flow_nodes[flow_id]
	if (.Start in start_fn.flags) && _resolve_start_antecedent(f, start_fn) == binder.FLOW_ID_NONE {
		return param_init_t
	}

	// Destructured discriminated unions (`const { kind, value } = action; if (kind === "num") value.toFixed();`):
	// if `canon_sym` is an immutable binding destructured from a union, narrow the source union via
	// sibling discriminant bindings first, then project our property and apply direct narrowing!
	effective_declared := declared_t
	if destr, is_destr := _get_destructured_binding_info(c, file_id, f, canon_sym); is_destr {
		pat_target := Flow_Target{
			destr_pattern    = destr.pattern_node,
			is_destr_pattern = true,
			valid            = true,
		}
		narrowed_union := _run_flow_walk(c, file_id, f, flow_id, pat_target, destr.source_union)
		if narrowed_union == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if narrowed_union != destr.source_union && narrowed_union != ct.TYPE_NONE && narrowed_union != ct.TYPE_ERROR {
			if proj, ok := _project_destructured_prop(c, narrowed_union, destr.prop_atom); ok {
				effective_declared = proj
			}
		}
	}

	// Class property / auto-accessor initializers are isolated control-flow containers in TypeScript:
	// references inside `class C { p = DEFAULT; }` must NOT inherit outer narrowing (e.g. `const DEFAULT: AB = "A"`),
	// while narrowing within the initializer expression itself (`p = typeof x === "string" ? x.toUpperCase() : ""`) still applies.
	field_boundary := _enclosing_class_field_init_node(f, node_id)

	target := Flow_Target{
		base_sym = canon_sym,
		valid    = true,
	}
	if field_boundary != syntax.NODE_ID_NONE {
		return _run_flow_walk_bounded(c, file_id, f, flow_id, target, effective_declared, param_init_t if (param_init_t != declared_t && effective_declared == declared_t) else effective_declared, field_boundary)
	}
	if param_init_t != declared_t && effective_declared == declared_t {
		return _run_flow_walk_with_initial(c, file_id, f, flow_id, target, declared_t, param_init_t)
	}
	return _run_flow_walk(c, file_id, f, flow_id, target, effective_declared)
}

@(private = "file", require_results)
_enclosing_class_field_init_node :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> syntax.Node_Id {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return syntax.NODE_ID_NONE
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return syntax.NODE_ID_NONE
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Property_Definition:
			if n != nil && n.value != nil {
				return cur
			}
			return syntax.NODE_ID_NONE
		case ^ast.Accessor_Property:
			if n != nil && n.value != nil {
				return cur
			}
			return syntax.NODE_ID_NONE
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block, ^ast.Program:
			return syntax.NODE_ID_NONE
		}
		if int(cur) >= len(f.parents) {
			return syntax.NODE_ID_NONE
		}
		cur = f.parents[cur]
	}
	return syntax.NODE_ID_NONE
}

@(private = "file", require_results)
_run_flow_walk_bounded :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	target: Flow_Target,
	declared_t: ct.Type_Id,
	initial_t: ct.Type_Id,
	field_boundary: syntax.Node_Id,
) -> ct.Type_Id {
	fs := &c.flow_state
	shared_start := len(fs.shared_flows)
	defer _flow_shared_truncate(fs, shared_start)

	h1, h2 := _flow_walk_base_hash(file_id, target, declared_t, initial_t, false)
	w := _Flow_Walk{
		c                    = c,
		file_id              = file_id,
		f                    = f,
		target               = target,
		declared_type        = declared_t,
		initial_type         = initial_t,
		target_h1            = h1,
		target_h2            = h2,
		class_field_boundary = field_boundary,
		has_field_boundary   = true,
		shared_start         = shared_start,
	}
	res := _get_type_at_flow_node(&w, flow_id)
	if w.bailed || res.type_id == ct.TYPE_NONE {
		return declared_t
	}
	if res.type_id == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_NEVER if w.hard_never else declared_t
	}
	return res.type_id
}

// Compute the control-flow-narrowed type of a `this` expression.
@(require_results)
get_flow_type_of_this :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.This_Expr,
	declared_t: ct.Type_Id,
) -> ct.Type_Id {
	if c == nil || c.pb == nil || e == nil || c.flow_state.disabled || c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return declared_t
	}
	if declared_t == ct.TYPE_NONE || declared_t == ct.TYPE_ERROR || declared_t == ct.TYPE_ANY {
		return declared_t
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || e.id == syntax.NODE_ID_NONE || int(e.id) >= len(f.node_flow) {
		return declared_t
	}
	flow_id := f.node_flow[e.id]
	if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
		return declared_t
	}
	start_fn := f.flow_nodes[flow_id]
	if .Start in start_fn.flags {
		ant := binder.flow_node_antecedent(start_fn)
		can_cross_arrow := false
		if ant != binder.FLOW_ID_NONE && start_fn.node != syntax.NODE_ID_NONE && int(start_fn.node) < len(f.nodes) {
			if _, is_arrow := f.nodes[start_fn.node].(^ast.Arrow_Function_Expr); is_arrow {
				can_cross_arrow = true
			}
		}
		if !can_cross_arrow {
			return declared_t
		}
	}
	target := Flow_Target{base_kind = .This, valid = true}
	return _run_flow_walk(c, file_id, f, flow_id, target, declared_t)
}

// Compute the control-flow-narrowed type of a static, computed, or private member access (`obj.prop`, `obj["k"]`, `this.x`).
@(require_results)
get_flow_type_of_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	declared_t: ct.Type_Id,
) -> ct.Type_Id {
	if c == nil || c.pb == nil || expr == nil || c.flow_state.disabled || c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return declared_t
	}
	if declared_t == ct.TYPE_NONE || declared_t == ct.TYPE_ERROR {
		return declared_t
	}
	// Pure non-reference callable object types (anonymous functions/methods with no extra
	// properties) cannot be refined further by control-flow analysis.
	if h := ct.store_header(&c.store, declared_t); h != nil && h.kind == .Object && .Reference not_in h.object_flags {
		if obj := ct.store_object(&c.store, declared_t); obj != nil &&
			len(ct.object_call_sigs(&c.store, obj)) > 0 && len(ct.object_props(&c.store, obj)) == 0 {
			return declared_t
		}
	}
	node_id := ast.expr_id(expr)
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.node_flow) {
		return declared_t
	}
	flow_id := f.node_flow[node_id]
	if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
		return declared_t
	}
	// Member targets (`prop_len > 0`) never cross `.Start` closure boundaries.
	if .Start in f.flow_nodes[flow_id].flags {
		return declared_t
	}
	target := _extract_flow_target(c, file_id, expr)
	if !target.valid {
		return declared_t
	}
	return _run_flow_walk(c, file_id, f, flow_id, target, declared_t)
}

// Return true iff `flow_id` is reachable from a `.Start` node (recognizing `.Unreachable`,
// `never`-returning `.Call` nodes, `asserts` of `false`, and exhaustive `.Switch_Clause` bypasses).
@(require_results)
is_flow_reachable :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	flow_id: binder.Flow_Id,
) -> bool {
	if c == nil || c.pb == nil {
		return true
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
		return false
	}
	memo_start := len(c.flow_state.bool_memo)
	defer if len(c.flow_state.bool_memo) != memo_start {
		resize(&c.flow_state.bool_memo, memo_start)
	}
	depth := 0
	return _is_flow_reachable_walk(c, file_id, f, flow_id, memo_start, &depth)
}

// Return true iff `sym_id` is definitely assigned on every reachable path to `flow_id`.
@(require_results)
is_symbol_definitely_assigned :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if c == nil || c.pb == nil || sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
		return true
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	memo_start := len(c.flow_state.bool_memo)
	defer if len(c.flow_state.bool_memo) != memo_start {
		resize(&c.flow_state.bool_memo, memo_start)
	}
	depth := 0
	return _is_da_walk(c, file_id, f, flow_id, canon, memo_start, &depth)
}

// Return true iff `stmt` (or a statement list) definitely terminates via `return`, `throw`,
// `never`-returning call, exhaustive `switch`, or terminating `if/else` / `try`.
@(private = "package", require_results)
stmt_list_terminates_with_flow :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
) -> bool {
	for s in stmts {
		if stmt_terminates_with_flow(c, file_id, s) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
stmt_terminates_with_flow :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt, ^ast.Throw_Stmt:
		return true
	case ^ast.Block_Stmt:
		return s != nil && stmt_list_terminates_with_flow(c, file_id, s.body)
	case ^ast.Expr_Stmt:
		if s == nil {
			return false
		}
		return _expr_terminates_control_flow(c, file_id, s.expression)
	case ^ast.If_Stmt:
		if s == nil {
			return false
		}
		unwrapped := ast.expr_without_parens(s.test)
		if bl, is_b := unwrapped.(^ast.Boolean_Literal); is_b && bl != nil {
			if bl.value {
				return stmt_terminates_with_flow(c, file_id, s.consequent)
			}
			return s.alternate != nil && stmt_terminates_with_flow(c, file_id, s.alternate)
		}
		return s.alternate != nil &&
			stmt_terminates_with_flow(c, file_id, s.consequent) &&
			stmt_terminates_with_flow(c, file_id, s.alternate)
	case ^ast.Switch_Stmt:
		return _switch_terminates_with_flow(c, file_id, s)
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.finalizer != nil && stmt_list_terminates_with_flow(c, file_id, s.finalizer.body) {
			return true
		}
		try_term := s.block != nil && stmt_list_terminates_with_flow(c, file_id, s.block.body)
		catch_term := s.handler == nil || (s.handler.body != nil && stmt_list_terminates_with_flow(c, file_id, s.handler.body.body))
		return try_term && catch_term
	case ^ast.Labeled_Stmt:
		return s != nil && stmt_terminates_with_flow(c, file_id, s.body)
	case ^ast.While_Stmt:
		if s != nil {
			if bl, is_b := ast.expr_without_parens(s.test).(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
				return !_stmt_contains_unlabeled_break(s.body)
			}
		}
	case ^ast.For_Stmt:
		if s != nil {
			always_true := s.test == nil
			if !always_true {
				if bl, is_b := ast.expr_without_parens(s.test).(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
					always_true = true
				}
			}
			if always_true {
				return !_stmt_contains_unlabeled_break(s.body)
			}
		}
	}
	return false
}

// Verify `strictPropertyInitialization` for all instance properties of a concrete class.
@(private = "package")
check_class_property_initialization :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
) {
	if c == nil || cls == nil || cls.body == nil {
		return
	}
	if !c.opts.strict_property_initialization || !c.opts.strict_null_checks {
		return
	}
	if (.Abstract in cls.flags) || (.Declare in cls.flags) {
		return
	}
	if f := binder.get_file(c.pb, file_id); f != nil && f.is_declaration_file {
		return
	}

	// Find constructor implementation body (if present).
	ctor_stmts: []ast.Stmt
	has_ctor := false
	for elem in cls.body.body {
		if md, ok := elem.(^ast.Method_Definition); ok && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
			ctor_stmts = md.value.body.statements
			has_ctor = true
			break
		}
	}

	for elem in cls.body.body {
		prop_key: ast.Property_Key
		prop_flags: ast.Class_Member_Flags
		prop_ann: ast.Ts_Type
		prop_val: ast.Expr
		prop_span: sp.Span
		is_prop := false

		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil {
				prop_key = el.key
				prop_flags = el.flags
				prop_ann = el.type_annotation
				prop_val = el.value
				prop_span = el.span
				is_prop = true
			}
		case ^ast.Accessor_Property:
			if el != nil {
				prop_key = el.key
				prop_flags = el.flags
				prop_ann = el.type_annotation
				prop_val = el.value
				prop_span = el.span
				is_prop = true
			}
		}
		if !is_prop {
			continue
		}
		if (.Static in prop_flags) || (.Abstract in prop_flags) || (.Declare in prop_flags) ||
			(.Optional in prop_flags) || (.Definite in prop_flags) || prop_val != nil {
			continue
		}
		if prop_ann == nil {
			continue
		}
		prop_t := get_type_from_type_annotation(c, file_id, prop_ann)
		if prop_t == ct.TYPE_NONE || prop_t == ct.TYPE_ANY || prop_t == ct.TYPE_UNKNOWN ||
			prop_t == ct.TYPE_VOID || prop_t == ct.TYPE_ERROR {
			continue
		}
		if is_type_assignable_to(c, ct.TYPE_UNDEFINED, prop_t) {
			continue
		}

		key_atom, key_ok := _class_prop_key_atom(c, file_id, prop_key, .Computed in prop_flags)
		if !key_ok {
			continue
		}

		assigned := false
		if has_ctor {
			res_a, _ := _ctor_stmts_assign_prop(c, file_id, ctor_stmts, key_atom)
			assigned = res_a
		}
		if !assigned {
			emit_diag(
				c,
				file_id,
				prop_span,
				diag.DIAG_T_DEFINITE_ASSIGNMENT,
				"property_not_initialized",
				type_string(c, prop_t),
				atom_str(c, key_atom),
				"property has no initializer and is not definitely assigned in the constructor",
			)
		}
	}
}

// =============================================================================
// Core CFG Walker
// =============================================================================

@(private = "package", require_results)
_run_flow_walk :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	target: Flow_Target,
	declared_t: ct.Type_Id,
) -> ct.Type_Id {
	fs := &c.flow_state
	shared_start := len(fs.shared_flows)
	defer _flow_shared_truncate(fs, shared_start)

	h1, h2 := _flow_walk_base_hash(file_id, target, declared_t, declared_t, false)
	w := _Flow_Walk{
		c             = c,
		file_id       = file_id,
		f             = f,
		target        = target,
		declared_type = declared_t,
		initial_type  = declared_t,
		target_h1     = h1,
		target_h2     = h2,
		shared_start  = shared_start,
	}
	res := _get_type_at_flow_node(&w, flow_id)
	if w.bailed || res.type_id == ct.TYPE_NONE {
		return declared_t
	}
	// If the point itself is unreachable (e.g. after `never` return), preserve declared type
	// to avoid cascading false errors on dead code, while keeping genuine narrowed `never`
	// from exhaustive discrimination (e.g. `default: const _: never = x;`).
	if res.type_id == ct.TYPE_SILENT_NEVER {
		return declared_t
	}
	// Preserve real `TYPE_NEVER` when `instanceof` produces a disjoint-property `never`
	// intersection (e.g. `I & RegExp` -> `TS2339: Property 'global' does not exist on type 'never'`),
	// while keeping other CFA-narrowed `never` silent for downstream template/Svelte compatibility.
	if res.type_id == ct.TYPE_NEVER && declared_t != ct.TYPE_NEVER && !w.hard_never {
		return ct.TYPE_SILENT_NEVER
	}
	return res.type_id
}

@(private = "file", require_results)
_is_evolving_array_length_access :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> bool {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	pid := f.parents[node_id]
	if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
		return false
	}
	if sm, is_sm := f.nodes[pid].(^ast.Static_Member_Expr); is_sm && sm != nil && ast.expr_id(sm.object) == node_id {
		return sm.property.name == "length"
	}
	return false
}

@(private = "file", require_results)
_run_evolving_array_walk_checked :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
) -> (ct.Type_Id, bool) {
	fs := &c.flow_state
	shared_start := len(fs.shared_flows)
	defer _flow_shared_truncate(fs, shared_start)

	target := Flow_Target{
		base_sym = sym_id,
		valid    = true,
	}
	h1, h2 := _flow_walk_base_hash(file_id, target, ct.TYPE_NEVER, ct.TYPE_NEVER, true)
	w := _Flow_Walk{
		c             = c,
		file_id       = file_id,
		f             = f,
		target        = target,
		declared_type = ct.TYPE_NEVER,
		initial_type  = ct.TYPE_NEVER,
		target_h1     = h1,
		target_h2     = h2,
		shared_start  = shared_start,
		is_evolving   = true,
	}
	res := _get_type_at_flow_node(&w, flow_id)
	elem_t := res.type_id
	undetermined := w.bailed || res.incomplete || elem_t == ct.TYPE_NONE || elem_t == ct.TYPE_NEVER || elem_t == ct.TYPE_SILENT_NEVER
	if w.bailed || elem_t == ct.TYPE_NONE || elem_t == ct.TYPE_SILENT_NEVER {
		elem_t = ct.TYPE_NEVER
	}
	if !c.opts.strict_null_checks && elem_t == ct.TYPE_NEVER {
		elem_t = ct.TYPE_ANY
	}
	return make_array_type(c, elem_t, false), undetermined
}

@(private = "file", require_results)
_is_evolving_any_local :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	sym_id: binder.Symbol_Id,
) -> (ct.Type_Id, bool) {
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || sym.value_declaration.file != file_id {
		return ct.TYPE_ANY, false
	}
	if (.Const_Variable in sym.flags) || (.Export_Value in sym.flags) || (.Ambient in sym.flags) {
		return ct.TYPE_ANY, false
	}
	if (sym.flags & {.Block_Scoped_Variable, .Function_Scoped_Variable}) == {} {
		return ct.TYPE_ANY, false
	}
	decl_node := sym.value_declaration.node
	if decl_node == syntax.NODE_ID_NONE || int(decl_node) >= len(f.nodes) {
		return ct.TYPE_ANY, false
	}
	vd, is_vd := f.nodes[decl_node].(^ast.Variable_Declarator)
	if !is_vd || vd == nil || vd.type_annotation != nil {
		return ct.TYPE_ANY, false
	}
	if _, is_bi := vd.binding.(^ast.Binding_Ident); !is_bi {
		return ct.TYPE_ANY, false
	}
	// A `for (let k of iterable)` or `for (let k in obj)` loop binding has `vd.init == nil`
	// but is initialized by the loop, NOT an uninitialized evolving `any` local!
	if vd.init == nil && int(decl_node) < len(f.parents) {
		vdecl_id := f.parents[decl_node]
		if vdecl_id != syntax.NODE_ID_NONE && int(vdecl_id) < len(f.parents) {
			gp_id := f.parents[vdecl_id]
			if gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) {
				#partial switch _ in f.nodes[gp_id] {
				case ^ast.For_Of_Stmt, ^ast.For_In_Stmt:
					return ct.TYPE_ANY, false
				}
			}
		}
	}
	init_t := ct.TYPE_UNDEFINED
	if vd.init != nil {
		unw := ast.expr_without_parens(vd.init)
		#partial switch e in unw {
		case ^ast.Null_Literal:
			init_t = ct.TYPE_NULL
		case ^ast.Ident_Ref:
			if e != nil && e.name == "undefined" {
				init_t = ct.TYPE_UNDEFINED
			} else {
				return ct.TYPE_ANY, false
			}
		case:
			return ct.TYPE_ANY, false
		}
	}
	if !_is_symbol_mutated_in_file(c, file_id, sym_id) {
		return ct.TYPE_ANY, false
	}
	return init_t, true
}

@(private = "file", require_results)
_run_evolving_any_walk_checked :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
	init_t: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	fs := &c.flow_state
	shared_start := len(fs.shared_flows)
	defer _flow_shared_truncate(fs, shared_start)

	target := Flow_Target{
		base_sym = sym_id,
		valid    = true,
	}
	h1, h2 := _flow_walk_base_hash(file_id, target, ct.TYPE_ANY, init_t, true)
	w := _Flow_Walk{
		c               = c,
		file_id         = file_id,
		f               = f,
		target          = target,
		declared_type   = ct.TYPE_ANY,
		initial_type    = init_t,
		target_h1       = h1,
		target_h2       = h2,
		shared_start    = shared_start,
		is_evolving_any = true,
	}
	res := _get_type_at_flow_node(&w, flow_id)
	if w.bailed || res.type_id == ct.TYPE_NONE || res.type_id == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_ANY, w.hit_closure_any
	}
	return res.type_id, w.hit_closure_any
}

@(private = "file", require_results)
_formal_param_default_initial_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	canon_sym: binder.Symbol_Id,
	declared_t: ct.Type_Id,
) -> ct.Type_Id {
	if !c.opts.strict_null_checks || !ct.is_nullable_type(&c.store, declared_t) {
		return declared_t
	}
	sym := binder.get_symbol(c.pb, canon_sym)
	if sym == nil || sym.value_declaration.file != file_id || sym.value_declaration.node == syntax.NODE_ID_NONE {
		return declared_t
	}
	if int(sym.value_declaration.node) >= len(f.nodes) {
		return declared_t
	}
	fp, is_fp := f.nodes[sym.value_declaration.node].(^ast.Formal_Parameter)
	if !is_fp || fp == nil || fp.initializer == nil {
		return declared_t
	}
	init_t := _get_cached_node_type(c, file_id, ast.expr_id(fp.initializer))
	if init_t == ct.TYPE_NONE {
		return declared_t
	}
	if ct.type_contains_flag(&c.store, init_t, {.Undefined, .Any}) {
		return declared_t
	}
	return _strip_undefined_type(c, declared_t)
}

@(private = "file", require_results)
_run_flow_walk_with_initial :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	target: Flow_Target,
	declared_t: ct.Type_Id,
	initial_t: ct.Type_Id,
) -> ct.Type_Id {
	fs := &c.flow_state
	shared_start := len(fs.shared_flows)
	defer _flow_shared_truncate(fs, shared_start)

	h1, h2 := _flow_walk_base_hash(file_id, target, declared_t, initial_t, false)
	w := _Flow_Walk{
		c             = c,
		file_id       = file_id,
		f             = f,
		target        = target,
		declared_type = declared_t,
		initial_type  = initial_t,
		target_h1     = h1,
		target_h2     = h2,
		shared_start  = shared_start,
	}
	res := _get_type_at_flow_node(&w, flow_id)
	if w.bailed || res.type_id == ct.TYPE_NONE {
		return declared_t
	}
	if res.type_id == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_NEVER if w.hard_never else ct.TYPE_SILENT_NEVER
	}
	return res.type_id
}

@(private = "package", require_results)
_get_type_at_flow_node :: proc(w: ^_Flow_Walk, start_flow: binder.Flow_Id) -> Flow_Result {
	if w.bailed || w.depth >= FLOW_DEPTH_LIMIT {
		w.bailed = true
		_flow_memo_taint(&w.c.flow_memo, 0)
		return Flow_Result{type_id = w.declared_type}
	}
	w.depth += 1
	defer w.depth -= 1

	c := w.c
	f := w.f
	fs := &c.flow_state
	memo := &c.flow_memo

	frame := _flow_memo_begin(memo)
	if len(c.resolution_stack) > 0 || fs.eval_depth > 0 || len(fs.reduce_labels) > 0 {
		_flow_memo_taint(memo, 0)
	}

	flow_id := start_flow
	shared_flow := binder.FLOW_ID_NONE
	memo_checkpoint := binder.FLOW_ID_NONE
	// Read-only lookups into already-cached untainted `flow_memo` entries are safe during
	// `fs.eval_depth > 0` whenever we are outside active loops, reduce labels, and type resolution.
	// Stores remain strictly untainted-only (`fs.eval_depth == 0`, `len(fs.active_loops) == 0`,
	// `len(fs.reduce_labels) == 0`, `len(c.resolution_stack) == 0`).
	can_read_memo := !memo.disabled && len(fs.active_loops) == 0 && len(fs.reduce_labels) == 0 &&
		len(c.resolution_stack) == 0 && !w.has_field_boundary
	can_store_memo := can_read_memo && fs.eval_depth == 0

	steps := 0
	max_steps := len(f.flow_nodes)
	for {
		if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
			_ = _flow_memo_end(memo, frame)
			return Flow_Result{type_id = w.initial_type}
		}
		steps += 1
		w.total_steps += 1
		if w.total_steps > FLOW_TOTAL_STEPS_LIMIT {
			w.bailed = true
			_flow_memo_taint(memo, 0)
			_ = _flow_memo_end(memo, frame)
			return Flow_Result{type_id = w.declared_type}
		}
		if steps > max_steps {
			_flow_memo_taint(memo, 0)
			_ = _flow_memo_end(memo, frame)
			return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
		}
		fn := f.flow_nodes[flow_id]
		flags := fn.flags
		is_checkpoint := (.Shared in flags) || (.Branch_Label in flags) || (.Loop_Label in flags)

		// Stop walking past the enclosing class property initializer boundary!
		if w.has_field_boundary && fn.node != syntax.NODE_ID_NONE &&
			fn.node != w.class_field_boundary && !_node_is_descendant_of(f, fn.node, w.class_field_boundary) {
			_flow_memo_taint(memo, 0)
			_ = _flow_memo_end(memo, frame)
			return Flow_Result{type_id = w.initial_type}
		}

		// 1. Cross-walk persistent `flowmemo` lookup at checkpoint nodes.
		if is_checkpoint && can_read_memo {
			if cached_t, hit_ok := _flow_memo_lookup(memo, w.file_id, flow_id, w.target_h1, w.target_h2); hit_ok {
				if shared_flow != binder.FLOW_ID_NONE && shared_flow != flow_id {
					_flow_shared_push(fs, w.shared_start, Flow_Shared_Entry{
						flow_id    = shared_flow,
						type_id    = cached_t,
						incomplete = false,
					})
				}
				is_pure := _flow_memo_end(memo, frame)
				if is_pure && can_store_memo && memo_checkpoint != binder.FLOW_ID_NONE && memo_checkpoint != flow_id &&
					len(fs.active_loops) == 0 && len(fs.reduce_labels) == 0 && len(c.resolution_stack) == 0 && fs.eval_depth == 0 {
					_flow_memo_store(memo, w.file_id, memo_checkpoint, w.target_h1, w.target_h2, cached_t)
				}
				return Flow_Result{type_id = cached_t, incomplete = false}
			}
			if can_store_memo && memo_checkpoint == binder.FLOW_ID_NONE {
				memo_checkpoint = flow_id
			}
		}

		// 2. Intra-walk shared-node memoization (linear <= 16, open-addressed index > 16).
		// Safe inside `.Reduce_Label` scopes because `.Reduce_Label` isolates `w.shared_start`
		// and truncates its entries on exit.
		if .Shared in flags {
			if cached_shared, found_shared := _flow_shared_lookup(fs, w.shared_start, flow_id); found_shared {
				hit := Flow_Result{
					type_id    = cached_shared.type_id,
					incomplete = cached_shared.incomplete,
				}
				if hit.incomplete {
					_flow_memo_taint(memo, 0)
				}
				if shared_flow != binder.FLOW_ID_NONE && shared_flow != flow_id {
					_flow_shared_push(fs, w.shared_start, Flow_Shared_Entry{
						flow_id    = shared_flow,
						type_id    = hit.type_id,
						incomplete = hit.incomplete,
					})
				}
				is_pure := _flow_memo_end(memo, frame)
				if is_pure && can_store_memo && !hit.incomplete && !w.bailed && memo_checkpoint != binder.FLOW_ID_NONE &&
					len(fs.active_loops) == 0 && len(fs.reduce_labels) == 0 && len(c.resolution_stack) == 0 && fs.eval_depth == 0 {
					_flow_memo_store(memo, w.file_id, memo_checkpoint, w.target_h1, w.target_h2, hit.type_id)
				}
				return hit
			}
			if shared_flow == binder.FLOW_ID_NONE {
				shared_flow = flow_id
			}
		}

		res: Flow_Result
		has_res := false

		if .Assignment in flags {
			assign_res, matched := _get_type_at_flow_assignment(w, flow_id, fn)
			if !matched {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
			// Widen literal unions (e.g. `"en" | "er"` -> `string`) on compound assignments (`+=`, `-=`, `++`, `--`)
			// because `ct.widen_literal_type` only widens single literals.
			if fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
				is_compound_assign := false
				is_add_assign := false
				if _, is_upd := f.nodes[fn.node].(^ast.Update_Expr); is_upd {
					is_compound_assign = true
				} else if int(fn.node) < len(f.parents) {
					par_id := f.parents[fn.node]
					if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
						if par, is_ae := f.nodes[par_id].(^ast.Assignment_Expr); is_ae && par != nil &&
							par.op != .Assign && !syntax.assignment_op_is_logical(par.op) {
							is_compound_assign = true
							is_add_assign = par.op == .Addition
						}
					}
				}
				if is_compound_assign && assign_res.type_id != ct.TYPE_NONE && assign_res.type_id != ct.TYPE_NEVER {
					if is_add_assign && _is_all_string_like(c, assign_res.type_id) {
						assign_res.type_id = ct.TYPE_STRING
					} else {
						assign_res.type_id = _widen_non_fresh_literals_to_primitives(c, assign_res.type_id)
					}
				}
			}
			res = assign_res
			has_res = true
		} else if .Call in flags {
			if w.is_evolving {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
			call_res, matched := _get_type_at_flow_call(w, fn)
			if !matched {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
			res = call_res
			has_res = true
		} else if (flags & binder.FLOW_FLAGS_CONDITION) != {} {
			if w.is_evolving {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
			save_cur := w.cur_flow
			w.cur_flow = flow_id
			res = _get_type_at_flow_condition(w, fn)
			w.cur_flow = save_cur
			has_res = true
		} else if .Switch_Clause in flags {
			if w.is_evolving {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
			res = _get_type_at_switch_clause(w, fn)
			has_res = true
		} else if .Branch_Label in flags {
			edges := _get_branch_antecedents(f, flow_id, fn, fs.reduce_labels[:])
			if len(edges) == 0 {
				res = Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
				has_res = true
			} else if len(edges) == 1 {
				if edges[0] == flow_id {
					res = Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
					has_res = true
				} else {
					flow_id = edges[0]
					continue
				}
			} else {
				res = _get_type_at_branch_label(w, edges)
				has_res = true
			}
		} else if .Loop_Label in flags {
			edges := binder.flow_node_edges(fn, f.flow_edges)
			if len(edges) == 0 {
				res = Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
				has_res = true
			} else if len(edges) == 1 {
				if edges[0] == flow_id {
					res = Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
					has_res = true
				} else {
					flow_id = edges[0]
					continue
				}
			} else {
				res = _get_type_at_loop_label(w, flow_id, edges)
				has_res = true
			}
		} else if .Array_Mutation in flags {
			if w.is_evolving {
				mut_res, matched := _get_type_at_array_mutation(w, fn)
				if matched {
					res = mut_res
					has_res = true
				} else {
					flow_id = binder.flow_node_antecedent(fn)
					continue
				}
			} else {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if .Reduce_Label in flags {
			_flow_memo_taint(memo, 0)
			save_shared_start := w.shared_start
			w.shared_start = len(fs.shared_flows)
			_, _ = append(&fs.reduce_labels, fn.edge_count)
			res = _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
			_ = pop(&fs.reduce_labels)
			_flow_shared_truncate(fs, w.shared_start)
			w.shared_start = save_shared_start
			has_res = true
		} else if .Start in flags {
			// Check enclosing flow for closures / arrow functions / class expression methods
			// when target is an immutable outer binding or lexically captured `this` inside an arrow function.
			ant := _resolve_start_antecedent(f, fn)
			if ant != binder.FLOW_ID_NONE && w.target.prop_len == 0 {
				if _flow_target_is_this(w.target) {
					if fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
						if _, is_arrow := f.nodes[fn.node].(^ast.Arrow_Function_Expr); is_arrow {
							flow_id = ant
							continue
						}
					}
				} else if w.target.is_destr_pattern {
					if _can_pattern_cross_closure(c, w.file_id, fn.node, w.target.destr_pattern) {
						flow_id = ant
						continue
					}
				} else if _flow_target_is_symbol(w.target) && _can_flow_cross_closure(c, w.file_id, fn.node, w.target.base_sym, w.is_evolving_any) {
					w.crossed_closure = true
					flow_id = ant
					continue
				}
			}
			is_nested_closure := w.crossed_closure
			if !is_nested_closure && w.is_evolving_any && _flow_target_is_symbol(w.target) {
				if fn.node != syntax.NODE_ID_NONE {
					if sym := binder.get_symbol(c.pb, w.target.base_sym); sym != nil && sym.value_declaration.file == w.file_id &&
						!_node_is_descendant_of(f, sym.value_declaration.node, fn.node) {
						is_nested_closure = true
					}
				} else if ant != binder.FLOW_ID_NONE {
					is_nested_closure = true
				}
			}
			if w.is_evolving_any && is_nested_closure {
				// Captured outer evolving-any variable read inside a closure where CFA cannot determine its type (TS7005).
				w.hit_closure_any = true
				res = Flow_Result{type_id = ct.TYPE_ANY}
			} else {
				res = Flow_Result{type_id = w.initial_type}
			}
			has_res = true
		} else {
			// .Unreachable
			res = Flow_Result{type_id = ct.TYPE_SILENT_NEVER}
			has_res = true
		}

		if has_res {
			if res.incomplete || w.bailed {
				_flow_memo_taint(memo, 0)
			}
			is_pure := _flow_memo_end(memo, frame)
			if shared_flow != binder.FLOW_ID_NONE && !w.bailed {
				_flow_shared_push(fs, w.shared_start, Flow_Shared_Entry{
					flow_id    = shared_flow,
					type_id    = res.type_id,
					incomplete = res.incomplete,
				})
			}
			if is_pure && can_store_memo && !res.incomplete && !w.bailed && memo_checkpoint != binder.FLOW_ID_NONE &&
				len(fs.active_loops) == 0 && len(fs.reduce_labels) == 0 && len(c.resolution_stack) == 0 && fs.eval_depth == 0 {
				_flow_memo_store(memo, w.file_id, memo_checkpoint, w.target_h1, w.target_h2, res.type_id)
			}
			return res
		}
	}
}

@(private = "file", require_results)
_get_branch_antecedents :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	fn: binder.Flow_Node,
	active_reduces: []u32,
) -> []binder.Flow_Id {
	for i := len(active_reduces) - 1; i >= 0; i -= 1 {
		ridx := int(active_reduces[i])
		if ridx >= 0 && ridx < len(f.reduce_labels) {
			rd := f.reduce_labels[ridx]
			if rd.target == flow_id {
				start := int(rd.edge_start)
				end := start + int(rd.edge_count)
				if start >= 0 && end <= len(f.flow_edges) {
					return f.flow_edges[start:end]
				}
				return nil
			}
		}
	}
	return binder.flow_node_edges(fn, f.flow_edges)
}

// Allow narrowing of captured outer `const` variables AND never-reassigned `let`/`var`/parameter
// bindings declared outside the closure (sound: zero write references in the file).
@(private = "file", require_results)
_resolve_start_antecedent :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	fn: binder.Flow_Node,
) -> binder.Flow_Id {
	if ant := binder.flow_node_antecedent(fn); ant != binder.FLOW_ID_NONE {
		return ant
	}
	// Class methods inside class expressions (e.g. `if (x !== null) return class { m() { x.length } }`)
	// have an isolated `.Start` node in the binder; resolve the enclosing expression/statement's flow!
	if f == nil || fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.parents) {
		return binder.FLOW_ID_NONE
	}
	md_id := f.parents[fn.node]
	if md_id == syntax.NODE_ID_NONE || int(md_id) >= len(f.nodes) {
		return binder.FLOW_ID_NONE
	}
	if _, is_md := f.nodes[md_id].(^ast.Method_Definition); !is_md {
		return binder.FLOW_ID_NONE
	}
	cur := f.parents[md_id]
	cls_id := syntax.NODE_ID_NONE
	for _ in 0 ..< 4 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return binder.FLOW_ID_NONE
		}
		if _, is_cls := f.nodes[cur].(^ast.Class_Node); is_cls {
			cls_id = cur
			break
		}
		if int(cur) >= len(f.parents) {
			return binder.FLOW_ID_NONE
		}
		cur = f.parents[cur]
	}
	if cls_id == syntax.NODE_ID_NONE || int(cls_id) >= len(f.parents) {
		return binder.FLOW_ID_NONE
	}
	anc := f.parents[cls_id]
	for _ in 0 ..< 16 {
		if anc == syntax.NODE_ID_NONE || int(anc) >= len(f.nodes) {
			return binder.FLOW_ID_NONE
		}
		if int(anc) < len(f.node_flow) && f.node_flow[anc] != binder.FLOW_ID_NONE {
			return f.node_flow[anc]
		}
		#partial switch _ in f.nodes[anc] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Block_Stmt, ^ast.Program:
			return binder.FLOW_ID_NONE
		}
		if int(anc) >= len(f.parents) {
			return binder.FLOW_ID_NONE
		}
		anc = f.parents[anc]
	}
	return binder.FLOW_ID_NONE
}

@(private = "file", require_results)
_can_flow_cross_closure :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	closure_node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
	allow_multi_assign: bool = false,
) -> bool {
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return false
	}
	is_const := .Const_Variable in sym.flags
	// Symbols declared in another file (imports/globals): only cross closure if `const`.
	if sym.value_declaration.file != file_id {
		return is_const
	}
	// Only cross into enclosing flow if the symbol is NOT declared inside this closure.
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return false
	}
	if _node_is_descendant_of(f, sym.value_declaration.node, closure_node_id) {
		return false
	}
	// If non-const, allow crossing when never mutated in this file OR when every mutation
	// strictly precedes `closure_node_id` in the same function container (and outside any
	// loop enclosing `closure_node_id` without enclosing `sym`'s declaration — matching tsgo).
	// Ambient non-const variables (`declare var x`) can be mutated externally and must NEVER cross closures!
	if !is_const {
		if (.Ambient in sym.flags) || (sym.flags & binder.SYMBOL_VARIABLE_MASK) == {} {
			return false
		}
		if _is_symbol_mutated_in_file(c, file_id, sym_id) {
			return _is_symbol_safe_after_last_assignment(c, file_id, f, closure_node_id, sym_id, sym, allow_multi_assign)
		}
	}
	return true
}

@(private = "file", require_results)
_is_formal_param_decl :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> bool {
	cur := node_id
	for _ in 0 ..< 16 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Formal_Parameter, ^ast.Formal_Parameter_Rest:
			return true
		case ^ast.Variable_Declaration, ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Block_Stmt, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_flow_node_mutates_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
	decl_node: syntax.Node_Id,
) -> bool {
	if node_id == syntax.NODE_ID_NONE || node_id == decl_node || int(node_id) >= len(f.nodes) {
		return false
	}
	#partial switch n in f.nodes[node_id] {
	case ^ast.Ident_Ref:
		if n != nil {
			if atom, ok := lookup_pb_atom(c, n.name); ok {
				sid := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				return sid != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, sid) == sym_id
			}
		}
	case ^ast.Ts_Non_Null_Expr:
		if n != nil {
			if ir, ok := ast.expr_without_parens(n.expression).(^ast.Ident_Ref); ok && ir != nil {
				if atom, ok2 := lookup_pb_atom(c, ir.name); ok2 {
					sid := binder.resolve_name(c.pb, file_id, ir.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
					return sid != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, sid) == sym_id
				}
			}
		}
	case ^ast.Update_Expr:
		if n != nil {
			#partial switch t in n.argument {
			case ^ast.Ident_Ref:
				if t != nil {
					if atom, ok := lookup_pb_atom(c, t.name); ok {
						sid := binder.resolve_name(c.pb, file_id, t.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
						return sid != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, sid) == sym_id
					}
				}
			case ^ast.Ts_Non_Null_Expr:
				if t != nil {
					if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok && ir != nil {
						if atom, ok2 := lookup_pb_atom(c, ir.name); ok2 {
							sid := binder.resolve_name(c.pb, file_id, ir.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
							return sid != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, sid) == sym_id
						}
					}
				}
			}
		}
	case ^ast.Variable_Declarator:
		if n != nil {
			ds := _node_symbol(c, file_id, n.id)
			return ds != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, ds) == sym_id
		}
	case ^ast.Binding_Ident:
		if n != nil {
			bs := _node_symbol(c, file_id, n.id)
			return bs != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, bs) == sym_id
		}
	}
	return false
}

// Sound effectively-const closure narrowing for deferred single-assignment `let` bindings
// (`let storage: S | undefined; try { storage = getStorage(); } catch { return; }`) and
// single-default-normalized formal parameters (`if (!x) x = fallback;`):
// a closure at `closure_node_id` inherits narrowed enclosing flow when the binding has
// no initializer (or is a parameter) and its sole mutation in the file occurs strictly
// before `closure_node_id`, in the same function container as `sym`'s declaration, and
// not inside a loop enclosing `closure_node_id` that does not also enclose `sym`'s
// declaration.
@(private = "file", require_results)
_is_symbol_safe_after_last_assignment :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	closure_node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
	sym: ^binder.Check_Symbol,
	allow_multi_assign: bool = false,
) -> bool {
	if closure_node_id == syntax.NODE_ID_NONE || int(closure_node_id) >= len(f.nodes) {
		return false
	}
	decl_node := sym.value_declaration.node
	if decl_node == syntax.NODE_ID_NONE || int(decl_node) >= len(f.nodes) {
		return false
	}
	is_let_var := false
	if .Block_Scoped_Variable in sym.flags {
		if vd, is_vd := f.nodes[decl_node].(^ast.Variable_Declarator); is_vd && vd != nil {
			is_let_var = true
		}
	}
	is_param := !is_let_var && _is_formal_param_decl(f, decl_node)
	if !is_let_var && !is_param {
		return false
	}
	closure_span := ast.node_span(f.nodes[closure_node_id])
	decl_fn := _enclosing_flow_container(f, decl_node)

	assign_count := 0
	for fn in f.flow_nodes {
		if .Assignment not_in fn.flags {
			continue
		}
		if !_flow_node_mutates_sym(c, file_id, f, fn.node, sym_id, decl_node) {
			continue
		}
		assign_count += 1
		if !allow_multi_assign && assign_count > 1 {
			return false
		}
		assign_span := ast.node_span(f.nodes[fn.node])
		if assign_span.end > closure_span.start {
			return false
		}
		if _enclosing_flow_container(f, fn.node) != decl_fn {
			return false
		}
		// Reject if the assignment is inside a loop that encloses the closure without enclosing `decl_node`.
		cur := fn.node
		for _ in 0 ..< 128 {
			if cur == syntax.NODE_ID_NONE || cur == decl_fn || int(cur) >= len(f.parents) {
				break
			}
			par := f.parents[cur]
			if par == syntax.NODE_ID_NONE || par == decl_fn || int(par) >= len(f.nodes) {
				break
			}
			#partial switch _ in f.nodes[par] {
			case ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt:
				if !_node_is_descendant_of(f, decl_node, par) && _node_is_descendant_of(f, closure_node_id, par) {
					return false
				}
			}
			cur = par
		}
	}
	return assign_count >= 1
}

@(private = "file", require_results)
_can_pattern_cross_closure :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	closure_node_id: syntax.Node_Id,
	pattern_node_id: syntax.Node_Id,
) -> bool {
	f := binder.get_file(c.pb, file_id)
	if f == nil || pattern_node_id == syntax.NODE_ID_NONE {
		return false
	}
	return !_node_is_descendant_of(f, pattern_node_id, closure_node_id)
}

@(private = "package", require_results)
_node_is_descendant_of :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	ancestor_id: syntax.Node_Id,
) -> bool {
	cur := node_id
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.parents) {
			break
		}
		if cur == ancestor_id {
			return true
		}
		cur = f.parents[cur]
	}
	return false
}

// =============================================================================
// Branch & Loop Joins
// =============================================================================

@(private = "file", require_results)
_get_type_at_branch_label :: proc(
	w: ^_Flow_Walk,
	edges: []binder.Flow_Id,
) -> Flow_Result {
	c := w.c
	f := w.f

	buf: [dynamic; 16]ct.Type_Id
	heap_buf: [dynamic]ct.Type_Id
	use_heap := false
	defer if use_heap {
		delete(heap_buf)
	}

	seen_incomplete := false
	bypass_flow := binder.FLOW_ID_NONE

	for ant in edges {
		if ant == binder.FLOW_ID_NONE || int(ant) >= len(f.flow_nodes) {
			continue
		}
		ant_fn := f.flow_nodes[ant]
		if .Unreachable in ant_fn.flags {
			continue
		}
		// Defer empty switch bypass clauses so we only check switch exhaustiveness if needed.
		if .Switch_Clause in ant_fn.flags {
			cs, ce := binder.flow_switch_clause_range(ant_fn)
			if cs == ce && bypass_flow == binder.FLOW_ID_NONE {
				bypass_flow = ant
				continue
			}
		}

		sub := _get_type_at_flow_node(w, ant)
		if w.bailed {
			return Flow_Result{type_id = w.declared_type}
		}
		if sub.type_id == ct.TYPE_SILENT_NEVER {
			continue
		}
		if !w.is_evolving && sub.type_id == w.declared_type && w.declared_type == w.initial_type && !sub.incomplete {
			return Flow_Result{type_id = w.declared_type}
		}
		if sub.incomplete {
			seen_incomplete = true
		}
		_push_type_unique(&buf, &heap_buf, &use_heap, c.heap_alloc, sub.type_id)
	}

	if bypass_flow != binder.FLOW_ID_NONE {
		bfn := f.flow_nodes[bypass_flow]
		sw_exhausted := false
		if bfn.node != syntax.NODE_ID_NONE && int(bfn.node) < len(f.nodes) {
			if sw, is_sw := f.nodes[bfn.node].(^ast.Switch_Stmt); is_sw && sw != nil {
				sw_exhausted = _is_exhaustive_switch(c, w.file_id, sw)
			}
		}
		if !sw_exhausted {
			sub := _get_type_at_flow_node(w, bypass_flow)
			if w.bailed {
				return Flow_Result{type_id = w.declared_type}
			}
			if sub.type_id != ct.TYPE_SILENT_NEVER && sub.type_id != ct.TYPE_NEVER {
				if sub.incomplete {
					seen_incomplete = true
				}
				_push_type_unique(&buf, &heap_buf, &use_heap, c.heap_alloc, sub.type_id)
			}
		}
	}

	items := heap_buf[:] if use_heap else buf[:]
	if len(items) == 0 {
		return Flow_Result{type_id = ct.TYPE_SILENT_NEVER, incomplete = seen_incomplete}
	}
	if len(items) == 1 {
		return Flow_Result{type_id = items[0], incomplete = seen_incomplete}
	}
	u, _ := ct.make_union(&c.store, items)
	return Flow_Result{type_id = u, incomplete = seen_incomplete}
}

@(private = "file", require_results)
_get_type_at_loop_label :: proc(
	w: ^_Flow_Walk,
	flow_id: binder.Flow_Id,
	edges: []binder.Flow_Id,
) -> Flow_Result {
	fs := &w.c.flow_state
	memo := &w.c.flow_memo

	// Cycle detection: if already analyzing this (loop, target), taint active inner frames
	// with the loop's serial and return the current accumulated type as incomplete!
	for i := len(fs.active_loops) - 1; i >= 0; i -= 1 {
		entry := fs.active_loops[i]
		if entry.flow_id == flow_id && _flow_target_eq(entry.target, w.target) {
			_flow_memo_taint(memo, entry.serial)
			fs.eval_hit_incomplete = true
			return Flow_Result{type_id = entry.type_id, incomplete = true}
		}
	}

	// Edge 0 is ALWAYS the non-looping entry edge leading into the loop.
	entry_res := _get_type_at_flow_node(w, edges[0])
	if w.bailed {
		return Flow_Result{type_id = w.declared_type}
	}
	if !w.is_evolving && entry_res.type_id == w.declared_type && w.declared_type == w.initial_type {
		return Flow_Result{type_id = w.declared_type, incomplete = entry_res.incomplete}
	}

	// Allocate loop serial AFTER the loop label's own Flow_Memo_Frame began so this loop's
	// converged fixed-point result is NOT tainted by its own back-edges, while every inner
	// frame computed along a back-edge IS tainted and never poisons `flow_memo`!
	loop_serial := _flow_memo_next_serial(memo)
	accum := entry_res.type_id
	loop_idx := len(fs.active_loops)
	_, _ = append(&fs.active_loops, Flow_Loop_Entry{
		flow_id = flow_id,
		target  = w.target,
		type_id = accum,
		serial  = loop_serial,
	})
	defer resize(&fs.active_loops, loop_idx)

	// Iterative fixed-point loop over back-edges until convergence (handles multi-iteration
	// state transitions like `"a" -> "b" -> "c"` and evolving array mutations in loops).
	pass_shared_start := len(fs.shared_flows)
	for _ in 0 ..< MAX_LOOP_FIXED_POINT_PASS {
		changed := false
		_flow_shared_truncate(fs, pass_shared_start)
		for edge in edges[1:] {
			back_res := _get_type_at_flow_node(w, edge)
			if w.bailed {
				_flow_shared_truncate(fs, pass_shared_start)
				return Flow_Result{type_id = w.declared_type}
			}
			if back_res.type_id == ct.TYPE_SILENT_NEVER || back_res.type_id == ct.TYPE_NEVER {
				continue
			}
			next_accum := accum
			if accum == ct.TYPE_SILENT_NEVER || accum == ct.TYPE_NEVER {
				next_accum = back_res.type_id
			} else if back_res.type_id != accum {
				next_accum, _ = ct.make_union2(&w.c.store, accum, back_res.type_id)
			}
			if next_accum != accum {
				accum = next_accum
				fs.active_loops[loop_idx].type_id = accum
				changed = true
				_flow_shared_truncate(fs, pass_shared_start)
				if !w.is_evolving && accum == w.declared_type && w.declared_type == w.initial_type {
					return Flow_Result{type_id = accum, incomplete = entry_res.incomplete}
				}
			}
		}
		if !changed {
			break
		}
	}
	_flow_shared_truncate(fs, pass_shared_start)
	return Flow_Result{type_id = accum, incomplete = entry_res.incomplete}
}

// =============================================================================
// Reachability & Definite Assignment Walkers
// =============================================================================

@(private = "file", require_results)
_is_flow_reachable_walk :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	start_flow: binder.Flow_Id,
	memo_start: int,
	depth: ^int,
) -> bool {
	if depth^ >= FLOW_DEPTH_LIMIT {
		return true
	}
	depth^ += 1
	defer depth^ -= 1

	fs := &c.flow_state
	flow_id := start_flow
	shared_flow := binder.FLOW_ID_NONE

	steps := 0
	max_steps := len(f.flow_nodes)
	for {
		if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
			return false
		}
		steps += 1
		if steps > max_steps {
			return false
		}
		fn := f.flow_nodes[flow_id]
		flags := fn.flags

		if .Shared in flags {
			for i := len(fs.bool_memo) - 1; i >= memo_start; i -= 1 {
				if fs.bool_memo[i].flow_id == flow_id {
					hit := fs.bool_memo[i].value
					if shared_flow != binder.FLOW_ID_NONE && shared_flow != flow_id {
						_, _ = append(&fs.bool_memo, Flow_Bool_Entry{flow_id = shared_flow, value = hit})
					}
					return hit
				}
			}
			if shared_flow == binder.FLOW_ID_NONE {
				shared_flow = flow_id
			}
		}

		res := false
		done := false

		if .Unreachable in flags {
			res = false
			done = true
		} else if .Start in flags {
			res = true
			done = true
		} else if .Assignment in flags || (flags & binder.FLOW_FLAGS_CONDITION) != {} || .Array_Mutation in flags {
			flow_id = binder.flow_node_antecedent(fn)
			continue
		} else if .Call in flags {
			if fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
				if call, is_call := f.nodes[fn.node].(^ast.Call_Expr); is_call && call != nil {
					if sig, has_sig := _get_call_effects_signature(c, file_id, call, is_flow_call = true); has_sig {
						if .Never in ct.store_flags(&c.store, sig.return_type) {
							res = false
							done = true
						} else if sig.predicate.kind == .Asserts_Identifier && sig.predicate.type_id == ct.TYPE_NONE {
							pidx := int(sig.predicate.param_index)
							if pidx >= 0 && pidx < len(call.arguments) {
								if ae, ok := ast.argument_as_expr(call.arguments[pidx]); ok && _is_always_false_expr(ae) {
									res = false
									done = true
								}
							}
						}
					}
				}
			}
			if !done {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if .Switch_Clause in flags {
			cs, ce := binder.flow_switch_clause_range(fn)
			if cs == ce && fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
				if sw, is_sw := f.nodes[fn.node].(^ast.Switch_Stmt); is_sw && _is_exhaustive_switch(c, file_id, sw) {
					res = false
					done = true
				}
			}
			if !done {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if .Branch_Label in flags {
			edges := _get_branch_antecedents(f, flow_id, fn, fs.reduce_labels[:])
			res = false
			for e in edges {
				if _is_flow_reachable_walk(c, file_id, f, e, memo_start, depth) {
					res = true
					break
				}
			}
			done = true
		} else if .Loop_Label in flags {
			edges := binder.flow_node_edges(fn, f.flow_edges)
			if len(edges) == 0 || edges[0] == flow_id {
				res = false
				done = true
			} else {
				flow_id = edges[0]
				continue
			}
		} else if .Reduce_Label in flags {
			inner_memo_start := len(fs.bool_memo)
			_, _ = append(&fs.reduce_labels, fn.edge_count)
			res = _is_flow_reachable_walk(c, file_id, f, binder.flow_node_antecedent(fn), inner_memo_start, depth)
			_ = pop(&fs.reduce_labels)
			resize(&fs.bool_memo, inner_memo_start)
			done = true
		} else {
			res = true
			done = true
		}

		if done {
			if shared_flow != binder.FLOW_ID_NONE {
				_, _ = append(&fs.bool_memo, Flow_Bool_Entry{flow_id = shared_flow, value = res})
			}
			return res
		}
	}
}

@(private = "file")
_check_definite_assignment :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	ref_node_id: syntax.Node_Id,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
	declared_t: ct.Type_Id,
) {
	if !c.opts.strict_null_checks || f.is_declaration_file {
		return
	}
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return
	}
	if (sym.flags & binder.SYMBOL_VARIABLE_MASK) == {} {
		return
	}
	if (.Const_Variable in sym.flags) || (.Ambient in sym.flags) {
		return
	}
	if sym.value_declaration.file != file_id || sym.value_declaration.node == syntax.NODE_ID_NONE {
		return
	}
	if int(sym.value_declaration.node) >= len(f.nodes) {
		return
	}
	vd, is_vd := f.nodes[sym.value_declaration.node].(^ast.Variable_Declarator)
	if !is_vd || vd == nil || vd.init != nil || vd.definite || vd.type_annotation == nil {
		return
	}
	// Skip `for (let x in ...)` / `for (let x of ...)`.
	if par_id := f.parents[vd.id]; par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.parents) {
		if gp_id := f.parents[par_id]; gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) {
			#partial switch _ in f.nodes[gp_id] {
			case ^ast.For_In_Stmt, ^ast.For_Of_Stmt:
				return
			}
		}
	}
	// If `undefined` is assignable to declared type (e.g. `let x: string | undefined;`), no DA error.
	if declared_t == ct.TYPE_ANY || declared_t == ct.TYPE_UNKNOWN || declared_t == ct.TYPE_VOID || declared_t == ct.TYPE_ERROR {
		return
	}
	if is_type_assignable_to(c, ct.TYPE_UNDEFINED, declared_t) {
		return
	}
	// Only enforce DA within the same function/module container (closures can execute after assignment).
	if _enclosing_flow_container(f, ref_node_id) != _enclosing_flow_container(f, vd.id) {
		return
	}
	// `ident!` (definite-assignment / non-null assertion) suppresses `used_before_assigned`
	// (matching tsgo, e.g. `let resolve; new Promise(r => { resolve = r }); return resolve!;`).
	if int(ref_node_id) < len(f.parents) {
		cur := f.parents[ref_node_id]
		for _ in 0 ..< 16 {
			if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
				break
			}
			#partial switch _ in f.nodes[cur] {
			case ^ast.Paren_Expr:
				if int(cur) >= len(f.parents) {
					break
				}
				cur = f.parents[cur]
				continue
			case ^ast.Ts_Non_Null_Expr:
				return
			}
			break
		}
	}

	if !is_symbol_definitely_assigned(c, file_id, flow_id, sym_id) && is_flow_reachable(c, file_id, flow_id) {
		if _assigned_in_preceding_class_static_block(c, file_id, f, vd.id, ref_node_id, sym_id) {
			return
		}
		span := ast.node_span(f.nodes[ref_node_id])
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_DEFINITE_ASSIGNMENT,
			"used_before_assigned",
			type_string(c, declared_t),
			atom_str(c, sym.name),
			"variable is used before being assigned",
		)
	}
}

// Cold-path fallback for `let x: T; class C { static { x = val; } } use(x);`:
// static blocks execute synchronously at class evaluation time.
@(private = "file", require_results)
_assigned_in_preceding_class_static_block :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	decl_node_id: syntax.Node_Id,
	ref_node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if f == nil || f.program == nil {
		return false
	}
	decl_span := ast.node_span(f.nodes[decl_node_id])
	ref_span := ast.node_span(f.nodes[ref_node_id])
	if ref_span.start <= decl_span.end {
		return false
	}
	container := _enclosing_flow_container(f, ref_node_id)
	stmts: []ast.Stmt
	if container != syntax.NODE_ID_NONE && int(container) < len(f.nodes) {
		#partial switch cn in f.nodes[container] {
		case ^ast.Program:
			if cn != nil {
				stmts = cn.body
			}
		case ^ast.Function_Node:
			if cn != nil && cn.body != nil {
				stmts = cn.body.statements
			}
		case ^ast.Arrow_Function_Expr:
			if cn != nil {
				if fb, ok := cn.body.(^ast.Function_Body); ok && fb != nil {
					stmts = fb.statements
				}
			}
		}
	}
	for st in stmts {
		st_span := ast.stmt_span(st)
		if st_span.start < decl_span.start || st_span.end > ref_span.start {
			continue
		}
		cls: ^ast.Class_Node
		#partial switch s in st {
		case ^ast.Class_Node:
			cls = s
		case ^ast.Export_Declaration:
			if s != nil {
				if cd, ok := s.declaration.(^ast.Class_Node); ok {
					cls = cd
				}
			}
		}
		if cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			sb, is_sb := elem.(^ast.Static_Block)
			if !is_sb || sb == nil {
				continue
			}
			for bst in sb.body {
				es, is_es := bst.(^ast.Expr_Stmt)
				if !is_es || es == nil {
					continue
				}
				ae, is_ae := ast.expr_without_parens(es.expression).(^ast.Assignment_Expr)
				if !is_ae || ae == nil || ae.op != .Assign {
					continue
				}
				if le, ok := _assign_target_to_expr(ae.left); ok {
					lt := _extract_flow_target(c, file_id, le)
					if _flow_target_is_symbol(lt) && lt.prop_len == 0 && lt.base_sym == sym_id {
						return true
					}
				}
			}
		}
	}
	return false
}

// TS2448: Detect synchronous TDZ access inside a class `static { ... }` block to a
// block-scoped `const`/`let` variable declared later in the same enclosing container.
@(private = "file")
_check_static_block_tdz :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	ref_node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
) {
	if f == nil || f.is_declaration_file {
		return
	}
	encl := _enclosing_flow_container(f, ref_node_id)
	if encl == syntax.NODE_ID_NONE || int(encl) >= len(f.nodes) {
		return
	}
	if _, is_sb := f.nodes[encl].(^ast.Static_Block); !is_sb {
		return
	}
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || (.Block_Scoped_Variable not_in sym.flags) || (.Ambient in sym.flags) {
		return
	}
	if sym.value_declaration.file != file_id || sym.value_declaration.node == syntax.NODE_ID_NONE ||
		int(sym.value_declaration.node) >= len(f.nodes) {
		return
	}
	vd, is_vd := f.nodes[sym.value_declaration.node].(^ast.Variable_Declarator)
	if !is_vd || vd == nil {
		return
	}
	// Static block executes synchronously inside the enclosing function/program of its class.
	sb_outer := _enclosing_flow_container(f, encl)
	vd_outer := _enclosing_flow_container(f, vd.id)
	if sb_outer != vd_outer {
		return
	}
	ref_span := ast.node_span(f.nodes[ref_node_id])
	if ref_span.end <= vd.span.start {
		emit_diag(
			c,
			file_id,
			ref_span,
			diag.DIAG_T_DEFINITE_ASSIGNMENT,
			"used_before_declaration",
			"declared variable",
			atom_str(c, sym.name),
			"block-scoped variable used before its declaration",
		)
	}
}

@(private = "file", require_results)
_is_da_walk :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	start_flow: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
	memo_start: int,
	depth: ^int,
) -> bool {
	if depth^ >= FLOW_DEPTH_LIMIT {
		return true
	}
	depth^ += 1
	defer depth^ -= 1

	fs := &c.flow_state
	flow_id := start_flow
	shared_flow := binder.FLOW_ID_NONE

	steps := 0
	max_steps := len(f.flow_nodes)
	for {
		if flow_id == binder.FLOW_ID_NONE || int(flow_id) >= len(f.flow_nodes) {
			return true
		}
		steps += 1
		if steps > max_steps {
			return true
		}
		fn := f.flow_nodes[flow_id]
		flags := fn.flags

		if .Shared in flags {
			for i := len(fs.bool_memo) - 1; i >= memo_start; i -= 1 {
				if fs.bool_memo[i].flow_id == flow_id {
					hit := fs.bool_memo[i].value
					if shared_flow != binder.FLOW_ID_NONE && shared_flow != flow_id {
						_, _ = append(&fs.bool_memo, Flow_Bool_Entry{flow_id = shared_flow, value = hit})
					}
					return hit
				}
			}
			if shared_flow == binder.FLOW_ID_NONE {
				shared_flow = flow_id
			}
		}

		res := false
		done := false

		if .Unreachable in flags {
			res = true
			done = true
		} else if .Start in flags {
			res = false
			done = true
		} else if .Assignment in flags {
			if _flow_assignment_targets_sym(c, file_id, f, fn.node, sym_id) {
				res = true
				done = true
			} else {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if .Call in flags {
			if fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
				if call, is_call := f.nodes[fn.node].(^ast.Call_Expr); is_call && call != nil {
					if sig, has_sig := _get_call_effects_signature(c, file_id, call, is_flow_call = true); has_sig {
						if .Never in ct.store_flags(&c.store, sig.return_type) {
							res = true
							done = true
						}
					}
				}
			}
			if !done {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if (flags & binder.FLOW_FLAGS_CONDITION) != {} || .Array_Mutation in flags {
			flow_id = binder.flow_node_antecedent(fn)
			continue
		} else if .Switch_Clause in flags {
			cs, ce := binder.flow_switch_clause_range(fn)
			if cs == ce && fn.node != syntax.NODE_ID_NONE && int(fn.node) < len(f.nodes) {
				if sw, is_sw := f.nodes[fn.node].(^ast.Switch_Stmt); is_sw && _is_exhaustive_switch(c, file_id, sw) {
					res = true
					done = true
				}
			}
			if !done {
				flow_id = binder.flow_node_antecedent(fn)
				continue
			}
		} else if .Branch_Label in flags {
			edges := _get_branch_antecedents(f, flow_id, fn, fs.reduce_labels[:])
			res = true
			for e in edges {
				if !_is_da_walk(c, file_id, f, e, sym_id, memo_start, depth) {
					res = false
					break
				}
			}
			done = true
		} else if .Loop_Label in flags {
			edges := binder.flow_node_edges(fn, f.flow_edges)
			if len(edges) == 0 || edges[0] == flow_id {
				res = true
				done = true
			} else {
				flow_id = edges[0]
				continue
			}
		} else if .Reduce_Label in flags {
			inner_memo_start := len(fs.bool_memo)
			_, _ = append(&fs.reduce_labels, fn.edge_count)
			res = _is_da_walk(c, file_id, f, binder.flow_node_antecedent(fn), sym_id, inner_memo_start, depth)
			_ = pop(&fs.reduce_labels)
			resize(&fs.bool_memo, inner_memo_start)
			done = true
		} else {
			res = true
			done = true
		}

		if done {
			if shared_flow != binder.FLOW_ID_NONE {
				_, _ = append(&fs.bool_memo, Flow_Bool_Entry{flow_id = shared_flow, value = res})
			}
			return res
		}
	}
}

@(private = "package", require_results)
_flow_assignment_targets_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.nodes) {
		return false
	}
	#partial switch n in f.nodes[node_id] {
	case ^ast.Variable_Declarator:
		if n != nil {
			ds := _node_symbol(c, file_id, n.id)
			return ds != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, ds) == sym_id
		}
	case ^ast.Binding_Ident:
		if n != nil {
			bs := _node_symbol(c, file_id, n.id)
			return bs != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, bs) == sym_id
		}
	case ^ast.Ident_Ref:
		if n != nil {
			et := _extract_flow_target(c, file_id, n)
			return _flow_target_is_symbol(et) && et.prop_len == 0 && et.base_sym == sym_id
		}
	}
	return false
}

// =============================================================================
// Constructor Property Initialization & Statement Termination Helpers
// =============================================================================

@(private = "file", require_results)
_ctor_stmts_assign_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	prop_atom: str.Atom,
) -> (assigned: bool, terminated: bool) {
	for st in stmts {
		a, term := _ctor_stmt_assigns_prop(c, file_id, st, prop_atom)
		if a {
			return true, term
		}
		if term {
			return false, true
		}
	}
	return false, false
}

@(private = "file", require_results)
_ctor_stmt_assigns_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	prop_atom: str.Atom,
) -> (assigned: bool, terminated: bool) {
	if stmt == nil {
		return false, false
	}
	#partial switch s in stmt {
	case ^ast.Throw_Stmt:
		return true, true
	case ^ast.Return_Stmt:
		return false, true
	case ^ast.Block_Stmt:
		if s != nil {
			return _ctor_stmts_assign_prop(c, file_id, s.body, prop_atom)
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			if _expr_assigns_this_prop(c, file_id, s.expression, prop_atom) {
				return true, false
			}
			if _expr_terminates_control_flow(c, file_id, s.expression) {
				return true, true
			}
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &decl in s.declarations {
				if decl.init != nil {
					if _expr_assigns_this_prop(c, file_id, decl.init, prop_atom) {
						return true, false
					}
					if _expr_terminates_control_flow(c, file_id, decl.init) {
						return true, true
					}
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil && s.alternate != nil {
			a1, t1 := _ctor_stmt_assigns_prop(c, file_id, s.consequent, prop_atom)
			a2, t2 := _ctor_stmt_assigns_prop(c, file_id, s.alternate, prop_atom)
			return a1 && a2, t1 && t2
		}
	case ^ast.Switch_Stmt:
		if s != nil && len(s.cases) > 0 {
			has_default := false
			for cs in s.cases {
				if cs != nil && cs.test == nil {
					has_default = true
					break
				}
			}
			if !has_default && !_is_exhaustive_switch(c, file_id, s) {
				return false, false
			}
			all_assigned := true
			all_term := true
			for cs in s.cases {
				if cs == nil || len(cs.consequent) == 0 {
					continue
				}
				ca, ct_term := _ctor_stmts_assign_prop(c, file_id, cs.consequent, prop_atom)
				if !ca {
					all_assigned = false
				}
				if !ct_term {
					all_term = false
				}
			}
			return all_assigned, all_term
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.finalizer != nil {
				fa, ft := _ctor_stmts_assign_prop(c, file_id, s.finalizer.body, prop_atom)
				if fa {
					return true, ft
				}
			}
			ba, bt := false, false
			if s.block != nil {
				ba, bt = _ctor_stmts_assign_prop(c, file_id, s.block.body, prop_atom)
			}
			if s.handler == nil {
				return ba, bt
			}
			ha, ht := false, false
			if s.handler.body != nil {
				ha, ht = _ctor_stmts_assign_prop(c, file_id, s.handler.body.body, prop_atom)
			}
			return ba && ha, bt && ht
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			return _ctor_stmt_assigns_prop(c, file_id, s.body, prop_atom)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			return _ctor_stmt_assigns_prop(c, file_id, s.body, prop_atom)
		}
	}
	return false, false
}

@(private = "file", require_results)
_expr_assigns_this_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	prop_atom: str.Atom,
) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in ast.expr_without_parens(expr) {
	case ^ast.Assignment_Expr:
		if e == nil {
			return false
		}
		if e.op == .Assign {
			if left_expr, ok := _assign_target_to_expr(e.left); ok {
				ft := _extract_flow_target(c, file_id, left_expr)
				if _flow_target_is_this(ft) && ft.prop_len == 1 && ft.prop_syms[0] == binder.SYMBOL_ID_NONE && ft.prop_chain[0] == prop_atom {
					return true
				}
				if cm, is_cm := ast.expr_without_parens(left_expr).(^ast.Computed_Member_Expr); is_cm && cm != nil && _is_this_expr(cm.object) {
					kt := _eval_flow_expr_type(c, file_id, cm.expression)
					if ct.store_kind(&c.store, kt) == .Unique_Symbol {
						if _unique_symbol_key_atom(c, kt) == prop_atom {
							return true
						}
					} else if lit := ct.store_literal(&c.store, kt); lit != nil {
						if lit.kind == .String && lit.str_atom == prop_atom {
							return true
						}
						if lit.kind == .Number && len(lit.raw_text) > 0 && intern_str(c, lit.raw_text) == prop_atom {
							return true
						}
					}
				}
			}
		}
		return _expr_assigns_this_prop(c, file_id, e.right, prop_atom)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				if _expr_assigns_this_prop(c, file_id, sub, prop_atom) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_class_prop_key_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	computed: bool,
) -> (str.Atom, bool) {
	if pi, is_priv := key.(^ast.Private_Ident); is_priv && pi != nil {
		return _intern_private_name(c, pi.name), true
	}
	return _property_key_atom(c, file_id, key, computed)
}

@(private = "file", require_results)
_switch_terminates_with_flow :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	s: ^ast.Switch_Stmt,
) -> bool {
	if s == nil || len(s.cases) == 0 {
		return false
	}
	has_default := false
	for cs in s.cases {
		if cs != nil && cs.test == nil {
			has_default = true
			break
		}
	}
	if !has_default && !_is_exhaustive_switch(c, file_id, s) {
		return false
	}
	// Check each clause group (empty clauses fall through to the next non-empty clause).
	for i := 0; i < len(s.cases); i += 1 {
		cs := s.cases[i]
		if cs == nil {
			continue
		}
		if len(cs.consequent) == 0 {
			// Empty last clause does not terminate.
			if i == len(s.cases) - 1 {
				return false
			}
			continue
		}
		if _stmt_list_contains_unlabeled_break(cs.consequent) {
			return false
		}
		if !stmt_list_terminates_with_flow(c, file_id, cs.consequent) {
			// Fallthrough to next clause is only terminating if there IS a next clause that terminates.
			if i == len(s.cases) - 1 {
				return false
			}
		}
	}
	return true
}

@(private = "package", require_results)
_expr_terminates_control_flow :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> bool {
	if expr == nil {
		return false
	}
	unwrapped := ast.expr_without_parens(expr)
	if call, is_call := unwrapped.(^ast.Call_Expr); is_call && call != nil {
		if sig, has_sig := _get_call_effects_signature(c, file_id, call, is_flow_call = true); has_sig {
			if .Never in ct.store_flags(&c.store, sig.return_type) {
				return true
			}
			if sig.predicate.kind == .Asserts_Identifier && sig.predicate.type_id == ct.TYPE_NONE {
				pidx := int(sig.predicate.param_index)
				if pidx >= 0 && pidx < len(call.arguments) {
					if ae, ok := ast.argument_as_expr(call.arguments[pidx]); ok && _is_always_false_expr(ae) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_list_contains_unlabeled_break :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_contains_unlabeled_break(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_contains_unlabeled_break :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Break_Stmt:
		return s != nil && s.label == nil
	case ^ast.Block_Stmt:
		return s != nil && _stmt_list_contains_unlabeled_break(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_stmt_contains_unlabeled_break(s.consequent) || _stmt_contains_unlabeled_break(s.alternate))
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmt_list_contains_unlabeled_break(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmt_list_contains_unlabeled_break(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmt_list_contains_unlabeled_break(s.finalizer.body) {
			return true
		}
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_contains_unlabeled_break(s.body)
	}
	return false
}

