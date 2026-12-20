#+vet explicit-allocators
package arena

import "base:intrinsics"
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
	mode:              Arena_Mode,
	reserve_size:      uint,
	commit_size:       uint,
	trim_threshold:    uint,
	trim_keep:         uint,
	advise_huge_pages: bool, // Linux THP opt-in (MADV_HUGEPAGE) once a block commits >= 2 MiB; ignored under ASan
}

// Virtual-memory block header placed at the base of each OS reservation.
Block :: struct {
	prev:         ^Block,
	base:         [^]byte,
	used:         uint,
	committed:    uint,
	reserved:     uint,
	raw_size:     uint,
	raw_comm:     uint,
	huge_advised: bool,
}

// Single-threaded virtual-memory bump arena with hot `cur`/`end`/`needs_zero` in Cache Line 0.
Arena :: struct {
	cur:                 uintptr,
	end:                 uintptr,
	curr_block:          ^Block,
	needs_zero:          bool,
	mode:                Arena_Mode,
	advise_huge_pages:   bool,
	prev_blocks_used:    uint,
	default_commit_size: uint,
	min_block_size:      uint,
	trim_threshold:      uint,
	trim_keep:           uint,
	temp_count:          uint,
}

Temp :: struct {
	arena: ^Arena,
	block: ^Block,
	cur:   uintptr,
}

// Initializes `a` with single-threaded VM bump allocation and optional ASan poisoning.
@(require_results)
init :: proc "contextless" (a: ^Arena, opts: Arena_Options = {}) -> virtual.Allocator_Error {
	a^ = {}
	a.mode = opts.mode
	a.advise_huge_pages = opts.advise_huge_pages
	a.trim_threshold = opts.trim_threshold if opts.trim_threshold > 0 else DEFAULT_TRIM_THRESHOLD
	trim_keep := opts.trim_keep if opts.trim_keep > 0 else DEFAULT_TRIM_KEEP
	a.trim_keep = min(trim_keep, a.trim_threshold)

	block: ^Block
	err: virtual.Allocator_Error
	switch opts.mode {
	case .Static_VM:
		reserve_size := opts.reserve_size if opts.reserve_size > 0 else DEFAULT_STATIC_RESERVE
		commit_size := opts.commit_size if opts.commit_size > 0 else DEFAULT_STATIC_COMMIT
		commit_size = min(commit_size, reserve_size)
		a.min_block_size = reserve_size
		a.default_commit_size = commit_size
		block, err = _block_alloc(commit_size, reserve_size, 0, a.advise_huge_pages)
	case .Growing_VM:
		min_block := opts.reserve_size if opts.reserve_size > 0 else DEFAULT_GROWING_MIN_BLOCK
		a.min_block_size = min_block
		if opts.commit_size > 0 {
			a.default_commit_size = min(opts.commit_size, min_block)
		}
		block, err = _block_alloc(0, min_block, 0, a.advise_huge_pages)
	}
	if err != nil {
		a^ = {}
		return err
	}

	a.curr_block = block
	a.cur = uintptr(block.base)
	a.end = uintptr(block.base) + uintptr(block.committed)

	when ASAN_ENABLED {
		if block.committed > 0 {
			sanitizer.address_poison(block.base[:block.committed])
		}
	}
	return nil
}

// Returns a single-threaded `mem.Allocator` backed by `a`.
@(require_results)
allocator :: proc "contextless" (a: ^Arena) -> mem.Allocator {
	return mem.Allocator{procedure = _allocator_proc, data = a}
}

// Returns the live number of bytes used across all blocks.
@(require_results)
total_used :: #force_inline proc "contextless" (a: ^Arena) -> uint {
	if a.curr_block == nil {
		return a.prev_blocks_used
	}
	return a.prev_blocks_used + uint(a.cur - uintptr(a.curr_block.base))
}

// Decommits unused pages past `max(keep, used)` on the current block; returns bytes decommitted.
trim :: proc "contextless" (a: ^Arena, keep: uint = 0) -> uint {
	block := a.curr_block
	if block == nil || a.temp_count > 0 {
		return 0
	}

	live_used := uint(a.cur - uintptr(block.base))
	block.used = live_used

	base_offset := uint(uintptr(block.base) - uintptr(block))
	kept := _align_up(base_offset + max(keep, live_used), uint(mem.PAGE_SIZE))
	if kept >= block.raw_comm {
		return 0
	}

	new_committed := kept - base_offset
	decommitted := block.raw_comm - kept

	when ASAN_ENABLED {
		// Unpoison decommitted pages so `destroy` never leaks stale shadow bytes across `munmap`.
		if block.committed > new_committed {
			sanitizer.address_unpoison(block.base[new_committed:block.committed])
		}
	}

	virtual.decommit(rawptr(uintptr(block) + uintptr(kept)), decommitted)
	block.raw_comm = kept
	block.committed = new_committed
	a.end = uintptr(block.base) + uintptr(new_committed)
	return decommitted
}

