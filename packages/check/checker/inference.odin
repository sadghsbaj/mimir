#+vet explicit-allocators
package checker

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Priority-Ranked Inference Lattice & Candidate Structures
// =============================================================================

// Lower priority value wins (matching tsgo/tsc priority ranking).
Inference_Priority :: enum u16 {
	Direct                          = 1,
	Naked_Type_Variable             = 2,
	Speculative_Tuple               = 4,
	Substitute_Source               = 8,
	Homomorphic_Mapped_Type         = 16,
	Partial_Homomorphic_Mapped_Type = 32,
	Mapped_Type_Constraint          = 64,
	Contravariant_Conditional       = 128,
	Return_Type                     = 256,
	Literal_Keyof                   = 512,
	No_Constraints                  = 1024,
	Always_Strict                   = 2048,
	Circular                        = 4096,
}

INFERENCE_PRIORITY_MAX :: u16(0xFFFF)

// Per-type-parameter inference accumulator separating covariant and contravariant candidates.
Inference_Info :: struct {
	type_param:        ct.Type_Id,
	candidates:        [dynamic]ct.Type_Id, // Covariant positions -> common supertype / union
	contra_candidates: [dynamic]ct.Type_Id, // Contravariant positions -> common subtype / intersection
	inferred_type:     ct.Type_Id,
	priority:          u16,
	top_level:         bool,
	is_fixed:          bool,
	is_const_param:    bool,
	prefer_literal:    bool,
	implied_arity:     int,
}

@(private = "file")
INFER_STACK_CAP :: 64

@(private = "package")
INFER_MAX_WALK_STEPS :: 50_000

@(private = "package")
INFER_VISIT_MAX_CAP :: u32(1) << 18

@(private = "file")
INFER_VISIT_INLINE_CAP :: 16
INFER_VISIT_INLINE_MASK :: INFER_VISIT_INLINE_CAP - 1

@(private = "package")
Inference_State :: struct {
	infos:              []Inference_Info,
	priority:           u16,
	inference_priority: u16,
	contravariant:      bool,
	bivariant:          bool,
	top_level:          bool,
	reject_self_ref:    bool,
	hit_circular:       bool,
	hit_depth_limit:    bool,
	expanding_flags:    u8,
	depth:              int,
	walk_steps:         int,
	stack_len:          int,
	candidate_hits:     u32,
	// Open-addressed visited table (packed key -> Inference_Priority), inline for small
	// inferences and spilling to `c.heap_alloc` on growth (0 heap allocs in common case).
	visit_count:        u32,
	visit_mask:         u32,
	visit_keys_heap:    []u64,
	visit_prios_heap:   []u16,
	visit_keys_inline:  [INFER_VISIT_INLINE_CAP]u64,
	visit_prios_inline: [INFER_VISIT_INLINE_CAP]u16,
	// Active recursion stacks for tsgo-exact `invokeOnce` expanding-flags guard.
	source_stack:       [INFER_STACK_CAP]ct.Type_Id,
	target_stack:       [INFER_STACK_CAP]ct.Type_Id,
	source_key_stack:   [INFER_STACK_CAP]u64,
	target_key_stack:   [INFER_STACK_CAP]u64,
}

@(private = "file", require_results)
_pack_infer_visit_key :: #force_inline proc "contextless" (
	source, target: ct.Type_Id,
	contravariant: bool,
) -> u64 {
	return (u64(1 if contravariant else 0) << 63) | (u64(source & 0x7FFF_FFFF) << 32) | u64(target)
}

