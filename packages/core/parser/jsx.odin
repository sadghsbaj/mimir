#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"

// Internal discriminant for parsed closing tags (`</Foo>` or `</>`).
@(private = "file")
_Jsx_Closing_Kind :: enum u8 {
	None     = 0,
	Element  = 1,
	Fragment = 2,
}

// Parse a JSX element or fragment starting at `<`.
@(require_results)
parse_jsx_expression :: proc(p: ^Parser) -> ast.Expr {
	start := cur_start(p)
	bump_any(p) // consume `<`
	return parse_jsx_expression_after_l_angle(p, start)
}

// Parse a JSX element or fragment after `<` has been consumed.
@(require_results)
parse_jsx_expression_after_l_angle :: proc(p: ^Parser, start: u32) -> ast.Expr {
	k := cur_kind(p)
	expr: ast.Expr
	if k == .R_Angle {
		expr = parse_jsx_fragment(p, start, false)
	} else if lexer.kind_is_identifier_name(k) {
		expr = parse_jsx_element(p, start, false)
	} else {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return make_invalid_expr(p, tok_span, last_diag_idx(p))
	}
	_check_adjacent_jsx_elements(p)
	return expr
}

// Parse a JSX element or fragment operand.
// In `.jsx`, JSX is a PrimaryExpression so member/call/subscript suffixes (`<C />.props`) parse.
// In `.tsx`, JSX ends at its closing tag (`<C />.props` is a syntax error, matching TS & Oxc).
@(require_results)
parse_jsx_operand :: proc(p: ^Parser) -> ast.Expr {
	if is_ts(p) {
		return parse_jsx_expression(p)
	}
	start := cur_start(p)
	leading_pure := take_pure_comment(p)
	elem := parse_jsx_expression(p)
	k := cur_kind(p)
	if k != .Dot && k != .L_Brack && k != .L_Paren && k != .Question_Dot && k != .No_Sub_Template && k != .Template_Head {
		return elem
	}
	return parse_lhs_expression_rest(p, elem, start, false, leading_pure)
}

// Report a fatal error when a top-level JSX element/fragment is immediately followed by `<`
// (unwrapped adjacent JSX elements, e.g. `<div /><span />` or `<div /> < 5`).
@(private = "file")
_check_adjacent_jsx_elements :: #force_inline proc(p: ^Parser) {
	if at(p, .L_Angle) && !has_fatal_error(p) {
		_ = _fail_or_error(
			p,
			diag.Diagnostic{
				span     = lexer.token_span(p.cur_tok),
				code     = diag.DIAG_P_JSX_ADJACENT_ELEMENTS,
				severity = .Error,
				tag      = "adjacent_jsx_elements",
				hint     = "wrap_in_fragment",
			},
		)
	}
}

// Single-pass zero-checkpoint TSX disambiguation at `<` in AssignmentExpression position:
// `<T>` -> JSX; `<T,>()` / `<T = U>()` / `<T extends U>()` / `<const T,>()` -> generic arrow;
// `<div extends />` / `<div extends={x} />` / `<div extends>t</div>` -> JSX;
// `<div extends foo />` -> committed generic arrow (syntax error in TSX);
// `<await extends disabled />` in async fn / `<yield extends disabled />` in generator -> JSX.
// Takes 0 checkpoints for all normal JSX (`<div>`, `<Card ...>`, `<>`) and all `<T,>` / `<T = U>`
// / `<T extends U>` generic arrows; only checkpoints on rare `<const ...>`.
// Returns `(expr, is_arrow)`.
@(require_results)
parse_jsx_expression_or_generic_arrow_function :: proc(
	p: ^Parser,
	start: u32,
	has_nse: bool,
	nse_start: u32,
	nse_end: u32,
) -> (
	ast.Expr,
	bool,
) {
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `<`
	tok := p.cur_tok
	k := tok.kind

	// `<T`: either a JSX element name or a type parameter name.
	if is_binding_identifier(p, k) {
		escaped := lexer.token_is_escaped(tok)
		ident_str := cur_ident_str(p) if intrinsics.unlikely(escaped) else ""
		contains_dash := continue_lex_jsx_identifier(p)
		name_span := lexer.token_span(p.cur_tok)
		name := cur_src(p)
		bump_any(p)

		next_k := cur_kind(p)
		if intrinsics.unlikely((next_k == .Comma || next_k == .Eq || next_k == .Extends) && !contains_dash) {
			is_arrow := true
			if next_k == .Extends {
				after_ext := peek_token(p).kind
				// `<div extends={x}>`, `<div extends>`, `<div extends />` are JSX attributes.
				if after_ext == .Eq || after_ext == .R_Angle || after_ext == .Slash {
					is_arrow = false
				}
			}
			if is_arrow {
				first_name := ident_str if escaped else name
				arrow := parse_committed_generic_arrow_after_first_param(
					p,
					start,
					open_span,
					k,
					name_span,
					first_name,
					false,
					has_nse,
				)
				if intrinsics.unlikely(has_nse) {
					lexer.trivia_mark_no_side_effects_comments_applied(&p.lex.trivia, nse_start, nse_end)
				}
				return arrow, true
			}
		}

		// Unambiguously a JSX element: continue without checkpointing, rewinding, or double-lexing.
		if intrinsics.unlikely(escaped) {
			_ = error_at(
				p,
				diag.DIAG_P_JSX_ESCAPED_IDENT,
				name_span,
				"escaped_jsx_identifier",
				found = name,
			)
		}
		elem_name := _parse_jsx_element_name_rest(p, name_span, name, contains_dash, false)
		elem := _parse_jsx_element_rest(p, start, elem_name, false)
		_check_adjacent_jsx_elements(p)
		return elem, false
	}

	// `<const T,>() => ...` or a JSX element literally named `<const />`.
	if intrinsics.unlikely(k == .Const) {
		cp := checkpoint(p)
		bump_any(p) // consume `const`
		if !at(p, .Eof) && !at(p, .Host_Stop) {
			bump_any(p) // consume putative type parameter name
		}
		if is_generic_arrow_after_jsx_name(p) {
			rewind(p, cp)
			arrow := parse_committed_generic_arrow_after_l_angle(p, start, open_span, false, has_nse)
			if intrinsics.unlikely(has_nse) {
				lexer.trivia_mark_no_side_effects_comments_applied(&p.lex.trivia, nse_start, nse_end)
			}
			return arrow, true
		}
		rewind(p, cp)
		return parse_jsx_expression_after_l_angle(p, start), false
	}

	// `<>`, `<this.a />`, `<await extends disabled />` (in async), `<yield extends disabled />` (in generator), etc.
	return parse_jsx_expression_after_l_angle(p, start), false
}

