#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// =============================================================================
// Conditional & Grouping At-Rules:
// `@media`, `@supports`, `@container`, `@scope`, `@starting-style`, `@layer`, `@document`
// =============================================================================

// Parse `@media <media-query-list>? { <declaration-or-rule-list> }`.
@(private, require_results)
parse_media_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @media

	prelude := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)
	prelude_span := component_values_span(prelude)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_media_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)

	return alloc_node(p, css_ast.Media_Rule{
		span         = end_span(p, start),
		flags        = flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		prelude      = prelude,
		items        = items,
	}, .Media_Rule)
}

// Parse `@supports <supports-condition> { <declaration-or-rule-list> }`.
// Supports `not`/`and`/`or`, `(prop: val)`, `selector(...)`, `font-tech(...)`, `font-format(...)`,
// 2026 `at-rule(@...)`, 2026 `named-feature(...)`, and general-enclosed.
@(private, require_results)
parse_supports_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @supports

	prelude_start := p.cur_tok.start
	diag_before := len(p.bag.items) if p.bag != nil else 0
	cond := parse_supports_condition(p, stop_at_r_paren = false)

	// Consume any stray trailing tokens before `{` so block recovery still succeeds cleanly.
	prelude: []css_ast.Component_Value
	if !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at_eof(p) {
		err_found := css_syntax.token_kind_name(p.cur_tok.kind)
		if cond != nil {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
				cur_span(p),
				"unexpected_tokens_in_supports_condition",
				found = err_found,
			)
		}
		prelude = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
		if cond == nil && len(prelude) > 0 && (p.bag == nil || len(p.bag.items) == diag_before) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
				component_values_span(prelude),
				"invalid_supports_condition",
				found = err_found,
			)
		}
	}

	prelude_span := sp.SPAN_NONE
	if cond != nil || len(prelude) > 0 {
		prelude_span = end_span(p, prelude_start)
	} else {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
			cur_span(p),
			"expected_supports_condition",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_supports_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)

	return alloc_node(p, css_ast.Supports_Rule{
		span         = end_span(p, start),
		flags        = flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		prelude      = prelude,
		condition    = cond,
		items        = items,
	}, .Supports_Rule)
}

// Parse a structured `<supports-condition>` tree (`not`, `and`, `or`, parens, decl, feature tests).
@(private, require_results)
parse_supports_condition :: proc(
	p: ^Parser,
	stop_at_r_paren := false,
) -> css_ast.Supports_Condition {
	if !enter_depth(p) {
		return nil
	}
	defer leave_depth(p)

	// `not <supports-in-parens>`
	if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "not") {
		not_start := p.cur_tok.start
		advance(p) // consume `not`
		inner := _parse_supports_in_parens(p)
		if inner == nil {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
				cur_span(p),
				"expected_supports_operand_after_not",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			return nil
		}
		return alloc_node(p, css_ast.Supports_Not{
			span  = end_span(p, not_start),
			inner = inner,
		}, .Supports_Not)
	}

	lhs_start := p.cur_tok.start
	lhs := _parse_supports_in_parens(p)
	if lhs == nil {
		return nil
	}

	has_op := false
	first_op: css_ast.Logical_Op

	for !at_eof(p) {
		if stop_at_r_paren && at(p, .R_Paren) {
			break
		}
		if !at(p, .Ident) {
			break
		}

		kw := decode_ident(p, p.cur_tok)
		op: css_ast.Logical_Op
		if css_syntax.ascii_ieq(kw, "and") {
			op = .And
		} else if css_syntax.ascii_ieq(kw, "or") {
			op = .Or
		} else {
			break
		}

		if has_op && op != first_op {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
				cur_span(p),
				"mixed_supports_logical_operators",
				hint = "wrap_in_parentheses",
			)
		} else if !has_op {
			has_op = true
			first_op = op
		}

		advance(p) // consume `and` / `or`
		rhs := _parse_supports_in_parens(p)
		if rhs == nil {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SUPPORTS_CONDITION,
				cur_span(p),
				"expected_supports_operand",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			break
		}

		lhs = alloc_node(p, css_ast.Supports_Binary{
			span  = end_span(p, lhs_start),
			op    = op,
			left  = lhs,
			right = rhs,
		}, .Supports_Binary)
	}

	return lhs
}

