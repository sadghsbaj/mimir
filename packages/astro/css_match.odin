#+vet explicit-allocators
package mimir_astro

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
// Scoped CSS Diagnostics Partition (H5850..=H5899)
// =============================================================================

DIAG_H_ASTRO_CSS_UNUSED_SELECTOR :: diag.Diag_Code(5850)
DIAG_H_ASTRO_CSS_EMPTY_GLOBAL    :: diag.Diag_Code(5851)
DIAG_H_ASTRO_CSS_INVALID_GLOBAL  :: diag.Diag_Code(5852)

// =============================================================================
// Public API — Astro Scoped CSS Unused Selector Matcher
// =============================================================================

// Single scoped CSS selector that matched zero elements in the Astro template.
Unused_Css_Selector :: struct {
	style_index:  u32,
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

// Result of matching an Astro component's scoped `<style>` block against its template.
Css_Match_Result :: struct {
	unused:        []Unused_Css_Selector,
	matched_count: u32,
	total_checked: u32,
	oom_hit:       bool,
}

// Return true iff `tag_lower` is in Astro's `NEVER_SCOPED_ELEMENTS` set
// (from `withastro/compiler-rs` `css_scoping.rs`: elements that never receive scope attributes).
@(require_results)
is_never_scoped_element :: proc "contextless" (tag_lower: string) -> bool {
	switch tag_lower {
	case "fragment", "base", "font", "frame", "frameset", "head",
	     "link", "meta", "noframes", "noscript", "script", "style",
	     "slot", "title":
		return true
	}
	return false
}

// Match every scoped CSS style rule in `style` / `css_sem` against the Astro template in `doc`.
// Skips non-scoped styles (`<style is:global>`, `<style is:inline>`, etc.).
// All intermediate and returned buffers are allocated exclusively in `a`.
@(require_results)
match_scoped_css :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	style: ^Style_Block,
	css_sem: ^css_semantic.Semantic_Model,
	bag: ^diag.Diag_Bag = nil,
	opts: Css_Match_Options = CSS_MATCH_OPTIONS_DEFAULT,
	style_index: u32 = 0,
) -> Css_Match_Result {
	if doc == nil || style == nil || !style.is_scoped || style.stylesheet == nil || css_sem == nil {
		return {}
	}
	if a == nil {
		return Css_Match_Result{oom_hit = true}
	}

	sheet := style.stylesheet
	if len(css_sem.rules) == 0 || sheet.node_count == 0 {
		return {}
	}

	alloc := arena.allocator(a)

	// 1. Single pre-pass: flatten template elements (including nested Host_Expr markup) into Match_Node index.
	tidx: _Template_Index
	if !_template_index_build(&tidx, a, doc, alloc) {
		return Css_Match_Result{oom_hit = true}
	}

	return _match_scoped_css_with_index(a, doc, style, css_sem, &tidx, bag, opts, style_index)
}

@(private = "package", require_results)
_match_scoped_css_with_index :: proc(
	a: ^arena.Arena,
	doc: ^Document,
	style: ^Style_Block,
	css_sem: ^css_semantic.Semantic_Model,
	tidx: ^_Template_Index,
	bag: ^diag.Diag_Bag,
	opts: Css_Match_Options,
	style_index: u32,
) -> Css_Match_Result {
	if doc == nil || style == nil || !style.is_scoped || style.stylesheet == nil || css_sem == nil || tidx == nil {
		return {}
	}
	sheet := style.stylesheet
	if len(css_sem.rules) == 0 || sheet.node_count == 0 {
		return {}
	}

	alloc := arena.allocator(a)

	// Index CSS AST Style_Rule pointers by dense Node_Id for O(1) lookup.
	style_rules, sr_err := make([]^css_ast.Style_Rule, int(sheet.node_count), alloc)
	if sr_err != nil {
		return Css_Match_Result{oom_hit = true}
	}
	_index_css_style_rules(sheet.items, style_rules, 0)

	expanded_by_rule, exp_err := make([][]css_ast.Complex_Selector, len(css_sem.rules), alloc)
	if exp_err != nil {
		return Css_Match_Result{oom_hit = true}
	}

	unused_list, ul_err := make([dynamic]Unused_Css_Selector, 0, 8, alloc)
	if ul_err != nil {
		return Css_Match_Result{oom_hit = true}
	}

	mctx := _Match_Ctx{
		nodes = tidx.nodes[:],
		alloc = alloc,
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

		// Validate `:global(...)` usage inside selectors even if the selector is skipped from matching.
		if opts.emit_diagnostics && bag != nil {
			for sel in ast_rule.selectors {
				_validate_astro_global_pseudos(sel, doc.source_id, bag, false, 0)
			}
		}

		parent_style_id := _find_enclosing_style_rule(css_sem, rule_id)
		parent_expanded: []css_ast.Complex_Selector
		if !css_syntax.rule_id_is_none(parent_style_id) && int(parent_style_id) < len(expanded_by_rule) {
			parent_expanded = expanded_by_rule[parent_style_id]
		}

		resolved_sels := css_semantic.rule_selectors(css_sem, rule_id)
		has_children := !css_syntax.rule_id_is_none(css_sem.rules.first_child[rule_id])

		rule_expanded: [dynamic]css_ast.Complex_Selector
		if has_children {
			re, re_err := make([dynamic]css_ast.Complex_Selector, 0, len(ast_rule.selectors), alloc)
			if re_err != nil {
				oom_hit = true
				break
			}
			rule_expanded = re
		}

		for sel, sel_idx in ast_rule.selectors {
			if .Has_Bogus in sel.flags || len(sel.compounds) == 0 {
				continue
			}

			single_variant: [1]css_ast.Complex_Selector = {sel}
			variants: []css_ast.Complex_Selector
			if len(parent_expanded) == 0 {
				variants = single_variant[:]
			} else {
				v_ok: bool
				variants, v_ok = _expand_selector_variants(alloc, sel, parent_expanded)
				if !v_ok {
					oom_hit = true
					break
				}
			}

			if has_children {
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
			}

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
				style_index  = style_index,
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
						code      = DIAG_H_ASTRO_CSS_UNUSED_SELECTOR,
						severity  = .Warning,
						tag       = "astro.css_unused_selector",
						found     = canonical,
						hint      = "selector does not match any element in template",
					},
				)
			}
		}

		if oom_hit {
			break
		}
		if has_children {
			expanded_by_rule[rule_id] = rule_expanded[:]
		}
	}

	return Css_Match_Result{
		unused        = unused_list[:] if len(unused_list) > 0 else nil,
		matched_count = matched_count,
		total_checked = total_checked,
		oom_hit       = oom_hit || mctx.oom_hit,
	}
}

// =============================================================================
// `:global(...)` Static Validation (Astro `css_scoping.rs` rules)
// =============================================================================

@(private = "file")
_validate_astro_global_pseudos :: proc(
	sel: css_ast.Complex_Selector,
	source_id: sp.Source_Id,
	bag: ^diag.Diag_Bag,
	in_single_selector_pseudo: bool,
	depth: int,
) {
	if depth >= MAX_MATCH_DEPTH {
		return
	}
	for comp in sel.compounds {
		for sub in comp.sub_selectors {
			#partial switch s in sub {
			case ^css_ast.Pseudo_Class_Selector:
				if s == nil {
					continue
				}
				if css_syntax.ascii_ieq(s.name, "global") {
					if (.Functional in s.flags) && s.arg.form == .Selector_List {
						if len(s.arg.data.selectors) == 0 {
							diag.bag_push(
								bag,
								diag.Diagnostic{
									span      = s.span,
									source_id = source_id,
									code      = DIAG_H_ASTRO_CSS_EMPTY_GLOBAL,
									severity  = .Warning,
									tag       = "astro.css_empty_global",
									found     = ":global()",
									hint      = "provide a selector inside :global(...)",
								},
							)
						} else if in_single_selector_pseudo && len(s.arg.data.selectors) > 1 {
							diag.bag_push(
								bag,
								diag.Diagnostic{
									span      = s.span,
									source_id = source_id,
									code      = DIAG_H_ASTRO_CSS_INVALID_GLOBAL,
									severity  = .Warning,
									tag       = "astro.css_invalid_global",
									found     = ":global(...)",
									hint      = ":global() with multiple selectors cannot be expanded inside :host() or ::slotted()",
								},
							)
						}
					}
				} else if s.arg.form == .Selector_List {
					is_single := css_syntax.ascii_ieq(s.name, "host") || css_syntax.ascii_ieq(s.name, "host-context")
					for inner in s.arg.data.selectors {
						_validate_astro_global_pseudos(inner, source_id, bag, in_single_selector_pseudo || is_single, depth + 1)
					}
				} else if s.arg.form == .Nth && s.arg.data.nth != nil {
					for inner in s.arg.data.nth.of_selectors {
						_validate_astro_global_pseudos(inner, source_id, bag, in_single_selector_pseudo, depth + 1)
					}
				}
			case ^css_ast.Pseudo_Element_Selector:
				if s == nil {
					continue
				}
				if s.arg.form == .Selector_List {
					is_slotted := css_syntax.ascii_ieq(s.name, "slotted")
					for inner in s.arg.data.selectors {
						_validate_astro_global_pseudos(inner, source_id, bag, in_single_selector_pseudo || is_slotted, depth + 1)
					}
				}
			}
		}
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

@(private = "package")
Match_Node :: struct {
	node_id:           Node_Id,
	parent_idx:        i32,
	prev_single:       i32,
	prev_siblings:     []i32,
	tag_lower:         string,
	static_classes:    []string,
	directive_classes: []string,
	static_id:         string,
	attrs:             []Match_Attr,
	has_dynamic_class: bool,
	has_expr_class:    bool,
	has_static_id:     bool,
	has_dynamic_id:    bool,
	has_spread:        bool,
	has_set_html:      bool,
	is_never_scoped:   bool,
	any_prev_sibling:  bool,
}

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

@(private = "package")
_Template_Index :: struct {
	a:                     ^arena.Arena,
	alloc:                 mem.Allocator,
	nodes:                 [dynamic]Match_Node,
	has_scopeable_element: bool,
	oom_hit:               bool,
}

// =============================================================================
// Template Pre-Pass Indexer
// =============================================================================

@(private = "package", require_results)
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

	idx^ = _Template_Index{
		a     = a,
		alloc = alloc,
		nodes = nodes,
	}

	_ = _index_node_list(idx, doc.children, -1, nil, false, false, 0)
	return !idx.oom_hit
}

