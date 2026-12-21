#+vet explicit-allocators
package mimir_svelte

import "base:runtime"
import "core:mem"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"
import html "../html"

// =============================================================================
// Public API — Svelte Scoped CSS Unused Selector Matcher
// =============================================================================

// Alias for H5250 so callers referencing either spelling resolve identically.
DIAG_H_SVELTE_UNUSED_CSS_SELECTOR :: DIAG_H_SVELTE_CSS_UNUSED_SELECTOR

// Single scoped CSS selector that matched zero elements in the Svelte template.
Unused_Css_Selector :: struct {
	rule_id:      css_syntax.Rule_Id,
	selector_idx: u32,
	span:         sp.Span,
	canonical:    string,
}

// Configuration for `match_scoped_css`.
Css_Match_Options :: struct {
	emit_diagnostics: bool,
}

CSS_MATCH_OPTIONS_DEFAULT :: Css_Match_Options{
	emit_diagnostics = true,
}

// Result of matching a Svelte component's scoped `<style>` rules against its template.
Css_Match_Result :: struct {
	unused:        []Unused_Css_Selector,
	matched_count: u32,
	total_checked: u32,
	oom_hit:       bool,
}

// Match every scoped CSS style rule in `doc.style` / `css_sem` against the Svelte template in `doc`.
// All intermediate and returned buffers are allocated exclusively in `a`.
// When `opts.emit_diagnostics` is true and `bag != nil`, pushes `DIAG_H_SVELTE_CSS_UNUSED_SELECTOR`
// (`.Warning`) with the exact host `.svelte` byte span for each unused selector.
@(require_results)
match_scoped_css :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	css_sem: ^css_semantic.Semantic_Model,
	bag: ^diag.Diag_Bag = nil,
	opts: Css_Match_Options = CSS_MATCH_OPTIONS_DEFAULT,
) -> Css_Match_Result {
	if doc == nil || css_sem == nil || doc.style == nil || !doc.style.parsed || doc.style.parse.sheet == nil {
		return {}
	}
	if a == nil {
		return Css_Match_Result{oom_hit = true}
	}

	sheet := doc.style.parse.sheet
	if len(css_sem.rules) == 0 || sheet.node_count == 0 {
		return {}
	}

	alloc := arena.allocator(a)

	// 1. Single pre-pass: flatten template elements into compact arena-backed Match_Node index.
	tidx: _Template_Index
	if !_template_index_build(&tidx, a, doc, alloc) {
		return Css_Match_Result{oom_hit = true}
	}

	// 2. Index CSS AST Style_Rule pointers by dense Node_Id for O(1) rule lookup.
	style_rules, sr_err := make([]^css_ast.Style_Rule, int(sheet.node_count), alloc)
	if sr_err != nil {
		return Css_Match_Result{oom_hit = true}
	}
	_index_css_style_rules(sheet.items, style_rules, 0)

	// Precomputed nesting-expanded Complex_Selectors per Rule_Id (parents always precede children).
	expanded_by_rule, exp_err := make([][]css_ast.Complex_Selector, len(css_sem.rules), alloc)
	if exp_err != nil {
		return Css_Match_Result{oom_hit = true}
	}

	unused_list, ul_err := make([dynamic]Unused_Css_Selector, 0, 8, alloc)
	if ul_err != nil {
		return Css_Match_Result{oom_hit = true}
	}

	mctx := _Match_Ctx{
		nodes               = tidx.nodes[:],
		render_parents      = tidx.render_parents[:],
		render_prev_sibs    = tidx.render_prev_sibs[:],
		render_any_prev_sib = tidx.render_any_prev_sib,
		alloc               = alloc,
	}

	matched_count: u32 = 0
	total_checked: u32 = 0
	oom_hit := false

	for r_i in 0 ..< len(css_sem.rules) {
		rule_id := css_syntax.Rule_Id(r_i)
		if css_sem.rules.kind[rule_id] != .Style {
			continue
		}

		ast_rule := _lookup_style_rule(style_rules, css_sem.rules.node_id[rule_id])
		if ast_rule == nil {
			continue
		}

		// Svelte 5 `:global { ... }` blocks and all rules nested inside them are never unused.
		if _rule_or_ancestor_is_global_block(css_sem, style_rules, rule_id) {
			continue
		}

		parent_style_id := _find_enclosing_style_rule(css_sem, rule_id)
		parent_expanded: []css_ast.Complex_Selector
		if !css_syntax.rule_id_is_none(parent_style_id) && int(parent_style_id) < len(expanded_by_rule) {
			parent_expanded = expanded_by_rule[parent_style_id]
		}

		resolved_sels := css_semantic.rule_selectors(css_sem, rule_id)

		rule_expanded, re_err := make([dynamic]css_ast.Complex_Selector, 0, len(ast_rule.selectors), alloc)
		if re_err != nil {
			oom_hit = true
			break
		}

		for sel, sel_idx in ast_rule.selectors {
			if .Has_Bogus in sel.flags || len(sel.compounds) == 0 {
				continue
			}

			variants, v_ok := _expand_selector_variants(alloc, sel, parent_expanded)
			if !v_ok {
				oom_hit = true
				break
			}

			// Record expanded variants for nested descendant rules (bounded to prevent DoS).
			for v in variants {
				if len(rule_expanded) >= MAX_EXPANDED_MATCH_SELECTORS {
					break
				}
				if _, aerr := append(&rule_expanded, v); aerr != nil {
					oom_hit = true
					break
				}
			}
			if oom_hit {
				break
			}

			// Skip selectors that are entirely global, `::view-transition*`, or `:host*`.
			all_skipped := true
			for v in variants {
				if !_selector_should_skip(v) {
					all_skipped = false
					break
				}
			}
			if all_skipped {
				continue
			}

			total_checked += 1

			is_matched := false
			for v in variants {
				if _selector_should_skip(v) {
					is_matched = true
					break
				}
				if _match_selector_in_template(&mctx, v, parent_expanded) {
					is_matched = true
					break
				}
				if mctx.oom_hit {
					oom_hit = true
					break
				}
			}
			if oom_hit {
				break
			}

			if is_matched {
				matched_count += 1
				continue
			}

			canonical := _lookup_canonical_selector(resolved_sels, sel.span, sel_idx)
			entry := Unused_Css_Selector{
				rule_id      = rule_id,
				selector_idx = u32(sel_idx),
				span         = sel.span,
				canonical    = canonical,
			}
			if _, aerr := append(&unused_list, entry); aerr != nil {
				oom_hit = true
				break
			}

			if opts.emit_diagnostics && bag != nil {
				diag.bag_push(
					bag,
					diag.Diagnostic{
						span      = sel.span,
						source_id = doc.source_id,
						code      = DIAG_H_SVELTE_CSS_UNUSED_SELECTOR,
						severity  = .Warning,
						tag       = "svelte.css_unused_selector",
						found     = canonical,
						hint      = "selector does not match any element in template",
					},
				)
			}
		}

		if oom_hit {
			break
		}
		expanded_by_rule[rule_id] = rule_expanded[:]
	}

	return Css_Match_Result{
		unused        = unused_list[:] if len(unused_list) > 0 else nil,
		matched_count = matched_count,
		total_checked = total_checked,
		oom_hit       = oom_hit || mctx.oom_hit,
	}
}

// =============================================================================
// Internal Limits & Template Element Index Structures
// =============================================================================

@(private = "file")
MAX_TEMPLATE_INDEX_DEPTH :: int(MAX_HARD_DEPTH)

@(private = "file")
MAX_CSS_RULE_INDEX_DEPTH :: 512

@(private = "file")
MAX_MATCH_DEPTH :: 64

@(private = "file")
MAX_EXPANDED_MATCH_SELECTORS :: 64

@(private = "file")
MAX_FRONTIER_SIZE :: 64

@(private = "file")
MAX_SELECTOR_MATCH_STEPS :: 16384

@(private = "file")
MAX_CLASS_EXPR_DEPTH :: 32

@(private = "file")
Match_Attr :: struct {
	name_lower: string,
	value:      string,
	is_dynamic: bool,
}

@(private = "file")
Match_Node :: struct {
	prev_siblings:     []i32,
	tag_lower:         string,
	static_classes:    []string,
	directive_classes: []string,
	static_id:         string,
	attrs:             []Match_Attr,
	node_id:           Node_Id,
	parent_idx:        i32,
	snippet_host_idx:  i32,
	prev_single:       i32, // >= 0 (or < -1 each sentinel) when exactly 1 prev sibling and prev_siblings == nil; -1 when none or using prev_siblings slice
	branch_group_id:   u32,
	is_dynamic_tag:    bool,
	has_dynamic_class: bool,
	has_expr_class:    bool,
	has_static_id:     bool,
	has_dynamic_id:    bool,
	has_spread:        bool,
	in_each:           bool,
	in_snippet:        bool,
	any_prev_sibling:  bool,
}

#assert(size_of(Match_Node) == 128)

@(private = "file")
_FRONTIER_INLINE_CAP :: 8

@(private = "file")
_Frontier :: struct {
	inline_buf: [_FRONTIER_INLINE_CAP]i32,
	heap:       [dynamic]i32,
	inline_len: i32,
	use_heap:   bool,
	overflowed: bool,
}

@(private = "file", require_results)
_frontier_slice :: #force_inline proc "contextless" (f: ^_Frontier) -> []i32 {
	if f.use_heap {
		return f.heap[:]
	}
	return f.inline_buf[:f.inline_len]
}

@(private = "file", require_results)
_node_has_prev_sibs :: #force_inline proc "contextless" (n: ^Match_Node) -> bool {
	return n.prev_single != -1 || len(n.prev_siblings) > 0
}

@(private = "file", require_results)
_node_prev_sibs :: #force_inline proc "contextless" (n: ^Match_Node, single_buf: ^[1]i32) -> []i32 {
	if n.prev_single != -1 {
		single_buf[0] = n.prev_single
		return single_buf[:]
	}
	return n.prev_siblings
}

@(private = "file")
_Template_Index :: struct {
	a:                   ^arena.Arena,
	alloc:               mem.Allocator,
	nodes:               [dynamic]Match_Node,
	render_parents:      [dynamic]i32,
	render_prev_sibs:    [dynamic]i32,
	next_branch_group:   u32,
	each_depth:          i32,
	render_any_prev_sib: bool,
	oom_hit:             bool,
}

// =============================================================================
// Template Pre-Pass Indexer
// =============================================================================

@(private = "file", require_results)
_template_index_build :: proc(
	idx: ^_Template_Index,
	a: ^arena.Arena,
	doc: ^Document,
	alloc: mem.Allocator,
) -> bool {
	init_cap := max(int(doc.node_count) / 4, 8)
	nodes, n_err := make([dynamic]Match_Node, 0, init_cap, alloc)
	if n_err != nil {
		return false
	}
	r_parents, rp_err := make([dynamic]i32, 0, 4, alloc)
	if rp_err != nil {
		return false
	}
	r_prevs, rpr_err := make([dynamic]i32, 0, 4, alloc)
	if rpr_err != nil {
		return false
	}

	idx^ = _Template_Index{
		a                = a,
		alloc            = alloc,
		nodes            = nodes,
		render_parents   = r_parents,
		render_prev_sibs = r_prevs,
	}

	_ = _index_node_list(idx, doc.children, -1, -1, false, false, 0, nil, false, 0)
	return !idx.oom_hit
}

