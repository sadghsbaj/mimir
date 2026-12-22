#+vet explicit-allocators
package mimir_map

import "core:c"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import sqlite "mimir_sqlite:."
import workspace "../workspace"

// =============================================================================
// 1. Overview (`mimir map [path]`)
// =============================================================================

@(require_results)
run_overview :: proc(
	w: io.Writer,
	opts: Map_Options,
	ov: Overview_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	limit := ov.limit if ov.limit > 0 else DEFAULT_OVERVIEW_LIMIT

	path_prefix, p_ok := _normalize_rel_path(ov.path, alloc)
	if !p_ok {
		return .OOM
	}
	defer if len(path_prefix) > 0 {
		delete(path_prefix, alloc)
	}
	like_pat, lp_ok := _make_path_prefix_like(path_prefix, alloc)
	if !lp_ok {
		return .OOM
	}
	defer if len(like_pat) > 0 {
		delete(like_pat, alloc)
	}
	has_filter := len(path_prefix) > 0 || len(ov.lang) > 0
	lang_filter := ov.lang
	depth_limit := ov.depth

	// Summary counts (filtered by path prefix AND language).
	total_files := _count_filtered_files(db, has_filter, path_prefix, like_pat, lang_filter)
	total_symbols := _count_filtered_join(db, "SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.kind != 'module'", has_filter, path_prefix, like_pat, lang_filter)
	total_edges := _count_filtered_join(db, "SELECT COUNT(*) FROM edges e JOIN files f ON f.id = e.src_file_id WHERE 1=1", has_filter, path_prefix, like_pat, lang_filter)
	total_refs := _count_filtered_join(db, "SELECT COUNT(*) FROM refs r JOIN files f ON f.id = r.src_file_id WHERE 1=1", has_filter, path_prefix, like_pat, lang_filter)

	if ov.format == .Json {
		_ = fmt.wprintf(
			w,
			`{{"type":"summary","files":%d,"symbols":%d,"edges":%d,"refs":%d,"generation":%d,"fast_path":%s}}` + "\n",
			total_files, total_symbols, total_edges, total_refs, sess.sync_res.generation,
			"true" if sess.sync_res.fast_path else "false",
		)
	} else {
		_ = fmt.wprintf(w, "summary: files=%d symbols=%d edges=%d refs=%d gen=%d\n",
			total_files, total_symbols, total_edges, total_refs, sess.sync_res.generation)
	}

	// Directories summary (filtered by path, language, and depth BEFORE `LIMIT ?`).
	{
		sql := `SELECT dir_path, COUNT(*) AS cnt, COALESCE(SUM(line_count), 0) AS lines
			FROM files
			WHERE (? = '' OR rel_path = ? OR rel_path LIKE ? ESCAPE '\')
			  AND (? = '' OR language = ?)
			  AND (? <= 0 OR (CASE WHEN dir_path IN ('', '.') THEN 1 ELSE (LENGTH(dir_path) - LENGTH(REPLACE(dir_path, '/', '')) + 1) END) <= ?)
			GROUP BY dir_path ORDER BY cnt DESC, dir_path ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			_ = sqlite.bind_text(&stmt, 1, path_prefix)
			_ = sqlite.bind_text(&stmt, 2, path_prefix)
			_ = sqlite.bind_text(&stmt, 3, like_pat)
			_ = sqlite.bind_text(&stmt, 4, lang_filter)
			_ = sqlite.bind_text(&stmt, 5, lang_filter)
			_ = sqlite.bind_int64(&stmt, 6, i64(depth_limit))
			_ = sqlite.bind_int64(&stmt, 7, i64(depth_limit))
			_ = sqlite.bind_int64(&stmt, 8, i64(limit))
			printed_hdr := false
			for sqlite.step(&stmt) == .ROW {
				d := sqlite.column_text(&stmt, 0)
				cnt := sqlite.column_int64(&stmt, 1)
				lns := sqlite.column_int64(&stmt, 2)
				if ov.format == .Json {
					_, _ = io.write_string(w, `{"type":"dir","path":`)
					_ = _write_json_string(w, d)
					_ = fmt.wprintf(w, `,"files":%d,"lines":%d}` + "\n", cnt, lns)
				} else {
					if !printed_hdr {
						_, _ = io.write_string(w, "dirs:\n")
						printed_hdr = true
					}
					_ = fmt.wprintf(w, "  %s (%d files, %d lines)\n", d, cnt, lns)
				}
			}
		}
	}

	// Entry points.
	{
		sql := `SELECT rel_path, language, is_test FROM files
			WHERE is_entry = 1
			  AND (? = '' OR rel_path = ? OR rel_path LIKE ? ESCAPE '\')
			  AND (? = '' OR language = ?)
			ORDER BY is_test ASC, rel_path ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			_ = sqlite.bind_text(&stmt, 1, path_prefix)
			_ = sqlite.bind_text(&stmt, 2, path_prefix)
			_ = sqlite.bind_text(&stmt, 3, like_pat)
			_ = sqlite.bind_text(&stmt, 4, lang_filter)
			_ = sqlite.bind_text(&stmt, 5, lang_filter)
			_ = sqlite.bind_int64(&stmt, 6, i64(limit))
			printed_hdr := false
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				lang := sqlite.column_text(&stmt, 1)
				is_t := sqlite.column_int64(&stmt, 2) != 0
				if ov.format == .Json {
					_, _ = io.write_string(w, `{"type":"entry","path":`)
					_ = _write_json_string(w, rp)
					_, _ = io.write_string(w, `,"language":`)
					_ = _write_json_string(w, lang)
					_ = fmt.wprintf(w, `,"is_test":%s}` + "\n", "true" if is_t else "false")
				} else {
					if !printed_hdr {
						_, _ = io.write_string(w, "entries:\n")
						printed_hdr = true
					}
					tag := " [test]" if is_t else ""
					_ = fmt.wprintf(w, "  %s (%s)%s\n", rp, lang, tag)
				}
			}
		}
	}

	// Architectural hubs (in-degree / out-degree via GROUP BY aggregates, M15).
	{
		sql := `WITH
				in_deg_t AS (
					SELECT dst_file_id AS fid, COUNT(DISTINCT src_file_id) AS cnt
					FROM edges WHERE dst_file_id IS NOT NULL
					GROUP BY dst_file_id
				),
				out_deg_t AS (
					SELECT src_file_id AS fid, COUNT(DISTINCT dst_file_id) AS cnt
					FROM edges WHERE dst_file_id IS NOT NULL
					GROUP BY src_file_id
				)
			SELECT f.rel_path, COALESCE(i.cnt, 0) AS in_deg, COALESCE(o.cnt, 0) AS out_deg
			FROM files f
			LEFT JOIN in_deg_t i ON i.fid = f.id
			LEFT JOIN out_deg_t o ON o.fid = f.id
			WHERE (i.cnt IS NOT NULL OR o.cnt IS NOT NULL)
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			  AND (? = '' OR f.language = ?)
			ORDER BY in_deg DESC, out_deg DESC, f.rel_path ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			_ = sqlite.bind_text(&stmt, 1, path_prefix)
			_ = sqlite.bind_text(&stmt, 2, path_prefix)
			_ = sqlite.bind_text(&stmt, 3, like_pat)
			_ = sqlite.bind_text(&stmt, 4, lang_filter)
			_ = sqlite.bind_text(&stmt, 5, lang_filter)
			_ = sqlite.bind_int64(&stmt, 6, i64(limit))
			printed_hdr := false
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				in_d := sqlite.column_int64(&stmt, 1)
				out_d := sqlite.column_int64(&stmt, 2)
				if in_d == 0 && out_d == 0 {
					continue
				}
				if ov.format == .Json {
					_, _ = io.write_string(w, `{"type":"hub","path":`)
					_ = _write_json_string(w, rp)
					_ = fmt.wprintf(w, `,"in_degree":%d,"out_degree":%d}` + "\n", in_d, out_d)
				} else {
					if !printed_hdr {
						_, _ = io.write_string(w, "hubs:\n")
						printed_hdr = true
					}
					_ = fmt.wprintf(w, "  %s (in=%d out=%d)\n", rp, in_d, out_d)
				}
			}
		}
	}

	// Top exported symbols (ranked by incoming exact ref count via GROUP BY aggregate, M15).
	{
		sql := `WITH ref_counts AS (
				SELECT dst_symbol_id AS sid, COUNT(*) AS cnt
				FROM refs
				WHERE dst_symbol_id IS NOT NULL AND confidence = 'exact'
				GROUP BY dst_symbol_id
			)
			SELECT f.rel_path, s.qualname, s.kind, s.start_line, COALESCE(rc.cnt, 0) AS ref_cnt
			FROM symbols s
			JOIN files f ON f.id = s.file_id
			LEFT JOIN ref_counts rc ON rc.sid = s.id
			WHERE s.export_name IS NOT NULL AND s.kind NOT IN ('reexport', 'export_alias')
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			  AND (? = '' OR f.language = ?)
			ORDER BY ref_cnt DESC, f.rel_path ASC, s.start_line ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			_ = sqlite.bind_text(&stmt, 1, path_prefix)
			_ = sqlite.bind_text(&stmt, 2, path_prefix)
			_ = sqlite.bind_text(&stmt, 3, like_pat)
			_ = sqlite.bind_text(&stmt, 4, lang_filter)
			_ = sqlite.bind_text(&stmt, 5, lang_filter)
			_ = sqlite.bind_int64(&stmt, 6, i64(limit))
			printed_hdr := false
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				qn := sqlite.column_text(&stmt, 1)
				k := sqlite.column_text(&stmt, 2)
				ln := sqlite.column_int64(&stmt, 3)
				rcnt := sqlite.column_int64(&stmt, 4)
				if ov.format == .Json {
					_, _ = io.write_string(w, `{"type":"export","path":`)
					_ = _write_json_string(w, rp)
					_, _ = io.write_string(w, `,"qualname":`)
					_ = _write_json_string(w, qn)
					_, _ = io.write_string(w, `,"kind":`)
					_ = _write_json_string(w, k)
					_ = fmt.wprintf(w, `,"line":%d,"refs":%d}` + "\n", ln, rcnt)
				} else {
					if !printed_hdr {
						_, _ = io.write_string(w, "exports:\n")
						printed_hdr = true
					}
					_ = fmt.wprintf(w, "  %s:%d %s %s (refs=%d)\n", rp, ln, k, qn, rcnt)
				}
			}
		}
	}

	if ov.format == .Json {
		_write_caveats_jsonl(w, sess.sync_res.caveats)
	} else {
		_write_caveats_compact(w, sess.sync_res.caveats)
	}
	return .None
}

// =============================================================================
// 2. Outline (`mimir map outline <file|dir>`)
// =============================================================================

