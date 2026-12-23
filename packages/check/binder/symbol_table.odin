#+vet explicit-allocators
package binder

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:str"

@(private = "file")
SYMBOL_TABLE_SMALL_CAP :: 8

@(private = "file")
SYMBOL_TABLE_INIT_BUCKETS :: u32(32)

@(private = "file")
SYMBOL_TABLE_MAX_BUCKETS :: u32(1) << 28

@(private = "package")
FIB_HASH_32 :: u32(2654435769)

// Key-value pair stored in insertion order for deterministic symbol iteration.
Symbol_Table_Entry :: struct {
	key: str.Atom,
	sym: Symbol_Id,
}
#assert(size_of(Symbol_Table_Entry) == 8 && align_of(Symbol_Table_Entry) == 4)

// Flat open-addressed symbol table (`str.Atom -> Symbol_Id`) with deterministic iteration order.
// Small tables (<= 8 entries) scan a single cache line with zero bucket allocations;
// larger tables promote to a power-of-2 Fibonacci-hashed index table.
Symbol_Table :: struct {
	entries: [dynamic]Symbol_Table_Entry,
	buckets: []u32, // 0 = empty, otherwise (entry_index + 1)
	mask:    u32,
	shift:   u8,
}

// Arena- or allocator-backed pool of Symbol_Tables indexed by 1-based Symbol_Table_Id.
// Index 0 is reserved as SYMBOL_TABLE_ID_NONE (always empty).
Symbol_Table_Pool :: struct {
	tables:    [dynamic]Symbol_Table,
	allocator: mem.Allocator,
	arena_ptr: ^arena.Arena, // optional fast-path arena for initial small-table bump allocation
}

@(require_results)
symbol_table_pool_init :: proc(
	pool: ^Symbol_Table_Pool,
	allocator: mem.Allocator,
	initial_cap: int = 64,
) -> mem.Allocator_Error {
	pool^ = {}
	cap_n := max(initial_cap, 2)
	tables, err := make([dynamic]Symbol_Table, 1, cap_n, allocator)
	if err != nil {
		return err
	}
	pool.tables = tables
	pool.allocator = allocator
	return nil
}

symbol_table_pool_destroy :: proc(pool: ^Symbol_Table_Pool) {
	if pool == nil {
		return
	}
	if pool.allocator.procedure != nil {
		for &tbl in pool.tables {
			if tbl.buckets != nil {
				delete(tbl.buckets, pool.allocator)
			}
			delete(tbl.entries)
		}
		delete(pool.tables)
	}
	pool^ = {}
}

// Pre-reserve table slots in pool (no-op if pool is nil/uninitialized or cap_n <= cap(pool.tables)).
@(require_results)
symbol_table_pool_reserve :: proc(
	pool: ^Symbol_Table_Pool,
	cap_n: int,
) -> mem.Allocator_Error {
	if pool == nil || pool.allocator.procedure == nil || cap_n <= 0 || cap_n <= cap(pool.tables) {
		return nil
	}
	return non_zero_reserve(&pool.tables, cap_n)
}

// Allocate a new empty Symbol_Table in pool and return its 1-based Symbol_Table_Id.
@(require_results)
symbol_table_pool_alloc :: proc(pool: ^Symbol_Table_Pool) -> (Symbol_Table_Id, mem.Allocator_Error) {
	n := len(pool.tables)
	if intrinsics.likely(n < cap(pool.tables)) {
		raw_arr := (^runtime.Raw_Dynamic_Array)(&pool.tables)
		raw_arr.len = n + 1
		pool.tables[n] = {}
		return Symbol_Table_Id(n), nil
	}
	id := Symbol_Table_Id(n)
	_, err := append(&pool.tables, Symbol_Table{})
	if err != nil {
		return SYMBOL_TABLE_ID_NONE, err
	}
	return id, nil
}

// Return pointer to Symbol_Table for id, or nil for SYMBOL_TABLE_ID_NONE / out-of-bounds.
@(require_results)
symbol_table_pool_table :: #force_inline proc "contextless" (
	pool: ^Symbol_Table_Pool,
	id: Symbol_Table_Id,
) -> ^Symbol_Table {
	if pool == nil || id == SYMBOL_TABLE_ID_NONE || int(id) >= len(pool.tables) {
		return nil
	}
	return &pool.tables[id]
}

