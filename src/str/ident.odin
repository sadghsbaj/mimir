#+vet explicit-allocators
package str

import "core:hash/xxhash"
import "core:mem"

// Prehashed transient non-owning identifier view.
// Never stored in AST nodes; used as a fast key for non-interned tables.
Ident :: struct #align(8) {
	data: [^]u8,
	len:  u32,
	hash: u32,
}
#assert(size_of(Ident) == 16 && align_of(Ident) == 8)

IDENT_EMPTY :: Ident{}

// Computes a deterministic 32-bit hash for identifier bytes using XXH3_64.
// Returns 0 exclusively for empty slices; non-empty inputs that fold to 0 return 1.
@(require_results)
ident_hash :: proc(bytes: []u8) -> u32 {
	if len(bytes) == 0 {
		return 0
	}
	h := xxhash.XXH3_64(bytes)
	folded := u32(h ~ (h >> 32))
	if folded == 0 {
		return 1
	}
	return folded
}

// Constructs a non-owning prehashed Ident view over s.
@(require_results)
ident_from_string :: proc(s: string) -> Ident {
	if len(s) == 0 {
		return IDENT_EMPTY
	}
	assert(len(s) <= int(max(u32)))
	bytes := transmute([]u8)s
	return Ident{
		data = raw_data(bytes),
		len  = u32(len(bytes)),
		hash = ident_hash(bytes),
	}
}

// Returns the underlying string slice of an Ident.
@(require_results)
ident_str :: #force_inline proc "contextless" (id: Ident) -> string {
	if id.len == 0 {
		return ""
	}
	return string(id.data[:id.len])
}

// Compares two prehashed Idents for byte-exact equality.
@(require_results)
ident_eq :: #force_inline proc "contextless" (a, b: Ident) -> bool {
	if a.len != b.len || a.hash != b.hash {
		return false
	}
	if a.len == 0 || a.data == b.data {
		return true
	}
	return mem.compare_byte_ptrs(cast(^byte)a.data, cast(^byte)b.data, int(a.len)) == 0
}
