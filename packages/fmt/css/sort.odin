#+vet explicit-allocators
package fmt_css

import "base:intrinsics"
import "mimir:arena"
import css_ast "mimir_css:ast"
import css_props "mimir_css:props"
import ir "mimir_fmt:ir"
import fmt_order "mimir_fmt:order"

@(private = "file")
_SORT_RANK_TOP :: u32(0)

@(private = "file")
_SORT_RANK_BOTTOM :: u32(0xFFFF_FFFE)

@(private = "file")
_INLINE_RUN_CAP :: 64

@(private = "file")
_Decl_Sort_Meta :: struct {
	name:        string,
	base_name:   string, // vendor-prefix-stripped name (or name itself if unprefixed)
	rank:        u32,
	prop_idx:    u16,    // index in css_props.ALL_CSS_PROPS, or CSS_RANK_UNSPECIFIED
	is_custom:   bool,
	is_preserve: bool,   // unlisted property under unspecified = "preserve" (acts as barrier)
}

@(private = "file")
_Decl_Slot :: struct {
	decl:              ^css_ast.Declaration,
	meta:              _Decl_Sort_Meta,
	lead_start:        int, // full leading comment range [lead_start, lead_end)
	attach_lead_start: int, // directly attached leading comments [attach_lead_start, lead_end)
	lead_end:          int,
	inner_start:       int,
	inner_end:         int,
	trail_start:       int,
	trail_end:         int,
	orig_end:          u32, // max(decl.span.end, last trailing comment end)
	has_ignore:        bool,
}

// =============================================================================
// Public-in-Package Entry Points for Sorted Declaration Runs
// =============================================================================

// Emits a contiguous run of CSS declarations with cascade-safe min-rank topological sorting,
// preserving all leading, inner, and same-line trailing comments and respecting barriers
// (`mimir-fmt-ignore`, `unspecified = "preserve"`, and blank-line-detached section comments).
@(private = "package")
emit_sorted_decl_run :: proc(
	f: ^Formatter,
	decls: []^css_ast.Declaration,
	close_pos: u32,
	run_limit: u32,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	n := len(decls)
	if n == 0 || f.b.oom_hit {
		return
	}

	// Fast path: 1 declaration needs no reordering; delegate directly to existing block entry emitter.
	if n == 1 {
		d := decls[0]
		if d != nil {
			_emit_single_decl_direct(f, d, close_pos, has_emitted, prev_end)
		}
		return
	}

	// Allocate slot metadata (zero heap alloc for typical blocks <= 64 declarations).
	stack_slots: [_INLINE_RUN_CAP]_Decl_Slot = ---
	slots: []_Decl_Slot
	if n <= _INLINE_RUN_CAP {
		slots = stack_slots[:n]
	} else {
		alloc_slots, err := arena.alloc_slice(f.a, _Decl_Slot, n)
		if err != nil {
			f.b.oom_hit = true
			return
		}
		slots = alloc_slots
	}

	// 1. Partition comments in [f.comment_idx, final_ci) across slots in original source order.
	ci := f.comment_idx
	for i in 0 ..< n {
		d := decls[i]
		next_start := decls[i + 1].span.start if i + 1 < n else run_limit

		lead_start := ci
		has_ignore := false
		for ci < len(f.comments) && f.comments[ci].span.end <= d.span.start {
			if ir.has_ignore_directive(slice_span(f.src, f.comments[ci].span)) {
				has_ignore = true
			}
			ci += 1
		}
		lead_end := ci

		// Split leading comments into detached header comments [lead_start, attach_lead_start)
		// and directly-attached comments [attach_lead_start, lead_end) that move with `d`.
		attach_lead_start := _split_attached_leading(f, lead_start, lead_end, d.span.start)

		inner_start := ci
		for ci < len(f.comments) && f.comments[ci].span.end <= d.span.end {
			ci += 1
		}
		inner_end := ci

		trail_start := ci
		orig_end := d.span.end
		for ci < len(f.comments) {
			c := f.comments[ci]
			if c.span.end > next_start {
				break
			}
			if has_newline_between(f.src, orig_end, c.span.start) {
				break
			}
			if ir.has_ignore_directive(slice_span(f.src, c.span)) {
				break
			}
			if c.kind != .Line && !_only_ws_and_comments_until_eol_or_limit(f.src, f.comments[ci + 1:], c.span.end, close_pos) {
				break
			}
			ci += 1
			orig_end = c.span.end
			if c.kind == .Line || is_multiline_comment(f.src, c) {
				break
			}
		}
		trail_end := ci

		slots[i] = _Decl_Slot{
			decl              = d,
			meta              = _classify_decl(f.src, d, f.css_order),
			lead_start        = lead_start,
			attach_lead_start = attach_lead_start,
			lead_end          = lead_end,
			inner_start       = inner_start,
			inner_end         = inner_end,
			trail_start       = trail_start,
			trail_end         = trail_end,
			orig_end          = orig_end,
			has_ignore        = has_ignore,
		}
	}
	final_ci := ci

	// 2. Split into sortable sub-runs around barriers:
	//    - `mimir-fmt-ignore` declarations
	//    - unlisted declarations under `unspecified = "preserve"`
	//    - blank-line-detached section header comments before declaration i > seg_start
	seg_start := 0
	for i in 0 ..< n {
		has_detached_before := i > seg_start && slots[i].attach_lead_start > slots[i].lead_start
		is_barrier := slots[i].has_ignore || slots[i].meta.is_preserve

		if has_detached_before && i > seg_start {
			_emit_sorted_subrun(f, slots[seg_start:i], has_emitted, prev_end)
			seg_start = i
		}
		if is_barrier {
			if i > seg_start {
				_emit_sorted_subrun(f, slots[seg_start:i], has_emitted, prev_end)
			}
			_emit_barrier_slot(f, &slots[i], has_emitted, prev_end)
			seg_start = i + 1
		}
	}
	if seg_start < n {
		_emit_sorted_subrun(f, slots[seg_start:n], has_emitted, prev_end)
	}

	// Advance global comment cursor to the exact end of the partitioned run.
	f.comment_idx = final_ci
}