// Parse `@import ... supports( <supports-condition> | <declaration> )` interior (caller consumed `supports(`).
@(private, require_results)
parse_import_supports_inner :: proc(p: ^Parser) -> (css_ast.Supports_Condition, []css_ast.Component_Value) {
	if at(p, .R_Paren) || at_eof(p) {
		return nil, nil
	}

	// Bare declaration inside `supports(display: grid)` (without inner parens).
	if css_syntax.kind_is_ident(p.cur_tok.kind) && peek(p).kind == .Colon {
		decl_start := p.cur_tok.start
		decl, ok := parse_paren_declaration(p)
		if ok && decl != nil {
			node := alloc_node(p, css_ast.Supports_Decl{
				span = end_span(p, decl_start),
				decl = decl,
			}, .Supports_Decl)
			return node, nil
		}
	}

	cond := parse_supports_condition(p, stop_at_r_paren = true)
	extra: []css_ast.Component_Value
	if !at(p, .R_Paren) && !at_eof(p) {
		extra = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
	}
	return cond, extra
}

@(private = "file", require_results)
_parse_supports_in_parens :: proc(p: ^Parser) -> css_ast.Supports_Condition {
	if at(p, .Function) {
		return _parse_supports_feature_fn(p)
	}

	if !at(p, .L_Paren) {
		return nil
	}

	l_start := p.cur_tok.start
	advance(p) // consume '('

	// Empty `()` -> general-enclosed.
	if eat(p, .R_Paren) {
		return alloc_node(p, css_ast.Supports_Feature_Test{
			span = end_span(p, l_start),
			kind = .General_Enclosed,
		}, .Supports_Feature_Test)
	}

	// 1. Nested `( not ... )`, `( ( ... ) ... )`, or `( selector(...) / func(...) ... )`.
	if at(p, .L_Paren) || at(p, .Function) ||
		(at(p, .Ident) && peek(p).kind != .Colon && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "not")) {
		inner := parse_supports_condition(p, stop_at_r_paren = true)
		if !at(p, .R_Paren) && !at_eof(p) {
			_ = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		}
		_ = expect(p, .R_Paren)
		if inner != nil {
			return inner
		}
		return alloc_node(p, css_ast.Supports_Feature_Test{
			span = end_span(p, l_start),
			kind = .General_Enclosed,
		}, .Supports_Feature_Test)
	}

	// 2. Declaration `( prop: val [!important] )`.
	if css_syntax.kind_is_ident(p.cur_tok.kind) && peek(p).kind == .Colon {
		decl, ok := parse_paren_declaration(p)
		if !at(p, .R_Paren) && !at_eof(p) {
			_ = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		}
		_ = expect(p, .R_Paren)
		if ok && decl != nil {
			return alloc_node(p, css_ast.Supports_Decl{
				span = end_span(p, l_start),
				decl = decl,
			}, .Supports_Decl)
		}
		return alloc_node(p, css_ast.Supports_Feature_Test{
			span = end_span(p, l_start),
			kind = .General_Enclosed,
		}, .Supports_Feature_Test)
	}

	// 3. `<general-enclosed>` inside parentheses (e.g. `(--var)`).
	vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
	_ = expect(p, .R_Paren)
	return alloc_node(p, css_ast.Supports_Feature_Test{
		span   = end_span(p, l_start),
		kind   = .General_Enclosed,
		values = vals,
	}, .Supports_Feature_Test)
}

