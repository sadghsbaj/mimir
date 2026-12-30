#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"

// --- Type Declaration Binding Identifier ---

// Parse a TS declaration binding identifier (interface/type/enum/type-param), rejecting built-in keyword type names.
@(require_results)
parse_ts_type_binding_identifier :: proc "contextless" (p: ^Parser, syntax_name: string) -> ^ast.Binding_Ident {
	k := cur_kind(p)
	id := parse_binding_identifier(p)
	if k != .Ident {
		check_reserved_ts_type_name(p, k, id.span, syntax_name)
	}
	return id
}

check_reserved_ts_type_name :: proc "contextless" (
	p: ^Parser,
	kind: lexer.Token_Kind,
	span: sp.Span,
	syntax_name: string,
) {
	#partial switch kind {
	case .Any,
	     .Unknown,
	     .Never,
	     .Number,
	     .Bigint,
	     .Boolean,
	     .String,
	     .Symbol,
	     .Object,
	     .Undefined:
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_PARAM,
			span,
			"reserved_type_name",
			expected = syntax_name,
			found = token_kind_str(kind),
		)
	}
}

// --- Lookahead & Dispatch ---

// Zero-checkpoint 1-byte classification after `interface`, `type`, `module`, `namespace`:
// +1: guaranteed same-line BindingIdentifier (never a reserved word, never `await`/`yield`).
// +2: string literal quote (`"` or `'`) -> true for `module`/`namespace`, false for `interface`/`type`.
// -1: guaranteed cannot start a same-line BindingIdentifier or string literal (excludes `\v`, `\f`, `/`, `<`, `-`, `\`).
//  0: fall back to full lexer checkpoint (lowercase reserved-keyword starts, comments, escapes, non-ASCII).
@(private = "file", rodata)
_TS_DECL_IDENT_PEEK_LUT := [128]i8{
	'A' ..= 'Z' = 1,
	'_'         = 1,
	'$'         = 1,
	'g'         = 1,
	'h'         = 1,
	'j'         = 1,
	'k'         = 1,
	'l'         = 1,
	'm'         = 1,
	'o'         = 1,
	'p'         = 1,
	'q'         = 1,
	'u'         = 1,
	'x'         = 1,
	'z'         = 1,
	'"'         = 2,
	'\''        = 2,
	'\n'        = -1,
	'\r'        = -1,
	'='         = -1,
	'('         = -1,
	')'         = -1,
	'['         = -1,
	']'         = -1,
	'{'         = -1,
	'}'         = -1,
	';'         = -1,
	','         = -1,
	'.'         = -1,
	':'         = -1,
	'?'         = -1,
	'!'         = -1,
	'+'         = -1,
	'*'         = -1,
	'%'         = -1,
	'&'         = -1,
	'|'         = -1,
	'^'         = -1,
	'~'         = -1,
	'>'         = -1,
	'0' ..= '9' = -1,
	'@'         = -1,
	'#'         = -1,
	'`'         = -1,
}

// Return true iff the parser cursor is at the start of a TypeScript declaration statement.
@(require_results)
at_start_of_ts_declaration :: proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	k := cur_kind(p)
	#partial switch k {
	case .Var, .Let, .Const, .Function, .Class, .Enum:
		return true
	case .Interface, .Type, .Module, .Namespace:
		if lexer.token_is_escaped(p.cur_tok) {
			return false
		}
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _TS_DECL_IDENT_PEEK_LUT[b]
			if cls == 1 {
				return true
			}
			if cls == 2 {
				return k == .Module || k == .Namespace
			}
			if cls < 0 {
				return false
			}
		}
	case .Abstract,
	     .Accessor,
	     .Async,
	     .Declare,
	     .Private,
	     .Protected,
	     .Public,
	     .Readonly,
	     .Global,
	     .Import,
	     .Export,
	     .Static:
		if lexer.token_is_escaped(p.cur_tok) {
			return false
		}
	case:
		return false
	}

	lex_cp := lex_checkpoint(p)
	result := false
	for {
		#partial switch k {
		case .Var, .Let, .Const, .Function, .Class, .Enum:
			result = true
		case .Interface, .Type:
			next := lex_next_token(p)
			result = !lexer.token_is_on_new_line(next) && is_binding_identifier(p, next.kind)
		case .Module, .Namespace:
			next := lex_next_token(p)
			result = !lexer.token_is_on_new_line(next) && (is_binding_identifier(p, next.kind) || next.kind == .Str)
		case .Abstract,
		     .Accessor,
		     .Async,
		     .Declare,
		     .Private,
		     .Protected,
		     .Public,
		     .Readonly:
			next := lex_next_token(p)
			if lexer.token_is_on_new_line(next) {
				result = false
				break
			}
			k = next.kind
			continue
		case .Global:
			next := lex_next_token(p)
			result = next.kind == .Ident || next.kind == .L_Curly || next.kind == .Export
		case .Import:
			next := lex_next_token(p).kind
			result = next == .Str || next == .Star || next == .L_Curly || lexer.kind_is_identifier(next)
		case .Export:
			next := lex_next_token(p).kind
			if next == .Type {
				next = lex_next_token(p).kind
			}
			if next == .Eq || next == .Star || next == .Default || next == .L_Curly || next == .At || next == .As {
				result = true
				break
			}
			k = next
			continue
		case .Static:
			k = lex_next_token(p).kind
			continue
		case:
			result = false
		}
		break
	}
	lex_rewind(p, lex_cp)
	return result
}

