#+vet explicit-allocators
package mimir_map

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import sqlite "mimir_sqlite:."

// Sensible per-item caps when `--budget` is unlimited (0).
@(private = "file")
_SHOW_CLASS_FULL_MAX_LINES :: 80

@(private = "file")
_SHOW_CLASS_FULL_MAX_BYTES :: 3200

@(private = "file")
_SHOW_TYPE_FULL_MAX_LINES :: 120

@(private = "file")
_SHOW_TYPE_FULL_MAX_BYTES :: 4800

// Max members emitted in a synthesized class outline before emitting an overflow marker.
@(private = "file")
_SHOW_CLASS_OUTLINE_MAX_MEMBERS :: 48

// Cap printed omitted names in compact truncation notices so the notice itself stays compact.
@(private = "file")
_SHOW_OMITTED_NAMES_CAP :: 8

@(private = "file")
_Show_Symbol :: struct {
	id:                    i64,
	file_id:               i64,
	rel_path:              string,
	name:                  string,
	qualname:              string,
	kind:                  string,
	visibility:            string,
	start_line:            i64,
	end_line:              i64,
	byte_start:            i64,
	byte_end:              i64,
	signature:             string,
	cognitive_complexity:  i64,
	cyclomatic_complexity: i64,
	max_nesting:           i64,
	param_count:           i64,
}

@(private = "file")
_Show_Type_Item :: struct {
	id:         i64,
	rel_path:   string,
	qualname:   string,
	kind:       string,
	visibility: string,
	start_line: i64,
	end_line:   i64,
	code:       string,
	is_outline: bool,
}

@(private = "file")
_Show_Callee_Item :: struct {
	id:        i64,
	rel_path:  string,
	qualname:  string,
	kind:      string,
	line:      i64,
	signature: string,
}

@(private = "file")
_Show_Caller_Item :: struct {
	rel_path: string,
	qualname: string,
	kind:     string,
	line:     i64,
}

@(private = "file")
_Show_File_Entry :: struct {
	text: string,
	skip: Skip_Reason,
}

@(private = "file")
_Omitted_Tracker :: struct {
	count:           int,
	unique_overflow: int,
	names:           [dynamic]string,
	seen_names:      map[string]struct{},
	seen_ids:        map[i64]struct{},
}

// =============================================================================
// Show (`mimir map show <target>`)
// =============================================================================

