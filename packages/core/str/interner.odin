#+vet explicit-allocators
package str

import "base:intrinsics"
import "core:mem"

// Dense interned string handle owned by an Interner.
Atom :: distinct u32
#assert(size_of(Atom) == 4 && align_of(Atom) == 4)

ATOM_NONE  :: Atom(max(u32))
ATOM_EMPTY :: Atom(0)
#assert(u32(ATOM_NONE) == 0xFFFF_FFFF)

// Well-known pre-interned atoms seeded deterministically by interner_init.
ATOM_EVAL        :: Atom(1)
ATOM_ARGUMENTS   :: Atom(2)
ATOM_DEFAULT     :: Atom(3)
ATOM_CONSTRUCTOR :: Atom(4)
ATOM_PROTOTYPE   :: Atom(5)
ATOM_UNDEFINED   :: Atom(6)
ATOM_THIS        :: Atom(7)
ATOM_SUPER       :: Atom(8)
ATOM_ASYNC       :: Atom(9)
ATOM_AWAIT       :: Atom(10)
ATOM_YIELD       :: Atom(11)
ATOM_OF          :: Atom(12)
ATOM_AS          :: Atom(13)
ATOM_FROM        :: Atom(14)
ATOM_TYPE        :: Atom(15)
ATOM_SATISFIES   :: Atom(16)
ATOM_USING       :: Atom(17)
ATOM_GET         :: Atom(18)
ATOM_SET         :: Atom(19)
ATOM_STATIC      :: Atom(20)
ATOM_LET         :: Atom(21)

@(private = "package", rodata)
WELL_KNOWN_ATOM_STRINGS := [21]string{
	"eval",
	"arguments",
	"default",
	"constructor",
	"prototype",
	"undefined",
	"this",
	"super",
	"async",
	"await",
	"yield",
	"of",
	"as",
	"from",
	"type",
	"satisfies",
	"using",
	"get",
	"set",
	"static",
	"let",
}

// Precomputed ident_hash values for WELL_KNOWN_ATOM_STRINGS (little-endian).
// Verified against ident_hash() in str_test.odin so it can never drift.
@(private = "package", rodata)
WELL_KNOWN_ATOM_HASHES := [21]u32{
	0xB36FF9EC, // "eval"
	0xECF4C4B0, // "arguments"
	0x2F7F5732, // "default"
	0x15907080, // "constructor"
	0xC48A2473, // "prototype"
	0xE5692B3E, // "undefined"
	0x0AA6631A, // "this"
	0x558953FE, // "super"
	0xD73CFC33, // "async"
	0xB09A1651, // "await"
	0x77D44B61, // "yield"
	0x24EEB8DD, // "of"
	0x1DB8C979, // "as"
	0x24321D63, // "from"
	0x6F11EED3, // "type"
	0x02F0BE82, // "satisfies"
	0x72E3832A, // "using"
	0x218D3A62, // "get"
	0x893A6CEE, // "set"
	0xE8836991, // "static"
	0x7120A756, // "let"
}

INTERNER_DEFAULT_BUCKETS :: u32(64)
INTERNER_MAX_BUCKETS     :: u32(1) << 30

Interner_Options :: struct {
	initial_cap: u32,
}

Interner :: struct {
	entries:      [dynamic]Ident,
	buckets:      []Atom,
	mask:         u32,
	allocator:    mem.Allocator,
	owned_copies: [dynamic]string,
}

@(require_results)
interner_init :: proc(
	it: ^Interner,
	opts: Interner_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	it^ = {}
	it.allocator = allocator

	bucket_cap, cap_err := _next_power_of_two_buckets(opts.initial_cap)
	if cap_err != nil {
		it^ = {}
		return cap_err
	}

	buckets, buckets_err := non_zero_make([]Atom, int(bucket_cap), allocator)
	if buckets_err != nil {
		it^ = {}
		return buckets_err
	}
	mem.set(raw_data(buckets), 0xFF, len(buckets) * size_of(Atom))
	it.buckets = buckets
	it.mask = bucket_cap - 1

	SEED_COUNT :: 1 + len(WELL_KNOWN_ATOM_STRINGS)
	#assert(SEED_COUNT <= int(u64(INTERNER_DEFAULT_BUCKETS) * 7 / 10))
	initial_entries := int(u64(bucket_cap) * 7 / 10)
	entries, entries_err := non_zero_make([dynamic]Ident, SEED_COUNT, initial_entries, allocator)
	if entries_err != nil {
		interner_destroy(it)
		return entries_err
	}
	it.entries = entries

	owned_copies, copies_err := make([dynamic]string, 0, 0, allocator)
	if copies_err != nil {
		interner_destroy(it)
		return copies_err
	}
	it.owned_copies = owned_copies

	entries_ptr := raw_data(it.entries)
	buckets_ptr := raw_data(it.buckets)
	mask := it.mask

	// Seed ATOM_EMPTY at index 0.
	entries_ptr[0] = IDENT_EMPTY
	buckets_ptr[0] = ATOM_EMPTY

	// Seed well-known atoms in exact constant order: Atom(1)..Atom(21).
	for i in 0 ..< len(WELL_KNOWN_ATOM_STRINGS) {
		s := WELL_KNOWN_ATOM_STRINGS[i]
		h := _well_known_hash(i)
		atom := Atom(i + 1)
		entries_ptr[i + 1] = Ident{
			data = raw_data(s),
			len  = u32(len(s)),
			hash = h,
		}
		slot := h & mask
		for buckets_ptr[slot] != ATOM_NONE {
			slot = (slot + 1) & mask
		}
		buckets_ptr[slot] = atom
	}

	return nil
}