// Parse a TypeScript declaration statement (potentially prefixed with `declare`, `abstract`, `async`, decorators, etc.).
@(require_results)
parse_ts_declaration_statement :: proc "contextless" (
	p: ^Parser,
	start: u32,
	stmt_ctx: Statement_Context,
	decorators: []^ast.Decorator,
) -> ast.Stmt {
	prev_ctx := p.ctx
	mods: Modifiers = ---
	eat_modifiers_before_declaration_into(p, &mods)
	if dec_mod, has_dec := modifiers_get(&mods, .Declare); has_dec {
		if ctx_has_ambient(prev_ctx) && !ctx_has_top_level(prev_ctx) {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
				modifier_span(dec_mod),
				"declare_in_ambient_context",
			)
		}
	}

	if modifiers_contains(&mods, .Declare) {
		p.ctx += {.Ambient}
	}
	if modifiers_contains(&mods, .Async) {
		p.ctx += {.Await}
	}

	// Reject modifiers (e.g. `declare export as namespace X`, `static export as namespace X`)
	// cleanly with a single diagnostic and consume the UMD namespace export without cascading errors.
	if modifiers_contains(&mods, .Export) && at(p, .As) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .Namespace {
		verify_modifiers(p, &mods, {.Export}, "invalid_export_modifier")
		ns_export := parse_ts_namespace_export_declaration(p, start)
		p.ctx = prev_ctx
		return ns_export
	}

	decl := parse_declaration_with_modifiers(p, start, &mods, decorators)
	p.ctx = prev_ctx

	if stmt_ctx_is_single_statement(stmt_ctx) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			ast.decl_span(decl),
			"ts_declaration_in_single_stmt",
			hint = "wrap_in_block",
		)
	}
	return decl_to_stmt(decl)
}

// --- Type Alias ---

@(require_results)
parse_ts_type_alias_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Type_Alias_Declaration {
	_ = expect(p, .Type)
	prev := ctx_with(p, {}, {.Await})
	defer ctx_restore(p, prev)
	// Keep type-alias RHS bodies (e.g. `Awaited<T>`, `FlatArray<Arr, D>`) eagerly parsed so
	// conditional `infer` scans and recursive type-literal detection observe full member ASTs.
	saved_lazy := p.opts.lazy_dts_bodies
	p.opts.lazy_dts_bodies = false
	defer p.opts.lazy_dts_bodies = saved_lazy

	name := parse_ts_type_binding_identifier(p, "type_alias")
	type_params := parse_ts_type_parameters(p, true, false)
	_ = expect(p, .Eq)

	ty: ast.Ts_Type
	if at(p, .Intrinsic) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind != .Dot {
		intr_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		ty = alloc_node(p, ast.Ts_Intrinsic_Keyword{span = intr_span}, .Ts_Intrinsic_Keyword)
	} else {
		ty = parse_ts_type(p)
	}

	_ = asi(p)
	verify_modifiers(p, mods, {.Declare}, "invalid_type_alias_modifier")

	span := span_enclosing(end_span(p, start), name.span, ast.ts_type_span(ty))
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	return alloc_node(p, ast.Ts_Type_Alias_Declaration{
		span            = span,
		name            = name,
		type_parameters = type_params,
		type_annotation = ty,
		declare         = modifiers_contains(mods, .Declare),
	}, .Ts_Type_Alias_Declaration)
}

// --- Interface ---

@(require_results)
parse_ts_interface_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Interface_Declaration {
	_ = expect(p, .Interface)
	prev := ctx_with(p, {}, {.Await})
	defer ctx_restore(p, prev)

	name := parse_ts_type_binding_identifier(p, "interface")
	type_params := parse_ts_type_parameters(p, true, false)

	extends: []^ast.Ts_Interface_Heritage
	has_extends := false
	for !has_fatal_error(p) {
		if at(p, .Extends) {
			if has_extends {
				_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, lexer.token_span(p.cur_tok), "duplicate_extends_clause")
			}
			has_extends = true
			extends = _parse_ts_interface_extends_clause(p)
		} else if at(p, .Implements) {
			impl_span := lexer.token_span(p.cur_tok)
			_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, impl_span, "interface_cannot_use_implements")
			_ = parse_ts_implements_clause(p)
		} else {
			break
		}
	}

	body := _parse_ts_interface_body(p)
	verify_modifiers(p, mods, {.Declare}, "invalid_interface_modifier")

	span := span_enclosing(end_span(p, start), name.span, body.span)
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	for ext in extends {
		if ext != nil {
			span = enclose_span(span, ext.span)
		}
	}
	return alloc_node(p, ast.Ts_Interface_Declaration{
		span            = span,
		name            = name,
		type_parameters = type_params,
		extends         = extends,
		body            = body,
		declare         = modifiers_contains(mods, .Declare),
	}, .Ts_Interface_Declaration)
}

