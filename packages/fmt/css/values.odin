#+vet explicit-allocators
package fmt_css

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"
import ir "mimir_fmt:ir"

@(private = "package")
Value_Emit_Mode :: enum u8 {
	Normal      = 0,
	Custom_Prop = 1,
	Math_Fn     = 2,
	Query       = 3,
}

@(private = "package", require_results)
has_top_level_comma :: proc "contextless" (values: []css_ast.Component_Value) -> bool {
	for cv in values {
		if _cv_is_comma(cv) {
			return true
		}
	}
	return false
}

// Emits a `@media` / `@supports` / `@container` component-value prelude with clean Wadler-Lindig
// break points after top-level `,` and before top-level `and` / `or` keywords.
@(private = "package")
emit_query_prelude :: proc(f: ^Formatter, values: []css_ast.Component_Value) {
	if len(values) == 0 {
		return
	}

	for i in 0 ..< len(values) {
		cv := &values[i]
		if i > 0 {
			prev := &values[i - 1]
			next: ^css_ast.Component_Value = &values[i + 1] if i + 1 < len(values) else nil
			_emit_query_separator(f, prev, cv, next)
		} else {
			_, _ = emit_inline_comments_before(f, cv.span.start, space_before = false, space_after = true)
		}
		_emit_single_value(f, cv, .Query)
	}
}

// Emits a `[]css_ast.Component_Value` list according to `mode` and optional comma wrapping.
@(private = "package")
emit_component_values :: proc(
	f: ^Formatter,
	values: []css_ast.Component_Value,
	mode: Value_Emit_Mode,
	wrap_commas: bool,
) {
	if len(values) == 0 {
		return
	}

	for i in 0 ..< len(values) {
		cv := &values[i]
		if i > 0 {
			prev := &values[i - 1]
			next: ^css_ast.Component_Value = &values[i + 1] if i + 1 < len(values) else nil
			prev_prev: ^css_ast.Component_Value = &values[i - 2] if i >= 2 else nil
			_emit_value_separator(f, prev_prev, prev, cv, next, mode, wrap_commas)
		} else {
			_, _ = emit_inline_comments_before(f, cv.span.start, space_before = false, space_after = true)
		}
		_emit_single_value(f, cv, mode)
	}
}

// =============================================================================
// Structured `@supports` & `@container` Condition Emitters
// =============================================================================

@(private = "package")
emit_supports_condition :: proc(f: ^Formatter, cond: css_ast.Supports_Condition, bare_decl: bool) {
	if cond == nil {
		return
	}

	switch c in cond {
	case ^css_ast.Supports_Not:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		ir.doc_text(&f.b, "not ")
		inner_span := css_ast.supports_condition_span(c.inner)
		if sp.is_valid(inner_span) {
			_, _ = emit_inline_comments_before(f, inner_span.start, space_before = false, space_after = true)
		}
		need_parens := _supports_needs_parens_in_not(c.inner)
		if need_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_supports_condition(f, c.inner, bare_decl = false)
		if need_parens {
			ir.doc_text(&f.b, ")")
		}

	case ^css_ast.Supports_Binary:
		if c == nil {
			return
		}
		left_parens := _supports_left_needs_parens(c.left, c.op)
		if left_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_supports_condition(f, c.left, bare_decl = false)
		if left_parens {
			ir.doc_text(&f.b, ")")
		}

		left_span := css_ast.supports_condition_span(c.left)
		right_span := css_ast.supports_condition_span(c.right)
		op_kw := "and" if c.op == .And else "or"
		op_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], left_span.end, right_span.start, op_kw)
		_, op_nl := emit_inline_comments_before(f, op_pos, space_before = true, space_after = false)
		if !op_nl {
			ir.doc_line(&f.b)
		}
		ir.doc_text(&f.b, op_kw)
		ir.doc_space(&f.b)
		_, _ = emit_inline_comments_before(f, right_span.start, space_before = false, space_after = true)

		right_parens := _supports_right_needs_parens(c.right)
		if right_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_supports_condition(f, c.right, bare_decl = false)
		if right_parens {
			ir.doc_text(&f.b, ")")
		}

	case ^css_ast.Supports_Decl:
		if c == nil || c.decl == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		if !bare_decl {
			ir.doc_text(&f.b, "(")
		}
		emit_declaration(f, c.decl, with_semicolon = false)
		if !bare_decl {
			close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
			_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ")")
		}

	case ^css_ast.Supports_Feature_Test:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
		if len(c.name) > 0 && sp.is_valid(c.name_span) {
			ir.doc_text(&f.b, slice_span(f.src, c.name_span))
			ir.doc_text(&f.b, "(")
			if c.kind == .Selector && c.selector != nil {
				emit_complex_selector(f, c.selector)
			}
			if len(c.values) > 0 {
				emit_component_values(f, c.values, .Query, wrap_commas = false)
			}
			_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ")")
		} else {
			ir.doc_text(&f.b, "(")
			if len(c.values) > 0 {
				emit_component_values(f, c.values, .Query, wrap_commas = false)
			}
			_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ")")
		}
	}
}

