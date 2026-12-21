#+vet explicit-allocators
package mimir_config

import "core:io"
import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import sp "mimir:span"
import toml "../toml"

// Outcome of merge_config_with_template.
Config_Merge_Status :: enum u8 {
	Ok                   = 0, // merged additions applied in memory and passed strict validation
	No_Changes           = 1, // nothing missing to add and existing config passed strict validation
	Project_Parse_Error  = 2, // project mimir.toml failed TOML parsing
	Template_Parse_Error = 3, // template mimir.toml failed TOML parsing
	Validation_Failed    = 4, // merged (or unchanged) config failed strict parse_and_validate_bytes
	OOM                  = 5,
}

// Options controlling safe additive config merging.
Config_Merge_Options :: struct {
	// When true, ONLY insert Missing_Required keys (and [workspace] if missing); never add optional sections/keys.
	required_only: bool,
}

// Single added key or section recorded by merge_config_with_template.
Config_Merge_Addition :: struct {
	section:    string, // static schema section name
	key:        string, // static schema key name, or "" when is_section == true
	is_section: bool,
}

// Output of merge_config_with_template; caller must destroy via config_merge_result_destroy.
Config_Merge_Result :: struct {
	status:         Config_Merge_Status,
	merged:         string,
	additions:      []Config_Merge_Addition,
	added_keys:     int,
	added_sections: int,
	validated_cfg:  Config,
	allocator:      mem.Allocator,
}

// Release all memory owned by res and zero res.
config_merge_result_destroy :: proc(res: ^Config_Merge_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		if len(res.merged) > 0 {
			delete(res.merged, res.allocator)
		}
		if res.additions != nil {
			delete(res.additions, res.allocator)
		}
	}
	config_destroy(&res.validated_cfg)
	res^ = {}
}