@(private = "file", require_results)
_parse_supports_feature_fn :: proc(p: ^Parser) -> css_ast.Supports_Condition {
	tok := p.cur_tok
	start := tok.start
	fn_name, fn_name_span := extract_function_name(p, tok)

	test_kind := css_ast.Supports_Test_Kind.General_Enclosed
	if css_syntax.ascii_ieq(fn_name, "selector") {
		test_kind = .Selector
	} else if css_syntax.ascii_ieq(fn_name, "font-tech") {
		test_kind = .Font_Tech
	} else if css_syntax.ascii_ieq(fn_name, "font-format") {
		test_kind = .Font_Format
	} else if css_syntax.ascii_ieq(fn_name, "at-rule") {
		test_kind = .At_Rule
	} else if css_syntax.ascii_ieq(fn_name, "named-feature") {
		test_kind = .Named_Feature
	}

	advance(p) // consume `name(`

	sel_ptr: ^css_ast.Complex_Selector
	values: []css_ast.Component_Value

	if test_kind == .Selector {
		sel, ok := parse_complex_selector(p, allow_relative = true, stop_at_r_paren = true)
		if ok {
			cloned := alloc_slice_clone(p, []css_ast.Complex_Selector{sel})
			if len(cloned) > 0 {
				sel_ptr = &cloned[0]
			}
		}
		if !at(p, .R_Paren) && !at_eof(p) {
			values = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		}
	} else {
		// Handles `font-tech(...)`, `font-format(...)`, `at-rule(@starting-style)`,
		// `named-feature(...)`, and general-enclosed functions losslessly.
		values = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
	}

	_ = expect(p, .R_Paren)

	return alloc_node(p, css_ast.Supports_Feature_Test{
		span      = end_span(p, start),
		kind      = test_kind,
		name_span = fn_name_span,
		name      = fn_name,
		selector  = sel_ptr,
		values    = values,
	}, .Supports_Feature_Test)
}

// =============================================================================
// `@container` (Optional Name, Optional Query [2026], Size, Style Range, Scroll-State, Anchored)
// =============================================================================

@(private, require_results)
parse_container_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @container

	prelude_start := p.cur_tok.start
	container_name := ""
	name_span := sp.SPAN_NONE

	// Optional `<container-name>`: any ident/dashed-ident other than `not`, `and`, `or`, `none`.
	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		cand := decode_ident(p, p.cur_tok)
		if !css_syntax.ascii_ieq(cand, "not") &&
			!css_syntax.ascii_ieq(cand, "and") &&
			!css_syntax.ascii_ieq(cand, "or") &&
			!css_syntax.ascii_ieq(cand, "none") {
			container_name = cand
			name_span = cur_span(p)
			advance(p)
		}
	}

	cond: css_ast.Container_Condition
	query: []css_ast.Component_Value

	// 2026 name-only `@container sidebar {}` has no query before `{`.
	if !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at_eof(p) {
		diag_before := len(p.bag.items) if p.bag != nil else 0
		cond = _parse_container_condition(p, stop_at_r_paren = false)
		if !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at_eof(p) {
			err_found := css_syntax.token_kind_name(p.cur_tok.kind)
			if cond != nil {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
					cur_span(p),
					"unexpected_tokens_in_container_query",
					found = err_found,
				)
			}
			query = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
			if cond == nil && len(query) > 0 && (p.bag == nil || len(p.bag.items) == diag_before) {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
					component_values_span(query),
					"invalid_container_query",
					found = err_found,
				)
			}
		}
	} else if len(container_name) == 0 {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
			cur_span(p),
			"expected_container_name_or_query",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	prelude_span := sp.SPAN_NONE
	if len(container_name) > 0 || cond != nil || len(query) > 0 {
		prelude_span = end_span(p, prelude_start)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_container_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)

	return alloc_node(p, css_ast.Container_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = name_span,
		prelude_span = prelude_span,
		block_span   = block_span,
		name         = container_name,
		query        = query,
		condition    = cond,
		items        = items,
	}, .Container_Rule)
}

