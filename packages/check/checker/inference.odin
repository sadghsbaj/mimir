#+vet explicit-allocators
// Generic call inference lattice, memo caches, deadreturn walk, and multi-pass call inference driver.
package checker

import "core:mem"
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

@(private = "package")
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

@(private = "package", require_results)
_pack_infer_visit_key :: #force_inline proc "contextless" (
	source, target: ct.Type_Id,
	contravariant: bool,
) -> u64 {
	return (u64(1 if contravariant else 0) << 63) | (u64(source & 0x7FFF_FFFF) << 32) | u64(target)
}

@(private = "package", require_results)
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

@(private = "package")
INFER_WALK_MIN_STEPS :: u32(16)

@(private = "package")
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

@(private = "package", require_results)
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

@(private = "package")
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

@(private = "package", require_results)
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

@(private = "package", require_results)
_infer_walk_key_len :: proc "contextless" (infos: []Inference_Info) -> int {
	n := 4
	for &info in infos {
		n += 5 + len(info.candidates) + len(info.contra_candidates)
	}
	return n
}

@(private = "package")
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

@(private = "package", require_results)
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

@(private = "package")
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

@(private = "package")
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
				} else if _expr_is_unparameterized_call_or_new(a) {
					if has_concrete_return_ctx || _sig_param_ast_is_generic_type_ref(c, sig, idx) {
						// Bypass memo pre-pass so Pass 0 contextual return type / generic type-alias parameter context
						// flows into nested unparameterized generic calls like `andFilter<Row>(notFilter(fieldFilter("id", "u1")))`
						// or `create<State>()(persist(...))`!
						can_memo = false
					} else if idx > 0 {
						if pt_m, has_pm := _sig_param_type_at(c, sig, idx); has_pm && could_contain_type_variables(c, pt_m) {
							// Bypass memo pre-pass so earlier Pass-1 inferred outer candidates can
							// contextually type inline generic `new`/call arguments (e.g. `new Proxy(x, new MyHandler())`).
							can_memo = false
						}
					}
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
		pref_lit := is_const || _type_param_prefers_literal(c, tp)
		if !pref_lit {
			if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE &&
				_type_contains_lit_preferring_tparam(c, con, tparams, 0) {
				pref_lit = true
			}
		}
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const,
			prefer_literal = pref_lit,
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

	// Snapshot Pass-0 contextual return-type candidates so that if a higher-priority
	// argument inference (e.g. partial reverse-mapped `{ [K in keyof T]?: ... }`) fails
	// the type parameter's constraint, constraint clamping can recover the valid contextual
	// return type before falling back to the raw base constraint.
	p0_ret_stack: [8]ct.Type_Id = ---
	p0_ret_fallbacks, p0_ret_heap := _stack_or_heap_alloc(ct.Type_Id, p0_ret_stack[:], n_tp, c.heap_alloc)
	defer if p0_ret_heap {
		delete(p0_ret_fallbacks, c.heap_alloc)
	}
	for &info, i in infos {
		if info.priority == u16(Inference_Priority.Return_Type) && _info_has_candidates(&info) {
			p0_ret_fallbacks[i] = _resolve_inference_info(c, &info, sig, infos)
		} else {
			p0_ret_fallbacks[i] = ct.TYPE_NONE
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
	inferred_variadic_rest := false
	_Deferred_Generic_Fn_Arg :: struct {
		expr:      ast.Expr,
		at:        ct.Type_Id,
		pt:        ct.Type_Id,
		param_idx: int,
	}
	def_gen_stack: [4]_Deferred_Generic_Fn_Arg
	def_gen_count := 0
	def_gen_heap: [dynamic]_Deferred_Generic_Fn_Arg
	def_gen_use_heap := false
	defer if def_gen_use_heap {
		delete(def_gen_heap)
	}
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
			inferred_variadic_rest = true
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
					if !used_p0_ctx && _expr_is_unparameterized_call_or_new(a) && could_contain_type_variables(c, pt) {
						// Pool D8: If earlier Pass-1 arguments (or `this`) have already inferred candidates for
						// outer inference variables mentioned in `pt` (e.g. `new Proxy(x, new MyHandler())` after
						// arg 0 already inferred `T = Subquery`), instantiate `pt` with those candidates and pass
						// it as the contextual type for this inline generic `new`/call argument (only when no
						// uninstantiated outer inference variables remain in the instantiated contextual type).
						has_ready_tp := false
						for &info in infos {
							if (info.inferred_type != ct.TYPE_NONE || _info_has_candidates(&info)) &&
								_type_mentions_target_tp(c, pt, info.type_param, 0) {
								has_ready_tp = true
								break
							}
						}
						if has_ready_tp {
							p1_mapper := _build_partial_inference_mapper(c, tparams, infos, sig)
							if p1_mapper != ct.MAPPER_ID_NONE {
								p1_pt := instantiate_type(c, pt, p1_mapper)
								if p1_pt != pt && p1_pt != ct.TYPE_NONE && !_type_mentions_any_info(c, p1_pt, infos, 0) {
									pass1_ctx = p1_pt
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
				// Defer non-context-sensitive generic function arguments (e.g. `call(b, f)` / `callRev(f, b)`
				// with `f: <T>(...) => ...` against `(obj: TObj, ...args: TArgs) => TRet`) until after Pass 1
				// (including empty variadic rest inference) finishes so all sibling type params are ready!
				if _should_defer_generic_fn_arg(c, at, pt, infos) {
					item := _Deferred_Generic_Fn_Arg{
						expr      = a,
						at        = at,
						pt        = pt,
						param_idx = param_idx - 1,
					}
					if !def_gen_use_heap {
						if def_gen_count < len(def_gen_stack) {
							def_gen_stack[def_gen_count] = item
							def_gen_count += 1
						} else {
							def_gen_heap, _ = make([dynamic]_Deferred_Generic_Fn_Arg, 0, 8, c.heap_alloc)
							for di in 0 ..< def_gen_count {
								_, _ = append(&def_gen_heap, def_gen_stack[di])
							}
							_, _ = append(&def_gen_heap, item)
							def_gen_use_heap = true
						}
					} else {
						_, _ = append(&def_gen_heap, item)
					}
					continue
				}
				// Instantiate a passed generic function (e.g. `xs.map(identity)`, `compose(list, box)`,
				// `const f: <A>(x: A) => A[] = wrap(list)`) against the partial Pass-0/Pass-1 contextual
				// parameter type so higher-order generic callbacks infer their type parameters cleanly!
				if ct.store_kind(&c.store, at) == .Object && ct.store_kind(&c.store, pt) == .Object {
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

	// Infer empty tuple `[]` for a variadic rest type parameter when zero rest arguments were passed
	// (e.g. `call(b, f)` where `call<TObj, TArgs extends any[], TRet>(obj: TObj, fn: (obj: TObj, ...args: TArgs) => TRet, ...args: TArgs)`).
	if has_variadic_rest && !inferred_variadic_rest && param_idx >= fixed_param_count {
		rest_t := sig.params[len(sig.params) - 1].type_id
		if !_is_no_infer_type(c, rest_t) {
			in_const := _param_references_const_param(c, rest_t, infos, 0)
			empty_tup := eval_tuple_type(c, nil, nil, nil, in_const)
			_infer_types_entry(c, infos, empty_tup, rest_t, u16(Inference_Priority.Direct), false)
		}
	}

	// Run deferred generic function arguments now that Pass 1 (including empty variadic rest inference) has populated sibling infos.
	def_gen_slice := def_gen_heap[:] if def_gen_use_heap else def_gen_stack[:def_gen_count]
	for &dg in def_gen_slice {
		dg_at := dg.at
		if inst_at, ok := _try_instantiate_generic_fn_arg_with_partial_ctx(c, dg_at, dg.pt, tparams, infos, sig); ok {
			dg_at = inst_at
		}
		if !_try_infer_pass1_arg_from_alias_origin(c, file_id, dg.expr, dg_at, sig, dg.param_idx, infos, &any_infer_tainted) {
			_infer_types_entry(c, infos, dg_at, dg.pt, u16(Inference_Priority.Direct), false, false, false, &any_infer_tainted)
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
				first_param_user := -1
				for j in 0 ..< p2_count {
					if is_ret_prio && !_expr_is_fn_like(p2_args[j].expr) {
						continue
					}
					if _p2_arg_params_mention_tp(c, p2_args[j].expr, p2_args[j].pt, info.type_param) {
						first_param_user = j
						break
					}
				}
				if first_param_user >= 0 {
					// If an earlier Pass 2 callback (e.g. `pf1: (u2: U) => T` before `pf2: (t2: T) => U`)
					// can still contribute a return-type candidate to `info.type_param` before `first_param_user`
					// needs it, defer fixing `info` until after that earlier callback runs!
					earlier_contributor := false
					for k in 0 ..< first_param_user {
						if _type_mentions_target_tp(c, p2_args[k].pt, info.type_param, 0) {
							earlier_contributor = true
							break
						}
					}
					if !earlier_contributor {
						info.is_fixed = true
						info.inferred_type = _resolve_inference_info(c, &info, sig, infos)
					}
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

	fb_stack: [8]ct.Type_Id = ---
	fallbacks, fb_heap := _stack_or_heap_alloc(ct.Type_Id, fb_stack[:], n_tp, c.heap_alloc)
	defer if fb_heap {
		delete(fallbacks, c.heap_alloc)
	}
	for i in 0 ..< len(fallbacks) {
		fallbacks[i] = ct.TYPE_NONE
	}

	for &info, i in infos {
		resolved := info.inferred_type
		if resolved == ct.TYPE_NONE && _info_has_candidates(&info) {
			fb: ct.Type_Id
			resolved, fb = _resolve_inference_info_with_fallback(c, &info, sig, infos)
			if i < len(fallbacks) {
				fallbacks[i] = fb
			}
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
		} else if info.priority == u16(Inference_Priority.Return_Type) {
			// When inferred solely from low-priority `Return_Type`, check both the instantiated
			// constraint and any type-parameter default:
			// 1. If the Return_Type candidate fails its constraint, prefer the instantiated default
			//    (when valid) before falling back to the constraint (e.g. `startW(setW(date, 1))`
			//    where `R extends Date = D` received `Date | number | string`).
			// 2. If the type parameter has a strictly more specific instantiated default (and appeared
			//    only covariantly in the return type), prefer the default over a wider constraint/union
			//    contextual return type (e.g. `D <: Date` in `setW<D, R = D>(date, 1)`), while still
			//    preserving concrete contextual annotations like `SubDate` or `Result<number, string>`.
			tp := info.type_param
			tpd := ct.store_type_param(&c.store, tp)
			con := get_type_param_constraint(c, tp)
			con_inst := ct.TYPE_NONE
			if con != ct.TYPE_NONE {
				con_inst = con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
			}
			def_inst := ct.TYPE_NONE
			if tpd != nil && tpd.default_type != ct.TYPE_NONE {
				def_inst = tpd.default_type
				if i > 0 {
					dm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					def_inst = instantiate_type(c, def_inst, dm)
				}
			}
			reg_res := ct.get_regular_type(&c.store, resolved)
			if con_inst != ct.TYPE_NONE && !is_type_assignable_to(c, reg_res, con_inst) {
				if def_inst != ct.TYPE_NONE && is_type_assignable_to(c, ct.get_regular_type(&c.store, def_inst), con_inst) {
					resolved = def_inst
				} else {
					resolved = con_inst
				}
			} else if def_inst != ct.TYPE_NONE && len(info.contra_candidates) == 0 {
				reg_def := ct.get_regular_type(&c.store, def_inst)
				def_ok := con_inst == ct.TYPE_NONE || is_type_assignable_to(c, reg_def, con_inst)
				// Use strict `.Subtype` (not `.Assignable`) for `reg_def <: reg_res` so target
				// deferred indexed accesses (e.g. `I['out']`) are NOT unwrapped to their base
				// constraint (`{} | undefined`) and clobbered by a default `{}`!
				if def_ok &&
					(def_inst != ct.TYPE_NEVER || resolved == ct.TYPE_UNKNOWN) &&
					is_type_subtype_of(c, reg_def, reg_res) &&
					!is_type_assignable_to(c, reg_res, reg_def) {
					resolved = def_inst
				}
			}
		}

		inferred[i] = resolved
		info.inferred_type = resolved
	}

	// Clamp any inferred type parameter (except `any`/`error`/`never`) that fails its
	// instantiated constraint to the fallback (if valid) or instantiated constraint
	// (matching `tsgo` `getInferredType` at `inference.go:1375-1399`), WITHOUT excess
	// property checks on inferred fresh object-literal unions (`typeArgInference2.ts`).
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
			if _relate_types(c, reg_inf, inst_con, .Assignable, false) == .False {
				clamped := inst_con
				if i < len(fallbacks) && fallbacks[i] != ct.TYPE_NONE {
					reg_fb := ct.get_regular_type(&c.store, fallbacks[i])
					if _relate_types(c, reg_fb, inst_con, .Assignable, false) != .False {
						clamped = fallbacks[i]
					}
				} else if i < len(p0_ret_fallbacks) && p0_ret_fallbacks[i] != ct.TYPE_NONE {
					reg_p0 := ct.get_regular_type(&c.store, p0_ret_fallbacks[i])
					if _relate_types(c, reg_p0, inst_con, .Assignable, false) != .False {
						clamped = p0_ret_fallbacks[i]
					}
				}
				inferred[i] = clamped
				infos[i].inferred_type = clamped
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

@(private = "package", require_results)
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
	if ct.store_kind(&c.store, target) == .Intersection {
		if inter := ct.store_intersection(&c.store, target); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_infer_non_sensitive_subexprs(c, file_id, infos, expr, m, depth + 1)
			}
			return
		}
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
			if md := _ensure_mapped_template_populated(c, target); md != nil && md.template_type != ct.TYPE_NONE {
				data := md^
				con := data.constraint_type
				if data.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, con) != .Index {
					con = instantiate_type(c, con, data.mapper)
				}
				if ct.store_kind(&c.store, con) == .Index {
					if idx := ct.store_index_type(&c.store, con); idx != nil {
						t_param := idx.target
						if data.mapper != ct.MAPPER_ID_NONE {
							t_param = instantiate_type(c, t_param, data.mapper)
						}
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
				prop_ctx := prop_target if (in_const || _prop_target_has_tuple_context(c, prop_target, op.value, 0)) else ct.TYPE_NONE
				val_t := check_expr(c, file_id, op.value, prop_ctx)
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
		// Intra-expression Pass 1 for homomorphic mapped types over tuple-like targets
		// (e.g. `Results<T> & Errors<E>` where `T extends { 0: unknown }` receives `[{ data: "foo", onSuccess: d => ..., error: 404, onError: e => ... }]`).
		if ct.store_kind(&c.store, target) == .Mapped {
			if md := _ensure_mapped_template_populated(c, target); md != nil && md.template_type != ct.TYPE_NONE {
				data := md^
				con := data.constraint_type
				if data.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, con) != .Index {
					con = instantiate_type(c, con, data.mapper)
				}
				if ct.store_kind(&c.store, con) == .Index {
					if idx := ct.store_index_type(&c.store, con); idx != nil {
						t_param := idx.target
						if data.mapper != ct.MAPPER_ID_NONE {
							t_param = instantiate_type(c, t_param, data.mapper)
						}
						if t_info := _find_inference_info(infos, t_param); t_info != nil && !t_info.is_fixed && len(e.elements) > 0 {
							el_stack: [16]ct.Type_Id = ---
							fl_stack: [16]ct.Tuple_Elem_Flags = ---
							el_types, el_heap := _stack_or_heap_alloc(ct.Type_Id, el_stack[:], len(e.elements), c.heap_alloc)
							el_flags, fl_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, fl_stack[:], len(e.elements), c.heap_alloc)
							defer {
								if el_heap {
									delete(el_types, c.heap_alloc)
								}
								if fl_heap {
									delete(el_flags, c.heap_alloc)
								}
							}
							if len(el_types) == len(e.elements) && len(el_flags) == len(e.elements) {
								save_const := c.in_const_context
								tmpl_ctx := ct.TYPE_NONE
								if t_info.is_const_param {
									c.in_const_context = true
									tmpl_ctx = instantiate_type(c, data.template_type, data.mapper)
								}
								all_elems_ok := true
								for raw_el, i in e.elements {
									sub, is_sub := ast.array_elem_as_expr(raw_el)
									if !is_sub || sub == nil {
										all_elems_ok = false
										break
									}
									if !_is_context_sensitive_expr(sub) {
										raw_v := check_expr(c, file_id, sub, tmpl_ctx)
										el_types[i] = ct.get_regular_type(&c.store, raw_v) if c.in_const_context else widen_fresh_type(c, raw_v)
									} else if sub_obj, is_sub_obj := ast.expr_without_parens(sub).(^ast.Object_Expr); is_sub_obj && sub_obj != nil {
										if p_obj, p_ok := _build_non_sensitive_object_type(c, file_id, sub_obj, 1, tmpl_ctx); p_ok {
											el_types[i] = p_obj
										} else {
											all_elems_ok = false
											break
										}
									} else {
										all_elems_ok = false
										break
									}
									el_flags[i] = {.Required}
								}
								c.in_const_context = save_const
								if all_elems_ok {
									partial_tup := eval_tuple_type(c, el_types, el_flags, nil, false)
									if rev, rev_ok := _reverse_infer_homomorphic_mapped(c, partial_tup, data, t_param); rev_ok {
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
_prop_target_has_tuple_context :: proc(
	c: ^Checker,
	target: ct.Type_Id,
	expr: ast.Expr,
	depth: int,
) -> bool {
	if target == ct.TYPE_NONE || depth >= 4 {
		return false
	}
	if depth == 0 && expr != nil {
		#partial switch _ in ast.expr_without_parens(expr) {
		case ^ast.Array_Expr, ^ast.Arrow_Function_Expr, ^ast.Function_Node, ^ast.Conditional_Expr, ^ast.Logical_Expr, ^ast.Object_Expr:
		case:
			return false
		}
	}
	k := ct.store_kind(&c.store, target)
	#partial switch k {
	case .Tuple:
		return true
	case .Substitution:
		if sub := ct.store_substitution(&c.store, target); sub != nil && sub.base_type != target {
			return _prop_target_has_tuple_context(c, sub.base_type, nil, depth + 1)
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, target); con != ct.TYPE_NONE && con != target {
			return _prop_target_has_tuple_context(c, con, nil, depth + 1)
		}
	case .Union:
		if u := ct.store_union(&c.store, target); u != nil {
			for m in u.types {
				if _prop_target_has_tuple_context(c, m, nil, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, target); inter != nil {
			for m in inter.types {
				if _prop_target_has_tuple_context(c, m, nil, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		h := ct.store_header(&c.store, target)
		if h == nil {
			return false
		}
		if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
			if ref_obj := ct.store_object(&c.store, target); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
				ensure_object_members_resolved(c, ref_obj.target)
				if tobj := ct.store_object(&c.store, ref_obj.target); tobj != nil && len(ct.object_call_sigs(&c.store, tobj)) == 0 {
					return false
				}
			}
		}
		ensure_object_members_resolved(c, target)
		obj := ct.store_object(&c.store, target)
		if obj == nil {
			return false
		}
		obj_calls := ct.object_call_sigs(&c.store, obj)
		if len(obj_calls) == 0 {
			return false
		}
		sigs_stack: [8]ct.Sig_Id = ---
		call_sigs, sigs_heap := _stack_or_heap_copy(obj_calls, sigs_stack[:], c.heap_alloc)
		defer if sigs_heap {
			delete(call_sigs, c.heap_alloc)
		}
		for sid in call_sigs {
			if sig := ct.store_signature(&c.store, sid); sig != nil && sig.return_type != ct.TYPE_NONE {
				if _prop_target_has_tuple_context(c, sig.return_type, nil, depth + 1) {
					return true
				}
			}
		}
	}
	return false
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
				} else if _is_instantiable_type(c, st) {
					_, _ = append(&elems, st)
					_, _ = append(&flags, ct.Tuple_Elem_Flags{.Variadic})
				} else if iter_el, is_iter := get_iterable_element_type(c, st); is_iter {
					_, _ = append(&elems, iter_el)
					_, _ = append(&flags, ct.Tuple_Elem_Flags{.Rest})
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

@(private = "package", require_results)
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
		// Conditional/indexed/mapped contextual parameter types (e.g. `Handler<S, P>`, `R[P]`)
		// cannot expose their call signature until their controlling type params are fixed!
		pk := ct.store_kind(&c.store, pt)
		if pk == .Conditional || pk == .Indexed_Access || pk == .Mapped {
			return _type_mentions_target_tp(c, pt, tp, 0)
		}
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
	// Context-sensitive expression-bodied arrow (`() => a => a.foo`, `() => [{ apply: c => {} }]`):
	// its return expression needs `ctx_sig.return_type` instantiated with fixed `tp`!
	if arrow, is_arrow := inner.(^ast.Arrow_Function_Expr); is_arrow && arrow != nil {
		if body_expr, is_expr := arrow.body.(ast.Expr); is_expr && _is_context_sensitive_expr(body_expr) {
			if ctx_sig.return_type != ct.TYPE_NONE && _type_mentions_target_tp(c, ctx_sig.return_type, tp, 0) {
				return true
			}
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
