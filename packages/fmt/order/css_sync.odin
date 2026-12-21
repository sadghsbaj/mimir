#+vet explicit-allocators
package fmt_order

import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import css_props "mimir_css:props"
import toml "../../toml"

@(private = "file")
_MANAGED_HEADER_PREFIX :: "# mimir-template-sha256: "

// Single missing standard CSS property and its recommended semantic insertion target.
Css_Missing_Prop :: struct {
	prop_idx:          u16,
	prop_name:         string,
	group:             css_props.Css_Prop_Group,
	subgroup:          css_props.Css_Prop_Subgroup,
	target_group_idx:  int, // >= 0 existing group index in cfg.groups, or -1 to create a new [[group]]
	target_group_name: string,
	insert_after_prop: string, // existing property name in target_group, or "" for start of group
	reason:            string, // "subgroup" | "group" | "new-group"
}

// Result of diffing a validated Css_Order_Config against ALL_CSS_PROPS.
// Caller must release via `css_order_diff_destroy`.
Css_Order_Diff :: struct {
	missing: []Css_Missing_Prop,
	alloc:   mem.Allocator,
}

// Release all memory owned by `diff` and zero it.
css_order_diff_destroy :: proc(diff: ^Css_Order_Diff) {
	if diff == nil {
		return
	}
	if diff.alloc.procedure != nil {
		for m in diff.missing {
			if len(m.target_group_name) > 0 {
				delete(m.target_group_name, diff.alloc)
			}
			if len(m.insert_after_prop) > 0 {
				delete(m.insert_after_prop, diff.alloc)
			}
		}
		if diff.missing != nil {
			delete(diff.missing, diff.alloc)
		}
	}
	diff^ = {}
}

