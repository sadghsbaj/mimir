#+vet explicit-allocators
package mimir_map

import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import sqlite "mimir_sqlite:."

// Batch reverse-dependency lookup for `rel_paths` (file-path-only; never falls back to symbols).
// Opens and syncs the map session ONCE, walks reverse `edges` transitively up to `max_depth`,
// and returns deduplicated, sorted impacted relative file paths allocated on `alloc`
// (excluding the seed `rel_paths` themselves).
// Sets `readonly_stale = true` when the index had to be opened in read-only/immutable mode.
@(require_results)
collect_impacted_files :: proc(
	opts: Map_Options,
	rel_paths: []string,
	max_depth: int,
	alloc: mem.Allocator,
) -> (
	impacted: []string,
	readonly_stale: bool,
	err: Map_Error,
) {
	if len(rel_paths) == 0 {
		return nil, false, .None
	}

	sess, serr := _open_synced_session(opts, false, alloc)
	if serr != .None {
		return nil, false, serr
	}
	defer _session_close(&sess)

	readonly_stale = !sess.has_lock || sess.sync_res.readonly_immutable || sess.sync_res.caveats.readonly_immutable
	db := &sess.db
	depth_limit := clamp(max_depth if max_depth > 0 else 10, 1, 32)

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return nil, readonly_stale, .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	// 1. Load file id <-> rel_path tables in one query.
	id_to_rel := make(map[i64]string, 64, walloc)
	rel_to_id := make(map[string]i64, 64, walloc)
	{
		stmt, _, rc := sqlite.prepare(db, "SELECT id, rel_path FROM files;")
		if rc != .OK {
			return nil, readonly_stale, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for {
			s_rc := sqlite.step(&stmt)
			if s_rc == .DONE {
				break
			}
			if s_rc != .ROW {
				return nil, readonly_stale, .DB_Error
			}
			fid := sqlite.column_int64(&stmt, 0)
			rp := _clone_arena_str(&work, sqlite.column_text(&stmt, 1))
			id_to_rel[fid] = rp
			rel_to_id[rp] = fid
		}
	}

	// 2. Match seed file IDs strictly by `files.rel_path` (no symbol-target fallback).
	Queue_Item :: struct {
		fid:   i64,
		depth: int,
	}
	seed_ids := make(map[i64]struct{}, max(16, len(rel_paths) * 2), walloc)
	visited := make(map[i64]struct{}, max(64, len(rel_paths) * 4), walloc)
	queue := make([dynamic]Queue_Item, 0, max(32, len(rel_paths) * 2), walloc)

	for raw_rp in rel_paths {
		norm_rp, norm_ok := _normalize_rel_path(raw_rp, alloc)
		if !norm_ok {
			return nil, readonly_stale, .OOM
		}
		fid, found := rel_to_id[norm_rp]
		if len(norm_rp) > 0 {
			delete(norm_rp, alloc)
		}
		if !found {
			continue
		}
		if fid in visited {
			continue
		}
		seed_ids[fid] = {}
		visited[fid] = {}
		if _, a_err := append(&queue, Queue_Item{fid = fid, depth = 0}); a_err != .None {
			return nil, readonly_stale, .OOM
		}
	}

	if len(queue) == 0 {
		return nil, readonly_stale, .None
	}

	// 3. Build reverse file adjacency (`dst_file_id -> []src_file_id`) in one query.
	rev_adj := make(map[i64][dynamic]i64, 64, walloc)
	{
		stmt, _, rc := sqlite.prepare(
			db,
			"SELECT DISTINCT src_file_id, dst_file_id FROM edges WHERE dst_file_id IS NOT NULL;",
		)
		if rc != .OK {
			return nil, readonly_stale, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for {
			s_rc := sqlite.step(&stmt)
			if s_rc == .DONE {
				break
			}
			if s_rc != .ROW {
				return nil, readonly_stale, .DB_Error
			}
			sfid := sqlite.column_int64(&stmt, 0)
			dfid := sqlite.column_int64(&stmt, 1)
			_, list_ptr, ins, m_err := map_entry(&rev_adj, dfid)
			if m_err != .None || list_ptr == nil {
				return nil, readonly_stale, .OOM
			}
			if ins {
				list_ptr^ = make([dynamic]i64, 0, 4, walloc)
			}
			if _, a_err := append(list_ptr, sfid); a_err != .None {
				return nil, readonly_stale, .OOM
			}
		}
	}

	// 4. Multi-source cycle-safe BFS up to `depth_limit`.
	out_rels, out_err := make([dynamic]string, 0, 16, alloc)
	if out_err != .None {
		return nil, readonly_stale, .OOM
	}
	ok_ret := false
	defer if !ok_ret {
		for s in out_rels {
			delete(s, alloc)
		}
		delete(out_rels)
	}

	head := 0
	for head < len(queue) {
		cur := queue[head]
		head += 1
		if cur.depth >= depth_limit {
			continue
		}
		srcs, has_srcs := rev_adj[cur.fid]
		if !has_srcs {
			continue
		}
		for sfid in srcs {
			if sfid in visited {
				continue
			}
			visited[sfid] = {}
			if _, q_err := append(&queue, Queue_Item{fid = sfid, depth = cur.depth + 1}); q_err != .None {
				return nil, readonly_stale, .OOM
			}
			if sfid in seed_ids {
				continue
			}
			if rel, has_rel := id_to_rel[sfid]; has_rel && len(rel) > 0 {
				cloned, c_err := strings.clone(rel, alloc)
				if c_err != .None {
					return nil, readonly_stale, .OOM
				}
				if _, a_err := append(&out_rels, cloned); a_err != .None {
					delete(cloned, alloc)
					return nil, readonly_stale, .OOM
				}
			}
		}
	}

	if len(out_rels) > 1 {
		slice.sort(out_rels[:])
	}

	ok_ret = true
	return out_rels[:], readonly_stale, .None
}
