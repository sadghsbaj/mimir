#+vet explicit-allocators
package checker

import "core:math"
import "core:mem"
import "core:slice"
import "mimir:arena"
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

@(private = "file", require_results)
_flow_target_is_this :: #force_inline proc "contextless" (t: Flow_Target) -> bool {
	return t.valid && !t.is_destr_pattern && t.base_kind == .This
}

@(private = "file", require_results)
_flow_target_is_super :: #force_inline proc "contextless" (t: Flow_Target) -> bool {
	return t.valid && !t.is_destr_pattern && t.base_kind == .Super
}

@(private = "file", require_results)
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
	eval_depth:         int,
	in_typeof:          bool,
	disabled:           bool,
}

// Per-walk immutable context threaded down recursive CFG traversal.
@(private = "file")
_Flow_Walk :: struct {
	c:             ^Checker,
	file_id:       binder.File_Id,
	f:             ^binder.File_Bind_Result,
	target:        Flow_Target,
	declared_type: ct.Type_Id,
	initial_type:  ct.Type_Id,
	target_h1:     u64,
	target_h2:     u64,
	cur_flow:      binder.Flow_Id,
	shared_start:  int,
	depth:         int,
	total_steps:     int,
	alias_depth:     u8,
	is_evolving:     bool,
	is_evolving_any: bool,
	bailed:          bool,
	hard_never:      bool,
}

// Bitset of runtime JS facts used for typeof, nullish, and truthiness narrowing.
@(private = "file")
_Type_Fact :: enum u32 {
	Typeof_EQ_String,
	Typeof_EQ_Number,
	Typeof_EQ_BigInt,
	Typeof_EQ_Boolean,
	Typeof_EQ_Symbol,
	Typeof_EQ_Object,
	Typeof_EQ_Function,
	Typeof_EQ_Host_Object,
	Typeof_NE_String,
	Typeof_NE_Number,
	Typeof_NE_BigInt,
	Typeof_NE_Boolean,
	Typeof_NE_Symbol,
	Typeof_NE_Object,
	Typeof_NE_Function,
	Typeof_NE_Host_Object,
	EQ_Undefined,
	EQ_Null,
	EQ_Undefined_Or_Null,
	NE_Undefined,
	NE_Null,
	NE_Undefined_Or_Null,
	Truthy,
	Falsy,
}

@(private = "file")
_Type_Facts :: bit_set[_Type_Fact; u32]

@(private = "file")
_FACTS_ALL :: _Type_Facts{
	.Typeof_EQ_String, .Typeof_EQ_Number, .Typeof_EQ_BigInt, .Typeof_EQ_Boolean,
	.Typeof_EQ_Symbol, .Typeof_EQ_Object, .Typeof_EQ_Function, .Typeof_EQ_Host_Object,
	.Typeof_NE_String, .Typeof_NE_Number, .Typeof_NE_BigInt, .Typeof_NE_Boolean,
	.Typeof_NE_Symbol, .Typeof_NE_Object, .Typeof_NE_Function, .Typeof_NE_Host_Object,
	.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null,
	.NE_Undefined, .NE_Null, .NE_Undefined_Or_Null,
	.Truthy, .Falsy,
}

@(private = "file")
_FACTS_ALL_TYPEOF_NE :: _Type_Facts{
	.Typeof_NE_String, .Typeof_NE_Number, .Typeof_NE_BigInt, .Typeof_NE_Boolean,
	.Typeof_NE_Symbol, .Typeof_NE_Object, .Typeof_NE_Function, .Typeof_NE_Host_Object,
}

@(private = "file")
_FACTS_NON_NULLISH :: _Type_Facts{.NE_Undefined, .NE_Null, .NE_Undefined_Or_Null}

@(private = "file")
_FACTS_NULLISH_LOOSE :: _Type_Facts{.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null, .Falsy}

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

@(private = "file", require_results)
_mix64 :: #force_inline proc "contextless" (x_in: u64) -> u64 {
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

	h1 = _mix64(a ~ 0x9E3779B97F4A7C15) ~ _mix64(b ~ 0x517CC1B727220A95) ~ _mix64(c)
	h2 = _mix64(a + 0xA0761D6478BD642F) ~ _mix64(b * 0xE7037ED1A0B428DB) ~ _mix64(c + 0x8EBC6AF09C88C6E3)

	for i in 0 ..< int(target.prop_len) {
		p := u64(target.prop_chain[i]) | (u64(target.prop_syms[i]) << 32)
		h1 = _mix64(h1 ~ (p * 0x9E3779B97F4A7C15 + u64(i + 1)))
		h2 = _mix64(h2 + (p * 0x517CC1B727220A95 ~ u64(i + 7)))
	}
	return h1, h2
}

@(private = "file", require_results)
_flow_memo_slot_and_tag :: #force_inline proc "contextless" (
	base_h1, base_h2: u64,
	flow_id: binder.Flow_Id,
) -> (slot_idx: u32, tag: u8, k1: u64, k2: u64) {
	f64_bits := u64(flow_id)
	k1 = _mix64(base_h1 ~ (f64_bits * 0x9E3779B97F4A7C15)) | 1
	k2 = _mix64(base_h2 + (f64_bits * 0xFF51AFD7ED558CCD))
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
		return _run_evolving_array_walk(c, file_id, f, flow_id, canon_sym)
	}

	// Evolving `any` locals (`let x;` / `let x = undefined;` / `let x = null;` without type annotation):
	// track assigned types via CFA when the symbol is mutated in this file!
	if declared_t == ct.TYPE_ANY && c.opts.strict_null_checks {
		if init_t, is_ev_any := _is_evolving_any_local(c, file_id, f, canon_sym); is_ev_any {
			return _run_evolving_any_walk(c, file_id, f, flow_id, canon_sym, init_t)
		}
	}

	// Fast-path: at an isolated `.Start` node (no preceding statements/conditions and no enclosing
	// closure flow), neither destructured-union narrowing nor direct CFA can refine `declared_t`.
	start_fn := f.flow_nodes[flow_id]
	if (.Start in start_fn.flags) && binder.flow_node_antecedent(start_fn) == binder.FLOW_ID_NONE {
		return declared_t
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

	target := Flow_Target{
		base_sym = canon_sym,
		valid    = true,
	}
	return _run_flow_walk(c, file_id, f, flow_id, target, effective_declared)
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

@(private = "file", require_results)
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
_run_evolving_array_walk :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
) -> ct.Type_Id {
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
	if w.bailed || elem_t == ct.TYPE_NONE || elem_t == ct.TYPE_SILENT_NEVER {
		elem_t = ct.TYPE_NEVER
	}
	if !c.opts.strict_null_checks && elem_t == ct.TYPE_NEVER {
		elem_t = ct.TYPE_ANY
	}
	return make_array_type(c, elem_t, false)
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
_run_evolving_any_walk :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	flow_id: binder.Flow_Id,
	sym_id: binder.Symbol_Id,
	init_t: ct.Type_Id,
) -> ct.Type_Id {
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
		return ct.TYPE_ANY
	}
	return res.type_id
}

@(private = "file", require_results)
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
		len(c.resolution_stack) == 0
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
			// Check enclosing flow for closures / arrow functions when target is an immutable outer binding
			// or lexically captured `this` inside an arrow function.
			ant := binder.flow_node_antecedent(fn)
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
				} else if _flow_target_is_symbol(w.target) && _can_flow_cross_closure(c, w.file_id, fn.node, w.target.base_sym) {
					flow_id = ant
					continue
				}
			}
			res = Flow_Result{type_id = ct.TYPE_ANY if w.is_evolving_any else w.initial_type}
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
_can_flow_cross_closure :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	closure_node_id: syntax.Node_Id,
	sym_id: binder.Symbol_Id,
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
	if !is_const {
		if (sym.flags & binder.SYMBOL_VARIABLE_MASK) == {} {
			return false
		}
		if _is_symbol_mutated_in_file(c, file_id, sym_id) {
			return _is_symbol_safe_after_last_assignment(c, file_id, f, closure_node_id, sym_id, sym)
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
		if assign_count > 1 {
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
	return assign_count == 1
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

@(private = "file", require_results)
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
// Assignment & Initializer Narrowing (Flow_Flag.Assignment)
// =============================================================================

@(private = "file", require_results)
_get_type_at_flow_assignment :: proc(
	w: ^_Flow_Walk,
	flow_id: binder.Flow_Id,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	node_id := fn.node
	if node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.nodes) {
		return {}, false
	}

	node := f.nodes[node_id]
	#partial switch n in node {
	case ^ast.Variable_Declarator:
		if n == nil {
			return {}, false
		}
		if w.target.is_destr_pattern {
			// Stop walking a destructured pattern at the declarator that initialized it.
			if n.binding != nil && _binding_pattern_id(n.binding) == w.target.destr_pattern {
				return Flow_Result{type_id = w.declared_type}, true
			}
			return {}, false
		}
		decl_sym := _node_symbol(c, w.file_id, n.id)
		if decl_sym != binder.SYMBOL_ID_NONE {
			decl_sym = binder.get_canonical_symbol(c.pb, decl_sym)
		}
		if _flow_target_is_symbol(w.target) && w.target.base_sym == decl_sym {
			if w.is_evolving {
				return Flow_Result{type_id = _evolving_array_init_elem_type(c, w.file_id, n.init)}, true
			}
			if w.is_evolving_any {
				return Flow_Result{type_id = w.initial_type}, true
			}
			if w.target.prop_len > 0 {
				// Base variable initialized/rebound -> reset property narrowing to declared type.
				return Flow_Result{type_id = w.declared_type}, true
			}
			if n.init != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
				init_t := _eval_flow_expr_type(c, w.file_id, n.init)
				return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, init_t)}, true
			}
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false

	case ^ast.Binding_Ident:
		if n == nil {
			return {}, false
		}
		if w.target.is_destr_pattern {
			if _node_is_descendant_of(f, n.id, w.target.destr_pattern) {
				return Flow_Result{type_id = w.declared_type}, true
			}
			return {}, false
		}
		bi_sym := _node_symbol(c, w.file_id, n.id)
		if bi_sym != binder.SYMBOL_ID_NONE {
			bi_sym = binder.get_canonical_symbol(c.pb, bi_sym)
		}
		if _flow_target_is_symbol(w.target) && (w.target.base_sym == bi_sym || _flow_target_uses_prop_sym(w.target, bi_sym)) {
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false

	case ^ast.Update_Expr:
		if n == nil {
			return {}, false
		}
		upd_target := _extract_simple_assign_flow_target(c, w.file_id, n.argument)
		if !upd_target.valid {
			return {}, false
		}
		if _flow_target_eq(w.target, upd_target) {
			ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
			return Flow_Result{type_id = ct.widen_literal_type(&c.store, ant.type_id), incomplete = ant.incomplete}, true
		}
		if _flow_target_is_prefix(upd_target, w.target) ||
			(upd_target.prop_len == 0 && _flow_target_is_symbol(upd_target) && _flow_target_uses_prop_sym(w.target, upd_target.base_sym)) {
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false
	}

	// Expression assignment target (`Ident_Ref`, `Static_Member_Expr`, `Computed_Member_Expr`, `Private_Field_Expr`, `Ts_Non_Null_Expr`).
	expr, is_expr := _ast_node_to_expr(node)
	if !is_expr {
		return {}, false
	}
	lhs_target := _extract_flow_target(c, w.file_id, expr)
	if !lhs_target.valid {
		return {}, false
	}

	if _flow_target_eq(w.target, lhs_target) {
		if !is_flow_reachable(c, w.file_id, binder.flow_node_antecedent(fn)) {
			return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
		}
		par_id := f.parents[node_id]
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			#partial switch par in f.nodes[par_id] {
			case ^ast.Unary_Expr:
				if par != nil && par.op == .Delete {
					if _type_can_be_assignment_narrowed(c, w.declared_type) {
						return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, ct.TYPE_UNDEFINED)}, true
					}
					return Flow_Result{type_id = w.declared_type}, true
				}
			case ^ast.Assignment_Expr:
				if par != nil {
					if par.op == .Assign || syntax.assignment_op_is_logical(par.op) {
						if w.is_evolving {
							return Flow_Result{type_id = _evolving_array_init_elem_type(c, w.file_id, par.right)}, true
						}
						if w.is_evolving_any {
							rhs_t := widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, par.right))
							if rhs_t == ct.TYPE_NONE || rhs_t == ct.TYPE_ERROR {
								return Flow_Result{type_id = ct.TYPE_ANY}, true
							}
							return Flow_Result{type_id = rhs_t}, true
						}
						if _type_can_be_assignment_narrowed(c, w.declared_type) {
							rhs_t := _eval_flow_expr_type(c, w.file_id, par.right)
							return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, rhs_t)}, true
						}
						return Flow_Result{type_id = w.declared_type}, true
					}
					// Compound arithmetic/bitwise assignment (`+=`, `-=`, etc.).
					ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
					return Flow_Result{type_id = ct.widen_literal_type(&c.store, ant.type_id), incomplete = ant.incomplete}, true
				}
			case ^ast.For_Of_Stmt:
				if par != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
					rt := _eval_flow_expr_type(c, w.file_id, par.right)
					elem_t := ct.TYPE_ANY
					if rt != ct.TYPE_NONE && rt != ct.TYPE_ANY && rt != ct.TYPE_ERROR {
						if el, ok := get_iterable_element_type(c, rt); ok {
							elem_t = unwrap_awaited_type(c, el) if par.await else el
						} else if el2, ok2 := _get_symbol_iterator_element_type(c, rt, par.await); ok2 {
							elem_t = unwrap_awaited_type(c, el2) if par.await else el2
						}
					}
					return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, elem_t)}, true
				}
			case ^ast.For_In_Stmt:
				if par != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
					return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, ct.TYPE_STRING)}, true
				}
			}
		}
		// Destructuring assignment (`[{ [(a = 1)]: b } = [9, a] as const] = []`) -> extract
		// assigned element/property type from enclosing pattern & RHS instead of resetting!
		if w.is_evolving_any || _type_can_be_assignment_narrowed(c, w.declared_type) {
			if destr_t, ok := _eval_destructuring_assign_target_type(w, node_id); ok {
				if w.is_evolving_any {
					wt := widen_fresh_type(c, destr_t)
					if wt == ct.TYPE_NONE || wt == ct.TYPE_ERROR {
						return Flow_Result{type_id = ct.TYPE_ANY}, true
					}
					return Flow_Result{type_id = wt}, true
				}
				return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, destr_t)}, true
			}
		}
		// Fallback for unsupported destructuring or for-in / for-of target -> reset to declared type.
		_ = flow_id
		return Flow_Result{type_id = w.declared_type}, true
	}

	// Reassignment of a prefix object (e.g. `obj = newObj`) or dynamic index key (`k = other`)
	// invalidates narrowing of `obj.prop` / `obj[k]`.
	if _flow_target_is_prefix(lhs_target, w.target) ||
		(lhs_target.prop_len == 0 && _flow_target_is_symbol(lhs_target) && _flow_target_uses_prop_sym(w.target, lhs_target.base_sym)) {
		return Flow_Result{type_id = w.declared_type}, true
	}

	return {}, false
}

@(private = "file")
_Destr_Assign_Step_Kind :: enum u8 {
	Array_Elem,
	Array_Rest,
	Object_Prop_Ident,
	Object_Prop_Key,
	Default_Init,
}

@(private = "file")
_Destr_Assign_Step :: struct {
	kind:     _Destr_Assign_Step_Kind,
	index:    int,
	name:     string,
	key:      ast.Property_Key,
	computed: bool,
	init:     ast.Expr,
}

@(private = "file", require_results)
_eval_destructuring_assign_target_type :: proc(
	w: ^_Flow_Walk,
	lhs_id: syntax.Node_Id,
) -> (ct.Type_Id, bool) {
	c := w.c
	f := w.f
	if lhs_id == syntax.NODE_ID_NONE || int(lhs_id) >= len(f.parents) {
		return ct.TYPE_NONE, false
	}

	steps: [16]_Destr_Assign_Step
	step_len := 0
	cur_id := lhs_id
	root_expr: ast.Expr
	root_for_of: ^ast.For_Of_Stmt

	for hop := 0; hop < 32; hop += 1 {
		if cur_id == syntax.NODE_ID_NONE || int(cur_id) >= len(f.parents) {
			return ct.TYPE_NONE, false
		}
		par_id := f.parents[cur_id]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return ct.TYPE_NONE, false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Assignment_Expr:
			if par == nil || par.op != .Assign {
				return ct.TYPE_NONE, false
			}
			root_expr = par.right
			hop = 32
		case ^ast.For_Of_Stmt:
			if par == nil {
				return ct.TYPE_NONE, false
			}
			root_for_of = par
			hop = 32
		case ^ast.Assign_Target_With_Default:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{kind = .Default_Init, init = par.init}
			step_len += 1
			cur_id = par_id
		case ^ast.Assign_Target_Rest:
			cur_id = par_id
		case ^ast.Array_Assign_Target:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			matched := false
			for elem, idx in par.elements {
				eid := syntax.NODE_ID_NONE
				switch el in elem {
				case ^ast.Elision:
					continue
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						eid = el.id
					}
				case ast.Assign_Target:
					eid = ast.node_id(ast.assign_target_to_node(el))
				}
				if eid == cur_id {
					steps[step_len] = _Destr_Assign_Step{kind = .Array_Elem, index = idx}
					step_len += 1
					matched = true
					break
				}
			}
			if !matched {
				if par.rest != nil && (par.rest.id == cur_id || ast.node_id(ast.assign_target_to_node(par.rest.target)) == cur_id) {
					steps[step_len] = _Destr_Assign_Step{kind = .Array_Rest, index = len(par.elements)}
					step_len += 1
				} else {
					return ct.TYPE_NONE, false
				}
			}
			cur_id = par_id
		case ^ast.Assign_Target_Property_Ident:
			if par == nil || par.binding == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{
				kind = .Object_Prop_Ident,
				name = par.binding.name,
				init = par.init,
			}
			step_len += 1
			cur_id = par_id
		case ^ast.Assign_Target_Property_Property:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{
				kind     = .Object_Prop_Key,
				key      = par.name,
				computed = par.computed,
			}
			step_len += 1
			cur_id = par_id
		case ^ast.Object_Assign_Target:
			if par == nil {
				return ct.TYPE_NONE, false
			}
			if par.rest != nil && (par.rest.id == cur_id || ast.node_id(ast.assign_target_to_node(par.rest.target)) == cur_id) {
				return ct.TYPE_NONE, false
			}
			cur_id = par_id
		case:
			return ct.TYPE_NONE, false
		}
	}

	if step_len == 0 {
		return ct.TYPE_NONE, false
	}

	cur_t := ct.TYPE_NONE
	if root_expr != nil {
		cur_t = _eval_flow_expr_type(c, w.file_id, root_expr)
	} else if root_for_of != nil {
		rt := _eval_flow_expr_type(c, w.file_id, root_for_of.right)
		if rt != ct.TYPE_NONE && rt != ct.TYPE_ANY && rt != ct.TYPE_ERROR {
			if el, ok := get_iterable_element_type(c, rt); ok {
				cur_t = unwrap_awaited_type(c, el) if root_for_of.await else el
			} else if el2, ok2 := _get_symbol_iterator_element_type(c, rt, root_for_of.await); ok2 {
				cur_t = unwrap_awaited_type(c, el2) if root_for_of.await else el2
			}
		}
	}
	if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
	}

	// Walk top-down from root RHS down to `lhs_id`.
	for i := step_len - 1; i >= 0; i -= 1 {
		step := steps[i]
		switch step.kind {
		case .Array_Elem:
			if i == step_len - 1 && root_expr != nil {
				if arr_lit, is_arr := ast.expr_without_parens(root_expr).(^ast.Array_Expr); is_arr && arr_lit != nil {
					has_spread := false
					for raw_el in arr_lit.elements {
						if _, is_sp := raw_el.(^ast.Spread_Element); is_sp {
							has_spread = true
							break
						}
					}
					if !has_spread {
						if step.index < len(arr_lit.elements) {
							if el_expr, ok := ast.array_elem_as_expr(arr_lit.elements[step.index]); ok && el_expr != nil {
								cur_t = _eval_flow_expr_type(c, w.file_id, el_expr)
							} else {
								cur_t = ct.TYPE_UNDEFINED
							}
						} else {
							cur_t = ct.TYPE_UNDEFINED
						}
						continue
					}
				}
			}
			cur_t = _destr_array_elem_type(c, cur_t, step.index)
		case .Array_Rest:
			if elem_t, ok := get_iterable_element_type(c, cur_t); ok {
				cur_t = make_array_type(c, elem_t, false)
			} else {
				return ct.TYPE_NONE, false
			}
		case .Default_Init:
			def_t := _eval_destr_expr_flow_aware(c, w.file_id, step.init)
			nn_cur := _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined})
			if cur_t == ct.TYPE_UNDEFINED || nn_cur == ct.TYPE_NEVER {
				cur_t = def_t
			} else if def_t != ct.TYPE_NONE && def_t != ct.TYPE_ERROR {
				cur_t, _ = ct.make_union2(&c.store, nn_cur, def_t)
			} else {
				cur_t = nn_cur
			}
		case .Object_Prop_Ident:
			prop_t := ct.TYPE_ANY
			if prop, ok := get_property_of_type(c, cur_t, intern_str(c, step.name)); ok {
				prop_t = prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
				}
			} else {
				return ct.TYPE_NONE, false
			}
			cur_t = prop_t
			if step.init != nil {
				def_t := _eval_destr_expr_flow_aware(c, w.file_id, step.init)
				nn_cur := _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined})
				if cur_t == ct.TYPE_UNDEFINED || nn_cur == ct.TYPE_NEVER {
					cur_t = def_t
				} else if def_t != ct.TYPE_NONE && def_t != ct.TYPE_ERROR {
					cur_t, _ = ct.make_union2(&c.store, nn_cur, def_t)
				} else {
					cur_t = nn_cur
				}
			}
		case .Object_Prop_Key:
			if step.computed {
				if key_expr, ok := ast.property_key_as_expr(step.key); ok && key_expr != nil {
					kt := _eval_destr_expr_flow_aware(c, w.file_id, key_expr)
					if kt == ct.TYPE_NONE || kt == ct.TYPE_ERROR {
						return ct.TYPE_NONE, false
					}
					cur_t = get_indexed_access_type(c, cur_t, kt)
				} else {
					return ct.TYPE_NONE, false
				}
			} else {
				if key_atom, ok := _property_key_atom(c, w.file_id, step.key, false); ok {
					if prop, has_p := get_property_of_type(c, cur_t, key_atom); has_p {
						pt := prop.type_id
						if (.Optional in prop.flags) && c.opts.strict_null_checks {
							pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
						}
						cur_t = pt
					} else {
						return ct.TYPE_NONE, false
					}
				} else {
					return ct.TYPE_NONE, false
				}
			}
		}
		if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE, false
		}
	}

	return cur_t, true
}