@(require_results)
run_show :: proc(
	w: io.Writer,
	opts: Map_Options,
	sopts: Show_Options,
	alloc: mem.Allocator,
) -> Map_Error {
	if sopts.budget < 0 {
		return .Invalid_Options
	}

	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return err
	}
	defer _session_close(&sess)

	db := &sess.db

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	resolved, cands, res_err := _resolve_symbol_target(db, &work, sopts.target, alloc)
	if res_err == .Ambiguous_Target {
		_write_ambiguous_candidates(w, cands, sopts.format)
		return .Ambiguous_Target
	}
	if res_err != .None {
		return res_err
	}

	target, target_ok := _load_show_symbol(db, &work, resolved.id)
	if !target_ok {
		return .Not_Found
	}

	// File read cache keyed by arena-owned `rel_path` (all file byte slices freed on return).
	file_cache, fc_err := make(map[string]_Show_File_Entry, 8, alloc)
	if fc_err != .None {
		return .OOM
	}
	defer {
		for _, entry in file_cache {
			if len(entry.text) > 0 {
				delete(entry.text, alloc)
			}
		}
		delete(file_cache)
	}

	target_src, target_skip := _show_read_file_cached(&file_cache, &sess.opts, target.rel_path, alloc)
	if target_skip != .None {
		if target_skip == .Not_Found {
			return .Not_Found
		}
		return .IO_Error
	}

	// Priority 1: Target exact bounded source block.
	raw_target_code, target_sl, target_el := _extract_symbol_source(
		target_src,
		target.byte_start,
		target.byte_end,
		target.start_line,
		target.end_line,
	)

	budget := sopts.budget
	used_tokens := 0
	target_truncated := false
	target_trunc_end_line := target_el
	target_code := raw_target_code

	if budget > 0 && _est_tokens(len(raw_target_code)) > budget {
		trimmed, kept_lines, was_trunc := _truncate_code_to_budget(raw_target_code, budget * 4, 0)
		target_code = trimmed
		target_truncated = was_trunc
		if kept_lines > 0 {
			target_trunc_end_line = target_sl + i64(kept_lines) - 1
		}
	}

	target_tokens := _est_tokens(len(target_code))
	used_tokens += target_tokens

	omitted := _Omitted_Tracker{
		names      = make([dynamic]string, 0, 8, walloc),
		seen_names = make(map[string]struct{}, 16, walloc),
		seen_ids   = make(map[i64]struct{}, 16, walloc),
	}

	emitted_type_ids := make(map[i64]struct{}, 16, walloc)
	emitted_types := make([dynamic]_Show_Type_Item, 0, 8, walloc)
	emitted_callees := make([dynamic]_Show_Callee_Item, 0, 8, walloc)
	emitted_callers := make([dynamic]_Show_Caller_Item, 0, 8, walloc)

	// Priority 2 & 3: Referenced Type Definitions + Direct Callee Signatures (`--with-types`).
	if sopts.with_types {
		type_cands, tc_ok := _query_referenced_types(db, &work, target.id)
		if !tc_ok {
			return .DB_Error
		}
		for &ct in type_cands {
			if target_truncated || (budget > 0 && used_tokens >= budget) {
				_record_omitted_sym(&omitted, ct.id, ct.qualname)
				continue
			}

			ct_src, ct_skip := _show_read_file_cached(&file_cache, &sess.opts, ct.rel_path, alloc)
			ct_code := ""
			ct_sl := ct.start_line
			ct_el := ct.end_line
			is_outline := false

			if ct_skip == .None && len(ct_src) > 0 {
				ct_code, ct_sl, ct_el = _extract_symbol_source(
					ct_src,
					ct.byte_start,
					ct.byte_end,
					ct.start_line,
					ct.end_line,
				)
			}
			if len(ct_code) == 0 {
				if len(ct.signature) == 0 {
					continue
				}
				ct_code = ct.signature
				is_outline = true
			}

			ct_lines := _count_code_lines(ct_code)
			code_to_emit := ct_code

			if ct.kind == "class" && !is_outline {
				full_tokens := _est_tokens(len(ct_code))
				exceeds_unlimited := budget == 0 && (ct_lines > _SHOW_CLASS_FULL_MAX_LINES || len(ct_code) > _SHOW_CLASS_FULL_MAX_BYTES)
				exceeds_budget := budget > 0 && (used_tokens + full_tokens > budget)
				if exceeds_unlimited || exceeds_budget {
					outline := _build_class_outline(db, &work, &ct, ct_code, ct_lines)
					outline_tokens := _est_tokens(len(outline))
					if budget > 0 && used_tokens + outline_tokens > budget {
						_record_omitted_sym(&omitted, ct.id, ct.qualname)
						continue
					}
					code_to_emit = outline
					is_outline = true
				}
			} else if !is_outline {
				full_tokens := _est_tokens(len(ct_code))
				if budget > 0 && used_tokens + full_tokens > budget {
					_record_omitted_sym(&omitted, ct.id, ct.qualname)
					continue
				}
				if budget == 0 && (ct_lines > _SHOW_TYPE_FULL_MAX_LINES || len(ct_code) > _SHOW_TYPE_FULL_MAX_BYTES) {
					trimmed, _, was_trunc := _truncate_code_to_budget(ct_code, _SHOW_TYPE_FULL_MAX_BYTES, _SHOW_TYPE_FULL_MAX_LINES)
					if was_trunc {
						code_to_emit = _append_unlimited_trunc_marker(&work, trimmed, ct_lines)
					} else {
						code_to_emit = trimmed
					}
				}
			} else {
				sig_tokens := _est_tokens(len(code_to_emit))
				if budget > 0 && used_tokens + sig_tokens > budget {
					_record_omitted_sym(&omitted, ct.id, ct.qualname)
					continue
				}
			}

			used_tokens += _est_tokens(len(code_to_emit))
			emitted_type_ids[ct.id] = {}
			_, _ = append(&emitted_types, _Show_Type_Item{
				id         = ct.id,
				rel_path   = ct.rel_path,
				qualname   = ct.qualname,
				kind       = ct.kind,
				visibility = ct.visibility,
				start_line = ct_sl,
				end_line   = ct_el,
				code       = code_to_emit,
				is_outline = is_outline,
			})
		}

		// Priority 3: Direct callee signatures.
		// Skip any symbol already emitted OR omitted in Priority 2 (strict Priority 2 > Priority 3 ordering).
		callee_cands, cc_ok := _query_direct_callees(db, &work, target.id)
		if !cc_ok {
			return .DB_Error
		}
		for &cc in callee_cands {
			if cc.id in emitted_type_ids || cc.id in omitted.seen_ids {
				continue
			}
			line_bytes := _estimate_callee_line_bytes(&cc)
			item_tokens := _est_tokens(line_bytes)
			if target_truncated || (budget > 0 && used_tokens + item_tokens > budget) {
				_record_omitted_sym(&omitted, cc.id, cc.qualname)
				continue
			}
			used_tokens += item_tokens
			_, _ = append(&emitted_callees, cc)
		}
	}

	// Priority 4: Direct Exact Callers (`--with-callers`).
	if sopts.with_callers {
		caller_cands, cr_ok := _query_direct_callers(db, &work, target.id)
		if !cr_ok {
			return .DB_Error
		}
		for &cr in caller_cands {
			line_bytes := _estimate_caller_line_bytes(&cr)
			item_tokens := _est_tokens(line_bytes)
			if target_truncated || (budget > 0 && used_tokens + item_tokens > budget) {
				_record_omitted_caller(&omitted, cr.qualname)
				continue
			}
			used_tokens += item_tokens
			_, _ = append(&emitted_callers, cr)
		}
	}

	// Emit formatted output.
	if sopts.format == .Json {
		_write_show_jsonl(
			w,
			&target,
			target_sl,
			target_el,
			target_code,
			target_tokens,
			emitted_types[:],
			emitted_callees[:],
			emitted_callers[:],
			budget,
			used_tokens,
			target_truncated,
			omitted.count,
			sess.sync_res.caveats,
		)
	} else {
		_write_show_compact(
			w,
			&target,
			target_sl,
			target_el,
			target_code,
			emitted_types[:],
			emitted_callees[:],
			emitted_callers[:],
			budget,
			target_truncated,
			target_trunc_end_line,
			&omitted,
			sess.sync_res.caveats,
		)
	}

	return .None
}

