package arena

import "base:runtime"
import "base:sanitizer"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"

_ :: sanitizer

@(test)
test_init_static_and_growing_defaults :: proc(t: ^testing.T) {
	// Default zero-value options -> Static_VM with DEFAULT_* settings.
	a_static: Arena
	err := init(&a_static)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, a_static.mode, Arena_Mode.Static_VM)
	testing.expect_value(t, a_static.trim_threshold, uint(DEFAULT_TRIM_THRESHOLD))
	testing.expect_value(t, a_static.trim_keep, uint(DEFAULT_TRIM_KEEP))
	testing.expect_value(t, total_used(&a_static), uint(0))
	testing.expect(t, a_static.curr_block != nil, "expected initial static block")
	testing.expect_value(t, a_static.cur, uintptr(a_static.curr_block.base))
	testing.expect_value(t, a_static.end, uintptr(a_static.curr_block.base) + uintptr(a_static.curr_block.committed))
	testing.expect(t, a_static.curr_block.committed >= DEFAULT_STATIC_COMMIT, "expected >= 1 MiB committed")

	p, alloc_err := alloc_clone(&a_static, u64(0xCAFE_BABE_1234_5678))
	testing.expect_value(t, alloc_err, nil)
	testing.expect(t, p != nil, "expected non-nil allocation")
	testing.expect_value(t, p^, u64(0xCAFE_BABE_1234_5678))

	destroy(&a_static)
	testing.expect_value(t, a_static.curr_block, nil)
	testing.expect_value(t, a_static.cur, uintptr(0))
	testing.expect_value(t, a_static.end, uintptr(0))
	testing.expect_value(t, a_static.trim_threshold, uint(0))
	testing.expect_value(t, a_static.trim_keep, uint(0))

	// Growing_VM with custom minimum block size.
	a_grow: Arena
	err = init(&a_grow, Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	defer destroy(&a_grow)

	testing.expect_value(t, a_grow.mode, Arena_Mode.Growing_VM)
	testing.expect(t, a_grow.curr_block != nil, "expected initial growing block")
	testing.expect_value(t, total_used(&a_grow), uint(0))

	// Allocate across multiple growing blocks.
	chunk1, e1 := alloc_slice(&a_grow, u8, 200 * mem.Kilobyte)
	chunk2, e2 := alloc_slice(&a_grow, u8, 200 * mem.Kilobyte)
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, e2, nil)
	chunk1[0] = 0xAA
	chunk1[len(chunk1) - 1] = 0x55
	chunk2[0] = 0xBB
	chunk2[len(chunk2) - 1] = 0x66

	testing.expect(t, a_grow.curr_block != nil && a_grow.curr_block.prev != nil, "expected chained growing blocks")
	testing.expect_value(t, chunk1[0], u8(0xAA))
	testing.expect_value(t, chunk1[len(chunk1) - 1], u8(0x55))
	testing.expect_value(t, chunk2[0], u8(0xBB))
	testing.expect_value(t, chunk2[len(chunk2) - 1], u8(0x66))
	testing.expect(t, total_used(&a_grow) >= 400 * mem.Kilobyte, "expected live total_used >= 400 KiB")
}