@(require_results)
run_outline :: proc(
	w: io.Writer,
	opts: Map_Options,
	out_opts: Outline_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	limit := out_opts.limit if out_opts.limit > 0 else DEFAULT_OUTLINE_LIMIT

	norm_target, ok := _normalize_rel_path(out_opts.target, alloc)
	if !ok {
		return .OOM
	}
	defer if len(norm_target) > 0 {
		delete(norm_target, alloc)
	}
	like_pat, lp_ok := _make_path_prefix_like(norm_target, alloc)
	if !lp_ok {
		return .OOM
	}
	defer if len(like_pat) > 0 {
		delete(like_pat, alloc)
	}

	// Non-rebuilding `include_locals = true` path: when DB was indexed without locals,
	// extract matched files on-the-fly in memory with zero DB mutation or rebuild!
	if out_opts.include_locals {
		db_locals_val, _ := _read_meta_i64(db, "include_locals")
		db_has_locals := db_locals_val != 0 || sess.opts.include_locals
		if !db_has_locals {
			return _run_outline_with_locals_in_memory(w, db, &sess.opts, out_opts, norm_target, like_pat, limit, alloc)
		}
	}

	stmt: sqlite.Stmt
	rc: sqlite.Result_Code
	if out_opts.depth > 0 {
		// True nesting depth via recursive CTE on `symbols.parent_id` BEFORE `LIMIT ?`
		// so CSS `.hero`, Markdown `1.2.3`, and top-level decls are all depth 1!
		sql := `WITH RECURSIVE sym_tree(id, depth) AS (
				SELECT s.id, 1
				FROM symbols s
				JOIN files f ON f.id = s.file_id
				WHERE s.kind != 'module'
				  AND (s.parent_id IS NULL OR EXISTS (SELECT 1 FROM symbols p WHERE p.id = s.parent_id AND p.kind = 'module'))
				  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
				UNION ALL
				SELECT c.id, t.depth + 1
				FROM symbols c
				JOIN sym_tree t ON c.parent_id = t.id
				WHERE t.depth < ?
			)
			SELECT f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
			FROM sym_tree t
			JOIN symbols s ON s.id = t.id
			JOIN files f ON f.id = s.file_id
			WHERE s.kind != 'module'
			  AND t.depth <= ?
			  AND (? = 0 OR s.export_name IS NOT NULL)
			  AND (? = '' OR s.kind = ?)
			ORDER BY f.rel_path ASC, s.start_line ASC, s.start_col ASC LIMIT ?;`
		stmt, _, rc = sqlite.prepare(db, sql)
		if rc != .OK {
			return .DB_Error
		}
		_ = sqlite.bind_text(&stmt, 1, norm_target)
		_ = sqlite.bind_text(&stmt, 2, norm_target)
		_ = sqlite.bind_text(&stmt, 3, like_pat)
		_ = sqlite.bind_int64(&stmt, 4, i64(out_opts.depth))
		_ = sqlite.bind_int64(&stmt, 5, i64(out_opts.depth))
		_ = sqlite.bind_int64(&stmt, 6, 1 if out_opts.exported_only else 0)
		_ = sqlite.bind_text(&stmt, 7, out_opts.kind)
		_ = sqlite.bind_text(&stmt, 8, out_opts.kind)
		_ = sqlite.bind_int64(&stmt, 9, i64(limit + 1))
	} else {
		sql := `SELECT f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE s.kind != 'module'
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			  AND (? = 0 OR s.export_name IS NOT NULL)
			  AND (? = '' OR s.kind = ?)
			ORDER BY f.rel_path ASC, s.start_line ASC, s.start_col ASC LIMIT ?;`
		stmt, _, rc = sqlite.prepare(db, sql)
		if rc != .OK {
			return .DB_Error
		}
		_ = sqlite.bind_text(&stmt, 1, norm_target)
		_ = sqlite.bind_text(&stmt, 2, norm_target)
		_ = sqlite.bind_text(&stmt, 3, like_pat)
		_ = sqlite.bind_int64(&stmt, 4, 1 if out_opts.exported_only else 0)
		_ = sqlite.bind_text(&stmt, 5, out_opts.kind)
		_ = sqlite.bind_text(&stmt, 6, out_opts.kind)
		_ = sqlite.bind_int64(&stmt, 7, i64(limit + 1))
	}
	defer _ = sqlite.finalize(&stmt)

	cur_file := ""
	owned_cur_file := ""
	defer if len(owned_cur_file) > 0 {
		delete(owned_cur_file, alloc)
	}

	count := 0
	truncated := false
	for sqlite.step(&stmt) == .ROW {
		if count >= limit {
			truncated = true
			break
		}
		rp := sqlite.column_text(&stmt, 0)
		qn := sqlite.column_text(&stmt, 1)
		k := sqlite.column_text(&stmt, 2)
		vis := sqlite.column_text(&stmt, 3)
		sl := sqlite.column_int64(&stmt, 4)
		el := sqlite.column_int64(&stmt, 5)
		sig := sqlite.column_text(&stmt, 6)
		doc := sqlite.column_text(&stmt, 7)
		count += 1
		_write_outline_row(w, out_opts.format, rp, qn, k, vis, sl, el, sig, doc, &cur_file, &owned_cur_file, alloc)
	}

	if count == 0 && len(norm_target) > 0 {
		// Verify whether target exists at all.
		if _count_filtered_files(db, true, norm_target, like_pat, "") == 0 {
			return .Not_Found
		}
	}
	if truncated {
		_write_truncated(w, out_opts.format, limit, true)
	}
	return .None
}

@(private = "file")
_write_outline_row :: proc(
	w: io.Writer,
	format: Output_Format,
	rp, qn, k, vis: string,
	sl, el: i64,
	sig, doc: string,
	cur_file: ^string,
	owned_cur_file: ^string,
	alloc: mem.Allocator,
) {
	if format == .Json {
		_, _ = io.write_string(w, `{"type":"symbol","path":`)
		_ = _write_json_string(w, rp)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, qn)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, k)
		_, _ = io.write_string(w, `,"visibility":`)
		_ = _write_json_string(w, vis)
		_ = fmt.wprintf(w, `,"start_line":%d,"end_line":%d,"signature":`, sl, el)
		_ = _write_json_string(w, sig)
		_, _ = io.write_string(w, `,"doc":`)
		_ = _write_json_string(w, doc)
		_, _ = io.write_string(w, "}\n")
	} else {
		if rp != cur_file^ {
			if len(owned_cur_file^) > 0 {
				delete(owned_cur_file^, alloc)
			}
			owned_cur_file^, _ = strings.clone(rp, alloc)
			cur_file^ = owned_cur_file^
			_ = fmt.wprintf(w, "%s:\n", rp)
		}
		if vis == k {
			_ = fmt.wprintf(w, "  L%d-L%d [%s] %s", sl, el, k, qn)
		} else {
			_ = fmt.wprintf(w, "  L%d-L%d [%s %s] %s", sl, el, vis, k, qn)
		}
		if len(sig) > 0 {
			_ = fmt.wprintf(w, " :: %s", sig)
		}
		if len(doc) > 0 {
			_ = fmt.wprintf(w, " // %s", doc)
		}
		_ = io.write_byte(w, '\n')
	}
}

@(private = "file", require_results)
_run_outline_with_locals_in_memory :: proc(
	w: io.Writer,
	db: ^sqlite.DB,
	eo: ^_Effective_Opts,
	out_opts: Outline_Options,
	norm_target: string,
	like_pat: string,
	limit: int,
	alloc: mem.Allocator,
) -> Map_Error {
	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	rel_paths := make([dynamic]string, 0, 16, walloc)
	{
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT rel_path FROM files WHERE (? = '' OR rel_path = ? OR rel_path LIKE ? ESCAPE '\') ORDER BY rel_path ASC;`,
		)
		if rc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, norm_target)
		_ = sqlite.bind_text(&stmt, 2, norm_target)
		_ = sqlite.bind_text(&stmt, 3, like_pat)
		for sqlite.step(&stmt) == .ROW {
			_, _ = append(&rel_paths, _clone_arena_str(&work, sqlite.column_text(&stmt, 0)))
		}
	}

	if len(rel_paths) == 0 {
		if len(norm_target) > 0 {
			return .Not_Found
		}
		return .None
	}

	file_out: arena.Arena
	if aerr := arena.init(&file_out, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&file_out)

	file_scratch: arena.Arena
	if serr := arena.init(&file_scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); serr != nil {
		return .OOM
	}
	defer arena.destroy(&file_scratch)

	cur_file := ""
	owned_cur_file := ""
	defer if len(owned_cur_file) > 0 {
		delete(owned_cur_file, alloc)
	}

	emitted := 0
	truncated := false
	for rel in rel_paths {
		if truncated {
			break
		}
		arena.reset(&file_out)
		arena.reset(&file_scratch)

		abs_path, perr := arena.alloc_concat(&file_scratch, eo.project_root, "/", rel)
		if perr != nil {
			continue
		}
		data, _, _, skip := _read_file_verified(abs_path, eo.max_file_size, alloc)
		if skip != .None {
			continue
		}
		fkind := workspace.classify_path(rel)
		idxr, has_idxr := find_indexer(fkind)
		if !has_idxr {
			delete(data, alloc)
			continue
		}
		ef := idxr.extract(&file_out, &file_scratch, abs_path, rel, string(data), fkind, true)
		delete(data, alloc)

		if len(ef.symbols) == 0 {
			continue
		}

		// Compute 1-based parent_idx nesting depth matching the SQL recursive CTE.
		fs_alloc := arena.allocator(&file_scratch)
		depths := make([]int, len(ef.symbols), fs_alloc)
		for _, si in ef.symbols {
			d := 1
			cur := ef.symbols[si].parent_idx
			for cur != INDEX_NONE && int(cur) < len(ef.symbols) && d < 64 {
				if ef.symbols[cur].kind == .Module {
					break
				}
				d += 1
				cur = ef.symbols[cur].parent_idx
			}
			depths[si] = d
		}

		Sym_Order :: struct {
			idx:        int,
			start_line: u32,
			start_col:  u32,
		}
		order := make([dynamic]Sym_Order, 0, len(ef.symbols), fs_alloc)
		for &sym, si in ef.symbols {
			if sym.kind == .Module {
				continue
			}
			_, _ = append(&order, Sym_Order{
				idx        = si,
				start_line = sym.start_line,
				start_col  = sym.start_col,
			})
		}
		if len(order) > 1 {
			slice.sort_by(order[:], proc(a, b: Sym_Order) -> bool {
				if a.start_line != b.start_line {
					return a.start_line < b.start_line
				}
				if a.start_col != b.start_col {
					return a.start_col < b.start_col
				}
				return a.idx < b.idx
			})
		}

		for ord in order {
			sym := &ef.symbols[ord.idx]
			if out_opts.depth > 0 && depths[ord.idx] > out_opts.depth {
				continue
			}
			if out_opts.exported_only && !(sym.has_export && len(sym.export_name) > 0) {
				continue
			}
			k_name := symbol_kind_name(sym.kind)
			if len(out_opts.kind) > 0 && k_name != out_opts.kind {
				continue
			}
			if emitted >= limit {
				truncated = true
				break
			}
			_write_outline_row(
				w,
				out_opts.format,
				rel,
				sym.qualname,
				k_name,
				visibility_name(sym.visibility),
				i64(sym.start_line),
				i64(sym.end_line),
				sym.signature,
				sym.doc,
				&cur_file,
				&owned_cur_file,
				alloc,
			)
			emitted += 1
		}
	}

	if truncated {
		_write_truncated(w, out_opts.format, limit, true)
	}
	return .None
}

// =============================================================================
// 3. Find (`mimir map find <query>`) — Ranked Exact -> Nocase -> Prefix -> FTS5 BM25
// =============================================================================

@(private = "file")
_Find_Hit :: struct {
	sym_id:     i64,
	rel_path:   string,
	qualname:   string,
	kind:       string,
	visibility: string,
	signature:  string,
	doc:        string,
	start_line: i64,
	end_line:   i64,
	tier:       string,
}

