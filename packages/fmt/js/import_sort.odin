#+vet explicit-allocators
package fmt_js

import "mimir:arena"
import "mimir:ast"
import ir "mimir_fmt:ir"

// =============================================================================
// Safe, Comment-Preserving Import Chunk Sorter & Named Specifier Sorter
// =============================================================================

@(private = "file")
_INLINE_IMPORT_RUN_CAP :: 32

@(private = "file")
_INLINE_NAMED_SPEC_CAP :: 32

@(private = "file")
_Import_Sort_Item :: struct {
	imp:                ^ast.Import_Declaration,
	specifier:          string,
	group_idx:          int,
	orig_idx:           int,
	lead_start:         int, // Inclusive index into f.comments for attached leading comments
	lead_end:           int, // Exclusive index into f.comments for attached leading comments
	trail_start:        int, // Inclusive index into f.comments for same-line trailing comments
	trail_end:          int, // Exclusive index into f.comments for same-line trailing comments
	comment_emit_limit: u32, // Clamped end offset for detached-semicolon imports (max(u32) otherwise)
	type_bucket:        u8,
	is_type:            bool,
}

@(private = "file")
_Named_Spec_Item :: struct {
	spec:          ^ast.Import_Specifier,
	imported_name: string,
	local_name:    string,
	orig_idx:      int,
	type_bucket:   u8,
	is_type:       bool,
}

// Returns true iff `imp` is eligible for reordering (non-side-effect with a valid module specifier).
@(private = "file", require_results)
_is_sortable_import :: proc "contextless" (imp: ^ast.Import_Declaration) -> bool {
	if imp == nil || imp.source == nil || len(imp.specifiers) == 0 {
		return false
	}
	return true
}

// Returns the logical end offset of `imp` (excluding a detached next-line `;`, e.g. ASI `;[1, 2]`),
// along with the comment emission limit if detached.
@(private = "file", require_results)
_import_logical_end :: proc "contextless" (f: ^Formatter, imp: ^ast.Import_Declaration) -> (logical_end: u32, emit_limit: u32) {
	has_detached, code_end, semi_pos := _detect_detached_semi(f, imp.span)
	if has_detached {
		return code_end, _detached_same_line_end(f, code_end, semi_pos)
	}
	return imp.span.end, max(u32)
}

// Finds the maximal contiguous run `[start_idx ..< run_end)` of sortable top-level `Import_Declaration`s.
// Side-effect imports, non-import statements, `mimir-fmt-ignore` comments, and floating detached
// comments (separated from the following import by a blank line) act as hard barriers.
@(private = "package", require_results)
_detect_import_run :: proc "contextless" (
	f: ^Formatter,
	stmts: []ast.Stmt,
	start_idx: int,
	prev_end: u32,
) -> int {
	if start_idx >= len(stmts) {
		return start_idx
	}

	first_imp, is_first_imp := stmts[start_idx].(^ast.Import_Declaration)
	if !is_first_imp || !_is_sortable_import(first_imp) {
		return start_idx
	}
	if _has_leading_ignore_for_node(f, rawptr(first_imp), prev_end, first_imp.span.start) {
		return start_idx
	}

	end_idx := start_idx + 1
	cur_end, _ := _import_logical_end(f, first_imp)

	for end_idx < len(stmts) {
		next_imp, is_next_imp := stmts[end_idx].(^ast.Import_Declaration)
		if !is_next_imp || !_is_sortable_import(next_imp) {
			break
		}

		// Partition gap comments `[cur_end, next_imp.span.start)` into same-line trailing for `end_idx - 1`
		// and candidate leading comments for `next_imp`.
		g_start, g_end := _comment_idx_range(f, cur_end, next_imp.span.start)
		_, t_end := _scan_same_line_trailing(f, cur_end, g_start, g_end)

		// Candidate leading comments for `next_imp` are `[t_end ..< g_end)`.
		if t_end < g_end {
			if _range_has_ignore_directive(f, t_end, g_end) {
				break
			}
			// A floating comment separated from `next_imp` (or split internally) by a blank line
			// acts as a section barrier so it is never detached or mis-attributed.
			if _has_blank_line_between(f.src, f.base_offset, f.comments[g_end - 1].span.end, next_imp.span.start) {
				break
			}
			has_internal_blank := false
			for ci := t_end; ci + 1 < g_end; ci += 1 {
				if _has_blank_line_between(f.src, f.base_offset, f.comments[ci].span.end, f.comments[ci + 1].span.start) {
					has_internal_blank = true
					break
				}
			}
			if has_internal_blank {
				break
			}
		}

		cur_end, _ = _import_logical_end(f, next_imp)
		end_idx += 1
	}

	return end_idx
}

