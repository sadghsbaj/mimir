#+vet explicit-allocators
package check_types

import "base:intrinsics"
import "core:mem"

// Bitmask result flags stored in the low 6 bits of each 8-byte Relation_Cache entry.
// Zero (None) represents an empty slot / cache miss.
Relation_Result :: enum u8 {
	None                 = 0,
	Succeeded            = 1,
	Failed               = 2,
	Reports_Unmeasurable = 4,
	Reports_Unreliable   = 8,
	Complexity_Overflow  = 16,
}

RELATION_RESULT_MASK :: u64(0x3F)
RELATION_KEY_MASK    :: ~RELATION_RESULT_MASK
RELATION_ID_LIMIT    :: u32(1) << 28
RELATION_STATE_LIMIT :: u8(4)

@(private = "file")
RELATION_INIT_CAP :: u32(64)

@(private = "file")
RELATION_MAX_CAP :: u32(1) << 21

@(private = "file")
RELATION_OVERFLOW_MAX_CAP :: u32(1) << 20

@(private = "file")
RELATION_OVERFLOW_INIT_CAP :: u32(16)

@(private = "file")
FIB_HASH_64 :: u64(11400714819323198485)

// 128-bit overflow entry for Type_Ids >= 2^28, state >= 4, or alpha-renamed generic keys.
Relation_Overflow_Entry :: struct {
	hi:     u64,
	lo:     u64,
	result: u8,
}

// Zero-Type_Info, 8-byte bit-packed open-addressed relation cache inspired by tsrs.
//
// Fast-path bit layout per u64 slot (8 bytes/slot, zero separate value array):
//   bits  0..=5  (6 bits) : result bitmask (0 = empty slot)
//   bits  6..=7  (2 bits) : relation state (0..=3)
//   bits  8..=35 (28 bits): source Type_Id (< 2^28)
//   bits 36..=63 (28 bits): target Type_Id (< 2^28)
Relation_Cache :: struct {
	slots:          []u64,
	count:          u32,
	mask:           u32,
	shift:          u8,
	overflow_slots: []Relation_Overflow_Entry,
	overflow_count: u32,
	overflow_mask:  u32,
	overflow_shift: u8,
	alloc:          mem.Allocator,
}

// Complete set of 5 TypeScript relation caches.
Relation_Caches :: struct {
	identity:       Relation_Cache,
	subtype:        Relation_Cache,
	strict_subtype: Relation_Cache,
	assignable:     Relation_Cache,
	comparable:     Relation_Cache,
}

relation_cache_init :: proc(c: ^Relation_Cache, alloc: mem.Allocator) {
	c^ = {}
	c.alloc = alloc
}

relation_cache_destroy :: proc(c: ^Relation_Cache) {
	if c == nil {
		return
	}
	if c.alloc.procedure != nil {
		if c.slots != nil {
			delete(c.slots, c.alloc)
		}
		if c.overflow_slots != nil {
			delete(c.overflow_slots, c.alloc)
		}
	}
	c^ = {}
}

relation_cache_clear :: proc(c: ^Relation_Cache) {
	if c == nil {
		return
	}
	if c.slots != nil {
		mem.zero_slice(c.slots)
	}
	c.count = 0
	if c.overflow_slots != nil {
		mem.zero_slice(c.overflow_slots)
	}
	c.overflow_count = 0
}

// Look up cached relation result for (source, target, state). Returns 0 (None) on miss.
@(require_results)
relation_cache_get :: #force_inline proc "contextless" (
	c: ^Relation_Cache,
	source, target: Type_Id,
	state: u8 = 0,
) -> u8 {
	if c == nil {
		return 0
	}
	if u32(source) < RELATION_ID_LIMIT && u32(target) < RELATION_ID_LIMIT && state < RELATION_STATE_LIMIT {
		if len(c.slots) == 0 {
			return 0
		}
		key := _relation_pack_key(source, target, state)
		slots := raw_data(c.slots)
		mask := c.mask
		slot := _relation_slot(key, c.shift, mask)
		for {
			entry := slots[slot]
			if entry == 0 {
				return 0
			}
			if (entry & RELATION_KEY_MASK) == key {
				return u8(entry & RELATION_RESULT_MASK)
			}
			slot = (slot + 1) & mask
		}
	}
	hi := u64(source) | (u64(state) << 32)
	lo := u64(target)
	return relation_cache_get_128(c, hi, lo)
}