@(private = "package")
emit_container_condition :: proc(f: ^Formatter, cond: css_ast.Container_Condition) {
	if cond == nil {
		return
	}

	switch c in cond {
	case ^css_ast.Container_Not:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		ir.doc_text(&f.b, "not ")
		inner_span := css_ast.container_condition_span(c.inner)
		if sp.is_valid(inner_span) {
			_, _ = emit_inline_comments_before(f, inner_span.start, space_before = false, space_after = true)
		}
		need_parens := _container_needs_parens_in_not(c.inner)
		if need_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_container_condition(f, c.inner)
		if need_parens {
			ir.doc_text(&f.b, ")")
		}

	case ^css_ast.Container_Binary:
		if c == nil {
			return
		}
		left_parens := _container_left_needs_parens(c.left, c.op)
		if left_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_container_condition(f, c.left)
		if left_parens {
			ir.doc_text(&f.b, ")")
		}

		left_span := css_ast.container_condition_span(c.left)
		right_span := css_ast.container_condition_span(c.right)
		op_kw := "and" if c.op == .And else "or"
		op_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], left_span.end, right_span.start, op_kw)
		_, op_nl := emit_inline_comments_before(f, op_pos, space_before = true, space_after = false)
		if !op_nl {
			ir.doc_line(&f.b)
		}
		ir.doc_text(&f.b, op_kw)
		ir.doc_space(&f.b)
		_, _ = emit_inline_comments_before(f, right_span.start, space_before = false, space_after = true)

		right_parens := _container_right_needs_parens(c.right)
		if right_parens {
			ir.doc_text(&f.b, "(")
		}
		emit_container_condition(f, c.right)
		if right_parens {
			ir.doc_text(&f.b, ")")
		}

	case ^css_ast.Container_Size_Query:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
		raw := slice_span(f.src, c.span)
		if len(raw) > 0 && raw[0] != '(' && len(c.feature) > 0 && sp.is_valid(c.feature_span) {
			ir.doc_text(&f.b, slice_span(f.src, c.feature_span))
			ir.doc_text(&f.b, "(")
		} else {
			ir.doc_text(&f.b, "(")
		}
		if len(c.values) > 0 {
			emit_component_values(f, c.values, .Query, wrap_commas = false)
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")

	case ^css_ast.Container_Style_Query:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
		ir.doc_text(&f.b, "style(")
		if c.kind == .Decl && c.decl != nil {
			emit_declaration(f, c.decl, with_semicolon = false)
		} else if len(c.values) > 0 {
			emit_component_values(f, c.values, .Query, wrap_commas = false)
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")

	case ^css_ast.Container_Scroll_State_Query:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
		ir.doc_text(&f.b, "scroll-state(")
		if len(c.values) > 0 {
			emit_component_values(f, c.values, .Query, wrap_commas = false)
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")

	case ^css_ast.Container_Anchored_Query:
		if c == nil {
			return
		}
		_, _ = emit_inline_comments_before(f, c.span.start, space_before = false, space_after = true)
		close_pos := c.span.end - 1 if c.span.end > c.span.start else c.span.end
		ir.doc_text(&f.b, "anchored(")
		if len(c.values) > 0 {
			emit_component_values(f, c.values, .Query, wrap_commas = false)
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")
	}
}

// =============================================================================
// Single Component_Value & Separator Helpers
// =============================================================================

@(private = "file")
_emit_single_value :: proc(f: ^Formatter, cv: ^css_ast.Component_Value, mode: Value_Emit_Mode) {
	if f.b.oom_hit || cv == nil {
		return
	}

	switch cv.kind {
	case .Bogus,
	     .Ident,
	     .Dashed_Ident,
	     .Number,
	     .Percentage,
	     .Dimension,
	     .Hash,
	     .Url,
	     .Unicode_Range,
	     .Delim,
	     .At_Keyword:
		ir.doc_text(&f.b, slice_span(f.src, cv.span))

	case .String:
		raw := slice_span(f.src, cv.span)
		if mode == .Custom_Prop {
			ir.doc_text(&f.b, raw)
		} else {
			emit_css_string(f, raw)
		}

	case .Function:
		if cv.payload.func != nil {
			_emit_function_value(f, cv.payload.func, mode)
		}

	case .Simple_Block:
		if cv.payload.block != nil {
			_emit_simple_block_value(f, cv.payload.block, mode)
		}

	case .If_Function:
		if cv.payload.if_fn != nil {
			_emit_if_function_value(f, cv.payload.if_fn, mode)
		}

	case .Attr_Function:
		if cv.payload.attr_fn != nil {
			_emit_attr_function_value(f, cv.payload.attr_fn, mode)
		}
	}
}

@(private = "file")
_emit_function_value :: proc(f: ^Formatter, fn: ^css_ast.Function_Value, parent_mode: Value_Emit_Mode) {
	ir.doc_text(&f.b, slice_span(f.src, fn.name_span))
	ir.doc_text(&f.b, "(")

	close_pos := fn.span.end - 1 if fn.span.end > fn.span.start else fn.span.end
	if len(fn.args) == 0 {
		_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
		ir.doc_text(&f.b, ")")
		return
	}

	inner_mode := Value_Emit_Mode.Normal
	if parent_mode == .Custom_Prop {
		inner_mode = .Custom_Prop
	} else if _is_math_function_name(fn.name) {
		inner_mode = .Math_Fn
	} else if parent_mode == .Query {
		inner_mode = .Query
	}

	is_url := css_syntax.ascii_ieq(fn.name, "url")
	wrap_args := !is_url && inner_mode != .Custom_Prop && has_top_level_comma(fn.args) && !_ends_with_comma(fn.args)

	if wrap_args {
		g := ir.doc_group_begin(&f.b)
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)
		emit_component_values(f, fn.args, inner_mode, wrap_commas = true)
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
		ir.doc_text(&f.b, ")")
		ir.doc_group_end(&f.b, g)
		return
	}

	emit_component_values(f, fn.args, inner_mode, wrap_commas = false)
	had_tail_c, _ := emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
	// Preserve CSS space-toggle fallback `var(--x, )` (distinct from empty fallback `var(--x,)`).
	if !had_tail_c && _ends_with_comma(fn.args) {
		after_comma := slice_range(f.src, fn.args[len(fn.args) - 1].span.end, close_pos)
		if _has_ws_byte(after_comma) {
			ir.doc_space(&f.b)
		}
	}
	ir.doc_text(&f.b, ")")
}

@(private = "file")
_emit_simple_block_value :: proc(f: ^Formatter, blk: ^css_ast.Simple_Block_Value, mode: Value_Emit_Mode) {
	open_tok, close_tok: string
	switch blk.delim {
	case .None, .Paren:
		open_tok = "("
		close_tok = ")"
	case .Brack:
		open_tok = "["
		close_tok = "]"
	case .Curly:
		open_tok = "{"
		close_tok = "}"
	}

	ir.doc_text(&f.b, open_tok)
	close_pos := blk.span.end - 1 if blk.span.end > blk.span.start else blk.span.end

	if len(blk.values) > 0 {
		if mode == .Custom_Prop && blk.delim == .Curly && (.Preceding_Whitespace in blk.values[0].flags) {
			ir.doc_space(&f.b)
		}
		emit_component_values(f, blk.values, mode, wrap_commas = false)
		if mode == .Custom_Prop && blk.delim == .Curly {
			tail := slice_range(f.src, blk.values[len(blk.values) - 1].span.end, close_pos)
			if len(tail) > 0 && (tail[0] == ' ' || tail[0] == '\t' || tail[0] == '\n' || tail[0] == '\r') {
				ir.doc_space(&f.b)
			}
		}
	}

	_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
	ir.doc_text(&f.b, close_tok)
}

@(private = "file")
_emit_if_function_value :: proc(f: ^Formatter, if_fn: ^css_ast.If_Function_Value, mode: Value_Emit_Mode) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "if(")
	close_pos := if_fn.span.end - 1 if if_fn.span.end > if_fn.span.start else if_fn.span.end

	if len(if_fn.branches) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)
		for i in 0 ..< len(if_fn.branches) {
			br := &if_fn.branches[i]
			if i > 0 {
				ir.doc_text(&f.b, ";")
				ir.doc_line(&f.b)
			}
			if len(br.test_values) > 0 {
				_, _ = emit_inline_comments_before(f, br.test_values[0].span.start, space_before = false, space_after = true)
				emit_component_values(f, br.test_values, .Query, wrap_commas = false)
				colon_limit := br.result_values[0].span.start if len(br.result_values) > 0 else close_pos
				colon_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], br.test_values[len(br.test_values) - 1].span.end, colon_limit, ':')
				_, _ = emit_inline_comments_before(f, colon_pos, space_before = true, space_after = false)
			}
			ir.doc_text(&f.b, ":")
			if len(br.result_values) > 0 {
				_, r_nl := emit_inline_comments_before(f, br.result_values[0].span.start, space_before = true, space_after = false)
				if !r_nl {
					ir.doc_space(&f.b)
				}
				res_mode := Value_Emit_Mode.Custom_Prop if mode == .Custom_Prop else Value_Emit_Mode.Normal
				emit_component_values(f, br.result_values, res_mode, wrap_commas = false)
			}
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
	} else {
		_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
	}

	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_attr_function_value :: proc(f: ^Formatter, af: ^css_ast.Attr_Function_Value, mode: Value_Emit_Mode) {
	ir.doc_text(&f.b, "attr(")
	close_pos := af.span.end - 1 if af.span.end > af.span.start else af.span.end

	if sp.is_valid(af.ns_span) {
		_, _ = emit_inline_comments_before(f, af.ns_span.start, space_before = false, space_after = false)
		raw_ns := slice_span(f.src, af.ns_span)
		if raw_ns == "|" {
			ir.doc_text(&f.b, "|")
		} else {
			ir.doc_text(&f.b, raw_ns)
			ir.doc_text(&f.b, "|")
		}
	}

	if sp.is_valid(af.name_span) {
		_, _ = emit_inline_comments_before(f, af.name_span.start, space_before = false, space_after = false)
		ir.doc_text(&f.b, slice_span(f.src, af.name_span))
	}

	after_name := af.name_span.end if sp.is_valid(af.name_span) else af.span.start + 5
	if af.type_kind == .Type_Syntax {
		type_limit := af.type_values[0].span.start if len(af.type_values) > 0 else close_pos
		type_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], after_name, type_limit, "type")
		_, t_nl := emit_inline_comments_before(f, type_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, "type(" if t_nl else " type(")
		if len(af.type_values) > 0 {
			emit_component_values(f, af.type_values, .Normal, wrap_commas = false)
		}
		rparen_limit := af.fallback[0].span.start if len(af.fallback) > 0 else close_pos
		rparen_start := af.type_values[len(af.type_values) - 1].span.end if len(af.type_values) > 0 else type_pos
		rparen_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], rparen_start, rparen_limit, ')')
		_, _ = emit_inline_comments_before(f, rparen_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ")")
		after_name = rparen_pos + 1
	} else if len(af.type_values) > 0 {
		_, t_nl := emit_inline_comments_before(f, af.type_values[0].span.start, space_before = true, space_after = false)
		if !t_nl {
			ir.doc_space(&f.b)
		}
		emit_component_values(f, af.type_values, .Normal, wrap_commas = false)
		after_name = af.type_values[len(af.type_values) - 1].span.end
	}

	if len(af.fallback) > 0 {
		comma_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], after_name, af.fallback[0].span.start, ',')
		_, _ = emit_inline_comments_before(f, comma_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ",")
		_, fb_nl := emit_inline_comments_before(f, af.fallback[0].span.start, space_before = true, space_after = false)
		if !fb_nl {
			ir.doc_space(&f.b)
		}
		fb_mode := Value_Emit_Mode.Custom_Prop if mode == .Custom_Prop else Value_Emit_Mode.Normal
		emit_component_values(f, af.fallback, fb_mode, wrap_commas = false)
	}

	_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
	ir.doc_text(&f.b, ")")
}

