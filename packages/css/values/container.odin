#+vet explicit-allocators
package css_values

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Discriminant for typed Container Queries Level 3 query nodes.
Container_Query_Kind :: enum u8 {
	Not = 0,
	And,
	Or,
	Size_Plain,       // `(min-width: 400px)`
	Size_Boolean,     // `(width)`
	Size_Range,       // `(300px <= inline-size < 600px)`
	Style_Decl,       // `style(--theme: dark)`
	Style_Boolean,    // `style(--active)`
	Style_Range,      // `style(--gap > 1em)`, `style(10px <= --gap <= 20px)`
	Scroll_State,     // `scroll-state(stuck: top)`, `scroll-state(scrollable: bottom)`, `scroll-state(scrolled: bottom)`
	Anchored,         // `anchored(fallback: flip-block)`
	General_Enclosed, // Unknown/forward-compatible query
}

// Known `scroll-state(...)` query features (CSS Conditional L5 / 2025-2026).
Scroll_State_Feature :: enum u8 {
	Unknown = 0,
	Stuck,
	Snapped,
	Scrollable,
	Scrolled,
}

// Known `anchored(...)` query features (2025-2026 Chrome 143+).
Anchored_Feature :: enum u8 {
	Unknown = 0,
	Fallback,
}

// Arena-allocated typed node inside a `@container` query condition tree.
Container_Query_Node :: struct {
	span:                 sp.Span,
	kind:                 Container_Query_Kind,
	scroll_state_feature: Scroll_State_Feature,
	anchored_feature:     Anchored_Feature,
	_pad:                 [5]u8,
	inner:                ^Container_Query_Node,
	operands:             []^Container_Query_Node,
	feature:              string,
	feature_span:         sp.Span,
	values:               []css_ast.Component_Value,
	range:                Media_Feature_Range,
}

// Top-level typed representation of a `@container` prelude (including 2026 name-only `@container sidebar {}`).
Container_Query :: struct {
	span:      sp.Span,
	name:      string,
	name_span: sp.Span,
	has_query: bool,
	_pad:      [7]u8,
	root:      ^Container_Query_Node,
}

// Analyze a parsed `^css_ast.Container_Rule` into a typed `Container_Query`.
// Supports optional container name, 2026 name-only `@container sidebar {}`, size ranges,
// `style(--theme: dark)`, 2025/2026 range `style(--gap > 1em)`, `scroll-state(...)`, and `anchored(...)`.
@(require_results)
parse_container_rule :: proc(
	a: ^arena.Arena,
	rule: ^css_ast.Container_Rule,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Container_Query,
	bool,
) {
	if rule == nil {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, sp.SPAN_NONE, "nil_container_rule")
		return {}, false
	}

	// 2026 name-only `@container sidebar {}`.
	if rule.condition == nil && len(rule.query) == 0 {
		if len(rule.name) == 0 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, rule.prelude_span, "empty_container_query")
			return Container_Query{span = rule.prelude_span}, false
		}
		return Container_Query{
			span      = rule.prelude_span,
			name      = rule.name,
			name_span = rule.name_span,
			has_query = false,
			root      = nil,
		}, true
	}

	if a == nil {
		return {}, false
	}

	root: ^Container_Query_Node
	ok: bool
	if rule.condition != nil {
		root, ok = parse_container_condition(a, rule.condition, sf, bag)
	} else {
		root, ok = _parse_container_expr_values(a, rule.query, sf, bag, depth = 0)
	}

	return Container_Query{
		span      = rule.prelude_span,
		name      = rule.name,
		name_span = rule.name_span,
		has_query = true,
		root      = root,
	}, ok
}

// Analyze a `css_ast.Container_Condition` tree into typed `Container_Query_Node`s.
@(require_results)
parse_container_condition :: proc(
	a: ^arena.Arena,
	cond: css_ast.Container_Condition,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Container_Query_Node,
	bool,
) {
	if a == nil || cond == nil {
		return nil, false
	}
	return _lower_container_condition(a, cond, sf, bag, depth = 0)
}

