#+vet explicit-allocators
package css_values

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Leading modifier keyword on a `<media-query>` (`only` or `not`).
Media_Modifier :: enum u8 {
	None = 0,
	Only,
	Not,
}

// Comparison operator in CSS Media Queries L4 & Container Queries L3 range syntax.
Range_Op :: enum u8 {
	Lt = 0, // <
	Lt_Eq,  // <=
	Gt,     // >
	Gt_Eq,  // >=
	Eq,     // =
}

// Discriminant for a structured `Media_Condition` node.
Media_Condition_Kind :: enum u8 {
	Not = 0,
	And,
	Or,
	Feature_Plain,    // `(width: 600px)`, `(min-width: 400px)`, `(prefers-color-scheme: dark)`
	Feature_Boolean,  // `(color)`, `(hover)`, `(--sm)`
	Feature_Range,    // `(width >= 400px)`, `(400px <= width < 1000px)`
	General_Enclosed, // Unknown/forward-compatible `(...)` or `fn(...)`
}

// Parsed single-bound or double-bound interval range (`(width >= 400px)` or `(400px <= width < 1000px)`).
// Reused by `container.odin` for size ranges and 2025/2026 `style(--gap > 1em)` ranges.
Media_Feature_Range :: struct {
	feature:      string,
	feature_span: sp.Span,
	has_left:     bool,
	has_right:    bool,
	left_op:      Range_Op,
	right_op:     Range_Op,
	_pad:         [4]u8,
	left_value:   []css_ast.Component_Value,
	right_value:  []css_ast.Component_Value,
}

// Arena-allocated node in a Media Queries L4/5 condition tree.
Media_Condition :: struct {
	span:         sp.Span,
	kind:         Media_Condition_Kind,
	_pad:         [7]u8,
	inner:        ^Media_Condition,
	operands:     []^Media_Condition,
	feature:      string,
	feature_span: sp.Span,
	values:       []css_ast.Component_Value,
	range:        Media_Feature_Range,
}

// Single `<media-query>` inside a comma-separated `<media-query-list>`.
Media_Query :: struct {
	span:            sp.Span,
	modifier:        Media_Modifier,
	_pad:            [7]u8,
	media_type:      string,
	media_type_span: sp.Span,
	condition:       ^Media_Condition,
}

// Parsed comma-separated Media Queries L4/5 `<media-query-list>`.
Media_Query_List :: struct {
	span:    sp.Span,
	queries: []Media_Query,
}

// Parse a comma-separated Media Queries L4/5 prelude (`Media_Rule.prelude` or `@import` media list).
// Supports `only`/`not`, media types, `not`/`and`/`or`, boolean/plain features, custom media `(--sm)`,
// and full interval range syntax `(400px <= width < 1000px)`.
@(require_results)
parse_media_query_list :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Media_Query_List,
	bool,
) {
	if len(vals) == 0 {
		return Media_Query_List{span = sp.SPAN_NONE}, true
	}
	if a == nil {
		return {}, false
	}

	// Count comma-separated queries.
	q_count := 1
	for cv in vals {
		if _cv_is_comma(cv) {
			q_count += 1
		}
	}

	queries, err := arena.alloc_slice(a, Media_Query, q_count)
	if err != nil {
		return {}, false
	}

	all_ok := true
	q_idx := 0
	seg_start := 0
	for i := 0; i <= len(vals); i += 1 {
		if i < len(vals) && !_cv_is_comma(vals[i]) {
			continue
		}
		seg := vals[seg_start:i]
		seg_start = i + 1
		q, ok := _parse_single_media_query(a, seg, sf, bag)
		if !ok {
			all_ok = false
		}
		queries[q_idx] = q
		q_idx += 1
	}

	return Media_Query_List{
		span    = _values_span(vals),
		queries = queries,
	}, all_ok
}