@(private = "file", require_results)
_destr_array_elem_type :: proc(c: ^Checker, t: ct.Type_Id, idx: int) -> ct.Type_Id {
	if t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR {
		return t
	}
	if ct.store_kind(&c.store, t) == .Tuple {
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			if te, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
				return te
			}
			return ct.TYPE_UNDEFINED
		}
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_snap, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_snap, c.heap_alloc)
			}
			r_stack: [8]ct.Type_Id = ---
			r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_snap), c.heap_alloc)
			defer if r_heap {
				delete(r_buf, c.heap_alloc)
			}
			rn := 0
			for m in m_snap {
				et := _destr_array_elem_type(c, m, idx)
				if et != ct.TYPE_NONE && rn < len(r_buf) {
					r_buf[rn] = et
					rn += 1
				}
			}
			if rn > 0 {
				res, _ := ct.make_union(&c.store, r_buf[:rn])
				return res
			}
		}
	}
	if el, ok := get_iterable_element_type(c, t); ok {
		return _include_undefined_for_unchecked_index(c, el)
	}
	return ct.TYPE_NONE
}

// Evaluate an expression inside a destructuring pattern (default init or computed key)
// honoring cached flow-narrowed types and falling back to full flow-aware `check_expr`.
@(private = "file", require_results)
_eval_destr_expr_flow_aware :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_NONE
	}
	id := ast.expr_id(expr)
	if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
		return cached
	}
	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return _eval_flow_expr_type(c, file_id, expr)
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	res := check_expr(c, file_id, expr)
	c.diags = save_diags
	c.flow_state.eval_depth -= 1
	return res
}

@(private = "file", require_results)
_type_can_be_assignment_narrowed :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	return ct.store_kind(&c.store, t) == .Union || t == ct.TYPE_BOOLEAN
}

// Keep constituents of `declared_t` to which at least one constituent of `assigned_t` is assignable.
@(private = "file", require_results)
_get_assignment_reduced_type :: proc(
	c: ^Checker,
	declared_t, assigned_t: ct.Type_Id,
) -> ct.Type_Id {
	if declared_t == assigned_t || assigned_t == ct.TYPE_NONE || assigned_t == ct.TYPE_ERROR {
		return declared_t
	}
	if assigned_t == ct.TYPE_NEVER {
		return ct.TYPE_NEVER
	}
	if assigned_t == ct.TYPE_ANY {
		return declared_t
	}

	// Expand `boolean` as `true | false` so `let b: boolean; b = true;` narrows to `true`.
	bool_members := [2]ct.Type_Id{ct.TYPE_TRUE, ct.TYPE_FALSE}
	members: []ct.Type_Id
	if declared_t == ct.TYPE_BOOLEAN {
		members = bool_members[:]
	} else if ct.store_kind(&c.store, declared_t) == .Union {
		u := ct.store_union(&c.store, declared_t)
		if u == nil || len(u.types) == 0 {
			return declared_t
		}
		members = u.types
	} else {
		return declared_t
	}

	// Stack-buffered snapshot for <= 16 union members (zero heap alloc on common unions!).
	snap_stack: [16]ct.Type_Id
	kept_stack: [16]ct.Type_Id
	snap: []ct.Type_Id
	snap_heap := false
	if len(members) <= len(snap_stack) {
		snap = snap_stack[:len(members)]
	} else {
		snap, _ = make([]ct.Type_Id, len(members), c.heap_alloc)
		snap_heap = true
	}
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	copy(snap, members)

	kept_len := 0
	kept_heap: [dynamic]ct.Type_Id
	use_kept_heap := len(snap) > len(kept_stack)
	if use_kept_heap {
		kept_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
	}
	defer if use_kept_heap {
		delete(kept_heap)
	}

	for m in snap {
		if _type_maybe_assignable_to(c, assigned_t, m) {
			if use_kept_heap {
				_, _ = append(&kept_heap, m)
			} else {
				kept_stack[kept_len] = m
				kept_len += 1
			}
		}
	}
	kept_slice := kept_heap[:] if use_kept_heap else kept_stack[:kept_len]
	if len(kept_slice) == 0 {
		return declared_t
	}
	reduced, _ := ct.make_union(&c.store, kept_slice)
	// Only narrow if the assigned type is actually assignable to the reduced union (avoids bad narrowing on type errors).
	if is_type_assignable_to(c, assigned_t, reduced) {
		if declared_t == ct.TYPE_BOOLEAN && (reduced == ct.TYPE_TRUE || reduced == ct.TYPE_FALSE) {
			if fresh_b, ferr := ct.make_fresh_literal(&c.store, reduced); ferr == nil {
				return fresh_b
			}
		}
		// Preserve non-nullish Substitution narrowing (`error = this.#selectError` where
		// `declared_t = TError | null` and `assigned_t = Substitution(TError, {})`)!
		if ct.store_kind(&c.store, assigned_t) == .Substitution {
			if sub := ct.store_substitution(&c.store, assigned_t); sub != nil && sub.base_type == reduced {
				return assigned_t
			}
		}
		return reduced
	}
	return declared_t
}

@(private = "file", require_results)
_type_maybe_assignable_to :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, source) != .Union {
		return is_type_assignable_to(c, source, target)
	}
	u := ct.store_union(&c.store, source)
	if u == nil {
		return false
	}
	snap_stack: [16]ct.Type_Id
	snap: []ct.Type_Id
	snap_heap := false
	if len(u.types) <= len(snap_stack) {
		snap = snap_stack[:len(u.types)]
	} else {
		snap, _ = make([]ct.Type_Id, len(u.types), c.heap_alloc)
		snap_heap = true
	}
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	copy(snap, u.types)
	for m in snap {
		if is_type_assignable_to(c, m, target) {
			return true
		}
	}
	return false
}

// =============================================================================
// Assertion & Never-Returning Calls (Flow_Flag.Call)
// =============================================================================

@(private = "file", require_results)
_get_type_at_flow_call :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.nodes) {
		return {}, false
	}
	call, is_call := f.nodes[fn.node].(^ast.Call_Expr)
	if !is_call || call == nil {
		return {}, false
	}

	sig, has_sig := _get_call_effects_signature(c, w.file_id, call, is_flow_call = true)
	if !has_sig {
		return {}, false
	}

	// 1. Assertion predicates (`asserts x is T`, `asserts x`, `asserts this is T`).
	// TS2775: Assertions require the call target variable to have an explicit type annotation
	// (function declarations and explicitly typed variables/params qualify; unannotated `const f = (...) => ...` does not).
	if sig.predicate.kind == .Asserts_Identifier || sig.predicate.kind == .Asserts_This {
		if !_assertion_call_target_has_explicit_type(c, w.file_id, call.callee) {
			return {}, false
		}
		ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
			return ant_res, true
		}
		narrowed := ant_res.type_id
		if sig.predicate.type_id != ct.TYPE_NONE {
			narrowed = _narrow_by_type_predicate(w, ant_res.type_id, sig.predicate, call, true)
		} else if sig.predicate.kind == .Asserts_Identifier {
			pidx := int(sig.predicate.param_index)
			if pidx >= 0 && pidx < len(call.arguments) {
				if arg_expr, ok := ast.argument_as_expr(call.arguments[pidx]); ok && arg_expr != nil {
					if _is_always_false_expr(arg_expr) {
						return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
					}
					narrowed = _narrow_type(w, ant_res.type_id, arg_expr, true)
				}
			}
		}
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}, true
	}

	// 2. `never`-returning function call (e.g. `function fail(): never`) -> flow after call is unreachable!
	if .Never in ct.store_flags(&c.store, sig.return_type) {
		return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
	}

	return {}, false
}

// TS2775: Assertion call targets bound via `const`/`let`/`var` must carry an explicit type annotation.
@(private = "file", require_results)
_assertion_call_target_has_explicit_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee_expr: ast.Expr,
) -> bool {
	callee := ast.expr_without_parens(callee_expr)
	id, is_id := callee.(^ast.Ident_Ref)
	if !is_id || id == nil {
		return true
	}
	atom, in_pb := lookup_pb_atom(c, id.name)
	if !in_pb {
		return true
	}
	sym_id := binder.resolve_name(c.pb, file_id, id.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	if resolved, ok := _resolve_alias(c, sym_id); ok {
		sym_id = resolved
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || sym.value_declaration == binder.NODE_REF_NONE {
		return true
	}
	df := binder.get_file(c.pb, sym.value_declaration.file)
	if df == nil || int(sym.value_declaration.node) >= len(df.nodes) {
		return true
	}
	#partial switch n in df.nodes[sym.value_declaration.node] {
	case ^ast.Variable_Declarator:
		return n == nil || n.type_annotation != nil
	case ^ast.Binding_Ident:
		if int(sym.value_declaration.node) < len(df.parents) {
			par_id := df.parents[sym.value_declaration.node]
			if par_id != syntax.NODE_ID_NONE && int(par_id) < len(df.nodes) {
				if vd, is_vd := df.nodes[par_id].(^ast.Variable_Declarator); is_vd && vd != nil {
					return vd.type_annotation != nil
				}
			}
		}
	}
	return true
}

// =============================================================================
// Condition Narrowing (True_Condition / False_Condition)
// =============================================================================

@(private = "file", require_results)
_get_type_at_flow_condition :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> Flow_Result {
	ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
	if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
		return ant_res
	}
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(w.f.nodes) {
		return ant_res
	}
	expr, is_expr := _ast_node_to_expr(w.f.nodes[fn.node])
	if !is_expr || expr == nil {
		return ant_res
	}
	assume_true := .True_Condition in fn.flags
	narrowed := _narrow_type(w, ant_res.type_id, expr, assume_true)
	if narrowed == ct.TYPE_NEVER && ant_res.incomplete {
		narrowed = ct.TYPE_SILENT_NEVER
	}
	return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
}

@(private = "file", require_results)
_narrow_type :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_true: bool,
) -> ct.Type_Id {
	if expr == nil || t == ct.TYPE_NEVER || t == ct.TYPE_SILENT_NEVER || t == ct.TYPE_ERROR {
		return t
	}

	// Nullish coalescing LHS (`x ?? fallback`, `x ??= fallback`) narrows by optionality (null/undefined), not truthiness!
	if _is_nullish_coalesce_lhs(w.f, expr) {
		return _narrow_by_optionality(w, t, expr, assume_true)
	}

	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			return _narrow_by_chain_elem(w, t, e.expression, assume_true)
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return _narrow_type(w, t, e.expressions[len(e.expressions) - 1], assume_true)
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Logical_Not {
			return _narrow_type(w, t, e.argument, !assume_true)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			return _narrow_by_logical(w, t, e, assume_true)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			return _narrow_by_binary(w, t, e, assume_true)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			return _narrow_by_private_in(w, t, e, assume_true)
		}
	case ^ast.Call_Expr:
		if e != nil {
			return _narrow_by_call(w, t, e, assume_true)
		}
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			if left_expr, ok := _assign_target_to_expr(e.left); ok {
				t1 := _narrow_type(w, t, e.right, assume_true)
				return _narrow_by_truthiness(w, t1, left_expr, assume_true)
			}
		}
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target,
	     ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		return _narrow_by_truthiness(w, t, expr, assume_true)
	}
	return t
}

@(private = "file", require_results)
_narrow_by_chain_elem :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	elem: ast.Chain_Elem,
	assume_true: bool,
) -> ct.Type_Id {
	switch el in elem {
	case ^ast.Static_Member_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Computed_Member_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Private_Field_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Call_Expr:
		return _narrow_by_call(w, t, el, assume_true)
	case ^ast.Ts_Non_Null_Expr:
		return _narrow_type(w, t, el, assume_true)
	}
	return t
}

@(private = "file", require_results)
_narrow_by_logical :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Logical_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	switch e.op {
	case .And:
		if assume_true {
			t1 := _narrow_type(w, t, e.left, true)
			return _narrow_type(w, t1, e.right, true)
		}
		// !(a && b) => (!a) || (a && !b)
		t_left_false := _narrow_type(w, t, e.left, false)
		t_left_true := _narrow_type(w, t, e.left, true)
		t_right_false := _narrow_type(w, t_left_true, e.right, false)
		res, _ := ct.make_union2(&w.c.store, t_left_false, t_right_false)
		return res

	case .Or:
		if assume_true {
			// (a || b) => a || (!a && b)
			t_left_true := _narrow_type(w, t, e.left, true)
			t_left_false := _narrow_type(w, t, e.left, false)
			t_right_true := _narrow_type(w, t_left_false, e.right, true)
			res, _ := ct.make_union2(&w.c.store, t_left_true, t_right_true)
			return res
		}
		t1 := _narrow_type(w, t, e.left, false)
		return _narrow_type(w, t1, e.right, false)

	case .Coalesce:
		if assume_true {
			t_present := _narrow_by_optionality(w, t, e.left, true)
			t_absent := _narrow_by_optionality(w, t, e.left, false)
			t_right := _narrow_type(w, t_absent, e.right, true)
			res, _ := ct.make_union2(&w.c.store, t_present, t_right)
			return res
		}
		t_absent := _narrow_by_optionality(w, t, e.left, false)
		return _narrow_type(w, t_absent, e.right, false)
	}
	return t
}

@(private = "file", require_results)
_declared_type_is_union :: proc "contextless" (c: ^Checker, declared_t: ct.Type_Id) -> bool {
	dk := ct.store_kind(&c.store, declared_t)
	if dk == .Union {
		return true
	}
	if dk == .Substitution {
		if sub := ct.store_substitution(&c.store, declared_t); sub != nil {
			return ct.store_kind(&c.store, sub.base_type) == .Union
		}
	}
	return false
}

@(private = "file", require_results)
_narrow_by_optionality :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_present: bool,
) -> ct.Type_Id {
	c := w.c
	if !c.opts.strict_null_checks {
		return t
	}
	facts := _Type_Facts{.NE_Undefined_Or_Null} if assume_present else _Type_Facts{.EQ_Undefined_Or_Null}
	et := _extract_flow_target_for_walk(w, expr)
	if !et.valid {
		return t
	}
	if _flow_target_eq(w.target, et) {
		return _get_adjusted_type_with_facts(c, t, facts)
	}
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_facts(c, t, et.prop_chain[w.target.prop_len:disc_len], facts, _declared_type_is_union(c, w.declared_type))
	}
	return t
}

@(private = "file", require_results)
_narrow_by_truthiness :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	facts := _Type_Facts{.Truthy} if assume_true else _Type_Facts{.Falsy}

	// Check optional chain root narrowing (e.g. `if (obj?.prop)` narrows `obj` to non-nullish).
	cur_t := t
	if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, expr, w.target, _node_parent_is_chain_expr(w.f, ast.expr_id(expr))) {
		cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
	}

	et := _extract_flow_target_for_walk(w, expr)
	if !et.valid {
		return cur_t
	}
	if _flow_target_eq(w.target, et) {
		return _get_adjusted_type_with_facts(c, cur_t, facts)
	}

	// Discriminant truthiness (e.g. `if (r.ok)` on `{ ok: true, v: number } | { ok: false, e: string }`).
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_facts(c, cur_t, et.prop_chain[w.target.prop_len:disc_len], facts, _declared_type_is_union(c, w.declared_type))
	}

	// Check const alias to a condition expression up to MAX_CONST_ALIAS_DEPTH (2) levels
	// (e.g. `const isStr = typeof x === "string"; const ok = isStr && x.length > 0; if (ok)` / `if (!isStr)`).
	if w.alias_depth < MAX_CONST_ALIAS_DEPTH {
		if ir, is_ir := ast.expr_without_parens(expr).(^ast.Ident_Ref); is_ir && ir != nil {
			if vd, init_expr, has_init := _const_var_initializer(c, w.file_id, ir); has_init {
				if ast.expr_id(init_expr) != ir.id && _is_const_alias_valid_at_flow(w, vd) {
					w.alias_depth += 1
					narrowed := _narrow_type(w, cur_t, init_expr, assume_true)
					w.alias_depth -= 1
					return narrowed
				}
			}
		}
	}

	return cur_t
}

// =============================================================================
// Binary Operator Narrowing (`typeof`, `===`/`!==`/`==`/`!=`, `in`, `instanceof`)
// =============================================================================

@(private = "file", require_results)
_narrow_by_binary :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	#partial switch e.op {
	case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality:
		left := _unwrap_reference_candidate(e.left)
		right := _unwrap_reference_candidate(e.right)

		// 1. `typeof x === "string"` or `"string" === typeof x`
		if u, is_u := left.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
			if lit_str, ok := _extract_string_literal_text(right); ok {
				return _narrow_by_typeof(w, t, u.argument, e.op, lit_str, assume_true)
			}
		}
		if u, is_u := right.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
			if lit_str, ok := _extract_string_literal_text(left); ok {
				return _narrow_by_typeof(w, t, u.argument, e.op, lit_str, assume_true)
			}
		}

		// 2. Direct target equality: `x === val` or `val === x`
		left_target := _extract_flow_target_for_walk(w, left)
		if left_target.valid && _flow_target_eq(w.target, left_target) {
			val_t := _eval_flow_expr_type(c, w.file_id, right)
			return _narrow_type_by_equality_type(c, t, e.op, val_t, assume_true)
		}
		right_target := _extract_flow_target_for_walk(w, right)
		if right_target.valid && _flow_target_eq(w.target, right_target) {
			val_t := _eval_flow_expr_type(c, w.file_id, left)
			return _narrow_type_by_equality_type(c, t, e.op, val_t, assume_true)
		}

		// 2b. Optional-chain containment (`a?.b === "x"`, `a?.b === nonNullish`, or `a?.b !== undefined` narrows `a` non-nullish).
		cur_t := t
		if c.opts.strict_null_checks {
			if _optional_chain_contains_target(c, w.file_id, e.left, w.target) {
				val_t := _eval_flow_expr_type(c, w.file_id, right)
				if _optional_chain_eq_excludes_undefined(c, e.op, val_t, assume_true) {
					cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
				}
			} else if _optional_chain_contains_target(c, w.file_id, e.right, w.target) {
				val_t := _eval_flow_expr_type(c, w.file_id, left)
				if _optional_chain_eq_excludes_undefined(c, e.op, val_t, assume_true) {
					cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
				}
			}
		}

		// 3. Discriminated union equality: `action.kind === "add"` or `"add" === action.kind`
		if left_target.valid {
			if disc_len, ok := _discriminant_prop_slice(w.target, left_target); ok {
				val_t := _eval_flow_expr_type(c, w.file_id, right)
				return _narrow_by_discriminant_equality(c, cur_t, left_target.prop_chain[w.target.prop_len:disc_len], e.op, val_t, assume_true, _declared_type_is_union(c, w.declared_type))
			}
		}
		if right_target.valid {
			if disc_len, ok := _discriminant_prop_slice(w.target, right_target); ok {
				val_t := _eval_flow_expr_type(c, w.file_id, left)
				return _narrow_by_discriminant_equality(c, cur_t, right_target.prop_chain[w.target.prop_len:disc_len], e.op, val_t, assume_true, _declared_type_is_union(c, w.declared_type))
			}
		}

		// 4. Boolean comparison: `isFoo(x) === true`, `(typeof x === "string") === false`
		if bl, is_b := right.(^ast.Boolean_Literal); is_b && bl != nil {
			eff_eq := e.op == .Equality || e.op == .Strict_Equality
			eff_true := (assume_true == eff_eq) == bl.value
			return _narrow_type(w, cur_t, left, eff_true)
		}
		if bl, is_b := left.(^ast.Boolean_Literal); is_b && bl != nil {
			eff_eq := e.op == .Equality || e.op == .Strict_Equality
			eff_true := (assume_true == eff_eq) == bl.value
			return _narrow_type(w, cur_t, right, eff_true)
		}
		return cur_t

	case .In:
		return _narrow_by_in(w, t, e, assume_true)

	case .Instanceof:
		return _narrow_by_instanceof(w, t, e, assume_true)
	}
	return t
}