// Parse a raw `[]css_ast.Component_Value` container query prelude (e.g., `sidebar (inline-size >= 300px)`,
// `sidebar`, `style(--gap > 1em)`, `scroll-state(stuck: top)`, `anchored(fallback: flip-block)`).
@(require_results)
parse_container_query_values :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Container_Query,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "empty_container_query")
		return {}, false
	}
	if a == nil {
		return {}, false
	}

	idx := 0
	name := ""
	name_span := sp.SPAN_NONE

	if vals[0].kind == .Ident || vals[0].kind == .Dashed_Ident {
		cand := _cv_ident_text(vals[0], sf)
		if !css_syntax.ascii_ieq(cand, "not") &&
			!css_syntax.ascii_ieq(cand, "and") &&
			!css_syntax.ascii_ieq(cand, "or") &&
			!css_syntax.ascii_ieq(cand, "none") {
			name = cand
			name_span = vals[0].span
			idx = 1
		}
	}

	// Name-only `@container sidebar {}`.
	if idx == len(vals) {
		if len(name) == 0 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_container_name")
			return {}, false
		}
		return Container_Query{
			span      = span,
			name      = name,
			name_span = name_span,
			has_query = false,
		}, true
	}

	root, ok := _parse_container_expr_values(a, vals[idx:], sf, bag, depth = 0)
	return Container_Query{
		span      = span,
		name      = name,
		name_span = name_span,
		has_query = true,
		root      = root,
	}, ok
}

// --- Internal lowering from css_ast.Container_Condition ---

@(private = "file", require_results)
_lower_container_condition :: proc(
	a: ^arena.Arena,
	cond: css_ast.Container_Condition,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if depth >= MAX_EVAL_DEPTH {
		return nil, false
	}

	switch c in cond {
	case ^css_ast.Container_Not:
		inner, ok := _lower_container_condition(a, c.inner, sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span  = c.span,
			kind  = .Not,
			inner = inner,
		})
		if err != nil {
			return nil, false
		}
		return node, true

	case ^css_ast.Container_Binary:
		op_kind := Container_Query_Kind.And if c.op == .And else Container_Query_Kind.Or
		count, count_ok := _count_container_chain(c, c.op, depth)
		if !count_ok || count <= 0 {
			return nil, false
		}
		ops, err := arena.alloc_slice(a, ^Container_Query_Node, count)
		if err != nil {
			return nil, false
		}
		end_idx := count
		if !_flatten_container_chain(a, c, c.op, ops, &end_idx, sf, bag, depth + 1) {
			return nil, false
		}
		node, n_err := arena.alloc_clone(a, Container_Query_Node{
			span     = c.span,
			kind     = op_kind,
			operands = ops[end_idx:],
		})
		if n_err != nil {
			return nil, false
		}
		return node, true

	case ^css_ast.Container_Size_Query:
		return _analyze_size_query(a, c.span, c.values, sf, bag)

	case ^css_ast.Container_Style_Query:
		return _analyze_style_query_node(a, c, sf, bag, depth + 1)

	case ^css_ast.Container_Scroll_State_Query:
		return _analyze_scroll_state_values(a, c.span, c.values, sf, bag, depth + 1)

	case ^css_ast.Container_Anchored_Query:
		return _analyze_anchored_values(a, c.span, c.values, sf, bag, depth + 1)
	}

	return nil, false
}

@(private = "file", require_results)
_count_container_chain :: proc "contextless" (
	c: css_ast.Container_Condition,
	op: css_ast.Logical_Op,
	depth: u32 = 0,
) -> (
	int,
	bool,
) {
	if depth >= MAX_EVAL_DEPTH {
		return 0, false
	}
	count := 0
	cur := c
	for {
		bin, is_bin := cur.(^css_ast.Container_Binary)
		if !is_bin || bin == nil || bin.op != op {
			count += 1
			return count, true
		}
		if rbin, r_is_bin := bin.right.(^css_ast.Container_Binary); r_is_bin && rbin != nil && rbin.op == op {
			rc, ok := _count_container_chain(bin.right, op, depth + 1)
			if !ok {
				return 0, false
			}
			count += rc
		} else {
			count += 1
		}
		cur = bin.left
	}
}