// Resets `a` to 0 bytes used, trimming in-place to `trim_keep` if usage or commit exceeded `trim_threshold`.
reset :: proc "contextless" (a: ^Arena) {
	used_before := total_used(a)
	committed_before := a.curr_block.committed if a.curr_block != nil else 0

	_free_all_unpoisoned(a)

	committed_after := a.curr_block.committed if a.curr_block != nil else 0
	if a.trim_threshold > 0 && (used_before > a.trim_threshold || committed_before > a.trim_threshold || committed_after > a.trim_threshold) {
		_ = trim(a, a.trim_keep)
	}

	when ASAN_ENABLED {
		if block := a.curr_block; block != nil && block.committed > 0 {
			sanitizer.address_poison(block.base[:block.committed])
		}
	}
}

// Releases all virtual memory blocks owned by `a` and zeroes `a^`.
destroy :: proc "contextless" (a: ^Arena) {
	when ASAN_ENABLED {
		_asan_unpoison_all_blocks(a.curr_block)
	}
	for block := a.curr_block; block != nil; {
		prev := block.prev
		virtual.release(block, block.raw_size)
		block = prev
	}
	a^ = {}
}

// Begins a scratch rollback scope on `a`.
@(require_results)
temp_begin :: proc(a: ^Arena) -> Temp {
	assert(a != nil, "nil arena")
	a.temp_count += 1
	return Temp{
		arena = a,
		block = a.curr_block,
		cur   = a.cur,
	}
}

// Rolls back all allocations made since `temp_begin` and re-poisons the reclaimed tail under ASan.
temp_end :: proc(t: Temp) {
	assert(t.arena != nil, "nil arena")
	a := t.arena
	assert(a.temp_count > 0, "double-use of temp_end")

	if t.block != nil {
		found := false
		for b := a.curr_block; b != nil; b = b.prev {
			if b == t.block {
				found = true
				break
			}
		}
		assert(found, "memory block stored within Temp not owned by Arena")

		for a.curr_block != t.block {
			when ASAN_ENABLED {
				if a.curr_block.committed > 0 {
					sanitizer.address_unpoison(a.curr_block.base[:a.curr_block.committed])
				}
			}
			_pop_curr_block(a)
		}

		block := a.curr_block
		live_used := uint(a.cur - uintptr(block.base))
		saved_used := uint(t.cur - uintptr(block.base))
		assert(live_used >= saved_used, "out of order use of temp_end")

		if live_used > saved_used {
			a.needs_zero = true
		}
		a.cur = t.cur
		block.used = saved_used

		when ASAN_ENABLED {
			if saved_used < block.committed {
				sanitizer.address_poison(block.base[saved_used:block.committed])
			}
		}
	} else {
		_free_all_unpoisoned(a)
		when ASAN_ENABLED {
			if block := a.curr_block; block != nil && block.committed > 0 {
				sanitizer.address_poison(block.base[:block.committed])
			}
		}
	}

	a.temp_count -= 1
}

// Allocates a zero-initialized `^T` directly from `a`.
@(require_results)
alloc :: #force_inline proc "contextless" (a: ^Arena, $T: typeid) -> (ptr: ^T, err: virtual.Allocator_Error) {
	when size_of(T) == 0 {
		return nil, nil
	} else {
		raw := _alloc_ptr_const(a, size_of(T), align_of(T)) or_return
		if intrinsics.unlikely(a.needs_zero) {
			mem.zero(raw, size_of(T))
		}
		return (^T)(raw), nil
	}
}

// Allocates a `^T` directly from `a` on the minimal bump fast-path.
@(require_results)
alloc_uninit :: #force_inline proc "contextless" (a: ^Arena, $T: typeid) -> (ptr: ^T, err: virtual.Allocator_Error) {
	when size_of(T) == 0 {
		return nil, nil
	} else {
		raw := _alloc_ptr_const(a, size_of(T), align_of(T)) or_return
		return (^T)(raw), nil
	}
}

