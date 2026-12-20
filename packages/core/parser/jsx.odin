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
parse_jsx_expression :: proc "contextless" (p: ^Parser) -> ast.Expr {
	start := cur_start(p)
	bump_any(p) // consume `<`
	return parse_jsx_expression_after_l_angle(p, start)
}

// Parse a JSX element or fragment after `<` has been consumed.
@(require_results)
parse_jsx_expression_after_l_angle :: proc "contextless" (p: ^Parser, start: u32) -> ast.Expr {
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
parse_jsx_operand :: proc "contextless" (p: ^Parser) -> ast.Expr {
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
_check_adjacent_jsx_elements :: #force_inline proc "contextless" (p: ^Parser) {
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
parse_jsx_expression_or_generic_arrow_function :: proc "contextless" (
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
			_emit_jsx_escaped_ident_error(p, name_span, name)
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
is_generic_arrow_after_jsx_name :: #force_inline proc "contextless" (p: ^Parser) -> bool {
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
parse_jsx_fragment :: proc "contextless" (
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
	if intrinsics.unlikely(p.fatal_error_set) && p.oom_hit {
		return alloc_node(
			p,
			ast.Jsx_Fragment{
				span         = open_span,
				opening_span = open_span,
				closing_span = sp.empty_at(cur_start(p)),
				children     = children,
			},
			.Jsx_Fragment,
		)
	}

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
parse_jsx_element :: proc "contextless" (
	p: ^Parser,
	start: u32,
	in_jsx_child: bool,
) -> ^ast.Jsx_Element {
	name := _parse_jsx_element_name(p)
	return _parse_jsx_element_rest(p, start, name, in_jsx_child)
}

@(private = "file", cold, require_results)
_jsx_element_depth_limit :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	name: ast.Jsx_Element_Name,
) -> ^ast.Jsx_Element {
	open_el := ast.Jsx_Opening_Element{
		span         = sp.empty_at(start),
		self_closing = true,
		name         = name,
	}
	return alloc_jsx_element(p, sp.empty_at(start), false, open_el, {}, nil)
}

@(private = "file", require_results)
_jsx_element_name_eq_fast :: #force_inline proc "contextless" (
	lhs: ast.Jsx_Element_Name,
	rhs: ast.Jsx_Element_Name,
) -> bool {
	#partial switch a in lhs {
	case ast.Jsx_Identifier:
		b, ok := rhs.(ast.Jsx_Identifier)
		return ok && a.name == b.name
	case ^ast.Ident_Ref:
		b, ok := rhs.(^ast.Ident_Ref)
		return ok && a != nil && b != nil && a.name == b.name
	}
	return false
}

@(private = "file", cold)
_verify_jsx_closing_tag_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	open_name: ast.Jsx_Element_Name,
	close_name: ast.Jsx_Element_Name,
) {
	if jsx_element_name_eq(open_name, close_name) {
		return
	}
	open_name_span := ast.jsx_element_name_span(open_name)
	close_name_span := ast.jsx_element_name_span(close_name)
	_emit_jsx_tag_mismatch(
		p,
		open_name_span,
		close_name_span,
		_span_src(p, open_name_span),
		_span_src(p, close_name_span),
		false,
	)
}

@(private = "file", cold)
_handle_jsx_non_element_close :: #force_no_inline proc "contextless" (
	p: ^Parser,
	el: ^ast.Jsx_Element,
	close_kind: _Jsx_Closing_Kind,
	close_frag_span: sp.Span,
) {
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

@(private = "file", require_results)
_parse_jsx_element_rest :: proc "contextless" (
	p: ^Parser,
	start: u32,
	name: ast.Jsx_Element_Name,
	in_jsx_child: bool,
) -> ^ast.Jsx_Element {
	if intrinsics.unlikely(!enter_depth(p)) {
		return _jsx_element_depth_limit(p, start, name)
	}
	defer exit_depth(p)

	el := alloc_jsx_element_slot(p)
	if intrinsics.unlikely(p.fatal_error_set) && p.oom_hit {
		return el
	}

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
		if intrinsics.unlikely(p.fatal_error_set) && p.oom_hit {
			return el
		}

		if intrinsics.likely(close_kind == .Element) {
			if intrinsics.unlikely(!_jsx_element_name_eq_fast(el.opening_element.name, el.closing_element.name)) {
				_verify_jsx_closing_tag_slow(p, el.opening_element.name, el.closing_element.name)
			}
			el.has_closing = true
		} else {
			_handle_jsx_non_element_close(p, el, close_kind, close_frag_span)
		}
	} else {
		el.children = nil
		el.has_closing = false
		el.closing_element = {}
	}

	el_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && !p.oom_hit {
		el_span = enclose_span(el_span, el.opening_element.span)
		if el.has_closing {
			el_span = enclose_span(el_span, el.closing_element.span)
		}
	}
	el.span = el_span
	return el
}