@(require_results)
run_find :: proc(
	w: io.Writer,
	opts: Map_Options,
	fopts: Find_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	limit := fopts.limit if fopts.limit > 0 else DEFAULT_FIND_LIMIT

	in_norm, in_ok := _normalize_rel_path(fopts.in_path, alloc)
	if !in_ok {
		return .OOM
	}
	defer if len(in_norm) > 0 {
		delete(in_norm, alloc)
	}
	in_like, il_ok := _make_path_prefix_like(in_norm, alloc)
	if !il_ok {
		return .OOM
	}
	defer if len(in_like) > 0 {
		delete(in_like, alloc)
	}

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	probe_limit := limit + 1
	seen := make(map[i64]struct{}, probe_limit + 16, walloc)
	hits := make([dynamic]_Find_Hit, 0, min(probe_limit, 64), walloc)

	// Tier 1: Exact name or qualname match.
	_collect_find_tier(
		db, &work, &seen, &hits, probe_limit, "exact",
		`SELECT s.id, f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
		FROM symbols s JOIN files f ON f.id = s.file_id
		WHERE s.kind != 'module' AND (s.name = ? OR s.qualname = ?)
		  AND (? = '' OR s.kind = ?)
		  AND (? = 0 OR s.export_name IS NOT NULL)
		  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
		ORDER BY f.rel_path ASC, s.start_line ASC LIMIT ?;`,
		fopts.query, fopts.query, fopts.kind, fopts.exported_only, in_norm, in_like,
	)

	if !fopts.exact && len(hits) < probe_limit {
		// Tier 2: Case-insensitive exact match.
		_collect_find_tier(
			db, &work, &seen, &hits, probe_limit, "nocase",
			`SELECT s.id, f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE s.kind != 'module' AND s.name = ? COLLATE NOCASE
			  AND (? = '' OR s.kind = ?)
			  AND (? = 0 OR s.export_name IS NOT NULL)
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			ORDER BY f.rel_path ASC, s.start_line ASC LIMIT ?;`,
			fopts.query, "", fopts.kind, fopts.exported_only, in_norm, in_like,
		)
	}

	if !fopts.exact && len(hits) < probe_limit {
		// Tier 3: Prefix match (`name COLLATE NOCASE LIKE 'escaped%' ESCAPE '\'`).
		esc_q := _escape_like_literal_arena(&work, fopts.query)
		prefix_pat, _ := arena.alloc_concat(&work, esc_q, "%")
		_collect_find_tier(
			db, &work, &seen, &hits, probe_limit, "prefix",
			`SELECT s.id, f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE s.kind != 'module' AND s.name COLLATE NOCASE LIKE ? ESCAPE '\'
			  AND (? = '' OR s.kind = ?)
			  AND (? = 0 OR s.export_name IS NOT NULL)
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			ORDER BY LENGTH(s.name) ASC, f.rel_path ASC, s.start_line ASC LIMIT ?;`,
			prefix_pat, "", fopts.kind, fopts.exported_only, in_norm, in_like,
		)
	}

	if !fopts.exact && len(hits) < probe_limit {
		// Tier 4: Safe FTS5 BM25 via `compile_fts5_query` (Red-Team B8!), falling back to escaped `LIKE`.
		fts_q, fts_ok := compile_fts5_query(fopts.query, alloc)
		defer if len(fts_q) > 0 {
			delete(fts_q, alloc)
		}
		if fts_ok {
			_collect_find_tier(
				db, &work, &seen, &hits, probe_limit, "fts",
				`SELECT s.id, f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
				FROM fts_symbols fts
				JOIN symbols s ON s.id = fts.rowid
				JOIN files f ON f.id = s.file_id
				WHERE fts.search_tokens MATCH ? AND s.kind != 'module'
				  AND (? = '' OR s.kind = ?)
				  AND (? = 0 OR s.export_name IS NOT NULL)
				  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
				ORDER BY bm25(fts_symbols) ASC, f.rel_path ASC, s.start_line ASC LIMIT ?;`,
				fts_q, "", fopts.kind, fopts.exported_only, in_norm, in_like,
			)
		} else if len(fopts.query) > 0 {
			esc_q := _escape_like_literal_arena(&work, fopts.query)
			like_q, _ := arena.alloc_concat(&work, "%", esc_q, "%")
			_collect_find_tier(
				db, &work, &seen, &hits, probe_limit, "like",
				`SELECT s.id, f.rel_path, s.qualname, s.kind, s.visibility, s.start_line, s.end_line, s.signature, s.doc
				FROM symbols s JOIN files f ON f.id = s.file_id
				WHERE s.kind != 'module' AND s.name COLLATE NOCASE LIKE ? ESCAPE '\'
				  AND (? = '' OR s.kind = ?)
				  AND (? = 0 OR s.export_name IS NOT NULL)
				  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
				ORDER BY f.rel_path ASC, s.start_line ASC LIMIT ?;`,
				like_q, "", fopts.kind, fopts.exported_only, in_norm, in_like,
			)
		}
	}

	truncated := len(hits) > limit
	emit_count := min(len(hits), limit)
	for i in 0 ..< emit_count {
		h := &hits[i]
		if fopts.format == .Json {
			_, _ = io.write_string(w, `{"type":"match","tier":`)
			_ = _write_json_string(w, h.tier)
			_, _ = io.write_string(w, `,"path":`)
			_ = _write_json_string(w, h.rel_path)
			_, _ = io.write_string(w, `,"qualname":`)
			_ = _write_json_string(w, h.qualname)
			_, _ = io.write_string(w, `,"kind":`)
			_ = _write_json_string(w, h.kind)
			_, _ = io.write_string(w, `,"visibility":`)
			_ = _write_json_string(w, h.visibility)
			_ = fmt.wprintf(w, `,"start_line":%d,"end_line":%d,"signature":`, h.start_line, h.end_line)
			_ = _write_json_string(w, h.signature)
			_, _ = io.write_string(w, `,"doc":`)
			_ = _write_json_string(w, h.doc)
			_, _ = io.write_string(w, "}\n")
		} else {
			if h.visibility == h.kind {
				_ = fmt.wprintf(w, "%s:%d [%s %s] %s", h.rel_path, h.start_line, h.tier, h.kind, h.qualname)
			} else {
				_ = fmt.wprintf(w, "%s:%d [%s %s %s] %s", h.rel_path, h.start_line, h.tier, h.visibility, h.kind, h.qualname)
			}
			if len(h.signature) > 0 {
				_ = fmt.wprintf(w, " :: %s", h.signature)
			}
			_ = io.write_byte(w, '\n')
		}
	}
	if truncated {
		_write_truncated(w, fopts.format, limit, false)
	}

	return .None
}

@(private = "file")
_collect_find_tier :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	seen: ^map[i64]struct{},
	hits: ^[dynamic]_Find_Hit,
	limit: int,
	tier: string,
	sql: string,
	q1: string,
	q2: string,
	kind_filter: string,
	exported_only: bool,
	in_norm: string,
	in_like: string,
) {
	if len(hits^) >= limit {
		return
	}
	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return
	}
	defer _ = sqlite.finalize(&stmt)

	idx := 1
	_ = sqlite.bind_text(&stmt, idx, q1); idx += 1
	if len(q2) > 0 || tier == "exact" {
		_ = sqlite.bind_text(&stmt, idx, q2); idx += 1
	}
	_ = sqlite.bind_text(&stmt, idx, kind_filter); idx += 1
	_ = sqlite.bind_text(&stmt, idx, kind_filter); idx += 1
	_ = sqlite.bind_int64(&stmt, idx, 1 if exported_only else 0); idx += 1
	_ = sqlite.bind_text(&stmt, idx, in_norm); idx += 1
	_ = sqlite.bind_text(&stmt, idx, in_norm); idx += 1
	_ = sqlite.bind_text(&stmt, idx, in_like); idx += 1
	_ = sqlite.bind_int64(&stmt, idx, i64(limit + len(seen^)))

	for len(hits^) < limit && sqlite.step(&stmt) == .ROW {
		sid := sqlite.column_int64(&stmt, 0)
		if sid in seen^ {
			continue
		}
		seen^[sid] = {}
		_, _ = append(hits, _Find_Hit{
			sym_id     = sid,
			rel_path   = _clone_arena_str(work, sqlite.column_text(&stmt, 1)),
			qualname   = _clone_arena_str(work, sqlite.column_text(&stmt, 2)),
			kind       = _clone_arena_str(work, sqlite.column_text(&stmt, 3)),
			visibility = _clone_arena_str(work, sqlite.column_text(&stmt, 4)),
			start_line = sqlite.column_int64(&stmt, 5),
			end_line   = sqlite.column_int64(&stmt, 6),
			signature  = _clone_arena_str(work, sqlite.column_text(&stmt, 7)),
			doc        = _clone_arena_str(work, sqlite.column_text(&stmt, 8)),
			tier       = tier,
		})
	}
}

// =============================================================================
// Target Resolution (`file:line[:col]`, `file#qualname`, bare `symbol` + disambiguation)
// =============================================================================

@(private = "package")
_Resolved_Symbol :: struct {
	id:                  i64,
	canonical_symbol_id: i64,
	file_id:             i64,
	rel_path:            string,
	name:                string,
	qualname:            string,
	kind:                string,
	start_line:          i64,
}