@(private = "file", require_results)
_index_node_list :: proc(
	idx: ^_Template_Index,
	nodes: []Node,
	parent_idx: i32,
	snippet_host_idx: i32,
	in_each: bool,
	in_snippet: bool,
	branch_group: u32,
	in_frontier: []i32,
	in_overflowed: bool,
	depth: int,
) -> _Frontier {
	cur := _clone_frontier(idx, in_frontier, in_overflowed)
	if idx.oom_hit || depth >= MAX_TEMPLATE_INDEX_DEPTH {
		return cur
	}

	for node in nodes {
		if idx.oom_hit || node == nil {
			break
		}

		#partial switch n in node {
		case ^Element:
			if n == nil {
				continue
			}
			my_idx := _append_match_node(
				idx,
				n.id,
				parent_idx,
				snippet_host_idx,
				branch_group,
				_frontier_slice(&cur),
				cur.overflowed,
				n.lower_tag_name,
				false,
				in_each,
				in_snippet,
				n.attrs,
			)
			if idx.oom_hit {
				return cur
			}
			_ = _index_node_list(idx, n.children, my_idx, snippet_host_idx, in_each, in_snippet, branch_group, nil, false, depth + 1)
			_reset_frontier_single(idx, &cur, my_idx)
			if idx.oom_hit {
				return cur
			}

		case ^Svelte_Element:
			if n == nil {
				continue
			}
			if n.element_kind == .Element {
				my_idx := _append_match_node(
					idx,
					n.id,
					parent_idx,
					snippet_host_idx,
					branch_group,
					_frontier_slice(&cur),
					cur.overflowed,
					"",
					true,
					in_each,
					in_snippet,
					n.attrs,
				)
				if idx.oom_hit {
					return cur
				}
				_ = _index_node_list(idx, n.children, my_idx, snippet_host_idx, in_each, in_snippet, branch_group, nil, false, depth + 1)
				_reset_frontier_single(idx, &cur, my_idx)
				if idx.oom_hit {
					return cur
				}
			} else if n.element_kind == .Fragment || n.element_kind == .Boundary {
				cur = _index_node_list(idx, n.children, parent_idx, snippet_host_idx, in_each, in_snippet, branch_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
			} else if n.element_kind == .Head {
				_ = _index_node_list(idx, n.children, -1, -1, false, false, 0, nil, false, depth + 1)
			} else if len(n.children) > 0 {
				child_parent := parent_idx if (n.element_kind == .Component || n.element_kind == .Self) else i32(-1)
				_ = _index_node_list(idx, n.children, child_parent, snippet_host_idx, in_each, in_snippet, branch_group, nil, false, depth + 1)
			}

		case ^Component:
			// Opaque boundary: component itself never matches local scoped selectors.
			// Children passed to the component still belong to this template and are indexed.
			if n != nil && len(n.children) > 0 {
				_ = _index_node_list(idx, n.children, parent_idx, snippet_host_idx, in_each, in_snippet, branch_group, nil, false, depth + 1)
			}

		case ^Slot_Element:
			// Opaque boundary: `<slot>` itself never matches; fallback children are indexed.
			if n != nil && len(n.children) > 0 {
				_ = _index_node_list(idx, n.children, parent_idx, snippet_host_idx, in_each, in_snippet, branch_group, nil, false, depth + 1)
			}

		case ^Render_Tag:
			// Opaque boundary: record enclosing host and preceding siblings for `{#snippet}` matching.
			if parent_idx >= 0 {
				_append_unique_i32(idx, &idx.render_parents, parent_idx)
			}
			if cur.overflowed {
				idx.render_any_prev_sib = true
			} else {
				for prev in _frontier_slice(&cur) {
					if prev >= 0 {
						_append_unique_i32(idx, &idx.render_prev_sibs, prev)
					}
				}
			}

		case ^If_Block:
			if n == nil {
				continue
			}
			idx.next_branch_group += 1
			cons_group := idx.next_branch_group
			out_cons := _index_node_list(idx, n.consequent, parent_idx, snippet_host_idx, in_each, in_snippet, cons_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
			if n.has_else {
				idx.next_branch_group += 1
				alt_group := idx.next_branch_group
				out_alt := _index_node_list(idx, n.alternate, parent_idx, snippet_host_idx, in_each, in_snippet, alt_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
				cur = _union_frontiers(idx, &out_cons, &out_alt)
			} else {
				cur = _union_frontiers(idx, &out_cons, &cur)
			}

		case ^Each_Block:
			if n == nil {
				continue
			}
			idx.each_depth += 1
			sentinel := -1 - idx.each_depth
			body_start := len(idx.nodes)
			entry := _clone_frontier(idx, _frontier_slice(&cur), cur.overflowed)
			if !entry.overflowed {
				_append_frontier_unique(idx, &entry, sentinel)
			}

			idx.next_branch_group += 1
			body_group := idx.next_branch_group
			out_body := _index_node_list(idx, n.body, parent_idx, snippet_host_idx, true, in_snippet, body_group, _frontier_slice(&entry), entry.overflowed, depth + 1)
			idx.each_depth -= 1

			// Patch self-sibling wrap-around edges from the end of one iteration to the start of the next.
			if out_body.overflowed {
				_patch_each_sentinel(idx, body_start, sentinel, nil, true)
			} else {
				loop_tails: _Frontier
				for elem in _frontier_slice(&out_body) {
					if elem >= i32(body_start) {
						_append_frontier_unique(idx, &loop_tails, elem)
					}
				}
				if !idx.oom_hit {
					_patch_each_sentinel(idx, body_start, sentinel, _frontier_slice(&loop_tails), loop_tails.overflowed)
				}
			}

			out_clean: _Frontier
			if out_body.overflowed {
				out_clean.overflowed = true
			} else {
				for elem in _frontier_slice(&out_body) {
					if elem != sentinel {
						_append_frontier_unique(idx, &out_clean, elem)
					}
				}
			}

			if n.has_fallback {
				idx.next_branch_group += 1
				fb_group := idx.next_branch_group
				out_fb := _index_node_list(idx, n.fallback, parent_idx, snippet_host_idx, in_each, in_snippet, fb_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
				cur = _union_frontiers(idx, &out_clean, &out_fb)
			} else {
				cur = _union_frontiers(idx, &out_clean, &cur)
			}

		case ^Await_Block:
			if n == nil {
				continue
			}
			merged: _Frontier
			if n.has_pending {
				idx.next_branch_group += 1
				out_p := _index_node_list(idx, n.pending, parent_idx, snippet_host_idx, in_each, in_snippet, idx.next_branch_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
				merged = _union_frontiers(idx, &merged, &out_p)
			}
			if n.has_then {
				idx.next_branch_group += 1
				out_t := _index_node_list(idx, n.then_body, parent_idx, snippet_host_idx, in_each, in_snippet, idx.next_branch_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
				merged = _union_frontiers(idx, &merged, &out_t)
			}
			if n.has_catch {
				idx.next_branch_group += 1
				out_c := _index_node_list(idx, n.catch_body, parent_idx, snippet_host_idx, in_each, in_snippet, idx.next_branch_group, _frontier_slice(&cur), cur.overflowed, depth + 1)
				merged = _union_frontiers(idx, &merged, &out_c)
			}
			if !(n.has_pending && n.has_then && n.has_catch) {
				merged = _union_frontiers(idx, &merged, &cur)
			}
			cur = merged

		case ^Key_Block:
			if n == nil {
				continue
			}
			cur = _index_node_list(idx, n.body, parent_idx, snippet_host_idx, in_each, in_snippet, branch_group, _frontier_slice(&cur), cur.overflowed, depth + 1)

		case ^Snippet_Block:
			// Snippets render at `{@render}` call sites, not at their definition site.
			if n == nil {
				continue
			}
			host := parent_idx if parent_idx >= 0 else snippet_host_idx
			_ = _index_node_list(idx, n.body, -1, host, false, true, 0, nil, false, depth + 1)
		}
	}

	return cur
}

@(private = "file", require_results)
_append_match_node :: proc(
	idx: ^_Template_Index,
	id: Node_Id,
	parent_idx: i32,
	snippet_host_idx: i32,
	branch_group: u32,
	prev_frontier: []i32,
	any_prev_sibling: bool,
	tag_lower: string,
	is_dynamic_tag: bool,
	in_each: bool,
	in_snippet: bool,
	attrs: []Attr_Item,
) -> i32 {
	prev_slice: []i32
	prev_single: i32 = -1
	if !any_prev_sibling {
		if len(prev_frontier) == 1 && prev_frontier[0] != -1 {
			prev_single = prev_frontier[0]
		} else if len(prev_frontier) > 0 {
			sl, err := arena.alloc_slice_clone_fast(idx.a, prev_frontier)
			if err != nil {
				idx.oom_hit = true
				return -1
			}
			prev_slice = sl
		}
	}

	mnode := Match_Node{
		node_id          = id,
		parent_idx       = parent_idx,
		snippet_host_idx = snippet_host_idx,
		prev_single      = prev_single,
		branch_group_id  = branch_group,
		prev_siblings    = prev_slice,
		tag_lower        = tag_lower,
		is_dynamic_tag   = is_dynamic_tag,
		in_each          = in_each,
		in_snippet       = in_snippet,
		any_prev_sibling = any_prev_sibling,
	}

	_populate_match_node_attrs(idx, &mnode, attrs)
	if idx.oom_hit {
		return -1
	}

	my_idx := i32(len(idx.nodes))
	if _, err := append(&idx.nodes, mnode); err != nil {
		idx.oom_hit = true
		return -1
	}
	return my_idx
}

@(private = "file")
_Class_Expr_Mode :: enum u8 {
	Clsx,        // Unquoted `class={expr}`: Svelte 5 clsx semantics
	Quoted_Attr, // Quoted/mixed `class="a {expr}"`: Svelte template interpolation (`expr ?? ''`)
	To_String,   // JS template literal `${expr}` & computed object key `{ [expr]: v }`: JS `String(expr)`
}

@(private = "file")
_Class_Mark :: struct {
	static_len: int,
	dir_len:    int,
}

@(private = "file")
_Class_Collector :: struct {
	idx:             ^_Template_Index,
	static_buf:      [16]string,
	dir_buf:         [8]string,
	static_heap:     [dynamic]string,
	dir_heap:        [dynamic]string,
	static_len:      int,
	dir_len:         int,
	static_use_heap: bool,
	dir_use_heap:    bool,
}

@(private = "file", require_results)
_class_collector_mark :: #force_inline proc "contextless" (c: ^_Class_Collector) -> _Class_Mark {
	return _Class_Mark{
		static_len = len(c.static_heap) if c.static_use_heap else c.static_len,
		dir_len    = len(c.dir_heap) if c.dir_use_heap else c.dir_len,
	}
}

@(private = "file")
_class_collector_rollback :: proc "contextless" (c: ^_Class_Collector, m: _Class_Mark) {
	if c.static_use_heap {
		if m.static_len <= len(c.static_heap) {
			raw := (^runtime.Raw_Dynamic_Array)(&c.static_heap)
			raw.len = m.static_len
		}
	} else if m.static_len <= c.static_len {
		c.static_len = m.static_len
	}
	if c.dir_use_heap {
		if m.dir_len <= len(c.dir_heap) {
			raw := (^runtime.Raw_Dynamic_Array)(&c.dir_heap)
			raw.len = m.dir_len
		}
	} else if m.dir_len <= c.dir_len {
		c.dir_len = m.dir_len
	}
}

@(private = "file")
_class_collector_push_static :: proc(c: ^_Class_Collector, s: string) {
	if len(s) == 0 || c.idx.oom_hit {
		return
	}
	if !c.static_use_heap {
		if c.static_len < len(c.static_buf) {
			c.static_buf[c.static_len] = s
			c.static_len += 1
			return
		}
		h, err := make([dynamic]string, c.static_len, len(c.static_buf) * 2, c.idx.alloc)
		if err != nil {
			c.idx.oom_hit = true
			return
		}
		copy(h[:], c.static_buf[:c.static_len])
		c.static_heap = h
		c.static_use_heap = true
	}
	if _, err := append(&c.static_heap, s); err != nil {
		c.idx.oom_hit = true
	}
}

@(private = "file")
_class_collector_push_dir :: proc(c: ^_Class_Collector, s: string) {
	if len(s) == 0 || c.idx.oom_hit {
		return
	}
	if !c.dir_use_heap {
		if c.dir_len < len(c.dir_buf) {
			c.dir_buf[c.dir_len] = s
			c.dir_len += 1
			return
		}
		h, err := make([dynamic]string, c.dir_len, len(c.dir_buf) * 2, c.idx.alloc)
		if err != nil {
			c.idx.oom_hit = true
			return
		}
		copy(h[:], c.dir_buf[:c.dir_len])
		c.dir_heap = h
		c.dir_use_heap = true
	}
	if _, err := append(&c.dir_heap, s); err != nil {
		c.idx.oom_hit = true
	}
}

@(private = "file")
_class_collector_push_token :: #force_inline proc(c: ^_Class_Collector, tok: string, unconditional: bool) {
	if unconditional {
		_class_collector_push_static(c, tok)
	} else {
		_class_collector_push_dir(c, tok)
	}
}

@(private = "file")
_class_collector_push_whitespace_split :: proc(c: ^_Class_Collector, s: string, unconditional: bool) {
	i := 0
	n := len(s)
	for i < n && !c.idx.oom_hit {
		for i < n && html.is_html_whitespace(s[i]) {
			i += 1
		}
		start := i
		for i < n && !html.is_html_whitespace(s[i]) {
			i += 1
		}
		if i > start {
			_class_collector_push_token(c, s[start:i], unconditional)
		}
	}
}

// Iteratively unwrap transparent expression wrappers up to `MAX_CLASS_EXPR_DEPTH`.
@(private = "file", require_results)
_unwrap_class_expr :: proc "contextless" (expr: js_ast.Expr) -> (out: js_ast.Expr, ok: bool) {
	cur := expr
	for steps := 0; steps < MAX_CLASS_EXPR_DEPTH; steps += 1 {
		if cur == nil {
			return nil, false
		}
		#partial switch e in cur {
		case ^js_ast.Paren_Expr:
			if e == nil {
				return nil, false
			}
			cur = e.expression
			continue
		case ^js_ast.Ts_As_Expr:
			if e == nil {
				return nil, false
			}
			cur = e.expression
			continue
		case ^js_ast.Ts_Satisfies_Expr:
			if e == nil {
				return nil, false
			}
			cur = e.expression
			continue
		case ^js_ast.Ts_Non_Null_Expr:
			if e == nil {
				return nil, false
			}
			cur = e.expression
			continue
		case ^js_ast.Ts_Type_Assertion:
			if e == nil {
				return nil, false
			}
			cur = e.expression
			continue
		case ^js_ast.Sequence_Expr:
			if e == nil || len(e.expressions) == 0 {
				return nil, false
			}
			cur = e.expressions[len(e.expressions) - 1]
			continue
		}
		return cur, true
	}
	return nil, false
}

@(private = "file", require_results)
_expr_is_static_true :: proc "contextless" (expr: js_ast.Expr) -> bool {
	unwrapped, ok := _unwrap_class_expr(expr)
	if !ok {
		return false
	}
	if b, is_bool := unwrapped.(^js_ast.Boolean_Literal); is_bool && b != nil {
		return b.value
	}
	return false
}

@(private = "file", require_results)
_numeric_literal_is_canonical_raw :: #force_inline proc "contextless" (lit: ^js_ast.Numeric_Literal) -> bool {
	return lit != nil && lit.base == .Decimal && lit.flags == {} && len(lit.raw) > 0 && len(lit.raw) <= 15
}

@(private = "file", require_results)
_prop_key_is_proto :: proc "contextless" (key: js_ast.Property_Key) -> bool {
	#partial switch k in key {
	case ^js_ast.Ident_Name:
		return k != nil && k.name == "__proto__"
	case ^js_ast.String_Literal:
		return k != nil && string(k.value) == "__proto__"
	}
	return false
}