// =============================================================================
// Internal Helpers: Queries
// =============================================================================

@(private = "file", require_results)
_load_show_symbol :: proc(db: ^sqlite.DB, work: ^arena.Arena, sym_id: i64) -> (_Show_Symbol, bool) {
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.visibility,
		        s.start_line, s.end_line, s.byte_start, s.byte_end, s.signature,
		        s.cognitive_complexity, s.cyclomatic_complexity, s.max_nesting, s.param_count
		FROM symbols s
		JOIN files f ON f.id = s.file_id
		WHERE s.id = ?;`,
	)
	if rc != .OK {
		return {}, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, sym_id)
	if sqlite.step(&stmt) != .ROW {
		return {}, false
	}
	return _Show_Symbol{
		id                    = sqlite.column_int64(&stmt, 0),
		file_id               = sqlite.column_int64(&stmt, 1),
		rel_path              = _clone_arena_str(work, sqlite.column_text(&stmt, 2)),
		name                  = _clone_arena_str(work, sqlite.column_text(&stmt, 3)),
		qualname              = _clone_arena_str(work, sqlite.column_text(&stmt, 4)),
		kind                  = _clone_arena_str(work, sqlite.column_text(&stmt, 5)),
		visibility            = _clone_arena_str(work, sqlite.column_text(&stmt, 6)),
		start_line            = sqlite.column_int64(&stmt, 7),
		end_line              = sqlite.column_int64(&stmt, 8),
		byte_start            = sqlite.column_int64(&stmt, 9),
		byte_end              = sqlite.column_int64(&stmt, 10),
		signature             = _clone_arena_str(work, sqlite.column_text(&stmt, 11)),
		cognitive_complexity  = sqlite.column_int64(&stmt, 12),
		cyclomatic_complexity = sqlite.column_int64(&stmt, 13),
		max_nesting           = sqlite.column_int64(&stmt, 14),
		param_count           = sqlite.column_int64(&stmt, 15),
	}, true
}

@(private = "file", require_results)
_query_referenced_types :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	target_id: i64,
) -> ([]_Show_Symbol, bool) {
	walloc := arena.allocator(work)
	sql := `WITH RECURSIVE target_scope(id, d) AS (
			SELECT ?, 0
			UNION ALL
			SELECT c.id, t.d + 1
			FROM symbols c
			JOIN target_scope t ON c.parent_id = t.id
			WHERE t.d < 16
		)
		SELECT DISTINCT
			s.id, s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.visibility,
			s.start_line, s.end_line, s.byte_start, s.byte_end, s.signature
		FROM refs r
		JOIN target_scope ts ON ts.id = r.src_symbol_id
		JOIN symbols raw_dst ON raw_dst.id = r.dst_symbol_id
		JOIN symbols s ON s.id = COALESCE(raw_dst.canonical_symbol_id, raw_dst.id)
		JOIN files f ON f.id = s.file_id
		WHERE r.confidence = 'exact'
		  AND r.dst_symbol_id IS NOT NULL
		  AND s.kind IN ('type', 'iface', 'enum', 'class')
		  AND s.id != ?
		  AND s.id NOT IN (SELECT id FROM target_scope)
		ORDER BY f.rel_path ASC, s.start_line ASC;`

	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return nil, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, target_id)
	_ = sqlite.bind_int64(&stmt, 2, target_id)

	out := make([dynamic]_Show_Symbol, 0, 8, walloc)
	for {
		s_rc := sqlite.step(&stmt)
		if s_rc == .DONE {
			break
		}
		if s_rc != .ROW {
			return nil, false
		}
		_, _ = append(&out, _Show_Symbol{
			id         = sqlite.column_int64(&stmt, 0),
			file_id    = sqlite.column_int64(&stmt, 1),
			rel_path   = _clone_arena_str(work, sqlite.column_text(&stmt, 2)),
			name       = _clone_arena_str(work, sqlite.column_text(&stmt, 3)),
			qualname   = _clone_arena_str(work, sqlite.column_text(&stmt, 4)),
			kind       = _clone_arena_str(work, sqlite.column_text(&stmt, 5)),
			visibility = _clone_arena_str(work, sqlite.column_text(&stmt, 6)),
			start_line = sqlite.column_int64(&stmt, 7),
			end_line   = sqlite.column_int64(&stmt, 8),
			byte_start = sqlite.column_int64(&stmt, 9),
			byte_end   = sqlite.column_int64(&stmt, 10),
			signature  = _clone_arena_str(work, sqlite.column_text(&stmt, 11)),
		})
	}
	return out[:], true
}

@(private = "file", require_results)
_query_direct_callees :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	target_id: i64,
) -> ([]_Show_Callee_Item, bool) {
	walloc := arena.allocator(work)
	sql := `WITH RECURSIVE target_scope(id, d) AS (
			SELECT ?, 0
			UNION ALL
			SELECT c.id, t.d + 1
			FROM symbols c
			JOIN target_scope t ON c.parent_id = t.id
			WHERE t.d < 16
		)
		SELECT DISTINCT
			s.id, f.rel_path, s.qualname, s.kind, s.start_line, s.signature
		FROM refs r
		JOIN target_scope ts ON ts.id = r.src_symbol_id
		JOIN symbols raw_dst ON raw_dst.id = r.dst_symbol_id
		JOIN symbols s ON s.id = COALESCE(raw_dst.canonical_symbol_id, raw_dst.id)
		JOIN files f ON f.id = s.file_id
		WHERE r.confidence = 'exact'
		  AND r.dst_symbol_id IS NOT NULL
		  AND r.kind IN ('call', 'new', 'component_tag', 'jsx_tag')
		  AND s.id != ?
		  AND s.id NOT IN (SELECT id FROM target_scope)
		ORDER BY f.rel_path ASC, s.start_line ASC;`

	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return nil, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, target_id)
	_ = sqlite.bind_int64(&stmt, 2, target_id)

	out := make([dynamic]_Show_Callee_Item, 0, 8, walloc)
	for {
		s_rc := sqlite.step(&stmt)
		if s_rc == .DONE {
			break
		}
		if s_rc != .ROW {
			return nil, false
		}
		_, _ = append(&out, _Show_Callee_Item{
			id        = sqlite.column_int64(&stmt, 0),
			rel_path  = _clone_arena_str(work, sqlite.column_text(&stmt, 1)),
			qualname  = _clone_arena_str(work, sqlite.column_text(&stmt, 2)),
			kind      = _clone_arena_str(work, sqlite.column_text(&stmt, 3)),
			line      = sqlite.column_int64(&stmt, 4),
			signature = _clone_arena_str(work, sqlite.column_text(&stmt, 5)),
		})
	}
	return out[:], true
}

@(private = "file", require_results)
_query_direct_callers :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	target_id: i64,
) -> ([]_Show_Caller_Item, bool) {
	walloc := arena.allocator(work)
	sql := `SELECT DISTINCT
			f.rel_path,
			COALESCE(src.qualname, '<module>'),
			COALESCE(src.kind, 'module'),
			r.line
		FROM refs r
		JOIN files f ON f.id = r.src_file_id
		JOIN symbols raw_dst ON raw_dst.id = r.dst_symbol_id
		LEFT JOIN symbols src ON src.id = r.src_symbol_id
		WHERE COALESCE(raw_dst.canonical_symbol_id, raw_dst.id) = ?
		  AND r.confidence = 'exact'
		  AND r.kind IN ('call', 'new', 'component_tag', 'jsx_tag')
		  AND (src.id IS NULL OR src.id != ?)
		ORDER BY f.rel_path ASC, r.line ASC, COALESCE(src.qualname, '<module>') ASC;`

	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return nil, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, target_id)
	_ = sqlite.bind_int64(&stmt, 2, target_id)

	out := make([dynamic]_Show_Caller_Item, 0, 8, walloc)
	for {
		s_rc := sqlite.step(&stmt)
		if s_rc == .DONE {
			break
		}
		if s_rc != .ROW {
			return nil, false
		}
		_, _ = append(&out, _Show_Caller_Item{
			rel_path = _clone_arena_str(work, sqlite.column_text(&stmt, 0)),
			qualname = _clone_arena_str(work, sqlite.column_text(&stmt, 1)),
			kind     = _clone_arena_str(work, sqlite.column_text(&stmt, 2)),
			line     = sqlite.column_int64(&stmt, 3),
		})
	}
	return out[:], true
}

// =============================================================================
// Internal Helpers: File Caching, Symlink/Containment Guard, Bounded Slicing & Outline
// =============================================================================

// Rejects absolute paths, backslashes, NUL bytes, and any `..` traversal segment.
@(private = "file", require_results)
_is_safe_rel_path :: proc "contextless" (rel_path: string) -> bool {
	if len(rel_path) == 0 {
		return false
	}
	if rel_path[0] == '/' || rel_path[0] == '\\' {
		return false
	}
	seg_start := 0
	for i := 0; i <= len(rel_path); i += 1 {
		if i < len(rel_path) {
			ch := rel_path[i]
			if ch == 0 || ch == '\\' {
				return false
			}
			if ch != '/' {
				continue
			}
		}
		seg := rel_path[seg_start:i]
		if seg == ".." {
			return false
		}
		seg_start = i + 1
	}
	return true
}

// Verifies no path component of `rel_path` beneath `project_root` is a symlink.
// Protects against symlink swaps under `--no-sync` (including bare symbol targets).
@(private = "file", require_results)
_has_symlink_component_under_root :: proc(
	project_root: string,
	rel_path: string,
	alloc: mem.Allocator,
) -> (is_symlink: bool, io_err: bool) {
	pos := 0
	n := len(rel_path)
	for pos < n {
		for pos < n && rel_path[pos] == '/' {
			pos += 1
		}
		if pos >= n {
			break
		}
		end := pos
		for end < n && rel_path[end] != '/' {
			end += 1
		}
		prefix := rel_path[:end]
		cand, j_ok := _join_path_alloc(project_root, prefix, alloc)
		if !j_ok {
			return false, true
		}
		fi, st_err := os.stat_do_not_follow_links(cand, alloc)
		delete(cand, alloc)
		if st_err == nil {
			sym := fi.type == .Symlink
			os.file_info_delete(fi, alloc)
			if sym {
				return true, false
			}
		}
		pos = end + 1
	}
	return false, false
}

@(private = "file", require_results)
_show_read_file_cached :: proc(
	cache: ^map[string]_Show_File_Entry,
	eo: ^_Effective_Opts,
	rel_path: string,
	alloc: mem.Allocator,
) -> (string, Skip_Reason) {
	if entry, found := cache^[rel_path]; found {
		return entry.text, entry.skip
	}
	if !_is_safe_rel_path(rel_path) {
		return "", .IO_Error
	}

	is_sym, sym_io_err := _has_symlink_component_under_root(eo.project_root, rel_path, alloc)
	if sym_io_err || is_sym {
		_, ep, _, me_err := map_entry(cache, rel_path)
		if me_err == .None && ep != nil {
			ep^ = _Show_File_Entry{text = "", skip = .IO_Error}
		}
		return "", .IO_Error
	}

	abs_path, ok := _join_path_alloc(eo.project_root, rel_path, alloc)
	if !ok {
		return "", .IO_Error
	}
	defer delete(abs_path, alloc)

	data, _, _, skip := _read_file_verified(abs_path, eo.max_file_size, alloc)
	text := string(data) if skip == .None else ""
	if skip != .None && len(data) > 0 {
		delete(data, alloc)
	}

	_, entry_ptr, _, me_err := map_entry(cache, rel_path)
	if me_err != .None || entry_ptr == nil {
		if len(text) > 0 {
			delete(text, alloc)
		}
		return "", .IO_Error
	}
	entry_ptr^ = _Show_File_Entry{
		text = text,
		skip = skip,
	}
	return text, skip
}

// Extracts an exact, strictly bounds-checked source slice for a symbol.
// Expands `byte_start` backwards to the start of its line and `byte_end` forwards to
// the end of its line, falling back gracefully to clamped line-range slicing if the
// file shrunk on disk (e.g. under `--no-sync`). Never panics on OOB offsets.
@(private = "file", require_results)
_extract_symbol_source :: proc "contextless" (
	src: string,
	byte_start: i64,
	byte_end: i64,
	start_line: i64,
	end_line: i64,
) -> (code: string, out_start_line: i64, out_end_line: i64) {
	safe_sl := max(start_line, i64(1))
	safe_el := max(end_line, safe_sl)
	n := len(src)
	if n == 0 {
		return "", safe_sl, safe_sl
	}

	use_bytes := byte_start >= 0 && byte_start < i64(n) && (byte_end > byte_start || safe_sl <= 1)
	if use_bytes {
		bs := int(byte_start)
		for bs > 0 && src[bs - 1] != '\n' {
			bs -= 1
		}

		clamped_end := min(max(byte_end, byte_start), i64(n))
		be := int(clamped_end)
		if be > bs && src[be - 1] == '\n' {
			be -= 1
			if be > bs && src[be - 1] == '\r' {
				be -= 1
			}
		} else {
			for be < n && src[be] != '\n' {
				be += 1
			}
			if be > bs && src[be - 1] == '\r' {
				be -= 1
			}
		}

		actual_sl := _line_at_offset(src, bs)
		actual_el := actual_sl + _count_newlines(src[bs:be])
		return src[bs:be], actual_sl, actual_el
	}

	// Fallback: extract clamped 1-based lines `safe_sl..safe_el` from `src`.
	cur_line := i64(1)
	bs := -1
	be := n
	for i := 0; i < n; i += 1 {
		if cur_line == safe_sl && bs < 0 {
			bs = i
		}
		if src[i] == '\n' {
			if cur_line == safe_el {
				be = i
				break
			}
			cur_line += 1
		}
	}
	if bs < 0 {
		return "", safe_sl, safe_sl
	}
	if be > bs && src[be - 1] == '\n' {
		be -= 1
	}
	if be > bs && src[be - 1] == '\r' {
		be -= 1
	}
	actual_el := safe_sl + _count_newlines(src[bs:be])
	return src[bs:be], safe_sl, actual_el
}

@(private = "file", require_results)
_line_at_offset :: proc "contextless" (s: string, off: int) -> i64 {
	limit := min(max(off, 0), len(s))
	ln := i64(1)
	for i in 0 ..< limit {
		if s[i] == '\n' {
			ln += 1
		}
	}
	return ln
}

@(private = "file", require_results)
_count_newlines :: proc "contextless" (s: string) -> i64 {
	cnt := i64(0)
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			cnt += 1
		}
	}
	return cnt
}

@(private = "file", require_results)
_count_code_lines :: proc "contextless" (s: string) -> int {
	if len(s) == 0 {
		return 0
	}
	return int(_count_newlines(s)) + 1
}

@(private = "file", require_results)
_est_tokens :: #force_inline proc "contextless" (byte_len: int) -> int {
	if byte_len <= 0 {
		return 0
	}
	return (byte_len + 3) / 4
}

// Truncates `code` cleanly at a line boundary without splitting mid-line, except when
// line 1 itself exceeds `max_bytes`, in which case line 1 is truncated at a valid UTF-8
// codepoint boundary `<= max_bytes` and `was_truncated` is unconditionally set to `true`.
@(private = "file", require_results)
_truncate_code_to_budget :: proc "contextless" (
	code: string,
	max_bytes: int,
	max_lines: int,
) -> (trimmed: string, kept_lines: int, was_truncated: bool) {
	if len(code) == 0 {
		return "", 0, false
	}

	line_num := 0
	pos := 0
	n := len(code)
	last_good_end := 0

	for pos <= n {
		line_start := pos
		line_end := pos
		for line_end < n && code[line_end] != '\n' {
			line_end += 1
		}
		line_num += 1
		content_end := line_end
		if content_end > line_start && code[content_end - 1] == '\r' {
			content_end -= 1
		}

		over_lines := max_lines > 0 && line_num > max_lines
		over_bytes := max_bytes > 0 && content_end > max_bytes

		if line_num == 1 {
			if over_bytes {
				end := min(max_bytes, content_end)
				for end > line_start && (code[end] & 0xC0) == 0x80 {
					end -= 1
				}
				last_good_end = end
				kept_lines = 1
				was_truncated = true
				break
			}
			last_good_end = content_end
			kept_lines = 1
			if max_lines > 0 && line_num >= max_lines {
				if line_end < n {
					was_truncated = true
				}
				break
			}
		} else if over_lines || over_bytes {
			was_truncated = true
			break
		} else {
			last_good_end = content_end
			kept_lines = line_num
		}

		if line_end >= n {
			break
		}
		pos = line_end + 1
	}

	return code[:last_good_end], kept_lines, was_truncated
}

@(private = "file", require_results)
_append_unlimited_trunc_marker :: proc(work: ^arena.Arena, trimmed: string, total_lines: int) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(trimmed) + 48, arena.allocator(work))
	_ = strings.write_string(&b, trimmed)
	_ = fmt.sbprintf(&b, "\n// ... truncated (%d lines total)", total_lines)
	return strings.to_string(b)
}

// Synthesizes a compact header + member outline for large class definitions.
@(private = "file", require_results)
_build_class_outline :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	cls: ^_Show_Symbol,
	full_code: string,
	total_lines: int,
) -> string {
	walloc := arena.allocator(work)
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 256, walloc)

	first_line := full_code
	if nl := strings.index_byte(full_code, '\n'); nl >= 0 {
		first_line = full_code[:nl]
	}
	first_line = strings.trim_right(first_line, "\r")
	if len(strings.trim_space(first_line)) == 0 {
		first_line = cls.signature if len(cls.signature) > 0 else cls.qualname
	}
	has_brace := strings.index_byte(first_line, '{') >= 0
	_ = strings.write_string(&b, first_line)
	if !has_brace {
		_ = strings.write_string(&b, " {")
	}
	_ = fmt.sbprintf(&b, "\n  // member outline (%d lines total)\n", total_lines)

	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT kind, name, start_line, signature
		FROM symbols
		WHERE parent_id = ?
		ORDER BY start_line ASC, start_col ASC
		LIMIT 49;`,
	)
	if rc == .OK {
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, cls.id)
		member_cnt := 0
		for sqlite.step(&stmt) == .ROW {
			if member_cnt >= _SHOW_CLASS_OUTLINE_MAX_MEMBERS {
				_ = strings.write_string(&b, "  // ... (more members omitted)\n")
				break
			}
			mk := sqlite.column_text(&stmt, 0)
			mn := sqlite.column_text(&stmt, 1)
			ml := sqlite.column_int64(&stmt, 2)
			ms := sqlite.column_text(&stmt, 3)
			if len(ms) > 0 {
				_ = fmt.sbprintf(&b, "  L%d [%s] %s\n", ml, mk, ms)
			} else {
				_ = fmt.sbprintf(&b, "  L%d [%s] %s\n", ml, mk, mn)
			}
			member_cnt += 1
		}
	}
	_ = strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