// =============================================================================
// Spacing Rules Between Adjacent Component Values
// =============================================================================

@(private = "file")
_emit_query_separator :: proc(
	f: ^Formatter,
	prev: ^css_ast.Component_Value,
	cur: ^css_ast.Component_Value,
	next: ^css_ast.Component_Value,
) {
	if _cv_is_comma(cur^) {
		_, _ = emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
		return
	}
	if _cv_is_comma(prev^) {
		_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_line(&f.b)
		}
		return
	}

	// Break cleanly before top-level `and` / `or` combinators in long `@media` queries.
	if cur.kind == .Ident && (.Preceding_Whitespace in cur.flags) {
		raw := slice_span(f.src, cur.span)
		if css_syntax.ascii_ieq(raw, "and") || css_syntax.ascii_ieq(raw, "or") {
			_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
			if !ended_nl {
				ir.doc_line(&f.b)
			}
			return
		}
	}

	_emit_value_separator(f, nil, prev, cur, next, .Query, wrap_commas = false)
}

@(private = "file")
_emit_value_separator :: proc(
	f: ^Formatter,
	prev_prev: ^css_ast.Component_Value,
	prev: ^css_ast.Component_Value,
	cur: ^css_ast.Component_Value,
	next: ^css_ast.Component_Value,
	mode: Value_Emit_Mode,
	wrap_commas: bool,
) {
	// 1. Custom property mode: faithfully respect original `.Preceding_Whitespace`.
	if mode == .Custom_Prop {
		had_ws := .Preceding_Whitespace in cur.flags
		had_c, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = had_ws, space_after = false)
		if had_c {
			if had_ws && !ended_nl {
				ir.doc_space(&f.b)
			}
			return
		}
		if had_ws {
			ir.doc_space(&f.b)
		}
		return
	}

	// 2. Comma handling (shared across Normal, Math_Fn, Query).
	if _cv_is_comma(cur^) {
		_, _ = emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
		return
	}
	if _cv_is_comma(prev^) {
		_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
		if !ended_nl {
			if wrap_commas {
				ir.doc_line(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}
		return
	}

	// 3. Math function operator spacing (`calc(100% - 2rem)`, `calc(2 * 1rem)`).
	if mode == .Math_Fn {
		cur_is_bin_op := _is_math_binary_op(cur^, prev^)
		prev_is_bin_op := _is_math_binary_op(prev^, prev_prev^ if prev_prev != nil else css_ast.Component_Value{})
		// If prev is index 0, prev_prev is nil and prev cannot be binary (except unary +/-).
		if prev_prev == nil && (_cv_is_plus_or_minus(prev^)) {
			prev_is_bin_op = false
		}
		if cur_is_bin_op || prev_is_bin_op {
			_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
			if !ended_nl {
				ir.doc_space(&f.b)
			}
			return
		}
	}

	// 4. Query mode (`(min-width: 768px)`, `(width >= 400px)`, `(aspect-ratio: 16 / 9)`).
	if mode == .Query {
		if _cv_is_colon(cur^) {
			_, _ = emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
			return
		}
		if _cv_is_colon(prev^) {
			_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
			if !ended_nl {
				ir.doc_space(&f.b)
			}
			return
		}
		if _cv_is_comparison_op(cur^) || _cv_is_comparison_op(prev^) {
			_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = true, space_after = false)
			if !ended_nl {
				ir.doc_space(&f.b)
			}
			return
		}
	}

	// 5. Slash `/` spacing: keep tight `16px/1.5` when neither side had whitespace, normalize to ` / ` otherwise.
	if _cv_is_slash(cur^) {
		want_space := (.Preceding_Whitespace in cur.flags) || (next != nil && (.Preceding_Whitespace in next.flags))
		_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = want_space, space_after = false)
		if want_space && !ended_nl {
			ir.doc_space(&f.b)
		}
		return
	}
	if _cv_is_slash(prev^) {
		want_space := (.Preceding_Whitespace in prev.flags) || (.Preceding_Whitespace in cur.flags)
		_, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = want_space, space_after = false)
		if want_space && !ended_nl {
			ir.doc_space(&f.b)
		}
		return
	}

	// 6. General tokens: emit single space iff original token had `.Preceding_Whitespace`.
	had_ws := .Preceding_Whitespace in cur.flags
	had_c, ended_nl := emit_inline_comments_before(f, cur.span.start, space_before = had_ws, space_after = false)
	if had_c {
		if had_ws && !ended_nl {
			ir.doc_space(&f.b)
		}
		return
	}
	if had_ws {
		ir.doc_space(&f.b)
	}
}

