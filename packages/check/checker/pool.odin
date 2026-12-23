#+vet explicit-allocators
package checker

import "core:math"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "mimir:arena"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"

MAX_CHECK_WORKERS :: 16
DEFAULT_CHECK_FALLBACK_WORKERS :: 4
DEFAULT_WORKER_MEMORY_BUDGET :: uint(256 * mem.Megabyte)

Check_Pool_Options :: struct {
	worker_count:            int,  // 0 = auto-detect cores (clamped 1..4 by default, or up to MAX_CHECK_WORKERS)
	memory_budget_bytes:     uint, // 0 = unlimited; reset worker checker arena between files above threshold
	use_fennel_partitioning: bool, // true = import-graph weighted FENNEL partitioning
}

DEFAULT_CHECK_POOL_OPTIONS :: Check_Pool_Options{
	worker_count            = 0,
	memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
	use_fennel_partitioning = true,
}

Check_Pool_Stats :: struct {
	files_checked:    int,
	workers_used:     int,
	budget_resets:    int,
	partition_counts: [MAX_CHECK_WORKERS]int,
}

// Flat CSR partitioning result over eligible checkable files.
File_Partitions :: struct {
	count:   int,
	offsets: [MAX_CHECK_WORKERS + 1]int,
	files:   []binder.File_Id,
}

@(private = "file")
_Check_Worker_Slot :: struct #align(64) {
	prog:            ^program.Program,
	files:           []binder.File_Id,
	all_slots:       []_Check_Worker_Slot,
	slot_idx:        int,
	next_idx:        int, // atomic cursor for own FENNEL partition + tail work-stealing
	allocator:       mem.Allocator,
	budget_bytes:    uint,
	collected_diags: diag.Diag_Bag,
	files_checked:   int,
	budget_resets:   int,
	failed:          bool,
}

#assert(align_of(_Check_Worker_Slot) == 64)

// Collect all eligible user files in `prog` in deterministic program order, matching
// the exact filtering policy of `check_program` (`skipLibCheck` + non-Lib).
@(require_results)
collect_checkable_files :: proc(
	prog: ^program.Program,
	allocator: mem.Allocator = context.allocator,
) -> (
	[]binder.File_Id,
	mem.Allocator_Error,
) {
	if prog == nil || len(prog.files) == 0 {
		return nil, .None
	}
	count := 0
	for meta in prog.files {
		if _is_meta_checkable(prog, meta) {
			count += 1
		}
	}
	if count == 0 {
		return nil, .None
	}
	out, err := make([]binder.File_Id, count, allocator)
	if err != nil {
		return nil, err
	}
	w := 0
	for meta in prog.files {
		if _is_meta_checkable(prog, meta) {
			out[w] = meta.file_id
			w += 1
		}
	}
	return out, .None
}