@(private = "file", require_results)
_infer_visit_get :: proc "contextless" (state: ^Inference_State, key: u64) -> (u16, bool) {
	keys := state.visit_keys_heap if state.visit_keys_heap != nil else state.visit_keys_inline[:]
	prios := state.visit_prios_heap if state.visit_prios_heap != nil else state.visit_prios_inline[:]
	mask := state.visit_mask
	slot := u32((key * INFER_MEMO_FIB_HASH) >> 32) & mask
	for {
		k := keys[slot]
		if k == 0 {
			return 0, false
		}
		if k == key {
			return prios[slot], true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package", require_results)
_infer_visit_grow :: proc(state: ^Inference_State, alloc: mem.Allocator) -> bool {
	old_keys := state.visit_keys_heap if state.visit_keys_heap != nil else state.visit_keys_inline[:]
	old_prios := state.visit_prios_heap if state.visit_prios_heap != nil else state.visit_prios_inline[:]
	if u32(len(old_keys)) >= INFER_VISIT_MAX_CAP {
		return false
	}
	new_cap := min(max(u32(len(old_keys)) * 2, u32(64)), INFER_VISIT_MAX_CAP)
	new_keys, k_err := make([]u64, int(new_cap), alloc)
	if k_err != nil {
		return false
	}
	new_prios, p_err := non_zero_make([]u16, int(new_cap), alloc)
	if p_err != nil {
		delete(new_keys, alloc)
		return false
	}
	new_mask := new_cap - 1
	for k, i in old_keys {
		if k == 0 {
			continue
		}
		slot := u32((k * INFER_MEMO_FIB_HASH) >> 32) & new_mask
		for new_keys[slot] != 0 {
			slot = (slot + 1) & new_mask
		}
		new_keys[slot] = k
		new_prios[slot] = old_prios[i]
	}
	if state.visit_keys_heap != nil {
		delete(state.visit_keys_heap, alloc)
	}
	if state.visit_prios_heap != nil {
		delete(state.visit_prios_heap, alloc)
	}
	state.visit_keys_heap = new_keys
	state.visit_prios_heap = new_prios
	state.visit_mask = new_mask
	return true
}

@(private = "package")
_infer_visit_set :: proc(state: ^Inference_State, key: u64, prio: u16, alloc: mem.Allocator) {
	cap_now := state.visit_mask + 1
	can_insert := true
	if (state.visit_count + 1) * 4 >= cap_now * 3 {
		can_insert = _infer_visit_grow(state, alloc)
	}
	keys := state.visit_keys_heap if state.visit_keys_heap != nil else state.visit_keys_inline[:]
	prios := state.visit_prios_heap if state.visit_prios_heap != nil else state.visit_prios_inline[:]
	mask := state.visit_mask
	slot := u32((key * INFER_MEMO_FIB_HASH) >> 32) & mask
	for {
		k := keys[slot]
		if k == 0 {
			if !can_insert {
				return
			}
			keys[slot] = key
			prios[slot] = prio
			state.visit_count += 1
			return
		}
		if k == key {
			prios[slot] = prio
			return
		}
		slot = (slot + 1) & mask
	}
}

// =============================================================================
// Generic Call Inference Memoization Cache (Flat Open-Addressed, Zero Type_Info)
// =============================================================================

@(private = "file")
INFER_MEMO_INIT_CAP :: u32(64)

@(private = "file")
INFER_MEMO_MAX_CAP :: u32(1) << 18

@(private = "file")
INFER_MEMO_FIB_HASH :: u64(11400714819323198485)

@(private = "file")
INFER_WALK_MIN_STEPS :: u32(16)

@(private = "file")
INFER_WALK_MAX_INFOS :: 8

@(private = "file")
INFER_LONG_TARGETS_INIT_CAP :: u32(64)

@(private = "file")
INFER_LONG_TARGETS_MAX_CAP :: u32(1) << 16

@(private = "file")
INFER_WALK_MEMO_INIT_CAP :: u32(64)

@(private = "file")
INFER_WALK_MEMO_MAX_CAP :: u32(1) << 16

@(private = "file")
INFER_DEADRETURN_INIT_CAP :: u32(64)

@(private = "file")
INFER_DEADRETURN_MAX_CAP :: u32(1) << 16

Infer_Memo_Entry :: struct {
	sig_id:         ct.Sig_Id, // SIG_ID_NONE == empty slot
	contextual_ret: ct.Type_Id,
	arg_hash:       u64,
	arg_types:      []ct.Type_Id, // arena-allocated exact key slice
	result:         []ct.Type_Id, // arena-allocated inferred type args
}

Infer_Walk_Info_Outcome :: struct {
	candidates:        []ct.Type_Id, // arena-allocated
	contra_candidates: []ct.Type_Id, // arena-allocated
	priority:          u16,
	top_level:         bool,
}

Infer_Walk_Entry :: struct {
	key_hash: u64,
	key:      []u32,                     // arena-allocated exact key; nil == empty slot
	outcomes: []Infer_Walk_Info_Outcome, // arena-allocated, len == n_infos
	steps:    u32,
}

Infer_Memo_Cache :: struct {
	// Call-level inference memoization (non-context-sensitive generic calls).
	entries: []Infer_Memo_Entry,
	count:   u32,
	mask:    u32,

	// 2-stage structural inference walk memoization (mirroring tsrs InferMemo):
	// Stage 1: targets whose walk exceeded `INFER_WALK_MIN_STEPS` (lazily allocated).
	long_targets:       []ct.Type_Id, // TYPE_NONE == empty slot
	long_targets_count: u32,
	long_targets_mask:  u32,

	// Stage 2: memoized outcomes for top-level `_infer_types_entry` walks to `long_targets` (lazily allocated).
	walk_entries: []Infer_Walk_Entry,
	walk_count:   u32,
	walk_mask:    u32,

	// Lazily allocated per-signature syntactic `deadreturn` cache.
	// Slot value: 0 = empty, else `(u32(sig_id) << 1) | (1 if dead else 0)`.
	deadreturn_entries: []u32,
	deadreturn_count:   u32,
	deadreturn_mask:    u32,

	// Wrapping `_infer_from_types` step counter + telemetry for tests/diagnostics.
	steps:            u32,
	walk_hits:        u64,
	walk_stores:      u64,
	walk_skipped:     u64,
	deadreturn_skips: u64,

	alloc: mem.Allocator,
}

@(private = "package")
_infer_memo_init :: proc(m: ^Infer_Memo_Cache, allocator: mem.Allocator) {
	m^ = {}
	m.alloc = allocator
}

@(private = "package")
_infer_memo_destroy :: proc(m: ^Infer_Memo_Cache) {
	if m == nil {
		return
	}
	if m.alloc.procedure != nil {
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		if m.long_targets != nil {
			delete(m.long_targets, m.alloc)
		}
		if m.walk_entries != nil {
			delete(m.walk_entries, m.alloc)
		}
		if m.deadreturn_entries != nil {
			delete(m.deadreturn_entries, m.alloc)
		}
	}
	m^ = {}
}

// =============================================================================
// 2-Stage Structural Walk Memo Helpers (`long_targets` + `walk_entries`)
// =============================================================================

@(private = "file", require_results)
_infer_long_targets_slot :: #force_inline proc "contextless" (target: ct.Type_Id, mask: u32) -> u32 {
	h := (u64(target) * INFER_MEMO_FIB_HASH) >> 32
	return u32(h) & mask
}

@(private = "file", require_results)
_infer_long_targets_has :: proc "contextless" (m: ^Infer_Memo_Cache, target: ct.Type_Id) -> bool {
	if m == nil || len(m.long_targets) == 0 || target == ct.TYPE_NONE {
		return false
	}
	mask := m.long_targets_mask
	slot := _infer_long_targets_slot(target, mask)
	for {
		cur := m.long_targets[slot]
		if cur == ct.TYPE_NONE {
			return false
		}
		if cur == target {
			return true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_infer_long_targets_grow :: proc(m: ^Infer_Memo_Cache, new_cap: u32) -> bool {
	new_table, err := make([]ct.Type_Id, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for cur in m.long_targets {
		if cur == ct.TYPE_NONE {
			continue
		}
		slot := _infer_long_targets_slot(cur, new_mask)
		for new_table[slot] != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_table[slot] = cur
	}
	if m.long_targets != nil {
		delete(m.long_targets, m.alloc)
	}
	m.long_targets = new_table
	m.long_targets_mask = new_mask
	return true
}

@(private = "file")
_infer_long_targets_insert :: proc(m: ^Infer_Memo_Cache, target: ct.Type_Id) {
	if m == nil || target == ct.TYPE_NONE || m.alloc.procedure == nil {
		return
	}
	if len(m.long_targets) == 0 {
		if !_infer_long_targets_grow(m, INFER_LONG_TARGETS_INIT_CAP) {
			return
		}
	} else if (u64(m.long_targets_count) + 1) * 10 > u64(len(m.long_targets)) * 7 {
		new_cap := u32(len(m.long_targets)) << 1
		if new_cap == 0 || new_cap > INFER_LONG_TARGETS_MAX_CAP {
			return
		}
		if !_infer_long_targets_grow(m, new_cap) {
			return
		}
	}
	mask := m.long_targets_mask
	slot := _infer_long_targets_slot(target, mask)
	for {
		cur := m.long_targets[slot]
		if cur == ct.TYPE_NONE {
			m.long_targets[slot] = target
			m.long_targets_count += 1
			return
		}
		if cur == target {
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_hash_u32_slice :: proc "contextless" (xs: []u32) -> u64 {
	h := u64(14695981039346656037)
	for x in xs {
		h ~= u64(x)
		h *= 1099511628211
	}
	return h
}

@(private = "file", require_results)
_infer_walk_slot :: #force_inline proc "contextless" (key_hash: u64, mask: u32) -> u32 {
	return u32((key_hash * INFER_MEMO_FIB_HASH) >> 32) & mask
}

@(private = "file", require_results)
_infer_walk_key_len :: proc "contextless" (infos: []Inference_Info) -> int {
	n := 4
	for &info in infos {
		n += 5 + len(info.candidates) + len(info.contra_candidates)
	}
	return n
}

@(private = "file")
_infer_walk_key_fill :: proc "contextless" (
	dst: []u32,
	source, target: ct.Type_Id,
	priority: u16,
	contravariant, bivariant, top_level, reject_self_ref: bool,
	infos: []Inference_Info,
) {
	flags: u32 = 0
	if contravariant {
		flags |= 1
	}
	if bivariant {
		flags |= 2
	}
	if top_level {
		flags |= 4
	}
	if reject_self_ref {
		flags |= 8
	}
	dst[0] = u32(source)
	dst[1] = u32(target)
	dst[2] = u32(priority) | (flags << 16)
	dst[3] = u32(len(infos))
	pos := 4
	for &info in infos {
		iflags: u32 = 0
		if info.top_level {
			iflags |= 1
		}
		if info.is_fixed {
			iflags |= 2
		}
		dst[pos] = u32(info.type_param)
		dst[pos + 1] = u32(info.priority) | (iflags << 16)
		dst[pos + 2] = u32(info.implied_arity)
		dst[pos + 3] = u32(len(info.candidates))
		pos += 4
		for cand in info.candidates {
			dst[pos] = u32(cand)
			pos += 1
		}
		dst[pos] = u32(len(info.contra_candidates))
		pos += 1
		for cc in info.contra_candidates {
			dst[pos] = u32(cc)
			pos += 1
		}
	}
}

@(private = "file", require_results)
_infer_walk_get :: proc "contextless" (
	m: ^Infer_Memo_Cache,
	key_hash: u64,
	key: []u32,
) -> (^Infer_Walk_Entry, bool) {
	if m == nil || len(m.walk_entries) == 0 || len(key) == 0 {
		return nil, false
	}
	mask := m.walk_mask
	slot := _infer_walk_slot(key_hash, mask)
	for {
		e := &m.walk_entries[slot]
		if e.key == nil {
			return nil, false
		}
		if e.key_hash == key_hash && len(e.key) == len(key) {
			eq := true
			for v, i in key {
				if e.key[i] != v {
					eq = false
					break
				}
			}
			if eq {
				return e, true
			}
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_infer_walk_grow :: proc(m: ^Infer_Memo_Cache, new_cap: u32) -> bool {
	new_entries, err := make([]Infer_Walk_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.walk_entries {
		if e.key == nil {
			continue
		}
		slot := _infer_walk_slot(e.key_hash, new_mask)
		for new_entries[slot].key != nil {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.walk_entries != nil {
		delete(m.walk_entries, m.alloc)
	}
	m.walk_entries = new_entries
	m.walk_mask = new_mask
	return true
}

@(private = "file")
_infer_walk_put :: proc(
	c: ^Checker,
	m: ^Infer_Memo_Cache,
	key_hash: u64,
	key: []u32,
	infos: []Inference_Info,
	steps: u32,
) {
	if m == nil || len(key) == 0 || m.alloc.procedure == nil {
		return
	}
	if len(m.walk_entries) == 0 {
		if !_infer_walk_grow(m, INFER_WALK_MEMO_INIT_CAP) {
			return
		}
	} else if (u64(m.walk_count) + 1) * 10 > u64(len(m.walk_entries)) * 7 {
		new_cap := u32(len(m.walk_entries)) << 1
		if new_cap == 0 || new_cap > INFER_WALK_MEMO_MAX_CAP {
			return
		}
		if !_infer_walk_grow(m, new_cap) {
			return
		}
	}

	a_alloc := arena.allocator(&c.arena)
	key_copy, ke := make([]u32, len(key), a_alloc)
	outcomes, oe := make([]Infer_Walk_Info_Outcome, len(infos), a_alloc)
	if ke != nil || oe != nil {
		return
	}
	copy(key_copy, key)
	for &info, i in infos {
		cands: []ct.Type_Id = nil
		if len(info.candidates) > 0 {
			buf, e1 := make([]ct.Type_Id, len(info.candidates), a_alloc)
			if e1 != nil {
				return
			}
			copy(buf, info.candidates[:])
			cands = buf
		}
		contras: []ct.Type_Id = nil
		if len(info.contra_candidates) > 0 {
			buf, e2 := make([]ct.Type_Id, len(info.contra_candidates), a_alloc)
			if e2 != nil {
				return
			}
			copy(buf, info.contra_candidates[:])
			contras = buf
		}
		outcomes[i] = Infer_Walk_Info_Outcome{
			candidates        = cands,
			contra_candidates = contras,
			priority          = info.priority,
			top_level         = info.top_level,
		}
	}

	mask := m.walk_mask
	slot := _infer_walk_slot(key_hash, mask)
	for {
		e := &m.walk_entries[slot]
		if e.key == nil {
			e^ = Infer_Walk_Entry{
				key_hash = key_hash,
				key      = key_copy,
				outcomes = outcomes,
				steps    = steps,
			}
			m.walk_count += 1
			return
		}
		if e.key_hash == key_hash && len(e.key) == len(key) {
			eq := true
			for v, i in key {
				if e.key[i] != v {
					eq = false
					break
				}
			}
			if eq {
				e.outcomes = outcomes
				e.steps = steps
				return
			}
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_infer_walk_apply_outcome :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	outcomes: []Infer_Walk_Info_Outcome,
) {
	if len(infos) != len(outcomes) {
		return
	}
	for &info, i in infos {
		out := outcomes[i]
		if info.candidates.allocator.procedure != nil {
			clear(&info.candidates)
		}
		if len(out.candidates) > 0 {
			if info.candidates.allocator.procedure == nil {
				info.candidates, _ = make([dynamic]ct.Type_Id, 0, len(out.candidates), c.heap_alloc)
			}
			for t in out.candidates {
				_, _ = append(&info.candidates, t)
			}
		}
		if info.contra_candidates.allocator.procedure != nil {
			clear(&info.contra_candidates)
		}
		if len(out.contra_candidates) > 0 {
			if info.contra_candidates.allocator.procedure == nil {
				info.contra_candidates, _ = make([dynamic]ct.Type_Id, 0, len(out.contra_candidates), c.heap_alloc)
			}
			for t in out.contra_candidates {
				_, _ = append(&info.contra_candidates, t)
			}
		}
		info.priority = out.priority
		info.top_level = out.top_level
	}
}

// =============================================================================
// tsrs-Exact Syntactic `deadreturn` Cache & AST Return-Type Walk (Pass 0 Only)
// =============================================================================

@(private = "file", require_results)
_deadreturn_slot :: #force_inline proc "contextless" (sig_id: ct.Sig_Id, mask: u32) -> u32 {
	return u32((u64(sig_id) * INFER_MEMO_FIB_HASH) >> 32) & mask
}

@(private = "file", require_results)
_deadreturn_cache_get :: proc "contextless" (m: ^Infer_Memo_Cache, sig_id: ct.Sig_Id) -> (is_dead: bool, found: bool) {
	if m == nil || len(m.deadreturn_entries) == 0 || sig_id == ct.SIG_ID_NONE {
		return false, false
	}
	mask := m.deadreturn_mask
	slot := _deadreturn_slot(sig_id, mask)
	target_hi := u32(sig_id) << 1
	for {
		v := m.deadreturn_entries[slot]
		if v == 0 {
			return false, false
		}
		if (v & ~u32(1)) == target_hi {
			return (v & 1) != 0, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_deadreturn_cache_grow :: proc(m: ^Infer_Memo_Cache, new_cap: u32) -> bool {
	new_table, err := make([]u32, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for v in m.deadreturn_entries {
		if v == 0 {
			continue
		}
		sid := ct.Sig_Id(v >> 1)
		slot := _deadreturn_slot(sid, new_mask)
		for new_table[slot] != 0 {
			slot = (slot + 1) & new_mask
		}
		new_table[slot] = v
	}
	if m.deadreturn_entries != nil {
		delete(m.deadreturn_entries, m.alloc)
	}
	m.deadreturn_entries = new_table
	m.deadreturn_mask = new_mask
	return true
}

@(private = "file")
_deadreturn_cache_put :: proc(m: ^Infer_Memo_Cache, sig_id: ct.Sig_Id, is_dead: bool) {
	if m == nil || sig_id == ct.SIG_ID_NONE || u32(sig_id) >= (u32(1) << 31) || m.alloc.procedure == nil {
		return
	}
	if len(m.deadreturn_entries) == 0 {
		if !_deadreturn_cache_grow(m, INFER_DEADRETURN_INIT_CAP) {
			return
		}
	} else if (u64(m.deadreturn_count) + 1) * 10 > u64(len(m.deadreturn_entries)) * 7 {
		new_cap := u32(len(m.deadreturn_entries)) << 1
		if new_cap == 0 || new_cap > INFER_DEADRETURN_MAX_CAP {
			return
		}
		if !_deadreturn_cache_grow(m, new_cap) {
			return
		}
	}
	mask := m.deadreturn_mask
	slot := _deadreturn_slot(sig_id, mask)
	target_hi := u32(sig_id) << 1
	packed := target_hi | (u32(1) if is_dead else u32(0))
	for {
		v := m.deadreturn_entries[slot]
		if v == 0 {
			m.deadreturn_entries[slot] = packed
			m.deadreturn_count += 1
			return
		}
		if (v & ~u32(1)) == target_hi {
			m.deadreturn_entries[slot] = packed
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_name_matches_decl_tparams :: proc "contextless" (name: string, tparams: []ast.Ts_Type_Parameter) -> bool {
	for &tp in tparams {
		if tp.name != nil && tp.name.name == name {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ts_type_name_mentions_param :: proc "contextless" (
	tn: ast.Ts_Type_Name,
	tparams: []ast.Ts_Type_Parameter,
	depth: int,
) -> bool {
	if depth >= 64 {
		return true
	}
	switch n in tn {
	case ^ast.Ident_Ref:
		return n != nil && _name_matches_decl_tparams(n.name, tparams)
	case ^ast.Ts_Qualified_Name:
		if n == nil {
			return false
		}
		if _ts_type_name_mentions_param(n.left, tparams, depth + 1) {
			return true
		}
		return n.right != nil && _name_matches_decl_tparams(n.right.name, tparams)
	case ^ast.This_Expr:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_type_param_decl_mentions_param :: proc "contextless" (
	tpd: ^ast.Ts_Type_Parameter_Declaration,
	tparams: []ast.Ts_Type_Parameter,
	depth: int,
) -> bool {
	if tpd == nil {
		return false
	}
	for &p in tpd.params {
		if _ts_type_mentions_any_param(p.constraint, tparams, depth + 1) ||
			_ts_type_mentions_any_param(p.default_type, tparams, depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_formal_params_mention_param :: proc "contextless" (
	fp: ^ast.Formal_Parameters,
	tparams: []ast.Ts_Type_Parameter,
	depth: int,
) -> bool {
	if fp == nil {
		return false
	}
	for &p in fp.items {
		if _ts_type_mentions_any_param(p.type_annotation, tparams, depth + 1) {
			return true
		}
	}
	if fp.rest != nil && _ts_type_mentions_any_param(fp.rest.type_annotation, tparams, depth + 1) {
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_tuple_elem_mentions_param :: proc "contextless" (
	el: ast.Ts_Tuple_Elem,
	tparams: []ast.Ts_Type_Parameter,
	depth: int,
) -> bool {
	if depth >= 64 {
		return true
	}
	if opt, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return opt != nil && _ts_type_mentions_any_param(opt.type_annotation, tparams, depth + 1)
	}
	if rest, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return rest != nil && _ts_type_mentions_any_param(rest.type_annotation, tparams, depth + 1)
	}
	if t, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _ts_type_mentions_any_param(t, tparams, depth + 1)
	}
	return false
}

// Syntactically checks whether a return-type AST node may reference any of `tparams`
// (or contains `typeof`, `this`, JSDoc type annotations, computed keys, or invalid nodes).
// Zero allocations; exhaustive switch over all 38 `ast.Ts_Type` variants.
@(private = "file", require_results)
_ts_type_mentions_any_param :: proc "contextless" (
	node: ast.Ts_Type,
	tparams: []ast.Ts_Type_Parameter,
	depth: int,
) -> bool {
	if node == nil {
		return false
	}
	if depth >= 64 {
		return true
	}
	switch n in node {
	case ^ast.Invalid_Ts_Type,
		^ast.Ts_Type_Query,
		^ast.Ts_This_Type,
		^ast.Jsdoc_Nullable_Type,
		^ast.Jsdoc_Non_Nullable_Type,
		^ast.Jsdoc_Unknown_Type:
		return true

	case ^ast.Ts_Any_Keyword,
		^ast.Ts_BigInt_Keyword,
		^ast.Ts_Boolean_Keyword,
		^ast.Ts_Intrinsic_Keyword,
		^ast.Ts_Never_Keyword,
		^ast.Ts_Null_Keyword,
		^ast.Ts_Number_Keyword,
		^ast.Ts_Object_Keyword,
		^ast.Ts_String_Keyword,
		^ast.Ts_Symbol_Keyword,
		^ast.Ts_Undefined_Keyword,
		^ast.Ts_Unknown_Keyword,
		^ast.Ts_Void_Keyword,
		^ast.Ts_Literal_Type:
		return false

	case ^ast.Ts_Array_Type:
		return n != nil && _ts_type_mentions_any_param(n.element_type, tparams, depth + 1)

	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _ts_type_mentions_any_param(n.type_annotation, tparams, depth + 1)

	case ^ast.Ts_Type_Operator:
		return n != nil && _ts_type_mentions_any_param(n.type_annotation, tparams, depth + 1)

	case ^ast.Ts_Indexed_Access_Type:
		return n != nil &&
			(_ts_type_mentions_any_param(n.object_type, tparams, depth + 1) ||
				_ts_type_mentions_any_param(n.index_type, tparams, depth + 1))

	case ^ast.Ts_Conditional_Type:
		return n != nil &&
			(_ts_type_mentions_any_param(n.check_type, tparams, depth + 1) ||
				_ts_type_mentions_any_param(n.extends_type, tparams, depth + 1) ||
				_ts_type_mentions_any_param(n.true_type, tparams, depth + 1) ||
				_ts_type_mentions_any_param(n.false_type, tparams, depth + 1))

	case ^ast.Ts_Infer_Type:
		if n == nil || n.type_parameter == nil {
			return false
		}
		return _ts_type_mentions_any_param(n.type_parameter.constraint, tparams, depth + 1) ||
			_ts_type_mentions_any_param(n.type_parameter.default_type, tparams, depth + 1)

	case ^ast.Ts_Mapped_Type:
		if n == nil {
			return false
		}
		if n.type_parameter != nil {
			if _ts_type_mentions_any_param(n.type_parameter.constraint, tparams, depth + 1) ||
				_ts_type_mentions_any_param(n.type_parameter.default_type, tparams, depth + 1) {
				return true
			}
		}
		return _ts_type_mentions_any_param(n.name_type, tparams, depth + 1) ||
			_ts_type_mentions_any_param(n.type_annotation, tparams, depth + 1)

	case ^ast.Ts_Union_Type:
		if n == nil {
			return false
		}
		for m in n.types {
			if _ts_type_mentions_any_param(m, tparams, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Ts_Intersection_Type:
		if n == nil {
			return false
		}
		for m in n.types {
			if _ts_type_mentions_any_param(m, tparams, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Ts_Tuple_Type:
		if n == nil {
			return false
		}
		for el in n.element_types {
			if _ts_tuple_elem_mentions_param(el, tparams, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Ts_Named_Tuple_Member:
		return n != nil && _ts_tuple_elem_mentions_param(n.element_type, tparams, depth + 1)

	case ^ast.Ts_Template_Literal_Type:
		if n == nil {
			return false
		}
		for m in n.types {
			if _ts_type_mentions_any_param(m, tparams, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Ts_Import_Type:
		if n == nil || n.type_arguments == nil {
			return false
		}
		for ta in n.type_arguments.params {
			if _ts_type_mentions_any_param(ta, tparams, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Ts_Type_Predicate:
		if n == nil {
			return false
		}
		if _, is_this := n.parameter_name.(^ast.Ts_This_Type); is_this {
			return true
		}
		return _ts_type_mentions_any_param(n.type_annotation, tparams, depth + 1)

	case ^ast.Ts_Type_Reference:
		if n == nil {
			return false
		}
		if n.qualified != nil {
			if _ts_type_name_mentions_param(n.qualified, tparams, depth + 1) {
				return true
			}
		} else if _name_matches_decl_tparams(n.ident.name, tparams) {
			return true
		}
		if n.type_arguments != nil {
			for ta in n.type_arguments.params {
				if _ts_type_mentions_any_param(ta, tparams, depth + 1) {
					return true
				}
			}
		}
		return false

	case ^ast.Ts_Function_Type:
		if n == nil {
			return false
		}
		if _ts_type_param_decl_mentions_param(n.type_parameters, tparams, depth) {
			return true
		}
		if n.this_param != nil && _ts_type_mentions_any_param(n.this_param.type_annotation, tparams, depth + 1) {
			return true
		}
		if _formal_params_mention_param(n.params, tparams, depth) {
			return true
		}
		return _ts_type_mentions_any_param(n.return_type, tparams, depth + 1)

	case ^ast.Ts_Constructor_Type:
		if n == nil {
			return false
		}
		if _ts_type_param_decl_mentions_param(n.type_parameters, tparams, depth) {
			return true
		}
		if _formal_params_mention_param(n.params, tparams, depth) {
			return true
		}
		return _ts_type_mentions_any_param(n.return_type, tparams, depth + 1)

	case ^ast.Ts_Type_Literal:
		if n == nil {
			return false
		}
		for mem_sig in n.members {
			switch m in mem_sig {
			case ^ast.Ts_Property_Signature:
				if m == nil {
					continue
				}
				if m.computed {
					return true
				}
				if _ts_type_mentions_any_param(m.type_annotation, tparams, depth + 1) {
					return true
				}
			case ^ast.Ts_Index_Signature:
				if m == nil {
					continue
				}
				for p in m.parameters {
					if p != nil && _ts_type_mentions_any_param(p.type_annotation, tparams, depth + 1) {
						return true
					}
				}
				if _ts_type_mentions_any_param(m.type_annotation, tparams, depth + 1) {
					return true
				}
			case ^ast.Ts_Call_Signature_Declaration:
				if m == nil {
					continue
				}
				if _ts_type_param_decl_mentions_param(m.type_parameters, tparams, depth) ||
					(m.this_param != nil && _ts_type_mentions_any_param(m.this_param.type_annotation, tparams, depth + 1)) ||
					_formal_params_mention_param(m.params, tparams, depth) ||
					_ts_type_mentions_any_param(m.return_type, tparams, depth + 1) {
					return true
				}
			case ^ast.Ts_Construct_Signature_Declaration:
				if m == nil {
					continue
				}
				if _ts_type_param_decl_mentions_param(m.type_parameters, tparams, depth) ||
					_formal_params_mention_param(m.params, tparams, depth) ||
					_ts_type_mentions_any_param(m.return_type, tparams, depth + 1) {
					return true
				}
			case ^ast.Ts_Method_Signature:
				if m == nil {
					continue
				}
				if m.computed {
					return true
				}
				if _ts_type_param_decl_mentions_param(m.type_parameters, tparams, depth) ||
					(m.this_param != nil && _ts_type_mentions_any_param(m.this_param.type_annotation, tparams, depth + 1)) ||
					_formal_params_mention_param(m.params, tparams, depth) ||
					_ts_type_mentions_any_param(m.return_type, tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	return true
}

// tsrs-exact syntactic `deadreturn` predicate (for Pass 0 contextual-return inference ONLY).
// Returns `true` iff `sig` is an uninstantiated, bodiless declared signature whose explicit
// return-type annotation syntactically names NONE of `tparams` (and contains no `typeof`,
// `this`, JSDoc type annotation, or invalid/computed constructs).
@(private = "package", require_results)
_return_type_names_no_type_param :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	sig: ^ct.Signature,
	tparams: []ct.Type_Id,
) -> bool {
	if c == nil || sig == nil || len(tparams) == 0 {
		return false
	}
	if sig.target != ct.SIG_ID_NONE || sig.mapper != ct.MAPPER_ID_NONE || sig.decl == binder.NODE_REF_NONE {
		return false
	}
	if sig_id != ct.SIG_ID_NONE {
		if cached, ok := _deadreturn_cache_get(&c.infer_memo, sig_id); ok {
			return cached
		}
	}
	result := _declared_return_type_names_no_type_param(c, sig, tparams)
	if sig_id != ct.SIG_ID_NONE {
		_deadreturn_cache_put(&c.infer_memo, sig_id, result)
	}
	return result
}

@(private = "file", require_results)
_declared_return_type_names_no_type_param :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	tparams: []ct.Type_Id,
) -> bool {
	if _is_js_file_id(c, sig.decl.file) {
		return false
	}
	f := binder.get_file(c.pb, sig.decl.file)
	if f == nil || sig.decl.node == syntax.NODE_ID_NONE || int(sig.decl.node) >= len(f.nodes) {
		return false
	}

	decl_tparams: ^ast.Ts_Type_Parameter_Declaration = nil
	return_type: ast.Ts_Type = nil
	#partial switch d in f.nodes[sig.decl.node] {
	case ^ast.Ts_Function_Type:
		if d == nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Ts_Constructor_Type:
		if d == nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Ts_Call_Signature_Declaration:
		if d == nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Ts_Construct_Signature_Declaration:
		if d == nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Ts_Method_Signature:
		if d == nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Function_Node:
		// Only bodiless declared functions / overload declarations / ambient methods!
		if d == nil || d.body != nil {
			return false
		}
		decl_tparams = d.type_parameters
		return_type = d.return_type
	case ^ast.Method_Definition:
		if d == nil || d.value == nil || d.value.body != nil {
			return false
		}
		decl_tparams = d.value.type_parameters
		return_type = d.value.return_type
	case:
		return false
	}

	if return_type == nil || decl_tparams == nil || len(decl_tparams.params) != len(tparams) {
		return false
	}

	// Verify every signature type parameter is declared directly on THIS signature declaration
	// (rejecting outer class/interface type params copied onto constructors or merged decls).
	for tp in tparams {
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil || tpd.is_this_type || tpd.symbol == binder.SYMBOL_ID_NONE {
			return false
		}
		sym := binder.get_symbol(c.pb, tpd.symbol)
		if sym == nil || binder.symbol_decl_count(c.pb, sym) != 1 {
			return false
		}
		dref := binder.symbol_first_decl(sym)
		if dref.file != sig.decl.file {
			return false
		}
		found_here := false
		for &dp in decl_tparams.params {
			if dp.id == dref.node && dp.name != nil {
				found_here = true
				break
			}
		}
		if !found_here {
			return false
		}
	}

	return !_ts_type_mentions_any_param(return_type, decl_tparams.params, 0)
}

@(private = "file", require_results)
_hash_arg_types :: proc "contextless" (args: []ct.Type_Id) -> u64 {
	h := u64(14695981039346656037)
	for a in args {
		h ~= u64(a)
		h *= 1099511628211
	}
	return h
}

@(private = "file", require_results)
_infer_memo_slot :: #force_inline proc "contextless" (
	sig_id: ct.Sig_Id,
	ctx_ret: ct.Type_Id,
	arg_hash: u64,
	mask: u32,
) -> u32 {
	k := (u64(sig_id) << 32) | u64(ctx_ret)
	h := (k ~ arg_hash) * INFER_MEMO_FIB_HASH
	return u32(h >> 32) & mask
}

@(private = "file", require_results)
_infer_memo_get :: proc "contextless" (
	m: ^Infer_Memo_Cache,
	sig_id: ct.Sig_Id,
	ctx_ret: ct.Type_Id,
	arg_hash: u64,
	arg_types: []ct.Type_Id,
) -> ([]ct.Type_Id, bool) {
	if m == nil || len(m.entries) == 0 || sig_id == ct.SIG_ID_NONE {
		return nil, false
	}
	mask := m.mask
	slot := _infer_memo_slot(sig_id, ctx_ret, arg_hash, mask)
	for {
		e := m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			return nil, false
		}
		if e.sig_id == sig_id && e.contextual_ret == ctx_ret && e.arg_hash == arg_hash && len(e.arg_types) == len(arg_types) {
			eq := true
			for a, i in arg_types {
				if e.arg_types[i] != a {
					eq = false
					break
				}
			}
			if eq {
				return e.result, true
			}
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_infer_memo_put :: proc(
	c: ^Checker,
	m: ^Infer_Memo_Cache,
	sig_id: ct.Sig_Id,
	ctx_ret: ct.Type_Id,
	arg_hash: u64,
	arg_types: []ct.Type_Id,
	result: []ct.Type_Id,
) {
	if m == nil || sig_id == ct.SIG_ID_NONE {
		return
	}
	if len(m.entries) == 0 {
		if !_infer_memo_grow(m, INFER_MEMO_INIT_CAP) {
			return
		}
	} else if (u64(m.count) + 1) * 10 > u64(len(m.entries)) * 7 {
		new_cap := u32(len(m.entries)) << 1
		if new_cap == 0 || new_cap > INFER_MEMO_MAX_CAP {
			return
		}
		if !_infer_memo_grow(m, new_cap) {
			return
		}
	}

	a_alloc := arena.allocator(&c.arena)
	key_copy, e1 := make([]ct.Type_Id, len(arg_types), a_alloc)
	res_copy, e2 := make([]ct.Type_Id, len(result), a_alloc)
	if e1 != nil || e2 != nil {
		return
	}
	copy(key_copy, arg_types)
	copy(res_copy, result)

	mask := m.mask
	slot := _infer_memo_slot(sig_id, ctx_ret, arg_hash, mask)
	for {
		e := &m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			e^ = Infer_Memo_Entry{
				sig_id         = sig_id,
				contextual_ret = ctx_ret,
				arg_hash       = arg_hash,
				arg_types      = key_copy,
				result         = res_copy,
			}
			m.count += 1
			return
		}
		if e.sig_id == sig_id && e.contextual_ret == ctx_ret && e.arg_hash == arg_hash && len(e.arg_types) == len(arg_types) {
			eq := true
			for a, i in arg_types {
				if e.arg_types[i] != a {
					eq = false
					break
				}
			}
			if eq {
				e.result = res_copy
				return
			}
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_infer_memo_grow :: proc(m: ^Infer_Memo_Cache, new_cap: u32) -> bool {
	new_entries, err := make([]Infer_Memo_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.sig_id == ct.SIG_ID_NONE {
			continue
		}
		slot := _infer_memo_slot(e.sig_id, e.contextual_ret, e.arg_hash, new_mask)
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

// =============================================================================
// Public Multi-Pass Bidirectional Call Type Argument Inference
// =============================================================================

// Perform full multi-pass bidirectional generic type argument inference for a call:
//   Pass 0: Return-type contextual inference (`contextual_return_type -> sig.return_type`).
//   Pass 1: Non-context-sensitive arguments & non-sensitive object/array sub-properties.
//   Pass 2: Context-sensitive callbacks & intra-expression properties (left-to-right fixing).
//   Pass 3: Dependent defaults, constraints, and `unknown` fallback + optional strict check.
// Caller owns the returned slice (`delete(inferred, c.heap_alloc)`).
@(require_results)
infer_call_type_arguments :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sig_id: ct.Sig_Id,
	tparams: []ct.Type_Id,
	sig: ^ct.Signature,
	args: []ast.Argument,
	contextual_return_type: ct.Type_Id,
	strict_constraints: bool,
	synth_first_arg_type: ct.Type_Id = ct.TYPE_NONE,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
	call_span: sp.Span = {},
) -> ([]ct.Type_Id, bool) {
	n_tp := len(tparams)
	if n_tp == 0 {
		return nil, true
	}

	has_synth_first := synth_first_arg_type != ct.TYPE_NONE
	arg_offset := 1 if has_synth_first else 0

	// Detect whether this call is eligible for O(1) `infer_memo` fast path:
	// no context-sensitive args, no spread args, no synthetic tagged-template arg, no explicit `this` param
	// (memo key does not include receiver type), and no strict_constraints probe mismatch.
	ctx_alias_entry, has_ctx_alias := _ctx_alias_find(c, file_id, call_span)
	can_memo := sig_id != ct.SIG_ID_NONE && !has_synth_first && sig.this_param == ct.TYPE_NONE && !has_ctx_alias
	has_any_const_param := false
	for tp in tparams {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_const {
			has_any_const_param = true
			break
		}
	}
	has_concrete_return_ctx := contextual_return_type != ct.TYPE_NONE &&
		contextual_return_type != ct.TYPE_ERROR &&
		contextual_return_type != ct.TYPE_ANY &&
		contextual_return_type != ct.TYPE_UNKNOWN
	return_ctx_checked := false
	return_ctx_wants_literals := false
	if can_memo {
		for arg, idx in args {
			if _, is_spread := arg.(^ast.Spread_Element); is_spread {
				can_memo = false
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				if _is_context_sensitive_expr(a) {
					can_memo = false
				} else if has_concrete_return_ctx && _expr_is_fn_like(a) {
					// Bypass memo pre-pass so Pass 0 contextual return type flows into 0-param
					// callbacks like `const f: () => "a" | "b" = identity(() => "a")` without widening!
					can_memo = false
				} else if (has_concrete_return_ctx || _sig_param_ast_is_generic_type_ref(c, sig, idx)) && _expr_is_unparameterized_call_or_new(a) {
					// Bypass memo pre-pass so Pass 0 contextual return type / generic type-alias parameter context
					// flows into nested unparameterized generic calls like `andFilter<Row>(notFilter(fieldFilter("id", "u1")))`
					// or `create<State>()(persist(...))`!
					can_memo = false
				} else if has_concrete_return_ctx && (_expr_is_compound_literal(a) || _expr_is_call_with_contextual_arg(a)) {
					if _expr_is_empty_compound_literal(a) {
						// Always bypass memo for empty `[]` / `{}` under a concrete return context
						// so Pass 0 contextual typing flows into `reduce((acc, x) => ..., [])`!
						can_memo = false
					} else {
						if !return_ctx_checked {
							return_ctx_checked = true
							return_ctx_wants_literals = _return_context_has_literal_or_tuple(c, contextual_return_type, 0)
						}
						if return_ctx_wants_literals {
							// Bypass memo pre-pass only when the contextual return type expects literals/tuples
							// (e.g. `const INVALID: { status: "aborted" } = Object.freeze({ status: "aborted" })`
							// or `await Promise.all(xs.map(async e => [e, await f(e)]))`),
							// preserving O(1) infer_memo hits on normal non-literal object/array generic calls.
							can_memo = false
						}
					}
				}
			}
			if !can_memo {
				break
			}
		}
	}

	// Rewind any speculative diagnostics emitted during inference passes because
	// `overloads.odin` Step 4 ALWAYS performs full final argument checking and reporting!
	diag_checkpoint := len(c.diags.items) if c.diags != nil else 0
	defer {
		if c.diags != nil {
			diag.bag_rewind(c.diags, diag_checkpoint)
		}
	}

	// Pre-evaluate non-context-sensitive arguments for memo lookup if eligible (zero heap alloc for <= 8 args!).
	at_stack: [8]ct.Type_Id
	pre_arg_types: []ct.Type_Id
	pre_arg_heap := false
	defer if pre_arg_heap && pre_arg_types != nil {
		delete(pre_arg_types, c.heap_alloc)
	}
	arg_hash: u64 = 0

	if can_memo && !has_any_const_param {
		if len(args) <= len(at_stack) {
			pre_arg_types = at_stack[:len(args)]
		} else {
			at_buf, at_err := make([]ct.Type_Id, len(args), c.heap_alloc)
			if at_err == nil {
				pre_arg_types = at_buf
				pre_arg_heap = true
			} else {
				can_memo = false
			}
		}
		if can_memo {
			for arg, idx in args {
				expr, is_expr := ast.argument_as_expr(arg)
				if !is_expr || expr == nil {
					pre_arg_types[idx] = ct.TYPE_UNDEFINED
					continue
				}
				pt, has_p := _sig_param_type_at(c, sig, idx)
				pass1_ctx := _pass1_arg_context(c, pt, tparams, expr) if has_p else ct.TYPE_NONE
				pre_arg_types[idx] = check_expr(c, file_id, expr, pass1_ctx)
			}
			arg_hash = _hash_arg_types(pre_arg_types)
			if cached, hit := _infer_memo_get(&c.infer_memo, sig_id, contextual_return_type, arg_hash, pre_arg_types); hit && len(cached) == n_tp {
				out, o_err := make([]ct.Type_Id, n_tp, c.heap_alloc)
				if o_err != nil {
					return nil, false
				}
				copy(out, cached)
				if strict_constraints && !_verify_inferred_constraints(c, tparams, out) {
					delete(out, c.heap_alloc)
					return nil, false
				}
				return out, true
			}
		}
	} else {
		can_memo = false
	}

	// Stack-allocate per-type-parameter Inference_Info records for <= 8 type params (zero heap alloc!).
	infos_stack: [8]Inference_Info
	infos: []Inference_Info
	infos_heap := false
	if n_tp <= len(infos_stack) {
		infos = infos_stack[:n_tp]
	} else {
		inf_buf, i_err := make([]Inference_Info, n_tp, c.heap_alloc)
		if i_err != nil {
			return nil, false
		}
		infos = inf_buf
		infos_heap = true
	}
	defer {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
		if infos_heap {
			delete(infos, c.heap_alloc)
		}
	}

	for tp, i in tparams {
		tpd := ct.store_type_param(&c.store, tp)
		is_const := tpd != nil && tpd.is_const
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const,
			prefer_literal = is_const || _type_param_prefers_literal(c, tp),
			implied_arity  = -1,
		}
	}

	call_limit_hits_before := c.instantiation_limit_hits
	call_complexity_before := c.complexity_limit_emitted
	any_infer_tainted := false

	// =========================================================================
	// Pass 0: Return-Type Contextual Inference (lowest priority: .Return_Type)
	// =========================================================================
	matched_ctx_alias := false
	if has_ctx_alias {
		matched_ctx_alias = _try_infer_pass0_from_ctx_alias(c, infos, sig, &ctx_alias_entry, &any_infer_tainted)
	}
	if !matched_ctx_alias && contextual_return_type != ct.TYPE_NONE &&
		contextual_return_type != ct.TYPE_ERROR &&
		contextual_return_type != ct.TYPE_ANY &&
		contextual_return_type != ct.TYPE_UNKNOWN &&
		sig.return_type != ct.TYPE_NONE {
		if _return_type_names_no_type_param(c, sig_id, sig, tparams) {
			c.infer_memo.deadreturn_skips += 1
		} else {
			p0_src := _unwrap_generic_contextual_return_for_pass0(c, contextual_return_type, sig.return_type)
			_infer_types_entry(c, infos, p0_src, sig.return_type, u16(Inference_Priority.Return_Type), false, false, false, &any_infer_tainted)
			// Preserve literal types in Pass 1 when the contextual return type expects a literal
			// (or union of literals) for this type parameter (e.g. `const parse = (): Result<number, 'nan'> => err('nan')`).
			for &info in infos {
				if !info.prefer_literal && len(info.candidates) > 0 {
					all_lit_ctx := true
					for cand in info.candidates {
						if !_type_prefers_literal_from_return(c, cand) {
							all_lit_ctx = false
							break
						}
					}
					if all_lit_ctx {
						info.prefer_literal = true
					}
				}
			}
		}
	}

	// =========================================================================
	// Pass 1: Non-Context-Sensitive Arguments & Non-Sensitive Object Properties
	// =========================================================================
	fixed_param_count := len(sig.params) - (1 if sig.has_rest else 0)
	has_variadic_rest := sig.has_rest && len(sig.params) > 0 &&
		_is_variadic_rest_param(c, sig.params[len(sig.params) - 1].type_id, tparams)

	// Pre-populate `implied_arity` for a variadic rest type parameter `...head: T`
	// so earlier arguments like `fn: (...args: [...T, ...U]) => R` know where to split `[...T, ...U]`!
	if has_variadic_rest {
		rest_t := sig.params[len(sig.params) - 1].type_id
		if rest_info := _find_inference_info(infos, rest_t); rest_info != nil {
			no_spread := true
			for arg in args {
				if _, is_sp := arg.(^ast.Spread_Element); is_sp {
					no_spread = false
					break
				}
			}
			if no_spread && len(args) + arg_offset >= fixed_param_count {
				rest_info.implied_arity = len(args) + arg_offset - fixed_param_count
			}
		}
	}

	param_idx := 0
	// Infer from explicit `this: T` parameter using the call receiver type (e.g. `Array.prototype.flat<A, D>(this: A, depth?: D)`).
	if sig.this_param != ct.TYPE_NONE && this_arg_type != ct.TYPE_NONE && !_is_no_infer_type(c, sig.this_param) {
		_infer_types_entry(c, infos, this_arg_type, sig.this_param, u16(Inference_Priority.Direct), false)
	}
	if has_synth_first {
		if pt0, has_p0 := _sig_param_type_at(c, sig, 0); has_p0 && !_is_no_infer_type(c, pt0) {
			_infer_types_entry(c, infos, synth_first_arg_type, pt0, u16(Inference_Priority.Direct), false)
		}
		param_idx = 1
	}
	for arg, arg_i in args {
		// If we've reached a variadic/tuple rest parameter, collect remaining args as a tuple!
		if has_variadic_rest && param_idx >= fixed_param_count {
			_infer_variadic_rest_args(c, file_id, infos, sig.params[len(sig.params) - 1].type_id, args[arg_i:], pre_arg_types, arg_i)
			break
		}

		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				st := check_expr(c, file_id, a.argument)
				if ct.store_kind(&c.store, st) == .Tuple {
					if tup := ct.store_tuple(&c.store, st); tup != nil {
						te_stack: [16]ct.Type_Id = ---
						tf_stack: [16]ct.Tuple_Elem_Flags = ---
						te_snap, te_heap := _stack_or_heap_copy(tup.elem_types, te_stack[:], c.heap_alloc)
						tf_snap, tf_heap := _stack_or_heap_copy(tup.elem_flags, tf_stack[:], c.heap_alloc)
						defer {
							if te_heap {
								delete(te_snap, c.heap_alloc)
							}
							if tf_heap {
								delete(tf_snap, c.heap_alloc)
							}
						}
						for te, ti in te_snap {
							tf := tf_snap[ti] if ti < len(tf_snap) else ct.Tuple_Elem_Flags{.Required}
							pt, has_p := _sig_param_type_at(c, sig, param_idx)
							if .Rest in tf {
								if has_p && !_is_no_infer_type(c, pt) {
									_infer_types_entry(c, infos, te, pt, u16(Inference_Priority.Direct), false)
								}
								break
							}
							if .Variadic in tf {
								if arr_el, _, is_arr := get_array_element_type(c, te); is_arr && has_p && !_is_no_infer_type(c, pt) {
									_infer_types_entry(c, infos, arr_el, pt, u16(Inference_Priority.Direct), false)
								}
								break
							}
							if has_p && !_is_no_infer_type(c, pt) {
								eff_te := te
								if (.Optional in tf) && c.opts.strict_null_checks {
									eff_te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
								}
								_infer_types_entry(c, infos, eff_te, pt, u16(Inference_Priority.Direct), false)
							}
							param_idx += 1
						}
					}
				} else {
					pt, has_p := _sig_param_type_at(c, sig, param_idx)
					if has_p && !_is_no_infer_type(c, pt) {
						if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
							_infer_types_entry(c, infos, arr_el, pt, u16(Inference_Priority.Direct), false)
						} else if iter_el, is_iter := get_iterable_element_type(c, st); is_iter {
							_infer_types_entry(c, infos, iter_el, pt, u16(Inference_Priority.Direct), false)
						}
					}
				}
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			pt, has_p := _sig_param_type_at(c, sig, param_idx)
			param_idx += 1
			if a == nil || !has_p || _is_no_infer_type(c, pt) {
				continue
			}

			if !_is_context_sensitive_expr(a) {
				at: ct.Type_Id
				if pre_arg_types != nil && arg_i < len(pre_arg_types) {
					at = pre_arg_types[arg_i]
				} else {
					in_const := _param_references_const_param(c, pt, infos, 0)
					pass1_ctx := _pass1_arg_context(c, pt, tparams, a)
					used_p0_ctx := false
					// Flow Pass 0 contextual return type (e.g. `const f: () => "a" | "b" = identity(() => "a")`,
					// `const INVALID: { status: "aborted" } = Object.freeze({ status: "aborted" })`,
					// `Promise.resolve().then(() => ({ name: "test" }))`,
					// `seen = new Map([[a, [b, merged]]])`,
					// or `const out: Item[] = xs.reduce((acc, x) => ..., [])`)
					// into non-context-sensitive function or literal/empty-container arguments!
					if has_concrete_return_ctx {
						want_p0 := _expr_is_fn_like(a) || _expr_is_empty_compound_literal(a) || _expr_is_unparameterized_call_or_new(a)
						if !want_p0 && (_expr_is_compound_literal(a) || _expr_is_call_with_contextual_arg(a)) {
							if !return_ctx_checked {
								return_ctx_checked = true
								return_ctx_wants_literals = _return_context_has_literal_or_tuple(c, contextual_return_type, 0)
							}
							want_p0 = return_ctx_wants_literals
						}
						if want_p0 {
							p0_mapper := _build_partial_inference_mapper(c, tparams, infos, sig)
							if p0_mapper != ct.MAPPER_ID_NONE {
								// Instantiate `pt` directly first so a Pass-0 inference for a naked type parameter
								// (e.g. `Promise.all<T extends readonly unknown[] | []>(values: T)`) is NOT shadowed
								// by `_pass1_arg_context` replacing `T` with its bare constraint `readonly unknown[] | []`!
								p0_pt := instantiate_type(c, pt, p0_mapper)
								if p0_pt != pt && p0_pt != ct.TYPE_NONE {
									pass1_ctx = p0_pt
									used_p0_ctx = true
								} else if pass1_ctx != ct.TYPE_NONE {
									p0_from_ctx := instantiate_type(c, pass1_ctx, p0_mapper)
									if p0_from_ctx != pass1_ctx && p0_from_ctx != ct.TYPE_NONE {
										pass1_ctx = p0_from_ctx
										used_p0_ctx = true
									}
								}
							}
						}
					}
					pushed_ctx_alias := false
					if _expr_is_unparameterized_call_or_new(a) {
						pushed_ctx_alias = _try_push_ctx_alias_for_param(c, file_id, ast.expr_span(a), sig, param_idx - 1, tparams, infos)
					}
					save_const := c.in_const_context
					if in_const && _is_valid_const_assertion_arg(a) {
						c.in_const_context = true
					}
					at = check_expr(c, file_id, a, pass1_ctx)
					c.in_const_context = save_const
					if pushed_ctx_alias {
						_ctx_alias_pop()
					}
					// An empty object literal `{}` checked under a compatible Pass 0 return context
					// (e.g. `const m: Record<string, number> = xs.reduce((acc, x) => ..., {})`)
					// preserves the contextual type instead of clobbering Pass 0 with `{}`!
					if used_p0_ctx && _expr_is_empty_object_literal(a) && is_type_assignable_to(c, at, pass1_ctx) {
						at = pass1_ctx
					}
				}
				// Instantiate a passed generic function (e.g. `list`, `box`, `zip` in
				// `const f: <A>(x: A) => A[] = wrap(list)` or `compose(list, box)`) against the partial
				// Pass-0/Pass-1 contextual parameter type so chained higher-order generics preserve `<A>`!
				if has_concrete_return_ctx {
					if inst_at, ok := _try_instantiate_generic_fn_arg_with_partial_ctx(c, at, pt, tparams, infos, sig); ok {
						at = inst_at
					}
				}
				if !_try_infer_pass1_arg_from_alias_origin(c, file_id, a, at, sig, param_idx - 1, infos, &any_infer_tainted) {
					_infer_types_entry(c, infos, at, pt, u16(Inference_Priority.Direct), false, false, false, &any_infer_tainted)
				}
			} else {
				// Intra-expression Pass 1: infer from non-context-sensitive properties/elements
				// inside a context-sensitive object or array literal (e.g. `{ state: { count: 0 }, getter: s => s.count }`)!
				_infer_non_sensitive_subexprs(c, file_id, infos, a, pt, 0)
			}
		}
	}

	// =========================================================================
	// Pass 2: Context-Sensitive Arguments (Two-Phase Left-to-Right Fixing!)
	// =========================================================================
	// Collect context-sensitive arguments first so Pass 1 candidates are ONLY fixed
	// when a Pass 2 argument actually references them (matching `tsgo` `mapper.go:315`:
	// `g1(1)` / `f(E.A)` stay unfixed & preserve literals, whereas `g8(1, x => x + 1)`
	// sets `is_fixed = true` BEFORE resolving so `T` widens `1` -> `number`!).
	_Pass2_Arg :: struct {
		expr:      ast.Expr,
		pt:        ct.Type_Id,
		param_idx: int,
		done:      bool,
	}
	p2_stack: [8]_Pass2_Arg
	p2_args, p2_heap := _stack_or_heap_alloc(_Pass2_Arg, p2_stack[:], len(args), c.heap_alloc)
	defer if p2_heap {
		delete(p2_args, c.heap_alloc)
	}
	p2_count := 0
	param_idx = arg_offset
	for arg in args {
		if has_variadic_rest && param_idx >= fixed_param_count {
			break
		}
		if sp_el, is_spread := arg.(^ast.Spread_Element); is_spread {
			if sp_el != nil {
				st := check_expr(c, file_id, sp_el.argument)
				if ct.store_kind(&c.store, st) == .Tuple {
					if tup := ct.store_tuple(&c.store, st); tup != nil {
						for ti in 0 ..< len(tup.elem_types) {
							tf := tup.elem_flags[ti] if ti < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
							if (.Rest in tf) || (.Variadic in tf) {
								break
							}
							param_idx += 1
						}
					}
				}
			}
			continue
		}
		expr, is_expr := ast.argument_as_expr(arg)
		if !is_expr {
			continue
		}
		cur_param_idx := param_idx
		pt, has_p := _sig_param_type_at(c, sig, cur_param_idx)
		param_idx += 1
		if expr == nil || !has_p || !_is_context_sensitive_expr(expr) {
			continue
		}
		if p2_count < len(p2_args) {
			p2_args[p2_count] = _Pass2_Arg{expr = expr, pt = pt, param_idx = cur_param_idx}
			p2_count += 1
		}
	}

	// Fix Pass-0/Pass-1 parameters that are referenced by a Pass-2 argument's contextual parameter type!
	// Set `is_fixed = true` BEFORE `_resolve_inference_info` (matching `tsgo` `mapper.go:320-322`)
	// so fixed top-level literals widen (e.g. `g8(1, x => x + 1)` widens `T` from `1` to `number`)
	// and Pass-0 return-context types used to contextually type callback inputs (e.g. `(set) => ...`)
	// are locked before checking the callback body.
	if p2_count > 0 {
		for &info in infos {
			if _info_has_candidates(&info) {
				is_ret_prio := info.priority >= u16(Inference_Priority.Return_Type)
				used_in_p2 := false
				for j in 0 ..< p2_count {
					if is_ret_prio && !_expr_is_fn_like(p2_args[j].expr) {
						continue
					}
					if _p2_arg_params_mention_tp(c, p2_args[j].expr, p2_args[j].pt, info.type_param) {
						used_in_p2 = true
						break
					}
				}
				if used_in_p2 {
					info.is_fixed = true
					info.inferred_type = _resolve_inference_info(c, &info, sig, infos)
				}
			}
		}
	}

	if p2_count == 1 {
		expr := p2_args[0].expr
		pt := p2_args[0].pt
		partial_mapper := _build_partial_inference_mapper(c, tparams, infos, sig)
		ctx_pt := _instantiate_pass2_contextual_param(c, pt, partial_mapper, tparams)
		ctx_pt = _materialize_contextual_target_for_expr(c, file_id, expr, ctx_pt, 0)
		if could_contain_type_variables(c, ctx_pt) &&
			_fix_unfixed_infos_referenced_by_fn_params(c, expr, ctx_pt, tparams, infos, sig) {
			partial_mapper = _build_partial_inference_mapper(c, tparams, infos, sig)
			ctx_pt = _instantiate_pass2_contextual_param(c, pt, partial_mapper, tparams)
			ctx_pt = _materialize_contextual_target_for_expr(c, file_id, expr, ctx_pt, 0)
		}

		_invalidate_expr_node_cache(c, file_id, expr)

		pushed_ctx_alias := false
		if _expr_is_unparameterized_call_or_new(expr) {
			pushed_ctx_alias = _try_push_ctx_alias_for_param(c, file_id, ast.expr_span(expr), sig, p2_args[0].param_idx, tparams, infos)
		}
		in_const := _param_references_const_param(c, pt, infos, 0) && _is_valid_const_assertion_arg(expr)
		save_const := c.in_const_context
		if in_const {
			c.in_const_context = true
		}
		at := check_expr(c, file_id, expr, ctx_pt)
		c.in_const_context = save_const
		if pushed_ctx_alias {
			_ctx_alias_pop()
		}

		if !_is_no_infer_type(c, pt) {
			if !_try_infer_pass1_arg_from_alias_origin(c, file_id, expr, at, sig, p2_args[0].param_idx, infos, &any_infer_tainted) {
				_infer_types_entry(c, infos, at, pt, u16(Inference_Priority.Direct), false, true)
			}
		}
	} else if p2_count > 1 {
		for phase in 0 ..< 2 {
			any_deferred := false
			for i in 0 ..< p2_count {
				if p2_args[i].done {
					continue
				}
				expr := p2_args[i].expr
				pt := p2_args[i].pt

				// Build up-to-date partial mapper incorporating all Pass 0 / Pass 1 / earlier Pass 2 inferences!
				partial_mapper := _build_partial_inference_mapper(c, tparams, infos, sig)
				ctx_pt := _instantiate_pass2_contextual_param(c, pt, partial_mapper, tparams)
				// Materialize deferred mapped targets for object literals so callbacks inside `{ [K in keyof G]: (s: S) => G[K] }`
				// receive their exact contextual parameter type `S`!
				ctx_pt = _materialize_contextual_target_for_expr(c, file_id, expr, ctx_pt, 0)

				if phase == 0 {
					if _fn_expr_params_reference_unfixed_info(c, expr, ctx_pt, infos) {
						any_deferred = true
						continue
					}
				} else {
					if could_contain_type_variables(c, ctx_pt) &&
						_fix_unfixed_infos_referenced_by_fn_params(c, expr, ctx_pt, tparams, infos, sig) {
						partial_mapper = _build_partial_inference_mapper(c, tparams, infos, sig)
						ctx_pt = _instantiate_pass2_contextual_param(c, pt, partial_mapper, tparams)
						ctx_pt = _materialize_contextual_target_for_expr(c, file_id, expr, ctx_pt, 0)
					}
				}

				p2_args[i].done = true

				// Invalidate stale cached node types inside the context-sensitive argument before checking.
				_invalidate_expr_node_cache(c, file_id, expr)

				pushed_ctx_alias := false
				if _expr_is_unparameterized_call_or_new(expr) {
					pushed_ctx_alias = _try_push_ctx_alias_for_param(c, file_id, ast.expr_span(expr), sig, p2_args[i].param_idx, tparams, infos)
				}
				in_const := _param_references_const_param(c, pt, infos, 0) && _is_valid_const_assertion_arg(expr)
				save_const := c.in_const_context
				if in_const {
					c.in_const_context = true
				}
				at := check_expr(c, file_id, expr, ctx_pt)
				c.in_const_context = save_const
				if pushed_ctx_alias {
					_ctx_alias_pop()
				}

				if !_is_no_infer_type(c, pt) {
					if !_try_infer_pass1_arg_from_alias_origin(c, file_id, expr, at, sig, p2_args[i].param_idx, infos, &any_infer_tainted) {
						_infer_types_entry(c, infos, at, pt, u16(Inference_Priority.Direct), false, true)
					}
				}

				// Only fix newly inferred parameters that are actually referenced in a remaining
				// callback's parameter types (e.g. `pipe(10, x => x + 1, y => y.toString())` fixes `B`,
				// while `destructure(v, x => "string", y => "other one")` keeps `r` unfixed so both
				// callbacks contribute candidates without premature literal locking!).
				for &info in infos {
					if !info.is_fixed && _info_has_candidates(&info) && info.priority < u16(Inference_Priority.Return_Type) {
						needed_by_later_param := false
						for j in 0 ..< p2_count {
							if !p2_args[j].done && _p2_arg_params_mention_tp(c, p2_args[j].expr, p2_args[j].pt, info.type_param) {
								needed_by_later_param = true
								break
							}
						}
						if needed_by_later_param {
							info.is_fixed = true
							info.inferred_type = _resolve_inference_info(c, &info, sig, infos)
						}
					}
				}
			}
			if !any_deferred {
				break
			}
		}
	}

	// =========================================================================
	// Pass 3: Finalize Candidates, Dependent Defaults, Constraints & Fallback
	// =========================================================================
	inferred, out_err := make([]ct.Type_Id, n_tp, c.heap_alloc)
	if out_err != nil {
		return nil, false
	}

	for &info, i in infos {
		resolved := info.inferred_type
		if resolved == ct.TYPE_NONE && _info_has_candidates(&info) {
			resolved = _resolve_inference_info(c, &info, sig, infos)
		}

		if resolved == ct.TYPE_NONE {
			tp := info.type_param
			tpd := ct.store_type_param(&c.store, tp)
			if tpd != nil && tpd.default_type != ct.TYPE_NONE {
				def_t := tpd.default_type
				if i > 0 {
					dm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					def_t = instantiate_type(c, def_t, dm)
				}
				resolved = def_t
			} else if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
				con_inst := con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
				resolved = con_inst
			} else {
				resolved = ct.TYPE_UNKNOWN
			}
		} else {
			// If inferred solely from low-priority Return_Type and fails constraint, fall back to constraint.
			if con := get_type_param_constraint(c, info.type_param); con != ct.TYPE_NONE && info.priority == u16(Inference_Priority.Return_Type) {
				con_inst := con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
				if !is_type_assignable_to(c, ct.get_regular_type(&c.store, resolved), con_inst) {
					resolved = con_inst
				}
			}
		}

		inferred[i] = resolved
		info.inferred_type = resolved
	}

	// Clamp any inferred type parameter (except `any`/`error`/`never`) that fails its
	// instantiated constraint to the instantiated constraint unconditionally (matching `tsgo`
	// `getInferredType` at `inference.go:1375-1399`), BEFORE caching in `infer_memo`.
	// Subsequent argument checking in `_check_signature_call` verifies arguments against
	// the clamped instantiated signature and cleanly rejects incompatible overloads.
	{
		clamp_mapper := ct.MAPPER_ID_NONE
		for tp, i in tparams {
			inf_t := inferred[i]
			if inf_t == ct.TYPE_ANY || inf_t == ct.TYPE_ERROR || inf_t == ct.TYPE_NEVER {
				continue
			}
			con := get_type_param_constraint(c, tp)
			if con == ct.TYPE_NONE || con == ct.TYPE_ANY || con == ct.TYPE_UNKNOWN {
				continue
			}
			inst_con := con
			if could_contain_type_variables(c, con) {
				if clamp_mapper == ct.MAPPER_ID_NONE {
					clamp_mapper, _ = ct.make_array_mapper(&c.store, tparams, inferred)
				}
				inst_con = instantiate_type(c, con, clamp_mapper)
				if inst_con == ct.TYPE_ANY || inst_con == ct.TYPE_ERROR || inst_con == ct.TYPE_UNKNOWN {
					continue
				}
			}
			reg_inf := ct.get_regular_type(&c.store, inf_t)
			if !is_type_assignable_to(c, reg_inf, inst_con) {
				inferred[i] = inst_con
				infos[i].inferred_type = inst_con
				clamp_mapper = ct.MAPPER_ID_NONE
			}
		}
	}

	// Store in O(1) `infer_memo` cache for non-context-sensitive calls, strictly excluding
	// circular, depth-capped, or budget-aborted inference probes.
	if can_memo &&
		pre_arg_types != nil &&
		!any_infer_tainted &&
		c.instantiation_limit_hits == call_limit_hits_before &&
		c.complexity_limit_emitted == call_complexity_before &&
		!c.oom {
		_infer_memo_put(c, &c.infer_memo, sig_id, contextual_return_type, arg_hash, pre_arg_types, inferred)
	}

	return inferred, true
}

@(private = "file", require_results)
_verify_inferred_constraints :: proc(
	c: ^Checker,
	tparams: []ct.Type_Id,
	inferred: []ct.Type_Id,
) -> bool {
	full_mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
	for tp, i in tparams {
		if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
			inst_con := instantiate_type(c, con, full_mapper)
			if !is_type_assignable_to(c, ct.get_regular_type(&c.store, inferred[i]), inst_con) {
				return false
			}
		}
	}
	return true
}

// =============================================================================
// Pass 1 / Pass 2 Helpers: Intra-Expression, Variadic Rest & Mapped Context
// =============================================================================

@(private = "file")
_infer_non_sensitive_subexprs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	infos: []Inference_Info,
	expr: ast.Expr,
	target: ct.Type_Id,
	depth: int,
) {
	if depth >= 6 || expr == nil || target == ct.TYPE_NONE || _is_no_infer_type(c, target) {
		return
	}
	inner := ast.expr_without_parens(expr)
	if inner == nil {
		return
	}

	#partial switch e in inner {
	case ^ast.Object_Expr:
		if e == nil {
			return
		}
		// Intra-expression Pass 1 for homomorphic mapped types `{ [K in keyof T]: Template }`:
		// synthesize a partial object from non-context-sensitive sub-properties (e.g. `{ get: () => 0 }`
		// inside `{ get: () => 0, set: (v) => ... }`) and reverse-infer `T` so Pass 2 contextualizes
		// sibling callbacks like `set(v)` with the inferred property types!
		if ct.store_kind(&c.store, target) == .Mapped {
			if md := ct.store_mapped(&c.store, target); md != nil {
				data := md^
				con := data.constraint_type
				if data.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, con) != .Index {
					con = instantiate_type(c, con, data.mapper)
				}
				if ct.store_kind(&c.store, con) == .Index {
					if idx := ct.store_index_type(&c.store, con); idx != nil {
						t_param := idx.target
						if t_info := _find_inference_info(infos, t_param); t_info != nil && !t_info.is_fixed {
							save_const := c.in_const_context
							tmpl_ctx := ct.TYPE_NONE
							if t_info.is_const_param {
								c.in_const_context = true
								tmpl_ctx = instantiate_type(c, data.template_type, data.mapper)
							}
							partial_obj, p_ok := _build_non_sensitive_object_type(c, file_id, e, 0, tmpl_ctx)
							c.in_const_context = save_const
							if p_ok {
								if rev, rev_ok := _reverse_infer_homomorphic_mapped(c, partial_obj, data, t_param); rev_ok {
									state: Inference_State = ---
									state.infos = infos
									state.priority = u16(Inference_Priority.Homomorphic_Mapped_Type)
									state.inference_priority = INFERENCE_PRIORITY_MAX
									state.contravariant = false
									state.bivariant = false
									state.top_level = false
									state.reject_self_ref = false
									state.hit_circular = false
									state.hit_depth_limit = false
									state.expanding_flags = 0
									state.depth = 0
									state.walk_steps = 0
									state.stack_len = 0
									state.visit_count = 0
									state.visit_mask = INFER_VISIT_INLINE_MASK
									state.visit_keys_heap = nil
									state.visit_prios_heap = nil
									_record_candidate(c, &state, t_info, rev)
									return
								}
							}
						}
					}
				}
			}
		}
		// Pre-scan once in O(P) to avoid O(P^2) sibling scans on large object literals (> 32 props).
		has_any_ctx_prop := false
		for pk2 in e.properties {
			if op2, is_op2 := pk2.(^ast.Object_Property); is_op2 && op2 != nil && op2.value != nil && _is_context_sensitive_expr(op2.value) {
				has_any_ctx_prop = true
				break
			}
		}
		ctx_prop_targets: [32]ct.Type_Id = ---
		ctx_prop_targets_n := 0
		ctx_prop_targets_precomputed := false
		if has_any_ctx_prop && len(e.properties) > 32 {
			ctx_prop_targets_precomputed = true
			for pk2 in e.properties {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				op2, is_op2 := pk2.(^ast.Object_Property)
				if !is_op2 || op2 == nil || op2.value == nil || !_is_context_sensitive_expr(op2.value) {
					continue
				}
				ka2, ok2 := _property_key_atom(c, file_id, ast.object_property_key(op2), .Computed in op2.flags)
				if !ok2 || ka2 == str.ATOM_NONE {
					continue
				}
				if pt2, has_pt2 := _get_inference_target_property(c, target, ka2); has_pt2 && _find_inference_info(infos, pt2) != nil {
					seen := false
					for idx in 0 ..< ctx_prop_targets_n {
						if ctx_prop_targets[idx] == pt2 {
							seen = true
							break
						}
					}
					if !seen && ctx_prop_targets_n < len(ctx_prop_targets) {
						ctx_prop_targets[ctx_prop_targets_n] = pt2
						ctx_prop_targets_n += 1
					}
				}
			}
		}
		for pk in e.properties {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			op, is_op := pk.(^ast.Object_Property)
			if !is_op || op == nil || op.value == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(op), .Computed in op.flags)
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			prop_target, has_pt := _get_inference_target_property(c, target, key_atom)
			if !has_pt || _is_no_infer_type(c, prop_target) {
				continue
			}
			if !_is_context_sensitive_expr(op.value) {
				// Do NOT prematurely infer a naked type parameter `SE` from a non-sensitive property
				// if a context-sensitive sibling property in the same object literal directly targets `SE`
				// (would lock `SE` and lose `SE`'s constraint before Pass 2 contextualizes the sibling!).
				if has_any_ctx_prop && _find_inference_info(infos, prop_target) != nil {
					sibling_targets_same := false
					if ctx_prop_targets_precomputed {
						for idx in 0 ..< ctx_prop_targets_n {
							if ctx_prop_targets[idx] == prop_target {
								sibling_targets_same = true
								break
							}
						}
					} else {
						for pk2 in e.properties {
							op2, is_op2 := pk2.(^ast.Object_Property)
							if !is_op2 || op2 == nil || op2.value == nil || !_is_context_sensitive_expr(op2.value) {
								continue
							}
							ka2, ok2 := _property_key_atom(c, file_id, ast.object_property_key(op2), .Computed in op2.flags)
							if !ok2 || ka2 == str.ATOM_NONE {
								continue
							}
							if pt2, has_pt2 := _get_inference_target_property(c, target, ka2); has_pt2 && pt2 == prop_target {
								sibling_targets_same = true
								break
							}
						}
					}
					if sibling_targets_same {
						continue
					}
				}
				in_const := _param_references_const_param(c, prop_target, infos, 0) && _is_valid_const_assertion_arg(op.value)
				save_const := c.in_const_context
				if in_const {
					c.in_const_context = true
				}
				val_t := check_expr(c, file_id, op.value, prop_target if in_const else ct.TYPE_NONE)
				c.in_const_context = save_const
				_infer_types_entry(c, infos, val_t, prop_target, u16(Inference_Priority.Direct), false)
			} else {
				_infer_non_sensitive_subexprs(c, file_id, infos, op.value, prop_target, depth + 1)
			}
		}

	case ^ast.Array_Expr:
		if e == nil {
			return
		}
		is_tup := ct.store_kind(&c.store, target) == .Tuple
		arr_el, _, is_arr := get_array_element_type(c, target)
		// For a context-sensitive homogeneous array targeting `readonly SE[]` where `SE` is a naked
		// inference parameter (e.g. `select(['tables.name', (eb) => ...])`), do NOT prematurely infer
		// `SE` from non-sensitive string elements before Pass 2 contextualizes the sibling callback
		// with `SE`'s constraint!
		if !is_tup && is_arr && _find_inference_info(infos, arr_el) != nil {
			return
		}
		for raw_el, i in e.elements {
			sub, is_sub := ast.array_elem_as_expr(raw_el)
			if !is_sub || sub == nil {
				continue
			}
			elem_t := ct.TYPE_NONE
			if is_tup {
				if el, _, ok := _tuple_elem_type_at_variadic(c, target, i); ok {
					elem_t = el
				}
			} else if is_arr {
				elem_t = arr_el
			}
			if elem_t == ct.TYPE_NONE || _is_no_infer_type(c, elem_t) {
				continue
			}
			if !_is_context_sensitive_expr(sub) {
				if is_tup && _find_inference_info(infos, elem_t) != nil {
					sibling_targets_same := false
					for raw_el2, j in e.elements {
						sub2, is_sub2 := ast.array_elem_as_expr(raw_el2)
						if !is_sub2 || sub2 == nil || !_is_context_sensitive_expr(sub2) {
							continue
						}
						if el2, _, ok2 := _tuple_elem_type_at_variadic(c, target, j); ok2 && el2 == elem_t {
							sibling_targets_same = true
							break
						}
					}
					if sibling_targets_same {
						continue
					}
				}
				val_t := check_expr(c, file_id, sub)
				_infer_types_entry(c, infos, val_t, elem_t, u16(Inference_Priority.Direct), false)
			} else {
				_infer_non_sensitive_subexprs(c, file_id, infos, sub, elem_t, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_build_non_sensitive_object_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	depth: int,
	ctx_type: ct.Type_Id = ct.TYPE_NONE,
) -> (ct.Type_Id, bool) {
	if e == nil || depth >= 4 {
		return ct.TYPE_NONE, false
	}
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_NONE, false
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	added := 0
	for pk in e.properties {
		switch p in pk {
		case ^ast.Object_Property:
			if p == nil || p.value == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(p), .Computed in p.flags)
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			prop_ctx := ct.TYPE_NONE
			if ctx_type != ct.TYPE_NONE {
				if depth == 0 {
					prop_ctx = ctx_type
				} else if pt, has_pt := _get_inference_target_property(c, ctx_type, key_atom); has_pt {
					prop_ctx = pt
				}
			}
			val_t := ct.TYPE_NONE
			if !_is_context_sensitive_expr(p.value) {
				raw_v := check_expr(c, file_id, p.value, prop_ctx)
				val_t = ct.get_regular_type(&c.store, raw_v) if c.in_const_context else widen_fresh_type(c, raw_v)
			} else if sub_obj, is_sub_obj := ast.expr_without_parens(p.value).(^ast.Object_Expr); is_sub_obj && sub_obj != nil {
				if sub_t, ok := _build_non_sensitive_object_type(c, file_id, sub_obj, depth + 1, prop_ctx); ok {
					val_t = sub_t
				}
			}
			if val_t != ct.TYPE_NONE {
				member_builder_add_prop(c, mb_mark, ct.Prop_Info{
					name    = key_atom,
					type_id = val_t,
				})
				added += 1
			}
		case ^ast.Object_Method_Property:
			if p == nil || p.value == nil || p.kind == .Get || p.kind == .Set || _is_context_sensitive_expr(p.value) {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, p.key, .Computed in p.flags)
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			val_t := check_expr(c, file_id, p.value)
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = val_t,
				flags   = {.Method},
			})
			added += 1
		case ^ast.Spread_Element:
		}
	}
	if added > 0 {
		member_builder_freeze(c, obj_id, mb_mark)
	}
	return obj_id, added > 0
}

@(private = "file", require_results)
_get_inference_target_property :: proc(
	c: ^Checker,
	target: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Type_Id, bool) {
	if target == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return ct.TYPE_NONE, false
	}
	if p, ok := get_property_of_type(c, target, prop_name); ok {
		return p.type_id, true
	}
	if ct.store_kind(&c.store, target) == .Mapped {
		if md := ct.store_mapped(&c.store, target); md != nil && md.name_type == ct.TYPE_NONE {
			return instantiate_type(c, md.template_type, md.mapper), true
		}
	}
	if idx_v, ok := get_index_value_of_type(c, target, ct.TYPE_STRING); ok {
		return idx_v, true
	}
	return ct.TYPE_NONE, false
}

// Materialize deferred mapped types inside a contextual object target so that properties
// of an object literal like `{ double: s => s.count * 2 }` get contextualized by the
// mapped type's instantiated template (e.g. `(s: { count: number }) => G["double"]`).
@(private = "file", require_results)
_materialize_contextual_target_for_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	ctx_pt: ct.Type_Id,
	depth: int,
) -> ct.Type_Id {
	if depth >= 6 || expr == nil || ctx_pt == ct.TYPE_NONE {
		return ctx_pt
	}
	inner := ast.expr_without_parens(expr)
	obj_expr, is_obj := inner.(^ast.Object_Expr)
	if !is_obj || obj_expr == nil {
		return ctx_pt
	}

	// Case 1: ctx_pt is a deferred Mapped type `{ [K in C]: Template }`!
	if ct.store_kind(&c.store, ctx_pt) == .Mapped {
		resolved := resolve_mapped_type(c, ctx_pt)
		if resolved != ctx_pt {
			return _materialize_contextual_target_for_expr(c, file_id, expr, resolved, depth + 1)
		}
		md := ct.store_mapped(&c.store, ctx_pt)
		if md == nil || md.name_type != ct.TYPE_NONE {
			return ctx_pt
		}
		data := md^
		synth_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ctx_pt
		}
		mb_mark := member_builder_push(c)
		defer member_builder_pop(c, mb_mark)
		for pk in obj_expr.properties {
			key_atom := str.ATOM_NONE
			key_ok := false
			sub_val: ast.Expr = nil
			switch p in pk {
			case ^ast.Object_Property:
				if p != nil {
					key_atom, key_ok = _property_key_atom(c, file_id, ast.object_property_key(p), .Computed in p.flags)
					sub_val = p.value
				}
			case ^ast.Object_Method_Property:
				if p != nil {
					key_atom, key_ok = _property_key_atom(c, file_id, p.key, .Computed in p.flags)
				}
			case ^ast.Spread_Element:
			}
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			kstr := atom_str(c, key_atom)
			klit, _ := ct.make_string_literal(&c.store, key_atom, kstr)
			km, _ := ct.make_simple_mapper(&c.store, data.type_param, klit)
			if data.mapper != ct.MAPPER_ID_NONE {
				km, _ = ct.merge_mappers(&c.store, km, data.mapper)
			}
			prop_t := instantiate_type(c, data.template_type, km)
			if sub_val != nil {
				prop_t = _materialize_contextual_target_for_expr(c, file_id, sub_val, prop_t, depth + 1)
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = prop_t,
			})
		}
		member_builder_freeze(c, synth_id, mb_mark)
		return synth_id
	}

	// Case 2: ctx_pt is an Object containing a deferred Mapped property (e.g. `{ state: S; getters: { [K in keyof G]: ... } }`).
	if ct.store_kind(&c.store, ctx_pt) == .Object {
		ensure_object_members_resolved(c, ctx_pt)
		has_nested_mapped := false
		for pk in obj_expr.properties {
			op, is_op := pk.(^ast.Object_Property)
			if !is_op || op == nil || op.value == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(op), .Computed in op.flags)
			if !key_ok {
				continue
			}
			if prop, ok := get_property_of_type(c, ctx_pt, key_atom); ok {
				if ct.store_kind(&c.store, prop.type_id) == .Mapped {
					has_nested_mapped = true
					break
				}
			}
		}
		if !has_nested_mapped {
			return ctx_pt
		}

		ensure_object_members_resolved(c, ctx_pt)
		orig_obj := ct.store_object(&c.store, ctx_pt)
		if orig_obj == nil {
			return ctx_pt
		}
		orig_props := ct.object_props(&c.store, orig_obj)
		props_snap, p_err := make([]ct.Prop_Info, len(orig_props), c.heap_alloc)
		if p_err != nil {
			return ctx_pt
		}
		defer delete(props_snap, c.heap_alloc)
		copy(props_snap, orig_props)

		synth_id, s_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if s_err != nil {
			return ctx_pt
		}
		mb_mark := member_builder_push(c)
		defer member_builder_pop(c, mb_mark)
		for p in props_snap {
			np := p
			for pk in obj_expr.properties {
				op, is_op := pk.(^ast.Object_Property)
				if !is_op || op == nil || op.value == nil {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(op), .Computed in op.flags)
				if key_ok && key_atom == p.name {
					np.type_id = _materialize_contextual_target_for_expr(c, file_id, op.value, p.type_id, depth + 1)
					break
				}
			}
			member_builder_add_prop(c, mb_mark, np)
		}
		member_builder_freeze(c, synth_id, mb_mark)
		return synth_id
	}

	return ctx_pt
}

@(private = "file", require_results)
_is_variadic_rest_param :: proc(c: ^Checker, rest_type: ct.Type_Id, tparams: []ct.Type_Id) -> bool {
	if rest_type == ct.TYPE_NONE {
		return false
	}
	k := ct.store_kind(&c.store, rest_type)
	if k == .Tuple {
		return true
	}
	for tp in tparams {
		if rest_type == tp {
			return true
		}
	}
	// Non-array rest parameters whose type is a union of tuples (e.g. `[] | [Value]`)
	// or a conditional producing tuple/array branches (e.g. `undefined extends Value ? [] | [Value] : [Value]`)
	// must collect call arguments into a tuple and infer against the rest type directly!
	if k == .Union {
		if u := ct.store_union(&c.store, rest_type); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return true
				}
				for tp in tparams {
					if m == tp {
						return true
					}
				}
			}
		}
	} else if k == .Conditional {
		if _, _, is_arr := get_array_element_type(c, rest_type); !is_arr {
			if _type_mentions_any_param(c, rest_type, tparams, 0) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_infer_variadic_rest_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	infos: []Inference_Info,
	rest_target: ct.Type_Id,
	rest_args: []ast.Argument,
	pre_arg_types: []ct.Type_Id,
	base_arg_idx: int,
) {
	if _is_no_infer_type(c, rest_target) {
		return
	}
	in_const := _param_references_const_param(c, rest_target, infos, 0)
	elems, e1 := make([dynamic]ct.Type_Id, 0, len(rest_args), c.heap_alloc)
	flags, e2 := make([dynamic]ct.Tuple_Elem_Flags, 0, len(rest_args), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(elems)
		delete(flags)
		return
	}
	defer {
		delete(elems)
		delete(flags)
	}

	for arg, offset in rest_args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				st := check_expr(c, file_id, a.argument)
				if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
					_, _ = append(&elems, arr_el)
					_, _ = append(&flags, ct.Tuple_Elem_Flags{.Rest})
				} else if ct.store_kind(&c.store, st) == .Tuple {
					if tup := ct.store_tuple(&c.store, st); tup != nil {
						for te, ti in tup.elem_types {
							_, _ = append(&elems, te)
							_, _ = append(&flags, tup.elem_flags[ti])
						}
					}
				} else {
					_, _ = append(&elems, st)
					_, _ = append(&flags, ct.Tuple_Elem_Flags{.Rest})
				}
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			if a == nil {
				continue
			}
			at: ct.Type_Id
			if pre_arg_types != nil && base_arg_idx + offset < len(pre_arg_types) {
				at = pre_arg_types[base_arg_idx + offset]
			} else {
				save_const := c.in_const_context
				if in_const && _is_valid_const_assertion_arg(a) {
					c.in_const_context = true
				}
				at = check_expr(c, file_id, a)
				c.in_const_context = save_const
			}
			if !in_const {
				at = widen_fresh_type(c, at)
			}
			_, _ = append(&elems, at)
			_, _ = append(&flags, ct.Tuple_Elem_Flags{.Required})
		}
	}

	arg_tuple := eval_tuple_type(c, elems[:], flags[:], nil, in_const)
	_infer_types_entry(c, infos, arg_tuple, rest_target, u16(Inference_Priority.Direct), false)
}

@(private = "file", require_results)
_build_partial_inference_mapper :: proc(
	c: ^Checker,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
	sig: ^ct.Signature,
) -> ct.Mapper_Id {
	pa_stack: [8]ct.Type_Id
	partial_args: []ct.Type_Id
	pa_heap := false
	if len(tparams) <= len(pa_stack) {
		partial_args = pa_stack[:len(tparams)]
	} else {
		buf, err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
		if err != nil {
			return ct.MAPPER_ID_NONE
		}
		partial_args = buf
		pa_heap = true
	}
	defer if pa_heap {
		delete(partial_args, c.heap_alloc)
	}

	for tp, i in tparams {
		if infos[i].inferred_type != ct.TYPE_NONE {
			partial_args[i] = infos[i].inferred_type
		} else if _info_has_candidates(&infos[i]) {
			// Includes Pass 0 `.Return_Type` candidates so callbacks like `identity(x => x.length)` get contextualized!
			partial_args[i] = _resolve_inference_info(c, &infos[i], sig, infos)
		} else {
			partial_args[i] = tp
		}
	}
	m, _ := ct.make_array_mapper(&c.store, tparams, partial_args)
	return m
}

// Instantiate a Pass 2 contextual parameter type, unwrapping an un-inferred Type_Parameter's
// dependent constraint (e.g. `FN extends JoinCallbackExpression<DB, TB, TE>` with `TE -> 'a'`)
// so sibling callbacks see instantiated earlier type parameters!
@(private = "file", require_results)
_instantiate_pass2_contextual_param :: proc(
	c: ^Checker,
	pt: ct.Type_Id,
	partial_mapper: ct.Mapper_Id,
	tparams: []ct.Type_Id,
) -> ct.Type_Id {
	ctx_pt := instantiate_type(c, pt, partial_mapper)
	for _ in 0 ..< 3 {
		if ct.store_kind(&c.store, ctx_pt) != .Type_Parameter {
			break
		}
		con := get_type_param_constraint(c, ctx_pt)
		if con == ct.TYPE_NONE || con == ctx_pt {
			break
		}
		inst_con := instantiate_type(c, con, partial_mapper)
		if inst_con == ct.TYPE_NONE || inst_con == ct.TYPE_ERROR || inst_con == ctx_pt {
			break
		}
		ctx_pt = inst_con
	}
	// Also unwrap `readonly SE[]` / `SE[]` when `SE` is an un-inferred call type param with a
	// constraint (e.g. `select<SE extends SelectExpression<DB, TB>>(selections: readonly SE[])`),
	// instantiating the constraint through `partial_mapper` so sibling callbacks inside
	// `['tables.name', (eb) => ...]` receive the union constraint directly for contextual typing!
	if elem, is_ro, is_arr := get_array_element_type(c, ctx_pt); is_arr && ct.store_kind(&c.store, elem) == .Type_Parameter {
		if _id_in_slice(tparams, elem) {
			if con := get_type_param_constraint(c, elem); con != ct.TYPE_NONE && con != elem {
				inst_con := instantiate_type(c, con, partial_mapper)
				if inst_con != ct.TYPE_NONE && inst_con != ct.TYPE_ERROR {
					ctx_pt = make_array_type(c, inst_con, is_ro)
				}
			}
		}
	}
	return ctx_pt
}

@(private = "file", require_results)
_get_contextual_fn_sig_for_pass2 :: proc(c: ^Checker, ctx_pt: ct.Type_Id) -> ^ct.Signature {
	if ctx_pt == ct.TYPE_NONE {
		return nil
	}
	k := ct.store_kind(&c.store, ctx_pt)
	if k == .Object {
		ensure_object_members_resolved(c, ctx_pt)
		if obj := ct.store_object(&c.store, ctx_pt); obj != nil {
			cs := ct.object_call_sigs(&c.store, obj)
			if len(cs) == 1 {
				return ct.store_signature(&c.store, cs[0])
			}
		}
	} else if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx_pt); inter != nil {
			found_sig: ^ct.Signature = nil
			for m in inter.types {
				if ct.store_kind(&c.store, m) != .Object {
					continue
				}
				ensure_object_members_resolved(c, m)
				if obj := ct.store_object(&c.store, m); obj != nil {
					cs := ct.object_call_sigs(&c.store, obj)
					if len(cs) == 1 {
						if found_sig != nil {
							return nil
						}
						found_sig = ct.store_signature(&c.store, cs[0])
					}
				}
			}
			return found_sig
		}
	} else if k == .Union {
		if u := ct.store_union(&c.store, ctx_pt); u != nil {
			found_sig: ^ct.Signature = nil
			for m in u.types {
				if ct.store_kind(&c.store, m) != .Object {
					continue
				}
				ensure_object_members_resolved(c, m)
				if obj := ct.store_object(&c.store, m); obj != nil {
					cs := ct.object_call_sigs(&c.store, obj)
					if len(cs) == 1 {
						if found_sig != nil {
							return nil
						}
						found_sig = ct.store_signature(&c.store, cs[0])
					}
				}
			}
			return found_sig
		}
	}
	return nil
}

@(private = "file", require_results)
_fn_expr_has_annotated_param_for_tp :: proc(
	c: ^Checker,
	params: ^ast.Formal_Parameters,
	ctx_sig: ^ct.Signature,
	tp: ct.Type_Id,
) -> bool {
	if params == nil || ctx_sig == nil {
		return false
	}
	for &p, i in params.items {
		if p.type_annotation == nil {
			continue
		}
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, i); ok && _type_mentions_target_tp(c, cp_t, tp, 0) {
			return true
		}
	}
	if params.rest != nil && params.rest.type_annotation != nil {
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, len(params.items)); ok && _type_mentions_target_tp(c, cp_t, tp, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_fn_expr_params_reference_unfixed_info :: proc(
	c: ^Checker,
	expr: ast.Expr,
	ctx_pt: ct.Type_Id,
	infos: []Inference_Info,
) -> bool {
	if expr == nil || ctx_pt == ct.TYPE_NONE || !could_contain_type_variables(c, ctx_pt) {
		return false
	}
	inner := ast.expr_without_parens(expr)
	params: ^ast.Formal_Parameters = nil
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			params = e.params
		}
	case ^ast.Function_Node:
		if e != nil {
			params = e.params
		}
	}
	if params == nil {
		return false
	}
	ctx_sig := _get_contextual_fn_sig_for_pass2(c, ctx_pt)
	if ctx_sig == nil {
		return false
	}
	for &p, i in params.items {
		if p.type_annotation != nil {
			continue
		}
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, i); ok {
			for &info in infos {
				if !info.is_fixed &&
					_type_mentions_target_tp(c, cp_t, info.type_param, 0) &&
					!_fn_expr_has_annotated_param_for_tp(c, params, ctx_sig, info.type_param) {
					return true
				}
			}
		}
	}
	if params.rest != nil && params.rest.type_annotation == nil {
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, len(params.items)); ok {
			for &info in infos {
				if !info.is_fixed &&
					_type_mentions_target_tp(c, cp_t, info.type_param, 0) &&
					!_fn_expr_has_annotated_param_for_tp(c, params, ctx_sig, info.type_param) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_fix_unfixed_infos_referenced_by_fn_params :: proc(
	c: ^Checker,
	expr: ast.Expr,
	ctx_pt: ct.Type_Id,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
	sig: ^ct.Signature,
) -> bool {
	if expr == nil || ctx_pt == ct.TYPE_NONE || !could_contain_type_variables(c, ctx_pt) {
		return false
	}
	inner := ast.expr_without_parens(expr)
	params: ^ast.Formal_Parameters = nil
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			params = e.params
		}
	case ^ast.Function_Node:
		if e != nil {
			params = e.params
		}
	}
	if params == nil {
		return false
	}
	ctx_sig := _get_contextual_fn_sig_for_pass2(c, ctx_pt)
	if ctx_sig == nil {
		return false
	}
	is_inter_ctx := ct.store_kind(&c.store, ctx_pt) == .Intersection
	fixed_any := false
	for &p, i in params.items {
		if p.type_annotation != nil {
			continue
		}
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, i); ok {
			for &info, idx in infos {
				if !info.is_fixed &&
					_type_mentions_target_tp(c, cp_t, info.type_param, 0) &&
					!_fn_expr_has_annotated_param_for_tp(c, params, ctx_sig, info.type_param) &&
					(!is_inter_ctx || _info_has_candidates(&info) || !_type_mentions_target_tp(c, ctx_sig.return_type, info.type_param, 0)) {
					_fix_single_info_for_pass2(c, &info, idx, tparams, infos, sig)
					fixed_any = true
				}
			}
		}
	}
	if params.rest != nil && params.rest.type_annotation == nil {
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, len(params.items)); ok {
			for &info, idx in infos {
				if !info.is_fixed &&
					_type_mentions_target_tp(c, cp_t, info.type_param, 0) &&
					!_fn_expr_has_annotated_param_for_tp(c, params, ctx_sig, info.type_param) &&
					(!is_inter_ctx || _info_has_candidates(&info) || !_type_mentions_target_tp(c, ctx_sig.return_type, info.type_param, 0)) {
					_fix_single_info_for_pass2(c, &info, idx, tparams, infos, sig)
					fixed_any = true
				}
			}
		}
	}
	return fixed_any
}

@(private = "file", require_results)
_p2_arg_params_mention_tp :: proc(
	c: ^Checker,
	expr: ast.Expr,
	pt: ct.Type_Id,
	tp: ct.Type_Id,
) -> bool {
	if expr == nil || pt == ct.TYPE_NONE || tp == ct.TYPE_NONE || !could_contain_type_variables(c, pt) {
		return false
	}
	inner := ast.expr_without_parens(expr)
	params: ^ast.Formal_Parameters = nil
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			params = e.params
		}
	case ^ast.Function_Node:
		if e != nil {
			params = e.params
		}
	case:
		// Non-function context-sensitive containers (objects/arrays/ternaries) may reference `tp` anywhere.
		return _type_mentions_target_tp(c, pt, tp, 0)
	}
	if params == nil {
		return false
	}
	ctx_sig := _get_contextual_fn_sig_for_pass2(c, pt)
	if ctx_sig == nil {
		return false
	}
	for &p, i in params.items {
		if p.type_annotation != nil {
			continue
		}
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, i); ok && _type_mentions_target_tp(c, cp_t, tp, 0) {
			return true
		}
	}
	if params.rest != nil && params.rest.type_annotation == nil {
		if cp_t, ok := _sig_param_type_at(c, ctx_sig, len(params.items)); ok && _type_mentions_target_tp(c, cp_t, tp, 0) {
			return true
		}
	}
	return false
}

@(private = "file")
_fix_single_info_for_pass2 :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	idx: int,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
	sig: ^ct.Signature,
) {
	// Set `is_fixed = true` BEFORE resolving (matching `tsgo` `mapper.go:320-322`)
	// so fixed top-level literals widen (e.g. `g8(1, x => x + 1)` widens `1` -> `number`).
	info.is_fixed = true
	resolved := ct.TYPE_NONE
	if _info_has_candidates(info) {
		resolved = _resolve_inference_info(c, info, sig, infos)
	}
	if resolved == ct.TYPE_NONE {
		tp := info.type_param
		tpd := ct.store_type_param(&c.store, tp)
		default_unconstrained := ct.TYPE_UNKNOWN
		if tpd != nil && tpd.default_type != ct.TYPE_NONE {
			resolved = tpd.default_type
		} else if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
			resolved = con
		} else {
			resolved = default_unconstrained
		}
		if idx > 0 && resolved != default_unconstrained {
			pm := _build_partial_inference_mapper(c, tparams, infos, sig)
			if pm != ct.MAPPER_ID_NONE {
				resolved = instantiate_type(c, resolved, pm)
			}
		}
	}
	info.inferred_type = resolved
}

@(private = "file")
_invalidate_node_enter :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	nt := (^[]ct.Type_Id)(ctx.user_data)^
	id := ast.node_id(node)
	if id != syntax.NODE_ID_NONE && int(id) < len(nt) {
		nt[id] = ct.TYPE_NONE
	}
	return .Continue
}

// O(subtree) AST-walk cache invalidation (replaces O(file_nodes) linear scans).
@(private = "package")
_invalidate_expr_node_cache :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) {
	if expr == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.node_types) {
		return
	}
	nt := c.node_types[file_id]
	if len(nt) == 0 {
		return
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &nt
	clear(&wctx.inline_ancestors)
	clear(&wctx.overflow_ancestors)
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	v := ast.Visitor{
		enter_node = _invalidate_node_enter,
	}
	ast.walk_expr(expr, &v, wctx)
}

// =============================================================================
// Core Priority-Ranked Bidirectional Structural Inference Engine
// =============================================================================

// Package-internal entry point for single-pair structural inference (used by JSX generic components).
@(private = "package")
infer_types_for_jsx :: proc(
	c: ^Checker,
	tparams: []ct.Type_Id,
	source: ct.Type_Id,
	target: ct.Type_Id,
	sig: ^ct.Signature,
) -> []ct.Type_Id {
	n_tp := len(tparams)
	if n_tp == 0 {
		return nil
	}
	infos, i_err := make([]Inference_Info, n_tp, c.heap_alloc)
	if i_err != nil {
		return nil
	}
	defer {
		for &info in infos {
			delete(info.candidates)
			delete(info.contra_candidates)
		}
		delete(infos, c.heap_alloc)
	}
	for tp, i in tparams {
		is_const := false
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil {
			is_const = tpd.is_const
		}
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			is_const_param = is_const,
			prefer_literal = _type_param_prefers_literal(c, tp),
		}
	}

	_infer_types_entry(c, infos, source, target, u16(Inference_Priority.Direct), false)

	out, o_err := make([]ct.Type_Id, n_tp, c.heap_alloc)
	if o_err != nil {
		return nil
	}
	for &info, i in infos {
		inferred := _resolve_inference_info(c, &info, sig, infos)
		if inferred == ct.TYPE_NONE {
			if tpd := ct.store_type_param(&c.store, info.type_param); tpd != nil {
				if tpd.default_type != ct.TYPE_NONE {
					inferred = tpd.default_type
				} else if tpd.constraint != ct.TYPE_NONE {
					inferred = tpd.constraint
				}
			}
		}
		if inferred == ct.TYPE_NONE {
			inferred = ct.TYPE_UNKNOWN
		}
		out[i] = inferred
	}
	return out
}

@(private = "package")
_infer_types_entry :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	source, target: ct.Type_Id,
	priority: u16,
	contravariant: bool,
	reject_self_ref: bool = false,
	bivariant: bool = false,
	out_tainted: ^bool = nil,
) {
	if source == ct.TYPE_NONE || target == ct.TYPE_NONE ||
		source == ct.TYPE_ERROR || target == ct.TYPE_ERROR ||
		len(infos) == 0 || _is_no_infer_type(c, target) {
		return
	}

	// 2-stage structural inference walk memoization:
	// Stage 1: only track targets whose walk took >= INFER_WALK_MIN_STEPS steps (`long_targets`).
	// Flat projects / short walks pay a single branch and zero allocations!
	target_is_tp := ct.store_kind(&c.store, target) == .Type_Parameter
	is_long := !target_is_tp &&
		len(c.infer_memo.long_targets) > 0 &&
		len(infos) <= INFER_WALK_MAX_INFOS &&
		_infer_long_targets_has(&c.infer_memo, target)

	if !is_long {
		steps_before := c.infer_memo.steps
		state: Inference_State = ---
		state.infos = infos
		state.priority = priority
		state.inference_priority = INFERENCE_PRIORITY_MAX
		state.contravariant = contravariant
		state.bivariant = bivariant
		state.top_level = true
		state.reject_self_ref = reject_self_ref
		state.hit_circular = false
		state.hit_depth_limit = false
		state.expanding_flags = 0
		state.depth = 0
		state.walk_steps = 0
		state.stack_len = 0
		state.visit_count = 0
		state.visit_mask = INFER_VISIT_INLINE_MASK
		state.visit_keys_heap = nil
		state.visit_prios_heap = nil
		state.visit_keys_inline = {}
		defer {
			if state.visit_keys_heap != nil {
				delete(state.visit_keys_heap, c.heap_alloc)
			}
			if state.visit_prios_heap != nil {
				delete(state.visit_prios_heap, c.heap_alloc)
			}
		}
		_infer_from_types(c, &state, source, target)
		if out_tainted != nil && (state.hit_circular || state.hit_depth_limit) {
			out_tainted^ = true
		}
		if !target_is_tp && (c.infer_memo.steps - steps_before) >= INFER_WALK_MIN_STEPS {
			_infer_long_targets_insert(&c.infer_memo, target)
		}
		return
	}

	// Stage 2: target is a known heavy target (`long_targets`). Build exact key on stack
	// (spilling to heap only for > 64 u32s) and probe `walk_entries` in O(1).
	key_len := _infer_walk_key_len(infos)
	key_stack: [64]u32 = ---
	key: []u32
	key_heap := false
	if key_len <= len(key_stack) {
		key = key_stack[:key_len]
	} else {
		buf, k_err := make([]u32, key_len, c.heap_alloc)
		if k_err == nil {
			key = buf
			key_heap = true
		}
	}
	defer if key_heap && key != nil {
		delete(key, c.heap_alloc)
	}

	key_hash: u64 = 0
	if key != nil {
		_infer_walk_key_fill(key, source, target, priority, contravariant, bivariant, true, reject_self_ref, infos)
		key_hash = _hash_u32_slice(key)
		if entry, hit := _infer_walk_get(&c.infer_memo, key_hash, key); hit {
			_infer_walk_apply_outcome(c, infos, entry.outcomes)
			c.infer_memo.walk_hits += 1
			c.infer_memo.walk_skipped += u64(entry.steps)
			return
		}
	}

	in_inst := c.instantiation_depth > 0 ||
		c.unpopulated_inst_shells > 0 ||
		len(c.pending_deferred_types) > 0 ||
		len(c.active_alias_insts) > 0 ||
		c.resolving_type_alias_depth > 0 ||
		c.members_resolving_depth > 0
	types_before := ct.store_type_count(&c.store)
	sigs_before := ct.store_sig_count(&c.store)
	inst_before := c.instantiation_count
	limit_hits_before := c.instantiation_limit_hits
	complexity_before := c.complexity_limit_emitted
	diags_before := len(c.diags.items) if c.diags != nil else 0
	relater_cutoff_before := c.relater.had_unreliable_cutoff
	steps_before := c.infer_memo.steps

	state: Inference_State = ---
	state.infos = infos
	state.priority = priority
	state.inference_priority = INFERENCE_PRIORITY_MAX
	state.contravariant = contravariant
	state.bivariant = bivariant
	state.top_level = true
	state.reject_self_ref = reject_self_ref
	state.hit_circular = false
	state.hit_depth_limit = false
	state.expanding_flags = 0
	state.depth = 0
	state.walk_steps = 0
	state.stack_len = 0
	state.visit_count = 0
	state.visit_mask = INFER_VISIT_INLINE_MASK
	state.visit_keys_heap = nil
	state.visit_prios_heap = nil
	state.visit_keys_inline = {}
	defer {
		if state.visit_keys_heap != nil {
			delete(state.visit_keys_heap, c.heap_alloc)
		}
		if state.visit_prios_heap != nil {
			delete(state.visit_prios_heap, c.heap_alloc)
		}
	}
	_infer_from_types(c, &state, source, target)

	if out_tainted != nil && (state.hit_circular || state.hit_depth_limit) {
		out_tainted^ = true
	}

	steps_delta := c.infer_memo.steps - steps_before
	diags_after := len(c.diags.items) if c.diags != nil else 0
	can_store := key != nil &&
		!in_inst &&
		!state.hit_circular &&
		!state.hit_depth_limit &&
		steps_delta >= INFER_WALK_MIN_STEPS &&
		ct.store_type_count(&c.store) == types_before &&
		ct.store_sig_count(&c.store) == sigs_before &&
		c.instantiation_count == inst_before &&
		c.instantiation_limit_hits == limit_hits_before &&
		c.complexity_limit_emitted == complexity_before &&
		!c.oom &&
		diags_after == diags_before &&
		c.relater.had_unreliable_cutoff == relater_cutoff_before
	if can_store {
		_infer_walk_put(c, &c.infer_memo, key_hash, key, infos, steps_delta)
		c.infer_memo.walk_stores += 1
	}
}

@(private = "file", require_results)
_find_inference_info :: #force_inline proc "contextless" (infos: []Inference_Info, target: ct.Type_Id) -> ^Inference_Info {
	for &info in infos {
		if info.type_param == target {
			return &info
		}
	}
	return nil
}

@(private = "file")
_record_candidate :: proc(
	c: ^Checker,
	state: ^Inference_State,
	info: ^Inference_Info,
	source: ct.Type_Id,
) {
	if info == nil || info.is_fixed || source == ct.TYPE_NONE || source == ct.TYPE_ERROR {
		return
	}
	// In Pass 2 of call inference, never record a circular self-inference candidate mentioning
	// the callee's own uninstantiated type parameter (e.g. `new Promise((resolve, reject) => { resolve(42); })`
	// where Pass 2 contextually typed `resolve` with `(value: T | PromiseLike<T>) => void`!).
	// If `source` is a union mixing concrete types with a leaked self-reference (e.g. `string | TResult1`
	// from nested `Promise.then`), strip the self-referential constituents instead of dropping the whole union!
	if state.reject_self_ref && (source == info.type_param || _type_mentions_target_tp(c, source, info.type_param, 0)) {
		if ct.store_kind(&c.store, source) == .Union {
			if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 1 {
				kept_stack: [16]ct.Type_Id = ---
				kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(su.types), c.heap_alloc)
				if len(kept) != len(su.types) {
					if kept_heap {
						delete(kept, c.heap_alloc)
					}
					c.oom = true
					return
				}
				defer if kept_heap {
					delete(kept, c.heap_alloc)
				}
				kn := 0
				for m in su.types {
					if m != info.type_param && !_type_mentions_target_tp(c, m, info.type_param, 0) {
						kept[kn] = m
						kn += 1
					}
				}
				if kn > 0 {
					filtered, _ := ct.make_union(&c.store, kept[:kn])
					_record_candidate(c, state, info, filtered)
				}
			}
		}
		return
	}
	state.candidate_hits += 1
	p := state.priority
	state.inference_priority = min(state.inference_priority, p)
	if p > info.priority {
		return
	}
	if p < info.priority {
		clear(&info.candidates)
		clear(&info.contra_candidates)
		info.priority = p
		info.top_level = true
	}
	if !state.top_level {
		info.top_level = false
	}

	cand := source
	if state.contravariant && !state.bivariant {
		cand = ct.get_regular_type(&c.store, cand)
		for existing in info.contra_candidates {
			if existing == cand {
				return
			}
		}
		if info.contra_candidates.allocator.procedure == nil {
			info.contra_candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(&info.contra_candidates, cand)
	} else {
		for existing in info.candidates {
			if existing == cand {
				return
			}
		}
		if info.candidates.allocator.procedure == nil {
			info.candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(&info.candidates, cand)
	}
}

@(private = "file")
_infer_from_types :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source_in, target_in: ct.Type_Id,
) {
	if state.hit_depth_limit || state.walk_steps >= INFER_MAX_WALK_STEPS {
		state.hit_depth_limit = true
		return
	}
	c.infer_memo.steps += 1
	state.walk_steps += 1
	if state.depth >= 24 {
		state.hit_depth_limit = true
		return
	}
	if _probe_budget_exceeded(c) {
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
		state.hit_depth_limit = true
		return
	}
	if source_in == ct.TYPE_NONE || target_in == ct.TYPE_NONE {
		return
	}
	if source_in == ct.TYPE_ERROR || target_in == ct.TYPE_ERROR {
		return
	}

	// Strictly respect `NoInfer<T>`: never record candidates inside `NoInfer<...>`.
	if _is_no_infer_type(c, target_in) {
		return
	}

	source := source_in
	target := target_in
	if ct.store_kind(&c.store, source) == .Substitution {
		if sub := ct.store_substitution(&c.store, source); sub != nil {
			source = sub.base_type
		}
	}
	if ct.store_kind(&c.store, target) == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil {
			target = sub.base_type
		}
	}

	// 1. Direct match on an inference target (Type_Parameter OR synthetic reverse-mapped `T[K]`!).
	if info := _find_inference_info(state.infos, target); info != nil {
		_record_candidate(c, state, info, source)
		return
	}

	// Fast-path: if `target` contains no free type variables, no inference candidate can ever be found inside it.
	if !could_contain_type_variables(c, target) {
		return
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return
	}
	s_kind := sh.kind
	t_kind := th.kind

	// Cycle & coinductive expansion protection mirroring tsgo `invokeOnce` (inference.go:335-368):
	// O(1) open-addressed visited lookup storing `Inference_Priority`, plus bilateral
	// `expanding_flags == 3` (`Both`) cutoff via `is_deeply_nested_type(..., 2)` ONLY on
	// structural comparisons (never on Union/Intersection decomposition, which forwards
	// unchanged `source`/`target` frames and must not trigger false circularity aborts!).
	vkey := _pack_infer_visit_key(source, target, state.contravariant)
	if status, ok := _infer_visit_get(state, vkey); ok {
		if status == u16(Inference_Priority.Circular) {
			state.hit_circular = true
		}
		state.inference_priority = min(state.inference_priority, status)
		return
	}
	_infer_visit_set(state, vkey, u16(Inference_Priority.Circular), c.heap_alloc)

	save_inf_prio := state.inference_priority
	state.inference_priority = INFERENCE_PRIORITY_MAX
	save_expanding := state.expanding_flags

	is_compound_dispatch := t_kind == .Union || t_kind == .Intersection || s_kind == .Union
	pushed := false
	if !is_compound_dispatch {
		if state.stack_len < INFER_STACK_CAP {
			idx := state.stack_len
			state.source_stack[idx] = source
			state.target_stack[idx] = target
			state.source_key_stack[idx] = RELATER_KEY_UNSET
			state.target_key_stack[idx] = RELATER_KEY_UNSET
			state.stack_len = idx + 1
			pushed = true
			if state.stack_len >= 2 {
				if (state.expanding_flags & 1) == 0 &&
					is_deeply_nested_type(c, source, state.source_stack[:state.stack_len], 2, state.source_key_stack[:state.stack_len]) {
					state.expanding_flags |= 1
				}
				if (state.expanding_flags & 2) == 0 &&
					is_deeply_nested_type(c, target, state.target_stack[:state.stack_len], 2, state.target_key_stack[:state.stack_len]) {
					state.expanding_flags |= 2
				}
			}
		} else {
			state.hit_depth_limit = true
		}
	}

	state.depth += 1
	defer {
		state.depth -= 1
		if pushed {
			state.stack_len -= 1
		}
		state.expanding_flags = save_expanding
		_infer_visit_set(state, vkey, state.inference_priority, c.heap_alloc)
		state.inference_priority = min(state.inference_priority, save_inf_prio)
	}

	if state.expanding_flags == 3 {
		state.hit_circular = true
		state.inference_priority = u16(Inference_Priority.Circular)
		return
	}

	// 1b. Same generic type-alias origin (`StateCreator<unknown, [], ..., U>` vs `StateCreator<T, [], Mos, T>`):
	//     infer directly from matching alias type arguments respecting alias parameter variance
	//     (matching `tsgo` `inferFromTypes` for matching `aliasSymbol`)!
	if source >= ct.TYPE_FIRST_DYNAMIC && target >= ct.TYPE_FIRST_DYNAMIC &&
		c.variance_cache.alias_origins.count > 0 && len(c.variance_cache.stack) == 0 {
		if _try_infer_from_same_alias_origin(c, state, source, target) {
			return
		}
	}

	// 2. Target is Union (`T | Promise<T>`, `T | undefined`, etc.).
	if t_kind == .Union {
		_infer_to_union(c, state, source, target)
		return
	}

	// 3. Target is Intersection (`T & { tag: string }` or `A & B`).
	if t_kind == .Intersection {
		_infer_to_intersection(c, state, source, target)
		return
	}

	// 4. Source is Union against non-union target: distribute inference over each member!
	if s_kind == .Union {
		u := ct.store_union(&c.store, source)
		if u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(u.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				for m in m_copy {
					if state.hit_depth_limit {
						break
					}
					_infer_from_types(c, state, m, target)
				}
			}
		}
		return
	}

	// 5. Target is Mapped type (Reverse Homomorphic Mapped Type Inference!).
	if t_kind == .Mapped {
		_infer_to_mapped_type(c, state, source, target)
		return
	}

	// 6. Target is Template_Literal (`` `${A}/${B}` ``, `` `on${Capitalize<E>}` ``!).
	if t_kind == .Template_Literal {
		_infer_to_template_literal(c, state, source, target)
		return
	}

	// 7. Target is String_Mapping (`Capitalize<E>`, `Uppercase<E>`, `Lowercase<E>`, `Uncapitalize<E>`).
	if t_kind == .String_Mapping {
		_infer_to_string_mapping(c, state, source, target)
		return
	}

	// 8. Target is Conditional type.
	if t_kind == .Conditional {
		_infer_to_conditional_type(c, state, source, target)
		return
	}

	// 9. Target is Index (`keyof T`): infer `{ [k in source]: unknown }` or direct `keyof S -> keyof T`.
	if t_kind == .Index {
		if ti := ct.store_index_type(&c.store, target); ti != nil {
			if s_kind == .Index {
				if si := ct.store_index_type(&c.store, source); si != nil {
					save_c := state.contravariant
					state.contravariant = !state.contravariant
					_infer_from_types(c, state, si.target, ti.target)
					state.contravariant = save_c
					return
				}
			}
			// Infer `{ [k]: unknown }` contravariantly for literal / unique symbol keys against `keyof T`
			// with `Literal_Keyof` priority (e.g. `bar('a', 'b')` -> `{ a: unknown } & { b: unknown }`,
			// `value?.foo('a')` -> `{ a: unknown }`), never overriding higher-priority `Direct` candidates!
			key_atom := str.ATOM_NONE
			has_key := false
			if lit := ct.store_literal(&c.store, source); lit != nil {
				if lit.kind == .String {
					key_atom = lit.str_atom
					has_key = true
				} else if lit.kind == .Number {
					key_atom = intern_str(c, lit.raw_text)
					has_key = true
				}
			} else if s_kind == .Unique_Symbol {
				key_atom = _unique_symbol_key_atom(c, source)
				has_key = key_atom != str.ATOM_NONE
			}
			if has_key && key_atom != str.ATOM_NONE {
				synth_obj, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
				if obj_err == nil {
					single_prop := [1]ct.Prop_Info{{
						name    = key_atom,
						type_id = ct.TYPE_UNKNOWN,
					}}
					_ = ct.object_freeze_members(&c.store, synth_obj, single_prop[:], nil, nil, nil, nil)
					save_c := state.contravariant
					save_p := state.priority
					save_top := state.top_level
					state.contravariant = !state.contravariant
					state.priority |= u16(Inference_Priority.Literal_Keyof)
					state.top_level = false
					_infer_from_types(c, state, synth_obj, ti.target)
					state.contravariant = save_c
					state.priority = save_p
					state.top_level = save_top
				}
			}
		}
		return
	}

	// 10. Target is Tuple (including variadic tuples `[...T]`, `[A, ...T, Z]`, `[...T, ...U]`).
	if t_kind == .Tuple {
		_infer_to_tuple(c, state, source, target)
		return
	}

	// 11. Array<S> / Tuple / Array-constrained Type_Parameter vs Array<T> / ReadonlyArray<T>.
	if t_el, _, t_is_arr := get_array_element_type(c, target); t_is_arr {
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
			_infer_from_types(c, state, s_el, t_el)
			return
		}
		if s_kind == .Tuple {
			_infer_from_types(c, state, _tuple_element_union(c, source), t_el)
			return
		}
		if s_kind == .Type_Parameter {
			if s_con := get_base_constraint_type(c, source); s_con != ct.TYPE_NONE && s_con != source {
				if s_el, _, s_is_arr := get_array_element_type(c, s_con); s_is_arr {
					_infer_from_types(c, state, s_el, t_el)
					return
				}
				if _is_tuple_constraint(c, s_con) {
					// Preserve `T[number]` for generic tuple `T` (e.g. `ZodEnum<T extends [string, ...string[]]>`
					// `new Set(this._def.values)` -> `Set<T[number]>`)!
					elem_ia, _ := ct.make_indexed_access_type(&c.store, source, ct.TYPE_NUMBER)
					_infer_from_types(c, state, elem_ia, t_el)
					return
				}
			}
		}
	}

	// 11b. Array<S> / Tuple / Array-constrained Type_Parameter vs Iterable<T>.
	if t_iter_el, t_is_iter := _direct_iterable_type_arg(c, target); t_is_iter {
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
			_infer_from_types(c, state, s_el, t_iter_el)
			return
		}
		if s_kind == .Tuple {
			_infer_from_types(c, state, _tuple_element_union(c, source), t_iter_el)
			return
		}
		if s_kind == .Type_Parameter {
			if s_con := get_base_constraint_type(c, source); s_con != ct.TYPE_NONE && s_con != source {
				if s_el, _, s_is_arr := get_array_element_type(c, s_con); s_is_arr {
					_infer_from_types(c, state, s_el, t_iter_el)
					return
				}
				if _is_tuple_constraint(c, s_con) {
					elem_ia, _ := ct.make_indexed_access_type(&c.store, source, ct.TYPE_NUMBER)
					_infer_from_types(c, state, elem_ia, t_iter_el)
					return
				}
			}
		}
	}

	// 12. Object vs Object (Type_Reference with variance, call/construct signatures, properties, indexers).
	if t_kind == .Object {
		if s_kind == .Conditional {
			if con := get_conditional_base_constraint(c, source); con != ct.TYPE_NONE && con != source && con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR && con != ct.TYPE_NEVER {
				_infer_from_types(c, state, con, target)
				return
			}
		}
		_infer_to_object(c, state, source, target)
		return
	}
}

// =============================================================================
// Union & Intersection Target Inference
// =============================================================================

@(private = "file")
_infer_to_union :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	u := ct.store_union(&c.store, target)
	if u == nil || len(u.types) == 0 {
		return
	}
	targets_stack: [16]ct.Type_Id = ---
	targets, targets_heap := _stack_or_heap_copy(u.types, targets_stack[:], c.heap_alloc)
	if len(targets) != len(u.types) {
		return
	}
	defer if targets_heap {
		delete(targets, c.heap_alloc)
	}

	// Split source if it is also a union.
	src_stack: [16]ct.Type_Id = ---
	sources: []ct.Type_Id
	src_heap := false
	if ct.store_kind(&c.store, source) == .Union {
		if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 0 {
			sources, src_heap = _stack_or_heap_copy(su.types, src_stack[:], c.heap_alloc)
		}
	}
	if len(sources) == 0 {
		src_stack[0] = source
		sources = src_stack[:1]
	}
	defer if src_heap {
		delete(sources, c.heap_alloc)
	}

	// Partition `targets` ONCE before looping over `sources` so `_type_mentions_any_info`
	// runs O(|T|) times instead of O(|S| * |T|) on large multi-member unions (e.g. Zod).
	rem_targets_stack: [64]ct.Type_Id = ---
	rem_targets_buf, rt_heap := _stack_or_heap_alloc(ct.Type_Id, rem_targets_stack[:], len(targets), c.heap_alloc)
	if len(rem_targets_buf) != len(targets) {
		return
	}
	defer if rt_heap {
		delete(rem_targets_buf, c.heap_alloc)
	}

	non_infer_stack: [64]ct.Type_Id = ---
	non_infer_buf, ni_heap := _stack_or_heap_alloc(ct.Type_Id, non_infer_stack[:], len(targets), c.heap_alloc)
	if len(non_infer_buf) != len(targets) {
		return
	}
	defer if ni_heap {
		delete(non_infer_buf, c.heap_alloc)
	}

	rem_targets_n := 0
	non_infer_n := 0
	for t in targets {
		if _find_inference_info(state.infos, t) != nil || _type_mentions_any_info(c, t, state.infos, 0) {
			rem_targets_buf[rem_targets_n] = t
			rem_targets_n += 1
		} else {
			non_infer_buf[non_infer_n] = t
			non_infer_n += 1
		}
	}
	rem_targets := rem_targets_buf[:rem_targets_n]
	non_infer_targets := non_infer_buf[:non_infer_n]
	if len(rem_targets) == 0 {
		return
	}

	// Filter out exact/subtype constituents matching non-inferable targets (e.g. `undefined` in `T | undefined`).
	rem_sources_stack: [64]ct.Type_Id = ---
	rem_sources_buf: []ct.Type_Id
	rem_sources: []ct.Type_Id
	rs_heap := false
	if len(non_infer_targets) == 0 {
		rem_sources = sources
	} else {
		rem_sources_buf, rs_heap = _stack_or_heap_alloc(ct.Type_Id, rem_sources_stack[:], len(sources), c.heap_alloc)
		if len(rem_sources_buf) != len(sources) {
			return
		}
		rem_sources_n := 0
		for s in sources {
			matched_exact := false
			for t in non_infer_targets {
				if is_type_identical_to(c, s, t) || is_type_subtype_of(c, s, t) {
					matched_exact = true
					break
				}
			}
			if !matched_exact {
				rem_sources_buf[rem_sources_n] = s
				rem_sources_n += 1
			}
		}
		rem_sources = rem_sources_buf[:rem_sources_n]
	}
	defer if rs_heap {
		delete(rem_sources_buf, c.heap_alloc)
	}
	if len(rem_sources) == 0 {
		return
	}

	// First infer against non-naked structured targets (e.g. `Promise<T>` in `T | Promise<T>`,
	// `() => T` in `T | (() => T)`), tracking which source constituents actually matched a
	// non-naked target. Matching `tsgo` (`inferFromMatchingTypes`), source constituents that
	// matched NO non-naked target (e.g. `number` and `undefined` in `number | (() => number) | undefined`
	// against `T | (() => T)`) MUST be inferred against naked `T` at the CURRENT priority (NOT
	// demoted to `.Naked_Type_Variable`), while sources that DID match a non-naked target only
	// fall back to naked `T` at `.Naked_Type_Variable` priority when nothing was unmatched!
	matched_stack: [64]bool
	matched_flags: []bool
	matched_heap := false
	if len(rem_sources) <= len(matched_stack) {
		matched_flags = matched_stack[:len(rem_sources)]
	} else if mf, m_err := make([]bool, len(rem_sources), c.heap_alloc); m_err == nil {
		matched_flags = mf
		matched_heap = true
	}
	defer if matched_heap {
		delete(matched_flags, c.heap_alloc)
	}

	naked_count := 0
	for t in rem_targets {
		if state.hit_depth_limit {
			break
		}
		if _find_inference_info(state.infos, t) != nil {
			naked_count += 1
		} else if len(rem_sources) > 1 && !state.contravariant {
			n_infos := len(state.infos)
			prev_lens_stack: [8]int
			prev_prios_stack: [8]u16
			prev_lens := prev_lens_stack[:n_infos] if n_infos <= len(prev_lens_stack) else nil
			prev_prios := prev_prios_stack[:n_infos] if n_infos <= len(prev_prios_stack) else nil
			prev_heap := false
			if prev_lens == nil {
				prev_lens, _ = make([]int, n_infos, c.heap_alloc)
				prev_prios, _ = make([]u16, n_infos, c.heap_alloc)
				prev_heap = true
			}
			defer if prev_heap {
				delete(prev_lens, c.heap_alloc)
				delete(prev_prios, c.heap_alloc)
			}
			for i in 0 ..< n_infos {
				prev_lens[i] = len(state.infos[i].candidates)
				prev_prios[i] = state.infos[i].priority
			}
			for s, si in rem_sources {
				if state.hit_depth_limit {
					break
				}
				hits_before := state.candidate_hits
				_infer_from_types(c, state, s, t)
				if si < len(matched_flags) && state.candidate_hits > hits_before {
					matched_flags[si] = true
				}
			}
			for i in 0 ..< n_infos {
				start := 0 if state.infos[i].priority < prev_prios[i] else prev_lens[i]
				if start < len(state.infos[i].candidates) && len(state.infos[i].candidates) - start > 1 {
					u_cand, _ := ct.make_union(&c.store, state.infos[i].candidates[start:])
					state.infos[i].candidates[start] = u_cand
					resize(&state.infos[i].candidates, start + 1)
				}
			}
		} else {
			for s, si in rem_sources {
				if state.hit_depth_limit {
					break
				}
				hits_before := state.candidate_hits
				_infer_from_types(c, state, s, t)
				if si < len(matched_flags) && state.candidate_hits > hits_before {
					matched_flags[si] = true
				}
			}
		}
	}

	// Then infer against naked type variables:
	// - Any unmatched source constituents infer at current priority so they are never dropped
	//   by candidates inferred from sibling structured targets (e.g. `MaybeGetter<T>`).
	// - When all sources matched structured targets, infer them against naked variables at lower
	//   `.Naked_Type_Variable` priority as a fallback.
	if naked_count > 0 {
		unmatched_stack: [64]ct.Type_Id = ---
		unmatched_buf, um_heap := _stack_or_heap_alloc(ct.Type_Id, unmatched_stack[:], len(rem_sources), c.heap_alloc)
		defer if um_heap {
			delete(unmatched_buf, c.heap_alloc)
		}
		unmatched_n := 0
		if naked_count < len(rem_targets) && len(matched_flags) == len(rem_sources) {
			for s, si in rem_sources {
				if !matched_flags[si] {
					unmatched_buf[unmatched_n] = s
					unmatched_n += 1
				}
			}
		}

		save_p := state.priority
		naked_src := ct.TYPE_NONE
		if naked_count == len(rem_targets) {
			naked_src = rem_sources[0]
			if len(rem_sources) > 1 {
				naked_src, _ = ct.make_union(&c.store, rem_sources)
			}
		} else if unmatched_n > 0 {
			naked_src = unmatched_buf[0]
			if unmatched_n > 1 {
				naked_src, _ = ct.make_union(&c.store, unmatched_buf[:unmatched_n])
			}
			// Do not let a fallback `unknown` from a union target (e.g. `partial: unknown` vs
			// `T | Partial<T> | ((state: T) => ...)`) override concrete `Direct` candidates from
			// sibling positions (e.g. `() => { count: number }` vs `() => T`)!
			if naked_src == ct.TYPE_UNKNOWN {
				state.priority |= u16(Inference_Priority.Naked_Type_Variable)
			}
		} else {
			naked_src = rem_sources[0]
			if len(rem_sources) > 1 {
				naked_src, _ = ct.make_union(&c.store, rem_sources)
			}
			state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		}
		for t in rem_targets {
			if _find_inference_info(state.infos, t) != nil {
				_infer_from_types(c, state, naked_src, t)
			}
		}
		state.priority = save_p
	}
}

@(private = "file")
_infer_to_intersection :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	inter := ct.store_intersection(&c.store, target)
	if inter == nil || len(inter.types) == 0 {
		return
	}
	t_stack: [8]ct.Type_Id = ---
	targets, t_heap := _stack_or_heap_copy(inter.types, t_stack[:], c.heap_alloc)
	if len(targets) != len(inter.types) {
		return
	}
	defer if t_heap {
		delete(targets, c.heap_alloc)
	}

	naked_count := 0
	for t in targets {
		if _find_inference_info(state.infos, t) != nil {
			naked_count += 1
		} else {
			_infer_from_types(c, state, source, t)
		}
	}
	if naked_count == 1 {
		save_p := state.priority
		state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		for t in targets {
			if _find_inference_info(state.infos, t) != nil {
				_infer_from_types(c, state, source, t)
			}
		}
		state.priority = save_p
	}
}

// =============================================================================
// Reverse Homomorphic Mapped Type Inference
// =============================================================================

@(private = "file")
_infer_to_mapped_type :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	md := _ensure_mapped_template_populated(c, target)
	if md == nil {
		return
	}
	data := md^
	con := data.constraint_type
	if data.mapper != ct.MAPPER_ID_NONE {
		// Resolve constraint if outer params were bound, keeping `keyof T` intact if T is free!
		if ct.store_kind(&c.store, con) != .Index {
			con = instantiate_type(c, con, data.mapper)
		}
	}
	_infer_to_mapped_type_with_constraint(c, state, source, data, con, 0)
}

@(private = "file")
_infer_to_mapped_type_with_constraint :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source: ct.Type_Id,
	data: ct.Mapped_Data,
	con: ct.Type_Id,
	depth: int,
) {
	if con == ct.TYPE_NONE || depth > 4 {
		return
	}
	con_kind := ct.store_kind(&c.store, con)
	if con_kind == .Union {
		if u := ct.store_union(&c.store, con); u != nil {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_infer_to_mapped_type_with_constraint(c, state, source, data, m, depth + 1)
			}
		}
		return
	}
	if con_kind == .Intersection {
		if inter := ct.store_intersection(&c.store, con); inter != nil {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_infer_to_mapped_type_with_constraint(c, state, source, data, m, depth + 1)
			}
		}
		return
	}

	// Case A: Homomorphic `{ [K in keyof T]: Template }` (including `Readonly<A & T>`) -> reverse-infer T!
	if con_kind == .Index {
		if idx := ct.store_index_type(&c.store, con); idx != nil {
			t_param := idx.target
			if data.mapper != ct.MAPPER_ID_NONE {
				t_param = instantiate_type(c, t_param, data.mapper)
			}
			if info := _find_inference_info(state.infos, t_param); info != nil && !info.is_fixed {
				if rev, ok := _reverse_infer_homomorphic_mapped(c, source, data, t_param); ok {
					save_p := state.priority
					save_top := state.top_level
					state.priority |= u16(Inference_Priority.Homomorphic_Mapped_Type)
					state.top_level = false
					_record_candidate(c, state, info, rev)
					state.priority = save_p
					state.top_level = save_top
				}
				return
			}
			// Homomorphic mapped type over an intersection containing a free type parameter
			// (e.g. `Readonly<{ x?: boolean } & T>`): reverse-infer `T` using `({ x?: boolean } & T)[K]`.
			if ct.store_kind(&c.store, t_param) == .Intersection {
				if inter := ct.store_intersection(&c.store, t_param); inter != nil {
					m_stack: [8]ct.Type_Id = ---
					members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
					defer if m_heap {
						delete(members, c.heap_alloc)
					}
					for m in members {
						if info := _find_inference_info(state.infos, m); info != nil && !info.is_fixed {
							if rev, ok := _reverse_infer_homomorphic_mapped(c, source, data, m, t_param); ok {
								save_p := state.priority
								save_top := state.top_level
								state.priority |= u16(Inference_Priority.Homomorphic_Mapped_Type)
								state.top_level = false
								_record_candidate(c, state, info, rev)
								state.priority = save_p
								state.top_level = save_top
							}
						}
					}
				}
				return
			}
		}
	}

	// Case B: `{ [K in KeyParam]: Template }` (e.g. `Record<K, V>` or `Pick<T, K>`).
	if con_kind == .Type_Parameter {
		if k_info := _find_inference_info(state.infos, con); k_info != nil && !k_info.is_fixed {
			keys_t := eval_keyof_type(c, source)
			if (keys_t != ct.TYPE_NEVER && keys_t != ct.TYPE_NONE) ||
				(keys_t == ct.TYPE_NEVER && source == ct.TYPE_NON_PRIMITIVE_OBJECT) {
				save_p := state.priority
				state.priority |= u16(Inference_Priority.Mapped_Type_Constraint)
				_record_candidate(c, state, k_info, keys_t)
				state.priority = save_p
			}
		}
		// Check if `KeyParam` is constrained to `keyof T` or `keyof T | keyof U` (like `Pick<T, K>`).
		if ext_con := get_type_param_constraint(c, con); ext_con != ct.TYPE_NONE {
			ext_k := ct.store_kind(&c.store, ext_con)
			if ext_k == .Index || ext_k == .Union || ext_k == .Intersection {
				_infer_to_mapped_type_with_constraint(c, state, source, data, ext_con, depth + 1)
				return
			}
		}
		// Infer value types union against template (e.g. `Record<K, V>` -> infers `V`!).
		if source == ct.TYPE_ANY {
			tmpl := instantiate_type(c, data.template_type, data.mapper)
			save_top := state.top_level
			state.top_level = false
			_infer_from_types(c, state, ct.TYPE_ANY, tmpl)
			state.top_level = save_top
		} else if ct.store_kind(&c.store, source) == .Object {
			ensure_object_members_resolved(c, source)
			sobj := ct.store_object(&c.store, source)
			s_props := ct.object_props(&c.store, sobj)
			s_idxs := ct.object_index_infos(&c.store, sobj)
			if sobj != nil && (len(s_props) > 0 || len(s_idxs) > 0) {
				vals, v_err := make([dynamic]ct.Type_Id, 0, len(s_props) + len(s_idxs), c.heap_alloc)
				if v_err == nil {
					defer delete(vals)
					for p in s_props {
						_, _ = append(&vals, p.type_id)
					}
					for ii in s_idxs {
						_, _ = append(&vals, ii.value_type)
					}
					val_union, _ := ct.make_union(&c.store, vals[:])
					tmpl := instantiate_type(c, data.template_type, data.mapper)
					save_top := state.top_level
					state.top_level = false
					_infer_from_types(c, state, val_union, tmpl)
					state.top_level = save_top
				}
			}
		}
		return
	}

	// Case C: Concrete index-key mapped type `{ [P in string]: T }` / `Record<number, T>` / `Record<symbol, T>`.
	if con == ct.TYPE_STRING || con == ct.TYPE_NUMBER || con == ct.TYPE_ES_SYMBOL {
		tmpl := instantiate_type(c, data.template_type, data.mapper)
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if source == ct.TYPE_ANY {
			_infer_from_types(c, state, ct.TYPE_ANY, tmpl)
			return
		}
		if s_val, has_idx := get_index_value_of_type(c, source, con); has_idx {
			_infer_from_types(c, state, s_val, tmpl)
			return
		}
		if con == ct.TYPE_STRING && ct.store_kind(&c.store, source) == .Object {
			s_owner, s_lazy := _obj_shape_owner(c, source)
			if !_is_named_interface_object(c, s_owner) {
				_infer_object_or_mapped_props_to_string_index(c, state, source, s_owner, s_lazy, tmpl)
			}
		}
	}
}

// Construct a reverse-inferred Object, Array, or Tuple type for `{ [K in keyof T]: Template }`.
// For each property `p: S_p` of `source`, infers the placeholder `T[K]` by matching `S_p` against `Template`!
@(private = "file", require_results)
_reverse_infer_homomorphic_mapped :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	data: ct.Mapped_Data,
	t_param: ct.Type_Id,
	index_owner: ct.Type_Id = ct.TYPE_NONE,
) -> (ct.Type_Id, bool) {
	if c.reverse_infer_depth >= 8 || (c.reverse_infer_depth > 0 && c.reverse_infer_steps >= 256) || c.oom || _probe_budget_exceeded(c) {
		return ct.TYPE_NONE, false
	}
	is_root := c.reverse_infer_depth == 0
	if is_root {
		c.reverse_infer_steps = 0
	}
	c.reverse_infer_depth += 1
	c.reverse_infer_steps += 1
	defer {
		c.reverse_infer_depth -= 1
		if is_root {
			c.reverse_infer_steps = 0
		}
	}

	owner := index_owner if index_owner != ct.TYPE_NONE else t_param
	placeholder, _ := ct.make_indexed_access_type(&c.store, owner, data.type_param)
	tmpl := instantiate_type(c, data.template_type, data.mapper)
	// When `Readonly<A & T>` has `constraint = "x" | keyof T` and `tmpl = (A & T)[K]`,
	// recognize `(A & T)[K]` as the direct placeholder for `t_param` (`T`)!
	if tmpl != placeholder && ct.store_kind(&c.store, tmpl) == .Indexed_Access {
		if tia := ct.store_indexed_access(&c.store, tmpl); tia != nil && tia.index_type == data.type_param &&
			ct.store_kind(&c.store, tia.object_type) == .Intersection {
			if inter := ct.store_intersection(&c.store, tia.object_type); inter != nil {
				for m in inter.types {
					if m == t_param {
						placeholder = tmpl
						break
					}
				}
			}
		}
	}
	is_const_tp := false
	if tpd := ct.store_type_param(&c.store, t_param); tpd != nil {
		is_const_tp = tpd.is_const
	}

	src := source
	// Deferred / lazy `.Mapped` source (e.g. `Readonly<AliasNode>` vs `Readonly<T>`,
	// or `ProcessedParseJSONResultsPluginOptions` vs `Readonly<T>`):
	//   1) O(1) Fast Path: matching identity homomorphic mapped type `{ [P in keyof X]: X[P] }`
	//      with identical modifiers returns `X` directly without materializing `X`!
	//   2) General Fallback: materialize via `resolve_mapped_type` and reverse-infer its shape.
	if ct.store_kind(&c.store, src) == .Mapped {
		if smd := _ensure_mapped_template_populated(c, src); smd != nil {
			sdata := smd^
			if tmpl == placeholder &&
				data.name_type == ct.TYPE_NONE &&
				sdata.name_type == ct.TYPE_NONE &&
				sdata.optional_mod == data.optional_mod &&
				sdata.readonly_mod == data.readonly_mod {
				if s_idx := ct.store_index_type(&c.store, sdata.constraint_type); s_idx != nil {
					if ct.store_kind(&c.store, sdata.template_type) == .Indexed_Access {
						if sia := ct.store_indexed_access(&c.store, sdata.template_type); sia != nil &&
							sia.index_type == sdata.type_param {
							s_target := instantiate_type(c, s_idx.target, sdata.mapper) if sdata.mapper != ct.MAPPER_ID_NONE else s_idx.target
							s_obj := instantiate_type(c, sia.object_type, sdata.mapper) if sdata.mapper != ct.MAPPER_ID_NONE else sia.object_type
							if (sia.object_type == s_idx.target || s_obj == s_target) &&
								s_target != ct.TYPE_NONE && s_target != ct.TYPE_ERROR {
								return s_target, true
							}
						}
					}
				}
			}
		}
		resolved_src := resolve_mapped_type(c, src)
		if resolved_src == src || resolved_src == ct.TYPE_NONE || resolved_src == ct.TYPE_ERROR {
			return ct.TYPE_NONE, false
		}
		src = resolved_src
	}

	// Union source (e.g. from resolving a distributive homomorphic mapped type over a union):
	if ct.store_kind(&c.store, src) == .Union {
		if u := ct.store_union(&c.store, src); u != nil && len(u.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(u.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				rev_stack: [8]ct.Type_Id = ---
				rev_buf, rev_heap := _stack_or_heap_alloc(ct.Type_Id, rev_stack[:], len(m_copy), c.heap_alloc)
				if len(rev_buf) == len(m_copy) {
					defer if rev_heap {
						delete(rev_buf, c.heap_alloc)
					}
					rev_n := 0
					for m in m_copy {
						if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
							break
						}
						c.reverse_infer_steps += 1
						if rm, ok := _reverse_infer_homomorphic_mapped(c, m, data, t_param, index_owner); ok {
							rev_buf[rev_n] = rm
							rev_n += 1
						}
					}
					if rev_n > 0 {
						res, _ := ct.make_union(&c.store, rev_buf[:rev_n])
						return res, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false
	}

	// Intersection source (e.g. `{ a: string } & { b: string }` against `{ [K in keyof T]: T[K] }`):
	// reverse-infer each constituent and combine as an intersection!
	if ct.store_kind(&c.store, src) == .Intersection {
		if inter := ct.store_intersection(&c.store, src); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(inter.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				rev_stack: [8]ct.Type_Id = ---
				rev_buf, rev_heap := _stack_or_heap_alloc(ct.Type_Id, rev_stack[:], len(m_copy), c.heap_alloc)
				if len(rev_buf) == len(m_copy) {
					defer if rev_heap {
						delete(rev_buf, c.heap_alloc)
					}
					rev_n := 0
					for m in m_copy {
						if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
							break
						}
						c.reverse_infer_steps += 1
						if rm, ok := _reverse_infer_homomorphic_mapped(c, m, data, t_param); ok {
							rev_buf[rev_n] = rm
							rev_n += 1
						}
					}
					if rev_n > 0 {
						res, _ := ct.make_intersection(&c.store, rev_buf[:rev_n])
						return res, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false
	}

	// Array source: reverse-infer element type.
	if s_el, s_ro, s_is_arr := get_array_element_type(c, src); s_is_arr {
		rev_el, ok := _reverse_infer_single_prop(c, s_el, tmpl, placeholder, is_const_tp)
		if !ok {
			return ct.TYPE_NONE, false
		}
		out_ro := s_ro && data.readonly_mod != .Add
		return make_array_type(c, rev_el, out_ro), true
	}

	// Tuple source: reverse-infer each element type.
	if ct.store_kind(&c.store, src) == .Tuple {
		st := ct.store_tuple(&c.store, src)
		if st == nil {
			return ct.TYPE_NONE, false
		}
		n := len(st.elem_types)
		se_stack: [8]ct.Type_Id = ---
		sf_stack: [8]ct.Tuple_Elem_Flags = ---
		s_elems, se_heap := _stack_or_heap_copy(st.elem_types, se_stack[:], c.heap_alloc)
		s_flags, sf_heap := _stack_or_heap_copy(st.elem_flags, sf_stack[:], c.heap_alloc)
		if len(s_elems) != n || len(s_flags) != n {
			if se_heap {
				delete(s_elems, c.heap_alloc)
			}
			if sf_heap {
				delete(s_flags, c.heap_alloc)
			}
			return ct.TYPE_NONE, false
		}
		defer {
			if se_heap {
				delete(s_elems, c.heap_alloc)
			}
			if sf_heap {
				delete(s_flags, c.heap_alloc)
			}
		}
		s_ro := st.is_readonly

		for el, i in s_elems {
			if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
				return ct.TYPE_NONE, false
			}
			c.reverse_infer_steps += 1
			rev_el, ok := _reverse_infer_single_prop(c, el, tmpl, placeholder, is_const_tp)
			if !ok {
				return ct.TYPE_NONE, false
			}
			s_elems[i] = rev_el
			if data.optional_mod == .Add && (.Optional in s_flags[i]) {
				s_flags[i] = {.Required}
			}
		}
		out_ro := s_ro && data.readonly_mod != .Add
		return eval_tuple_type(c, s_elems, s_flags, nil, out_ro), true
	}

	// Object source: reverse-infer each property & string index signature.
	if ct.store_kind(&c.store, src) != .Object {
		return ct.TYPE_NONE, false
	}
	ensure_object_members_resolved(c, src)
	sobj := ct.store_object(&c.store, src)
	s_props := ct.object_props(&c.store, sobj)
	s_idxs := ct.object_index_infos(&c.store, sobj)
	if sobj == nil || (len(s_props) == 0 && len(s_idxs) == 0) {
		return ct.TYPE_NONE, false
	}

	ps_stack: [16]ct.Prop_Info = ---
	props_snap, ps_heap := _stack_or_heap_copy(s_props, ps_stack[:], c.heap_alloc)
	if len(props_snap) != len(s_props) {
		return ct.TYPE_NONE, false
	}
	defer if ps_heap {
		delete(props_snap, c.heap_alloc)
	}

	is_stack: [4]ct.Index_Info = ---
	idx_snap, is_heap := _stack_or_heap_copy(s_idxs, is_stack[:], c.heap_alloc)
	if len(idx_snap) != len(s_idxs) {
		return ct.TYPE_NONE, false
	}
	defer if is_heap {
		delete(idx_snap, c.heap_alloc)
	}

	rev_id, r_err := ct.make_object_type(&c.store, {.Anonymous, .Reverse_Mapped, .Members_Resolved, .Base_Types_Resolved})
	if r_err != nil {
		return ct.TYPE_NONE, false
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)

	any_resolved := false
	for p in props_snap {
		if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
			break
		}
		c.reverse_infer_steps += 1
		rev_t, ok := _reverse_infer_single_prop(c, p.type_id, tmpl, placeholder, is_const_tp)
		if ok {
			any_resolved = true
		} else {
			rev_t = ct.TYPE_UNKNOWN
		}
		pf := p.flags & {.Optional, .Readonly}
		if data.optional_mod == .Add {
			pf -= {.Optional}
		}
		if data.readonly_mod == .Add {
			pf -= {.Readonly}
		}
		member_builder_add_prop(c, mb_mark, ct.Prop_Info{
			name    = p.name,
			type_id = rev_t,
			flags   = pf,
		})
	}

	for ii in idx_snap {
		if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
			break
		}
		c.reverse_infer_steps += 1
		rev_v, ok := _reverse_infer_single_prop(c, ii.value_type, tmpl, placeholder, is_const_tp)
		if ok {
			any_resolved = true
		} else {
			rev_v = ct.TYPE_UNKNOWN
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ii.key_type,
			value_type  = rev_v,
			is_readonly = ii.is_readonly && data.readonly_mod != .Add,
		})
	}

	if !any_resolved {
		return ct.TYPE_NONE, false
	}
	member_builder_freeze(c, rev_id, mb_mark)
	return rev_id, true
}

@(private = "file", require_results)
_reverse_infer_single_prop :: proc(
	c: ^Checker,
	src_prop_type, template_type, placeholder: ct.Type_Id,
	is_const_param: bool = false,
) -> (ct.Type_Id, bool) {
	if template_type != placeholder && ct.store_kind(&c.store, src_prop_type) == .Union {
		if u := ct.store_union(&c.store, src_prop_type); u != nil && len(u.types) > 1 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) != len(u.types) {
				if m_heap {
					delete(members, c.heap_alloc)
				}
				c.oom = true
				return ct.TYPE_NONE, false
			}
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			res_stack: [16]ct.Type_Id = ---
			res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(members), c.heap_alloc)
			if len(res_buf) != len(members) {
				if res_heap {
					delete(res_buf, c.heap_alloc)
				}
				c.oom = true
				return ct.TYPE_NONE, false
			}
			defer if res_heap {
				delete(res_buf, c.heap_alloc)
			}
			res_n := 0
			for m in members {
				if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
					break
				}
				c.reverse_infer_steps += 1
				if r, ok := _reverse_infer_single_prop(c, m, template_type, placeholder, is_const_param); ok {
					res_buf[res_n] = r
					res_n += 1
				}
			}
			if res_n > 0 {
				if res_n == 1 {
					return res_buf[0], true
				}
				combined, _ := ct.make_union(&c.store, res_buf[:res_n])
				return combined, true
			}
		}
	}

	sub_info := [1]Inference_Info{
		{
			type_param     = placeholder,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const_param,
			implied_arity  = -1,
		},
	}
	sub_info[0].candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
	sub_info[0].contra_candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
	defer {
		delete(sub_info[0].candidates)
		delete(sub_info[0].contra_candidates)
	}

	_infer_types_entry(c, sub_info[:], src_prop_type, template_type, u16(Inference_Priority.Direct), false)
	if !_info_has_candidates(&sub_info[0]) {
		return ct.TYPE_NONE, false
	}
	res := _resolve_inference_info(c, &sub_info[0], nil, sub_info[:])
	if res == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	if is_const_param {
		return ct.get_regular_type(&c.store, res), true
	}
	return widen_fresh_type(c, res), true
}

