#+vet explicit-allocators
package check_types

import "core:mem"

// Pointer-stable chunked array backed by fixed-size slabs of `1 << SHIFT` elements.
// Once an element is appended, its memory address NEVER changes for the lifetime of the pool:
// growing allocates a new fixed-size chunk without moving or freeing any existing chunk.
// Compact 40-byte header with hot `chunks` + `len` + `chunks_len` adjacent in one cache line.
Paged_Pool :: struct($T: typeid, $SHIFT: uint) {
	chunks:     [^][^]T,       // fixed chunks of `1 << SHIFT` elements allocated via `alloc`; never moved/freed until destroy
	len:        int,
	chunks_len: u32,
	chunks_cap: u32,
	alloc:      mem.Allocator,
}

paged_pool_init :: #force_inline proc "contextless" (p: ^Paged_Pool($T, $SHIFT), alloc: mem.Allocator) {
	p^ = {
		alloc = alloc,
	}
}

@(require_results)
paged_pool_len :: #force_inline proc "contextless" (p: ^Paged_Pool($T, $SHIFT)) -> int {
	return p.len
}

// Precondition: `0 <= idx < p.len` (guarantees `uint(idx) >> SHIFT < uint(p.chunks_len)`).
@(require_results)
paged_pool_get :: #force_inline proc "contextless" (p: ^Paged_Pool($T, $SHIFT), idx: int) -> ^T {
	CHUNK_MASK :: uint(1 << SHIFT) - 1
	return &p.chunks[uint(idx) >> SHIFT][uint(idx) & CHUNK_MASK]
}

@(require_results)
paged_pool_append :: #force_inline proc(p: ^Paged_Pool($T, $SHIFT), val: T) -> (int, mem.Allocator_Error) {
	CHUNK_MASK :: uint(1 << SHIFT) - 1
	idx := p.len
	chunk_idx := u32(uint(idx) >> SHIFT)
	slot_idx := uint(idx) & CHUNK_MASK

	if chunk_idx >= p.chunks_len {
		if err := _paged_pool_grow_chunk(p); err != nil {
			return 0, err
		}
	}

	p.chunks[chunk_idx][slot_idx] = val
	p.len = idx + 1
	return idx, nil
}

@(require_results)
paged_pool_resize_zeroed :: proc(p: ^Paged_Pool($T, $SHIFT), n: int) -> mem.Allocator_Error {
	CHUNK_LEN :: int(1) << SHIFT
	CHUNK_MASK :: uint(CHUNK_LEN - 1)
	if n <= p.len {
		return nil
	}
	want_chunks := u32((n + CHUNK_LEN - 1) >> SHIFT)
	if want_chunks > p.chunks_len {
		if err := paged_pool_reserve_chunks(p, n); err != nil {
			return err
		}
		for p.chunks_len < want_chunks {
			if err := _paged_pool_grow_chunk(p); err != nil {
				return err
			}
		}
	}
	for i in p.len ..< n {
		chunk_idx := uint(i) >> SHIFT
		slot_idx := uint(i) & CHUNK_MASK
		p.chunks[chunk_idx][slot_idx] = {}
	}
	p.len = n
	return nil
}

// Pre-reserve only the tiny outer chunk-pointer array for `est_elems` elements (zero wasted upfront element slabs).
paged_pool_reserve_chunks :: proc(p: ^Paged_Pool($T, $SHIFT), est_elems: int) -> mem.Allocator_Error {
	CHUNK_LEN :: int(1) << SHIFT
	if est_elems <= 0 {
		return nil
	}
	want_chunks := u32((est_elems + CHUNK_LEN - 1) >> SHIFT)
	if want_chunks <= p.chunks_cap {
		return nil
	}
	return _paged_pool_grow_chunks_cap(p, want_chunks)
}

@(require_results)
paged_pool_bytes :: #force_inline proc "contextless" (p: ^Paged_Pool($T, $SHIFT)) -> uint {
	CHUNK_LEN :: uint(1) << SHIFT
	return uint(p.chunks_len) * CHUNK_LEN * size_of(T) + uint(p.chunks_cap) * size_of([^]T)
}

paged_pool_destroy :: proc(p: ^Paged_Pool($T, $SHIFT)) {
	CHUNK_LEN :: int(1) << SHIFT
	if p.alloc.procedure != nil {
		for i in u32(0) ..< p.chunks_len {
			chunk := p.chunks[i]
			if chunk != nil {
				delete(chunk[:CHUNK_LEN], p.alloc)
			}
		}
		if p.chunks != nil {
			delete(p.chunks[:int(p.chunks_cap)], p.alloc)
		}
	}
	p^ = {}
}

@(private = "file", require_results)
_paged_pool_grow_chunks_cap :: proc(p: ^Paged_Pool($T, $SHIFT), min_cap: u32) -> mem.Allocator_Error {
	new_cap := max(u32(4), p.chunks_cap * 2)
	if new_cap < min_cap {
		new_cap = min_cap
	}
	new_slice, err := non_zero_make([][^]T, int(new_cap), p.alloc)
	if err != nil {
		return err
	}
	if p.chunks != nil {
		if p.chunks_len > 0 {
			copy(new_slice[:int(p.chunks_len)], p.chunks[:int(p.chunks_len)])
		}
		delete(p.chunks[:int(p.chunks_cap)], p.alloc)
	}
	p.chunks = raw_data(new_slice)
	p.chunks_cap = new_cap
	return nil
}

@(private = "file", require_results)
_paged_pool_grow_chunk :: proc(p: ^Paged_Pool($T, $SHIFT)) -> mem.Allocator_Error {
	CHUNK_LEN :: int(1) << SHIFT
	if p.chunks_len >= p.chunks_cap {
		if err := _paged_pool_grow_chunks_cap(p, p.chunks_len + 1); err != nil {
			return err
		}
	}
	slab, s_err := non_zero_make([]T, CHUNK_LEN, p.alloc)
	if s_err != nil {
		return s_err
	}
	p.chunks[p.chunks_len] = raw_data(slab)
	p.chunks_len += 1
	return nil
}
