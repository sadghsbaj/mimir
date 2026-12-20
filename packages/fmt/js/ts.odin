#+vet explicit-allocators
package fmt_js

import "mimir:ast"
import ir "mimir_fmt:ir"

// =============================================================================
// TypeScript Declarations
// =============================================================================

@(private = "package")
_emit_ts_accessibility :: proc "contextless" (f: ^Formatter, acc: ast.Ts_Accessibility) {
	switch acc {
	case .None:
	case .Public:
		ir.doc_text(&f.b, "public ")
	case .Protected:
		ir.doc_text(&f.b, "protected ")
	case .Private:
		ir.doc_text(&f.b, "private ")
	}
}

@(private = "package")
_emit_ts_enum_declaration :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_Enum_Declaration) {
	if e.declare {
		ir.doc_text(&f.b, "declare ")
	}
	if e.is_const {
		ir.doc_text(&f.b, "const ")
	}
	ir.doc_text(&f.b, "enum ")
	_emit_binding_ident(f, e.name)
	ir.doc_space(&f.b)
	_emit_ts_enum_body(f, e.body)
}

@(private = "file")
_emit_ts_enum_body :: proc "contextless" (f: ^Formatter, body: ^ast.Ts_Enum_Body) {
	if body == nil {
		ir.doc_text(&f.b, "{}")
		return
	}
	if len(body.members) == 0 {
		_emit_empty_delimited(f, "{", "}", body.span)
		return
	}

	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	prev_end := body.span.start + 1
	n := len(body.members)
	for m, i in body.members {
		if m == nil {
			continue
		}
		if i > 0 {
			next_target := _first_unemitted_start_or(f, prev_end, m.span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		ign_r, _, _ := _emit_comments_in_range(f, prev_end, m.span.start, .Leading)
		ign_l := _emit_leading_comments(f, rawptr(m), m.span.start)

		if ign_r || ign_l {
			_emit_ignored_node(f, m.span)
		} else {
			if m.computed {
				ir.doc_text(&f.b, "[")
			}
			switch nm in m.name {
			case ^ast.Ident_Name:
				ir.doc_text(&f.b, nm.name)
			case ^ast.String_Literal:
				_emit_string_literal(f, nm)
			case ^ast.Template_Literal:
				_emit_template_literal(f, nm)
			}
			if m.computed {
				ir.doc_text(&f.b, "]")
			}
			if m.initializer != nil {
				ir.doc_text(&f.b, " = ")
				_emit_expr_allow_assign(f, m.initializer)
			}
		}

		if i + 1 < n {
			ir.doc_text(&f.b, ",")
		} else if f.opts.trailing_commas == .All {
			ir.doc_text(&f.b, ",")
		}

		_ = _emit_stmt_trailing_comments(f, rawptr(m), m.span.end)
		prev_end = m.span.end
	}

	close_pos := body.span.end - 1 if body.span.end > body.span.start else body.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "package")
_emit_ts_type_alias_declaration :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Type_Alias_Declaration) {
	if d.declare {
		ir.doc_text(&f.b, "declare ")
	}
	ir.doc_text(&f.b, "type ")
	_emit_binding_ident(f, d.name)
	if d.type_parameters != nil {
		_emit_ts_type_parameter_declaration(f, d.type_parameters, force_tsx_comma = false)
	}
	ir.doc_text(&f.b, " = ")
	_emit_ts_type(f, d.type_annotation)
	_emit_semi(f)
}

@(private = "package")
_emit_ts_interface_declaration :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Interface_Declaration) {
	if d.declare {
		ir.doc_text(&f.b, "declare ")
	}
	ir.doc_text(&f.b, "interface ")
	_emit_binding_ident(f, d.name)
	if d.type_parameters != nil {
		_emit_ts_type_parameter_declaration(f, d.type_parameters, force_tsx_comma = false)
	}
	if len(d.extends) > 0 {
		ir.doc_text(&f.b, " extends ")
		for ext, i in d.extends {
			if i > 0 {
				ir.doc_text(&f.b, ", ")
			}
			_emit_expr(f, ext.expression)
			if ext.type_arguments != nil {
				_emit_ts_type_parameter_instantiation(f, ext.type_arguments)
			}
		}
	}
	ir.doc_space(&f.b)
	_emit_ts_interface_body(f, d.body)
}