@(test)
test_multi_alignment_stress :: proc(t: ^testing.T) {
	Aligned_16 :: struct #align(16) {
		v: [2]u64,
	}
	Aligned_32 :: struct #align(32) {
		v: [4]u64,
	}
	Aligned_64 :: struct #align(64) {
		v: [8]u64,
	}

	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Static_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	al := allocator(&a)
	alignments := [?]int{1, 2, 4, 8, 16, 32, 64}

	// Mix unaligned 1-byte allocations with every power-of-two alignment up to 64.
	for round in 0 ..< 64 {
		b, err_b := alloc(&a, u8)
		testing.expect_value(t, err_b, nil)
		b^ = u8(round & 0xFF)

		for align_val in alignments {
			raw_buf, err_raw := mem.alloc_bytes(align_val + 3, align_val, al)
			testing.expect_value(t, err_raw, nil)
			addr := uintptr(raw_data(raw_buf))
			testing.expect_value(t, addr % uintptr(align_val), uintptr(0))
			for idx in 0 ..< len(raw_buf) {
				raw_buf[idx] = u8((round + idx) & 0xFF)
			}
		}

		p16, e16 := alloc(&a, Aligned_16)
		p32, e32 := alloc(&a, Aligned_32)
		p64, e64 := alloc(&a, Aligned_64)
		testing.expect_value(t, e16, nil)
		testing.expect_value(t, e32, nil)
		testing.expect_value(t, e64, nil)
		testing.expect_value(t, uintptr(p16) % 16, uintptr(0))
		testing.expect_value(t, uintptr(p32) % 32, uintptr(0))
		testing.expect_value(t, uintptr(p64) % 64, uintptr(0))
		p16.v[0] = u64(round)
		p32.v[3] = u64(round)
		p64.v[7] = u64(round)
	}
}

@(test)
test_total_used_live_accuracy :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	testing.expect_value(t, total_used(&a), uint(0))

	s1, e1 := alloc_slice(&a, u64, 16) // 128 bytes
	testing.expect_value(t, e1, nil)
	used_after_s1 := total_used(&a)
	testing.expect(t, used_after_s1 >= 128, "expected live total_used >= 128 after first alloc")
	testing.expect_value(t, len(s1), 16)

	tmp := temp_begin(&a)
	s2, e2 := alloc_slice(&a, u64, 64) // 512 bytes
	testing.expect_value(t, e2, nil)
	s2[63] = 99
	used_in_temp := total_used(&a)
	testing.expect(t, used_in_temp >= used_after_s1 + 512, "expected live total_used to include temp alloc")

	temp_end(tmp)
	testing.expect_value(t, total_used(&a), used_after_s1)

	reset(&a)
	testing.expect_value(t, total_used(&a), uint(0))
}

@(test)
test_nested_temp_rollback_static_and_growing :: proc(t: ^testing.T) {
	modes := [?]Arena_Mode{.Static_VM, .Growing_VM}
	for mode in modes {
		reserve_sz := uint(1 * mem.Megabyte) if mode == .Static_VM else uint(128 * mem.Kilobyte)
		a: Arena
		testing.expect_value(t, init(&a, Arena_Options{
			mode         = mode,
			reserve_size = reserve_sz,
			commit_size  = 64 * mem.Kilobyte,
		}), nil)

		base_val, e_base := alloc_clone(&a, u64(0x1111_2222_3333_4444))
		testing.expect_value(t, e_base, nil)
		base_used := total_used(&a)

		outer := temp_begin(&a)
		outer_slice, e_outer := alloc_slice(&a, u32, 1024)
		testing.expect_value(t, e_outer, nil)
		for idx in 0 ..< len(outer_slice) {
			outer_slice[idx] = u32(idx * 3 + 7)
		}
		outer_used := total_used(&a)
		testing.expect(t, outer_used > base_used, "expected outer_used > base_used")

		inner := temp_begin(&a)
		// Force multiple blocks in Growing_VM (each block is 128 KiB).
		big1, e_b1 := alloc_slice(&a, u8, 100 * mem.Kilobyte)
		big2, e_b2 := alloc_slice(&a, u8, 100 * mem.Kilobyte)
		big3, e_b3 := alloc_slice(&a, u8, 100 * mem.Kilobyte)
		testing.expect_value(t, e_b1, nil)
		testing.expect_value(t, e_b2, nil)
		testing.expect_value(t, e_b3, nil)
		big1[0] = 1
		big2[0] = 2
		big3[0] = 3
		testing.expect(t, total_used(&a) >= outer_used + 300 * mem.Kilobyte, "expected inner growth")
		if mode == .Growing_VM {
			testing.expect(t, a.curr_block != nil && a.curr_block.prev != nil, "expected multi-block chain in inner temp")
		}

		temp_end(inner)
		testing.expect_value(t, total_used(&a), outer_used)
		if mode == .Growing_VM {
			testing.expect(t, a.curr_block != nil && a.curr_block.prev == nil, "expected inner growing blocks freed on temp_end")
		}
		// Earlier outer and base data must remain completely intact.
		testing.expect_value(t, base_val^, u64(0x1111_2222_3333_4444))
		for idx in 0 ..< len(outer_slice) {
			testing.expect_value(t, outer_slice[idx], u32(idx * 3 + 7))
		}

		// Re-allocate after inner rollback and confirm zero-initialization.
		fresh, e_fresh := alloc_slice(&a, u64, 32)
		testing.expect_value(t, e_fresh, nil)
		for v in fresh {
			testing.expect_value(t, v, u64(0))
		}

		temp_end(outer)
		testing.expect_value(t, total_used(&a), base_used)
		testing.expect_value(t, base_val^, u64(0x1111_2222_3333_4444))

		destroy(&a)
	}
}