@(private = "package", require_results)
_resolve_symbol_target :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	raw_target: string,
	alloc: mem.Allocator,
) -> (sym: _Resolved_Symbol, candidates: []_Resolved_Symbol, err: Map_Error) {
	if len(raw_target) == 0 {
		return {}, nil, .Not_Found
	}
	walloc := arena.allocator(work)

	// Form 1: `file#qualname` (skip JS private field targets like `Class.#secret` where `#` follows `.`)
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && raw_target[hash_idx - 1] != '.' && hash_idx + 1 < len(raw_target) {
		f_raw := raw_target[:hash_idx]
		q_raw := raw_target[hash_idx + 1:]
		f_norm, ok := _normalize_rel_path(f_raw, alloc)
		if !ok {
			return {}, nil, .OOM
		}
		defer if len(f_norm) > 0 {
			delete(f_norm, alloc)
		}
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.rel_path = ? AND (s.qualname = ? OR s.name = ?)
			ORDER BY (s.qualname = ?) DESC, s.start_line ASC;`,
		)
		if rc != .OK {
			return {}, nil, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, f_norm)
		_ = sqlite.bind_text(&stmt, 2, q_raw)
		_ = sqlite.bind_text(&stmt, 3, q_raw)
		_ = sqlite.bind_text(&stmt, 4, q_raw)
		cands := _read_resolved_symbols(&stmt, work, walloc)
		if len(cands) == 0 {
			return {}, nil, .Not_Found
		}
		return _follow_canonical_symbol(db, work, cands[0]), nil, .None
	}

	// Form 2: `file:line` or `file:line:col`
	if file_part, line_num, col_num, has_loc := _parse_file_line_col(raw_target); has_loc {
		f_norm, ok := _normalize_rel_path(file_part, alloc)
		if !ok {
			return {}, nil, .OOM
		}
		defer if len(f_norm) > 0 {
			delete(f_norm, alloc)
		}
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.rel_path = ? AND s.kind != 'module'
			  AND s.start_line <= ? AND s.end_line >= ?
			  AND (? = 0 OR s.start_line < ? OR s.start_col <= ?)
			  AND (? = 0 OR s.end_line > ? OR (s.end_line = ? AND s.end_col >= ?))
			ORDER BY (s.end_line - s.start_line) ASC, (s.byte_end - s.byte_start) ASC LIMIT 1;`,
		)
		if rc != .OK {
			return {}, nil, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, f_norm)
		_ = sqlite.bind_int64(&stmt, 2, line_num)
		_ = sqlite.bind_int64(&stmt, 3, line_num)
		_ = sqlite.bind_int64(&stmt, 4, col_num)
		_ = sqlite.bind_int64(&stmt, 5, line_num)
		_ = sqlite.bind_int64(&stmt, 6, col_num)
		_ = sqlite.bind_int64(&stmt, 7, col_num)
		_ = sqlite.bind_int64(&stmt, 8, line_num)
		_ = sqlite.bind_int64(&stmt, 9, line_num)
		_ = sqlite.bind_int64(&stmt, 10, col_num)
		cands := _read_resolved_symbols(&stmt, work, walloc)
		if len(cands) == 0 {
			return {}, nil, .Not_Found
		}
		return _follow_canonical_symbol(db, work, cands[0]), nil, .None
	}

	// Form 3: Bare `symbol` (prefer non-reexport/non-alias exact qualname/name match; disambiguate if >1!).
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id
		WHERE s.kind NOT IN ('module', 'reexport', 'export_alias') AND (s.qualname = ? OR s.name = ?)
		ORDER BY (s.qualname = ?) DESC, (s.export_name IS NOT NULL) DESC, f.rel_path ASC, s.start_line ASC LIMIT 16;`,
	)
	if rc != .OK {
		return {}, nil, .DB_Error
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, raw_target)
	_ = sqlite.bind_text(&stmt, 2, raw_target)
	_ = sqlite.bind_text(&stmt, 3, raw_target)

	cands := _read_resolved_symbols(&stmt, work, walloc)
	if len(cands) == 0 {
		// Fallback: allow resolving an `export_alias` or `reexport` name to its canonical target.
		astmt, _, arc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE s.kind IN ('export_alias', 'reexport') AND (s.qualname = ? OR s.name = ?)
			ORDER BY (s.kind = 'export_alias') DESC, f.rel_path ASC, s.start_line ASC LIMIT 16;`,
		)
		if arc != .OK {
			return {}, nil, .DB_Error
		}
		defer _ = sqlite.finalize(&astmt)
		_ = sqlite.bind_text(&astmt, 1, raw_target)
		_ = sqlite.bind_text(&astmt, 2, raw_target)
		acands := _read_resolved_symbols(&astmt, work, walloc)
		if len(acands) == 0 {
			return {}, nil, .Not_Found
		}
		if len(acands) == 1 {
			return _follow_canonical_symbol(db, work, acands[0]), nil, .None
		}
		return {}, acands, .Ambiguous_Target
	}
	if len(cands) == 1 {
		return cands[0], nil, .None
	}
	// If exactly one matches exact qualname while others only matched bare name, pick it!
	exact_qual_cnt := 0
	exact_qual_idx := 0
	for c, i in cands {
		if c.qualname == raw_target {
			exact_qual_cnt += 1
			exact_qual_idx = i
		}
	}
	if exact_qual_cnt == 1 {
		return cands[exact_qual_idx], nil, .None
	}
	return {}, cands, .Ambiguous_Target
}

@(private = "file", require_results)
_follow_canonical_symbol :: proc(db: ^sqlite.DB, work: ^arena.Arena, sym: _Resolved_Symbol) -> _Resolved_Symbol {
	if sym.canonical_symbol_id <= 0 {
		return sym
	}
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.id = ?;`,
	)
	if rc != .OK {
		return sym
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, sym.canonical_symbol_id)
	if sqlite.step(&stmt) == .ROW {
		return _Resolved_Symbol{
			id                  = sqlite.column_int64(&stmt, 0),
			canonical_symbol_id = sqlite.column_int64(&stmt, 1),
			file_id             = sqlite.column_int64(&stmt, 2),
			rel_path            = _clone_arena_str(work, sqlite.column_text(&stmt, 3)),
			name                = _clone_arena_str(work, sqlite.column_text(&stmt, 4)),
			qualname            = _clone_arena_str(work, sqlite.column_text(&stmt, 5)),
			kind                = _clone_arena_str(work, sqlite.column_text(&stmt, 6)),
			start_line          = sqlite.column_int64(&stmt, 7),
		}
	}
	return sym
}

@(private = "file", require_results)
_read_resolved_symbols :: proc(stmt: ^sqlite.Stmt, work: ^arena.Arena, alloc: mem.Allocator) -> []_Resolved_Symbol {
	out := make([dynamic]_Resolved_Symbol, 0, 8, alloc)
	for sqlite.step(stmt) == .ROW {
		_, _ = append(&out, _Resolved_Symbol{
			id                  = sqlite.column_int64(stmt, 0),
			canonical_symbol_id = sqlite.column_int64(stmt, 1),
			file_id             = sqlite.column_int64(stmt, 2),
			rel_path            = _clone_arena_str(work, sqlite.column_text(stmt, 3)),
			name                = _clone_arena_str(work, sqlite.column_text(stmt, 4)),
			qualname            = _clone_arena_str(work, sqlite.column_text(stmt, 5)),
			kind                = _clone_arena_str(work, sqlite.column_text(stmt, 6)),
			start_line          = sqlite.column_int64(stmt, 7),
		})
	}
	return out[:]
}

@(private = "file", require_results)
_parse_file_line_col :: proc "contextless" (raw: string) -> (file_part: string, line: i64, col: i64, ok: bool) {
	last_colon := -1
	prev_colon := -1
	for i := len(raw) - 1; i >= 0; i -= 1 {
		if raw[i] == ':' {
			if last_colon < 0 {
				last_colon = i
			} else {
				prev_colon = i
				break
			}
		}
	}
	if last_colon <= 0 || last_colon + 1 >= len(raw) {
		return "", 0, 0, false
	}
	v1, ok1 := _parse_pos_i64(raw[last_colon + 1:])
	if !ok1 {
		return "", 0, 0, false
	}
	if prev_colon > 0 && prev_colon + 1 < last_colon {
		if v0, ok0 := _parse_pos_i64(raw[prev_colon + 1:last_colon]); ok0 {
			return raw[:prev_colon], v0, v1, true
		}
	}
	return raw[:last_colon], v1, 0, true
}

@(private = "file", require_results)
_parse_pos_i64 :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := i64(0)
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + i64(ch - '0')
		if val > 1_000_000_000 {
			return 0, false
		}
	}
	return val, val > 0
}

@(private = "package")
_write_ambiguous_candidates :: proc(w: io.Writer, cands: []_Resolved_Symbol, format: Output_Format) {
	if format == .Json {
		for c in cands {
			_, _ = io.write_string(w, `{"type":"disambiguate","target":`)
			// Emit JSON-escaped `path#qualname` for copy-pasteable disambiguation (Red-Team B6!).
			_ = io.write_byte(w, '"')
			_ = _write_json_string_content(w, c.rel_path)
			_ = io.write_byte(w, '#')
			_ = _write_json_string_content(w, c.qualname)
			_, _ = io.write_string(w, `","kind":`)
			_ = _write_json_string(w, c.kind)
			_ = fmt.wprintf(w, `,"line":%d}` + "\n", c.start_line)
		}
	} else {
		_, _ = io.write_string(w, "ambiguous target; specify one of:\n")
		for c in cands {
			_ = fmt.wprintf(w, "  %s#%s (%s L%d)\n", c.rel_path, c.qualname, c.kind, c.start_line)
		}
	}
}

// =============================================================================
// 4. Refs (`mimir map refs <target>`)
// =============================================================================