@(private = "file", require_results)
_parse_container_condition :: proc(
	p: ^Parser,
	stop_at_r_paren := false,
) -> css_ast.Container_Condition {
	if !enter_depth(p) {
		return nil
	}
	defer leave_depth(p)

	// `not <query-in-parens>`
	if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "not") {
		not_start := p.cur_tok.start
		advance(p) // consume `not`
		inner := _parse_container_query_in_parens(p)
		if inner == nil {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
				cur_span(p),
				"expected_container_operand_after_not",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			return nil
		}
		return alloc_node(p, css_ast.Container_Not{
			span  = end_span(p, not_start),
			inner = inner,
		}, .Container_Not)
	}

	lhs_start := p.cur_tok.start
	lhs := _parse_container_query_in_parens(p)
	if lhs == nil {
		return nil
	}

	has_op := false
	first_op: css_ast.Logical_Op

	for !at_eof(p) {
		if stop_at_r_paren && at(p, .R_Paren) {
			break
		}
		if !at(p, .Ident) {
			break
		}

		kw := decode_ident(p, p.cur_tok)
		op: css_ast.Logical_Op
		if css_syntax.ascii_ieq(kw, "and") {
			op = .And
		} else if css_syntax.ascii_ieq(kw, "or") {
			op = .Or
		} else {
			break
		}

		if has_op && op != first_op {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
				cur_span(p),
				"mixed_container_logical_operators",
				hint = "wrap_in_parentheses",
			)
		} else if !has_op {
			has_op = true
			first_op = op
		}

		advance(p) // consume `and` / `or`
		rhs := _parse_container_query_in_parens(p)
		if rhs == nil {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
				cur_span(p),
				"expected_container_operand",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			break
		}

		lhs = alloc_node(p, css_ast.Container_Binary{
			span  = end_span(p, lhs_start),
			op    = op,
			left  = lhs,
			right = rhs,
		}, .Container_Binary)
	}

	return lhs
}

@(private = "file", require_results)
_parse_container_query_in_parens :: proc(p: ^Parser) -> css_ast.Container_Condition {
	if at(p, .Function) {
		return _parse_container_query_fn(p)
	}

	if !at(p, .L_Paren) {
		return nil
	}

	l_start := p.cur_tok.start
	advance(p) // consume '('

	// Parenthesized nested condition: `(not ...)`, `((...) ...)`, `(style(...) ...)`, `(scroll-state(...) ...)`, `(anchored(...) ...)`.
	if at(p, .L_Paren) ||
		(at(p, .Ident) && peek(p).kind != .Colon && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "not")) ||
		_is_container_query_func_token(p) {
		inner := _parse_container_condition(p, stop_at_r_paren = true)
		if !at(p, .R_Paren) && !at_eof(p) {
			_ = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		}
		_ = expect(p, .R_Paren)
		if inner != nil {
			return inner
		}
		return alloc_node(p, css_ast.Container_Size_Query{
			span = end_span(p, l_start),
		}, .Container_Size_Query)
	}

	// Size feature query: `(inline-size >= 30cqi)`, `(min-width: 400px)`, `(100px <= width <= 500px)`, or general-enclosed.
	vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
	_ = expect(p, .R_Paren)

	if len(vals) > 0 {
		last_v := vals[len(vals) - 1]
		first_v := vals[0]
		if _cv_is_query_operator(last_v) || _cv_is_query_operator(first_v) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
				last_v.span if _cv_is_query_operator(last_v) else first_v.span,
				"missing_container_query_value",
			)
		}
	}

	feat, feat_span := _extract_size_feature(p, vals)
	return alloc_node(p, css_ast.Container_Size_Query{
		span         = end_span(p, l_start),
		feature_span = feat_span,
		feature      = feat,
		values       = vals,
	}, .Container_Size_Query)
}

