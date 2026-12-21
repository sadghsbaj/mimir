#+vet explicit-allocators
package fmt_js

import "mimir:ast"
import sp "mimir:span"
import "mimir:syntax"
import ir "mimir_fmt:ir"

// =============================================================================
// Public-Package Expression Entrypoints
// =============================================================================

@(private = "package")
_emit_expr :: proc "contextless" (f: ^Formatter, expr: ast.Expr) {
	if expr == nil || f.b.oom_hit {
		return
	}
	_emit_child_expr(f, expr, wrap_parens = false)
}

// Emits an expression in a context where Sequence_Expr (`a, b`) must be parenthesized
// (e.g. variable initializer, call argument, array element, property value, default value).
@(private = "package")
_emit_expr_allow_assign :: proc "contextless" (f: ^Formatter, expr: ast.Expr) {
	if expr == nil || f.b.oom_hit {
		return
	}
	inner := _unwrap_parens_peek(expr)
	_, is_seq := inner.(^ast.Sequence_Expr)
	_emit_child_expr(f, expr, wrap_parens = is_seq)
}

// Pure peek through nested Paren_Expr wrappers (no side effects).
@(private = "package", require_results)
_unwrap_parens_peek :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for {
		p, is_p := cur.(^ast.Paren_Expr)
		if !is_p || p == nil {
			return cur
		}
		cur = p.expression
	}
}

// Emits outer leading comments of any Paren_Expr wrapper, optionally wraps in `(...)`,
// emits interior comments + inner expression, and emits outer trailing comments.
@(private = "package")
_emit_child_expr :: proc "contextless" (f: ^Formatter, expr: ast.Expr, wrap_parens: bool) {
	if expr == nil || f.b.oom_hit {
		return
	}

	if p, is_p := expr.(^ast.Paren_Expr); is_p && p != nil {
		// Emit leading comments attached outside the outermost `(`.
		_ = _emit_leading_comments(f, rawptr(p), p.span.start)

		inner_span := ast.expr_span(p.expression)
		if wrap_parens {
			has_inner_c := _has_unemitted_comment_in_range(f, p.span.start + 1, inner_span.start) ||
				_has_unemitted_comment_in_range(f, inner_span.end, p.span.end - 1)
			if has_inner_c {
				g := ir.doc_group_begin(&f.b)
				ir.doc_text(&f.b, "(")
				ind := ir.doc_indent_begin(&f.b)
				ir.doc_softline(&f.b)
				_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
				_emit_child_expr(f, p.expression, wrap_parens = false)
				_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
				ir.doc_indent_end(&f.b, ind)
				ir.doc_softline(&f.b)
				ir.doc_text(&f.b, ")")
				ir.doc_group_end(&f.b, g)
			} else {
				ir.doc_text(&f.b, "(")
				_emit_child_expr(f, p.expression, wrap_parens = false)
				ir.doc_text(&f.b, ")")
			}
		} else {
			_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
			_emit_child_expr(f, p.expression, wrap_parens = false)
			_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
		}

		_ = _emit_trailing_comments(f, rawptr(p))
		return
	}

	if wrap_parens {
		ir.doc_text(&f.b, "(")
		_emit_expr_node(f, expr)
		ir.doc_text(&f.b, ")")
	} else {
		_emit_expr_node(f, expr)
	}
}

// =============================================================================
// Expression Node Dispatch
// =============================================================================

@(private = "file")
_emit_expr_node :: proc "contextless" (f: ^Formatter, expr: ast.Expr) {
	if expr == nil || f.b.oom_hit {
		return
	}

	ptr := ast.expr_rawptr(expr)
	span := ast.expr_span(expr)
	_ = _emit_leading_comments(f, ptr, span.start)

	switch e in expr {
	case ^ast.Invalid_Expr:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, e.span))

	case ^ast.Host_Expr:
		ir.doc_verbatim(&f.b, _slice(f, e.span))

	case ^ast.Boolean_Literal:
		ir.doc_text(&f.b, "true" if e.value else "false")

	case ^ast.Null_Literal:
		ir.doc_text(&f.b, "null")

	case ^ast.Numeric_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		ir.doc_text(&f.b, raw)

	case ^ast.BigInt_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		ir.doc_text(&f.b, raw)

	case ^ast.String_Literal:
		_emit_string_literal(f, e)

	case ^ast.RegExp_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		ir.doc_text(&f.b, raw)

	case ^ast.Ident_Ref:
		ir.doc_text(&f.b, _ident_text(f, e.span, e.name))

	case ^ast.This_Expr:
		ir.doc_text(&f.b, "this")

	case ^ast.Super_Expr:
		ir.doc_text(&f.b, "super")

	case ^ast.Import_Meta:
		ir.doc_text(&f.b, "import.meta")

	case ^ast.New_Target:
		ir.doc_text(&f.b, "new.target")

	case ^ast.Array_Expr:
		_emit_array_expr(f, e)

	case ^ast.Object_Expr:
		_emit_object_expr(f, e)

	case ^ast.Function_Node:
		_emit_function(f, e, is_method = false)

	case ^ast.Arrow_Function_Expr:
		_emit_arrow_function(f, e)

	case ^ast.Class_Node:
		_emit_class(f, e, skip_decorators = false)

	case ^ast.Template_Literal:
		_emit_template_literal(f, e)

	case ^ast.Tagged_Template_Expr:
		_emit_tagged_template(f, e)

	case ^ast.Static_Member_Expr:
		_emit_static_member(f, e)

	case ^ast.Computed_Member_Expr:
		_emit_computed_member(f, e)

	case ^ast.Private_Field_Expr:
		_emit_private_field(f, e)

	case ^ast.Call_Expr:
		_emit_call_expr(f, e)

	case ^ast.New_Expr:
		_emit_new_expr(f, e)

	case ^ast.Update_Expr:
		_emit_update_expr(f, e)

	case ^ast.Unary_Expr:
		_emit_unary_expr(f, e)

	case ^ast.Binary_Expr:
		_emit_binary_expr(f, e)

	case ^ast.Private_In_Expr:
		_emit_private_in_expr(f, e)

	case ^ast.Logical_Expr:
		_emit_logical_expr(f, e)

	case ^ast.Conditional_Expr:
		_emit_conditional_expr(f, e)

	case ^ast.Assignment_Expr:
		_emit_assignment_expr(f, e)

	case ^ast.Sequence_Expr:
		_emit_sequence_expr(f, e)

	case ^ast.Await_Expr:
		_emit_await_expr(f, e)

	case ^ast.Chain_Expr:
		_emit_chain_expr(f, e)

	case ^ast.Paren_Expr:
		_emit_child_expr(f, e.expression, wrap_parens = false)

	case ^ast.Yield_Expr:
		_emit_yield_expr(f, e)

	case ^ast.Import_Expr:
		_emit_import_expr(f, e)

	case ^ast.V8_Intrinsic_Expr:
		ir.doc_text(&f.b, "%")
		if e.name != nil {
			ir.doc_text(&f.b, e.name.name)
		}
		_emit_arguments(f, e.arguments, e.span)

	case ^ast.Ts_As_Expr:
		_emit_ts_as_expr(f, e)

	case ^ast.Ts_Satisfies_Expr:
		_emit_ts_satisfies_expr(f, e)

	case ^ast.Ts_Type_Assertion:
		_emit_ts_type_assertion(f, e)

	case ^ast.Ts_Non_Null_Expr:
		_emit_ts_non_null_expr(f, e)

	case ^ast.Ts_Instantiation_Expr:
		_emit_ts_instantiation_expr(f, e)

	case ^ast.Jsx_Element:
		_emit_jsx_element(f, e)

	case ^ast.Jsx_Fragment:
		_emit_jsx_fragment(f, e)
	}

	_ = _emit_trailing_comments(f, ptr)
}

// =============================================================================
// Array & Object Literals
// =============================================================================