_record_omitted_name :: proc(tr: ^_Omitted_Tracker, qualname: string) {
	if qualname in tr.seen_names {
		return
	}
	tr.seen_names[qualname] = {}
	if len(tr.names) < _SHOW_OMITTED_NAMES_CAP {
		_, _ = append(&tr.names, qualname)
	} else {
		tr.unique_overflow += 1
	}
}

@(private = "file")
_record_omitted_sym :: proc(tr: ^_Omitted_Tracker, sym_id: i64, qualname: string) {
	if sym_id in tr.seen_ids {
		return
	}
	tr.seen_ids[sym_id] = {}
	tr.count += 1
	_record_omitted_name(tr, qualname)
}

@(private = "file")
_record_omitted_caller :: proc(tr: ^_Omitted_Tracker, qualname: string) {
	tr.count += 1
	_record_omitted_name(tr, qualname)
}

@(private = "file", require_results)
_estimate_callee_line_bytes :: proc "contextless" (cc: ^_Show_Callee_Item) -> int {
	// `  <path>:<line> [<kind>] <qualname> :: <signature>\n`
	n := 2 + len(cc.rel_path) + 1 + 6 + 2 + len(cc.kind) + 2 + len(cc.qualname) + 1
	if len(cc.signature) > 0 {
		n += 4 + len(cc.signature)
	}
	return n
}