@(private = "file", require_results)
_parse_ts_interface_extends_clause :: proc "contextless" (p: ^Parser) -> []^ast.Ts_Interface_Heritage {
	extends_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `extends`

	if at(p, .L_Curly) {
		_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, extends_span, "empty_extends_clause")
		return nil
	}

	buf: Small_Buf(^ast.Ts_Interface_Heritage, 2) = ---
	small_buf_init(&buf)

	for !has_fatal_error(p) {
		item_start := cur_start(p)
		expr: ast.Expr
		type_args: ^ast.Ts_Type_Parameter_Instantiation

		if at(p, .This) || is_identifier_reference(p, cur_kind(p)) {
			cp := checkpoint(p)
			is_this := at(p, .This)
			expr = _parse_interface_heritage_expr(p, item_start)
			type_args = parse_ts_type_arguments(p)
			k := cur_kind(p)
			if k == .Comma || k == .L_Curly || k == .Extends || k == .Implements || k == .Eof || k == .Host_Stop {
				if is_this {
					_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, end_span(p, item_start), "interface_cannot_extend_this")
				}
			} else {
				rewind(p, cp)
				expr = _parse_invalid_interface_heritage_expr(p)
				type_args = nil
			}
		} else {
			expr = _parse_invalid_interface_heritage_expr(p)
		}

		h_span := enclose_span(end_span(p, item_start), ast.expr_span(expr))
		if type_args != nil {
			h_span = enclose_span(h_span, type_args.span)
		}
		h := alloc_node(p, ast.Ts_Interface_Heritage{
			span           = h_span,
			expression     = expr,
			type_arguments = type_args,
		}, .Ts_Interface_Heritage)
		small_buf_push(&buf, h, p)

		if !at(p, .Comma) {
			break
		}
		comma_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		if at(p, .L_Curly) {
			_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, comma_span, "trailing_comma_in_extends")
			break
		}
	}

	return small_buf_finish(p, &buf)
}

@(private = "file", require_results)
_parse_interface_heritage_expr :: proc "contextless" (p: ^Parser, start: u32) -> ast.Expr {
	left: ast.Expr
	if at(p, .This) {
		tok_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		left = alloc_node(p, ast.This_Expr{span = tok_span}, .This_Expr)
	} else {
		left = parse_identifier_reference(p)
	}
	for eat(p, .Dot) && !has_fatal_error(p) {
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			prop_span, prop_flags, prop_name := parse_identifier_name_parts(p)
			left = alloc_static_member_expr(
				p,
				span_enclosing(end_span(p, start), ast.expr_span(left), prop_span),
				false,
				left,
				prop_span,
				prop_flags,
				prop_name,
			)
		} else {
			unexpected(p)
			break
		}
	}
	return left
}

@(private = "file", require_results)
_parse_invalid_interface_heritage_expr :: proc "contextless" (p: ^Parser) -> ast.Expr {
	expr := parse_assignment_expression_or_higher(p)
	_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, ast.expr_span(expr), "invalid_interface_extends_expr")
	return expr
}

@(private = "file", require_results)
_parse_ts_interface_body :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Interface_Body {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if p.opts.lazy_dts_bodies && p.is_dts_flag && !p.opts.retain_tokens && !p.opts.attach_comments && at(p, .L_Curly) {
		start_local := open_span.end - p.base_offset
		if close_end, is_empty, ok := lexer.skip_balanced_curly_body_from(&p.lex, start_local); ok {
			close_tok := lexer.Token{kind = .R_Curly, start = close_end - 1, end = close_end}
			p.cur_tok = close_tok
			p.lex.trivia.previous_token = close_tok
			advance(p)
			return alloc_node(p, ast.Ts_Interface_Body{
				span = sp.from_bounds(open_span.start, close_end),
				lazy = !is_empty,
			}, .Ts_Interface_Body)
		}
	}
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Ts_Interface_Body{span = end_span(p, start)}, .Ts_Interface_Body)
	}

	body_slice := parse_ts_signature_list(p, open_span)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for m in body_slice {
			if m != nil {
				span = enclose_span(span, ast.ts_signature_span(m))
			}
		}
	}
	return alloc_node(p, ast.Ts_Interface_Body{
		span = span,
		body = body_slice,
	}, .Ts_Interface_Body)
}

@(require_results)
parse_ts_signature_list :: proc "contextless" (p: ^Parser, open_span: sp.Span) -> []ast.Ts_Signature {
	members: Small_Buf(ast.Ts_Signature, 8) = ---
	small_buf_init(&members)
	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		sig := parse_ts_type_member(p)
		small_buf_push(&members, sig, p)
		if cur_start(p) == before_start && cur_kind(p) == before_kind {
			if has_fatal_error(p) || at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
				break
			}
			bump_any(p)
		}
	}
	_ = expect_closing(p, .R_Curly, open_span)
	return small_buf_finish(p, &members)
}

// --- Enum ---