// Parse a single-bound or double-bound feature range from tokens inside parentheses/style():
// `(width >= 400px)`, `(400px <= width)`, `(400px <= width < 1000px)`, `(--gap > 1em)`, `(10px <= --gap <= 20px)`.
@(require_results)
parse_feature_range :: proc "contextless" (
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
) -> (
	Media_Feature_Range,
	bool,
) {
	Op_Hit :: struct {
		start: int,
		end:   int,
		op:    Range_Op,
	}

	hits: [3]Op_Hit
	hit_count := 0
	i := 0
	for i < len(vals) {
		op, step, ok := _match_range_op(vals, i)
		if ok {
			if hit_count >= 2 {
				return {}, false
			}
			hits[hit_count] = Op_Hit{start = i, end = i + step, op = op}
			hit_count += 1
			i += step
		} else {
			i += 1
		}
	}

	if hit_count == 0 {
		return {}, false
	}

	if hit_count == 1 {
		h := hits[0]
		left := vals[:h.start]
		right := vals[h.end:]
		if len(left) == 0 || len(right) == 0 {
			return {}, false
		}
		left_is_feat := len(left) == 1 && (left[0].kind == .Ident || left[0].kind == .Dashed_Ident)
		right_is_feat := len(right) == 1 && (right[0].kind == .Ident || right[0].kind == .Dashed_Ident)

		if left_is_feat {
			return Media_Feature_Range{
				feature      = _cv_ident_text(left[0], sf),
				feature_span = left[0].span,
				has_right    = true,
				right_op     = h.op,
				right_value  = right,
			}, true
		}
		if right_is_feat {
			return Media_Feature_Range{
				feature      = _cv_ident_text(right[0], sf),
				feature_span = right[0].span,
				has_left     = true,
				left_op      = h.op,
				left_value   = left,
			}, true
		}
		return {}, false
	}

	// Double-bound interval: `<value> <op1> <feature> <op2> <value>`.
	h0 := hits[0]
	h1 := hits[1]
	left := vals[:h0.start]
	mid := vals[h0.end:h1.start]
	right := vals[h1.end:]
	if len(left) == 0 || len(mid) != 1 || len(right) == 0 {
		return {}, false
	}
	if mid[0].kind != .Ident && mid[0].kind != .Dashed_Ident {
		return {}, false
	}

	// Media Queries L4 §2.4.2: interval operators must point in the same direction (`<`/`<=` or `>`/`>=`, never `=`).
	both_lt := (h0.op == .Lt || h0.op == .Lt_Eq) && (h1.op == .Lt || h1.op == .Lt_Eq)
	both_gt := (h0.op == .Gt || h0.op == .Gt_Eq) && (h1.op == .Gt || h1.op == .Gt_Eq)
	if !both_lt && !both_gt {
		return {}, false
	}

	return Media_Feature_Range{
		feature      = _cv_ident_text(mid[0], sf),
		feature_span = mid[0].span,
		has_left     = true,
		has_right    = true,
		left_op      = h0.op,
		right_op     = h1.op,
		left_value   = left,
		right_value  = right,
	}, true
}

// --- Internal Media Query parser ---

@(private = "file", require_results)
_match_range_op :: proc "contextless" (
	vals: []css_ast.Component_Value,
	i: int,
) -> (
	op: Range_Op,
	step: int,
	ok: bool,
) {
	cv := vals[i]
	if cv.kind != .Delim {
		return .Lt, 0, false
	}
	tk := css_syntax.Token_Kind(cv.aux)
	#partial switch tk {
	case .Lt_Eq:
		return .Lt_Eq, 1, true
	case .Gt_Eq:
		return .Gt_Eq, 1, true
	case .L_Angle:
		if i + 1 < len(vals) && _cv_is_delim(vals[i + 1], '=', .Eq) && !(.Preceding_Whitespace in vals[i + 1].flags) {
			return .Lt_Eq, 2, true
		}
		return .Lt, 1, true
	case .R_Angle:
		if i + 1 < len(vals) && _cv_is_delim(vals[i + 1], '=', .Eq) && !(.Preceding_Whitespace in vals[i + 1].flags) {
			return .Gt_Eq, 2, true
		}
		return .Gt, 1, true
	case .Eq:
		return .Eq, 1, true
	case .Delim, .Eof:
		if cv.delim == '<' {
			if i + 1 < len(vals) && _cv_is_delim(vals[i + 1], '=', .Eq) && !(.Preceding_Whitespace in vals[i + 1].flags) {
				return .Lt_Eq, 2, true
			}
			return .Lt, 1, true
		}
		if cv.delim == '>' {
			if i + 1 < len(vals) && _cv_is_delim(vals[i + 1], '=', .Eq) && !(.Preceding_Whitespace in vals[i + 1].flags) {
				return .Gt_Eq, 2, true
			}
			return .Gt, 1, true
		}
		if cv.delim == '=' {
			return .Eq, 1, true
		}
	}
	return .Lt, 0, false
}

@(private = "file", require_results)
_is_disallowed_media_type :: proc "contextless" (ident: string) -> bool {
	return css_syntax.ascii_ieq(ident, "only") ||
		css_syntax.ascii_ieq(ident, "not") ||
		css_syntax.ascii_ieq(ident, "and") ||
		css_syntax.ascii_ieq(ident, "or") ||
		css_syntax.ascii_ieq(ident, "layer")
}