@(private = "file", require_results)
_is_container_query_func_token :: proc(p: ^Parser) -> bool {
	if !at(p, .Function) {
		return false
	}
	fn_name, _ := extract_function_name(p, p.cur_tok)
	return css_syntax.ascii_ieq(fn_name, "style") ||
		css_syntax.ascii_ieq(fn_name, "scroll-state") ||
		css_syntax.ascii_ieq(fn_name, "anchored")
}

@(private = "file", require_results)
_parse_container_query_fn :: proc(p: ^Parser) -> css_ast.Container_Condition {
	tok := p.cur_tok
	start := tok.start
	fn_name, fn_name_span := extract_function_name(p, tok)

	if css_syntax.ascii_ieq(fn_name, "style") {
		advance(p) // consume `style(`

		// Declaration style query: `style(--theme: dark)` or `style(color: red)`.
		if css_syntax.kind_is_ident(p.cur_tok.kind) && peek(p).kind == .Colon {
			decl, ok := parse_paren_declaration(p)
			extra: []css_ast.Component_Value
			if !at(p, .R_Paren) && !at_eof(p) {
				extra = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
			}
			_ = expect(p, .R_Paren)
			if ok && decl != nil {
				return alloc_node(p, css_ast.Container_Style_Query{
					span   = end_span(p, start),
					kind   = .Decl,
					decl   = decl,
					values = extra,
				}, .Container_Style_Query)
			}
		}

		// Range (`style(--gap > 1em)`, `style(10px <= --gap <= 20px)`) or Boolean (`style(--active)`, compound).
		vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		_ = expect(p, .R_Paren)

		style_kind := css_ast.Style_Query_Kind.Boolean
		for v in vals {
			if v.kind == .Delim && css_syntax.kind_is_comparison_op(css_syntax.Token_Kind(v.aux)) {
				style_kind = .Range
				break
			}
		}

		return alloc_node(p, css_ast.Container_Style_Query{
			span   = end_span(p, start),
			kind   = style_kind,
			values = vals,
		}, .Container_Style_Query)
	}

	if css_syntax.ascii_ieq(fn_name, "scroll-state") {
		advance(p) // consume `scroll-state(`
		vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		_ = expect(p, .R_Paren)
		if len(vals) > 0 {
			last_v := vals[len(vals) - 1]
			if _cv_is_query_operator(last_v) ||
				(last_v.kind == .Ident &&
					(css_syntax.ascii_ieq(component_value_ident_text(p, last_v), "and") ||
						css_syntax.ascii_ieq(component_value_ident_text(p, last_v), "or") ||
						css_syntax.ascii_ieq(component_value_ident_text(p, last_v), "not"))) {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_CONTAINER_QUERY,
					last_v.span,
					"missing_scroll_state_operand",
				)
			}
		}
		feat, feat_span := _extract_leading_feature(p, vals)
		return alloc_node(p, css_ast.Container_Scroll_State_Query{
			span         = end_span(p, start),
			feature_span = feat_span,
			feature      = feat,
			values       = vals,
		}, .Container_Scroll_State_Query)
	}

	if css_syntax.ascii_ieq(fn_name, "anchored") {
		advance(p) // consume `anchored(`
		vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
		_ = expect(p, .R_Paren)
		feat, feat_span := _extract_leading_feature(p, vals)
		return alloc_node(p, css_ast.Container_Anchored_Query{
			span         = end_span(p, start),
			feature_span = feat_span,
			feature      = feat,
			values       = vals,
		}, .Container_Anchored_Query)
	}

	// Forward-compatible general-enclosed function inside `@container`.
	advance(p) // consume `fn(`
	vals := parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
	_ = expect(p, .R_Paren)
	return alloc_node(p, css_ast.Container_Size_Query{
		span         = end_span(p, start),
		feature_span = fn_name_span,
		feature      = fn_name,
		values       = vals,
	}, .Container_Size_Query)
}