// Partition checkable files across `partition_count` workers using the weighted FENNEL
// streaming graph heuristic over undirected in-program import edges (mirroring `tsgo`'s
// `CheckerPool`), preserving original file order within each partition for deterministic
// cache locality and zero cross-worker lock contention.
@(require_results)
partition_files_fennel :: proc(
	prog: ^program.Program,
	check_files: []binder.File_Id,
	partition_count: int,
	use_fennel: bool = true,
	allocator: mem.Allocator = context.allocator,
) -> (
	File_Partitions,
	mem.Allocator_Error,
) {
	n := len(check_files)
	if n == 0 || partition_count <= 0 {
		return {}, .None
	}
	k := clamp(partition_count, 1, min(MAX_CHECK_WORKERS, n))

	out_files, out_err := make([]binder.File_Id, n, allocator)
	if out_err != nil {
		return {}, out_err
	}

	if k == 1 {
		copy(out_files, check_files)
		res := File_Partitions{
			count = 1,
			files = out_files,
		}
		res.offsets[0] = 0
		res.offsets[1] = n
		return res, .None
	}

	// 1. Map File_Id -> local dense index [0..n-1] and compute per-file weights.
	total_files := len(prog.files)
	file_to_local, fl_err := make([]i32, total_files, allocator)
	if fl_err != nil {
		delete(out_files, allocator)
		return {}, fl_err
	}
	defer delete(file_to_local, allocator)
	for i in 0 ..< total_files {
		file_to_local[i] = -1
	}

	weights, w_err := make([]f64, n, allocator)
	if w_err != nil {
		delete(out_files, allocator)
		return {}, w_err
	}
	defer delete(weights, allocator)

	total_weight: f64 = 0.0
	for fid, i in check_files {
		if int(fid) < total_files {
			file_to_local[fid] = i32(i)
		}
		meta := prog.files[fid]
		node_w := f64(meta.prog.node_count) if meta.prog != nil else 0.0
		text_w := f64(len(meta.sf.text)) / 100.0 if meta.sf != nil else 0.0
		w := max(node_w + text_w, 1.0)
		weights[i] = w
		total_weight += w
	}

	// 2. Build undirected CSR adjacency over in-program import edges among checkable files.
	deg, d_err := make([]u32, n, allocator)
	if d_err != nil {
		delete(out_files, allocator)
		return {}, d_err
	}
	defer delete(deg, allocator)

	raw_edges: []binder.Module_Edge
	if use_fennel {
		re, re_err := binder.program_binder_collect_module_edges(&prog.pb, allocator)
		if re_err != nil {
			delete(out_files, allocator)
			return {}, re_err
		}
		raw_edges = re
	}
	defer if raw_edges != nil {
		delete(raw_edges, allocator)
	}

	edge_count := 0
	for edge in raw_edges {
		if int(edge.from) < total_files && int(edge.to) < total_files {
			u := int(file_to_local[edge.from])
			v := int(file_to_local[edge.to])
			if u >= 0 && v >= 0 && u != v {
				deg[u] += 1
				deg[v] += 1
				edge_count += 1
			}
		}
	}

	adj_off, ao_err := make([]u32, n + 1, allocator)
	if ao_err != nil {
		delete(out_files, allocator)
		return {}, ao_err
	}
	defer delete(adj_off, allocator)

	total_adj: u32 = 0
	for i in 0 ..< n {
		adj_off[i] = total_adj
		total_adj += deg[i]
	}
	adj_off[n] = total_adj

	adj_dst: []i32
	if total_adj > 0 {
		ad, ad_err := make([]i32, total_adj, allocator)
		if ad_err != nil {
			delete(out_files, allocator)
			return {}, ad_err
		}
		adj_dst = ad
	}
	defer if adj_dst != nil {
		delete(adj_dst, allocator)
	}

	if total_adj > 0 {
		cursor, c_err := make([]u32, n, allocator)
		if c_err != nil {
			delete(out_files, allocator)
			return {}, c_err
		}
		defer delete(cursor, allocator)
		copy(cursor, adj_off[:n])

		for edge in raw_edges {
			if int(edge.from) < total_files && int(edge.to) < total_files {
				u := int(file_to_local[edge.from])
				v := int(file_to_local[edge.to])
				if u >= 0 && v >= 0 && u != v {
					adj_dst[cursor[u]] = i32(v)
					cursor[u] += 1
					adj_dst[cursor[v]] = i32(u)
					cursor[v] += 1
				}
			}
		}
	}

	// 3. Assign each file to a partition [0..k-1].
	assign, a_err := make([]u8, n, allocator)
	if a_err != nil {
		delete(out_files, allocator)
		return {}, a_err
	}
	defer delete(assign, allocator)
	for i in 0 ..< n {
		assign[i] = 255
	}

	part_weights: [MAX_CHECK_WORKERS]f64
	part_counts: [MAX_CHECK_WORKERS]int

	if !use_fennel || edge_count == 0 {
		// Pure greedy lowest-weight assignment (stable tie-break by lower partition index).
		for i in 0 ..< n {
			best_p := 0
			best_w := part_weights[0]
			for p in 1 ..< k {
				if part_weights[p] < best_w {
					best_w = part_weights[p]
					best_p = p
				}
			}
			assign[i] = u8(best_p)
			part_weights[best_p] += weights[i]
			part_counts[best_p] += 1
		}
	} else {
		// Calibrated weighted FENNEL score:
		//   score(p) = neighbor_count(p) - alpha * ((W_p + w)^1.5 - W_p^1.5)
		// where alpha = sqrt(k) * |E| / total_weight^1.5 keeps connectivity and load balance
		// in exact proportion across small and large codebases.
		alpha := math.sqrt(f64(k)) * f64(edge_count) / math.pow(max(total_weight, 1.0), 1.5)
		max_cap := (total_weight / f64(k)) * 1.35 + 1.0

		for i in 0 ..< n {
			w := weights[i]
			neighbors: [MAX_CHECK_WORKERS]int
			start := adj_off[i]
			end := adj_off[i + 1]
			for ei in start ..< end {
				nb := adj_dst[ei]
				if nb >= 0 && assign[nb] != 255 {
					neighbors[assign[nb]] += 1
				}
			}

			best_p := -1
			best_score := -math.INF_F64

			// Prefer partitions within soft capacity cap first.
			for p in 0 ..< k {
				if part_weights[p] > 0.0 && part_weights[p] + w > max_cap {
					continue
				}
				wp := part_weights[p]
				penalty := alpha * (math.pow(wp + w, 1.5) - math.pow(wp, 1.5))
				score := f64(neighbors[p]) - penalty
				if best_p < 0 || score > best_score || (score == best_score && wp < part_weights[best_p]) {
					best_p = p
					best_score = score
				}
			}

			// Fallback: pick lightest partition if all exceeded soft cap.
			if best_p < 0 {
				best_p = 0
				for p in 1 ..< k {
					if part_weights[p] < part_weights[best_p] {
						best_p = p
					}
				}
			}

			assign[i] = u8(best_p)
			part_weights[best_p] += w
			part_counts[best_p] += 1
		}
	}

	// 4. Materialize contiguous partitions in original program order (skipping any empty partition).
	res := File_Partitions{
		files = out_files,
	}
	non_empty := 0
	p_remap: [MAX_CHECK_WORKERS]int
	for p in 0 ..< k {
		if part_counts[p] > 0 {
			p_remap[p] = non_empty
			non_empty += 1
		} else {
			p_remap[p] = -1
		}
	}
	res.count = non_empty

	write_cursor: [MAX_CHECK_WORKERS]int
	off := 0
	for p in 0 ..< k {
		if part_counts[p] > 0 {
			dst_p := p_remap[p]
			res.offsets[dst_p] = off
			write_cursor[dst_p] = off
			off += part_counts[p]
		}
	}
	res.offsets[non_empty] = off

	for fid, i in check_files {
		dst_p := p_remap[assign[i]]
		res.files[write_cursor[dst_p]] = fid
		write_cursor[dst_p] += 1
	}

	return res, .None
}

