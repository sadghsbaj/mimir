#+vet explicit-allocators
package lint_arch

import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import lint_unused "mimir_lint:unused"

@(private = "file")
_Runtime_Edge :: struct {
	target: int,
	span:   sp.Span,
}

@(private = "file")
_Tarjan_Frame :: struct {
	v:      int,
	edge_i: int,
}

@(private = "file")
_SCC_Range :: struct {
	id:    int,
	start: int,
	count: int,
}

@(private = "file")
_CYCLE_EXPECTED :: "acyclic dependency graph"

@(private = "file")
_CYCLE_HINT :: "break the cycle by extracting shared logic or using 'import type'"

// Detect all runtime dependency cycles (self-imports and SCCs with size >= 2) using iterative
// Tarjan SCC in O(V + E), reconstructing a deterministic lexicographically-smallest shortest
// cycle for each SCC starting at its lexicographically smallest relative file path.
@(private = "package")
detect_runtime_cycles :: proc(
	graph: ^lint_unused.Project_Graph,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	severity: diag.Severity,
	diags: ^[dynamic]Arch_Diagnostic,
	cycles_found: ^u32,
) {
	files := graph.files
	n := len(files)
	if n == 0 {
		return
	}

	scratch_alloc := arena.allocator(scratch)

	// 1. Build deduplicated runtime-only adjacency lists (skipping `is_type_only` edges).
	//    Keep the earliest span for each (u, v) pair and sort neighbors by `files[v].rel_path`
	//    so BFS deterministically selects the lexicographically smallest shortest cycle.
	adj, adj_err := make([][]_Runtime_Edge, n, scratch_alloc)
	if adj_err != .None {
		return
	}

	tmp_nbrs, _ := make([dynamic]_Runtime_Edge, 0, 16, scratch_alloc)
	seen_tgt := make(map[int]int, 16, scratch_alloc)

	for &f, u in files {
		clear(&tmp_nbrs)
		clear(&seen_tgt)

		has_self := false
		self_span := sp.SPAN_NONE

		for e in f.edges {
			if e.is_type_only {
				continue
			}
			v := e.target_file
			if v < 0 || v >= n {
				continue
			}
			if v == u {
				if !has_self || e.span.start < self_span.start {
					has_self = true
					self_span = e.span
				}
				continue
			}
			if idx, exists := seen_tgt[v]; exists {
				if e.span.start < tmp_nbrs[idx].span.start {
					tmp_nbrs[idx].span = e.span
				}
				continue
			}
			seen_tgt[v] = len(tmp_nbrs)
			_, _ = append(&tmp_nbrs, _Runtime_Edge{
				target = v,
				span   = e.span,
			})
		}

		// Self-import cycle (`a.ts -> a.ts`).
		if has_self {
			cycle_str, cerr := arena.alloc_concat(out_arena, f.rel_path, " -> ", f.rel_path)
			if cerr == nil {
				owned_path, perr := arena.alloc_string(out_arena, f.abs_path)
				if perr == nil {
					_, _ = append(diags, Arch_Diagnostic{
						file_path = owned_path,
						diag      = diag.Diagnostic{
							span     = self_span,
							code     = lint_core.DIAG_X_LINT_ARCH_NO_CYCLES,
							severity = severity,
							tag      = "arch/no-cycles",
							expected = _CYCLE_EXPECTED,
							found    = cycle_str,
							hint     = _CYCLE_HINT,
						},
					})
					cycles_found^ += 1
				}
			}
		}

		if len(tmp_nbrs) > 0 {
			// Insertion-sort neighbors by target `rel_path` ascending (small degree in practice).
			for i := 1; i < len(tmp_nbrs); i += 1 {
				cur := tmp_nbrs[i]
				cur_rel := files[cur.target].rel_path
				j := i - 1
				for j >= 0 && files[tmp_nbrs[j].target].rel_path > cur_rel {
					tmp_nbrs[j + 1] = tmp_nbrs[j]
					j -= 1
				}
				tmp_nbrs[j + 1] = cur
			}

			if sl, serr := arena.alloc_slice(scratch, _Runtime_Edge, len(tmp_nbrs)); serr == nil {
				copy(sl, tmp_nbrs[:])
				adj[u] = sl
			}
		}
	}

	// 2. Iterative Tarjan SCC in O(V + E).
	disc, d_err := make([]int, n, scratch_alloc)
	low, l_err := make([]int, n, scratch_alloc)
	scc_id, s_err := make([]int, n, scratch_alloc)
	on_stack, o_err := make([]bool, n, scratch_alloc)
	if d_err != .None || l_err != .None || s_err != .None || o_err != .None {
		return
	}
	for i in 0 ..< n {
		disc[i] = -1
		scc_id[i] = -1
	}

	tarjan_stack, _ := make([dynamic]int, 0, min(n, 64), scratch_alloc)
	call_stack, _ := make([dynamic]_Tarjan_Frame, 0, min(n, 64), scratch_alloc)
	scc_members, _ := make([dynamic]int, 0, min(n, 64), scratch_alloc)
	sccs, _ := make([dynamic]_SCC_Range, 0, 8, scratch_alloc)

	next_disc := 0
	next_scc_id := 0

	for root in 0 ..< n {
		if disc[root] != -1 {
			continue
		}
		disc[root] = next_disc
		low[root] = next_disc
		next_disc += 1
		on_stack[root] = true
		_, _ = append(&tarjan_stack, root)
		_, _ = append(&call_stack, _Tarjan_Frame{v = root, edge_i = 0})

		for len(call_stack) > 0 {
			top_idx := len(call_stack) - 1
			u := call_stack[top_idx].v
			ei := call_stack[top_idx].edge_i
			nbrs := adj[u]

			if ei < len(nbrs) {
				call_stack[top_idx].edge_i = ei + 1
				w := nbrs[ei].target
				if disc[w] == -1 {
					disc[w] = next_disc
					low[w] = next_disc
					next_disc += 1
					on_stack[w] = true
					_, _ = append(&tarjan_stack, w)
					_, _ = append(&call_stack, _Tarjan_Frame{v = w, edge_i = 0})
				} else if on_stack[w] {
					if disc[w] < low[u] {
						low[u] = disc[w]
					}
				}
			} else {
				pop(&call_stack)
				if len(call_stack) > 0 {
					parent := call_stack[len(call_stack) - 1].v
					if low[u] < low[parent] {
						low[parent] = low[u]
					}
				}
				if low[u] == disc[u] {
					range_start := len(scc_members)
					for {
						member := pop(&tarjan_stack)
						on_stack[member] = false
						scc_id[member] = next_scc_id
						_, _ = append(&scc_members, member)
						if member == u {
							break
						}
					}
					count := len(scc_members) - range_start
					if count >= 2 {
						_, _ = append(&sccs, _SCC_Range{
							id    = next_scc_id,
							start = range_start,
							count = count,
						})
					}
					next_scc_id += 1
				}
			}
		}
	}

	if len(sccs) == 0 {
		return
	}

	// 3. Reconstruct one canonical deterministic shortest cycle per SCC (size >= 2).
	visited_gen, vg_err := make([]u32, n, scratch_alloc)
	bfs_parent, bp_err := make([]int, n, scratch_alloc)
	if vg_err != .None || bp_err != .None {
		return
	}
	bfs_queue, _ := make([dynamic]int, 0, min(n, 64), scratch_alloc)
	cycle_nodes, _ := make([dynamic]int, 0, 16, scratch_alloc)
	gen: u32 = 0

	for scc in sccs {
		members := scc_members[scc.start : scc.start + scc.count]

		// Pick the lexicographically smallest `rel_path` vertex in this SCC as canonical start.
		start := members[0]
		for m in members[1:] {
			if files[m].rel_path < files[start].rel_path {
				start = m
			}
		}

		// BFS restricted to `scc.id` from `start` back to `start`.
		gen += 1
		clear(&bfs_queue)
		found_last := -1

		for e in adj[start] {
			w := e.target
			if scc_id[w] != scc.id || w == start {
				continue
			}
			if visited_gen[w] != gen {
				visited_gen[w] = gen
				bfs_parent[w] = start
				_, _ = append(&bfs_queue, w)
			}
		}

		head := 0
		for head < len(bfs_queue) && found_last < 0 {
			curr := bfs_queue[head]
			head += 1
			for e in adj[curr] {
				nxt := e.target
				if scc_id[nxt] != scc.id {
					continue
				}
				if nxt == start {
					found_last = curr
					break
				}
				if visited_gen[nxt] != gen {
					visited_gen[nxt] = gen
					bfs_parent[nxt] = curr
					_, _ = append(&bfs_queue, nxt)
				}
			}
		}

		if found_last < 0 {
			continue
		}

		// Reconstruct path [start, v1, ..., found_last, start].
		clear(&cycle_nodes)
		cur := found_last
		for cur != start {
			_, _ = append(&cycle_nodes, cur)
			cur = bfs_parent[cur]
		}
		_, _ = append(&cycle_nodes, start)
		slice.reverse(cycle_nodes[:])
		first_hop := cycle_nodes[1]
		_, _ = append(&cycle_nodes, start)

		// Look up exact import edge span from `start` -> `first_hop`.
		edge_span := sp.SPAN_NONE
		for e in adj[start] {
			if e.target == first_hop {
				edge_span = e.span
				break
			}
		}

		// Format canonical cycle string: "a.ts -> b.ts -> c.ts -> a.ts".
		sb: strings.Builder
		strings.builder_init(&sb, scratch_alloc)
		for node_idx, ci in cycle_nodes {
			if ci > 0 {
				strings.write_string(&sb, " -> ")
			}
			strings.write_string(&sb, files[node_idx].rel_path)
		}
		owned_cycle, cerr := arena.alloc_string(out_arena, strings.to_string(sb))
		owned_path, perr := arena.alloc_string(out_arena, files[start].abs_path)
		if cerr != nil || perr != nil {
			continue
		}

		_, _ = append(diags, Arch_Diagnostic{
			file_path = owned_path,
			diag      = diag.Diagnostic{
				span     = edge_span,
				code     = lint_core.DIAG_X_LINT_ARCH_NO_CYCLES,
				severity = severity,
				tag      = "arch/no-cycles",
				expected = _CYCLE_EXPECTED,
				found    = owned_cycle,
				hint     = _CYCLE_HINT,
			},
		})
		cycles_found^ += 1
	}
}