@(require_results)
parse_ts_enum_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
	is_const: bool,
) -> ^ast.Ts_Enum_Declaration {
	_ = expect(p, .Enum)
	prev := ctx_with(p, {}, {.Await})
	defer ctx_restore(p, prev)

	name := parse_ts_type_binding_identifier(p, "enum")
	body := _parse_ts_enum_body(p)
	verify_modifiers(p, mods, {.Declare, .Const}, "invalid_enum_modifier")

	is_declare := modifiers_contains(mods, .Declare)
	if !is_declare && !ctx_has_ambient(p.ctx) {
		p.program_flags += {.Has_Non_Erasable_Ts}
	}

	span := span_enclosing(end_span(p, start), name.span, body.span)
	return alloc_node(p, ast.Ts_Enum_Declaration{
		span     = span,
		name     = name,
		body     = body,
		is_const = is_const,
		declare  = is_declare,
	}, .Ts_Enum_Declaration)
}

@(private = "file", require_results)
_parse_ts_enum_body :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Enum_Body {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Ts_Enum_Body{span = end_span(p, start)}, .Ts_Enum_Body)
	}

	prev := ctx_with(p, {}, {.Await, .Yield, .Top_Level})
	defer ctx_restore(p, prev)

	members: Small_Buf(^ast.Ts_Enum_Member, 4) = ---
	small_buf_init(&members)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		m := _parse_ts_enum_member(p)
		small_buf_push(&members, m, p)
		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	member_slice := small_buf_finish(p, &members)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for m in member_slice {
			if m != nil {
				span = enclose_span(span, m.span)
			}
		}
	}
	return alloc_node(p, ast.Ts_Enum_Body{
		span    = span,
		members = member_slice,
	}, .Ts_Enum_Body)
}

@(private = "file", require_results)
_parse_ts_enum_member :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Enum_Member {
	start := cur_start(p)
	name, computed := _parse_ts_enum_member_name(p)

	// Reject canonical numeric string member names (e.g. `"0"`, `"-1"`, `"123"`).
	str_val: str.JS_String
	has_str := false
	switch v in name {
	case ^ast.Ident_Name:
	case ^ast.String_Literal:
		if v != nil {
			str_val = v.value
			has_str = true
		}
	case ^ast.Template_Literal:
		if v != nil && len(v.quasis) == 1 && !(.Cooked_Invalid in v.quasis[0].flags) {
			str_val = v.quasis[0].cooked
			has_str = true
		}
	}
	if has_str {
		if utf8, ok := str.js_str_as_utf8(str_val); ok && _is_canonical_numeric_enum_string(utf8) {
			_ = error_at(p, diag.DIAG_T_INVALID_ENUM, ts_enum_member_name_span(name), "enum_member_numeric_name")
		}
	}

	init: ast.Expr
	if eat(p, .Eq) {
		prev_in := ctx_with(p, {.In})
		init = parse_assignment_expression_or_higher(p)
		ctx_restore(p, prev_in)
	}

	span := enclose_span(end_span(p, start), ts_enum_member_name_span(name))
	if init != nil {
		span = enclose_span(span, ast.expr_span(init))
	}
	return alloc_node(p, ast.Ts_Enum_Member{
		span        = span,
		computed    = computed,
		name        = name,
		initializer = init,
	}, .Ts_Enum_Member)
}

@(private = "file", require_results)
_parse_ts_enum_member_name :: proc "contextless" (p: ^Parser) -> (ast.Ts_Enum_Member_Name, bool) {
	k := cur_kind(p)
	#partial switch k {
	case .Str:
		return parse_string_literal(p), false

	case .L_Brack:
		open_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		prev := ctx_with(p, {.In})
		expr := parse_assignment_expression_or_higher(p)
		ctx_restore(p, prev)
		_ = expect_closing(p, .R_Brack, open_span)

		#partial switch e in expr {
		case ^ast.String_Literal:
			if e != nil {
				return e, true
			}
		case ^ast.Template_Literal:
			if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
				return e, true
			}
		case ^ast.Numeric_Literal:
			if e != nil {
				_ = _fail_or_error(p, diag.Diagnostic{
					span     = e.span,
					code     = diag.DIAG_T_INVALID_ENUM,
					severity = .Error,
					tag      = "enum_member_numeric_name",
				})
				return alloc_node(p, ast.Ident_Name{span = e.span}, .Ident_Name), true
			}
		}
		expr_span := ast.expr_span(expr)
		_ = _fail_or_error(p, diag.Diagnostic{
			span     = expr_span,
			code     = diag.DIAG_T_INVALID_ENUM,
			severity = .Error,
			tag      = "computed_enum_member_name",
		})
		return alloc_node(p, ast.Ident_Name{span = expr_span}, .Ident_Name), true

	case .No_Sub_Template, .Template_Head:
		tok_span := lexer.token_span(p.cur_tok)
		_ = _fail_or_error(p, diag.Diagnostic{
			span     = tok_span,
			code     = diag.DIAG_T_INVALID_ENUM,
			severity = .Error,
			tag      = "template_enum_member_name",
		})
		if !has_fatal_error(p) {
			_ = parse_template_literal(p, false)
		}
		return alloc_node(p, ast.Ident_Name{span = tok_span}, .Ident_Name), false
	}

	if lexer.kind_is_number(k) {
		tok_span := lexer.token_span(p.cur_tok)
		_ = _fail_or_error(p, diag.Diagnostic{
			span     = tok_span,
			code     = diag.DIAG_T_INVALID_ENUM,
			severity = .Error,
			tag      = "enum_member_numeric_name",
		})
		if !has_fatal_error(p) {
			bump_any(p)
		}
		return alloc_node(p, ast.Ident_Name{span = tok_span}, .Ident_Name), false
	}

	if lexer.kind_is_identifier_name(k) {
		return parse_identifier_name(p), false
	}

	tok_span := lexer.token_span(p.cur_tok)
	unexpected(p)
	return alloc_node(p, ast.Ident_Name{span = sp.empty_at(tok_span.start)}, .Ident_Name), false
}