file_partitions_destroy :: proc(fp: ^File_Partitions, allocator: mem.Allocator = context.allocator) {
	if fp == nil {
		return
	}
	if fp.files != nil {
		delete(fp.files, allocator)
	}
	fp^ = {}
}

// Type-check all eligible user files in `prog` across isolated per-worker Checker arenas
// with zero shared locks on hot paths. Diagnostics are deterministically merged, sorted,
// and deduplicated identically to single-threaded `check_program`.
@(require_results)
check_program_parallel :: proc(
	prog: ^program.Program,
	diags: ^diag.Diag_Bag,
	opts: Check_Pool_Options = DEFAULT_CHECK_POOL_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> (
	ok: bool,
	stats: Check_Pool_Stats,
) {
	if prog == nil {
		return false, {}
	}

	// Ensure shared Program_Binder is strictly read-only before launching workers.
	prog.pb.frozen = true

	check_files, cf_err := collect_checkable_files(prog, allocator)
	if cf_err != nil {
		return false, {}
	}
	defer if check_files != nil {
		delete(check_files, allocator)
	}

	if len(check_files) == 0 {
		if diags != nil {
			_ = diag.bag_merge_cloned(diags, &prog.diags)
			diag.bag_sort_and_dedup(diags)
			return !diag.bag_has_errors(diags), {}
		}
		return !diag.bag_has_errors(&prog.diags), {}
	}

	worker_count := _resolve_check_worker_count(opts.worker_count, len(check_files))

	// Single-worker fast path: zero thread spawns, zero partitioning overhead, still honors budget resets!
	if worker_count == 1 {
		slot := _Check_Worker_Slot{
			prog         = prog,
			files        = check_files,
			allocator    = allocator,
			budget_bytes = opts.memory_budget_bytes,
		}
		_check_worker_entry(&slot)
		defer diag.bag_destroy(&slot.collected_diags)

		_apply_ts_comment_directives_for_program(prog, &slot.collected_diags, allocator)

		stats.files_checked = slot.files_checked
		stats.workers_used = 1
		stats.budget_resets = slot.budget_resets
		stats.partition_counts[0] = len(check_files)

		if diags != nil {
			_ = diag.bag_merge_cloned(diags, &prog.diags)
			_ = diag.bag_merge_cloned(diags, &slot.collected_diags)
			diag.bag_sort_and_dedup(diags)
			return !slot.failed && !diag.bag_has_errors(diags), stats
		}
		return !slot.failed && !diag.bag_has_errors(&prog.diags) && !diag.bag_has_errors(&slot.collected_diags), stats
	}

	// Partition files with weighted FENNEL graph partitioning.
	parts, p_err := partition_files_fennel(prog, check_files, worker_count, opts.use_fennel_partitioning, allocator)
	if p_err != nil {
		return false, {}
	}
	defer file_partitions_destroy(&parts, allocator)

	actual_workers := parts.count
	slots, s_err := make([]_Check_Worker_Slot, actual_workers, allocator)
	if s_err != nil {
		return false, {}
	}
	defer delete(slots, allocator)

	for i in 0 ..< actual_workers {
		slice := parts.files[parts.offsets[i]:parts.offsets[i + 1]]
		slots[i] = _Check_Worker_Slot{
			prog         = prog,
			files        = slice,
			all_slots    = slots,
			slot_idx     = i,
			allocator    = allocator,
			budget_bytes = opts.memory_budget_bytes,
		}
		stats.partition_counts[i] = len(slice)
	}

	if actual_workers == 1 {
		_check_worker_entry(&slots[0])
	} else {
		spawn_count := actual_workers - 1
		threads, t_err := make([]^thread.Thread, spawn_count, allocator)
		if t_err != nil {
			for i in 0 ..< actual_workers {
				_check_worker_entry(&slots[i])
			}
		} else {
			defer delete(threads, allocator)

			for i in 0 ..< spawn_count {
				threads[i] = thread.create_and_start_with_data(&slots[i + 1], _check_worker_entry)
			}

			// Worker 0 executes on the calling thread to eliminate 1 OS thread spawn/join.
			_check_worker_entry(&slots[0])

			for t in threads {
				if t != nil {
					thread.join(t)
					thread.destroy(t)
				}
			}
		}
	}

	merged_checker: diag.Diag_Bag
	merged_init_ok := diag.bag_init(&merged_checker, diag.Bag_Options{unlimited = true}, allocator) == .None
	defer diag.bag_destroy(&merged_checker)

	any_failed := !merged_init_ok
	for i in 0 ..< actual_workers {
		slot := &slots[i]
		stats.files_checked += slot.files_checked
		stats.budget_resets += slot.budget_resets
		if slot.failed {
			any_failed = true
		}
		if merged_init_ok && len(slot.collected_diags.items) > 0 {
			_ = diag.bag_merge_cloned(&merged_checker, &slot.collected_diags)
		}
		diag.bag_destroy(&slot.collected_diags)
	}
	stats.workers_used = actual_workers

	if merged_init_ok {
		diag.bag_sort_and_dedup(&merged_checker)
		_apply_ts_comment_directives_for_program(prog, &merged_checker, allocator)
	}

	any_errors := diag.bag_has_errors(&prog.diags) || diag.bag_has_errors(&merged_checker)
	if diags != nil {
		_ = diag.bag_merge_cloned(diags, &prog.diags)
		_ = diag.bag_merge_cloned(diags, &merged_checker)
		diag.bag_sort_and_dedup(diags)
		return !any_failed && !diag.bag_has_errors(diags), stats
	}
	return !any_failed && !any_errors, stats
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_is_meta_checkable :: #force_inline proc "contextless" (prog: ^program.Program, meta: program.Program_File_Meta) -> bool {
	if meta.kind == .Lib || meta.prog == nil {
		return false
	}
	if prog.options.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
		return false
	}
	if _is_unchecked_js_file(prog, meta) {
		return false
	}
	return true
}