@(private = "file")
_emit_array_expr :: proc "contextless" (f: ^Formatter, arr: ^ast.Array_Expr) {
	if len(arr.elements) == 0 {
		_emit_empty_delimited(f, "[", "]", arr.span)
		return
	}

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "[")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	prev_end := arr.span.start + 1
	last_is_elision := false
	last_is_spread := false

	for elem, i in arr.elements {
		elem_span := ast.array_elem_span(elem)
		if i > 0 {
			ir.doc_text(&f.b, ",")
			next_target := _first_unemitted_start_or(f, prev_end, elem_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_line(&f.b)
			}
		}

		_, _, _ = _emit_comments_in_range(f, prev_end, elem_span.start, .Leading)

		if el, is_el := elem.(^ast.Elision); is_el {
			_ = el
			last_is_elision = true
			last_is_spread = false
		} else if sp_el, is_sp := elem.(^ast.Spread_Element); is_sp && sp_el != nil {
			_ = _emit_leading_comments(f, rawptr(sp_el), sp_el.span.start)
			ir.doc_text(&f.b, "...")
			_emit_expr_allow_assign(f, sp_el.argument)
			_ = _emit_trailing_comments(f, rawptr(sp_el))
			last_is_elision = false
			last_is_spread = true
		} else if ex, ok := ast.array_elem_as_expr(elem); ok {
			_emit_expr_allow_assign(f, ex)
			last_is_elision = false
			last_is_spread = false
		}
		prev_end = elem_span.end
	}

	if last_is_elision {
		// Required trailing elision comma in sparse arrays like `[1, ,]`.
		ir.doc_text(&f.b, ",")
	} else if !last_is_spread {
		_emit_trailing_comma(f, g.id)
	} else if f.opts.trailing_commas == .All {
		// Trailing comma after spread in array literal is valid ES2015.
		_emit_trailing_comma(f, g.id)
	}

	close_pos := arr.span.end - 1 if arr.span.end > arr.span.start else arr.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_object_expr :: proc "contextless" (f: ^Formatter, obj: ^ast.Object_Expr) {
	if len(obj.properties) == 0 {
		_emit_empty_delimited(f, "{", "}", obj.span)
		return
	}

	// Preserve author's multiline intent when the first property starts on a new line.
	first_span := ast.object_property_kind_span(obj.properties[0])
	force_break := _has_newline_between(f.src, f.base_offset, obj.span.start + 1, first_span.start)

	g := ir.doc_hard_group_begin(&f.b) if force_break else ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)

	prev_end := obj.span.start + 1
	for prop, i in obj.properties {
		prop_span := ast.object_property_kind_span(prop)
		prop_ptr := _object_prop_rawptr(prop)

		if i > 0 {
			ir.doc_text(&f.b, ",")
			next_target := _first_unemitted_start_or(f, prev_end, prop_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_line(&f.b)
			}
		}

		ign_r, _, _ := _emit_comments_in_range(f, prev_end, prop_span.start, .Leading)
		ign_l := _emit_leading_comments(f, prop_ptr, prop_span.start)

		if ign_r || ign_l {
			_emit_ignored_node(f, prop_span)
		} else {
			_emit_object_property(f, prop)
		}

		_ = _emit_trailing_comments(f, prop_ptr)
		prev_end = prop_span.end
	}

	_emit_trailing_comma(f, g.id)

	close_pos := obj.span.end - 1 if obj.span.end > obj.span.start else obj.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_object_property :: proc "contextless" (f: ^Formatter, prop: ast.Object_Property_Kind) {
	switch p in prop {
	case ^ast.Object_Property:
		if .Shorthand in p.flags {
			_emit_expr(f, p.value)
			return
		}
		if .Method in p.flags || p.kind == .Get || p.kind == .Set {
			if fn, is_fn := p.value.(^ast.Function_Node); is_fn && fn != nil {
				if .Async in fn.flags {
					ir.doc_text(&f.b, "async ")
				}
				if p.kind == .Get {
					ir.doc_text(&f.b, "get ")
				} else if p.kind == .Set {
					ir.doc_text(&f.b, "set ")
				}
				if .Generator in fn.flags {
					ir.doc_text(&f.b, "*")
				}
				_emit_property_key(f, ast.object_property_key(p), .Computed in p.flags)
				_emit_function(f, fn, is_method = true)
				return
			}
		}
		_emit_property_key(f, ast.object_property_key(p), .Computed in p.flags)
		ir.doc_text(&f.b, ": ")
		_emit_expr_allow_assign(f, p.value)

	case ^ast.Object_Method_Property:
		if p.value != nil && (.Async in p.value.flags) {
			ir.doc_text(&f.b, "async ")
		}
		if p.kind == .Get {
			ir.doc_text(&f.b, "get ")
		} else if p.kind == .Set {
			ir.doc_text(&f.b, "set ")
		}
		if p.value != nil && (.Generator in p.value.flags) {
			ir.doc_text(&f.b, "*")
		}
		_emit_property_key(f, p.key, .Computed in p.flags)
		_emit_function(f, p.value, is_method = true)

	case ^ast.Spread_Element:
		ir.doc_text(&f.b, "...")
		_emit_expr_allow_assign(f, p.argument)
	}
}

@(private = "package")
_emit_property_key :: proc "contextless" (f: ^Formatter, key: ast.Property_Key, computed: bool) {
	if computed {
		ir.doc_text(&f.b, "[")
		if e, ok := ast.property_key_as_expr(key); ok {
			_emit_expr_allow_assign(f, e)
		} else if id, is_id := key.(^ast.Ident_Name); is_id && id != nil {
			ir.doc_text(&f.b, _ident_text(f, id.span, id.name))
		}
		ir.doc_text(&f.b, "]")
		return
	}
	if id, is_id := key.(^ast.Ident_Name); is_id && id != nil {
		_ = _emit_leading_comments(f, rawptr(id), id.span.start, inline_only = true)
		ir.doc_text(&f.b, _ident_text(f, id.span, id.name))
		_ = _emit_trailing_comments(f, rawptr(id))
		return
	}
	if priv, is_priv := key.(^ast.Private_Ident); is_priv && priv != nil {
		ir.doc_text(&f.b, "#")
		ir.doc_text(&f.b, priv.name)
		return
	}
	if e, ok := ast.property_key_as_expr(key); ok {
		_emit_expr(f, e)
	}
}

// =============================================================================
// Arrow Functions
// =============================================================================

@(private = "file")
_emit_arrow_function :: proc "contextless" (f: ^Formatter, fn: ^ast.Arrow_Function_Expr) {
	if .Async in fn.flags {
		ir.doc_text(&f.b, "async ")
	}
	if fn.type_parameters != nil {
		// In TSX, `<T>(x: T) => x` is ambiguous with JSX unless trailing comma is emitted: `<T,>(x: T) => x`.
		force_tsx_comma := f.is_jsx &&
			len(fn.type_parameters.params) == 1 &&
			fn.type_parameters.params[0].constraint == nil &&
			fn.type_parameters.params[0].default_type == nil
		_emit_ts_type_parameter_declaration(f, fn.type_parameters, force_tsx_comma = force_tsx_comma)
	}

	// Opinionated: ALWAYS parenthesize arrow parameters `(x) => ...`.
	_emit_formal_parameters(f, fn.params, nil)

	if fn.return_type != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, fn.return_type)
	}

	// Never insert a newline before `=>` (JS `[no LineTerminator here]` rule).
	ir.doc_text(&f.b, " =>")

	switch body in fn.body {
	case ^ast.Function_Body:
		ir.doc_space(&f.b)
		_emit_function_body(f, body)
	case ast.Expr:
		inner := _unwrap_parens_peek(body)
		_, is_seq := inner.(^ast.Sequence_Expr)
		needs_paren := is_seq || _starts_with_object_brace(inner)

		// Keep concise body clean: inline when flat, indented on break unless object/array/JSX/call.
		if _arrow_body_should_stay_attached(inner) {
			ir.doc_space(&f.b)
			_emit_child_expr(f, body, wrap_parens = needs_paren)
		} else {
			g := ir.doc_group_begin(&f.b)
			ind := ir.doc_indent_begin(&f.b)
			ir.doc_line(&f.b)
			prev_suppress := f.suppress_binary_indent
			f.suppress_binary_indent = !needs_paren && _is_binary_or_logical(inner)
			_emit_child_expr(f, body, wrap_parens = needs_paren)
			f.suppress_binary_indent = prev_suppress
			ir.doc_indent_end(&f.b, ind)
			ir.doc_group_end(&f.b, g)
		}
	}
}

@(private = "file", require_results)
_arrow_body_should_stay_attached :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch _ in e {
	case ^ast.Object_Expr, ^ast.Array_Expr, ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node, ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		return true
	}
	return false
}

// =============================================================================
// Templates, Members, Calls, New, Import()
// =============================================================================

@(private = "package")
_emit_template_literal :: proc "contextless" (f: ^Formatter, tpl: ^ast.Template_Literal) {
	ir.doc_text(&f.b, "`")
	n_q := len(tpl.quasis)
	n_e := len(tpl.expressions)
	for i in 0 ..< n_q {
		_emit_template_quasi(f, tpl.quasis[i].raw)
		if i < n_e {
			expr := tpl.expressions[i]
			expr_span := ast.expr_span(expr)
			interp_start := tpl.quasis[i].span.end
			interp_end := tpl.quasis[i + 1].span.start if i + 1 < n_q else tpl.span.end
			has_line_c := _has_line_comment_in_range(f, interp_start, interp_end)
			if has_line_c {
				g := ir.doc_group_begin(&f.b)
				ir.doc_text(&f.b, "${")
				ind := ir.doc_indent_begin(&f.b)
				_, _, _ = _emit_comments_in_range(f, interp_start, expr_span.start, .Leading)
				_emit_expr(f, expr)
				_, _, _ = _emit_comments_in_range(f, expr_span.end, interp_end, .Trailing)
				ir.doc_indent_end(&f.b, ind)
				ir.doc_softline(&f.b)
				ir.doc_text(&f.b, "}")
				ir.doc_group_end(&f.b, g)
			} else {
				ir.doc_text(&f.b, "${")
				_, _, _ = _emit_comments_in_range(f, interp_start, expr_span.start, .Inline)
				_emit_expr(f, expr)
				_, _, _ = _emit_comments_in_range(f, expr_span.end, interp_end, .Trailing)
				ir.doc_text(&f.b, "}")
			}
		}
	}
	ir.doc_text(&f.b, "`")
}

@(private = "file")
_emit_tagged_template :: proc "contextless" (f: ^Formatter, tt: ^ast.Tagged_Template_Expr) {
	inner_tag := _unwrap_parens_peek(tt.tag)
	needs_paren := _expr_prec(inner_tag) < .Call || _is_chain_expr(inner_tag) || _is_jsx_expr(inner_tag)
	_emit_child_expr(f, tt.tag, wrap_parens = needs_paren)
	if tt.type_arguments != nil {
		_emit_ts_type_parameter_instantiation(f, tt.type_arguments)
	}
	if tt.quasi != nil {
		_emit_template_literal(f, tt.quasi)
	}
}