@(private = "file")
_emit_ts_interface_body :: proc "contextless" (f: ^Formatter, body: ^ast.Ts_Interface_Body) {
	if body == nil {
		ir.doc_text(&f.b, "{}")
		return
	}
	if len(body.body) == 0 {
		_emit_empty_delimited(f, "{", "}", body.span)
		return
	}

	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	prev_end := body.span.start + 1
	n := len(body.body)
	for sig, i in body.body {
		sig_ptr := _ts_signature_rawptr(sig)
		sig_span := ast.ts_signature_span(sig)

		if i > 0 {
			next_target := _first_unemitted_start_or(f, prev_end, sig_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		ign_r, _, _ := _emit_comments_in_range(f, prev_end, sig_span.start, .Leading)
		ign_l := _emit_leading_comments(f, sig_ptr, sig_span.start)

		force_semi := f.opts.semicolons == .Always ||
			(i + 1 < n && _ts_signature_starts_with_paren_or_bracket(body.body[i + 1]))

		if ign_r || ign_l {
			_emit_ignored_node(f, sig_span)
		} else {
			_emit_ts_signature(f, sig, force_semi)
		}

		_ = _emit_stmt_trailing_comments(f, sig_ptr, sig_span.end)
		prev_end = sig_span.end
	}

	close_pos := body.span.end - 1 if body.span.end > body.span.start else body.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "package")
_emit_ts_module_declaration :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Module_Declaration) {
	if d.declare {
		ir.doc_text(&f.b, "declare ")
	}
	switch d.kind {
	case .Namespace:
		ir.doc_text(&f.b, "namespace ")
	case .Module:
		ir.doc_text(&f.b, "module ")
	case .Global:
		ir.doc_text(&f.b, "global")
	}

	if d.kind != .Global {
		_emit_ts_module_name(f, d.name)
	}

	// Flatten nested dotted namespaces `namespace A.B.C { ... }`.
	cur := d
	for cur.body != nil {
		nested, is_nested := cur.body.(^ast.Ts_Module_Declaration)
		if !is_nested || nested == nil {
			break
		}
		ir.doc_text(&f.b, ".")
		_emit_ts_module_name(f, nested.name)
		cur = nested
	}

	if cur.body == nil {
		if cur.attributes != nil {
			ir.doc_space(&f.b)
			_emit_with_clause_from_ts(f, cur.attributes)
		}
		_emit_semi(f)
		return
	}

	if blk, is_blk := cur.body.(^ast.Ts_Module_Block); is_blk && blk != nil {
		ir.doc_space(&f.b)
		if len(blk.directives) == 0 && len(blk.body) == 0 {
			_emit_empty_delimited(f, "{", "}", blk.span)
			return
		}
		ir.doc_text(&f.b, "{")
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_hardline(&f.b)
		has_out, prev_end := _emit_directives_and_stmts(
			f,
			blk.directives,
			blk.body,
			blk.span.start + 1,
			blk.span.end - 1,
			false,
		)
		close_pos := blk.span.end - 1 if blk.span.end > blk.span.start else blk.span.end
		if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
			if has_out {
				ir.doc_hardline(&f.b)
			}
			_emit_dangling_comment_lines(f, prev_end, close_pos)
		}
		ir.doc_indent_end(&f.b, ind)
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, "}")
	}
}

@(private = "file")
_emit_ts_module_name :: proc "contextless" (f: ^Formatter, name: ast.Ts_Module_Decl_Name) {
	switch n in name {
	case ^ast.Binding_Ident:
		_emit_binding_ident(f, n)
	case ^ast.String_Literal:
		_emit_string_literal(f, n)
	case ^ast.Ident_Name:
		ir.doc_text(&f.b, n.name)
	}
}

@(private = "file")
_emit_with_clause_from_ts :: proc "contextless" (f: ^Formatter, wc: ^ast.With_Clause) {
	if wc == nil {
		return
	}
	if wc.keyword == .Assert {
		ir.doc_text(&f.b, "assert ")
	} else {
		ir.doc_text(&f.b, "with ")
	}
	ir.doc_text(&f.b, "{ ")
	for entry, i in wc.with_entries {
		if i > 0 {
			ir.doc_text(&f.b, ", ")
		}
		switch k in entry.key {
		case ^ast.Ident_Name:
			ir.doc_text(&f.b, k.name)
		case ^ast.String_Literal:
			_emit_string_literal(f, k)
		}
		ir.doc_text(&f.b, ": ")
		_emit_string_literal(f, entry.value)
	}
	ir.doc_text(&f.b, " }")
}

@(private = "package")
_emit_ts_import_equals_declaration :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Import_Equals_Declaration) {
	ir.doc_text(&f.b, "import ")
	if d.import_kind == .Type {
		ir.doc_text(&f.b, "type ")
	}
	_emit_binding_ident(f, d.name)
	ir.doc_text(&f.b, " = ")
	switch ref in d.module_reference {
	case ^ast.Ident_Ref:
		_emit_expr(f, ref)
	case ^ast.Ts_Qualified_Name:
		_emit_ts_qualified_name(f, ref)
	case ^ast.Ts_External_Module_Reference:
		ir.doc_text(&f.b, "require(")
		_emit_string_literal(f, ref.expression)
		ir.doc_text(&f.b, ")")
	}
	_emit_semi(f)
}

@(private = "package")
_emit_ts_export_assignment :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Export_Assignment) {
	ir.doc_text(&f.b, "export = ")
	_emit_expr(f, d.expression)
	_emit_semi(f)
}

@(private = "package")
_emit_ts_namespace_export_declaration :: proc "contextless" (f: ^Formatter, d: ^ast.Ts_Namespace_Export_Declaration) {
	ir.doc_text(&f.b, "export as namespace ")
	if d.name != nil {
		ir.doc_text(&f.b, d.name.name)
	}
	_emit_semi(f)
}