// Emits a contiguous sortable import run `stmts[run_start ..< run_end)` (`run_end - run_start >= 2`)
// while preserving file-header/preamble comments at the top, moving directly attached leading and
// same-line trailing comments with each import, and applying group spacing from `f.import_order`.
@(private = "package", require_results)
_emit_import_run :: proc "contextless" (
	f: ^Formatter,
	stmts: []ast.Stmt,
	run_start: int,
	run_end: int,
	prev_end: u32,
	container_end: u32,
	has_output: bool,
) -> (
	out_has_output: bool,
	out_prev_end: u32,
) {
	cfg := f.import_order
	run_len := run_end - run_start
	if cfg == nil || run_len < 2 {
		return has_output, prev_end
	}

	inline_items: [_INLINE_IMPORT_RUN_CAP]_Import_Sort_Item = ---
	items: []_Import_Sort_Item
	if run_len <= _INLINE_IMPORT_RUN_CAP {
		items = inline_items[:run_len]
	} else {
		alloc_items, err := arena.alloc_slice(f.scratch, _Import_Sort_Item, run_len)
		if err != nil {
			f.b.oom_hit = true
			return has_output, prev_end
		}
		items = alloc_items
	}

	first_imp := stmts[run_start].(^ast.Import_Declaration)

	// 1. Split comments before `first_imp` into file-header/preamble comments (separated by a blank line)
	//    and directly attached leading comments (moving with `first_imp`).
	pre_start, pre_end := _comment_idx_range(f, prev_end, first_imp.span.start)
	first_lead_start := _split_preamble_and_attached(f, pre_start, pre_end, first_imp.span.start)

	cur_has_output := has_output
	if pre_start < first_lead_start {
		// Emit file-header / preamble comments BEFORE the sorted run.
		if cur_has_output {
			if _has_blank_line_between(f.src, f.base_offset, prev_end, f.comments[pre_start].span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_emit_comment_slice(f, pre_start, first_lead_start)
		// By construction of `_split_preamble_and_attached`, there is a blank line after `first_lead_start - 1`.
		ir.doc_empty_line(&f.b)
		cur_has_output = true
	} else if cur_has_output {
		first_target := f.comments[pre_start].span.start if pre_start < pre_end else first_imp.span.start
		if _has_blank_line_between(f.src, f.base_offset, prev_end, first_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}

	// 2. Populate sort keys and exact attached leading/trailing comment ranges for every item in the run.
	next_boundary := container_end
	if run_end < len(stmts) {
		next_boundary = _stmt_effective_span(stmts[run_end]).start
	}

	next_lead_start := first_lead_start
	next_lead_end := pre_end
	run_orig_end := prev_end

	for k in 0 ..< run_len {
		imp := stmts[run_start + k].(^ast.Import_Declaration)
		spec_str := _import_source_specifier(imp)
		is_type := imp.import_kind == .Type
		imp_end, emit_limit := _import_logical_end(f, imp)

		gap_end_off := next_boundary
		if k + 1 < run_len {
			gap_end_off = stmts[run_start + k + 1].(^ast.Import_Declaration).span.start
		}

		g_start, g_end := _comment_idx_range(f, imp_end, gap_end_off)
		trail_end_off, t_end := _scan_same_line_trailing(f, imp_end, g_start, g_end)

		items[k] = _Import_Sort_Item{
			imp                = imp,
			specifier          = spec_str,
			group_idx          = match_import_group(cfg, spec_str),
			orig_idx           = k,
			lead_start         = next_lead_start,
			lead_end           = next_lead_end,
			trail_start        = g_start,
			trail_end          = t_end,
			comment_emit_limit = emit_limit,
			type_bucket        = _type_bucket(cfg.type_imports, is_type),
			is_type            = is_type,
		}

		if k + 1 < run_len {
			next_lead_start = t_end
			next_lead_end = g_end
		} else {
			run_orig_end = trail_end_off
		}
	}

	// 3. Deterministic O(N log N) contextless sort.
	_sort_import_items(items)

	// 4. Emit sorted imports with attached comments and configured inter-group blank lines.
	for &item, k in items {
		if k > 0 {
			if cfg.blank_lines_between_groups && item.group_idx != items[k - 1].group_idx {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		_emit_attached_leading_comments(f, item.lead_start, item.lead_end, item.imp.span.start)
		prev_limit := f.comment_emit_limit
		if item.comment_emit_limit < f.comment_emit_limit {
			f.comment_emit_limit = item.comment_emit_limit
		}
		_emit_import_declaration(f, item.imp)
		f.comment_emit_limit = prev_limit
		_emit_same_line_trailing_comments(f, item.trail_start, item.trail_end)
	}

	return true, run_orig_end
}

// =============================================================================
// Named Import Specifier Sorting (`sort_specifiers = true`)
// =============================================================================

// Emits named specifiers of `imp` in sorted order when `f.import_order.sort_specifiers == true`
// and no tricky block or unattached comments reside inside `{ ... }`.
// Returns true iff handled; returns false to fall back to original source order.
@(private = "package", require_results)
_try_emit_sorted_named_specifiers :: proc "contextless" (
	f: ^Formatter,
	imp: ^ast.Import_Declaration,
	named_count: int,
) -> bool {
	cfg := f.import_order
	if cfg == nil || !cfg.sort_specifiers || named_count < 2 || imp == nil || imp.source == nil {
		return false
	}

	open_brace := _find_byte_in_range(f, imp.span.start + 6, imp.source.span.start, '{')
	if open_brace >= imp.source.span.start {
		return false
	}
	close_brace := _find_byte_in_range(f, open_brace + 1, imp.source.span.start, '}')
	if close_brace >= imp.source.span.start {
		return false
	}

	if !_brace_comments_safe_to_sort(f, imp, open_brace + 1, close_brace) {
		return false
	}

	inline_specs: [_INLINE_NAMED_SPEC_CAP]_Named_Spec_Item = ---
	specs: []_Named_Spec_Item
	if named_count <= _INLINE_NAMED_SPEC_CAP {
		specs = inline_specs[:named_count]
	} else {
		alloc_specs, err := arena.alloc_slice(f.scratch, _Named_Spec_Item, named_count)
		if err != nil {
			f.b.oom_hit = true
			return false
		}
		specs = alloc_specs
	}

	w := 0
	for spec in imp.specifiers {
		named, ok := spec.(^ast.Import_Specifier)
		if !ok || named == nil {
			continue
		}
		is_type := named.import_kind == .Type
		specs[w] = _Named_Spec_Item{
			spec          = named,
			imported_name = _module_export_name_key(named.imported),
			local_name    = named.local.name if named.local != nil else "",
			orig_idx      = w,
			type_bucket   = _type_bucket(cfg.type_imports, is_type),
			is_type       = is_type,
		}
		w += 1
	}

	if w < 2 {
		return false
	}

	_sort_named_spec_items(specs[:w])

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)
	for &item, i in specs[:w] {
		named := item.spec
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_ = _emit_leading_comments(f, rawptr(named), named.span.start)
		if named.import_kind == .Type {
			ir.doc_text(&f.b, "type ")
		}
		if _import_spec_is_shorthand(f, named) {
			_emit_binding_ident(f, named.local)
		} else {
			_emit_module_export_name(f, named.imported)
			ir.doc_text(&f.b, " as ")
			_emit_binding_ident(f, named.local)
		}
		_ = _emit_trailing_comments(f, rawptr(named))
	}
	_emit_trailing_comma(f, g.id)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
	return true
}

// Verifies that comments inside the import clause (before `source`) and inside `{ ... }`
// are strictly line comments cleanly attached as `.Leading` or `.Trailing` on `Import_Specifier`
// nodes (no interleaved block or dangling comments).
@(private = "file", require_results)
_brace_comments_safe_to_sort :: proc "contextless" (
	f: ^Formatter,
	imp: ^ast.Import_Declaration,
	inner_start: u32,
	inner_end: u32,
) -> bool {
	// Reject any block comment anywhere between `import` and `source` (e.g. `import /* c */ { b, a }`).
	clause_start, clause_end := _comment_idx_range(f, imp.span.start, imp.source.span.start)
	for ci := clause_start; ci < clause_end; ci += 1 {
		if f.comments[ci].kind == .Block {
			return false
		}
	}

	c_start, c_end := _comment_idx_range(f, inner_start, inner_end)
	if c_start >= c_end {
		return true
	}

	// Reject any ignore directive, comment strictly inside a specifier's own span, or unattached comment.
	for ci := c_start; ci < c_end; ci += 1 {
		cm := f.comments[ci]
		if cm.kind == .Block {
			return false
		}
		if ir.has_ignore_directive(_slice(f, cm.span)) {
			return false
		}
		attached_to_named := false
		for spec in imp.specifiers {
			named, ok := spec.(^ast.Import_Specifier)
			if !ok || named == nil {
				continue
			}
			if cm.span.start >= named.span.start && cm.span.end <= named.span.end {
				return false
			}
			if _node_has_comment_idx(f.comment_table, rawptr(named), u32(ci)) {
				attached_to_named = true
				break
			}
		}
		if !attached_to_named {
			return false
		}
	}

	return true
}

@(private = "file", require_results)
_node_has_comment_idx :: proc "contextless" (tbl: ^ast.Comment_Table, ptr: rawptr, target_idx: u32) -> bool {
	if tbl == nil || ptr == nil {
		return false
	}
	for ci in ast.node_comments(tbl, ptr, .Leading) {
		if ci == target_idx {
			return true
		}
	}
	for ci in ast.node_comments(tbl, ptr, .Trailing) {
		if ci == target_idx {
			return true
		}
	}
	return false
}

// =============================================================================
// Comment Range & Attachment Helpers
// =============================================================================

// Returns half-open index range `[start_idx ..< end_idx)` into `f.comments` for comments
// completely contained within `[start_off, end_off)`.
@(private = "file", require_results)
_comment_idx_range :: proc "contextless" (f: ^Formatter, start_off: u32, end_off: u32) -> (start_idx: int, end_idx: int) {
	if len(f.comments) == 0 || start_off >= end_off {
		return 0, 0
	}
	lo := _lower_bound_comment(f.comments, start_off)
	hi := lo
	for hi < len(f.comments) {
		cm := f.comments[hi]
		if cm.span.start >= end_off {
			break
		}
		if cm.span.end > end_off {
			break
		}
		hi += 1
	}
	return lo, hi
}

// Scans forward from `g_start` for comments on the same line as `stmt_end`.
// Returns `(last_end_offset, trailing_end_idx)`.
@(private = "file", require_results)
_scan_same_line_trailing :: proc "contextless" (
	f: ^Formatter,
	stmt_end: u32,
	g_start: int,
	g_end: int,
) -> (
	last_end: u32,
	t_end: int,
) {
	cursor := stmt_end
	idx := g_start
	for idx < g_end {
		cm := f.comments[idx]
		if _has_newline_between(f.src, f.base_offset, cursor, cm.span.start) {
			break
		}
		cursor = cm.span.end
		idx += 1
		if cm.kind == .Line || _has_newline_or_cr(_slice(f, cm.span)) {
			break
		}
	}
	return cursor, idx
}

// Splits `[pre_start ..< pre_end)` before `first_imp_start` into:
//   - `[pre_start ..< split)`: file-header / preamble comments (separated by at least one blank line)
//   - `[split ..< pre_end)`: comments directly attached to `first_imp`
@(private = "file", require_results)
_split_preamble_and_attached :: proc "contextless" (
	f: ^Formatter,
	pre_start: int,
	pre_end: int,
	first_imp_start: u32,
) -> int {
	split := pre_end
	target_start := first_imp_start
	for split > pre_start {
		cm := f.comments[split - 1]
		if _has_blank_line_between(f.src, f.base_offset, cm.span.end, target_start) {
			break
		}
		split -= 1
		target_start = cm.span.start
	}
	return split
}

@(private = "file", require_results)
_range_has_ignore_directive :: proc "contextless" (f: ^Formatter, c_start: int, c_end: int) -> bool {
	for ci := c_start; ci < c_end; ci += 1 {
		if !f.emitted_comments[ci] && ir.has_ignore_directive(_slice(f, f.comments[ci].span)) {
			return true
		}
	}
	return false
}

// Emits a preamble slice `[c_start ..< c_end)` preserving blank lines vs hardlines between comments.
@(private = "file")
_emit_comment_slice :: proc "contextless" (f: ^Formatter, c_start: int, c_end: int) {
	first := true
	prev_end := u32(0)
	prev_is_line := false
	for ci := c_start; ci < c_end; ci += 1 {
		if f.emitted_comments[ci] {
			continue
		}
		cm := f.comments[ci]
		if !first {
			if _has_blank_line_between(f.src, f.base_offset, prev_end, cm.span.start) {
				ir.doc_empty_line(&f.b)
			} else if prev_is_line || _has_newline_between(f.src, f.base_offset, prev_end, cm.span.start) {
				ir.doc_hardline(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}
		_ = _emit_comment_idx(f, u32(ci))
		prev_end = cm.span.end
		prev_is_line = cm.kind == .Line
		first = false
	}
}

// Emits directly attached leading comments `[c_start ..< c_end)` for a sorted import.
@(private = "file")
_emit_attached_leading_comments :: proc "contextless" (
	f: ^Formatter,
	c_start: int,
	c_end: int,
	imp_start: u32,
) {
	for ci := c_start; ci < c_end; ci += 1 {
		if f.emitted_comments[ci] {
			continue
		}
		cm := f.comments[ci]
		raw := _slice(f, cm.span)
		if !_emit_comment_idx(f, u32(ci)) {
			continue
		}

		next_target := imp_start
		for ni := ci + 1; ni < c_end; ni += 1 {
			if !f.emitted_comments[ni] {
				next_target = f.comments[ni].span.start
				break
			}
		}

		if cm.kind == .Line ||
			_has_newline_or_cr(raw) ||
			_has_newline_between(f.src, f.base_offset, cm.span.end, next_target) {
			ir.doc_hardline(&f.b)
		} else {
			ir.doc_space(&f.b)
		}
	}
}

// Emits same-line trailing comments `[c_start ..< c_end)` attached to a sorted import.
@(private = "file")
_emit_same_line_trailing_comments :: proc "contextless" (f: ^Formatter, c_start: int, c_end: int) {
	for ci := c_start; ci < c_end; ci += 1 {
		if f.emitted_comments[ci] {
			continue
		}
		cm := f.comments[ci]
		if cm.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			_ = _emit_comment_idx(f, u32(ci))
			ir.doc_line_suffix_end(&f.b, ls)
			ir.doc_expand_parent(&f.b)
		} else {
			ir.doc_space(&f.b)
			_ = _emit_comment_idx(f, u32(ci))
		}
	}
}

// =============================================================================
// Sort Key Extraction & Contextless Deterministic O(N log N) Sorting
// =============================================================================

@(private = "file", require_results)
_import_source_specifier :: #force_inline proc "contextless" (imp: ^ast.Import_Declaration) -> string {
	if imp == nil || imp.source == nil {
		return ""
	}
	return string(imp.source.value)
}

@(private = "file", require_results)
_module_export_name_key :: proc "contextless" (m: ast.Module_Export_Name) -> string {
	switch x in m {
	case ^ast.Ident_Name:
		return x.name if x != nil else ""
	case ^ast.Ident_Ref:
		return x.name if x != nil else ""
	case ^ast.String_Literal:
		return string(x.value) if x != nil else ""
	}
	return ""
}

@(private = "file", require_results)
_type_bucket :: #force_inline proc "contextless" (pos: Type_Import_Position, is_type: bool) -> u8 {
	switch pos {
	case .Separate_After:
		return 1 if is_type else 0
	case .Separate_Before:
		return 0 if is_type else 1
	case .Inline:
		return 0
	}
	return 0
}

// Compares two strings case-insensitively (ASCII), tie-breaking case-sensitively (ASCII).
@(private = "file", require_results)
_cmp_ascii_ci_then_cs :: proc "contextless" (a, b: string) -> int #no_bounds_check {
	na := len(a)
	nb := len(b)
	n := min(na, nb)
	first_cs_diff := 0

	for i in 0 ..< n {
		ca := a[i]
		cb := b[i]
		if ca != cb && first_cs_diff == 0 {
			first_cs_diff = -1 if ca < cb else 1
		}
		la := ca + ('a' - 'A') if (ca >= 'A' && ca <= 'Z') else ca
		lb := cb + ('a' - 'A') if (cb >= 'A' && cb <= 'Z') else cb
		if la != lb {
			return -1 if la < lb else 1
		}
	}

	if na != nb {
		return -1 if na < nb else 1
	}
	return first_cs_diff
}

@(private = "file", require_results)
_cmp_ascii_cs :: proc "contextless" (a, b: string) -> int #no_bounds_check {
	na := len(a)
	nb := len(b)
	n := min(na, nb)
	for i in 0 ..< n {
		if a[i] != b[i] {
			return -1 if a[i] < b[i] else 1
		}
	}
	if na != nb {
		return -1 if na < nb else 1
	}
	return 0
}

@(private = "file", require_results)
_import_item_less :: proc "contextless" (a, b: _Import_Sort_Item) -> bool {
	if a.group_idx != b.group_idx {
		return a.group_idx < b.group_idx
	}
	if a.type_bucket != b.type_bucket {
		return a.type_bucket < b.type_bucket
	}
	if cmp := _cmp_ascii_ci_then_cs(a.specifier, b.specifier); cmp != 0 {
		return cmp < 0
	}
	if a.is_type != b.is_type {
		return !a.is_type
	}
	return a.orig_idx < b.orig_idx
}

@(private = "file", require_results)
_named_spec_less :: proc "contextless" (a, b: _Named_Spec_Item) -> bool {
	if a.type_bucket != b.type_bucket {
		return a.type_bucket < b.type_bucket
	}
	if cmp := _cmp_ascii_ci_then_cs(a.imported_name, b.imported_name); cmp != 0 {
		return cmp < 0
	}
	if cmp := _cmp_ascii_cs(a.local_name, b.local_name); cmp != 0 {
		return cmp < 0
	}
	if a.is_type != b.is_type {
		return !a.is_type
	}
	return a.orig_idx < b.orig_idx
}

// In-place O(N log N) contextless sort (insertion sort for N <= 16, heapsort for N > 16).
// Guaranteed deterministic & stable via `orig_idx` tie-breaker in `_import_item_less`.
@(private = "file")
_sort_import_items :: proc "contextless" (items: []_Import_Sort_Item) #no_bounds_check {
	n := len(items)
	if n <= 1 {
		return
	}
	if n <= 16 {
		for i in 1 ..< n {
			key := items[i]
			j := i - 1
			for j >= 0 && _import_item_less(key, items[j]) {
				items[j + 1] = items[j]
				j -= 1
			}
			items[j + 1] = key
		}
		return
	}

	// Build max-heap.
	for start := (n - 2) / 2; start >= 0; start -= 1 {
		_sift_down_import(items, start, n)
	}
	// Extract elements in descending order.
	for end := n - 1; end > 0; end -= 1 {
		items[0], items[end] = items[end], items[0]
		_sift_down_import(items, 0, end)
	}
}