@(test)
test_reset_high_water_mark_trim :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode           = .Static_VM,
		reserve_size   = 8 * mem.Megabyte,
		commit_size    = 1 * mem.Megabyte,
		trim_threshold = 2 * mem.Megabyte,
		trim_keep      = 1 * mem.Megabyte,
	}), nil)
	defer destroy(&a)

	// Allocate > 2 MiB to trip high-water-mark threshold.
	huge, err := alloc_slice(&a, u8, 3 * mem.Megabyte)
	testing.expect_value(t, err, nil)
	huge[0] = 0xDE
	huge[len(huge) - 1] = 0xAD
	testing.expect(t, total_used(&a) >= 3 * mem.Megabyte, "expected >= 3 MiB used")
	committed_peak := a.curr_block.committed
	testing.expect(t, committed_peak >= 3 * mem.Megabyte, "expected >= 3 MiB committed at peak")

	reset(&a)
	testing.expect_value(t, total_used(&a), uint(0))
	testing.expect(t, a.curr_block.committed < committed_peak, "expected reset to trim committed pages")
	testing.expect(t, a.curr_block.committed <= 1 * mem.Megabyte + uint(mem.PAGE_SIZE), "expected committed near trim_keep")

	// Reuse across multiple cycles (including re-committing past 1 MiB) and verify zeroed memory.
	for cycle in 0 ..< 3 {
		buf, reuse_err := alloc_slice(&a, u8, 2 * mem.Megabyte + 4096)
		testing.expect_value(t, reuse_err, nil)
		testing.expect_value(t, buf[0], u8(0))
		testing.expect_value(t, buf[len(buf) - 1], u8(0))
		buf[0] = u8(cycle + 1)
		buf[len(buf) - 1] = u8(cycle + 11)
		reset(&a)
		testing.expect_value(t, total_used(&a), uint(0))
	}

	// Explicit trim(a, keep = 0) after a smaller allocation.
	small, small_err := alloc_slice(&a, u8, 64 * mem.Kilobyte)
	testing.expect_value(t, small_err, nil)
	small[0] = 42
	decommitted := trim(&a, 0)
	testing.expect(t, decommitted > 0, "expected explicit trim(keep=0) to decommit unused tail")
	testing.expect_value(t, small[0], u8(42))
}