// =============================================================================
// Sub-Run Topological Sort & Comment-Preserving Emission
// =============================================================================

@(private = "file")
_emit_single_decl_direct :: proc(
	f: ^Formatter,
	decl: ^css_ast.Declaration,
	close_pos: u32,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	if has_emitted^ {
		next_target := _next_target_start(f, decl.span.start)
		if ir.has_blank_line_between(f.src, prev_end^, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}

	ignore_item := _emit_leading_comments(f, decl.span.start, is_first = !has_emitted^)
	if ignore_item {
		_emit_ignored_span(f, decl.span)
	} else {
		emit_declaration(f, decl, with_semicolon = true)
	}

	prev_end^ = _emit_same_line_trailing_comments(f, decl.span.end, close_pos)
	has_emitted^ = true
}

@(private = "file")
_emit_sorted_subrun :: proc(
	f: ^Formatter,
	slots: []_Decl_Slot,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	k := len(slots)
	if k == 0 || f.b.oom_hit {
		return
	}

	// Emit separator before the sub-run (preserving blank line from preceding rule/barrier).
	first_slot := &slots[0]
	first_orig_start := first_slot.decl.span.start
	if first_slot.lead_start < first_slot.lead_end {
		first_orig_start = f.comments[first_slot.lead_start].span.start
	}
	if has_emitted^ {
		if ir.has_blank_line_between(f.src, prev_end^, first_orig_start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}

	// Emit any detached header comments that preceded slots[0] before a blank line.
	if first_slot.lead_start < first_slot.attach_lead_start {
		_emit_comment_slice(f, first_slot.lead_start, first_slot.attach_lead_start)
		ir.doc_empty_line(&f.b)
	}

	// Compute deterministic cascade-safe permutation via min-rank Kahn's topological sort.
	stack_perm: [_INLINE_RUN_CAP]int = ---
	perm: []int
	if k <= _INLINE_RUN_CAP {
		perm = stack_perm[:k]
	} else {
		alloc_perm, err := arena.alloc_slice(f.a, int, k)
		if err != nil {
			f.b.oom_hit = true
			return
		}
		perm = alloc_perm
	}

	if k == 1 {
		perm[0] = 0
	} else if !_kahn_sort_slots(f.a, slots, perm) {
		f.b.oom_hit = true
		return
	}

	// Emit declarations in sorted order, moving each declaration's attached leading,
	// inner, and same-line trailing comments atomically with it.
	for step in 0 ..< k {
		if step > 0 {
			ir.doc_hardline(&f.b)
		}
		_emit_slot_body(f, &slots[perm[step]], emit_detached = false)
	}

	prev_end^ = slots[k - 1].orig_end
	has_emitted^ = true
}

@(private = "file")
_emit_barrier_slot :: proc(
	f: ^Formatter,
	slot: ^_Decl_Slot,
	has_emitted: ^bool,
	prev_end: ^u32,
) {
	first_orig_start := slot.decl.span.start
	if slot.lead_start < slot.lead_end {
		first_orig_start = f.comments[slot.lead_start].span.start
	}
	if has_emitted^ {
		if ir.has_blank_line_between(f.src, prev_end^, first_orig_start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}

	_emit_slot_body(f, slot, emit_detached = true)
	prev_end^ = slot.orig_end
	has_emitted^ = true
}

@(private = "file")
_emit_slot_body :: proc(f: ^Formatter, slot: ^_Decl_Slot, emit_detached: bool) {
	saved_comments := f.comments

	if emit_detached && slot.lead_start < slot.attach_lead_start {
		_emit_comment_slice(f, slot.lead_start, slot.attach_lead_start)
		ir.doc_empty_line(&f.b)
	}

	if slot.attach_lead_start < slot.lead_end {
		_emit_comment_slice(f, slot.attach_lead_start, slot.lead_end)
		ir.doc_hardline(&f.b)
	}

	// Bind formatter's comment window strictly to this declaration's inner comments.
	f.comments = saved_comments[slot.inner_start:slot.inner_end]
	f.comment_idx = 0
	if slot.has_ignore {
		emit_verbatim_normalized(f, slice_span(f.src, slot.decl.span))
		for f.comment_idx < len(f.comments) {
			f.comment_idx += 1
			ir.doc_comment_marker(&f.b)
		}
	} else {
		emit_declaration(f, slot.decl, with_semicolon = true)
		// Defensive: ensure zero inner comment loss even on unusual comment positions.
		for f.comment_idx < len(f.comments) {
			c := f.comments[f.comment_idx]
			f.comment_idx += 1
			ir.doc_space(&f.b)
			emit_comment(f, c)
		}
	}
	f.comments = saved_comments

	// Emit same-line trailing comments attached to this declaration.
	for ti := slot.trail_start; ti < slot.trail_end; ti += 1 {
		c := saved_comments[ti]
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
		} else {
			ir.doc_space(&f.b)
			emit_comment(f, c)
		}
	}
}

@(private = "file")
_emit_comment_slice :: proc(f: ^Formatter, start_idx, end_idx: int) {
	first := true
	prev_end: u32 = 0
	prev_was_line := false
	prev_was_multiline := false

	for ci := start_idx; ci < end_idx; ci += 1 {
		c := f.comments[ci]
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else if prev_was_line || prev_was_multiline || has_newline_between(f.src, prev_end, c.span.start) {
				ir.doc_hardline(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}
		emit_comment(f, c)
		prev_end = c.span.end
		prev_was_line = (c.kind == .Line)
		prev_was_multiline = is_multiline_comment(f.src, c)
		first = false
	}
}

// =============================================================================
// Cascade-Safe Deterministic Min-Rank Kahn's Topological Sort
// =============================================================================

// Computes a deterministic topological permutation of `slots` into `out_perm`:
// - For every pair (i < j) where `_decls_overlap_cascade(i, j)` is true, i strictly precedes j.
// - At each step, selects the available (in_degree == 0) declaration with minimum (rank, orig_idx).
// - Mathematically guaranteed 100% idempotent because `_decls_overlap_cascade` is symmetric.
@(private = "file", require_results)
_kahn_sort_slots :: proc(a: ^arena.Arena, slots: []_Decl_Slot, out_perm: []int) -> bool {
	k := len(slots)
	if k <= _INLINE_RUN_CAP {
		in_deg: [_INLINE_RUN_CAP]u16
		emitted: [_INLINE_RUN_CAP]bool
		edges: [_INLINE_RUN_CAP]u64

		for i in 0 ..< k {
			for j in i + 1 ..< k {
				if _decls_overlap_cascade(&slots[i].meta, &slots[j].meta) {
					#no_bounds_check edges[i] |= u64(1) << uint(j)
					#no_bounds_check in_deg[j] += 1
				}
			}
		}

		for step in 0 ..< k {
			best := -1
			for i in 0 ..< k {
				#no_bounds_check if emitted[i] || in_deg[i] != 0 {
					continue
				}
				#no_bounds_check if best < 0 || slots[i].meta.rank < slots[best].meta.rank {
					best = i
				}
			}
			#no_bounds_check emitted[best] = true
			#no_bounds_check out_perm[step] = best
			#no_bounds_check mask := edges[best]
			for mask != 0 {
				j := int(intrinsics.count_trailing_zeros(mask))
				#no_bounds_check in_deg[j] -= 1
				mask &= mask - 1
			}
		}
		return true
	}

	// Large-block fallback (> 64 declarations): O(k) arena memory, O(k^2) time.
	in_deg, deg_err := arena.alloc_slice(a, u32, k)
	if deg_err != nil {
		return false
	}
	emitted, em_err := arena.alloc_slice(a, bool, k)
	if em_err != nil {
		return false
	}

	for i in 0 ..< k {
		for j in i + 1 ..< k {
			if _decls_overlap_cascade(&slots[i].meta, &slots[j].meta) {
				in_deg[j] += 1
			}
		}
	}

	for step in 0 ..< k {
		best := -1
		for i in 0 ..< k {
			if emitted[i] || in_deg[i] != 0 {
				continue
			}
			if best < 0 || slots[i].meta.rank < slots[best].meta.rank {
				best = i
			}
		}
		emitted[best] = true
		out_perm[step] = best
		for j in best + 1 ..< k {
			if !emitted[j] && _decls_overlap_cascade(&slots[best].meta, &slots[j].meta) {
				in_deg[j] -= 1
			}
		}
	}
	return true
}

// =============================================================================
// Property Classification, Vendor Prefix Stripping & Cascade Overlap
// =============================================================================

@(private = "file", require_results)
_classify_decl :: proc "contextless" (
	src: string,
	decl: ^css_ast.Declaration,
	order: ^fmt_order.Css_Order_Config,
) -> _Decl_Sort_Meta {
	name := decl.name
	if len(name) == 0 {
		name = slice_span(src, decl.name_span)
	}

	is_custom := (.Is_Custom_Property in decl.flags) || (len(name) >= 2 && name[0] == '-' && name[1] == '-')
	if is_custom {
		meta := _Decl_Sort_Meta{
			name      = name,
			base_name = name,
			prop_idx  = fmt_order.CSS_RANK_UNSPECIFIED,
			is_custom = true,
		}
		if order.custom_prop_rank != fmt_order.CSS_RANK_UNSPECIFIED {
			meta.rank = u32(order.custom_prop_rank) + 1
		} else {
			_apply_unspecified_rank(&meta, order.unspecified)
		}
		return meta
	}

	// Standard CSS property lookup (ASCII case-insensitive).
	if idx, ok := css_props.lookup_css_prop_index(name); ok {
		meta := _Decl_Sort_Meta{
			name      = name,
			base_name = css_props.ALL_CSS_PROPS[idx].name,
			prop_idx  = idx,
		}
		r := order.prop_rank[idx]
		if r != fmt_order.CSS_RANK_UNSPECIFIED {
			meta.rank = u32(r) + 1
		} else {
			_apply_unspecified_rank(&meta, order.unspecified)
		}
		return meta
	}

	// Vendor-prefixed property: strip prefix and look up standard base property so e.g.
	// `-webkit-backdrop-filter` sorts right alongside `backdrop-filter` while preserving
	// cascade order via identical `prop_idx`.
	if stripped, has_vendor := _strip_vendor_prefix(name); has_vendor {
		if idx, ok := css_props.lookup_css_prop_index(stripped); ok {
			meta := _Decl_Sort_Meta{
				name      = name,
				base_name = css_props.ALL_CSS_PROPS[idx].name,
				prop_idx  = idx,
			}
			r := order.prop_rank[idx]
			if r != fmt_order.CSS_RANK_UNSPECIFIED {
				meta.rank = u32(r) + 1
			} else {
				_apply_unspecified_rank(&meta, order.unspecified)
			}
			return meta
		}
		meta := _Decl_Sort_Meta{
			name      = name,
			base_name = stripped,
			prop_idx  = fmt_order.CSS_RANK_UNSPECIFIED,
		}
		_apply_unspecified_rank(&meta, order.unspecified)
		return meta
	}

	// Unknown / non-standard property.
	meta := _Decl_Sort_Meta{
		name      = name,
		base_name = name,
		prop_idx  = fmt_order.CSS_RANK_UNSPECIFIED,
	}
	_apply_unspecified_rank(&meta, order.unspecified)
	return meta
}

@(private = "file")
_apply_unspecified_rank :: #force_inline proc "contextless" (
	meta: ^_Decl_Sort_Meta,
	mode: fmt_order.Unspecified_Mode,
) {
	switch mode {
	case .Top:
		meta.rank = _SORT_RANK_TOP
	case .Bottom:
		meta.rank = _SORT_RANK_BOTTOM
	case .Preserve:
		meta.rank = _SORT_RANK_BOTTOM
		meta.is_preserve = true
	}
}