@(private = "file", require_results)
_estimate_caller_line_bytes :: proc "contextless" (cr: ^_Show_Caller_Item) -> int {
	// `  <path>:<line> <qualname> (<kind>)\n`
	return 2 + len(cr.rel_path) + 1 + 6 + 1 + len(cr.qualname) + 2 + len(cr.kind) + 2
}

// =============================================================================
// Output Writers (Compact & Strict RFC 8259 JSONL)
// =============================================================================

@(private = "file", require_results)
_decimal_digits :: proc "contextless" (v: i64) -> int {
	if v < 10 {
		return 1
	}
	d := 0
	x := v
	for x > 0 {
		x /= 10
		d += 1
	}
	return d
}

@(private = "file")
_write_numbered_code :: proc(w: io.Writer, code: string, start_line: i64, end_line: i64) {
	if len(code) == 0 {
		return
	}
	width := _decimal_digits(max(end_line, start_line))
	cur_line := start_line
	pos := 0
	n := len(code)
	for pos <= n {
		line_end := pos
		for line_end < n && code[line_end] != '\n' {
			line_end += 1
		}
		line := code[pos:line_end]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		_ = fmt.wprintf(w, "%*d | %s\n", width, cur_line, line)
		if line_end >= n {
			break
		}
		cur_line += 1
		pos = line_end + 1
	}
}