// Allocates `size` uninitialized bytes aligned to `align` (used by cold parser slow paths).
@(require_results)
alloc_bytes_raw :: proc "contextless" (
	a: ^Arena,
	size: uint,
	align: uint,
) -> (
	ptr: rawptr,
	err: virtual.Allocator_Error,
) {
	buf := _alloc_bytes(a, size, align) or_return
	return raw_data(buf), nil
}

// Allocates a `^T` initialized with `val` directly from `a`.
@(require_results)
alloc_clone :: #force_inline proc "contextless" (a: ^Arena, val: $T) -> (ptr: ^T, err: virtual.Allocator_Error) {
	when size_of(T) == 0 {
		return nil, nil
	} else {
		ptr = alloc_uninit(a, T) or_return
		ptr^ = val
		return ptr, nil
	}
}

// Allocates a zero-initialized `[]T` of length `count` directly from `a`.
@(require_results)
alloc_slice :: #force_inline proc "contextless" (
	a: ^Arena,
	$T: typeid,
	#any_int count: int,
) -> (
	res: []T,
	err: virtual.Allocator_Error,
) #no_bounds_check {
	if intrinsics.unlikely(count < 0) {
		return nil, .Invalid_Argument
	}
	if count == 0 {
		return nil, nil
	}
	when size_of(T) == 0 {
		return ([^]T)(rawptr(a.cur))[:count], nil
	} else {
		byte_size, did_overflow := intrinsics.overflow_mul(uint(size_of(T)), uint(count))
		if intrinsics.unlikely(did_overflow) {
			return nil, .Out_Of_Memory
		}
		buf := _alloc_bytes(a, byte_size, align_of(T)) or_return
		if intrinsics.unlikely(a.needs_zero) {
			mem.zero(raw_data(buf), int(byte_size))
		}
		return ([^]T)(raw_data(buf))[:count], nil
	}
}

// Allocates a 1-element `[]T` initialized with `val` directly from `a` via the constant-size bump fast-path.
@(require_results)
alloc_slice_1 :: #force_inline proc "contextless" (
	a: ^Arena,
	val: $T,
) -> (
	dst: []T,
	err: virtual.Allocator_Error,
) #no_bounds_check {
	when size_of(T) == 0 {
		return ([^]T)(rawptr(a.cur))[:1], nil
	} else {
		raw := _alloc_ptr_const(a, size_of(T), align_of(T)) or_return
		ptr := ([^]T)(raw)
		ptr[0] = val
		return ptr[:1], nil
	}
}

// Allocates a `[]T` copy of `src` in `a` without location or small-type overflow overhead.
@(require_results)
alloc_slice_clone_fast :: #force_inline proc "contextless" (
	a: ^Arena,
	src: []$T,
) -> (
	dst: []T,
	err: virtual.Allocator_Error,
) #no_bounds_check {
	n := len(src)
	if n == 0 {
		return nil, nil
	}
	when size_of(T) == 0 {
		return ([^]T)(rawptr(a.cur))[:n], nil
	} else {
		byte_size: uint
		when size_of(T) <= 128 {
			byte_size = uint(n) * size_of(T)
		} else {
			did_overflow: bool
			byte_size, did_overflow = intrinsics.overflow_mul(uint(size_of(T)), uint(n))
			if intrinsics.unlikely(did_overflow) {
				return nil, .Out_Of_Memory
			}
		}
		buf := _alloc_bytes(a, byte_size, align_of(T)) or_return
		dst = ([^]T)(raw_data(buf))[:n]
		if n <= 4 {
			for i in 0 ..< n {
				dst[i] = src[i]
			}
		} else {
			copy(dst, src)
		}
		return dst, nil
	}
}

// Allocates a `[]T` copy of `src` in `a` (returns `nil, nil` for empty `src`).
@(require_results)
alloc_slice_clone :: #force_inline proc "contextless" (a: ^Arena, src: []$T) -> (dst: []T, err: virtual.Allocator_Error) {
	return alloc_slice_clone_fast(a, src)
}

// Copies `s` into `a` (returns `"", nil` for empty `s`).
@(require_results)
alloc_string :: proc "contextless" (a: ^Arena, s: string) -> (res: string, err: virtual.Allocator_Error) {
	if len(s) == 0 {
		return "", nil
	}
	buf := _alloc_bytes(a, uint(len(s)), 1) or_return
	copy(buf, s)
	return string(buf), nil
}