@(private = "file", require_results)
_is_canonical_numeric_enum_string :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	b0 := s[0]
	if !(b0 == '-' || (b0 >= '0' && b0 <= '9')) {
		return false
	}
	if s == "-0" {
		return false
	}
	return _is_canonical_numeric_enum_string_ctx(s)
}

@(private = "file", cold, require_results)
_is_canonical_numeric_enum_string_ctx :: #force_no_inline proc "contextless" (s: string) -> bool {
	context = runtime.default_context()
	val, ok := strconv.parse_f64(s)
	if !ok {
		return false
	}
	// Reject NaN/Inf.
	if val != val || val > 1.7976931348623157e+308 || val < -1.7976931348623157e+308 {
		return false
	}
	// Check exact canonical representation for integer/simple decimal forms (`0`, `-1`, `42`, `1.5`, etc.).
	// Reject leading/trailing whitespace, leading zeros like "01", or "-0" (whose canonical JS string is "0").
	buf: [64]u8
	formatted := strconv.write_float(buf[:], val, 'g', -1, 64, {})
	return formatted == s
}

// --- Namespace / Module / Global ---

@(require_results)
parse_ts_module_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Module_Declaration {
	if at(p, .Global) {
		return _parse_ts_global_declaration(p, start, mods)
	}

	kind := ast.Ts_Module_Decl_Kind.Namespace
	if eat(p, .Namespace) {
		kind = .Namespace
	} else {
		_ = expect(p, .Module)
		if at(p, .Str) {
			return _parse_ts_external_module_declaration(p, start, mods)
		}
		kind = .Module
	}

	id := parse_binding_identifier(p)
	decl := _parse_ts_namespace_chain(p, start, kind, mods, id)
	if !decl.declare && !ctx_has_ambient(p.ctx) && _ts_module_is_instantiated(decl) {
		p.program_flags += {.Has_Non_Erasable_Ts}
	}
	return decl
}

@(private = "file", require_results)
_parse_ts_external_module_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Module_Declaration {
	id := parse_string_literal(p)
	if !ctx_has_ambient(p.ctx) {
		_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, id.span, "quoted_module_only_in_ambient")
	}

	attrs: ^ast.With_Clause
	if at(p, .With) && !lexer.token_is_escaped(p.cur_tok) {
		attrs = _parse_ts_module_declaration_attributes(p)
	}

	body: ast.Ts_Module_Decl_Body
	if at(p, .L_Curly) {
		body = _parse_ts_module_block(p, false)
	} else {
		_ = asi(p)
	}

	verify_modifiers(p, mods, {.Declare}, "invalid_module_modifier")

	span := enclose_span(end_span(p, start), id.span)
	if attrs != nil {
		span = enclose_span(span, attrs.span)
	}
	if body != nil {
		span = enclose_span(span, ts_module_decl_body_span(body))
	}
	return alloc_node(p, ast.Ts_Module_Declaration{
		span       = span,
		name       = id,
		body       = body,
		attributes = attrs,
		kind       = .Module,
		declare    = modifiers_contains(mods, .Declare),
	}, .Ts_Module_Declaration)
}

@(private = "file", require_results)
_parse_ts_module_declaration_attributes :: proc "contextless" (p: ^Parser) -> ^ast.With_Clause {
	start := cur_start(p)
	bump_any(p) // consume `with`
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.With_Clause{
			span    = end_span(p, start),
			keyword = .With,
		}, .With_Clause)
	}

	entries: Small_Buf(^ast.Import_Attribute, 4) = ---
	small_buf_init(&entries)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		entry_start := cur_start(p)
		if parse_contextual_modifier(p, .Readonly) {
			_ = error_at(p, diag.DIAG_T_INVALID_MODIFIER, end_span(p, entry_start), "readonly_import_attribute")
		}

		key: ast.Import_Attribute_Key
		key_span: sp.Span
		if at(p, .Str) {
			sl := parse_string_literal(p)
			key = sl
			key_span = sl.span
		} else if lexer.kind_is_identifier_name(cur_kind(p)) {
			id := parse_identifier_name(p)
			key = id
			key_span = id.span
		} else {
			unexpected(p)
			break
		}

		_ = expect(p, .Colon)
		val: ^ast.String_Literal
		if at(p, .Str) {
			val = parse_string_literal(p)
		} else if at(p, .No_Sub_Template) || at(p, .Template_Head) {
			tpl := parse_template_literal(p, false)
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, tpl.span, "module_attr_value_must_be_string")
			val = alloc_node(p, ast.String_Literal{span = tpl.span}, .String_Literal)
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			_ = _fail_or_error(p, diag.Diagnostic{
				span     = tok_span,
				code     = diag.DIAG_T_INVALID_NAMESPACE,
				severity = .Error,
				tag      = "module_attr_value_must_be_string",
				expected = "string",
				found    = token_display_name(p, p.cur_tok),
			})
			val = alloc_node(p, ast.String_Literal{span = sp.empty_at(tok_span.start)}, .String_Literal)
		}

		parse_type_member_semicolon(p)
		entry := alloc_node(p, ast.Import_Attribute{
			span  = span_enclosing(end_span(p, entry_start), key_span, val.span),
			key   = key,
			value = val,
		}, .Import_Attribute)
		small_buf_push(&entries, entry, p)
	}

	_ = expect_closing(p, .R_Curly, open_span)
	entry_slice := small_buf_finish(p, &entries)
	span := end_span(p, start)
	for e in entry_slice {
		if e != nil {
			span = enclose_span(span, e.span)
		}
	}
	return alloc_node(p, ast.With_Clause{
		span         = span,
		keyword      = .With,
		with_entries = entry_slice,
	}, .With_Clause)
}

