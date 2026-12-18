#+vet explicit-allocators
package str

import "base:intrinsics"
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

@(private = "file")
HASH_K0 :: u64(0x2d35_8dcc_aa6c_78a5)
@(private = "file")
HASH_K1 :: u64(0x8bb8_4b93_962e_acc9)

@(private = "file", require_results)
_wymix :: #force_inline proc "contextless" (a, b: u64) -> u64 {
	p := u128(a) * u128(b)
	return u64(p) ~ u64(p >> 64)
}

@(private = "file", require_results)
_ident_hash_long :: #force_no_inline proc(bytes: []u8) -> u32 {
	h := xxhash.XXH3_64(bytes)
	folded := u32(h ~ (h >> 32))
	if folded == 0 {
		return 1
	}
	return folded
}

@(private = "file", require_results)
_ident_eq_long :: #force_no_inline proc "contextless" (a, b: [^]u8, n: int) -> bool {
	return mem.compare_byte_ptrs(cast(^byte)a, cast(^byte)b, n) == 0
}

// Computes a deterministic 32-bit hash for identifier bytes.
// Uses an inlined wyhash-style mixer for 1..=16 byte identifiers and XXH3_64 for >16 bytes.
// Returns 0 exclusively for empty slices; non-empty inputs that fold to 0 return 1.
@(require_results)
ident_hash :: #force_inline proc(bytes: []u8) -> u32 {
	n := len(bytes)
	if n == 0 {
		return 0
	}
	if intrinsics.unlikely(n > 16) {
		return _ident_hash_long(bytes)
	}

	ptr := raw_data(bytes)
	a, b: u64
	if n > 8 {
		// 9..=16 bytes: overlapping head + tail u64 covers every byte without gaps.
		a = intrinsics.unaligned_load((^u64)(ptr))
		b = intrinsics.unaligned_load((^u64)(ptr[n - 8:]))
	} else if n >= 4 {
		// 4..=8 bytes: head + tail u32 covers every byte without gaps (disjoint for n == 8).
		a = u64(intrinsics.unaligned_load((^u32)(ptr)))
		b = u64(intrinsics.unaligned_load((^u32)(ptr[n - 4:])))
	} else {
		// 1..=3 bytes: branchless first, middle, last byte pack.
		a = (u64(ptr[0]) << 16) | (u64(ptr[n >> 1]) << 8) | u64(ptr[n - 1])
		b = 0
	}

	h := _wymix(a ~ HASH_K0, b ~ HASH_K1 ~ (u64(n) << 32))
	folded := u32(h ~ (h >> 32))
	if folded == 0 {
		return 1
	}
	return folded
}

// Constructs a non-owning prehashed Ident view over s.
@(require_results)
ident_from_string :: #force_inline proc(s: string) -> Ident {
	n := len(s)
	if n == 0 {
		return IDENT_EMPTY
	}
	if intrinsics.unlikely(n > 16) {
		assert(n <= int(max(u32)))
	}
	bytes := transmute([]u8)s
	return Ident{
		data = raw_data(bytes),
		len  = u32(n),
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
	if a.hash != b.hash || a.len != b.len {
		return false
	}
	if a.data == b.data || a.len == 0 {
		return true
	}
	n := int(a.len)
	if intrinsics.unlikely(n > 16) {
		return _ident_eq_long(a.data, b.data, n)
	}
	if n >= 8 {
		a0 := intrinsics.unaligned_load((^u64)(a.data))
		b0 := intrinsics.unaligned_load((^u64)(b.data))
		a1 := intrinsics.unaligned_load((^u64)(a.data[n - 8:]))
		b1 := intrinsics.unaligned_load((^u64)(b.data[n - 8:]))
		return ((a0 ~ b0) | (a1 ~ b1)) == 0
	}
	if n >= 4 {
		a0 := intrinsics.unaligned_load((^u32)(a.data))
		b0 := intrinsics.unaligned_load((^u32)(b.data))
		a1 := intrinsics.unaligned_load((^u32)(a.data[n - 4:]))
		b1 := intrinsics.unaligned_load((^u32)(b.data[n - 4:]))
		return ((a0 ~ b0) | (a1 ~ b1)) == 0
	}
	return a.data[0] == b.data[0] && a.data[n >> 1] == b.data[n >> 1] && a.data[n - 1] == b.data[n - 1]
}