// =============================================================================
// Template Literal & Intrinsic String Mapping Inference
// =============================================================================

@(private = "file")
_infer_to_template_literal :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	ttpl := ct.store_template_literal(&c.store, target)
	if ttpl == nil || len(ttpl.texts) == 0 {
		return
	}
	t_texts, e1 := make([]string, len(ttpl.texts), c.heap_alloc)
	t_types, e2 := make([]ct.Type_Id, len(ttpl.types), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
		return
	}
	defer {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
	}
	copy(t_texts, ttpl.texts)
	copy(t_types, ttpl.types)

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// Case A: Source is a concrete String_Literal (e.g. `"users/42"` against `` `${A}/${B}` ``,
	// or `"onClick"` against `` `on${Capitalize<E>}` ``)!
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		text := lit.raw_text
		prefix := t_texts[0]
		suffix := t_texts[len(t_texts) - 1]
		if !strings.has_prefix(text, prefix) || !strings.has_suffix(text, suffix) {
			return
		}
		if len(text) < len(prefix) + len(suffix) {
			return
		}
		pos := len(prefix)
		end := len(text) - len(suffix)
		n_holes := len(t_types)

		for i in 0 ..< n_holes {
			piece := ""
			if i == n_holes - 1 {
				piece = text[pos:end]
				pos = end
			} else {
				sep := t_texts[i + 1]
				if len(sep) > 0 {
					idx := strings.index(text[pos:end], sep)
					if idx < 0 {
						return
					}
					piece = text[pos : pos + idx]
					pos += idx + len(sep)
				} else {
					if h_lit := ct.store_literal(&c.store, t_types[i]); h_lit != nil && h_lit.kind == .String {
						if !strings.has_prefix(text[pos:end], h_lit.raw_text) {
							return
						}
						piece = h_lit.raw_text
						pos += len(h_lit.raw_text)
					} else {
						if pos >= end {
							return
						}
						_, r_len := utf8.decode_rune_in_string(text[pos:end])
						if r_len <= 0 {
							r_len = 1
						}
						piece = text[pos : pos + r_len]
						pos += r_len
					}
				}
			}
			piece_t := _convert_template_piece_for_target(c, piece, t_types[i], state.infos)
			_infer_from_types(c, state, piece_t, t_types[i])
		}
		return
	}

	// Case B: Source is also a Template_Literal with matching static segments.
	if ct.store_kind(&c.store, source) == .Template_Literal {
		stpl := ct.store_template_literal(&c.store, source)
		if stpl != nil && len(stpl.texts) == len(t_texts) && len(stpl.types) == len(t_types) {
			if !strings.has_prefix(stpl.texts[0], t_texts[0]) ||
				!strings.has_suffix(stpl.texts[len(stpl.texts) - 1], t_texts[len(t_texts) - 1]) {
				return
			}
			for i in 1 ..< len(t_texts) - 1 {
				if stpl.texts[i] != t_texts[i] {
					return
				}
			}
			s_types, st_err := make([]ct.Type_Id, len(stpl.types), c.heap_alloc)
			if st_err != nil {
				return
			}
			defer delete(s_types, c.heap_alloc)
			copy(s_types, stpl.types)
			for i in 0 ..< len(t_types) {
				_infer_from_types(c, state, s_types[i], t_types[i])
			}
		}
	}
}