@(test)
test_typed_alloc_helpers_and_edge_cases :: proc(t: ^testing.T) {
	Pair :: struct {
		x: i32,
		y: i64,
	}

	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	// alloc (zero-initialized)
	p0, e0 := alloc(&a, Pair)
	testing.expect_value(t, e0, nil)
	testing.expect(t, p0 != nil, "expected non-nil Pair")
	testing.expect_value(t, p0.x, i32(0))
	testing.expect_value(t, p0.y, i64(0))

	// alloc_uninit
	pu, eu := alloc_uninit(&a, Pair)
	testing.expect_value(t, eu, nil)
	testing.expect(t, pu != nil, "expected non-nil Pair from alloc_uninit")
	pu^ = Pair{x = 7, y = 77}
	testing.expect_value(t, pu.x, i32(7))
	testing.expect_value(t, pu.y, i64(77))

	// alloc_clone
	p1, e1 := alloc_clone(&a, Pair{x = -42, y = 9001})
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, p1.x, i32(-42))
	testing.expect_value(t, p1.y, i64(9001))

	// alloc_slice (normal + empty)
	empty_sl, e_empty_sl := alloc_slice(&a, u32, 0)
	testing.expect_value(t, e_empty_sl, nil)
	testing.expect_value(t, len(empty_sl), 0)

	sl, e_sl := alloc_slice(&a, u32, 8)
	testing.expect_value(t, e_sl, nil)
	testing.expect_value(t, len(sl), 8)
	for v in sl {
		testing.expect_value(t, v, u32(0))
	}

	// alloc_slice_clone (normal + empty + independent backing)
	src_arr := [?]i32{10, 20, 30, 40}
	cloned_sl, e_csl := alloc_slice_clone(&a, src_arr[:])
	testing.expect_value(t, e_csl, nil)
	testing.expect_value(t, len(cloned_sl), 4)
	src_arr[0] = 999
	testing.expect_value(t, cloned_sl[0], i32(10))
	testing.expect_value(t, cloned_sl[3], i32(40))

	empty_src: []i32
	cloned_empty, e_ce := alloc_slice_clone(&a, empty_src)
	testing.expect_value(t, e_ce, nil)
	testing.expect_value(t, len(cloned_empty), 0)

	// alloc_slice_clone_fast
	fast_src := [?]u64{100, 200, 300}
	fast_dst, e_fast := alloc_slice_clone_fast(&a, fast_src[:])
	testing.expect_value(t, e_fast, nil)
	testing.expect_value(t, len(fast_dst), 3)
	fast_src[1] = 999
	testing.expect_value(t, fast_dst[0], u64(100))
	testing.expect_value(t, fast_dst[1], u64(200))
	testing.expect_value(t, fast_dst[2], u64(300))

	// alloc_string (normal + empty + independent backing)
	empty_str, e_es := alloc_string(&a, "")
	testing.expect_value(t, e_es, nil)
	testing.expect_value(t, empty_str, "")

	orig_buf := [?]u8{'m', 'i', 'm', 'i', 'r'}
	copied_str, e_cs := alloc_string(&a, string(orig_buf[:]))
	testing.expect_value(t, e_cs, nil)
	orig_buf[0] = 'X'
	testing.expect_value(t, copied_str, "mimir")

	// alloc_concat (empty, single, multi with empty parts)
	c_none, e_cn := alloc_concat(&a)
	testing.expect_value(t, e_cn, nil)
	testing.expect_value(t, c_none, "")

	c_empties, e_cem := alloc_concat(&a, "", "", "")
	testing.expect_value(t, e_cem, nil)
	testing.expect_value(t, c_empties, "")

	c_full, e_cf := alloc_concat(&a, "mimir", ":", "", "arena", "/", "v1")
	testing.expect_value(t, e_cf, nil)
	testing.expect_value(t, c_full, "mimir:arena/v1")
}

@(test)
test_zero_implicit_context_allocator_calls :: proc(t: ^testing.T) {
	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer {
		context.allocator = saved_alloc
	}

	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	p, e1 := alloc_clone(&a, i64(123456))
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, p^, i64(123456))

	s, e2 := alloc_concat(&a, "zero", "_", "context", "_", "alloc")
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, s, "zero_context_alloc")

	al := allocator(&a)
	dyn := make([dynamic]u64, 0, 8, al)
	for i in 0 ..< u64(512) {
		append(&dyn, i * 2)
	}
	testing.expect_value(t, len(dyn), 512)
	testing.expect_value(t, dyn[511], u64(1022))

	tmp := temp_begin(&a)
	_, e3 := alloc_slice(&a, u8, 200 * mem.Kilobyte)
	testing.expect_value(t, e3, nil)
	temp_end(tmp)

	_ = trim(&a, 0)
	reset(&a)
	testing.expect_value(t, total_used(&a), uint(0))
}