@(private = "file")
_emit_static_member :: proc "contextless" (f: ^Formatter, m: ^ast.Static_Member_Expr) {
	inner_obj := _unwrap_parens_peek(m.object)
	needs_paren := _member_object_needs_parens(inner_obj, m.optional, is_static_dot = true, f = f)
	_emit_child_expr(f, m.object, wrap_parens = needs_paren)
	if m.optional {
		ir.doc_text(&f.b, "?.")
	} else {
		ir.doc_text(&f.b, ".")
	}
	_ = _emit_leading_comments(f, rawptr(&m.property), m.property.span.start, inline_only = true)
	ir.doc_text(&f.b, _ident_text(f, m.property.span, m.property.name))
	_ = _emit_trailing_comments(f, rawptr(&m.property))
}

@(private = "file")
_emit_computed_member :: proc "contextless" (f: ^Formatter, m: ^ast.Computed_Member_Expr) {
	inner_obj := _unwrap_parens_peek(m.object)
	needs_paren := _member_object_needs_parens(inner_obj, m.optional, is_static_dot = false, f = f)
	_emit_child_expr(f, m.object, wrap_parens = needs_paren)
	if m.optional {
		ir.doc_text(&f.b, "?.[")
	} else {
		ir.doc_text(&f.b, "[")
	}
	_emit_expr(f, m.expression)
	ir.doc_text(&f.b, "]")
}

@(private = "file")
_emit_private_field :: proc "contextless" (f: ^Formatter, m: ^ast.Private_Field_Expr) {
	inner_obj := _unwrap_parens_peek(m.object)
	needs_paren := _member_object_needs_parens(inner_obj, m.optional, is_static_dot = true, f = f)
	_emit_child_expr(f, m.object, wrap_parens = needs_paren)
	if m.optional {
		ir.doc_text(&f.b, "?.#")
	} else {
		ir.doc_text(&f.b, ".#")
	}
	if m.field != nil {
		ir.doc_text(&f.b, m.field.name)
	}
}

@(private = "file", require_results)
_member_object_needs_parens :: proc "contextless" (
	inner_obj: ast.Expr,
	member_optional: bool,
	is_static_dot: bool,
	f: ^Formatter,
) -> bool {
	if _expr_prec(inner_obj) < .Call {
		return true
	}
	if _is_chain_expr(inner_obj) || _is_jsx_expr(inner_obj) {
		return true
	}
	// `(f<T>)["x"]` and `(f<T>).x` require parens so `<T>` isn't re-parsed as `<` / `>` comparison or syntax error.
	if !member_optional {
		if _, is_inst := inner_obj.(^ast.Ts_Instantiation_Expr); is_inst {
			return true
		}
	}
	// `1.toString()` is a syntax error -> `(1).toString()`.
	if is_static_dot && !member_optional {
		if num, is_num := inner_obj.(^ast.Numeric_Literal); is_num && num != nil {
			raw := num.raw if len(num.raw) > 0 else _slice(f, num.span)
			if _is_plain_decimal_int(raw) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_plain_decimal_int :: proc "contextless" (raw: string) -> bool #no_bounds_check {
	if len(raw) == 0 {
		return false
	}
	bytes := transmute([]u8)raw
	for b in bytes {
		if b == '.' || b == 'e' || b == 'E' || b == 'x' || b == 'X' || b == 'b' || b == 'B' || b == 'o' || b == 'O' {
			return false
		}
	}
	return true
}

@(private = "file")
_emit_call_expr :: proc "contextless" (f: ^Formatter, call: ^ast.Call_Expr) {
	// Detect method-call chains (`a.b().c().d()`) for clean Wadler-Lindig chain wrapping.
	if !call.optional && _is_member_call_chain_head(call) {
		_emit_member_call_chain(f, call)
		return
	}
	_emit_single_call(f, call)
}

@(private = "file")
_emit_single_call :: proc "contextless" (f: ^Formatter, call: ^ast.Call_Expr) {
	inner_callee := _unwrap_parens_peek(call.callee)
	_, is_fn := inner_callee.(^ast.Function_Node)
	_, is_cls := inner_callee.(^ast.Class_Node)
	needs_paren := _expr_prec(inner_callee) < .Call || _is_chain_expr(inner_callee) || is_fn || is_cls || _is_jsx_expr(inner_callee)
	_emit_child_expr(f, call.callee, wrap_parens = needs_paren)
	if call.optional {
		ir.doc_text(&f.b, "?.")
	}
	if call.type_arguments != nil {
		_emit_ts_type_parameter_instantiation(f, call.type_arguments)
	}
	args_span_start := ast.expr_span(call.callee).end
	if call.type_arguments != nil {
		args_span_start = call.type_arguments.span.end
	}
	paren_start := _find_byte_in_range(f, args_span_start, call.span.end, '(')
	_emit_arguments(f, call.arguments, sp.from_bounds(paren_start, call.span.end))
}

@(private = "file", require_results)
_is_member_call_chain_head :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	// Require at least 2 chained `.method()` calls to trigger chain layout.
	m, is_m := call.callee.(^ast.Static_Member_Expr)
	if !is_m || m == nil || m.optional {
		return false
	}
	prev_call, is_pc := m.object.(^ast.Call_Expr)
	if !is_pc || prev_call == nil || prev_call.optional {
		return false
	}
	_, is_pm := prev_call.callee.(^ast.Static_Member_Expr)
	return is_pm
}

@(private = "file")
_emit_member_call_chain :: proc "contextless" (f: ^Formatter, head: ^ast.Call_Expr) {
	// Unwind chain links into a small stack buffer (avoids dynamic allocation for chains <= 32).
	CHAIN_MAX :: 32
	links: [CHAIN_MAX]^ast.Call_Expr = ---
	count := 0
	cur: ast.Expr = head

	for count < CHAIN_MAX {
		c, is_c := cur.(^ast.Call_Expr)
		if !is_c || c == nil || c.optional {
			break
		}
		m, is_m := c.callee.(^ast.Static_Member_Expr)
		if !is_m || m == nil || m.optional {
			break
		}
		// If any link has attached comments on `m` or `&m.property` (or intermediate `c`),
		// fall back to standard recursive emission so comments are never dropped.
		if _node_has_any_unemitted_comments(f, rawptr(m)) ||
		   _node_has_any_unemitted_comments(f, rawptr(&m.property)) ||
		   (count > 0 && _node_has_any_unemitted_comments(f, rawptr(c))) {
			break
		}
		links[count] = c
		count += 1
		cur = m.object
	}

	if count < 2 {
		_emit_single_call(f, head)
		return
	}

	g := ir.doc_group_begin(&f.b)
	inner_root := _unwrap_parens_peek(cur)
	root_needs_paren := _member_object_needs_parens(inner_root, false, true, f)
	_emit_child_expr(f, cur, wrap_parens = root_needs_paren)

	ind := ir.doc_indent_begin(&f.b)
	for i := count - 1; i >= 0; i -= 1 {
		c := links[i]
		m := c.callee.(^ast.Static_Member_Expr)
		ir.doc_softline(&f.b)
		ir.doc_text(&f.b, ".")
		ir.doc_text(&f.b, _ident_text(f, m.property.span, m.property.name))
		if c.type_arguments != nil {
			_emit_ts_type_parameter_instantiation(f, c.type_arguments)
		}
		args_start := m.span.end
		if c.type_arguments != nil {
			args_start = c.type_arguments.span.end
		}
		paren_start := _find_byte_in_range(f, args_start, c.span.end, '(')
		_emit_arguments(f, c.arguments, sp.from_bounds(paren_start, c.span.end))
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_new_expr :: proc "contextless" (f: ^Formatter, n: ^ast.New_Expr) {
	ir.doc_text(&f.b, "new ")
	inner_callee := _unwrap_parens_peek(n.callee)
	needs_paren := _expr_prec(inner_callee) < .Member || _expr_contains_call_or_chain_in_member_spine(inner_callee) || _is_jsx_expr(inner_callee)
	_emit_child_expr(f, n.callee, wrap_parens = needs_paren)
	if n.type_arguments != nil {
		_emit_ts_type_parameter_instantiation(f, n.type_arguments)
	}
	args_start := ast.expr_span(n.callee).end
	if n.type_arguments != nil {
		args_start = n.type_arguments.span.end
	}
	paren_start := _find_byte_in_range(f, args_start, n.span.end, '(')
	if paren_start < n.span.end {
		_emit_arguments(f, n.arguments, sp.from_bounds(paren_start, n.span.end))
	} else {
		// Always emit `()` on `new Foo` -> `new Foo()` so member chaining never changes precedence.
		ir.doc_text(&f.b, "()")
	}
}

@(private = "file")
_emit_arguments :: proc "contextless" (f: ^Formatter, args: []ast.Argument, paren_span: sp.Span) {
	if len(args) == 0 {
		_emit_empty_delimited(f, "(", ")", paren_span)
		return
	}

	close_pos := paren_span.end - 1 if paren_span.end > paren_span.start else paren_span.end

	// Case A: Single-argument hug for block-body arrow, function expr, object literal, or array literal.
	if len(args) == 1 && _can_hug_single_arg(f, args[0], paren_span.start + 1, close_pos) {
		ex, _ := ast.argument_as_expr(args[0])
		ir.doc_text(&f.b, "(")
		_emit_expr_allow_assign(f, ex)
		ir.doc_text(&f.b, ")")
		return
	}

	// Case B: Trailing-callback hug for 2..4 args where all preceding args are simple/short
	// and the last arg is a block-body arrow or function expression.
	if len(args) >= 2 && _can_hug_trailing_callback_args(f, args, paren_span.start + 1, close_pos) {
		ir.doc_text(&f.b, "(")
		for arg, i in args {
			if i > 0 {
				ir.doc_text(&f.b, ", ")
			}
			if ex, ok := ast.argument_as_expr(arg); ok {
				_emit_expr_allow_assign(f, ex)
			}
		}
		ir.doc_text(&f.b, ")")
		return
	}

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "(")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	prev_end := paren_span.start + 1
	for arg, i in args {
		arg_span := ast.argument_span(arg)
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_, _, _ = _emit_comments_in_range(f, prev_end, arg_span.start, .Leading)
		if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
			_ = _emit_leading_comments(f, rawptr(sp_el), sp_el.span.start)
			ir.doc_text(&f.b, "...")
			_emit_expr_allow_assign(f, sp_el.argument)
			_ = _emit_trailing_comments(f, rawptr(sp_el))
		} else if ex, ok := ast.argument_as_expr(arg); ok {
			_emit_expr_allow_assign(f, ex)
		}
		prev_end = arg_span.end
	}

	_emit_trailing_comma(f, g.id)

	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)
}