// Perform a strictly additive, comment-preserving merge of missing schema/template keys and
// sections into project_content without modifying, reordering, or deleting ANY existing user
// values, comments, blank lines, or [[overrides]] blocks.
//
// Runs strict in-memory validation via parse_and_validate_bytes BEFORE returning .Ok:
// if validation fails, returns .Validation_Failed with exact diagnostics in res.validated_cfg
// so callers NEVER write an invalid mimir.toml to disk.
//
// Does NOT forge a clean `# mimir-template-sha256:` header on user-modified files.
@(require_results)
merge_config_with_template :: proc(
	config_path: string,
	project_content: string,
	template_content: string,
	opts: Config_Merge_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> Config_Merge_Result {
	res: Config_Merge_Result
	res.allocator = allocator

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}) != nil {
		res.status = .OOM
		return res
	}
	defer arena.destroy(&parse_arena)

	proj_res := toml.parse_string(&parse_arena, project_content)
	if proj_res.has_errors || proj_res.oom_hit || proj_res.doc == nil || proj_res.doc.root == nil {
		cfg, _ := parse_and_validate_bytes(config_path, transmute([]u8)project_content, allocator)
		res.validated_cfg = cfg
		res.status = .Project_Parse_Error
		return res
	}

	tpl_res := toml.parse_string(&parse_arena, template_content)
	if tpl_res.has_errors || tpl_res.oom_hit || tpl_res.doc == nil || tpl_res.doc.root == nil {
		res.status = .Template_Parse_Error
		return res
	}

	proj_root := proj_res.doc.root
	tpl_root := tpl_res.doc.root
	nl := _detect_newline(project_content)

	_Text_Insert :: struct {
		offset: int,
		order:  int,
		text:   string,
	}

	inserts, ins_err := make([dynamic]_Text_Insert, 0, 8, allocator)
	if ins_err != .None {
		res.status = .OOM
		return res
	}
	defer {
		for ins in inserts {
			if len(ins.text) > 0 {
				delete(ins.text, allocator)
			}
		}
		delete(inserts)
	}

	additions, add_err := make([dynamic]Config_Merge_Addition, 0, 16, allocator)
	if add_err != .None {
		res.status = .OOM
		return res
	}
	defer delete(additions)

	missing_sections, ms_err := make([dynamic]string, 0, 4, allocator)
	if ms_err != .None {
		res.status = .OOM
		return res
	}
	defer {
		for s in missing_sections {
			if len(s) > 0 {
				delete(s, allocator)
			}
		}
		delete(missing_sections)
	}

	order_seq := 0

	// 1. Inspect every registered schema section in canonical order.
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		proj_tbl, has_proj := toml.table_get_table(proj_root, spec.name)
		_, has_proj_any := toml.table_get(proj_root, spec.name)
		tpl_tbl, has_tpl := toml.table_get_table(tpl_root, spec.name)

		if !has_proj_any {
			should_add_section := spec.required || (!opts.required_only && has_tpl)
			if !should_add_section {
				continue
			}

			sec_block, blk_ok := _build_missing_section_block(
				template_content,
				tpl_root,
				tpl_tbl,
				spec,
				nl,
				allocator,
			)
			if !blk_ok {
				res.status = .OOM
				return res
			}
			if _, a_err := append(&missing_sections, sec_block); a_err != .None {
				delete(sec_block, allocator)
				res.status = .OOM
				return res
			}
			if _, a_err := append(&additions, Config_Merge_Addition{
				section    = spec.name,
				key        = "",
				is_section = true,
			}); a_err != .None {
				res.status = .OOM
				return res
			}
			res.added_sections += 1
			continue
		}

		if !has_proj {
			// Project has a non-table entry under a section name (type error); let strict validator reject it.
			continue
		}

		// Handle implicit super-table (e.g. user wrote `[lint.rules]` without `[lint]`).
		if proj_tbl.kind == .Implicit_Super || sp.is_none(proj_tbl.header_span) {
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			added_here := 0
			for &field in spec.fields {
				if field.kind == .Table {
					continue
				}
				if toml.table_has_key(proj_tbl, field.name) {
					continue
				}
				in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
				if !field.required && (opts.required_only || !in_tpl) {
					continue
				}
				if added_here == 0 {
					strings.write_byte(&sb, '[')
					strings.write_string(&sb, spec.name)
					strings.write_byte(&sb, ']')
				}
				strings.write_string(&sb, nl)
				_append_key_assignment_line(&sb, template_content, tpl_tbl, spec.name, field.name, nl)
				if _, a_err := append(&additions, Config_Merge_Addition{
					section    = spec.name,
					key        = field.name,
					is_section = false,
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				res.added_keys += 1
				added_here += 1
			}
			if added_here > 0 {
				blk := strings.to_string(sb)
				if _, a_err := append(&missing_sections, blk); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
			} else {
				strings.builder_destroy(&sb)
			}
			continue
		}

		// Standard existing [section]: collect missing keys to append at the exact end of this section's body.
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		added_here := 0

		insert_pos := _find_existing_section_insert_offset(project_content, proj_root, proj_tbl)
		needs_leading_nl := insert_pos == len(project_content) && (insert_pos > 0 && project_content[insert_pos - 1] != '\n')

		for &field in spec.fields {
			if field.kind == .Table {
				continue
			}
			if toml.table_has_key(proj_tbl, field.name) {
				continue
			}
			in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
			if !field.required && (opts.required_only || !in_tpl) {
				continue
			}

			if added_here == 0 && needs_leading_nl {
				strings.write_string(&sb, nl)
			}
			_append_key_assignment_line(&sb, template_content, tpl_tbl, spec.name, field.name, nl)
			strings.write_string(&sb, nl)

			if _, a_err := append(&additions, Config_Merge_Addition{
				section    = spec.name,
				key        = field.name,
				is_section = false,
			}); a_err != .None {
				strings.builder_destroy(&sb)
				res.status = .OOM
				return res
			}
			res.added_keys += 1
			added_here += 1
		}

		if added_here > 0 {
			ins_text := strings.to_string(sb)
			if _, a_err := append(&inserts, _Text_Insert{
				offset = insert_pos,
				order  = order_seq,
				text   = ins_text,
			}); a_err != .None {
				strings.builder_destroy(&sb)
				res.status = .OOM
				return res
			}
			order_seq += 1
		} else {
			strings.builder_destroy(&sb)
		}
	}

	// 2. Place any completely missing sections cleanly before the first [[overrides]] block (or at EOF).
	if len(missing_sections) > 0 {
		ov_pos, has_ov := _find_first_overrides_insert_offset(project_content, proj_root)
		sec_offset := ov_pos if has_ov else len(project_content)

		sb: strings.Builder
		strings.builder_init(&sb, allocator)

		if sec_offset > 0 {
			// Ensure exactly one blank line precedes the newly inserted section(s).
			trailing_nls := _count_trailing_newlines(project_content[:sec_offset])
			if trailing_nls == 0 {
				strings.write_string(&sb, nl)
				strings.write_string(&sb, nl)
			} else if trailing_nls == 1 {
				strings.write_string(&sb, nl)
			}
		}

		for blk, bi in missing_sections {
			if bi > 0 {
				strings.write_string(&sb, nl)
				strings.write_string(&sb, nl)
			}
			strings.write_string(&sb, blk)
		}

		if has_ov {
			// Ensure a clean blank line separates the inserted section(s) from the following [[overrides]] block.
			strings.write_string(&sb, nl)
			strings.write_string(&sb, nl)
		} else {
			strings.write_string(&sb, nl)
		}

		sec_text := strings.to_string(sb)
		if _, a_err := append(&inserts, _Text_Insert{
			offset = sec_offset,
			order  = order_seq,
			text   = sec_text,
		}); a_err != .None {
			strings.builder_destroy(&sb)
			res.status = .OOM
			return res
		}
		order_seq += 1
	}

	// 3. If nothing to add, still run strict validation so broken configs are caught cleanly.
	if len(inserts) == 0 {
		cfg, st := parse_and_validate_bytes(config_path, transmute([]u8)project_content, allocator)
		res.validated_cfg = cfg
		if st == .Ok && cfg.valid {
			res.status = .No_Changes
		} else {
			res.status = .Validation_Failed
		}
		return res
	}

	// 4. Sort inserts stably by (offset, order) and stitch verbatim original slices + inserts.
	for i := 1; i < len(inserts); i += 1 {
		cur := inserts[i]
		j := i - 1
		for j >= 0 && (inserts[j].offset > cur.offset || (inserts[j].offset == cur.offset && inserts[j].order > cur.order)) {
			inserts[j + 1] = inserts[j]
			j -= 1
		}
		inserts[j + 1] = cur
	}

	total_cap := len(project_content)
	for ins in inserts {
		total_cap += len(ins.text)
	}
	out_sb: strings.Builder
	if _, b_err := strings.builder_init_len_cap(&out_sb, 0, total_cap, allocator); b_err != .None {
		res.status = .OOM
		return res
	}

	cursor := 0
	for ins in inserts {
		off := clamp(ins.offset, cursor, len(project_content))
		if off > cursor {
			strings.write_string(&out_sb, project_content[cursor:off])
		}
		strings.write_string(&out_sb, ins.text)
		cursor = off
	}
	if cursor < len(project_content) {
		strings.write_string(&out_sb, project_content[cursor:])
	}
	merged_str := strings.to_string(out_sb)

	// 5. Mandatory strict in-memory pre-write validation before ever allowing a write to disk.
	cfg, st := parse_and_validate_bytes(config_path, transmute([]u8)merged_str, allocator)
	res.validated_cfg = cfg
	res.merged = merged_str

	add_slice, sl_err := make([]Config_Merge_Addition, len(additions), allocator)
	if sl_err == .None {
		copy(add_slice, additions[:])
		res.additions = add_slice
	}

	if st != .Ok || !cfg.valid {
		res.status = .Validation_Failed
		return res
	}

	res.status = .Ok
	return res
}