@(private = "file", require_results)
_flatten_container_chain :: proc(
	a: ^arena.Arena,
	c: css_ast.Container_Condition,
	op: css_ast.Logical_Op,
	out: []^Container_Query_Node,
	end_idx: ^int,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> bool {
	if depth >= MAX_EVAL_DEPTH {
		return false
	}
	cur := c
	for {
		bin, is_bin := cur.(^css_ast.Container_Binary)
		if !is_bin || bin == nil || bin.op != op {
			node, ok := _lower_container_condition(a, cur, sf, bag, depth)
			if !ok || end_idx^ <= 0 {
				return false
			}
			end_idx^ -= 1
			out[end_idx^] = node
			return true
		}
		if rbin, r_is_bin := bin.right.(^css_ast.Container_Binary); r_is_bin && rbin != nil && rbin.op == op {
			if !_flatten_container_chain(a, bin.right, op, out, end_idx, sf, bag, depth + 1) {
				return false
			}
		} else {
			node, ok := _lower_container_condition(a, bin.right, sf, bag, depth)
			if !ok || end_idx^ <= 0 {
				return false
			}
			end_idx^ -= 1
			out[end_idx^] = node
		}
		cur = bin.left
	}
}

// --- Internal value-level container query parsers ---

@(private = "file", require_results)
_parse_container_expr_values :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "empty_container_condition")
		return nil, false
	}

	if vals[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") {
		if len(vals) != 2 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_container_not")
			return nil, false
		}
		inner, ok := _parse_container_in_parens(a, vals[1], sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span  = span,
			kind  = .Not,
			inner = inner,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	if len(vals) == 1 {
		return _parse_container_in_parens(a, vals[0], sf, bag, depth + 1)
	}

	if (len(vals) & 1) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "malformed_container_condition")
		return nil, false
	}

	op_count := (len(vals) + 1) / 2
	comb_kind: Container_Query_Kind
	has_comb := false
	for i := 1; i < len(vals); i += 2 {
		if vals[i].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_container_logical_op", expected = "and | or")
			return nil, false
		}
		kw := _cv_ident_text(vals[i], sf)
		cur_kind: Container_Query_Kind
		if css_syntax.ascii_ieq(kw, "and") {
			cur_kind = .And
		} else if css_syntax.ascii_ieq(kw, "or") {
			cur_kind = .Or
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_container_logical_op", expected = "and | or", found = kw)
			return nil, false
		}
		if !has_comb {
			comb_kind = cur_kind
			has_comb = true
		} else if cur_kind != comb_kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "mixed_container_logical_ops", hint = "wrap_in_parentheses")
			return nil, false
		}
	}

	operands, err := arena.alloc_slice(a, ^Container_Query_Node, op_count)
	if err != nil {
		return nil, false
	}
	for j in 0 ..< op_count {
		op_node, ok := _parse_container_in_parens(a, vals[j * 2], sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		operands[j] = op_node
	}

	node, n_err := arena.alloc_clone(a, Container_Query_Node{
		span     = span,
		kind     = comb_kind,
		operands = operands,
	})
	if n_err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_parse_container_in_parens :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if cv.kind == .Function && cv.payload.func != nil {
		fn := cv.payload.func
		if css_syntax.ascii_ieq(fn.name, "style") {
			return _analyze_style_values(a, fn.span, fn.args, sf, bag, depth + 1)
		}
		if css_syntax.ascii_ieq(fn.name, "scroll-state") {
			return _analyze_scroll_state_values(a, fn.span, fn.args, sf, bag, depth + 1)
		}
		if css_syntax.ascii_ieq(fn.name, "anchored") {
			return _analyze_anchored_values(a, fn.span, fn.args, sf, bag, depth + 1)
		}
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span    = fn.span,
			kind    = .General_Enclosed,
			feature = fn.name,
			values  = fn.args,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	if cv.kind != .Simple_Block || cv.payload.block == nil || cv.payload.block.delim != .Paren {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, cv.span, "expected_container_query_in_parens")
		return nil, false
	}

	inner := cv.payload.block.values
	if len(inner) == 0 {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span = cv.span,
			kind = .General_Enclosed,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Nested parenthesized container condition: `(not ...)`, `((...) and (...))`, `(style(...) or (...))`.
	// Restrict leading `.Function` check to query functions (`style`/`scroll-state`/`anchored`) so
	// size ranges starting with math functions like `(calc(100px) <= width)` fall through to `_analyze_size_query`.
	if inner[0].kind == .Simple_Block ||
		_is_container_query_func(inner[0]) ||
		(inner[0].kind == .Ident && len(inner) >= 2 && css_syntax.ascii_ieq(_cv_ident_text(inner[0], sf), "not") && !_cv_is_colon(inner[1])) {
		return _parse_container_expr_values(a, inner, sf, bag, depth + 1)
	}

	return _analyze_size_query(a, cv.span, inner, sf, bag)
}

@(private = "file", require_results)
_is_container_query_func :: proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Function || cv.payload.func == nil {
		return false
	}
	name := cv.payload.func.name
	return css_syntax.ascii_ieq(name, "style") ||
		css_syntax.ascii_ieq(name, "scroll-state") ||
		css_syntax.ascii_ieq(name, "anchored")
}