// Compute the canonical list of standard CSS properties omitted from `cfg`,
// ordered strictly by `default_order` so shorthands always precede longhands.
// Matches each missing property to the user's existing groups by:
//   1. Majority subgroup neighbor match ("subgroup")
//   2. Majority group neighbor match ("group")
//   3. New canonical [[group]] fallback ("new-group", target_group_idx = -1)
// Also clamps placement against any listed shorthand/longhand edge so merging
// is guaranteed to preserve the shorthand-before-longhand invariant.
@(require_results)
compute_css_order_diff :: proc(
	cfg: ^Css_Order_Config,
	alloc: mem.Allocator = context.allocator,
) -> Css_Order_Diff {
	diff := Css_Order_Diff{alloc = alloc}
	if cfg == nil {
		return diff
	}

	// Count missing standard properties and map canonical default_order -> prop_idx.
	order_to_idx: [css_props.CSS_PROP_COUNT]u16 = ---
	missing_count := 0
	for i in 0 ..< css_props.CSS_PROP_COUNT {
		info := css_props.ALL_CSS_PROPS[i]
		order_to_idx[info.default_order] = u16(i)
		if cfg.prop_rank[i] == CSS_RANK_UNSPECIFIED {
			missing_count += 1
		}
	}
	if missing_count == 0 {
		return diff
	}

	// Precompute per-property (group_idx, pos_in_group) and majority group per subgroup/group.
	prop_group_idx: [css_props.CSS_PROP_COUNT]i32
	prop_group_pos: [css_props.CSS_PROP_COUNT]i32
	for i in 0 ..< css_props.CSS_PROP_COUNT {
		prop_group_idx[i] = -1
		prop_group_pos[i] = -1
	}

	sg_best_group: [len(css_props.Css_Prop_Subgroup)]int
	sg_best_count: [len(css_props.Css_Prop_Subgroup)]u16
	g_best_group: [len(css_props.Css_Prop_Group)]int
	g_best_count: [len(css_props.Css_Prop_Group)]u16
	for &v in sg_best_group {
		v = -1
	}
	for &v in g_best_group {
		v = -1
	}

	for grp, gi in cfg.groups {
		sg_counts: [len(css_props.Css_Prop_Subgroup)]u16
		g_counts: [len(css_props.Css_Prop_Group)]u16
		for p_name, pi in grp.properties {
			idx, ok := css_props.lookup_css_prop_index(p_name)
			if !ok {
				continue
			}
			prop_group_idx[idx] = i32(gi)
			prop_group_pos[idx] = i32(pi)
			info := css_props.ALL_CSS_PROPS[idx]
			sg_counts[info.subgroup] += 1
			g_counts[info.group] += 1
		}
		for sg in css_props.Css_Prop_Subgroup {
			if sg_counts[sg] > sg_best_count[sg] {
				sg_best_count[sg] = sg_counts[sg]
				sg_best_group[sg] = gi
			}
		}
		for g in css_props.Css_Prop_Group {
			if g_counts[g] > g_best_count[g] {
				g_best_count[g] = g_counts[g]
				g_best_group[g] = gi
			}
		}
	}

	missing, make_err := make([]Css_Missing_Prop, missing_count, alloc)
	if make_err != .None {
		return diff
	}

	out_i := 0
	for ord in 0 ..< css_props.CSS_PROP_COUNT {
		prop_idx := order_to_idx[ord]
		if cfg.prop_rank[prop_idx] != CSS_RANK_UNSPECIFIED {
			continue
		}
		info := css_props.ALL_CSS_PROPS[prop_idx]

		target_gi := -1
		reason := "new-group"
		insert_pos := -1

		if sg_best_group[info.subgroup] >= 0 {
			target_gi = sg_best_group[info.subgroup]
			reason = "subgroup"
			insert_pos = _find_insert_pos_in_group(cfg.groups[target_gi].properties, info, match_subgroup = true)
		} else if g_best_group[info.group] >= 0 {
			target_gi = g_best_group[info.group]
			reason = "group"
			insert_pos = _find_insert_pos_in_group(cfg.groups[target_gi].properties, info, match_subgroup = false)
		}

		// Clamp against any already-listed shorthand/longhand edge so the merged config
		// ALWAYS satisfies `rank(shorthand) < rank(longhand)`.
		target_gi, insert_pos = _clamp_shorthand_bounds(
			cfg,
			prop_idx,
			target_gi,
			insert_pos,
			&prop_group_idx,
			&prop_group_pos,
		)
		if target_gi >= 0 && reason == "new-group" {
			reason = "group"
		}

		target_name := ""
		insert_after := ""
		if target_gi >= 0 && target_gi < len(cfg.groups) {
			target_name = cfg.groups[target_gi].name
			if insert_pos >= 0 && insert_pos < len(cfg.groups[target_gi].properties) {
				insert_after = cfg.groups[target_gi].properties[insert_pos]
			}
		} else {
			target_gi = -1
			target_name = css_props.group_name(info.group)
		}

		cloned_target, t_err := strings.clone(target_name, alloc)
		if t_err != .None {
			diff.missing = missing[:out_i]
			css_order_diff_destroy(&diff)
			return Css_Order_Diff{alloc = alloc}
		}
		cloned_after := ""
		if len(insert_after) > 0 {
			a_str, a_err := strings.clone(insert_after, alloc)
			if a_err != .None {
				delete(cloned_target, alloc)
				diff.missing = missing[:out_i]
				css_order_diff_destroy(&diff)
				return Css_Order_Diff{alloc = alloc}
			}
			cloned_after = a_str
		}

		missing[out_i] = Css_Missing_Prop{
			prop_idx          = prop_idx,
			prop_name         = info.name,
			group             = info.group,
			subgroup          = info.subgroup,
			target_group_idx  = target_gi,
			target_group_name = cloned_target,
			insert_after_prop = cloned_after,
			reason            = reason,
		}
		out_i += 1
	}

	diff.missing = missing[:out_i]
	return diff
}

@(private = "file", require_results)
_find_insert_pos_in_group :: proc "contextless" (
	props: []string,
	target: css_props.Css_Prop_Info,
	match_subgroup: bool,
) -> int {
	last_before := -1
	first_after := -1

	for p_name, pi in props {
		idx, ok := css_props.lookup_css_prop_index(p_name)
		if !ok {
			continue
		}
		cur := css_props.ALL_CSS_PROPS[idx]
		matched := cur.subgroup == target.subgroup if match_subgroup else cur.group == target.group
		if !matched {
			continue
		}
		if cur.default_order < target.default_order {
			last_before = pi
		} else if first_after < 0 {
			first_after = pi
		}
	}

	if last_before >= 0 {
		return last_before
	}
	if first_after >= 0 {
		return first_after - 1
	}
	return -1
}