@(private = "file", require_results)
_parse_single_media_query :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	Media_Query,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, span, "empty_media_query", expected = "<media-query>")
		return Media_Query{span = span}, false
	}

	// Branch 1: `<media-condition>` starting with `(` / function, or `not (` / `not fn(...)`.
	if vals[0].kind == .Simple_Block || vals[0].kind == .Function {
		cond, ok := _parse_media_condition(a, vals, sf, bag, allow_or = true, depth = 0)
		return Media_Query{span = span, condition = cond}, ok
	}
	if vals[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") {
		if len(vals) >= 2 && (vals[1].kind == .Simple_Block || vals[1].kind == .Function) {
			cond, ok := _parse_media_condition(a, vals, sf, bag, allow_or = true, depth = 0)
			return Media_Query{span = span, condition = cond}, ok
		}
	}

	// Branch 2: `[ only | not ]? <media-type> [ and <media-condition-without-or> ]?`.
	idx := 0
	modifier := Media_Modifier.None
	if vals[idx].kind == .Ident {
		kw := _cv_ident_text(vals[idx], sf)
		if css_syntax.ascii_ieq(kw, "only") {
			modifier = .Only
			idx += 1
		} else if css_syntax.ascii_ieq(kw, "not") {
			modifier = .Not
			idx += 1
		}
	}

	if idx >= len(vals) || vals[idx].kind != .Ident {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, span, "expected_media_type", expected = "<media-type>")
		return Media_Query{span = span, modifier = modifier}, false
	}

	media_type := _cv_ident_text(vals[idx], sf)
	media_type_span := vals[idx].span
	if _is_disallowed_media_type(media_type) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, media_type_span, "invalid_media_type", expected = "<media-type>", found = media_type)
		return Media_Query{span = span, modifier = modifier}, false
	}
	idx += 1

	cond: ^Media_Condition
	if idx < len(vals) {
		if vals[idx].kind != .Ident || !css_syntax.ascii_ieq(_cv_ident_text(vals[idx], sf), "and") {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[idx].span, "expected_media_and", expected = "and")
			return Media_Query{
				span            = span,
				modifier        = modifier,
				media_type      = media_type,
				media_type_span = media_type_span,
			}, false
		}
		idx += 1
		if idx >= len(vals) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[idx - 1].span, "expected_media_condition_after_and", expected = "<media-condition-without-or>")
			return Media_Query{
				span            = span,
				modifier        = modifier,
				media_type      = media_type,
				media_type_span = media_type_span,
			}, false
		}
		ok_c: bool
		cond, ok_c = _parse_media_condition(a, vals[idx:], sf, bag, allow_or = false, depth = 0)
		if !ok_c {
			return Media_Query{
				span            = span,
				modifier        = modifier,
				media_type      = media_type,
				media_type_span = media_type_span,
				condition       = cond,
			}, false
		}
	}

	return Media_Query{
		span            = span,
		modifier        = modifier,
		media_type      = media_type,
		media_type_span = media_type_span,
		condition       = cond,
	}, true
}