// Look up key in table id; returns (SYMBOL_ID_NONE, false) if absent or id is NONE.
@(require_results)
symbol_table_pool_get :: #force_inline proc "contextless" (
	pool: ^Symbol_Table_Pool,
	id: Symbol_Table_Id,
	key: str.Atom,
) -> (Symbol_Id, bool) {
	tbl := symbol_table_pool_table(pool, id)
	if tbl == nil {
		return SYMBOL_ID_NONE, false
	}
	return symbol_table_get(tbl, key)
}

// Insert or update key -> sym in table id.
@(require_results)
symbol_table_pool_set :: proc(
	pool: ^Symbol_Table_Pool,
	id: Symbol_Table_Id,
	key: str.Atom,
	sym: Symbol_Id,
) -> mem.Allocator_Error {
	tbl := symbol_table_pool_table(pool, id)
	if tbl == nil {
		return .Invalid_Argument
	}
	return symbol_table_set(tbl, key, sym, pool.allocator)
}

// Return deterministic insertion-ordered slice of entries in table id.
@(require_results)
symbol_table_pool_entries :: #force_inline proc "contextless" (
	pool: ^Symbol_Table_Pool,
	id: Symbol_Table_Id,
) -> []Symbol_Table_Entry {
	tbl := symbol_table_pool_table(pool, id)
	if tbl == nil {
		return nil
	}
	return tbl.entries[:]
}

// Insert a key that the caller has already verified is absent from table id.
// Skips the redundant duplicate-scan / hash-probe pass used by `symbol_table_pool_set`.
@(private = "package", require_results)
_symbol_table_pool_insert_new :: proc(
	pool: ^Symbol_Table_Pool,
	id: Symbol_Table_Id,
	key: str.Atom,
	sym: Symbol_Id,
) -> mem.Allocator_Error {
	tbl := symbol_table_pool_table(pool, id)
	if tbl == nil {
		return .Invalid_Argument
	}
	if len(tbl.buckets) == 0 {
		n := len(tbl.entries)
		if cap(tbl.entries) == 0 {
			if pool.arena_ptr != nil {
				raw_mem, a_err := arena.alloc_bytes_raw(
					pool.arena_ptr,
					SYMBOL_TABLE_SMALL_CAP * size_of(Symbol_Table_Entry),
					align_of(Symbol_Table_Entry),
				)
				if a_err != nil {
					return a_err
				}
				entries_ptr := ([^]Symbol_Table_Entry)(raw_mem)
				entries_ptr[0] = Symbol_Table_Entry{key = key, sym = sym}
				raw_arr := (^runtime.Raw_Dynamic_Array)(&tbl.entries)
				raw_arr.data = raw_mem
				raw_arr.len = 1
				raw_arr.cap = SYMBOL_TABLE_SMALL_CAP
				raw_arr.allocator = pool.allocator
				return nil
			}
			entries, err := make([dynamic]Symbol_Table_Entry, 0, SYMBOL_TABLE_SMALL_CAP, pool.allocator)
			if err != nil {
				return err
			}
			tbl.entries = entries
		}
		if intrinsics.likely(n < cap(tbl.entries)) {
			raw_arr := (^runtime.Raw_Dynamic_Array)(&tbl.entries)
			raw_arr.len = n + 1
			raw_data(tbl.entries)[n] = Symbol_Table_Entry{key = key, sym = sym}
		} else {
			if _, err := append(&tbl.entries, Symbol_Table_Entry{key = key, sym = sym}); err != nil {
				return err
			}
		}
		if len(tbl.entries) > SYMBOL_TABLE_SMALL_CAP {
			if grow_err := _symbol_table_rehash(tbl, SYMBOL_TABLE_INIT_BUCKETS, pool.allocator); grow_err != nil {
				return grow_err
			}
		}
		return nil
	}

	// Hashed mode: grow buckets if load factor would exceed 0.7.
	next_len := u64(len(tbl.entries)) + 1
	if next_len * 10 > u64(len(tbl.buckets)) * 7 {
		new_cap := u32(len(tbl.buckets)) << 1
		if new_cap == 0 || new_cap > SYMBOL_TABLE_MAX_BUCKETS {
			return .Out_Of_Memory
		}
		if err := _symbol_table_rehash(tbl, new_cap, pool.allocator); err != nil {
			return err
		}
	}

	buckets := raw_data(tbl.buckets)
	mask := tbl.mask
	slot := _fib_slot_hashed(u32(key) * FIB_HASH_32, tbl.shift)
	for buckets[slot] != 0 {
		slot = (slot + 1) & mask
	}

	n := len(tbl.entries)
	if intrinsics.likely(n < cap(tbl.entries)) {
		raw_arr := (^runtime.Raw_Dynamic_Array)(&tbl.entries)
		raw_arr.len = n + 1
		raw_data(tbl.entries)[n] = Symbol_Table_Entry{key = key, sym = sym}
	} else {
		if _, err := append(&tbl.entries, Symbol_Table_Entry{key = key, sym = sym}); err != nil {
			return err
		}
	}
	buckets[slot] = u32(n) + 1
	return nil
}