// =============================================================================
// Unified Diff Preview Helper (Self-Contained, Zero Leaks)
// =============================================================================

@(private = "file")
_DIFF_CONTEXT_LINES :: 3

@(private = "file")
_DIFF_MAX_DP_CELLS :: 4_000_000 // ~16 MiB cap before graceful fallback

@(private = "file")
_Diff_Op_Kind :: enum u8 {
	Equal  = 0,
	Delete = 1,
	Insert = 2,
}

@(private = "file")
_Diff_Op :: struct {
	kind:    _Diff_Op_Kind,
	old_idx: int,
	new_idx: int,
}

// Write a deterministic standard unified diff (`--- a/<path>`, `+++ b/<path>`, `@@ ... @@`)
// with 3 lines of context. Writes nothing when old_text == new_text.
@(require_results)
write_config_unified_diff :: proc(
	w: io.Writer,
	path: string,
	old_text: string,
	new_text: string,
	allocator: mem.Allocator = context.allocator,
) -> io.Error {
	if old_text == new_text {
		return .None
	}

	old_lines, old_ends_nl, old_ok := _split_diff_lines(old_text, allocator)
	if !old_ok {
		return .Unknown
	}
	defer delete(old_lines, allocator)

	new_lines, new_ends_nl, new_ok := _split_diff_lines(new_text, allocator)
	if !new_ok {
		return .Unknown
	}
	defer delete(new_lines, allocator)

	n_old := len(old_lines)
	n_new := len(new_lines)

	prefix := 0
	min_len := min(n_old, n_new)
	for prefix < min_len && _diff_line_eq(old_lines, prefix, old_ends_nl, new_lines, prefix, new_ends_nl) {
		prefix += 1
	}

	suffix := 0
	rem_min := min(n_old - prefix, n_new - prefix)
	for suffix < rem_min &&
		_diff_line_eq(old_lines, n_old - 1 - suffix, old_ends_nl, new_lines, n_new - 1 - suffix, new_ends_nl) {
		suffix += 1
	}

	ops, ops_err := make([dynamic]_Diff_Op, 0, max(n_old, n_new) + 8, allocator)
	if ops_err != .None {
		return .Unknown
	}
	defer delete(ops)

	for i in 0 ..< prefix {
		_, _ = append(&ops, _Diff_Op{kind = .Equal, old_idx = i, new_idx = i})
	}

	old_mid := old_lines[prefix:n_old - suffix]
	new_mid := new_lines[prefix:n_new - suffix]
	old_mid_ends_nl := true if suffix > 0 else old_ends_nl
	new_mid_ends_nl := true if suffix > 0 else new_ends_nl
	if len(old_mid) > 0 || len(new_mid) > 0 {
		if !_diff_middle_lcs(&ops, old_mid, old_mid_ends_nl, new_mid, new_mid_ends_nl, prefix, prefix, allocator) {
			return .Unknown
		}
	}

	old_suf_start := n_old - suffix
	new_suf_start := n_new - suffix
	for i in 0 ..< suffix {
		_, _ = append(&ops, _Diff_Op{
			kind    = .Equal,
			old_idx = old_suf_start + i,
			new_idx = new_suf_start + i,
		})
	}

	_diff_write_str(w, "--- a/") or_return
	_diff_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return
	_diff_write_str(w, "+++ b/") or_return
	_diff_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return

	n_ops := len(ops)
	i := 0
	for i < n_ops {
		for i < n_ops && ops[i].kind == .Equal {
			i += 1
		}
		if i >= n_ops {
			break
		}

		hunk_start := max(i - _DIFF_CONTEXT_LINES, 0)
		hunk_end := i
		for hunk_end < n_ops {
			for hunk_end < n_ops && ops[hunk_end].kind != .Equal {
				hunk_end += 1
			}
			eq_start := hunk_end
			for hunk_end < n_ops && ops[hunk_end].kind == .Equal {
				hunk_end += 1
			}
			eq_len := hunk_end - eq_start
			if hunk_end >= n_ops {
				hunk_end = min(eq_start + _DIFF_CONTEXT_LINES, n_ops)
				break
			}
			if eq_len > 2 * _DIFF_CONTEXT_LINES {
				hunk_end = eq_start + _DIFF_CONTEXT_LINES
				break
			}
		}

		_write_diff_hunk(w, ops[hunk_start:hunk_end], old_lines, new_lines, old_ends_nl, new_ends_nl) or_return
		i = hunk_end
	}

	return .None
}

