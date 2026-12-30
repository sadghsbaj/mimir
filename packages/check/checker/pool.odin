#+vet explicit-allocators
package checker

import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"

MAX_CHECK_WORKERS :: 16
DEFAULT_CHECK_FALLBACK_WORKERS :: 4
DEFAULT_GLOBAL_CHECK_MEMORY_BUDGET :: uint(768 * mem.Megabyte)
MIN_WORKER_MEMORY_BUDGET :: uint(128 * mem.Megabyte)
MAX_WORKER_MEMORY_BUDGET :: uint(512 * mem.Megabyte)
DEFAULT_WORKER_MEMORY_BUDGET :: MAX_WORKER_MEMORY_BUDGET

// Gate-safe auto-scaling thresholds (Red-Team P1-2 + Wave-3 Perf-5 + Wave-4):
// - Flat projects below `AUTO_SCALE_MIN_FILES` (e.g. `modern_200`) stay capped at <= 4 workers
//   to avoid extra per-worker arena/prelude overhead and RSS growth.
// - Medium-generic repos (`>= 12` generic/type-algebra files AND `>= 10%` density, e.g. `tanstack-table`,
//   `zod`, `hono`) scale up to `min(physical_cores, max(4, file_count / 20))` workers.
// - Repos with `256 <= file_count < 512` (or generic-dense / extreme-weight `< 512`) scale up to
//   physical cores (capped at `AUTO_SCALE_MAX_WORKERS`), keeping lean RSS and avoiding SMT contention.
// - Very large repos (`file_count >= AUTO_SCALE_LARGE_FLAT_FILES`, e.g. `date-fns`) allow scaling up
//   to `min(logical_cores, AUTO_SCALE_MAX_WORKERS)` to saturate SMT throughput across many files.
AUTO_SCALE_MIN_FILES :: 256
AUTO_SCALE_LARGE_FLAT_FILES :: 512
AUTO_SCALE_MAX_WORKERS :: 8
AUTO_SCALE_HEAVY_GENERIC_FILES :: 12
AUTO_SCALE_EXTREME_WEIGHT :: 600_000.0

Check_Pool_Options :: struct {
	worker_count:            int,  // 0 = auto-detect cores (gate-safe 1..4 on small flat repos, up to 8 on large/heavy repos)
	memory_budget_bytes:     uint, // 0 = unlimited; reset worker checker arena between files above threshold
	use_fennel_partitioning: bool, // true = import-graph weighted FENNEL partitioning with Tarjan SCC pinning + LPT order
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
// Files within each partition are ordered heaviest-first (LPT: descending weight)
// so tail stragglers launch at t=0 and thieves steal lightest files from the back.
File_Partitions :: struct {
	count:        int,
	offsets:      [MAX_CHECK_WORKERS + 1]int,
	files:        []binder.File_Id,
	weights:      []f64, // parallel to `files`
	thief_cap:    f64,   // max file weight a thief may steal from partition tail
	total_weight: f64,
}

@(private = "file")
_Check_Worker_Slot :: struct #align(64) {
	prog:            ^program.Program,
	files:           []binder.File_Id,
	weights:         []f64,
	all_slots:       []_Check_Worker_Slot,
	slot_idx:        int,
	cursor:          u64, // packed atomic: (u64(head) << 32) | u64(tail); owner pops front, thieves steal back
	thief_cap:       f64,
	allocator:       mem.Allocator,
	budget_bytes:    uint,
	collected_diags: diag.Diag_Bag,
	files_checked:   int,
	budget_resets:   int,
	failed:          bool,
}

#assert(align_of(_Check_Worker_Slot) == 64)

// Type-level algebra AST kinds that strongly correlate with heavy checker work.
@(private = "file")
_TYPE_ALGEBRA_KINDS :: ast.Ast_Kind_Set{
	.Ts_Conditional_Type,
	.Ts_Mapped_Type,
	.Ts_Infer_Type,
	.Ts_Template_Literal_Type,
}

@(private = "file")
_EXTRA_GENERIC_KINDS :: ast.Ast_Kind_Set{
	.Ts_Type_Parameter_Declaration,
	.Ts_Indexed_Access_Type,
	.Ts_Intersection_Type,
	.Ts_This_Type,
}

// =============================================================================
// Lock-Free Double-Ended Partition Cursor (Packed 64-Bit CAS)
// =============================================================================

// Pack `(head, tail)` bounds into a single 64-bit atomic cursor word:
//   - upper 32 bits: `head` (owner pops heaviest-first from front)
//   - lower 32 bits: `tail` (thieves steal lightest-first from back)
@(require_results)
partition_cursor_pack :: #force_inline proc "contextless" (head, tail: u32) -> u64 {
	return (u64(head) << 32) | u64(tail)
}

@(require_results)
partition_cursor_unpack :: #force_inline proc "contextless" (cur: u64) -> (head, tail: u32) {
	return u32(cur >> 32), u32(cur & 0xFFFF_FFFF)
}