@(private = "file")
_parse_jsx_opening_element_into :: #force_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	name: ast.Jsx_Element_Name,
	in_jsx_child: bool,
	out: ^ast.Jsx_Opening_Element,
) {
	// Generic JSX element type arguments in TSX: `<List<Item> ... />`.
	type_args: ^ast.Ts_Type_Parameter_Instantiation
	k := cur_kind(p)
	if intrinsics.unlikely(k == .L_Angle || k == .Shift_Left || k == .Shift_Left_Eq) && is_ts(p) {
		type_args = _try_parse_jsx_type_arguments(p)
		k = cur_kind(p)
	}

	attrs: []ast.Jsx_Attribute_Item
	self_closing := false
	// Zero-attribute fast-exit: `>` or `/>` directly after tag name skips attribute parsing.
	if k == .R_Angle {
		advance_for_jsx_child(p)
	} else if k == .Slash {
		self_closing = true
		_consume_slash_r_angle(p, in_jsx_child)
	} else {
		if intrinsics.likely(k != .L_Angle && k != .Eof && k != .Host_Stop) {
			attrs = _parse_jsx_attributes(p)
		}
		if intrinsics.likely(cur_kind(p) == .R_Angle) {
			advance_for_jsx_child(p)
		} else if cur_kind(p) == .Slash {
			self_closing = true
			_consume_slash_r_angle(p, in_jsx_child)
		} else {
			_ = expect_jsx_child(p, .R_Angle)
		}
	}

	open_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && !p.oom_hit {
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

@(private = "file")
_consume_slash_r_angle :: #force_inline proc "contextless" (p: ^Parser, in_jsx_child: bool) #no_bounds_check {
	if intrinsics.likely(p.lex.fast_flags == {}) {
		bytes := p.lex.bytes
		pos := p.lex.pos
		if intrinsics.likely(pos < u32(len(bytes)) && raw_data(bytes)[pos] == '>') {
			gt_end := pos + 1
			p.lex.pos = gt_end
			lexer.store_token_parts(&p.cur_tok, pos, gt_end, .R_Angle)
			if intrinsics.likely(in_jsx_child) {
				advance_for_jsx_child(p)
			} else {
				bump_any(p)
			}
			return
		}
	}
	bump_any(p)
	if intrinsics.likely(in_jsx_child) {
		_ = expect_jsx_child(p, .R_Angle)
	} else {
		_ = expect(p, .R_Angle)
	}
}

@(private = "file", require_results)
_try_consume_l_angle_slash_fast :: #force_inline proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	if intrinsics.likely(p.lex.fast_flags == {}) {
		bytes := p.lex.bytes
		pos := p.lex.pos
		n := u32(len(bytes))
		if intrinsics.likely(pos < n) {
			raw := raw_data(bytes)
			if raw[pos] == '/' {
				slash_end := pos + 1
				if intrinsics.likely(slash_end >= n || (raw[slash_end] != '/' && raw[slash_end] != '*' && raw[slash_end] != '=')) {
					p.lex.pos = slash_end
					lexer.store_token_parts(&p.cur_tok, pos, slash_end, .Slash)
					advance_ident_name(p)
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", cold, require_results)
_try_parse_jsx_type_arguments :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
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

@(private = "file", cold, require_results)
_parse_jsx_element_name_unexpected :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Jsx_Element_Name {
	tok_span := lexer.token_span(p.cur_tok)
	unexpected(p)
	return ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}
}

@(private = "file", cold, require_results)
_alloc_jsx_this_expr :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span) -> ^ast.This_Expr {
	return alloc_node(p, ast.This_Expr{span = span}, .This_Expr)
}

@(private = "file", cold, require_results)
_parse_jsx_element_name_compound :: #force_no_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	name: string,
	is_this: bool,
) -> ast.Jsx_Element_Name {
	if at(p, .Colon) {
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
	return _parse_jsx_member_expression(p, span, name, is_this)
}

@(private = "file", require_results)
_parse_jsx_element_name :: proc "contextless" (p: ^Parser) -> ast.Jsx_Element_Name {
	k := cur_kind(p)
	if intrinsics.unlikely(!lexer.kind_is_identifier_name(k)) {
		return _parse_jsx_element_name_unexpected(p)
	}
	span, name, contains_dash := _bump_jsx_identifier_ident_name(p)
	is_this := !contains_dash && (k == .This || (len(name) == 4 && name == "this"))
	return _parse_jsx_element_name_rest(p, span, name, contains_dash, is_this)
}

@(private = "file", require_results)
_parse_jsx_element_name_rest :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	name: string,
	contains_dash: bool,
	is_this: bool,
) -> ast.Jsx_Element_Name {
	// Rare compound tag names: `<namespace:property />` or `<member.foo.bar />`.
	nk := cur_kind(p)
	if intrinsics.unlikely(nk == .Colon || nk == .Dot) {
		return _parse_jsx_element_name_compound(p, span, name, is_this)
	}

	// Tag name classification (Oxc / Babel / React parity):
	// Component reference (`^Ident_Ref`) iff no hyphen AND starts with A-Z, `_`, `$`, or non-ASCII
	// (`i8(b) < 'a'` is mathematically identical to `b >= 0x80 || b < 'a'` for all u8 values).
	// `this` -> `^This_Expr`; everything else (`div`, `my-element`) -> `Jsx_Identifier`.
	if !contains_dash && len(name) > 0 && i8(name[0]) < 'a' {
		return alloc_ident_ref(p, span, name)
	}
	if intrinsics.unlikely(is_this && !contains_dash) {
		return _alloc_jsx_this_expr(p, span)
	}
	return ast.Jsx_Identifier{span = span, name = name}
}

@(private = "file", require_results)
_parse_jsx_member_expression :: proc "contextless" (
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

	entered: u32 = 0
	defer p.depth -= entered

	for at(p, .Dot) && !has_fatal_error(p) {
		if !enter_depth(p) {
			break
		}
		entered += 1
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
			if intrinsics.unlikely(p.oom_hit) {
				break
			}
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
			err_span := end_span(p, start)
			if !p.oom_hit {
				err_span = span_enclosing(err_span, ast.jsx_member_expr_object_span(object), ident.span)
			}
			return alloc_node(
				p,
				ast.Jsx_Member_Expression{
					span     = err_span,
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

	if !has_property && !has_fatal_error(p) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		property = ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}
	}

	final_span := end_span(p, start)
	if !p.oom_hit {
		final_span = span_enclosing(final_span, ast.jsx_member_expr_object_span(object), property.span)
	}
	return alloc_node(
		p,
		ast.Jsx_Member_Expression{
			span     = final_span,
			object   = object,
			property = property,
		},
		.Jsx_Member_Expression,
	)
}

// --- JSX Children & Closing Tag ---

@(private = "file", require_results)
_parse_jsx_children_and_closing_into :: proc "contextless" (
	p: ^Parser,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_children: ^[]ast.Jsx_Child,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	if intrinsics.unlikely(has_fatal_error(p)) {
		out_children^ = nil
		return .None
	}

	first: ast.Jsx_Child = ---
	k := cur_kind(p)
	// Fast path 1: JSX text child (leaf `<span>Refresh</span>` -> 1-child direct arena slice;
	// multi-line leading trivia `<div>\n  <Child/>...` -> direct handoff to multi-child loop).
	if k == .JSX_Text {
		text_span := lexer.token_span(p.cur_tok)
		raw := cur_src(p)
		only_trivia := .Jsx_Trivia_Ws in p.cur_tok.flags
		advance_for_jsx_child(p)

		if !only_trivia && !has_fatal_error(p) && cur_kind(p) == .L_Angle {
			next_start := cur_start(p)
			is_closing := _try_consume_l_angle_slash_fast(p)
			nk: lexer.Token_Kind
			if !is_closing {
				bump_any(p) // consume `<`
				nk = cur_kind(p)
				if nk == .Slash {
					advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
					is_closing = true
				}
			}
			if intrinsics.likely(is_closing) {
				slot := alloc_uninit_slice_1(p, ast.Jsx_Child)
				slot[0].span = text_span
				slot[0].payload.text = raw
				slot[0].kind = .Text
				slot[0].only_trivia = false
				out_children^ = slot
				return _parse_jsx_closing_into(p, next_start, in_jsx_child, closing_out, out_frag_span)
			}
			first.span = text_span
			first.payload.text = raw
			first.kind = .Text
			first.only_trivia = false
			return _parse_jsx_children_multi_into(
				p,
				&first,
				true,
				next_start,
				nk,
				in_jsx_child,
				closing_out,
				out_children,
				out_frag_span,
			)
		}

		first.span = text_span
		first.payload.text = raw
		first.kind = .Text
		first.only_trivia = only_trivia
		return _parse_jsx_children_multi_into(
			p,
			&first,
			false,
			0,
			.Eof,
			in_jsx_child,
			closing_out,
			out_children,
			out_frag_span,
		)
	}

	// Fast path 2: `{expr}` child (`<h2>{title}</h2>`, `<strong>{first.label}</strong>`,
	// `<span className="row-id">{item.id}</span>` -> 1-child direct arena slice).
	if k == .L_Curly {
		ec_start := cur_start(p)
		bump_any(p) // consume `{`
		if intrinsics.unlikely(eat(p, .Dot3)) {
			sc := _parse_jsx_spread_child(p, ec_start)
			first.span = sc.span
			first.payload.spread = sc
			first.kind = .Spread_Child
			first.only_trivia = false
			return _parse_jsx_children_multi_into(
				p,
				&first,
				false,
				0,
				.Eof,
				in_jsx_child,
				closing_out,
				out_children,
				out_frag_span,
			)
		}
		expr, ec_span := _parse_jsx_expression_container_fields(p, ec_start, true)
		if !has_fatal_error(p) && cur_kind(p) == .L_Angle {
			next_start := cur_start(p)
			is_closing := _try_consume_l_angle_slash_fast(p)
			nk: lexer.Token_Kind
			if !is_closing {
				bump_any(p) // consume `<`
				nk = cur_kind(p)
				if nk == .Slash {
					advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
					is_closing = true
				}
			}
			if intrinsics.likely(is_closing) {
				slot := alloc_uninit_slice_1(p, ast.Jsx_Child)
				slot[0].span = ec_span
				slot[0].payload.expr = expr
				slot[0].kind = .Expression_Container
				slot[0].only_trivia = false
				out_children^ = slot
				return _parse_jsx_closing_into(p, next_start, in_jsx_child, closing_out, out_frag_span)
			}
			first.span = ec_span
			first.payload.expr = expr
			first.kind = .Expression_Container
			first.only_trivia = false
			return _parse_jsx_children_multi_into(
				p,
				&first,
				true,
				next_start,
				nk,
				in_jsx_child,
				closing_out,
				out_children,
				out_frag_span,
			)
		}
		first.span = ec_span
		first.payload.expr = expr
		first.kind = .Expression_Container
		first.only_trivia = false
		return _parse_jsx_children_multi_into(
			p,
			&first,
			false,
			0,
			.Eof,
			in_jsx_child,
			closing_out,
			out_children,
			out_frag_span,
		)
	}

	// Fast path 3: `<` — 0-child immediate closing tag (`</...>`) or nested child element/fragment.
	if intrinsics.likely(k == .L_Angle) {
		first_start := cur_start(p)
		if _try_consume_l_angle_slash_fast(p) {
			out_children^ = nil
			return _parse_jsx_closing_into(p, first_start, in_jsx_child, closing_out, out_frag_span)
		}
		if intrinsics.likely(p.lex.fast_flags == {}) {
			bytes := p.lex.bytes
			pos := p.lex.pos
			if intrinsics.likely(pos < u32(len(bytes))) {
				#no_bounds_check nb := raw_data(bytes)[pos]
				if (nb >= 'a' && nb <= 'z') || (nb >= 'A' && nb <= 'Z') {
					advance_ident_name(p)
					return _parse_jsx_children_multi_into(
						p,
						nil,
						true,
						first_start,
						cur_kind(p),
						in_jsx_child,
						closing_out,
						out_children,
						out_frag_span,
					)
				}
			}
		}
		bump_any(p) // consume `<`
		first_k := cur_kind(p)
		if first_k == .Slash {
			advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
			out_children^ = nil
			return _parse_jsx_closing_into(p, first_start, in_jsx_child, closing_out, out_frag_span)
		}
		return _parse_jsx_children_multi_into(
			p,
			nil,
			true,
			first_start,
			first_k,
			in_jsx_child,
			closing_out,
			out_children,
			out_frag_span,
		)
	}

	unexpected(p)
	out_children^ = nil
	return .None
}

// Single no-inline multi-child loop owning the only Small_Buf(ast.Jsx_Child, 16) stack frame.
@(private = "file", require_results)
_parse_jsx_children_multi_into :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first: ^ast.Jsx_Child,
	has_pending_l_angle: bool,
	pending_start: u32,
	pending_k: lexer.Token_Kind,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_children: ^[]ast.Jsx_Child,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	children: Small_Buf(ast.Jsx_Child, 16) = ---
	small_buf_init(&children)
	if first != nil {
		children.inline_buf[0] = first^
		children.len = 1
	}

	if has_pending_l_angle {
		if intrinsics.likely(lexer.kind_is_identifier_name(pending_k)) {
			elem := parse_jsx_element(p, pending_start, true)
			if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
				slot.span = elem.span
				slot.payload.element = elem
				slot.kind = .Element
				slot.only_trivia = false
			}
		} else if pending_k == .R_Angle {
			frag := parse_jsx_fragment(p, pending_start, true)
			if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
				slot.span = frag.span
				slot.payload.fragment = frag
				slot.kind = .Fragment
				slot.only_trivia = false
			}
		} else {
			unexpected(p)
			out_children^ = small_buf_finish(p, &children)
			return .None
		}
	}

	for {
		if intrinsics.unlikely(has_fatal_error(p)) {
			out_children^ = small_buf_finish(p, &children)
			return .None
		}

		#partial switch cur_kind(p) {
		case .JSX_Text:
			span := lexer.token_span(p.cur_tok)
			raw := cur_src(p)
			only_trivia := .Jsx_Trivia_Ws in p.cur_tok.flags
			advance_for_jsx_child(p)
			if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
				slot.span = span
				slot.payload.text = raw
				slot.kind = .Text
				slot.only_trivia = only_trivia
			}

		case .L_Angle:
			start := cur_start(p)
			if intrinsics.likely(p.lex.fast_flags == {}) {
				bytes := p.lex.bytes
				pos := p.lex.pos
				n := u32(len(bytes))
				if intrinsics.likely(pos < n) {
					#no_bounds_check {
						raw := raw_data(bytes)
						nb := raw[pos]
						if (nb >= 'a' && nb <= 'z') || (nb >= 'A' && nb <= 'Z') {
							advance_ident_name(p) // consume `<` and lex tag name skipping JS keyword PHF
							elem := parse_jsx_element(p, start, true)
							if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
								slot.span = elem.span
								slot.payload.element = elem
								slot.kind = .Element
								slot.only_trivia = false
							}
							continue
						}
						if nb == '/' {
							slash_end := pos + 1
							if intrinsics.likely(slash_end >= n || (raw[slash_end] != '/' && raw[slash_end] != '*' && raw[slash_end] != '=')) {
								p.lex.pos = slash_end
								lexer.store_token_parts(&p.cur_tok, pos, slash_end, .Slash)
								advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
								close_kind := _parse_jsx_closing_into(p, start, in_jsx_child, closing_out, out_frag_span)
								out_children^ = small_buf_finish(p, &children)
								return close_kind
							}
						}
						if nb == '>' {
							gt_end := pos + 1
							p.lex.pos = gt_end
							lexer.store_token_parts(&p.cur_tok, pos, gt_end, .R_Angle)
							frag := parse_jsx_fragment(p, start, true)
							if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
								slot.span = frag.span
								slot.payload.fragment = frag
								slot.kind = .Fragment
								slot.only_trivia = false
							}
							continue
						}
					}
				}
			}
			bump_any(p) // consume `<`
			k := cur_kind(p)
			if lexer.kind_is_identifier_name(k) {
				elem := parse_jsx_element(p, start, true)
				if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
					slot.span = elem.span
					slot.payload.element = elem
					slot.kind = .Element
					slot.only_trivia = false
				}
			} else if intrinsics.likely(k == .Slash) {
				advance_ident_name(p) // consume `/` and lex closing tag name (or `>`)
				close_kind := _parse_jsx_closing_into(p, start, in_jsx_child, closing_out, out_frag_span)
				out_children^ = small_buf_finish(p, &children)
				return close_kind
			} else if k == .R_Angle {
				frag := parse_jsx_fragment(p, start, true)
				if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
					slot.span = frag.span
					slot.payload.fragment = frag
					slot.kind = .Fragment
					slot.only_trivia = false
				}
			} else {
				unexpected(p)
				out_children^ = small_buf_finish(p, &children)
				return .None
			}

		case .L_Curly:
			start := cur_start(p)
			bump_any(p) // consume `{`
			if intrinsics.unlikely(eat(p, .Dot3)) {
				sc := _parse_jsx_spread_child(p, start)
				if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
					slot.span = sc.span
					slot.payload.spread = sc
					slot.kind = .Spread_Child
					slot.only_trivia = false
				}
			} else {
				expr, ec_span := _parse_jsx_expression_container_fields(p, start, true)
				if slot := small_buf_push_slot(&children, p); intrinsics.likely(slot != nil) {
					slot.span = ec_span
					slot.payload.expr = expr
					slot.kind = .Expression_Container
					slot.only_trivia = false
				}
			}

		case:
			unexpected(p)
			out_children^ = small_buf_finish(p, &children)
			return .None
		}
	}
}