@(private = "file")
_sift_down_import :: proc "contextless" (items: []_Import_Sort_Item, root_in: int, count: int) #no_bounds_check {
	root := root_in
	for {
		child := root * 2 + 1
		if child >= count {
			return
		}
		swap := root
		if _import_item_less(items[swap], items[child]) {
			swap = child
		}
		if child + 1 < count && _import_item_less(items[swap], items[child + 1]) {
			swap = child + 1
		}
		if swap == root {
			return
		}
		items[root], items[swap] = items[swap], items[root]
		root = swap
	}
}

@(private = "file")
_sort_named_spec_items :: proc "contextless" (items: []_Named_Spec_Item) #no_bounds_check {
	n := len(items)
	if n <= 1 {
		return
	}
	if n <= 16 {
		for i in 1 ..< n {
			key := items[i]
			j := i - 1
			for j >= 0 && _named_spec_less(key, items[j]) {
				items[j + 1] = items[j]
				j -= 1
			}
			items[j + 1] = key
		}
		return
	}

	for start := (n - 2) / 2; start >= 0; start -= 1 {
		_sift_down_named(items, start, n)
	}
	for end := n - 1; end > 0; end -= 1 {
		items[0], items[end] = items[end], items[0]
		_sift_down_named(items, 0, end)
	}
}

@(private = "file")
_sift_down_named :: proc "contextless" (items: []_Named_Spec_Item, root_in: int, count: int) #no_bounds_check {
	root := root_in
	for {
		child := root * 2 + 1
		if child >= count {
			return
		}
		swap := root
		if _named_spec_less(items[swap], items[child]) {
			swap = child
		}
		if child + 1 < count && _named_spec_less(items[swap], items[child + 1]) {
			swap = child + 1
		}
		if swap == root {
			return
		}
		items[root], items[swap] = items[swap], items[root]
		root = swap
	}
}