// =============================================================================
// TypeScript Signatures
// =============================================================================

@(private = "file")
_emit_ts_signature :: proc "contextless" (f: ^Formatter, sig: ast.Ts_Signature, emit_semi: bool) {
	switch s in sig {
	case ^ast.Ts_Property_Signature:
		if s.readonly {
			ir.doc_text(&f.b, "readonly ")
		}
		_emit_property_key(f, ast.ts_property_signature_key(s), s.computed)
		if s.optional {
			ir.doc_text(&f.b, "?")
		}
		if s.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, s.type_annotation)
		}
		if emit_semi {
			ir.doc_text(&f.b, ";")
		}

	case ^ast.Ts_Index_Signature:
		_emit_ts_index_signature(f, s, emit_semi)

	case ^ast.Ts_Call_Signature_Declaration:
		if s.type_parameters != nil {
			_emit_ts_type_parameter_declaration(f, s.type_parameters, force_tsx_comma = false)
		}
		_emit_formal_parameters(f, s.params, s.this_param)
		if s.return_type != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, s.return_type)
		}
		if emit_semi {
			ir.doc_text(&f.b, ";")
		}

	case ^ast.Ts_Construct_Signature_Declaration:
		ir.doc_text(&f.b, "new ")
		if s.type_parameters != nil {
			_emit_ts_type_parameter_declaration(f, s.type_parameters, force_tsx_comma = false)
		}
		_emit_formal_parameters(f, s.params, nil)
		if s.return_type != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, s.return_type)
		}
		if emit_semi {
			ir.doc_text(&f.b, ";")
		}

	case ^ast.Ts_Method_Signature:
		switch s.kind {
		case .Get:
			ir.doc_text(&f.b, "get ")
		case .Set:
			ir.doc_text(&f.b, "set ")
		case .Method:
		}
		_emit_property_key(f, s.key, s.computed)
		if s.optional {
			ir.doc_text(&f.b, "?")
		}
		if s.type_parameters != nil {
			_emit_ts_type_parameter_declaration(f, s.type_parameters, force_tsx_comma = false)
		}
		_emit_formal_parameters(f, s.params, s.this_param)
		if s.return_type != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, s.return_type)
		}
		if emit_semi {
			ir.doc_text(&f.b, ";")
		}
	}
}

@(private = "package")
_emit_ts_index_signature :: proc "contextless" (f: ^Formatter, s: ^ast.Ts_Index_Signature, emit_semi: bool) {
	if s.static {
		ir.doc_text(&f.b, "static ")
	}
	if s.readonly {
		ir.doc_text(&f.b, "readonly ")
	}
	ir.doc_text(&f.b, "[")
	for param, i in s.parameters {
		if i > 0 {
			ir.doc_text(&f.b, ", ")
		}
		ir.doc_text(&f.b, param.name)
		if param.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, param.type_annotation)
		}
	}
	ir.doc_text(&f.b, "]")
	if s.type_annotation != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, s.type_annotation)
	}
	if emit_semi {
		ir.doc_text(&f.b, ";")
	}
}

// =============================================================================
// Type Parameters & Type Arguments
// =============================================================================

@(private = "package")
_emit_ts_type_parameter_declaration :: proc "contextless" (
	f: ^Formatter,
	decl: ^ast.Ts_Type_Parameter_Declaration,
	force_tsx_comma: bool,
) {
	if decl == nil || len(decl.params) == 0 {
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "<")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	for &param, i in decl.params {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_emit_ts_type_parameter(f, &param)
	}

	if force_tsx_comma {
		ir.doc_text(&f.b, ",")
	} else {
		_emit_trailing_comma(f, g.id)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ">")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_ts_type_parameter :: proc "contextless" (f: ^Formatter, p: ^ast.Ts_Type_Parameter) {
	_ = _emit_leading_comments(f, rawptr(p), p.span.start)
	if .Const in p.flags {
		ir.doc_text(&f.b, "const ")
	}
	if .In in p.flags {
		ir.doc_text(&f.b, "in ")
	}
	if .Out in p.flags {
		ir.doc_text(&f.b, "out ")
	}
	_emit_binding_ident(f, p.name)
	if p.constraint != nil {
		ir.doc_text(&f.b, " extends ")
		_emit_ts_type(f, p.constraint)
	}
	if p.default_type != nil {
		ir.doc_text(&f.b, " = ")
		_emit_ts_type(f, p.default_type)
	}
	_ = _emit_trailing_comments(f, rawptr(p))
}

// Note: TypeScript forbids trailing commas in type argument instantiations `Foo<A, B>` (TS1009).
@(private = "package")
_emit_ts_type_parameter_instantiation :: proc "contextless" (
	f: ^Formatter,
	inst: ^ast.Ts_Type_Parameter_Instantiation,
) {
	if inst == nil || len(inst.params) == 0 {
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "<")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	for ty, i in inst.params {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_emit_ts_type(f, ty)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ">")
	ir.doc_group_end(&f.b, g)
}

// =============================================================================
// TypeScript Expressions (`as`, `satisfies`, `<T>x`, `x!`, `f<T>`)
// =============================================================================

@(private = "package")
_emit_ts_as_expr :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_As_Expr) {
	inner := _unwrap_parens_peek(e.expression)
	needs_paren := _expr_prec(inner) < .Compare
	_emit_child_expr(f, e.expression, wrap_parens = needs_paren)
	// Never put a newline before `as` (`[no LineTerminator here]`).
	ir.doc_text(&f.b, " as ")
	_emit_ts_type(f, e.type_annotation)
}