@(private = "file", require_results)
_extract_size_feature :: proc "contextless" (
	p: ^Parser,
	vals: []css_ast.Component_Value,
) -> (
	string,
	sp.Span,
) {
	for v in vals {
		if v.kind == .Ident || v.kind == .Dashed_Ident {
			return component_value_ident_text(p, v), v.span
		}
	}
	return "", sp.SPAN_NONE
}

@(private = "file", require_results)
_extract_leading_feature :: proc "contextless" (
	p: ^Parser,
	vals: []css_ast.Component_Value,
) -> (
	string,
	sp.Span,
) {
	if len(vals) == 0 {
		return "", sp.SPAN_NONE
	}
	v := vals[0]
	if v.kind == .Ident || v.kind == .Dashed_Ident {
		txt := component_value_ident_text(p, v)
		if !css_syntax.ascii_ieq(txt, "not") {
			return txt, v.span
		}
	}
	return "", sp.SPAN_NONE
}

// =============================================================================
// `@scope`, `@starting-style`, `@layer`, `@document`
// =============================================================================

// Parse `@scope [(<from_selectors>)]? [to (<to_selectors>)]? { <block-contents> }`.
// Direct declarations inside `@scope { color: red; }` are supported at top level and nested.
@(private, require_results)
parse_scope_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @scope

	prelude_start := p.cur_tok.start
	has_prelude := false
	from_selectors: []css_ast.Complex_Selector
	to_selectors: []css_ast.Complex_Selector

	// Optional `(<scope-start>)`
	if eat(p, .L_Paren) {
		has_prelude = true
		if !at(p, .R_Paren) {
			from_selectors = parse_selector_list(
				p,
				allow_relative = true,
				forgiving = true,
				stop_at_r_paren = true,
			)
		}
		_ = expect(p, .R_Paren)
	}

	// Optional `to (<scope-end>)`
	if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "to") {
		has_prelude = true
		flags += {.Has_To_Limit}
		advance(p) // consume `to`
		if expect(p, .L_Paren) {
			if !at(p, .R_Paren) {
				to_selectors = parse_selector_list(
					p,
					allow_relative = true,
					forgiving = true,
					stop_at_r_paren = true,
				)
			}
			_ = expect(p, .R_Paren)
		}
	}

	// Recover stray prelude tokens before `{`.
	if !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"unexpected_tokens_in_scope_prelude",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
		has_prelude = true
	}

	prelude_span := end_span(p, prelude_start) if has_prelude else sp.SPAN_NONE

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_scope_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = true)

	return alloc_node(p, css_ast.Scope_Rule{
		span           = end_span(p, start),
		flags          = flags,
		prelude_span   = prelude_span,
		block_span     = block_span,
		from_selectors = from_selectors,
		to_selectors   = to_selectors,
		items          = items,
	}, .Scope_Rule)
}

// Parse `@starting-style { <declaration-or-rule-list> }` (prelude must be empty).
@(private, require_results)
parse_starting_style_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @starting-style

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"unexpected_starting_style_prelude",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
		if !at(p, .L_Curly) {
			return recover_bogus_at_rule(p, start, diag_idx)
		}
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)

	return alloc_node(p, css_ast.Starting_Style_Rule{
		span       = end_span(p, start),
		flags      = flags,
		block_span = block_span,
		items      = items,
	}, .Starting_Style_Rule)
}