@(private = "file", require_results)
_static_prop_key_canonical_str :: proc "contextless" (key: js_ast.Property_Key) -> (string, bool) {
	#partial switch k in key {
	case ^js_ast.Ident_Name:
		if k != nil {
			return k.name, true
		}
	case ^js_ast.String_Literal:
		if k != nil {
			return string(k.value), true
		}
	case ^js_ast.Numeric_Literal:
		if k != nil {
			if k.value == 0 {
				return "0", true
			}
			if _numeric_literal_is_canonical_raw(k) {
				return k.raw, true
			}
		}
	case ^js_ast.BigInt_Literal:
		if k != nil {
			return k.value, true
		}
	}
	return "", false
}

// Return true iff `Object_Expr` has no spreads, no computed keys, no methods/accessors,
// and no duplicate canonical keys — the exact condition under which a `prop: true` entry
// is provably unconditional at runtime and safe to place in `static_classes`.
@(private = "file", require_results)
_object_expr_allows_unconditional :: proc "contextless" (e: ^js_ast.Object_Expr) -> bool {
	n := len(e.properties)
	if n == 0 {
		return true
	}
	if n > 32 {
		return false
	}
	seen: [32]string = ---
	for prop, i in e.properties {
		p, is_prop := prop.(^js_ast.Object_Property)
		if !is_prop || p == nil || (.Computed in p.flags) {
			return false
		}
		k_str, ok := _static_prop_key_canonical_str(js_ast.object_property_key(p))
		if !ok {
			return false
		}
		for j in 0 ..< i {
			if seen[j] == k_str {
				return false
			}
		}
		seen[i] = k_str
	}
	return true
}

@(private = "file", require_results)
_extract_object_key :: proc(
	c: ^_Class_Collector,
	key: js_ast.Property_Key,
	computed: bool,
	unconditional: bool,
	depth: int,
) -> (
	opaque: bool,
) {
	if key == nil {
		return true
	}
	if computed {
		k_expr, ok := js_ast.property_key_as_expr(key)
		if !ok {
			return true
		}
		return _extract_class_expr(c, k_expr, .To_String, unconditional, depth + 1)
	}
	#partial switch k in key {
	case ^js_ast.Ident_Name:
		if k == nil {
			return true
		}
		_class_collector_push_token(c, k.name, unconditional)
		return false
	case ^js_ast.String_Literal:
		if k == nil {
			return true
		}
		_class_collector_push_whitespace_split(c, string(k.value), unconditional)
		return false
	case ^js_ast.Numeric_Literal:
		if k == nil {
			return true
		}
		if k.value == 0 {
			_class_collector_push_token(c, "0", unconditional)
			return false
		}
		if !_numeric_literal_is_canonical_raw(k) {
			return true
		}
		_class_collector_push_token(c, k.raw, unconditional)
		return false
	case ^js_ast.BigInt_Literal:
		if k == nil {
			return true
		}
		_class_collector_push_token(c, k.value, unconditional)
		return false
	}
	return true
}

// Statically analyze a Svelte `class` JS/TS expression (Svelte 5 clsx, quoted interpolation,
// or JS `ToString` coercion for template literals and computed object keys).
// Pushes unconditional tokens into `static_classes` and conditional tokens into `directive_classes`.
// Returns `opaque = true` when the expression can produce unknown runtime class names.
@(private = "file", require_results)
_extract_class_expr :: proc(
	c: ^_Class_Collector,
	expr: js_ast.Expr,
	mode: _Class_Expr_Mode,
	unconditional: bool,
	depth: int,
) -> (
	opaque: bool,
) {
	if c.idx.oom_hit {
		return false
	}
	if expr == nil || depth >= MAX_CLASS_EXPR_DEPTH {
		return true
	}

	cur, ok := _unwrap_class_expr(expr)
	if !ok {
		return true
	}

	#partial switch e in cur {
	case ^js_ast.String_Literal:
		if e == nil {
			return true
		}
		_class_collector_push_whitespace_split(c, string(e.value), unconditional)
		return false

	case ^js_ast.Template_Literal:
		if e == nil {
			return true
		}
		if len(e.expressions) == 0 {
			if len(e.quasis) == 0 {
				return false
			}
			q := e.quasis[0]
			if .Cooked_Invalid in q.flags {
				return true
			}
			_class_collector_push_whitespace_split(c, string(q.cooked), unconditional)
			return false
		}
		if len(e.quasis) != len(e.expressions) + 1 {
			return true
		}
		for q in e.quasis {
			if .Cooked_Invalid in q.flags {
				return true
			}
		}
		// Every `${expr}` must be whitespace-isolated from adjacent tokens so partial glued
		// class names like `` `btn-${size}` `` or `` `${a}${b}` `` stay conservatively opaque.
		for i in 0 ..< len(e.expressions) {
			left := string(e.quasis[i].cooked)
			if len(left) == 0 {
				if i > 0 {
					return true
				}
			} else if !html.is_html_whitespace(left[len(left) - 1]) {
				return true
			}
			right := string(e.quasis[i + 1].cooked)
			if len(right) == 0 {
				if i + 1 < len(e.quasis) - 1 {
					return true
				}
			} else if !html.is_html_whitespace(right[0]) {
				return true
			}
		}
		for q in e.quasis {
			_class_collector_push_whitespace_split(c, string(q.cooked), unconditional)
			if c.idx.oom_hit {
				return false
			}
		}
		for sub in e.expressions {
			if _extract_class_expr(c, sub, .To_String, false, depth + 1) {
				return true
			}
			if c.idx.oom_hit {
				return false
			}
		}
		return false

	case ^js_ast.Null_Literal:
		if mode == .To_String {
			_class_collector_push_token(c, "null", unconditional)
		}
		return false

	case ^js_ast.Boolean_Literal:
		if e == nil {
			return true
		}
		if mode != .Clsx {
			_class_collector_push_token(c, "true" if e.value else "false", unconditional)
		}
		return false

	case ^js_ast.Numeric_Literal:
		if e == nil {
			return true
		}
		if e.value == 0 {
			if mode != .Clsx {
				_class_collector_push_token(c, "0", unconditional)
			}
			return false
		}
		if !_numeric_literal_is_canonical_raw(e) {
			return true
		}
		_class_collector_push_token(c, e.raw, unconditional)
		return false

	case ^js_ast.BigInt_Literal:
		if e == nil {
			return true
		}
		// `clsx` ignores all BigInt values; string interpolation / ToString emits canonical decimal digits.
		if mode != .Clsx {
			_class_collector_push_token(c, e.value, unconditional)
		}
		return false

	case ^js_ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			if mode == .To_String {
				_class_collector_push_token(c, "undefined", unconditional)
			}
			return false
		}
		return true

	case ^js_ast.Unary_Expr:
		if e == nil {
			return true
		}
		if e.op == .Void {
			if mode == .To_String {
				_class_collector_push_token(c, "undefined", unconditional)
			}
			return false
		}
		if e.op == .Logical_Not {
			if mode != .Clsx {
				_class_collector_push_dir(c, "true")
				_class_collector_push_dir(c, "false")
			}
			return false
		}
		return true

	case ^js_ast.Conditional_Expr:
		if e == nil {
			return true
		}
		if _extract_class_expr(c, e.consequent, mode, false, depth + 1) {
			return true
		}
		if c.idx.oom_hit {
			return false
		}
		return _extract_class_expr(c, e.alternate, mode, false, depth + 1)

	case ^js_ast.Logical_Expr:
		if e == nil {
			return true
		}
		switch e.op {
		case .And:
			// In non-clsx contexts, a falsy LHS short-circuits and stringifies directly.
			if mode == .Quoted_Attr {
				_class_collector_push_dir(c, "false")
				_class_collector_push_dir(c, "0")
				_class_collector_push_dir(c, "NaN")
			} else if mode == .To_String {
				_class_collector_push_dir(c, "false")
				_class_collector_push_dir(c, "0")
				_class_collector_push_dir(c, "NaN")
				_class_collector_push_dir(c, "null")
				_class_collector_push_dir(c, "undefined")
			}
			if c.idx.oom_hit {
				return false
			}
			return _extract_class_expr(c, e.right, mode, false, depth + 1)
		case .Or, .Coalesce:
			if _extract_class_expr(c, e.left, mode, false, depth + 1) {
				return true
			}
			if c.idx.oom_hit {
				return false
			}
			return _extract_class_expr(c, e.right, mode, false, depth + 1)
		}
		return true

	case ^js_ast.Array_Expr:
		if mode != .Clsx || e == nil {
			return true
		}
		for elem in e.elements {
			if c.idx.oom_hit {
				return false
			}
			if _, is_elision := elem.(^js_ast.Elision); is_elision {
				continue
			}
			if spread, is_spread := elem.(^js_ast.Spread_Element); is_spread {
				if spread == nil {
					return true
				}
				unwrapped, u_ok := _unwrap_class_expr(spread.argument)
				if !u_ok {
					return true
				}
				arr, is_arr := unwrapped.(^js_ast.Array_Expr)
				if !is_arr || arr == nil {
					return true
				}
				if _extract_class_expr(c, arr, .Clsx, unconditional, depth + 1) {
					return true
				}
				continue
			}
			elem_expr, is_expr := js_ast.array_elem_as_expr(elem)
			if !is_expr {
				return true
			}
			if _extract_class_expr(c, elem_expr, .Clsx, unconditional, depth + 1) {
				return true
			}
		}
		return false

	case ^js_ast.Object_Expr:
		if mode != .Clsx || e == nil {
			return true
		}
		can_uncond := unconditional && _object_expr_allows_unconditional(e)
		for prop in e.properties {
			if c.idx.oom_hit {
				return false
			}
			switch p in prop {
			case ^js_ast.Spread_Element:
				if p == nil {
					return true
				}
				unwrapped, u_ok := _unwrap_class_expr(p.argument)
				if !u_ok {
					return true
				}
				obj, is_obj := unwrapped.(^js_ast.Object_Expr)
				if !is_obj || obj == nil {
					return true
				}
				if _extract_class_expr(c, obj, .Clsx, false, depth + 1) {
					return true
				}
			case ^js_ast.Object_Method_Property:
				if p == nil {
					return true
				}
				if _extract_object_key(c, p.key, .Computed in p.flags, false, depth) {
					return true
				}
			case ^js_ast.Object_Property:
				if p == nil {
					return true
				}
				key := js_ast.object_property_key(p)
				// Non-computed, non-shorthand `__proto__: x` mutates [[Prototype]], which `clsx`'s
				// `for..in` enumerates at runtime -> conservatively opaque.
				if !(.Computed in p.flags) && !(.Shorthand in p.flags) && _prop_key_is_proto(key) {
					return true
				}
				val_uncond := can_uncond && _expr_is_static_true(p.value)
				if _extract_object_key(c, key, .Computed in p.flags, val_uncond, depth) {
					return true
				}
			}
		}
		return false
	}

	return true
}