// Look up key in tbl using a precomputed `hash_mul = u32(key) * FIB_HASH_32`.
@(private = "package", require_results)
_symbol_table_get_hashed :: #force_inline proc "contextless" (
	tbl: ^Symbol_Table,
	key: str.Atom,
	hash_mul: u32,
) -> (Symbol_Id, bool) {
	n := len(tbl.entries)
	if n == 0 {
		return SYMBOL_ID_NONE, false
	}
	entries := raw_data(tbl.entries)
	if len(tbl.buckets) == 0 {
		for i in 0 ..< n {
			e := entries[i]
			if e.key == key {
				return e.sym, true
			}
		}
		return SYMBOL_ID_NONE, false
	}

	buckets := raw_data(tbl.buckets)
	mask := tbl.mask
	slot := _fib_slot_hashed(hash_mul, tbl.shift)
	for {
		idx_plus_one := buckets[slot]
		if idx_plus_one == 0 {
			return SYMBOL_ID_NONE, false
		}
		entry := entries[idx_plus_one - 1]
		if entry.key == key {
			return entry.sym, true
		}
		slot = (slot + 1) & mask
	}
}

// Look up key in tbl in O(1) expected time.
@(require_results)
symbol_table_get :: proc "contextless" (tbl: ^Symbol_Table, key: str.Atom) -> (Symbol_Id, bool) {
	if tbl == nil {
		return SYMBOL_ID_NONE, false
	}
	return _symbol_table_get_hashed(tbl, key, u32(key) * FIB_HASH_32)
}

// Insert or overwrite key -> sym in tbl using allocator.
@(require_results)
symbol_table_set :: proc(
	tbl: ^Symbol_Table,
	key: str.Atom,
	sym: Symbol_Id,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	if len(tbl.buckets) == 0 {
		for &e in tbl.entries {
			if e.key == key {
				e.sym = sym
				return nil
			}
		}
		if cap(tbl.entries) == 0 {
			entries, err := make([dynamic]Symbol_Table_Entry, 0, SYMBOL_TABLE_SMALL_CAP, allocator)
			if err != nil {
				return err
			}
			tbl.entries = entries
		}
		_, err := append(&tbl.entries, Symbol_Table_Entry{key = key, sym = sym})
		if err != nil {
			return err
		}
		if len(tbl.entries) > SYMBOL_TABLE_SMALL_CAP {
			if grow_err := _symbol_table_rehash(tbl, SYMBOL_TABLE_INIT_BUCKETS, allocator); grow_err != nil {
				return grow_err
			}
		}
		return nil
	}

	// Probe existing key first.
	buckets := raw_data(tbl.buckets)
	entries := raw_data(tbl.entries)
	mask := tbl.mask
	slot := _fib_slot(key, tbl.shift, mask)
	for {
		idx_plus_one := buckets[slot]
		if idx_plus_one == 0 {
			break
		}
		if entries[idx_plus_one - 1].key == key {
			entries[idx_plus_one - 1].sym = sym
			return nil
		}
		slot = (slot + 1) & mask
	}

	// Grow buckets if load factor would exceed 0.7.
	next_len := u64(len(tbl.entries)) + 1
	if next_len * 10 > u64(len(tbl.buckets)) * 7 {
		new_cap := u32(len(tbl.buckets)) << 1
		if new_cap == 0 || new_cap > SYMBOL_TABLE_MAX_BUCKETS {
			return .Out_Of_Memory
		}
		if err := _symbol_table_rehash(tbl, new_cap, allocator); err != nil {
			return err
		}
		// Recompute slot in new bucket array.
		buckets = raw_data(tbl.buckets)
		mask = tbl.mask
		slot = _fib_slot(key, tbl.shift, mask)
		for buckets[slot] != 0 {
			slot = (slot + 1) & mask
		}
	}

	entry_idx := u32(len(tbl.entries))
	_, err := append(&tbl.entries, Symbol_Table_Entry{key = key, sym = sym})
	if err != nil {
		return err
	}
	buckets[slot] = entry_idx + 1
	return nil
}