// Decide after `<Name` (cursor on token after `Name`) whether a TSX `<` begins a generic arrow
// function's type parameters rather than a JSX element. Moves past `extends` when checking it.
@(require_results)
is_generic_arrow_after_jsx_name :: #force_inline proc(p: ^Parser) -> bool {
	#partial switch cur_kind(p) {
	case .Comma, .Eq:
		return true
	case .Extends:
		bump_any(p) // consume `extends`
		next := cur_kind(p)
		// `<div extends={x}>`, `<div extends>`, `<div extends />` are JSX attributes.
		if next == .Eq || next == .R_Angle || next == .Slash {
			return false
		}
		// `<T extends U` always commits to type parameters in TSX (matching TS & Oxc).
		return true
	}
	return false
}

// --- JSX Fragment & Element ---

// Parse `<> children </>` after `<` has been consumed (cursor at `>`).
@(require_results)
parse_jsx_fragment :: proc(
	p: ^Parser,
	start: u32,
	in_jsx_child: bool,
) -> ^ast.Jsx_Fragment {
	if !enter_depth(p) {
		return alloc_node(
			p,
			ast.Jsx_Fragment{
				span         = sp.empty_at(start),
				opening_span = sp.empty_at(start),
				closing_span = sp.empty_at(start),
			},
			.Jsx_Fragment,
		)
	}
	defer exit_depth(p)

	advance_for_jsx_child(p) // consume `>` and lex first JSX child
	open_span := end_span(p, start)
	closing_el: ast.Jsx_Closing_Element = ---
	children: []ast.Jsx_Child
	close_frag_span: sp.Span
	close_kind := _parse_jsx_children_and_closing_into(p, in_jsx_child, &closing_el, &children, &close_frag_span)

	close_span: sp.Span
	switch close_kind {
	case .Fragment:
		close_span = close_frag_span
	case .Element:
		_emit_jsx_tag_mismatch(
			p,
			open_span,
			ast.jsx_element_name_span(closing_el.name),
			"<>",
			_span_src(p, ast.jsx_element_name_span(closing_el.name)),
			false,
		)
		close_span = closing_el.span
	case .None:
		close_span = sp.empty_at(cur_start(p))
	}

	return alloc_node(
		p,
		ast.Jsx_Fragment{
			span         = span_enclosing(end_span(p, start), open_span, close_span),
			opening_span = open_span,
			closing_span = close_span,
			children     = children,
		},
		.Jsx_Fragment,
	)
}

// Parse `<Name ... />` or `<Name ...>children</Name>` after `<` has been consumed.
@(require_results)
parse_jsx_element :: proc(
	p: ^Parser,
	start: u32,
	in_jsx_child: bool,
) -> ^ast.Jsx_Element {
	name := _parse_jsx_element_name(p, false)
	return _parse_jsx_element_rest(p, start, name, in_jsx_child)
}