// Parse `@layer a, b.c;` (Layer_Statement_Rule) vs `@layer [a.b.c] { ... }` (Layer_Block_Rule).
@(private, require_results)
parse_layer_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @layer

	if !p.speculative {
		p.sheet_flags += {.Has_Layers}
	}

	// 1. Anonymous layer block: `@layer { ... }`.
	if at(p, .L_Curly) {
		flags += {.Has_Block, .Anonymous_Layer}
		items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)
		return alloc_node(p, css_ast.Layer_Block_Rule{
			span       = end_span(p, start),
			flags      = flags,
			block_span = block_span,
			items      = items,
		}, .Layer_Block_Rule)
	}

	// 2. Parse one or more comma-separated dotted layer names (`a.b.c`).
	names: Small_Buf(css_ast.Layer_Name, 4) = ---
	small_buf_init(&names)

	for !at_eof(p) && !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) {
		ln, ok := parse_layer_name(p)
		if ok {
			small_buf_push(p, &names, ln)
		} else {
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"expected_layer_name",
				expected = "ident",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			return recover_bogus_at_rule(p, start, diag_idx)
		}

		if eat(p, .Comma) {
			if at(p, .Semicolon) || at(p, .L_Curly) || at(p, .R_Curly) || at_eof(p) {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cur_span(p),
					"trailing_comma_in_layer_statement",
				)
				break
			}
			continue
		}
		break
	}

	// 3. Block form: `@layer name { ... }`.
	if at(p, .L_Curly) {
		if small_buf_len(&names) > 1 {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"layer_block_multiple_names",
			)
		}
		flags += {.Has_Block}
		items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)
		first_name: css_ast.Layer_Name
		if small_buf_len(&names) > 0 {
			first_name = small_buf_slice(&names)[0]
		} else {
			flags += {.Anonymous_Layer}
		}
		return alloc_node(p, css_ast.Layer_Block_Rule{
			span       = end_span(p, start),
			flags      = flags,
			block_span = block_span,
			name       = first_name,
			items      = items,
		}, .Layer_Block_Rule)
	}

	// 4. Statement form: `@layer a, b.c;`.
	if small_buf_len(&names) == 0 {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_layer_name",
			expected = "ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_layer_semicolon_or_block",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	return alloc_node(p, css_ast.Layer_Statement_Rule{
		span  = end_span(p, start),
		flags = flags,
		names = small_buf_finish(p, &names),
	}, .Layer_Statement_Rule)
}

// Parse `@document` / `@-moz-document <url-match-fn-list> { <items> }`.
@(private, require_results)
parse_document_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	at_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @document / @-moz-document

	prelude := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)
	prelude_span := component_values_span(prelude)

	if len(prelude) == 0 {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_document_matcher",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	} else {
		_validate_document_prelude(p, prelude)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_document_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)

	return alloc_node(p, css_ast.Document_Rule{
		span         = end_span(p, start),
		at_kind      = at_kind,
		flags        = flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		prelude      = prelude,
		items        = items,
	}, .Document_Rule)
}

@(private = "file", require_results)
_cv_is_query_operator :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Delim {
		return false
	}
	tk := css_syntax.Token_Kind(cv.aux)
	return tk == .Colon || css_syntax.kind_is_comparison_op(tk)
}

@(private = "file")
_validate_document_prelude :: proc(p: ^Parser, prelude: []css_ast.Component_Value) {
	expect_matcher := true
	for cv in prelude {
		if expect_matcher {
			valid := false
			if cv.kind == .Url {
				valid = true
			} else if cv.kind == .Function && cv.payload.func != nil {
				fn_name := cv.payload.func.name
				valid =
					css_syntax.ascii_ieq(fn_name, "url") ||
					css_syntax.ascii_ieq(fn_name, "url-prefix") ||
					css_syntax.ascii_ieq(fn_name, "domain") ||
					css_syntax.ascii_ieq(fn_name, "media-document") ||
					css_syntax.ascii_ieq(fn_name, "regexp")
			}
			if !valid {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cv.span,
					"invalid_document_matcher",
				)
				return
			}
			expect_matcher = false
		} else {
			if cv.kind != .Delim || css_syntax.Token_Kind(cv.aux) != .Comma {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cv.span,
					"expected_document_matcher_comma",
				)
				return
			}
			expect_matcher = true
		}
	}
	if expect_matcher {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			prelude[len(prelude) - 1].span,
			"trailing_comma_in_document_rule",
		)
	}
}