// =============================================================================
// Internal Merge & Offset Helpers
// =============================================================================

@(private = "file", require_results)
_detect_newline :: proc "contextless" (s: string) -> string {
	for i := 0; i + 1 < len(s); i += 1 {
		if s[i] == '\r' && s[i + 1] == '\n' {
			return "\r\n"
		}
		if s[i] == '\n' {
			return "\n"
		}
	}
	return "\n"
}

@(private = "file", require_results)
_count_trailing_newlines :: proc "contextless" (s: string) -> int {
	count := 0
	p := len(s)
	for p > 0 {
		if s[p - 1] == '\n' {
			count += 1
			p -= 1
			if p > 0 && s[p - 1] == '\r' {
				p -= 1
			}
		} else {
			break
		}
	}
	return count
}

@(private = "file")
_write_normalized_newlines :: proc(sb: ^strings.Builder, text: string, nl: string) {
	i := 0
	n := len(text)
	for i < n {
		if text[i] == '\r' && i + 1 < n && text[i + 1] == '\n' {
			strings.write_string(sb, nl)
			i += 2
		} else if text[i] == '\n' {
			strings.write_string(sb, nl)
			i += 1
		} else {
			strings.write_byte(sb, text[i])
			i += 1
		}
	}
}

@(private = "file")
_append_key_assignment_line :: proc(
	sb: ^strings.Builder,
	tpl_src: string,
	tpl_tbl: ^toml.Table,
	section: string,
	key: string,
	nl: string,
) {
	if raw_line, ok := _extract_template_entry_line(tpl_src, tpl_tbl, key); ok {
		_write_normalized_newlines(sb, raw_line, nl)
		return
	}
	strings.write_string(sb, key)
	strings.write_string(sb, " = ")
	if def, ok := _schema_default_toml(section, key); ok {
		strings.write_string(sb, def)
	}
}