// Convert a matched template substring into a number/boolean/bigint literal when inferring
// to a type parameter constrained to `number`/`boolean`/`bigint`, else string literal.
@(private = "file", require_results)
_convert_template_piece_for_target :: proc(
	c: ^Checker,
	piece: string,
	hole: ct.Type_Id,
	infos: []Inference_Info,
) -> ct.Type_Id {
	if info := _find_inference_info(infos, hole); info != nil {
		if con := get_type_param_constraint(c, info.type_param); con != ct.TYPE_NONE {
			cf := ct.store_flags(&c.store, con)
			if (.String not_in cf) {
				if (cf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
					if v, ok := _parse_ts_number_str(piece); ok {
						nl, _ := ct.make_number_literal(&c.store, v)
						return nl
					}
				} else if (cf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
					if piece == "true" {
						return ct.TYPE_TRUE
					}
					if piece == "false" {
						return ct.TYPE_FALSE
					}
				} else if (cf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
					if _is_ts_bigint_str(piece) {
						atom := intern_str(c, piece)
						bl, _ := ct.make_bigint_literal(&c.store, atom, piece)
						return bl
					}
				}
			}
		}
	}
	atom := intern_str(c, piece)
	sl, _ := ct.make_string_literal(&c.store, atom, piece)
	return sl
}