@(require_results)
run_refs :: proc(
	w: io.Writer,
	opts: Map_Options,
	ropts: Refs_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	limit := ropts.limit if ropts.limit > 0 else DEFAULT_REFS_LIMIT

	in_norm, in_ok := _normalize_rel_path(ropts.in_path, alloc)
	if !in_ok {
		return .OOM
	}
	defer if len(in_norm) > 0 {
		delete(in_norm, alloc)
	}
	in_like, il_ok := _make_path_prefix_like(in_norm, alloc)
	if !il_ok {
		return .OOM
	}
	defer if len(in_like) > 0 {
		delete(in_like, alloc)
	}

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)

	target_sym, cands, res_err := _resolve_symbol_target(db, &work, ropts.target, alloc)
	if res_err == .Ambiguous_Target {
		_write_ambiguous_candidates(w, cands, ropts.format)
		return .Ambiguous_Target
	}
	if res_err != .None {
		return res_err
	}

	if ropts.format == .Json {
		_, _ = io.write_string(w, `{"type":"target","path":`)
		_ = _write_json_string(w, target_sym.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, target_sym.qualname)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, target_sym.kind)
		_ = fmt.wprintf(w, `,"line":%d}` + "\n", target_sym.start_line)
	} else {
		_ = fmt.wprintf(w, "target: %s:%d [%s] %s\n", target_sym.rel_path, target_sym.start_line, target_sym.kind, target_sym.qualname)
	}

	// Exact references (filtered by kind & path BEFORE `LIMIT ?`).
	truncated := false
	{
		sql := `SELECT f.rel_path, COALESCE(src.qualname, '<module>'), r.kind, r.line, r.col
			FROM refs r
			JOIN files f ON f.id = r.src_file_id
			LEFT JOIN symbols src ON src.id = r.src_symbol_id
			WHERE r.dst_symbol_id = ? AND r.confidence = 'exact'
			  AND (? = '' OR r.kind = ?)
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			ORDER BY f.rel_path ASC, r.line ASC, r.col ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, target_sym.id)
		_ = sqlite.bind_text(&stmt, 2, ropts.kind)
		_ = sqlite.bind_text(&stmt, 3, ropts.kind)
		_ = sqlite.bind_text(&stmt, 4, in_norm)
		_ = sqlite.bind_text(&stmt, 5, in_norm)
		_ = sqlite.bind_text(&stmt, 6, in_like)
		_ = sqlite.bind_int64(&stmt, 7, i64(limit + 1))
		printed_hdr := false
		emitted := 0
		for sqlite.step(&stmt) == .ROW {
			if emitted >= limit {
				truncated = true
				break
			}
			rp := sqlite.column_text(&stmt, 0)
			src_q := sqlite.column_text(&stmt, 1)
			rk := sqlite.column_text(&stmt, 2)
			ln := sqlite.column_int64(&stmt, 3)
			col := sqlite.column_int64(&stmt, 4)
			emitted += 1
			if ropts.format == .Json {
				_, _ = io.write_string(w, `{"type":"ref","confidence":"exact","path":`)
				_ = _write_json_string(w, rp)
				_, _ = io.write_string(w, `,"from":`)
				_ = _write_json_string(w, src_q)
				_, _ = io.write_string(w, `,"kind":`)
				_ = _write_json_string(w, rk)
				_ = fmt.wprintf(w, `,"line":%d,"col":%d}` + "\n", ln, col)
			} else {
				if !printed_hdr {
					_, _ = io.write_string(w, "exact:\n")
					printed_hdr = true
				}
				_ = fmt.wprintf(w, "  %s:%d:%d [%s] in %s\n", rp, ln, col, rk, src_q)
			}
		}
	}

	// Heuristic references (separated clearly from exact, filtered by kind & path BEFORE `LIMIT ?`).
	if ropts.include_heuristic {
		sql := `SELECT f.rel_path, COALESCE(src.qualname, '<module>'), r.kind, r.line, r.col
			FROM refs r
			JOIN files f ON f.id = r.src_file_id
			LEFT JOIN symbols src ON src.id = r.src_symbol_id
			WHERE r.confidence = 'heuristic' AND r.target_name = ?
			  AND (? = '' OR r.kind = ?)
			  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
			ORDER BY f.rel_path ASC, r.line ASC, r.col ASC LIMIT ?;`
		stmt, _, rc := sqlite.prepare(db, sql)
		if rc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, target_sym.name)
		_ = sqlite.bind_text(&stmt, 2, ropts.kind)
		_ = sqlite.bind_text(&stmt, 3, ropts.kind)
		_ = sqlite.bind_text(&stmt, 4, in_norm)
		_ = sqlite.bind_text(&stmt, 5, in_norm)
		_ = sqlite.bind_text(&stmt, 6, in_like)
		_ = sqlite.bind_int64(&stmt, 7, i64(limit + 1))
		printed_hdr := false
		emitted := 0
		for sqlite.step(&stmt) == .ROW {
			if emitted >= limit {
				truncated = true
				break
			}
			rp := sqlite.column_text(&stmt, 0)
			src_q := sqlite.column_text(&stmt, 1)
			rk := sqlite.column_text(&stmt, 2)
			ln := sqlite.column_int64(&stmt, 3)
			col := sqlite.column_int64(&stmt, 4)
			emitted += 1
			if ropts.format == .Json {
				_, _ = io.write_string(w, `{"type":"ref","confidence":"heuristic","path":`)
				_ = _write_json_string(w, rp)
				_, _ = io.write_string(w, `,"from":`)
				_ = _write_json_string(w, src_q)
				_, _ = io.write_string(w, `,"kind":`)
				_ = _write_json_string(w, rk)
				_ = fmt.wprintf(w, `,"line":%d,"col":%d}` + "\n", ln, col)
			} else {
				if !printed_hdr {
					_, _ = io.write_string(w, "heuristic:\n")
					printed_hdr = true
				}
				_ = fmt.wprintf(w, "  %s:%d:%d [%s] in %s\n", rp, ln, col, rk, src_q)
			}
		}
	}

	if truncated {
		_write_truncated(w, ropts.format, limit, false)
	}
	if ropts.format == .Json {
		_write_caveats_jsonl(w, sess.sync_res.caveats)
	} else {
		_write_caveats_compact(w, sess.sync_res.caveats)
	}
	return .None
}

// =============================================================================
// 5. Callers (`mimir map callers <target>`) — Cycle-Safe BFS in Odin
// =============================================================================

@(require_results)
run_callers :: proc(
	w: io.Writer,
	opts: Map_Options,
	copts: Callers_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	max_depth := clamp(copts.depth if copts.depth > 0 else 2, 1, 10)
	limit := copts.limit if copts.limit > 0 else DEFAULT_CALLERS_LIMIT

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	target_sym, cands, res_err := _resolve_symbol_target(db, &work, copts.target, alloc)
	if res_err == .Ambiguous_Target {
		_write_ambiguous_candidates(w, cands, copts.format)
		return .Ambiguous_Target
	}
	if res_err != .None {
		return res_err
	}

	if copts.format == .Json {
		_, _ = io.write_string(w, `{"type":"target","path":`)
		_ = _write_json_string(w, target_sym.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, target_sym.qualname)
		_ = fmt.wprintf(w, `,"direction":"%s","max_depth":%d}` + "\n",
			"in" if copts.direction == .In else "out", max_depth)
	} else {
		_ = fmt.wprintf(w, "callers (%s, depth<=%d) for %s:%d %s:\n",
			"in" if copts.direction == .In else "out", max_depth, target_sym.rel_path, target_sym.start_line, target_sym.qualname)
	}

	BFS_Node :: struct {
		sym_id:     i64,
		name:       string,
		qualname:   string,
		rel_path:   string,
		kind:       string,
		ref_kind:   string,
		confidence: string,
		line:       i64,
		depth:      int,
	}

	visited := make(map[i64]struct{}, 64, walloc)
	visited[target_sym.id] = {}
	queue := make([dynamic]BFS_Node, 0, 64, walloc)
	_, _ = append(&queue, BFS_Node{
		sym_id   = target_sym.id,
		name     = target_sym.name,
		qualname = target_sym.qualname,
		rel_path = target_sym.rel_path,
		kind     = target_sym.kind,
		line     = target_sym.start_line,
		depth    = 0,
	})

	sql_in_exact := `SELECT DISTINCT s.id, s.name, s.qualname, f.rel_path, s.kind, r.kind, r.confidence, r.line
		FROM refs r
		JOIN symbols s ON s.id = r.src_symbol_id
		JOIN files f ON f.id = s.file_id
		WHERE r.dst_symbol_id = ? AND r.confidence = 'exact'
		ORDER BY f.rel_path ASC, r.line ASC;`

	sql_in_heur := `SELECT DISTINCT s.id, s.name, s.qualname, f.rel_path, s.kind, r.kind, r.confidence, r.line
		FROM refs r
		JOIN symbols s ON s.id = r.src_symbol_id
		JOIN files f ON f.id = s.file_id
		WHERE r.confidence = 'heuristic' AND r.target_name = ?
		ORDER BY f.rel_path ASC, r.line ASC;`

	sql_out_exact := `SELECT DISTINCT s.id, s.name, s.qualname, f.rel_path, s.kind, r.kind, r.confidence, s.start_line
		FROM refs r
		JOIN symbols s ON s.id = r.dst_symbol_id
		JOIN files f ON f.id = s.file_id
		WHERE r.src_symbol_id = ? AND r.dst_symbol_id IS NOT NULL AND r.confidence = 'exact'
		ORDER BY f.rel_path ASC, s.start_line ASC;`

	stmt_primary, _, prc := sqlite.prepare(db, sql_in_exact if copts.direction == .In else sql_out_exact)
	if prc != .OK {
		return .DB_Error
	}
	defer _ = sqlite.finalize(&stmt_primary)

	stmt_heur: sqlite.Stmt
	has_heur_stmt := false
	if copts.direction == .In && copts.include_heuristic {
		hrc: sqlite.Result_Code
		stmt_heur, _, hrc = sqlite.prepare(db, sql_in_heur)
		has_heur_stmt = hrc == .OK
	}
	defer if has_heur_stmt {
		_ = sqlite.finalize(&stmt_heur)
	}

	emitted := 0
	truncated := false
	head := 0
	for head < len(queue) && !truncated {
		cur := queue[head]
		head += 1
		if cur.depth >= max_depth {
			continue
		}

		_ = sqlite.reset(&stmt_primary)
		_ = sqlite.bind_int64(&stmt_primary, 1, cur.sym_id)
		for sqlite.step(&stmt_primary) == .ROW {
			nid := sqlite.column_int64(&stmt_primary, 0)
			if nid in visited {
				continue
			}
			if emitted >= limit {
				truncated = true
				break
			}
			visited[nid] = {}
			node := BFS_Node{
				sym_id     = nid,
				name       = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 1)),
				qualname   = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 2)),
				rel_path   = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 3)),
				kind       = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 4)),
				ref_kind   = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 5)),
				confidence = _clone_arena_str(&work, sqlite.column_text(&stmt_primary, 6)),
				line       = sqlite.column_int64(&stmt_primary, 7),
				depth      = cur.depth + 1,
			}
			_, _ = append(&queue, node)
			_write_caller_node(w, &node, copts.format)
			emitted += 1
		}

		if truncated {
			break
		}

		if has_heur_stmt {
			_ = sqlite.reset(&stmt_heur)
			_ = sqlite.bind_text(&stmt_heur, 1, cur.name)
			for sqlite.step(&stmt_heur) == .ROW {
				nid := sqlite.column_int64(&stmt_heur, 0)
				if nid in visited {
					continue
				}
				if emitted >= limit {
					truncated = true
					break
				}
				visited[nid] = {}
				node := BFS_Node{
					sym_id     = nid,
					name       = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 1)),
					qualname   = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 2)),
					rel_path   = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 3)),
					kind       = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 4)),
					ref_kind   = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 5)),
					confidence = _clone_arena_str(&work, sqlite.column_text(&stmt_heur, 6)),
					line       = sqlite.column_int64(&stmt_heur, 7),
					depth      = cur.depth + 1,
				}
				_, _ = append(&queue, node)
				_write_caller_node(w, &node, copts.format)
				emitted += 1
			}
		}
	}

	if truncated {
		_write_truncated(w, copts.format, limit, false)
	}
	if copts.format == .Json {
		_write_caveats_jsonl(w, sess.sync_res.caveats)
	} else {
		_write_caveats_compact(w, sess.sync_res.caveats)
	}
	return .None
}

@(private = "file")
_write_caller_node :: proc(w: io.Writer, node: ^$T, format: Output_Format) {
	if format == .Json {
		_, _ = io.write_string(w, `{"type":"caller","path":`)
		_ = _write_json_string(w, node.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, node.qualname)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, node.kind)
		_, _ = io.write_string(w, `,"ref_kind":`)
		_ = _write_json_string(w, node.ref_kind)
		_, _ = io.write_string(w, `,"confidence":`)
		_ = _write_json_string(w, node.confidence)
		_ = fmt.wprintf(w, `,"line":%d,"depth":%d}` + "\n", node.line, node.depth)
	} else {
		_ = fmt.wprintf(w, "  [d=%d %s %s] %s:%d %s (%s)\n",
			node.depth, node.confidence, node.ref_kind, node.rel_path, node.line, node.qualname, node.kind)
	}
}

// =============================================================================
// 6. Impact (`mimir map impact <file|symbol>`) — Cycle-Safe BFS in Odin
// =============================================================================

@(require_results)
run_impact :: proc(
	w: io.Writer,
	opts: Map_Options,
	iopts: Impact_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	max_depth := clamp(iopts.depth if iopts.depth > 0 else 10, 1, 32)
	limit := iopts.limit if iopts.limit > 0 else DEFAULT_IMPACT_LIMIT

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	// Try resolving as a file path first; if not a file, resolve as a symbol target!
	seed_file_id := i64(0)
	seed_label := ""
	seed_kind := "file"

	norm_file, nf_ok := _normalize_rel_path(iopts.target, alloc)
	if !nf_ok {
		return .OOM
	}
	defer if len(norm_file) > 0 {
		delete(norm_file, alloc)
	}

	if len(norm_file) > 0 {
		fstmt, _, frc := sqlite.prepare(db, "SELECT id, rel_path FROM files WHERE rel_path = ?;")
		if frc != .OK {
			return .DB_Error
		}
		_ = sqlite.bind_text(&fstmt, 1, norm_file)
		step_rc := sqlite.step(&fstmt)
		if step_rc == .ROW {
			seed_file_id = sqlite.column_int64(&fstmt, 0)
			seed_label = _clone_arena_str(&work, sqlite.column_text(&fstmt, 1))
		} else if step_rc != .DONE {
			_ = sqlite.finalize(&fstmt)
			return .DB_Error
		}
		_ = sqlite.finalize(&fstmt)
	}

	if seed_file_id == 0 {
		sym, cands, sym_err := _resolve_symbol_target(db, &work, iopts.target, alloc)
		if sym_err == .Ambiguous_Target {
			_write_ambiguous_candidates(w, cands, iopts.format)
			return .Ambiguous_Target
		}
		if sym_err != .None {
			return sym_err
		}
		seed_file_id = sym.file_id
		seed_kind = "symbol"
		seed_label, _ = arena.alloc_concat(&work, sym.rel_path, "#", sym.qualname)
	}

	// Build file metadata + reverse file adjacency in RAM for fast, cycle-safe BFS.
	File_Meta :: struct {
		id:       i64,
		rel_path: string,
		is_entry: bool,
		is_test:  bool,
	}
	meta_by_id := make(map[i64]File_Meta, 64, walloc)
	{
		stmt, _, rc := sqlite.prepare(db, "SELECT id, rel_path, is_entry, is_test FROM files;")
		if rc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for {
			s_rc := sqlite.step(&stmt)
			if s_rc == .DONE {
				break
			}
			if s_rc != .ROW {
				return .DB_Error
			}
			fid := sqlite.column_int64(&stmt, 0)
			meta_by_id[fid] = File_Meta{
				id       = fid,
				rel_path = _clone_arena_str(&work, sqlite.column_text(&stmt, 1)),
				is_entry = sqlite.column_int64(&stmt, 2) != 0,
				is_test  = sqlite.column_int64(&stmt, 3) != 0,
			}
		}
	}

	rev_adj := make(map[i64][dynamic]i64, 64, walloc)
	{
		edge_sql := "SELECT DISTINCT src_file_id, dst_file_id FROM edges WHERE dst_file_id IS NOT NULL;"
		if iopts.runtime_only {
			edge_sql = "SELECT DISTINCT src_file_id, dst_file_id FROM edges WHERE dst_file_id IS NOT NULL AND is_type_only = 0 AND kind != 'import_type';"
		}
		stmt, _, rc := sqlite.prepare(db, edge_sql)
		if rc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for {
			s_rc := sqlite.step(&stmt)
			if s_rc == .DONE {
				break
			}
			if s_rc != .ROW {
				return .DB_Error
			}
			sfid := sqlite.column_int64(&stmt, 0)
			dfid := sqlite.column_int64(&stmt, 1)
			_, list_ptr, ins, _ := map_entry(&rev_adj, dfid)
			if list_ptr != nil {
				if ins {
					list_ptr^ = make([dynamic]i64, 0, 4, walloc)
				}
				_, _ = append(list_ptr, sfid)
			}
		}
	}

	Impact_Item :: struct {
		rel_path: string,
		depth:    int,
		is_entry: bool,
		is_test:  bool,
	}

	visited := make(map[i64]struct{}, 64, walloc)
	visited[seed_file_id] = {}
	Queue_Item :: struct {
		fid:   i64,
		depth: int,
	}
	queue := make([dynamic]Queue_Item, 0, 64, walloc)
	_, _ = append(&queue, Queue_Item{fid = seed_file_id, depth = 0})

	direct := make([dynamic]Impact_Item, 0, 16, walloc)
	transitive := make([dynamic]Impact_Item, 0, 32, walloc)
	entries := make([dynamic]string, 0, 16, walloc)
	tests := make([dynamic]string, 0, 16, walloc)

	if sm, has_sm := meta_by_id[seed_file_id]; has_sm {
		if sm.is_test {
			_, _ = append(&tests, sm.rel_path)
		} else if sm.is_entry {
			_, _ = append(&entries, sm.rel_path)
		}
	}

	head := 0
	for head < len(queue) {
		cur := queue[head]
		head += 1
		if cur.depth >= max_depth {
			continue
		}
		if srcs, ok := rev_adj[cur.fid]; ok {
			for sfid in srcs {
				if sfid in visited {
					continue
				}
				visited[sfid] = {}
				d := cur.depth + 1
				_, _ = append(&queue, Queue_Item{fid = sfid, depth = d})
				if fm, has_fm := meta_by_id[sfid]; has_fm {
					item := Impact_Item{
						rel_path = fm.rel_path,
						depth    = d,
						is_entry = fm.is_entry,
						is_test  = fm.is_test,
					}
					if d == 1 {
						_, _ = append(&direct, item)
					} else {
						_, _ = append(&transitive, item)
					}
					if fm.is_test {
						_, _ = append(&tests, fm.rel_path)
					} else if fm.is_entry {
						_, _ = append(&entries, fm.rel_path)
					}
				}
			}
		}
	}

	slice.sort_by(direct[:], proc(a, b: Impact_Item) -> bool { return a.rel_path < b.rel_path })
	slice.sort_by(transitive[:], proc(a, b: Impact_Item) -> bool {
		if a.depth != b.depth {
			return a.depth < b.depth
		}
		return a.rel_path < b.rel_path
	})
	slice.sort(entries[:])
	slice.sort(tests[:])

	truncated := len(direct) + len(transitive) > limit
	if iopts.format == .Json {
		_, _ = io.write_string(w, `{"type":"impact_target","kind":`)
		_ = _write_json_string(w, seed_kind)
		_, _ = io.write_string(w, `,"target":`)
		_ = _write_json_string(w, seed_label)
		_ = fmt.wprintf(w, `,"direct_count":%d,"transitive_count":%d,"affected_entries":%d,"affected_tests":%d}` + "\n",
			len(direct), len(transitive), len(entries), len(tests))
		shown := 0
		for &it in direct {
			if shown >= limit {
				break
			}
			_write_impact_item_json(w, "direct", &it)
			shown += 1
		}
		for &it in transitive {
			if shown >= limit {
				break
			}
			_write_impact_item_json(w, "transitive", &it)
			shown += 1
		}
		for ep in entries {
			_, _ = io.write_string(w, `{"type":"affected_entry","path":`)
			_ = _write_json_string(w, ep)
			_, _ = io.write_string(w, "}\n")
		}
		for tp in tests {
			_, _ = io.write_string(w, `{"type":"affected_test","path":`)
			_ = _write_json_string(w, tp)
			_, _ = io.write_string(w, "}\n")
		}
		if truncated {
			_write_truncated(w, iopts.format, limit, false)
		}
		_write_caveats_jsonl(w, sess.sync_res.caveats)
	} else {
		_ = fmt.wprintf(w, "impact (%s): %s (direct=%d transitive=%d entries=%d tests=%d)\n",
			seed_kind, seed_label, len(direct), len(transitive), len(entries), len(tests))
		shown := 0
		if len(direct) > 0 && shown < limit {
			_, _ = io.write_string(w, "direct:\n")
			for &it in direct {
				if shown >= limit {
					break
				}
				_ = fmt.wprintf(w, "  %s\n", it.rel_path)
				shown += 1
			}
		}
		if len(transitive) > 0 && shown < limit {
			_, _ = io.write_string(w, "transitive:\n")
			for &it in transitive {
				if shown >= limit {
					break
				}
				_ = fmt.wprintf(w, "  [d=%d] %s\n", it.depth, it.rel_path)
				shown += 1
			}
		}
		if len(entries) > 0 {
			_, _ = io.write_string(w, "affected_entries:\n")
			for ep in entries {
				_ = fmt.wprintf(w, "  %s\n", ep)
			}
		}
		if len(tests) > 0 {
			_, _ = io.write_string(w, "affected_tests:\n")
			for tp in tests {
				_ = fmt.wprintf(w, "  %s\n", tp)
			}
		}
		if truncated {
			_write_truncated(w, iopts.format, limit, false)
		}
		_write_caveats_compact(w, sess.sync_res.caveats)
	}

	return .None
}

@(private = "file")
_write_impact_item_json :: proc(w: io.Writer, kind: string, it: ^$T) {
	_, _ = io.write_string(w, `{"type":`)
	_ = _write_json_string(w, kind)
	_, _ = io.write_string(w, `,"path":`)
	_ = _write_json_string(w, it.rel_path)
	_ = fmt.wprintf(w, `,"depth":%d,"is_entry":%s,"is_test":%s}` + "\n",
		it.depth, "true" if it.is_entry else "false", "true" if it.is_test else "false")
}

// =============================================================================
// 7. Sandboxed Read-Only SQL (`mimir map sql "<SELECT ...>"`)
// =============================================================================

@(private = "file")
_Sql_Deadline_Ctx :: struct {
	start:      time.Tick,
	timeout_ms: i64,
	timed_out:  bool,
}

@(private = "file")
_sql_progress_cb :: proc "c" (user_data: rawptr) -> c.int {
	if user_data == nil {
		return 0
	}
	ctx := (^_Sql_Deadline_Ctx)(user_data)
	elapsed := time.duration_milliseconds(time.tick_since(ctx.start))
	if i64(elapsed) >= ctx.timeout_ms {
		ctx.timed_out = true
		return 1
	}
	return 0
}

// Checks that `tail` after the first prepared SQL statement contains ONLY ASCII whitespace
// and optional SQL comments (`-- ...` or `/* ... */`). Any trailing statement is rejected!
@(private = "file", require_results)
_sql_tail_is_empty :: proc "contextless" (tail: string) -> bool {
	i := 0
	n := len(tail)
	for i < n {
		ch := tail[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i += 1
			continue
		}
		if ch == '-' && i + 1 < n && tail[i + 1] == '-' {
			i += 2
			for i < n && tail[i] != '\n' {
				i += 1
			}
			continue
		}
		if ch == '/' && i + 1 < n && tail[i + 1] == '*' {
			i += 2
			closed := false
			for i + 1 < n {
				if tail[i] == '*' && tail[i + 1] == '/' {
					i += 2
					closed = true
					break
				}
				i += 1
			}
			if !closed {
				return false
			}
			continue
		}
		return false
	}
	return true
}

@(require_results)
run_sql :: proc(
	w: io.Writer,
	opts: Map_Options,
	sopts: Sql_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	if len(strings.trim_space(sopts.query)) == 0 {
		return .SQL_Error
	}

	// Sync index first (holds LOCK_SH cleanly while we open our dedicated hardened RO handle).
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	// Open a dedicated read-only connection so hardening limits/authorizer never leak to other handles.
	sql_db, open_rc, _ := _open_readonly_with_fallback(sess.opts.db_path, false, alloc)
	if open_rc != .OK {
		return .DB_Error
	}
	defer _ = sqlite.close(&sql_db)

	timeout_ms := sopts.timeout_ms if sopts.timeout_ms > 0 else DEFAULT_SQL_TIMEOUT_MS
	limit := sopts.limit if sopts.limit > 0 else DEFAULT_SQL_LIMIT

	deadline_ctx := _Sql_Deadline_Ctx{
		start      = time.tick_now(),
		timeout_ms = i64(timeout_ms),
	}

	h_rc := sqlite.harden_readonly_sql_connection(
		&sql_db,
		sqlite.default_readonly_authorizer,
		nil,
		_sql_progress_cb,
		&deadline_ctx,
		1000,
	)
	if h_rc != .OK {
		return .DB_Error
	}

	stmt, tail, p_rc := sqlite.prepare(&sql_db, sopts.query)
	if p_rc != .OK {
		if sqlite.primary_result_code(p_rc) == .AUTH {
			return .SQL_Denied
		}
		return .SQL_Error
	}
	defer _ = sqlite.finalize(&stmt)

	if stmt.raw == nil {
		return .SQL_Error
	}
	// Single-statement enforcement: reject `; DROP ...` or any trailing second SQL statement!
	if !_sql_tail_is_empty(tail) {
		return .SQL_Denied
	}

	col_cnt := sqlite.column_count(&stmt)
	if sopts.format != .Json && col_cnt > 0 {
		for ci in 0 ..< col_cnt {
			if ci > 0 {
				_ = io.write_byte(w, '\t')
			}
			_write_tsv_cell(w, sqlite.column_name(&stmt, ci))
		}
		_ = io.write_byte(w, '\n')
	}

	rows := 0
	truncated := false
	for {
		s_rc := sqlite.step(&stmt)
		if s_rc == .DONE {
			break
		}
		if s_rc != .ROW {
			if deadline_ctx.timed_out || sqlite.primary_result_code(s_rc) == .INTERRUPT {
				return .SQL_Timeout
			}
			if sqlite.primary_result_code(s_rc) == .AUTH {
				return .SQL_Denied
			}
			return .SQL_Error
		}
		if rows >= limit {
			truncated = true
			break
		}
		rows += 1

		if sopts.format == .Json {
			_ = io.write_byte(w, '{')
			for ci in 0 ..< col_cnt {
				if ci > 0 {
					_ = io.write_byte(w, ',')
				}
				_ = _write_json_string(w, sqlite.column_name(&stmt, ci))
				_ = io.write_byte(w, ':')
				switch sqlite.column_type(&stmt, ci) {
				case .Null:
					_, _ = io.write_string(w, "null")
				case .Integer:
					_ = fmt.wprintf(w, "%d", sqlite.column_int64(&stmt, ci))
				case .Float:
					_ = _write_json_f64(w, sqlite.column_double(&stmt, ci))
				case .Text:
					_ = _write_json_string(w, sqlite.column_text(&stmt, ci))
				case .Blob:
					_ = _write_json_blob_hex(w, sqlite.column_blob(&stmt, ci))
				}
			}
			_, _ = io.write_string(w, "}\n")
		} else {
			for ci in 0 ..< col_cnt {
				if ci > 0 {
					_ = io.write_byte(w, '\t')
				}
				switch sqlite.column_type(&stmt, ci) {
				case .Null:
					_, _ = io.write_string(w, "NULL")
				case .Integer:
					_ = fmt.wprintf(w, "%d", sqlite.column_int64(&stmt, ci))
				case .Float:
					_ = fmt.wprintf(w, "%g", sqlite.column_double(&stmt, ci))
				case .Text:
					_write_tsv_cell(w, sqlite.column_text(&stmt, ci))
				case .Blob:
					_write_tsv_blob_hex(w, sqlite.column_blob(&stmt, ci))
				}
			}
			_ = io.write_byte(w, '\n')
		}
	}

	if truncated {
		_write_truncated(w, sopts.format, limit, false)
	}
	return .None
}

// =============================================================================
// 8. Status (`mimir map status`) & 9. Rebuild (`mimir map rebuild`)
// =============================================================================

@(require_results)
run_status :: proc(
	w: io.Writer,
	opts: Map_Options,
	sopts: Status_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	st, err := status_workspace(opts, alloc)
	if err != .None {
		return err
	}
	if opts.no_sync {
		if !st.exists {
			return .Index_Missing
		}
		if !st.schema_ok {
			return .Schema_Invalid
		}
	}

	if sopts.format == .Json {
		_ = fmt.wprintf(
			w,
			`{{"type":"status","exists":%s,"schema_ok":%s,"stale":%s,"config_changed":%s,"manifests_changed":%s,"generation":%d,"files":%d,"symbols":%d,"edges":%d,"refs":%d,"added":%d,"modified":%d,"deleted":%d,"db_size_bytes":%d}}` + "\n",
			"true" if st.exists else "false",
			"true" if st.schema_ok else "false",
			"true" if st.stale else "false",
			"true" if st.config_changed else "false",
			"true" if st.manifests_changed else "false",
			st.generation,
			st.indexed_files,
			st.indexed_symbols,
			st.indexed_edges,
			st.indexed_refs,
			st.added_count,
			st.modified_count,
			st.deleted_count,
			st.db_size_bytes,
		)
		_write_caveats_jsonl(w, st.caveats)
	} else {
		state_str := "missing"
		if st.exists {
			state_str = "stale" if st.stale else "clean"
		}
		_ = fmt.wprintf(
			w,
			"status: %s gen=%d files=%d symbols=%d edges=%d refs=%d delta=+%d/~%d/-%d size=%dB\n",
			state_str, st.generation, st.indexed_files, st.indexed_symbols,
			st.indexed_edges, st.indexed_refs, st.added_count, st.modified_count,
			st.deleted_count, st.db_size_bytes,
		)
		_write_caveats_compact(w, st.caveats)
	}
	return .None
}

@(require_results)
run_rebuild :: proc(
	w: io.Writer,
	opts: Map_Options,
	ropts: Rebuild_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	res, err := rebuild_workspace(opts, alloc)
	if err != .None {
		return err
	}

	if ropts.format == .Json {
		_ = fmt.wprintf(
			w,
			`{{"type":"rebuild","files":%d,"generation":%d,"elapsed_ms":%d}}` + "\n",
			res.total_files, res.generation, res.elapsed_ms,
		)
		_write_caveats_jsonl(w, res.caveats)
	} else {
		_ = fmt.wprintf(
			w,
			"rebuilt: files=%d gen=%d elapsed=%dms\n",
			res.total_files, res.generation, res.elapsed_ms,
		)
		_write_caveats_compact(w, res.caveats)
	}
	return .None
}

// =============================================================================
// Query Internal Helpers
// =============================================================================

@(private = "file")
_write_truncated :: proc(w: io.Writer, format: Output_Format, limit: int, is_outline: bool) {
	if format == .Json {
		_ = fmt.wprintf(w, `{{"type":"truncated","limit":%d}}` + "\n", limit)
	} else if is_outline {
		_ = fmt.wprintf(w, "truncated: limit=%d (narrow path or pass --exported / --depth / --kind / --limit)\n", limit)
	} else {
		_ = fmt.wprintf(w, "truncated: limit=%d (pass --limit or narrow query)\n", limit)
	}
}

// Escapes `\`, `_`, and `%` for SQL `LIKE ... ESCAPE '\'` patterns (Red-Team M10).
@(private = "file", require_results)
_escape_like_literal_arena :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s) + 8, arena.allocator(a))
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '\\' || ch == '%' || ch == '_' {
			_ = strings.write_byte(&b, '\\')
		}
		_ = strings.write_byte(&b, ch)
	}
	return strings.to_string(b)
}