@(private = "file")
_Host_Expr_Index_Bridge :: struct {
	idx:         ^_Template_Index,
	parent_idx:  i32,
	in_frontier: []i32,
	overflowed:  bool,
	out_front:   _Frontier,
	depth:       int,
}

@(private = "file")
_index_js_expr_host_nodes :: proc(
	idx: ^_Template_Index,
	expr: js_ast.Expr,
	parent_idx: i32,
	cur: ^_Frontier,
	depth: int,
) {
	if expr == nil || idx.oom_hit || depth >= MAX_TEMPLATE_INDEX_DEPTH {
		return
	}

	// Fast path: leaf expressions without Host_Expr.
	#partial switch _ in expr {
	case ^js_ast.Ident_Ref, ^js_ast.Boolean_Literal, ^js_ast.Null_Literal,
	     ^js_ast.Numeric_Literal, ^js_ast.String_Literal, ^js_ast.This_Expr:
		return
	}

	bridge := _Host_Expr_Index_Bridge{
		idx         = idx,
		parent_idx  = parent_idx,
		in_frontier = _frontier_slice(cur),
		overflowed  = true, // Elements inside dynamic JS expressions (maps/conditionals) may repeat or follow arbitrary siblings.
		out_front   = _clone_frontier(idx, _frontier_slice(cur), cur.overflowed),
		depth       = depth,
	}

	if he, is_host := expr.(^js_ast.Host_Expr); is_host {
		if child, ok := host_expr_to_node(he); ok {
			one := [1]Node{child}
			res := _index_node_list(idx, one[:], parent_idx, _frontier_slice(cur), true, true, depth + 1)
			cur^ = _union_frontiers(idx, &bridge.out_front, &res)
		}
		return
	}

	wctx: js_ast.Walk_Ctx
	wctx.user_data = &bridge

	js_v := js_ast.Visitor{
		kind_filter = {.Host_Expr},
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			b := (^_Host_Expr_Index_Bridge)(ctx.user_data)
			if b.idx.oom_hit {
				return .Stop
			}
			if he, ok := node.(^js_ast.Host_Expr); ok {
				if child, has_child := host_expr_to_node(he); has_child {
					one := [1]Node{child}
					res := _index_node_list(b.idx, one[:], b.parent_idx, b.in_frontier, true, true, b.depth + 1)
					b.out_front = _union_frontiers(b.idx, &b.out_front, &res)
				}
			}
			return .Continue
		},
	}

	js_ast.walk_expr(expr, &js_v, &wctx)
	cur^ = bridge.out_front
}

@(private = "file")
_index_attrs_host_exprs :: proc(idx: ^_Template_Index, attrs: []Attr_Item, parent_idx: i32, depth: int) {
	dummy: _Frontier
	for item in attrs {
		if idx.oom_hit {
			return
		}
		switch it in item {
		case ^Attribute:
			if it != nil && it.expr != nil {
				_index_js_expr_host_nodes(idx, it.expr, parent_idx, &dummy, depth)
			}
		case ^Directive:
			if it != nil && it.expr != nil {
				_index_js_expr_host_nodes(idx, it.expr, parent_idx, &dummy, depth)
			}
		case ^Spread_Attribute:
			if it != nil && it.expr != nil {
				_index_js_expr_host_nodes(idx, it.expr, parent_idx, &dummy, depth)
			}
		case ^Shorthand_Attribute:
			if it != nil && it.expr != nil {
				_index_js_expr_host_nodes(idx, it.expr, parent_idx, &dummy, depth)
			}
		case ^Tag_Comment:
		}
	}
}

@(private = "file", require_results)
_index_node_list :: proc(
	idx: ^_Template_Index,
	nodes: []Node,
	parent_idx: i32,
	in_frontier: []i32,
	in_overflowed: bool,
	in_dynamic_expr: bool,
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
			never_scoped := is_never_scoped_element(n.name_lower)
			if !never_scoped {
				idx.has_scopeable_element = true
			}
			my_idx := _append_match_node(
				idx,
				n.id,
				parent_idx,
				_frontier_slice(&cur),
				cur.overflowed || in_dynamic_expr,
				n.name_lower,
				never_scoped,
				n.attrs,
			)
			if idx.oom_hit {
				return cur
			}
			_index_attrs_host_exprs(idx, n.attrs, my_idx, depth + 1)
			_ = _index_node_list(idx, n.children, my_idx, nil, false, false, depth + 1)
			_reset_frontier_single(idx, &cur, my_idx)
			if idx.oom_hit {
				return cur
			}

		case ^Fragment:
			if n == nil {
				continue
			}
			// Transparent wrapper: passes parent and sibling frontier straight through.
			cur = _index_node_list(idx, n.children, parent_idx, _frontier_slice(&cur), cur.overflowed, in_dynamic_expr, depth + 1)

		case ^Component:
			if n == nil {
				continue
			}
			_index_attrs_host_exprs(idx, n.attrs, parent_idx, depth + 1)
			if n.is_fragment_named {
				// `<Fragment>` is transparent like `<>...</>`.
				cur = _index_node_list(idx, n.children, parent_idx, _frontier_slice(&cur), cur.overflowed, in_dynamic_expr, depth + 1)
			} else if len(n.children) > 0 {
				// Component itself is an opaque boundary, but slotted children belong to this template.
				_ = _index_node_list(idx, n.children, parent_idx, nil, false, false, depth + 1)
			}

		case ^Slot:
			if n == nil {
				continue
			}
			_index_attrs_host_exprs(idx, n.attrs, parent_idx, depth + 1)
			if len(n.children) > 0 {
				_ = _index_node_list(idx, n.children, parent_idx, nil, false, false, depth + 1)
			}

		case ^Expression:
			if n == nil {
				continue
			}
			if len(n.implicit_children) > 0 {
				cur = _index_node_list(idx, n.implicit_children, parent_idx, _frontier_slice(&cur), cur.overflowed, true, depth + 1)
			}
			if n.expr != nil {
				_index_js_expr_host_nodes(idx, n.expr, parent_idx, &cur, depth + 1)
			}
		}
	}

	return cur
}

@(private = "file", require_results)
_append_match_node :: proc(
	idx: ^_Template_Index,
	id: Node_Id,
	parent_idx: i32,
	prev_frontier: []i32,
	any_prev_sibling: bool,
	tag_lower: string,
	is_never_scoped: bool,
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
		prev_single      = prev_single,
		prev_siblings    = prev_slice,
		tag_lower        = tag_lower,
		is_never_scoped  = is_never_scoped,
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
_CLASS_INLINE_CAP :: 16

@(private = "file")
_Class_Vec :: struct {
	inline_buf: ^[_CLASS_INLINE_CAP]string,
	n:          int,
	dyn:        [dynamic]string,
	use_dyn:    bool,
}

@(private = "file")
_Class_Mark :: struct {
	static_len: int,
	cond_len:   int,
}

@(private = "file")
_Class_Collector :: struct {
	idx:        ^_Template_Index,
	static_cls: _Class_Vec,
	cond_cls:   _Class_Vec,
}

@(private = "file", require_results)
_class_collector_mark :: #force_inline proc "contextless" (c: ^_Class_Collector) -> _Class_Mark {
	return _Class_Mark{
		static_len = c.static_cls.n,
		cond_len   = c.cond_cls.n,
	}
}

