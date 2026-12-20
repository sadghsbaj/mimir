#+vet explicit-allocators
package mimir_md

import "core:hash/xxhash"
import "mimir:arena"

// =============================================================================
// Footnote Definition Registry (Arena-Allocated Open-Addressing Hash Map)
// =============================================================================

Footnote_Entry :: struct {
	hash: u64,
	key:  string,
	def:  ^Footnote_Def,
}

Footnote_Map :: struct {
	entries:  []Footnote_Entry,
	count:    u32,
	defs:     []^Footnote_Def,
	defs_cap: u32,
}

// Register a footnote label during Phase 1 (before materialization) so Phase 2 inline parsing
// knows every defined footnote label in O(1), even when definitions appear after references.
Footnote_Label_Entry :: struct {
	hash:  u64,
	key:   string,
	label: string,
}

Footnote_Label_Set :: struct {
	entries: []Footnote_Label_Entry,
	count:   u32,
}

@(private, require_results)
fnlabel_set_contains :: proc(s: ^Footnote_Label_Set, key: string) -> bool {
	if s == nil || len(s.entries) == 0 || len(key) == 0 {
		return false
	}
	h := xxhash.XXH3_64(transmute([]u8)key)
	if h == 0 {
		h = 1
	}
	mask := u64(len(s.entries) - 1)
	idx := h & mask
	for {
		e := &s.entries[idx]
		if len(e.key) == 0 {
			return false
		}
		if e.hash == h && e.key == key {
			return true
		}
		idx = (idx + 1) & mask
	}
}

@(private, require_results)
fnlabel_set_insert :: proc(s: ^Footnote_Label_Set, a: ^arena.Arena, key, label: string) -> bool {
	if s == nil || a == nil || len(key) == 0 {
		return true
	}
	if len(s.entries) == 0 || (u64(s.count) + 1) * 10 > u64(len(s.entries)) * 7 {
		new_cap := max(len(s.entries) * 2, 16)
		new_entries, err := arena.alloc_slice(a, Footnote_Label_Entry, new_cap)
		if err != nil {
			return false
		}
		mask := u64(new_cap - 1)
		for old in s.entries {
			if len(old.key) == 0 {
				continue
			}
			idx := old.hash & mask
			for len(new_entries[idx].key) != 0 {
				idx = (idx + 1) & mask
			}
			new_entries[idx] = old
		}
		s.entries = new_entries
	}
	h := xxhash.XXH3_64(transmute([]u8)key)
	if h == 0 {
		h = 1
	}
	mask := u64(len(s.entries) - 1)
	idx := h & mask
	for {
		e := &s.entries[idx]
		if len(e.key) == 0 {
			e.hash = h
			e.key = key
			e.label = label
			s.count += 1
			return true
		}
		if e.hash == h && e.key == key {
			return true
		}
		idx = (idx + 1) & mask
	}
}

@(private, require_results)
fnmap_insert :: proc(m: ^Footnote_Map, a: ^arena.Arena, def: ^Footnote_Def) -> bool {
	if m == nil || a == nil || def == nil {
		return true
	}
	// Append to ordered defs slice.
	cur_len := len(m.defs)
	if u32(cur_len) >= m.defs_cap {
		new_cap := max(int(m.defs_cap) * 2, 8)
		backing, err := arena.alloc_slice(a, ^Footnote_Def, new_cap)
		if err != nil {
			return false
		}
		if cur_len > 0 {
			copy(backing, m.defs)
		}
		m.defs = backing[:cur_len]
		m.defs_cap = u32(new_cap)
	}
	full := raw_data(m.defs)[:int(m.defs_cap)]
	full[cur_len] = def
	m.defs = full[:cur_len + 1]

	key := def.normalized_label
	if len(key) == 0 {
		return true
	}
	if len(m.entries) == 0 || (u64(m.count) + 1) * 10 > u64(len(m.entries)) * 7 {
		new_cap := max(len(m.entries) * 2, 16)
		new_entries, err := arena.alloc_slice(a, Footnote_Entry, new_cap)
		if err != nil {
			return false
		}
		mask := u64(new_cap - 1)
		for old in m.entries {
			if old.def == nil {
				continue
			}
			idx := old.hash & mask
			for new_entries[idx].def != nil {
				idx = (idx + 1) & mask
			}
			new_entries[idx] = old
		}
		m.entries = new_entries
	}

	h := xxhash.XXH3_64(transmute([]u8)key)
	if h == 0 {
		h = 1
	}
	mask := u64(len(m.entries) - 1)
	idx := h & mask
	for {
		e := &m.entries[idx]
		if e.def == nil {
			e.hash = h
			e.key = key
			e.def = def
			m.count += 1
			return true
		}
		if e.hash == h && e.key == key {
			// First definition wins.
			return true
		}
		idx = (idx + 1) & mask
	}
}