@(private = "file", require_results)
_parse_jsx_element_rest :: proc(
	p: ^Parser,
	start: u32,
	name: ast.Jsx_Element_Name,
	in_jsx_child: bool,
) -> ^ast.Jsx_Element {
	if !enter_depth(p) {
		open_el := ast.Jsx_Opening_Element{
			span         = sp.empty_at(start),
			self_closing = true,
			name         = name,
		}
		return alloc_jsx_element(p, sp.empty_at(start), false, open_el, {}, nil)
	}
	defer exit_depth(p)

	el := alloc_jsx_element_slot(p)

	_parse_jsx_opening_element_into(p, start, name, in_jsx_child, &el.opening_element)

	if !el.opening_element.self_closing && !has_fatal_error(p) {
		close_frag_span: sp.Span
		close_kind := _parse_jsx_children_and_closing_into(
			p,
			in_jsx_child,
			&el.closing_element,
			&el.children,
			&close_frag_span,
		)

		if intrinsics.likely(close_kind == .Element) {
			if !jsx_element_name_eq(el.opening_element.name, el.closing_element.name) {
				open_name_span := ast.jsx_element_name_span(el.opening_element.name)
				close_name_span := ast.jsx_element_name_span(el.closing_element.name)
				_emit_jsx_tag_mismatch(
					p,
					open_name_span,
					close_name_span,
					_span_src(p, open_name_span),
					_span_src(p, close_name_span),
					false,
				)
			}
			el.has_closing = true
		} else {
			el.has_closing = false
			el.closing_element = {}
			if close_kind == .Fragment && !has_fatal_error(p) {
				open_name_span := ast.jsx_element_name_span(el.opening_element.name)
				_emit_jsx_tag_mismatch(
					p,
					open_name_span,
					close_frag_span,
					_span_src(p, open_name_span),
					"</>",
					true,
				)
			}
		}
	} else {
		el.children = nil
		el.has_closing = false
		el.closing_element = {}
	}

	el_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		el_span = enclose_span(el_span, el.opening_element.span)
		if el.has_closing {
			el_span = enclose_span(el_span, el.closing_element.span)
		}
	}
	el.span = el_span
	return el
}

@(private = "file")
_parse_jsx_opening_element_into :: #force_inline proc(
	p: ^Parser,
	start: u32,
	name: ast.Jsx_Element_Name,
	in_jsx_child: bool,
	out: ^ast.Jsx_Opening_Element,
) {
	// Generic JSX element type arguments in TSX: `<List<Item> ... />`.
	type_args: ^ast.Ts_Type_Parameter_Instantiation
	k := cur_kind(p)
	if is_ts(p) && intrinsics.unlikely(k == .L_Angle || k == .Shift_Left || k == .Shift_Left_Eq) {
		type_args = _try_parse_jsx_type_arguments(p)
		k = cur_kind(p)
	}

	attrs: []ast.Jsx_Attribute_Item
	self_closing := false
	// Zero-attribute fast-exit: `>` or `/>` directly after tag name skips attribute Small_Buf init.
	if k == .R_Angle {
		advance_for_jsx_child(p)
	} else if k == .Slash {
		self_closing = true
		bump_any(p)
		if in_jsx_child {
			_ = expect_jsx_child(p, .R_Angle)
		} else {
			_ = expect(p, .R_Angle)
		}
	} else {
		if k != .L_Angle && k != .Eof && k != .Host_Stop {
			attrs = _parse_jsx_attributes(p)
		}
		self_closing = eat(p, .Slash)
		if !self_closing || in_jsx_child {
			_ = expect_jsx_child(p, .R_Angle)
		} else {
			_ = expect(p, .R_Angle)
		}
	}

	open_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		open_span = enclose_span(open_span, ast.jsx_element_name_span(name))
		if type_args != nil {
			open_span = enclose_span(open_span, type_args.span)
		}
	}
	out.span = open_span
	out.name = name
	out.type_arguments = type_args
	out.attributes = attrs
	out.self_closing = self_closing
}

@(private = "file", require_results)
_try_parse_jsx_type_arguments :: proc(p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
	cp := checkpoint(p)
	args := parse_ts_type_arguments(p)
	failed := args == nil || has_fatal_error(p)
	if !failed && p.bag != nil && len(p.bag.items) > cp.lex_cp.diag_len {
		failed = true
	}
	if failed {
		rewind(p, cp)
		return nil
	}
	return args
}

// --- JSX Element Names ---

@(private = "file", require_results)
_parse_jsx_element_name :: proc(p: ^Parser, from_ident_name: bool) -> ast.Jsx_Element_Name {
	k := cur_kind(p)
	if !lexer.kind_is_identifier_name(k) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}
	}
	is_this := k == .This
	span, name, contains_dash := _bump_jsx_identifier_ident_name(p)
	if from_ident_name {
		is_this = !contains_dash && len(name) == 4 && name == "this"
	}
	return _parse_jsx_element_name_rest(p, span, name, contains_dash, is_this)
}

@(private = "file", require_results)
_parse_jsx_element_name_rest :: #force_inline proc(
	p: ^Parser,
	span: sp.Span,
	name: string,
	contains_dash: bool,
	is_this: bool,
) -> ast.Jsx_Element_Name {
	// `<namespace:property />`
	if intrinsics.unlikely(at(p, .Colon)) {
		advance_ident_name(p)
		ns := ast.Jsx_Identifier{span = span, name = name}
		prop, _ := _parse_jsx_identifier(p)
		return alloc_node(
			p,
			ast.Jsx_Namespaced_Name{
				span      = span_enclosing(end_span(p, span.start), ns.span, prop.span),
				namespace = ns,
				name      = prop,
			},
			.Jsx_Namespaced_Name,
		)
	}

	// `<member.foo.bar />`
	if intrinsics.unlikely(at(p, .Dot)) {
		return _parse_jsx_member_expression(p, span, name, is_this)
	}

	// Tag name classification (Oxc / Babel / React parity):
	// Component reference (`^Ident_Ref`) iff no hyphen AND starts with A-Z, `_`, `$`, or non-ASCII.
	// `this` -> `^This_Expr`; everything else (`div`, `my-element`) -> `Jsx_Identifier`.
	is_reference := !contains_dash && len(name) > 0 && (name[0] >= 0x80 || name[0] < 'a')
	if is_reference {
		return alloc_ident_ref(p, span, name)
	}
	if intrinsics.unlikely(is_this && !contains_dash) {
		return alloc_node(p, ast.This_Expr{span = span}, .This_Expr)
	}
	return ast.Jsx_Identifier{span = span, name = name}
}