// Concatenates `parts` into a single arena-allocated string (returns `"", nil` if total length is 0).
@(require_results)
alloc_concat :: proc "contextless" (a: ^Arena, parts: ..string) -> (res: string, err: virtual.Allocator_Error) {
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
	buf := _alloc_bytes(a, total, 1) or_return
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

// =============================================================================
// Internal Bump Fast-Path, VM Block Management & ASan Hooks
// =============================================================================

@(private = "file", require_results)
_align_up :: #force_inline proc "contextless" (v, align: uint) -> uint {
	return (v + (align - 1)) &~ (align - 1)
}

@(private = "file", require_results)
_alloc_ptr_const :: #force_inline proc "contextless" (
	a: ^Arena,
	$SIZE: uint,
	$ALIGN: uint,
) -> (
	rawptr,
	virtual.Allocator_Error,
) #no_bounds_check {
	when ASAN_ENABLED {
		buf, err := _alloc_bytes_asan(a, SIZE, ALIGN)
		return raw_data(buf), err
	} else {
		// Invariant: `a.cur` is always 8-byte aligned (and `a.end` is 64-byte aligned),
		// so ALIGN <= 8 requires ZERO runtime alignment instructions — a 5-instruction bump!
		BUMP_SIZE :: (SIZE + 7) &~ uint(7)
		cur := a.cur
		when ALIGN > 8 {
			cur = (cur + uintptr(ALIGN - 1)) &~ uintptr(ALIGN - 1)
		}
		next := cur + uintptr(BUMP_SIZE)
		when BUMP_SIZE >= (1 << 30) {
			if intrinsics.likely(next <= a.end && next >= cur) {
				a.cur = next
				return rawptr(cur), nil
			}
		} else {
			if intrinsics.likely(next <= a.end) {
				a.cur = next
				return rawptr(cur), nil
			}
		}
		return _alloc_slow(a, SIZE, ALIGN)
	}
}

@(private = "file", require_results)
_bump_fast :: #force_inline proc "contextless" (
	a: ^Arena,
	byte_size: uint,
	alignment: uint,
) -> (
	[]byte,
	virtual.Allocator_Error,
) #no_bounds_check {
	if byte_size == 0 {
		return nil, nil
	}
	aligned := a.cur
	if alignment > 8 {
		mask := uintptr(alignment - 1)
		aligned = (aligned + mask) &~ mask
	}
	bumped_size, ov := intrinsics.overflow_add(byte_size, uint(7))
	if intrinsics.likely(!ov) {
		bumped_size &= ~uint(7)
		next := aligned + uintptr(bumped_size)
		if intrinsics.likely(next <= a.end && next >= aligned) {
			a.cur = next
			return ([^]byte)(rawptr(aligned))[:byte_size], nil
		}
	}
	raw, err := _alloc_slow(a, byte_size, alignment)
	if err != nil {
		return nil, err
	}
	return ([^]byte)(raw)[:byte_size], nil
}

@(private = "file", require_results)
_alloc_bytes :: #force_inline proc "contextless" (
	a: ^Arena,
	byte_size: uint,
	alignment: uint,
) -> (
	[]byte,
	virtual.Allocator_Error,
) {
	when ASAN_ENABLED {
		return _alloc_bytes_asan(a, byte_size, alignment)
	} else {
		return _bump_fast(a, byte_size, alignment)
	}
}

@(private = "file", require_results)
_alloc_bytes_asan :: #force_no_inline proc "contextless" (
	a: ^Arena,
	byte_size: uint,
	alignment: uint,
) -> (
	[]byte,
	virtual.Allocator_Error,
) #no_bounds_check {
	if byte_size == 0 {
		return nil, nil
	}
	eff_align := max(alignment, 1)
	prev_block := a.curr_block
	prev_committed := prev_block.committed if prev_block != nil else 0

	buf, err := _bump_fast(a, byte_size, eff_align)
	if err == nil {
		_asan_sync_after_alloc(a, prev_block, prev_committed, buf)
	}
	return buf, err
}