@(private = "file", require_results)
_parse_ts_namespace_chain :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Ts_Module_Decl_Kind,
	mods: ^Modifiers,
	id: ^ast.Binding_Ident,
) -> ^ast.Ts_Module_Declaration {
	if !enter_depth(p) {
		body := alloc_node(p, ast.Ts_Module_Block{span = sp.empty_at(p.prev_token_end)}, .Ts_Module_Block)
		return alloc_node(p, ast.Ts_Module_Declaration{
			span    = span_enclosing(end_span(p, start), id.span, body.span),
			name    = id,
			body    = body,
			kind    = kind,
			declare = modifiers_contains(mods, .Declare),
		}, .Ts_Module_Declaration)
	}
	defer exit_depth(p)

	body: ast.Ts_Module_Decl_Body
	if eat(p, .Dot) {
		nested_start := cur_start(p)
		nested_id: ^ast.Binding_Ident
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			tok_span := lexer.token_span(p.cur_tok)
			name := cur_ident_str(p)
			bump_any(p)
			nested_id = alloc_node(p, ast.Binding_Ident{span = tok_span, name = name}, .Binding_Ident)
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			unexpected(p)
			nested_id = alloc_node(p, ast.Binding_Ident{span = sp.empty_at(tok_span.start)}, .Binding_Ident)
		}
		empty_mods := modifiers_empty()
		body = _parse_ts_namespace_chain(p, nested_start, kind, &empty_mods, nested_id)
	} else {
		body = _parse_ts_module_block(p, true)
	}

	verify_modifiers(p, mods, {.Declare}, "invalid_namespace_modifier")
	span := span_enclosing(end_span(p, start), id.span, ts_module_decl_body_span(body))
	return alloc_node(p, ast.Ts_Module_Declaration{
		span    = span,
		name    = id,
		body    = body,
		kind    = kind,
		declare = modifiers_contains(mods, .Declare),
	}, .Ts_Module_Declaration)
}

@(private = "file", require_results)
_parse_ts_global_declaration :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Module_Declaration {
	kw_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .Global)
	name := alloc_node(p, ast.Ident_Name{span = kw_span, name = "global"}, .Ident_Name)

	body: ast.Ts_Module_Decl_Body
	if at(p, .L_Curly) {
		body = _parse_ts_module_block(p, false)
	} else {
		_ = expect(p, .L_Curly)
		body = alloc_node(p, ast.Ts_Module_Block{span = sp.empty_at(p.prev_token_end)}, .Ts_Module_Block)
	}

	verify_modifiers(p, mods, {.Declare}, "invalid_global_modifier")
	span := span_enclosing(end_span(p, start), name.span, ts_module_decl_body_span(body))
	return alloc_node(p, ast.Ts_Module_Declaration{
		span    = span,
		name    = name,
		body    = body,
		kind    = .Global,
		declare = modifiers_contains(mods, .Declare),
	}, .Ts_Module_Declaration)
}

@(private = "file", require_results)
_parse_ts_module_block :: proc "contextless" (p: ^Parser, in_ns_body: bool) -> ^ast.Ts_Module_Block {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Ts_Module_Block{span = end_span(p, start)}, .Ts_Module_Block)
	}

	prev_ctx := ctx_with(p, {}, {.Top_Level})
	prev_ns := p.state.in_ts_namespace_body
	prev_reported := p.state.reported_ambient_statement
	p.state.in_ts_namespace_body = in_ns_body
	p.state.reported_ambient_statement = false

	dirs, stmts := parse_directives_and_statements(p, false)

	p.state.in_ts_namespace_body = prev_ns
	p.state.reported_ambient_statement = prev_reported
	ctx_restore(p, prev_ctx)

	_ = expect_closing(p, .R_Curly, open_span)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for d in dirs {
			if d != nil {
				span = enclose_span(span, d.span)
			}
		}
		for s in stmts {
			if s != nil {
				span = enclose_span(span, ast.stmt_span(s))
			}
		}
	}
	return alloc_node(p, ast.Ts_Module_Block{
		span       = span,
		directives = dirs,
		body       = stmts,
	}, .Ts_Module_Block)
}