@(private = "file", require_results)
_parse_jsx_member_expression :: proc(
	p: ^Parser,
	object_span: sp.Span,
	object_name: string,
	is_this: bool,
) -> ^ast.Jsx_Member_Expression {
	object: ast.Jsx_Member_Expression_Object
	if is_this {
		object = alloc_node(p, ast.This_Expr{span = object_span}, .This_Expr)
	} else {
		object = alloc_ident_ref(p, object_span, object_name)
	}

	start := object_span.start
	cur_span := object_span
	property: ast.Jsx_Identifier
	has_property := false

	for at(p, .Dot) && !has_fatal_error(p) {
		advance_ident_name(p)
		if has_property {
			object = alloc_node(
				p,
				ast.Jsx_Member_Expression{
					span     = cur_span,
					object   = object,
					property = property,
				},
				.Jsx_Member_Expression,
			)
		}

		ident, contains_dash := _parse_jsx_identifier(p)
		if contains_dash && !has_fatal_error(p) {
			_ = _fail_or_error(
				p,
				diag.Diagnostic{
					span     = ident.span,
					code     = diag.DIAG_P_JSX_HYPHEN_IN_MEMBER_EXPR,
					severity = .Error,
					tag      = "jsx_hyphen_in_member_expr",
					expected = "identifier_without_hyphen",
					found    = ident.name,
				},
			)
			return alloc_node(
				p,
				ast.Jsx_Member_Expression{
					span     = span_enclosing(end_span(p, start), ast.jsx_member_expr_object_span(object), ident.span),
					object   = object,
					property = ident,
				},
				.Jsx_Member_Expression,
			)
		}
		property = ident
		has_property = true
		cur_span = span_enclosing(end_span(p, start), ast.jsx_member_expr_object_span(object), ident.span)
	}

	if !has_property {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		property = ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}
	}

	return alloc_node(
		p,
		ast.Jsx_Member_Expression{
			span     = span_enclosing(end_span(p, start), ast.jsx_member_expr_object_span(object), property.span),
			object   = object,
			property = property,
		},
		.Jsx_Member_Expression,
	)
}

// --- JSX Children & Closing Tag ---

@(private = "file", require_results)
_parse_jsx_children_and_closing_into :: proc(
	p: ^Parser,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_children: ^[]ast.Jsx_Child,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	// Zero-child fast-exit (`</...>` immediately after `>`) before initializing Small_Buf.
	if !has_fatal_error(p) && cur_kind(p) == .L_Angle {
		first_start := cur_start(p)
		bump_any(p) // consume `<`
		first_k := cur_kind(p)
		if first_k == .Slash {
			advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
			out_children^ = nil
			close_kind, close_span := _parse_jsx_closing_into(p, first_start, in_jsx_child, closing_out)
			if close_kind == .Fragment {
				out_frag_span^ = close_span
			}
			return close_kind
		}
		children: Small_Buf(ast.Jsx_Child, 8) = ---
		small_buf_init(&children)
		if first_k == .R_Angle {
			frag := parse_jsx_fragment(p, first_start, true)
			if slot := small_buf_push_slot(&children, p.a); intrinsics.likely(slot != nil) {
				slot.span = frag.span
				slot.payload.fragment = frag
				slot.kind = .Fragment
				slot.only_trivia = false
			}
		} else if lexer.kind_is_identifier_name(first_k) {
			elem := parse_jsx_element(p, first_start, true)
			if slot := small_buf_push_slot(&children, p.a); intrinsics.likely(slot != nil) {
				slot.span = elem.span
				slot.payload.element = elem
				slot.kind = .Element
				slot.only_trivia = false
			}
		} else {
			unexpected(p)
			out_children^ = nil
			return .None
		}
		return _parse_jsx_children_loop_into(p, &children, in_jsx_child, closing_out, out_children, out_frag_span)
	}

	children: Small_Buf(ast.Jsx_Child, 8) = ---
	small_buf_init(&children)
	return _parse_jsx_children_loop_into(p, &children, in_jsx_child, closing_out, out_children, out_frag_span)
}