@(private = "file", cold, require_results)
_alloc_slow :: #force_no_inline proc "contextless" (
	a: ^Arena,
	byte_size: uint,
	alignment: uint,
) -> (
	ptr: rawptr,
	err: virtual.Allocator_Error,
) #no_bounds_check {
	if byte_size == 0 {
		return nil, nil
	}
	eff_align := max(alignment, 1)
	if eff_align & (eff_align - 1) != 0 {
		return nil, .Invalid_Argument
	}

	// Maintain `a.cur % 8 == 0` invariant on every allocation.
	bumped_size, ov_sz := intrinsics.overflow_add(byte_size, uint(7))
	if ov_sz {
		return nil, .Out_Of_Memory
	}
	bumped_size &= ~uint(7)

	// 1. Try committing more pages within the current block's reservation.
	if block := a.curr_block; block != nil {
		live_used := uint(a.cur - uintptr(block.base))
		pad := (eff_align - (uint(a.cur) & (eff_align - 1))) & (eff_align - 1)
		aligned_off, ov1 := intrinsics.overflow_add(live_used, pad)
		new_used, ov2 := intrinsics.overflow_add(aligned_off, bumped_size)
		if !ov1 && !ov2 && new_used <= block.reserved {
			_commit_block_to(block, new_used, a.default_commit_size, a.advise_huge_pages) or_return
			a.cur = uintptr(block.base) + uintptr(new_used)
			a.end = uintptr(block.base) + uintptr(block.committed)
			return &block.base[aligned_off], nil
		}
	}

	// 2. Current block cannot satisfy the request.
	if a.mode == .Static_VM {
		if a.curr_block == nil {
			reserve_sz := a.min_block_size if a.min_block_size > 0 else DEFAULT_STATIC_RESERVE
			commit_sz := a.default_commit_size if a.default_commit_size > 0 else DEFAULT_STATIC_COMMIT
			commit_sz = min(commit_sz, reserve_sz)
			block := _block_alloc(commit_sz, reserve_sz, eff_align, a.advise_huge_pages) or_return
			a.curr_block = block
			a.cur = uintptr(block.base)
			a.end = uintptr(block.base) + uintptr(block.committed)
			return _alloc_slow(a, byte_size, eff_align)
		}
		return nil, .Out_Of_Memory
	}

	// 3. Growing_VM: allocate and prepare a chained block before mutating arena state.
	min_block := a.min_block_size if a.min_block_size > 0 else DEFAULT_GROWING_MIN_BLOCK
	def_commit := a.default_commit_size
	if def_commit == 0 {
		def_commit = min(8 * mem.Megabyte, min_block)
	}
	needed_commit := max(bumped_size, def_commit)
	needed_reserve := max(needed_commit, min_block)

	new_block := _block_alloc(needed_commit, needed_reserve, eff_align, a.advise_huge_pages) or_return

	pad := (eff_align - (uint(uintptr(new_block.base)) & (eff_align - 1))) & (eff_align - 1)
	new_used, ov := intrinsics.overflow_add(pad, bumped_size)
	if ov {
		virtual.release(new_block, new_block.raw_size)
		return nil, .Out_Of_Memory
	}
	if new_used > new_block.committed {
		if commit_err := _commit_block_to(new_block, new_used, def_commit, a.advise_huge_pages); commit_err != nil {
			virtual.release(new_block, new_block.raw_size)
			return nil, commit_err
		}
	}

	if prev := a.curr_block; prev != nil {
		prev.used = uint(a.cur - uintptr(prev.base))
		a.prev_blocks_used += prev.used
	}
	new_block.prev = a.curr_block
	a.curr_block = new_block
	a.cur = uintptr(new_block.base) + uintptr(new_used)
	a.end = uintptr(new_block.base) + uintptr(new_block.committed)
	return &new_block.base[pad], nil
}

@(private = "file", require_results)
_block_alloc :: proc "contextless" (
	committed, reserved: uint,
	alignment: uint = 0,
	advise_huge_pages: bool = false,
) -> (
	block: ^Block,
	err: virtual.Allocator_Error,
) {
	page_size := uint(mem.PAGE_SIZE)
	overhead := size_of(Block) + 3 * page_size
	if alignment > (max(uint) - overhead) / 2 || reserved > max(uint) - overhead - 2 * alignment {
		return nil, .Out_Of_Memory
	}

	eff_align := max(alignment, uint(64))
	base_offset := _align_up(size_of(Block), eff_align)

	raw_reserved := _align_up(base_offset + reserved, page_size)
	raw_committed := _align_up(base_offset + committed, page_size)
	min_commit := _align_up(base_offset, page_size)
	raw_committed = clamp(raw_committed, min_commit, raw_reserved)

	data := virtual.reserve(raw_reserved) or_return
	if commit_err := virtual.commit(raw_data(data), raw_committed); commit_err != nil {
		virtual.release(raw_data(data), raw_reserved)
		return nil, commit_err
	}

	block = (^Block)(raw_data(data))
	block.prev = nil
	block.base = ([^]byte)(raw_data(data))[base_offset:]
	block.used = 0
	block.committed = raw_committed - base_offset
	block.reserved = raw_reserved - base_offset
	block.raw_size = raw_reserved
	block.raw_comm = raw_committed
	block.huge_advised = false
	if advise_huge_pages {
		_advise_block_huge_pages(block)
	}
	return block, nil
}