@(private = "file", require_results)
_build_missing_section_block :: proc(
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_tbl: ^toml.Table,
	spec: ^Section_Spec,
	nl: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	sb: strings.Builder
	if _, err := strings.builder_init_len_cap(&sb, 0, 128, allocator); err != .None {
		return "", false
	}

	if tpl_tbl != nil {
		if raw_blk, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_tbl); ok {
			_write_normalized_newlines(&sb, raw_blk, nl)
			return strings.to_string(sb), true
		}
	}

	// Fallback: synthesize canonical section from schema.odin defaults.
	strings.write_byte(&sb, '[')
	strings.write_string(&sb, spec.name)
	strings.write_byte(&sb, ']')
	for &f in spec.fields {
		if f.kind == .Table {
			continue
		}
		if !f.required && spec.name != "map" {
			continue
		}
		if def, ok := _schema_default_toml(spec.name, f.name); ok {
			strings.write_string(&sb, nl)
			strings.write_string(&sb, f.name)
			strings.write_string(&sb, " = ")
			strings.write_string(&sb, def)
		}
	}
	return strings.to_string(sb), true
}

// Find the exact byte offset at the end of an existing [section]'s own body (after its last direct
// entry's line including any inline comment, strictly before any sub-table or next [section] header).
@(private = "file", require_results)
_find_existing_section_insert_offset :: proc(
	src: string,
	root: ^toml.Table,
	tbl: ^toml.Table,
) -> int {
	hdr_start := int(tbl.header_span.start)
	next_hdr := _find_next_table_header_pos(root, hdr_start, len(src))

	last_end := int(tbl.header_span.end)
	for &e in tbl.entries {
		if e.value.kind == .Table && e.value.table != nil &&
		   (e.value.table.kind == .Standard || e.value.table.kind == .Implicit_Super) {
			continue
		}
		if !sp.is_none(e.span) {
			e_end := int(e.span.end)
			if e_end > last_end && e_end <= next_hdr {
				last_end = e_end
			}
		}
	}

	return _line_full_end(src, last_end)
}