@(private = "file", require_results)
_parse_jsx_closing_into :: proc "contextless" (
	p: ^Parser,
	open_angle_start: u32,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	if intrinsics.unlikely(p.fatal_error_set) && p.oom_hit {
		return .None
	}
	// 95%+ hot path: fused `</Ident>` when fast_flags == {} and `>` immediately follows.
	// Skips `advance_ident_name_token_into` for `>` and goes straight to the next child/token.
	if intrinsics.likely(cur_kind(p) == .Ident) {
		tok := p.cur_tok
		if intrinsics.likely(p.lex.fast_flags == {} && !lexer.token_is_escaped(tok)) {
			bytes := p.lex.bytes
			pos := p.lex.pos
			if intrinsics.likely(pos < u32(len(bytes))) {
				#no_bounds_check if intrinsics.likely(raw_data(bytes)[pos] == '>') {
					span := lexer.token_span(tok)
					name := cur_src(p)
					close_end := pos + 1
					p.lex.pos = close_end
					lexer.store_token_parts(&p.cur_tok, pos, close_end, .R_Angle)
					if intrinsics.likely(in_jsx_child) {
						advance_for_jsx_child(p)
					} else {
						bump_any(p)
					}
					closing_out.span = sp.from_bounds(open_angle_start, close_end)
					if len(name) > 0 && i8(name[0]) < 'a' {
						closing_out.name = alloc_ident_ref(p, span, name)
					} else if intrinsics.unlikely(len(name) == 4 && name == "this") {
						closing_out.name = _alloc_jsx_this_expr(p, span)
					} else {
						closing_out.name = ast.Jsx_Identifier{span = span, name = name}
					}
					return .Element
				}
			}
		}
		return _parse_jsx_closing_ident_slow_into(p, open_angle_start, in_jsx_child, closing_out)
	}
	return _parse_jsx_closing_non_ident_into(p, open_angle_start, in_jsx_child, closing_out, out_frag_span)
}