@(private = "file")
_class_collector_rollback :: #force_inline proc "contextless" (c: ^_Class_Collector, m: _Class_Mark) {
	if m.static_len < c.static_cls.n {
		c.static_cls.n = m.static_len
	}
	if m.cond_len < c.cond_cls.n {
		c.cond_cls.n = m.cond_len
	}
}

@(private = "file")
_class_vec_push :: proc(idx: ^_Template_Index, v: ^_Class_Vec, s: string) {
	if len(s) == 0 || idx.oom_hit {
		return
	}
	if !v.use_dyn {
		if v.n < len(v.inline_buf) {
			v.inline_buf[v.n] = s
			v.n += 1
			return
		}
		d, err := make([dynamic]string, v.n, _CLASS_INLINE_CAP * 2, idx.alloc)
		if err != nil {
			idx.oom_hit = true
			return
		}
		copy(d[:], v.inline_buf[:v.n])
		v.dyn = d
		v.use_dyn = true
	}
	if v.n < len(v.dyn) {
		v.dyn[v.n] = s
		v.n += 1
		return
	}
	if _, err := append(&v.dyn, s); err != nil {
		idx.oom_hit = true
		return
	}
	v.n += 1
}

@(private = "file", require_results)
_is_canonical_decimal_numeric :: #force_inline proc "contextless" (lit: ^js_ast.Numeric_Literal) -> bool {
	return lit != nil && lit.base == .Decimal && lit.flags == {} && len(lit.raw) > 0 && len(lit.raw) <= 15
}

@(private = "file")
_class_collector_push :: #force_inline proc(c: ^_Class_Collector, s: string, conditional: bool) {
	if conditional {
		_class_vec_push(c.idx, &c.cond_cls, s)
	} else {
		_class_vec_push(c.idx, &c.static_cls, s)
	}
}

@(private = "file")
_split_ws_classes :: proc(c: ^_Class_Collector, s: string, conditional: bool) {
	i := 0
	for i < len(s) {
		for i < len(s) && _is_html_ws(s[i]) {
			i += 1
		}
		start := i
		for i < len(s) && !_is_html_ws(s[i]) {
			i += 1
		}
		if i > start {
			_class_collector_push(c, s[start:i], conditional)
			if c.idx.oom_hit {
				return
			}
		}
	}
}

@(private = "file")
_Static_Truth :: enum u8 {
	Dynamic,
	Static_True,
	Static_False,
}

// Iteratively unwrap transparent expression wrappers (parens, TS assertions, sequence tail)
// while counting wrapper depth against `MAX_CLASS_EXPR_DEPTH`.
@(private = "file", require_results)
_unwrap_class_expr :: proc "contextless" (expr: js_ast.Expr, depth: int) -> (js_ast.Expr, int, bool) {
	cur := expr
	d := depth
	for cur != nil {
		if d >= MAX_CLASS_EXPR_DEPTH {
			return nil, d, false
		}
		#partial switch w in cur {
		case ^js_ast.Paren_Expr:
			cur = w.expression
			d += 1
			continue
		case ^js_ast.Ts_As_Expr:
			cur = w.expression
			d += 1
			continue
		case ^js_ast.Ts_Satisfies_Expr:
			cur = w.expression
			d += 1
			continue
		case ^js_ast.Ts_Non_Null_Expr:
			cur = w.expression
			d += 1
			continue
		case ^js_ast.Ts_Type_Assertion:
			cur = w.expression
			d += 1
			continue
		case ^js_ast.Sequence_Expr:
			if len(w.expressions) == 0 {
				return nil, d, false
			}
			cur = w.expressions[len(w.expressions) - 1]
			d += 1
			continue
		}
		return cur, d, true
	}
	return nil, d, false
}

@(private = "file", require_results)
_classify_static_truthiness :: proc "contextless" (expr: js_ast.Expr, depth: int) -> _Static_Truth {
	cur, d, ok := _unwrap_class_expr(expr, depth)
	if !ok || cur == nil {
		return .Dynamic
	}
	#partial switch v in cur {
	case ^js_ast.Boolean_Literal:
		return .Static_True if v.value else .Static_False
	case ^js_ast.Null_Literal:
		return .Static_False
	case ^js_ast.Ident_Ref:
		if v.name == "undefined" {
			return .Static_False
		}
		return .Dynamic
	case ^js_ast.Numeric_Literal:
		if v.value == 0 || v.value != v.value {
			return .Static_False
		}
		return .Static_True
	case ^js_ast.String_Literal:
		return .Static_False if len(string(v.value)) == 0 else .Static_True
	case ^js_ast.Unary_Expr:
		#partial switch v.op {
		case .Void:
			return .Static_False
		case .Logical_Not:
			inner := _classify_static_truthiness(v.argument, d + 1)
			if inner == .Static_True {
				return .Static_False
			}
			if inner == .Static_False {
				return .Static_True
			}
			return .Dynamic
		}
	}
	return .Dynamic
}

// Analyze a spread argument `[...arg]` inside a `class:list` array literal.
// Returns `opaque = true` if the spread iterable cannot be statically decomposed.
@(private = "file", require_results)
_analyze_class_spread_array :: proc(
	c: ^_Class_Collector,
	expr: js_ast.Expr,
	conditional: bool,
	depth: int,
) -> (opaque: bool) {
	cur, d, ok := _unwrap_class_expr(expr, depth)
	if !ok || cur == nil {
		return true
	}
	#partial switch e in cur {
	case ^js_ast.Array_Expr:
		return _analyze_class_expr(c, cur, true, conditional, d)
	case ^js_ast.New_Expr:
		return _analyze_class_expr(c, cur, true, conditional, d)
	case ^js_ast.Conditional_Expr:
		if _analyze_class_spread_array(c, e.consequent, true, d + 1) {
			return true
		}
		return _analyze_class_spread_array(c, e.alternate, true, d + 1)
	}
	return true
}