@(test)
test_allocator_resize_grow_shrink_relocate :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	al := allocator(&a)

	// 1. In-place grow (latest allocation at tail of block).
	buf, e1 := mem.alloc_bytes(32, 8, al)
	testing.expect_value(t, e1, nil)
	for idx in 0 ..< 32 {
		buf[idx] = u8(idx + 1)
	}
	grown, e2 := mem.resize_bytes(buf, 128, 8, al)
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, raw_data(grown), raw_data(buf))
	for idx in 0 ..< 32 {
		testing.expect_value(t, grown[idx], u8(idx + 1))
	}

	// 2. In-place shrink.
	shrunk, e3 := mem.resize_bytes(grown, 48, 8, al)
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, raw_data(shrunk), raw_data(grown))
	for idx in 0 ..< 32 {
		testing.expect_value(t, shrunk[idx], u8(idx + 1))
	}

	when ASAN_ENABLED {
		testing.expect(t, !sanitizer.address_is_poisoned(raw_data(shrunk)), "live prefix must not be poisoned")
		testing.expect(t, sanitizer.address_is_poisoned(rawptr(uintptr(raw_data(shrunk)) + 64)), "shrunk tail must be poisoned")
	}

	// 3. Relocate (pin another allocation right after `shrunk`, then grow `shrunk`).
	pinned, e4 := alloc_clone(&a, u64(0xDEAD_BEEF))
	testing.expect_value(t, e4, nil)

	old_ptr := raw_data(shrunk)
	reloc, e5 := mem.resize_bytes(shrunk, 256, 16, al)
	testing.expect_value(t, e5, nil)
	testing.expect(t, raw_data(reloc) != old_ptr, "expected relocation")
	testing.expect_value(t, pinned^, u64(0xDEAD_BEEF))
	for idx in 0 ..< 32 {
		testing.expect_value(t, reloc[idx], u8(idx + 1))
	}

	when ASAN_ENABLED {
		testing.expect(t, !sanitizer.address_is_poisoned(raw_data(reloc)), "relocated buffer must not be poisoned")
		testing.expect(t, sanitizer.address_is_poisoned(old_ptr), "old relocated buffer must be poisoned")
		testing.expect(t, !sanitizer.address_is_poisoned(pinned), "pinned sibling must remain unpoisoned")
	}
}

@(test)
test_pool_multithreaded_stress :: proc(t: ^testing.T) {
	NUM_THREADS :: 8
	ITERATIONS :: 100

	Worker_Ctx :: struct {
		pool:        ^Pool,
		worker_id:   int,
		error_count: ^int,
	}

	pool: Pool
	pool_init(&pool, Pool_Options{
		arena_opts = Arena_Options{
			mode           = .Static_VM,
			reserve_size   = 4 * mem.Megabyte,
			commit_size    = 256 * mem.Kilobyte,
			trim_threshold = 1 * mem.Megabyte,
			trim_keep      = 256 * mem.Kilobyte,
		},
		max_idle = 4,
	}, context.allocator)
	defer pool_destroy(&pool)

	error_count := 0
	worker_proc :: proc(ctx: Worker_Ctx) {
		for iter in 0 ..< ITERATIONS {
			a, err := pool_acquire(ctx.pool)
			if err != nil || a == nil {
				sync.atomic_add(ctx.error_count, 1)
				continue
			}

			if total_used(a) != 0 {
				sync.atomic_add(ctx.error_count, 1)
			}

			count := 64 + ((ctx.worker_id * 17 + iter * 13) % 512)
			vals, s_err := alloc_slice(a, u64, count)
			if s_err != nil || len(vals) != count {
				sync.atomic_add(ctx.error_count, 1)
				pool_release(ctx.pool, a)
				continue
			}

			magic := u64(ctx.worker_id) << 32 | u64(iter)
			for idx in 0 ..< count {
				if vals[idx] != 0 {
					sync.atomic_add(ctx.error_count, 1)
					break
				}
				vals[idx] = magic ~ u64(idx)
			}

			tag, str_err := alloc_concat(a, "worker-", "ok")
			if str_err != nil || tag != "worker-ok" {
				sync.atomic_add(ctx.error_count, 1)
			}

			for idx in 0 ..< count {
				if vals[idx] != (magic ~ u64(idx)) {
					sync.atomic_add(ctx.error_count, 1)
					break
				}
			}

			pool_release(ctx.pool, a)
		}
	}

	threads: [NUM_THREADS]^thread.Thread
	for i in 0 ..< NUM_THREADS {
		ctx := Worker_Ctx{
			pool        = &pool,
			worker_id   = i,
			error_count = &error_count,
		}
		threads[i] = thread.create_and_start_with_poly_data(ctx, worker_proc)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}

	testing.expect_value(t, error_count, 0)
	testing.expect(t, len(pool.free_list) <= 4, "expected idle count capped at max_idle=4")
}