@(private = "file", cold, require_results)
_parse_jsx_closing_ident_slow_into :: #force_no_inline proc "contextless" (
	p: ^Parser,
	open_angle_start: u32,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
) -> _Jsx_Closing_Kind {
	span, name, contains_dash := _bump_jsx_identifier_ident_name(p)
	is_this := !contains_dash && len(name) == 4 && name == "this"
	elem_name := _parse_jsx_element_name_rest(p, span, name, contains_dash, is_this)
	if in_jsx_child {
		_ = expect_jsx_child(p, .R_Angle)
	} else {
		_ = expect(p, .R_Angle)
	}
	close_span := end_span(p, open_angle_start)
	if intrinsics.unlikely(has_any_error(p)) && !p.oom_hit {
		close_span = enclose_span(close_span, ast.jsx_element_name_span(elem_name))
	}
	if intrinsics.unlikely(p.oom_hit) {
		return .None
	}
	closing_out.span = close_span
	closing_out.name = elem_name
	return .Element
}

@(private = "file", cold, require_results)
_parse_jsx_closing_non_ident_into :: #force_no_inline proc "contextless" (
	p: ^Parser,
	open_angle_start: u32,
	in_jsx_child: bool,
	closing_out: ^ast.Jsx_Closing_Element,
	out_frag_span: ^sp.Span,
) -> _Jsx_Closing_Kind {
	if at(p, .R_Angle) {
		if in_jsx_child {
			advance_for_jsx_child(p)
		} else {
			bump_any(p)
		}
		out_frag_span^ = end_span(p, open_angle_start)
		return .Fragment
	}

	k := cur_kind(p)
	name: ast.Jsx_Element_Name
	if !lexer.kind_is_identifier_name(k) {
		name = _parse_jsx_element_name_unexpected(p)
	} else {
		span, ident_name, contains_dash := _bump_jsx_identifier_ident_name(p)
		is_this := !contains_dash && len(ident_name) == 4 && ident_name == "this"
		name = _parse_jsx_element_name_rest(p, span, ident_name, contains_dash, is_this)
	}
	if in_jsx_child {
		_ = expect_jsx_child(p, .R_Angle)
	} else {
		_ = expect(p, .R_Angle)
	}
	close_span := end_span(p, open_angle_start)
	if intrinsics.unlikely(has_any_error(p)) && !p.oom_hit {
		close_span = enclose_span(close_span, ast.jsx_element_name_span(name))
	}
	if intrinsics.unlikely(p.oom_hit) {
		return .None
	}
	closing_out.span = close_span
	closing_out.name = name
	return .Element
}