// Inline validation for statements directly inside an internal namespace (`namespace N {}` / `module N {}`).
check_namespace_body_statement :: proc "contextless" (p: ^Parser, stmt: ast.Stmt) {
	#partial switch s in stmt {
	case ^ast.Export_Default_Declaration:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "default_export_in_namespace")
		}
	case ^ast.Ts_Export_Assignment:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "export_assignment_in_namespace")
		}
	case ^ast.Export_From_Declaration:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "export_from_in_namespace")
		}
	case ^ast.Export_All_Declaration:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "export_all_in_namespace")
		}
	case ^ast.Ts_Namespace_Export_Declaration:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "global_export_in_namespace")
		}
	case ^ast.Import_Declaration:
		if s != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "import_in_namespace")
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if s != nil {
			if _, is_ext := s.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
				_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "external_import_in_namespace")
			}
		}
	case ^ast.Export_Declaration:
		if s != nil {
			if imp, is_imp := s.declaration.(^ast.Ts_Import_Equals_Declaration); is_imp && imp != nil {
				if _, is_ext := imp.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
					_ = error_at(p, diag.DIAG_T_INVALID_NAMESPACE, s.span, "external_import_in_namespace")
				}
			}
		}
	}
}

// Report an ambient-context error once per ambient block when a non-declaration runtime statement appears.
check_ambient_statement :: proc "contextless" (p: ^Parser, stmt: ast.Stmt) {
	if !ctx_has_ambient(p.ctx) || p.state.reported_ambient_statement {
		return
	}
	#partial switch s in stmt {
	case ^ast.Empty_Stmt,
	     ^ast.Variable_Declaration,
	     ^ast.Function_Node,
	     ^ast.Class_Node,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Module_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_Default_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Export_Assignment,
	     ^ast.Ts_Namespace_Export_Declaration,
	     ^ast.Invalid_Stmt:
		return
	}
	p.state.reported_ambient_statement = true
	_ = error_at(
		p,
		diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
		ast.stmt_span(stmt),
		"statement_in_ambient_context",
	)
}

@(private = "file", require_results)
_ts_module_is_instantiated :: proc "contextless" (decl: ^ast.Ts_Module_Declaration) -> bool {
	if decl == nil || decl.declare {
		return false
	}
	switch b in decl.body {
	case ^ast.Ts_Module_Declaration:
		return _ts_module_is_instantiated(b)
	case ^ast.Ts_Module_Block:
		if b == nil {
			return false
		}
		for s in b.body {
			if _stmt_instantiates_namespace(s) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_instantiates_namespace :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Empty_Stmt:
		return false
	case ^ast.Ts_Module_Declaration:
		return _ts_module_is_instantiated(s)
	case ^ast.Export_Declaration:
		if s == nil {
			return false
		}
		#partial switch d in s.declaration {
		case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
			return false
		case ^ast.Ts_Module_Declaration:
			return _ts_module_is_instantiated(d)
		}
		return true
	case ^ast.Ts_Import_Equals_Declaration:
		return s != nil && s.import_kind == .Value
	}
	return stmt != nil
}

// --- Import Equals / Export Assignment / Namespace Export ---

@(require_results)
parse_ts_import_equals_declaration :: proc "contextless" (
	p: ^Parser,
	import_kind: ast.Import_Or_Export_Kind,
	identifier: ^ast.Binding_Ident,
	start: u32,
) -> ^ast.Ts_Import_Equals_Declaration {
	_ = expect(p, .Eq)

	ref_start := cur_start(p)
	mod_ref: ast.Ts_Module_Ref
	is_external := false

	if at(p, .Require) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .L_Paren {
		is_external = true
		bump_any(p) // consume `require`
		open_span := lexer.token_span(p.cur_tok)
		bump_any(p) // consume `(`
		expr: ^ast.String_Literal
		if at(p, .Str) {
			expr = parse_string_literal(p)
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_IMPORT_EXPORT,
				tok_span,
				"expected_require_string",
				expected = "string",
				found = token_display_name(p, p.cur_tok),
			)
			expr = alloc_node(p, ast.String_Literal{span = sp.empty_at(tok_span.start)}, .String_Literal)
		}
		_ = expect_closing(p, .R_Paren, open_span)
		mod_ref = alloc_node(p, ast.Ts_External_Module_Reference{
			span       = enclose_span(end_span(p, ref_start), expr.span),
			expression = expr,
		}, .Ts_External_Module_Reference)
	} else {
		mod_ref = _parse_ts_module_reference(p, ref_start)
	}

	_ = asi(p)
	span := span_enclosing(end_span(p, start), identifier.span, ts_module_ref_span(mod_ref))

	if !is_ts(p) {
		_ = error_at(p, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, span, "import_equals_in_js")
	}
	if import_kind == .Type && !is_external {
		_ = error_at(p, diag.DIAG_T_INVALID_IMPORT_EXPORT, span, "import_alias_cannot_use_import_type")
	}
	if import_kind == .Value && is_external && !ctx_has_ambient(p.ctx) {
		p.program_flags += {.Has_Non_Erasable_Ts}
	}

	decl := alloc_node(p, ast.Ts_Import_Equals_Declaration{
		span             = span,
		import_kind      = import_kind,
		name             = identifier,
		module_reference = mod_ref,
	}, .Ts_Import_Equals_Declaration)
	visit_ts_import_equals_declaration(&p.module_builder, p, decl)
	return decl
}