interner_destroy :: proc(it: ^Interner) {
	if it.allocator.procedure != nil {
		for s in it.owned_copies {
			delete(s, it.allocator)
		}
		delete(it.owned_copies)
		delete(it.entries)
		delete(it.buckets, it.allocator)
	}
	it^ = {}
}

// Interns s without copying its bytes. Caller guarantees s outlives it.
@(require_results)
interner_intern_slice :: #force_inline proc(it: ^Interner, s: string) -> (Atom, mem.Allocator_Error) {
	if intrinsics.unlikely(len(s) == 0) {
		assert(len(it.entries) > 0)
		return ATOM_EMPTY, nil
	}

	id := ident_from_string(s)
	existing, slot, ok := _interner_probe(it, id)
	if intrinsics.likely(ok) {
		return existing, nil
	}
	return _interner_insert_slice_miss(it, id, slot)
}

// Interns s, cloning its bytes into it.allocator ONLY on a table miss.
@(require_results)
interner_intern_copy :: #force_inline proc(it: ^Interner, s: string) -> (Atom, mem.Allocator_Error) {
	if intrinsics.unlikely(len(s) == 0) {
		assert(len(it.entries) > 0)
		return ATOM_EMPTY, nil
	}

	id := ident_from_string(s)
	existing, slot, ok := _interner_probe(it, id)
	if intrinsics.likely(ok) {
		return existing, nil
	}
	return _interner_insert_copy_miss(it, s, id, slot)
}

// Read-only lookup performing zero allocations. Returns (ATOM_NONE, false) on miss.
@(require_results)
interner_lookup :: #force_inline proc(it: ^Interner, s: string) -> (Atom, bool) {
	if intrinsics.unlikely(len(it.entries) == 0 || len(it.buckets) == 0) {
		return ATOM_NONE, false
	}
	if intrinsics.unlikely(len(s) == 0) {
		return ATOM_EMPTY, true
	}
	id := ident_from_string(s)
	atom, _, ok := _interner_probe(it, id)
	return atom, ok
}

@(require_results)
interner_str :: #force_inline proc "contextless" (it: ^Interner, a: Atom) -> string {
	if a == ATOM_NONE || int(a) >= len(it.entries) {
		return ""
	}
	return ident_str(it.entries[a])
}

@(require_results)
interner_ident :: #force_inline proc "contextless" (it: ^Interner, a: Atom) -> Ident {
	if a == ATOM_NONE || int(a) >= len(it.entries) {
		return IDENT_EMPTY
	}
	return it.entries[a]
}

@(require_results)
interner_len :: #force_inline proc "contextless" (it: ^Interner) -> u32 {
	return u32(len(it.entries))
}

@(private = "file", require_results)
_well_known_hash :: #force_inline proc(i: int) -> u32 {
	when ODIN_ENDIAN == .Little {
		return WELL_KNOWN_ATOM_HASHES[i]
	} else {
		return ident_hash(transmute([]u8)WELL_KNOWN_ATOM_STRINGS[i])
	}
}

@(private = "file", require_results)
_interner_insert_slice_miss :: #force_no_inline proc(it: ^Interner, id: Ident, slot: u32) -> (Atom, mem.Allocator_Error) {
	grew, grow_err := _interner_maybe_grow(it)
	if grow_err != nil {
		return ATOM_NONE, grow_err
	}

	if len(it.entries) >= int(max(u32)) {
		return ATOM_NONE, .Out_Of_Memory
	}

	atom := Atom(len(it.entries))
	_, append_err := append(&it.entries, id)
	if append_err != nil {
		return ATOM_NONE, append_err
	}
	if grew {
		_interner_insert_bucket(it, atom, id.hash)
	} else {
		it.buckets[slot] = atom
	}
	return atom, nil
}