// =============================================================================
// `typeof` Narrowing
// =============================================================================

@(private = "file", require_results)
_narrow_by_typeof :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	operand: ast.Expr,
	op: syntax.Binary_Op,
	type_name: string,
	assume_true_in: bool,
) -> ct.Type_Id {
	assume_true := assume_true_in
	if op == .Inequality || op == .Strict_Inequality {
		assume_true = !assume_true
	}
	c := w.c
	cand := _unwrap_reference_candidate(operand)
	cur_t := t
	if c.opts.strict_null_checks && ((assume_true && type_name != "undefined") || (!assume_true && type_name == "undefined")) {
		if _optional_chain_contains_target(c, w.file_id, operand, w.target) {
			cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
		}
	}
	et := _extract_flow_target_for_walk(w, cand)
	if !et.valid {
		return cur_t
	}
	if _flow_target_eq(w.target, et) {
		return _narrow_type_by_typeof_name(c, cur_t, type_name, assume_true)
	}
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_typeof(c, cur_t, et.prop_chain[w.target.prop_len:disc_len], type_name, assume_true, _declared_type_is_union(c, w.declared_type))
	}
	return cur_t
}

@(private = "file", require_results)
_typeof_ne_fact :: proc "contextless" (type_name: string) -> _Type_Facts {
	switch type_name {
	case "string":
		return {.Typeof_NE_String}
	case "number":
		return {.Typeof_NE_Number}
	case "bigint":
		return {.Typeof_NE_BigInt}
	case "boolean":
		return {.Typeof_NE_Boolean}
	case "symbol":
		return {.Typeof_NE_Symbol}
	case "undefined":
		return {.NE_Undefined}
	case "object":
		return {.Typeof_NE_Object}
	case "function":
		return {.Typeof_NE_Function}
	}
	return {.Typeof_NE_Host_Object}
}

@(private = "file", require_results)
_narrow_type_by_typeof_name :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	type_name: string,
	assume_true: bool,
) -> ct.Type_Id {
	if !assume_true {
		return _get_adjusted_type_with_facts(c, t, _typeof_ne_fact(type_name))
	}
	switch type_name {
	case "string":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_STRING, {.Typeof_EQ_String})
	case "number":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NUMBER, {.Typeof_EQ_Number})
	case "bigint":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_BIGINT, {.Typeof_EQ_BigInt})
	case "boolean":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_BOOLEAN, {.Typeof_EQ_Boolean})
	case "symbol":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_ES_SYMBOL, {.Typeof_EQ_Symbol})
	case "undefined":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_UNDEFINED, {.EQ_Undefined})
	case "object":
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		obj_part := _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NON_PRIMITIVE_OBJECT, {.Typeof_EQ_Object})
		if !c.opts.strict_null_checks {
			return obj_part
		}
		null_part := _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NULL, {.EQ_Null})
		res, _ := ct.make_union2(&c.store, obj_part, null_part)
		return res
	case "function":
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		fn_t := _get_global_function_type(c)
		return _narrow_by_type_facts_and_implied(c, t, fn_t, {.Typeof_EQ_Function})
	}
	return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NON_PRIMITIVE_OBJECT, {.Typeof_EQ_Host_Object})
}

@(private = "file", require_results)
_get_global_function_type :: proc(c: ^Checker) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_function_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_function_sym)
	}
	return ct.TYPE_NON_PRIMITIVE_OBJECT
}

@(private = "file", require_results)
_narrow_by_type_facts_and_implied :: proc(
	c: ^Checker,
	t, implied_t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id
		map_stack: [16]ct.Type_Id
		snap: []ct.Type_Id
		snap_heap := false
		if len(u.types) <= len(snap_stack) {
			snap = snap_stack[:len(u.types)]
		} else {
			snap, _ = make([]ct.Type_Id, len(u.types), c.heap_alloc)
			snap_heap = true
		}
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		copy(snap, u.types)
		map_len := 0
		map_heap: [dynamic]ct.Type_Id
		use_map_heap := len(snap) > len(map_stack)
		if use_map_heap {
			map_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
		}
		defer if use_map_heap {
			delete(map_heap)
		}
		for m in snap {
			nm := _narrow_single_by_type_facts_and_implied(c, m, implied_t, facts)
			if nm != ct.TYPE_NEVER {
				if use_map_heap {
					_, _ = append(&map_heap, nm)
				} else {
					map_stack[map_len] = nm
					map_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, map_heap[:] if use_map_heap else map_stack[:map_len])
		return res
	}
	return _narrow_single_by_type_facts_and_implied(c, t, implied_t, facts)
}

@(private = "file", require_results)
_narrow_single_by_type_facts_and_implied :: proc(
	c: ^Checker,
	m, implied_t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	mf := ct.store_flags(&c.store, m)
	if .Never in mf {
		return ct.TYPE_NEVER
	}
	if .Any in mf || .Unknown in mf {
		return implied_t
	}
	// Special case: `typeof null === "object"`: `null` has Typeof_EQ_Object, NOT Non_Primitive;
	// handle `null` exclusively under `implied_t == TYPE_NULL` so we don't produce `null & object -> never`.
	if m == ct.TYPE_NULL {
		if implied_t == ct.TYPE_NULL {
			return ct.TYPE_NULL
		}
		return ct.TYPE_NEVER
	}
	// If constituent is already a subtype of `implied_t` (e.g. `"hello" <: string`, `{ a: 1 } <: object`, `() => void <: Function`).
	if is_type_related_to(c, m, implied_t, .Strict_Subtype) {
		if _has_type_facts(c, m, facts) {
			return m
		}
		return ct.TYPE_NEVER
	}
	// For callable object types vs `Function`, check call/construct signatures directly when `noLib` or structural fn!
	if facts == {.Typeof_EQ_Function} && _is_function_object_type(c, m) {
		return m
	}
	// If `implied_t` is a subtype of `m` (e.g. `m` is `{}` or `unknown` or a supertype).
	// Under `!strictNullChecks`, `null`/`undefined` are subtypes of every type, so skip
	// this fallback for nullish `implied_t` to avoid turning `typeof x === "object"` into `null`.
	if ((implied_t != ct.TYPE_NULL && implied_t != ct.TYPE_UNDEFINED) || c.opts.strict_null_checks) &&
		is_type_subtype_of(c, implied_t, m) {
		return implied_t
	}
	if _has_type_facts(c, m, facts) {
		base_m := m
		if ct.store_kind(&c.store, m) == .Substitution {
			if sub := ct.store_substitution(&c.store, m); sub != nil && !sub.is_no_infer && sub.constraint != ct.TYPE_NONE {
				if is_type_subtype_of(c, implied_t, sub.constraint) {
					base_m = sub.base_type
				}
			}
		}
		inter, _ := ct.make_intersection2(&c.store, base_m, implied_t)
		return inter
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_optional_chain_eq_excludes_undefined :: proc(
	c: ^Checker,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true: bool,
) -> bool {
	if _narrow_type_by_equality_type(c, ct.TYPE_UNDEFINED, op, val_t, assume_true) == ct.TYPE_NEVER {
		return true
	}
	if val_t == ct.TYPE_NONE || val_t == ct.TYPE_ERROR || (.Any in ct.store_flags(&c.store, val_t)) {
		return false
	}
	eff_eq := (op == .Equality || op == .Strict_Equality) == assume_true
	if !eff_eq {
		return false
	}
	if op == .Strict_Equality || op == .Strict_Inequality {
		return !_has_type_facts(c, val_t, {.EQ_Undefined})
	}
	return !_has_type_facts(c, val_t, {.EQ_Undefined_Or_Null})
}

// =============================================================================
// Equality Narrowing (`===`, `!==`, `==`, `!=`)
// =============================================================================

@(private = "file", require_results)
_narrow_type_by_equality_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true_in: bool,
) -> ct.Type_Id {
	if .Any in ct.store_flags(&c.store, t) || val_t == ct.TYPE_NONE || val_t == ct.TYPE_ERROR {
		return t
	}
	assume_true := assume_true_in
	if op == .Inequality || op == .Strict_Inequality {
		assume_true = !assume_true
	}
	is_double := op == .Equality || op == .Inequality
	vf := ct.store_flags(&c.store, val_t)

	// Null / undefined comparison.
	if (vf & ct.TYPE_FLAGS_NULLABLE) != {} {
		if !c.opts.strict_null_checks {
			return t
		}
		facts: _Type_Facts
		if is_double {
			facts = {.EQ_Undefined_Or_Null} if assume_true else {.NE_Undefined_Or_Null}
		} else if .Null in vf {
			facts = {.EQ_Null} if assume_true else {.NE_Null}
		} else {
			facts = {.EQ_Undefined} if assume_true else {.NE_Undefined}
		}
		return _get_adjusted_type_with_facts(c, t, facts)
	}

	// Null | undefined union value on RHS (e.g. `declare const n: null | undefined`).
	if ct.store_kind(&c.store, val_t) == .Union && _is_all_nullable(c, val_t) {
		if !c.opts.strict_null_checks {
			return t
		}
		facts := _Type_Facts{.EQ_Undefined_Or_Null} if assume_true else _Type_Facts{.NE_Undefined_Or_Null}
		return _get_adjusted_type_with_facts(c, t, facts)
	}

	reg_val := ct.get_regular_type(&c.store, val_t)

	if assume_true {
		// Narrow `unknown` or `{}` to compared primitive/unit value under strict `===`.
		if !is_double && (t == ct.TYPE_UNKNOWN || _is_empty_anonymous_object(c, t)) {
			if (vf & (ct.TYPE_FLAGS_PRIMITIVE | {.Non_Primitive})) != {} {
				return reg_val
			}
			if .Object in vf {
				return ct.TYPE_NON_PRIMITIVE_OBJECT
			}
		}
		return _filter_and_refine_equality_true(c, t, reg_val, is_double)
	}

	// `assume_true == false` (`!==` / `!=`): exclude unit types comparable to `val_t`.
	if ct.is_unit_type(&c.store, reg_val) {
		return _filter_equality_false(c, t, reg_val)
	}
	return t
}

@(private = "file", require_results)
_filter_and_refine_equality_true :: proc(
	c: ^Checker,
	t, val_t: ct.Type_Id,
	is_double: bool,
) -> ct.Type_Id {
	vf := ct.store_flags(&c.store, val_t)
	expand_bool := (vf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {}

	if t == ct.TYPE_BOOLEAN && expand_bool {
		return val_t if .Boolean_Literal in vf else ct.TYPE_BOOLEAN
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id
		kept_stack: [16]ct.Type_Id
		snap: []ct.Type_Id
		snap_heap := false
		if len(u.types) <= len(snap_stack) {
			snap = snap_stack[:len(u.types)]
		} else {
			snap, _ = make([]ct.Type_Id, len(u.types), c.heap_alloc)
			snap_heap = true
		}
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		copy(snap, u.types)

		kept_len := 0
		kept_heap: [dynamic]ct.Type_Id
		use_kept_heap := len(snap) > len(kept_stack)
		if use_kept_heap {
			kept_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
		}
		defer if use_kept_heap {
			delete(kept_heap)
		}
		for m in snap {
			nm := _filter_and_refine_equality_true(c, m, val_t, is_double)
			if nm != ct.TYPE_NEVER {
				if use_kept_heap {
					_, _ = append(&kept_heap, nm)
				} else {
					kept_stack[kept_len] = nm
					kept_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, kept_heap[:] if use_kept_heap else kept_stack[:kept_len])
		return res
	}

	// Single constituent check.
	comparable := is_type_comparable_to(c, t, val_t) || is_type_comparable_to(c, val_t, t) || _is_matching_string_enum_literal(c, t, val_t)
	if !comparable && is_double && _is_coercible_double_equals(c, t, val_t) {
		comparable = true
	}
	if !comparable {
		return ct.TYPE_NEVER
	}

	// Replace wide primitive with matching literal (`string` compared === `"ok"` -> `"ok"`).
	if !is_double {
		return _replace_primitive_with_literal(c, t, val_t)
	}
	return t
}

@(private = "file", require_results)
_is_matching_string_enum_literal :: proc "contextless" (c: ^Checker, a, b: ct.Type_Id) -> bool {
	af := ct.store_flags(&c.store, a)
	bf := ct.store_flags(&c.store, b)
	if !((.String_Literal in af) && (.String_Literal in bf)) {
		return false
	}
	a_enum := .Enum_Literal in af
	b_enum := .Enum_Literal in bf
	if a_enum == b_enum {
		return false
	}
	al := ct.store_literal(&c.store, a)
	bl := ct.store_literal(&c.store, b)
	return al != nil && bl != nil && al.kind == .String && bl.kind == .String && al.str_atom == bl.str_atom
}

@(private = "file", require_results)
_filter_equality_false :: proc(
	c: ^Checker,
	t, unit_val: ct.Type_Id,
) -> ct.Type_Id {
	if t == ct.TYPE_BOOLEAN {
		if unit_val == ct.TYPE_TRUE {
			return ct.TYPE_FALSE
		}
		if unit_val == ct.TYPE_FALSE {
			return ct.TYPE_TRUE
		}
		return t
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return t
		}
		snap_stack: [16]ct.Type_Id
		kept_stack: [16]ct.Type_Id
		snap: []ct.Type_Id
		snap_heap := false
		if len(u.types) <= len(snap_stack) {
			snap = snap_stack[:len(u.types)]
		} else {
			snap, _ = make([]ct.Type_Id, len(u.types), c.heap_alloc)
			snap_heap = true
		}
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		copy(snap, u.types)

		kept_len := 0
		kept_heap: [dynamic]ct.Type_Id
		use_kept_heap := len(snap) > len(kept_stack)
		if use_kept_heap {
			kept_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
		}
		defer if use_kept_heap {
			delete(kept_heap)
		}
		for m in snap {
			nm := _filter_equality_false(c, m, unit_val)
			if nm != ct.TYPE_NEVER {
				if use_kept_heap {
					_, _ = append(&kept_heap, nm)
				} else {
					kept_stack[kept_len] = nm
					kept_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, kept_heap[:] if use_kept_heap else kept_stack[:kept_len])
		return res
	}
	if ct.is_unit_type(&c.store, t) && (is_type_comparable_to(c, t, unit_val) || is_type_comparable_to(c, unit_val, t) || _is_matching_string_enum_literal(c, t, unit_val)) {
		return ct.TYPE_NEVER
	}
	return t
}

@(private = "file", require_results)
_replace_primitive_with_literal :: proc(
	c: ^Checker,
	t, val_t: ct.Type_Id,
) -> ct.Type_Id {
	tf := ct.store_flags(&c.store, t)
	vf := ct.store_flags(&c.store, val_t)
	if .String in tf && (vf & ct.Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
		return val_t
	}
	if .Number in tf && (.Number_Literal in vf || .Enum_Literal in vf) {
		return val_t
	}
	if .BigInt in tf && .BigInt_Literal in vf {
		return val_t
	}
	if .Boolean in tf && .Boolean_Literal in vf {
		return val_t
	}
	return t
}

@(private = "file", require_results)
_is_coercible_double_equals :: proc "contextless" (c: ^Checker, a, b: ct.Type_Id) -> bool {
	af := ct.store_flags(&c.store, a)
	bf := ct.store_flags(&c.store, b)
	m := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BOOLEAN_LIKE
	return (af & m) != {} && (bf & m) != {}
}

// =============================================================================
// Discriminated Union Narrowing (Equality, Truthiness, typeof, Predicate, Switch)
// =============================================================================

@(private = "file", require_results)
_lookup_prop_chain_on_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
) -> (ct.Type_Id, bool) {
	cur := t
	for prop_atom in props {
		if cur == ct.TYPE_NULL || cur == ct.TYPE_UNDEFINED {
			return ct.TYPE_UNDEFINED, false
		}
		if prop, ok := get_property_of_type(c, cur, prop_atom); ok {
			pt := prop.type_id
			if (.Optional in prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			cur = pt
			continue
		}
		if idx_t, has_idx := get_index_value_of_type(c, cur, ct.TYPE_STRING); has_idx {
			cur = idx_t
			continue
		}
		if _is_numeric_prop_atom(c, prop_atom) {
			if (ct.store_flags(&c.store, cur) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				cur = ct.TYPE_STRING
				continue
			}
			if idx_t, has_num := get_index_value_of_type(c, cur, ct.TYPE_NUMBER); has_num {
				cur = idx_t
				continue
			}
		}
		return ct.TYPE_UNDEFINED, false
	}
	return cur, true
}

@(private = "file", require_results)
_is_numeric_prop_atom :: proc(c: ^Checker, atom: str.Atom) -> bool {
	s := atom_str(c, atom)
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_narrow_by_discriminant_equality :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true: bool,
	allow_single_never: bool,
) -> ct.Type_Id {
	if len(props) == 0 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _narrow_type_by_equality_type(c, prop_t, op, val_t, assume_true) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			// If property does not exist on this constituent, treat as undefined for comparison.
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _narrow_type_by_equality_type(c, prop_t, op, val_t, assume_true)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_facts :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	facts: _Type_Facts,
	allow_single_never: bool,
) -> ct.Type_Id {
	if len(props) == 0 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _get_adjusted_type_with_facts(c, prop_t, facts) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _get_adjusted_type_with_facts(c, prop_t, facts)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	type_name: string,
	assume_true: bool,
	allow_single_never: bool,
) -> ct.Type_Id {
	if len(props) == 0 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _narrow_type_by_typeof_name(c, prop_t, type_name, assume_true) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _narrow_type_by_typeof_name(c, prop_t, type_name, assume_true)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

// =============================================================================
// `in`, `#priv in`, `instanceof`, `Array.isArray`, and Type Predicate Narrowing
// =============================================================================

@(private = "file", require_results)
_narrow_by_in :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	rhs := _unwrap_reference_candidate(e.right)
	rhs_target := _extract_flow_target(c, w.file_id, rhs)
	if !rhs_target.valid || !_flow_target_eq(w.target, rhs_target) {
		return t
	}

	// Fast syntactic path for `string` / no-substitution template literals BEFORE `_eval_flow_expr_type`,
	// because `check_expr` may have cached a widened `string` type for the literal node.
	prop_atom := str.ATOM_NONE
	key_t := ct.TYPE_NONE
	has_key := false
	if lit_str, is_lit := _extract_string_literal_text(e.left); is_lit {
		prop_atom = intern_str(c, lit_str)
		key_t = ct.TYPE_STRING
		has_key = true
	} else {
		left_t := _eval_flow_expr_type(c, w.file_id, e.left)
		prop_atom, key_t, has_key = _extract_in_key(c, left_t)
	}
	if !has_key {
		return t
	}

	is_known := _some_constituent_has_in_prop(c, t, prop_atom, key_t)
	if is_known {
		return _filter_constituents_by_in(c, t, prop_atom, key_t, assume_true)
	}

	// Unknown property in true branch (e.g. `"foo" in obj` where `obj: object` or `unknown`):
	// intersect with `{ foo: unknown }`.
	if assume_true {
		rec_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err == nil {
			p := [1]ct.Prop_Info{{
				name    = prop_atom,
				type_id = ct.TYPE_UNKNOWN,
			}}
			_ = ct.object_freeze_members(&c.store, rec_obj, p[:])
			if t == ct.TYPE_UNKNOWN {
				return rec_obj
			}
			inter, _ := ct.make_intersection2(&c.store, t, rec_obj)
			return inter
		}
	}
	return t
}

@(private = "file", require_results)
_extract_in_key :: proc(c: ^Checker, left_t: ct.Type_Id) -> (atom: str.Atom, key_t: ct.Type_Id, ok: bool) {
	if lit := ct.store_literal(&c.store, left_t); lit != nil {
		if lit.kind == .String {
			return lit.str_atom, ct.TYPE_STRING, true
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text), ct.TYPE_NUMBER, true
		}
	}
	if ct.store_kind(&c.store, left_t) == .Unique_Symbol {
		return _unique_symbol_key_atom(c, left_t), ct.TYPE_ES_SYMBOL, true
	}
	return str.ATOM_NONE, ct.TYPE_NONE, false
}

@(private = "file", require_results)
_some_constituent_has_in_prop :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if depth >= 4 {
		return false
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return false
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		for m in snap {
			if _constituent_has_in_prop_declared(c, m, prop_atom, key_t, depth) {
				return true
			}
		}
		return false
	}
	return _constituent_has_in_prop_declared(c, t, prop_atom, key_t, depth)
}

@(private = "file", require_results)
_constituent_has_in_prop_declared :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if depth >= 4 {
		return false
	}
	mf := ct.store_flags(&c.store, m)
	if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE | {.Never, .Unknown, .Non_Primitive})) != {} {
		return false
	}
	mk := ct.store_kind(&c.store, m)
	if mk == .Type_Parameter || mk == .Substitution {
		if con := get_base_constraint_type(c, m); con != ct.TYPE_NONE && con != m && con != ct.TYPE_UNKNOWN {
			return _some_constituent_has_in_prop(c, con, prop_atom, key_t, depth + 1)
		}
		return false
	}
	if _, ok := get_property_of_type(c, m, prop_atom); ok {
		return true
	}
	if _, has_idx := get_index_value_of_type(c, m, key_t); has_idx {
		return true
	}
	return false
}

@(private = "file", require_results)
_narrow_in_single_constituent :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if depth >= 4 {
		return m
	}
	mk := ct.store_kind(&c.store, m)
	if mk == .Type_Parameter || mk == .Substitution {
		base_tp := m
		if mk == .Substitution {
			if sub := ct.store_substitution(&c.store, m); sub != nil {
				base_tp = sub.base_type
			}
		}
		if con := get_base_constraint_type(c, m); con != ct.TYPE_NONE && con != m && con != ct.TYPE_UNKNOWN {
			if _some_constituent_has_in_prop(c, con, prop_atom, key_t, depth + 1) {
				narrowed_con := _filter_constituents_by_in(c, con, prop_atom, key_t, assume_true, depth + 1)
				if narrowed_con == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
				if narrowed_con != con {
					sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
					return sub_t
				}
				return m
			}
		}
	}
	if _is_in_presence_possible(c, m, prop_atom, key_t, assume_true) {
		return m
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_filter_constituents_by_in :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			nm := _narrow_in_single_constituent(c, m, prop_atom, key_t, assume_true, depth)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	return _narrow_in_single_constituent(c, t, prop_atom, key_t, assume_true, depth)
}

@(private = "file", require_results)
_is_in_presence_possible :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
) -> bool {
	mf := ct.store_flags(&c.store, m)
	if .Any in mf || .Unknown in mf || .Error_Flag in mf {
		return true
	}
	if (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
		return !assume_true
	}
	if prop, ok := get_property_of_type(c, m, prop_atom); ok {
		if .Optional in prop.flags {
			return true
		}
		return assume_true
	}
	if _, has_idx := get_index_value_of_type(c, m, key_t); has_idx {
		return true
	}
	return !assume_true
}