when ASAN_ENABLED {
	@(test)
	test_asan_poisoning_lifecycle :: proc(t: ^testing.T) {
		a: Arena
		testing.expect_value(t, init(&a, Arena_Options{
			mode         = .Static_VM,
			reserve_size = 4 * mem.Megabyte,
			commit_size  = 256 * mem.Kilobyte,
		}), nil)
		defer destroy(&a)

		// Initially committed memory must be poisoned.
		testing.expect(t, sanitizer.address_is_poisoned(a.curr_block.base), "initial uncommitted/free base must be poisoned")

		// Live allocation must be unpoisoned; free tail beyond it must be poisoned.
		p1, e1 := alloc_clone(&a, u64(0x1234))
		testing.expect_value(t, e1, nil)
		testing.expect(t, !sanitizer.address_is_poisoned(p1), "live p1 must not be poisoned")
		testing.expect(t, sanitizer.address_is_poisoned(rawptr(uintptr(p1) + 64)), "free tail after p1 must be poisoned")

		// Temp scope allocation becomes poisoned after temp_end while p1 stays live.
		tmp := temp_begin(&a)
		p2, e2 := alloc_slice(&a, u64, 16)
		testing.expect_value(t, e2, nil)
		p2[0] = 0xABCD
		p2_addr := rawptr(raw_data(p2))
		testing.expect(t, !sanitizer.address_is_poisoned(p2_addr), "live temp slice must not be poisoned")

		temp_end(tmp)
		testing.expect(t, !sanitizer.address_is_poisoned(p1), "p1 before temp must remain unpoisoned")
		testing.expect(t, sanitizer.address_is_poisoned(p2_addr), "rolled-back temp slice must be poisoned")

		// After reset, p1 must also be poisoned.
		p1_addr := rawptr(p1)
		reset(&a)
		testing.expect(t, sanitizer.address_is_poisoned(p1_addr), "p1 after reset must be poisoned")

		// Subsequent allocation at reset base is unpoisoned again.
		p3, e3 := alloc_clone(&a, u64(0x9999))
		testing.expect_value(t, e3, nil)
		testing.expect(t, !sanitizer.address_is_poisoned(p3), "p3 after reset must not be poisoned")
		testing.expect_value(t, p3^, u64(0x9999))
	}
}

@(test)
test_advise_huge_pages_lifecycle :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode              = .Growing_VM,
		reserve_size      = 8 * mem.Megabyte,
		commit_size       = 2 * mem.Megabyte,
		advise_huge_pages = true,
	}), nil)
	defer destroy(&a)

	// Fresh Growing_VM block commits only 1 page until first allocation.
	testing.expect(t, !a.curr_block.huge_advised, "unused growing block should not advise huge pages prematurely")

	// First allocation triggers 2 MiB commit and Linux THP madvise (no-op under ASan / non-Linux).
	buf, err := alloc_slice(&a, u8, 4096)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(buf), 4096)
	for i in 0 ..< len(buf) {
		buf[i] = u8(i & 0xFF)
	}
	when ODIN_OS == .Linux && !ASAN_ENABLED {
		testing.expect(t, a.curr_block.huge_advised, "block crossing 2 MiB commit should be hugepage-advised on Linux")
	}

	// Temp rollback and reset remain clean and zero-initialized.
	tmp := temp_begin(&a)
	big, err2 := alloc_slice(&a, u64, 1024)
	testing.expect_value(t, err2, nil)
	big[0] = 0xDEAD_BEEF
	temp_end(tmp)

	reset(&a)
	testing.expect_value(t, total_used(&a), uint(0))
	again, err3 := alloc_slice(&a, u64, 64)
	testing.expect_value(t, err3, nil)
	testing.expect_value(t, again[0], u64(0))
}