// =============================================================================
// Condition Parenthesization & Classification Helpers
// =============================================================================

@(private = "file", require_results)
_supports_needs_parens_in_not :: proc "contextless" (inner: css_ast.Supports_Condition) -> bool {
	#partial switch _ in inner {
	case ^css_ast.Supports_Not, ^css_ast.Supports_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_supports_left_needs_parens :: proc "contextless" (left: css_ast.Supports_Condition, parent_op: css_ast.Logical_Op) -> bool {
	#partial switch v in left {
	case ^css_ast.Supports_Not:
		return true
	case ^css_ast.Supports_Binary:
		return v != nil && v.op != parent_op
	}
	return false
}

@(private = "file", require_results)
_supports_right_needs_parens :: proc "contextless" (right: css_ast.Supports_Condition) -> bool {
	#partial switch _ in right {
	case ^css_ast.Supports_Not, ^css_ast.Supports_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_container_needs_parens_in_not :: proc "contextless" (inner: css_ast.Container_Condition) -> bool {
	#partial switch _ in inner {
	case ^css_ast.Container_Not, ^css_ast.Container_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_container_left_needs_parens :: proc "contextless" (left: css_ast.Container_Condition, parent_op: css_ast.Logical_Op) -> bool {
	#partial switch v in left {
	case ^css_ast.Container_Not:
		return true
	case ^css_ast.Container_Binary:
		return v != nil && v.op != parent_op
	}
	return false
}

@(private = "file", require_results)
_container_right_needs_parens :: proc "contextless" (right: css_ast.Container_Condition) -> bool {
	#partial switch _ in right {
	case ^css_ast.Container_Not, ^css_ast.Container_Binary:
		return true
	}
	return false
}