// Find the exact byte offset right before the first `[[overrides]]` block (keeping any directly
// attached `# ...` comment lines immediately preceding `[[overrides]]` attached to it).
@(private = "file", require_results)
_find_first_overrides_insert_offset :: proc(
	src: string,
	root: ^toml.Table,
) -> (
	offset: int,
	found: bool,
) {
	ov_entry, ok := toml.table_get(root, "overrides")
	if !ok || ov_entry.value.kind != .Array || len(ov_entry.value.array) == 0 {
		return len(src), false
	}

	min_pos := len(src)
	has_pos := false
	for &elem in ov_entry.value.array {
		if elem.kind == .Table && elem.table != nil && !sp.is_none(elem.table.header_span) {
			p := int(elem.table.header_span.start)
			if !has_pos || p < min_pos {
				min_pos = p
				has_pos = true
			}
		}
	}
	if !has_pos {
		return len(src), false
	}

	// Move to the beginning of the `[[overrides]]` line.
	line_start := min_pos
	for line_start > 0 && src[line_start - 1] != '\n' {
		line_start -= 1
	}

	// Walk backward over immediately attached comment lines (`# ...`) directly above `[[overrides]]`.
	attach := line_start
	for attach > 0 {
		prev_end := attach - 1 // points at '\n'
		if prev_end > 0 && src[prev_end - 1] == '\r' {
			prev_end -= 1
		}
		prev_start := prev_end
		for prev_start > 0 && src[prev_start - 1] != '\n' {
			prev_start -= 1
		}
		// Inspect first non-whitespace byte on previous line.
		p := prev_start
		for p < prev_end && (src[p] == ' ' || src[p] == '\t') {
			p += 1
		}
		if p < prev_end && src[p] == '#' {
			attach = prev_start
			continue
		}
		break
	}

	return attach, true
}

// =============================================================================
// Internal Unified Diff Implementation
// =============================================================================

@(private = "file", require_results)
_diff_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write_string(w, s)
	return err
}

@(private = "file", require_results)
_split_diff_lines :: proc(
	text: string,
	allocator: mem.Allocator,
) -> (
	lines: []string,
	ends_with_nl: bool,
	ok: bool,
) {
	if len(text) == 0 {
		return nil, true, true
	}

	ends_with_nl = text[len(text) - 1] == '\n'
	count := 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			count += 1
		}
	}
	if !ends_with_nl {
		count += 1
	}

	out, err := make([]string, count, allocator)
	if err != .None {
		return nil, false, false
	}

	idx := 0
	start := 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			end := i
			if end > start && text[end - 1] == '\r' {
				end -= 1
			}
			out[idx] = text[start:end]
			idx += 1
			start = i + 1
		}
	}
	if start < len(text) {
		end := len(text)
		if end > start && text[end - 1] == '\r' {
			end -= 1
		}
		out[idx] = text[start:end]
	}
	return out, ends_with_nl, true
}

@(private = "file", require_results)
_diff_line_eq :: #force_inline proc "contextless" (
	old_lines: []string,
	oi: int,
	old_ends_nl: bool,
	new_lines: []string,
	ni: int,
	new_ends_nl: bool,
) -> bool {
	if old_lines[oi] != new_lines[ni] {
		return false
	}
	old_has_nl := old_ends_nl || oi + 1 < len(old_lines)
	new_has_nl := new_ends_nl || ni + 1 < len(new_lines)
	return old_has_nl == new_has_nl
}