@(private = "file", require_results)
_narrow_by_private_in :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Private_In_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	if e.left == nil {
		return t
	}
	rhs := _unwrap_reference_candidate(e.right)
	rhs_target := _extract_flow_target(c, w.file_id, rhs)
	if !rhs_target.valid || !_flow_target_eq(w.target, rhs_target) {
		return t
	}
	// Ergonomic brand check (`#priv in x`): resolve the enclosing class declaring `#priv`
	// and narrow `x` to that class's instance (or static constructor) brand type!
	if brand_t, has_brand := _resolve_enclosing_private_brand_type(c, w.file_id, w.f, e.id, e.left.name); has_brand {
		if assume_true {
			return _get_narrowed_type(c, t, brand_t, true, true)
		}
		return _get_narrowed_type(c, t, brand_t, false, true)
	}
	priv_atom := _intern_private_name(c, e.left.name)
	return _filter_constituents_by_in(c, t, priv_atom, ct.TYPE_STRING, assume_true)
}

@(private = "file", require_results)
_resolve_enclosing_private_brand_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	priv_name: string,
) -> (ct.Type_Id, bool) {
	if f != nil && node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.parents) {
		cur := f.parents[node_id]
		for _ in 0 ..< 128 {
			if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
				break
			}
			if cn, is_cls := f.nodes[cur].(^ast.Class_Node); is_cls && cn != nil && cn.body != nil {
				for elem in cn.body.body {
					is_static := false
					matched := false
					#partial switch el in elem {
					case ^ast.Property_Definition:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					case ^ast.Accessor_Property:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					case ^ast.Method_Definition:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					}
					if matched {
						cls_sym := _node_symbol(c, file_id, cn.id)
						if cls_sym != binder.SYMBOL_ID_NONE {
							brand_t := get_type_of_symbol(c, cls_sym) if is_static else get_declared_type_of_symbol(c, cls_sym)
							if brand_t != ct.TYPE_NONE && brand_t != ct.TYPE_ERROR {
								return brand_t, true
							}
						}
					}
				}
			}
			cur = f.parents[cur]
		}
	}
	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		inst_t := get_declared_type_of_symbol(c, c.cur_class_sym)
		if inst_t != ct.TYPE_NONE && inst_t != ct.TYPE_ERROR {
			return inst_t, true
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_narrow_by_instanceof :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	lhs := _unwrap_reference_candidate(e.left)
	lhs_target := _extract_flow_target(c, w.file_id, lhs)
	if !lhs_target.valid || !_flow_target_eq(w.target, lhs_target) {
		if assume_true && c.opts.strict_null_checks && _optional_chain_contains_target(c, w.file_id, e.left, w.target) {
			return _get_adjusted_type_with_facts(c, t, {.NE_Undefined_Or_Null})
		}
		return t
	}

	right_t := _eval_flow_expr_type(c, w.file_id, e.right)
	if right_t == ct.TYPE_NONE || right_t == ct.TYPE_ERROR || right_t == ct.TYPE_ANY {
		return t
	}
	inst_t := _get_instance_type_of_ctor(c, right_t)
	if inst_t == ct.TYPE_NONE || inst_t == ct.TYPE_ERROR {
		return t
	}
	// Do not narrow `any` to global `Object` or `Function`; in false branch don't exclude empty object.
	if !assume_true && _is_empty_anonymous_object(c, inst_t) {
		return t
	}
	cur_t := t
	if assume_true {
		// Primitive values (`string`, `number`, `boolean`, `symbol`, `bigint`, `null`, `undefined`, `void`)
		// are never `instanceof` any constructor at runtime.
		cur_t = _remove_primitives_for_instanceof(c, cur_t)
		if cur_t == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
	}
	res := _get_narrowed_type(c, cur_t, inst_t, assume_true, true)
	if assume_true && res == ct.TYPE_NEVER && cur_t != ct.TYPE_NEVER {
		w.hard_never = true
	}
	return res
}

@(private = "file", require_results)
_is_primitive_for_instanceof :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, t)
	prim := ct.TYPE_FLAGS_STRING_LIKE |
		ct.TYPE_FLAGS_NUMBER_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE |
		ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_ES_SYMBOL_LIKE |
		ct.Type_Flags{.Null, .Undefined, .Void}
	return (f & prim) != {}
}

@(private = "file", require_results)
_remove_primitives_for_instanceof :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if _is_primitive_for_instanceof(c, t) {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		has_prim := false
		for m in u.types {
			if _is_primitive_for_instanceof(c, m) {
				has_prim = true
				break
			}
		}
		if !has_prim {
			return t
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			if !_is_primitive_for_instanceof(c, m) && kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	return t
}

@(private = "file", require_results)
_get_instance_type_of_ctor :: proc(c: ^Checker, ctor_t: ct.Type_Id) -> ct.Type_Id {
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, ctor_t, true, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) > 0 {
		ret_stack: [16]ct.Type_Id = ---
		ret_buf, ret_heap := _stack_or_heap_alloc(ct.Type_Id, ret_stack[:], len(sigs), c.heap_alloc)
		defer if ret_heap {
			delete(ret_buf, c.heap_alloc)
		}
		ret_len := 0
		for sid in sigs {
			sig := ct.store_signature(&c.store, sid)
			if sig == nil || sig.return_type == ct.TYPE_NONE || ret_len >= len(ret_buf) {
				continue
			}
			ret_t := sig.return_type
			if len(sig.type_params) > 0 {
				tp_stack: [8]ct.Type_Id = ---
				tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
				defer if tp_heap {
					delete(tps, c.heap_alloc)
				}
				any_stack: [8]ct.Type_Id = ---
				any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(tps), c.heap_alloc)
				defer if any_heap {
					delete(any_args, c.heap_alloc)
				}
				if len(tps) > 0 && len(any_args) == len(tps) {
					for i in 0 ..< len(any_args) {
						any_args[i] = ct.TYPE_ANY
					}
					if mapper, m_err := ct.make_array_mapper(&c.store, tps, any_args); m_err == nil && mapper != ct.MAPPER_ID_NONE {
						wrapped_class := false
						if ct.store_kind(&c.store, ret_t) == .Object {
							rh := ct.store_header(&c.store, ret_t)
							if rh != nil && (.Class in rh.object_flags) && (.Reference not_in rh.object_flags) {
								if ro := ct.store_object(&c.store, ret_t); ro != nil {
									ro_tparams := ct.object_type_params(&c.store, ro)
									if len(ro_tparams) > 0 {
										if len(ro_tparams) == len(any_args) {
											ret_t, _ = ct.make_type_reference(&c.store, ret_t, any_args)
											wrapped_class = true
										} else {
											inst_args, ia_err := make([]ct.Type_Id, len(ro_tparams), c.heap_alloc)
											if ia_err == nil {
												defer delete(inst_args, c.heap_alloc)
												for tp, i in ro_tparams {
													inst_args[i] = instantiate_type(c, tp, mapper)
												}
												ret_t, _ = ct.make_type_reference(&c.store, ret_t, inst_args)
												wrapped_class = true
											}
										}
									}
								}
							}
						}
						if !wrapped_class {
							ret_t = instantiate_type(c, ret_t, mapper)
						}
					}
				}
			}
			ret_buf[ret_len] = ret_t
			ret_len += 1
		}
		if ret_len > 0 {
			u, _ := ct.make_union(&c.store, ret_buf[:ret_len])
			return u
		}
	}
	proto_atom := intern_str(c, "prototype")
	if prop, ok := get_property_of_type(c, ctor_t, proto_atom); ok && prop.type_id != ct.TYPE_ANY {
		return prop.type_id
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_narrow_by_call :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	call: ^ast.Call_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	cur_t := t
	if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, call, w.target, _node_parent_is_chain_expr(w.f, call.id)) {
		cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
	}

	// 1. Special built-in `Array.isArray(x)` (supports `T[]`, `readonly T[]`, tuples, `unknown`, `noLib`, discriminants).
	if _is_array_is_array_call(call) && len(call.arguments) >= 1 {
		if arg_expr, ok := ast.argument_as_expr(call.arguments[0]); ok && arg_expr != nil {
			cand := _unwrap_reference_candidate(arg_expr)
			if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, arg_expr, w.target) {
				cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
			}
			arg_target := _extract_flow_target_for_walk(w, cand)
			if arg_target.valid {
				if _flow_target_eq(w.target, arg_target) {
					return _narrow_by_array_is_array(c, cur_t, assume_true)
				}
				if disc_len, is_disc := _discriminant_prop_slice(w.target, arg_target); is_disc {
					return _narrow_by_discriminant_array(c, cur_t, arg_target.prop_chain[w.target.prop_len:disc_len], assume_true)
				}
			}
		}
	}

	// 2. User-defined type predicate calls (`isFoo(x)` or `obj.isFoo()`).
	sig, has_sig := _get_call_effects_signature(c, w.file_id, call, is_flow_call = true)
	if !has_sig {
		return cur_t
	}
	if sig.predicate.kind == .Identifier || sig.predicate.kind == .This {
		return _narrow_by_type_predicate(w, cur_t, sig.predicate, call, assume_true)
	}
	return cur_t
}

@(private = "file", require_results)
_is_array_is_array_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	sm, is_sm := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil || sm.property.name != "isArray" {
		return false
	}
	ir, is_ir := ast.expr_without_parens(sm.object).(^ast.Ident_Ref)
	return is_ir && ir != nil && ir.name == "Array"
}

@(private = "file", require_results)
_is_array_or_tuple_with_readonly :: proc(c: ^Checker, t: ct.Type_Id) -> (is_arr_or_tup: bool, is_readonly: bool) {
	if _, is_ro, is_arr := get_array_element_type(c, t); is_arr {
		return true, is_ro
	}
	if ct.store_kind(&c.store, t) == .Tuple {
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			return true, tup.is_readonly
		}
	}
	return false, false
}

@(private = "file", require_results)
_narrow_by_array_is_array :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	assume_true: bool,
) -> ct.Type_Id {
	if !assume_true {
		if ct.store_kind(&c.store, t) == .Union {
			u := ct.store_union(&c.store, t)
			if u == nil {
				return t
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				if !_is_array_or_tuple_type(c, m) && kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
		if is_at, is_ro := _is_array_or_tuple_with_readonly(c, t); is_at {
			return t if is_ro else ct.TYPE_NEVER
		}
		tk_f := ct.store_kind(&c.store, t)
		if tk_f == .Type_Parameter || tk_f == .Substitution {
			if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
				if _narrow_by_array_is_array(c, base, false) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}

	// `assume_true == true`: keep mutable array/tuple constituents, narrow `readonly T[]`/`readonly [...]`
	// and `any`/`unknown`/`object`/`{}` to `any[]` (matching TS `Array.isArray(x): x is any[]`).
	tf := ct.store_flags(&c.store, t)
	if .Any in tf || .Unknown in tf {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			nm := _narrow_by_array_is_array(c, m, true)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	if is_at, is_ro := _is_array_or_tuple_with_readonly(c, t); is_at {
		return make_array_type(c, ct.TYPE_ANY, false) if is_ro else t
	}
	any_arr := make_array_type(c, ct.TYPE_ANY, false)
	tk_t := ct.store_kind(&c.store, t)
	if tk_t == .Type_Parameter || tk_t == .Substitution {
		base_tp := t
		if tk_t == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
			narrowed_base := _narrow_by_array_is_array(c, base, true)
			if narrowed_base == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_base == base {
				return t
			}
			if !is_type_subtype_of(c, any_arr, base) {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_base, false)
				return sub_t
			}
		}
		inter, _ := ct.make_intersection2(&c.store, t, any_arr)
		return inter
	}
	if t == ct.TYPE_NON_PRIMITIVE_OBJECT || _is_empty_anonymous_object(c, t) || is_type_subtype_of(c, any_arr, t) {
		return any_arr
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_narrow_by_discriminant_array :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	assume_true: bool,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_array_is_array(c, prop_t, assume_true) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_is_array_or_tuple_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t) == .Tuple {
		return true
	}
	_, _, is_arr := get_array_element_type(c, t)
	return is_arr
}

@(private = "file", require_results)
_narrow_by_type_predicate :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	pred: ct.Type_Predicate_Info,
	call: ^ast.Call_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	if pred.type_id == ct.TYPE_NONE || pred.type_id == ct.TYPE_ERROR {
		return t
	}
	// Don't narrow from `any` if the predicate type is global `Object` or `Function` (matches `tsgo`).
	if (.Any in ct.store_flags(&c.store, t)) && (_is_global_object_interface(c, pred.type_id) || _is_global_function_interface(c, pred.type_id)) {
		return t
	}
	arg_expr: ast.Expr
	if pred.kind == .Identifier || pred.kind == .Asserts_Identifier {
		pidx := int(pred.param_index)
		if pidx < 0 || pidx >= len(call.arguments) {
			return t
		}
		ae, ok := ast.argument_as_expr(call.arguments[pidx])
		if !ok || ae == nil {
			return t
		}
		arg_expr = ae
	} else if pred.kind == .This || pred.kind == .Asserts_This {
		if sm, ok := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr); ok && sm != nil {
			arg_expr = sm.object
		} else {
			return t
		}
	} else {
		return t
	}

	cand := _unwrap_reference_candidate(arg_expr)
	cur_t := t
	arg_target := _extract_flow_target_for_walk(w, cand)
	if arg_target.valid && _flow_target_eq(w.target, arg_target) {
		return _get_narrowed_type(c, cur_t, pred.type_id, assume_true, false)
	}
	if c.opts.strict_null_checks && _optional_chain_contains_target(c, w.file_id, arg_expr, w.target) {
		if (assume_true && !_has_type_facts(c, pred.type_id, {.EQ_Undefined})) ||
			(!assume_true && _is_all_nullable(c, pred.type_id)) {
			cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
		}
	}
	if !arg_target.valid {
		return cur_t
	}
	if disc_len, is_disc := _discriminant_prop_slice(w.target, arg_target); is_disc {
		props := arg_target.prop_chain[w.target.prop_len:disc_len]
		tk := ct.store_kind(&c.store, cur_t)
		if tk == .Union {
			u := ct.store_union(&c.store, cur_t)
			if u == nil {
				return cur_t
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				prop_t, found := _lookup_prop_chain_on_type(c, m, props)
				if !found {
					prop_t = ct.TYPE_UNDEFINED
				}
				if _get_narrowed_type(c, prop_t, pred.type_id, assume_true, false) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		} else if _declared_type_is_union(c, w.declared_type) && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, cur_t, props); found {
				if _get_narrowed_type(c, prop_t, pred.type_id, assume_true, false) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
	}
	return cur_t
}

// Narrow `t` by a predicate or `instanceof` candidate type `candidate`.
@(private = "file", require_results)
_get_narrowed_type :: proc(
	c: ^Checker,
	t, candidate: ct.Type_Id,
	assume_true: bool,
	check_derived: bool,
) -> ct.Type_Id {
	if !assume_true {
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		if t == candidate {
			return ct.TYPE_NEVER
		}
		if ct.store_kind(&c.store, t) == .Union {
			u := ct.store_union(&c.store, t)
			if u == nil {
				return ct.TYPE_NEVER
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				excluded := (.Any not_in ct.store_flags(&c.store, m)) && _is_excluded_in_false_branch(c, m, candidate, check_derived)
				if !excluded && kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
		if _is_excluded_in_false_branch(c, t, candidate, check_derived) {
			return ct.TYPE_NEVER
		}
		return t
	}

	// `assume_true == true`
	tf := ct.store_flags(&c.store, t)
	if .Any in tf || .Unknown in tf {
		return candidate
	}
	if t == candidate {
		return candidate
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			if _is_type_derived_or_subtype(c, m, candidate, check_derived) {
				if kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			} else if _is_type_derived_or_subtype(c, candidate, m, check_derived) {
				if kept_len < len(kept_buf) {
					kept_buf[kept_len] = candidate
					kept_len += 1
				}
			}
		}
		if kept_len > 0 {
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
	} else {
		if _is_type_derived_or_subtype(c, t, candidate, check_derived) {
			return t
		}
		if _is_type_derived_or_subtype(c, candidate, t, check_derived) {
			return candidate
		}
	}

	// Fallback: assignability or intersection.
	if is_type_assignable_to(c, candidate, t) {
		return candidate
	}
	if is_type_assignable_to(c, t, candidate) {
		return t
	}
	if ct.store_kind(&c.store, t) == .Object {
		ensure_object_members_resolved(c, t)
	}
	if ct.store_kind(&c.store, candidate) == .Object {
		ensure_object_members_resolved(c, candidate)
	}
	inter, _ := ct.make_intersection2(&c.store, t, candidate)
	return inter
}

@(private = "file", require_results)
_is_excluded_in_false_branch :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	check_derived: bool,
) -> bool {
	if source == target {
		return true
	}
	// Do NOT exclude `object` (`TYPE_NON_PRIMITIVE_OBJECT`) against a permissive-`any` index-signature
	// type such as `Record<PropertyKey, any>` (`{ [k: string]: any }`): `object` is only assignable
	// to such types via `any`, NOT a strict subtype!
	if .Non_Primitive in ct.store_flags(&c.store, source) {
		eff_t := target
		if ct.store_kind(&c.store, eff_t) == .Mapped && !could_contain_type_variables(c, eff_t) {
			if resolved := resolve_mapped_type(c, eff_t); resolved != ct.TYPE_NONE {
				eff_t = resolved
			}
		}
		if ct.store_kind(&c.store, eff_t) == .Object {
			ensure_object_members_resolved(c, eff_t)
			if tobj := ct.store_object(&c.store, eff_t); tobj != nil && len(ct.object_index_infos(&c.store, tobj)) > 0 {
				return false
			}
		}
	}
	return _is_type_derived_or_subtype(c, source, target, check_derived)
}

@(private = "file", require_results)
_is_type_derived_or_subtype :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	check_derived: bool,
) -> bool {
	if source == target {
		return true
	}
	if check_derived {
		if _is_primitive_for_instanceof(c, source) {
			return false
		}
		sh := ct.store_header(&c.store, source)
		if sh != nil && sh.kind == .Type_Parameter {
			if con := get_type_param_constraint(c, source); con != ct.TYPE_NONE && con != source {
				return _is_type_derived_or_subtype(c, con, target, true)
			}
		}
		// Unwrap `.Reference` shells (`ZodType<any, any, any>`) to their underlying class target
		// so nominal class hierarchy checks run instead of falling through to structural subtyping.
		src_cls := source
		if sh != nil && sh.kind == .Object && (.Reference in sh.object_flags) {
			if sobj := ct.store_object(&c.store, source); sobj != nil && sobj.target != ct.TYPE_NONE {
				src_cls = sobj.target
			}
		}
		th := ct.store_header(&c.store, target)
		tgt_cls := target
		if th != nil && th.kind == .Object && (.Reference in th.object_flags) {
			if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
				tgt_cls = tobj.target
			}
		}
		src_ch := ct.store_header(&c.store, src_cls)
		tgt_ch := ct.store_header(&c.store, tgt_cls)
		if src_ch != nil && tgt_ch != nil && tgt_ch.kind == .Object && (.Class in tgt_ch.object_flags) && tgt_ch.symbol != binder.SYMBOL_ID_NONE {
			if src_ch.kind == .Object && (.Class in src_ch.object_flags) && src_ch.symbol != binder.SYMBOL_ID_NONE {
				return _is_class_derived_from(c, src_ch.symbol, tgt_ch.symbol)
			}
			// Nominal check for `instanceof Class`: an anonymous object literal type `{ x: string }`
			// is NOT derived from `class E { x: string | undefined }` even if structurally assignable.
			if src_ch.kind == .Object && (.Anonymous in src_ch.object_flags) && src_ch.symbol == binder.SYMBOL_ID_NONE {
				return false
			}
		}
		if _is_global_object_interface(c, target) && sh != nil &&
			(sh.kind == .Object || sh.kind == .Tuple || (.Non_Primitive in sh.flags)) {
			return true
		}
	}
	// Any callable or constructable object type satisfies a `x is Function` type predicate,
	// whereas a non-callable object (even `{ [key: string]: any }`) is NEVER a `Function`!
	if !check_derived && _is_global_function_interface(c, target) {
		if _is_function_object_type(c, source) {
			return true
		}
		if sh := ct.store_header(&c.store, source); sh != nil && (sh.kind == .Object || sh.kind == .Intersection || sh.kind == .Tuple || sh.kind == .Mapped) {
			return false
		}
	}
	return is_type_subtype_of(c, source, target)
}