@(private = "file", require_results)
_cv_is_comma :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Delim && css_syntax.Token_Kind(cv.aux) == .Comma
}

@(private = "file", require_results)
_cv_is_colon :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Delim && css_syntax.Token_Kind(cv.aux) == .Colon
}

@(private = "file", require_results)
_cv_is_slash :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Delim && (css_syntax.Token_Kind(cv.aux) == .Slash || cv.delim == '/')
}

@(private = "file", require_results)
_cv_is_plus_or_minus :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Delim {
		return false
	}
	tk := css_syntax.Token_Kind(cv.aux)
	return tk == .Plus || tk == .Minus || cv.delim == '+' || cv.delim == '-'
}

@(private = "file", require_results)
_cv_is_math_op :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Delim {
		return false
	}
	tk := css_syntax.Token_Kind(cv.aux)
	return tk == .Plus || tk == .Minus || tk == .Star || tk == .Slash ||
		cv.delim == '+' || cv.delim == '-' || cv.delim == '*' || cv.delim == '/'
}

@(private = "file", require_results)
_is_math_binary_op :: #force_inline proc "contextless" (cv: css_ast.Component_Value, prev: css_ast.Component_Value) -> bool {
	if !_cv_is_math_op(cv) {
		return false
	}
	if prev.kind == .Bogus || _cv_is_comma(prev) || _cv_is_math_op(prev) {
		return false
	}
	return true
}