@(private = "file", require_results)
_parse_jsx_children_loop_into :: #force_inline proc(
	p: ^Parser,
	children: ^Small_Buf(ast.Jsx_Child, 8),
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_children: ^[]ast.Jsx_Child,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	for {
		if has_fatal_error(p) {
			out_children^ = small_buf_finish(p, children)
			return .None
		}

		#partial switch cur_kind(p) {
		case .L_Angle:
			start := cur_start(p)
			bump_any(p) // consume `<`
			k := cur_kind(p)
			if k == .R_Angle {
				frag := parse_jsx_fragment(p, start, true)
				if slot := small_buf_push_slot(children, p.a); intrinsics.likely(slot != nil) {
					slot.span = frag.span
					slot.payload.fragment = frag
					slot.kind = .Fragment
					slot.only_trivia = false
				}
			} else if lexer.kind_is_identifier_name(k) {
				elem := parse_jsx_element(p, start, true)
				if slot := small_buf_push_slot(children, p.a); intrinsics.likely(slot != nil) {
					slot.span = elem.span
					slot.payload.element = elem
					slot.kind = .Element
					slot.only_trivia = false
				}
			} else if k == .Slash {
				advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
				close_kind, close_span := _parse_jsx_closing_into(p, start, in_jsx_child, closing_out)
				out_children^ = small_buf_finish(p, children)
				if close_kind == .Fragment {
					out_frag_span^ = close_span
				}
				return close_kind
			} else {
				unexpected(p)
				out_children^ = small_buf_finish(p, children)
				return .None
			}

		case .L_Curly:
			start := cur_start(p)
			bump_any(p) // consume `{`
			if eat(p, .Dot3) {
				sc := _parse_jsx_spread_child(p, start)
				if slot := small_buf_push_slot(children, p.a); intrinsics.likely(slot != nil) {
					slot.span = sc.span
					slot.payload.spread = sc
					slot.kind = .Spread_Child
					slot.only_trivia = false
				}
			} else {
				expr, ec_span := _parse_jsx_expression_container_fields(p, start, true)
				if slot := small_buf_push_slot(children, p.a); intrinsics.likely(slot != nil) {
					slot.span = ec_span
					slot.payload.expr = expr
					slot.kind = .Expression_Container
					slot.only_trivia = false
				}
			}

		case .JSX_Text:
			span := lexer.token_span(p.cur_tok)
			raw := cur_src(p)
			only_trivia := .Jsx_Trivia_Ws in p.cur_tok.flags
			advance_for_jsx_child(p)
			if slot := small_buf_push_slot(children, p.a); intrinsics.likely(slot != nil) {
				slot.span = span
				slot.payload.text = raw
				slot.kind = .Text
				slot.only_trivia = only_trivia
			}

		case:
			unexpected(p)
			out_children^ = small_buf_finish(p, children)
			return .None
		}
	}
}

@(private = "file", require_results)
_parse_jsx_closing_into :: proc(
	p: ^Parser,
	open_angle_start: u32,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
) -> (
	_Jsx_Closing_Kind,
	sp.Span,
) {
	if at(p, .R_Angle) {
		if in_jsx_child {
			advance_for_jsx_child(p)
		} else {
			bump_any(p)
		}
		return .Fragment, end_span(p, open_angle_start)
	}

	name := _parse_jsx_element_name(p, true)
	if in_jsx_child {
		_ = expect_jsx_child(p, .R_Angle)
	} else {
		_ = expect(p, .R_Angle)
	}
	close_span := end_span(p, open_angle_start)
	if intrinsics.unlikely(has_any_error(p)) {
		close_span = enclose_span(close_span, ast.jsx_element_name_span(name))
	}
	closing_out.span = close_span
	closing_out.name = name
	return .Element, sp.SPAN_NONE
}

@(private = "file", require_results)
_parse_jsx_expression_container_fields :: proc(
	p: ^Parser,
	start: u32,
	in_jsx_child: bool,
) -> (
	expr: ast.Expr,
	span: sp.Span,
) {
	if at(p, .R_Curly) {
		if in_jsx_child {
			advance_for_jsx_child(p)
		} else {
			bump_any(p)
		}
		ec_span := end_span(p, start)
		if !in_jsx_child {
			_ = error_at(
				p,
				diag.DIAG_P_JSX_EMPTY_ATTR_EXPR,
				ec_span,
				"jsx_empty_attribute_expr",
				expected = "expression",
				found = "{}",
			)
		}
		return nil, ec_span
	}

	// Inside `{...}`: add `.In`, clear `.Decorator` / `.Disallow_Arrow_Return_Type` / `.Disallow_As_Expr`,
	// preserve `.Await` and `.Yield`.
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	expr_start := cur_start(p)
	first := parse_assignment_expression_or_higher(p)
	parsed_expr := first
	if at(p, .Comma) && !has_fatal_error(p) {
		parsed_expr = parse_sequence_expr_rest(p, expr_start, first)
		_ = error_at(
			p,
			diag.DIAG_P_JSX_COMMA_EXPR,
			ast.expr_span(parsed_expr),
			"jsx_unparenthesized_comma",
			hint = "parenthesize_sequence_expression",
		)
	}
	ctx_restore(p, prev_ctx)

	if in_jsx_child {
		_ = expect_jsx_child(p, .R_Curly)
	} else if intrinsics.likely(p.cur_tok.kind == .R_Curly) {
		advance_ident_name(p)
	} else {
		_ = expect(p, .R_Curly)
	}

	ec_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		ec_span = enclose_span(ec_span, ast.expr_span(parsed_expr))
	}
	return parsed_expr, ec_span
}

@(private = "file", require_results)
_parse_jsx_spread_child :: proc(p: ^Parser, start: u32) -> ^ast.Jsx_Spread_Child {
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	expr := parse_expr(p)
	ctx_restore(p, prev_ctx)
	_ = expect_jsx_child(p, .R_Curly)
	return alloc_node(
		p,
		ast.Jsx_Spread_Child{
			span       = enclose_span(end_span(p, start), ast.expr_span(expr)),
			expression = expr,
		},
		.Jsx_Spread_Child,
	)
}