// Statically analyze an Astro `class:list={expr}` (`allow_clsx = true`) or `class={expr}` /
// template-literal `` class=`...` `` (`allow_clsx = false`) expression.
// Unconditional class tokens go into `c.static_cls`, conditional tokens into `c.cond_cls`.
// Returns `opaque = true` whenever the expression may yield unknown runtime class names.
@(private = "file", require_results)
_analyze_class_expr :: proc(
	c: ^_Class_Collector,
	expr: js_ast.Expr,
	allow_clsx: bool,
	conditional: bool,
	depth: int,
) -> (opaque: bool) {
	if c.idx.oom_hit {
		return true
	}
	cur, d, ok := _unwrap_class_expr(expr, depth)
	if !ok || cur == nil {
		return true
	}

	#partial switch e in cur {
	case ^js_ast.String_Literal:
		_split_ws_classes(c, string(e.value), conditional)
		return false

	case ^js_ast.Template_Literal:
		n_exprs := len(e.expressions)
		if n_exprs == 0 {
			if len(e.quasis) == 1 {
				if .Cooked_Invalid in e.quasis[0].flags {
					return true
				}
				_split_ws_classes(c, string(e.quasis[0].cooked), conditional)
			}
			return false
		}
		if len(e.quasis) != n_exprs + 1 {
			return true
		}
		// Verify every quasi is valid and every `${expr}` is whitespace-isolated
		// (rejects partial token concatenation such as `` `btn-${size}` `` or `` `${a}${b}` ``).
		for q, qi in e.quasis {
			if .Cooked_Invalid in q.flags {
				return true
			}
			qs := string(q.cooked)
			if qi == 0 {
				if len(qs) > 0 && !_is_html_ws(qs[len(qs) - 1]) {
					return true
				}
			} else if qi == n_exprs {
				if len(qs) > 0 && !_is_html_ws(qs[0]) {
					return true
				}
			} else {
				if len(qs) == 0 || !_is_html_ws(qs[0]) || !_is_html_ws(qs[len(qs) - 1]) {
					return true
				}
			}
		}
		for q in e.quasis {
			_split_ws_classes(c, string(q.cooked), conditional)
			if c.idx.oom_hit {
				return true
			}
		}
		for sub in e.expressions {
			if _analyze_class_expr(c, sub, false, conditional, d + 1) {
				return true
			}
		}
		return false

	case ^js_ast.Array_Expr:
		if !allow_clsx {
			return true
		}
		for elem in e.elements {
			if c.idx.oom_hit {
				return true
			}
			if _, is_elision := elem.(^js_ast.Elision); is_elision {
				continue
			}
			if sp_el, is_spread := elem.(^js_ast.Spread_Element); is_spread {
				if sp_el == nil || _analyze_class_spread_array(c, sp_el.argument, conditional, d + 1) {
					return true
				}
				continue
			}
			sub_expr, is_expr := js_ast.array_elem_as_expr(elem)
			if !is_expr || _analyze_class_expr(c, sub_expr, true, conditional, d + 1) {
				return true
			}
		}
		return false

	case ^js_ast.Object_Expr:
		if !allow_clsx {
			return true
		}
		// Only allow unconditional (`static_classes`) promotion when the object literal has
		// no spreads, no computed keys, no methods/accessors, and no duplicate canonical keys.
		can_uncond := !conditional && len(e.properties) <= _CLASS_INLINE_CAP
		seen_keys: [_CLASS_INLINE_CAP]string = ---
		seen_n := 0
		if can_uncond {
			for prop_kind in e.properties {
				pk, is_prop := prop_kind.(^js_ast.Object_Property)
				if !is_prop || pk == nil || pk.kind != .Init || (.Computed in pk.flags) {
					can_uncond = false
					break
				}
				key := js_ast.object_property_key(pk)
				canon := ""
				#partial switch k in key {
				case ^js_ast.Ident_Name:
					if k == nil {
						can_uncond = false
						break
					}
					canon = k.name
				case ^js_ast.String_Literal:
					if k == nil {
						can_uncond = false
						break
					}
					canon = string(k.value)
				case ^js_ast.Numeric_Literal:
					if !_is_canonical_decimal_numeric(k) {
						can_uncond = false
						break
					}
					canon = k.raw
				case:
					can_uncond = false
				}
				if !can_uncond {
					break
				}
				for j in 0 ..< seen_n {
					if seen_keys[j] == canon {
						can_uncond = false
						break
					}
				}
				if !can_uncond {
					break
				}
				seen_keys[seen_n] = canon
				seen_n += 1
			}
		}

		for prop_kind in e.properties {
			if c.idx.oom_hit {
				return true
			}
			switch pk in prop_kind {
			case ^js_ast.Spread_Element:
				if pk == nil {
					return true
				}
				sp_cur, sp_d, sp_ok := _unwrap_class_expr(pk.argument, d + 1)
				if !sp_ok {
					return true
				}
				if _, is_obj := sp_cur.(^js_ast.Object_Expr); is_obj {
					if _analyze_class_expr(c, sp_cur, true, true, sp_d) {
						return true
					}
					continue
				}
				return true

			case ^js_ast.Object_Method_Property:
				return true

			case ^js_ast.Object_Property:
				if pk == nil || pk.kind != .Init {
					return true
				}
				key := js_ast.object_property_key(pk)
				// Annex B `__proto__` prototype mutation adds inherited enumerable keys -> opaque.
				if !(.Computed in pk.flags) && !(.Shorthand in pk.flags) {
					#partial switch k in key {
					case ^js_ast.Ident_Name:
						if k != nil && k.name == "__proto__" {
							return true
						}
					case ^js_ast.String_Literal:
						if k != nil && string(k.value) == "__proto__" {
							return true
						}
					}
				}
				truth := _classify_static_truthiness(pk.value, d + 1)
				val_uncond := can_uncond && truth == .Static_True
				key_cond := !val_uncond
				if .Computed in pk.flags {
					key_expr, key_ok := js_ast.property_key_as_expr(key)
					if !key_ok || _analyze_class_expr(c, key_expr, false, key_cond, d + 1) {
						return true
					}
				} else {
					#partial switch k in key {
					case ^js_ast.Ident_Name:
						if k == nil {
							return true
						}
						_class_collector_push(c, k.name, key_cond)
					case ^js_ast.String_Literal:
						if k == nil {
							return true
						}
						_split_ws_classes(c, string(k.value), key_cond)
					case ^js_ast.Numeric_Literal:
						if !_is_canonical_decimal_numeric(k) {
							return true
						}
						_class_collector_push(c, k.raw, key_cond)
					case:
						return true
					}
				}
			}
		}
		return false

	case ^js_ast.New_Expr:
		if !allow_clsx {
			return true
		}
		callee_cur, _, callee_ok := _unwrap_class_expr(e.callee, d + 1)
		if !callee_ok {
			return true
		}
		id_ref, is_id := callee_cur.(^js_ast.Ident_Ref)
		if !is_id || id_ref == nil || id_ref.name != "Set" {
			return true
		}
		if len(e.arguments) == 0 {
			return false
		}
		if len(e.arguments) != 1 {
			return true
		}
		arg_expr, arg_ok := js_ast.argument_as_expr(e.arguments[0])
		if !arg_ok {
			return true
		}
		arg_cur, arg_d, unwrap_ok := _unwrap_class_expr(arg_expr, d + 1)
		if !unwrap_ok || arg_cur == nil {
			return true
		}
		#partial switch a in arg_cur {
		case ^js_ast.Array_Expr:
			return _analyze_class_expr(c, arg_cur, true, conditional, arg_d)
		case ^js_ast.New_Expr:
			return _analyze_class_expr(c, arg_cur, true, conditional, arg_d)
		case ^js_ast.Null_Literal:
			return false
		case ^js_ast.Ident_Ref:
			return a.name != "undefined"
		}
		return true

	case ^js_ast.Conditional_Expr:
		if _analyze_class_expr(c, e.consequent, allow_clsx, true, d + 1) {
			return true
		}
		return _analyze_class_expr(c, e.alternate, allow_clsx, true, d + 1)

	case ^js_ast.Logical_Expr:
		switch e.op {
		case .And:
			if !allow_clsx {
				// In `To_String` mode, a falsy LHS stringifies rather than being ignored by clsx.
				_class_collector_push(c, "false", true)
				_class_collector_push(c, "0", true)
				_class_collector_push(c, "NaN", true)
				_class_collector_push(c, "null", true)
				_class_collector_push(c, "undefined", true)
			}
			return _analyze_class_expr(c, e.right, allow_clsx, true, d + 1)
		case .Or, .Coalesce:
			if _analyze_class_expr(c, e.left, allow_clsx, true, d + 1) {
				return true
			}
			return _analyze_class_expr(c, e.right, allow_clsx, true, d + 1)
		}
		return true

	case ^js_ast.Null_Literal:
		if !allow_clsx {
			_class_collector_push(c, "null", conditional)
		}
		return false

	case ^js_ast.Boolean_Literal:
		if !allow_clsx {
			_class_collector_push(c, "true" if e.value else "false", conditional)
		}
		return false

	case ^js_ast.Numeric_Literal:
		if !_is_canonical_decimal_numeric(e) {
			return true
		}
		if allow_clsx && (e.value == 0 || e.value != e.value) {
			return false
		}
		_class_collector_push(c, e.raw, conditional)
		return false

	case ^js_ast.Ident_Ref:
		if e.name != "undefined" {
			return true
		}
		if !allow_clsx {
			_class_collector_push(c, "undefined", conditional)
		}
		return false

	case ^js_ast.Unary_Expr:
		#partial switch e.op {
		case .Void:
			if !allow_clsx {
				_class_collector_push(c, "undefined", conditional)
			}
			return false
		case .Logical_Not:
			return !allow_clsx
		}
		return true
	}

	return true
}