@(private = "file", require_results)
_diff_middle_lcs :: proc(
	ops: ^[dynamic]_Diff_Op,
	old_mid: []string,
	old_ends_nl: bool,
	new_mid: []string,
	new_ends_nl: bool,
	old_base: int,
	new_base: int,
	allocator: mem.Allocator,
) -> bool {
	m := len(old_mid)
	n := len(new_mid)
	if m == 0 {
		for j in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}
	if n == 0 {
		for i in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
		}
		return true
	}

	// Guard DP table size for pathological huge files.
	if i64(m + 1) * i64(n + 1) > _DIFF_MAX_DP_CELLS {
		for i in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
		}
		for j in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}

	stride := n + 1
	dp, dp_err := make([]u32, (m + 1) * stride, allocator)
	if dp_err != .None {
		return false
	}
	defer delete(dp, allocator)

	for i := m - 1; i >= 0; i -= 1 {
		for j := n - 1; j >= 0; j -= 1 {
			if _diff_line_eq(old_mid, i, old_ends_nl, new_mid, j, new_ends_nl) {
				dp[i * stride + j] = dp[(i + 1) * stride + (j + 1)] + 1
			} else {
				down := dp[(i + 1) * stride + j]
				right := dp[i * stride + (j + 1)]
				dp[i * stride + j] = down if down >= right else right
			}
		}
	}

	i := 0
	j := 0
	for i < m || j < n {
		if i < m && j < n && _diff_line_eq(old_mid, i, old_ends_nl, new_mid, j, new_ends_nl) {
			if _, err := append(ops, _Diff_Op{kind = .Equal, old_idx = old_base + i, new_idx = new_base + j}); err != .None {
				return false
			}
			i += 1
			j += 1
		} else if i < m && (j == n || dp[(i + 1) * stride + j] >= dp[i * stride + (j + 1)]) {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
			i += 1
		} else {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
			j += 1
		}
	}
	return true
}

@(private = "file", require_results)
_write_diff_hunk :: proc(
	w: io.Writer,
	hunk: []_Diff_Op,
	old_lines: []string,
	new_lines: []string,
	old_ends_nl: bool,
	new_ends_nl: bool,
) -> io.Error {
	old_count := 0
	new_count := 0
	old_start := -1
	new_start := -1

	for op in hunk {
		switch op.kind {
		case .Equal:
			if old_start < 0 {
				old_start = op.old_idx + 1
			}
			if new_start < 0 {
				new_start = op.new_idx + 1
			}
			old_count += 1
			new_count += 1
		case .Delete:
			if old_start < 0 {
				old_start = op.old_idx + 1
			}
			old_count += 1
		case .Insert:
			if new_start < 0 {
				new_start = op.new_idx + 1
			}
			new_count += 1
		}
	}

	if old_start < 0 {
		old_start = 0
	}
	if new_start < 0 {
		new_start = 0
	}

	buf: [32]u8 = ---
	_diff_write_str(w, "@@ -") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(old_start), 10)) or_return
	_diff_write_str(w, ",") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(old_count), 10)) or_return
	_diff_write_str(w, " +") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(new_start), 10)) or_return
	_diff_write_str(w, ",") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(new_count), 10)) or_return
	_diff_write_str(w, " @@\n") or_return

	for op in hunk {
		switch op.kind {
		case .Equal:
			io.write_byte(w, ' ') or_return
			_diff_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == len(old_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Delete:
			io.write_byte(w, '-') or_return
			_diff_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == len(old_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Insert:
			io.write_byte(w, '+') or_return
			_diff_write_str(w, new_lines[op.new_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !new_ends_nl && op.new_idx == len(new_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		}
	}
	return .None
}