@(private = "file", cold, require_results)
_parse_jsx_empty_expression_container :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	in_jsx_child: bool,
) -> (
	ast.Expr,
	sp.Span,
) {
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

@(private = "file", cold, require_results)
_parse_jsx_comma_expression_error :: #force_no_inline proc "contextless" (
	p: ^Parser,
	expr_start: u32,
	first: ast.Expr,
) -> ast.Expr {
	parsed_expr := parse_sequence_expr_rest(p, expr_start, first)
	_ = error_at(
		p,
		diag.DIAG_P_JSX_COMMA_EXPR,
		ast.expr_span(parsed_expr),
		"jsx_unparenthesized_comma",
		hint = "parenthesize_sequence_expression",
	)
	return parsed_expr
}

@(private = "file", require_results)
_parse_jsx_expression_container_fields :: proc "contextless" (
	p: ^Parser,
	start: u32,
	$IN_JSX_CHILD: bool,
) -> (
	expr: ast.Expr,
	span: sp.Span,
) {
	if intrinsics.unlikely(at(p, .R_Curly)) {
		return _parse_jsx_empty_expression_container(p, start, IN_JSX_CHILD)
	}

	// Inside `{...}`: add `.In`, clear `.Decorator` / `.Disallow_Arrow_Return_Type` / `.Disallow_As_Expr`,
	// preserve `.Await` and `.Yield`.
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	expr_start := cur_start(p)
	parsed_expr := parse_assignment_expression_or_higher(p)
	if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
		parsed_expr = _parse_jsx_comma_expression_error(p, expr_start, parsed_expr)
	}
	ctx_restore(p, prev_ctx)

	if intrinsics.likely(p.cur_tok.kind == .R_Curly) {
		when IN_JSX_CHILD {
			advance_for_jsx_child(p)
		} else {
			advance_ident_name(p)
		}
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
_parse_jsx_spread_child :: proc "contextless" (p: ^Parser, start: u32) -> ^ast.Jsx_Spread_Child {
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
_parse_jsx_attributes :: #force_no_inline proc "contextless" (p: ^Parser) -> []ast.Jsx_Attribute_Item {
	// Fast path for 1-attribute elements (`className="x"`, `onClick={fn}`, `disabled`):
	// parses directly into registers with ZERO Small_Buf on this frame; writes straight into
	// a 1-element arena slice when `>` / `/` immediately follows. Multi-attribute elements
	// hand off the first item to the single no-inline `_parse_jsx_attributes_multi` loop.
	first: ast.Jsx_Attribute_Item = ---
	if intrinsics.likely(!has_fatal_error(p) && lexer.kind_is_identifier_name(cur_kind(p))) {
		start := cur_start(p)
		ident_span, ident_name, has_eq := _bump_jsx_attr_name_and_eat_eq(p)
		if intrinsics.likely(has_eq) {
			vk := cur_kind(p)
			if vk == .Str {
				tok := p.cur_tok
				val_span := lexer.token_span(tok)
				raw := cur_src(p)
				flags: ast.String_Lit_Flags
				val: str.JS_String
				if intrinsics.likely(len(raw) >= 2) {
					#no_bounds_check {
						if raw[0] == '\'' {
							flags = {.Single_Quote}
						}
						val = str.JS_String(raw[1:len(raw) - 1])
					}
				} else if len(raw) > 0 && raw[0] == '\'' {
					flags = {.Single_Quote}
				}
				advance_ident_name(p)
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(enclose_span(attr_span, ident_span), val_span)
				}
				nk := cur_kind(p)
				if nk == .R_Angle || nk == .Slash || intrinsics.unlikely(nk == .L_Angle || nk == .Eof || nk == .Host_Stop) {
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
				first.span = attr_span
				first.name.ident = ident_name
				first.value.str = val
				first.value_span = val_span
				first.kind = .String
				first.is_namespaced = false
				first.str_flags = flags
				return _parse_jsx_attributes_multi(p, &first)
			}
			if intrinsics.likely(vk == .L_Curly) {
				val_start := cur_start(p)
				bump_any(p) // consume `{`
				expr, ec_span := _parse_jsx_expression_container_fields(p, val_start, false)
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(attr_span, ident_span)
					if sp.is_valid(ec_span) {
						attr_span = enclose_span(attr_span, ec_span)
					}
				}
				nk := cur_kind(p)
				if nk == .R_Angle || nk == .Slash || intrinsics.unlikely(nk == .L_Angle || nk == .Eof || nk == .Host_Stop) {
					slot := alloc_uninit_slice_1(p, ast.Jsx_Attribute_Item)
					slot[0].span = attr_span
					slot[0].name.ident = ident_name
					slot[0].value.expr = expr
					slot[0].value_span = ec_span
					slot[0].kind = .Expr
					slot[0].is_namespaced = false
					slot[0].str_flags = {}
					return slot
				}
				first.span = attr_span
				first.name.ident = ident_name
				first.value.expr = expr
				first.value_span = ec_span
				first.kind = .Expr
				first.is_namespaced = false
				first.str_flags = {}
				return _parse_jsx_attributes_multi(p, &first)
			}
			// Rare first attribute value (`=<El/>`, `=<>...</>`, or syntax error after `=`).
			return _parse_jsx_attributes_slow_first_value(p, start, ident_span, ident_name)
		}
		after_name_k := cur_kind(p)
		if intrinsics.likely(after_name_k != .Colon) {
			attr_span := end_span(p, start)
			if intrinsics.unlikely(has_any_error(p)) {
				attr_span = enclose_span(attr_span, ident_span)
			}
			if after_name_k == .R_Angle || after_name_k == .Slash || intrinsics.unlikely(after_name_k == .L_Angle || after_name_k == .Eof || after_name_k == .Host_Stop) {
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
			first.span = attr_span
			first.name.ident = ident_name
			first.value.expr = nil
			first.value_span = sp.SPAN_NONE
			first.kind = .Boolean
			first.is_namespaced = false
			first.str_flags = {}
			return _parse_jsx_attributes_multi(p, &first)
		}
		// Rare namespaced first attribute (`xml:lang="en"`).
		return _parse_jsx_attributes_slow_first_namespaced(p, start, ident_span, ident_name)
	}

	return _parse_jsx_attributes_multi(p, nil)
}