// Normalize a footnote label: ASCII case-fold to lowercase (zero-copy when already lowercase).
@(private, require_results)
normalize_footnote_label :: proc(a: ^arena.Arena, raw: string) -> (norm: string, oom: bool) {
	has_upper := false
	for i in 0 ..< len(raw) {
		if raw[i] >= 'A' && raw[i] <= 'Z' {
			has_upper = true
			break
		}
	}
	if !has_upper {
		return raw, false
	}
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return "", true
	}
	for i in 0 ..< len(raw) {
		buf[i] = ascii_to_lower(raw[i])
	}
	return string(buf), false
}

// =============================================================================
// Footnote Definition Block Matcher (`[^label]: ...`)
// =============================================================================

// Match `[^label]:` at cur.first_nonspace (indent <= 3).
// Label must be >= 1 byte with no spaces, tabs, newlines, '[', or ']'.
// Returns (label_start, label_end, after_colon_pos, ok).
@(private, require_results)
match_footnote_def_open :: proc "contextless" (
	cur: ^Line_Cursor,
) -> (
	label_start: int,
	label_end: int,
	after_colon: int,
	ok: bool,
) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	if i + 4 > end || src[i] != '[' || src[i + 1] != '^' {
		return 0, 0, 0, false
	}
	lstart := i + 2
	j := lstart
	for j < end {
		b := src[j]
		if b == ']' {
			break
		}
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '[' {
			return 0, 0, 0, false
		}
		j += 1
	}
	if j == lstart || j + 1 >= end || src[j] != ']' || src[j + 1] != ':' {
		return 0, 0, 0, false
	}
	return lstart, j, j + 2, true
}

// =============================================================================
// GFM Table Delimiter Matcher & Row Cell Splitter (GFM §4.10)
// =============================================================================

