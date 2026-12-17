#+vet explicit-allocators
package arena

import "base:intrinsics"
import "base:runtime"
import "base:sanitizer"
import "core:mem"
import "core:mem/virtual"

DEFAULT_STATIC_RESERVE :: 64 * mem.Megabyte
DEFAULT_STATIC_COMMIT :: 1 * mem.Megabyte
DEFAULT_GROWING_MIN_BLOCK :: 4 * mem.Megabyte
DEFAULT_TRIM_THRESHOLD :: 16 * mem.Megabyte
DEFAULT_TRIM_KEEP :: 4 * mem.Megabyte

ASAN_ENABLED :: .Address in ODIN_SANITIZER_FLAGS

Arena_Mode :: enum u8 {
	Static_VM  = 0,
	Growing_VM = 1,
}

// Zero value `{}` selects `.Static_VM` with `DEFAULT_*` sizes and trim thresholds.
Arena_Options :: struct {
	mode:           Arena_Mode,
	reserve_size:   uint,
	commit_size:    uint,
	trim_threshold: uint,
	trim_keep:      uint,
}

Arena :: struct {
	raw:            virtual.Arena,
	mode:           Arena_Mode,
	trim_threshold: uint,
	trim_keep:      uint,
}

Temp :: virtual.Arena_Temp

// Initializes `a` with `{.Single_Thread}` VM bump allocation and optional ASan poisoning.
@(require_results)
init :: proc(a: ^Arena, opts: Arena_Options = {}) -> virtual.Allocator_Error {
	a^ = {}
	a.mode = opts.mode
	a.trim_threshold = opts.trim_threshold if opts.trim_threshold > 0 else DEFAULT_TRIM_THRESHOLD
	trim_keep := opts.trim_keep if opts.trim_keep > 0 else DEFAULT_TRIM_KEEP
	a.trim_keep = min(trim_keep, a.trim_threshold)

	// Disable atomic CAS on the bump fast path before virtual.Arena opens the first block.
	a.raw.flags = {.Single_Thread}

	err: virtual.Allocator_Error
	switch opts.mode {
	case .Static_VM:
		reserve_size := opts.reserve_size if opts.reserve_size > 0 else DEFAULT_STATIC_RESERVE
		commit_size := opts.commit_size if opts.commit_size > 0 else DEFAULT_STATIC_COMMIT
		commit_size = min(commit_size, reserve_size)
		err = virtual.arena_init_static(&a.raw, reserved = reserve_size, commit_size = commit_size)
	case .Growing_VM:
		min_block := opts.reserve_size if opts.reserve_size > 0 else DEFAULT_GROWING_MIN_BLOCK
		if opts.commit_size > 0 {
			a.raw.default_commit_size = min(opts.commit_size, min_block)
		}
		err = virtual.arena_init_growing(&a.raw, reserved = min_block)
	}
	if err != nil {
		a^ = {}
		return err
	}

	when ASAN_ENABLED {
		if block := a.raw.curr_block; block != nil && block.committed > 0 {
			sanitizer.address_poison(block.base[:block.committed])
		}
	}
	return nil
}

// Returns a `mem.Allocator` backed by `a` (direct `virtual.arena_allocator` when `!ASAN_ENABLED`).
@(require_results)
allocator :: proc(a: ^Arena) -> mem.Allocator {
	when ASAN_ENABLED {
		return mem.Allocator{procedure = _asan_allocator_proc, data = a}
	} else {
		return virtual.arena_allocator(&a.raw)
	}
}

// Returns the live number of bytes used across all blocks (never stale `raw.total_used`).
@(require_results)
total_used :: proc(a: ^Arena) -> uint {
	return virtual.arena_total_used(&a.raw)
}

// Decommits unused pages past `max(keep, used)` on the current block; returns bytes decommitted.
trim :: proc(a: ^Arena, keep: uint = 0) -> uint {
	when ASAN_ENABLED {
		block := a.raw.curr_block
		old_committed := block.committed if block != nil else 0

		decommitted := virtual.arena_trim(&a.raw, keep)

		// Unpoison decommitted pages so `destroy` never leaks stale shadow bytes across `munmap`.
		if decommitted > 0 && block != nil && old_committed > block.committed {
			sanitizer.address_unpoison(block.base[block.committed:old_committed])
		}
		return decommitted
	} else {
		return virtual.arena_trim(&a.raw, keep)
	}
}

// Resets `a` to 0 bytes used, trimming in-place to `trim_keep` if usage or commit exceeded `trim_threshold`.
reset :: proc(a: ^Arena) {
	used_before := total_used(a)
	committed_before := a.raw.curr_block.committed if a.raw.curr_block != nil else 0

	when ASAN_ENABLED {
		_asan_unpoison_all_blocks(a.raw.curr_block)
	}

	virtual.arena_free_all(&a.raw)

	committed_after := a.raw.curr_block.committed if a.raw.curr_block != nil else 0
	if a.trim_threshold > 0 && (used_before > a.trim_threshold || committed_before > a.trim_threshold || committed_after > a.trim_threshold) {
		_ = virtual.arena_trim(&a.raw, a.trim_keep)
	}

	when ASAN_ENABLED {
		if block := a.raw.curr_block; block != nil && block.committed > 0 {
			sanitizer.address_poison(block.base[:block.committed])
		}
	}
}