@(private = "file", cold, require_results)
_parse_jsx_attributes_slow_first_value :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	ident_span: sp.Span,
	ident_name: string,
) -> []ast.Jsx_Attribute_Item {
	first: ast.Jsx_Attribute_Item = ---
	first.name.ident = ident_name
	first.is_namespaced = false
	_parse_jsx_attribute_value_slow_into(p, &first)
	attr_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		attr_span = enclose_span(attr_span, ident_span)
		if first.kind != .Boolean && sp.is_valid(first.value_span) {
			attr_span = enclose_span(attr_span, first.value_span)
		}
	}
	first.span = attr_span
	return _parse_jsx_attributes_multi(p, &first)
}

@(private = "file", cold, require_results)
_parse_jsx_attributes_slow_first_namespaced :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	ident_span: sp.Span,
	ident_name: string,
) -> []ast.Jsx_Attribute_Item {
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
	first: ast.Jsx_Attribute_Item = ---
	first.name.namespaced = ns
	first.is_namespaced = true
	if at(p, .Eq) {
		advance_for_jsx_attribute_value(p)
		_parse_jsx_attribute_value_into(p, &first)
	} else {
		first.kind = .Boolean
		first.value.expr = nil
		first.value_span = sp.SPAN_NONE
		first.str_flags = {}
	}
	attr_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		attr_span = enclose_span(attr_span, ns.span)
		if first.kind != .Boolean && sp.is_valid(first.value_span) {
			attr_span = enclose_span(attr_span, first.value_span)
		}
	}
	first.span = attr_span
	return _parse_jsx_attributes_multi(p, &first)
}