@(private = "file")
_populate_match_node_attrs :: proc(idx: ^_Template_Index, mnode: ^Match_Node, attrs: []Attr_Item) {
	if len(attrs) == 0 {
		return
	}

	static_cls_buf: [_CLASS_INLINE_CAP]string = ---
	cond_cls_buf: [_CLASS_INLINE_CAP]string = ---
	cls_col := _Class_Collector{
		idx        = idx,
		static_cls = _Class_Vec{inline_buf = &static_cls_buf},
		cond_cls   = _Class_Vec{inline_buf = &cond_cls_buf},
	}

	attr_buf: [16]Match_Attr = ---
	attr_n := 0
	attr_dyn: [dynamic]Match_Attr
	attr_use_dyn := false

	push_attr :: proc(
		idx: ^_Template_Index,
		ma: Match_Attr,
		buf: ^[16]Match_Attr,
		n: ^int,
		dyn: ^[dynamic]Match_Attr,
		use_dyn: ^bool,
	) {
		if idx.oom_hit {
			return
		}
		if !use_dyn^ {
			if n^ < len(buf) {
				buf[n^] = ma
				n^ += 1
				return
			}
			d, err := make([dynamic]Match_Attr, n^, 32, idx.alloc)
			if err != nil {
				idx.oom_hit = true
				return
			}
			copy(d[:], buf[:n^])
			dyn^ = d
			use_dyn^ = true
		}
		if _, err := append(dyn, ma); err != nil {
			idx.oom_hit = true
		}
	}

	for item in attrs {
		if idx.oom_hit {
			return
		}
		switch it in item {
		case ^Spread_Attribute:
			mnode.has_spread = true
			mnode.has_dynamic_class = true
			mnode.has_dynamic_id = true

		case ^Shorthand_Attribute:
			if it == nil {
				continue
			}
			name_lower, low_oom := ascii_lower_in_arena(idx.a, it.name)
			if low_oom {
				idx.oom_hit = true
				return
			}
			if name_lower == "class" {
				mnode.has_dynamic_class = true
			} else if name_lower == "id" {
				mnode.has_dynamic_id = true
			}
			push_attr(idx, Match_Attr{name_lower = name_lower, is_dynamic = true}, &attr_buf, &attr_n, &attr_dyn, &attr_use_dyn)

		case ^Directive:
			if it == nil || it.is_duplicate {
				continue
			}
			#partial switch it.prefix {
			case .Class_List:
				if it.value_kind == .Quoted || it.value_kind == .Unquoted {
					_split_ws_classes(&cls_col, it.decoded_value, false)
					mnode.has_expr_class = true
				} else if it.value_kind == .Expression || it.value_kind == .Template_Literal {
					mark := _class_collector_mark(&cls_col)
					if _analyze_class_expr(&cls_col, it.expr, true, false, 0) {
						_class_collector_rollback(&cls_col, mark)
						mnode.has_dynamic_class = true
					} else {
						mnode.has_expr_class = true
					}
				}
			case .Set_Html:
				mnode.has_set_html = true
			}

		case ^Attribute:
			if it == nil || it.is_duplicate {
				continue
			}
			is_dyn := it.value_kind == .Expression || it.value_kind == .Template_Literal
			val := it.decoded_value if !is_dyn else ""
			if it.name_lower == "class" {
				if is_dyn {
					mark := _class_collector_mark(&cls_col)
					if _analyze_class_expr(&cls_col, it.expr, false, false, 0) {
						_class_collector_rollback(&cls_col, mark)
						mnode.has_dynamic_class = true
					} else {
						mnode.has_expr_class = true
					}
				} else {
					_split_ws_classes(&cls_col, val, false)
					push_attr(idx, Match_Attr{name_lower = it.name_lower, value = val, is_dynamic = false}, &attr_buf, &attr_n, &attr_dyn, &attr_use_dyn)
				}
				continue
			} else if it.name_lower == "id" {
				if is_dyn {
					mnode.has_dynamic_id = true
				} else if !mnode.has_static_id {
					mnode.static_id = val
					mnode.has_static_id = true
				}
			}
			push_attr(idx, Match_Attr{name_lower = it.name_lower, value = val, is_dynamic = is_dyn}, &attr_buf, &attr_n, &attr_dyn, &attr_use_dyn)

		case ^Tag_Comment:
		}
	}

	if idx.oom_hit {
		return
	}

	if cls_col.static_cls.n > 0 {
		if cls_col.static_cls.use_dyn {
			mnode.static_classes = cls_col.static_cls.dyn[:cls_col.static_cls.n]
		} else {
			sl, err := arena.alloc_slice_clone_fast(idx.a, static_cls_buf[:cls_col.static_cls.n])
			if err != nil {
				idx.oom_hit = true
				return
			}
			mnode.static_classes = sl
		}
	}

	if cls_col.cond_cls.n > 0 {
		if cls_col.cond_cls.use_dyn {
			mnode.directive_classes = cls_col.cond_cls.dyn[:cls_col.cond_cls.n]
		} else {
			sl, err := arena.alloc_slice_clone_fast(idx.a, cond_cls_buf[:cls_col.cond_cls.n])
			if err != nil {
				idx.oom_hit = true
				return
			}
			mnode.directive_classes = sl
		}
	}

	if attr_use_dyn {
		mnode.attrs = attr_dyn[:]
	} else if attr_n > 0 {
		sl, err := arena.alloc_slice_clone_fast(idx.a, attr_buf[:attr_n])
		if err != nil {
			idx.oom_hit = true
			return
		}
		mnode.attrs = sl
	}
}

// =============================================================================
// Frontier Helpers
// =============================================================================

@(private = "file", require_results)
_clone_frontier :: proc(idx: ^_Template_Index, src: []i32, overflowed: bool) -> _Frontier {
	if overflowed {
		return _Frontier{overflowed = true}
	}
	if len(src) == 0 {
		return {}
	}
	if len(src) <= _FRONTIER_INLINE_CAP {
		f := _Frontier{inline_len = i32(len(src))}
		copy(f.inline_buf[:len(src)], src)
		return f
	}
	h, err := make([dynamic]i32, len(src), max(len(src), 16), idx.alloc)
	if err != nil {
		idx.oom_hit = true
		return _Frontier{overflowed = true}
	}
	copy(h[:], src)
	return _Frontier{heap = h, use_heap = true}
}