@(private = "file", require_results)
_is_block_callback_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in expr {
	case ^ast.Arrow_Function_Expr:
		if e == nil {
			return false
		}
		_, is_block := e.body.(^ast.Function_Body)
		return is_block
	case ^ast.Function_Node:
		return e != nil && e.body != nil
	}
	return false
}

@(private = "file", require_results)
_is_single_arg_huggable_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if _is_block_callback_expr(expr) {
		return true
	}
	#partial switch e in expr {
	case ^ast.Object_Expr:
		return e != nil
	case ^ast.Array_Expr:
		return e != nil
	}
	return false
}

@(private = "file", require_results)
_expr_has_outer_unemitted_comments :: proc "contextless" (f: ^Formatter, expr: ast.Expr) -> bool {
	if expr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	cur := expr
	for cur != nil {
		ptr := ast.expr_rawptr(cur)
		for pl in ([2]ast.Comment_Placement{.Leading, .Trailing}) {
			indices := ast.node_comments(f.comment_table, ptr, pl)
			for ci in indices {
				if int(ci) < len(f.emitted_comments) && !f.emitted_comments[ci] {
					return true
				}
			}
		}
		p, is_p := cur.(^ast.Paren_Expr)
		if !is_p || p == nil {
			break
		}
		inner_span := ast.expr_span(p.expression)
		if _has_unemitted_comment_in_range(f, p.span.start + 1, inner_span.start) ||
			(p.span.end > 0 && _has_unemitted_comment_in_range(f, inner_span.end, p.span.end - 1)) {
			return true
		}
		cur = p.expression
	}
	return false
}

@(private = "file", require_results)
_can_hug_single_arg :: proc "contextless" (
	f: ^Formatter,
	arg: ast.Argument,
	open_after: u32,
	close_pos: u32,
) -> bool {
	ex, ok := ast.argument_as_expr(arg)
	if !ok || ex == nil {
		return false
	}
	inner := _unwrap_parens_peek(ex)
	if !_is_single_arg_huggable_expr(inner) {
		return false
	}
	arg_span := ast.expr_span(ex)
	if _has_unemitted_comment_in_range(f, open_after, arg_span.start) ||
		_has_unemitted_comment_in_range(f, arg_span.end, close_pos) ||
		_expr_has_outer_unemitted_comments(f, ex) {
		return false
	}
	return true
}