@(private = "file", require_results)
_analyze_class_attr :: proc(
	idx: ^_Template_Index,
	mnode: ^Match_Node,
	cls: ^_Class_Collector,
	attr: ^Attribute,
) -> (
	attr_val: string,
	attr_is_dyn: bool,
	should_push_attr: bool,
) {
	if attr.is_shorthand {
		mnode.has_dynamic_class = true
		return "", true, true
	}
	if !attr.has_value {
		return "", false, true
	}
	if len(attr.parts) == 0 {
		if attr.needs_clsx {
			mnode.has_dynamic_class = true
			return "", true, true
		}
		return "", false, true
	}

	// Single unquoted expression: `class={expr}` (supports Svelte 5 clsx arrays & objects).
	if len(attr.parts) == 1 && attr.quote == .None {
		if et, is_expr := attr.parts[0].(^Expression_Tag); is_expr {
			mark := _class_collector_mark(cls)
			opaque := true
			if et != nil && et.expr != nil {
				opaque = _extract_class_expr(cls, et.expr, .Clsx, true, 0)
			}
			if idx.oom_hit {
				return "", false, false
			}
			if opaque {
				_class_collector_rollback(cls, mark)
				mnode.has_dynamic_class = true
				return "", true, true
			}
			mnode.has_expr_class = true
			return "", false, false
		}
	}

	has_expr_part := false
	for part in attr.parts {
		if _, is_et := part.(^Expression_Tag); is_et {
			has_expr_part = true
			break
		}
	}

	// Fast path: plain static `class="a b"` with zero expression interpolations.
	if !has_expr_part {
		val, _ := _extract_attr_value(idx, attr)
		if idx.oom_hit {
			return "", false, false
		}
		_class_collector_push_whitespace_split(cls, val, true)
		return val, false, true
	}

	// Mixed `^Text` + `^Expression_Tag` (e.g. `class="footer {cond ? 'opacity-75' : ''}"`) or quoted `class="{...}"`.
	// Require every `^Expression_Tag` to be whitespace-isolated on both sides; otherwise opaque
	// (e.g. `class="btn-{size}"` or `class="{a}{b}"`) without polluting `static_classes` with glued fragments.
	for part, pi in attr.parts {
		if _, is_et := part.(^Expression_Tag); !is_et {
			continue
		}
		if pi > 0 {
			prev_txt, prev_ok := attr.parts[pi - 1].(^Text)
			if !prev_ok || prev_txt == nil || len(prev_txt.value) == 0 || !html.is_html_whitespace(prev_txt.value[len(prev_txt.value) - 1]) {
				mnode.has_dynamic_class = true
				return "", true, true
			}
		}
		if pi + 1 < len(attr.parts) {
			next_txt, next_ok := attr.parts[pi + 1].(^Text)
			if !next_ok || next_txt == nil || len(next_txt.value) == 0 || !html.is_html_whitespace(next_txt.value[0]) {
				mnode.has_dynamic_class = true
				return "", true, true
			}
		}
	}

	any_opaque := false
	for part in attr.parts {
		if idx.oom_hit {
			return "", false, false
		}
		switch p in part {
		case ^Text:
			if p != nil && len(p.value) > 0 {
				_class_collector_push_whitespace_split(cls, p.value, true)
			}
		case ^Expression_Tag:
			expr_mark := _class_collector_mark(cls)
			if p == nil || p.expr == nil {
				any_opaque = true
			} else if _extract_class_expr(cls, p.expr, .Quoted_Attr, false, 0) {
				_class_collector_rollback(cls, expr_mark)
				any_opaque = true
			}
		}
	}
	if idx.oom_hit {
		return "", false, false
	}
	if any_opaque {
		mnode.has_dynamic_class = true
		return "", true, true
	}
	mnode.has_expr_class = true
	return "", false, false
}

@(private = "file")
_populate_match_node_attrs :: proc(idx: ^_Template_Index, mnode: ^Match_Node, items: []Attr_Item) {
	if len(items) == 0 {
		return
	}

	// Stack-backed fast paths avoid 3 per-element arena [dynamic] allocations (~576 B/elem wasted!).
	cls: _Class_Collector = ---
	cls.idx = idx
	cls.static_len = 0
	cls.dir_len = 0
	cls.static_use_heap = false
	cls.dir_use_heap = false

	attr_buf: [16]Match_Attr = ---
	attr_len := 0
	attr_heap: [dynamic]Match_Attr
	attr_use_heap := false

	push_attr :: proc(idx: ^_Template_Index, buf: ^[16]Match_Attr, cur_len: ^int, heap: ^[dynamic]Match_Attr, use_heap: ^bool, ma: Match_Attr) {
		if !use_heap^ {
			if cur_len^ < len(buf) {
				buf[cur_len^] = ma
				cur_len^ += 1
				return
			}
			h, err := make([dynamic]Match_Attr, cur_len^, len(buf) * 2, idx.alloc)
			if err != nil {
				idx.oom_hit = true
				return
			}
			copy(h[:], buf[:cur_len^])
			heap^ = h
			use_heap^ = true
		}
		if _, err := append(heap, ma); err != nil {
			idx.oom_hit = true
		}
	}

	for item in items {
		if idx.oom_hit {
			return
		}
		switch it in item {
		case ^Spread_Attr:
			if it != nil {
				mnode.has_spread = true
			}

		case ^Directive:
			if it == nil {
				continue
			}
			if it.kind == .Class && len(it.name) > 0 {
				_class_collector_push_dir(&cls, it.name)
			} else if it.kind == .Style {
				push_attr(idx, &attr_buf, &attr_len, &attr_heap, &attr_use_heap, Match_Attr{
					name_lower = "style",
					is_dynamic = true,
				})
			} else if it.kind == .Bind && len(it.name) > 0 && it.name != "this" {
				push_attr(idx, &attr_buf, &attr_len, &attr_heap, &attr_use_heap, Match_Attr{
					name_lower = it.name,
					is_dynamic = true,
				})
			}

		case ^Attribute:
			if it == nil || len(it.lower_name) == 0 {
				continue
			}

			if it.lower_name == "class" {
				val, is_dyn, should_push := _analyze_class_attr(idx, mnode, &cls, it)
				if idx.oom_hit {
					return
				}
				if should_push {
					push_attr(idx, &attr_buf, &attr_len, &attr_heap, &attr_use_heap, Match_Attr{
						name_lower = "class",
						value      = val,
						is_dynamic = is_dyn,
					})
				}
				continue
			}

			val, is_dyn := _extract_attr_value(idx, it)
			if idx.oom_hit {
				return
			}
			if it.needs_clsx || it.is_shorthand {
				is_dyn = true
			}

			push_attr(idx, &attr_buf, &attr_len, &attr_heap, &attr_use_heap, Match_Attr{
				name_lower = it.lower_name,
				value      = val,
				is_dynamic = is_dyn,
			})
			if idx.oom_hit {
				return
			}

			if it.lower_name == "id" {
				if is_dyn {
					mnode.has_dynamic_id = true
				} else {
					mnode.static_id = val
					mnode.has_static_id = true
				}
			}

		case ^Attach_Tag:
		}
	}

	if idx.oom_hit {
		return
	}

	if cls.static_use_heap {
		if len(cls.static_heap) > 0 {
			mnode.static_classes = cls.static_heap[:]
		}
	} else if cls.static_len > 0 {
		sl, err := arena.alloc_slice_clone_fast(idx.a, cls.static_buf[:cls.static_len])
		if err != nil {
			idx.oom_hit = true
			return
		}
		mnode.static_classes = sl
	}

	if cls.dir_use_heap {
		if len(cls.dir_heap) > 0 {
			mnode.directive_classes = cls.dir_heap[:]
		}
	} else if cls.dir_len > 0 {
		sl, err := arena.alloc_slice_clone_fast(idx.a, cls.dir_buf[:cls.dir_len])
		if err != nil {
			idx.oom_hit = true
			return
		}
		mnode.directive_classes = sl
	}

	if attr_use_heap {
		mnode.attrs = attr_heap[:]
	} else if attr_len > 0 {
		sl, err := arena.alloc_slice_clone_fast(idx.a, attr_buf[:attr_len])
		if err != nil {
			idx.oom_hit = true
			return
		}
		mnode.attrs = sl
	}
}

@(private = "file", require_results)
_extract_attr_value :: proc(idx: ^_Template_Index, a: ^Attribute) -> (val: string, is_dynamic: bool) {
	if !a.has_value {
		return "", false
	}
	if len(a.parts) == 0 {
		return "", a.is_shorthand || a.needs_clsx
	}

	text_count := 0
	total_bytes := 0
	single_text := ""
	for part in a.parts {
		switch p in part {
		case ^Text:
			if p != nil {
				text_count += 1
				total_bytes += len(p.value)
				single_text = p.value
			}
		case ^Expression_Tag:
			return "", true
		}
	}

	if text_count == 0 {
		return "", false
	}
	if text_count == 1 {
		return single_text, false
	}

	buf, err := make([]u8, total_bytes, idx.alloc)
	if err != nil {
		idx.oom_hit = true
		return "", false
	}
	pos := 0
	for part in a.parts {
		if p, ok := part.(^Text); ok && p != nil && len(p.value) > 0 {
			copy(buf[pos:], p.value)
			pos += len(p.value)
		}
	}
	return string(buf), false
}

// Clone an already-unique sibling frontier slice using stack inline storage (zero arena alloc for <=8 items).
@(private = "file", require_results)
_clone_frontier :: proc(idx: ^_Template_Index, src: []i32, overflowed: bool) -> _Frontier {
	if overflowed || len(src) > MAX_FRONTIER_SIZE {
		return _Frontier{overflowed = true}
	}
	n := len(src)
	out: _Frontier
	if n <= _FRONTIER_INLINE_CAP {
		if n > 0 {
			copy(out.inline_buf[:n], src)
		}
		out.inline_len = i32(n)
		return out
	}
	h, err := make([dynamic]i32, n, n, idx.alloc)
	if err != nil {
		idx.oom_hit = true
		return {}
	}
	copy(h[:], src)
	out.heap = h
	out.use_heap = true
	return out
}

@(private = "file")
_reset_frontier_single :: proc(idx: ^_Template_Index, dst: ^_Frontier, val: i32) {
	_ = idx
	dst.overflowed = false
	dst.use_heap = false
	dst.inline_buf[0] = val
	dst.inline_len = 1
}

@(private = "file")
_append_frontier_unique :: proc(idx: ^_Template_Index, dst: ^_Frontier, val: i32) {
	if dst.overflowed || idx.oom_hit {
		return
	}
	cur := _frontier_slice(dst)
	for existing in cur {
		if existing == val {
			return
		}
	}
	if len(cur) >= MAX_FRONTIER_SIZE {
		dst.overflowed = true
		dst.use_heap = false
		dst.inline_len = 0
		return
	}
	if !dst.use_heap {
		if int(dst.inline_len) < _FRONTIER_INLINE_CAP {
			dst.inline_buf[dst.inline_len] = val
			dst.inline_len += 1
			return
		}
		h, err := make([dynamic]i32, int(dst.inline_len), _FRONTIER_INLINE_CAP * 2, idx.alloc)
		if err != nil {
			idx.oom_hit = true
			return
		}
		copy(h[:], dst.inline_buf[:dst.inline_len])
		dst.heap = h
		dst.use_heap = true
	}
	if _, err := append(&dst.heap, val); err != nil {
		idx.oom_hit = true
	}
}

@(private = "file")
_append_unique_i32 :: proc(idx: ^_Template_Index, dst: ^[dynamic]i32, val: i32) {
	for existing in dst {
		if existing == val {
			return
		}
	}
	if _, err := append(dst, val); err != nil {
		idx.oom_hit = true
	}
}

@(private = "file", require_results)
_union_frontiers :: proc(idx: ^_Template_Index, a: ^_Frontier, b: ^_Frontier) -> _Frontier {
	if a.overflowed || b.overflowed {
		return _Frontier{overflowed = true}
	}
	out := _clone_frontier(idx, _frontier_slice(a), false)
	if idx.oom_hit || out.overflowed {
		return out
	}
	for v in _frontier_slice(b) {
		_append_frontier_unique(idx, &out, v)
		if out.overflowed || idx.oom_hit {
			break
		}
	}
	return out
}

@(private = "file")
_patch_each_sentinel :: proc(
	idx: ^_Template_Index,
	body_start: int,
	sentinel: i32,
	loop_tails: []i32,
	tails_overflowed: bool,
) {
	single_tmp: [1]i32 = ---
	for i in body_start ..< len(idx.nodes) {
		if idx.nodes[i].any_prev_sibling {
			continue
		}
		prevs := _node_prev_sibs(&idx.nodes[i], &single_tmp)
		has_sentinel := false
		for p in prevs {
			if p == sentinel {
				has_sentinel = true
				break
			}
		}
		if !has_sentinel {
			continue
		}

		if tails_overflowed {
			idx.nodes[i].any_prev_sibling = true
			idx.nodes[i].prev_single = -1
			idx.nodes[i].prev_siblings = nil
			continue
		}

		patched: _Frontier
		for p in prevs {
			if p != sentinel {
				_append_frontier_unique(idx, &patched, p)
			}
		}
		for t in loop_tails {
			_append_frontier_unique(idx, &patched, t)
		}
		if idx.oom_hit {
			return
		}
		if patched.overflowed {
			idx.nodes[i].any_prev_sibling = true
			idx.nodes[i].prev_single = -1
			idx.nodes[i].prev_siblings = nil
		} else {
			ps := _frontier_slice(&patched)
			if len(ps) == 0 {
				idx.nodes[i].prev_single = -1
				idx.nodes[i].prev_siblings = nil
			} else if len(ps) == 1 && ps[0] != -1 {
				idx.nodes[i].prev_single = ps[0]
				idx.nodes[i].prev_siblings = nil
			} else {
				sl, err := arena.alloc_slice_clone_fast(idx.a, ps)
				if err != nil {
					idx.oom_hit = true
					return
				}
				idx.nodes[i].prev_single = -1
				idx.nodes[i].prev_siblings = sl
			}
		}
	}
}

// =============================================================================
// CSS AST Rule Index & Nesting / Global Helpers
// =============================================================================