// Single no-inline multi-attribute loop owning the only Small_Buf(ast.Jsx_Attribute_Item, 4)
// stack frame, with plain-ident attributes (`="str"`, `={expr}`, boolean) inlined and all rare
// paths (namespaced, spread `{...props}`, `=<El/>`, errors) outlined to cold helpers.
@(private = "file", require_results)
_parse_jsx_attributes_multi :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first: ^ast.Jsx_Attribute_Item,
) -> []ast.Jsx_Attribute_Item {
	attrs: Small_Buf(ast.Jsx_Attribute_Item, 4) = ---
	small_buf_init(&attrs)
	if first != nil {
		attrs.inline_buf[0] = first^
		attrs.len = 1
	}

	for !has_fatal_error(p) {
		k := cur_kind(p)
		if intrinsics.likely(lexer.kind_is_identifier_name(k)) {
			start := cur_start(p)
			ident_span, ident_name, has_eq := _bump_jsx_attr_name_and_eat_eq(p)
			if intrinsics.likely(has_eq) {
				vk := cur_kind(p)
				if vk == .Str {
					tok := p.cur_tok
					val_span := lexer.token_span(tok)
					raw := cur_src(p)
					flags: ast.String_Lit_Flags
					val: str.JS_String
					if intrinsics.likely(len(raw) >= 2) {
						#no_bounds_check {
							if raw[0] == '\'' {
								flags = {.Single_Quote}
							}
							val = str.JS_String(raw[1:len(raw) - 1])
						}
					} else if len(raw) > 0 && raw[0] == '\'' {
						flags = {.Single_Quote}
					}
					advance_ident_name(p)
					attr_span := end_span(p, start)
					if intrinsics.unlikely(has_any_error(p)) {
						attr_span = enclose_span(enclose_span(attr_span, ident_span), val_span)
					}
					if slot := small_buf_push_slot(&attrs, p); intrinsics.likely(slot != nil) {
						slot.span = attr_span
						slot.name.ident = ident_name
						slot.value.str = val
						slot.value_span = val_span
						slot.kind = .String
						slot.is_namespaced = false
						slot.str_flags = flags
					}
				} else if intrinsics.likely(vk == .L_Curly) {
					val_start := cur_start(p)
					bump_any(p) // consume `{`
					expr, ec_span := _parse_jsx_expression_container_fields(p, val_start, false)
					attr_span := end_span(p, start)
					if intrinsics.unlikely(has_any_error(p)) {
						attr_span = enclose_span(attr_span, ident_span)
						if sp.is_valid(ec_span) {
							attr_span = enclose_span(attr_span, ec_span)
						}
					}
					if slot := small_buf_push_slot(&attrs, p); intrinsics.likely(slot != nil) {
						slot.span = attr_span
						slot.name.ident = ident_name
						slot.value.expr = expr
						slot.value_span = ec_span
						slot.kind = .Expr
						slot.is_namespaced = false
						slot.str_flags = {}
					}
				} else {
					_parse_jsx_attr_slow_value_push(p, &attrs, start, ident_span, ident_name)
				}
			} else if intrinsics.likely(cur_kind(p) != .Colon) {
				attr_span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					attr_span = enclose_span(attr_span, ident_span)
				}
				if slot := small_buf_push_slot(&attrs, p); intrinsics.likely(slot != nil) {
					slot.span = attr_span
					slot.name.ident = ident_name
					slot.value.expr = nil
					slot.value_span = sp.SPAN_NONE
					slot.kind = .Boolean
					slot.is_namespaced = false
					slot.str_flags = {}
				}
			} else {
				_parse_jsx_attr_namespaced_push(p, &attrs, start, ident_span, ident_name)
			}
			continue
		}
		if k == .R_Angle || k == .Slash || k == .L_Angle || k == .Eof || k == .Host_Stop {
			break
		}
		_parse_jsx_attr_non_ident_push(p, &attrs)
	}

	return small_buf_finish(p, &attrs)
}

@(private = "file", cold)
_parse_jsx_attr_slow_value_push :: #force_no_inline proc "contextless" (
	p: ^Parser,
	attrs: ^Small_Buf(ast.Jsx_Attribute_Item, 4),
	start: u32,
	ident_span: sp.Span,
	ident_name: string,
) {
	scratch: ast.Jsx_Attribute_Item = ---
	out := small_buf_push_slot(attrs, p)
	if out == nil {
		out = &scratch
	}
	out.name.ident = ident_name
	out.is_namespaced = false
	_parse_jsx_attribute_value_slow_into(p, out)
	attr_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		attr_span = enclose_span(attr_span, ident_span)
		if out.kind != .Boolean && sp.is_valid(out.value_span) {
			attr_span = enclose_span(attr_span, out.value_span)
		}
	}
	out.span = attr_span
}

@(private = "file", cold)
_parse_jsx_attr_namespaced_push :: #force_no_inline proc "contextless" (
	p: ^Parser,
	attrs: ^Small_Buf(ast.Jsx_Attribute_Item, 4),
	start: u32,
	ident_span: sp.Span,
	ident_name: string,
) {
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
	scratch: ast.Jsx_Attribute_Item = ---
	out := small_buf_push_slot(attrs, p)
	if out == nil {
		out = &scratch
	}
	out.name.namespaced = ns
	out.is_namespaced = true
	if at(p, .Eq) {
		advance_for_jsx_attribute_value(p)
		_parse_jsx_attribute_value_into(p, out)
	} else {
		out.kind = .Boolean
		out.value.expr = nil
		out.value_span = sp.SPAN_NONE
		out.str_flags = {}
	}
	attr_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		attr_span = enclose_span(attr_span, ns.span)
		if out.kind != .Boolean && sp.is_valid(out.value_span) {
			attr_span = enclose_span(attr_span, out.value_span)
		}
	}
	out.span = attr_span
}