@(private = "file", require_results)
_cv_is_comparison_op :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Delim {
		return false
	}
	return css_syntax.kind_is_comparison_op(css_syntax.Token_Kind(cv.aux))
}

@(private = "file", require_results)
_ends_with_comma :: #force_inline proc "contextless" (values: []css_ast.Component_Value) -> bool {
	if len(values) == 0 {
		return false
	}
	return _cv_is_comma(values[len(values) - 1])
}

@(private = "file", require_results)
_has_ws_byte :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		c := bytes[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
find_keyword_outside_comments :: proc "contextless" (
	src: string,
	comments: []css_ast.Comment,
	start_off: u32,
	end_off: u32,
	kw: string,
) -> u32 #no_bounds_check {
	n := u32(len(src))
	pos := min(start_off, n)
	limit := min(end_off, n)
	kw_len := u32(len(kw))
	if kw_len == 0 || pos + kw_len > limit {
		return limit
	}
	ci := 0
	for pos + kw_len <= limit {
		for ci < len(comments) && comments[ci].span.end <= pos {
			ci += 1
		}
		if ci < len(comments) && comments[ci].span.start <= pos {
			pos = min(comments[ci].span.end, limit)
			continue
		}
		if css_syntax.ascii_ieq(src[pos:pos + kw_len], kw) {
			return pos
		}
		pos += 1
	}
	return limit
}