// Invert intrinsic `Capitalize<E>`, `Uncapitalize<E>`, `Uppercase<E>`, `Lowercase<E>`
// during template/string literal inference where unambiguous!
@(private = "file")
_infer_to_string_mapping :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	sm := ct.store_string_mapping(&c.store, target)
	if sm == nil {
		return
	}
	kind := sm.kind
	inner := sm.target

	// Matching two String_Mappings of the same kind (e.g. `Capitalize<S>` -> `Capitalize<T>`).
	if ct.store_kind(&c.store, source) == .String_Mapping {
		if ssm := ct.store_string_mapping(&c.store, source); ssm != nil && ssm.kind == kind {
			_infer_from_types(c, state, ssm.target, inner)
			return
		}
	}

	// Concrete string literal inversion (e.g. `"Click"` against `Capitalize<E>` -> `E = "click"`).
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		piece := lit.raw_text
		// Verify `piece` is actually in the image of `kind`!
		if transform_string_by_mapping(c, kind, piece) != piece {
			return
		}
		inverted := piece
		switch kind {
		case .Capitalize:
			inverted = transform_string_by_mapping(c, .Uncapitalize, piece)
		case .Uppercase:
			inverted = transform_string_by_mapping(c, .Lowercase, piece)
		case .Uncapitalize, .Lowercase:
			inverted = piece
		}
		atom := intern_str(c, inverted)
		inv_lit, _ := ct.make_string_literal(&c.store, atom, inverted)
		_infer_from_types(c, state, inv_lit, inner)
	}
}

// =============================================================================
// Variadic Tuple Inference
// =============================================================================

@(private = "file")
_infer_to_tuple :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	tt := ct.store_tuple(&c.store, target)
	if tt == nil {
		return
	}
	t_len := len(tt.elem_types)
	t_elems, e1 := make([]ct.Type_Id, t_len, c.heap_alloc)
	t_flags, e2 := make([]ct.Tuple_Elem_Flags, t_len, c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
		return
	}
	defer {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
	}
	copy(t_elems, tt.elem_types)
	copy(t_flags, tt.elem_flags)

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// Source is Array<S> against single variadic `[...T]` or rest `[...T[]]`.
	if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
		if t_len == 1 {
			if .Variadic in t_flags[0] {
				_infer_from_types(c, state, source, t_elems[0])
				return
			}
			if .Rest in t_flags[0] {
				_infer_from_types(c, state, s_el, t_elems[0])
				return
			}
		}
		return
	}

	if ct.store_kind(&c.store, source) != .Tuple {
		return
	}
	st := ct.store_tuple(&c.store, source)
	if st == nil {
		return
	}
	s_len := len(st.elem_types)
	s_ro := st.is_readonly
	s_elems, se1 := make([]ct.Type_Id, s_len, c.heap_alloc)
	s_flags, se2 := make([]ct.Tuple_Elem_Flags, s_len, c.heap_alloc)
	if se1 != nil || se2 != nil {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		return
	}
	defer {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
	}
	copy(s_elems, st.elem_types)
	copy(s_flags, st.elem_flags)

	// Locate first and last non-fixed (Rest/Variadic) indices in target.
	start_fixed := 0
	for start_fixed < t_len && (.Rest not_in t_flags[start_fixed]) && (.Variadic not_in t_flags[start_fixed]) {
		start_fixed += 1
	}
	end_fixed := 0
	for end_fixed < t_len - start_fixed &&
		(.Rest not_in t_flags[t_len - 1 - end_fixed]) &&
		(.Variadic not_in t_flags[t_len - 1 - end_fixed]) {
		end_fixed += 1
	}

	// Case 1: Fixed target tuple (no rest/variadic elements).
	if start_fixed == t_len {
		n := min(s_len, t_len)
		for i in 0 ..< n {
			_infer_from_types(c, state, s_elems[i], t_elems[i])
		}
		return
	}

	// Infer leading fixed prefix.
	pre_n := min(start_fixed, s_len)
	for i in 0 ..< pre_n {
		_infer_from_types(c, state, s_elems[i], t_elems[i])
	}

	// Infer trailing fixed suffix.
	if s_len >= start_fixed + end_fixed {
		for j in 0 ..< end_fixed {
			si := s_len - end_fixed + j
			ti := t_len - end_fixed + j
			_infer_from_types(c, state, s_elems[si], t_elems[ti])
		}
	}

	mid_start := min(start_fixed, s_len)
	mid_end := min(s_len, max(mid_start, s_len - end_fixed))
	mid_count := t_len - start_fixed - end_fixed

	// Case 2: Single variadic/rest element in middle (`[...T]`, `[A, ...T]`, `[...T, Z]`, `[A, ...T, Z]`).
	if mid_count == 1 {
		mid_t := t_elems[start_fixed]
		mid_f := t_flags[start_fixed]
		if .Variadic in mid_f {
			save_p := state.priority
			if end_fixed > 0 && (.Optional in t_flags[t_len - 1]) {
				state.priority |= u16(Inference_Priority.Speculative_Tuple)
			}
			if mid_end - mid_start == 1 && (.Variadic in s_flags[mid_start]) {
				_infer_from_types(c, state, s_elems[mid_start], mid_t)
			} else {
				slice_tup := eval_tuple_type(c, s_elems[mid_start:mid_end], s_flags[mid_start:mid_end], nil, s_ro)
				_infer_from_types(c, state, slice_tup, mid_t)
			}
			state.priority = save_p
		} else if .Rest in mid_f {
			if mid_end > mid_start {
				u, _ := ct.make_union(&c.store, s_elems[mid_start:mid_end])
				_infer_from_types(c, state, u, mid_t)
			}
		}
		return
	}

	// Case 3: Two adjacent variadic elements `[...T, ...U]` where T has a known fixed-tuple constraint arity.
	if mid_count == 2 && (.Variadic in t_flags[start_fixed]) && (.Variadic in t_flags[start_fixed + 1]) {
		if t_info := _find_inference_info(state.infos, t_elems[start_fixed]); t_info != nil {
			arity := t_info.implied_arity
			if arity < 0 {
				if con := get_type_param_constraint(c, t_info.type_param); con != ct.TYPE_NONE && ct.store_kind(&c.store, con) == .Tuple {
					if ctup := ct.store_tuple(&c.store, con); ctup != nil &&
						(.Rest not_in ctup.combined_flags) && (.Variadic not_in ctup.combined_flags) {
						arity = int(ctup.fixed_length)
					}
				}
			}
			if arity >= 0 && mid_start + arity <= mid_end {
				split := mid_start + arity
				left_tup := eval_tuple_type(c, s_elems[mid_start:split], s_flags[mid_start:split], nil, s_ro)
				right_tup := eval_tuple_type(c, s_elems[split:mid_end], s_flags[split:mid_end], nil, s_ro)
				_infer_from_types(c, state, left_tup, t_elems[start_fixed])
				_infer_from_types(c, state, right_tup, t_elems[start_fixed + 1])
			}
		}
	}
}

// =============================================================================
// Conditional & Object / Signature / Variance-Aware Type_Reference Inference
// =============================================================================

@(private = "file")
_infer_to_conditional_type :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	if ct.store_kind(&c.store, source) == .Conditional {
		sc := ct.store_conditional(&c.store, source)
		tc := ct.store_conditional(&c.store, target)
		if sc != nil && tc != nil {
			s_cond := sc^
			t_cond := tc^
			s_check := instantiate_type(c, s_cond.check_type, s_cond.mapper)
			t_check := instantiate_type(c, t_cond.check_type, t_cond.mapper)
			s_ext := instantiate_type(c, s_cond.extends_type, s_cond.mapper)
			t_ext := instantiate_type(c, t_cond.extends_type, t_cond.mapper)
			_infer_from_types(c, state, s_check, t_check)
			_infer_from_types(c, state, s_ext, t_ext)
			_infer_from_types(c, state, get_conditional_true_type(c, source), get_conditional_true_type(c, target))
			_infer_from_types(c, state, get_conditional_false_type(c, source), get_conditional_false_type(c, target))
			return
		}
	}

	t_true := get_conditional_true_type(c, target)
	t_false := get_conditional_false_type(c, target)
	save_p := state.priority
	if state.contravariant {
		state.priority |= u16(Inference_Priority.Contravariant_Conditional)
	}
	if t_true != ct.TYPE_NONE {
		_infer_from_types(c, state, source, t_true)
	}
	if t_false != ct.TYPE_NONE {
		_infer_from_types(c, state, source, t_false)
	}
	state.priority = save_p
}

@(private = "file", require_results)
_has_uninstantiated_base_or_implements_decl :: proc(
	c: ^Checker,
	start_obj: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
) -> bool {
	sh := ct.store_header(&c.store, start_obj)
	if sh == nil || sh.kind != .Object {
		return false
	}
	start_decl := start_obj
	if .Reference in sh.object_flags {
		if sobj := ct.store_object(&c.store, start_obj); sobj != nil && sobj.target != ct.TYPE_NONE {
			start_decl = sobj.target
		} else {
			return false
		}
	} else if sh.symbol == binder.SYMBOL_ID_NONE {
		return false
	}

	queue: [16]ct.Type_Id = ---
	q_head := 0
	q_tail := 1
	queue[0] = start_decl

	for q_head < q_tail {
		cur := queue[q_head]
		q_head += 1

		ch := ct.store_header(&c.store, cur)
		if ch == nil || ch.kind != .Object {
			continue
		}
		if (.Members_Resolved not_in ch.object_flags) && ch.symbol != binder.SYMBOL_ID_NONE {
			ensure_object_members_resolved(c, cur)
		}
		bobj := ct.store_object(&c.store, cur)
		if bobj != nil {
			bases := ct.object_base_types(&c.store, bobj)
			n_bases := len(bases)
			for bi in 0 ..< n_bases {
				raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, cur))[bi]
				if raw_b == ct.TYPE_NONE {
					continue
				}
				bh := ct.store_header(&c.store, raw_b)
				if bh == nil || bh.kind != .Object {
					continue
				}
				next_decl := raw_b
				if .Reference in bh.object_flags {
					if bo := ct.store_object(&c.store, raw_b); bo != nil && bo.target != ct.TYPE_NONE {
						next_decl = bo.target
					}
				}
				if next_decl == want_target && want_target != ct.TYPE_NONE {
					return true
				}
				if want_can != binder.SYMBOL_ID_NONE {
					nh := ct.store_header(&c.store, next_decl)
					if nh != nil && nh.symbol != binder.SYMBOL_ID_NONE &&
						binder.get_canonical_symbol(c.pb, nh.symbol) == want_can {
						return true
					}
				}
				if q_tail < len(queue) {
					seen := false
					for qi in 0 ..< q_tail {
						if queue[qi] == next_decl {
							seen = true
							break
						}
					}
					if !seen {
						queue[q_tail] = next_decl
						q_tail += 1
					}
				}
			}
		}

		// Also inspect `implements` clauses for classes (`class Impl<T> implements Iface<T>`).
		ch_now := ct.store_header(&c.store, cur)
		if ch_now != nil && (.Class in ch_now.object_flags) && ch_now.symbol != binder.SYMBOL_ID_NONE {
			cls_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, ch_now.symbol))
			if cls_sym != nil && binder.symbol_has_decls(cls_sym) {
				decl_it := binder.symbol_decl_iter(c.pb, cls_sym)
				for ref in binder.symbol_decl_next(&decl_it) {
					f := binder.get_file(c.pb, ref.file)
					if f == nil || int(ref.node) >= len(f.nodes) {
						continue
					}
					cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
					if !is_cls || cls == nil || len(cls.implements) == 0 {
						continue
					}
					for impl in cls.implements {
						if impl == nil {
							continue
						}
						impl_sym, ok := _resolve_type_name(c, ref.file, impl.id, impl.expression)
						if !ok || impl_sym == binder.SYMBOL_ID_NONE {
							continue
						}
						if resolved, r_ok := _resolve_alias(c, impl_sym); r_ok {
							impl_sym = resolved
						}
						impl_can := binder.get_canonical_symbol(c.pb, impl_sym)
						if want_can != binder.SYMBOL_ID_NONE && impl_can == want_can {
							return true
						}
						impl_decl := get_declared_type_of_symbol(c, impl_sym)
						if impl_decl == ct.TYPE_NONE || impl_decl == ct.TYPE_ERROR {
							continue
						}
						if impl_decl == want_target && want_target != ct.TYPE_NONE {
							return true
						}
						if q_tail < len(queue) {
							seen := false
							for qi in 0 ..< q_tail {
								if queue[qi] == impl_decl {
									seen = true
									break
								}
							}
							if !seen {
								queue[q_tail] = impl_decl
								q_tail += 1
							}
						}
					}
				}
			}
		}
	}
	return false
}

// Resolve a single `implements` clause silently (no diagnostics) with stack-backed type-arg buffer.
@(private = "file", require_results)
_resolve_implements_for_infer :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	impl: ^ast.Ts_Class_Implements,
) -> ct.Type_Id {
	if impl == nil {
		return ct.TYPE_NONE
	}
	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	sym_id, ok := _resolve_type_name(c, file_id, impl.id, impl.expression)
	if !ok || sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	base_t := get_declared_type_of_symbol(c, sym_id)
	if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	if base_obj := ct.store_object(&c.store, base_t); base_obj != nil {
		base_tparams := ct.object_type_params(&c.store, base_obj)
		if len(base_tparams) > 0 {
			tp_stack: [8]ct.Type_Id = ---
			tp_copy, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
			if len(tp_copy) != len(base_tparams) {
				return ct.TYPE_NONE
			}
			defer if tp_heap {
				delete(tp_copy, c.heap_alloc)
			}

			args_stack: [8]ct.Type_Id = ---
			args, args_heap, ta_ok := _resolve_and_check_type_args_buf(
				c,
				file_id,
				impl.span,
				tp_copy,
				impl.type_arguments,
				args_stack[:],
			)
			defer if args_heap {
				delete(args, c.heap_alloc)
			}
			if !ta_ok {
				return ct.TYPE_NONE
			}
			inst, _ := ct.make_type_reference(&c.store, base_t, args)
			return inst
		}
	}
	return base_t
}