@(private = "file", require_results)
_can_hug_trailing_callback_args :: proc "contextless" (
	f: ^Formatter,
	args: []ast.Argument,
	open_after: u32,
	close_pos: u32,
) -> bool {
	n := len(args)
	if n < 2 || n > 4 {
		return false
	}
	last_ex, last_ok := ast.argument_as_expr(args[n - 1])
	if !last_ok || last_ex == nil {
		return false
	}
	last_inner := _unwrap_parens_peek(last_ex)
	if !_is_block_callback_expr(last_inner) {
		return false
	}

	// Ensure no comments appear around or between arguments, or inside prefix arguments.
	prev_end := open_after
	for arg, i in args {
		ex, ok := ast.argument_as_expr(arg)
		if !ok || ex == nil {
			return false
		}
		arg_span := ast.expr_span(ex)
		if _has_unemitted_comment_in_range(f, prev_end, arg_span.start) ||
			_expr_has_outer_unemitted_comments(f, ex) {
			return false
		}
		if i < n - 1 && _has_unemitted_comment_in_range(f, arg_span.start, arg_span.end) {
			return false
		}
		prev_end = arg_span.end
	}
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		return false
	}

	// All preceding arguments must be simple, single-line expressions fitting within a safe width budget.
	max_prefix_width := u32(max(int(f.opts.line_width) - 20, 16))
	total_width: u32 = 0
	for i in 0 ..< n - 1 {
		ex, _ := ast.argument_as_expr(args[i])
		w, simple := _simple_arg_flat_width(f, ex, depth = 0)
		if !simple {
			return false
		}
		if i > 0 {
			total_width += 2 // ", "
		}
		total_width += w
		if total_width > max_prefix_width {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_simple_arg_flat_width :: proc "contextless" (
	f: ^Formatter,
	expr: ast.Expr,
	depth: int,
) -> (
	width: u32,
	ok: bool,
) {
	if expr == nil || depth > 8 {
		return 0, false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _simple_arg_flat_width(f, e.expression, depth + 1)
	case ^ast.Ident_Ref:
		return ir.doc_width_utf8(_ident_text(f, e.span, e.name)), true
	case ^ast.Boolean_Literal:
		return 4 if e.value else 5, true
	case ^ast.Null_Literal:
		return 4, true
	case ^ast.This_Expr:
		return 4, true
	case ^ast.Super_Expr:
		return 5, true
	case ^ast.Numeric_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		return ir.doc_width_utf8(raw), true
	case ^ast.BigInt_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		return ir.doc_width_utf8(raw), true
	case ^ast.String_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		if _has_newline_or_cr(raw) {
			return 0, false
		}
		// Use quote-invariant semantic string width so Pass 1 and Pass 2 always agree.
		return ir.doc_width_utf8(string(e.value)) + 2, true
	case ^ast.RegExp_Literal:
		raw := e.raw if len(e.raw) > 0 else _slice(f, e.span)
		return ir.doc_width_utf8(raw), true
	case ^ast.Template_Literal:
		if len(e.expressions) > 0 || len(e.quasis) != 1 || _has_newline_or_cr(e.quasis[0].raw) {
			return 0, false
		}
		return ir.doc_width_utf8(e.quasis[0].raw) + 2, true
	case ^ast.Static_Member_Expr:
		obj_w, obj_ok := _simple_arg_flat_width(f, e.object, depth + 1)
		if !obj_ok {
			return 0, false
		}
		dot_w := u32(2) if e.optional else u32(1)
		prop_w := ir.doc_width_utf8(_ident_text(f, e.property.span, e.property.name))
		return obj_w + dot_w + prop_w, true
	case ^ast.Private_Field_Expr:
		obj_w, obj_ok := _simple_arg_flat_width(f, e.object, depth + 1)
		if !obj_ok || e.field == nil {
			return 0, false
		}
		sep_w := u32(3) if e.optional else u32(2)
		return obj_w + sep_w + ir.doc_width_utf8(e.field.name), true
	case ^ast.Computed_Member_Expr:
		obj_w, obj_ok := _simple_arg_flat_width(f, e.object, depth + 1)
		if !obj_ok {
			return 0, false
		}
		idx_w, idx_ok := _simple_arg_flat_width(f, e.expression, depth + 1)
		if !idx_ok {
			return 0, false
		}
		bracket_w := u32(4) if e.optional else u32(2)
		return obj_w + bracket_w + idx_w, true
	case ^ast.Unary_Expr:
		arg_w, arg_ok := _simple_arg_flat_width(f, e.argument, depth + 1)
		if !arg_ok {
			return 0, false
		}
		op_w := u32(len(syntax.unary_op_as_str(e.op)))
		if syntax.unary_op_is_keyword(e.op) {
			op_w += 1
		}
		return op_w + arg_w, true
	}
	return 0, false
}

@(private = "file")
_emit_import_expr :: proc "contextless" (f: ^Formatter, imp: ^ast.Import_Expr) {
	ir.doc_text(&f.b, "import")
	switch imp.phase {
	case .None:
	case .Source:
		ir.doc_text(&f.b, ".source")
	case .Defer:
		ir.doc_text(&f.b, ".defer")
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "(")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)
	_emit_expr_allow_assign(f, imp.source)
	if imp.options != nil {
		ir.doc_text(&f.b, ",")
		ir.doc_line(&f.b)
		_emit_expr_allow_assign(f, imp.options)
	}
	_emit_trailing_comma(f, g.id)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_chain_expr :: proc "contextless" (f: ^Formatter, c: ^ast.Chain_Expr) {
	switch e in c.expression {
	case ^ast.Call_Expr:
		_emit_expr(f, e)
	case ^ast.Ts_Non_Null_Expr:
		_emit_expr(f, e)
	case ^ast.Computed_Member_Expr:
		_emit_expr(f, e)
	case ^ast.Static_Member_Expr:
		_emit_expr(f, e)
	case ^ast.Private_Field_Expr:
		_emit_expr(f, e)
	}
}

// =============================================================================
// Operators: Update, Unary, Binary, Logical, Conditional, Assignment, Sequence
// =============================================================================

@(private = "file")
_emit_update_expr :: proc "contextless" (f: ^Formatter, u: ^ast.Update_Expr) {
	op_str := syntax.update_op_as_str(u.op)
	if u.prefix {
		ir.doc_text(&f.b, op_str)
		_emit_simple_assign_target(f, u.argument)
	} else {
		// Never introduce a line break before postfix `++` / `--`!
		_emit_simple_assign_target(f, u.argument)
		ir.doc_text(&f.b, op_str)
	}
}

@(private = "file")
_emit_unary_expr :: proc "contextless" (f: ^Formatter, u: ^ast.Unary_Expr) {
	op_str := syntax.unary_op_as_str(u.op)
	ir.doc_text(&f.b, op_str)

	inner_arg := _unwrap_parens_peek(u.argument)
	needs_paren := _expr_prec(inner_arg) < .Prefix

	if syntax.unary_op_is_keyword(u.op) {
		ir.doc_space(&f.b)
	} else if !needs_paren {
		// Prevent `+` + `+`/`++` -> `++`/`+++` and `-` + `-`/`--` -> `--`/`---`!
		if u.op == .Unary_Plus && _expr_starts_with_plus(inner_arg) {
			ir.doc_space(&f.b)
		} else if u.op == .Unary_Negation && _expr_starts_with_minus(inner_arg) {
			ir.doc_space(&f.b)
		}
	}

	_emit_child_expr(f, u.argument, wrap_parens = needs_paren)
}

@(private = "file")
_emit_await_expr :: proc "contextless" (f: ^Formatter, a: ^ast.Await_Expr) {
	ir.doc_text(&f.b, "await ")
	inner_arg := _unwrap_parens_peek(a.argument)
	needs_paren := _expr_prec(inner_arg) < .Prefix
	_emit_child_expr(f, a.argument, wrap_parens = needs_paren)
}

@(private = "file")
_emit_yield_expr :: proc "contextless" (f: ^Formatter, y: ^ast.Yield_Expr) {
	ir.doc_text(&f.b, "yield")
	if y.delegate {
		ir.doc_text(&f.b, "*")
	}
	if y.argument != nil {
		ir.doc_space(&f.b)
		inner_arg := _unwrap_parens_peek(y.argument)
		_, is_seq := inner_arg.(^ast.Sequence_Expr)
		_emit_child_expr(f, y.argument, wrap_parens = is_seq)
	}
}

@(private = "package", require_results)
_is_binary_or_logical :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch _ in expr {
	case ^ast.Binary_Expr, ^ast.Logical_Expr:
		return true
	}
	return false
}

@(private = "file")
_emit_binary_expr :: proc "contextless" (f: ^Formatter, b: ^ast.Binary_Expr) {
	suppress_indent := f.suppress_binary_indent
	f.suppress_binary_indent = false
	prec := syntax.binary_op_precedence(b.op)

	g := ir.doc_group_begin(&f.b)
	ind, has_ind := _emit_binary_chain(f, b, prec, suppress_indent)
	if has_ind {
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_binary_chain :: proc "contextless" (
	f: ^Formatter,
	b: ^ast.Binary_Expr,
	prec: syntax.Precedence,
	suppress_indent: bool,
) -> (
	ind: ir.Doc_Mark,
	has_ind: bool,
) {
	inner_l := _unwrap_parens_peek(b.left)
	inner_r := _unwrap_parens_peek(b.right)

	l_paren := _binary_left_needs_parens(inner_l, b.op, prec)
	r_paren := _binary_right_needs_parens(inner_r, b.op, prec)
	lhs_has_line_comment := _expr_has_trailing_line_comment(f, b.left) if l_paren else _expr_ends_with_trailing_line_comment(f, b.left)

	can_flatten_left := false
	if b.op != .Exponential && !l_paren {
		if child_bin, is_bin := inner_l.(^ast.Binary_Expr); is_bin && child_bin != nil && child_bin.op != .Exponential {
			if syntax.binary_op_precedence(child_bin.op) == prec {
				can_flatten_left = true
			}
		}
	}

	if can_flatten_left {
		ind, has_ind = _emit_binary_chain_left(f, b.left, prec, suppress_indent)
	} else {
		_emit_child_expr(f, b.left, wrap_parens = l_paren)
	}

	if lhs_has_line_comment {
		if !has_ind && !suppress_indent {
			ind = ir.doc_indent_begin(&f.b)
			has_ind = true
		}
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, syntax.binary_op_as_str(b.op))
		ir.doc_space(&f.b)
		_emit_child_expr(f, b.right, wrap_parens = r_paren)
	} else {
		ir.doc_space(&f.b)
		ir.doc_text(&f.b, syntax.binary_op_as_str(b.op))
		if !has_ind && !suppress_indent {
			ind = ir.doc_indent_begin(&f.b)
			has_ind = true
		}
		ir.doc_line(&f.b)
		_emit_child_expr(f, b.right, wrap_parens = r_paren)
	}
	return ind, has_ind
}

@(private = "file")
_emit_binary_chain_left :: proc "contextless" (
	f: ^Formatter,
	expr: ast.Expr,
	prec: syntax.Precedence,
	suppress_indent: bool,
) -> (
	ind: ir.Doc_Mark,
	has_ind: bool,
) {
	if p, is_p := expr.(^ast.Paren_Expr); is_p && p != nil {
		_ = _emit_leading_comments(f, rawptr(p), p.span.start)
		inner_span := ast.expr_span(p.expression)
		_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
		ind, has_ind = _emit_binary_chain_left(f, p.expression, prec, suppress_indent)
		_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
		_ = _emit_trailing_comments(f, rawptr(p))
		return ind, has_ind
	}
	b := expr.(^ast.Binary_Expr)
	_ = _emit_leading_comments(f, rawptr(b), b.span.start)
	ind, has_ind = _emit_binary_chain(f, b, prec, suppress_indent)
	_ = _emit_trailing_comments(f, rawptr(b))
	return ind, has_ind
}

@(private = "file")
_emit_private_in_expr :: proc "contextless" (f: ^Formatter, p: ^ast.Private_In_Expr) {
	ir.doc_text(&f.b, "#")
	if p.left != nil {
		ir.doc_text(&f.b, p.left.name)
	}
	ir.doc_text(&f.b, " in ")
	inner_r := _unwrap_parens_peek(p.right)
	r_paren := _expr_prec(inner_r) <= .Compare
	_emit_child_expr(f, p.right, wrap_parens = r_paren)
}

@(private = "file")
_emit_logical_expr :: proc "contextless" (f: ^Formatter, l: ^ast.Logical_Expr) {
	suppress_indent := f.suppress_binary_indent
	f.suppress_binary_indent = false
	prec := syntax.logical_op_precedence(l.op)

	g := ir.doc_group_begin(&f.b)
	ind, has_ind := _emit_logical_chain(f, l, l.op, prec, suppress_indent)
	if has_ind {
		ir.doc_indent_end(&f.b, ind)
	}
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_logical_chain :: proc "contextless" (
	f: ^Formatter,
	l: ^ast.Logical_Expr,
	op: syntax.Logical_Op,
	prec: syntax.Precedence,
	suppress_indent: bool,
) -> (
	ind: ir.Doc_Mark,
	has_ind: bool,
) {
	inner_l := _unwrap_parens_peek(l.left)
	inner_r := _unwrap_parens_peek(l.right)

	l_paren := _logical_child_needs_parens(inner_l, op, prec, is_right = false)
	r_paren := _logical_child_needs_parens(inner_r, op, prec, is_right = true)
	lhs_has_line_comment := _expr_has_trailing_line_comment(f, l.left) if l_paren else _expr_ends_with_trailing_line_comment(f, l.left)

	can_flatten_left := false
	if !l_paren {
		if child_log, is_log := inner_l.(^ast.Logical_Expr); is_log && child_log != nil && child_log.op == op {
			can_flatten_left = true
		}
	}

	if can_flatten_left {
		ind, has_ind = _emit_logical_chain_left(f, l.left, op, prec, suppress_indent)
	} else {
		_emit_child_expr(f, l.left, wrap_parens = l_paren)
	}

	if lhs_has_line_comment {
		if !has_ind && !suppress_indent {
			ind = ir.doc_indent_begin(&f.b)
			has_ind = true
		}
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, syntax.logical_op_as_str(op))
		ir.doc_space(&f.b)
		_emit_child_expr(f, l.right, wrap_parens = r_paren)
	} else {
		ir.doc_space(&f.b)
		ir.doc_text(&f.b, syntax.logical_op_as_str(op))
		if !has_ind && !suppress_indent {
			ind = ir.doc_indent_begin(&f.b)
			has_ind = true
		}
		ir.doc_line(&f.b)
		_emit_child_expr(f, l.right, wrap_parens = r_paren)
	}
	return ind, has_ind
}

@(private = "file")
_emit_logical_chain_left :: proc "contextless" (
	f: ^Formatter,
	expr: ast.Expr,
	op: syntax.Logical_Op,
	prec: syntax.Precedence,
	suppress_indent: bool,
) -> (
	ind: ir.Doc_Mark,
	has_ind: bool,
) {
	if p, is_p := expr.(^ast.Paren_Expr); is_p && p != nil {
		_ = _emit_leading_comments(f, rawptr(p), p.span.start)
		inner_span := ast.expr_span(p.expression)
		_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
		ind, has_ind = _emit_logical_chain_left(f, p.expression, op, prec, suppress_indent)
		_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
		_ = _emit_trailing_comments(f, rawptr(p))
		return ind, has_ind
	}
	l := expr.(^ast.Logical_Expr)
	_ = _emit_leading_comments(f, rawptr(l), l.span.start)
	ind, has_ind = _emit_logical_chain(f, l, op, prec, suppress_indent)
	_ = _emit_trailing_comments(f, rawptr(l))
	return ind, has_ind
}

@(private = "file", require_results)
_expr_has_trailing_line_comment :: proc "contextless" (f: ^Formatter, expr: ast.Expr) -> bool {
	if expr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	ptr := ast.expr_rawptr(expr)
	indices := ast.node_comments(f.comment_table, ptr, .Trailing)
	for ci in indices {
		if int(ci) < len(f.emitted_comments) && !f.emitted_comments[ci] && f.comments[ci].kind == .Line {
			return true
		}
	}
	return false
}

// Checks whether emitting `expr` (with outer redundant parens unwrapped) ends with an unemitted `//` line comment.
@(private = "file", require_results)
_expr_ends_with_trailing_line_comment :: proc "contextless" (f: ^Formatter, expr: ast.Expr) -> bool {
	if expr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	cur := expr
	for cur != nil {
		if _expr_has_trailing_line_comment(f, cur) {
			return true
		}
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			inner_span := ast.expr_span(e.expression)
			if e.span.end > 0 && _has_unemitted_line_comment_in_range(f, inner_span.end, e.span.end - 1) {
				return true
			}
			cur = e.expression
		case ^ast.Logical_Expr:
			if _logical_child_needs_parens(_unwrap_parens_peek(e.right), e.op, syntax.logical_op_precedence(e.op), is_right = true) {
				return _expr_has_trailing_line_comment(f, e.right)
			}
			cur = e.right
		case ^ast.Binary_Expr:
			if _binary_right_needs_parens(_unwrap_parens_peek(e.right), e.op, syntax.binary_op_precedence(e.op)) {
				return _expr_has_trailing_line_comment(f, e.right)
			}
			cur = e.right
		case:
			return false
		}
	}
	return false
}

@(private = "file")
_emit_conditional_expr :: proc "contextless" (f: ^Formatter, c: ^ast.Conditional_Expr) {
	inner_test := _unwrap_parens_peek(c.test)
	inner_cons := _unwrap_parens_peek(c.consequent)
	inner_alt := _unwrap_parens_peek(c.alternate)

	test_paren := _expr_prec(inner_test) <= .Conditional
	_, cons_is_seq := inner_cons.(^ast.Sequence_Expr)
	_, alt_is_seq := inner_alt.(^ast.Sequence_Expr)

	g := ir.doc_group_begin(&f.b)
	_emit_child_expr(f, c.test, wrap_parens = test_paren)
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "? ")
	_emit_child_expr(f, c.consequent, wrap_parens = cons_is_seq)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, ": ")
	_emit_child_expr(f, c.alternate, wrap_parens = alt_is_seq)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_assignment_expr :: proc "contextless" (f: ^Formatter, a: ^ast.Assignment_Expr) {
	_emit_assign_target(f, a.left)
	ir.doc_space(&f.b)
	ir.doc_text(&f.b, syntax.assignment_op_as_str(a.op))
	ir.doc_space(&f.b)
	_emit_expr_allow_assign(f, a.right)
}