@(private = "package")
_emit_ts_satisfies_expr :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_Satisfies_Expr) {
	inner := _unwrap_parens_peek(e.expression)
	needs_paren := _expr_prec(inner) < .Compare
	_emit_child_expr(f, e.expression, wrap_parens = needs_paren)
	// Never put a newline before `satisfies` (`[no LineTerminator here]`).
	ir.doc_text(&f.b, " satisfies ")
	_emit_ts_type(f, e.type_annotation)
}

@(private = "package")
_emit_ts_type_assertion :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_Type_Assertion) {
	ir.doc_text(&f.b, "<")
	_emit_ts_type(f, e.type_annotation)
	ir.doc_text(&f.b, ">")
	inner := _unwrap_parens_peek(e.expression)
	needs_paren := _expr_prec(inner) < .Prefix
	_emit_child_expr(f, e.expression, wrap_parens = needs_paren)
}

@(private = "package")
_emit_ts_non_null_expr :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_Non_Null_Expr) {
	inner := _unwrap_parens_peek(e.expression)
	needs_paren := _expr_prec(inner) < .Call || _is_chain_expr(inner) || _is_jsx_expr(inner)
	_emit_child_expr(f, e.expression, wrap_parens = needs_paren)
	ir.doc_text(&f.b, "!")
}

@(private = "package")
_emit_ts_instantiation_expr :: proc "contextless" (f: ^Formatter, e: ^ast.Ts_Instantiation_Expr) {
	inner := _unwrap_parens_peek(e.expression)
	needs_paren := _expr_prec(inner) < .Call || _is_chain_expr(inner) || _is_jsx_expr(inner)
	_emit_child_expr(f, e.expression, wrap_parens = needs_paren)
	_emit_ts_type_parameter_instantiation(f, e.type_arguments)
}

// =============================================================================
// TypeScript Types (All 38 Ts_Type Variants)
// =============================================================================

@(private = "package")
_emit_ts_type :: proc "contextless" (f: ^Formatter, ty: ast.Ts_Type) {
	if ty == nil || f.b.oom_hit {
		return
	}
	_emit_ts_child_type(f, ty, wrap_parens = false)
}

@(private = "file", require_results)
_unwrap_ts_paren_peek :: proc "contextless" (ty: ast.Ts_Type) -> ast.Ts_Type {
	cur := ty
	for {
		p, is_p := cur.(^ast.Ts_Parenthesized_Type)
		if !is_p || p == nil {
			return cur
		}
		cur = p.type_annotation
	}
}

@(private = "file")
_emit_ts_child_type :: proc "contextless" (f: ^Formatter, ty: ast.Ts_Type, wrap_parens: bool) {
	if ty == nil || f.b.oom_hit {
		return
	}
	if p, is_p := ty.(^ast.Ts_Parenthesized_Type); is_p && p != nil {
		_ = _emit_leading_comments(f, rawptr(p), p.span.start)
		inner_span := ast.ts_type_span(p.type_annotation)
		if wrap_parens {
			ir.doc_text(&f.b, "(")
			_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
			_emit_ts_child_type(f, p.type_annotation, wrap_parens = false)
			_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
			ir.doc_text(&f.b, ")")
		} else {
			_, _, _ = _emit_comments_in_range(f, p.span.start + 1, inner_span.start, .Leading)
			_emit_ts_child_type(f, p.type_annotation, wrap_parens = false)
			_, _, _ = _emit_comments_in_range(f, inner_span.end, p.span.end - 1, .Trailing)
		}
		_ = _emit_trailing_comments(f, rawptr(p))
		return
	}

	if wrap_parens {
		ir.doc_text(&f.b, "(")
		_emit_ts_type_node(f, ty)
		ir.doc_text(&f.b, ")")
	} else {
		_emit_ts_type_node(f, ty)
	}
}