// Insert or update cached relation result bitmask for (source, target, state).
// Storing result == 0 is a no-op.
@(require_results)
relation_cache_put :: proc(
	c: ^Relation_Cache,
	source, target: Type_Id,
	result: u8,
	state: u8 = 0,
) -> mem.Allocator_Error {
	if c == nil || result == 0 {
		return nil
	}
	if u32(source) < RELATION_ID_LIMIT &&
		u32(target) < RELATION_ID_LIMIT &&
		state < RELATION_STATE_LIMIT &&
		u64(result) <= RELATION_RESULT_MASK {
		if len(c.slots) == 0 {
			if err := _relation_grow(c, RELATION_INIT_CAP); err != nil {
				return err
			}
		} else if (u64(c.count) + 1) * 10 > u64(len(c.slots)) * 7 {
			new_cap := u32(len(c.slots)) << 1
			if new_cap == 0 || new_cap > RELATION_MAX_CAP {
				return .Out_Of_Memory
			}
			if err := _relation_grow(c, new_cap); err != nil {
				return err
			}
		}

		key := _relation_pack_key(source, target, state)
		packed := key | u64(result)
		slots := raw_data(c.slots)
		mask := c.mask
		slot := _relation_slot(key, c.shift, mask)
		for {
			entry := slots[slot]
			if entry == 0 {
				slots[slot] = packed
				c.count += 1
				return nil
			}
			if (entry & RELATION_KEY_MASK) == key {
				slots[slot] = packed
				return nil
			}
			slot = (slot + 1) & mask
		}
	}

	hi := u64(source) | (u64(state) << 32)
	lo := u64(target)
	return relation_cache_put_128(c, hi, lo, result)
}

// Look up a 128-bit overflow / alpha-renamed generic relation key. Returns 0 on miss.
@(require_results)
relation_cache_get_128 :: #force_no_inline proc "contextless" (c: ^Relation_Cache, hi, lo: u64) -> u8 {
	if c == nil || len(c.overflow_slots) == 0 {
		return 0
	}
	slots := raw_data(c.overflow_slots)
	mask := c.overflow_mask
	slot := _relation_slot_128(hi, lo, c.overflow_shift, mask)
	for {
		entry := slots[slot]
		if entry.result == 0 {
			return 0
		}
		if entry.hi == hi && entry.lo == lo {
			return entry.result
		}
		slot = (slot + 1) & mask
	}
}

// Insert or update a 128-bit overflow / alpha-renamed generic relation key.
@(require_results)
relation_cache_put_128 :: proc(
	c: ^Relation_Cache,
	hi, lo: u64,
	result: u8,
) -> mem.Allocator_Error {
	if c == nil || result == 0 {
		return nil
	}
	if len(c.overflow_slots) == 0 {
		if err := _relation_overflow_grow(c, RELATION_OVERFLOW_INIT_CAP); err != nil {
			return err
		}
	} else if (u64(c.overflow_count) + 1) * 10 > u64(len(c.overflow_slots)) * 7 {
		new_cap := u32(len(c.overflow_slots)) << 1
		if new_cap == 0 || new_cap > RELATION_OVERFLOW_MAX_CAP {
			return .Out_Of_Memory
		}
		if err := _relation_overflow_grow(c, new_cap); err != nil {
			return err
		}
	}

	slots := raw_data(c.overflow_slots)
	mask := c.overflow_mask
	slot := _relation_slot_128(hi, lo, c.overflow_shift, mask)
	for {
		entry := &slots[slot]
		if entry.result == 0 {
			entry^ = Relation_Overflow_Entry{hi = hi, lo = lo, result = result}
			c.overflow_count += 1
			return nil
		}
		if entry.hi == hi && entry.lo == lo {
			entry.result = result
			return nil
		}
		slot = (slot + 1) & mask
	}
}

relation_caches_init :: proc(rc: ^Relation_Caches, alloc: mem.Allocator) {
	relation_cache_init(&rc.identity, alloc)
	relation_cache_init(&rc.subtype, alloc)
	relation_cache_init(&rc.strict_subtype, alloc)
	relation_cache_init(&rc.assignable, alloc)
	relation_cache_init(&rc.comparable, alloc)
}