@(private = "file")
_emit_sequence_expr :: proc "contextless" (f: ^Formatter, seq: ^ast.Sequence_Expr) {
	g := ir.doc_group_begin(&f.b)
	for expr, i in seq.expressions {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_emit_expr_allow_assign(f, expr)
	}
	ir.doc_group_end(&f.b, g)
}

// =============================================================================
// Precedence & Parenthesization Logic
// =============================================================================

@(private = "package", require_results)
_expr_prec :: proc "contextless" (expr: ast.Expr) -> syntax.Precedence {
	if expr == nil {
		return .Member
	}
	switch e in expr {
	case ^ast.Sequence_Expr:
		return .Comma
	case ^ast.Yield_Expr:
		return .Yield
	case ^ast.Assignment_Expr, ^ast.Arrow_Function_Expr:
		return .Assign
	case ^ast.Conditional_Expr:
		return .Conditional
	case ^ast.Logical_Expr:
		return syntax.logical_op_precedence(e.op)
	case ^ast.Binary_Expr:
		return syntax.binary_op_precedence(e.op)
	case ^ast.Private_In_Expr, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr:
		return .Compare
	case ^ast.Unary_Expr, ^ast.Await_Expr, ^ast.Ts_Type_Assertion:
		return .Prefix
	case ^ast.Update_Expr:
		return .Prefix if e.prefix else .Postfix
	case ^ast.Call_Expr, ^ast.Import_Expr, ^ast.Chain_Expr:
		return .Call
	case ^ast.New_Expr,
	     ^ast.Static_Member_Expr,
	     ^ast.Computed_Member_Expr,
	     ^ast.Private_Field_Expr,
	     ^ast.Tagged_Template_Expr,
	     ^ast.Ts_Non_Null_Expr,
	     ^ast.Ts_Instantiation_Expr,
	     ^ast.Invalid_Expr,
	     ^ast.Host_Expr,
	     ^ast.Boolean_Literal,
	     ^ast.Null_Literal,
	     ^ast.Numeric_Literal,
	     ^ast.BigInt_Literal,
	     ^ast.String_Literal,
	     ^ast.RegExp_Literal,
	     ^ast.Ident_Ref,
	     ^ast.This_Expr,
	     ^ast.Super_Expr,
	     ^ast.Array_Expr,
	     ^ast.Object_Expr,
	     ^ast.Function_Node,
	     ^ast.Class_Node,
	     ^ast.Template_Literal,
	     ^ast.Import_Meta,
	     ^ast.New_Target,
	     ^ast.Paren_Expr,
	     ^ast.V8_Intrinsic_Expr,
	     ^ast.Jsx_Element,
	     ^ast.Jsx_Fragment:
		return .Member
	}
	return .Member
}

@(private = "file", require_results)
_binary_left_needs_parens :: proc "contextless" (
	left: ast.Expr,
	op: syntax.Binary_Op,
	parent_prec: syntax.Precedence,
) -> bool {
	if op == .Exponential {
		// ES2016: unary/await/type-assertion on LHS of `**` is a syntax error without parens (`(-a) ** 2`).
		// Also `**` is right-associative, so `(a ** b) ** c` requires parens.
		#partial switch _ in left {
		case ^ast.Unary_Expr, ^ast.Await_Expr, ^ast.Ts_Type_Assertion:
			return true
		}
		return _expr_prec(left) <= .Exponentiation
	}
	// `Ts_As_Expr` / `Ts_Satisfies_Expr` on LHS of binary op with prec >= Compare:
	// `(x as T) + 1`, `(x as T) < 1`, `(x as T) in obj`.
	#partial switch _ in left {
	case ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr:
		if parent_prec >= .Compare {
			return true
		}
	}
	return _expr_prec(left) < parent_prec
}

@(private = "file", require_results)
_binary_right_needs_parens :: proc "contextless" (
	right: ast.Expr,
	op: syntax.Binary_Op,
	parent_prec: syntax.Precedence,
) -> bool {
	r_prec := _expr_prec(right)
	if op == .Exponential {
		// Right-associative: `a ** b ** c` and `a ** -b` need no parens.
		return r_prec < .Exponentiation
	}
	// Left-associative: parenthesize equal or lower precedence on RHS (`a - (b - c)`, `a / (b * c)`, `a + (b + c)`).
	return r_prec <= parent_prec
}

@(private = "file", require_results)
_logical_child_needs_parens :: proc "contextless" (
	child: ast.Expr,
	parent_op: syntax.Logical_Op,
	parent_prec: syntax.Precedence,
	is_right: bool,
) -> bool {
	// ES2020: NEVER mix `??` with `&&` or `||` without parens!
	if c_log, is_log := child.(^ast.Logical_Expr); is_log && c_log != nil {
		if (parent_op == .Coalesce) != (c_log.op == .Coalesce) {
			return true
		}
		if is_right && c_log.op == parent_op {
			// Preserve explicit right-nesting `a && (b && c)` for AST equivalence.
			return true
		}
	}
	c_prec := _expr_prec(child)
	if is_right {
		return c_prec <= parent_prec
	}
	return c_prec < parent_prec
}

@(private = "package", require_results)
_is_chain_expr :: proc "contextless" (e: ast.Expr) -> bool {
	_, ok := e.(^ast.Chain_Expr)
	return ok
}

@(private = "package", require_results)
_is_jsx_expr :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch _ in e {
	case ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		return true
	}
	return false
}

@(private = "file", require_results)
_expr_starts_with_plus :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch x in e {
	case ^ast.Unary_Expr:
		return x.op == .Unary_Plus
	case ^ast.Update_Expr:
		return x.prefix && x.op == .Increment
	}
	return false
}

@(private = "file", require_results)
_expr_starts_with_minus :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch x in e {
	case ^ast.Unary_Expr:
		return x.op == .Unary_Negation
	case ^ast.Update_Expr:
		return x.prefix && x.op == .Decrement
	}
	return false
}

@(private = "file", require_results)
_expr_contains_call_or_chain_in_member_spine :: proc "contextless" (e: ast.Expr) -> bool {
	cur := _unwrap_parens_peek(e)
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Call_Expr, ^ast.Chain_Expr, ^ast.Import_Expr:
			return true
		case ^ast.Static_Member_Expr:
			if x.optional {
				return true
			}
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Computed_Member_Expr:
			if x.optional {
				return true
			}
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Private_Field_Expr:
			if x.optional {
				return true
			}
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Tagged_Template_Expr:
			cur = _unwrap_parens_peek(x.tag)
		case ^ast.Ts_Non_Null_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Instantiation_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case:
			return false
		}
	}
	return false
}