// Releases all virtual memory blocks owned by `a` and zeroes `a^`.
destroy :: proc(a: ^Arena) {
	when ASAN_ENABLED {
		_asan_unpoison_all_blocks(a.raw.curr_block)
	}
	virtual.arena_destroy(&a.raw)
	a^ = {}
}

// Begins a scratch rollback scope on `a`.
@(require_results)
temp_begin :: proc(a: ^Arena) -> Temp {
	return virtual.arena_temp_begin(&a.raw)
}

// Rolls back all allocations made since `temp_begin` and re-poisons the reclaimed tail under ASan.
temp_end :: proc(t: Temp) {
	when ASAN_ENABLED {
		if t.arena != nil {
			for block := t.arena.curr_block; block != nil && block != t.block; block = block.prev {
				if block.committed > 0 {
					sanitizer.address_unpoison(block.base[:block.committed])
				}
			}
			if t.block != nil && t.used < t.block.committed {
				sanitizer.address_unpoison(t.block.base[t.used:t.block.committed])
			}
		}
	}

	virtual.arena_temp_end(t)

	when ASAN_ENABLED {
		if t.arena != nil {
			if block := t.arena.curr_block; block != nil && block.used < block.committed {
				sanitizer.address_poison(block.base[block.used:block.committed])
			}
		}
	}
}

// Allocates a zero-initialized `^T` directly from `a` (bypasses `mem.Allocator` vtable when `!ASAN_ENABLED`).
@(require_results)
alloc :: #force_inline proc(a: ^Arena, $T: typeid, loc := #caller_location) -> (ptr: ^T, err: virtual.Allocator_Error) {
	buf := _alloc_bytes(a, size_of(T), align_of(T), loc) or_return
	return (^T)(raw_data(buf)), nil
}

// Allocates a `^T` initialized with `val` directly from `a`.
@(require_results)
alloc_clone :: #force_inline proc(a: ^Arena, val: $T, loc := #caller_location) -> (ptr: ^T, err: virtual.Allocator_Error) {
	ptr = alloc(a, T, loc) or_return
	if ptr != nil {
		ptr^ = val
	}
	return ptr, nil
}

// Allocates a zero-initialized `[]T` of length `count` directly from `a`.
@(require_results)
alloc_slice :: #force_inline proc(
	a: ^Arena,
	$T: typeid,
	#any_int count: int,
	loc := #caller_location,
) -> (res: []T, err: virtual.Allocator_Error) {
	runtime.make_slice_error_loc(loc, count)
	if count == 0 {
		return nil, nil
	}
	byte_size, did_overflow := intrinsics.overflow_mul(uint(size_of(T)), uint(count))
	if did_overflow {
		return nil, .Out_Of_Memory
	}
	buf := _alloc_bytes(a, byte_size, align_of(T), loc) or_return
	if buf == nil && size_of(T) != 0 {
		return nil, nil
	}
	return ([^]T)(raw_data(buf))[:count], nil
}

// Allocates a `[]T` copy of `src` in `a` (returns `nil, nil` for empty `src`).
@(require_results)
alloc_slice_clone :: #force_inline proc(a: ^Arena, src: []$T, loc := #caller_location) -> (dst: []T, err: virtual.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	dst = alloc_slice(a, T, len(src), loc) or_return
	copy(dst, src)
	return dst, nil
}

// Copies `s` into `a` (returns `"", nil` for empty `s`).
@(require_results)
alloc_string :: proc(a: ^Arena, s: string, loc := #caller_location) -> (res: string, err: virtual.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	buf := _alloc_bytes(a, uint(len(s)), 1, loc) or_return
	copy(buf, s)
	return string(buf), nil
}

// Concatenates `parts` into a single arena-allocated string (returns `"", nil` if total length is 0).
@(require_results)
alloc_concat :: proc(a: ^Arena, parts: ..string, loc := #caller_location) -> (res: string, err: virtual.Allocator_Error) {
	total: uint
	for p in parts {
		next, did_overflow := intrinsics.overflow_add(total, uint(len(p)))
		if did_overflow {
			return "", .Out_Of_Memory
		}
		total = next
	}
	if total == 0 {
		return "", nil
	}
	buf := _alloc_bytes(a, total, 1, loc) or_return
	offset := 0
	for p in parts {
		if len(p) == 0 {
			continue
		}
		copy(buf[offset:], p)
		offset += len(p)
	}
	return string(buf), nil
}