@(private = "file", require_results)
_analyze_size_query :: proc(
	a: ^arena.Arena,
	span: sp.Span,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	^Container_Query_Node,
	bool,
) {
	if len(vals) == 0 {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span = span,
			kind = .General_Enclosed,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Boolean size feature: `(width)`, `(inline-size)`.
	if len(vals) == 1 && (vals[0].kind == .Ident || vals[0].kind == .Dashed_Ident) {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Size_Boolean,
			feature      = _cv_ident_text(vals[0], sf),
			feature_span = vals[0].span,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Plain size feature: `(min-width: 400px)`, `(orientation: landscape)`.
	if len(vals) >= 3 && (vals[0].kind == .Ident || vals[0].kind == .Dashed_Ident) && _cv_is_colon(vals[1]) {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Size_Plain,
			feature      = _cv_ident_text(vals[0], sf),
			feature_span = vals[0].span,
			values       = vals[2:],
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Range size feature: `(inline-size >= 30cqi)`, `(300px <= inline-size < 600px)`.
	if rng, ok_rng := parse_feature_range(vals, sf); ok_rng {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Size_Range,
			feature      = rng.feature,
			feature_span = rng.feature_span,
			range        = rng,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Reject malformed range expressions.
	for cv in vals {
		if cv.kind == .Delim && css_syntax.kind_is_comparison_op(css_syntax.Token_Kind(cv.aux)) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_container_size_range")
			return nil, false
		}
	}

	node, err := arena.alloc_clone(a, Container_Query_Node{
		span   = span,
		kind   = .General_Enclosed,
		values = vals,
	})
	if err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_analyze_style_query_node :: proc(
	a: ^arena.Arena,
	sq: ^css_ast.Container_Style_Query,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if sq.kind == .Decl && sq.decl != nil {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = sq.span,
			kind         = .Style_Decl,
			feature      = sq.decl.name,
			feature_span = sq.decl.name_span,
			values       = sq.decl.values,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}
	return _analyze_style_values(a, sq.span, sq.values, sf, bag, depth)
}

@(private = "file", require_results)
_analyze_style_values :: proc(
	a: ^arena.Arena,
	span: sp.Span,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "empty_style_query")
		return nil, false
	}

	// Nested boolean `style(not (--a: 1))` or `style((--a: 1) and (--b > 2px))`.
	if vals[0].kind == .Simple_Block ||
		(vals[0].kind == .Ident && len(vals) >= 2 && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") && !_cv_is_colon(vals[1])) {
		return _parse_style_boolean_expr(a, vals, sf, bag, depth + 1)
	}

	// Plain declaration: `style(--theme: dark)`.
	if len(vals) >= 2 && (vals[0].kind == .Ident || vals[0].kind == .Dashed_Ident) && _cv_is_colon(vals[1]) {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Style_Decl,
			feature      = _cv_ident_text(vals[0], sf),
			feature_span = vals[0].span,
			values       = vals[2:],
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Boolean custom property presence: `style(--active)`.
	if len(vals) == 1 && (vals[0].kind == .Ident || vals[0].kind == .Dashed_Ident) {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Style_Boolean,
			feature      = _cv_ident_text(vals[0], sf),
			feature_span = vals[0].span,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// 2025/2026 style range syntax: `style(--gap > 1em)`, `style(10px <= --gap <= 20px)`.
	if rng, ok_rng := parse_feature_range(vals, sf); ok_rng {
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span         = span,
			kind         = .Style_Range,
			feature      = rng.feature,
			feature_span = rng.feature_span,
			range        = rng,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_style_query", expected = "style(--prop: val | --prop > val | --prop)")
	return nil, false
}

@(private = "file", require_results)
_parse_style_boolean_expr :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		return nil, false
	}
	if vals[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") {
		if len(vals) != 2 || vals[1].kind != .Simple_Block || vals[1].payload.block == nil || vals[1].payload.block.delim != .Paren {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_style_not")
			return nil, false
		}
		inner, ok := _analyze_style_values(a, vals[1].span, vals[1].payload.block.values, sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		node, err := arena.alloc_clone(a, Container_Query_Node{
			span  = span,
			kind  = .Not,
			inner = inner,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	if len(vals) == 1 && vals[0].kind == .Simple_Block && vals[0].payload.block != nil && vals[0].payload.block.delim == .Paren {
		return _analyze_style_values(a, vals[0].span, vals[0].payload.block.values, sf, bag, depth + 1)
	}

	if (len(vals) & 1) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "malformed_style_boolean_expr")
		return nil, false
	}

	op_count := (len(vals) + 1) / 2
	comb_kind: Container_Query_Kind
	has_comb := false
	for i := 1; i < len(vals); i += 2 {
		if vals[i].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_style_logical_op", expected = "and | or")
			return nil, false
		}
		kw := _cv_ident_text(vals[i], sf)
		cur_kind: Container_Query_Kind
		if css_syntax.ascii_ieq(kw, "and") {
			cur_kind = .And
		} else if css_syntax.ascii_ieq(kw, "or") {
			cur_kind = .Or
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_style_logical_op", expected = "and | or", found = kw)
			return nil, false
		}
		if !has_comb {
			comb_kind = cur_kind
			has_comb = true
		} else if cur_kind != comb_kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "mixed_style_logical_ops")
			return nil, false
		}
	}

	operands, err := arena.alloc_slice(a, ^Container_Query_Node, op_count)
	if err != nil {
		return nil, false
	}
	for j in 0 ..< op_count {
		item := vals[j * 2]
		if item.kind != .Simple_Block || item.payload.block == nil || item.payload.block.delim != .Paren {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, item.span, "expected_parenthesized_style_query")
			return nil, false
		}
		op_node, ok := _analyze_style_values(a, item.span, item.payload.block.values, sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		operands[j] = op_node
	}

	node, n_err := arena.alloc_clone(a, Container_Query_Node{
		span     = span,
		kind     = comb_kind,
		operands = operands,
	})
	if n_err != nil {
		return nil, false
	}
	return node, true
}

// Parse `scroll-state(stuck: top)`, `scroll-state(scrollable: bottom)`, `scroll-state(scrolled: bottom)`, `scroll-state(snapped: x)`.
@(private = "file", require_results)
_analyze_scroll_state_values :: proc(
	a: ^arena.Arena,
	span: sp.Span,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "empty_scroll_state_query")
		return nil, false
	}

	// Handle `scroll-state(not (...))` or `scroll-state((stuck: top) and (scrollable: bottom))`.
	if vals[0].kind == .Simple_Block ||
		(vals[0].kind == .Ident && len(vals) >= 2 && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") && !_cv_is_colon(vals[1])) {
		if vals[0].kind == .Ident && len(vals) == 2 && vals[1].kind == .Simple_Block && vals[1].payload.block != nil && vals[1].payload.block.delim == .Paren {
			inner, ok := _analyze_scroll_state_values(a, vals[1].span, vals[1].payload.block.values, sf, bag, depth + 1)
			if !ok {
				return nil, false
			}
			node, err := arena.alloc_clone(a, Container_Query_Node{
				span  = span,
				kind  = .Not,
				inner = inner,
			})
			if err != nil {
				return nil, false
			}
			return node, true
		}
		if len(vals) == 1 && vals[0].kind == .Simple_Block && vals[0].payload.block != nil && vals[0].payload.block.delim == .Paren {
			return _analyze_scroll_state_values(a, vals[0].span, vals[0].payload.block.values, sf, bag, depth + 1)
		}
		if (len(vals) & 1) == 1 && len(vals) >= 3 {
			op_count := (len(vals) + 1) / 2
			comb_kind: Container_Query_Kind
			has_comb := false
			for i := 1; i < len(vals); i += 2 {
				if vals[i].kind != .Ident {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_scroll_state_logical_op")
					return nil, false
				}
				kw := _cv_ident_text(vals[i], sf)
				cur_kind: Container_Query_Kind
				if css_syntax.ascii_ieq(kw, "and") {
					cur_kind = .And
				} else if css_syntax.ascii_ieq(kw, "or") {
					cur_kind = .Or
				} else {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "expected_scroll_state_logical_op", found = kw)
					return nil, false
				}
				if !has_comb {
					comb_kind = cur_kind
					has_comb = true
				} else if cur_kind != comb_kind {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[i].span, "mixed_scroll_state_logical_ops")
					return nil, false
				}
			}
			operands, err := arena.alloc_slice(a, ^Container_Query_Node, op_count)
			if err != nil {
				return nil, false
			}
			for j in 0 ..< op_count {
				item := vals[j * 2]
				if item.kind != .Simple_Block || item.payload.block == nil || item.payload.block.delim != .Paren {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, item.span, "expected_parenthesized_scroll_state")
					return nil, false
				}
				op_node, ok := _analyze_scroll_state_values(a, item.span, item.payload.block.values, sf, bag, depth + 1)
				if !ok {
					return nil, false
				}
				operands[j] = op_node
			}
			node, n_err := arena.alloc_clone(a, Container_Query_Node{
				span     = span,
				kind     = comb_kind,
				operands = operands,
			})
			if n_err != nil {
				return nil, false
			}
			return node, true
		}
	}

	if vals[0].kind != .Ident {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[0].span, "invalid_scroll_state_feature", expected = "stuck | snapped | scrollable | scrolled")
		return nil, false
	}

	feat_name := _cv_ident_text(vals[0], sf)
	feat_kind := _lookup_scroll_state_feature(feat_name)
	val_slice: []css_ast.Component_Value

	if len(vals) == 1 {
		// Boolean form: `scroll-state(stuck)`
	} else if len(vals) >= 3 && _cv_is_colon(vals[1]) {
		val_slice = vals[2:]
	} else {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_scroll_state_syntax", expected = "scroll-state(<feature> [: <value>])")
		return nil, false
	}

	node, err := arena.alloc_clone(a, Container_Query_Node{
		span                 = span,
		kind                 = .Scroll_State,
		scroll_state_feature = feat_kind,
		feature              = feat_name,
		feature_span         = vals[0].span,
		values               = val_slice,
	})
	if err != nil {
		return nil, false
	}
	return node, true
}