@(private = "file")
_emit_ts_type_node :: proc "contextless" (f: ^Formatter, ty: ast.Ts_Type) {
	if ty == nil || f.b.oom_hit {
		return
	}
	ptr := ast.ts_type_rawptr(ty)
	span := ast.ts_type_span(ty)
	_ = _emit_leading_comments(f, ptr, span.start)

	switch t in ty {
	case ^ast.Invalid_Ts_Type:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, t.span))
	case ^ast.Ts_Any_Keyword:
		ir.doc_text(&f.b, "any")
	case ^ast.Ts_BigInt_Keyword:
		ir.doc_text(&f.b, "bigint")
	case ^ast.Ts_Boolean_Keyword:
		ir.doc_text(&f.b, "boolean")
	case ^ast.Ts_Intrinsic_Keyword:
		ir.doc_text(&f.b, "intrinsic")
	case ^ast.Ts_Never_Keyword:
		ir.doc_text(&f.b, "never")
	case ^ast.Ts_Null_Keyword:
		ir.doc_text(&f.b, "null")
	case ^ast.Ts_Number_Keyword:
		ir.doc_text(&f.b, "number")
	case ^ast.Ts_Object_Keyword:
		ir.doc_text(&f.b, "object")
	case ^ast.Ts_String_Keyword:
		ir.doc_text(&f.b, "string")
	case ^ast.Ts_Symbol_Keyword:
		ir.doc_text(&f.b, "symbol")
	case ^ast.Ts_This_Type:
		ir.doc_text(&f.b, "this")
	case ^ast.Ts_Undefined_Keyword:
		ir.doc_text(&f.b, "undefined")
	case ^ast.Ts_Unknown_Keyword:
		ir.doc_text(&f.b, "unknown")
	case ^ast.Ts_Void_Keyword:
		ir.doc_text(&f.b, "void")

	case ^ast.Ts_Array_Type:
		inner := _unwrap_ts_paren_peek(t.element_type)
		_emit_ts_child_type(f, t.element_type, wrap_parens = _ts_type_needs_parens_in_array_or_index(inner))
		ir.doc_text(&f.b, "[]")

	case ^ast.Ts_Conditional_Type:
		inner_check := _unwrap_ts_paren_peek(t.check_type)
		inner_ext := _unwrap_ts_paren_peek(t.extends_type)
		g := ir.doc_group_begin(&f.b)
		_emit_ts_child_type(f, t.check_type, wrap_parens = _ts_type_needs_parens_in_cond_check(inner_check))
		ir.doc_text(&f.b, " extends ")
		_, ext_is_cond := inner_ext.(^ast.Ts_Conditional_Type)
		_emit_ts_child_type(f, t.extends_type, wrap_parens = ext_is_cond)
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_line(&f.b)
		ir.doc_text(&f.b, "? ")
		_emit_ts_type(f, t.true_type)
		ir.doc_line(&f.b)
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, t.false_type)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_group_end(&f.b, g)

	case ^ast.Ts_Constructor_Type:
		if t.is_abstract {
			ir.doc_text(&f.b, "abstract ")
		}
		ir.doc_text(&f.b, "new ")
		if t.type_parameters != nil {
			_emit_ts_type_parameter_declaration(f, t.type_parameters, force_tsx_comma = false)
		}
		_emit_formal_parameters(f, t.params, nil)
		ir.doc_text(&f.b, " => ")
		_emit_ts_type(f, t.return_type)

	case ^ast.Ts_Function_Type:
		if t.type_parameters != nil {
			_emit_ts_type_parameter_declaration(f, t.type_parameters, force_tsx_comma = false)
		}
		_emit_formal_parameters(f, t.params, t.this_param)
		ir.doc_text(&f.b, " => ")
		_emit_ts_type(f, t.return_type)

	case ^ast.Ts_Import_Type:
		ir.doc_text(&f.b, "import(")
		_emit_string_literal(f, t.source)
		if t.options != nil {
			ir.doc_text(&f.b, ", ")
			_emit_expr(f, t.options)
		}
		ir.doc_text(&f.b, ")")
		if t.qualifier != nil {
			ir.doc_text(&f.b, ".")
			_emit_ts_import_qualifier(f, t.qualifier)
		}
		if t.type_arguments != nil {
			_emit_ts_type_parameter_instantiation(f, t.type_arguments)
		}

	case ^ast.Ts_Indexed_Access_Type:
		inner := _unwrap_ts_paren_peek(t.object_type)
		_emit_ts_child_type(f, t.object_type, wrap_parens = _ts_type_needs_parens_in_array_or_index(inner))
		ir.doc_text(&f.b, "[")
		_emit_ts_type(f, t.index_type)
		ir.doc_text(&f.b, "]")

	case ^ast.Ts_Infer_Type:
		ir.doc_text(&f.b, "infer ")
		if t.type_parameter != nil {
			_emit_binding_ident(f, t.type_parameter.name)
			if t.type_parameter.constraint != nil {
				ir.doc_text(&f.b, " extends ")
				_emit_ts_type(f, t.type_parameter.constraint)
			}
		}

	case ^ast.Ts_Intersection_Type:
		g := ir.doc_group_begin(&f.b)
		for sub, i in t.types {
			if i > 0 {
				ir.doc_line(&f.b)
				ir.doc_text(&f.b, "& ")
			}
			inner := _unwrap_ts_paren_peek(sub)
			_emit_ts_child_type(f, sub, wrap_parens = _ts_type_needs_parens_in_intersection(inner))
		}
		ir.doc_group_end(&f.b, g)

	case ^ast.Ts_Union_Type:
		g := ir.doc_group_begin(&f.b)
		ind := ir.doc_indent_begin(&f.b)
		for sub, i in t.types {
			if i > 0 {
				ir.doc_line(&f.b)
				ir.doc_text(&f.b, "| ")
			}
			inner := _unwrap_ts_paren_peek(sub)
			_emit_ts_child_type(f, sub, wrap_parens = _ts_type_needs_parens_in_union(inner))
		}
		ir.doc_indent_end(&f.b, ind)
		ir.doc_group_end(&f.b, g)

	case ^ast.Ts_Literal_Type:
		switch lit in t.literal {
		case ^ast.Boolean_Literal:
			ir.doc_text(&f.b, "true" if lit.value else "false")
		case ^ast.Numeric_Literal:
			raw := lit.raw if len(lit.raw) > 0 else _slice(f, lit.span)
			ir.doc_text(&f.b, raw)
		case ^ast.BigInt_Literal:
			raw := lit.raw if len(lit.raw) > 0 else _slice(f, lit.span)
			ir.doc_text(&f.b, raw)
		case ^ast.String_Literal:
			_emit_string_literal(f, lit)
		case ^ast.Template_Literal:
			_emit_template_literal(f, lit)
		case ^ast.Unary_Expr:
			_emit_expr(f, lit)
		}

	case ^ast.Ts_Mapped_Type:
		g := ir.doc_group_begin(&f.b)
		ir.doc_text(&f.b, "{")
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_line(&f.b)

		switch t.readonly {
		case .None:
		case .True:
			ir.doc_text(&f.b, "readonly ")
		case .Plus:
			ir.doc_text(&f.b, "+readonly ")
		case .Minus:
			ir.doc_text(&f.b, "-readonly ")
		}

		ir.doc_text(&f.b, "[")
		if t.type_parameter != nil {
			_emit_binding_ident(f, t.type_parameter.name)
			if t.type_parameter.constraint != nil {
				ir.doc_text(&f.b, " in ")
				_emit_ts_type(f, t.type_parameter.constraint)
			}
		}
		if t.name_type != nil {
			ir.doc_text(&f.b, " as ")
			_emit_ts_type(f, t.name_type)
		}
		ir.doc_text(&f.b, "]")

		switch t.optional {
		case .None:
		case .True:
			ir.doc_text(&f.b, "?")
		case .Plus:
			ir.doc_text(&f.b, "+?")
		case .Minus:
			ir.doc_text(&f.b, "-?")
		}

		if t.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, t.type_annotation)
		}
		if f.opts.semicolons == .Always {
			ir.doc_text(&f.b, ";")
		}

		ir.doc_indent_end(&f.b, ind)
		ir.doc_line(&f.b)
		ir.doc_text(&f.b, "}")
		ir.doc_group_end(&f.b, g)

	case ^ast.Ts_Named_Tuple_Member:
		if t.label != nil {
			ir.doc_text(&f.b, t.label.name)
		}
		if t.optional {
			ir.doc_text(&f.b, "?")
		}
		ir.doc_text(&f.b, ": ")
		_emit_ts_tuple_elem(f, t.element_type)

	case ^ast.Ts_Parenthesized_Type:
		_emit_ts_child_type(f, t.type_annotation, wrap_parens = false)

	case ^ast.Ts_Template_Literal_Type:
		ir.doc_text(&f.b, "`")
		n_q := len(t.quasis)
		n_t := len(t.types)
		for i in 0 ..< n_q {
			_emit_template_quasi(f, t.quasis[i].raw)
			if i < n_t {
				ir.doc_text(&f.b, "${")
				_emit_ts_type(f, t.types[i])
				ir.doc_text(&f.b, "}")
			}
		}
		ir.doc_text(&f.b, "`")

	case ^ast.Ts_Tuple_Type:
		if len(t.element_types) == 0 {
			_emit_empty_delimited(f, "[", "]", t.span)
			return
		}
		g := ir.doc_group_begin(&f.b)
		ir.doc_text(&f.b, "[")
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)

		last_is_rest := false
		for elem, i in t.element_types {
			if i > 0 {
				ir.doc_text(&f.b, ",")
				ir.doc_line(&f.b)
			}
			_, last_is_rest = elem.(^ast.Ts_Rest_Type)
			_emit_ts_tuple_elem(f, elem)
		}
		if !last_is_rest {
			_emit_trailing_comma(f, g.id)
		}

		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
		ir.doc_text(&f.b, "]")
		ir.doc_group_end(&f.b, g)

	case ^ast.Ts_Type_Literal:
		_emit_ts_type_literal(f, t)

	case ^ast.Ts_Type_Operator:
		switch t.op {
		case .Keyof:
			ir.doc_text(&f.b, "keyof ")
		case .Unique:
			ir.doc_text(&f.b, "unique ")
		case .Readonly:
			ir.doc_text(&f.b, "readonly ")
		}
		inner := _unwrap_ts_paren_peek(t.type_annotation)
		_emit_ts_child_type(f, t.type_annotation, wrap_parens = _ts_type_needs_parens_in_operator(inner))

	case ^ast.Ts_Type_Predicate:
		if t.asserts {
			ir.doc_text(&f.b, "asserts ")
		}
		switch pn in t.parameter_name {
		case ^ast.Ident_Name:
			ir.doc_text(&f.b, pn.name)
		case ^ast.Ts_This_Type:
			ir.doc_text(&f.b, "this")
		}
		if t.type_annotation != nil {
			ir.doc_text(&f.b, " is ")
			_emit_ts_type(f, t.type_annotation)
		}

	case ^ast.Ts_Type_Query:
		ir.doc_text(&f.b, "typeof ")
		switch en in t.expr_name {
		case ^ast.Ident_Ref:
			ir.doc_text(&f.b, en.name)
		case ^ast.Ts_Qualified_Name:
			_emit_ts_qualified_name(f, en)
		case ^ast.This_Expr:
			ir.doc_text(&f.b, "this")
		case ^ast.Ts_Import_Type:
			_emit_ts_type(f, en)
		}
		if t.type_arguments != nil {
			_emit_ts_type_parameter_instantiation(f, t.type_arguments)
		}

	case ^ast.Ts_Type_Reference:
		_emit_ts_type_name(f, ast.ts_type_ref_name(t))
		if t.type_arguments != nil {
			_emit_ts_type_parameter_instantiation(f, t.type_arguments)
		}

	case ^ast.Jsdoc_Nullable_Type:
		if t.postfix {
			_emit_ts_type(f, t.type_annotation)
			ir.doc_text(&f.b, "?")
		} else {
			ir.doc_text(&f.b, "?")
			_emit_ts_type(f, t.type_annotation)
		}

	case ^ast.Jsdoc_Non_Nullable_Type:
		if t.postfix {
			_emit_ts_type(f, t.type_annotation)
			ir.doc_text(&f.b, "!")
		} else {
			ir.doc_text(&f.b, "!")
			_emit_ts_type(f, t.type_annotation)
		}

	case ^ast.Jsdoc_Unknown_Type:
		ir.doc_text(&f.b, "?")
	}

	_ = _emit_trailing_comments(f, ptr)
}