// Walk `start_obj`'s instantiated `extends` and `implements` chain to find an instantiation
// matching `(want_target, want_can)` with `want_arg_count` type arguments.
@(private = "file", require_results)
_find_instantiated_base_or_implements :: proc(
	c: ^Checker,
	start_obj: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
	want_arg_count: int,
) -> ct.Type_Id {
	if (want_target == ct.TYPE_NONE && want_can == binder.SYMBOL_ID_NONE) ||
		!_has_uninstantiated_base_or_implements_decl(c, start_obj, want_target, want_can) {
		return ct.TYPE_NONE
	}

	queue: [16]ct.Type_Id = ---
	q_head := 0
	q_tail := 1
	queue[0] = start_obj

	for q_head < q_tail {
		cur := queue[q_head]
		q_head += 1

		ch := ct.store_header(&c.store, cur)
		if ch == nil || ch.kind != .Object {
			continue
		}
		base_owner := cur
		ref_mapper := ct.MAPPER_ID_NONE
		if .Reference in ch.object_flags {
			if cobj := ct.store_object(&c.store, cur); cobj != nil && cobj.target != ct.TYPE_NONE {
				base_owner = cobj.target
				ensure_object_members_resolved(c, base_owner)
				ref_mapper = _build_base_ref_mapper(c, cur, base_owner)
			} else {
				continue
			}
		} else if ch.symbol != binder.SYMBOL_ID_NONE {
			ensure_object_members_resolved(c, base_owner)
		} else {
			continue
		}

		// 1. Walk `extends` base types.
		if bobj := ct.store_object(&c.store, base_owner); bobj != nil {
			n_bases := len(ct.object_base_types(&c.store, bobj))
			for bi in 0 ..< n_bases {
				raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, base_owner))[bi]
				if raw_b == ct.TYPE_NONE || raw_b == cur {
					continue
				}
				inst_b := instantiate_type(c, raw_b, ref_mapper) if ref_mapper != ct.MAPPER_ID_NONE else raw_b
				if inst_b == ct.TYPE_NONE || inst_b == start_obj {
					continue
				}
				if _matches_nominal_with_arity(c, inst_b, want_target, want_can, want_arg_count) {
					return inst_b
				}
				if q_tail < len(queue) {
					seen := false
					for qi in 0 ..< q_tail {
						if queue[qi] == inst_b {
							seen = true
							break
						}
					}
					if !seen {
						queue[q_tail] = inst_b
						q_tail += 1
					}
				}
			}
		}

		// 2. Walk class `implements` clauses (`class Impl<DB, TB, O> implements SelectQueryBuilder<DB, TB, O>`).
		boh := ct.store_header(&c.store, base_owner)
		if boh != nil && (.Class in boh.object_flags) && boh.symbol != binder.SYMBOL_ID_NONE {
			cls_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, boh.symbol))
			if cls_sym != nil && binder.symbol_has_decls(cls_sym) {
				decl_it := binder.symbol_decl_iter(c.pb, cls_sym)
				for ref in binder.symbol_decl_next(&decl_it) {
					f := binder.get_file(c.pb, ref.file)
					if f == nil || int(ref.node) >= len(f.nodes) {
						continue
					}
					cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
					if !is_cls || cls == nil || len(cls.implements) == 0 {
						continue
					}
					for impl in cls.implements {
						raw_impl := _resolve_implements_for_infer(c, ref.file, impl)
						if raw_impl == ct.TYPE_NONE || raw_impl == cur {
							continue
						}
						inst_impl := instantiate_type(c, raw_impl, ref_mapper) if ref_mapper != ct.MAPPER_ID_NONE else raw_impl
						if inst_impl == ct.TYPE_NONE || inst_impl == start_obj {
							continue
						}
						if _matches_nominal_with_arity(c, inst_impl, want_target, want_can, want_arg_count) {
							return inst_impl
						}
						if q_tail < len(queue) {
							seen := false
							for qi in 0 ..< q_tail {
								if queue[qi] == inst_impl {
									seen = true
									break
								}
							}
							if !seen {
								queue[q_tail] = inst_impl
								q_tail += 1
							}
						}
					}
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_matches_nominal_with_arity :: proc(
	c: ^Checker,
	cand: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
	want_arg_count: int,
) -> bool {
	bh := ct.store_header(&c.store, cand)
	if bh == nil || bh.kind != .Object {
		return false
	}
	ib_obj := ct.store_object(&c.store, cand)
	if ib_obj == nil {
		return false
	}
	ib_sym := bh.symbol
	if ib_sym == binder.SYMBOL_ID_NONE && ib_obj.target != ct.TYPE_NONE {
		if ibth := ct.store_header(&c.store, ib_obj.target); ibth != nil {
			ib_sym = ibth.symbol
		}
	}
	ib_can := binder.get_canonical_symbol(c.pb, ib_sym) if ib_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE
	matches := (ib_obj.target != ct.TYPE_NONE && ib_obj.target == want_target) ||
		(ib_obj.target == ct.TYPE_NONE && want_target != ct.TYPE_NONE && cand == want_target) ||
		(ib_can != binder.SYMBOL_ID_NONE && ib_can == want_can)
	if !matches {
		return false
	}
	b_raw_args := ct.object_type_args(&c.store, ib_obj)
	if len(b_raw_args) == 0 && ib_obj.target == ct.TYPE_NONE {
		b_raw_args = ct.object_type_params(&c.store, ib_obj)
	}
	return len(b_raw_args) == want_arg_count
}

@(private = "file")
_infer_to_object :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return
	}
	source_kind := sh.kind

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// 1. Generic Type_Reference & raw generic shell matching (`Foo<S...>` vs `Foo<T...>`,
	//    including raw declared class/interface shells from `new GenericClass(...)` whose
	//    constructor `sig.return_type` carries params in `object_type_params` rather than
	//    `.Reference` `object_type_args`, AND bidirectional `extends`/`implements` chains)
	//    respecting variance BEFORE forcing `ensure_object_members_resolved`!
	if source_kind == .Object {
		sobj := ct.store_object(&c.store, source)
		tobj := ct.store_object(&c.store, target)
		t_is_ref := .Reference in th.object_flags
		t_type_args := ct.object_type_args(&c.store, tobj) if t_is_ref else ct.object_type_params(&c.store, tobj)
		if sobj != nil && tobj != nil && len(t_type_args) > 0 {
			t_target := tobj.target if t_is_ref else target
			t_type_args_len := len(t_type_args)
			t_sym := th.symbol
			if t_sym == binder.SYMBOL_ID_NONE && t_target != ct.TYPE_NONE {
				if tth := ct.store_header(&c.store, t_target); tth != nil {
					t_sym = tth.symbol
				}
			}
			t_can := binder.get_canonical_symbol(c.pb, t_sym) if t_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE

			s_is_ref := .Reference in sh.object_flags
			s_target := sobj.target if s_is_ref else (source if sh.symbol != binder.SYMBOL_ID_NONE else ct.TYPE_NONE)
			s_sym := sh.symbol
			if s_sym == binder.SYMBOL_ID_NONE && sobj.target != ct.TYPE_NONE {
				if sth := ct.store_header(&c.store, sobj.target); sth != nil {
					s_sym = sth.symbol
				}
			}
			s_can := binder.get_canonical_symbol(c.pb, s_sym) if s_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE

			same_decl := (sobj.target != ct.TYPE_NONE && sobj.target == t_target) ||
				(sobj.target == ct.TYPE_NONE && t_target != ct.TYPE_NONE && source == t_target) ||
				(s_can != binder.SYMBOL_ID_NONE && s_can == t_can)

			s_raw_args := ct.object_type_args(&c.store, sobj)
			if len(s_raw_args) == 0 && sobj.target == ct.TYPE_NONE {
				if s_tps := ct.object_type_params(&c.store, sobj); len(s_tps) > 0 {
					s_raw_args = s_tps
				}
			}

			if same_decl && len(s_raw_args) == t_type_args_len {
				_infer_matching_nominal_type_args(c, state, s_raw_args, t_type_args, t_sym)
				return
			}

			// Walk `source`'s `extends`/`implements` chain to find `target` (`Sub<A> -> Super<T>`).
			if !same_decl {
				// `PromiseLike<S>` <-> `Promise<T>`: `interface Promise<T>` in `lib.es5.d.ts` does not
				// nominally `extends PromiseLike<T>`, so match their single type argument directly
				// (essential for `await Promise.all(...)` Pass 0 contextual return inference!).
				if c.global_promise_sym != binder.SYMBOL_ID_NONE && c.global_promise_like_sym != binder.SYMBOL_ID_NONE &&
					len(s_raw_args) == 1 && t_type_args_len == 1 &&
					((s_sym == c.global_promise_like_sym && t_sym == c.global_promise_sym) ||
						(s_sym == c.global_promise_sym && t_sym == c.global_promise_like_sym)) {
					_infer_from_types(c, state, s_raw_args[0], t_type_args[0])
					return
				}
				// Fast-skip `PromiseLike<X>` -> unrelated target that is neither `Promise`/`PromiseLike`
				// nor has a `then` property (avoids walking base chains and all target members on async returns).
				if c.global_promise_like_sym != binder.SYMBOL_ID_NONE &&
					s_sym == c.global_promise_like_sym &&
					t_sym != c.global_promise_sym && t_sym != c.global_promise_like_sym {
					t_base_owner, _ := _obj_shape_owner(c, target)
					if tb_obj := ct.store_object(&c.store, t_base_owner); tb_obj != nil &&
						len(ct.object_call_sigs(&c.store, tb_obj)) == 0 &&
						len(ct.object_construct_sigs(&c.store, tb_obj)) == 0 &&
						len(ct.object_index_infos(&c.store, tb_obj)) == 0 {
						if _, has_then := ct.object_find_prop(&c.store, tb_obj, c.atom_then); !has_then {
							return
						}
					}
				}
				if inst_b := _find_instantiated_base_or_implements(c, source, t_target, t_can, t_type_args_len); inst_b != ct.TYPE_NONE {
					if ib_obj := ct.store_object(&c.store, inst_b); ib_obj != nil {
						ib_args := ct.object_type_args(&c.store, ib_obj)
						if len(ib_args) == 0 && ib_obj.target == ct.TYPE_NONE {
							ib_args = ct.object_type_params(&c.store, ib_obj)
						}
						if len(ib_args) == t_type_args_len {
							_infer_matching_nominal_type_args(c, state, ib_args, t_type_args, t_sym)
							return
						}
					}
					_infer_from_types(c, state, inst_b, target)
					return
				}
				// Walk `target`'s `extends`/`implements` chain to find `source` (Pass 0 return-type
				// inference `SuperInterface<DB, TB, O> -> ImplClass<DB', TB', O'>`, e.g.
				// `return new SelectQueryBuilderImpl(props)` against `SelectQueryBuilder<DB, TB, O>`!).
				if len(s_raw_args) > 0 {
					if inst_t_base := _find_instantiated_base_or_implements(c, target, s_target, s_can, len(s_raw_args)); inst_t_base != ct.TYPE_NONE &&
						could_contain_type_variables(c, inst_t_base) {
						if it_obj := ct.store_object(&c.store, inst_t_base); it_obj != nil {
							it_args := ct.object_type_args(&c.store, it_obj)
							if len(it_args) == 0 && it_obj.target == ct.TYPE_NONE {
								it_args = ct.object_type_params(&c.store, it_obj)
							}
							if len(it_args) == len(s_raw_args) {
								_infer_matching_nominal_type_args(c, state, s_raw_args, it_args, s_sym)
								return
							}
						}
						_infer_from_types(c, state, source, inst_t_base)
						return
					}
				}
			}
		}
	}

	if !could_contain_type_variables(c, target) {
		return
	}
	t_owner, t_lazy := _obj_shape_owner(c, target)
	if !t_lazy && !could_contain_type_variables(c, target) {
		return
	}
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return
	}

	s_owner := source
	s_lazy := false
	if source_kind == .Object {
		s_owner, s_lazy = _obj_shape_owner(c, source)
		// Fast-skip `PromiseLike<X>` -> unrelated anonymous/concrete target with no `then`, call/construct, or index sigs.
		if c.global_promise_like_sym != binder.SYMBOL_ID_NONE {
			s_oh := ct.store_header(&c.store, s_owner)
			t_oh := ct.store_header(&c.store, t_owner)
			if s_oh != nil && s_oh.symbol == c.global_promise_like_sym &&
				(t_oh == nil || (t_oh.symbol != c.global_promise_sym && t_oh.symbol != c.global_promise_like_sym)) &&
				len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_construct_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_index_infos(&c.store, tobj)) == 0 {
				if _, has_then := ct.object_find_prop(&c.store, tobj, c.atom_then); !has_then {
					return
				}
			}
		}
		// Match tsgo `typesDefinitelyUnrelated` (inference.go:715): skip structural inference
		// between object types with disjoint discriminant properties (e.g. `{ kind: 'b', data: [1, 2] }`
		// vs `{ kind: 'a', data: T }` in a discriminated union target!).
		if sobj_d := ct.store_object(&c.store, s_owner); sobj_d != nil &&
			ct.are_object_props_discriminant_disjoint(&c.store, sobj_d, tobj, true) {
			return
		}
	}
	t_ref_mapper := ct.MAPPER_ID_NONE
	s_ref_mapper := ct.MAPPER_ID_NONE

	// 2. Call signatures (`(x: S) => R1` vs `(x: T) => R2`, contravariant in parameters, covariant in return/predicate!).
	t_call_n := len(ct.object_call_sigs(&c.store, tobj))
	if t_call_n > 0 {
		if s_lazy {
			s_call_n := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner)))
			if s_call_n > 0 {
				for i in 0 ..< t_call_n {
					raw_t_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, false, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(s_call_n - t_call_n + i, 0)
					raw_s_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[s_idx]
					s_sig_id := _instantiate_ref_sig(c, source, s_owner, raw_s_sig, false, &s_ref_mapper)
					_infer_from_signature(c, state, s_sig_id, t_sig_id)
				}
			}
		} else {
			sbuf: _Sig_Buf
			defer _sig_buf_destroy(&sbuf)
			_collect_signatures_buf(c, source, false, &sbuf)
			s_sigs := _sig_buf_slice(&sbuf)
			if len(s_sigs) > 0 {
				for i in 0 ..< t_call_n {
					raw_t_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, false, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(len(s_sigs) - t_call_n + i, 0)
					_infer_from_signature(c, state, s_sigs[s_idx], t_sig_id)
				}
			}
		}
	}

	// 3. Construct signatures (`new (...args: S) => R1` vs `new (...args: T) => R2`).
	// For an intersection of constructors (e.g. stacked mixins `MixinCtor & BaseCtor`),
	// collect construct signatures from the outermost/first constructible constituent so
	// `InstanceType<MixinCtor & BaseCtor>` preserves the outer mixin's added members
	// rather than falling back to the innermost base class signature!
	t_ctor_n := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner)))
	if t_ctor_n > 0 {
		if s_lazy {
			s_ctor_n := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner)))
			if s_ctor_n > 0 {
				for i in 0 ..< t_ctor_n {
					raw_t_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, true, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(s_ctor_n - t_ctor_n + i, 0)
					raw_s_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[s_idx]
					s_sig_id := _instantiate_ref_sig(c, source, s_owner, raw_s_sig, true, &s_ref_mapper)
					_infer_from_signature(c, state, s_sig_id, t_sig_id)
				}
			}
		} else {
			sbuf: _Sig_Buf
			defer _sig_buf_destroy(&sbuf)
			if source_kind == .Intersection {
				_ = _collect_first_intersection_construct_sigs(c, source, &sbuf)
			} else {
				_collect_signatures_buf(c, source, true, &sbuf)
			}
			s_sigs := _sig_buf_slice(&sbuf)
			if len(s_sigs) > 0 {
				for i in 0 ..< t_ctor_n {
					raw_t_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, true, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(len(s_sigs) - t_ctor_n + i, 0)
					_infer_from_signature(c, state, s_sigs[s_idx], t_sig_id)
				}
			}
		}
	}

	// 4. Structural properties (lazily resolve ONLY properties present on BOTH source and target,
	//    and iterate over the smaller property set when `source` is a concrete/ref object!).
	t_prop_n := len(ct.object_props(&c.store, ct.store_object(&c.store, t_owner)))
	if t_prop_n > 0 {
		s_prop_n := len(ct.object_props(&c.store, ct.store_object(&c.store, s_owner))) if source_kind == .Object else -1
		if source_kind == .Object && s_prop_n >= 0 && t_prop_n > 8 && s_prop_n < t_prop_n && !is_global_this_type(c, s_owner) {
			for i in 0 ..< s_prop_n {
				sp_shape := ct.object_props(&c.store, ct.store_object(&c.store, s_owner))[i]
				tp_ptr, has_t := ct.object_find_prop(&c.store, ct.store_object(&c.store, t_owner), sp_shape.name)
				if !has_t {
					continue
				}
				tp := tp_ptr^
				if t_lazy {
					if inst_tp, ok := get_instantiated_property_of_ref(c, target, sp_shape.name); ok {
						tp = inst_tp
					}
				}
				sp := sp_shape
				if s_lazy {
					if inst_sp, ok := get_instantiated_property_of_ref(c, source, sp_shape.name); ok {
						sp = inst_sp
					}
				}
				s_pt := sp.type_id
				t_pt := tp.type_id
				if .Optional in sp.flags {
					s_pt = _strip_undefined_for_infer(c, s_pt)
				}
				if .Optional in tp.flags {
					t_pt = _strip_undefined_for_infer(c, t_pt)
				}
				_infer_from_types(c, state, s_pt, t_pt)
			}
		} else {
			for i in 0 ..< t_prop_n {
				tp_shape := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
				sp: ct.Prop_Info
				found: bool
				if s_lazy {
					if _, has_s_shape := ct.object_find_prop(&c.store, ct.store_object(&c.store, s_owner), tp_shape.name); has_s_shape {
						sp, found = get_instantiated_property_of_ref(c, source, tp_shape.name)
					} else if t_prop_n <= 8 {
						// Preserve `Function` / `Object` fallback (e.g. `{ toString(): T }`) without penalizing giant targets.
						sp, found = get_property_of_type(c, source, tp_shape.name)
					}
				} else {
					sp, found = get_property_of_type(c, source, tp_shape.name)
				}
				if !found {
					continue
				}
				tp := tp_shape
				if t_lazy {
					if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
						tp = inst_tp
					}
				}
				s_pt := sp.type_id
				t_pt := tp.type_id
				if .Optional in sp.flags {
					s_pt = _strip_undefined_for_infer(c, s_pt)
				}
				if .Optional in tp.flags {
					t_pt = _strip_undefined_for_infer(c, t_pt)
				}
				_infer_from_types(c, state, s_pt, t_pt)
			}
		}
	}

	// 5. Index signatures (`{ [k: string]: T }` against `{ a: number; b: string }`,
	//    `Partial<Record<K, V>>`, lazy `.Mapped`, or `{ [k: string]: S }`).
	t_idx_n := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner)))
	for i in 0 ..< t_idx_n {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
		if t_lazy {
			if t_ref_mapper == ct.MAPPER_ID_NONE {
				t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
			}
			if t_ref_mapper != ct.MAPPER_ID_NONE {
				t_idx.key_type = instantiate_type(c, t_idx.key_type, t_ref_mapper)
				t_idx.value_type = instantiate_type(c, t_idx.value_type, t_ref_mapper)
			}
		}
		if source == ct.TYPE_ANY {
			_infer_from_types(c, state, ct.TYPE_ANY, t_idx.value_type)
		} else if s_val, has_idx := get_index_value_of_type(c, source, t_idx.key_type); has_idx {
			_infer_from_types(c, state, s_val, t_idx.value_type)
		} else if t_idx.key_type == ct.TYPE_STRING {
			// Named interfaces (e.g. `ArrayLike<T>`) have NO implicit string index signature in TS;
			// do NOT infer their properties (like `length: number`) into `{ [k: string]: T }`!
			if !_is_named_interface_object(c, s_owner) {
				_infer_object_or_mapped_props_to_string_index(c, state, source, s_owner, s_lazy, t_idx.value_type)
			}
		}
	}
}

@(private = "file", require_results)
_is_named_interface_object :: proc(c: ^Checker, obj_t: ct.Type_Id) -> bool {
	if obj_t == ct.TYPE_NONE || ct.store_kind(&c.store, obj_t) != .Object {
		return false
	}
	of := ct.store_object_flags(&c.store, obj_t)
	if .Interface in of {
		return true
	}
	if .Reference in of {
		if obj := ct.store_object(&c.store, obj_t); obj != nil && obj.target != ct.TYPE_NONE {
			return .Interface in ct.store_object_flags(&c.store, obj.target)
		}
	}
	return false
}

@(private = "file")
_infer_matching_nominal_type_args :: proc(
	c: ^Checker,
	state: ^Inference_State,
	s_raw_args, t_raw_args: []ct.Type_Id,
	t_sym: binder.Symbol_Id,
) {
	n := len(s_raw_args)
	if n == 0 || n != len(t_raw_args) {
		return
	}
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(s_raw_args, s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(t_raw_args, t_stack[:], c.heap_alloc)
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}
	if len(s_args) != n || len(t_args) != n {
		return
	}
	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return
	}
	variances := get_type_param_variances(c, t_sym, needed_mask)
	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		save_c := state.contravariant
		save_b := state.bivariant
		if i < len(variances) {
			vf := variances[i]
			if (.Unmeasurable not_in vf) && (.Unreliable not_in vf) {
				base_v := vf & VARIANCE_MASK_BASE
				if base_v == {.Contravariant} {
					state.contravariant = !state.contravariant
				} else if base_v == {} {
					state.bivariant = true
				}
			}
		}
		_infer_from_types(c, state, s_args[i], t_args[i])
		state.contravariant = save_c
		state.bivariant = save_b
	}
}

@(private = "file")
_infer_object_or_mapped_props_to_string_index :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, s_owner_in: ct.Type_Id,
	s_lazy_in: bool,
	target_val: ct.Type_Id,
) {
	src := source
	s_owner := s_owner_in
	s_lazy := s_lazy_in
	sk := ct.store_kind(&c.store, src)

	if sk == .Mapped {
		resolved := resolve_mapped_type(c, src)
		if resolved != src && resolved != ct.TYPE_NONE && resolved != ct.TYPE_ERROR {
			if s_val, has_idx := get_index_value_of_type(c, resolved, ct.TYPE_STRING); has_idx {
				_infer_from_types(c, state, s_val, target_val)
				return
			}
			src = resolved
			sk = ct.store_kind(&c.store, src)
			if sk == .Object {
				s_owner, s_lazy = _obj_shape_owner(c, src)
			}
		} else {
			// Deferred generic mapped type (e.g. `Partial<Record<K, V>>` or `Record<string, V>`):
			// infer from the mapped type's instantiated template type!
			if smd := _ensure_mapped_template_populated(c, src); smd != nil && smd.template_type != ct.TYPE_NONE {
				tmpl := instantiate_type(c, smd.template_type, smd.mapper) if smd.mapper != ct.MAPPER_ID_NONE else smd.template_type
				if smd.optional_mod == .Add && !c.opts.exact_optional_property_types {
					tmpl = _strip_undefined_for_infer(c, tmpl)
				}
				_infer_from_types(c, state, tmpl, target_val)
			}
			return
		}
	}

	if sk != .Object {
		return
	}
	sobj := ct.store_object(&c.store, s_owner)
	if sobj == nil {
		return
	}
	s_prop_n := len(ct.object_props(&c.store, sobj))
	s_idx_n := len(ct.object_index_infos(&c.store, sobj))
	if s_prop_n == 0 && s_idx_n == 0 {
		return
	}
	vals, v_err := make([dynamic]ct.Type_Id, 0, s_prop_n + s_idx_n, c.heap_alloc)
	if v_err != nil {
		return
	}
	defer delete(vals)

	for pi in 0 ..< s_prop_n {
		sp := ct.object_props(&c.store, ct.store_object(&c.store, s_owner))[pi]
		if s_lazy {
			if inst_sp, ok := get_instantiated_property_of_ref(c, src, sp.name); ok {
				sp = inst_sp
			}
		}
		pt := sp.type_id
		if (.Optional in sp.flags) && !c.opts.exact_optional_property_types {
			pt = _strip_undefined_for_infer(c, pt)
		}
		_, _ = append(&vals, pt)
	}
	s_ref_mapper := ct.MAPPER_ID_NONE
	for ii in 0 ..< s_idx_n {
		idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, s_owner))[ii]
		if s_lazy {
			if s_ref_mapper == ct.MAPPER_ID_NONE {
				s_ref_mapper = _build_base_ref_mapper(c, src, s_owner)
			}
			if s_ref_mapper != ct.MAPPER_ID_NONE {
				idx.key_type = instantiate_type(c, idx.key_type, s_ref_mapper)
				idx.value_type = instantiate_type(c, idx.value_type, s_ref_mapper)
			}
		}
		if idx.key_type == ct.TYPE_STRING || idx.key_type == ct.TYPE_NUMBER {
			_, _ = append(&vals, idx.value_type)
		}
	}
	if len(vals) > 0 {
		u, _ := ct.make_union(&c.store, vals[:])
		_infer_from_types(c, state, u, target_val)
	}
}

// Infer type arguments for generic signature `src_sig_id` against a target signature `tgt_sig`
// (params, `this`, rest, and optionally return type), validate constraints when requested,
// and return the instantiated signature id.
@(private = "package", require_results)
instantiate_generic_sig_for_target :: proc(
	c: ^Checker,
	src_sig_id: ct.Sig_Id,
	tgt_sig: ^ct.Signature,
	infer_from_return: bool,
	check_constraints: bool,
) -> (ct.Sig_Id, bool) {
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT || tgt_sig == nil {
		return src_sig_id, false
	}
	ssig := ct.store_signature(&c.store, src_sig_id)
	if ssig == nil || len(ssig.type_params) == 0 {
		return src_sig_id, true
	}
	s := ssig^
	t := tgt_sig^

	c.instantiation_depth += 1
	defer c.instantiation_depth -= 1

	tp_stack: [8]ct.Type_Id = ---
	s_tps, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
	if len(s_tps) != len(s.type_params) {
		return src_sig_id, false
	}
	defer if tp_heap {
		delete(s_tps, c.heap_alloc)
	}

	n_tp := len(s_tps)
	infos_stack: [8]Inference_Info
	infos: []Inference_Info
	infos_heap := false
	if n_tp <= len(infos_stack) {
		infos = infos_stack[:n_tp]
	} else {
		inf_buf, i_err := make([]Inference_Info, n_tp, c.heap_alloc)
		if i_err != nil {
			return src_sig_id, false
		}
		infos = inf_buf
		infos_heap = true
	}
	defer {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
		if infos_heap {
			delete(infos, c.heap_alloc)
		}
	}

	for tp, i in s_tps {
		tpd := ct.store_type_param(&c.store, tp)
		is_const := tpd != nil && tpd.is_const
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const,
			prefer_literal = is_const || _type_param_prefers_literal(c, tp),
			implied_arity  = -1,
		}
	}

	// Infer from target `this` parameter and positional parameters (target provides argument types).
	if s.this_param != ct.TYPE_NONE && t.this_param != ct.TYPE_NONE {
		_infer_types_entry(c, infos, t.this_param, s.this_param, u16(Inference_Priority.Direct), false)
	}

	_, s_fixed_total, s_unbounded := _sig_effective_arity(c, &s)
	_, t_fixed_total, t_unbounded := _sig_effective_arity(c, &t)
	param_n := t_fixed_total if s_unbounded else min(s_fixed_total, t_fixed_total)
	for i in 0 ..< param_n {
		sp_t, s_ok := _sig_param_type_at(c, &s, i)
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if s_ok && t_ok {
			_infer_types_entry(c, infos, tp_t, sp_t, u16(Inference_Priority.Direct), false)
		}
	}
	if s_unbounded && t_unbounded && len(s.params) > 0 && len(t.params) > 0 {
		s_rest := _rest_param_elem_type(c, s.params[len(s.params) - 1].type_id)
		t_rest := _rest_param_elem_type(c, t.params[len(t.params) - 1].type_id)
		_infer_types_entry(c, infos, t_rest, s_rest, u16(Inference_Priority.Direct), false)
	}

	// Also infer from target return type at lower priority so return-only type params resolve.
	if infer_from_return &&
		t.return_type != ct.TYPE_NONE &&
		t.return_type != ct.TYPE_VOID &&
		t.return_type != ct.TYPE_ANY &&
		t.return_type != ct.TYPE_UNKNOWN &&
		t.return_type != ct.TYPE_ERROR &&
		s.return_type != ct.TYPE_NONE {
		_infer_types_entry(c, infos, t.return_type, s.return_type, u16(Inference_Priority.Return_Type), false)
	}

	inferred_stack: [8]ct.Type_Id = ---
	inferred, inf_heap := _stack_or_heap_alloc(ct.Type_Id, inferred_stack[:], n_tp, c.heap_alloc)
	if len(inferred) != n_tp {
		return src_sig_id, false
	}
	defer if inf_heap {
		delete(inferred, c.heap_alloc)
	}

	for &info, i in infos {
		resolved := _resolve_inference_info(c, &info, &s, infos)
		if resolved == ct.TYPE_NONE {
			tp := info.type_param
			tpd := ct.store_type_param(&c.store, tp)
			if tpd != nil && tpd.default_type != ct.TYPE_NONE {
				def_t := tpd.default_type
				if i > 0 {
					dm, _ := ct.make_array_mapper(&c.store, s_tps[:i], inferred[:i])
					def_t = instantiate_type(c, def_t, dm)
				}
				resolved = def_t
			} else if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
				con_inst := con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, s_tps[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
				resolved = con_inst
			} else {
				resolved = ct.TYPE_UNKNOWN
			}
		}
		inferred[i] = resolved
		info.inferred_type = resolved
	}

	if check_constraints && !_verify_inferred_constraints(c, s_tps, inferred) {
		return src_sig_id, false
	}

	mapper, m_err := ct.make_array_mapper(&c.store, s_tps, inferred)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return src_sig_id, false
	}
	inst_id := instantiate_signature(c, src_sig_id, mapper, true)
	if ct.store_signature(&c.store, inst_id) == nil {
		return src_sig_id, false
	}
	return inst_id, true
}

@(private = "file")
_infer_from_signature :: proc(
	c: ^Checker,
	state: ^Inference_State,
	s_sig_id, t_sig_id: ct.Sig_Id,
) {
	ssig := ct.store_signature(&c.store, s_sig_id)
	tsig := ct.store_signature(&c.store, t_sig_id)
	if ssig == nil || tsig == nil {
		return
	}
	s := ssig^
	t := tsig^

	// When a generic function (e.g. `identity: <T>(x: T) => T`) is passed as a callback to a
	// non-generic target signature (e.g. `Array<number>.map<U>`'s `(value: number, ...) => U`),
	// instantiate `s`'s type params from `t`'s params first so `s.return_type` yields `number` instead of raw `T`!
	// If `s` still has uninstantiated local type params (e.g. both `s` and `t` are generic, or `s` has
	// type params not bound by `t`), erase `s` to its base signature (`tsgo` `getBaseSignature`) so
	// dangling local type parameters never leak into outer inference candidates.
	if len(s.type_params) > 0 {
		instantiated := false
		if len(t.type_params) == 0 {
			// Only instantiate `s`'s local type params from `t`'s parameter types when `t`'s
			// parameters do not contain unfixed outer inference targets (otherwise `s`'s generic
			// parameter gets bound to the outer `T` and feeds `T` back as a candidate for itself,
			// e.g. `foo7<T>(1, b: { new <T>(x: T): string })`!).
			t_params_have_unfixed := false
			for tp in t.params {
				if _type_mentions_any_info(c, tp.type_id, state.infos, 0) {
					t_params_have_unfixed = true
					break
				}
			}
			if !t_params_have_unfixed && _sig_has_concrete_non_any_param(c, &t) {
				if inst_s_id, ok := instantiate_generic_sig_for_target(c, s_sig_id, &t, false, false); ok {
					if inst_s := ct.store_signature(&c.store, inst_s_id); inst_s != nil {
						s = inst_s^
						instantiated = true
					}
				}
			}
		}
		if !instantiated {
			if base_s_id := _erase_sig_to_base_constraints(c, s_sig_id); base_s_id != s_sig_id {
				if base_s := ct.store_signature(&c.store, base_s_id); base_s != nil {
					s = base_s^
				}
			}
		}
	}
	if len(t.type_params) > 0 {
		if erased_t_id := _erase_sig_local_tparams(c, t_sig_id, state.infos); erased_t_id != t_sig_id {
			if erased_t := ct.store_signature(&c.store, erased_t_id); erased_t != nil {
				t = erased_t^
			}
		}
	}

	// Infer type predicate & return type BEFORE parameters so complex contravariant parameter
	// conditionals (e.g. `Get<Mutate<StoreApi<T>, Mps>, 'setState', never>`) cannot exhaust
	// `walk_steps` / depth budget and starve covariant return-type inference (`() => U`)!
	if t.predicate.kind != .None && s.predicate.kind != .None &&
		s.predicate.kind == t.predicate.kind &&
		t.predicate.type_id != ct.TYPE_NONE && s.predicate.type_id != ct.TYPE_NONE {
		_infer_from_types(c, state, s.predicate.type_id, t.predicate.type_id)
	} else {
		_infer_from_types(c, state, s.return_type, t.return_type)
	}

	// Parameters are contravariant under `strictFunctionTypes` (bivariant for methods)!
	// Once `bivariant` is set on a method signature, it persists for nested signatures (`tsgo` `inferFromSignature`).
	save_c := state.contravariant
	save_b := state.bivariant
	if t.is_method {
		state.bivariant = true
	} else if !state.bivariant && c.opts.strict_function_types {
		state.contravariant = !state.contravariant
	}

	if s.this_param != ct.TYPE_NONE && t.this_param != ct.TYPE_NONE {
		_infer_from_types(c, state, s.this_param, t.this_param)
	}

	t_fixed := len(t.params) - (1 if t.has_rest else 0)
	s_fixed := len(s.params) - (1 if s.has_rest else 0)
	param_n := t_fixed if s.has_rest else min(s_fixed, t_fixed)
	for i in 0 ..< param_n {
		sp_t, s_ok := _sig_param_type_at(c, &s, i)
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if s_ok && t_ok {
			_infer_from_types(c, state, sp_t, tp_t)
		}
	}
	if t.has_rest && len(t.params) > 0 {
		t_rest := t.params[len(t.params) - 1].type_id
		if s.has_rest && len(s.params) > 0 && s_fixed <= t_fixed {
			s_rest := s.params[len(s.params) - 1].type_id
			_infer_from_types(c, state, s_rest, t_rest)
		} else {
			t_rest_k := ct.store_kind(&c.store, t_rest)
			if t_rest_k == .Tuple || t_rest_k == .Type_Parameter {
				rem_n := max(len(s.params) - t_fixed, 0)
				elems_stack: [16]ct.Type_Id = ---
				flags_stack: [16]ct.Tuple_Elem_Flags = ---
				elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, elems_stack[:], rem_n, c.heap_alloc)
				flags, f_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, flags_stack[:], rem_n, c.heap_alloc)
				defer {
					if e_heap {
						delete(elems, c.heap_alloc)
					}
					if f_heap {
						delete(flags, c.heap_alloc)
					}
				}
				if len(elems) == rem_n && len(flags) == rem_n {
					for i in 0 ..< rem_n {
						sp_p := s.params[t_fixed + i]
						if sp_p.is_rest {
							if arr_el, _, is_arr := get_array_element_type(c, sp_p.type_id); is_arr {
								elems[i] = arr_el
								flags[i] = {.Rest}
							} else {
								elems[i] = sp_p.type_id
								flags[i] = {.Variadic}
							}
						} else if sp_p.is_optional {
							elems[i] = sp_p.type_id
							flags[i] = {.Optional}
						} else {
							elems[i] = sp_p.type_id
							flags[i] = {.Required}
						}
					}
					s_rem_tup := eval_tuple_type(c, elems, flags, nil, false)
					_infer_from_types(c, state, s_rem_tup, t_rest)
				}
			}
		}
	}

	state.contravariant = save_c
	state.bivariant = save_b
}

@(private = "file", require_results)
_sig_has_concrete_non_any_param :: proc(c: ^Checker, sig: ^ct.Signature) -> bool {
	if sig == nil {
		return false
	}
	if sig.this_param != ct.TYPE_NONE && sig.this_param != ct.TYPE_ANY && sig.this_param != ct.TYPE_NEVER {
		return true
	}
	for p in sig.params {
		pt := p.type_id
		if p.is_rest {
			if el, _, is_arr := get_array_element_type(c, pt); is_arr {
				pt = el
			}
		}
		if pt != ct.TYPE_NONE && pt != ct.TYPE_ANY && pt != ct.TYPE_NEVER {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_tuple_constraint :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if ct.store_kind(&c.store, m) != .Tuple {
					return false
				}
			}
			return true
		}
	}
	return false
}

// =============================================================================
// Candidate Resolution (Covariant Supertype/Union vs Contravariant Subtype/Intersection)
// =============================================================================

@(private = "file", require_results)
_info_has_candidates :: #force_inline proc "contextless" (info: ^Inference_Info) -> bool {
	return len(info.candidates) > 0 || len(info.contra_candidates) > 0
}

@(private = "file", require_results)
_resolve_inference_info :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	sig: ^ct.Signature,
	all_infos: []Inference_Info,
) -> ct.Type_Id {
	cov_t := ct.TYPE_NONE
	if len(info.candidates) > 0 {
		cov_t = _get_covariant_inference(c, info, sig)
	}
	contra_t := ct.TYPE_NONE
	if len(info.contra_candidates) > 0 {
		contra_t = _get_contravariant_inference(c, info)
	}

	if cov_t == ct.TYPE_NONE {
		return contra_t
	}
	if contra_t == ct.TYPE_NONE {
		return cov_t
	}

	// Both co- and contra-variant candidates exist (matching tsgo `getInferredType`):
	// prefer covariant if it is not `never`/`any` and is assignable to at least one contra candidate.
	cov_f := ct.store_flags(&c.store, cov_t)
	if (cov_f & ct.Type_Flags{.Never, .Any}) == {} {
		matches_contra := false
		for cc in info.contra_candidates {
			if is_type_assignable_to(c, cov_t, cc) {
				matches_contra = true
				break
			}
		}
		if matches_contra {
			_ = all_infos
			return cov_t
		}
	}
	return contra_t
}

@(private = "file", require_results)
_get_covariant_inference :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	sig: ^ct.Signature,
) -> ct.Type_Id {
	n := len(info.candidates)
	if n == 0 {
		return ct.TYPE_NONE
	}
	preserve_lit := info.is_const_param || info.prefer_literal
	keep_fresh := info.top_level && !info.is_fixed && sig != nil &&
		_is_type_param_top_level_in_return(c, sig, info.type_param)
	widen_lit := !preserve_lit && !keep_fresh

	if n == 1 {
		cand := info.candidates[0]
		if preserve_lit {
			return ct.get_regular_type(&c.store, cand)
		}
		if widen_lit {
			return widen_fresh_type(c, cand)
		}
		return cand
	}

	norm_stack: [8]ct.Type_Id = ---
	normalized, norm_heap := _stack_or_heap_alloc(ct.Type_Id, norm_stack[:], n, c.heap_alloc)
	if len(normalized) != n {
		return info.candidates[0]
	}
	defer if norm_heap {
		delete(normalized, c.heap_alloc)
	}

	for cand, i in info.candidates {
		if preserve_lit {
			normalized[i] = ct.get_regular_type(&c.store, cand)
		} else if widen_lit {
			normalized[i] = widen_fresh_type(c, cand)
		} else {
			// Preserve non-widened literals / enum-literal candidates (e.g. `E.A` in `f<T>(x: T): NonNullable<T>`).
			normalized[i] = cand
		}
	}

	// Match tsgo `getCovariantInference`:
	// 1. Priorities that imply combination (`Return_Type`, `Mapped_Type_Constraint`, `Literal_Keyof`)
	//    always produce a union of all candidates.
	PRIORITY_IMPLIES_COMBINATION :: u16(Inference_Priority.Return_Type) |
		u16(Inference_Priority.Mapped_Type_Constraint) |
		u16(Inference_Priority.Literal_Keyof)
	if (info.priority & PRIORITY_IMPLIES_COMBINATION) != 0 {
		u, _ := ct.make_union(&c.store, normalized)
		return u
	}

	// 2. Union fresh object literal candidates together (`unionObjectAndArrayLiteralCandidates`)
	//    before finding the common supertype, so `foo({ a: 1 }, { b: 2 })` yields `{ a: number } | { b: number }`.
	combined, c_err := make([dynamic]ct.Type_Id, 0, n, c.heap_alloc)
	if c_err != nil {
		u, _ := ct.make_union(&c.store, normalized)
		return u
	}
	defer delete(combined)

	fresh_lits, f_err := make([dynamic]ct.Type_Id, 0, n, c.heap_alloc)
	if f_err == nil {
		defer delete(fresh_lits)
		for cand, i in normalized {
			orig := info.candidates[i]
			if .Fresh_Literal in ct.store_object_flags(&c.store, orig) {
				_, _ = append(&fresh_lits, cand)
			} else {
				_, _ = append(&combined, cand)
			}
		}
		if len(fresh_lits) > 0 {
			lit_u, _ := ct.make_union(&c.store, fresh_lits[:])
			_, _ = append(&combined, lit_u)
		}
	} else {
		for cand in normalized {
			_, _ = append(&combined, cand)
		}
	}

	if len(combined) == 1 {
		return combined[0]
	}

	// 3. Separate null/undefined (when strictNullChecks) so `[string, null]` -> `string | null`,
	//    while unrelated primary types pick the leftmost common supertype instead of forming a union!
	primary, p_err := make([dynamic]ct.Type_Id, 0, len(combined), c.heap_alloc)
	if p_err != nil {
		return combined[0]
	}
	defer delete(primary)
	has_null := false
	has_undef := false
	for cand in combined {
		if cand == ct.TYPE_NULL {
			has_null = true
		} else if cand == ct.TYPE_UNDEFINED {
			has_undef = true
		} else {
			_, _ = append(&primary, cand)
		}
	}
	if len(primary) == 0 {
		u, _ := ct.make_union(&c.store, combined[:])
		return u
	}

	super := primary[0]
	if len(primary) > 1 {
		if _literal_types_with_same_base_type(c, primary[:]) {
			super, _ = ct.make_union(&c.store, primary[:])
		} else {
			super = _find_common_supertype(c, primary[:])
		}
	}
	if c.opts.strict_null_checks {
		if has_null {
			super, _ = ct.make_union2(&c.store, super, ct.TYPE_NULL)
		}
		if has_undef {
			super, _ = ct.make_union2(&c.store, super, ct.TYPE_UNDEFINED)
		}
	}
	return super
}

@(private = "file", require_results)
_literal_types_with_same_base_type :: proc(c: ^Checker, types: []ct.Type_Id) -> bool {
	common_base := ct.TYPE_NONE
	common_enum_sym := binder.SYMBOL_ID_NONE
	is_enum_base := false
	for t in types {
		if t == ct.TYPE_NEVER {
			continue
		}
		h := ct.store_header(&c.store, t)
		if h == nil {
			return false
		}
		if .Enum_Literal in h.flags {
			// Enum members belong to the same base ONLY if they come from the SAME enum!
			sym := h.symbol
			if sym == binder.SYMBOL_ID_NONE {
				return false
			}
			// Parent enum symbol is stored on the enum member's parent; use `enum_parent` if available,
			// or treat different enum symbols conservatively via `get_base_type_of_literal_type`.
			enum_base := _enum_member_parent_type(c, t)
			if enum_base == ct.TYPE_NONE {
				return false
			}
			if common_base == ct.TYPE_NONE {
				common_base = enum_base
				is_enum_base = true
				common_enum_sym = sym
			} else if !is_enum_base || common_base != enum_base {
				return false
			}
			_ = common_enum_sym
			continue
		}
		base := ct.TYPE_NONE
		if .String_Literal in h.flags {
			base = ct.TYPE_STRING
		} else if .Number_Literal in h.flags {
			base = ct.TYPE_NUMBER
		} else if .Boolean_Literal in h.flags {
			base = ct.TYPE_BOOLEAN
		} else if .BigInt_Literal in h.flags {
			base = ct.TYPE_BIGINT
		} else {
			return false
		}
		if common_base == ct.TYPE_NONE {
			common_base = base
		} else if is_enum_base || common_base != base {
			return false
		}
	}
	return common_base != ct.TYPE_NONE
}