@(private = "file")
_index_css_style_rules :: proc(items: []css_ast.Block_Item, out: []^css_ast.Style_Rule, depth: int) {
	if depth >= MAX_CSS_RULE_INDEX_DEPTH {
		return
	}
	for item in items {
		#partial switch n in item {
		case ^css_ast.Style_Rule:
			if n != nil {
				if int(n.id) < len(out) {
					out[n.id] = n
				}
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Media_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Supports_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Container_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Scope_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Starting_Style_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Layer_Block_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Document_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Function_Rule:
			if n != nil {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Tailwind_At_Rule:
			if n != nil && n.has_block {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		case ^css_ast.Unknown_At_Rule:
			if n != nil && len(n.items) > 0 {
				_index_css_style_rules(n.items, out, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_lookup_style_rule :: #force_inline proc "contextless" (
	style_rules: []^css_ast.Style_Rule,
	nid: css_syntax.Node_Id,
) -> ^css_ast.Style_Rule {
	if css_syntax.node_id_is_none(nid) || int(nid) >= len(style_rules) {
		return nil
	}
	return style_rules[nid]
}

// Walk `css_sem.rules.parent_id` skipping transparent grouping at-rules
// (`@media`, `@container`, `@supports`, `@layer`, `@scope`, `@starting-style`, `@document`).
@(private = "file", require_results)
_find_enclosing_style_rule :: proc "contextless" (
	css_sem: ^css_semantic.Semantic_Model,
	rule_id: css_syntax.Rule_Id,
) -> css_syntax.Rule_Id {
	if css_syntax.rule_id_is_none(rule_id) || int(rule_id) >= len(css_sem.rules) {
		return css_syntax.RULE_ID_NONE
	}
	cur := css_sem.rules.parent_id[rule_id]
	max_steps := len(css_sem.rules)
	for steps := 0; !css_syntax.rule_id_is_none(cur) && int(cur) < len(css_sem.rules) && steps <= max_steps; steps += 1 {
		if css_sem.rules.kind[cur] == .Style {
			return cur
		}
		cur = css_sem.rules.parent_id[cur]
	}
	return css_syntax.RULE_ID_NONE
}

// Return true iff `rule_id` itself is a bare `:global { ... }` block, or any strict ancestor
// `.Style` rule is a Svelte 5 `:global` block (including `.card :global { ... }`).
@(private = "file", require_results)
_rule_or_ancestor_is_global_block :: proc "contextless" (
	css_sem: ^css_semantic.Semantic_Model,
	style_rules: []^css_ast.Style_Rule,
	rule_id: css_syntax.Rule_Id,
) -> bool {
	cur := rule_id
	max_steps := len(css_sem.rules)
	for steps := 0; !css_syntax.rule_id_is_none(cur) && int(cur) < len(css_sem.rules) && steps <= max_steps; steps += 1 {
		if css_sem.rules.kind[cur] == .Style {
			r := _lookup_style_rule(style_rules, css_sem.rules.node_id[cur])
			if r != nil {
				if steps == 0 {
					if _style_rule_is_bare_global_block(r) {
						return true
					}
				} else if _style_rule_ends_with_bare_global(r) {
					return true
				}
			}
		}
		cur = css_sem.rules.parent_id[cur]
	}
	return false
}

// Return true iff every selector in `rule` is a bare `:global` block wrapper (e.g., `:global { ... }`).
@(private = "file", require_results)
_style_rule_is_bare_global_block :: proc "contextless" (rule: ^css_ast.Style_Rule) -> bool {
	if len(rule.selectors) == 0 {
		return false
	}
	for sel in rule.selectors {
		if !_complex_is_bare_global(sel) {
			return false
		}
	}
	return true
}

// Return true iff every selector in `rule` ends with a bare `:global` compound (e.g., `:global` or `.card :global`).
@(private = "file", require_results)
_style_rule_ends_with_bare_global :: proc "contextless" (rule: ^css_ast.Style_Rule) -> bool {
	if len(rule.selectors) == 0 {
		return false
	}
	for sel in rule.selectors {
		if len(sel.compounds) == 0 {
			return false
		}
		if !_compound_is_bare_global(sel.compounds[len(sel.compounds) - 1]) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_complex_is_bare_global :: proc "contextless" (sel: css_ast.Complex_Selector) -> bool {
	if len(sel.compounds) != 1 {
		return false
	}
	return _compound_is_bare_global(sel.compounds[0])
}

@(private = "file", require_results)
_compound_is_bare_global :: proc "contextless" (comp: css_ast.Compound_Selector) -> bool {
	if comp.type_sel != nil {
		return false
	}
	has_bare_global := false
	for sub in comp.sub_selectors {
		#partial switch s in sub {
		case ^css_ast.Pseudo_Class_Selector:
			if s != nil && css_syntax.ascii_ieq(s.name, "global") && !(.Functional in s.flags) {
				has_bare_global = true
			} else {
				return false
			}
		case ^css_ast.Nesting_Selector:
			// Allow `&` combined with bare `:global` only if bare `:global` is present.
		case:
			return false
		}
	}
	return has_bare_global
}

// Return true iff `comp` is purely a `:global(...)` / `:global` compound with no local constraints.
@(private = "file", require_results)
_compound_is_purely_global :: proc "contextless" (comp: css_ast.Compound_Selector) -> bool {
	if comp.type_sel != nil || len(comp.sub_selectors) == 0 {
		return false
	}
	has_global := false
	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Pseudo_Class_Selector:
			if s == nil {
				continue
			}
			if css_syntax.ascii_ieq(s.name, "global") {
				has_global = true
			} else if _pseudo_class_has_local_constraint(s) {
				return false
			}
		case ^css_ast.Pseudo_Element_Selector:
			// Pseudo-element attached to `:global(...)` (e.g. `:global(.x)::before`) stays global.
		case ^css_ast.Type_Selector,
		     ^css_ast.Id_Selector,
		     ^css_ast.Class_Selector,
		     ^css_ast.Attr_Selector,
		     ^css_ast.Nesting_Selector,
		     ^css_ast.Bogus_Sub_Selector:
			return false
		}
	}
	return has_global
}

@(private = "file", require_results)
_pseudo_class_has_local_constraint :: proc "contextless" (pc: ^css_ast.Pseudo_Class_Selector) -> bool {
	if css_syntax.ascii_ieq(pc.name, "is") ||
	   css_syntax.ascii_ieq(pc.name, "where") ||
	   css_syntax.ascii_ieq(pc.name, "not") ||
	   css_syntax.ascii_ieq(pc.name, "has") ||
	   css_syntax.ascii_ieq(pc.name, "matches") ||
	   css_syntax.ascii_ieq(pc.name, "-webkit-any") ||
	   css_syntax.ascii_ieq(pc.name, "-moz-any") {
		return true
	}
	return false
}

@(private = "file", require_results)
_selector_should_skip :: proc "contextless" (sel: css_ast.Complex_Selector) -> bool {
	if len(sel.compounds) == 0 || (.Has_Bogus in sel.flags) {
		return true
	}
	all_global := true
	for comp in sel.compounds {
		if !_compound_is_purely_global(comp) {
			all_global = false
		}
		for sub in comp.sub_selectors {
			#partial switch s in sub {
			case ^css_ast.Pseudo_Element_Selector:
				if s != nil && _ascii_has_prefix_ignore_case(s.name, "view-transition") {
					return true
				}
			case ^css_ast.Pseudo_Class_Selector:
				if s != nil && (css_syntax.ascii_ieq(s.name, "host") || css_syntax.ascii_ieq(s.name, "host-context")) {
					return true
				}
			}
		}
	}
	return all_global
}

@(private = "file", require_results)
_expand_selector_variants :: proc(
	alloc: mem.Allocator,
	sel: css_ast.Complex_Selector,
	parent_expanded: []css_ast.Complex_Selector,
) -> (
	[]css_ast.Complex_Selector,
	bool,
) {
	if len(parent_expanded) == 0 {
		out, err := make([]css_ast.Complex_Selector, 1, alloc)
		if err != nil {
			return nil, false
		}
		out[0] = sel
		return out, true
	}

	has_any_amp := css_semantic.selector_has_nesting(sel)
	has_direct_amp := _complex_has_direct_amp(sel)

	// If `&` only appears inside functional pseudo-classes (`:has(&)`, `:is(&)`), keep `sel` once;
	// `_match_compound` resolves `&` against `parent_expanded`.
	if has_any_amp && !has_direct_amp {
		out, err := make([]css_ast.Complex_Selector, 1, alloc)
		if err != nil {
			return nil, false
		}
		out[0] = sel
		return out, true
	}

	cap_count := min(len(parent_expanded), MAX_EXPANDED_MATCH_SELECTORS)
	out, err := make([dynamic]css_ast.Complex_Selector, 0, cap_count, alloc)
	if err != nil {
		return nil, false
	}

	for i in 0 ..< cap_count {
		expanded, ok := _substitute_nesting_selector(alloc, sel, parent_expanded[i], has_direct_amp)
		if !ok {
			return nil, false
		}
		if _, aerr := append(&out, expanded); aerr != nil {
			return nil, false
		}
	}
	return out[:], true
}

@(private = "file", require_results)
_complex_has_direct_amp :: proc "contextless" (sel: css_ast.Complex_Selector) -> bool {
	for comp in sel.compounds {
		for sub in comp.sub_selectors {
			if n, ok := sub.(^css_ast.Nesting_Selector); ok && n != nil {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_compound_has_direct_amp :: proc "contextless" (comp: css_ast.Compound_Selector) -> bool {
	for sub in comp.sub_selectors {
		if n, ok := sub.(^css_ast.Nesting_Selector); ok && n != nil {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_substitute_nesting_selector :: proc(
	alloc: mem.Allocator,
	child: css_ast.Complex_Selector,
	parent: css_ast.Complex_Selector,
	has_direct_amp: bool,
) -> (
	css_ast.Complex_Selector,
	bool,
) {
	if len(parent.compounds) == 0 {
		return child, true
	}

	// Implicit nesting: prepend `parent.compounds` before `child.compounds`.
	if !has_direct_amp {
		total := len(parent.compounds) + len(child.compounds)
		comps, err := make([]css_ast.Compound_Selector, total, alloc)
		if err != nil {
			return {}, false
		}
		copy(comps[0:len(parent.compounds)], parent.compounds)
		copy(comps[len(parent.compounds):], child.compounds)
		if len(child.compounds) > 0 && comps[len(parent.compounds)].combinator_before == .None {
			comps[len(parent.compounds)].combinator_before = .Descendant
		}
		return css_ast.Complex_Selector{
			span      = child.span,
			id        = child.id,
			flags     = child.flags - {.Is_Relative, .Has_Nesting},
			compounds = comps,
		}, true
	}

	// Explicit `&` substitution across child compounds.
	out, err := make([dynamic]css_ast.Compound_Selector, 0, len(child.compounds) + len(parent.compounds), alloc)
	if err != nil {
		return {}, false
	}

	for comp, comp_idx in child.compounds {
		if !_compound_has_direct_amp(comp) {
			if _, aerr := append(&out, comp); aerr != nil {
				return {}, false
			}
			continue
		}

		p_len := len(parent.compounds)
		// Non-leading `&` with multi-compound parent (e.g., `.a .b { .x > & {} }`):
		// Per CSS Nesting Level 1, `&` behaves as `:is(<parent>)`, so `.x > &` becomes
		// `.x > :is(.a .b)` rather than `.x > .a .b`.
		if p_len > 1 && comp_idx > 0 {
			parent_list, pl_err := make([]css_ast.Complex_Selector, 1, alloc)
			if pl_err != nil {
				return {}, false
			}
			parent_list[0] = parent

			is_pc, pc_err := css_ast.alloc_node(css_ast.Pseudo_Class_Selector{
				span  = comp.span,
				id    = comp.id,
				flags = {.Functional},
				name  = "is",
				arg   = css_ast.Pseudo_Arg{
					span = parent.span,
					form = .Selector_List,
					data = css_ast.Pseudo_Arg_Payload{selectors = parent_list},
				},
			}, alloc)
			if pc_err != nil {
				return {}, false
			}

			subs, s_err := make([dynamic]css_ast.Sub_Selector, 0, len(comp.sub_selectors), alloc)
			if s_err != nil {
				return {}, false
			}
			for cs in comp.sub_selectors {
				if _, is_amp := cs.(^css_ast.Nesting_Selector); is_amp {
					if _, aerr := append(&subs, is_pc); aerr != nil {
						return {}, false
					}
				} else {
					if _, aerr := append(&subs, cs); aerr != nil {
						return {}, false
					}
				}
			}

			wrapped := css_ast.Compound_Selector{
				span              = comp.span,
				id                = comp.id,
				combinator_before = comp.combinator_before,
				flags             = comp.flags - {.Has_Nesting},
				type_sel          = comp.type_sel,
				sub_selectors     = subs[:] if len(subs) > 0 else nil,
			}
			if _, aerr := append(&out, wrapped); aerr != nil {
				return {}, false
			}
			continue
		}

		// Emit parent prefix compounds (0 ..< len-1).
		for pi in 0 ..< p_len - 1 {
			p_copy := parent.compounds[pi]
			if pi == 0 {
				p_copy.combinator_before = comp.combinator_before
			}
			if _, aerr := append(&out, p_copy); aerr != nil {
				return {}, false
			}
		}

		// Merge last parent compound with `comp` (excluding `^Nesting_Selector`).
		p_last := parent.compounds[p_len - 1]
		merged_comb := comp.combinator_before if p_len == 1 else p_last.combinator_before
		merged_type := p_last.type_sel

		subs, s_err := make([dynamic]css_ast.Sub_Selector, 0, len(p_last.sub_selectors) + len(comp.sub_selectors), alloc)
		if s_err != nil {
			return {}, false
		}
		for ps in p_last.sub_selectors {
			if _, aerr := append(&subs, ps); aerr != nil {
				return {}, false
			}
		}
		if comp.type_sel != nil {
			if merged_type == nil {
				merged_type = comp.type_sel
			} else if _, aerr := append(&subs, comp.type_sel); aerr != nil {
				return {}, false
			}
		}
		for cs in comp.sub_selectors {
			if _, is_amp := cs.(^css_ast.Nesting_Selector); is_amp {
				continue
			}
			if _, aerr := append(&subs, cs); aerr != nil {
				return {}, false
			}
		}

		merged := css_ast.Compound_Selector{
			span              = comp.span,
			id                = comp.id,
			combinator_before = merged_comb,
			flags             = (p_last.flags | comp.flags) - {.Has_Nesting},
			type_sel          = merged_type,
			sub_selectors     = subs[:] if len(subs) > 0 else nil,
		}
		if _, aerr := append(&out, merged); aerr != nil {
			return {}, false
		}
	}

	return css_ast.Complex_Selector{
		span      = child.span,
		id        = child.id,
		flags     = child.flags - {.Is_Relative, .Has_Nesting},
		compounds = out[:],
	}, true
}

@(private = "file", require_results)
_lookup_canonical_selector :: proc "contextless" (
	resolved: []css_semantic.Resolved_Selector,
	span: sp.Span,
	sel_idx: int,
) -> string {
	for rs in resolved {
		if rs.span == span {
			return rs.canonical
		}
	}
	if sel_idx >= 0 && sel_idx < len(resolved) {
		return resolved[sel_idx].canonical
	}
	return ""
}

// =============================================================================
// Right-to-Left Selector Matcher
// =============================================================================

@(private = "file")
_Match_Ctx :: struct {
	nodes:               []Match_Node,
	render_parents:      []i32,
	render_prev_sibs:    []i32,
	render_any_prev_sib: bool,
	alloc:               mem.Allocator,
	bfs_visited:         []u32,
	bfs_gen:             u32,
	bfs_queue:           []i32,
	bfs_queue_top:       int,
	oom_hit:             bool,
}

@(private = "file", require_results)
_ensure_bfs_buffers :: proc(ctx: ^_Match_Ctx) -> bool {
	if len(ctx.bfs_visited) > 0 {
		return true
	}
	n := len(ctx.nodes)
	bv, bv_err := make([]u32, n, ctx.alloc)
	if bv_err != nil {
		ctx.oom_hit = true
		return false
	}
	bq, bq_err := make([]i32, MAX_SELECTOR_MATCH_STEPS, ctx.alloc)
	if bq_err != nil {
		ctx.oom_hit = true
		return false
	}
	ctx.bfs_visited = bv
	ctx.bfs_queue = bq
	ctx.bfs_gen = 0
	ctx.bfs_queue_top = 0
	return true
}

@(private = "file", require_results)
_next_bfs_gen :: proc "contextless" (ctx: ^_Match_Ctx) -> u32 {
	ctx.bfs_gen += 1
	if ctx.bfs_gen == 0 {
		mem.zero_slice(ctx.bfs_visited)
		ctx.bfs_gen = 1
	}
	return ctx.bfs_gen
}

@(private = "file")
_Has_Anchor :: struct {
	active:   bool,
	node_idx: i32,
	comb:     css_ast.Combinator,
}

@(private = "file", require_results)
_match_selector_in_template :: proc(
	ctx: ^_Match_Ctx,
	sel: css_ast.Complex_Selector,
	parent_sels: []css_ast.Complex_Selector,
) -> bool {
	if len(ctx.nodes) == 0 || len(sel.compounds) == 0 {
		return false
	}

	// Trim trailing purely-global compounds (e.g. `.card :global(p)` -> match `.card`).
	right := len(sel.compounds)
	for right > 0 && _compound_is_purely_global(sel.compounds[right - 1]) {
		right -= 1
	}
	if right == 0 {
		return true
	}

	// Trim leading purely-global compounds (e.g. `:global(.dark) .card` -> match `.card`).
	left := 0
	for left < right && _compound_is_purely_global(sel.compounds[left]) {
		left += 1
	}
	if left >= right {
		return true
	}

	effective := sel.compounds[left:right]
	last_idx := len(effective) - 1
	// Scale step budget with template size so large templates never false-negative on unused selectors.
	steps_remaining := max(MAX_SELECTOR_MATCH_STEPS, len(ctx.nodes) * 4)

	// Extract fast rightmost-compound pre-filters (tag / id / class) to skip non-matching nodes in O(1).
	last_comp := effective[last_idx]
	req_tag := ""
	if last_comp.type_sel != nil && len(last_comp.type_sel.name) > 0 && last_comp.type_sel.name != "*" {
		req_tag = last_comp.type_sel.name
	}
	req_class := ""
	req_id := ""
	for sub in last_comp.sub_selectors {
		#partial switch s in sub {
		case ^css_ast.Class_Selector:
			if s != nil && len(req_class) == 0 {
				req_class = s.name
			}
		case ^css_ast.Id_Selector:
			if s != nil && len(req_id) == 0 {
				req_id = s.name
			}
		}
	}

	for i in 0 ..< len(ctx.nodes) {
		node := &ctx.nodes[i]
		if len(req_tag) > 0 && !node.is_dynamic_tag && !html.ascii_eq_ignore_case(node.tag_lower, req_tag) {
			continue
		}
		if len(req_id) > 0 && !node.has_dynamic_id && !node.has_spread {
			if !node.has_static_id || node.static_id != req_id {
				continue
			}
		}
		if len(req_class) > 0 && !_match_class_selector(node, req_class) {
			continue
		}
		if steps_remaining <= 0 {
			return true
		}
		if _match_complex_at(ctx, i32(i), effective, last_idx, parent_sels, {}, 0, &steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_match_complex_at :: proc(
	ctx: ^_Match_Ctx,
	node_idx: i32,
	compounds: []css_ast.Compound_Selector,
	comp_idx: int,
	parent_sels: []css_ast.Complex_Selector,
	anchor: _Has_Anchor,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	if ctx.oom_hit {
		return false
	}
	if steps_remaining != nil {
		if steps_remaining^ <= 0 {
			return true
		}
		steps_remaining^ -= 1
	}
	if depth >= MAX_MATCH_DEPTH || node_idx < 0 || int(node_idx) >= len(ctx.nodes) || comp_idx < 0 {
		return false
	}

	comp := compounds[comp_idx]

	// Interior purely-global compound (e.g. `.outer :global(.mid) .inner`):
	// global segment may match 0 local nodes (e.g., inside a child component wrapper) or ancestors/siblings.
	if _compound_is_purely_global(comp) {
		if comp_idx == 0 {
			if anchor.active {
				return _check_has_anchor_or_self(ctx, anchor, node_idx, steps_remaining)
			}
			return true
		}
		comb := comp.combinator_before
		// Try 0-hop (global matched an opaque wrapper) first.
		if _match_complex_at(ctx, node_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
		if comb == .Next_Sibling || comb == .Subsequent_Sibling {
			return _match_subsequent_siblings(ctx, node_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)
		}
		return _match_descendant_ancestors(ctx, node_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)
	}

	if !_match_compound(ctx, node_idx, comp, parent_sels, depth, steps_remaining) {
		if ctx.oom_hit {
			return false
		}
		if steps_remaining != nil && steps_remaining^ <= 0 {
			return true
		}
		return false
	}

	if comp_idx == 0 {
		if anchor.active {
			return _check_has_anchor(ctx, anchor, node_idx, steps_remaining)
		}
		return true
	}

	comb := comp.combinator_before
	switch comb {
	case .Descendant:
		return _match_descendant_ancestors(ctx, node_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)

	case .Child:
		node := &ctx.nodes[node_idx]
		if node.parent_idx >= 0 {
			return _match_complex_at(ctx, node.parent_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)
		}
		if node.in_snippet {
			return _match_snippet_root_parent(ctx, node, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)
		}
		return false

	case .Next_Sibling:
		node := &ctx.nodes[node_idx]
		if node.any_prev_sibling {
			return _match_any_prev_sibling(ctx, node_idx, node.parent_idx, node.in_each, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)
		}
		single_tmp: [1]i32 = ---
		prevs := _node_prev_sibs(node, &single_tmp)
		for prev in prevs {
			if steps_remaining != nil && steps_remaining^ <= 0 {
				return true
			}
			if prev >= 0 && _match_complex_at(ctx, prev, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
		if node.in_snippet && node.parent_idx == -1 && len(prevs) == 0 {
			if ctx.render_any_prev_sib {
				return true
			}
			for prev in ctx.render_prev_sibs {
				if steps_remaining != nil && steps_remaining^ <= 0 {
					return true
				}
				if _match_complex_at(ctx, prev, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining) {
					return true
				}
				if ctx.oom_hit {
					return false
				}
			}
		}
		return false

	case .Subsequent_Sibling:
		return _match_subsequent_siblings(ctx, node_idx, compounds, comp_idx - 1, parent_sels, anchor, depth + 1, steps_remaining)

	case .None, .Column, .Deep_Vue:
		return true
	}

	return false
}

@(private = "file", require_results)
_match_any_prev_sibling :: proc(
	ctx: ^_Match_Ctx,
	node_idx: i32,
	parent_idx: i32,
	in_each: bool,
	compounds: []css_ast.Compound_Selector,
	next_comp_idx: int,
	parent_sels: []css_ast.Complex_Selector,
	anchor: _Has_Anchor,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	limit := len(ctx.nodes) if in_each else int(node_idx)
	for k := limit - 1; k >= 0; k -= 1 {
		if steps_remaining != nil {
			if steps_remaining^ <= 0 {
				return true
			}
			steps_remaining^ -= 1
		}
		if !in_each && i32(k) == node_idx {
			continue
		}
		if ctx.nodes[k].parent_idx == parent_idx {
			if _match_complex_at(ctx, i32(k), compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
	}
	return false
}

@(private = "file", require_results)
_match_descendant_ancestors :: proc(
	ctx: ^_Match_Ctx,
	node_idx: i32,
	compounds: []css_ast.Compound_Selector,
	next_comp_idx: int,
	parent_sels: []css_ast.Complex_Selector,
	anchor: _Has_Anchor,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	cur := node_idx
	reached_snippet_root := false
	max_hops := len(ctx.nodes) + 1

	for hops := 0; hops < max_hops && cur >= 0 && int(cur) < len(ctx.nodes); hops += 1 {
		if steps_remaining != nil && steps_remaining^ <= 0 {
			return true
		}
		node := &ctx.nodes[cur]
		if node.parent_idx < 0 {
			if node.in_snippet {
				reached_snippet_root = true
			}
			break
		}
		anc := node.parent_idx
		if _match_complex_at(ctx, anc, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
		cur = anc
	}

	if reached_snippet_root {
		// Elements inside `{#snippet}` can be rendered inside any ancestor element in the template.
		for k in 0 ..< len(ctx.nodes) {
			if steps_remaining != nil && steps_remaining^ <= 0 {
				return true
			}
			if _match_complex_at(ctx, i32(k), compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
	}

	return false
}

@(private = "file", require_results)
_match_snippet_root_parent :: proc(
	ctx: ^_Match_Ctx,
	node: ^Match_Node,
	compounds: []css_ast.Compound_Selector,
	next_comp_idx: int,
	parent_sels: []css_ast.Complex_Selector,
	anchor: _Has_Anchor,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	tried_specific := false
	if len(ctx.render_parents) > 0 {
		tried_specific = true
		for rp in ctx.render_parents {
			if steps_remaining != nil && steps_remaining^ <= 0 {
				return true
			}
			if _match_complex_at(ctx, rp, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
	}
	if node.snippet_host_idx >= 0 {
		tried_specific = true
		if _match_complex_at(ctx, node.snippet_host_idx, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}
	if !tried_specific {
		for k in 0 ..< len(ctx.nodes) {
			if steps_remaining != nil && steps_remaining^ <= 0 {
				return true
			}
			if _match_complex_at(ctx, i32(k), compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
	}
	return false
}

@(private = "file", require_results)
_match_subsequent_siblings :: proc(
	ctx: ^_Match_Ctx,
	start_idx: i32,
	compounds: []css_ast.Compound_Selector,
	next_comp_idx: int,
	parent_sels: []css_ast.Complex_Selector,
	anchor: _Has_Anchor,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	if steps_remaining != nil && steps_remaining^ <= 0 {
		return true
	}
	n := len(ctx.nodes)
	if n == 0 || start_idx < 0 || int(start_idx) >= n {
		return false
	}

	start_node := &ctx.nodes[start_idx]
	if start_node.any_prev_sibling {
		return _match_any_prev_sibling(ctx, start_idx, start_node.parent_idx, start_node.in_each, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining)
	}
	if start_node.in_snippet && start_node.parent_idx == -1 && !_node_has_prev_sibs(start_node) && ctx.render_any_prev_sib {
		return true
	}

	// Zero-allocation stack path for templates with <= 256 elements (covers 99.9% of components).
	if n <= 256 {
		visited: [4]u64
		queue: [256]i32 = ---
		head := 0
		tail := 0

		_enqueue_prev_sibs_stack(ctx, start_idx, &visited, &queue, &tail)

		for head < tail {
			if steps_remaining != nil {
				if steps_remaining^ <= 0 {
					return true
				}
				steps_remaining^ -= 1
			}
			sib := queue[head]
			head += 1
			if _match_complex_at(ctx, sib, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
			sib_node := &ctx.nodes[sib]
			if sib_node.any_prev_sibling {
				if _match_any_prev_sibling(ctx, sib, sib_node.parent_idx, sib_node.in_each, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
					return true
				}
				if ctx.oom_hit {
					return false
				}
				continue
			}
			if sib_node.in_snippet && sib_node.parent_idx == -1 && !_node_has_prev_sibs(sib_node) && ctx.render_any_prev_sib {
				return true
			}
			_enqueue_prev_sibs_stack(ctx, sib, &visited, &queue, &tail)
		}
		return false
	}

	// Hoisted generation-stamped BFS buffer path for large templates (> 256 elements):
	// allocated at most once on `_Match_Ctx`, zero allocations inside the backtracking loop.
	if !_ensure_bfs_buffers(ctx) {
		return false
	}

	base := ctx.bfs_queue_top
	defer ctx.bfs_queue_top = base

	gen := _next_bfs_gen(ctx)
	tail := base
	saw_any_prev: i32 = -1

	// Phase 1: Pure non-recursive BFS discovery into `ctx.bfs_queue[base:tail]`.
	// Because no recursive calls occur during discovery, `ctx.bfs_visited` is never clobbered.
	if _enqueue_prev_sibs_hoisted(ctx, start_idx, gen, &tail, steps_remaining) {
		return true
	}

	head := base
	for head < tail {
		sib := ctx.bfs_queue[head]
		head += 1
		sib_node := &ctx.nodes[sib]
		if sib_node.any_prev_sibling {
			if saw_any_prev < 0 {
				saw_any_prev = sib
			}
			continue
		}
		if sib_node.in_snippet && sib_node.parent_idx == -1 && !_node_has_prev_sibs(sib_node) && ctx.render_any_prev_sib {
			return true
		}
		if _enqueue_prev_sibs_hoisted(ctx, sib, gen, &tail, steps_remaining) {
			return true
		}
	}

	// Reserve `ctx.bfs_queue[base:tail]` so recursive `~` calls write strictly at `>= tail`.
	ctx.bfs_queue_top = tail

	// Phase 2: Match discovered siblings recursively.
	for i := base; i < tail; i += 1 {
		if steps_remaining != nil && steps_remaining^ <= 0 {
			return true
		}
		sib := ctx.bfs_queue[i]
		if _match_complex_at(ctx, sib, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}

	if saw_any_prev >= 0 {
		any_node := &ctx.nodes[saw_any_prev]
		return _match_any_prev_sibling(ctx, saw_any_prev, any_node.parent_idx, any_node.in_each, compounds, next_comp_idx, parent_sels, anchor, depth, steps_remaining)
	}

	return false
}

@(private = "file")
_enqueue_prev_sibs_stack :: proc "contextless" (
	ctx: ^_Match_Ctx,
	cur_idx: i32,
	visited: ^[4]u64,
	queue: ^[256]i32,
	tail: ^int,
) {
	node := &ctx.nodes[cur_idx]
	single_tmp: [1]i32 = ---
	prevs := _node_prev_sibs(node, &single_tmp)
	for p in prevs {
		if p < 0 || int(p) >= len(ctx.nodes) || tail^ >= 256 {
			continue
		}
		word := uint(p) >> 6
		bit := u64(1) << (uint(p) & 63)
		if (visited[word] & bit) == 0 {
			visited[word] |= bit
			queue[tail^] = p
			tail^ += 1
		}
	}
	if node.in_snippet && node.parent_idx == -1 && len(prevs) == 0 {
		for p in ctx.render_prev_sibs {
			if p < 0 || int(p) >= len(ctx.nodes) || tail^ >= 256 {
				continue
			}
			word := uint(p) >> 6
			bit := u64(1) << (uint(p) & 63)
			if (visited[word] & bit) == 0 {
				visited[word] |= bit
				queue[tail^] = p
				tail^ += 1
			}
		}
	}
}

// Enqueue unvisited preceding siblings into the hoisted `ctx.bfs_queue`.
// Returns true iff the step budget or queue capacity was exhausted (caller should return conservative true).
@(private = "file", require_results)
_enqueue_prev_sibs_hoisted :: proc "contextless" (
	ctx: ^_Match_Ctx,
	cur_idx: i32,
	gen: u32,
	tail: ^int,
	steps_remaining: ^int,
) -> bool {
	node := &ctx.nodes[cur_idx]
	single_tmp: [1]i32 = ---
	prevs := _node_prev_sibs(node, &single_tmp)
	for p in prevs {
		if p < 0 || int(p) >= len(ctx.nodes) {
			continue
		}
		if ctx.bfs_visited[p] != gen {
			if steps_remaining != nil {
				if steps_remaining^ <= 0 {
					return true
				}
				steps_remaining^ -= 1
			}
			if tail^ >= len(ctx.bfs_queue) {
				return true
			}
			ctx.bfs_visited[p] = gen
			ctx.bfs_queue[tail^] = p
			tail^ += 1
		}
	}
	if node.in_snippet && node.parent_idx == -1 && len(prevs) == 0 {
		for p in ctx.render_prev_sibs {
			if p < 0 || int(p) >= len(ctx.nodes) {
				continue
			}
			if ctx.bfs_visited[p] != gen {
				if steps_remaining != nil {
					if steps_remaining^ <= 0 {
						return true
					}
					steps_remaining^ -= 1
				}
				if tail^ >= len(ctx.bfs_queue) {
					return true
				}
				ctx.bfs_visited[p] = gen
				ctx.bfs_queue[tail^] = p
				tail^ += 1
			}
		}
	}
	return false
}

// =============================================================================
// Compound, Sub-Selector, Attribute & Pseudo-Class Matching
// =============================================================================

@(private = "file", require_results)
_match_compound :: proc(
	ctx: ^_Match_Ctx,
	node_idx: i32,
	comp: css_ast.Compound_Selector,
	parent_sels: []css_ast.Complex_Selector,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	node := &ctx.nodes[node_idx]

	if comp.type_sel != nil {
		if !_match_type_selector(node, comp.type_sel) {
			return false
		}
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s != nil && !_match_type_selector(node, s) {
				return false
			}

		case ^css_ast.Class_Selector:
			if s != nil && !_match_class_selector(node, s.name) {
				return false
			}

		case ^css_ast.Id_Selector:
			if s != nil && !_match_id_selector(node, s.name) {
				return false
			}

		case ^css_ast.Attr_Selector:
			if s != nil && !_match_attr_selector(node, s) {
				return false
			}

		case ^css_ast.Pseudo_Class_Selector:
			if s != nil && !_match_pseudo_class(ctx, node_idx, s, parent_sels, depth, steps_remaining) {
				return false
			}

		case ^css_ast.Pseudo_Element_Selector:
			// Pseudo-elements (`::before`, `::after`, `::placeholder`, ...) match the host element.

		case ^css_ast.Nesting_Selector:
			// Reached only when `&` appears inside `:is(&)`/`:not(&)`/`:has(&)`.
			if len(parent_sels) > 0 {
				any_parent := false
				for ps in parent_sels {
					if _match_complex_at(ctx, node_idx, ps.compounds, len(ps.compounds) - 1, nil, {}, depth + 1, steps_remaining) {
						any_parent = true
						break
					}
					if ctx.oom_hit {
						return false
					}
				}
				if !any_parent {
					return false
				}
			}

		case ^css_ast.Bogus_Sub_Selector:
			// Conservatively allow malformed sub-selectors to avoid cascading false positives.
		}
	}

	return true
}

@(private = "file", require_results)
_match_type_selector :: #force_inline proc "contextless" (node: ^Match_Node, ts: ^css_ast.Type_Selector) -> bool {
	if (.Universal in ts.flags) || ts.name == "*" || len(ts.name) == 0 {
		return true
	}
	if node.is_dynamic_tag {
		return true
	}
	return css_syntax.ascii_ieq(node.tag_lower, ts.name)
}

@(private = "file", require_results)
_match_class_selector :: proc "contextless" (node: ^Match_Node, class_name: string) -> bool {
	if node.has_spread || node.has_dynamic_class {
		return true
	}
	for c in node.static_classes {
		if c == class_name {
			return true
		}
	}
	for c in node.directive_classes {
		if c == class_name {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_match_id_selector :: #force_inline proc "contextless" (node: ^Match_Node, id_name: string) -> bool {
	if node.has_spread || node.has_dynamic_id {
		return true
	}
	return node.has_static_id && node.static_id == id_name
}

@(private = "file", require_results)
_match_attr_selector :: proc "contextless" (node: ^Match_Node, sel: ^css_ast.Attr_Selector) -> bool {
	if node.has_spread {
		return true
	}

	for attr in node.attrs {
		if !css_syntax.ascii_ieq(attr.name_lower, sel.name) {
			continue
		}
		if sel.matcher == .None || attr.is_dynamic {
			return true
		}
		if _match_attr_value(attr.value, sel.value, sel.matcher, sel.modifier, attr.name_lower) {
			return true
		}
	}

	// Check dynamic class/id, statically resolved `class={...}` expressions, and `class:foo={cond}` directives
	// even when a static `class`/`id` attribute is also present.
	if css_syntax.ascii_ieq(sel.name, "class") {
		if node.has_dynamic_class {
			return true
		}
		if len(node.directive_classes) > 0 || node.has_expr_class {
			if sel.matcher == .None {
				return true
			}
			if sel.matcher == .Includes {
				for sc in node.static_classes {
					if _match_attr_value(sc, sel.value, .Includes, sel.modifier, "class") {
						return true
					}
				}
				for dc in node.directive_classes {
					if _match_attr_value(dc, sel.value, .Includes, sel.modifier, "class") {
						return true
					}
				}
				return false
			}
			// For `=`, `^=`, `$=`, `*=`, `|=`, static + expression/directive classes may concatenate at runtime.
			return true
		}
	}
	if css_syntax.ascii_ieq(sel.name, "id") && node.has_dynamic_id {
		return true
	}
	return false
}

@(private = "file", require_results)
_match_attr_value :: proc "contextless" (
	actual: string,
	expected: string,
	matcher: css_ast.Attr_Matcher,
	modifier: css_ast.Attr_Modifier,
	attr_name_lower: string,
) -> bool {
	ci := false
	switch modifier {
	case .I:
		ci = true
	case .S:
		ci = false
	case .None:
		ci = _is_html_case_insensitive_attr(attr_name_lower)
	}

	switch matcher {
	case .None:
		return true

	case .Exact:
		return css_syntax.ascii_ieq(actual, expected) if ci else (actual == expected)

	case .Includes:
		if len(expected) == 0 {
			return false
		}
		for b in transmute([]u8)expected {
			if html.is_html_whitespace(b) {
				return false
			}
		}
		i := 0
		n := len(actual)
		for i < n {
			for i < n && html.is_html_whitespace(actual[i]) {
				i += 1
			}
			start := i
			for i < n && !html.is_html_whitespace(actual[i]) {
				i += 1
			}
			if i > start {
				tok := actual[start:i]
				if ci ? css_syntax.ascii_ieq(tok, expected) : (tok == expected) {
					return true
				}
			}
		}
		return false

	case .Dash_Match:
		if len(actual) < len(expected) {
			return false
		}
		prefix := actual[:len(expected)]
		if !(ci ? css_syntax.ascii_ieq(prefix, expected) : (prefix == expected)) {
			return false
		}
		return len(actual) == len(expected) || actual[len(expected)] == '-'

	case .Prefix:
		if len(expected) == 0 || len(actual) < len(expected) {
			return false
		}
		prefix := actual[:len(expected)]
		return css_syntax.ascii_ieq(prefix, expected) if ci else (prefix == expected)

	case .Suffix:
		if len(expected) == 0 || len(actual) < len(expected) {
			return false
		}
		suffix := actual[len(actual) - len(expected):]
		return css_syntax.ascii_ieq(suffix, expected) if ci else (suffix == expected)

	case .Substring:
		if len(expected) == 0 || len(actual) < len(expected) {
			return false
		}
		limit := len(actual) - len(expected)
		if !ci {
			for i in 0 ..= limit {
				if actual[i : i + len(expected)] == expected {
					return true
				}
			}
			return false
		}
		for i in 0 ..= limit {
			if css_syntax.ascii_ieq(actual[i : i + len(expected)], expected) {
				return true
			}
		}
		return false
	}

	return false
}

@(private = "file", require_results)
_is_html_case_insensitive_attr :: proc "contextless" (name_lower: string) -> bool {
	switch name_lower {
	case "accept", "accept-charset", "align", "alink", "autocomplete", "axis", "bgcolor",
	     "charset", "checked", "clear", "codetype", "color", "compact", "crossorigin",
	     "declare", "decoding", "defer", "dir", "direction", "disabled", "enctype",
	     "face", "fetchpriority", "frame", "hreflang", "http-equiv", "inputmode", "ismap",
	     "lang", "language", "link", "loading", "media", "method", "multiple", "nohref",
	     "noresize", "noshade", "nowrap", "preload", "readonly", "referrerpolicy", "rel",
	     "rev", "rules", "scope", "scrolling", "selected", "shape", "target", "text",
	     "type", "valign", "valuetype", "vlink", "wrap":
		return true
	}
	return false
}

@(private = "file", require_results)
_match_pseudo_class :: proc(
	ctx: ^_Match_Ctx,
	node_idx: i32,
	pc: ^css_ast.Pseudo_Class_Selector,
	parent_sels: []css_ast.Complex_Selector,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	if steps_remaining != nil && steps_remaining^ <= 0 {
		return true
	}
	if depth >= MAX_MATCH_DEPTH {
		return true
	}

	// `:global(...)` / `:global` always matches inside a compound.
	if css_syntax.ascii_ieq(pc.name, "global") {
		return true
	}

	// `:is(...)`, `:where(...)`, `:-webkit-any(...)`, `:-moz-any(...)`, `:matches(...)`.
	if css_syntax.ascii_ieq(pc.name, "is") ||
	   css_syntax.ascii_ieq(pc.name, "where") ||
	   css_syntax.ascii_ieq(pc.name, "matches") ||
	   css_syntax.ascii_ieq(pc.name, "-webkit-any") ||
	   css_syntax.ascii_ieq(pc.name, "-moz-any") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		for inner in pc.arg.data.selectors {
			if _selector_should_skip(inner) {
				return true
			}
			// Trim trailing/leading purely-global compounds inside `:is(...)`/`:where(...)`.
			right := len(inner.compounds)
			for right > 0 && _compound_is_purely_global(inner.compounds[right - 1]) {
				right -= 1
			}
			if right == 0 {
				return true
			}
			left := 0
			for left < right && _compound_is_purely_global(inner.compounds[left]) {
				left += 1
			}
			if left >= right {
				return true
			}
			eff := inner.compounds[left:right]
			if _match_complex_at(ctx, node_idx, eff, len(eff) - 1, parent_sels, {}, depth + 1, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
		return false
	}

	// `:not(...)`: conservative — fails only when an inner argument provably ALWAYS matches statically.
	if css_syntax.ascii_ieq(pc.name, "not") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		node := &ctx.nodes[node_idx]
		for inner in pc.arg.data.selectors {
			if _definitely_matches_static(node, inner) {
				return false
			}
		}
		return true
	}

	// `:has(...)`: match relative selector list anchored at `node_idx`.
	if css_syntax.ascii_ieq(pc.name, "has") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		for rel in pc.arg.data.selectors {
			if _match_has_relative(ctx, node_idx, rel, parent_sels, depth + 1, steps_remaining) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
		return false
	}

	// `:nth-child(... of S)` / `:nth-last-child(... of S)`: verify `of` selector list if present.
	if css_syntax.ascii_ieq(pc.name, "nth-child") || css_syntax.ascii_ieq(pc.name, "nth-last-child") {
		if pc.arg.form == .Nth && pc.arg.data.nth != nil && len(pc.arg.data.nth.of_selectors) > 0 {
			for of_sel in pc.arg.data.nth.of_selectors {
				if _selector_should_skip(of_sel) {
					return true
				}
				if _match_complex_at(ctx, node_idx, of_sel.compounds, len(of_sel.compounds) - 1, parent_sels, {}, depth + 1, steps_remaining) {
					return true
				}
				if ctx.oom_hit {
					return false
				}
			}
			return false
		}
		return true
	}

	// Bare `:root` only matches `<html>` (never a typical Svelte component element unless explicit `<html>`).
	if css_syntax.ascii_ieq(pc.name, "root") {
		node := &ctx.nodes[node_idx]
		return node.is_dynamic_tag || node.tag_lower == "html"
	}

	// Interactive, structural, and dynamic pseudo-classes (`:hover`, `:focus`, `:first-child`, etc.) always match.
	return true
}

// Conservative static certainty check used exclusively for `:not(...)`.
// Returns true ONLY when `sel` is guaranteed to match `node` unconditionally at runtime.
@(private = "file", require_results)
_definitely_matches_static :: proc "contextless" (node: ^Match_Node, sel: css_ast.Complex_Selector) -> bool {
	if len(sel.compounds) != 1 || (.Has_Bogus in sel.flags) {
		return false
	}
	comp := sel.compounds[0]
	if comp.combinator_before != .None {
		return false
	}

	if comp.type_sel != nil {
		ts := comp.type_sel
		is_univ := (.Universal in ts.flags) || ts.name == "*" || len(ts.name) == 0
		if !is_univ {
			if node.is_dynamic_tag || !css_syntax.ascii_ieq(node.tag_lower, ts.name) {
				return false
			}
		}
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s == nil {
				continue
			}
			is_univ := (.Universal in s.flags) || s.name == "*" || len(s.name) == 0
			if !is_univ && (node.is_dynamic_tag || !css_syntax.ascii_ieq(node.tag_lower, s.name)) {
				return false
			}
		case ^css_ast.Class_Selector:
			if s == nil {
				continue
			}
			// Only unconditionally present static classes count (never conditional `class:foo` or dynamic class).
			in_static := false
			for c in node.static_classes {
				if c == s.name {
					in_static = true
					break
				}
			}
			if !in_static {
				return false
			}
		case ^css_ast.Id_Selector:
			if s == nil {
				continue
			}
			if !node.has_static_id || node.static_id != s.name {
				return false
			}
		case ^css_ast.Attr_Selector:
			if s == nil {
				continue
			}
			if css_syntax.ascii_ieq(s.name, "class") && s.matcher != .None && (node.has_dynamic_class || node.has_expr_class || len(node.directive_classes) > 0) {
				return false
			}
			matched_static := false
			for attr in node.attrs {
				if !attr.is_dynamic && css_syntax.ascii_ieq(attr.name_lower, s.name) {
					if s.matcher == .None || _match_attr_value(attr.value, s.value, s.matcher, s.modifier, attr.name_lower) {
						matched_static = true
						break
					}
				}
			}
			if !matched_static {
				return false
			}
		case ^css_ast.Pseudo_Class_Selector,
		     ^css_ast.Pseudo_Element_Selector,
		     ^css_ast.Nesting_Selector,
		     ^css_ast.Bogus_Sub_Selector:
			// Dynamic/functional/unknown sub-selectors cannot be proven unconditionally true.
			return false
		}
	}

	return true
}

@(private = "file", require_results)
_match_has_relative :: proc(
	ctx: ^_Match_Ctx,
	anchor_idx: i32,
	rel: css_ast.Complex_Selector,
	parent_sels: []css_ast.Complex_Selector,
	depth: int,
	steps_remaining: ^int,
) -> bool {
	if steps_remaining != nil && steps_remaining^ <= 0 {
		return true
	}
	if depth >= MAX_MATCH_DEPTH || len(rel.compounds) == 0 || (.Has_Bogus in rel.flags) {
		return true
	}
	if _selector_should_skip(rel) {
		return true
	}

	// If `:has(...)` contains any `:global(...)` segment, conservatively allow it.
	for comp in rel.compounds {
		if _compound_is_purely_global(comp) {
			return true
		}
	}

	lead_comb := rel.compounds[0].combinator_before
	if lead_comb == .None {
		lead_comb = .Descendant
	}

	anchor := _Has_Anchor{
		active   = true,
		node_idx = anchor_idx,
		comb     = lead_comb,
	}

	last_idx := len(rel.compounds) - 1
	for i in 0 ..< len(ctx.nodes) {
		if steps_remaining != nil && steps_remaining^ <= 0 {
			return true
		}
		if _match_complex_at(ctx, i32(i), rel.compounds, last_idx, parent_sels, anchor, depth, steps_remaining) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_check_has_anchor_or_self :: proc(
	ctx: ^_Match_Ctx,
	anchor: _Has_Anchor,
	target_idx: i32,
	steps_remaining: ^int,
) -> bool {
	if target_idx == anchor.node_idx {
		return true
	}
	return _check_has_anchor(ctx, anchor, target_idx, steps_remaining)
}

@(private = "file", require_results)
_check_has_anchor :: proc(
	ctx: ^_Match_Ctx,
	anchor: _Has_Anchor,
	target_idx: i32,
	steps_remaining: ^int,
) -> bool {
	if target_idx < 0 || int(target_idx) >= len(ctx.nodes) {
		return false
	}
	target := &ctx.nodes[target_idx]

	switch anchor.comb {
	case .Descendant, .None:
		cur := target_idx
		max_hops := len(ctx.nodes) + 1
		for hops := 0; hops < max_hops && cur >= 0 && int(cur) < len(ctx.nodes); hops += 1 {
			node := &ctx.nodes[cur]
			if node.parent_idx == anchor.node_idx {
				return true
			}
			if node.parent_idx < 0 {
				if node.in_snippet {
					return true
				}
				break
			}
			cur = node.parent_idx
		}
		return false

	case .Child:
		if target.parent_idx == anchor.node_idx {
			return true
		}
		if target.parent_idx < 0 && target.in_snippet {
			for rp in ctx.render_parents {
				if rp == anchor.node_idx {
					return true
				}
			}
			if target.snippet_host_idx == anchor.node_idx {
				return true
			}
			return len(ctx.render_parents) == 0 && target.snippet_host_idx < 0
		}
		return false

	case .Next_Sibling:
		if target.any_prev_sibling {
			if anchor.node_idx >= 0 && int(anchor.node_idx) < len(ctx.nodes) {
				return ctx.nodes[anchor.node_idx].parent_idx == target.parent_idx &&
				       (target.in_each || anchor.node_idx < target_idx)
			}
			return false
		}
		single_tmp: [1]i32 = ---
		for prev in _node_prev_sibs(target, &single_tmp) {
			if prev == anchor.node_idx {
				return true
			}
		}
		return false

	case .Subsequent_Sibling:
		return _is_transitive_prev_sibling(ctx, target_idx, anchor.node_idx, steps_remaining)

	case .Column, .Deep_Vue:
		return true
	}

	return false
}

@(private = "file", require_results)
_is_transitive_prev_sibling :: proc(
	ctx: ^_Match_Ctx,
	start_idx: i32,
	wanted_idx: i32,
	steps_remaining: ^int,
) -> bool {
	if steps_remaining != nil && steps_remaining^ <= 0 {
		return true
	}
	n := len(ctx.nodes)
	if n == 0 || start_idx < 0 || int(start_idx) >= n || wanted_idx < 0 || int(wanted_idx) >= n {
		return false
	}

	start_node := &ctx.nodes[start_idx]
	if start_node.any_prev_sibling {
		return ctx.nodes[wanted_idx].parent_idx == start_node.parent_idx &&
		       (start_node.in_each || wanted_idx < start_idx)
	}

	if n <= 256 {
		visited: [4]u64
		queue: [256]i32 = ---
		head := 0
		tail := 0
		_enqueue_prev_sibs_stack(ctx, start_idx, &visited, &queue, &tail)
		for head < tail {
			if steps_remaining != nil {
				if steps_remaining^ <= 0 {
					return true
				}
				steps_remaining^ -= 1
			}
			sib := queue[head]
			head += 1
			if sib == wanted_idx {
				return true
			}
			sib_node := &ctx.nodes[sib]
			if sib_node.any_prev_sibling {
				if ctx.nodes[wanted_idx].parent_idx == sib_node.parent_idx &&
				   (sib_node.in_each || wanted_idx < sib) {
					return true
				}
				continue
			}
			_enqueue_prev_sibs_stack(ctx, sib, &visited, &queue, &tail)
		}
		return false
	}

	if !_ensure_bfs_buffers(ctx) {
		return false
	}
	base := ctx.bfs_queue_top
	defer ctx.bfs_queue_top = base

	gen := _next_bfs_gen(ctx)
	tail := base
	if _enqueue_prev_sibs_hoisted(ctx, start_idx, gen, &tail, steps_remaining) {
		return true
	}
	head := base
	for head < tail {
		sib := ctx.bfs_queue[head]
		head += 1
		if sib == wanted_idx {
			return true
		}
		sib_node := &ctx.nodes[sib]
		if sib_node.any_prev_sibling {
			if ctx.nodes[wanted_idx].parent_idx == sib_node.parent_idx &&
			   (sib_node.in_each || wanted_idx < sib) {
				return true
			}
			continue
		}
		if _enqueue_prev_sibs_hoisted(ctx, sib, gen, &tail, steps_remaining) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ascii_has_prefix_ignore_case :: #force_inline proc "contextless" (s: string, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	return css_syntax.ascii_ieq(s[:len(prefix)], prefix)
}