@(private = "file", require_results)
_is_global_object_interface :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	_ensure_globals_cached(c)
	return c.global_object_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_object_sym
}

@(private = "file", require_results)
_is_global_function_interface :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	_ensure_globals_cached(c)
	return c.global_function_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_function_sym
}

// =============================================================================
// Switch Clause Narrowing (Flow_Flag.Switch_Clause)
// =============================================================================

@(private = "file", require_results)
_get_type_at_switch_clause :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> Flow_Result {
	ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
	if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
		return ant_res
	}
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(w.f.nodes) {
		return ant_res
	}
	sw, is_sw := w.f.nodes[fn.node].(^ast.Switch_Stmt)
	if !is_sw || sw == nil {
		return ant_res
	}

	clause_start_u16, clause_end_u16 := binder.flow_switch_clause_range(fn)
	clause_start := int(clause_start_u16)
	clause_end := int(clause_end_u16)
	if clause_end > len(sw.cases) {
		clause_end = len(sw.cases)
	}
	if clause_start > clause_end {
		clause_start = clause_end
	}

	c := w.c
	t := ant_res.type_id
	disc := _unwrap_reference_candidate(sw.discriminant)

	// 1. `switch (true)`
	if bl, is_b := disc.(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
		narrowed := _narrow_by_switch_on_true(w, t, sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}

	// 2. `switch (typeof x)`
	if u, is_u := disc.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
		op_target := _extract_flow_target_for_walk(w, _unwrap_reference_candidate(u.argument))
		if op_target.valid {
			if _flow_target_eq(w.target, op_target) {
				narrowed := _narrow_by_switch_typeof(c, t, sw, clause_start, clause_end)
				return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
			}
			if disc_len, is_disc := _discriminant_prop_slice(w.target, op_target); is_disc {
				narrowed := _narrow_by_discriminant_switch_typeof(c, t, op_target.prop_chain[w.target.prop_len:disc_len], sw, clause_start, clause_end)
				return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
			}
		}
		return ant_res
	}

	// 3. `switch (x)` or discriminated `switch (action.kind)` / destructured `switch (kind)`
	disc_target := _extract_flow_target_for_walk(w, disc)
	if !disc_target.valid {
		return ant_res
	}
	if _flow_target_eq(w.target, disc_target) {
		narrowed := _narrow_by_switch_discriminant(c, w.file_id, t, sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}
	if disc_len, is_disc := _discriminant_prop_slice(w.target, disc_target); is_disc {
		narrowed := _narrow_by_discriminant_switch(c, w.file_id, t, disc_target.prop_chain[w.target.prop_len:disc_len], sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}

	return ant_res
}

@(private = "file", require_results)
_narrow_by_switch_discriminant :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	clause_count := max(clause_end - clause_start, 0)
	case_stack: [16]ct.Type_Id = ---
	case_buf, case_heap := _stack_or_heap_alloc(ct.Type_Id, case_stack[:], clause_count, c.heap_alloc)
	defer if case_heap {
		delete(case_buf, c.heap_alloc)
	}
	case_len := 0

	for i in clause_start ..< clause_end {
		cs := sw.cases[i]
		if cs == nil {
			continue
		}
		if cs.test == nil {
			has_default = true
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		nt := _narrow_type_by_equality_type(c, t, .Strict_Equality, ct_t, true)
		if nt != ct.TYPE_NEVER && case_len < len(case_buf) {
			case_buf[case_len] = nt
			case_len += 1
		}
	}

	case_union := ct.TYPE_NEVER
	if case_len > 0 {
		case_union, _ = ct.make_union(&c.store, case_buf[:case_len])
	}
	if !has_default {
		return case_union
	}

	// Default (or implicit bypass): exclude all handled unit case types!
	default_t := t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		default_t = _narrow_type_by_equality_type(c, default_t, .Strict_Inequality, ct_t, true)
		if default_t == ct.TYPE_NEVER {
			break
		}
	}

	if case_union == ct.TYPE_NEVER {
		return default_t
	}
	if default_t == ct.TYPE_NEVER {
		return case_union
	}
	res, _ := ct.make_union2(&c.store, case_union, default_t)
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_switch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	t: ct.Type_Id,
	props: []str.Atom,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_switch_discriminant(c, file_id, prop_t, sw, clause_start, clause_end) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_switch_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	clause_count := max(clause_end - clause_start, 0)
	parts_stack: [16]ct.Type_Id = ---
	parts_buf, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], clause_count, c.heap_alloc)
	defer if parts_heap {
		delete(parts_buf, c.heap_alloc)
	}
	parts_len := 0

	for i in clause_start ..< clause_end {
		cs := sw.cases[i]
		if cs == nil {
			continue
		}
		if cs.test == nil {
			has_default = true
			continue
		}
		if lit_str, ok := _extract_string_literal_text(cs.test); ok {
			nt := _narrow_type_by_typeof_name(c, t, lit_str, true)
			if nt != ct.TYPE_NEVER && parts_len < len(parts_buf) {
				parts_buf[parts_len] = nt
				parts_len += 1
			}
		} else {
			return t
		}
	}

	case_union := ct.TYPE_NEVER
	if parts_len > 0 {
		case_union, _ = ct.make_union(&c.store, parts_buf[:parts_len])
	}
	if !has_default {
		return case_union
	}

	default_t := t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		if lit_str, ok := _extract_string_literal_text(cs.test); ok {
			default_t = _narrow_type_by_typeof_name(c, default_t, lit_str, false)
		}
	}
	if case_union == ct.TYPE_NEVER {
		return default_t
	}
	if default_t == ct.TYPE_NEVER {
		return case_union
	}
	res, _ := ct.make_union2(&c.store, case_union, default_t)
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_switch_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_switch_typeof(c, prop_t, sw, clause_start, clause_end) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_switch_on_true :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	cur := t
	for i in 0 ..< clause_start {
		if cs := sw.cases[i]; cs != nil && cs.test != nil {
			cur = _narrow_type(w, cur, cs.test, false)
		}
	}
	for i in clause_start ..< clause_end {
		if cs := sw.cases[i]; cs != nil && cs.test == nil {
			has_default = true
		}
	}
	if has_default {
		for i in clause_end ..< len(sw.cases) {
			if cs := sw.cases[i]; cs != nil && cs.test != nil {
				cur = _narrow_type(w, cur, cs.test, false)
			}
		}
		return cur
	}
	clause_count := max(clause_end - clause_start, 0)
	parts_stack: [16]ct.Type_Id = ---
	parts_buf, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], clause_count, w.c.heap_alloc)
	defer if parts_heap {
		delete(parts_buf, w.c.heap_alloc)
	}
	parts_len := 0
	for i in clause_start ..< clause_end {
		if cs := sw.cases[i]; cs != nil && cs.test != nil {
			nt := _narrow_type(w, cur, cs.test, true)
			if nt != ct.TYPE_NEVER && parts_len < len(parts_buf) {
				parts_buf[parts_len] = nt
				parts_len += 1
			}
		}
	}
	res, _ := ct.make_union(&w.c.store, parts_buf[:parts_len])
	return res
}

// Return true iff `sw` exhaustively covers all possible values of its discriminant.
@(private = "file", require_results)
_is_exhaustive_switch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sw: ^ast.Switch_Stmt,
) -> bool {
	if sw == nil || len(sw.cases) == 0 {
		return false
	}
	for cs in sw.cases {
		if cs != nil && cs.test == nil {
			return true
		}
	}
	disc := _unwrap_reference_candidate(sw.discriminant)

	// `switch (typeof x)` exhaustive check.
	if u, is_u := disc.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
		op_t := _eval_flow_expr_type(c, file_id, u.argument)
		if op_t == ct.TYPE_NONE || op_t == ct.TYPE_ANY || op_t == ct.TYPE_ERROR {
			return false
		}
		seen_typeof_mask: u8 = 0
		rem := op_t
		for cs in sw.cases {
			if cs == nil || cs.test == nil {
				continue
			}
			lit_str, ok := _extract_string_literal_text(cs.test)
			if !ok {
				return false
			}
			switch lit_str {
			case "string":
				seen_typeof_mask |= 1 << 0
			case "number":
				seen_typeof_mask |= 1 << 1
			case "bigint":
				seen_typeof_mask |= 1 << 2
			case "boolean":
				seen_typeof_mask |= 1 << 3
			case "symbol":
				seen_typeof_mask |= 1 << 4
			case "undefined":
				seen_typeof_mask |= 1 << 5
			case "object":
				seen_typeof_mask |= 1 << 6
			case "function":
				seen_typeof_mask |= 1 << 7
			}
			rem = _narrow_type_by_typeof_name(c, rem, lit_str, false)
		}
		if seen_typeof_mask == 0xFF {
			return true
		}
		return rem == ct.TYPE_NEVER
	}

	disc_t := _eval_flow_expr_type(c, file_id, disc)
	if disc_t == ct.TYPE_NONE || disc_t == ct.TYPE_ANY || disc_t == ct.TYPE_UNKNOWN || disc_t == ct.TYPE_ERROR {
		return false
	}
	if !_is_finite_unit_type(c, disc_t) {
		return false
	}
	rem := disc_t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		if !ct.is_unit_type(&c.store, ct_t) {
			return false
		}
		rem = _narrow_type_by_equality_type(c, rem, .Strict_Inequality, ct_t, true)
	}
	return rem == ct.TYPE_NEVER
}

@(private = "file", require_results)
_is_finite_unit_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_BOOLEAN || ct.is_unit_type(&c.store, t) {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if m != ct.TYPE_BOOLEAN && !ct.is_unit_type(&c.store, m) {
				return false
			}
		}
		return true
	}
	return false
}

// =============================================================================
// Type Facts Computation
// =============================================================================

@(private = "file", require_results)
_get_adjusted_type_with_facts :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	if t == ct.TYPE_UNKNOWN && c.opts.strict_null_checks {
		// Expand `unknown` -> `{} | null | undefined`, filter, and recombine if all 3 remain.
		parts := [3]ct.Type_Id{ct.TYPE_EMPTY_OBJECT, ct.TYPE_NULL, ct.TYPE_UNDEFINED}
		kept: [dynamic; 3]ct.Type_Id
		for p in parts {
			if _has_type_facts(c, p, facts) {
				append(&kept, p)
			}
		}
		if len(kept) == 3 {
			return ct.TYPE_UNKNOWN
		}
		res, _ := ct.make_union(&c.store, kept[:])
		return res
	}
	if t == ct.TYPE_BOOLEAN {
		has_t := _has_type_facts(c, ct.TYPE_TRUE, facts)
		has_f := _has_type_facts(c, ct.TYPE_FALSE, facts)
		if has_t && has_f {
			return ct.TYPE_BOOLEAN
		}
		if has_t {
			return ct.TYPE_TRUE
		}
		if has_f {
			return ct.TYPE_FALSE
		}
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			nm := _get_adjusted_type_with_facts(c, m, facts)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Index {
		key_con, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		narrowed_con := _get_adjusted_type_with_facts(c, key_con, facts)
		if narrowed_con == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if narrowed_con != key_con {
			sub_t, _ := ct.make_substitution_type(&c.store, t, narrowed_con, false)
			return sub_t
		}
		return t
	}
	if tk == .Type_Parameter || tk == .Substitution || tk == .Indexed_Access {
		base_tp := t
		if tk == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		con := get_base_constraint_type(c, t)
		if con != ct.TYPE_NONE && con != t && con != ct.TYPE_UNKNOWN {
			narrowed_con := _get_adjusted_type_with_facts(c, con, facts)
			if narrowed_con == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_con != con {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
				return sub_t
			}
			return t
		}
		if tk == .Type_Parameter && c.opts.strict_null_checks {
			narrowed_unk := _get_adjusted_type_with_facts(c, ct.TYPE_UNKNOWN, facts)
			if narrowed_unk != ct.TYPE_UNKNOWN && narrowed_unk != ct.TYPE_NEVER {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_unk, false)
				return sub_t
			}
		}
	}
	if _has_type_facts(c, t, facts) {
		return t
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_has_type_facts :: proc(c: ^Checker, t: ct.Type_Id, mask: _Type_Facts) -> bool {
	return (_get_type_facts(c, t) & mask) != {}
}

@(private = "file", require_results)
_get_type_facts :: proc(c: ^Checker, t_in: ct.Type_Id) -> _Type_Facts {
	t := t_in
	h := ct.store_header(&c.store, t)
	if h == nil {
		return _FACTS_ALL
	}
	strict := c.opts.strict_null_checks

	if h.kind == .Index {
		key_con, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		return _get_type_facts(c, key_con)
	}
	if h.kind == .Type_Parameter {
		if con := get_type_param_constraint(c, t); con != ct.TYPE_NONE {
			return _get_type_facts(c, con)
		}
		return _FACTS_ALL
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN {
				return _get_type_facts(c, sub.constraint)
			}
			return _get_type_facts(c, sub.base_type)
		}
		return _FACTS_ALL
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, t)
		if inter == nil || len(inter.types) == 0 {
			return _FACTS_ALL
		}
		has_prim := ct.type_contains_flag(&c.store, t, ct.TYPE_FLAGS_PRIMITIVE)
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(inter.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		anded := _FACTS_ALL
		for m in snap {
			if has_prim && (.Object in ct.store_flags(&c.store, m)) {
				continue
			}
			anded &= _get_type_facts(c, m)
		}
		return anded
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return {}
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		ored: _Type_Facts
		for m in snap {
			ored |= _get_type_facts(c, m)
		}
		return ored
	}

	f := h.flags
	if .Never in f {
		return {}
	}
	if .Any in f || .Unknown in f || .Error_Flag in f {
		return _FACTS_ALL
	}
	if .Undefined in f || .Void in f {
		return _FACTS_ALL_TYPEOF_NE | {.EQ_Undefined, .EQ_Undefined_Or_Null, .NE_Null, .Falsy}
	}
	if .Null in f {
		// In JS, `typeof null === "object"`, so `null` has Typeof_EQ_Object and LACKS Typeof_NE_Object!
		return (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object}) | {.Typeof_EQ_Object, .EQ_Null, .EQ_Undefined_Or_Null, .NE_Undefined, .Falsy}
	}
	if .String in f || .String_Mapping in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_String}) | {.Typeof_EQ_String} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .String_Literal in f || .Template_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_String}) | {.Typeof_EQ_String} | _FACTS_NON_NULLISH
		is_empty := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_empty = len(lit.raw_text) == 0
		}
		if is_empty {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Number in f || .Enum in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Number}) | {.Typeof_EQ_Number} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Number_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Number}) | {.Typeof_EQ_Number} | _FACTS_NON_NULLISH
		is_zero := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_zero = lit.num_val == 0 || math.is_nan(lit.num_val)
		}
		if is_zero {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .BigInt in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_BigInt}) | {.Typeof_EQ_BigInt} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .BigInt_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_BigInt}) | {.Typeof_EQ_BigInt} | _FACTS_NON_NULLISH
		is_zero := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_zero = lit.raw_text == "0" || lit.raw_text == "-0"
		}
		if is_zero {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Boolean in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Boolean}) | {.Typeof_EQ_Boolean} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Boolean_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Boolean}) | {.Typeof_EQ_Boolean} | _FACTS_NON_NULLISH
		is_true := t == ct.TYPE_TRUE
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_true = lit.bool_val
		}
		if is_true {
			return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
		}
		return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if (f & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Symbol}) | {.Typeof_EQ_Symbol} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if .Non_Primitive in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Object, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if .Object in f {
		if _is_empty_anonymous_object(c, t) {
			return (_FACTS_ALL - {.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null}) if strict else _FACTS_ALL
		}
		if _is_function_object_type(c, t) {
			base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Function, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Function, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
			return base if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Object, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	return _FACTS_ALL
}

@(private = "file", require_results)
_is_empty_anonymous_object :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || .Anonymous not_in h.object_flags {
		return false
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 && len(ct.object_call_sigs(&c.store, obj)) == 0 && len(ct.object_construct_sigs(&c.store, obj)) == 0 && len(ct.object_index_infos(&c.store, obj)) == 0
}

@(private = "file", require_results)
_is_function_object_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_function_object_type(c, m) {
					return true
				}
			}
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	_ensure_globals_cached(c)
	if c.global_function_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_function_sym {
		return true
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return false
	}
	return len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0
}

@(private = "file", require_results)
_is_all_nullable :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	if (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_NULLABLE) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) == {} {
				return false
			}
		}
		return true
	}
	return false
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

@(private = "file", require_results)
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
				if cm, is_cm := ast.expr_without_parens(left_expr).(^ast.Computed_Member_Expr); is_cm && cm != nil && _flow_target_is_this(ft) {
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

@(private = "file", require_results)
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

// =============================================================================
// Flow_Target Extraction, Comparison & Expression Evaluation Helpers
// =============================================================================

@(private = "file", require_results)
_intern_private_name :: proc(c: ^Checker, name: string) -> str.Atom {
	buf: [256]u8 = ---
	if len(name) + 1 <= len(buf) {
		buf[0] = '#'
		copy(buf[1:], name)
		return intern_str(c, string(buf[:len(name) + 1]))
	}
	heap_buf, err := make([]u8, len(name) + 1, c.heap_alloc)
	if err != nil {
		c.oom = true
		return str.ATOM_NONE
	}
	defer delete(heap_buf, c.heap_alloc)
	heap_buf[0] = '#'
	copy(heap_buf[1:], name)
	return intern_str(c, string(heap_buf))
}

@(private = "file", require_results)
_extract_flow_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> Flow_Target {
	if expr == nil {
		return {}
	}
	// Fast reject expression kinds that can never produce a Flow_Target without touching target_cache.
	#partial switch _ in expr {
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target,
	     ^ast.Assignment_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr,
	     ^ast.Private_Field_Expr, ^ast.Paren_Expr, ^ast.Ts_Non_Null_Expr, ^ast.Chain_Expr:
	case:
		return {}
	}
	node_id := ast.expr_id(expr)
	fs := &c.flow_state
	slot: u32
	nid_p1: u32
	if node_id != syntax.NODE_ID_NONE {
		nid_p1 = u32(node_id) + 1
		slot = u32(_mix64((u64(file_id) << 32) | u64(node_id)) >> 32) & (FLOW_TARGET_CACHE_SLOTS - 1)
		if len(fs.target_cache) > 0 {
			entry := &fs.target_cache[slot]
			if entry.node_id_plus1 == nid_p1 && entry.file_id == file_id {
				return entry.target
			}
		}
	}

	res := _extract_flow_target_uncached(c, file_id, expr)

	if node_id != syntax.NODE_ID_NONE {
		if len(fs.target_cache) == 0 && fs.allocator.procedure != nil {
			cache, err := make([]Flow_Target_Cache_Entry, FLOW_TARGET_CACHE_SLOTS, fs.allocator)
			if err == nil {
				fs.target_cache = cache
			}
		}
		if len(fs.target_cache) > 0 {
			fs.target_cache[slot] = Flow_Target_Cache_Entry{
				file_id       = file_id,
				node_id_plus1 = nid_p1,
				target        = res,
			}
		}
	}
	return res
}