@(private = "file")
_emit_ts_type_literal :: proc "contextless" (f: ^Formatter, lit: ^ast.Ts_Type_Literal) {
	if len(lit.members) == 0 {
		_emit_empty_delimited(f, "{", "}", lit.span)
		return
	}

	first_span := ast.ts_signature_span(lit.members[0])
	force_break := _has_newline_between(f.src, f.base_offset, lit.span.start + 1, first_span.start)

	g := ir.doc_hard_group_begin(&f.b) if force_break else ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)

	n := len(lit.members)
	prev_end := lit.span.start + 1
	for sig, i in lit.members {
		sig_ptr := _ts_signature_rawptr(sig)
		sig_span := ast.ts_signature_span(sig)

		if i > 0 {
			next_target := _first_unemitted_start_or(f, prev_end, sig_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_line(&f.b)
			}
		}

		_, _, _ = _emit_comments_in_range(f, prev_end, sig_span.start, .Leading)
		_ = _emit_leading_comments(f, sig_ptr, sig_span.start)

		// Emit signature without trailing semi, then handle flat vs broken semi cleanly.
		_emit_ts_signature(f, sig, emit_semi = false)
		if i + 1 < n {
			if f.opts.semicolons == .Always || _ts_signature_starts_with_paren_or_bracket(lit.members[i + 1]) {
				ir.doc_text(&f.b, ";")
			} else {
				// Flat single-line requires `;` separator between members, broken omits it in As_Needed mode.
				ir.doc_if_break_text(&f.b, "", ";", g.id)
			}
		} else if f.opts.semicolons == .Always {
			ir.doc_if_break_text(&f.b, ";", "", g.id)
		}

		_ = _emit_trailing_comments(f, sig_ptr)
		prev_end = sig_span.end
	}

	close_pos := lit.span.end - 1 if lit.span.end > lit.span.start else lit.span.end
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
_emit_ts_tuple_elem :: proc "contextless" (f: ^Formatter, elem: ast.Ts_Tuple_Elem) {
	if opt, is_opt := elem.(^ast.Ts_Optional_Type); is_opt && opt != nil {
		_ = _emit_leading_comments(f, rawptr(opt), opt.span.start)
		inner := _unwrap_ts_paren_peek(opt.type_annotation)
		_emit_ts_child_type(f, opt.type_annotation, wrap_parens = _ts_type_needs_parens_in_array_or_index(inner))
		ir.doc_text(&f.b, "?")
		_ = _emit_trailing_comments(f, rawptr(opt))
		return
	}
	if rest, is_rest := elem.(^ast.Ts_Rest_Type); is_rest && rest != nil {
		_ = _emit_leading_comments(f, rawptr(rest), rest.span.start)
		ir.doc_text(&f.b, "...")
		_emit_ts_type(f, rest.type_annotation)
		_ = _emit_trailing_comments(f, rawptr(rest))
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(elem); ok {
		_emit_ts_type(f, ty)
	}
}

@(private = "package")
_emit_ts_type_name :: proc "contextless" (f: ^Formatter, name: ast.Ts_Type_Name) {
	switch n in name {
	case ^ast.Ident_Ref:
		if n != nil {
			ir.doc_text(&f.b, n.name)
		}
	case ^ast.Ts_Qualified_Name:
		_emit_ts_qualified_name(f, n)
	case ^ast.This_Expr:
		ir.doc_text(&f.b, "this")
	}
}

@(private = "file")
_emit_ts_qualified_name :: proc "contextless" (f: ^Formatter, q: ^ast.Ts_Qualified_Name) {
	if q == nil {
		return
	}
	_emit_ts_type_name(f, q.left)
	ir.doc_text(&f.b, ".")
	if q.right != nil {
		ir.doc_text(&f.b, q.right.name)
	}
}

@(private = "file")
_emit_ts_import_qualifier :: proc "contextless" (f: ^Formatter, q: ast.Ts_Import_Type_Qualifier) {
	switch x in q {
	case ^ast.Ident_Name:
		if x != nil {
			ir.doc_text(&f.b, x.name)
		}
	case ^ast.Ts_Import_Type_Qualified_Name:
		if x != nil {
			_emit_ts_import_qualifier(f, x.left)
			ir.doc_text(&f.b, ".")
			if x.right != nil {
				ir.doc_text(&f.b, x.right.name)
			}
		}
	}
}

// =============================================================================
// TS Type Precedence Helpers
// =============================================================================

@(private = "file", require_results)
_ts_type_needs_parens_in_array_or_index :: proc "contextless" (t: ast.Ts_Type) -> bool {
	#partial switch _ in t {
	case ^ast.Ts_Union_Type,
	     ^ast.Ts_Intersection_Type,
	     ^ast.Ts_Function_Type,
	     ^ast.Ts_Constructor_Type,
	     ^ast.Ts_Conditional_Type,
	     ^ast.Ts_Type_Operator,
	     ^ast.Ts_Infer_Type,
	     ^ast.Ts_Type_Predicate,
	     ^ast.Jsdoc_Nullable_Type,
	     ^ast.Jsdoc_Non_Nullable_Type:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_type_needs_parens_in_intersection :: proc "contextless" (t: ast.Ts_Type) -> bool {
	#partial switch _ in t {
	case ^ast.Ts_Union_Type,
	     ^ast.Ts_Function_Type,
	     ^ast.Ts_Constructor_Type,
	     ^ast.Ts_Conditional_Type,
	     ^ast.Ts_Infer_Type,
	     ^ast.Ts_Type_Predicate:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_type_needs_parens_in_union :: proc "contextless" (t: ast.Ts_Type) -> bool {
	#partial switch _ in t {
	case ^ast.Ts_Function_Type,
	     ^ast.Ts_Constructor_Type,
	     ^ast.Ts_Conditional_Type,
	     ^ast.Ts_Infer_Type,
	     ^ast.Ts_Type_Predicate:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_type_needs_parens_in_operator :: proc "contextless" (t: ast.Ts_Type) -> bool {
	#partial switch _ in t {
	case ^ast.Ts_Union_Type,
	     ^ast.Ts_Intersection_Type,
	     ^ast.Ts_Function_Type,
	     ^ast.Ts_Constructor_Type,
	     ^ast.Ts_Conditional_Type,
	     ^ast.Ts_Infer_Type,
	     ^ast.Ts_Type_Predicate:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_type_needs_parens_in_cond_check :: proc "contextless" (t: ast.Ts_Type) -> bool {
	#partial switch _ in t {
	case ^ast.Ts_Conditional_Type,
	     ^ast.Ts_Function_Type,
	     ^ast.Ts_Constructor_Type,
	     ^ast.Ts_Infer_Type:
		return true
	}
	return false
}

@(private = "file", require_results)
_ts_signature_rawptr :: proc "contextless" (s: ast.Ts_Signature) -> rawptr {
	switch x in s {
	case ^ast.Ts_Index_Signature:
		return rawptr(x)
	case ^ast.Ts_Property_Signature:
		return rawptr(x)
	case ^ast.Ts_Call_Signature_Declaration:
		return rawptr(x)
	case ^ast.Ts_Construct_Signature_Declaration:
		return rawptr(x)
	case ^ast.Ts_Method_Signature:
		return rawptr(x)
	}
	return nil
}

@(private = "file", require_results)
_ts_signature_starts_with_paren_or_bracket :: proc "contextless" (s: ast.Ts_Signature) -> bool {
	switch x in s {
	case ^ast.Ts_Index_Signature:
		return !x.readonly && !x.static
	case ^ast.Ts_Property_Signature:
		return !x.readonly && x.computed
	case ^ast.Ts_Call_Signature_Declaration:
		return x.type_parameters == nil
	case ^ast.Ts_Construct_Signature_Declaration:
		return false
	case ^ast.Ts_Method_Signature:
		return x.kind == .Method && x.computed
	}
	return false
}