@(private = "file", require_results)
_resolve_check_worker_count :: proc(requested: int, file_count: int) -> int {
	n := requested
	if n <= 0 {
		cores := os.get_processor_core_count()
		if cores <= 0 {
			cores = DEFAULT_CHECK_FALLBACK_WORKERS
		}
		// On <=4-core machines or small/medium projects (<150 files), cap at 4 workers to avoid
		// redundant per-checker lib instantiation overhead and RSS growth. On >4-core CPUs with
		// larger projects (>=150 files), scale cleanly up to 6 workers (~64+ files per worker).
		if cores <= 4 || file_count < 150 {
			n = min(cores, 4)
		} else {
			n = clamp(min(cores, file_count / 64), 4, 6)
		}
	}
	n = clamp(n, 1, MAX_CHECK_WORKERS)
	if n > file_count {
		n = file_count
	}
	return max(n, 1)
}

@(private = "file")
_check_worker_entry :: proc(data: rawptr) {
	slot := (^_Check_Worker_Slot)(data)
	alloc := slot.allocator

	if err := diag.bag_init(&slot.collected_diags, diag.Bag_Options{unlimited = true}, alloc); err != .None {
		slot.failed = true
		return
	}

	local_bag: diag.Diag_Bag
	if err := diag.bag_init(&local_bag, diag.Bag_Options{unlimited = true}, alloc); err != .None {
		slot.failed = true
		return
	}
	defer diag.bag_destroy(&local_bag)

	c: Checker
	if err := checker_init(&c, slot.prog, &local_bag, alloc); err != nil {
		slot.failed = true
		return
	}
	checker_alive := true
	defer if checker_alive {
		// Clone diagnostics owning arena strings BEFORE destroying checker arena!
		if len(local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(&slot.collected_diags, &local_bag)
		}
		checker_destroy(&c)
	}

	// 1. Drain own FENNEL partition first (preserving cache locality).
	for {
		idx := sync.atomic_add(&slot.next_idx, 1)
		if idx >= len(slot.files) {
			break
		}
		_worker_check_one(slot, &c, &local_bag, &checker_alive, slot.files[idx], idx + 1 < len(slot.files))
		if slot.failed {
			return
		}
	}

	// 2. Bounded tail work-stealing: once own FENNEL partition is empty, help finish any straggler sibling.
	n_slots := len(slot.all_slots)
	if n_slots > 1 {
		for step in 1 ..< n_slots {
			victim := &slot.all_slots[(slot.slot_idx + step) % n_slots]
			for {
				vidx := sync.atomic_add(&victim.next_idx, 1)
				if vidx >= len(victim.files) {
					break
				}
				_worker_check_one(slot, &c, &local_bag, &checker_alive, victim.files[vidx], true)
				if slot.failed {
					return
				}
			}
		}
	}
}

@(private = "file")
_worker_check_one :: proc(
	slot: ^_Check_Worker_Slot,
	c: ^Checker,
	local_bag: ^diag.Diag_Bag,
	checker_alive: ^bool,
	fid: binder.File_Id,
	has_more: bool,
) {
	_check_file_raw(c, fid)
	slot.files_checked += 1

	// Check memory budget between files (never after the last known file to avoid pointless re-init).
	if slot.budget_bytes > 0 && has_more && arena.total_used(&c.arena) > slot.budget_bytes {
		if len(local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(&slot.collected_diags, local_bag)
			diag.bag_rewind(local_bag, 0)
		}
		checker_destroy(c)
		checker_alive^ = false
		slot.budget_resets += 1

		if err := checker_init(c, slot.prog, local_bag, slot.allocator); err != nil {
			slot.failed = true
			return
		}
		checker_alive^ = true
	}
}