relation_caches_destroy :: proc(rc: ^Relation_Caches) {
	if rc == nil {
		return
	}
	relation_cache_destroy(&rc.identity)
	relation_cache_destroy(&rc.subtype)
	relation_cache_destroy(&rc.strict_subtype)
	relation_cache_destroy(&rc.assignable)
	relation_cache_destroy(&rc.comparable)
}

relation_caches_clear :: proc(rc: ^Relation_Caches) {
	if rc == nil {
		return
	}
	relation_cache_clear(&rc.identity)
	relation_cache_clear(&rc.subtype)
	relation_cache_clear(&rc.strict_subtype)
	relation_cache_clear(&rc.assignable)
	relation_cache_clear(&rc.comparable)
}

@(require_results)
relation_cache_heap_bytes :: proc "contextless" (c: ^Relation_Cache) -> uint {
	if c == nil {
		return 0
	}
	return uint(len(c.slots)) * size_of(u64) + uint(len(c.overflow_slots)) * size_of(Relation_Overflow_Entry)
}

@(require_results)
relation_caches_heap_bytes :: proc "contextless" (rc: ^Relation_Caches) -> uint {
	if rc == nil {
		return 0
	}
	return relation_cache_heap_bytes(&rc.identity) +
		relation_cache_heap_bytes(&rc.subtype) +
		relation_cache_heap_bytes(&rc.strict_subtype) +
		relation_cache_heap_bytes(&rc.assignable) +
		relation_cache_heap_bytes(&rc.comparable)
}

@(private = "file", require_results)
_relation_pack_key :: #force_inline proc "contextless" (
	source, target: Type_Id,
	state: u8,
) -> u64 {
	return (u64(target) << 36) | (u64(source) << 8) | (u64(state & 0x3) << 6)
}

@(private = "file", require_results)
_relation_slot :: #force_inline proc "contextless" (key: u64, shift: u8, mask: u32) -> u32 {
	k := key >> 6
	k ~= k >> 29
	return u32((k * FIB_HASH_64) >> shift) & mask
}

@(private = "file", require_results)
_relation_slot_128 :: #force_inline proc "contextless" (hi, lo: u64, shift: u8, mask: u32) -> u32 {
	h := hi ~ (lo * 0x9E3779B97F4A7C15)
	h ~= h >> 30
	return u32((h * FIB_HASH_64) >> shift) & mask
}

@(private = "file", require_results)
_relation_grow :: proc(c: ^Relation_Cache, new_cap: u32) -> mem.Allocator_Error {
	new_slots, err := make([]u64, int(new_cap), c.alloc)
	if err != nil {
		return err
	}
	log2_cap := u8(intrinsics.count_trailing_zeros(new_cap))
	new_shift := u8(64) - log2_cap
	new_mask := new_cap - 1

	ns := raw_data(new_slots)
	for entry in c.slots {
		if entry == 0 {
			continue
		}
		key := entry & RELATION_KEY_MASK
		slot := _relation_slot(key, new_shift, new_mask)
		for ns[slot] != 0 {
			slot = (slot + 1) & new_mask
		}
		ns[slot] = entry
	}

	if c.slots != nil {
		delete(c.slots, c.alloc)
	}
	c.slots = new_slots
	c.mask = new_mask
	c.shift = new_shift
	return nil
}

@(private = "file", require_results)
_relation_overflow_grow :: proc(c: ^Relation_Cache, new_cap: u32) -> mem.Allocator_Error {
	new_slots, err := make([]Relation_Overflow_Entry, int(new_cap), c.alloc)
	if err != nil {
		return err
	}
	log2_cap := u8(intrinsics.count_trailing_zeros(new_cap))
	new_shift := u8(64) - log2_cap
	new_mask := new_cap - 1

	ns := raw_data(new_slots)
	for entry in c.overflow_slots {
		if entry.result == 0 {
			continue
		}
		slot := _relation_slot_128(entry.hi, entry.lo, new_shift, new_mask)
		for ns[slot].result != 0 {
			slot = (slot + 1) & new_mask
		}
		ns[slot] = entry
	}

	if c.overflow_slots != nil {
		delete(c.overflow_slots, c.alloc)
	}
	c.overflow_slots = new_slots
	c.overflow_mask = new_mask
	c.overflow_shift = new_shift
	return nil
}
