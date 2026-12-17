#+vet explicit-allocators
package str

import "core:mem"

// Dense interned string handle owned by an Interner.
Atom :: distinct u32
#assert(size_of(Atom) == 4 && align_of(Atom) == 4)

ATOM_NONE  :: Atom(max(u32))
ATOM_EMPTY :: Atom(0)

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

@(private = "file", rodata)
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
	for i in 0 ..< len(buckets) {
		buckets[i] = ATOM_NONE
	}
	it.buckets = buckets
	it.mask = bucket_cap - 1

	initial_entries := int(u64(bucket_cap) * 7 / 10)
	entries, entries_err := make([dynamic]Ident, 0, initial_entries, allocator)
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

	// Seed ATOM_EMPTY at index 0.
	_, empty_err := append(&it.entries, IDENT_EMPTY)
	if empty_err != nil {
		interner_destroy(it)
		return empty_err
	}
	it.buckets[0] = ATOM_EMPTY

	// Seed well-known atoms in exact constant order: Atom(1)..Atom(21).
	for i in 0 ..< len(WELL_KNOWN_ATOM_STRINGS) {
		atom, seed_err := interner_intern_slice(it, WELL_KNOWN_ATOM_STRINGS[i])
		if seed_err != nil {
			interner_destroy(it)
			return seed_err
		}
		assert(atom == Atom(i + 1))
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
interner_intern_slice :: proc(it: ^Interner, s: string) -> (Atom, mem.Allocator_Error) {
	if len(s) == 0 {
		assert(len(it.entries) > 0)
		return ATOM_EMPTY, nil
	}

	id := ident_from_string(s)
	if existing, ok := _interner_probe(it, id); ok {
		return existing, nil
	}

	if err := _interner_maybe_grow(it); err != nil {
		return ATOM_NONE, err
	}

	if len(it.entries) >= int(max(u32)) {
		return ATOM_NONE, .Out_Of_Memory
	}

	atom := Atom(len(it.entries))
	_, append_err := append(&it.entries, id)
	if append_err != nil {
		return ATOM_NONE, append_err
	}
	_interner_insert_bucket(it, atom, id.hash)
	return atom, nil
}

// Interns s, cloning its bytes into it.allocator ONLY on a table miss.
@(require_results)
interner_intern_copy :: proc(it: ^Interner, s: string) -> (Atom, mem.Allocator_Error) {
	if len(s) == 0 {
		assert(len(it.entries) > 0)
		return ATOM_EMPTY, nil
	}

	id := ident_from_string(s)
	if existing, ok := _interner_probe(it, id); ok {
		return existing, nil
	}

	if err := _interner_maybe_grow(it); err != nil {
		return ATOM_NONE, err
	}

	if len(it.entries) >= int(max(u32)) {
		return ATOM_NONE, .Out_Of_Memory
	}

	if err := reserve(&it.entries, len(it.entries) + 1); err != nil {
		return ATOM_NONE, err
	}
	if err := reserve(&it.owned_copies, len(it.owned_copies) + 1); err != nil {
		return ATOM_NONE, err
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

	_interner_insert_bucket(it, atom, owned_id.hash)
	return atom, nil
}

// Read-only lookup performing zero allocations. Returns (ATOM_NONE, false) on miss.
@(require_results)
interner_lookup :: proc(it: ^Interner, s: string) -> (Atom, bool) {
	if len(it.entries) == 0 || len(it.buckets) == 0 {
		return ATOM_NONE, false
	}
	if len(s) == 0 {
		return ATOM_EMPTY, true
	}
	id := ident_from_string(s)
	return _interner_probe(it, id)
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
_interner_probe :: #force_inline proc "contextless" (it: ^Interner, id: Ident) -> (Atom, bool) {
	mask := it.mask
	slot := id.hash & mask
	for {
		atom := it.buckets[slot]
		if atom == ATOM_NONE {
			return ATOM_NONE, false
		}
		if ident_eq(it.entries[atom], id) {
			return atom, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_interner_insert_bucket :: #force_inline proc "contextless" (it: ^Interner, atom: Atom, hash: u32) {
	mask := it.mask
	slot := hash & mask
	for it.buckets[slot] != ATOM_NONE {
		slot = (slot + 1) & mask
	}
	it.buckets[slot] = atom
}

@(private = "file", require_results)
_interner_maybe_grow :: proc(it: ^Interner) -> mem.Allocator_Error {
	// Keep load factor <= 0.7 (next_len * 10 <= bucket_cap * 7).
	if (u64(len(it.entries)) + 1) * 10 <= u64(len(it.buckets)) * 7 {
		return nil
	}

	old_cap := u32(len(it.buckets))
	if old_cap >= INTERNER_MAX_BUCKETS {
		return .Out_Of_Memory
	}
	new_cap := old_cap << 1

	new_buckets, err := non_zero_make([]Atom, int(new_cap), it.allocator)
	if err != nil {
		return err
	}
	for i in 0 ..< len(new_buckets) {
		new_buckets[i] = ATOM_NONE
	}

	new_mask := new_cap - 1
	for i in 0 ..< len(it.entries) {
		hash := it.entries[i].hash
		slot := hash & new_mask
		for new_buckets[slot] != ATOM_NONE {
			slot = (slot + 1) & new_mask
		}
		new_buckets[slot] = Atom(i)
	}

	delete(it.buckets, it.allocator)
	it.buckets = new_buckets
	it.mask = new_mask
	return nil
}