@(private = "file")
_write_show_compact :: proc(
	w: io.Writer,
	target: ^_Show_Symbol,
	target_sl: i64,
	target_el: i64,
	target_code: string,
	types: []_Show_Type_Item,
	callees: []_Show_Callee_Item,
	callers: []_Show_Caller_Item,
	budget: int,
	target_truncated: bool,
	target_trunc_end_line: i64,
	omitted: ^_Omitted_Tracker,
	caveats: Caveats,
) {
	if target.cyclomatic_complexity > 0 {
		if target.visibility == target.kind {
			_ = fmt.wprintf(
				w,
				"=== %s:%d-%d [%s] %s ===  cog=%d cyc=%d nest=%d params=%d\n",
				target.rel_path, target_sl, target_el, target.kind, target.qualname,
				target.cognitive_complexity, target.cyclomatic_complexity, target.max_nesting, target.param_count,
			)
		} else {
			_ = fmt.wprintf(
				w,
				"=== %s:%d-%d [%s %s] %s ===  cog=%d cyc=%d nest=%d params=%d\n",
				target.rel_path, target_sl, target_el, target.visibility, target.kind, target.qualname,
				target.cognitive_complexity, target.cyclomatic_complexity, target.max_nesting, target.param_count,
			)
		}
	} else {
		if target.visibility == target.kind {
			_ = fmt.wprintf(
				w,
				"=== %s:%d-%d [%s] %s ===\n",
				target.rel_path, target_sl, target_el, target.kind, target.qualname,
			)
		} else {
			_ = fmt.wprintf(
				w,
				"=== %s:%d-%d [%s %s] %s ===\n",
				target.rel_path, target_sl, target_el, target.visibility, target.kind, target.qualname,
			)
		}
	}
	_write_numbered_code(w, target_code, target_sl, target_el)

	if len(types) > 0 {
		_ = fmt.wprintf(w, "--- types (%d) ---\n", len(types))
		for &ty in types {
			if ty.visibility == ty.kind {
				_ = fmt.wprintf(
					w,
					"=== %s:%d-%d [%s] %s ===\n",
					ty.rel_path, ty.start_line, ty.end_line, ty.kind, ty.qualname,
				)
			} else {
				_ = fmt.wprintf(
					w,
					"=== %s:%d-%d [%s %s] %s ===\n",
					ty.rel_path, ty.start_line, ty.end_line, ty.visibility, ty.kind, ty.qualname,
				)
			}
			if ty.is_outline {
				_, _ = io.write_string(w, ty.code)
				if len(ty.code) == 0 || ty.code[len(ty.code) - 1] != '\n' {
					_ = io.write_byte(w, '\n')
				}
			} else {
				_write_numbered_code(w, ty.code, ty.start_line, ty.end_line)
			}
		}
	}

	if len(callees) > 0 {
		_ = fmt.wprintf(w, "--- callees (%d) ---\n", len(callees))
		for &cc in callees {
			if len(cc.signature) > 0 {
				_ = fmt.wprintf(w, "  %s:%d [%s] %s :: %s\n", cc.rel_path, cc.line, cc.kind, cc.qualname, cc.signature)
			} else {
				_ = fmt.wprintf(w, "  %s:%d [%s] %s\n", cc.rel_path, cc.line, cc.kind, cc.qualname)
			}
		}
	}

	if len(callers) > 0 {
		_ = fmt.wprintf(w, "--- callers (%d) ---\n", len(callers))
		for &cr in callers {
			_ = fmt.wprintf(w, "  %s:%d %s (%s)\n", cr.rel_path, cr.line, cr.qualname, cr.kind)
		}
	}

	if target_truncated || omitted.count > 0 {
		_ = fmt.wprintf(w, "truncated: budget=%d tokens (", budget)
		if target_truncated {
			_ = fmt.wprintf(w, "target truncated at line %d", target_trunc_end_line)
			if omitted.count > 0 {
				_, _ = io.write_string(w, "; ")
			}
		}
		if omitted.count > 0 {
			_ = fmt.wprintf(w, "omitted %d context items", omitted.count)
			if len(omitted.names) > 0 {
				_, _ = io.write_string(w, ": ")
				for name, idx in omitted.names {
					if idx > 0 {
						_, _ = io.write_string(w, ", ")
					}
					_, _ = io.write_string(w, name)
				}
				if omitted.unique_overflow > 0 {
					_ = fmt.wprintf(w, ", +%d more", omitted.unique_overflow)
				}
			}
		}
		_, _ = io.write_string(w, ")\n")
	}

	_write_caveats_compact(w, caveats)
}