// --- JSX Attributes ---

@(private = "file", require_results)
_parse_jsx_attributes :: #force_no_inline proc(p: ^Parser) -> []ast.Jsx_Attribute_Item {
	// Fast path for the most common 1-attribute case (`<div className="x">` or `<input disabled />`):
	// parse a simple first attribute into registers; if the tag immediately closes (`>` / `/`),
	// write directly into a 1-element arena slice with ZERO stack buffer copy or STLF stall.
	if !has_fatal_error(p) && lexer.kind_is_identifier_name(cur_kind(p)) {
		start := cur_start(p)
		ident_span, ident_name, _ := _bump_jsx_identifier_ident_name(p)
		after_name_k := cur_kind(p)
		if intrinsics.likely(after_name_k == .Eq) {
			advance_for_jsx_attribute_value(p)
			if cur_kind(p) == .Str {
				tok := p.cur_tok
				val_span := lexer.token_span(tok)
				raw := cur_src(p)
				flags: ast.String_Lit_Flags
				if len(raw) > 0 && raw[0] == '\'' {
					flags += {.Single_Quote}
				}
				val: str.JS_String
				if intrinsics.likely(len(raw) >= 2) {
					#no_bounds_check val = str.JS_String(raw[1:len(raw) - 1])
				}
				advance_ident_name(p)
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(enclose_span(attr_span, ident_span), val_span)
				}
				nk := cur_kind(p)
				if nk == .R_Angle || nk == .Slash || nk == .L_Angle || nk == .Eof || nk == .Host_Stop {
					slot := alloc_uninit_slice_1(p, ast.Jsx_Attribute_Item)
					slot[0].span = attr_span
					slot[0].name.ident = ident_name
					slot[0].value.str = val
					slot[0].value_span = val_span
					slot[0].kind = .String
					slot[0].is_namespaced = false
					slot[0].str_flags = flags
					return slot
				}
				attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
				small_buf_init(&attrs)
				if slot := small_buf_push_slot(&attrs, p.a); intrinsics.likely(slot != nil) {
					slot.span = attr_span
					slot.name.ident = ident_name
					slot.value.str = val
					slot.value_span = val_span
					slot.kind = .String
					slot.is_namespaced = false
					slot.str_flags = flags
				}
				return _parse_jsx_attributes_loop(p, &attrs)
			}
			// Non-string attribute value (`={expr}` or `=<El/>`): push into Small_Buf and continue.
			attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
			small_buf_init(&attrs)
			if slot := small_buf_push_slot(&attrs, p.a); intrinsics.likely(slot != nil) {
				slot.name.ident = ident_name
				slot.is_namespaced = false
				_parse_jsx_attribute_value_into(p, slot)
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(attr_span, ident_span)
					if slot.kind != .Boolean && sp.is_valid(slot.value_span) {
						attr_span = enclose_span(attr_span, slot.value_span)
					}
				}
				slot.span = attr_span
			}
			return _parse_jsx_attributes_loop(p, &attrs)
		} else if intrinsics.likely(after_name_k != .Colon) {
			attr_span := end_span(p, start)
			if intrinsics.unlikely(has_any_error(p)) {
				attr_span = enclose_span(attr_span, ident_span)
			}
			if after_name_k == .R_Angle || after_name_k == .Slash || after_name_k == .L_Angle || after_name_k == .Eof || after_name_k == .Host_Stop {
				slot := alloc_uninit_slice_1(p, ast.Jsx_Attribute_Item)
				slot[0].span = attr_span
				slot[0].name.ident = ident_name
				slot[0].value.expr = nil
				slot[0].value_span = sp.SPAN_NONE
				slot[0].kind = .Boolean
				slot[0].is_namespaced = false
				slot[0].str_flags = {}
				return slot
			}
			attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
			small_buf_init(&attrs)
			if slot := small_buf_push_slot(&attrs, p.a); intrinsics.likely(slot != nil) {
				slot.span = attr_span
				slot.name.ident = ident_name
				slot.value.expr = nil
				slot.value_span = sp.SPAN_NONE
				slot.kind = .Boolean
				slot.is_namespaced = false
				slot.str_flags = {}
			}
			return _parse_jsx_attributes_loop(p, &attrs)
		} else {
			// Rare namespaced first attribute (`xml:lang="en"`).
			advance_ident_name(p)
			prop, _ := _parse_jsx_identifier(p)
			ns := alloc_node(
				p,
				ast.Jsx_Namespaced_Name{
					span      = span_enclosing(end_span(p, start), ident_span, prop.span),
					namespace = ast.Jsx_Identifier{span = ident_span, name = ident_name},
					name      = prop,
				},
				.Jsx_Namespaced_Name,
			)
			attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
			small_buf_init(&attrs)
			if slot := small_buf_push_slot(&attrs, p.a); intrinsics.likely(slot != nil) {
				slot.name.namespaced = ns
				slot.is_namespaced = true
				if at(p, .Eq) {
					advance_for_jsx_attribute_value(p)
					_parse_jsx_attribute_value_into(p, slot)
				} else {
					slot.kind = .Boolean
					slot.value.expr = nil
					slot.value_span = sp.SPAN_NONE
					slot.str_flags = {}
				}
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(attr_span, ns.span)
					if slot.kind != .Boolean && sp.is_valid(slot.value_span) {
						attr_span = enclose_span(attr_span, slot.value_span)
					}
				}
				slot.span = attr_span
			}
			return _parse_jsx_attributes_loop(p, &attrs)
		}
	}

	attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
	small_buf_init(&attrs)
	return _parse_jsx_attributes_loop(p, &attrs)
}