// Validate a GFM table delimiter row (`| --- | :---: | ---: |`).
// Requires at least one '|' on the line so single-column `---` remains a Setext heading / HR.
// Returns (alignments_slice_in_arena, ok).
@(private, require_results)
match_table_delimiter_row :: proc(
	p: ^Parser,
	cur: ^Line_Cursor,
) -> (
	aligns: []Table_Align,
	ok: bool,
) {
	src := cur.src
	start := cur.first_nonspace
	end := cur.line_end
	for end > start && (src[end - 1] == ' ' || src[end - 1] == '\t') {
		end -= 1
	}
	if start >= end {
		return nil, false
	}
	line := src[start:end]

	// Must contain at least one '|' (disambiguates from Setext `---` and thematic break `---`).
	if simd_find_byte(line, 0, len(line), '|') >= len(line) {
		return nil, false
	}

	// Quick reject: every byte must be one of '|', '-', ':', ' ', '\t'.
	has_dash := false
	for i in 0 ..< len(line) {
		b := line[i]
		if b == '-' {
			has_dash = true
		} else if b != '|' && b != ':' && b != ' ' && b != '\t' {
			return nil, false
		}
	}
	if !has_dash {
		return nil, false
	}

	// Strip optional leading and trailing '|'.
	inner_start := 0
	inner_end := len(line)
	if inner_start < inner_end && line[inner_start] == '|' {
		inner_start += 1
	}
	if inner_end > inner_start && line[inner_end - 1] == '|' {
		inner_end -= 1
	}
	if inner_start >= inner_end {
		return nil, false
	}
	inner := line[inner_start:inner_end]

	// Pass 1: validate every delimiter cell and count columns (zero allocations on reject!).
	col_count := 0
	pos := 0
	for {
		pipe := simd_find_byte(inner, pos, len(inner), '|')
		_, cell_ok := parse_table_align_cell(inner[pos:pipe])
		if !cell_ok {
			return nil, false
		}
		col_count += 1
		if pipe >= len(inner) {
			break
		}
		pos = pipe + 1
	}
	if col_count == 0 {
		return nil, false
	}

	// Pass 2: materialize alignments slice in arena.
	res, err := arena.alloc_slice(p.a, Table_Align, col_count)
	if err != nil {
		parser_emit_oom(p)
		return nil, false
	}
	idx := 0
	pos = 0
	for {
		pipe := simd_find_byte(inner, pos, len(inner), '|')
		al, _ := parse_table_align_cell(inner[pos:pipe])
		res[idx] = al
		idx += 1
		if pipe >= len(inner) {
			break
		}
		pos = pipe + 1
	}
	return res, true
}

@(private = "file", require_results)
parse_table_align_cell :: proc "contextless" (s: string) -> (align: Table_Align, ok: bool) {
	a := 0
	b := len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t') {
		a += 1
	}
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') {
		b -= 1
	}
	if a >= b {
		return .None, false
	}

	left_colon := false
	right_colon := false
	if s[a] == ':' {
		left_colon = true
		a += 1
	}
	if b > a && s[b - 1] == ':' {
		right_colon = true
		b -= 1
	}
	// Must have >= 1 '-' and ONLY '-' between optional colons!
	if a >= b {
		return .None, false
	}
	for i := a; i < b; i += 1 {
		if s[i] != '-' {
			return .None, false
		}
	}

	if left_colon && right_colon {
		return .Center, true
	}
	if left_colon {
		return .Left, true
	}
	if right_colon {
		return .Right, true
	}
	return .None, true
}

// Check whether s[pipe_idx] == '|' is escaped by an odd number of immediately preceding backslashes.
@(private = "file", require_results)
is_pipe_escaped :: proc "contextless" (s: string, pipe_idx: int) -> bool {
	bs := 0
	j := pipe_idx - 1
	for j >= 0 && s[j] == '\\' {
		bs += 1
		j -= 1
	}
	return (bs & 1) == 1
}

@(private = "file")
TABLE_BACKTICK_CACHE_MAX :: 128

// Per-row failed-backtick cache (mirrors inlines.odin) preventing O(N^1.5)/O(N^2)
// rescanning on unclosed backtick runs inside GFM table rows.
@(private = "file")
Table_Backtick_Cache :: struct {
	failed:       [2]u64, // 128-bit bitset for run lengths < TABLE_BACKTICK_CACHE_MAX
	failed_large: int,    // minimum length >= TABLE_BACKTICK_CACHE_MAX already known absent
}

// Find matching closing backtick run of exact length `tick_len` starting at `start` within `s[:end]`.
// Returns (index_after_closing_backticks, max_seen_run, found).
@(private = "file", require_results)
find_matching_backticks_in_row :: proc "contextless" (
	s: string,
	start: int,
	end: int,
	tick_len: int,
) -> (
	after_close: int,
	max_seen_run: int,
	found: bool,
) {
	cur := start
	for cur < end {
		bt := simd_find_byte(s, cur, end, '`')
		if bt >= end {
			return 0, max_seen_run, false
		}
		run_end := bt
		for run_end < end && s[run_end] == '`' {
			run_end += 1
		}
		run_len := run_end - bt
		if run_len > max_seen_run {
			max_seen_run = run_len
		}
		if run_len == tick_len {
			return run_end, max_seen_run, true
		}
		cur = run_end
	}
	return 0, max_seen_run, false
}