@(test)
test_lazy_zero_reset_temp_and_resize_contracts :: proc(t: ^testing.T) {
	Rec :: struct {
		a: u64,
		b: u64,
		c: u32,
		d: bool,
	}

	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Static_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	testing.expect(t, !a.needs_zero, "fresh arena must start with needs_zero == false")

	// Dirty the arena memory with non-zero bytes, then reset.
	dirty, err_d := alloc_slice(&a, u64, 128)
	testing.expect_value(t, err_d, nil)
	for i in 0 ..< len(dirty) {
		dirty[i] = 0xDEAD_BEEF_CAFE_BABE
	}

	reset(&a)
	testing.expect(t, a.needs_zero, "reset after non-zero usage must mark needs_zero == true")
	testing.expect_value(t, total_used(&a), uint(0))

	// alloc(a, T) must zero-initialize reused dirty memory.
	r, err_r := alloc(&a, Rec)
	testing.expect_value(t, err_r, nil)
	testing.expect_value(t, r.a, u64(0))
	testing.expect_value(t, r.b, u64(0))
	testing.expect_value(t, r.c, u32(0))
	testing.expect_value(t, r.d, false)

	// alloc_slice(a, T, count) must zero-initialize reused dirty memory.
	z_slice, err_z := alloc_slice(&a, u64, 32)
	testing.expect_value(t, err_z, nil)
	for v in z_slice {
		testing.expect_value(t, v, u64(0))
	}

	// mem.Allocator .Alloc must zero-initialize reused dirty memory.
	al := allocator(&a)
	al_buf, err_al := mem.alloc_bytes(64, 8, al)
	testing.expect_value(t, err_al, nil)
	for b in al_buf {
		testing.expect_value(t, b, u8(0))
	}

	// Dirty tail, rollback with temp_end, then verify zero-init on next alloc and resize.
	tmp := temp_begin(&a)
	tmp_buf, err_tb := alloc_slice(&a, u8, 256)
	testing.expect_value(t, err_tb, nil)
	for i in 0 ..< len(tmp_buf) {
		tmp_buf[i] = 0xA5
	}
	temp_end(tmp)
	testing.expect(t, a.needs_zero, "temp_end rolling back used bytes must mark needs_zero == true")

	// In-place grow via .Resize must zero newly grown tail even over dirty reclaimed memory.
	small, err_s := mem.alloc_bytes(16, 8, al)
	testing.expect_value(t, err_s, nil)
	for i in 0 ..< 16 {
		small[i] = u8(i + 1)
	}
	grown, err_g := mem.resize_bytes(small, 96, 8, al)
	testing.expect_value(t, err_g, nil)
	for i in 0 ..< 16 {
		testing.expect_value(t, grown[i], u8(i + 1))
	}
	for i in 16 ..< 96 {
		testing.expect_value(t, grown[i], u8(0))
	}

	// In-place shrink then re-grow must zero the previously written shrunk tail.
	for i in 16 ..< 96 {
		grown[i] = 0xEE
	}
	shrunk, err_sh := mem.resize_bytes(grown, 24, 8, al)
	testing.expect_value(t, err_sh, nil)
	regrown, err_rg := mem.resize_bytes(shrunk, 80, 8, al)
	testing.expect_value(t, err_rg, nil)
	for i in 16 ..< 24 {
		testing.expect_value(t, regrown[i], u8(0xEE))
	}
	for i in 24 ..< 80 {
		testing.expect_value(t, regrown[i], u8(0))
	}

	// Relocating .Resize must also zero the new tail past old_size.
	_, err_pin := alloc_clone(&a, u64(0x1122_3344_5566_7788))
	testing.expect_value(t, err_pin, nil)
	reloc, err_rel := mem.resize_bytes(regrown, 160, 16, al)
	testing.expect_value(t, err_rel, nil)
	for i in 0 ..< 16 {
		testing.expect_value(t, reloc[i], u8(i + 1))
	}
	for i in 80 ..< 160 {
		testing.expect_value(t, reloc[i], u8(0))
	}
}