@(private = "file", require_results)
_extract_flow_target_uncached :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> Flow_Target {
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _extract_flow_target(c, file_id, e.expression) if e != nil else {}
	case ^ast.Ts_Non_Null_Expr:
		return _extract_flow_target(c, file_id, e.expression) if e != nil else {}
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _extract_flow_target(c, file_id, ce)
			case ^ast.Computed_Member_Expr:
				return _extract_flow_target(c, file_id, ce)
			case ^ast.Private_Field_Expr:
				return _extract_flow_target(c, file_id, ce)
			}
		}
		return {}
	case ^ast.Ident_Ref:
		if e == nil {
			return {}
		}
		atom, in_pb := lookup_pb_atom(c, e.name)
		if !in_pb {
			return {}
		}
		sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return {}
		}
		return Flow_Target{
			base_sym = binder.get_canonical_symbol(c.pb, sym_id),
			valid    = true,
		}
	case ^ast.This_Expr:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .This, valid = true}
	case ^ast.Super_Expr:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .Super, valid = true}
	case ^ast.Import_Meta:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .Import_Meta, valid = true}
	case ^ast.New_Target:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .New_Target, valid = true}
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			if le, ok := _assign_target_to_expr(e.left); ok {
				return _extract_flow_target(c, file_id, le)
			}
		}
		return {}
	case ^ast.Static_Member_Expr:
		if e == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		base.prop_chain[base.prop_len] = intern_str(c, e.property.name)
		base.prop_len += 1
		return base
	case ^ast.Private_Field_Expr:
		if e == nil || e.field == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		base.prop_chain[base.prop_len] = _intern_private_name(c, e.field.name)
		base.prop_len += 1
		return base
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		if prop_atom, ok := _computed_index_atom(c, e.expression); ok {
			base.prop_chain[base.prop_len] = prop_atom
			base.prop_syms[base.prop_len] = binder.SYMBOL_ID_NONE
			base.prop_len += 1
			return base
		}
		// TS 5.5 control-flow narrowing for constant indexed accesses `obj[k]` (including chained
		// accesses like `oldChild[DOM_STASH][2]` where `DOM_STASH` is a local or imported `const`).
		if ki, is_ki := ast.expr_without_parens(e.expression).(^ast.Ident_Ref); is_ki && ki != nil {
			if k_atom, in_pb := lookup_pb_atom(c, ki.name); in_pb {
				k_sym := binder.resolve_name(c.pb, file_id, ki.id, k_atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if _is_const_or_unmutated_param_sym(c, file_id, k_sym) {
					base.prop_chain[base.prop_len] = str.ATOM_NONE
					base.prop_syms[base.prop_len] = binder.get_canonical_symbol(c.pb, k_sym)
					base.prop_len += 1
					return base
				}
			}
		}
		return {}
	}
	return {}
}

@(private = "file", require_results)
_is_const_or_unmutated_param_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, canon)
	if sym == nil {
		return false
	}
	if .Alias in sym.flags && binder.symbol_alias_kind(c.pb, sym) != .None {
		if target_sym, ok := _resolve_alias(c, canon); ok && target_sym != canon {
			if tsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, target_sym)); tsym != nil {
				return .Const_Variable in tsym.flags
			}
		}
		return false
	}
	if .Const_Variable in sym.flags {
		return true
	}
	if (.Block_Scoped_Variable in sym.flags) || (.Function_Scoped_Variable in sym.flags) {
		if .Export_Value not_in sym.flags {
			return !_is_symbol_mutated_in_file(c, file_id, canon)
		}
	}
	is_param := false
	if binder.symbol_has_decls(sym) {
		ref := sym.first_decl
		if df := binder.get_file(c.pb, ref.file); df != nil && int(ref.node) < len(df.nodes) {
			if _, ok := df.nodes[ref.node].(^ast.Formal_Parameter); ok {
				is_param = true
			}
		}
	}
	if !is_param {
		return false
	}
	return !_is_symbol_mutated_in_file(c, file_id, canon)
}

@(private = "file", require_results)
_flow_target_uses_prop_sym :: proc "contextless" (t: Flow_Target, sym: binder.Symbol_Id) -> bool {
	if !t.valid || sym == binder.SYMBOL_ID_NONE || t.prop_len == 0 {
		return false
	}
	for i in 0 ..< int(t.prop_len) {
		if t.prop_syms[i] == sym {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_extract_simple_assign_flow_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Simple_Assign_Target,
) -> Flow_Target {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Static_Member_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Computed_Member_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Private_Field_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
		return _extract_flow_target(c, file_id, t)
	}
	return {}
}

@(private = "file", require_results)
_computed_index_atom :: proc(c: ^Checker, expr: ast.Expr) -> (str.Atom, bool) {
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.String_Literal:
		if e != nil {
			return intern_str(c, string(e.value)), true
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			lit_t, _ := ct.make_number_literal(&c.store, e.value)
			if ld := ct.store_literal(&c.store, lit_t); ld != nil {
				return intern_str(c, ld.raw_text), true
			}
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			return intern_str(c, string(e.quasis[0].cooked)), true
		}
	}
	return str.ATOM_NONE, false
}

@(private = "file", require_results)
_flow_target_eq :: proc "contextless" (a, b: Flow_Target) -> bool {
	if !a.valid || !b.valid || a.base_kind != b.base_kind ||
		a.is_destr_pattern != b.is_destr_pattern ||
		a.destr_pattern != b.destr_pattern || a.base_sym != b.base_sym || a.prop_len != b.prop_len {
		return false
	}
	for i in 0 ..< int(a.prop_len) {
		if a.prop_chain[i] != b.prop_chain[i] || a.prop_syms[i] != b.prop_syms[i] {
			return false
		}
	}
	return true
}

// Return true iff `prefix` is a strict prefix of `full` (e.g. `obj` is a strict prefix of `obj.a.b`).
@(private = "file", require_results)
_flow_target_is_prefix :: proc "contextless" (prefix, full: Flow_Target) -> bool {
	if !prefix.valid || !full.valid || prefix.base_kind != full.base_kind ||
		prefix.is_destr_pattern != full.is_destr_pattern ||
		prefix.destr_pattern != full.destr_pattern || prefix.base_sym != full.base_sym {
		return false
	}
	if prefix.prop_len >= full.prop_len {
		return false
	}
	for i in 0 ..< int(prefix.prop_len) {
		if prefix.prop_chain[i] != full.prop_chain[i] || prefix.prop_syms[i] != full.prop_syms[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_discriminant_prop_slice :: proc "contextless" (target, access: Flow_Target) -> (end_idx: u8, ok: bool) {
	// TypeScript narrows discriminated unions only on a single-level direct property
	// (`x.prop === lit` narrows `x`, `x.a.b === lit` narrows `x.a` but NOT outer `x`).
	if _flow_target_is_prefix(target, access) && access.prop_len == target.prop_len + 1 {
		if access.prop_syms[target.prop_len] != binder.SYMBOL_ID_NONE {
			return 0, false
		}
		return access.prop_len, true
	}
	return 0, false
}

@(private = "file", require_results)
_node_parent_is_chain_expr :: proc "contextless" (f: ^binder.File_Bind_Result, id: syntax.Node_Id) -> bool {
	if f == nil || id == syntax.NODE_ID_NONE || int(id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	_, is_chain := f.nodes[par_id].(^ast.Chain_Expr)
	return is_chain
}

@(private = "file", require_results)
_optional_chain_contains_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	target: Flow_Target,
	in_chain: bool = false,
) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _optional_chain_contains_target(c, file_id, e.expression, target, in_chain) if e != nil else false
	case ^ast.Ts_Non_Null_Expr:
		return _optional_chain_contains_target(c, file_id, e.expression, target, in_chain) if e != nil else false
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Computed_Member_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Private_Field_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Call_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Call_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.callee)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.callee, target, true)
		}
	}
	return false
}

// Safely evaluate the type of an expression during CFA without emitting duplicate diagnostics
// or polluting `node_types` for statements that haven't been checked yet.
@(private = "file", require_results)
_eval_flow_expr_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_NONE
	}
	// Fast zero-side-effect path for literals, `undefined`, and simple identifiers.
	// Check syntactic literals BEFORE `_get_cached_node_type` so widened cached `string`/`number`
	// types (e.g. from no-substitution template literals `` `foo` ``) never mask exact literal types!
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.Null_Literal:
		return ct.TYPE_NULL
	case ^ast.Boolean_Literal:
		if e != nil {
			return ct.TYPE_TRUE if e.value else ct.TYPE_FALSE
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			lit, _ := ct.make_number_literal(&c.store, e.value)
			return lit
		}
	case ^ast.String_Literal:
		if e != nil {
			raw := string(e.value)
			lit, _ := ct.make_string_literal(&c.store, intern_str(c, raw), raw)
			return lit
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.quasis) > 0 {
			if len(e.expressions) == 0 && len(e.quasis) == 1 {
				raw := string(e.quasis[0].cooked)
				lit, _ := ct.make_string_literal(&c.store, intern_str(c, raw), raw)
				return lit
			}
			if len(e.expressions) > 0 && len(e.quasis) == len(e.expressions) + 1 {
				texts_stack: [8]string = ---
				types_stack: [8]ct.Type_Id = ---
				texts, t_heap := _stack_or_heap_alloc(string, texts_stack[:], len(e.quasis), c.heap_alloc)
				expr_types, e_heap := _stack_or_heap_alloc(ct.Type_Id, types_stack[:], len(e.expressions), c.heap_alloc)
				defer {
					if t_heap {
						delete(texts, c.heap_alloc)
					}
					if e_heap {
						delete(expr_types, c.heap_alloc)
					}
				}
				if len(texts) == len(e.quasis) && len(expr_types) == len(e.expressions) {
					ok_all := true
					for q, i in e.quasis {
						texts[i] = string(q.cooked)
					}
					for sub, i in e.expressions {
						et := _eval_flow_expr_type(c, file_id, sub)
						if et == ct.TYPE_NONE || et == ct.TYPE_ANY || et == ct.TYPE_ERROR {
							ok_all = false
							break
						}
						expr_types[i] = et
					}
					if ok_all {
						if tpl_t := eval_template_literal_type(c, texts, expr_types); tpl_t != ct.TYPE_NONE && tpl_t != ct.TYPE_ERROR {
							return tpl_t
						}
					}
				}
			}
		}
	case ^ast.BigInt_Literal:
		if e != nil {
			lit, _ := ct.make_bigint_literal(&c.store, intern_str(c, e.value), e.value)
			return lit
		}
	}

	id := ast.expr_id(expr)
	if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
		return cached
	}

	#partial switch e in unwrapped {
	case ^ast.Ident_Ref:
		if e != nil {
			if e.name == "undefined" {
				return ct.TYPE_UNDEFINED
			}
			if e.name == "NaN" || e.name == "Infinity" {
				return ct.TYPE_NUMBER
			}
			if atom, ok := lookup_pb_atom(c, e.name); ok {
				sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym_id != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, sym_id)
				}
			}
			return ct.TYPE_ANY
		}
	case ^ast.Static_Member_Expr:
		if e != nil && !e.optional {
			obj_t := _eval_flow_expr_type(c, file_id, e.object)
			if obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ANY && obj_t != ct.TYPE_ERROR {
				if prop, ok := get_property_of_type(c, obj_t, intern_str(c, e.property.name)); ok {
					pt := prop.type_id
					if (.Optional in prop.flags) && c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
					return pt
				}
			}
		}
	}

	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return ct.TYPE_ANY
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	res := check_expr(c, file_id, expr)
	c.diags = save_diags
	c.flow_state.eval_depth -= 1
	return res
}

// Resolve the declared type of a dotted-name call target (`ident`, `a.b.c`, `this.a`, `super.a`)
// WITHOUT invoking `check_expr` or triggering CFA circularities. Matches TypeScript's
// `getTypeOfDottedName` for expression-statement `Flow_Call` nodes (assertions / `never` calls):
// arbitrary expressions such as `expect(x).toHaveBeenCalledTimes` or `createStore()(...)` return
// `TYPE_NONE` immediately in O(1) instead of re-entering CFA exponentially.
@(private = "file", require_results)
_eval_flow_dotted_name_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	depth: int = 0,
) -> ct.Type_Id {
	if expr == nil || depth >= 16 {
		return ct.TYPE_NONE
	}
	unwrapped := ast.expr_without_parens(expr)
	if unwrapped == nil {
		return ct.TYPE_NONE
	}
	#partial switch e in unwrapped {
	case ^ast.Ident_Ref:
		if e == nil {
			return ct.TYPE_NONE
		}
		if atom, ok := lookup_pb_atom(c, e.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym_id != binder.SYMBOL_ID_NONE {
				return get_type_of_symbol(c, sym_id)
			}
		}
		return ct.TYPE_NONE
	case ^ast.This_Expr:
		return c.cur_this_type
	case ^ast.Super_Expr:
		if c.cur_class_sym != binder.SYMBOL_ID_NONE {
			cls_t := get_declared_type_of_symbol(c, c.cur_class_sym)
			if obj := ct.store_object(&c.store, cls_t); obj != nil {
				bases := ct.object_base_types(&c.store, obj)
				if len(bases) > 0 {
					return bases[0]
				}
			}
		}
		return ct.TYPE_NONE
	case ^ast.Static_Member_Expr:
		if e == nil || e.optional {
			return ct.TYPE_NONE
		}
		obj_t := _eval_flow_dotted_name_type(c, file_id, e.object, depth + 1)
		if obj_t == ct.TYPE_NONE || obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		if prop, ok := get_property_of_type(c, obj_t, intern_str(c, e.property.name)); ok {
			return prop.type_id
		}
		return ct.TYPE_NONE
	case ^ast.Private_Field_Expr:
		if e == nil || e.optional || e.field == nil {
			return ct.TYPE_NONE
		}
		obj_t := _eval_flow_dotted_name_type(c, file_id, e.object, depth + 1)
		if obj_t == ct.TYPE_NONE || obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		priv_buf: [128]u8 = ---
		priv_name: string
		if len(e.field.name) + 1 <= len(priv_buf) {
			priv_buf[0] = '#'
			copy(priv_buf[1:], e.field.name)
			priv_name = string(priv_buf[:len(e.field.name) + 1])
		} else {
			pb_str, _ := arena.alloc_concat(&c.arena, "#", e.field.name)
			priv_name = pb_str
		}
		if prop, ok := get_property_of_type(c, obj_t, intern_str(c, priv_name)); ok {
			return prop.type_id
		}
		return ct.TYPE_NONE
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_get_call_effects_signature :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call: ^ast.Call_Expr,
	is_flow_call: bool = false,
) -> (sig: ct.Signature, ok: bool) {
	if call == nil {
		return {}, false
	}

	// Memoized lookup & cycle-breaking guard (mirrors tsgo's `signatureLinks.effectsSignature`).
	key := Flow_Call_Key{file_id = file_id, node_id = call.id, is_flow_call = is_flow_call}
	can_memo := call.id != syntax.NODE_ID_NONE && c.flow_state.allocator.procedure != nil
	if can_memo {
		if cached_sid, found := c.flow_state.call_effects_cache[key]; found {
			if cached_sid == ct.SIG_ID_NONE {
				return {}, false
			}
			if sp_cached := ct.store_signature(&c.store, cached_sid); sp_cached != nil {
				return sp_cached^, true
			}
			return {}, false
		}
		if c.flow_state.call_effects_cache.allocator.procedure == nil {
			c.flow_state.call_effects_cache = make(map[Flow_Call_Key]ct.Sig_Id, 32, c.flow_state.allocator)
		}
		// Insert `SIG_ID_NONE` sentinel before evaluating so any re-entrant CFA cycle breaks in O(1).
		c.flow_state.call_effects_cache[key] = ct.SIG_ID_NONE
	}

	callee_t: ct.Type_Id
	if is_flow_call {
		callee_t = _eval_flow_dotted_name_type(c, file_id, call.callee)
	} else {
		callee_t = _eval_flow_expr_type(c, file_id, call.callee)
	}

	// For non-Flow_Call condition predicates (e.g. `if (fn && fn(x))`), only retain a negative
	// memo entry if `callee_t` is concrete/non-nullable so a pre-narrowing check cannot poison
	// a later narrowed call check.
	keep_negative_memo := is_flow_call || (callee_t != ct.TYPE_NONE && callee_t != ct.TYPE_UNKNOWN && (ct.store_flags(&c.store, callee_t) & {.Null, .Undefined}) == {} && ct.store_kind(&c.store, callee_t) != .Union)
	resolved_sid := ct.SIG_ID_NONE
	defer if can_memo {
		if resolved_sid != ct.SIG_ID_NONE {
			c.flow_state.call_effects_cache[key] = resolved_sid
		} else if !keep_negative_memo {
			delete_key(&c.flow_state.call_effects_cache, key)
		}
	}

	if callee_t == ct.TYPE_NONE || callee_t == ct.TYPE_ANY || callee_t == ct.TYPE_ERROR {
		return {}, false
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, callee_t, false, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) == 0 {
		return {}, false
	}

	arg_count := len(call.arguments)
	is_overloaded := len(sigs) > 1
	for sid in sigs {
		sp_ptr := ct.store_signature(&c.store, sid)
		if sp_ptr == nil {
			continue
		}
		sp_val := sp_ptr^
		has_effect := sp_val.predicate.kind != .None || (.Never in ct.store_flags(&c.store, sp_val.return_type))
		if !has_effect {
			// If an earlier non-predicate overload matches an `any` argument (e.g. Lodash's
			// `<T extends { __lodashAnyHack: any }>(value: T): boolean` guard before predicate
			// overloads), TypeScript selects that overload and does NOT apply later predicates!
			if is_overloaded && arg_count == 1 && len(sp_val.params) == 1 && len(sp_val.type_params) > 0 {
				if arg0, ok0 := ast.argument_as_expr(call.arguments[0]); ok0 && arg0 != nil {
					if _eval_flow_expr_type(c, file_id, arg0) == ct.TYPE_ANY {
						return {}, false
					}
				}
			}
			continue
		}
		if arg_count >= int(sp_val.min_arg_count) && (sp_val.has_rest || arg_count <= len(sp_val.params)) {
			// Instantiate generic predicate signature using explicit or inferred type arguments.
			cand_sig := sp_val
			cand_sid := sid
			if len(sp_val.type_params) > 0 {
				tparams_stack: [8]ct.Type_Id = ---
				tparams_copy, tp_heap := _stack_or_heap_copy(sp_val.type_params, tparams_stack[:], c.heap_alloc)
				defer if tp_heap {
					delete(tparams_copy, c.heap_alloc)
				}
				if len(tparams_copy) != len(sp_val.type_params) {
					c.oom = true
					return {}, false
				}
				if call.type_arguments != nil {
					if len(call.type_arguments.params) != len(tparams_copy) {
						if is_overloaded {
							continue
						}
					} else {
						targs_stack: [8]ct.Type_Id = ---
						targs, ta_heap := _stack_or_heap_alloc(ct.Type_Id, targs_stack[:], len(tparams_copy), c.heap_alloc)
						defer if ta_heap {
							delete(targs, c.heap_alloc)
						}
						if len(targs) != len(tparams_copy) {
							c.oom = true
							return {}, false
						}
						for ta, i in call.type_arguments.params {
							targs[i] = get_type_from_type_node(c, file_id, ta)
						}
						mapper, _ := ct.make_array_mapper(&c.store, tparams_copy, targs)
						inst_sid := instantiate_signature(c, sid, mapper, true)
						if inst_sp := ct.store_signature(&c.store, inst_sid); inst_sp != nil {
							cand_sig = inst_sp^
							cand_sid = inst_sid
						}
					}
				} else if c.flow_state.eval_depth < MAX_FLOW_EVAL_DEPTH {
					c.flow_state.eval_depth += 1
					save_diags := c.diags
					c.diags = nil
					this_arg_t := _extract_call_receiver_type(c, file_id, call.callee) if sp_val.this_param != ct.TYPE_NONE else ct.TYPE_NONE
					inferred, inf_ok := infer_call_type_arguments(c, file_id, sid, tparams_copy, &sp_val, call.arguments, ct.TYPE_NONE, false, ct.TYPE_NONE, this_arg_t)
					c.diags = save_diags
					c.flow_state.eval_depth -= 1
					if inf_ok && len(inferred) == len(tparams_copy) {
						mapper, _ := ct.make_array_mapper(&c.store, tparams_copy, inferred)
						delete(inferred, c.heap_alloc)
						inst_sid := instantiate_signature(c, sid, mapper, true)
						if inst_sp := ct.store_signature(&c.store, inst_sid); inst_sp != nil {
							cand_sig = inst_sp^
							cand_sid = inst_sid
						}
					} else {
						if inferred != nil {
							delete(inferred, c.heap_alloc)
						}
						if is_overloaded {
							continue
						}
					}
				} else if is_overloaded {
					continue
				}
			}
			// When the callee is overloaded (e.g. `Array.prototype.every` predicate overload vs
			// boolean overload), verify that all call arguments actually satisfy this candidate's
			// parameter types (rejecting plain boolean callbacks against `x => x is S` params).
			if is_overloaded && !_validate_call_effects_args(c, file_id, cand_sig, call.arguments) {
				continue
			}
			resolved_sid = cand_sid
			return cand_sig, true
		}
	}
	return {}, false
}