@(private = "file", require_results)
_enum_member_parent_type :: proc(c: ^Checker, lit_id: ct.Type_Id) -> ct.Type_Id {
	if lit := ct.store_literal(&c.store, lit_id); lit != nil && lit.enum_parent != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, lit.enum_parent)
	}
	h := ct.store_header(&c.store, lit_id)
	if h == nil || h.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	sym := binder.get_symbol(c.pb, h.symbol)
	if sym == nil || sym.parent == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	return get_declared_type_of_symbol(c, sym.parent)
}

@(private = "file", require_results)
_find_common_supertype :: proc(c: ^Checker, types: []ct.Type_Id) -> ct.Type_Id {
	// Match tsgo `getSingleCommonSupertype` / `findLeftmostType`:
	// Return the leftmost type for which no type to its right is a supertype.
	cand := types[0]
	for i in 1 ..< len(types) {
		t := types[i]
		if t != cand && is_type_subtype_of(c, cand, t) && !is_type_subtype_of(c, t, cand) {
			cand = t
		}
	}
	// If `cand` is a supertype of all types, return it immediately.
	all_sub := true
	for t in types {
		if t != cand && !is_type_subtype_of(c, t, cand) {
			all_sub = false
			break
		}
	}
	if all_sub {
		return cand
	}
	// Fallback: leftmost type for which no type to the right is assignable-supertype (matching `isTypeSubtypeOf`).
	return cand
}

@(private = "file", require_results)
_direct_iterable_type_arg :: proc(c: ^Checker, id: ct.Type_Id) -> (ct.Type_Id, bool) {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE, false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil || obj.target == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	args := ct.object_type_args(&c.store, obj)
	if len(args) == 0 {
		return ct.TYPE_NONE, false
	}
	th := ct.store_header(&c.store, obj.target)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	if c.global_iterable_sym != binder.SYMBOL_ID_NONE &&
		(th.symbol == c.global_iterable_sym || binder.get_canonical_symbol(c.pb, th.symbol) == c.global_iterable_sym) {
		return args[0], true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_get_contravariant_inference :: proc(
	c: ^Checker,
	info: ^Inference_Info,
) -> ct.Type_Id {
	n := len(info.contra_candidates)
	if n == 0 {
		return ct.TYPE_NONE
	}
	if n == 1 {
		return info.contra_candidates[0]
	}

	// Check if one candidate is a common subtype of every other candidate (e.g. `[Base, Sub]` -> `Sub`).
	for cand in info.contra_candidates {
		is_sub_of_all := true
		for other in info.contra_candidates {
			if other != cand && !is_type_subtype_of(c, cand, other) {
				is_sub_of_all = false
				break
			}
		}
		if is_sub_of_all {
			return cand
		}
	}

	// Pure contravariant positions with unrelated candidates -> form canonical intersection!
	inter, _ := ct.make_intersection(&c.store, info.contra_candidates[:])
	return inter
}

// =============================================================================
// Shared Inference Classification Helpers
// =============================================================================

@(private = "package", require_results)
_is_no_infer_type :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, id) != .Substitution {
		return false
	}
	sub := ct.store_substitution(&c.store, id)
	return sub != nil && sub.is_no_infer
}

@(private = "file", require_results)
_collect_first_intersection_construct_sigs :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	out: ^_Sig_Buf,
) -> bool {
	if ct.store_kind(&c.store, type_id) == .Intersection {
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			if _collect_first_intersection_construct_sigs(c, m, out) {
				return true
			}
		}
		return false
	}
	before := out.len if !out.is_heap else len(out.heap)
	_collect_signatures_buf(c, type_id, true, out)
	after := out.len if !out.is_heap else len(out.heap)
	return after > before
}

@(private = "file", require_results)
_type_prefers_literal_from_return :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal})) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_prefers_literal_from_return(c, m) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_param_prefers_literal :: proc(c: ^Checker, tp_id: ct.Type_Id) -> bool {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil {
		return false
	}
	if tp.is_const {
		return true
	}
	con := get_type_param_constraint(c, tp_id)
	if con == ct.TYPE_NONE {
		return false
	}
	return _constraint_prefers_lit(c, con)
}

@(private = "file", require_results)
_constraint_prefers_lit :: proc(c: ^Checker, con: ct.Type_Id, depth: int = 0) -> bool {
	if con == ct.TYPE_NONE || depth >= 4 {
		return false
	}
	f := ct.store_flags(&c.store, con)
	lit_mask := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | ct.TYPE_FLAGS_LITERAL |
		ct.Type_Flags{.Enum_Literal, .Unique_ES_Symbol}
	if (f & lit_mask) != {} {
		return true
	}
	#partial switch ct.store_kind(&c.store, con) {
	case .Index:
		return true
	case .Union:
		if u := ct.store_union(&c.store, con); u != nil {
			for m in u.types {
				if _constraint_prefers_lit(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, con); inter != nil {
			for m in inter.types {
				if _constraint_prefers_lit(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Conditional:
		if t_br := get_conditional_true_type(c, con); t_br != ct.TYPE_NONE && t_br != con {
			if _constraint_prefers_lit(c, t_br, depth + 1) {
				return true
			}
		}
		if f_br := get_conditional_false_type(c, con); f_br != ct.TYPE_NONE && f_br != con {
			if _constraint_prefers_lit(c, f_br, depth + 1) {
				return true
			}
		}
	case .Indexed_Access, .Type_Parameter, .Substitution:
		if base := get_base_constraint_type(c, con); base != ct.TYPE_NONE && base != con {
			return _constraint_prefers_lit(c, base, depth + 1)
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, con); is_arr {
			return _constraint_prefers_lit(c, elem, depth + 1)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, con); tup != nil {
			for el in tup.elem_types {
				if _constraint_prefers_lit(c, el, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_fn_like :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch _ in inner {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return true
	}
	return false
}

@(private = "file", require_results)
_expr_is_unparameterized_call_or_new :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 4 {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Call_Expr:
		return e != nil && (e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.New_Expr:
		return e != nil && (e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.Await_Expr:
		return e != nil && _expr_is_unparameterized_call_or_new(e.argument, depth + 1)
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_is_unparameterized_call_or_new(e.consequent, depth + 1) || _expr_is_unparameterized_call_or_new(e.alternate, depth + 1))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_is_unparameterized_call_or_new(e.left, depth + 1) || _expr_is_unparameterized_call_or_new(e.right, depth + 1))
	}
	return false
}

@(private = "file", require_results)
_expr_is_call_with_contextual_arg :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 4 {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Await_Expr:
		return e != nil && _expr_is_call_with_contextual_arg(e.argument, depth + 1)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		for arg in e.arguments {
			if sub, ok := ast.argument_as_expr(arg); ok && sub != nil {
				if _is_context_sensitive_expr(sub) || _expr_is_fn_like(sub) || _expr_is_compound_literal(sub) ||
					_expr_is_call_with_contextual_arg(sub, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_compound_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Object_Expr, ^ast.Array_Expr:
		return true
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_is_compound_literal(e.consequent) || _expr_is_compound_literal(e.alternate))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_is_compound_literal(e.left) || _expr_is_compound_literal(e.right))
	}
	return false
}

@(private = "file", require_results)
_expr_is_empty_compound_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Array_Expr:
		return e != nil && len(e.elements) == 0
	case ^ast.Object_Expr:
		return e != nil && len(e.properties) == 0
	}
	return false
}

@(private = "file", require_results)
_expr_is_empty_object_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	if obj, ok := inner.(^ast.Object_Expr); ok && obj != nil {
		return len(obj.properties) == 0
	}
	return false
}

@(private = "package", require_results)
_type_mentions_target_tp :: proc(c: ^Checker, id, target_tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 6 || id < ct.TYPE_FIRST_DYNAMIC || target_tp == ct.TYPE_NONE {
		return false
	}
	if id == target_tp {
		return true
	}
	if depth == 0 && !could_contain_type_variables(c, id) {
		return false
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_target_tp(c, m, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_target_tp(c, m, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_target_tp(c, el, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for ta in ct.object_type_args(&c.store, obj) {
				if _type_mentions_target_tp(c, ta, target_tp, depth + 1) {
					return true
				}
			}
			if h := ct.store_header(&c.store, id); h != nil && (.Reference not_in h.object_flags) {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					target := obj.target
					ensure_object_members_resolved(c, target)
					if tobj := ct.store_object(&c.store, target); tobj != nil && len(ct.object_call_sigs(&c.store, tobj)) > 0 {
						ensure_object_members_resolved(c, id)
						obj = ct.store_object(&c.store, id)
					}
				}
				if obj != nil {
					for sid in ct.object_call_sigs(&c.store, obj) {
						if sig := ct.store_signature(&c.store, sid); sig != nil {
							if _type_mentions_target_tp(c, sig.return_type, target_tp, depth + 1) {
								return true
							}
							for prm in sig.params {
								if _type_mentions_target_tp(c, prm.type_id, target_tp, depth + 1) {
									return true
								}
							}
						}
					}
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_mentions_target_tp(c, sub.base_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, sub.constraint, target_tp, depth + 1)
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			return _type_mentions_target_tp(c, idx.target, target_tp, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_target_tp(c, ia.object_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, ia.index_type, target_tp, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if md.resolved_object != ct.TYPE_NONE && md.resolved_object != id {
				return _type_mentions_target_tp(c, md.resolved_object, target_tp, depth + 1)
			}
			if _type_mentions_target_tp(c, md.constraint_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, md.name_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, md.template_type, target_tp, depth + 1) {
				return true
			}
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, md.mapper, target_tp, depth + 1) {
				return true
			}
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			if _type_mentions_target_tp(c, cd.check_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.extends_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.true_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.false_type, target_tp, depth + 1) {
				return true
			}
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, cd.mapper, target_tp, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_tp :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, target_tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 6 || mapper_id == ct.MAPPER_ID_NONE || target_tp == ct.TYPE_NONE {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_target_tp(c, ct.Type_Id(m.b), target_tp, depth + 1)
	case .Array:
		targets := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for t in targets {
			if _type_mentions_target_tp(c, t, target_tp, depth + 1) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_targets_mention_tp(c, ct.Mapper_Id(m.a), target_tp, depth + 1) ||
			_mapper_targets_mention_tp(c, ct.Mapper_Id(m.b), target_tp, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_return_context_has_literal_or_tuple :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (.Enum_Literal not_in f) &&
		(f & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal, .String_Mapping})) != {} {
		return true
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Tuple:
		return true
	case .Mapped:
		if md_ptr := ct.store_mapped(&c.store, id); md_ptr != nil {
			md := md_ptr^
			if md.resolved_object != ct.TYPE_NONE && md.resolved_object != id {
				return _return_context_has_literal_or_tuple(c, md.resolved_object, depth + 1)
			}
			// Unwrap lazy/deferred mapped types (`Readonly<{...}>`, `Omit<...>`, `Partial<...>`)
			// so contextual return literals inside homomorphic targets or templates are preserved.
			checked_any := false
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				if tgt != ct.TYPE_NONE && tgt != id {
					checked_any = true
					if _return_context_has_literal_or_tuple(c, tgt, depth + 1) {
						return true
					}
				}
			}
			if md.template_type != ct.TYPE_NONE {
				tpl := instantiate_type(c, md.template_type, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else md.template_type
				if tpl != ct.TYPE_NONE && tpl != id {
					checked_any = true
					if _return_context_has_literal_or_tuple(c, tpl, depth + 1) {
						return true
					}
				}
			}
			return !checked_any
		}
		return true
	case .Indexed_Access, .Type_Parameter, .Substitution:
		base := get_base_constraint_type(c, id)
		if base != ct.TYPE_NONE && base != id {
			return _return_context_has_literal_or_tuple(c, base, depth + 1)
		}
	case .Conditional:
		if t_br := get_conditional_true_type(c, id); t_br != ct.TYPE_NONE && t_br != id {
			if _return_context_has_literal_or_tuple(c, t_br, depth + 1) {
				return true
			}
		}
		if f_br := get_conditional_false_type(c, id); f_br != ct.TYPE_NONE && f_br != id {
			if _return_context_has_literal_or_tuple(c, f_br, depth + 1) {
				return true
			}
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, id); is_arr {
			return _return_context_has_literal_or_tuple(c, elem, depth + 1)
		}
		if h := ct.store_header(&c.store, id); h != nil && (.Reference in h.object_flags) {
			if obj_r := ct.store_object(&c.store, id); obj_r != nil {
				ta_n := len(ct.object_type_args(&c.store, obj_r))
				for i in 0 ..< ta_n {
					ta := ct.object_type_args(&c.store, ct.store_object(&c.store, id))[i]
					if _return_context_has_literal_or_tuple(c, ta, depth + 1) {
						return true
					}
				}
			}
		}
		ensure_object_members_resolved(c, id)
		obj := ct.store_object(&c.store, id)
		if obj == nil {
			return false
		}
		prop_n := len(ct.object_props(&c.store, obj))
		if prop_n > 32 {
			prop_n = 32
		}
		for i in 0 ..< prop_n {
			pt := ct.object_props(&c.store, ct.store_object(&c.store, id))[i].type_id
			if _return_context_has_literal_or_tuple(c, pt, depth + 1) {
				return true
			}
		}
		idx_n := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, id)))
		for i in 0 ..< idx_n {
			vt := ct.object_index_infos(&c.store, ct.store_object(&c.store, id))[i].value_type
			if _return_context_has_literal_or_tuple(c, vt, depth + 1) {
				return true
			}
		}
	case .Union:
		u := ct.store_union(&c.store, id)
		if u == nil {
			return false
		}
		n := len(u.types)
		for i in 0 ..< n {
			m := ct.store_union(&c.store, id).types[i]
			if _return_context_has_literal_or_tuple(c, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, id)
		if inter == nil {
			return false
		}
		n := len(inter.types)
		for i in 0 ..< n {
			m := ct.store_intersection(&c.store, id).types[i]
			if _return_context_has_literal_or_tuple(c, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_has_tuple_constituent :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_object_has_unit_literal_prop :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Members_Resolved not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	for p in ct.object_props(&c.store, obj) {
		if (.Optional not_in p.flags) && (ct.store_flags(&c.store, p.type_id) & ct.TYPE_FLAGS_UNIT) != {} {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_callable_has_literal_preferring_return :: proc(c: ^Checker, pt: ct.Type_Id, tparams: []ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, pt)
	if h == nil || h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if ref_obj := ct.store_object(&c.store, pt); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			ensure_object_members_resolved(c, ref_obj.target)
			if tobj := ct.store_object(&c.store, ref_obj.target); tobj != nil && len(ct.object_call_sigs(&c.store, tobj)) == 0 {
				return false
			}
		}
	}
	ensure_object_members_resolved(c, pt)
	obj := ct.store_object(&c.store, pt)
	obj_calls := ct.object_call_sigs(&c.store, obj)
	if obj == nil || len(obj_calls) == 0 {
		return false
	}
	sigs_stack: [8]ct.Sig_Id = ---
	call_sigs, sigs_heap := _stack_or_heap_copy(obj_calls, sigs_stack[:], c.heap_alloc)
	defer if sigs_heap {
		delete(call_sigs, c.heap_alloc)
	}
	for sid in call_sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.return_type == ct.TYPE_NONE {
			continue
		}
		rt := sig.return_type
		if _context_prefers_literal(c, rt) {
			return true
		}
		for tp in tparams {
			if rt == tp && _type_param_prefers_literal(c, tp) {
				return true
			}
		}
	}
	return false
}

// Determine contextual type passed to `check_expr` in Pass 1:
//   - If `pt` is a Tuple (e.g. `[...T]`) or union containing a Tuple, or a Type_Parameter
//     constrained to a Tuple / union containing a Tuple (e.g. `Promise.all<T extends readonly unknown[] | []>`),
//     pass the tuple hint so array literals like `[1, 2]` evaluate as tuples instead of arrays!
//   - If `pt` is or directly wraps a literal-preferring type parameter (or Template_Literal),
//     or is a callable whose return type prefers literals, pass `pt`!
@(private = "file", require_results)
_extract_lit_array_constituent :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	if elem, _, is_arr := get_array_element_type(c, id); is_arr {
		if _constraint_prefers_lit(c, elem, 0) {
			return id
		}
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if arr := _extract_lit_array_constituent(c, m, depth + 1); arr != ct.TYPE_NONE {
					return arr
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_pass1_arg_context :: proc(c: ^Checker, pt: ct.Type_Id, tparams: []ct.Type_Id, arg_expr: ast.Expr = nil) -> ct.Type_Id {
	if pt == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	inner_arg: ast.Expr = nil
	if arg_expr != nil {
		inner_arg = ast.expr_without_parens(arg_expr)
		#partial switch _ in inner_arg {
		case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.This_Expr, ^ast.Binary_Expr:
			return ct.TYPE_NONE
		}
	}
	k := ct.store_kind(&c.store, pt)
	if k == .Tuple || k == .Template_Literal || k == .String_Mapping {
		return pt
	}
	if elem, _, is_arr := get_array_element_type(c, pt); is_arr && _type_has_tuple_constituent(c, elem) {
		return pt
	}
	if iter_el, is_iter := _direct_iterable_type_arg(c, pt); is_iter && _type_has_tuple_constituent(c, iter_el) {
		return pt
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, pt); con != ct.TYPE_NONE {
			if _type_has_tuple_constituent(c, con) {
				return con
			}
			// For an array literal passed to `TE extends TableExpression | readonly TableExpression[]`,
			// return the array constituent directly so `check_array_expr` extracts the array element
			// contextual type (rather than stopping on string literal `[number]: string`) and preserves
			// string/template/object literals inside the array!
			if inner_arg != nil {
				if _, is_arr_lit := inner_arg.(^ast.Array_Expr); is_arr_lit {
					if arr_con := _extract_lit_array_constituent(c, con); arr_con != ct.TYPE_NONE {
						return arr_con
					}
				}
			}
		}
	}
	has_lit_tp := false
	for tp in tparams {
		if _type_param_prefers_literal(c, tp) {
			has_lit_tp = true
			if pt == tp {
				return pt
			}
			if elem, _, is_arr := get_array_element_type(c, pt); is_arr && elem == tp {
				return pt
			}
		}
	}
	if has_lit_tp && _type_contains_lit_preferring_tparam(c, pt, tparams, 0) {
		if !_is_call_expr_with_non_lit_tparam_ctx(c, inner_arg, pt, tparams) {
			return pt
		}
	}
	if k == .Object && _callable_has_literal_preferring_return(c, pt, tparams) {
		return pt
	}
	if k == .Union {
		if u := ct.store_union(&c.store, pt); u != nil {
			check_discrim := arg_expr == nil
			if !check_discrim && inner_arg != nil {
				#partial switch _ in inner_arg {
				case ^ast.Object_Expr, ^ast.Conditional_Expr, ^ast.Logical_Expr, ^ast.Paren_Expr:
					check_discrim = true
				}
			}
			has_discrim_obj := 0
			for m in u.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Tuple || mk == .Template_Literal || (mk == .Object && _callable_has_literal_preferring_return(c, m, tparams)) {
					return pt
				}
				if elem, _, is_arr := get_array_element_type(c, m); is_arr && _type_has_tuple_constituent(c, elem) {
					return pt
				}
				if iter_el, is_iter := _direct_iterable_type_arg(c, m); is_iter && _type_has_tuple_constituent(c, iter_el) {
					return pt
				}
				if check_discrim && mk == .Object && _object_has_unit_literal_prop(c, m) {
					has_discrim_obj += 1
				}
			}
			// Discriminated union parameter (e.g. `{ kind: 'a', data: T } | { kind: 'b', data: T[] }`):
			// flow `pt` into Pass 1 so object literal discriminant properties keep literal types
			// instead of widening to `string`!
			if has_discrim_obj >= 2 {
				return pt
			}
		}
	}
	// Flow `pt` into compound arguments containing a `<const T>` type parameter (e.g. `{ tag: T; items: number[] }`
	// or `T[]`) so `check_expr` activates `in_const_context` ONLY on the exact sub-expressions whose contextual
	// type is `const T`, without over-propagating `readonly` onto sibling mutable arrays/objects!
	for tp in tparams {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_const {
			if _type_contains_const_tparam(c, pt, tparams, 0) {
				return pt
			}
			break
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_call_expr_with_non_lit_tparam_ctx :: proc(
	c: ^Checker,
	inner_arg: ast.Expr,
	pt: ct.Type_Id,
	tparams: []ct.Type_Id,
) -> bool {
	if inner_arg == nil {
		return false
	}
	#partial switch _ in inner_arg {
	case ^ast.Call_Expr, ^ast.New_Expr:
	case:
		return false
	}
	// Never flow an outer parameter type containing an unconstrained/non-literal-preferring
	// formal type parameter (e.g. `StateCreator<T, [], Mos>`) into a nested call argument in Pass 1:
	// the inner call's Pass 0 would capture the outer formal `T` and permanently cache it!
	for tp in tparams {
		if !_type_param_prefers_literal(c, tp) && _type_mentions_target_tp(c, pt, tp, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_try_infer_from_same_alias_origin :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) -> bool {
	s_asym, s_aargs, s_aok := _alias_origin_get(&c.variance_cache, source)
	if !s_aok || len(s_aargs) == 0 {
		return false
	}
	t_asym, t_aargs, t_aok := _alias_origin_get(&c.variance_cache, target)
	if !t_aok || s_asym != t_asym || len(s_aargs) != len(t_aargs) {
		return false
	}
	n := len(s_aargs)
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(s_aargs, s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(t_aargs, t_stack[:], c.heap_alloc)
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}
	if len(s_args) != n || len(t_args) != n {
		return false
	}

	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return false
	}

	variances, _ := _get_alias_type_param_variances_ex(c, t_asym, needed_mask)
	if len(variances) < n {
		return false
	}

	skipped_unknown := false
	inferred_any := false
	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		if s_args[i] == ct.TYPE_UNKNOWN {
			skipped_unknown = true
			continue
		}
		vf := variances[i]
		is_unreliable := (.Unmeasurable in vf) || (.Unreliable in vf)
		base_v := vf & VARIANCE_MASK_BASE
		if !is_unreliable && base_v == {.Independent} {
			continue
		}
		save_c := state.contravariant
		save_b := state.bivariant
		if !is_unreliable {
			if base_v == {.Contravariant} {
				state.contravariant = !state.contravariant
			} else if base_v == {} {
				state.bivariant = true
			}
		}
		_infer_from_types(c, state, s_args[i], t_args[i])
		state.contravariant = save_c
		state.bivariant = save_b
		inferred_any = true
	}
	return inferred_any
}

// =============================================================================
// Generic Type-Alias Origin Propagation (Supports Intersection/Union/Tuple Aliases)
// =============================================================================
//
// `variance.odin`'s global `alias_origins` intentionally skips `.Intersection`/`.Union`/`.Tuple`
// structurally interned singletons to avoid cross-file aliasing. For call-site top-down Pass 0
// contextual return inference and bottom-up Pass 1 argument inference on generic type aliases
// (e.g. `StateCreator<T, Mis, Mos, U> = ((...) => U) & { $$storeMutators?: Mos }`), we resolve
// alias type arguments directly from the signature/declaration AST using zero-allocation
// thread-local call-scoped stacks/rings keyed by `(file_id, span)`.

@(private = "file")
_ALIAS_ORIGIN_MAX_ARGS :: 8
@(private = "file")
_CTX_ALIAS_STACK_CAP :: 32
@(private = "file")
_RET_ALIAS_RING_CAP :: 32

@(private = "package")
_Call_Alias_Entry :: struct {
	checker:   ^Checker,
	file_id:   binder.File_Id,
	span:      sp.Span,
	ret_type:  ct.Type_Id,
	alias_sym: binder.Symbol_Id,
	args:      [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id,
	arg_count: u8,
}

@(thread_local)
_ctx_alias_stack: [_CTX_ALIAS_STACK_CAP]_Call_Alias_Entry
@(thread_local)
_ctx_alias_depth: int

@(thread_local)
_ret_alias_ring: [_RET_ALIAS_RING_CAP]_Call_Alias_Entry
@(thread_local)
_ret_alias_ring_next: int

@(private = "package", require_results)
_ctx_alias_find :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, span: sp.Span) -> (_Call_Alias_Entry, bool) {
	if _ctx_alias_depth <= 0 || span.end == 0 {
		return {}, false
	}
	for i := _ctx_alias_depth - 1; i >= 0; i -= 1 {
		e := _ctx_alias_stack[i]
		if e.checker == c && e.file_id == file_id && e.span == span {
			return e, true
		}
	}
	return {}, false
}

@(private = "package")
_ctx_alias_pop :: proc "contextless" () {
	if _ctx_alias_depth > 0 {
		_ctx_alias_depth -= 1
	}
}

@(private = "package", require_results)
_ret_alias_find :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, span: sp.Span, ret_type: ct.Type_Id) -> (_Call_Alias_Entry, bool) {
	if span.end == 0 || ret_type == ct.TYPE_NONE {
		return {}, false
	}
	for i in 0 ..< _RET_ALIAS_RING_CAP {
		idx := (_ret_alias_ring_next - 1 - i + _RET_ALIAS_RING_CAP * 2) % _RET_ALIAS_RING_CAP
		e := _ret_alias_ring[idx]
		if e.alias_sym == binder.SYMBOL_ID_NONE {
			break
		}
		if e.checker == c && e.file_id == file_id && e.span == span && e.ret_type == ret_type {
			return e, true
		}
	}
	return {}, false
}

@(private = "package")
_record_call_return_alias_origin :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	ret_type: ct.Type_Id,
	orig_sig: ^ct.Signature,
	inst_mapper: ct.Mapper_Id,
) {
	if c == nil || c.pb == nil || orig_sig == nil || orig_sig.decl == binder.NODE_REF_NONE ||
		call_span.end == 0 || ret_type < ct.TYPE_FIRST_DYNAMIC {
		return
	}
	_, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, orig_sig.decl)
	if decl_ret == nil || !_ast_is_generic_type_ref(decl_ret) {
		return
	}
	eff_mapper := _build_sig_decl_mapper(c, orig_sig, inst_mapper)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, decl_ret, eff_mapper)
	if !ok || n == 0 {
		return
	}
	_ret_alias_ring[_ret_alias_ring_next] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = call_span,
		ret_type  = ret_type,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ret_alias_ring_next = (_ret_alias_ring_next + 1) % _RET_ALIAS_RING_CAP
}

@(private = "file", require_results)
_sig_decl_param_and_ret_ast :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (decl_params: ^ast.Formal_Parameters, decl_ret: ast.Ts_Type, decl_file: binder.File_Id) {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return nil, nil, binder.FILE_ID_NONE
	}
	decl_file = decl.file
	f := binder.get_file(c.pb, decl_file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return nil, nil, binder.FILE_ID_NONE
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Ts_Call_Signature_Declaration:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Ts_Method_Signature:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Function_Node:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	}
	return nil, nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_sig_decl_type_params_ast :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (tp_list: ^ast.Ts_Type_Parameter_Declaration, decl_file: binder.File_Id) {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return nil, binder.FILE_ID_NONE
	}
	decl_file = decl.file
	f := binder.get_file(c.pb, decl_file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return nil, binder.FILE_ID_NONE
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Ts_Call_Signature_Declaration:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Ts_Method_Signature:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Function_Node:
		if n != nil {
			return n.type_parameters, decl_file
		}
	}
	return nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_recover_enclosing_alias_mapper :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	sm_local: ct.Mapper_Id,
) -> ct.Mapper_Id {
	if c == nil || c.pb == nil || sig == nil || sig.decl == binder.NODE_REF_NONE {
		return ct.MAPPER_ID_NONE
	}
	f := binder.get_file(c.pb, sig.decl.file)
	if f == nil || int(sig.decl.node) >= len(f.parents) {
		return ct.MAPPER_ID_NONE
	}
	ta_decl: ^ast.Ts_Type_Alias_Declaration = nil
	cur := f.parents[sig.decl.node]
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 8; step += 1 {
		if ta, is_ta := f.nodes[cur].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil {
			ta_decl = ta
			break
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	if ta_decl == nil || ta_decl.type_parameters == nil || len(ta_decl.type_parameters.params) == 0 {
		return ct.MAPPER_ID_NONE
	}

	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	tp_stack: [8]ct.Type_Id = ---
	outer_tps, tp_heap := _resolve_type_param_list_buf(c, sig.decl.file, ta_decl.type_parameters, tp_stack[:])
	if len(outer_tps) == 0 {
		if tp_heap {
			delete(outer_tps, c.heap_alloc)
		}
		return ct.MAPPER_ID_NONE
	}
	defer if tp_heap {
		delete(outer_tps, c.heap_alloc)
	}

	infos_stack: [8]Inference_Info
	infos: []Inference_Info
	infos_heap := false
	if len(outer_tps) <= len(infos_stack) {
		infos = infos_stack[:len(outer_tps)]
	} else if buf, err := make([]Inference_Info, len(outer_tps), c.heap_alloc); err == nil {
		infos = buf
		infos_heap = true
	} else {
		return ct.MAPPER_ID_NONE
	}
	defer {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
		if infos_heap {
			delete(infos, c.heap_alloc)
		}
	}
	for tp, i in outer_tps {
		infos[i] = Inference_Info{
			type_param = tp,
			priority   = INFERENCE_PRIORITY_MAX,
			top_level  = true,
		}
	}

	if decl_tp_ast, decl_file := _sig_decl_type_params_ast(c, sig.decl); decl_tp_ast != nil {
		n_local := min(len(sig.type_params), len(decl_tp_ast.params))
		for i in 0 ..< n_local {
			tpd := ct.store_type_param(&c.store, sig.type_params[i])
			if tpd == nil {
				continue
			}
			ast_tp := decl_tp_ast.params[i]
			if ast_tp.default_type != nil && tpd.default_type != ct.TYPE_NONE {
				raw_def := get_type_from_type_node(c, decl_file, ast_tp.default_type)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_def = instantiate_type(c, raw_def, sm_local)
				}
				_infer_types_entry(c, infos, tpd.default_type, raw_def, u16(Inference_Priority.Direct), false)
			}
			if ast_tp.constraint != nil && tpd.constraint != ct.TYPE_NONE {
				raw_con := get_type_from_type_node(c, decl_file, ast_tp.constraint)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_con = instantiate_type(c, raw_con, sm_local)
				}
				_infer_types_entry(c, infos, tpd.constraint, raw_con, u16(Inference_Priority.Direct), false)
			}
		}
	}
	decl_params, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_ret != nil && sig.return_type != ct.TYPE_NONE {
		raw_ret := get_type_from_type_node(c, decl_file, decl_ret)
		if sm_local != ct.MAPPER_ID_NONE {
			raw_ret = instantiate_type(c, raw_ret, sm_local)
		}
		_infer_types_entry(c, infos, sig.return_type, raw_ret, u16(Inference_Priority.Direct), false)
	}
	if decl_params != nil {
		n_p := min(len(sig.params), len(decl_params.items))
		for i in 0 ..< n_p {
			if decl_params.items[i].type_annotation != nil && sig.params[i].type_id != ct.TYPE_NONE {
				raw_pt := get_type_from_type_node(c, decl_file, decl_params.items[i].type_annotation)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_pt = instantiate_type(c, raw_pt, sm_local)
				}
				_infer_types_entry(c, infos, sig.params[i].type_id, raw_pt, u16(Inference_Priority.Direct), false)
			}
		}
	}

	vals_stack: [8]ct.Type_Id = ---
	vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(outer_tps), c.heap_alloc)
	if len(vals) != len(outer_tps) {
		return ct.MAPPER_ID_NONE
	}
	defer if v_heap {
		delete(vals, c.heap_alloc)
	}
	any_found := false
	for &info, i in infos {
		if _info_has_candidates(&info) {
			vals[i] = _resolve_inference_info(c, &info, nil, infos)
			any_found = true
		} else {
			vals[i] = outer_tps[i]
		}
	}
	if !any_found {
		return ct.MAPPER_ID_NONE
	}
	m, _ := ct.make_array_mapper(&c.store, outer_tps, vals)
	return m
}

@(private = "file", require_results)
_build_sig_decl_mapper :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	extra_mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> ct.Mapper_Id {
	sm_local := ct.MAPPER_ID_NONE
	if len(sig.type_params) > 0 {
		orig_tps: []ct.Type_Id
		orig_tp_stack: [8]ct.Type_Id = ---
		orig_tp_heap := false
		defer if orig_tp_heap {
			delete(orig_tps, c.heap_alloc)
		}
		if sig.target != ct.SIG_ID_NONE {
			orig_sig := ct.store_signature(&c.store, sig.target)
			for step := 0; orig_sig != nil && orig_sig.target != ct.SIG_ID_NONE && step < 8; step += 1 {
				orig_sig = ct.store_signature(&c.store, orig_sig.target)
			}
			if orig_sig != nil && len(orig_sig.type_params) == len(sig.type_params) {
				orig_tps = orig_sig.type_params
			}
		}
		if len(orig_tps) == 0 {
			if tp_ast, decl_file := _sig_decl_type_params_ast(c, sig.decl); tp_ast != nil && len(tp_ast.params) == len(sig.type_params) {
				saved_diags := c.diags
				c.diags = nil
				orig_tps, orig_tp_heap = _resolve_type_param_list_buf(c, decl_file, tp_ast, orig_tp_stack[:])
				c.diags = saved_diags
			}
		}
		if len(orig_tps) == len(sig.type_params) {
			any_diff := false
			for i in 0 ..< len(sig.type_params) {
				if orig_tps[i] != sig.type_params[i] {
					any_diff = true
					break
				}
			}
			if any_diff {
				sm_local, _ = ct.make_shadow_array_mapper(&c.store, orig_tps, sig.type_params)
			}
		}
	}

	eff := extra_mapper
	if sm_local != ct.MAPPER_ID_NONE {
		if eff != ct.MAPPER_ID_NONE {
			eff, _ = ct.combine_mappers(&c.store, sm_local, eff)
		} else {
			eff = sm_local
		}
	}
	outer_m := sig.mapper
	if outer_m == ct.MAPPER_ID_NONE && extra_mapper != ct.MAPPER_ID_NONE {
		outer_m = _recover_enclosing_alias_mapper(c, sig, sm_local)
	}
	if outer_m != ct.MAPPER_ID_NONE {
		if eff != ct.MAPPER_ID_NONE {
			eff, _ = ct.merge_mappers(&c.store, eff, outer_m)
		} else {
			eff = outer_m
		}
	}
	return eff
}

@(private = "file", require_results)
_sig_param_ast_is_generic_type_ref :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	param_idx: int,
) -> bool {
	if sig == nil || param_idx < 0 || sig.decl == binder.NODE_REF_NONE {
		return false
	}
	decl_params, _, _ := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	return ann != nil && _ast_is_generic_type_ref(ann)
}

@(private = "file", require_results)
_ast_is_generic_type_ref :: proc "contextless" (tn: ast.Ts_Type) -> bool {
	cur := tn
	for cur != nil {
		if p, is_p := cur.(^ast.Ts_Parenthesized_Type); is_p && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	ref, is_ref := cur.(^ast.Ts_Type_Reference)
	return is_ref && ref != nil && ref.type_arguments != nil && len(ref.type_arguments.params) > 0
}

@(private = "file", require_results)
_resolve_type_ref_alias_args_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	type_ast: ast.Ts_Type,
	mapper: ct.Mapper_Id,
) -> (alias_sym: binder.Symbol_Id, out_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id, out_n: int, ok: bool) {
	cur := type_ast
	for cur != nil {
		if p, is_p := cur.(^ast.Ts_Parenthesized_Type); is_p && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	ref, is_ref := cur.(^ast.Ts_Type_Reference)
	if !is_ref || ref == nil || ref.type_arguments == nil || len(ref.type_arguments.params) == 0 {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	sym_id := binder.SYMBOL_ID_NONE
	if ref.qualified != nil {
		resolved, rok := _resolve_type_name(c, file_id, ref.id, ref.qualified)
		if !rok {
			return binder.SYMBOL_ID_NONE, {}, 0, false
		}
		sym_id = resolved
	} else {
		atom, aok := lookup_pb_atom(c, ref.ident.name)
		if !aok {
			return binder.SYMBOL_ID_NONE, {}, 0, false
		}
		sym_id = binder.resolve_name(
			c.pb,
			file_id,
			ref.id,
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym != nil && (.Alias in sym.flags) && (sym.flags & binder.SYMBOL_TYPE_MASK) == {} {
		if target_sym, tok := _resolve_alias(c, sym_id); tok {
			sym_id = binder.get_canonical_symbol(c.pb, target_sym)
			sym = binder.get_symbol(c.pb, sym_id)
		}
	}
	if sym == nil || (.Type_Alias not_in sym.flags) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	if len(decl_node.type_parameters.params) > _ALIAS_ORIGIN_MAX_ARGS {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	tp_stack: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	if len(tparams) == 0 || len(tparams) > _ALIAS_ORIGIN_MAX_ARGS {
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	args_stack: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id = ---
	args, args_heap, args_ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:], false)
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !args_ok || len(args) == 0 || len(args) > _ALIAS_ORIGIN_MAX_ARGS {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	for a, i in args {
		out_args[i] = instantiate_type(c, a, mapper) if mapper != ct.MAPPER_ID_NONE else a
	}
	return sym.id, out_args, len(args), true
}

@(private = "file", require_results)
_try_push_ctx_alias_for_param :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_span: sp.Span,
	sig: ^ct.Signature,
	param_idx: int,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
) -> bool {
	if _ctx_alias_depth >= _CTX_ALIAS_STACK_CAP || arg_span.end == 0 || sig == nil || param_idx < 0 {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return false
	}

	// Build mapper mapping Pass 0/1 inferred params to their current resolution, and uninferred
	// outer call type parameters to `unknown` so they never leak into the inner call!
	pa_stack: [8]ct.Type_Id = ---
	partial_args, pa_heap := _stack_or_heap_alloc(ct.Type_Id, pa_stack[:], len(tparams), c.heap_alloc)
	if len(partial_args) != len(tparams) {
		return false
	}
	defer if pa_heap {
		delete(partial_args, c.heap_alloc)
	}
	for _, i in tparams {
		if infos[i].inferred_type != ct.TYPE_NONE {
			partial_args[i] = infos[i].inferred_type
		} else if _info_has_candidates(&infos[i]) {
			partial_args[i] = _resolve_inference_info(c, &infos[i], sig, infos)
		} else {
			partial_args[i] = ct.TYPE_UNKNOWN
		}
	}
	extra_m, _ := ct.make_array_mapper(&c.store, tparams, partial_args)
	eff_mapper := _build_sig_decl_mapper(c, sig, extra_m)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, ann, eff_mapper)
	if !ok || n == 0 {
		return false
	}
	has_concrete := false
	for i in 0 ..< n {
		if args[i] != ct.TYPE_NONE && args[i] != ct.TYPE_UNKNOWN && args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
			if _type_contains_unmapped_decl_tparam(c, args[i], sig.decl) {
				args[i] = ct.TYPE_UNKNOWN
			} else {
				has_concrete = true
			}
		}
	}
	if !has_concrete {
		return false
	}
	_ctx_alias_stack[_ctx_alias_depth] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = arg_span,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ctx_alias_depth += 1
	return true
}

@(private = "package", require_results)
_try_push_ctx_alias_for_inst_param :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_expr: ast.Expr,
	orig_sig: ^ct.Signature,
	inst_mapper: ct.Mapper_Id,
	param_idx: int,
) -> bool {
	if _ctx_alias_depth >= _CTX_ALIAS_STACK_CAP || arg_expr == nil || orig_sig == nil || param_idx < 0 ||
		!_expr_is_unparameterized_call_or_new(arg_expr) {
		return false
	}
	arg_span := ast.expr_span(arg_expr)
	if arg_span.end == 0 {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, orig_sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, orig_sig, inst_mapper)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, ann, eff_mapper)
	if !ok || n == 0 {
		return false
	}
	has_concrete := false
	for i in 0 ..< n {
		if args[i] != ct.TYPE_NONE && args[i] != ct.TYPE_UNKNOWN && args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
			if _type_contains_unmapped_decl_tparam(c, args[i], orig_sig.decl) {
				args[i] = ct.TYPE_UNKNOWN
			} else {
				has_concrete = true
			}
		}
	}
	if !has_concrete {
		return false
	}
	_ctx_alias_stack[_ctx_alias_depth] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = arg_span,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ctx_alias_depth += 1
	return true
}

@(private = "file", require_results)
_type_contains_unmapped_decl_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	if !could_contain_type_variables(c, id) || decl == binder.NODE_REF_NONE {
		return false
	}
	if tp_ast, decl_file := _sig_decl_type_params_ast(c, decl); tp_ast != nil && len(tp_ast.params) > 0 {
		saved_diags := c.diags
		c.diags = nil
		tp_stack: [8]ct.Type_Id = ---
		tps, tp_heap := _resolve_type_param_list_buf(c, decl_file, tp_ast, tp_stack[:])
		c.diags = saved_diags
		defer if tp_heap {
			delete(tps, c.heap_alloc)
		}
		for tp in tps {
			if _type_mentions_target_tp(c, id, tp, 0) {
				return true
			}
		}
	}
	f := binder.get_file(c.pb, decl.file)
	if f != nil && int(decl.node) < len(f.parents) {
		cur := f.parents[decl.node]
		for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 8; step += 1 {
			if ta, is_ta := f.nodes[cur].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil && ta.type_parameters != nil {
				saved_diags := c.diags
				c.diags = nil
				tp_stack: [8]ct.Type_Id = ---
				tps, tp_heap := _resolve_type_param_list_buf(c, decl.file, ta.type_parameters, tp_stack[:])
				c.diags = saved_diags
				defer if tp_heap {
					delete(tps, c.heap_alloc)
				}
				for tp in tps {
					if _type_mentions_target_tp(c, id, tp, 0) {
						return true
					}
				}
				break
			}
			if int(cur) >= len(f.parents) {
				break
			}
			cur = f.parents[cur]
		}
	}
	return false
}

@(private = "file", require_results)
_infer_from_alias_arg_pairs :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	alias_sym: binder.Symbol_Id,
	s_args: []ct.Type_Id,
	t_args: []ct.Type_Id,
	priority: u16,
	any_tainted: ^bool,
) -> (inferred_any: bool, skipped_unknown: bool) {
	n := min(len(s_args), len(t_args))
	if n == 0 {
		return false, false
	}
	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return false, false
	}
	variances, _ := _get_alias_type_param_variances_ex(c, alias_sym, needed_mask)

	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		if s_args[i] == ct.TYPE_UNKNOWN || s_args[i] == ct.TYPE_NONE {
			skipped_unknown = true
			continue
		}
		contra := false
		biv := false
		if i < len(variances) {
			vf := variances[i]
			is_unreliable := (.Unmeasurable in vf) || (.Unreliable in vf)
			base_v := vf & VARIANCE_MASK_BASE
			if !is_unreliable {
				if base_v == {.Independent} {
					continue
				}
				if base_v == {.Contravariant} {
					contra = true
				} else if base_v == {} {
					biv = true
				}
			}
		}
		_infer_types_entry(c, infos, s_args[i], t_args[i], priority, contra, false, biv, any_tainted)
		inferred_any = true
	}
	return inferred_any, skipped_unknown
}