// Ensure that inserting `prop_idx` at `(target_gi, insert_pos)` never places a shorthand
// after any already-listed transitive longhand or a longhand before any already-listed
// transitive shorthand (excluding `all`, which is outside SHORTHAND_EDGES).
@(private = "file", require_results)
_clamp_shorthand_bounds :: proc "contextless" (
	cfg: ^Css_Order_Config,
	prop_idx: u16,
	target_gi_in: int,
	insert_pos_in: int,
	prop_group_idx: ^[css_props.CSS_PROP_COUNT]i32,
	prop_group_pos: ^[css_props.CSS_PROP_COUNT]i32,
) -> (
	target_gi: int,
	insert_pos: int,
) {
	target_gi = target_gi_in
	insert_pos = insert_pos_in

	if prop_idx == css_props.CSS_PROP_ALL_INDEX {
		return target_gi, insert_pos
	}

	// Lower bound: must come AFTER every listed transitive shorthand `sh` of `prop_idx`.
	// Upper bound: must come BEFORE every listed transitive longhand `lh` of `prop_idx`.
	has_min := false
	min_gi := 0
	min_pos := -1

	has_max := false
	max_gi := len(cfg.groups)
	max_pos := 0

	prop_is_sh := css_props.is_shorthand_property(prop_idx)

	for other_i in 0 ..< css_props.CSS_PROP_COUNT {
		other := u16(other_i)
		if other == prop_idx || other == css_props.CSS_PROP_ALL_INDEX {
			continue
		}
		other_gi := int(prop_group_idx[other])
		if other_gi < 0 {
			continue
		}
		other_pos := int(prop_group_pos[other])

		if css_props.is_shorthand_property(other) && css_props.is_shorthand_of(other, prop_idx) {
			if !has_min || other_gi > min_gi || (other_gi == min_gi && other_pos > min_pos) {
				has_min = true
				min_gi = other_gi
				min_pos = other_pos
			}
		} else if prop_is_sh && css_props.is_shorthand_of(prop_idx, other) {
			// Must insert strictly BEFORE `other_pos`, i.e., after `other_pos - 1`.
			allowed_pos := other_pos - 1
			if !has_max || other_gi < max_gi || (other_gi == max_gi && allowed_pos < max_pos) {
				has_max = true
				max_gi = other_gi
				max_pos = allowed_pos
			}
		}
	}

	// Represent target_gi == -1 (append new group at end) as `len(cfg.groups)` for comparison.
	eff_gi := target_gi if target_gi >= 0 else len(cfg.groups)

	if has_max {
		if eff_gi > max_gi {
			target_gi = max_gi
			insert_pos = max_pos
			eff_gi = max_gi
		} else if eff_gi == max_gi && insert_pos > max_pos {
			insert_pos = max_pos
		}
	}

	if has_min {
		if eff_gi < min_gi {
			target_gi = min_gi
			insert_pos = min_pos
		} else if eff_gi == min_gi && insert_pos < min_pos {
			insert_pos = min_pos
		}
	}

	return target_gi, insert_pos
}

// =============================================================================
// 100% Text-Preserving TOML Merge Engine
// =============================================================================

@(private = "file")
_Text_Insert :: struct {
	offset: int,
	seq:    int,
	text:   string,
}