@(private = "file", require_results)
_validate_call_effects_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sig: ct.Signature,
	args: []ast.Argument,
) -> bool {
	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return false
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	defer {
		c.diags = save_diags
		c.flow_state.eval_depth -= 1
	}

	for a, i in args {
		if _, is_spread := a.(^ast.Spread_Element); is_spread {
			return true
		}
		arg_expr, ok := ast.argument_as_expr(a)
		if !ok || arg_expr == nil {
			continue
		}
		param_t := ct.TYPE_NONE
		if sig.has_rest && len(sig.params) > 0 && i >= len(sig.params) - 1 {
			rest_t := sig.params[len(sig.params) - 1].type_id
			if elem_t, has_el := get_iterable_element_type(c, rest_t); has_el {
				param_t = elem_t
			} else {
				param_t = ct.TYPE_ANY
			}
		} else if i < len(sig.params) {
			p := sig.params[i]
			param_t = p.type_id
			if p.is_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				param_t, _ = ct.make_union2(&c.store, param_t, ct.TYPE_UNDEFINED)
			}
		}
		if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ANY || param_t == ct.TYPE_UNKNOWN || param_t == ct.TYPE_ERROR {
			continue
		}
		arg_t := check_expr(c, file_id, arg_expr, param_t)
		if arg_t == ct.TYPE_NONE || arg_t == ct.TYPE_ERROR {
			continue
		}
		if !is_type_assignable_to(c, arg_t, param_t) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_nullish_coalesce_lhs :: proc "contextless" (f: ^binder.File_Bind_Result, expr: ast.Expr) -> bool {
	id := ast.expr_id(expr)
	if id == syntax.NODE_ID_NONE || int(id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Logical_Expr:
		return par != nil && par.op == .Coalesce && ast.expr_id(par.left) == id
	case ^ast.Assignment_Expr:
		if par != nil && par.op == .Logical_Nullish {
			if le, ok := _assign_target_to_expr(par.left); ok {
				return ast.expr_id(le) == id
			}
		}
	}
	return false
}

@(private = "file", require_results)
_const_var_initializer :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
) -> (^ast.Variable_Declarator, ast.Expr, bool) {
	atom, in_pb := lookup_pb_atom(c, ref.name)
	if !in_pb {
		return nil, nil, false
	}
	sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return nil, nil, false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || .Const_Variable not_in sym.flags || sym.value_declaration.file != file_id {
		return nil, nil, false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(sym.value_declaration.node) >= len(f.nodes) {
		return nil, nil, false
	}
	if vd, ok := f.nodes[sym.value_declaration.node].(^ast.Variable_Declarator); ok && vd != nil && vd.type_annotation == nil && vd.init != nil {
		return vd, vd.init, true
	}
	return nil, nil, false
}

@(private = "file", require_results)
_enclosing_flow_container :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> syntax.Node_Id {
	cur := node_id
	for _ in 0 ..< 256 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.parents) {
			break
		}
		par := f.parents[cur]
		if par == syntax.NODE_ID_NONE || int(par) >= len(f.nodes) {
			return f.program.id if f.program != nil else syntax.NODE_ID_NONE
		}
		#partial switch _ in f.nodes[par] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block, ^ast.Program:
			return par
		}
		cur = par
	}
	return f.program.id if f.program != nil else syntax.NODE_ID_NONE
}

@(private = "file", require_results)
_unwrap_reference_candidate :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for cur != nil {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Assignment_Expr:
			if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
				if le, ok := _assign_target_to_expr(e.left); ok {
					cur = le
					continue
				}
			}
			return cur
		case ^ast.Sequence_Expr:
			if e != nil && len(e.expressions) > 0 {
				cur = e.expressions[len(e.expressions) - 1]
				continue
			}
			return cur
		case:
			return cur
		}
	}
	return nil
}

@(private = "file", require_results)
_extract_string_literal_text :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.String_Literal:
		if e != nil {
			return string(e.value), true
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			return string(e.quasis[0].cooked), true
		}
	}
	return "", false
}

@(private = "file", require_results)
_is_always_false_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.Boolean_Literal:
		return e != nil && !e.value
	case ^ast.Logical_Expr:
		if e == nil {
			return false
		}
		if e.op == .And {
			return _is_always_false_expr(e.left) || _is_always_false_expr(e.right)
		}
		if e.op == .Or {
			return _is_always_false_expr(e.left) && _is_always_false_expr(e.right)
		}
	}
	return false
}

@(private = "file", require_results)
_assign_target_to_expr :: proc "contextless" (target: ast.Assign_Target) -> (ast.Expr, bool) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t, t != nil
	case ^ast.Static_Member_Expr:
		return t, t != nil
	case ^ast.Computed_Member_Expr:
		return t, t != nil
	case ^ast.Private_Field_Expr:
		return t, t != nil
	case ^ast.Ts_Non_Null_Expr:
		return t, t != nil
	case ^ast.Ts_As_Expr:
		return t, t != nil
	case ^ast.Ts_Satisfies_Expr:
		return t, t != nil
	case ^ast.Ts_Type_Assertion:
		return t, t != nil
	}
	return nil, false
}

@(private = "file", require_results)
_ast_node_to_expr :: proc "contextless" (n: ast.Ast_Node) -> (ast.Expr, bool) {
	#partial switch v in n {
	case ^ast.Boolean_Literal:
		return v, true
	case ^ast.Null_Literal:
		return v, true
	case ^ast.Numeric_Literal:
		return v, true
	case ^ast.BigInt_Literal:
		return v, true
	case ^ast.String_Literal:
		return v, true
	case ^ast.RegExp_Literal:
		return v, true
	case ^ast.Ident_Ref:
		return v, true
	case ^ast.This_Expr:
		return v, true
	case ^ast.Super_Expr:
		return v, true
	case ^ast.Import_Meta:
		return v, true
	case ^ast.New_Target:
		return v, true
	case ^ast.Template_Literal:
		return v, true
	case ^ast.Computed_Member_Expr:
		return v, true
	case ^ast.Static_Member_Expr:
		return v, true
	case ^ast.Private_Field_Expr:
		return v, true
	case ^ast.Call_Expr:
		return v, true
	case ^ast.New_Expr:
		return v, true
	case ^ast.Update_Expr:
		return v, true
	case ^ast.Unary_Expr:
		return v, true
	case ^ast.Binary_Expr:
		return v, true
	case ^ast.Private_In_Expr:
		return v, true
	case ^ast.Logical_Expr:
		return v, true
	case ^ast.Conditional_Expr:
		return v, true
	case ^ast.Assignment_Expr:
		return v, true
	case ^ast.Sequence_Expr:
		return v, true
	case ^ast.Await_Expr:
		return v, true
	case ^ast.Chain_Expr:
		return v, true
	case ^ast.Paren_Expr:
		return v, true
	case ^ast.Ts_As_Expr:
		return v, true
	case ^ast.Ts_Satisfies_Expr:
		return v, true
	case ^ast.Ts_Type_Assertion:
		return v, true
	case ^ast.Ts_Non_Null_Expr:
		return v, true
	}
	return nil, false
}

@(private = "file")
_push_type_unique :: proc(
	stack_buf: ^[dynamic; 16]ct.Type_Id,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	alloc: mem.Allocator,
	t: ct.Type_Id,
) {
	items := heap_buf[:] if use_heap^ else stack_buf[:]
	for existing in items {
		if existing == t {
			return
		}
	}
	if !use_heap^ {
		if len(stack_buf^) < cap(stack_buf^) {
			append(stack_buf, t)
			return
		}
		hb, _ := make([dynamic]ct.Type_Id, len(stack_buf^), 32, alloc)
		copy(hb[:], stack_buf[:])
		heap_buf^ = hb
		use_heap^ = true
	}
	_, _ = append(heap_buf, t)
}

// =============================================================================
// Phase 4B: Per-File Mutated-Symbols Compact Table (Lazy Closure & Alias Soundness)
// =============================================================================

@(private = "file")
_Mutated_Sym_Collector :: struct {
	stack_buf: [32]binder.Symbol_Id,
	len:       int,
	heap:      [dynamic]binder.Symbol_Id,
	is_heap:   bool,
	alloc:     mem.Allocator,
}

@(private = "file")
_mutated_collector_push :: proc(col: ^_Mutated_Sym_Collector, sym_id: binder.Symbol_Id) {
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	if !col.is_heap {
		for existing in col.stack_buf[:col.len] {
			if existing == sym_id {
				return
			}
		}
		if col.len < len(col.stack_buf) {
			col.stack_buf[col.len] = sym_id
			col.len += 1
			return
		}
		hb, err := make([dynamic]binder.Symbol_Id, col.len, 64, col.alloc)
		if err != nil {
			return
		}
		copy(hb[:], col.stack_buf[:col.len])
		col.heap = hb
		col.is_heap = true
	}
	_, _ = append(&col.heap, sym_id)
}

@(private = "package", require_results)
_is_symbol_mutated_in_file :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	// O(1) fast-exit for non-assignable / immutable declarations (avoids scanning file flow nodes).
	if sym := binder.get_symbol(c.pb, canon); sym != nil {
		if (sym.flags & {.Function, .Class, .Regular_Enum, .Const_Enum, .Value_Module, .Namespace_Module, .Alias, .Const_Variable}) != {} {
			return false
		}
	}
	fs := &c.flow_state
	if len(fs.mutated_by_file) == 0 && len(c.pb.files) > 0 {
		arr, err := make([]File_Mutated_Symbols, len(c.pb.files), arena.allocator(&c.arena))
		if err != nil {
			return true
		}
		fs.mutated_by_file = arr
	}
	if int(file_id) >= len(fs.mutated_by_file) {
		return true
	}
	entry := &fs.mutated_by_file[file_id]
	if !entry.computed {
		_compute_file_mutated_symbols(c, file_id, entry)
	}
	syms := entry.syms
	n := len(syms)
	if n == 0 {
		return false
	}
	if n <= 16 {
		for s in syms {
			if s == canon {
				return true
			}
		}
		return false
	}
	// Binary search on sorted unique Symbol_Ids when > 16 mutated symbols in a file.
	lo := 0
	hi := n - 1
	for lo <= hi {
		mid := int(uint(lo + hi) >> 1)
		v := syms[mid]
		if v == canon {
			return true
		}
		if v < canon {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return false
}

@(private = "file")
_compute_file_mutated_symbols :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	out: ^File_Mutated_Symbols,
) {
	out.computed = true
	f := binder.get_file(c.pb, file_id)
	if f == nil || len(c.pb.symbols) == 0 {
		return
	}

	col: _Mutated_Sym_Collector = ---
	col.len = 0
	col.is_heap = false
	col.alloc = c.heap_alloc
	defer if col.is_heap {
		delete(col.heap)
	}

	// Walk compact `.Assignment` Flow_Nodes instead of all AST nodes (~25x fewer nodes scanned).
	for fn in f.flow_nodes {
		if .Assignment not_in fn.flags {
			continue
		}
		nid := fn.node
		if nid == syntax.NODE_ID_NONE || int(nid) >= len(f.nodes) {
			continue
		}
		#partial switch n in f.nodes[nid] {
		case ^ast.Ident_Ref:
			_mark_ident_ref_mutated(c, file_id, n, &col)
		case ^ast.Ts_Non_Null_Expr:
			if n != nil {
				if ir, ok := ast.expr_without_parens(n.expression).(^ast.Ident_Ref); ok {
					_mark_ident_ref_mutated(c, file_id, ir, &col)
				}
			}
		case ^ast.Update_Expr:
			if n != nil {
				_mark_simple_assign_target_mutated(c, file_id, n.argument, &col)
			}
		case ^ast.Variable_Declarator:
			// Only `var` declarations can legally re-declare and mutate an earlier symbol.
			if n != nil && n.init != nil && int(n.id) < len(f.parents) {
				par_id := f.parents[n.id]
				if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
					if vd, is_vd := f.nodes[par_id].(^ast.Variable_Declaration); is_vd && vd != nil && vd.kind == .Var {
						if ds := _node_symbol(c, file_id, n.id); ds != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, ds)
							if sym := binder.get_symbol(c.pb, canon); sym != nil &&
								sym.value_declaration.file == file_id && sym.value_declaration.node != n.id {
								_mutated_collector_push(&col, canon)
							}
						}
					}
				}
			}
		case ^ast.Binding_Ident:
			// Destructured `var` re-declaration (e.g. `var { x } = obj` mutating an earlier `var x`).
			if n != nil {
				if ds := _node_symbol(c, file_id, n.id); ds != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(c.pb, ds)
					if sym := binder.get_symbol(c.pb, canon); sym != nil &&
						sym.value_declaration.file == file_id && sym.value_declaration.node != n.id {
						cur_p := n.id
						for _ in 0 ..< 16 {
							if int(cur_p) >= len(f.parents) {
								break
							}
							par_id := f.parents[cur_p]
							if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
								break
							}
							if vd, is_vd := f.nodes[par_id].(^ast.Variable_Declaration); is_vd {
								if vd != nil && vd.kind == .Var {
									_mutated_collector_push(&col, canon)
								}
								break
							}
							cur_p = par_id
						}
					}
				}
			}
		}
	}

	src := col.heap[:] if col.is_heap else col.stack_buf[:col.len]
	if len(src) == 0 {
		return
	}
	if col.is_heap {
		// Sort and deduplicate in O(m log m) before copying the compact unique slice into checker arena.
		slice.sort(src)
		w := 1
		for i in 1 ..< len(src) {
			if src[i] != src[w - 1] {
				src[w] = src[i]
				w += 1
			}
		}
		src = src[:w]
	} else if len(src) > 16 {
		slice.sort(src)
	}
	stored, err := non_zero_make([]binder.Symbol_Id, len(src), arena.allocator(&c.arena))
	if err != nil {
		return
	}
	copy(stored, src)
	out.syms = stored
}

@(private = "file")
_mark_ident_ref_mutated :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
	col: ^_Mutated_Sym_Collector,
) {
	if ref == nil {
		return
	}
	if atom, ok := lookup_pb_atom(c, ref.name); ok {
		sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id != binder.SYMBOL_ID_NONE {
			_mutated_collector_push(col, binder.get_canonical_symbol(c.pb, sym_id))
		}
	}
}

@(private = "file")
_mark_simple_assign_target_mutated :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Simple_Assign_Target,
	col: ^_Mutated_Sym_Collector,
) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		_mark_ident_ref_mutated(c, file_id, t, col)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	}
}

// =============================================================================
// Phase 4B: Aliased `const` Condition Soundness Verification
// =============================================================================

// Ensure that expanding `const isStr = typeof x === "string";` at the active condition
// is sound: `w.target` must NOT have been reassigned between `vd`'s initializer and `w.cur_flow`.
@(private = "file", require_results)
_is_const_alias_valid_at_flow :: proc(w: ^_Flow_Walk, vd: ^ast.Variable_Declarator) -> bool {
	if vd == nil {
		return false
	}
	if w.target.is_destr_pattern {
		return true
	}
	if _flow_target_is_symbol(w.target) && w.target.prop_len == 0 {
		sym := binder.get_symbol(w.c.pb, w.target.base_sym)
		if sym != nil && .Const_Variable in sym.flags {
			return true
		}
		if !_is_symbol_mutated_in_file(w.c, w.file_id, w.target.base_sym) {
			return true
		}
		// Symbol IS mutated somewhere in the file: walk linear chain from `w.cur_flow` back to `vd`'s flow node
		// to verify no assignment to `w.target` intervened!
		f := w.f
		if w.cur_flow == binder.FLOW_ID_NONE || int(vd.id) >= len(f.node_flow) {
			return false
		}
		vd_flow := f.node_flow[vd.id]
		cur := w.cur_flow
		for _ in 0 ..< 64 {
			if cur == binder.FLOW_ID_NONE || int(cur) >= len(f.flow_nodes) {
				return false
			}
			if cur == vd_flow {
				return true
			}
			fn := f.flow_nodes[cur]
			if .Assignment in fn.flags {
				if fn.node == vd.id {
					return true
				}
				if _flow_assignment_targets_sym(w.c, w.file_id, f, fn.node, w.target.base_sym) {
					return false
				}
				cur = binder.flow_node_antecedent(fn)
				continue
			}
			if .Start in fn.flags || .Unreachable in fn.flags || .Loop_Label in fn.flags || .Branch_Label in fn.flags {
				return false
			}
			cur = binder.flow_node_antecedent(fn)
		}
		return false
	}
	// Match TypeScript's `isConstantReference`: const-alias narrowing for member targets
	// (`obj.prop`, `this.prop`) ONLY applies when the base is a constant reference (`this`,
	// `const`, or non-mutated local/param) AND every traversed property is `readonly`.
	if w.target.prop_len > 0 {
		cur_t := ct.TYPE_NONE
		if _flow_target_is_this(w.target) {
			cur_t = w.c.cur_this_type
		} else if _flow_target_is_symbol(w.target) {
			base_sym := binder.get_symbol(w.c.pb, w.target.base_sym)
			if base_sym == nil {
				return false
			}
			if (.Const_Variable not_in base_sym.flags) && _is_symbol_mutated_in_file(w.c, w.file_id, w.target.base_sym) {
				return false
			}
			cur_t = get_type_of_symbol(w.c, w.target.base_sym)
		} else {
			return false
		}
		if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ANY || cur_t == ct.TYPE_ERROR {
			return false
		}
		for i in 0 ..< int(w.target.prop_len) {
			if w.target.prop_syms[i] != binder.SYMBOL_ID_NONE {
				return false
			}
			nn, _ := ct.get_non_nullable_type(&w.c.store, cur_t)
			prop, found := get_property_of_type(w.c, nn, w.target.prop_chain[i])
			if !found || (.Readonly not_in prop.flags) {
				return false
			}
			cur_t = prop.type_id
		}
		return true
	}
	return true
}

// =============================================================================
// Phase 4B: Destructured Discriminated Unions (`const { kind, val } = action`)
// =============================================================================

@(private = "file")
_Destructured_Binding :: struct {
	pattern_node: syntax.Node_Id,
	prop_atom:    str.Atom,
	source_union: ct.Type_Id,
}

@(private = "file", require_results)
_get_destructured_binding_info :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	sym_id: binder.Symbol_Id,
) -> (_Destructured_Binding, bool) {
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || sym.value_declaration.file != file_id {
		return {}, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.nodes) || int(bi_id) >= len(f.parents) {
		return {}, false
	}
	if _, is_bi := f.nodes[bi_id].(^ast.Binding_Ident); !is_bi {
		return {}, false
	}

	par_id := f.parents[bi_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return {}, false
	}

	pat_node_id := syntax.NODE_ID_NONE
	prop_atom := str.ATOM_NONE

	#partial switch par in f.nodes[par_id] {
	case ^ast.Binding_Property:
		if par == nil || int(par_id) >= len(f.parents) {
			return {}, false
		}
		gp_id := f.parents[par_id]
		if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
			return {}, false
		}
		if _, is_op := f.nodes[gp_id].(^ast.Object_Pattern); !is_op {
			return {}, false
		}
		ka := str.ATOM_NONE
		kok := false
		if par.computed {
			if c.flow_state.eval_depth >= 4 {
				return {}, false
			}
			c.flow_state.eval_depth += 1
			save_diags := c.diags
			c.diags = nil
			ka, kok = _property_key_atom(c, file_id, ast.binding_property_key(par), true)
			c.diags = save_diags
			c.flow_state.eval_depth -= 1
		} else {
			ka, kok = _property_key_atom(c, file_id, ast.binding_property_key(par), false)
		}
		if !kok {
			return {}, false
		}
		pat_node_id = gp_id
		prop_atom = ka

	case ^ast.Array_Pattern:
		if par == nil {
			return {}, false
		}
		elem_idx := -1
		for raw_el, idx in par.elements {
			if el_pat, ok := raw_el.(ast.Binding_Pattern); ok && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
				elem_idx = idx
				break
			}
		}
		if elem_idx < 0 {
			return {}, false
		}
		idx_lit, _ := ct.make_number_literal(&c.store, f64(elem_idx))
		ld := ct.store_literal(&c.store, idx_lit)
		if ld == nil {
			return {}, false
		}
		pat_node_id = par_id
		prop_atom = intern_str(c, ld.raw_text)
	}

	if pat_node_id == syntax.NODE_ID_NONE || int(pat_node_id) >= len(f.parents) {
		return {}, false
	}
	// Only immutable destructured bindings (const or never-reassigned) can participate in union discrimination.
	if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
		return {}, false
	}

	// Find the enclosing Variable_Declarator or Formal_Parameter and get its union source type.
	owner_id := f.parents[pat_node_id]
	if owner_id == syntax.NODE_ID_NONE || int(owner_id) >= len(f.nodes) {
		return {}, false
	}
	src_t := ct.TYPE_NONE
	#partial switch own in f.nodes[owner_id] {
	case ^ast.Variable_Declarator:
		if own != nil {
			src_t = _get_cached_node_type(c, file_id, own.id)
			if src_t == ct.TYPE_NONE {
				if own.type_annotation != nil {
					src_t = get_type_from_type_annotation(c, file_id, own.type_annotation)
				} else if own.init != nil {
					src_t = _eval_flow_expr_type(c, file_id, own.init)
				}
			}
		}
	case ^ast.Formal_Parameter:
		if own != nil {
			src_t = _get_cached_node_type(c, file_id, own.id)
			if src_t == ct.TYPE_NONE && own.type_annotation != nil {
				src_t = get_type_from_type_annotation(c, file_id, own.type_annotation)
			}
		}
	}

	if src_t == ct.TYPE_NONE || src_t == ct.TYPE_ANY || src_t == ct.TYPE_ERROR {
		return {}, false
	}
	nn_src, _ := ct.get_non_nullable_type(&c.store, src_t)
	if ct.store_kind(&c.store, nn_src) != .Union {
		return {}, false
	}
	return _Destructured_Binding{
		pattern_node = pat_node_id,
		prop_atom    = prop_atom,
		source_union = nn_src,
	}, true
}