@(private = "file", require_results)
_parse_ts_module_reference :: proc "contextless" (p: ^Parser, start: u32) -> ast.Ts_Module_Ref {
	_check_ts_module_ref_name(p)
	if !lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return alloc_node(p, ast.Ident_Ref{span = sp.empty_at(tok_span.start)}, .Ident_Ref)
	}
	tok_span := lexer.token_span(p.cur_tok)
	name := cur_ident_str(p)
	bump_any(p)
	tn: ast.Ts_Type_Name = alloc_node(p, ast.Ident_Ref{span = tok_span, name = name}, .Ident_Ref)
	for eat(p, .Dot) && !has_fatal_error(p) {
		_check_ts_module_ref_name(p)
		right: ^ast.Ident_Name
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			right = parse_identifier_name(p)
		} else {
			r_span := lexer.token_span(p.cur_tok)
			unexpected(p)
			right = alloc_node(p, ast.Ident_Name{span = sp.empty_at(r_span.start)}, .Ident_Name)
		}
		tn = alloc_node(p, ast.Ts_Qualified_Name{
			span  = span_enclosing(end_span(p, start), ts_type_name_span(tn), right.span),
			left  = tn,
			right = right,
		}, .Ts_Qualified_Name)
	}
	#partial switch v in tn {
	case ^ast.Ident_Ref:
		return v
	case ^ast.Ts_Qualified_Name:
		return v
	}
	return alloc_node(p, ast.Ident_Ref{span = sp.empty_at(start)}, .Ident_Ref)
}

@(private = "file")
_check_ts_module_ref_name :: proc "contextless" (p: ^Parser) {
	k := cur_kind(p)
	if lexer.kind_is_reserved_keyword(k) && k != .Await && k != .Yield {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_IMPORT_EXPORT,
			lexer.token_span(p.cur_tok),
			"reserved_word_in_module_reference",
			found = token_kind_str(k),
		)
	}
}

@(require_results)
parse_ts_export_assignment :: proc "contextless" (p: ^Parser, start: u32) -> ^ast.Ts_Export_Assignment {
	_ = expect(p, .Eq)
	prev := ctx_with(p, {.In})
	expr := parse_assignment_expression_or_higher(p)
	ctx_restore(p, prev)
	_ = asi(p)

	if !ctx_has_ambient(p.ctx) {
		p.program_flags += {.Has_Non_Erasable_Ts}
	}

	node := alloc_node(p, ast.Ts_Export_Assignment{
		span       = enclose_span(end_span(p, start), ast.expr_span(expr)),
		expression = expr,
	}, .Ts_Export_Assignment)
	visit_ts_export_assignment(&p.module_builder, p, node)
	return node
}

@(require_results)
parse_ts_namespace_export_declaration :: proc "contextless" (p: ^Parser, start: u32) -> ^ast.Ts_Namespace_Export_Declaration {
	_ = expect(p, .As)
	_ = expect(p, .Namespace)
	name: ^ast.Ident_Name
	if is_binding_identifier(p, cur_kind(p)) {
		name = parse_identifier_name(p)
	} else {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		name = alloc_node(p, ast.Ident_Name{span = sp.empty_at(tok_span.start)}, .Ident_Name)
	}
	_ = asi(p)
	node := alloc_node(p, ast.Ts_Namespace_Export_Declaration{
		span = enclose_span(end_span(p, start), name.span),
		name = name,
	}, .Ts_Namespace_Export_Declaration)
	visit_ts_namespace_export_declaration(&p.module_builder, p, node)
	return node
}

// --- Legacy Type Assertion & `this` Parameter ---

// Parse `<Type>expr` legacy TypeScript angle-bracket type assertion (only when is_ts && !is_jsx).
@(require_results)
parse_ts_type_assertion :: proc "contextless" (p: ^Parser) -> ast.Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Angle)
	ty := parse_ts_type(p)
	_ = re_lex_ts_r_angle(p)
	_ = expect_closing(p, .R_Angle, open_span)
	expr := parse_unary_expression_or_higher(p)
	span := span_enclosing(end_span(p, start), ast.ts_type_span(ty), ast.expr_span(expr))

	p.program_flags += {.Has_Non_Erasable_Ts}
	if p.sf != nil && (p.sf.desc.extension == .MTS || p.sf.desc.extension == .CTS) {
		_ = error_at(p, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, span, "angle_bracket_assertion_in_mts_cts")
	}

	return alloc_node(p, ast.Ts_Type_Assertion{
		span            = span,
		type_annotation = ty,
		expression      = expr,
	}, .Ts_Type_Assertion)
}

// Parse a leading `this[: Type]` parameter in functions, methods, and signatures.
@(require_results)
parse_ts_this_parameter :: proc "contextless" (p: ^Parser) -> ^ast.Ts_This_Parameter {
	start := cur_start(p)
	this_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `this`
	ann := parse_ts_type_annotation(p)
	span := enclose_span(end_span(p, start), this_span)
	if ann != nil {
		span = enclose_span(span, ast.ts_type_span(ann))
	}
	return alloc_node(p, ast.Ts_This_Parameter{
		span            = span,
		this_span       = this_span,
		type_annotation = ann,
	}, .Ts_This_Parameter)
}