@(private = "file", require_results)
_lookup_scroll_state_feature :: proc "contextless" (name: string) -> Scroll_State_Feature {
	if css_syntax.ascii_ieq(name, "stuck") {
		return .Stuck
	}
	if css_syntax.ascii_ieq(name, "snapped") {
		return .Snapped
	}
	if css_syntax.ascii_ieq(name, "scrollable") {
		return .Scrollable
	}
	if css_syntax.ascii_ieq(name, "scrolled") {
		return .Scrolled
	}
	return .Unknown
}

// Parse 2025/2026 `anchored(fallback: flip-block)` or `anchored(fallback)`.
@(private = "file", require_results)
_analyze_anchored_values :: proc(
	a: ^arena.Arena,
	span: sp.Span,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Container_Query_Node,
	bool,
) {
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "empty_anchored_query")
		return nil, false
	}

	if vals[0].kind == .Simple_Block && len(vals) == 1 && vals[0].payload.block != nil && vals[0].payload.block.delim == .Paren {
		return _analyze_anchored_values(a, vals[0].span, vals[0].payload.block.values, sf, bag, depth + 1)
	}

	if vals[0].kind != .Ident {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, vals[0].span, "invalid_anchored_feature", expected = "fallback")
		return nil, false
	}

	feat_name := _cv_ident_text(vals[0], sf)
	feat_kind := Anchored_Feature.Fallback if css_syntax.ascii_ieq(feat_name, "fallback") else Anchored_Feature.Unknown
	val_slice: []css_ast.Component_Value

	if len(vals) == 1 {
		// Boolean form: `anchored(fallback)`
	} else if len(vals) >= 3 && _cv_is_colon(vals[1]) {
		val_slice = vals[2:]
	} else {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_CONTAINER_QUERY, span, "invalid_anchored_syntax", expected = "anchored(fallback [: <try-tactic>])")
		return nil, false
	}

	node, err := arena.alloc_clone(a, Container_Query_Node{
		span             = span,
		kind             = .Anchored,
		anchored_feature = feat_kind,
		feature          = feat_name,
		feature_span     = vals[0].span,
		values           = val_slice,
	})
	if err != nil {
		return nil, false
	}
	return node, true
}