@(private = "package", require_results)
_starts_with_object_brace :: proc "contextless" (e: ast.Expr) -> bool {
	cur := _unwrap_parens_peek(e)
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Object_Expr:
			return true
		case ^ast.Assignment_Expr:
			switch l in x.left {
			case ^ast.Object_Assign_Target:
				return true
			case ^ast.Static_Member_Expr:
				cur = l
			case ^ast.Computed_Member_Expr:
				cur = l
			case ^ast.Private_Field_Expr:
				cur = l
			case ^ast.Ts_Non_Null_Expr:
				cur = l
			case ^ast.Array_Assign_Target, ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Update_Expr:
			if x.prefix {
				return false
			}
			switch t in x.argument {
			case ^ast.Static_Member_Expr:
				cur = t
			case ^ast.Computed_Member_Expr:
				cur = t
			case ^ast.Private_Field_Expr:
				cur = t
			case ^ast.Ts_Non_Null_Expr:
				cur = t
			case ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Static_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Computed_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Private_Field_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Call_Expr:
			inner_c := _unwrap_parens_peek(x.callee)
			_, is_fn := inner_c.(^ast.Function_Node)
			_, is_cls := inner_c.(^ast.Class_Node)
			if is_fn || is_cls {
				return false
			}
			cur = inner_c
		case ^ast.Tagged_Template_Expr:
			cur = _unwrap_parens_peek(x.tag)
		case ^ast.Binary_Expr:
			if _binary_left_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.binary_op_precedence(x.op)) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Logical_Expr:
			if _logical_child_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.logical_op_precedence(x.op), false) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Conditional_Expr:
			if _expr_prec(_unwrap_parens_peek(x.test)) <= .Conditional {
				return false
			}
			cur = _unwrap_parens_peek(x.test)
		case ^ast.Sequence_Expr:
			if len(x.expressions) == 0 {
				return false
			}
			cur = _unwrap_parens_peek(x.expressions[0])
		case ^ast.Ts_As_Expr:
			if _expr_prec(_unwrap_parens_peek(x.expression)) < .Compare {
				return false
			}
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Satisfies_Expr:
			if _expr_prec(_unwrap_parens_peek(x.expression)) < .Compare {
				return false
			}
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Non_Null_Expr:
			if _expr_prec(_unwrap_parens_peek(x.expression)) < .Call {
				return false
			}
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Instantiation_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Chain_Expr:
			switch ce in x.expression {
			case ^ast.Call_Expr:
				cur = _unwrap_parens_peek(ce.callee)
			case ^ast.Static_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Computed_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Private_Field_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Ts_Non_Null_Expr:
				cur = _unwrap_parens_peek(ce.expression)
			}
		case:
			return false
		}
	}
	return false
}

@(private = "package", require_results)
_expr_needs_parens_in_expr_stmt :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := _unwrap_parens_peek(expr)
	if _starts_with_object_brace(cur) {
		return true
	}
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Function_Node, ^ast.Class_Node:
			return true
		case ^ast.Computed_Member_Expr:
			if id, is_id := _unwrap_parens_peek(x.object).(^ast.Ident_Ref); is_id && id != nil && id.name == "let" {
				return true
			}
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Static_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Private_Field_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Call_Expr:
			inner_c := _unwrap_parens_peek(x.callee)
			_, is_fn := inner_c.(^ast.Function_Node)
			_, is_cls := inner_c.(^ast.Class_Node)
			if is_fn || is_cls {
				return false
			}
			cur = inner_c
		case ^ast.Tagged_Template_Expr:
			cur = _unwrap_parens_peek(x.tag)
		case ^ast.Binary_Expr:
			if _binary_left_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.binary_op_precedence(x.op)) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Logical_Expr:
			if _logical_child_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.logical_op_precedence(x.op), false) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Conditional_Expr:
			if _expr_prec(_unwrap_parens_peek(x.test)) <= .Conditional {
				return false
			}
			cur = _unwrap_parens_peek(x.test)
		case ^ast.Assignment_Expr:
			switch l in x.left {
			case ^ast.Object_Assign_Target:
				return true
			case ^ast.Static_Member_Expr:
				cur = l
			case ^ast.Computed_Member_Expr:
				cur = l
			case ^ast.Private_Field_Expr:
				cur = l
			case ^ast.Ts_Non_Null_Expr:
				cur = l
			case ^ast.Array_Assign_Target, ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Update_Expr:
			if x.prefix {
				return false
			}
			switch t in x.argument {
			case ^ast.Static_Member_Expr:
				cur = t
			case ^ast.Computed_Member_Expr:
				cur = t
			case ^ast.Private_Field_Expr:
				cur = t
			case ^ast.Ts_Non_Null_Expr:
				cur = t
			case ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Sequence_Expr:
			if len(x.expressions) == 0 {
				return false
			}
			cur = _unwrap_parens_peek(x.expressions[0])
		case ^ast.Ts_As_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Satisfies_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Non_Null_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Instantiation_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Chain_Expr:
			switch ce in x.expression {
			case ^ast.Call_Expr:
				cur = _unwrap_parens_peek(ce.callee)
			case ^ast.Static_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Computed_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Private_Field_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Ts_Non_Null_Expr:
				cur = _unwrap_parens_peek(ce.expression)
			}
		case:
			return false
		}
	}
	return false
}

// Returns true iff emitting `expr` starts with `let[` (forbidden at the start of `for` init
// expressions and `for-in` LHS targets per ECMA-262 `[lookahead ∉ { let [ }]`).
@(private = "package", require_results)
_expr_starts_with_let_bracket :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := _unwrap_parens_peek(expr)
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Computed_Member_Expr:
			if id, is_id := _unwrap_parens_peek(x.object).(^ast.Ident_Ref); is_id && id != nil && id.name == "let" {
				return true
			}
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Static_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Private_Field_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Call_Expr:
			inner_c := _unwrap_parens_peek(x.callee)
			_, is_fn := inner_c.(^ast.Function_Node)
			_, is_cls := inner_c.(^ast.Class_Node)
			if is_fn || is_cls {
				return false
			}
			cur = inner_c
		case ^ast.Tagged_Template_Expr:
			cur = _unwrap_parens_peek(x.tag)
		case ^ast.Binary_Expr:
			if _binary_left_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.binary_op_precedence(x.op)) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Logical_Expr:
			if _logical_child_needs_parens(_unwrap_parens_peek(x.left), x.op, syntax.logical_op_precedence(x.op), false) {
				return false
			}
			cur = _unwrap_parens_peek(x.left)
		case ^ast.Conditional_Expr:
			if _expr_prec(_unwrap_parens_peek(x.test)) <= .Conditional {
				return false
			}
			cur = _unwrap_parens_peek(x.test)
		case ^ast.Assignment_Expr:
			switch l in x.left {
			case ^ast.Static_Member_Expr:
				cur = l
			case ^ast.Computed_Member_Expr:
				cur = l
			case ^ast.Private_Field_Expr:
				cur = l
			case ^ast.Ts_Non_Null_Expr:
				cur = l
			case ^ast.Object_Assign_Target, ^ast.Array_Assign_Target, ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Update_Expr:
			if x.prefix {
				return false
			}
			switch t in x.argument {
			case ^ast.Static_Member_Expr:
				cur = t
			case ^ast.Computed_Member_Expr:
				cur = t
			case ^ast.Private_Field_Expr:
				cur = t
			case ^ast.Ts_Non_Null_Expr:
				cur = t
			case ^ast.Ident_Ref, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Sequence_Expr:
			if len(x.expressions) == 0 {
				return false
			}
			cur = _unwrap_parens_peek(x.expressions[0])
		case ^ast.Ts_As_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Satisfies_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Non_Null_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Instantiation_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Chain_Expr:
			switch ce in x.expression {
			case ^ast.Call_Expr:
				cur = _unwrap_parens_peek(ce.callee)
			case ^ast.Static_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Computed_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Private_Field_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Ts_Non_Null_Expr:
				cur = _unwrap_parens_peek(ce.expression)
			}
		case:
			return false
		}
	}
	return false
}

// Returns true iff emitting `target` starts with identifier `let` (forbidden as `for-of` LHS
// per ECMA-262 `[lookahead != let]`).
@(private = "package", require_results)
_assign_target_starts_with_let :: proc "contextless" (target: ast.Assign_Target) -> bool {
	cur: ast.Expr
	switch l in target {
	case ^ast.Ident_Ref:
		return l != nil && l.name == "let"
	case ^ast.Static_Member_Expr:
		cur = l
	case ^ast.Computed_Member_Expr:
		cur = l
	case ^ast.Private_Field_Expr:
		cur = l
	case ^ast.Ts_Non_Null_Expr:
		cur = l
	case ^ast.Object_Assign_Target, ^ast.Array_Assign_Target, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
		return false
	}
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Ident_Ref:
			return x.name == "let"
		case ^ast.Static_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Computed_Member_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Private_Field_Expr:
			cur = _unwrap_parens_peek(x.object)
		case ^ast.Call_Expr:
			inner_c := _unwrap_parens_peek(x.callee)
			_, is_fn := inner_c.(^ast.Function_Node)
			_, is_cls := inner_c.(^ast.Class_Node)
			if is_fn || is_cls {
				return false
			}
			cur = inner_c
		case ^ast.Tagged_Template_Expr:
			cur = _unwrap_parens_peek(x.tag)
		case ^ast.Ts_Non_Null_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Ts_Instantiation_Expr:
			cur = _unwrap_parens_peek(x.expression)
		case ^ast.Chain_Expr:
			switch ce in x.expression {
			case ^ast.Call_Expr:
				cur = _unwrap_parens_peek(ce.callee)
			case ^ast.Static_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Computed_Member_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Private_Field_Expr:
				cur = _unwrap_parens_peek(ce.object)
			case ^ast.Ts_Non_Null_Expr:
				cur = _unwrap_parens_peek(ce.expression)
			}
		case:
			return false
		}
	}
	return false
}