@(private = "file", require_results)
_parse_media_condition :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	allow_or: bool,
	depth: u32,
) -> (
	^Media_Condition,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 || depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, span, "invalid_media_condition")
		return nil, false
	}

	// `<media-not> = not <media-in-parens>`
	if vals[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(vals[0], sf), "not") {
		if len(vals) != 2 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, span, "invalid_media_not", expected = "not (<media-feature>)")
			return nil, false
		}
		inner, ok := _parse_media_in_parens(a, vals[1], sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		node, err := arena.alloc_clone(a, Media_Condition{
			span  = span,
			kind  = .Not,
			inner = inner,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Single `<media-in-parens>`.
	if len(vals) == 1 {
		return _parse_media_in_parens(a, vals[0], sf, bag, depth + 1)
	}

	// Sequence: `<media-in-parens> [ and <media-in-parens> ]+` or `[ or <media-in-parens> ]+`.
	// Must have odd length >= 3: operand, op, operand, op, operand...
	if (len(vals) & 1) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, span, "malformed_media_condition", expected = "operand (and|or) operand")
		return nil, false
	}

	op_count := (len(vals) + 1) / 2
	comb_kind: Media_Condition_Kind
	has_comb := false
	for i := 1; i < len(vals); i += 2 {
		if vals[i].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[i].span, "expected_media_logical_op", expected = "and | or")
			return nil, false
		}
		kw := _cv_ident_text(vals[i], sf)
		cur_kind: Media_Condition_Kind
		if css_syntax.ascii_ieq(kw, "and") {
			cur_kind = .And
		} else if css_syntax.ascii_ieq(kw, "or") {
			if !allow_or {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[i].span, "media_or_not_allowed_with_type", hint = "wrap_in_parentheses")
				return nil, false
			}
			cur_kind = .Or
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[i].span, "expected_media_logical_op", expected = "and | or", found = kw)
			return nil, false
		}
		if !has_comb {
			comb_kind = cur_kind
			has_comb = true
		} else if cur_kind != comb_kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, vals[i].span, "mixed_media_logical_ops", hint = "wrap_in_parentheses")
			return nil, false
		}
	}

	operands, err := arena.alloc_slice(a, ^Media_Condition, op_count)
	if err != nil {
		return nil, false
	}
	for j in 0 ..< op_count {
		op_node, ok := _parse_media_in_parens(a, vals[j * 2], sf, bag, depth + 1)
		if !ok {
			return nil, false
		}
		operands[j] = op_node
	}

	node, n_err := arena.alloc_clone(a, Media_Condition{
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
_parse_media_in_parens :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	^Media_Condition,
	bool,
) {
	if cv.kind == .Function && cv.payload.func != nil {
		// `<general-enclosed>` functional form (forward-compatible).
		node, err := arena.alloc_clone(a, Media_Condition{
			span    = cv.span,
			kind    = .General_Enclosed,
			feature = cv.payload.func.name,
			values  = cv.payload.func.args,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	if cv.kind != .Simple_Block || cv.payload.block == nil || cv.payload.block.delim != .Paren {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, cv.span, "expected_media_in_parens", expected = "( <media-feature> | <media-condition> )")
		return nil, false
	}

	inner := cv.payload.block.values
	if len(inner) == 0 {
		node, err := arena.alloc_clone(a, Media_Condition{
			span = cv.span,
			kind = .General_Enclosed,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// 1. Nested parenthesized `<media-condition>`: `(not ...)`, `((a) or (b))`, `(fn(...) ...)`.
	if inner[0].kind == .Simple_Block ||
		(inner[0].kind == .Ident && len(inner) >= 2 && css_syntax.ascii_ieq(_cv_ident_text(inner[0], sf), "not") && !_cv_is_colon(inner[1])) {
		return _parse_media_condition(a, inner, sf, bag, allow_or = true, depth = depth + 1)
	}

	// 2. Boolean feature: `(color)`, `(hover)`, `(--sm)`.
	if len(inner) == 1 && (inner[0].kind == .Ident || inner[0].kind == .Dashed_Ident) {
		node, err := arena.alloc_clone(a, Media_Condition{
			span         = cv.span,
			kind         = .Feature_Boolean,
			feature      = _cv_ident_text(inner[0], sf),
			feature_span = inner[0].span,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// 3. Plain feature: `(<name> : <value>)`.
	if len(inner) >= 3 && (inner[0].kind == .Ident || inner[0].kind == .Dashed_Ident) && _cv_is_colon(inner[1]) {
		node, err := arena.alloc_clone(a, Media_Condition{
			span         = cv.span,
			kind         = .Feature_Plain,
			feature      = _cv_ident_text(inner[0], sf),
			feature_span = inner[0].span,
			values       = inner[2:],
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// 4. Range feature: `(width >= 400px)`, `(400px <= width < 1000px)`, etc.
	if rng, ok_rng := parse_feature_range(inner, sf); ok_rng {
		node, err := arena.alloc_clone(a, Media_Condition{
			span         = cv.span,
			kind         = .Feature_Range,
			feature      = rng.feature,
			feature_span = rng.feature_span,
			range        = rng,
		})
		if err != nil {
			return nil, false
		}
		return node, true
	}

	// Reject malformed range expressions containing comparison operators (e.g. `(400px < width > 1000px)`).
	for i in 0 ..< len(inner) {
		if _, _, is_op := _match_range_op(inner, i); is_op {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_MEDIA_QUERY, cv.span, "invalid_media_range", expected = "(<val> <= <feature> < <val>)")
			return nil, false
		}
	}

	// 5. Fallback `<general-enclosed>` inside parens.
	node, err := arena.alloc_clone(a, Media_Condition{
		span   = cv.span,
		kind   = .General_Enclosed,
		values = inner,
	})
	if err != nil {
		return nil, false
	}
	return node, true
}