// Symmetric predicate: returns true iff swapping `a` and `b` could change CSS cascade semantics.
@(private = "file", require_results)
_decls_overlap_cascade :: proc "contextless" (a, b: ^_Decl_Sort_Meta) -> bool {
	// Custom properties: CSS custom property names are case-sensitive (`--foo` != `--Foo`).
	if a.is_custom || b.is_custom {
		return a.is_custom && b.is_custom && a.name == b.name
	}

	// Both resolved to known standard CSS properties (including vendor-prefixed -> base).
	if a.prop_idx != fmt_order.CSS_RANK_UNSPECIFIED && b.prop_idx != fmt_order.CSS_RANK_UNSPECIFIED {
		return css_props.props_overlap_cascade(a.prop_idx, b.prop_idx)
	}

	// Per CSS Cascading 4, `all` resets every non-custom property (including vendor/unknown)
	// except `direction` and `unicode-bidi`.
	if a.prop_idx == css_props.CSS_PROP_ALL_INDEX || b.prop_idx == css_props.CSS_PROP_ALL_INDEX {
		return true
	}

	// Unknown or unmapped vendor properties: preserve relative order if identical name or shared base.
	if _ascii_iequal(a.name, b.name) {
		return true
	}
	if _ascii_iequal(a.base_name, b.base_name) {
		return true
	}
	return false
}