@(private = "file", require_results)
_commit_block_to :: proc "contextless" (
	block: ^Block,
	min_payload_committed: uint,
	default_commit_size: uint,
	advise_huge_pages: bool = false,
) -> virtual.Allocator_Error {
	if min_payload_committed <= block.committed {
		return nil
	}
	if min_payload_committed > block.reserved {
		return .Out_Of_Memory
	}

	base_offset := uint(uintptr(block.base) - uintptr(block))
	needed_extra := min_payload_committed - block.committed
	extra := max(needed_extra, block.committed >> 1)
	target_raw := _align_up(base_offset + block.committed + extra, uint(mem.PAGE_SIZE))
	if default_commit_size > 0 {
		target_raw = max(target_raw, _align_up(base_offset + default_commit_size, uint(mem.PAGE_SIZE)))
	}
	target_raw = min(target_raw, block.raw_size)

	virtual.commit(rawptr(uintptr(block) + uintptr(block.raw_comm)), target_raw - block.raw_comm) or_return
	block.raw_comm = target_raw
	block.committed = target_raw - base_offset
	if advise_huge_pages {
		_advise_block_huge_pages(block)
	}
	return nil
}

@(private = "file")
_pop_curr_block :: proc "contextless" (a: ^Arena) {
	free_block := a.curr_block
	if free_block == nil {
		return
	}
	prev := free_block.prev
	virtual.release(free_block, free_block.raw_size)
	a.curr_block = prev
	if prev != nil {
		a.prev_blocks_used -= prev.used
		a.cur = uintptr(prev.base) + uintptr(prev.used)
		a.end = uintptr(prev.base) + uintptr(prev.committed)
	} else {
		a.prev_blocks_used = 0
		a.cur = 0
		a.end = 0
	}
}

@(private = "file")
_free_all_unpoisoned :: proc "contextless" (a: ^Arena) {
	when ASAN_ENABLED {
		_asan_unpoison_all_blocks(a.curr_block)
	}
	for a.curr_block != nil && a.curr_block.prev != nil {
		_pop_curr_block(a)
	}
	if block := a.curr_block; block != nil {
		live_used := uint(a.cur - uintptr(block.base))
		if live_used > 0 {
			a.needs_zero = true
		}
		block.used = 0
		a.cur = uintptr(block.base)
		a.end = uintptr(block.base) + uintptr(block.committed)
	}
	a.prev_blocks_used = 0
}

@(private = "file")
_asan_unpoison_all_blocks :: proc "contextless" (head: ^Block) {
	for block := head; block != nil; block = block.prev {
		if block.committed > 0 {
			sanitizer.address_unpoison(block.base[:block.committed])
		}
	}
}