@(private="file", require_results)
_alloc_bytes :: #force_inline proc(
	a: ^Arena,
	byte_size: uint,
	alignment: uint,
	loc := #caller_location,
) -> ([]byte, virtual.Allocator_Error) {
	when ASAN_ENABLED {
		if byte_size == 0 {
			return nil, nil
		}
		prev_block := a.raw.curr_block
		prev_committed := prev_block.committed if prev_block != nil else 0
		buf, err := virtual.arena_alloc(&a.raw, byte_size, alignment, loc)
		if err == nil {
			_asan_sync_after_alloc(a, prev_block, prev_committed, buf)
		}
		return buf, err
	} else {
		return virtual.arena_alloc(&a.raw, byte_size, alignment, loc)
	}
}

@(private="file")
_asan_unpoison_all_blocks :: proc(head: ^virtual.Memory_Block) {
	for block := head; block != nil; block = block.prev {
		if block.committed > 0 {
			sanitizer.address_unpoison(block.base[:block.committed])
		}
	}
}

@(private="file")
_asan_sync_after_alloc :: proc(
	a: ^Arena,
	prev_block: ^virtual.Memory_Block,
	prev_committed: uint,
	buf: []byte,
) {
	if curr := a.raw.curr_block; curr != nil {
		if curr != prev_block {
			if curr.committed > 0 {
				sanitizer.address_poison(curr.base[:curr.committed])
			}
		} else if curr.committed > prev_committed {
			sanitizer.address_poison(curr.base[prev_committed:curr.committed])
		}
	}
	if len(buf) > 0 {
		sanitizer.address_unpoison(buf)
	}
}

@(private="file", require_results)
_curr_block_live_used :: proc(a: ^Arena) -> uint {
	block := a.raw.curr_block
	if block == nil {
		return 0
	}
	return block.used + (virtual.arena_total_used(&a.raw) - a.raw.total_used)
}

@(private="file")
_asan_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	byte_size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (buf: []byte, err: virtual.Allocator_Error) {
	a := (^Arena)(allocator_data)

	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return _alloc_bytes(a, uint(byte_size), uint(alignment), location)
	case .Free:
		return nil, .Mode_Not_Implemented
	case .Free_All:
		_asan_unpoison_all_blocks(a.raw.curr_block)
		virtual.arena_free_all(&a.raw, location)
		if block := a.raw.curr_block; block != nil && block.committed > 0 {
			sanitizer.address_poison(block.base[:block.committed])
		}
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		return _asan_resize(a, mode, byte_size, alignment, old_memory, old_size, location)
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free_All, .Resize, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, nil
}

@(private="file", require_results)
_asan_resize :: proc(
	a: ^Arena,
	mode: mem.Allocator_Mode,
	byte_size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (buf: []byte, err: virtual.Allocator_Error) {
	if old_memory == nil {
		return _alloc_bytes(a, uint(byte_size), uint(alignment), location)
	}
	if byte_size == 0 {
		return nil, .Mode_Not_Implemented
	}

	old_ptr := ([^]byte)(old_memory)
	is_aligned := (uintptr(old_memory) & uintptr(alignment - 1)) == 0
	if byte_size == old_size && is_aligned {
		return old_ptr[:byte_size], nil
	}
	if byte_size < old_size && is_aligned {
		buf, err = virtual.arena_allocator_proc(&a.raw, mode, byte_size, alignment, old_memory, old_size, location)
		if err == nil {
			sanitizer.address_poison(old_ptr[byte_size:old_size])
		}
		return buf, err
	}

	prev_block := a.raw.curr_block
	prev_used := _curr_block_live_used(a)
	if prev_block != nil && prev_used < prev_block.committed {
		sanitizer.address_unpoison(prev_block.base[prev_used:prev_block.committed])
	}

	buf, err = virtual.arena_allocator_proc(&a.raw, mode, byte_size, alignment, old_memory, old_size, location)

	curr := a.raw.curr_block
	if prev_block != nil && curr != prev_block && prev_block.used < prev_block.committed {
		sanitizer.address_poison(prev_block.base[prev_block.used:prev_block.committed])
	}
	if curr != nil {
		curr_used := _curr_block_live_used(a)
		if curr != prev_block {
			if curr.committed > 0 {
				sanitizer.address_poison(curr.base[:curr.committed])
			}
		} else {
			if err == nil && len(buf) > 0 {
				buf_addr := uintptr(raw_data(buf))
				prev_end_addr := uintptr(curr.base) + uintptr(prev_used)
				if buf_addr > prev_end_addr {
					gap := uint(buf_addr - prev_end_addr)
					sanitizer.address_poison(curr.base[prev_used:prev_used + gap])
				}
			}
			if curr_used < curr.committed {
				sanitizer.address_poison(curr.base[curr_used:curr.committed])
			}
		}
	}

	if err == nil {
		if len(buf) > 0 {
			sanitizer.address_unpoison(buf)
		}
		if rawptr(raw_data(buf)) != old_memory && old_size > 0 {
			sanitizer.address_poison(old_ptr[:old_size])
		}
	}
	return buf, err
}