@(private = "file")
_write_show_jsonl :: proc(
	w: io.Writer,
	target: ^_Show_Symbol,
	target_sl: i64,
	target_el: i64,
	target_code: string,
	target_tokens: int,
	types: []_Show_Type_Item,
	callees: []_Show_Callee_Item,
	callers: []_Show_Caller_Item,
	budget: int,
	used_tokens: int,
	target_truncated: bool,
	omitted_count: int,
	caveats: Caveats,
) {
	_, _ = io.write_string(w, `{"type":"target","path":`)
	_ = _write_json_string(w, target.rel_path)
	_, _ = io.write_string(w, `,"qualname":`)
	_ = _write_json_string(w, target.qualname)
	_, _ = io.write_string(w, `,"kind":`)
	_ = _write_json_string(w, target.kind)
	_, _ = io.write_string(w, `,"visibility":`)
	_ = _write_json_string(w, target.visibility)
	_ = fmt.wprintf(w, `,"start_line":%d,"end_line":%d,"code":`, target_sl, target_el)
	_ = _write_json_string(w, target_code)
	if target.cyclomatic_complexity > 0 {
		_ = fmt.wprintf(
			w,
			`,"cognitive":%d,"cyclomatic":%d,"max_nesting":%d,"params":%d`,
			target.cognitive_complexity, target.cyclomatic_complexity, target.max_nesting, target.param_count,
		)
	}
	_ = fmt.wprintf(w, `,"est_tokens":%d}` + "\n", target_tokens)

	for &ty in types {
		_, _ = io.write_string(w, `{"type":"context_type","path":`)
		_ = _write_json_string(w, ty.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, ty.qualname)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, ty.kind)
		_ = fmt.wprintf(w, `,"start_line":%d,"end_line":%d,"code":`, ty.start_line, ty.end_line)
		_ = _write_json_string(w, ty.code)
		if ty.is_outline {
			_, _ = io.write_string(w, `,"is_outline":true`)
		}
		_, _ = io.write_string(w, "}\n")
	}

	for &cc in callees {
		_, _ = io.write_string(w, `{"type":"context_callee","path":`)
		_ = _write_json_string(w, cc.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, cc.qualname)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, cc.kind)
		_ = fmt.wprintf(w, `,"line":%d,"signature":`, cc.line)
		_ = _write_json_string(w, cc.signature)
		_, _ = io.write_string(w, "}\n")
	}

	for &cr in callers {
		_, _ = io.write_string(w, `{"type":"context_caller","path":`)
		_ = _write_json_string(w, cr.rel_path)
		_, _ = io.write_string(w, `,"qualname":`)
		_ = _write_json_string(w, cr.qualname)
		_, _ = io.write_string(w, `,"kind":`)
		_ = _write_json_string(w, cr.kind)
		_ = fmt.wprintf(w, `,"line":%d}` + "\n", cr.line)
	}

	if target_truncated || omitted_count > 0 {
		_ = fmt.wprintf(
			w,
			`{{"type":"truncated","budget":%d,"est_tokens":%d,"omitted":%d,"target_truncated":%s}}` + "\n",
			budget, used_tokens, omitted_count, "true" if target_truncated else "false",
		)
	}

	_write_caveats_jsonl(w, caveats)
}