// Lock-free owner pop from front (heaviest-first).
// Single 64-bit CAS guarantees zero races, zero duplicates, and zero skipped items
// even when owner and thieves converge on the final element (`head == tail - 1`).
@(require_results)
partition_cursor_pop_front :: proc "contextless" (cursor: ^u64) -> (idx: int, ok: bool) {
	for {
		cur := sync.atomic_load_explicit(cursor, .Acquire)
		h, t := partition_cursor_unpack(cur)
		if h >= t {
			return 0, false
		}
		next := partition_cursor_pack(h + 1, t)
		if _, swapped := sync.atomic_compare_exchange_weak_explicit(cursor, cur, next, .Acq_Rel, .Acquire); swapped {
			return int(h), true
		}
	}
}

// Lock-free thief steal from back (lightest-first), strictly respecting `thief_cap`.
// Because `weights` is sorted descending (heaviest at index 0, lightest at len-1),
// stopping as soon as `weights[tail - 1] > thief_cap` guarantees heavy files are NEVER
// stolen cold by another worker while every light tail file remains freely stealable.
@(require_results)
partition_cursor_steal_back :: proc "contextless" (
	cursor: ^u64,
	weights: []f64,
	thief_cap: f64,
) -> (
	idx: int,
	ok: bool,
) {
	for {
		cur := sync.atomic_load_explicit(cursor, .Acquire)
		h, t := partition_cursor_unpack(cur)
		if h >= t {
			return 0, false
		}
		cand := int(t - 1)
		if cand < len(weights) && weights[cand] > thief_cap {
			return 0, false
		}
		next := partition_cursor_pack(h, t - 1)
		if _, swapped := sync.atomic_compare_exchange_weak_explicit(cursor, cur, next, .Acq_Rel, .Acquire); swapped {
			return cand, true
		}
	}
}

// =============================================================================
// Gate-Safe Worker Scaling
// =============================================================================

// Compute auto-scaled worker count for `check_program_parallel`, avoiding multi-worker
// thread/arena cold thrash on tiny and small repos while keeping 4..8 workers for larger repos.
// For `file_count >= AUTO_SCALE_LARGE_FLAT_FILES` (512), `logical_cores` (if > 0) allows scaling
// up to `min(logical_cores, AUTO_SCALE_MAX_WORKERS)` while `< 512` stays capped at physical `cores`.
@(require_results)
pool_auto_worker_count :: proc "contextless" (
	cores: int,
	file_count: int,
	total_weight: f64 = 0.0,
	generic_heavy_files: int = 0,
	logical_cores: int = 0,
) -> int {
	if file_count <= 12 || total_weight < 15_000.0 {
		return 1
	}
	c := cores if cores > 0 else DEFAULT_CHECK_FALLBACK_WORKERS
	if file_count <= 32 || total_weight < 60_000.0 {
		return clamp(min(c, 2), 1, MAX_CHECK_WORKERS)
	}
	effective_cores := c
	if file_count >= AUTO_SCALE_LARGE_FLAT_FILES && logical_cores > 0 {
		effective_cores = max(effective_cores, min(logical_cores, AUTO_SCALE_MAX_WORKERS))
	}
	return default_worker_count(effective_cores, file_count, total_weight, generic_heavy_files)
}

// Compute auto-scaled worker count from host cores, checkable file count,
// total structural AST weight, and count of files containing type-level algebra.
@(require_results)
default_worker_count :: proc "contextless" (
	cores: int,
	file_count: int,
	total_weight: f64 = 0.0,
	generic_heavy_files: int = 0,
) -> int {
	if file_count <= 0 {
		return 1
	}
	c := cores if cores > 0 else DEFAULT_CHECK_FALLBACK_WORKERS
	if c <= 4 {
		return clamp(min(c, file_count), 1, MAX_CHECK_WORKERS)
	}

	// Only scale past 4 workers below 256 files when the repo has genuinely dense
	// type-level algebra / generic composition (>= 12 files AND >= 10% of files) or extreme AST weight.
	// Flat 200-file projects (`modern_200`, 1 generic file = 0.5%) stay strictly at <= 4 workers.
	is_generic_dense := generic_heavy_files >= AUTO_SCALE_HEAVY_GENERIC_FILES && generic_heavy_files * 10 >= file_count
	is_extreme_weight := total_weight >= AUTO_SCALE_EXTREME_WEIGHT

	n: int
	if file_count < AUTO_SCALE_MIN_FILES && !is_generic_dense && !is_extreme_weight {
		n = min(c, 4)
	} else if file_count >= AUTO_SCALE_MIN_FILES {
		if is_generic_dense || is_extreme_weight {
			n = clamp(c, 1, AUTO_SCALE_MAX_WORKERS)
		} else {
			n = clamp(min(c, max(4, file_count / 64)), 4, AUTO_SCALE_MAX_WORKERS)
		}
	} else {
		n = clamp(min(c, max(4, file_count / 20)), 4, AUTO_SCALE_MAX_WORKERS)
	}

	if n > file_count {
		n = file_count
	}
	return clamp(n, 1, MAX_CHECK_WORKERS)
}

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