@(private = "file", cold)
_parse_jsx_attr_non_ident_push :: #force_no_inline proc "contextless" (
	p: ^Parser,
	attrs: ^Small_Buf(ast.Jsx_Attribute_Item, 4),
) {
	if cur_kind(p) == .L_Curly {
		sp_attr := _parse_jsx_spread_attribute(p)
		if slot := small_buf_push_slot(attrs, p); intrinsics.likely(slot != nil) {
			slot.span = sp_attr.span
			slot.name.ident = ""
			slot.value.spread = sp_attr
			slot.value_span = sp.SPAN_NONE
			slot.kind = .Spread
			slot.is_namespaced = false
			slot.str_flags = {}
		}
		return
	}
	prev_pos := cur_start(p)
	if slot := small_buf_push_slot(attrs, p); intrinsics.likely(slot != nil) {
		_parse_jsx_attribute_error_into(p, slot)
	} else {
		scratch: ast.Jsx_Attribute_Item = ---
		_parse_jsx_attribute_error_into(p, &scratch)
	}
	if cur_start(p) == prev_pos && !has_fatal_error(p) {
		// Progress guard in Sync_Statements recovery mode.
		bump_any(p)
	}
}

@(private = "file", cold)
_parse_jsx_attribute_error_into :: #force_no_inline proc "contextless" (p: ^Parser, out: ^ast.Jsx_Attribute_Item) {
	start := cur_start(p)
	tok_span := lexer.token_span(p.cur_tok)
	unexpected(p)
	name_span := sp.empty_at(tok_span.start)
	out.name.ident = ""
	out.is_namespaced = false

	if at(p, .Eq) {
		advance_for_jsx_attribute_value(p)
		_parse_jsx_attribute_value_into(p, out)
	} else {
		out.kind = .Boolean
		out.value.expr = nil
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

@(private = "file", cold, require_results)
_parse_jsx_spread_attribute :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Jsx_Spread_Attribute {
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

@(private = "file", cold)
_parse_jsx_attribute_value_slow_into :: #force_no_inline proc "contextless" (p: ^Parser, out: ^ast.Jsx_Attribute_Item) {
	if cur_kind(p) == .L_Angle {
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
		out.value.expr = nil
		out.value_span = sp.SPAN_NONE
		out.str_flags = {}
		return
	}
	unexpected(p)
	out.kind = .Boolean
	out.value.expr = nil
	out.value_span = sp.SPAN_NONE
	out.str_flags = {}
}

@(private = "file", cold)
_parse_jsx_attribute_value_into :: #force_no_inline proc "contextless" (p: ^Parser, out: ^ast.Jsx_Attribute_Item) {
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
	case:
		_parse_jsx_attribute_value_slow_into(p, out)
	}
}

// --- JSX Identifiers ---

@(private = "file", cold)
_emit_jsx_escaped_ident_error :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span, name: string) {
	_ = error_at(
		p,
		diag.DIAG_P_JSX_ESCAPED_IDENT,
		span,
		"escaped_jsx_identifier",
		found = name,
	)
}

@(private = "file", require_results)
_parse_jsx_identifier :: proc "contextless" (p: ^Parser) -> (ident: ast.Jsx_Identifier, contains_dash: bool) {
	if !lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return ast.Jsx_Identifier{span = sp.empty_at(tok_span.start), name = ""}, true
	}
	span, name, has_dash := _bump_jsx_identifier_ident_name(p)
	return ast.Jsx_Identifier{span = span, name = name}, has_dash
}

@(private = "file", require_results)
_bump_jsx_attr_name_and_eat_eq :: #force_inline proc "contextless" (
	p: ^Parser,
) -> (
	span: sp.Span,
	name: string,
	has_eq: bool,
) #no_bounds_check {
	escaped := lexer.token_is_escaped(p.cur_tok)
	_ = continue_lex_jsx_identifier(p)
	span = lexer.token_span(p.cur_tok)
	name = cur_src(p)
	if intrinsics.unlikely(escaped) {
		_emit_jsx_escaped_ident_error(p, span, name)
	}
	if intrinsics.likely(p.lex.fast_flags == {}) {
		bytes := p.lex.bytes
		pos := p.lex.pos
		n := u32(len(bytes))
		if intrinsics.likely(pos < n) {
			raw := raw_data(bytes)
			if intrinsics.likely(raw[pos] == '=') {
				eq_end := pos + 1
				if intrinsics.likely(eq_end >= n || (raw[eq_end] != '=' && raw[eq_end] != '>')) {
					p.lex.pos = eq_end
					lexer.store_token_parts(&p.cur_tok, pos, eq_end, .Eq)
					advance_for_jsx_attribute_value(p)
					return span, name, true
				}
			}
		}
	}
	advance_ident_name(p)
	if cur_kind(p) == .Eq {
		advance_for_jsx_attribute_value(p)
		return span, name, true
	}
	return span, name, false
}

@(private = "file", require_results)
_bump_jsx_identifier_ident_name :: #force_inline proc "contextless" (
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
		_emit_jsx_escaped_ident_error(p, span, name)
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
	a := lhs
	b := rhs
	for {
		if a == nil || b == nil {
			return false
		}
		if a.property.name != b.property.name {
			return false
		}
		switch ao in a.object {
		case ^ast.Ident_Ref:
			bo, ok := b.object.(^ast.Ident_Ref)
			return ok && ao != nil && bo != nil && ao.name == bo.name
		case ^ast.Jsx_Member_Expression:
			bo, ok := b.object.(^ast.Jsx_Member_Expression)
			if !ok {
				return false
			}
			a = ao
			b = bo
		case ^ast.This_Expr:
			_, ok := b.object.(^ast.This_Expr)
			return ok
		case:
			return false
		}
	}
}

@(private = "file", cold)
_emit_jsx_tag_mismatch :: proc "contextless" (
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