// Perform a 100% text-preserving merge of all properties in `diff` into `raw_toml_src`.
// Preserves all user comments, blank lines, custom group names, indentation, and existing
// property ordering untouched. Strips any stale `# mimir-template-sha256: ...` line-1 header.
// Caller owns returned `merged` string on `alloc` when `ok == true`.
@(require_results)
merge_missing_css_props :: proc(
	raw_toml_src: string,
	cfg: ^Css_Order_Config,
	diff: ^Css_Order_Diff,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> (
	merged: string,
	added: int,
	ok: bool,
) {
	if cfg == nil {
		return "", 0, false
	}

	clean_src := _strip_template_sha_header(raw_toml_src)
	if diff == nil || len(diff.missing) == 0 {
		cloned, err := strings.clone(clean_src, alloc)
		if err != nil {
			return "", 0, false
		}
		return cloned, 0, true
	}

	// Temporary scratch arena for TOML AST spans & insertion edit strings.
	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != &cfg.arena &&
		alloc.data != rawptr(scratch_arena)
	if use_ext_scratch {
		active_scratch = scratch_arena
		tmp = arena.temp_begin(active_scratch)
	} else {
		if init_err := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 512 * mem.Kilobyte,
			commit_size  = 64 * mem.Kilobyte,
		}); init_err != nil {
			return "", 0, false
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	sf, sf_err := source.from_string(CSS_ORDER_SOURCE_ID, "<css-order>", clean_src, {})
	if sf_err != nil {
		return "", 0, false
	}
	parse_res := toml.parse(active_scratch, &sf, nil)
	if parse_res.oom_hit || parse_res.has_errors || parse_res.doc == nil || parse_res.doc.root == nil {
		return "", 0, false
	}

	group_entry, has_group := toml.table_get(parse_res.doc.root, "group")
	if !has_group || group_entry.value.kind != .Array {
		return "", 0, false
	}
	group_vals := group_entry.value.array
	if len(group_vals) != len(cfg.groups) {
		return "", 0, false
	}

	nl := _detect_newline(clean_src)
	s_alloc := arena.allocator(active_scratch)

	inserts, ins_err := make([dynamic]_Text_Insert, 0, len(diff.missing) * 2, s_alloc)
	if ins_err != .None {
		return "", 0, false
	}
	seq := 0

	// 1. Collect insertions targeting existing `[[group]]` tables.
	for gi in 0 ..< len(cfg.groups) {
		if group_vals[gi].kind != .Table || group_vals[gi].table == nil {
			continue
		}
		prop_entry, has_props := toml.table_get(group_vals[gi].table, "properties")
		if !has_props || prop_entry.value.kind != .Array {
			continue
		}

		arr_span := prop_entry.value.span
		elems := prop_entry.value.array

		// Check if any missing prop targets group `gi`.
		group_has_missing := false
		for m in diff.missing {
			if m.target_group_idx == gi {
				group_has_missing = true
				break
			}
		}
		if !group_has_missing {
			continue
		}

		// Bucket missing properties for this group by anchor index (-1 = start, 0..len-1 = after elems[k]).
		// Preserve `diff.missing` order (canonical default_order) within every anchor bucket.
		num_buckets := len(elems) + 1
		bucket_counts, bc_err := arena.alloc_slice(active_scratch, int, num_buckets)
		if bc_err != nil {
			return "", 0, false
		}
		for m in diff.missing {
			if m.target_group_idx != gi {
				continue
			}
			anchor := _resolve_anchor_index(elems, m.insert_after_prop)
			bucket_counts[anchor + 1] += 1
		}

		is_multiline := _span_has_newline(clean_src, arr_span)
		elem_indent := _detect_array_indent(clean_src, elems)

		for bi in 0 ..< num_buckets {
			if bucket_counts[bi] == 0 {
				continue
			}
			anchor := bi - 1

			// Gather missing property names for this anchor in canonical order.
			names, n_err := arena.alloc_slice(active_scratch, string, bucket_counts[bi])
			if n_err != nil {
				return "", 0, false
			}
			ni := 0
			for m in diff.missing {
				if m.target_group_idx != gi {
					continue
				}
				if _resolve_anchor_index(elems, m.insert_after_prop) == anchor {
					names[ni] = m.prop_name
					ni += 1
				}
			}

			if !_plan_array_insert(
				clean_src,
				arr_span,
				elems,
				anchor,
				names[:ni],
				is_multiline,
				elem_indent,
				nl,
				active_scratch,
				&inserts,
				&seq,
			) {
				return "", 0, false
			}
			added += ni
		}
	}

	// 2. Append any `target_group_idx == -1` properties as new `[[group]]` sections at EOF,
	// grouped in canonical Css_Prop_Group order.
	has_new_groups := false
	for m in diff.missing {
		if m.target_group_idx < 0 {
			has_new_groups = true
			break
		}
	}
	if has_new_groups {
		sb: strings.Builder
		strings.builder_init(&sb, s_alloc)

		// Ensure clean blank-line separation before the first appended [[group]].
		trimmed_len := len(clean_src)
		for trimmed_len > 0 && (clean_src[trimmed_len - 1] == ' ' || clean_src[trimmed_len - 1] == '\t') {
			trimmed_len -= 1
		}
		if trimmed_len > 0 {
			if clean_src[trimmed_len - 1] != '\n' {
				strings.write_string(&sb, nl)
				strings.write_string(&sb, nl)
			} else if trimmed_len >= 2 && clean_src[trimmed_len - 2] != '\n' &&
				!(trimmed_len >= 3 && clean_src[trimmed_len - 2] == '\r' && clean_src[trimmed_len - 3] == '\n') {
				strings.write_string(&sb, nl)
			}
		}

		first_new_group := true
		for g in css_props.Css_Prop_Group {
			group_count := 0
			for m in diff.missing {
				if m.target_group_idx < 0 && m.group == g {
					group_count += 1
				}
			}
			if group_count == 0 {
				continue
			}

			if !first_new_group {
				strings.write_string(&sb, nl)
			}
			first_new_group = false

			strings.write_string(&sb, "[[group]]")
			strings.write_string(&sb, nl)
			strings.write_string(&sb, `name = "`)
			strings.write_string(&sb, css_props.group_name(g))
			strings.write_byte(&sb, '"')
			strings.write_string(&sb, nl)
			strings.write_string(&sb, "properties = [")
			strings.write_string(&sb, nl)
			for m in diff.missing {
				if m.target_group_idx < 0 && m.group == g {
					strings.write_string(&sb, `  "`)
					strings.write_string(&sb, m.prop_name)
					strings.write_string(&sb, `",`)
					strings.write_string(&sb, nl)
					added += 1
				}
			}
			strings.write_byte(&sb, ']')
			strings.write_string(&sb, nl)
		}

		_, app_err := append(&inserts, _Text_Insert{
			offset = len(clean_src),
			seq    = seq,
			text   = strings.to_string(sb),
		})
		if app_err != .None {
			return "", 0, false
		}
		seq += 1
	}

	// 3. Apply all non-overlapping text insertions in a single O(N) pass.
	slice.sort_by(inserts[:], proc(a, b: _Text_Insert) -> bool {
		if a.offset != b.offset {
			return a.offset < b.offset
		}
		return a.seq < b.seq
	})

	total_len := len(clean_src)
	for ins in inserts {
		total_len += len(ins.text)
	}

	out_buf, out_err := make([]u8, total_len, alloc)
	if out_err != .None {
		return "", 0, false
	}

	w := 0
	cursor := 0
	for ins in inserts {
		off := clamp(ins.offset, cursor, len(clean_src))
		if off > cursor {
			copy(out_buf[w:], clean_src[cursor:off])
			w += off - cursor
		}
		if len(ins.text) > 0 {
			copy(out_buf[w:], ins.text)
			w += len(ins.text)
		}
		cursor = off
	}
	if cursor < len(clean_src) {
		copy(out_buf[w:], clean_src[cursor:])
		w += len(clean_src) - cursor
	}

	return string(out_buf[:w]), added, true
}

// =============================================================================
// Text-Preserving Insertion Helpers
// =============================================================================

@(private = "file", require_results)
_strip_template_sha_header :: proc "contextless" (src: string) -> string {
	PREFIX_LEN :: len(_MANAGED_HEADER_PREFIX)
	if len(src) < PREFIX_LEN || src[:PREFIX_LEN] != _MANAGED_HEADER_PREFIX {
		return src
	}
	for i := PREFIX_LEN; i < len(src); i += 1 {
		if src[i] == '\n' {
			return src[i + 1:]
		}
	}
	return ""
}

@(private = "file", require_results)
_detect_newline :: proc "contextless" (src: string) -> string {
	for i := 0; i + 1 < len(src); i += 1 {
		if src[i] == '\r' && src[i + 1] == '\n' {
			return "\r\n"
		}
		if src[i] == '\n' {
			return "\n"
		}
	}
	return "\n"
}

@(private = "file", require_results)
_span_has_newline :: proc "contextless" (src: string, span: sp.Span) -> bool {
	if !sp.is_valid(span) {
		return false
	}
	lo := min(int(span.start), len(src))
	hi := min(int(span.end), len(src))
	for i := lo; i < hi; i += 1 {
		if src[i] == '\n' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_detect_array_indent :: proc "contextless" (src: string, elems: []toml.Value) -> string {
	if len(elems) == 0 {
		return "  "
	}
	start := min(int(elems[0].span.start), len(src))
	line_start := start
	for line_start > 0 && src[line_start - 1] != '\n' {
		line_start -= 1
	}
	// Verify every byte between line_start and start is horizontal whitespace.
	for i := line_start; i < start; i += 1 {
		if src[i] != ' ' && src[i] != '\t' {
			return "  "
		}
	}
	if start > line_start {
		return src[line_start:start]
	}
	return "  "
}

@(private = "file", require_results)
_resolve_anchor_index :: proc "contextless" (elems: []toml.Value, insert_after_prop: string) -> int {
	if len(insert_after_prop) == 0 {
		return -1
	}
	for elem, i in elems {
		if elem.kind == .String && elem.str_val == insert_after_prop {
			return i
		}
	}
	return len(elems) - 1
}

@(private = "file", require_results)
_plan_array_insert :: proc(
	src: string,
	arr_span: sp.Span,
	elems: []toml.Value,
	anchor: int,
	names: []string,
	is_multiline: bool,
	indent: string,
	nl: string,
	scratch: ^arena.Arena,
	inserts: ^[dynamic]_Text_Insert,
	seq: ^int,
) -> bool {
	if len(names) == 0 || !sp.is_valid(arr_span) || arr_span.end <= arr_span.start + 1 {
		return false
	}

	s_alloc := arena.allocator(scratch)
	arr_open := int(arr_span.start) // index of '['
	arr_close := int(arr_span.end) - 1 // index of ']'

	if is_multiline {
		// Build "\n<indent>\"p1\",\n<indent>\"p2\"," block.
		sb: strings.Builder
		strings.builder_init(&sb, s_alloc)
		for name in names {
			strings.write_string(&sb, nl)
			strings.write_string(&sb, indent)
			strings.write_byte(&sb, '"')
			strings.write_string(&sb, name)
			strings.write_string(&sb, `",`)
		}
		block_text := strings.to_string(sb)

		if anchor < 0 {
			// Insert right after '[' (past any same-line comment on the '[' line).
			pos := _advance_to_eol_before_limit(src, arr_open + 1, arr_close)
			if len(elems) > 0 && int(elems[0].span.start) < pos {
				// `elems[0]` sits on the same line as `[` (e.g. `properties = ["margin-top",\n ...]`).
				// Insert BEFORE `elems[0].span.start` and break `elems[0]` onto its own indented line
				// so prepended shorthands always precede existing longhands.
				prep_sb: strings.Builder
				strings.builder_init(&prep_sb, s_alloc)
				strings.write_string(&prep_sb, block_text)
				strings.write_string(&prep_sb, nl)
				strings.write_string(&prep_sb, indent)
				_, err := append(inserts, _Text_Insert{
					offset = int(elems[0].span.start),
					seq    = seq^,
					text   = strings.to_string(prep_sb),
				})
				if err != .None {
					return false
				}
				seq^ += 1
				return true
			}
			_, err := append(inserts, _Text_Insert{offset = pos, seq = seq^, text = block_text})
			if err != .None {
				return false
			}
			seq^ += 1
			return true
		}

		elem_end := int(elems[anchor].span.end)
		eol := _advance_to_eol_before_limit(src, elem_end, arr_close)

		// Handle mixed arrays where the next element sits on the SAME line as elems[anchor].
		if anchor + 1 < len(elems) && int(elems[anchor + 1].span.start) < eol {
			next_start := int(elems[anchor + 1].span.start)
			comma_pos := elem_end
			for i := elem_end; i < next_start; i += 1 {
				if src[i] == ',' {
					comma_pos = i + 1
					break
				}
			}
			inline_sb: strings.Builder
			strings.builder_init(&inline_sb, s_alloc)
			for name in names {
				strings.write_string(&inline_sb, ` "`)
				strings.write_string(&inline_sb, name)
				strings.write_string(&inline_sb, `",`)
			}
			_, inl_err := append(inserts, _Text_Insert{offset = comma_pos, seq = seq^, text = strings.to_string(inline_sb)})
			if inl_err != .None {
				return false
			}
			seq^ += 1
			return true
		}

		// Check whether a comma already follows elems[anchor] before '#' / newline / ']'.
		has_comma := false
		scan := elem_end
		for scan < arr_close {
			c := src[scan]
			if c == ',' {
				has_comma = true
				break
			}
			if c == '#' || c == '\n' || c == '\r' {
				break
			}
			scan += 1
		}
		if !has_comma {
			_, c_err := append(inserts, _Text_Insert{offset = elem_end, seq = seq^, text = ","})
			if c_err != .None {
				return false
			}
			seq^ += 1
		}

		// Preserve any inline `# comment` on elems[anchor]'s line before inserting new lines.
		_, b_err := append(inserts, _Text_Insert{offset = eol, seq = seq^, text = block_text})
		if b_err != .None {
			return false
		}
		seq^ += 1
		return true
	}

	// Single-line array: properties = [...]
	if len(elems) == 0 {
		sb: strings.Builder
		strings.builder_init(&sb, s_alloc)
		for name, i in names {
			if i > 0 {
				strings.write_string(&sb, ", ")
			}
			strings.write_byte(&sb, '"')
			strings.write_string(&sb, name)
			strings.write_byte(&sb, '"')
		}
		_, err := append(inserts, _Text_Insert{offset = arr_open + 1, seq = seq^, text = strings.to_string(sb)})
		if err != .None {
			return false
		}
		seq^ += 1
		return true
	}

	if anchor < 0 {
		sb: strings.Builder
		strings.builder_init(&sb, s_alloc)
		for name in names {
			strings.write_byte(&sb, '"')
			strings.write_string(&sb, name)
			strings.write_string(&sb, `", `)
		}
		_, err := append(inserts, _Text_Insert{offset = int(elems[0].span.start), seq = seq^, text = strings.to_string(sb)})
		if err != .None {
			return false
		}
		seq^ += 1
		return true
	}

	elem_end := int(elems[anchor].span.end)
	next_limit := int(elems[anchor + 1].span.start) if anchor + 1 < len(elems) else arr_close
	comma_pos := -1
	for i := elem_end; i < next_limit; i += 1 {
		if src[i] == ',' {
			comma_pos = i
			break
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, s_alloc)
	if comma_pos >= 0 {
		for name in names {
			strings.write_string(&sb, ` "`)
			strings.write_string(&sb, name)
			strings.write_string(&sb, `",`)
		}
		_, err := append(inserts, _Text_Insert{offset = comma_pos + 1, seq = seq^, text = strings.to_string(sb)})
		if err != .None {
			return false
		}
		seq^ += 1
		return true
	}

	// Last element in single-line array without trailing comma.
	for name in names {
		strings.write_string(&sb, `, "`)
		strings.write_string(&sb, name)
		strings.write_byte(&sb, '"')
	}
	_, err := append(inserts, _Text_Insert{offset = elem_end, seq = seq^, text = strings.to_string(sb)})
	if err != .None {
		return false
	}
	seq^ += 1
	return true
}

@(private = "file", require_results)
_advance_to_eol_before_limit :: proc "contextless" (src: string, start: int, limit: int) -> int {
	pos := min(start, limit)
	for pos < limit {
		c := src[pos]
		if c == '\n' || c == '\r' {
			break
		}
		pos += 1
	}
	return pos
}