@(private = "file", require_results)
_make_path_prefix_like :: proc(norm_prefix: string, alloc: mem.Allocator) -> (string, bool) {
	if len(norm_prefix) == 0 {
		return "", true
	}
	extra := 0
	for i in 0 ..< len(norm_prefix) {
		ch := norm_prefix[i]
		if ch == '\\' || ch == '%' || ch == '_' {
			extra += 1
		}
	}
	buf, err := make([]u8, len(norm_prefix) + extra + 2, alloc)
	if err != .None {
		return "", false
	}
	w := 0
	for i in 0 ..< len(norm_prefix) {
		ch := norm_prefix[i]
		if ch == '\\' || ch == '%' || ch == '_' {
			buf[w] = '\\'
			w += 1
		}
		buf[w] = ch
		w += 1
	}
	buf[w] = '/'
	buf[w + 1] = '%'
	return string(buf), true
}

@(private = "file", require_results)
_count_filtered_files :: proc(
	db: ^sqlite.DB,
	has_filter: bool,
	prefix: string,
	like_pat: string,
	lang_filter: string,
) -> i64 {
	if !has_filter {
		return _query_count(db, "SELECT COUNT(*) FROM files;")
	}
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT COUNT(*) FROM files WHERE (? = '' OR rel_path = ? OR rel_path LIKE ? ESCAPE '\') AND (? = '' OR language = ?);`,
	)
	if rc != .OK {
		return 0
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, prefix)
	_ = sqlite.bind_text(&stmt, 2, prefix)
	_ = sqlite.bind_text(&stmt, 3, like_pat)
	_ = sqlite.bind_text(&stmt, 4, lang_filter)
	_ = sqlite.bind_text(&stmt, 5, lang_filter)
	if sqlite.step(&stmt) != .ROW {
		return 0
	}
	return sqlite.column_int64(&stmt, 0)
}