@(private = "file", require_results)
_parse_jsx_attributes_loop :: #force_inline proc(
	p: ^Parser,
	attrs: ^Small_Buf(ast.Jsx_Attribute_Item, 4),
) -> []ast.Jsx_Attribute_Item {
	for !has_fatal_error(p) {
		k := cur_kind(p)
		if k == .L_Angle || k == .R_Angle || k == .Slash || k == .Eof || k == .Host_Stop {
			break
		}
		if k == .L_Curly {
			sp_attr := _parse_jsx_spread_attribute(p)
			if slot := small_buf_push_slot(attrs, p.a); intrinsics.likely(slot != nil) {
				slot.span = sp_attr.span
				slot.value.spread = sp_attr
				slot.value_span = sp.SPAN_NONE
				slot.kind = .Spread
				slot.is_namespaced = false
				slot.str_flags = {}
			}
		} else {
			prev_pos := cur_start(p)
			if slot := small_buf_push_slot(attrs, p.a); intrinsics.likely(slot != nil) {
				_parse_jsx_attribute_into(p, slot)
			} else {
				scratch: ast.Jsx_Attribute_Item = ---
				_parse_jsx_attribute_into(p, &scratch)
			}
			if cur_start(p) == prev_pos && !has_fatal_error(p) {
				// Progress guard in Sync_Statements recovery mode.
				bump_any(p)
			}
		}
	}

	return small_buf_finish(p, attrs)
}

@(private = "file")
_parse_jsx_attribute_into :: proc(p: ^Parser, out: ^ast.Jsx_Attribute_Item) {
	start := cur_start(p)
	name_span: sp.Span
	if !lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		name_span = sp.empty_at(tok_span.start)
		out.name.ident = ""
		out.is_namespaced = false
	} else {
		ident_span, ident_name, _ := _bump_jsx_identifier_ident_name(p)
		if intrinsics.unlikely(at(p, .Colon)) {
			advance_ident_name(p)
			prop, _ := _parse_jsx_identifier(p)
			ns := alloc_node(
				p,
				ast.Jsx_Namespaced_Name{
					span      = span_enclosing(end_span(p, start), ident_span, prop.span),
					namespace = ast.Jsx_Identifier{span = ident_span, name = ident_name},
					name      = prop,
				},
				.Jsx_Namespaced_Name,
			)
			name_span = ns.span
			out.name.namespaced = ns
			out.is_namespaced = true
		} else {
			name_span = ident_span
			out.name.ident = ident_name
			out.is_namespaced = false
		}
	}

	if at(p, .Eq) {
		advance_for_jsx_attribute_value(p)
		_parse_jsx_attribute_value_into(p, out)
	} else {
		out.kind = .Boolean
		out.value_span = sp.SPAN_NONE
		out.str_flags = {}
	}

	attr_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		attr_span = enclose_span(attr_span, name_span)
		if out.kind != .Boolean && sp.is_valid(out.value_span) {
			attr_span = enclose_span(attr_span, out.value_span)
		}
	}
	out.span = attr_span
}

@(private = "file", require_results)
_parse_jsx_spread_attribute :: proc(p: ^Parser) -> ^ast.Jsx_Spread_Attribute {
	start := cur_start(p)
	bump_any(p) // consume `{`
	_ = expect(p, .Dot3)
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	arg := parse_assignment_expression_or_higher(p)
	ctx_restore(p, prev_ctx)
	if intrinsics.likely(p.cur_tok.kind == .R_Curly) {
		advance_ident_name(p)
	} else {
		_ = expect(p, .R_Curly)
	}
	return alloc_node(
		p,
		ast.Jsx_Spread_Attribute{
			span     = enclose_span(end_span(p, start), ast.expr_span(arg)),
			argument = arg,
		},
		.Jsx_Spread_Attribute,
	)
}

@(private = "file")
_parse_jsx_attribute_value_into :: #force_inline proc(p: ^Parser, out: ^ast.Jsx_Attribute_Item) {
	#partial switch cur_kind(p) {
	case .Str:
		tok := p.cur_tok
		span := lexer.token_span(tok)
		raw := cur_src(p)
		flags: ast.String_Lit_Flags
		if len(raw) > 0 && raw[0] == '\'' {
			flags += {.Single_Quote}
		}
		val: str.JS_String
		if intrinsics.likely(len(raw) >= 2) {
			#no_bounds_check val = str.JS_String(raw[1:len(raw) - 1])
		}
		advance_ident_name(p)
		out.kind = .String
		out.value.str = val
		out.value_span = span
		out.str_flags = flags
	case .L_Curly:
		start := cur_start(p)
		bump_any(p) // consume `{`
		expr, ec_span := _parse_jsx_expression_container_fields(p, start, false)
		out.kind = .Expr
		out.value.expr = expr
		out.value_span = ec_span
		out.str_flags = {}
	case .L_Angle:
		expr := parse_jsx_expression(p)
		#partial switch e in expr {
		case ^ast.Jsx_Element:
			out.kind = .Element
			out.value.element = e
			out.value_span = e.span
			out.str_flags = {}
			return
		case ^ast.Jsx_Fragment:
			out.kind = .Fragment
			out.value.fragment = e
			out.value_span = e.span
			out.str_flags = {}
			return
		}
		out.kind = .Boolean
		out.value_span = sp.SPAN_NONE
		out.str_flags = {}
	case:
		unexpected(p)
		out.kind = .Boolean
		out.value_span = sp.SPAN_NONE
		out.str_flags = {}
	}
}