@(require_results)
symbol_table_len :: #force_inline proc "contextless" (tbl: ^Symbol_Table) -> int {
	if tbl == nil {
		return 0
	}
	return len(tbl.entries)
}

// Pre-reserve entry capacity (and hash buckets when cap_n > SYMBOL_TABLE_SMALL_CAP) on tbl.
@(require_results)
symbol_table_reserve :: proc(
	tbl: ^Symbol_Table,
	cap_n: int,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	if tbl == nil || cap_n <= 0 {
		return nil
	}
	if cap(tbl.entries) == 0 {
		entries, err := make([dynamic]Symbol_Table_Entry, 0, cap_n, allocator)
		if err != nil {
			return err
		}
		tbl.entries = entries
	} else if cap_n > cap(tbl.entries) {
		if err := reserve(&tbl.entries, cap_n); err != nil {
			return err
		}
	}
	if cap_n > SYMBOL_TABLE_SMALL_CAP {
		needed := u64(cap_n) * 10 / 7 + 1
		target_cap := SYMBOL_TABLE_INIT_BUCKETS
		for u64(target_cap) < needed && target_cap < SYMBOL_TABLE_MAX_BUCKETS {
			target_cap <<= 1
		}
		if int(target_cap) > len(tbl.buckets) {
			if err := _symbol_table_rehash(tbl, target_cap, allocator); err != nil {
				return err
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_fib_slot_hashed :: #force_inline proc "contextless" (hash_mul: u32, shift: u8) -> u32 {
	// shift = 32 - log2(cap) is always in [4, 27], so masking by 31 elides the
	// dynamic shift-overflow guard and the shifted result already fits in [0, cap-1].
	return hash_mul >> (u32(shift) & 31)
}

@(private = "file", require_results)
_fib_slot :: #force_inline proc "contextless" (key: str.Atom, shift: u8, mask: u32) -> u32 {
	_ = mask
	return _fib_slot_hashed(u32(key) * FIB_HASH_32, shift)
}

@(private = "file", require_results)
_symbol_table_rehash :: proc(
	tbl: ^Symbol_Table,
	new_cap: u32,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	new_buckets, err := make([]u32, int(new_cap), allocator)
	if err != nil {
		return err
	}
	log2_cap := u8(intrinsics.count_trailing_zeros(new_cap))
	new_shift := u8(32) - log2_cap
	new_mask := new_cap - 1

	nb_ptr := raw_data(new_buckets)
	for entry, idx in tbl.entries {
		slot := _fib_slot(entry.key, new_shift, new_mask)
		for nb_ptr[slot] != 0 {
			slot = (slot + 1) & new_mask
		}
		nb_ptr[slot] = u32(idx) + 1
	}

	if tbl.buckets != nil {
		delete(tbl.buckets, allocator)
	}
	tbl.buckets = new_buckets
	tbl.mask = new_mask
	tbl.shift = new_shift
	// Pre-grow entries to match the new bucket load-factor capacity so subsequent inserts
	// avoid incremental doubling arena resizes before the next rehash.
	target_entries := int(u64(new_cap) * 7 / 10) + 1
	if cap(tbl.entries) < target_entries {
		if r_err := non_zero_reserve(&tbl.entries, target_entries); r_err != nil {
			return r_err
		}
	}
	return nil
}