@(test)
test_alloc_slice_1_and_small_slice_clone_fast :: proc(t: ^testing.T) {
	Empty :: struct {}
	Aligned_16 :: struct #align(16) {
		lo: u64,
		hi: u64,
	}

	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Static_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	// alloc_slice_1 normal, aligned, and ZST
	s1, e1 := alloc_slice_1(&a, u64(0x1234_5678_9ABC_DEF0))
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, len(s1), 1)
	testing.expect_value(t, s1[0], u64(0x1234_5678_9ABC_DEF0))

	sa, ea := alloc_slice_1(&a, Aligned_16{lo = 11, hi = 22})
	testing.expect_value(t, ea, nil)
	testing.expect_value(t, len(sa), 1)
	testing.expect_value(t, uintptr(raw_data(sa)) % 16, uintptr(0))
	testing.expect_value(t, sa[0].lo, u64(11))
	testing.expect_value(t, sa[0].hi, u64(22))

	sz, ez := alloc_slice_1(&a, Empty{})
	testing.expect_value(t, ez, nil)
	testing.expect_value(t, len(sz), 1)

	// alloc_slice_clone_fast across inline (n <= 4) and memmove (n > 4) paths, before and after reset.
	for round in 0 ..< 2 {
		data := [16]u64{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
		lengths := [?]int{0, 1, 2, 3, 4, 5, 8, 16}
		for n in lengths {
			dst, err := alloc_slice_clone_fast(&a, data[:n])
			testing.expect_value(t, err, nil)
			testing.expect_value(t, len(dst), n)
			for i in 0 ..< n {
				testing.expect_value(t, dst[i], data[i])
			}
		}
		if round == 0 {
			reset(&a)
		}
	}
}

@(test)
test_growing_vm_oom_preserves_arena_state :: proc(t: ^testing.T) {
	a: Arena
	testing.expect_value(t, init(&a, Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 64 * mem.Kilobyte,
	}), nil)
	defer destroy(&a)

	first, e1 := alloc_slice(&a, u64, 128)
	testing.expect_value(t, e1, nil)
	first[0] = 0xCAFE_BABE
	first[127] = 0xDEAD_BEEF

	used_before := total_used(&a)
	block_before := a.curr_block
	prev_used_before := a.prev_blocks_used
	cur_before := a.cur
	end_before := a.end

	// Trigger _alloc_slow Growing_VM _block_alloc OOM repeatedly (impossible reserve size).
	for _ in 0 ..< 3 {
		ptr, err := alloc_bytes_raw(&a, max(uint) - 4096, 8)
		testing.expect_value(t, err, mem.Allocator_Error.Out_Of_Memory)
		testing.expect_value(t, ptr, nil)

		// Arena invariants must remain completely intact (no double-counted prev_blocks_used or dangling block).
		testing.expect_value(t, total_used(&a), used_before)
		testing.expect_value(t, a.curr_block, block_before)
		testing.expect_value(t, a.prev_blocks_used, prev_used_before)
		testing.expect_value(t, a.cur, cur_before)
		testing.expect_value(t, a.end, end_before)
	}

	// Subsequent normal allocations and chained growth must still succeed cleanly.
	second, e2 := alloc_clone(&a, u64(0x1122_3344_5566_7788))
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, second^, u64(0x1122_3344_5566_7788))
	testing.expect_value(t, first[0], u64(0xCAFE_BABE))
	testing.expect_value(t, first[127], u64(0xDEAD_BEEF))

	chained, e3 := alloc_slice(&a, u8, 128 * mem.Kilobyte)
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, len(chained), 128 * mem.Kilobyte)
	testing.expect(t, a.curr_block != block_before, "expected chained block after valid large alloc")
}