// Trim outer whitespace and optional leading / unescaped trailing pipe from a table row string.
// Returns (inner_start, inner_end) byte offsets relative to `row`.
@(private = "file", require_results)
table_row_inner_bounds :: proc "contextless" (row: string) -> (inner_start: int, inner_end: int) {
	a := 0
	b := len(row)
	for a < b && (row[a] == ' ' || row[a] == '\t') {
		a += 1
	}
	for b > a && (row[b - 1] == ' ' || row[b - 1] == '\t') {
		b -= 1
	}
	if a < b && row[a] == '|' {
		a += 1
	}
	if b > a && row[b - 1] == '|' && !is_pipe_escaped(row, b - 1) {
		b -= 1
	}
	return a, b
}

// Advance from `pos` to the next unescaped cell-splitting '|' within `row[pos:end]`,
// respecting escaped `\|` and matched inline backtick code spans.
// Uses per-row `bt_cache` so failed backtick run lengths are never rescanned.
@(private = "file", require_results)
find_next_table_pipe :: proc "contextless" (
	row: string,
	pos: int,
	end: int,
	bt_cache: ^Table_Backtick_Cache,
) -> int {
	i := pos
	for i < end {
		c := row[i]
		if c == '\\' {
			// Skip escaped punctuation (notably '\|' and '\\' and '\`').
			if i + 1 < end && is_ascii_punctuation(row[i + 1]) {
				i += 2
				continue
			}
			i += 1
			continue
		}
		if c == '`' {
			run_end := i
			for run_end < end && row[run_end] == '`' {
				run_end += 1
			}
			tick_len := run_end - i
			if tick_len < TABLE_BACKTICK_CACHE_MAX {
				word := tick_len >> 6
				bit := u64(1) << u64(tick_len & 63)
				if (bt_cache.failed[word] & bit) != 0 {
					i = run_end
					continue
				}
				if after, _, ok := find_matching_backticks_in_row(row, run_end, end, tick_len); ok {
					i = after
					continue
				}
				bt_cache.failed[word] |= bit
				i = run_end
				continue
			}
			if bt_cache.failed_large > 0 && tick_len >= bt_cache.failed_large {
				i = run_end
				continue
			}
			if after, max_seen, ok := find_matching_backticks_in_row(row, run_end, end, tick_len); ok {
				i = after
				continue
			} else {
				if bt_cache.failed_large == 0 || max_seen + 1 < bt_cache.failed_large {
					bt_cache.failed_large = max(max_seen + 1, TABLE_BACKTICK_CACHE_MAX)
				}
			}
			i = run_end
			continue
		}
		if c == '|' {
			return i
		}
		i += 1
	}
	return end
}

// Count cells in a GFM table row (zero allocations).
@(private, require_results)
count_table_row_cells :: proc "contextless" (row: string) -> int {
	a, b := table_row_inner_bounds(row)
	// Empty row like `||` has 1 empty cell; completely empty line has 0.
	if len(row) == 0 {
		return 0
	}
	if a >= b {
		// Check if the row actually contained a pipe (e.g. `||` -> 1 empty cell, `|` -> 0 cells).
		pipes := 0
		for i in 0 ..< len(row) {
			if row[i] == '|' {
				pipes += 1
			}
		}
		return 1 if pipes >= 2 else 0
	}
	bt_cache: Table_Backtick_Cache
	count := 1
	pos := a
	for pos < b {
		pipe := find_next_table_pipe(row, pos, b, &bt_cache)
		if pipe >= b {
			break
		}
		count += 1
		pos = pipe + 1
	}
	return count
}