@(private = "file", require_results)
_try_infer_pass0_from_ctx_alias :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	sig: ^ct.Signature,
	entry: ^_Call_Alias_Entry,
	any_tainted: ^bool,
) -> bool {
	if sig == nil || entry == nil || entry.alias_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	_, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_ret == nil || !_ast_is_generic_type_ref(decl_ret) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, sig)
	ret_sym, ret_args, ret_n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, decl_ret, eff_mapper)
	if !ok || ret_sym != entry.alias_sym || ret_n != int(entry.arg_count) {
		return false
	}
	inferred_any, _ := _infer_from_alias_arg_pairs(
		c,
		infos,
		ret_sym,
		entry.args[:entry.arg_count],
		ret_args[:ret_n],
		u16(Inference_Priority.Return_Type),
		any_tainted,
	)
	return inferred_any
}

@(private = "file", require_results)
_try_infer_pass1_arg_from_alias_origin :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_expr: ast.Expr,
	arg_type: ct.Type_Id,
	sig: ^ct.Signature,
	param_idx: int,
	infos: []Inference_Info,
	any_tainted: ^bool,
) -> bool {
	if sig == nil || param_idx < 0 || arg_expr == nil || arg_type < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	p_ann := decl_params.items[param_idx].type_annotation
	if p_ann == nil || !_ast_is_generic_type_ref(p_ann) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, sig)
	p_sym, p_args, p_n, p_ok := _resolve_type_ref_alias_args_buf(c, decl_file, p_ann, eff_mapper)
	if !p_ok || p_n == 0 {
		return false
	}

	// Source alias args from (1) recent Call_Expr return ring, (2) Ident_Ref declaration annotation,
	// or (3) global `alias_origins` for non-intersection aliases.
	s_sym := binder.SYMBOL_ID_NONE
	s_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id
	s_n := 0
	if ret_e, found := _ret_alias_find(c, file_id, ast.expr_span(arg_expr), arg_type); found {
		s_sym = ret_e.alias_sym
		s_args = ret_e.args
		s_n = int(ret_e.arg_count)
	} else if ident, is_id := ast.expr_without_parens(arg_expr).(^ast.Ident_Ref); is_id && ident != nil {
		if id_sym, id_args, id_n, id_ok := _resolve_ident_decl_alias_args(c, file_id, ident); id_ok {
			s_sym = id_sym
			s_args = id_args
			s_n = id_n
		}
	} else if ga_sym, ga_args, ga_ok := _alias_origin_get(&c.variance_cache, arg_type); ga_ok && len(ga_args) > 0 && len(ga_args) <= _ALIAS_ORIGIN_MAX_ARGS {
		s_sym = ga_sym
		for a, i in ga_args {
			s_args[i] = a
		}
		s_n = len(ga_args)
	}
	if s_sym != p_sym || s_n != p_n {
		return false
	}
	inferred_any, _ := _infer_from_alias_arg_pairs(
		c,
		infos,
		p_sym,
		s_args[:s_n],
		p_args[:p_n],
		u16(Inference_Priority.Direct),
		any_tainted,
	)
	return inferred_any
}

@(private = "file", require_results)
_resolve_ident_decl_alias_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ident: ^ast.Ident_Ref,
) -> (alias_sym: binder.Symbol_Id, out_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id, out_n: int, ok: bool) {
	if c == nil || c.pb == nil || ident == nil {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	atom, aok := lookup_pb_atom(c, ident.name)
	if !aok {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id := binder.resolve_name(c.pb, file_id, ident.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	df := binder.get_file(c.pb, decl_ref.file)
	if df == nil || int(decl_ref.node) >= len(df.nodes) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	ann: ast.Ts_Type = nil
	#partial switch n in df.nodes[decl_ref.node] {
	case ^ast.Variable_Declarator:
		if n != nil {
			ann = n.type_annotation
		}
	case ^ast.Formal_Parameter:
		if n != nil {
			ann = n.type_annotation
		}
	}
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	return _resolve_type_ref_alias_args_buf(c, decl_ref.file, ann, ct.MAPPER_ID_NONE)
}

@(private = "file", require_results)
_type_contains_lit_preferring_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if depth >= 4 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			return _type_param_prefers_literal(c, tp)
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_contains_lit_preferring_tparam(c, m, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_lit_preferring_tparam(c, m, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_lit_preferring_tparam(c, el, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, id); is_arr {
			return _type_contains_lit_preferring_tparam(c, elem, tparams, depth + 1)
		}
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_lit_preferring_tparam(c, a, tparams, depth + 1) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _type_contains_lit_preferring_tparam(c, obj.target, tparams, depth + 1) ||
						_mapper_contains_lit_preferring_tparam(c, obj.mapper, tparams, depth + 1) {
						return true
					}
					return false
				}
				props := ct.object_props(&c.store, obj)
				limit := min(len(props), 32)
				for i in 0 ..< limit {
					if _type_contains_lit_preferring_tparam(c, props[i].type_id, tparams, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_contains_lit_preferring_tparam :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_contains_lit_preferring_tparam(c, ct.Type_Id(m.b), tparams, depth + 1)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_contains_lit_preferring_tparam(c, tgt, tparams, depth + 1) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_contains_lit_preferring_tparam(c, ct.Mapper_Id(m.a), tparams, depth + 1) ||
			_mapper_contains_lit_preferring_tparam(c, ct.Mapper_Id(m.b), tparams, depth + 1)
	}
	return false
}

@(private = "package", require_results)
_sig_arg_is_const_context :: proc(c: ^Checker, sig: ^ct.Signature, arg_idx: int) -> bool {
	if sig == nil || len(sig.type_params) == 0 {
		return false
	}
	has_const := false
	for tp in sig.type_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_const {
			has_const = true
			break
		}
	}
	if !has_const {
		return false
	}
	pt, has_p := _sig_param_type_at(c, sig, arg_idx)
	if !has_p {
		return false
	}
	return _type_mentions_const_tparam(c, pt, sig.type_params, 0)
}

@(private = "package")
_Type_Visit_Set :: struct {
	buf: [128]ct.Type_Id,
	len: int,
}

@(private = "package", require_results)
_type_visit_contains :: proc "contextless" (v: ^_Type_Visit_Set, id: ct.Type_Id) -> bool {
	if v == nil {
		return false
	}
	for i in 0 ..< v.len {
		if v.buf[i] == id {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_type_visit_enter :: proc "contextless" (v: ^_Type_Visit_Set, id: ct.Type_Id) -> bool {
	if v == nil {
		return true
	}
	for i in 0 ..< v.len {
		if v.buf[i] == id {
			return false
		}
	}
	if v.len >= len(v.buf) {
		return false
	}
	v.buf[v.len] = id
	v.len += 1
	return true
}

@(private = "file")
_Type_Var_Check_State :: struct {
	visited:        _Type_Visit_Set,
	saw_unresolved: bool,
	overflow:       bool,
}

@(private = "file", require_results)
_id_in_slice :: proc "contextless" (xs: []ct.Type_Id, id: ct.Type_Id) -> bool {
	for x in xs {
		if x == id {
			return true
		}
	}
	return false
}

// O(1)-cached check returning whether `id` can transitively contain any free type variable
// (Type_Parameter, generic operator, or reverse-mapped placeholder).
// Non-generic nominal classes/interfaces immediately return `false` without walking members;
// anonymous/structural object graphs are walked cycle-safely with generic method type params bound.
@(private = "package", require_results)
could_contain_type_variables :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Contains_Type_Variables_Computed in h.object_flags {
		return .Contains_Type_Variables in h.object_flags
	}
	state: _Type_Var_Check_State = ---
	state.visited.len = 0
	state.saw_unresolved = false
	state.overflow = false
	res := _could_contain_type_vars_walk(c, id, &state, nil, nil, 0)
	if res {
		if h2 := ct.store_header(&c.store, id); h2 != nil {
			h2.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		return true
	}
	if !state.overflow && !state.saw_unresolved {
		for i in 0 ..< state.visited.len {
			vid := state.visited.buf[i]
			if vh := ct.store_header(&c.store, vid); vh != nil {
				if vh.kind != .Object ||
					(.Members_Resolved in vh.object_flags) ||
					(.Reference in vh.object_flags) ||
					(.Class in vh.object_flags) ||
					(.Interface in vh.object_flags) {
					vh.object_flags += {.Contains_Type_Variables_Computed}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_could_contain_type_vars_sig :: proc(
	c: ^Checker,
	sid: ct.Sig_Id,
	state: ^_Type_Var_Check_State,
	bound_visited: ^_Type_Visit_Set,
	bound_tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil {
		return false
	}
	next_bound := bound_tparams
	next_bv := bound_visited
	local_bv: _Type_Visit_Set = ---
	bound_stack: [32]ct.Type_Id = ---
	if len(sig.type_params) > 0 {
		bn := 0
		for bp in bound_tparams {
			if bn < len(bound_stack) {
				bound_stack[bn] = bp
				bn += 1
			}
		}
		for tp in sig.type_params {
			if bn < len(bound_stack) {
				bound_stack[bn] = tp
				bn += 1
			}
		}
		next_bound = bound_stack[:bn]
		if bound_visited != nil {
			local_bv.len = bound_visited.len
			for i in 0 ..< bound_visited.len {
				local_bv.buf[i] = bound_visited.buf[i]
			}
		} else {
			local_bv.len = 0
		}
		next_bv = &local_bv
	}
	if sig.return_type == ct.TYPE_NONE {
		state.saw_unresolved = true
	} else if _could_contain_type_vars_walk(c, sig.return_type, state, next_bv, next_bound, depth + 1) {
		return true
	}
	if sig.this_param != ct.TYPE_NONE &&
		_could_contain_type_vars_walk(c, sig.this_param, state, next_bv, next_bound, depth + 1) {
		return true
	}
	if sig.predicate.type_id != ct.TYPE_NONE &&
		_could_contain_type_vars_walk(c, sig.predicate.type_id, state, next_bv, next_bound, depth + 1) {
		return true
	}
	for p in sig.params {
		if _could_contain_type_vars_walk(c, p.type_id, state, next_bv, next_bound, depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_could_contain_type_vars_walk :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	state: ^_Type_Var_Check_State,
	bound_visited: ^_Type_Visit_Set,
	bound_tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if depth >= 16 {
		state.overflow = true
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Contains_Type_Variables_Computed in h.object_flags {
		if .Contains_Type_Variables not_in h.object_flags {
			return false
		}
		if len(bound_tparams) == 0 {
			return true
		}
	}

	if len(bound_tparams) == 0 {
		if _type_visit_contains(&state.visited, id) {
			return false
		}
		if !_type_visit_enter(&state.visited, id) {
			state.overflow = true
			return true
		}
	} else {
		if _type_visit_contains(&state.visited, id) || _type_visit_contains(bound_visited, id) {
			return false
		}
		if bound_visited != nil && !_type_visit_enter(bound_visited, id) {
			state.overflow = true
			return true
		}
	}

	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	case .Type_Parameter:
		return !_id_in_slice(bound_tparams, id)
	case .Mapped, .Conditional:
		return true
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _could_contain_type_vars_walk(c, ix.target, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _could_contain_type_vars_walk(c, ia.object_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, ia.index_type, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _could_contain_type_vars_walk(c, sub.base_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, sub.constraint, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _could_contain_type_vars_walk(c, sm.target, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _could_contain_type_vars_walk(c, t, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			if len(tup.elem_types) == 0 && (len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0) {
				if _is_pending_deferred_type(c, id) {
					state.saw_unresolved = true
					return true
				}
			}
			for el in tup.elem_types {
				if _could_contain_type_vars_walk(c, el, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _could_contain_type_vars_walk(c, m, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _could_contain_type_vars_walk(c, m, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Object:
		if .Reverse_Mapped in h.object_flags {
			return true
		}
		obj := ct.store_object(&c.store, id)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if a == ct.TYPE_NONE {
					state.saw_unresolved = true
					return true
				}
				if _could_contain_type_vars_walk(c, a, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
			return false
		}
		if (.Interface in h.object_flags) {
			return len(ct.object_type_params(&c.store, obj)) > 0 || obj.outer_type_param_count > 0 || obj.mapper != ct.MAPPER_ID_NONE
		}
		if .Class in h.object_flags {
			if !_is_local_class_object(c, h) {
				return len(ct.object_type_params(&c.store, obj)) > 0 || obj.outer_type_param_count > 0 || obj.mapper != ct.MAPPER_ID_NONE
			}
		}
		if .Members_Resolved not_in h.object_flags {
			state.saw_unresolved = true
			return true
		}
		for a in ct.object_type_args(&c.store, obj) {
			if _could_contain_type_vars_walk(c, a, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _could_contain_type_vars_walk(c, p.type_id, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE &&
				_could_contain_type_vars_walk(c, p.write_type_id, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _could_contain_type_vars_walk(c, ii.key_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, ii.value_type, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if _could_contain_type_vars_sig(c, sid, state, bound_visited, bound_tparams, depth) {
				return true
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if _could_contain_type_vars_sig(c, sid, state, bound_visited, bound_tparams, depth) {
				return true
			}
		}
		return false
	}
	return false
}

// Matches `tsgo`'s `isConstTypeVariable`: returns true ONLY when `id` itself is a direct
// const type variable context (a `const` type param, union/intersection containing one,
// indexed access into one, conditional constrained to one, substitution of one, homomorphic
// mapped type over one, or variadic tuple `[...T]`). NEVER recurses into object properties,
// type reference arguments (`Array<T>`, `Box<T>`), or fixed tuple slots (`[T, number]`).
@(private = "file", require_results)
_type_mentions_const_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 5 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			tpd := ct.store_type_param(&c.store, tp)
			return tpd != nil && tpd.is_const
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_const_tparam(c, m, tparams, depth, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_const_tparam(c, m, tparams, depth, v) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_const_tparam(c, ia.object_type, tparams, depth + 1, v)
		}
	case .Conditional:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _type_mentions_const_tparam(c, base, tparams, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			return _type_mentions_const_tparam(c, sub.base_type, tparams, depth, v)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el, i in tup.elem_types {
				if i < len(tup.elem_flags) && (.Variadic in tup.elem_flags[i]) {
					if _type_mentions_const_tparam(c, el, tparams, depth, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				return _type_mentions_const_tparam(c, tgt, tparams, depth, v)
			}
		}
	}
	return false
}

// Structural check used ONLY to decide whether Pass 1 should forward `pt` as contextual
// type so inner properties/elements whose own contextual type is `const T` receive it.
@(private = "file", require_results)
_type_contains_const_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 6 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			tpd := ct.store_type_param(&c.store, tp)
			return tpd != nil && tpd.is_const
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_contains_const_tparam(c, m, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_const_tparam(c, m, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_const_tparam(c, el, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_const_tparam(c, a, tparams, depth + 1, v) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _type_contains_const_tparam(c, obj.target, tparams, depth + 1, v) ||
						_mapper_contains_const_tparam(c, obj.mapper, tparams, depth + 1, v) {
						return true
					}
					return false
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_contains_const_tparam(c, p.type_id, tparams, depth + 1, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				if _type_contains_const_tparam(c, tgt, tparams, depth + 1, v) {
					return true
				}
			}
			if _type_contains_const_tparam(c, md.template_type, tparams, depth + 1, v) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_param_references_const_param :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 5 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	if info := _find_inference_info(infos, id); info != nil {
		return info.is_const_param
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _param_references_const_param(c, m, infos, depth, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _param_references_const_param(c, m, infos, depth, v) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _param_references_const_param(c, ia.object_type, infos, depth + 1, v)
		}
	case .Conditional:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _param_references_const_param(c, base, infos, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			return _param_references_const_param(c, sub.base_type, infos, depth, v)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el, i in tup.elem_types {
				if i < len(tup.elem_flags) && (.Variadic in tup.elem_flags[i]) {
					if _param_references_const_param(c, el, infos, depth, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				return _param_references_const_param(c, tgt, infos, depth, v)
			}
		}
	}
	return false
}

// Erase a generic source signature's type parameters to their base constraints (or `unknown`),
// matching `tsgo`'s `getBaseSignature` during `inferFromSignatures`.
@(private = "file", require_results)
_erase_sig_to_base_constraints :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	if len(tps) == 0 {
		return sig_id
	}
	rep_stack: [8]ct.Type_Id = ---
	reps, rep_heap := _stack_or_heap_alloc(ct.Type_Id, rep_stack[:], len(tps), c.heap_alloc)
	defer if rep_heap {
		delete(reps, c.heap_alloc)
	}
	if len(reps) != len(tps) {
		return sig_id
	}
	for tp, i in tps {
		con := get_type_param_constraint(c, tp)
		if con != ct.TYPE_NONE && con != tp {
			if i > 0 {
				pm, _ := ct.make_array_mapper(&c.store, tps[:i], reps[:i])
				con = instantiate_type(c, con, pm)
			}
			reps[i] = con
		} else {
			reps[i] = ct.TYPE_UNKNOWN
		}
	}
	mapper, m_err := ct.make_array_mapper(&c.store, tps, reps)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

// Erase a generic target signature's local type parameters (that are not active inference targets)
// to `unknown`, matching `tsgo`'s `getErasedSignature` during `inferFromSignatures`.
@(private = "file", require_results)
_erase_sig_local_tparams :: proc(c: ^Checker, sig_id: ct.Sig_Id, infos: []Inference_Info) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	local_stack: [8]ct.Type_Id = ---
	rep_stack: [8]ct.Type_Id = ---
	locals, l_heap := _stack_or_heap_alloc(ct.Type_Id, local_stack[:], len(tps), c.heap_alloc)
	reps, r_heap := _stack_or_heap_alloc(ct.Type_Id, rep_stack[:], len(tps), c.heap_alloc)
	defer {
		if l_heap {
			delete(locals, c.heap_alloc)
		}
		if r_heap {
			delete(reps, c.heap_alloc)
		}
	}
	n := 0
	for tp in tps {
		if _find_inference_info(infos, tp) != nil {
			continue
		}
		if n < len(locals) {
			locals[n] = tp
			reps[n] = ct.TYPE_UNKNOWN
			n += 1
		}
	}
	if n == 0 {
		return sig_id
	}
	mapper, m_err := ct.make_array_mapper(&c.store, locals[:n], reps[:n])
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

@(private = "file", require_results)
_mapper_contains_const_tparam :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_contains_const_tparam(c, ct.Type_Id(m.b), tparams, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_contains_const_tparam(c, tgt, tparams, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_contains_const_tparam(c, ct.Mapper_Id(m.a), tparams, depth + 1, visited) ||
			_mapper_contains_const_tparam(c, ct.Mapper_Id(m.b), tparams, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_any_info :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_any_info(c, ct.Type_Id(m.b), infos, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_info(c, tgt, infos, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_info(c, ct.Mapper_Id(m.a), infos, depth + 1, visited) ||
			_mapper_targets_mention_any_info(c, ct.Mapper_Id(m.b), infos, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_type_mentions_any_info :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 10 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	if _find_inference_info(infos, id) != nil {
		return true
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_any_info(c, m, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_any_info(c, m, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for e in tup.elem_types {
				if _type_mentions_any_info(c, e, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _type_mentions_any_info(c, t, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _type_mentions_any_info(c, sm.target, infos, depth + 1, v)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			return _type_mentions_any_info(c, md.constraint_type, infos, depth + 1, v) ||
				_type_mentions_any_info(c, md.template_type, infos, depth + 1, v)
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _type_mentions_any_info(c, ix.target, infos, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_any_info(c, ia.object_type, infos, depth + 1, v) ||
				_type_mentions_any_info(c, ia.index_type, infos, depth + 1, v)
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_info(c, a, infos, depth + 1, v) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					has_placeholder := false
					for &info in infos {
						if ct.store_kind(&c.store, info.type_param) != .Type_Parameter {
							has_placeholder = true
							break
						}
					}
					if has_placeholder {
						// Reverse-mapped inference looks for a synthesized `T[K]` `.Indexed_Access`
						// placeholder that only appears after applying `obj.mapper` to `obj.target`.
						ensure_object_members_resolved(c, id)
						obj = ct.store_object(&c.store, id)
						if obj == nil {
							return false
						}
					} else {
						if _type_mentions_any_info(c, obj.target, infos, depth + 1, v) ||
							_mapper_targets_mention_any_info(c, obj.mapper, infos, depth + 1, v) {
							return true
						}
						return false
					}
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_mentions_any_info(c, p.type_id, infos, depth + 1, v) {
						return true
					}
				}
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_mentions_any_info(c, ii.key_type, infos, depth + 1, v) ||
						_type_mentions_any_info(c, ii.value_type, infos, depth + 1, v) {
						return true
					}
				}
				for sid in ct.object_call_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if _type_mentions_any_info(c, sig.return_type, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.this_param, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.predicate.type_id, infos, depth + 1, v) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_any_info(c, prm.type_id, infos, depth + 1, v) {
								return true
							}
						}
					}
				}
				for sid in ct.object_construct_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if _type_mentions_any_info(c, sig.return_type, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.this_param, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.predicate.type_id, infos, depth + 1, v) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_any_info(c, prm.type_id, infos, depth + 1, v) {
								return true
							}
						}
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_type_param_top_level_in_return :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	tp: ct.Type_Id,
) -> bool {
	if sig == nil {
		return false
	}
	if sig.predicate.kind != .None && sig.predicate.type_id != ct.TYPE_NONE {
		return _is_tp_top_level_in_type(c, sig.predicate.type_id, tp, 0)
	}
	return _is_tp_top_level_in_type(c, sig.return_type, tp, 0)
}

@(private = "file", require_results)
_is_tp_top_level_in_type :: proc(c: ^Checker, t, tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 4 || t == ct.TYPE_NONE {
		return false
	}
	if t == tp {
		return true
	}
	k := ct.store_kind(&c.store, t)
	if k == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _is_tp_top_level_in_type(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_tp_top_level_in_type(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Conditional {
		if cd := ct.store_conditional(&c.store, t); cd != nil {
			return _is_tp_top_level_in_type(c, cd.true_type, tp, depth + 1) ||
				_is_tp_top_level_in_type(c, cd.false_type, tp, depth + 1)
		}
	}
	return false
}

// Unwrap a single generic call signature on `contextual_return_type` (`<A...>(...) => ...`)
// into a non-generic signature with the same parameter/return types so Pass 0 infers
// outer type parameters to the rigid `<A...>` type parameters instead of erasing `<A...>` to `unknown`
// (matching tsgo `checker.go:9519-9524`, e.g. `const f: <A>(x: A) => A[] = wrap(x => [x])`).
@(private = "file", require_results)
_unwrap_generic_contextual_return_for_pass0 :: proc(
	c: ^Checker,
	ctx_ret: ct.Type_Id,
	sig_ret: ct.Type_Id,
) -> ct.Type_Id {
	if ctx_ret < ct.TYPE_FIRST_DYNAMIC || sig_ret < ct.TYPE_FIRST_DYNAMIC {
		return ctx_ret
	}
	if ct.store_kind(&c.store, ctx_ret) != .Object || ct.store_kind(&c.store, sig_ret) != .Object {
		return ctx_ret
	}
	ensure_object_members_resolved(c, ctx_ret)
	ensure_object_members_resolved(c, sig_ret)
	cobj := ct.store_object(&c.store, ctx_ret)
	sobj := ct.store_object(&c.store, sig_ret)
	if cobj == nil || sobj == nil {
		return ctx_ret
	}
	ccalls := ct.object_call_sigs(&c.store, cobj)
	scalls := ct.object_call_sigs(&c.store, sobj)
	if len(ccalls) != 1 || len(scalls) != 1 {
		return ctx_ret
	}
	csig_ptr := ct.store_signature(&c.store, ccalls[0])
	ssig_ptr := ct.store_signature(&c.store, scalls[0])
	if csig_ptr == nil || ssig_ptr == nil || len(csig_ptr.type_params) == 0 || len(ssig_ptr.type_params) > 0 {
		return ctx_ret
	}
	unwrapped := csig_ptr^
	unwrapped.type_params = nil
	unwrapped.target = ct.SIG_ID_NONE
	unwrapped.mapper = ct.MAPPER_ID_NONE
	sid, err := ct.store_add_signature(&c.store, unwrapped)
	if err != nil {
		return ctx_ret
	}
	obj_id, oerr := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if oerr != nil {
		return ctx_ret
	}
	sigs := [1]ct.Sig_Id{sid}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

// When passing a generic function value (e.g. `list: <T>(a: T) => T[]`, `box`, `zip`) to a
// higher-order generic call whose Pass 0 / Pass 1 already supplied concrete/rigid types for
// the callback's parameter types (e.g. `compose(list, box)` under `<T>(x: T) => Box<T[]>`),
// instantiate the generic function argument against the partial contextual target signature!
@(private = "file", require_results)
_try_instantiate_generic_fn_arg_with_partial_ctx :: proc(
	c: ^Checker,
	arg_t: ct.Type_Id,
	pt: ct.Type_Id,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
	sig: ^ct.Signature,
) -> (ct.Type_Id, bool) {
	if arg_t < ct.TYPE_FIRST_DYNAMIC || pt < ct.TYPE_FIRST_DYNAMIC {
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, arg_t) != .Object || ct.store_kind(&c.store, pt) != .Object {
		return ct.TYPE_NONE, false
	}
	ensure_object_members_resolved(c, arg_t)
	aobj := ct.store_object(&c.store, arg_t)
	if aobj == nil {
		return ct.TYPE_NONE, false
	}
	acalls := ct.object_call_sigs(&c.store, aobj)
	if len(acalls) != 1 {
		return ct.TYPE_NONE, false
	}
	asig := ct.store_signature(&c.store, acalls[0])
	if asig == nil || len(asig.type_params) == 0 {
		return ct.TYPE_NONE, false
	}
	pm := _build_partial_inference_mapper(c, tparams, infos, sig)
	if pm == ct.MAPPER_ID_NONE {
		return ct.TYPE_NONE, false
	}
	inst_pt := instantiate_type(c, pt, pm)
	if inst_pt == ct.TYPE_NONE || ct.store_kind(&c.store, inst_pt) != .Object {
		return ct.TYPE_NONE, false
	}
	ensure_object_members_resolved(c, inst_pt)
	pobj := ct.store_object(&c.store, inst_pt)
	if pobj == nil {
		return ct.TYPE_NONE, false
	}
	pcalls := ct.object_call_sigs(&c.store, pobj)
	if len(pcalls) != 1 {
		return ct.TYPE_NONE, false
	}
	psig := ct.store_signature(&c.store, pcalls[0])
	if psig == nil || len(psig.type_params) > 0 || !_sig_has_concrete_non_any_param(c, psig) {
		return ct.TYPE_NONE, false
	}
	// Require all target params to be free of unfixed outer inference variables.
	for p in psig.params {
		if _type_mentions_any_info(c, p.type_id, infos, 0) {
			return ct.TYPE_NONE, false
		}
	}
	inst_sid, ok := instantiate_generic_sig_for_target(c, acalls[0], psig, false, false)
	if !ok {
		return ct.TYPE_NONE, false
	}
	new_obj, oerr := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if oerr != nil {
		return ct.TYPE_NONE, false
	}
	sigs := [1]ct.Sig_Id{inst_sid}
	_ = ct.object_freeze_members(&c.store, new_obj, nil, sigs[:])
	return new_obj, true
}

@(private = "file", require_results)
_strip_undefined_for_infer :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil {
		return id
	}
	kept, err := make([dynamic]ct.Type_Id, 0, len(u.types), c.heap_alloc)
	if err != nil {
		return id
	}
	defer delete(kept)
	for m in u.types {
		if m != ct.TYPE_UNDEFINED {
			_, _ = append(&kept, m)
		}
	}
	if len(kept) == 0 {
		return id
	}
	res, _ := ct.make_union(&c.store, kept[:])
	return res
}