// Partition checkable files across `partition_count` workers using:
// 1. O(1) structural + generic-algebra + import-degree file weights,
// 2. Iterative Tarjan SCC detection to co-pin compact cyclic clusters onto one worker,
// 3. Heaviest-first (LPT-seeded) weighted FENNEL import-graph partitioning with soft load caps
//    so giant files spread across workers while dependent files stay local,
// 4. Descending weight (LPT) ordering inside each partition + calibrated `thief_cap` so tail
//    stragglers launch at t=0 and thieves only steal light files from partition backs.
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
	out_weights, ow_err := make([]f64, n, allocator)
	if ow_err != nil {
		delete(out_files, allocator)
		return {}, ow_err
	}

	// 1. Map File_Id -> local dense index [0..n-1] and compute O(1) base weights.
	total_files := len(prog.files)
	file_to_local, fl_err := make([]i32, total_files, allocator)
	if fl_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, fl_err
	}
	defer delete(file_to_local, allocator)
	for i in 0 ..< total_files {
		file_to_local[i] = -1
	}

	weights, w_err := make([]f64, n, allocator)
	if w_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, w_err
	}
	defer delete(weights, allocator)

	for fid, i in check_files {
		if int(fid) < total_files {
			file_to_local[fid] = i32(i)
		}
		w, _ := _compute_file_base_weight(prog.files[fid])
		weights[i] = w
	}

	// 2. Collect in-program module edges, compute import-degree bonus, and build
	//    both undirected CSR (for FENNEL locality) and directed CSR (for Tarjan SCC).
	raw_edges: []binder.Module_Edge
	if use_fennel {
		re, re_err := binder.program_binder_collect_module_edges(&prog.pb, allocator)
		if re_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, re_err
		}
		raw_edges = re
	}
	defer if raw_edges != nil {
		delete(raw_edges, allocator)
	}

	in_deg, id_err := make([]u32, n, allocator)
	if id_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, id_err
	}
	defer delete(in_deg, allocator)

	out_deg, od_err := make([]u32, n, allocator)
	if od_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, od_err
	}
	defer delete(out_deg, allocator)

	edge_count := 0
	for edge in raw_edges {
		if int(edge.from) < total_files && int(edge.to) < total_files {
			u := int(file_to_local[edge.from])
			v := int(file_to_local[edge.to])
			if u >= 0 && v >= 0 && u != v {
				out_deg[u] += 1
				in_deg[v] += 1
				edge_count += 1
			}
		}
	}

	total_weight: f64 = 0.0
	for i in 0 ..< n {
		weights[i] += f64(out_deg[i]) * 25.0 + f64(in_deg[i]) * 10.0
		total_weight += weights[i]
	}

	thief_cap, tc_err := _compute_thief_cap(weights, total_weight, allocator)
	if tc_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, tc_err
	}

	if k == 1 {
		copy(out_files, check_files)
		copy(out_weights, weights)
		if s_err := _sort_partition_lpt(out_files, out_weights, allocator); s_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, s_err
		}
		res := File_Partitions{
			count        = 1,
			files        = out_files,
			weights      = out_weights,
			thief_cap    = thief_cap,
			total_weight = total_weight,
		}
		res.offsets[0] = 0
		res.offsets[1] = n
		return res, .None
	}

	// Build undirected & directed CSR adjacency arrays.
	adj_off, ao_err := make([]u32, n + 1, allocator)
	if ao_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, ao_err
	}
	defer delete(adj_off, allocator)

	dir_off, do_err := make([]u32, n + 1, allocator)
	if do_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, do_err
	}
	defer delete(dir_off, allocator)

	total_adj: u32 = 0
	total_dir: u32 = 0
	for i in 0 ..< n {
		adj_off[i] = total_adj
		total_adj += in_deg[i] + out_deg[i]
		dir_off[i] = total_dir
		total_dir += out_deg[i]
	}
	adj_off[n] = total_adj
	dir_off[n] = total_dir

	adj_dst: []i32
	dir_dst: []i32
	if total_adj > 0 {
		ad, ad_err := make([]i32, total_adj, allocator)
		if ad_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, ad_err
		}
		adj_dst = ad

		dd, dd_err := make([]i32, total_dir, allocator)
		if dd_err != nil {
			delete(adj_dst, allocator)
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, dd_err
		}
		dir_dst = dd
	}
	defer {
		if adj_dst != nil {
			delete(adj_dst, allocator)
		}
		if dir_dst != nil {
			delete(dir_dst, allocator)
		}
	}

	if total_adj > 0 {
		u_cur, uc_err := make([]u32, n, allocator)
		if uc_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, uc_err
		}
		defer delete(u_cur, allocator)
		copy(u_cur, adj_off[:n])

		d_cur, dc_err := make([]u32, n, allocator)
		if dc_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, dc_err
		}
		defer delete(d_cur, allocator)
		copy(d_cur, dir_off[:n])

		for edge in raw_edges {
			if int(edge.from) < total_files && int(edge.to) < total_files {
				u := int(file_to_local[edge.from])
				v := int(file_to_local[edge.to])
				if u >= 0 && v >= 0 && u != v {
					adj_dst[u_cur[u]] = i32(v)
					u_cur[u] += 1
					adj_dst[u_cur[v]] = i32(u)
					u_cur[v] += 1

					dir_dst[d_cur[u]] = i32(v)
					d_cur[u] += 1
				}
			}
		}
	}

	// 3. Assign each file to a partition [0..k-1].
	assign, a_err := make([]u8, n, allocator)
	if a_err != nil {
		delete(out_files, allocator)
		delete(out_weights, allocator)
		return {}, a_err
	}
	defer delete(assign, allocator)
	for i in 0 ..< n {
		assign[i] = 255
	}

	part_weights: [MAX_CHECK_WORKERS]f64
	part_counts: [MAX_CHECK_WORKERS]int

	if !use_fennel || edge_count == 0 {
		// Pure LPT greedy lowest-weight assignment (heaviest files first so giants never stack).
		order, ord_err := make([]i32, n, allocator)
		if ord_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, ord_err
		}
		defer delete(order, allocator)
		for i in 0 ..< n {
			order[i] = i32(i)
		}
		_sort_indices_desc(order, weights)

		for idx in order {
			i := int(idx)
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
		// 3a. Iterative Tarjan SCC detection over the directed import graph to pin compact
		//     mutually-cyclic clusters as single FENNEL super-nodes without starving other workers.
		scc_of, num_sccs, scc_err := _compute_tarjan_sccs(n, dir_off, dir_dst, allocator)
		if scc_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, scc_err
		}
		defer delete(scc_of, allocator)

		scc_size, ss_err := make([]int, num_sccs, allocator)
		if ss_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, ss_err
		}
		defer delete(scc_size, allocator)

		scc_weight, sw_err := make([]f64, num_sccs, allocator)
		if sw_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, sw_err
		}
		defer delete(scc_weight, allocator)

		scc_giants, sg_err := make([]int, num_sccs, allocator)
		if sg_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, sg_err
		}
		defer delete(scc_giants, allocator)

		for i in 0 ..< n {
			s := scc_of[i]
			scc_size[s] += 1
			scc_weight[s] += weights[i]
			if weights[i] > thief_cap {
				scc_giants[s] += 1
			}
		}

		// Pin non-trivial compact SCCs (`2 <= size <= max_pin_files`) whose combined weight fits
		// cleanly on a single worker and that do NOT bundle 2+ outlier giants (`> thief_cap`)
		// onto one serial worker.
		avg_part_w := total_weight / f64(k)
		max_cap := avg_part_w * 1.35 + 1.0
		max_pin_files := clamp(max(4, n / (k * 2)), 4, 16)
		max_pin_weight := max_cap
		if k == 2 {
			// On 2 workers, allow compact <= 4-file cycles up to 75% of total weight so
			// tight cyclic cores stay co-located rather than split across the two halves.
			max_pin_weight = max(max_cap, total_weight * 0.75)
		}

		scc_pinned, sp_err := make([]bool, num_sccs, allocator)
		if sp_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, sp_err
		}
		defer delete(scc_pinned, allocator)

		scc_to_unit, su_err := make([]i32, num_sccs, allocator)
		if su_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, su_err
		}
		defer delete(scc_to_unit, allocator)
		for s in 0 ..< num_sccs {
			scc_to_unit[s] = -1
			if scc_size[s] >= 2 && scc_size[s] <= max_pin_files && scc_weight[s] <= max_pin_weight && scc_giants[s] <= 1 {
				scc_pinned[s] = true
			}
		}

		// Map every checkable file to its FENNEL unit (either a pinned SCC super-node or singleton).
		node_unit, nu_err := make([]i32, n, allocator)
		if nu_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, nu_err
		}
		defer delete(node_unit, allocator)

		num_units := 0
		for i in 0 ..< n {
			s := scc_of[i]
			if scc_pinned[s] {
				if scc_to_unit[s] < 0 {
					scc_to_unit[s] = i32(num_units)
					num_units += 1
				}
				node_unit[i] = scc_to_unit[s]
			} else {
				node_unit[i] = i32(num_units)
				num_units += 1
			}
		}

		unit_off, uo_err := make([]u32, num_units + 1, allocator)
		if uo_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, uo_err
		}
		defer delete(unit_off, allocator)

		unit_counts, ucnt_err := make([]u32, num_units, allocator)
		if ucnt_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, ucnt_err
		}
		defer delete(unit_counts, allocator)

		unit_weights, uw_err := make([]f64, num_units, allocator)
		if uw_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, uw_err
		}
		defer delete(unit_weights, allocator)

		for i in 0 ..< n {
			u := node_unit[i]
			unit_counts[u] += 1
			unit_weights[u] += weights[i]
		}
		acc: u32 = 0
		for u in 0 ..< num_units {
			unit_off[u] = acc
			acc += unit_counts[u]
		}
		unit_off[num_units] = acc

		unit_members, um_err := make([]i32, n, allocator)
		if um_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, um_err
		}
		defer delete(unit_members, allocator)

		unit_write, uwr_err := make([]u32, num_units, allocator)
		if uwr_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, uwr_err
		}
		defer delete(unit_write, allocator)
		copy(unit_write, unit_off[:num_units])

		for i in 0 ..< n {
			u := node_unit[i]
			unit_members[unit_write[u]] = i32(i)
			unit_write[u] += 1
		}

		// 3b. Order units heaviest-first (LPT-seeded FENNEL) so giant files/SCCs spread across
		//     distinct workers before smaller dependent modules attach to their clusters.
		unit_order, uord_err := make([]i32, num_units, allocator)
		if uord_err != nil {
			delete(out_files, allocator)
			delete(out_weights, allocator)
			return {}, uord_err
		}
		defer delete(unit_order, allocator)
		for u in 0 ..< num_units {
			unit_order[u] = i32(u)
		}
		_sort_indices_desc(unit_order, unit_weights)

		// Calibrated weighted FENNEL score:
		//   score(p) = neighbor_count(p) - alpha * ((W_p + w)^1.5 - W_p^1.5)
		alpha := math.sqrt(f64(k)) * f64(edge_count) / math.pow(max(total_weight, 1.0), 1.5)

		for uid in unit_order {
			u := int(uid)
			w := unit_weights[u]
			m_start := unit_off[u]
			m_end := unit_off[u + 1]

			// Outlier giant units (`w > thief_cap`) cannot be stolen by thieves, so ALWAYS
			// spread them across the lightest-loaded partition via pure LPT before normal
			// files attach via FENNEL locality. This guarantees two multi-second giants
			// (e.g. `hono-base.ts` + `dev/index.ts`, or `v3/types.ts` + `partialUtil.ts`)
			// never pile onto Worker 0 while sibling workers have lighter loads!
			best_p := -1
			if w > thief_cap {
				best_p = 0
				for p in 1 ..< k {
					if part_weights[p] < part_weights[best_p] {
						best_p = p
					}
				}
			} else {
				neighbors: [MAX_CHECK_WORKERS]int
				for mi in m_start ..< m_end {
					node := unit_members[mi]
					e_start := adj_off[node]
					e_end := adj_off[node + 1]
					for ei in e_start ..< e_end {
						nb := adj_dst[ei]
						if nb >= 0 && assign[nb] != 255 {
							neighbors[assign[nb]] += 1
						}
					}
				}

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
			}

			for mi in m_start ..< m_end {
				node := unit_members[mi]
				assign[node] = u8(best_p)
			}
			part_weights[best_p] += w
			part_counts[best_p] += int(m_end - m_start)
		}
	}

	// 4. Materialize contiguous partitions (skipping any empty partition) and sort every
	//    partition heaviest-first (LPT) so tail stragglers launch at t=0 and thieves steal
	//    lightest files from the back.
	res := File_Partitions{
		files        = out_files,
		weights      = out_weights,
		thief_cap    = thief_cap,
		total_weight = total_weight,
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
		pos := write_cursor[dst_p]
		res.files[pos] = fid
		res.weights[pos] = weights[i]
		write_cursor[dst_p] = pos + 1
	}

	for p in 0 ..< non_empty {
		start := res.offsets[p]
		end := res.offsets[p + 1]
		if s_err := _sort_partition_lpt(res.files[start:end], res.weights[start:end], allocator); s_err != nil {
			file_partitions_destroy(&res, allocator)
			return {}, s_err
		}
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
	if fp.weights != nil {
		delete(fp.weights, allocator)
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

	worker_count := _resolve_check_worker_count(prog, check_files, opts.worker_count)

	// Single-worker fast path: zero thread spawns, zero partitioning overhead, still honors budget resets!
	if worker_count == 1 {
		slot: _Check_Worker_Slot
		slot.prog = prog
		slot.files = check_files
		slot.allocator = allocator
		slot.budget_bytes = _compute_per_worker_budget(opts.memory_budget_bytes, 1)
		sync.atomic_store_explicit(&slot.cursor, partition_cursor_pack(0, u32(len(check_files))), .Release)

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

	// Partition files with Tarjan-SCC-aware weighted FENNEL partitioning + LPT heavy-first ordering.
	parts, p_err := partition_files_fennel(prog, check_files, worker_count, opts.use_fennel_partitioning, allocator)
	if p_err != nil {
		return false, {}
	}
	defer file_partitions_destroy(&parts, allocator)

	actual_workers := parts.count
	per_worker_budget := _compute_per_worker_budget(opts.memory_budget_bytes, actual_workers)
	slots, s_err := make([]_Check_Worker_Slot, actual_workers, allocator)
	if s_err != nil {
		return false, {}
	}
	defer delete(slots, allocator)

	for i in 0 ..< actual_workers {
		start := parts.offsets[i]
		end := parts.offsets[i + 1]
		slice_files := parts.files[start:end]
		slice_weights := parts.weights[start:end]
		slots[i].prog = prog
		slots[i].files = slice_files
		slots[i].weights = slice_weights
		slots[i].all_slots = slots
		slots[i].slot_idx = i
		slots[i].thief_cap = parts.thief_cap
		slots[i].allocator = allocator
		slots[i].budget_bytes = per_worker_budget
		sync.atomic_store_explicit(&slots[i].cursor, partition_cursor_pack(0, u32(len(slice_files))), .Release)
		stats.partition_counts[i] = len(slice_files)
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

// O(1) structural + generic-algebra file weight (zero extra AST traversal).
@(private = "file", require_results)
_compute_file_base_weight :: proc "contextless" (meta: program.Program_File_Meta) -> (weight: f64, is_generic_algebra: bool) {
	node_w := f64(meta.prog.node_count) if meta.prog != nil else 0.0
	text_w := f64(len(meta.sf.text)) / 100.0 if meta.sf != nil else 0.0
	body_w := f64(len(meta.prog.body)) * 2.0 if meta.prog != nil else 0.0

	mult: f64 = 1.0
	if meta.prog != nil {
		pk := meta.prog.present_kinds
		alg := pk & _TYPE_ALGEBRA_KINDS
		if alg != {} {
			is_generic_algebra = true
			if .Ts_Conditional_Type in alg      { mult += 0.35 }
			if .Ts_Mapped_Type in alg           { mult += 0.35 }
			if .Ts_Infer_Type in alg            { mult += 0.35 }
			if .Ts_Template_Literal_Type in alg { mult += 0.25 }
		}
		ext := pk & _EXTRA_GENERIC_KINDS
		if ext != {} {
			if .Ts_Type_Parameter_Declaration in ext {
				mult += 0.15
				if .Ts_Intersection_Type in ext || .Ts_Indexed_Access_Type in ext {
					is_generic_algebra = true
				}
			}
			if .Ts_Indexed_Access_Type in ext        { mult += 0.15 }
			if .Ts_Intersection_Type in ext          { mult += 0.10 }
			if .Ts_This_Type in ext                  { mult += 0.15 }
		}
	}

	return max(node_w + text_w + body_w, 1.0) * mult, is_generic_algebra
}

@(private = "file")
_cached_physical_cores: int

// Parse a Linux sysfs cpulist string (e.g. `"0,6"`, `"0-1"`, `"0,2,4,6"`) into the number of CPUs listed.
@(private = "package", require_results)
_parse_cpulist_count :: proc "contextless" (s: string) -> int {
	count := 0
	i := 0
	n := len(s)
	for i < n {
		for i < n && (s[i] == ',' || s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
			i += 1
		}
		if i >= n {
			break
		}
		if s[i] < '0' || s[i] > '9' {
			return 0
		}
		a := 0
		for i < n && s[i] >= '0' && s[i] <= '9' {
			a = a * 10 + int(s[i] - '0')
			i += 1
		}
		if i < n && s[i] == '-' {
			i += 1
			if i >= n || s[i] < '0' || s[i] > '9' {
				return 0
			}
			b := 0
			for i < n && s[i] >= '0' && s[i] <= '9' {
				b = b * 10 + int(s[i] - '0')
				i += 1
			}
			if b < a {
				return 0
			}
			count += (b - a) + 1
		} else {
			count += 1
		}
	}
	return count
}

// Detect physical CPU core count to avoid SMT oversubscription (e.g. spawning 8 checker workers
// on a 6-core/12-thread CPU wastes cycles and +6 MiB RSS on cold Type_Store materialization).
// Cached atomically once per process; falls back cleanly to `os.get_processor_core_count()`.
@(private = "package", require_results)
_detect_physical_core_count :: proc() -> int {
	if cached := sync.atomic_load_explicit(&_cached_physical_cores, .Acquire); cached > 0 {
		return cached
	}
	logical := os.get_processor_core_count()
	physical := logical
	when ODIN_OS == .Linux {
		if logical > 1 {
			if f, open_err := os.open("/sys/devices/system/cpu/cpu0/topology/thread_siblings_list"); open_err == nil {
				defer os.close(f)
				buf: [128]u8 = ---
				if n, read_err := os.read(f, buf[:]); (read_err == nil || read_err == .EOF) && n > 0 {
					siblings := _parse_cpulist_count(string(buf[:n]))
					if siblings >= 2 && logical >= siblings && logical % siblings == 0 {
						physical = logical / siblings
					}
				}
			}
		}
	}
	if physical <= 0 {
		physical = DEFAULT_CHECK_FALLBACK_WORKERS
	}
	sync.atomic_store_explicit(&_cached_physical_cores, physical, .Release)
	return physical
}

@(private = "file", require_results)
_resolve_check_worker_count :: proc(prog: ^program.Program, check_files: []binder.File_Id, requested: int) -> int {
	file_count := len(check_files)
	if requested > 0 {
		n := clamp(requested, 1, MAX_CHECK_WORKERS)
		if n > file_count {
			n = file_count
		}
		return max(n, 1)
	}

	cores := _detect_physical_core_count()
	logical := os.get_processor_core_count()
	total_weight: f64 = 0.0
	generic_heavy := 0
	for fid in check_files {
		w, is_alg := _compute_file_base_weight(prog.files[fid])
		total_weight += w
		if is_alg {
			generic_heavy += 1
		}
	}
	return pool_auto_worker_count(cores, file_count, total_weight, generic_heavy, logical)
}

// Compute thief weight cap: `min(2x global_mean, 3x lower_median)`.
// Uniform workloads allow all normal files to be stolen; skewed Pareto workloads strictly
// block thieves from stealing outlier giant files cold.
@(private = "file", require_results)
_compute_thief_cap :: proc(
	weights: []f64,
	total_weight: f64,
	allocator: mem.Allocator,
) -> (
	f64,
	mem.Allocator_Error,
) {
	n := len(weights)
	if n == 0 {
		return 0.0, .None
	}
	sorted, err := make([]f64, n, allocator)
	if err != nil {
		return 0.0, err
	}
	defer delete(sorted, allocator)
	copy(sorted, weights)
	slice.sort(sorted)

	global_mean := total_weight / f64(n)
	lower_median := sorted[(n - 1) / 2]
	return min(global_mean * 2.0, lower_median * 3.0), .None
}

// Iterative Tarjan SCC algorithm on a directed CSR graph (`0 ..< n`).
// Runs in O(V + E) with explicit stacks (zero recursion / stack-overflow risk).
@(private = "file", require_results)
_compute_tarjan_sccs :: proc(
	n: int,
	dir_off: []u32,
	dir_dst: []i32,
	allocator: mem.Allocator,
) -> (
	scc_of: []i32,
	num_sccs: int,
	err: mem.Allocator_Error,
) {
	scc_of, err = make([]i32, n, allocator)
	if err != nil {
		return nil, 0, err
	}
	for i in 0 ..< n {
		scc_of[i] = -1
	}

	index, idx_err := make([]i32, n, allocator)
	if idx_err != nil {
		delete(scc_of, allocator)
		return nil, 0, idx_err
	}
	defer delete(index, allocator)
	for i in 0 ..< n {
		index[i] = -1
	}

	lowlink, ll_err := make([]i32, n, allocator)
	if ll_err != nil {
		delete(scc_of, allocator)
		return nil, 0, ll_err
	}
	defer delete(lowlink, allocator)

	on_stack, os_err := make([]bool, n, allocator)
	if os_err != nil {
		delete(scc_of, allocator)
		return nil, 0, os_err
	}
	defer delete(on_stack, allocator)

	tarjan_stack, ts_err := make([]i32, n, allocator)
	if ts_err != nil {
		delete(scc_of, allocator)
		return nil, 0, ts_err
	}
	defer delete(tarjan_stack, allocator)

	call_node, cn_err := make([]i32, n, allocator)
	if cn_err != nil {
		delete(scc_of, allocator)
		return nil, 0, cn_err
	}
	defer delete(call_node, allocator)

	call_edge, ce_err := make([]u32, n, allocator)
	if ce_err != nil {
		delete(scc_of, allocator)
		return nil, 0, ce_err
	}
	defer delete(call_edge, allocator)

	next_index: i32 = 0
	t_top := 0
	scc_count: i32 = 0

	for start in 0 ..< n {
		if index[start] >= 0 {
			continue
		}

		c_top := 0
		call_node[c_top] = i32(start)
		call_edge[c_top] = dir_off[start]
		index[start] = next_index
		lowlink[start] = next_index
		next_index += 1
		tarjan_stack[t_top] = i32(start)
		t_top += 1
		on_stack[start] = true
		c_top += 1

		for c_top > 0 {
			v := call_node[c_top - 1]
			ei := call_edge[c_top - 1]
			e_end := dir_off[v + 1]

			if ei < e_end {
				call_edge[c_top - 1] = ei + 1
				w := dir_dst[ei]
				if index[w] < 0 {
					index[w] = next_index
					lowlink[w] = next_index
					next_index += 1
					tarjan_stack[t_top] = w
					t_top += 1
					on_stack[w] = true

					call_node[c_top] = w
					call_edge[c_top] = dir_off[w]
					c_top += 1
				} else if on_stack[w] {
					if index[w] < lowlink[v] {
						lowlink[v] = index[w]
					}
				}
			} else {
				// Finish node `v`.
				if lowlink[v] == index[v] {
					for {
						t_top -= 1
						w := tarjan_stack[t_top]
						on_stack[w] = false
						scc_of[w] = scc_count
						if w == v {
							break
						}
					}
					scc_count += 1
				}
				c_top -= 1
				if c_top > 0 {
					parent := call_node[c_top - 1]
					if lowlink[v] < lowlink[parent] {
						lowlink[parent] = lowlink[v]
					}
				}
			}
		}
	}

	return scc_of, int(scc_count), .None
}

// In-place deterministic heapsort of `indices` in descending `weights[idx]` order
// (tie-breaking by smaller original index for full determinism).
@(private = "file")
_sort_indices_desc :: proc "contextless" (indices: []i32, weights: []f64) {
	n := len(indices)
	if n <= 1 {
		return
	}
	// Max-heap on the "comes AFTER in descending order" relation so extracting max builds descending order.
	comes_after :: #force_inline proc "contextless" (a, b: i32, w: []f64) -> bool {
		wa := w[a]
		wb := w[b]
		if wa != wb {
			return wa < wb
		}
		return a > b
	}
	sift_down :: proc "contextless" (arr: []i32, w: []f64, start, end: int) {
		root := start
		for {
			child := root * 2 + 1
			if child >= end {
				break
			}
			swap_idx := root
			if comes_after(arr[child], arr[swap_idx], w) {
				swap_idx = child
			}
			if child + 1 < end && comes_after(arr[child + 1], arr[swap_idx], w) {
				swap_idx = child + 1
			}
			if swap_idx == root {
				break
			}
			arr[root], arr[swap_idx] = arr[swap_idx], arr[root]
			root = swap_idx
		}
	}

	for start := (n - 2) / 2; start >= 0; start -= 1 {
		sift_down(indices, weights, start, n)
	}
	for end := n - 1; end > 0; end -= 1 {
		indices[0], indices[end] = indices[end], indices[0]
		sift_down(indices, weights, 0, end)
	}
}

@(private = "file")
_File_Weight_Pair :: struct {
	fid:    binder.File_Id,
	weight: f64,
}

// Sort a partition's `(files, weights)` slice heaviest-first (LPT) with deterministic
// File_Id tie-breaking.
@(private = "file", require_results)
_sort_partition_lpt :: proc(
	files: []binder.File_Id,
	weights: []f64,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	m := len(files)
	if m <= 1 {
		return .None
	}
	pairs, err := make([]_File_Weight_Pair, m, allocator)
	if err != nil {
		return err
	}
	defer delete(pairs, allocator)
	for i in 0 ..< m {
		pairs[i] = _File_Weight_Pair{fid = files[i], weight = weights[i]}
	}
	slice.sort_by(pairs, proc(a, b: _File_Weight_Pair) -> bool {
		if a.weight != b.weight {
			return a.weight > b.weight
		}
		return a.fid < b.fid
	})
	for i in 0 ..< m {
		files[i] = pairs[i].fid
		weights[i] = pairs[i].weight
	}
	return .None
}

@(private = "package", require_results)
_compute_per_worker_budget :: #force_inline proc "contextless" (requested: uint, actual_workers: int) -> uint {
	if requested == 0 {
		return 0
	}
	if requested == DEFAULT_WORKER_MEMORY_BUDGET {
		w := uint(max(actual_workers, 1))
		return clamp(DEFAULT_GLOBAL_CHECK_MEMORY_BUDGET / w, MIN_WORKER_MEMORY_BUDGET, MAX_WORKER_MEMORY_BUDGET)
	}
	return requested
}

@(private = "file")
_apply_worker_store_budget :: #force_inline proc "contextless" (c: ^Checker, budget_bytes: uint) {
	if budget_bytes > 0 {
		c.store.max_bytes = max(budget_bytes, MIN_WORKER_MEMORY_BUDGET)
	}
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
	_apply_worker_store_budget(&c, slot.budget_bytes)
	checker_alive := true
	defer if checker_alive {
		// Clone diagnostics owning arena strings BEFORE destroying checker arena!
		if len(local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(&slot.collected_diags, &local_bag)
		}
		checker_destroy(&c)
	}

	// 1. Drain own FENNEL partition heaviest-first from front (index 0, 1, ...).
	for {
		idx, ok := partition_cursor_pop_front(&slot.cursor)
		if !ok {
			break
		}
		_worker_check_one(slot, &c, &local_bag, &checker_alive, slot.files[idx])
		if slot.failed {
			return
		}
	}

	// 2. Lock-free tail work-stealing: once own partition is empty, steal lightest files
	//    from sibling tails strictly respecting `thief_cap` (0 cold-giant steals).
	n_slots := len(slot.all_slots)
	if n_slots > 1 {
		for step in 1 ..< n_slots {
			victim := &slot.all_slots[(slot.slot_idx + step) % n_slots]
			for {
				vidx, ok := partition_cursor_steal_back(&victim.cursor, victim.weights, victim.thief_cap)
				if !ok {
					break
				}
				_worker_check_one(slot, &c, &local_bag, &checker_alive, victim.files[vidx])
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
) {
	// Check memory budget, OOM, and file-abort state BEFORE starting the next file
	// so an aborted or OOM file NEVER leaves half-built / TYPE_ERROR types to poison subsequent files.
	// Transient benign `instantiation_limit_hits` are reset per-file in `_check_file_raw` and
	// already excluded from steady-state/relation caches, so they do not require destroying the worker.
	need_reset := slot.files_checked > 0 && (
		c.oom ||
		c.store.budget_exceeded ||
		c.file_aborted ||
		c.file_had_complexity_error ||
		(slot.budget_bytes > 0 && checker_estimated_bytes(c) > slot.budget_bytes)
	)
	if need_reset {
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
		_apply_worker_store_budget(c, slot.budget_bytes)
		checker_alive^ = true
	}

	_check_file_raw(c, fid)
	slot.files_checked += 1
}