// Unescape `\|` -> `|` inside a GFM table cell text (including inside inline code spans per GFM §4.10).
// Zero-copy when no `\|` occurs.
@(private = "file", require_results)
unescape_table_pipes :: proc(a: ^arena.Arena, s: string) -> (res: string, oom: bool) {
	has_esc_pipe := false
	for i := 0; i + 1 < len(s); i += 1 {
		if s[i] == '\\' && s[i + 1] == '|' {
			has_esc_pipe = true
			break
		}
	}
	if !has_esc_pipe {
		return s, false
	}

	buf, err := arena.alloc_slice(a, u8, len(s))
	if err != nil {
		return "", true
	}
	w := 0
	i := 0
	n := len(s)
	for i < n {
		if s[i] == '\\' && i + 1 < n && s[i + 1] == '|' {
			buf[w] = '|'
			w += 1
			i += 2
			continue
		}
		buf[w] = s[i]
		w += 1
		i += 1
	}
	return string(buf[:w]), false
}

// Materialize a Table Block_Builder into final arena-allocated ^Table -> []^Table_Row -> []^Table_Cell.
@(private, require_results)
materialize_table :: proc(p: ^Parser, b: ^Block_Builder) -> ^Table {
	num_cols := len(b.table_aligns)
	if num_cols == 0 || b.line_count == 0 {
		return nil
	}

	rows, rows_err := arena.alloc_slice(p.a, ^Table_Row, int(b.line_count))
	if rows_err != nil {
		parser_emit_oom(p)
		return nil
	}

	row_idx := 0
	for ch := b.lines_head; ch != nil && !p.oom_hit; ch = ch.next {
		is_header := row_idx == 0
		row_node := materialize_table_row(p, ch, num_cols, b.table_aligns, is_header)
		if p.oom_hit {
			return nil
		}
		rows[row_idx] = row_node
		row_idx += 1
	}

	node, err := arena.alloc_clone(p.a, Table{
		header = Node_Header{
			span = parser_span(p, b.start_offset, b.end_offset),
			id   = parser_next_id(p),
			kind = .Table,
			meta = u16(min(num_cols, int(max(u16)))),
		},
		alignments = b.table_aligns,
		rows       = rows[:row_idx],
	})
	if err != nil {
		parser_emit_oom(p)
		return nil
	}
	return node
}

@(private = "file", require_results)
materialize_table_row :: proc(
	p: ^Parser,
	ch: ^Text_Chunk,
	num_cols: int,
	aligns: []Table_Align,
	is_header: bool,
) -> ^Table_Row {
	cells, cells_err := arena.alloc_slice(p.a, ^Table_Cell, num_cols)
	if cells_err != nil {
		parser_emit_oom(p)
		return nil
	}

	row_text := ch.text
	a, b := table_row_inner_bounds(row_text)
	bt_cache: Table_Backtick_Cache
	pos := a
	col := 0

	// Split cells up to num_cols (extra cells beyond num_cols are truncated per GFM §4.10).
	for col < num_cols && !p.oom_hit {
		cell_raw_start: int
		cell_raw_end: int
		has_more := false

		if a < b && pos <= b {
			pipe := find_next_table_pipe(row_text, pos, b, &bt_cache)
			cell_raw_start = pos
			cell_raw_end = pipe
			if pipe < b {
				pos = pipe + 1
				has_more = true
			} else {
				pos = b + 1 // mark exhausted
			}
		} else {
			cell_raw_start = b
			cell_raw_end = b
		}

		// Trim spaces/tabs inside each cell.
		ts := cell_raw_start
		te := cell_raw_end
		for ts < te && (row_text[ts] == ' ' || row_text[ts] == '\t') {
			ts += 1
		}
		for te > ts && (row_text[te - 1] == ' ' || row_text[te - 1] == '\t') {
			te -= 1
		}

		cell_inlines: []Inline_Node
		if te > ts {
			cell_str, u_oom := unescape_table_pipes(p.a, row_text[ts:te])
			if u_oom {
				parser_emit_oom(p)
				return nil
			}
			cell_inlines = parse_inlines(p, cell_str, ch.src_start + u32(ts))
			if p.oom_hit {
				return nil
			}
		}

		align := aligns[col]
		cell_node, cerr := arena.alloc_clone(p.a, Table_Cell{
			header = Node_Header{
				span = parser_span(p, ch.src_start + u32(ts), ch.src_start + u32(te)),
				id   = parser_next_id(p),
				kind = .Table_Cell,
				meta = u16(align),
			},
			inlines   = cell_inlines,
			align     = align,
			is_header = is_header,
		})
		if cerr != nil {
			parser_emit_oom(p)
			return nil
		}
		cells[col] = cell_node
		col += 1

		// If there was a trailing pipe inside inner bounds, keep iterating for empty trailing cell;
		// otherwise remaining columns will be padded with empty Table_Cells automatically.
		_ = has_more
	}

	row_node, rerr := arena.alloc_clone(p.a, Table_Row{
		header = Node_Header{
			span = parser_span(p, ch.src_start, ch.src_end),
			id   = parser_next_id(p),
			kind = .Table_Row,
			meta = 1 if is_header else 0,
		},
		cells     = cells,
		is_header = is_header,
	})
	if rerr != nil {
		parser_emit_oom(p)
		return nil
	}
	return row_node
}