@(private = "file")
_asan_sync_after_alloc :: proc "contextless" (
	a: ^Arena,
	prev_block: ^Block,
	prev_committed: uint,
	buf: []byte,
) {
	if curr := a.curr_block; curr != nil {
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

@(private = "file")
_allocator_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	byte_size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> (
	buf: []byte,
	err: virtual.Allocator_Error,
) {
	_ = location
	a := (^Arena)(allocator_data)

	switch mode {
	case .Alloc:
		if intrinsics.unlikely(byte_size < 0) {
			return nil, .Invalid_Argument
		}
		buf, err = _alloc_bytes(a, uint(byte_size), max(uint(alignment), 1))
		if err == nil && intrinsics.unlikely(a.needs_zero) && byte_size > 0 {
			mem.zero(raw_data(buf), byte_size)
		}
		return buf, err
	case .Alloc_Non_Zeroed:
		if intrinsics.unlikely(byte_size < 0) {
			return nil, .Invalid_Argument
		}
		return _alloc_bytes(a, uint(byte_size), max(uint(alignment), 1))
	case .Free:
		return nil, .Mode_Not_Implemented
	case .Free_All:
		_free_all_unpoisoned(a)
		when ASAN_ENABLED {
			if block := a.curr_block; block != nil && block.committed > 0 {
				sanitizer.address_poison(block.base[:block.committed])
			}
		}
		return nil, nil
	case .Resize:
		return _resize(a, byte_size, alignment, old_memory, old_size, true)
	case .Resize_Non_Zeroed:
		return _resize(a, byte_size, alignment, old_memory, old_size, false)
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free_All, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, nil
}

@(private = "file", require_results)
_resize :: #force_no_inline proc(
	a: ^Arena,
	byte_size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	zero_memory: bool,
) -> (
	buf: []byte,
	err: virtual.Allocator_Error,
) #no_bounds_check {
	if intrinsics.unlikely(byte_size < 0) {
		return nil, .Invalid_Argument
	}
	eff_align := max(uint(alignment), 1)
	if old_memory == nil {
		buf, err = _alloc_bytes(a, uint(byte_size), eff_align)
		if err == nil && zero_memory && intrinsics.unlikely(a.needs_zero) && byte_size > 0 {
			mem.zero(raw_data(buf), byte_size)
		}
		return buf, err
	}
	if byte_size == 0 {
		return nil, .Mode_Not_Implemented
	}

	old_ptr := ([^]byte)(old_memory)
	is_aligned := (uintptr(old_memory) & uintptr(eff_align - 1)) == 0
	if byte_size == old_size && is_aligned {
		return old_ptr[:byte_size], nil
	}

	if is_aligned {
		old_bumped := _align_up(uint(old_size), 8)
		if block := a.curr_block; block != nil &&
		   uintptr(old_memory) >= uintptr(block.base) &&
		   uintptr(old_memory) + uintptr(old_bumped) == a.cur {
			start := uint(uintptr(old_memory) - uintptr(block.base))
			old_end := start + uint(old_size)
			new_bumped, ov_b := intrinsics.overflow_add(uint(byte_size), uint(7))
			new_cur_off, ov := intrinsics.overflow_add(start, new_bumped &~ uint(7))
			if !ov_b && !ov && new_cur_off <= block.reserved {
				if byte_size > old_size {
					if new_cur_off > block.committed {
						when ASAN_ENABLED {
							prev_committed := block.committed
						}
						_commit_block_to(block, new_cur_off, a.default_commit_size, a.advise_huge_pages) or_return
						a.end = uintptr(block.base) + uintptr(block.committed)
						when ASAN_ENABLED {
							if block.committed > prev_committed {
								sanitizer.address_poison(block.base[prev_committed:block.committed])
							}
						}
					}
					a.cur = uintptr(block.base) + uintptr(new_cur_off)
					new_end := start + uint(byte_size)
					when ASAN_ENABLED {
						sanitizer.address_unpoison(block.base[old_end:new_end])
					}
					if zero_memory && intrinsics.unlikely(a.needs_zero) {
						mem.zero(rawptr(&block.base[old_end]), byte_size - old_size)
					}
					return block.base[start:new_end], nil
				}

				if a.temp_count == 0 {
					a.needs_zero = true
					a.cur = uintptr(block.base) + uintptr(new_cur_off)
					block.used = new_cur_off
				} else {
					a.needs_zero = true
				}
				when ASAN_ENABLED {
					sanitizer.address_poison(old_ptr[byte_size:old_size])
				}
				return old_ptr[:byte_size], nil
			}
		}

		if byte_size < old_size {
			a.needs_zero = true
			when ASAN_ENABLED {
				sanitizer.address_poison(old_ptr[byte_size:old_size])
			}
			return old_ptr[:byte_size], nil
		}
	}

	new_buf := _alloc_bytes(a, uint(byte_size), eff_align) or_return
	copy_len := max(min(old_size, byte_size), 0)
	if copy_len > 0 {
		copy(new_buf, old_ptr[:copy_len])
	}
	if zero_memory && intrinsics.unlikely(a.needs_zero) && byte_size > copy_len {
		mem.zero(rawptr(&new_buf[copy_len]), byte_size - copy_len)
	}
	if old_size > 0 {
		when ASAN_ENABLED {
			sanitizer.address_poison(old_ptr[:old_size])
		}
	}
	return new_buf, nil
}