@(private = "file")
_reset_frontier_single :: proc(idx: ^_Template_Index, dst: ^_Frontier, val: i32) {
	_ = idx
	dst.overflowed = false
	dst.use_heap = false
	dst.inline_len = 1
	dst.inline_buf[0] = val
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
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Supports_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Container_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Scope_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Starting_Style_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Layer_Block_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Document_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Function_Rule:
			if n != nil { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Tailwind_At_Rule:
			if n != nil && n.has_block { _index_css_style_rules(n.items, out, depth + 1) }
		case ^css_ast.Unknown_At_Rule:
			if n != nil && len(n.items) > 0 { _index_css_style_rules(n.items, out, depth + 1) }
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
	return css_syntax.ascii_ieq(pc.name, "is") ||
	       css_syntax.ascii_ieq(pc.name, "where") ||
	       css_syntax.ascii_ieq(pc.name, "not") ||
	       css_syntax.ascii_ieq(pc.name, "has") ||
	       css_syntax.ascii_ieq(pc.name, "matches") ||
	       css_syntax.ascii_ieq(pc.name, "-webkit-any") ||
	       css_syntax.ascii_ieq(pc.name, "-moz-any")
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
				if s != nil && (css_syntax.ascii_ieq(s.name, "host") ||
				   css_syntax.ascii_ieq(s.name, "host-context") ||
				   css_syntax.ascii_ieq(s.name, "root")) {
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

	out, err := make([dynamic]css_ast.Compound_Selector, 0, len(child.compounds) + len(parent.compounds), alloc)
	if err != nil {
		return {}, false
	}

	for comp, c_idx in child.compounds {
		if !_compound_has_direct_amp(comp) {
			if _, aerr := append(&out, comp); aerr != nil {
				return {}, false
			}
			continue
		}

		// Leading compound `&...`: splice all parent compounds directly.
		if c_idx == 0 {
			for p_i in 0 ..< len(parent.compounds) - 1 {
				if _, aerr := append(&out, parent.compounds[p_i]); aerr != nil {
					return {}, false
				}
			}
			merged, mok := _merge_parent_and_amp_compound(alloc, parent.compounds[len(parent.compounds) - 1], comp)
			if !mok {
				return {}, false
			}
			if _, aerr := append(&out, merged); aerr != nil {
				return {}, false
			}
		} else {
			// Non-leading `&`: wrap parent in synthetic `:is(<parent>)`.
			p_slice, perr := make([]css_ast.Complex_Selector, 1, alloc)
			if perr != nil {
				return {}, false
			}
			p_slice[0] = parent
			is_pc, pc_err := new(css_ast.Pseudo_Class_Selector, alloc)
			if pc_err != nil {
				return {}, false
			}
			is_pc^ = css_ast.Pseudo_Class_Selector{
				span  = comp.span,
				flags = {.Functional},
				name  = "is",
				arg   = css_ast.Pseudo_Arg{
					span = parent.span,
					form = .Selector_List,
					data = {selectors = p_slice},
				},
			}
			subs, serr := make([dynamic]css_ast.Sub_Selector, 0, len(comp.sub_selectors), alloc)
			if serr != nil {
				return {}, false
			}
			for sub in comp.sub_selectors {
				if _, is_amp := sub.(^css_ast.Nesting_Selector); is_amp {
					if _, aerr := append(&subs, css_ast.Sub_Selector(is_pc)); aerr != nil {
						return {}, false
					}
				} else {
					if _, aerr := append(&subs, sub); aerr != nil {
						return {}, false
					}
				}
			}
			c := comp
			c.sub_selectors = subs[:]
			if _, aerr := append(&out, c); aerr != nil {
				return {}, false
			}
		}
	}

	return css_ast.Complex_Selector{
		span      = child.span,
		id        = child.id,
		flags     = child.flags - {.Has_Nesting},
		compounds = out[:],
	}, true
}

@(private = "file", require_results)
_merge_parent_and_amp_compound :: proc(
	alloc: mem.Allocator,
	parent_last: css_ast.Compound_Selector,
	amp_comp: css_ast.Compound_Selector,
) -> (
	css_ast.Compound_Selector,
	bool,
) {
	subs, err := make([dynamic]css_ast.Sub_Selector, 0, len(parent_last.sub_selectors) + len(amp_comp.sub_selectors), alloc)
	if err != nil {
		return {}, false
	}
	for s in parent_last.sub_selectors {
		if _, aerr := append(&subs, s); aerr != nil {
			return {}, false
		}
	}
	for s in amp_comp.sub_selectors {
		if _, is_amp := s.(^css_ast.Nesting_Selector); is_amp {
			continue
		}
		if _, aerr := append(&subs, s); aerr != nil {
			return {}, false
		}
	}
	type_sel := parent_last.type_sel
	if type_sel == nil {
		type_sel = amp_comp.type_sel
	}
	return css_ast.Compound_Selector{
		span              = amp_comp.span,
		id                = amp_comp.id,
		combinator_before = parent_last.combinator_before,
		flags             = parent_last.flags | amp_comp.flags,
		type_sel          = type_sel,
		sub_selectors     = subs[:],
	}, true
}

@(private = "file", require_results)
_lookup_canonical_selector :: proc "contextless" (
	resolved_sels: []css_semantic.Resolved_Selector,
	span: sp.Span,
	sel_idx: int,
) -> string {
	for rs in resolved_sels {
		if rs.span == span && len(rs.canonical) > 0 {
			return rs.canonical
		}
	}
	if sel_idx >= 0 && sel_idx < len(resolved_sels) && len(resolved_sels[sel_idx].canonical) > 0 {
		return resolved_sels[sel_idx].canonical
	}
	return ""
}

// =============================================================================
// Right-to-Left Selector Matcher with Pre-Filters & DoS Bounds
// =============================================================================

@(private = "file")
_Match_Ctx :: struct {
	nodes:       []Match_Node,
	alloc:       mem.Allocator,
	steps:       int,
	step_budget: int,
	bfs_vis:     []u32,
	bfs_queue:   []i32,
	bfs_gen:     u32,
	oom_hit:     bool,
}

@(private = "file", require_results)
_match_selector_in_template :: proc(
	ctx: ^_Match_Ctx,
	sel: css_ast.Complex_Selector,
	parent_expanded: []css_ast.Complex_Selector,
) -> bool {
	comps := sel.compounds
	if len(comps) == 0 {
		return true
	}

	// Trim leading & trailing purely `:global(...)` compounds.
	lo := 0
	hi := len(comps)
	for lo < hi && _compound_is_purely_global(comps[lo]) {
		lo += 1
	}
	for hi > lo && _compound_is_purely_global(comps[hi - 1]) {
		hi -= 1
	}
	if lo >= hi {
		return true
	}

	trimmed := comps[lo:hi]
	ctx.steps = 0
	ctx.step_budget = max(MAX_SELECTOR_MATCH_STEPS, len(ctx.nodes) * 4)

	// Fast O(1) rightmost compound pre-filters.
	rightmost := trimmed[len(trimmed) - 1]
	req_tag, has_req_tag := _extract_req_tag(rightmost)
	req_id, has_req_id := _extract_req_id(rightmost)
	req_cls, has_req_cls := _extract_req_class(rightmost)

	// If any ancestor node has `set:html`, descendant selectors under that ancestor can match dynamically injected HTML.
	for i in 0 ..< len(ctx.nodes) {
		n := &ctx.nodes[i]
		if n.is_never_scoped {
			continue
		}
		if has_req_tag && n.tag_lower != req_tag {
			continue
		}
		if has_req_id && !n.has_dynamic_id && !n.has_spread && (!n.has_static_id || n.static_id != req_id) {
			continue
		}
		if has_req_cls && !_match_class_selector(n, req_cls) {
			continue
		}
		if _match_chain_at(ctx, trimmed, len(trimmed) - 1, i32(i), parent_expanded, 0) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}

	// Conservative fallback for `set:html`: if a prefix of `trimmed` matches an element with `set:html`
	// and the combinator after that prefix is Descendant or Child, injected HTML inside `set:html` can match the rest.
	if len(trimmed) >= 2 {
		for split := len(trimmed) - 2; split >= 0; split -= 1 {
			comb := trimmed[split + 1].combinator_before
			if comb != .Descendant && comb != .Child {
				continue
			}
			for i in 0 ..< len(ctx.nodes) {
				if !ctx.nodes[i].has_set_html {
					continue
				}
				if _match_chain_at(ctx, trimmed, split, i32(i), parent_expanded, 0) {
					return true
				}
				if ctx.oom_hit {
					return false
				}
			}
		}
	}

	return false
}

@(private = "file", require_results)
_extract_req_tag :: proc "contextless" (comp: css_ast.Compound_Selector) -> (string, bool) {
	if comp.type_sel == nil || (.Universal in comp.type_sel.flags) || len(comp.type_sel.name) == 0 {
		return "", false
	}
	if .Escaped in comp.type_sel.flags {
		return "", false
	}
	return comp.type_sel.name, true
}

@(private = "file", require_results)
_extract_req_id :: proc "contextless" (comp: css_ast.Compound_Selector) -> (string, bool) {
	for sub in comp.sub_selectors {
		if id_s, ok := sub.(^css_ast.Id_Selector); ok && id_s != nil && !(.Escaped in id_s.flags) {
			return id_s.name, true
		}
	}
	return "", false
}

@(private = "file", require_results)
_extract_req_class :: proc "contextless" (comp: css_ast.Compound_Selector) -> (string, bool) {
	for sub in comp.sub_selectors {
		if cls_s, ok := sub.(^css_ast.Class_Selector); ok && cls_s != nil && !(.Escaped in cls_s.flags) {
			return cls_s.name, true
		}
	}
	return "", false
}

@(private = "file", require_results)
_match_chain_at :: proc(
	ctx: ^_Match_Ctx,
	comps: []css_ast.Compound_Selector,
	comp_idx: int,
	node_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	if node_idx < 0 || int(node_idx) >= len(ctx.nodes) {
		return false
	}
	if depth >= MAX_MATCH_DEPTH {
		return true
	}
	ctx.steps += 1
	if ctx.steps > ctx.step_budget {
		return true // Conservative on budget exhaustion (zero false positives).
	}

	comp := comps[comp_idx]

	// Interior `:global(...)` compound bridges arbitrarily across ancestors/siblings or 0-hop wrapper.
	if _compound_is_purely_global(comp) {
		if comp_idx == 0 {
			return true
		}
		if _match_chain_at(ctx, comps, comp_idx - 1, node_idx, parent_expanded, depth + 1) {
			return true
		}
		anc := ctx.nodes[node_idx].parent_idx
		for anc >= 0 {
			if _match_chain_at(ctx, comps, comp_idx - 1, anc, parent_expanded, depth + 1) {
				return true
			}
			anc = ctx.nodes[anc].parent_idx
		}
		return false
	}

	if !_match_compound(ctx, comp, node_idx, parent_expanded, depth) {
		return false
	}

	if comp_idx == 0 {
		return true
	}

	comb := comp.combinator_before
	prev_idx := comp_idx - 1

	switch comb {
	case .None, .Descendant, .Deep_Vue:
		anc := ctx.nodes[node_idx].parent_idx
		for anc >= 0 {
			if _match_chain_at(ctx, comps, prev_idx, anc, parent_expanded, depth + 1) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
			anc = ctx.nodes[anc].parent_idx
		}
		return false

	case .Child:
		p_idx := ctx.nodes[node_idx].parent_idx
		if p_idx < 0 {
			return false
		}
		if _compound_is_purely_global(comps[prev_idx]) {
			return _match_chain_at(ctx, comps, prev_idx, p_idx, parent_expanded, depth + 1)
		}
		return _match_chain_at(ctx, comps, prev_idx, p_idx, parent_expanded, depth + 1)

	case .Next_Sibling:
		n := &ctx.nodes[node_idx]
		if n.any_prev_sibling {
			return _match_any_sibling_with_parent(ctx, comps, prev_idx, n.parent_idx, parent_expanded, depth + 1)
		}
		if !_node_has_prev_sibs(n) {
			return false
		}
		single_tmp: [1]i32 = ---
		for ps in _node_prev_sibs(n, &single_tmp) {
			if _match_chain_at(ctx, comps, prev_idx, ps, parent_expanded, depth + 1) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
		}
		return false

	case .Subsequent_Sibling:
		n := &ctx.nodes[node_idx]
		if n.any_prev_sibling {
			return _match_any_sibling_with_parent(ctx, comps, prev_idx, n.parent_idx, parent_expanded, depth + 1)
		}
		return _match_subsequent_sibling_bfs(ctx, comps, prev_idx, node_idx, parent_expanded, depth + 1)

	case .Column:
		return true
	}
	return false
}

@(private = "file", require_results)
_match_any_sibling_with_parent :: proc(
	ctx: ^_Match_Ctx,
	comps: []css_ast.Compound_Selector,
	comp_idx: int,
	parent_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	for i in 0 ..< len(ctx.nodes) {
		if ctx.nodes[i].parent_idx != parent_idx {
			continue
		}
		if _match_chain_at(ctx, comps, comp_idx, i32(i), parent_expanded, depth) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_match_subsequent_sibling_bfs :: proc(
	ctx: ^_Match_Ctx,
	comps: []css_ast.Compound_Selector,
	comp_idx: int,
	start_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	n_nodes := len(ctx.nodes)
	single_tmp: [1]i32 = ---

	// Zero-alloc stack bitset BFS for templates with <= 256 elements.
	if n_nodes <= 256 {
		visited: [4]u64
		queue: [256]i32 = ---
		q_head := 0
		q_tail := 0

		for ps in _node_prev_sibs(&ctx.nodes[start_idx], &single_tmp) {
			if ps >= 0 && int(ps) < n_nodes {
				word := u32(ps) >> 6
				bit := u64(1) << (u32(ps) & 63)
				if (visited[word] & bit) == 0 {
					visited[word] |= bit
					queue[q_tail] = ps
					q_tail += 1
				}
			}
		}

		for q_head < q_tail {
			cur := queue[q_head]
			q_head += 1
			if _match_chain_at(ctx, comps, comp_idx, cur, parent_expanded, depth) {
				return true
			}
			if ctx.oom_hit {
				return false
			}
			cn := &ctx.nodes[cur]
			if cn.any_prev_sibling {
				return _match_any_sibling_with_parent(ctx, comps, comp_idx, cn.parent_idx, parent_expanded, depth)
			}
			for ps in _node_prev_sibs(cn, &single_tmp) {
				if ps >= 0 && int(ps) < n_nodes {
					word := u32(ps) >> 6
					bit := u64(1) << (u32(ps) & 63)
					if (visited[word] & bit) == 0 {
						visited[word] |= bit
						queue[q_tail] = ps
						q_tail += 1
					}
				}
			}
		}
		return false
	}

	// Larger templates: hoisted generation-stamped buffers in arena.
	if len(ctx.bfs_vis) < n_nodes {
		vis, verr := make([]u32, n_nodes, ctx.alloc)
		if verr != nil {
			ctx.oom_hit = true
			return false
		}
		q, qerr := make([]i32, n_nodes, ctx.alloc)
		if qerr != nil {
			ctx.oom_hit = true
			return false
		}
		ctx.bfs_vis = vis
		ctx.bfs_queue = q
		ctx.bfs_gen = 0
	}
	ctx.bfs_gen += 1
	if ctx.bfs_gen == 0 {
		mem.zero_slice(ctx.bfs_vis)
		ctx.bfs_gen = 1
	}
	gen := ctx.bfs_gen
	q_head := 0
	q_tail := 0

	for ps in _node_prev_sibs(&ctx.nodes[start_idx], &single_tmp) {
		if ps >= 0 && int(ps) < n_nodes && ctx.bfs_vis[ps] != gen {
			ctx.bfs_vis[ps] = gen
			ctx.bfs_queue[q_tail] = ps
			q_tail += 1
		}
	}

	for q_head < q_tail {
		cur := ctx.bfs_queue[q_head]
		q_head += 1
		if _match_chain_at(ctx, comps, comp_idx, cur, parent_expanded, depth) {
			return true
		}
		if ctx.oom_hit {
			return false
		}
		cn := &ctx.nodes[cur]
		if cn.any_prev_sibling {
			return _match_any_sibling_with_parent(ctx, comps, comp_idx, cn.parent_idx, parent_expanded, depth)
		}
		for ps in _node_prev_sibs(cn, &single_tmp) {
			if ps >= 0 && int(ps) < n_nodes && ctx.bfs_vis[ps] != gen {
				ctx.bfs_vis[ps] = gen
				ctx.bfs_queue[q_tail] = ps
				q_tail += 1
			}
		}
	}
	return false
}

// =============================================================================
// Compound & Sub-Selector Matching
// =============================================================================

@(private = "file", require_results)
_match_compound :: proc(
	ctx: ^_Match_Ctx,
	comp: css_ast.Compound_Selector,
	node_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	n := &ctx.nodes[node_idx]

	if comp.type_sel != nil {
		ts := comp.type_sel
		if !(.Universal in ts.flags) && !(.Escaped in ts.flags) && len(ts.name) > 0 {
			if !html.ascii_eq_ignore_case(n.tag_lower, ts.name) {
				return false
			}
		}
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s != nil && !(.Universal in s.flags) && !(.Escaped in s.flags) && len(s.name) > 0 {
				if !html.ascii_eq_ignore_case(n.tag_lower, s.name) {
					return false
				}
			}

		case ^css_ast.Class_Selector:
			if s == nil || (.Escaped in s.flags) {
				continue
			}
			if !_match_class_selector(n, s.name) {
				return false
			}

		case ^css_ast.Id_Selector:
			if s == nil || (.Escaped in s.flags) {
				continue
			}
			if !n.has_dynamic_id && !n.has_spread && (!n.has_static_id || n.static_id != s.name) {
				return false
			}

		case ^css_ast.Attr_Selector:
			if s == nil {
				continue
			}
			if !_match_attr_selector(n, s) {
				return false
			}

		case ^css_ast.Nesting_Selector:
			if len(parent_expanded) > 0 {
				any_parent := false
				for psel in parent_expanded {
					if _match_chain_at(ctx, psel.compounds, len(psel.compounds) - 1, node_idx, nil, depth + 1) {
						any_parent = true
						break
					}
				}
				if !any_parent {
					return false
				}
			}

		case ^css_ast.Pseudo_Class_Selector:
			if s == nil {
				continue
			}
			if !_match_pseudo_class(ctx, s, node_idx, parent_expanded, depth) {
				return false
			}

		case ^css_ast.Pseudo_Element_Selector, ^css_ast.Bogus_Sub_Selector:
			// Pseudo-elements (`::before`, `::after`, etc.) match any matching host element.
		}
	}

	return true
}

@(private = "file", require_results)
_match_pseudo_class :: proc(
	ctx: ^_Match_Ctx,
	pc: ^css_ast.Pseudo_Class_Selector,
	node_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	if css_syntax.ascii_ieq(pc.name, "global") {
		return true
	}

	if css_syntax.ascii_ieq(pc.name, "is") ||
	   css_syntax.ascii_ieq(pc.name, "where") ||
	   css_syntax.ascii_ieq(pc.name, "matches") ||
	   css_syntax.ascii_ieq(pc.name, "-webkit-any") ||
	   css_syntax.ascii_ieq(pc.name, "-moz-any") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		for sub_sel in pc.arg.data.selectors {
			if _selector_should_skip(sub_sel) {
				return true
			}
			if _match_chain_at(ctx, sub_sel.compounds, len(sub_sel.compounds) - 1, node_idx, parent_expanded, depth + 1) {
				return true
			}
		}
		return false
	}

	if css_syntax.ascii_ieq(pc.name, "not") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		for sub_sel in pc.arg.data.selectors {
			if _definitely_matches_static(ctx, sub_sel, node_idx) {
				return false
			}
		}
		return true
	}

	if css_syntax.ascii_ieq(pc.name, "has") {
		if pc.arg.form != .Selector_List || len(pc.arg.data.selectors) == 0 {
			return true
		}
		if ctx.nodes[node_idx].has_set_html {
			return true
		}
		for sub_sel in pc.arg.data.selectors {
			if _selector_should_skip(sub_sel) {
				return true
			}
			if _match_has_argument(ctx, sub_sel, node_idx, parent_expanded, depth + 1) {
				return true
			}
		}
		return false
	}

	if css_syntax.ascii_ieq(pc.name, "nth-child") || css_syntax.ascii_ieq(pc.name, "nth-last-child") {
		if pc.arg.form == .Nth && pc.arg.data.nth != nil && (.Has_Of in pc.arg.data.nth.flags) &&
		   len(pc.arg.data.nth.of_selectors) > 0 {
			for sub_sel in pc.arg.data.nth.of_selectors {
				if _selector_should_skip(sub_sel) {
					return true
				}
				if _match_chain_at(ctx, sub_sel.compounds, len(sub_sel.compounds) - 1, node_idx, parent_expanded, depth + 1) {
					return true
				}
			}
			return false
		}
		return true
	}

	return true
}

@(private = "file", require_results)
_definitely_matches_static :: proc "contextless" (
	ctx: ^_Match_Ctx,
	sel: css_ast.Complex_Selector,
	node_idx: i32,
) -> bool {
	if len(sel.compounds) != 1 || (.Has_Bogus in sel.flags) {
		return false
	}
	comp := sel.compounds[0]
	n := &ctx.nodes[node_idx]

	if comp.type_sel != nil && !(.Universal in comp.type_sel.flags) {
		if .Escaped in comp.type_sel.flags {
			return false
		}
		if !html.ascii_eq_ignore_case(n.tag_lower, comp.type_sel.name) {
			return false
		}
	}

	for sub in comp.sub_selectors {
		switch s in sub {
		case ^css_ast.Type_Selector:
			if s == nil || (.Escaped in s.flags) {
				return false
			}
			if !(.Universal in s.flags) && !html.ascii_eq_ignore_case(n.tag_lower, s.name) {
				return false
			}
		case ^css_ast.Class_Selector:
			if s == nil || (.Escaped in s.flags) || !_slice_contains(n.static_classes, s.name) {
				return false
			}
		case ^css_ast.Id_Selector:
			if s == nil || (.Escaped in s.flags) || !n.has_static_id || n.static_id != s.name {
				return false
			}
		case ^css_ast.Attr_Selector, ^css_ast.Pseudo_Class_Selector, ^css_ast.Pseudo_Element_Selector,
		     ^css_ast.Nesting_Selector, ^css_ast.Bogus_Sub_Selector:
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_match_has_argument :: proc(
	ctx: ^_Match_Ctx,
	sel: css_ast.Complex_Selector,
	anchor_idx: i32,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	if len(sel.compounds) == 0 || depth >= MAX_MATCH_DEPTH {
		return true
	}
	lead_comb := sel.compounds[0].combinator_before
	if lead_comb == .None {
		lead_comb = .Descendant
	}

	// Scan candidate target nodes matching the rightmost compound of `sel`, then verify the chain reaches `anchor_idx`.
	last_idx := len(sel.compounds) - 1
	for i in 0 ..< len(ctx.nodes) {
		cand := i32(i)
		if cand == anchor_idx {
			continue
		}
		if !_match_has_chain(ctx, sel.compounds, last_idx, cand, anchor_idx, lead_comb, parent_expanded, depth + 1) {
			continue
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_match_has_chain :: proc(
	ctx: ^_Match_Ctx,
	comps: []css_ast.Compound_Selector,
	comp_idx: int,
	node_idx: i32,
	anchor_idx: i32,
	lead_comb: css_ast.Combinator,
	parent_expanded: []css_ast.Complex_Selector,
	depth: int,
) -> bool {
	if depth >= MAX_MATCH_DEPTH {
		return true
	}
	if !_match_compound(ctx, comps[comp_idx], node_idx, parent_expanded, depth) {
		return false
	}
	if comp_idx == 0 {
		switch lead_comb {
		case .None, .Descendant, .Deep_Vue:
			anc := ctx.nodes[node_idx].parent_idx
			for anc >= 0 {
				if anc == anchor_idx {
					return true
				}
				anc = ctx.nodes[anc].parent_idx
			}
			return false
		case .Child:
			return ctx.nodes[node_idx].parent_idx == anchor_idx
		case .Next_Sibling:
			n := &ctx.nodes[node_idx]
			if n.any_prev_sibling {
				return n.parent_idx == ctx.nodes[anchor_idx].parent_idx
			}
			single_tmp: [1]i32 = ---
			for ps in _node_prev_sibs(n, &single_tmp) {
				if ps == anchor_idx {
					return true
				}
			}
			return false
		case .Subsequent_Sibling:
			n := &ctx.nodes[node_idx]
			if n.parent_idx != ctx.nodes[anchor_idx].parent_idx {
				return false
			}
			if n.any_prev_sibling {
				return true
			}
			// Bounded backward walk from node_idx toward anchor_idx.
			cur := node_idx
			for step := 0; step < 256 && cur >= 0; step += 1 {
				single_tmp: [1]i32 = ---
				ps := _node_prev_sibs(&ctx.nodes[cur], &single_tmp)
				if len(ps) == 0 {
					return false
				}
				found := false
				for p in ps {
					if p == anchor_idx {
						return true
					}
					if !found && p >= 0 {
						cur = p
						found = true
					}
				}
				if !found {
					return false
				}
			}
			return false
		case .Column:
			return true
		}
		return false
	}

	// Non-leading combinators inside `:has(...)`.
	comb := comps[comp_idx].combinator_before
	switch comb {
	case .None, .Descendant, .Deep_Vue:
		anc := ctx.nodes[node_idx].parent_idx
		for anc >= 0 {
			if _match_has_chain(ctx, comps, comp_idx - 1, anc, anchor_idx, lead_comb, parent_expanded, depth + 1) {
				return true
			}
			anc = ctx.nodes[anc].parent_idx
		}
		return false
	case .Child:
		p_idx := ctx.nodes[node_idx].parent_idx
		return p_idx >= 0 && _match_has_chain(ctx, comps, comp_idx - 1, p_idx, anchor_idx, lead_comb, parent_expanded, depth + 1)
	case .Next_Sibling, .Subsequent_Sibling:
		n := &ctx.nodes[node_idx]
		if n.any_prev_sibling {
			return true
		}
		single_tmp: [1]i32 = ---
		for ps in _node_prev_sibs(n, &single_tmp) {
			if _match_has_chain(ctx, comps, comp_idx - 1, ps, anchor_idx, lead_comb, parent_expanded, depth + 1) {
				return true
			}
		}
		return false
	case .Column:
		return true
	}
	return false
}

// =============================================================================
// Attribute Selector Matching
// =============================================================================

@(private = "file", require_results)
_match_class_selector :: #force_inline proc "contextless" (n: ^Match_Node, cls: string) -> bool {
	return n.has_dynamic_class || n.has_spread ||
	       _slice_contains(n.static_classes, cls) ||
	       _slice_contains(n.directive_classes, cls)
}

@(private = "file", require_results)
_match_attr_selector :: proc "contextless" (n: ^Match_Node, sel: ^css_ast.Attr_Selector) -> bool {
	if n.has_spread || (.Escaped in sel.flags) {
		return true
	}
	if html.ascii_eq_ignore_case(sel.name, "class") {
		if n.has_dynamic_class {
			return true
		}
		if n.has_expr_class || len(n.directive_classes) > 0 {
			if sel.matcher == .None {
				return true
			}
			if sel.matcher == .Includes {
				if len(sel.value) == 0 {
					return false
				}
				ci := sel.modifier == .I
				for c in n.static_classes {
					if _str_eq(c, sel.value, ci) {
						return true
					}
				}
				for c in n.directive_classes {
					if _str_eq(c, sel.value, ci) {
						return true
					}
				}
				return false
			}
			// For `=`, `^=`, `$=`, `*=`, `|=`, static + dynamic/list classes concatenate at runtime.
			return true
		}
	}
	if html.ascii_eq_ignore_case(sel.name, "id") && n.has_dynamic_id {
		return true
	}

	for a in n.attrs {
		if !html.ascii_eq_ignore_case(a.name_lower, sel.name) {
			continue
		}
		if a.is_dynamic || sel.matcher == .None {
			return true
		}
		ci := sel.modifier == .I || (sel.modifier == .None && _is_html_ci_attr(a.name_lower))
		if _match_attr_value(a.value, sel.value, sel.matcher, ci) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_html_ci_attr :: proc "contextless" (name_lower: string) -> bool {
	switch name_lower {
	case "accept", "accept-charset", "align", "alink", "axis", "bgcolor", "charset", "checked",
	     "clear", "codetype", "color", "compact", "declare", "defer", "dir", "direction", "disabled",
	     "enctype", "face", "frame", "hreflang", "http-equiv", "lang", "language", "link", "media",
	     "method", "multiple", "nohref", "noresize", "noshade", "nowrap", "readonly", "rel", "rev",
	     "rules", "scope", "scrolling", "selected", "shape", "target", "text", "type", "valign",
	     "valuetype", "vlink":
		return true
	}
	return false
}

@(private = "file", require_results)
_match_attr_value :: proc "contextless" (actual, expected: string, matcher: css_ast.Attr_Matcher, ci: bool) -> bool {
	switch matcher {
	case .None:
		return true
	case .Exact:
		return _str_eq(actual, expected, ci)
	case .Includes:
		if len(expected) == 0 {
			return false
		}
		i := 0
		for i < len(actual) {
			for i < len(actual) && _is_html_ws(actual[i]) {
				i += 1
			}
			start := i
			for i < len(actual) && !_is_html_ws(actual[i]) {
				i += 1
			}
			if i > start && _str_eq(actual[start:i], expected, ci) {
				return true
			}
		}
		return false
	case .Dash_Match:
		if _str_eq(actual, expected, ci) {
			return true
		}
		if len(actual) > len(expected) && actual[len(expected)] == '-' && _str_eq(actual[:len(expected)], expected, ci) {
			return true
		}
		return false
	case .Prefix:
		return len(expected) > 0 && len(actual) >= len(expected) && _str_eq(actual[:len(expected)], expected, ci)
	case .Suffix:
		return len(expected) > 0 && len(actual) >= len(expected) && _str_eq(actual[len(actual) - len(expected):], expected, ci)
	case .Substring:
		if len(expected) == 0 || len(actual) < len(expected) {
			return false
		}
		for i := 0; i + len(expected) <= len(actual); i += 1 {
			if _str_eq(actual[i:i + len(expected)], expected, ci) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_str_eq :: #force_inline proc "contextless" (a, b: string, ci: bool) -> bool {
	if ci {
		return html.ascii_eq_ignore_case(a, b)
	}
	return a == b
}

@(private = "file", require_results)
_slice_contains :: #force_inline proc "contextless" (s: []string, target: string) -> bool {
	for item in s {
		if item == target {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ascii_has_prefix_ignore_case :: proc "contextless" (s, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	return html.ascii_eq_ignore_case(s[:len(prefix)], prefix)
}

@(private = "file", require_results)
_is_html_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f'
}