@(private = "file", require_results)
_count_filtered_join :: proc(
	db: ^sqlite.DB,
	base_sql: string,
	has_filter: bool,
	prefix: string,
	like_pat: string,
	lang_filter: string,
) -> i64 {
	if !has_filter {
		return _query_count(db, base_sql)
	}
	buf: [384]u8 = ---
	full := fmt.bprintf(
		buf[:],
		`%s AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\') AND (? = '' OR f.language = ?);`,
		base_sql,
	)
	stmt, _, rc := sqlite.prepare(db, full)
	if rc != .OK {
		return 0
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, prefix)
	_ = sqlite.bind_text(&stmt, 2, prefix)
	_ = sqlite.bind_text(&stmt, 3, like_pat)
	_ = sqlite.bind_text(&stmt, 4, lang_filter)
	_ = sqlite.bind_text(&stmt, 5, lang_filter)
	if sqlite.step(&stmt) != .ROW {
		return 0
	}
	return sqlite.column_int64(&stmt, 0)
}

// =============================================================================
// 10. Hotspots (`mimir map hotspots [path]`)
// =============================================================================

@(private = "file")
_Hotspot_Row :: struct {
	file:        string,
	qualname:    string,
	kind:        string,
	start_line:  i64,
	end_line:    i64,
	lines:       i64,
	cognitive:   i64,
	cyclomatic:  i64,
	max_nesting: i64,
	params:      i64,
	exact_refs:  i64,
	risk:        i64,
}