@(private = "file", require_results)
_is_math_function_name :: proc "contextless" (name: string) -> bool {
	if len(name) < 3 || len(name) > 9 {
		return false
	}
	switch name[0] | 0x20 {
	case 'a':
		return css_syntax.ascii_ieq(name, "abs") ||
			css_syntax.ascii_ieq(name, "acos") ||
			css_syntax.ascii_ieq(name, "asin") ||
			css_syntax.ascii_ieq(name, "atan") ||
			css_syntax.ascii_ieq(name, "atan2")
	case 'c':
		return css_syntax.ascii_ieq(name, "calc") ||
			css_syntax.ascii_ieq(name, "clamp") ||
			css_syntax.ascii_ieq(name, "cos") ||
			css_syntax.ascii_ieq(name, "calc-size")
	case 'e':
		return css_syntax.ascii_ieq(name, "exp")
	case 'h':
		return css_syntax.ascii_ieq(name, "hypot")
	case 'l':
		return css_syntax.ascii_ieq(name, "log")
	case 'm':
		return css_syntax.ascii_ieq(name, "min") ||
			css_syntax.ascii_ieq(name, "max") ||
			css_syntax.ascii_ieq(name, "mod")
	case 'p':
		return css_syntax.ascii_ieq(name, "pow") ||
			css_syntax.ascii_ieq(name, "progress")
	case 'r':
		return css_syntax.ascii_ieq(name, "round") ||
			css_syntax.ascii_ieq(name, "rem")
	case 's':
		return css_syntax.ascii_ieq(name, "sin") ||
			css_syntax.ascii_ieq(name, "sqrt") ||
			css_syntax.ascii_ieq(name, "sign")
	case 't':
		return css_syntax.ascii_ieq(name, "tan")
	}
	return false
}