// Returns true iff emitting `target` starts with `let[` (forbidden as `for-in` LHS).
@(private = "package", require_results)
_assign_target_starts_with_let_bracket :: proc "contextless" (target: ast.Assign_Target) -> bool {
	switch l in target {
	case ^ast.Static_Member_Expr:
		return _expr_starts_with_let_bracket(l)
	case ^ast.Computed_Member_Expr:
		return _expr_starts_with_let_bracket(l)
	case ^ast.Private_Field_Expr:
		return _expr_starts_with_let_bracket(l)
	case ^ast.Ts_Non_Null_Expr:
		return _expr_starts_with_let_bracket(l)
	case ^ast.Ident_Ref, ^ast.Object_Assign_Target, ^ast.Array_Assign_Target, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion, ^ast.Invalid_Expr:
		return false
	}
	return false
}

// Returns true iff emitting `expr` as an Expr_Stmt starts with an ASI-hazardous token:
// `(`, `[`, `` ` ``, `/`, `+`, `-`, `<`.
@(private = "package", require_results)
_expr_starts_with_asi_hazard :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := _unwrap_parens_peek(expr)
	for cur != nil {
		#partial switch x in cur {
		case ^ast.Array_Expr,
		     ^ast.Template_Literal,
		     ^ast.RegExp_Literal,
		     ^ast.Ts_Type_Assertion,
		     ^ast.Jsx_Element,
		     ^ast.Jsx_Fragment:
			return true
		case ^ast.Arrow_Function_Expr:
			// Non-async arrow functions without type params always start with `(`; with type params start with `<`.
			return !(.Async in x.flags)
		case ^ast.Unary_Expr:
			return x.op == .Unary_Plus || x.op == .Unary_Negation
		case ^ast.Update_Expr:
			if x.prefix {
				return true
			}
			switch t in x.argument {
			case ^ast.Computed_Member_Expr:
				cur = t
			case ^ast.Static_Member_Expr:
				cur = t
			case ^ast.Private_Field_Expr:
				cur = t
			case ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
				// Emitted parenthesized `(x as T)++`!
				return true
			case ^ast.Ts_Non_Null_Expr:
				cur = t
			case ^ast.Ident_Ref, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Assignment_Expr:
			switch l in x.left {
			case ^ast.Array_Assign_Target:
				return true
			case ^ast.Object_Assign_Target:
				return true
			case ^ast.Computed_Member_Expr:
				cur = l
			case ^ast.Static_Member_Expr:
				cur = l
			case ^ast.Private_Field_Expr:
				cur = l
			case ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
				// Emitted parenthesized `(x as T) = v`!
				return true
			case ^ast.Ts_Non_Null_Expr:
				cur = l
			case ^ast.Ident_Ref, ^ast.Invalid_Expr:
				return false
			}
		case ^ast.Static_Member_Expr:
			inner_obj := _unwrap_parens_peek(x.object)
			if _expr_prec(inner_obj) < .Call || _is_chain_expr(inner_obj) || _is_jsx_expr(inner_obj) {
				return true
			}
			if !x.optional {
				if _, is_inst := inner_obj.(^ast.Ts_Instantiation_Expr); is_inst {
					return true
				}
				if num, is_num := inner_obj.(^ast.Numeric_Literal); is_num && num != nil {
					if _is_plain_decimal_int(num.raw) {
						return true
					}
				}
			}
			cur = inner_obj
		case ^ast.Computed_Member_Expr:
			inner_obj := _unwrap_parens_peek(x.object)
			if _expr_prec(inner_obj) < .Call || _is_chain_expr(inner_obj) || _is_jsx_expr(inner_obj) {
				return true
			}
			if !x.optional {
				if _, is_inst := inner_obj.(^ast.Ts_Instantiation_Expr); is_inst {
					return true
				}
			}
			cur = inner_obj
		case ^ast.Private_Field_Expr:
			inner_obj := _unwrap_parens_peek(x.object)
			if _expr_prec(inner_obj) < .Call || _is_chain_expr(inner_obj) || _is_jsx_expr(inner_obj) {
				return true
			}
			if !x.optional {
				if _, is_inst := inner_obj.(^ast.Ts_Instantiation_Expr); is_inst {
					return true
				}
			}
			cur = inner_obj
		case ^ast.Call_Expr:
			inner_c := _unwrap_parens_peek(x.callee)
			_, is_fn := inner_c.(^ast.Function_Node)
			_, is_cls := inner_c.(^ast.Class_Node)
			if _expr_prec(inner_c) < .Call || _is_chain_expr(inner_c) || is_fn || is_cls || _is_jsx_expr(inner_c) {
				return true
			}
			cur = inner_c
		case ^ast.Tagged_Template_Expr:
			inner_t := _unwrap_parens_peek(x.tag)
			if _expr_prec(inner_t) < .Call || _is_chain_expr(inner_t) || _is_jsx_expr(inner_t) {
				return true
			}
			cur = inner_t
		case ^ast.Binary_Expr:
			inner_l := _unwrap_parens_peek(x.left)
			if _binary_left_needs_parens(inner_l, x.op, syntax.binary_op_precedence(x.op)) {
				return true
			}
			cur = inner_l
		case ^ast.Logical_Expr:
			inner_l := _unwrap_parens_peek(x.left)
			if _logical_child_needs_parens(inner_l, x.op, syntax.logical_op_precedence(x.op), false) {
				return true
			}
			cur = inner_l
		case ^ast.Conditional_Expr:
			inner_t := _unwrap_parens_peek(x.test)
			if _expr_prec(inner_t) <= .Conditional {
				return true
			}
			cur = inner_t
		case ^ast.Sequence_Expr:
			if len(x.expressions) == 0 {
				return false
			}
			cur = _unwrap_parens_peek(x.expressions[0])
		case ^ast.Ts_As_Expr:
			inner_e := _unwrap_parens_peek(x.expression)
			if _expr_prec(inner_e) < .Compare {
				return true
			}
			cur = inner_e
		case ^ast.Ts_Satisfies_Expr:
			inner_e := _unwrap_parens_peek(x.expression)
			if _expr_prec(inner_e) < .Compare {
				return true
			}
			cur = inner_e
		case ^ast.Ts_Non_Null_Expr:
			inner_e := _unwrap_parens_peek(x.expression)
			if _expr_prec(inner_e) < .Call || _is_chain_expr(inner_e) {
				return true
			}
			cur = inner_e
		case ^ast.Ts_Instantiation_Expr:
			inner_e := _unwrap_parens_peek(x.expression)
			if _expr_prec(inner_e) < .Call || _is_chain_expr(inner_e) {
				return true
			}
			cur = inner_e
		case ^ast.Chain_Expr:
			switch ce in x.expression {
			case ^ast.Call_Expr:
				cur = ce
			case ^ast.Static_Member_Expr:
				cur = ce
			case ^ast.Computed_Member_Expr:
				cur = ce
			case ^ast.Private_Field_Expr:
				cur = ce
			case ^ast.Ts_Non_Null_Expr:
				cur = ce
			}
		case:
			return false
		}
	}
	return false
}

// Returns true iff `expr` contains an unparenthesized `in` / `#x in y` operator (disallowed in `for (init; ...)`).
@(private = "package", require_results)
_expr_contains_top_level_in :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _expr_contains_top_level_in(e.expression)
	case ^ast.Private_In_Expr:
		return true
	case ^ast.Binary_Expr:
		if e.op == .In {
			return true
		}
		return _expr_contains_top_level_in(e.left) || _expr_contains_top_level_in(e.right)
	case ^ast.Logical_Expr:
		return _expr_contains_top_level_in(e.left) || _expr_contains_top_level_in(e.right)
	case ^ast.Conditional_Expr:
		return _expr_contains_top_level_in(e.test) || _expr_contains_top_level_in(e.alternate)
	case ^ast.Assignment_Expr:
		return _expr_contains_top_level_in(e.right)
	case ^ast.Sequence_Expr:
		for sub in e.expressions {
			if _expr_contains_top_level_in(sub) {
				return true
			}
		}
	case ^ast.Unary_Expr:
		return _expr_contains_top_level_in(e.argument)
	case ^ast.Await_Expr:
		return _expr_contains_top_level_in(e.argument)
	case ^ast.Yield_Expr:
		return _expr_contains_top_level_in(e.argument)
	case ^ast.Ts_As_Expr:
		return _expr_contains_top_level_in(e.expression)
	case ^ast.Ts_Satisfies_Expr:
		return _expr_contains_top_level_in(e.expression)
	case ^ast.Ts_Type_Assertion:
		return _expr_contains_top_level_in(e.expression)
	case ^ast.Arrow_Function_Expr:
		if body_expr, is_expr := e.body.(ast.Expr); is_expr {
			return _expr_contains_top_level_in(body_expr)
		}
	}
	return false
}

@(private = "file", require_results)
_object_prop_rawptr :: proc "contextless" (p: ast.Object_Property_Kind) -> rawptr {
	switch x in p {
	case ^ast.Object_Property:
		return rawptr(x)
	case ^ast.Object_Method_Property:
		return rawptr(x)
	case ^ast.Spread_Element:
		return rawptr(x)
	}
	return nil
}