@(require_results)
run_hotspots :: proc(
	w: io.Writer,
	opts: Map_Options,
	hopts: Hotspots_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	if hopts.has_min_cognitive && hopts.min_cognitive < 0 {
		return .Invalid_Options
	}

	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db
	limit := hopts.limit if hopts.limit > 0 else DEFAULT_HOTSPOTS_LIMIT

	path_prefix, p_ok := _normalize_rel_path(hopts.path, alloc)
	if !p_ok {
		return .OOM
	}
	defer if len(path_prefix) > 0 {
		delete(path_prefix, alloc)
	}
	like_pat, lp_ok := _make_path_prefix_like(path_prefix, alloc)
	if !lp_ok {
		return .OOM
	}
	defer if len(like_pat) > 0 {
		delete(like_pat, alloc)
	}

	// Return `.Not_Found` only when an explicit `[path]` matches 0 indexed files.
	if len(path_prefix) > 0 {
		if _count_filtered_files(db, true, path_prefix, like_pat, "") == 0 {
			return .Not_Found
		}
	}

	eff_min_cog := 0
	if hopts.has_min_cognitive {
		eff_min_cog = hopts.min_cognitive
	} else if hopts.sort == .Risk || hopts.sort == .Cognitive {
		eff_min_cog = 1
	}

	sql: string
	switch hopts.sort {
	case .Risk:
		sql = `SELECT
				rel_path, qualname, kind, start_line, end_line, lines,
				cognitive_complexity, cyclomatic_complexity, max_nesting, param_count,
				exact_refs, (cognitive_complexity * (1 + exact_refs)) AS risk
			FROM (
				SELECT
					f.rel_path,
					s.qualname,
					s.kind,
					s.start_line,
					s.end_line,
					MAX(1, s.end_line - s.start_line + 1) AS lines,
					s.cognitive_complexity,
					s.cyclomatic_complexity,
					s.max_nesting,
					s.param_count,
					(SELECT COUNT(*) FROM refs r WHERE r.dst_symbol_id = s.id AND r.confidence = 'exact' AND r.kind != 'export_ref' AND (r.src_symbol_id IS NULL OR r.src_symbol_id != s.id)) AS exact_refs
				FROM symbols s
				JOIN files f ON f.id = s.file_id
				WHERE s.cyclomatic_complexity > 0
				  AND s.cognitive_complexity >= ?
				  AND (? = 1 OR f.is_test = 0)
				  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
				  AND (? = '' OR f.language = ?)
			)
			ORDER BY risk DESC, cognitive_complexity DESC, cyclomatic_complexity DESC, rel_path ASC, start_line ASC
			LIMIT ?;`
	case .Cognitive:
		sql = `SELECT
				rel_path, qualname, kind, start_line, end_line, lines,
				cognitive_complexity, cyclomatic_complexity, max_nesting, param_count,
				exact_refs, (cognitive_complexity * (1 + exact_refs)) AS risk
			FROM (
				SELECT
					f.rel_path,
					s.qualname,
					s.kind,
					s.start_line,
					s.end_line,
					MAX(1, s.end_line - s.start_line + 1) AS lines,
					s.cognitive_complexity,
					s.cyclomatic_complexity,
					s.max_nesting,
					s.param_count,
					(SELECT COUNT(*) FROM refs r WHERE r.dst_symbol_id = s.id AND r.confidence = 'exact' AND r.kind != 'export_ref' AND (r.src_symbol_id IS NULL OR r.src_symbol_id != s.id)) AS exact_refs
				FROM (
					SELECT s.id, s.file_id, s.qualname, s.kind, s.start_line, s.end_line,
					       s.cognitive_complexity, s.cyclomatic_complexity, s.max_nesting, s.param_count
					FROM symbols s
					JOIN files f ON f.id = s.file_id
					WHERE s.cyclomatic_complexity > 0
					  AND s.cognitive_complexity >= ?
					  AND (? = 1 OR f.is_test = 0)
					  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
					  AND (? = '' OR f.language = ?)
					ORDER BY s.cognitive_complexity DESC, s.cyclomatic_complexity DESC, s.max_nesting DESC, f.rel_path ASC, s.start_line ASC
					LIMIT ?
				) s
				JOIN files f ON f.id = s.file_id
			)
			ORDER BY cognitive_complexity DESC, cyclomatic_complexity DESC, max_nesting DESC, rel_path ASC, start_line ASC;`
	case .Cyclomatic:
		sql = `SELECT
				rel_path, qualname, kind, start_line, end_line, lines,
				cognitive_complexity, cyclomatic_complexity, max_nesting, param_count,
				exact_refs, (cognitive_complexity * (1 + exact_refs)) AS risk
			FROM (
				SELECT
					f.rel_path,
					s.qualname,
					s.kind,
					s.start_line,
					s.end_line,
					MAX(1, s.end_line - s.start_line + 1) AS lines,
					s.cognitive_complexity,
					s.cyclomatic_complexity,
					s.max_nesting,
					s.param_count,
					(SELECT COUNT(*) FROM refs r WHERE r.dst_symbol_id = s.id AND r.confidence = 'exact' AND r.kind != 'export_ref' AND (r.src_symbol_id IS NULL OR r.src_symbol_id != s.id)) AS exact_refs
				FROM (
					SELECT s.id, s.file_id, s.qualname, s.kind, s.start_line, s.end_line,
					       s.cognitive_complexity, s.cyclomatic_complexity, s.max_nesting, s.param_count
					FROM symbols s
					JOIN files f ON f.id = s.file_id
					WHERE s.cyclomatic_complexity > 0
					  AND s.cognitive_complexity >= ?
					  AND (? = 1 OR f.is_test = 0)
					  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
					  AND (? = '' OR f.language = ?)
					ORDER BY s.cyclomatic_complexity DESC, s.cognitive_complexity DESC, s.max_nesting DESC, f.rel_path ASC, s.start_line ASC
					LIMIT ?
				) s
				JOIN files f ON f.id = s.file_id
			)
			ORDER BY cyclomatic_complexity DESC, cognitive_complexity DESC, max_nesting DESC, rel_path ASC, start_line ASC;`
	case .Nesting:
		sql = `SELECT
				rel_path, qualname, kind, start_line, end_line, lines,
				cognitive_complexity, cyclomatic_complexity, max_nesting, param_count,
				exact_refs, (cognitive_complexity * (1 + exact_refs)) AS risk
			FROM (
				SELECT
					f.rel_path,
					s.qualname,
					s.kind,
					s.start_line,
					s.end_line,
					MAX(1, s.end_line - s.start_line + 1) AS lines,
					s.cognitive_complexity,
					s.cyclomatic_complexity,
					s.max_nesting,
					s.param_count,
					(SELECT COUNT(*) FROM refs r WHERE r.dst_symbol_id = s.id AND r.confidence = 'exact' AND r.kind != 'export_ref' AND (r.src_symbol_id IS NULL OR r.src_symbol_id != s.id)) AS exact_refs
				FROM (
					SELECT s.id, s.file_id, s.qualname, s.kind, s.start_line, s.end_line,
					       s.cognitive_complexity, s.cyclomatic_complexity, s.max_nesting, s.param_count
					FROM symbols s
					JOIN files f ON f.id = s.file_id
					WHERE s.cyclomatic_complexity > 0
					  AND s.cognitive_complexity >= ?
					  AND (? = 1 OR f.is_test = 0)
					  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
					  AND (? = '' OR f.language = ?)
					ORDER BY s.max_nesting DESC, s.cognitive_complexity DESC, s.cyclomatic_complexity DESC, f.rel_path ASC, s.start_line ASC
					LIMIT ?
				) s
				JOIN files f ON f.id = s.file_id
			)
			ORDER BY max_nesting DESC, cognitive_complexity DESC, cyclomatic_complexity DESC, rel_path ASC, start_line ASC;`
	case .Lines:
		sql = `SELECT
				rel_path, qualname, kind, start_line, end_line, lines,
				cognitive_complexity, cyclomatic_complexity, max_nesting, param_count,
				exact_refs, (cognitive_complexity * (1 + exact_refs)) AS risk
			FROM (
				SELECT
					f.rel_path,
					s.qualname,
					s.kind,
					s.start_line,
					s.end_line,
					MAX(1, s.end_line - s.start_line + 1) AS lines,
					s.cognitive_complexity,
					s.cyclomatic_complexity,
					s.max_nesting,
					s.param_count,
					(SELECT COUNT(*) FROM refs r WHERE r.dst_symbol_id = s.id AND r.confidence = 'exact' AND r.kind != 'export_ref' AND (r.src_symbol_id IS NULL OR r.src_symbol_id != s.id)) AS exact_refs
				FROM (
					SELECT s.id, s.file_id, s.qualname, s.kind, s.start_line, s.end_line,
					       s.cognitive_complexity, s.cyclomatic_complexity, s.max_nesting, s.param_count
					FROM symbols s
					JOIN files f ON f.id = s.file_id
					WHERE s.cyclomatic_complexity > 0
					  AND s.cognitive_complexity >= ?
					  AND (? = 1 OR f.is_test = 0)
					  AND (? = '' OR f.rel_path = ? OR f.rel_path LIKE ? ESCAPE '\')
					  AND (? = '' OR f.language = ?)
					ORDER BY MAX(1, s.end_line - s.start_line + 1) DESC, s.cognitive_complexity DESC, f.rel_path ASC, s.start_line ASC
					LIMIT ?
				) s
				JOIN files f ON f.id = s.file_id
			)
			ORDER BY lines DESC, cognitive_complexity DESC, rel_path ASC, start_line ASC;`
	}

	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return .DB_Error
	}
	defer _ = sqlite.finalize(&stmt)

	_ = sqlite.bind_int64(&stmt, 1, i64(eff_min_cog))
	_ = sqlite.bind_int64(&stmt, 2, 1 if hopts.include_tests else 0)
	_ = sqlite.bind_text(&stmt, 3, path_prefix)
	_ = sqlite.bind_text(&stmt, 4, path_prefix)
	_ = sqlite.bind_text(&stmt, 5, like_pat)
	_ = sqlite.bind_text(&stmt, 6, hopts.lang)
	_ = sqlite.bind_text(&stmt, 7, hopts.lang)
	_ = sqlite.bind_int64(&stmt, 8, i64(limit) + 1)

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	rows := make([dynamic]_Hotspot_Row, 0, min(limit, 64), walloc)
	truncated := false
	for {
		s_rc := sqlite.step(&stmt)
		if s_rc == .DONE {
			break
		}
		if s_rc != .ROW {
			return .DB_Error
		}
		if len(rows) >= limit {
			truncated = true
			break
		}
		_, _ = append(&rows, _Hotspot_Row{
			file        = _clone_arena_str(&work, sqlite.column_text(&stmt, 0)),
			qualname    = _clone_arena_str(&work, sqlite.column_text(&stmt, 1)),
			kind        = _clone_arena_str(&work, sqlite.column_text(&stmt, 2)),
			start_line  = sqlite.column_int64(&stmt, 3),
			end_line    = sqlite.column_int64(&stmt, 4),
			lines       = sqlite.column_int64(&stmt, 5),
			cognitive   = sqlite.column_int64(&stmt, 6),
			cyclomatic  = sqlite.column_int64(&stmt, 7),
			max_nesting = sqlite.column_int64(&stmt, 8),
			params      = sqlite.column_int64(&stmt, 9),
			exact_refs  = sqlite.column_int64(&stmt, 10),
			risk        = sqlite.column_int64(&stmt, 11),
		})
	}

	sort_str := hotspots_sort_name(hopts.sort)
	if hopts.format == .Json {
		for &r in rows {
			_, _ = io.write_string(w, `{"type":"hotspot","file":`)
			_ = _write_json_string(w, r.file)
			_, _ = io.write_string(w, `,"qualname":`)
			_ = _write_json_string(w, r.qualname)
			_, _ = io.write_string(w, `,"kind":`)
			_ = _write_json_string(w, r.kind)
			_ = fmt.wprintf(
				w,
				`,"start_line":%d,"end_line":%d,"lines":%d,"cognitive":%d,"cyclomatic":%d,"max_nesting":%d,"params":%d,"exact_refs":%d,"risk":%d}` + "\n",
				r.start_line, r.end_line, r.lines, r.cognitive, r.cyclomatic, r.max_nesting, r.params, r.exact_refs, r.risk,
			)
		}
		if truncated {
			_ = fmt.wprintf(w, `{{"type":"truncated","limit":%d}}` + "\n", limit)
		}
		_write_caveats_jsonl(w, sess.sync_res.caveats)
	} else {
		_ = fmt.wprintf(w, "hotspots: %d shown (sort=%s)\n", len(rows), sort_str)
		for &r in rows {
			_ = fmt.wprintf(
				w,
				"  risk=%d  cog=%d cyc=%d nest=%d params=%d refs=%d lines=%d  %s:%d-%d  %s (%s)\n",
				r.risk, r.cognitive, r.cyclomatic, r.max_nesting, r.params, r.exact_refs, r.lines,
				r.file, r.start_line, r.end_line, r.qualname, r.kind,
			)
		}
		if truncated {
			_ = fmt.wprintf(w, "truncated: limit=%d\n", limit)
		}
		_write_caveats_compact(w, sess.sync_res.caveats)
	}

	return .None
}