@(private = "file", require_results)
_interner_insert_copy_miss :: #force_no_inline proc(it: ^Interner, s: string, id: Ident, slot: u32) -> (Atom, mem.Allocator_Error) {
	grew, grow_err := _interner_maybe_grow(it)
	if grow_err != nil {
		return ATOM_NONE, grow_err
	}

	if len(it.entries) >= int(max(u32)) {
		return ATOM_NONE, .Out_Of_Memory
	}

	if len(it.entries) == cap(it.entries) {
		if err := reserve(&it.entries, max(cap(it.entries) * 2, 16)); err != nil {
			return ATOM_NONE, err
		}
	}
	if len(it.owned_copies) == cap(it.owned_copies) {
		if err := reserve(&it.owned_copies, max(cap(it.owned_copies) * 2, 16)); err != nil {
			return ATOM_NONE, err
		}
	}

	raw, clone_err := non_zero_make([]u8, len(s), it.allocator)
	if clone_err != nil {
		return ATOM_NONE, clone_err
	}
	copy(raw, s)
	copied := string(raw)

	_, copy_append_err := append(&it.owned_copies, copied)
	if copy_append_err != nil {
		delete(raw, it.allocator)
		return ATOM_NONE, copy_append_err
	}

	owned_id := Ident{
		data = raw_data(raw),
		len  = id.len,
		hash = id.hash,
	}
	atom := Atom(len(it.entries))
	_, entry_append_err := append(&it.entries, owned_id)
	if entry_append_err != nil {
		_ = pop(&it.owned_copies)
		delete(raw, it.allocator)
		return ATOM_NONE, entry_append_err
	}

	if grew {
		_interner_insert_bucket(it, atom, owned_id.hash)
	} else {
		it.buckets[slot] = atom
	}
	return atom, nil
}

@(private = "file", require_results)
_next_power_of_two_buckets :: proc(requested: u32) -> (u32, mem.Allocator_Error) {
	if requested <= INTERNER_DEFAULT_BUCKETS {
		return INTERNER_DEFAULT_BUCKETS, nil
	}
	if requested > INTERNER_MAX_BUCKETS {
		return 0, .Out_Of_Memory
	}
	cap_val := INTERNER_DEFAULT_BUCKETS
	for cap_val < requested {
		cap_val <<= 1
	}
	return cap_val, nil
}

@(private = "file", require_results)
_interner_probe :: #force_inline proc "contextless" (it: ^Interner, id: Ident) -> (atom: Atom, slot: u32, found: bool) {
	mask := it.mask
	buckets_ptr := raw_data(it.buckets)
	entries_ptr := raw_data(it.entries)
	slot = id.hash & mask
	for {
		a := buckets_ptr[slot]
		if a == ATOM_NONE {
			return ATOM_NONE, slot, false
		}
		if ident_eq(entries_ptr[a], id) {
			return a, slot, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_interner_insert_bucket :: #force_inline proc "contextless" (it: ^Interner, atom: Atom, hash: u32) {
	mask := it.mask
	buckets_ptr := raw_data(it.buckets)
	slot := hash & mask
	for buckets_ptr[slot] != ATOM_NONE {
		slot = (slot + 1) & mask
	}
	buckets_ptr[slot] = atom
}

@(private = "file", require_results)
_interner_maybe_grow :: proc(it: ^Interner) -> (grew: bool, err: mem.Allocator_Error) {
	// Keep load factor <= 0.7 (next_len * 10 <= bucket_cap * 7).
	if (u64(len(it.entries)) + 1) * 10 <= u64(len(it.buckets)) * 7 {
		return false, nil
	}

	old_cap := u32(len(it.buckets))
	if old_cap >= INTERNER_MAX_BUCKETS {
		return false, .Out_Of_Memory
	}
	new_cap := old_cap << 1

	new_buckets, alloc_err := non_zero_make([]Atom, int(new_cap), it.allocator)
	if alloc_err != nil {
		return false, alloc_err
	}
	mem.set(raw_data(new_buckets), 0xFF, int(new_cap) * size_of(Atom))

	new_mask := new_cap - 1
	new_buckets_ptr := raw_data(new_buckets)
	entries_ptr := raw_data(it.entries)
	entries_len := len(it.entries)
	for i in 0 ..< entries_len {
		hash := entries_ptr[i].hash
		slot := hash & new_mask
		for new_buckets_ptr[slot] != ATOM_NONE {
			slot = (slot + 1) & new_mask
		}
		new_buckets_ptr[slot] = Atom(i)
	}

	delete(it.buckets, it.allocator)
	it.buckets = new_buckets
	it.mask = new_mask
	return true, nil
}