// Extract a Flow_Target for `expr` within walk `w`.
//   1. When `w.target` is a destructured union pattern (`const { kind, val } = action`), rewrites
//      any immutable sibling binding reference `kind` (or `kind.sub`) into `<pattern>.kind(.sub)`.
//   2. When `w.target` is a base object (`e`), rewrites immutable aliased/destructured property
//      bindings (`const { kind } = e` or `const k = e.kind`) into `e.kind(.sub)` so ALL
//      discriminant narrowers (`===`, `!==`, `typeof`, truthiness, `switch`, `Array.isArray`,
//      type predicates) narrow `e` uniformly!
@(private = "file", require_results)
_extract_flow_target_for_walk :: proc(w: ^_Flow_Walk, expr: ast.Expr) -> Flow_Target {
	et := _extract_flow_target(w.c, w.file_id, expr)
	if !et.valid || et.base_kind != .Symbol {
		return et
	}
	if int(et.prop_len) >= MAX_FLOW_PROP_CHAIN {
		return et
	}
	if w.target.is_destr_pattern {
		if sib_prop, is_sib := _lookup_sibling_destr_prop(w.c, w.file_id, w.f, et.base_sym, w.target.destr_pattern); is_sib {
			mapped := Flow_Target{
				destr_pattern    = w.target.destr_pattern,
				is_destr_pattern = true,
				prop_len         = et.prop_len + 1,
				valid            = true,
			}
			mapped.prop_chain[0] = sib_prop
			for i in 0 ..< int(et.prop_len) {
				mapped.prop_chain[i + 1] = et.prop_chain[i]
				mapped.prop_syms[i + 1] = et.prop_syms[i]
			}
			return mapped
		}
		return et
	}
	if _flow_target_is_this(w.target) || (_flow_target_is_symbol(w.target) && et.base_sym != w.target.base_sym) {
		if prefix, prefix_len, ok := _lookup_aliased_base_prop_chain(w.c, w.file_id, w.f, et.base_sym, w.target); ok {
			if prefix_len + int(et.prop_len) <= MAX_FLOW_PROP_CHAIN {
				mapped := Flow_Target{
					base_sym  = w.target.base_sym,
					base_kind = w.target.base_kind,
					prop_len  = u8(prefix_len) + et.prop_len,
					valid     = true,
				}
				for i in 0 ..< prefix_len {
					mapped.prop_chain[i] = prefix[i]
				}
				for i in 0 ..< int(et.prop_len) {
					mapped.prop_chain[prefix_len + i] = et.prop_chain[i]
					mapped.prop_syms[prefix_len + i] = et.prop_syms[i]
				}
				return mapped
			}
		}
	}
	return et
}

@(private = "file", require_results)
_alias_init_matches_target_prefix :: proc "contextless" (target, init_t: Flow_Target) -> bool {
	if !init_t.valid || init_t.is_destr_pattern {
		return false
	}
	if target.base_kind != init_t.base_kind {
		return false
	}
	if target.base_kind == .Symbol && target.base_sym != init_t.base_sym {
		return false
	}
	if init_t.prop_len <= target.prop_len {
		return false
	}
	for i in 0 ..< int(target.prop_len) {
		if target.prop_chain[i] != init_t.prop_chain[i] || target.prop_syms[i] != init_t.prop_syms[i] {
			return false
		}
	}
	for i in int(target.prop_len) ..< int(init_t.prop_len) {
		if init_t.prop_syms[i] != binder.SYMBOL_ID_NONE {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alias_init_matches_target_eq_or_prefix :: proc "contextless" (target, init_t: Flow_Target) -> bool {
	if !init_t.valid || init_t.is_destr_pattern {
		return false
	}
	if target.base_kind != init_t.base_kind {
		return false
	}
	if target.base_kind == .Symbol && target.base_sym != init_t.base_sym {
		return false
	}
	if init_t.prop_len < target.prop_len {
		return false
	}
	for i in 0 ..< int(target.prop_len) {
		if target.prop_chain[i] != init_t.prop_chain[i] || target.prop_syms[i] != init_t.prop_syms[i] {
			return false
		}
	}
	for i in int(target.prop_len) ..< int(init_t.prop_len) {
		if init_t.prop_syms[i] != binder.SYMBOL_ID_NONE {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_lookup_aliased_base_prop_chain :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	alias_sym: binder.Symbol_Id,
	target: Flow_Target,
) -> (chain: [MAX_FLOW_PROP_CHAIN]str.Atom, chain_len: int, ok: bool) {
	if alias_sym == binder.SYMBOL_ID_NONE || (!_flow_target_is_this(target) && !_flow_target_is_symbol(target)) {
		return {}, 0, false
	}
	sym := binder.get_symbol(c.pb, alias_sym)
	if sym == nil || sym.value_declaration.file != file_id {
		return {}, 0, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.nodes) || int(bi_id) >= len(f.parents) {
		return {}, 0, false
	}
	// Check AST alias shape BEFORE running per-file mutation checks (rejects 99%+ of non-alias refs in O(1)!).
	matched := false
	// Simple `const k = e.kind` (or `const k = (((this).test).type)`): `value_declaration.node` may be
	// the `Variable_Declarator` itself or its `Binding_Ident` child.
	if vd, is_vd := f.nodes[bi_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
		init_t := _extract_flow_target(c, file_id, vd.init)
		if _alias_init_matches_target_prefix(target, init_t) {
			chain = init_t.prop_chain
			chain_len = int(init_t.prop_len)
			matched = true
		}
	}
	if !matched {
		par_id := f.parents[bi_id]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return {}, 0, false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Variable_Declarator:
			// `const k = e.kind` (or `const k = e.meta.kind`)
			if par != nil && par.init != nil {
				init_t := _extract_flow_target(c, file_id, par.init)
				if _alias_init_matches_target_prefix(target, init_t) {
					chain = init_t.prop_chain
					chain_len = int(init_t.prop_len)
					matched = true
				}
			}
		case ^ast.Binding_Property:
			// `const { kind } = e` (or `const { type: _t1 } = (((this).test))`)
			if par != nil && int(par_id) < len(f.parents) {
				gp_id := f.parents[par_id]
				if gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) && int(gp_id) < len(f.parents) {
					if _, is_op := f.nodes[gp_id].(^ast.Object_Pattern); is_op {
						owner_id := f.parents[gp_id]
						if owner_id != syntax.NODE_ID_NONE && int(owner_id) < len(f.nodes) {
							if vd, is_vd := f.nodes[owner_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
								init_t := _extract_flow_target(c, file_id, vd.init)
								if _alias_init_matches_target_eq_or_prefix(target, init_t) && int(init_t.prop_len) < MAX_FLOW_PROP_CHAIN {
									if prop_atom, kok := _property_key_atom(c, file_id, ast.binding_property_key(par), par.computed); kok {
										chain = init_t.prop_chain
										chain[init_t.prop_len] = prop_atom
										chain_len = int(init_t.prop_len) + 1
										matched = true
									}
								}
							}
						}
					}
				}
			}
		case ^ast.Array_Pattern:
			// `const [tag] = e`
			if par != nil && int(par_id) < len(f.parents) {
				owner_id := f.parents[par_id]
				if owner_id != syntax.NODE_ID_NONE && int(owner_id) < len(f.nodes) {
					if vd, is_vd := f.nodes[owner_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
						init_t := _extract_flow_target(c, file_id, vd.init)
						if _alias_init_matches_target_eq_or_prefix(target, init_t) && int(init_t.prop_len) < MAX_FLOW_PROP_CHAIN {
							for raw_el, idx in par.elements {
								if el_pat, is_p := raw_el.(ast.Binding_Pattern); is_p && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
									idx_lit, _ := ct.make_number_literal(&c.store, f64(idx))
									if ld := ct.store_literal(&c.store, idx_lit); ld != nil {
										chain = init_t.prop_chain
										chain[init_t.prop_len] = intern_str(c, ld.raw_text)
										chain_len = int(init_t.prop_len) + 1
										matched = true
										break
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if !matched {
		return {}, 0, false
	}
	// TypeScript aliased discriminant narrowing requires a `const` alias binding (never `let`/`var`)
	// and an unmutated base object in this file.
	if .Const_Variable not_in sym.flags {
		return {}, 0, false
	}
	if _flow_target_is_symbol(target) && _is_symbol_mutated_in_file(c, file_id, target.base_sym) {
		return {}, 0, false
	}
	return chain, chain_len, true
}

@(private = "file", require_results)
_lookup_sibling_destr_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	sym_id: binder.Symbol_Id,
	pattern_node: syntax.Node_Id,
) -> (str.Atom, bool) {
	if sym_id == binder.SYMBOL_ID_NONE || pattern_node == syntax.NODE_ID_NONE {
		return str.ATOM_NONE, false
	}
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || sym.value_declaration.file != file_id {
		return str.ATOM_NONE, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.parents) {
		return str.ATOM_NONE, false
	}
	par_id := f.parents[bi_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return str.ATOM_NONE, false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Binding_Property:
		if par != nil && int(par_id) < len(f.parents) && f.parents[par_id] == pattern_node {
			if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
				return str.ATOM_NONE, false
			}
			return _property_key_atom(c, file_id, ast.binding_property_key(par), par.computed)
		}
	case ^ast.Array_Pattern:
		if par != nil && par_id == pattern_node {
			if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
				return str.ATOM_NONE, false
			}
			for raw_el, idx in par.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
					idx_lit, _ := ct.make_number_literal(&c.store, f64(idx))
					if ld := ct.store_literal(&c.store, idx_lit); ld != nil {
						return intern_str(c, ld.raw_text), true
					}
				}
			}
		}
	}
	return str.ATOM_NONE, false
}

@(private = "file", require_results)
_project_destructured_prop :: proc(
	c: ^Checker,
	union_t: ct.Type_Id,
	prop_atom: str.Atom,
) -> (ct.Type_Id, bool) {
	if prop, ok := get_property_of_type(c, union_t, prop_atom); ok {
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt, true
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Phase 4B: Evolving `any[]` Arrays (`const a = []; a.push(1); a.push("x");`)
// =============================================================================

// Return true iff `ident_node_id` is the direct receiver of an evolving array mutation
// (`arr.push(...)`, `arr.unshift(...)`, or `arr[i] = val`), where `arr` must stay `any[]`.
@(private = "file", require_results)
_is_evolving_array_mutation_target :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	ident_node_id: syntax.Node_Id,
) -> bool {
	if f == nil || ident_node_id == syntax.NODE_ID_NONE || int(ident_node_id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[ident_node_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) || int(par_id) >= len(f.parents) {
		return false
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Static_Member_Expr:
		if par != nil && ast.expr_id(par.object) == ident_node_id {
			pname := par.property.name
			if pname == "push" || pname == "unshift" {
				if call, is_call := f.nodes[gp_id].(^ast.Call_Expr); is_call && call != nil {
					return ast.expr_id(call.callee) == par_id
				}
			}
		}
	case ^ast.Computed_Member_Expr:
		if par != nil && ast.expr_id(par.object) == ident_node_id {
			if assign, is_as := f.nodes[gp_id].(^ast.Assignment_Expr); is_as && assign != nil && assign.op == .Assign {
				if le, ok := _assign_target_to_expr(assign.left); ok {
					return ast.expr_id(le) == par_id
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_evolving_array_init_elem_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init: ast.Expr,
) -> ct.Type_Id {
	if init == nil {
		return ct.TYPE_NEVER
	}
	unwrapped := ast.expr_without_parens(init)
	if arr, is_arr := unwrapped.(^ast.Array_Expr); is_arr && arr != nil && len(arr.elements) == 0 {
		return ct.TYPE_NEVER
	}
	t := _eval_flow_expr_type(c, file_id, init)
	if elem, _, ok := get_array_element_type(c, t); ok {
		return elem
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_get_type_at_array_mutation :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.nodes) {
		return {}, false
	}
	#partial switch n in f.nodes[fn.node] {
	case ^ast.Call_Expr:
		if n == nil {
			return {}, false
		}
		sm, is_sm := ast.expr_without_parens(n.callee).(^ast.Static_Member_Expr)
		if !is_sm || sm == nil {
			return {}, false
		}
		obj_target := _extract_flow_target(c, w.file_id, sm.object)
		if !obj_target.valid || !_flow_target_eq(w.target, obj_target) {
			return {}, false
		}
		ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed {
			return Flow_Result{type_id = ct.TYPE_ANY}, true
		}
		accum := ant.type_id
		if accum == ct.TYPE_SILENT_NEVER {
			accum = ct.TYPE_NEVER
		}
		for arg in n.arguments {
			arg_elem := ct.TYPE_NONE
			if a, is_spread := arg.(^ast.Spread_Element); is_spread {
				if a != nil {
					st := _eval_flow_expr_type(c, w.file_id, a.argument)
					if el, _, is_a := get_array_element_type(c, st); is_a {
						arg_elem = el
					} else if el2, is_it := get_iterable_element_type(c, st); is_it {
						arg_elem = el2
					}
				}
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				if a != nil {
					arg_elem = widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, a))
				}
			}
			if arg_elem == ct.TYPE_NONE || arg_elem == ct.TYPE_NEVER || arg_elem == ct.TYPE_SILENT_NEVER {
				continue
			}
			if accum == ct.TYPE_NEVER {
				accum = arg_elem
			} else if accum != arg_elem {
				accum, _ = ct.make_union2(&c.store, accum, arg_elem)
			}
		}
		return Flow_Result{type_id = accum, incomplete = ant.incomplete}, true

	case ^ast.Assignment_Expr:
		if n == nil || n.op != .Assign {
			return {}, false
		}
		cm, is_cm := n.left.(^ast.Computed_Member_Expr)
		if !is_cm || cm == nil {
			return {}, false
		}
		obj_target := _extract_flow_target(c, w.file_id, cm.object)
		if !obj_target.valid || !_flow_target_eq(w.target, obj_target) {
			return {}, false
		}
		ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed {
			return Flow_Result{type_id = ct.TYPE_ANY}, true
		}
		accum := ant.type_id
		if accum == ct.TYPE_SILENT_NEVER {
			accum = ct.TYPE_NEVER
		}
		rhs_t := widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, n.right))
		if rhs_t != ct.TYPE_NONE && rhs_t != ct.TYPE_NEVER && rhs_t != ct.TYPE_SILENT_NEVER {
			if accum == ct.TYPE_NEVER {
				accum = rhs_t
			} else if accum != rhs_t {
				accum, _ = ct.make_union2(&c.store, accum, rhs_t)
			}
		}
		return Flow_Result{type_id = accum, incomplete = ant.incomplete}, true
	}
	return {}, false
}

// =============================================================================
// Phase 4B: TS 5.5 Inferred Type Predicates
// =============================================================================

// Infer a sound TS 5.5 `param is T` type predicate for an unannotated function/arrow returning
// a single boolean narrowing expression (e.g. `x => typeof x === "string"`, `x => x !== null`).
@(private = "package", require_results)
infer_type_predicate_from_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: []ct.Param_Info,
	body_expr: ast.Expr,
	body_block: ^ast.Function_Body,
	actual_ret: ct.Type_Id,
) -> ct.Type_Predicate_Info {
	if c == nil || c.pb == nil || len(params) == 0 {
		return {}
	}
	// Only infer predicates for functions returning a boolean value (not e.g. `x => x`).
	if (ct.store_flags(&c.store, actual_ret) & ct.TYPE_FLAGS_BOOLEAN_LIKE) == {} {
		return {}
	}

	ret_expr: ast.Expr
	if body_expr != nil {
		ret_expr = body_expr
	} else if body_block != nil && len(body_block.statements) == 1 {
		if rs, is_rs := body_block.statements[0].(^ast.Return_Stmt); is_rs && rs != nil && rs.argument != nil {
			ret_expr = rs.argument
		}
	}
	if ret_expr == nil {
		return {}
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return {}
	}

	for p, idx in params {
		if p.is_rest || p.symbol == binder.SYMBOL_ID_NONE || p.name == str.ATOM_NONE {
			continue
		}
		param_t := p.type_id
		if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ERROR || param_t == ct.TYPE_NEVER {
			continue
		}
		canon_sym := binder.get_canonical_symbol(c.pb, p.symbol)

		w := _Flow_Walk{
			c             = c,
			file_id       = file_id,
			f             = f,
			target        = Flow_Target{base_sym = canon_sym, valid = true},
			declared_type = param_t,
			initial_type  = param_t,
		}
		narrowed_true := _narrow_type(&w, param_t, ret_expr, true)
		if narrowed_true == ct.TYPE_NONE || narrowed_true == ct.TYPE_NEVER ||
			narrowed_true == ct.TYPE_SILENT_NEVER || narrowed_true == ct.TYPE_ERROR ||
			narrowed_true == param_t {
			continue
		}
		narrowed_true = ct.get_regular_type(&c.store, narrowed_true)
		if narrowed_true == param_t {
			continue
		}

		// Must be strictly narrower than the parameter's declared type.
		if is_type_assignable_to(c, param_t, narrowed_true) {
			continue
		}

		// Check parameter mutation AFTER narrowing succeeds so plain non-narrowing arrows
		// (e.g. `score => score < 0`) never trigger `_compute_file_mutated_symbols`.
		if _is_symbol_mutated_in_file(c, file_id, canon_sym) {
			continue
		}

		if param_t == ct.TYPE_UNKNOWN || param_t == ct.TYPE_ANY {
			if narrowed_true == ct.TYPE_UNKNOWN || narrowed_true == ct.TYPE_ANY {
				continue
			}
			if !_expr_is_pure_type_guard(ret_expr) {
				continue
			}
		} else {
			if !is_type_assignable_to(c, narrowed_true, param_t) {
				continue
			}
			// TS 5.5 soundness: false branch must not overlap the narrowed true type
			// (rejects e.g. `x => x !== null && x.length > 0` on `string | null` where `""` returns false!).
			narrowed_false := _narrow_type(&w, param_t, ret_expr, false)
			if narrowed_false != ct.TYPE_NEVER && narrowed_false != ct.TYPE_SILENT_NEVER &&
				is_type_assignable_to(c, narrowed_true, narrowed_false) {
				continue
			}
		}

		return ct.Type_Predicate_Info{
			param_index = i32(idx),
			param_name  = p.name,
			type_id     = narrowed_true,
			kind        = .Identifier,
		}
	}
	return {}
}

@(private = "file", require_results)
_expr_is_pure_type_guard :: proc(expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in ast.expr_without_parens(expr) {
	case ^ast.Unary_Expr:
		return e != nil && e.op == .Logical_Not && _expr_is_pure_type_guard(e.argument)
	case ^ast.Logical_Expr:
		return e != nil && (e.op == .And || e.op == .Or) &&
			_expr_is_pure_type_guard(e.left) && _expr_is_pure_type_guard(e.right)
	case ^ast.Binary_Expr:
		if e == nil {
			return false
		}
		#partial switch e.op {
		case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality, .Instanceof, .In:
			return true
		}
	case ^ast.Private_In_Expr:
		return e != nil
	case ^ast.Call_Expr:
		return e != nil
	}
	return false
}

@(private = "file", require_results)
_binding_pattern_id :: proc "contextless" (pat: ast.Binding_Pattern) -> syntax.Node_Id {
	switch p in pat {
	case ^ast.Invalid_Binding:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Binding_Ident:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Object_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Array_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Assignment_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	}
	return syntax.NODE_ID_NONE
}