@(private = "file", require_results)
_strip_vendor_prefix :: proc "contextless" (name: string) -> (stripped: string, ok: bool) {
	if len(name) < 5 || name[0] != '-' {
		return name, false
	}
	prefixes := [6]string{"-webkit-", "-moz-", "-ms-", "-o-", "-apple-", "-khtml-"}
	for p in prefixes {
		if len(name) > len(p) && _ascii_has_iprefix(name, p) {
			return name[len(p):], true
		}
	}
	return name, false
}

@(private = "file", require_results)
_ascii_lower_byte :: #force_inline proc "contextless" (c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c + 32
	}
	return c
}

@(private = "file", require_results)
_ascii_has_iprefix :: proc "contextless" (s, lower_prefix: string) -> bool #no_bounds_check {
	if len(s) < len(lower_prefix) {
		return false
	}
	for i in 0 ..< len(lower_prefix) {
		if _ascii_lower_byte(s[i]) != lower_prefix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_ascii_iequal :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if _ascii_lower_byte(a[i]) != _ascii_lower_byte(b[i]) {
			return false
		}
	}
	return true
}

// =============================================================================
// Comment Partition Helpers
// =============================================================================

// Splits `[lead_start, lead_end)` into detached header comments `[lead_start, attach_start)`
// and directly-attached comments `[attach_start, lead_end)` with no blank line separating
// them from `decl_start`.
@(private = "file", require_results)
_split_attached_leading :: proc "contextless" (
	f: ^Formatter,
	lead_start: int,
	lead_end: int,
	decl_start: u32,
) -> int {
	if lead_start >= lead_end {
		return lead_end
	}
	// If there is a blank line between the last leading comment and the declaration itself,
	// ALL leading comments in [lead_start, lead_end) are detached header/section comments.
	if ir.has_blank_line_between(f.src, f.comments[lead_end - 1].span.end, decl_start) {
		return lead_end
	}
	attach := lead_end - 1
	for attach > lead_start {
		if ir.has_blank_line_between(f.src, f.comments[attach - 1].span.end, f.comments[attach].span.start) {
			break
		}
		attach -= 1
	}
	return attach
}

@(private = "file", require_results)
_only_ws_and_comments_until_eol_or_limit :: proc "contextless" (
	src: string,
	rest_comments: []css_ast.Comment,
	start_off: u32,
	limit_off: u32,
) -> bool #no_bounds_check {
	n := u32(len(src))
	pos := min(start_off, n)
	limit := min(limit_off, n)
	bytes := transmute([]u8)src
	ci := 0

	for pos < limit {
		for ci < len(rest_comments) && rest_comments[ci].span.end <= pos {
			ci += 1
		}
		if ci < len(rest_comments) && rest_comments[ci].span.start == pos {
			if rest_comments[ci].kind == .Line {
				return true
			}
			pos = min(rest_comments[ci].span.end, limit)
			continue
		}
		c := bytes[pos]
		if c == '\n' || c == '\r' {
			return true
		}
		if c != ' ' && c != '\t' {
			return false
		}
		pos += 1
	}
	return true
}