// --- JSX Identifiers ---

@(private = "file", require_results)
_parse_jsx_identifier :: proc(p: ^Parser) -> (ident: ast.Jsx_Identifier, contains_dash: bool) {
	if !lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}, true
	}
	span, name, has_dash := _bump_jsx_identifier_ident_name(p)
	return ast.Jsx_Identifier{span = span, name = name}, has_dash
}

@(private = "file", require_results)
_bump_jsx_identifier_ident_name :: #force_inline proc(
	p: ^Parser,
) -> (
	span: sp.Span,
	name: string,
	contains_dash: bool,
) {
	escaped := lexer.token_is_escaped(p.cur_tok)
	contains_dash = continue_lex_jsx_identifier(p)
	span = lexer.token_span(p.cur_tok)
	name = cur_src(p)
	if intrinsics.unlikely(escaped) {
		_ = error_at(
			p,
			diag.DIAG_P_JSX_ESCAPED_IDENT,
			span,
			"escaped_jsx_identifier",
			found = name,
		)
	}
	advance_ident_name(p)
	return span, name, contains_dash
}

// --- Structural Tag Name Comparison & Diagnostics ---

@(require_results)
jsx_element_name_eq :: proc "contextless" (lhs: ast.Jsx_Element_Name, rhs: ast.Jsx_Element_Name) -> bool {
	switch a in lhs {
	case ast.Jsx_Identifier:
		b, ok := rhs.(ast.Jsx_Identifier)
		return ok && a.name == b.name
	case ^ast.Ident_Ref:
		b, ok := rhs.(^ast.Ident_Ref)
		return ok && a != nil && b != nil && a.name == b.name
	case ^ast.Jsx_Namespaced_Name:
		b, ok := rhs.(^ast.Jsx_Namespaced_Name)
		if !ok || a == nil || b == nil {
			return false
		}
		return a.namespace.name == b.namespace.name && a.name.name == b.name.name
	case ^ast.Jsx_Member_Expression:
		b, ok := rhs.(^ast.Jsx_Member_Expression)
		return ok && a != nil && b != nil && _jsx_member_expr_eq(a, b)
	case ^ast.This_Expr:
		_, ok := rhs.(^ast.This_Expr)
		return ok
	}
	return false
}

@(private = "file", require_results)
_jsx_member_expr_eq :: proc "contextless" (
	lhs: ^ast.Jsx_Member_Expression,
	rhs: ^ast.Jsx_Member_Expression,
) -> bool {
	if lhs == nil || rhs == nil {
		return false
	}
	if lhs.property.name != rhs.property.name {
		return false
	}
	switch a in lhs.object {
	case ^ast.Ident_Ref:
		b, ok := rhs.object.(^ast.Ident_Ref)
		return ok && a != nil && b != nil && a.name == b.name
	case ^ast.Jsx_Member_Expression:
		b, ok := rhs.object.(^ast.Jsx_Member_Expression)
		return ok && _jsx_member_expr_eq(a, b)
	case ^ast.This_Expr:
		_, ok := rhs.object.(^ast.This_Expr)
		return ok
	}
	return false
}

@(private = "file", cold)
_emit_jsx_tag_mismatch :: proc(
	p: ^Parser,
	opening_span: sp.Span,
	closing_span: sp.Span,
	expected_name: string,
	found_name: string,
	fatal: bool,
) {
	labels, _ := arena.alloc_slice(p.a, diag.Diag_Label, 1)
	if len(labels) == 1 {
		labels[0] = diag.Diag_Label{
			span      = opening_span,
			source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
			kind      = .Opened_At,
		}
	}
	d := diag.Diagnostic{
		span     = closing_span,
		code     = diag.DIAG_P_JSX_MISMATCHED_TAG,
		severity = .Error,
		tag      = "jsx_mismatched_closing_tag",
		expected = expected_name,
		found    = found_name,
		labels   = labels,
	}
	if fatal {
		_ = _fail_or_error(p, d)
	} else {
		_ = error_push(p, d)
	}
}

@(private = "file", require_results)
_span_src :: proc "contextless" (p: ^Parser, s: sp.Span) -> string {
	if p.sf == nil || !sp.is_valid(s) || s.start < p.base_offset {
		return ""
	}
	lo := s.start - p.base_offset
	hi := s.end - p.base_offset
	if hi < lo || uint(hi) > uint(len(p.sf.text)) {
		return ""
	}
	return p.sf.text[lo:hi]
}