// =============================================================================
// GFM Task List Item Prefix (`[ ] `, `[x] `, `[X] `)
// =============================================================================

// Check whether a Paragraph's leading text begins with a GFM task list item marker.
// Returns (task_state, marker_byte_len=3, content_start_offset, ok).
@(private, require_results)
extract_task_list_prefix :: proc "contextless" (
	text: string,
) -> (
	state: Task_State,
	marker_end: int,
	content_start: int,
	ok: bool,
) {
	if len(text) < 4 || text[0] != '[' || text[2] != ']' {
		return .None, 0, 0, false
	}
	c := text[1]
	if c == ' ' {
		state = .Unchecked
	} else if c == 'x' || c == 'X' {
		state = .Checked
	} else {
		return .None, 0, 0, false
	}

	// Must be followed by at least one whitespace char (' ', '\t', '\n', '\r') per GFM §5.3.
	ws := text[3]
	if ws != ' ' && ws != '\t' && ws != '\n' && ws != '\r' {
		return .None, 0, 0, false
	}

	// Consume horizontal spaces/tabs immediately after `]` (preserve '\n'/'\r' so Soft_Break works).
	pos := 3
	for pos < len(text) && (text[pos] == ' ' || text[pos] == '\t') {
		pos += 1
	}
	return state, 3, pos, true
}

// =============================================================================
// GitHub Blockquote Alerts (`[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`)
// =============================================================================

// Match a GitHub blockquote alert tag on the first line of a Block_Quote's first Paragraph.
// Case-insensitive, allows optional trailing spaces/tabs on that line.
@(private, require_results)
match_blockquote_alert :: proc "contextless" (line: string) -> (kind: Alert_Kind, ok: bool) {
	// Trim trailing spaces/tabs.
	end := len(line)
	for end > 0 && (line[end - 1] == ' ' || line[end - 1] == '\t') {
		end -= 1
	}
	trimmed := line[:end]
	if len(trimmed) < 6 || trimmed[0] != '[' || trimmed[1] != '!' || trimmed[len(trimmed) - 1] != ']' {
		return .None, false
	}
	tag := trimmed[2:len(trimmed) - 1]
	if ascii_eq_ci(tag, "NOTE") {
		return .Note, true
	}
	if ascii_eq_ci(tag, "TIP") {
		return .Tip, true
	}
	if ascii_eq_ci(tag, "IMPORTANT") {
		return .Important, true
	}
	if ascii_eq_ci(tag, "WARNING") {
		return .Warning, true
	}
	if ascii_eq_ci(tag, "CAUTION") {
		return .Caution, true
	}
	return .None, false
}
