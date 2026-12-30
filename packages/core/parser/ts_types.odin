#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"

// --- Public (package-private) TypeScript Type Entry Points ---

// Parse an optional `: Type` annotation. Returns nil in JS mode or if not at `:`.
@(require_results)
parse_ts_type_annotation :: #force_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	if is_ts(p) && at(p, .Colon) {
		return _parse_ts_type_annotation_slow(p)
	}
	return nil
}

// Compile-time LUT of follow tokens that guarantee a leaf TS keyword type or simple Ident type
// reference cannot be continued by `.`, `<`, `[`, `!`, `?`, `&`, `|`, or `extends`.
@(private = "file", rodata)
_LEAF_TS_TYPE_STOP_LUT := [256]bool{
	u8(lexer.Token_Kind.Comma)        = true,
	u8(lexer.Token_Kind.R_Paren)      = true,
	u8(lexer.Token_Kind.Semicolon)    = true,
	u8(lexer.Token_Kind.Eq)           = true,
	u8(lexer.Token_Kind.L_Curly)      = true,
	u8(lexer.Token_Kind.R_Curly)      = true,
	u8(lexer.Token_Kind.R_Brack)      = true,
	u8(lexer.Token_Kind.R_Angle)      = true,
	u8(lexer.Token_Kind.Shift_Right)  = true,
	u8(lexer.Token_Kind.Shift_Right3) = true,
	u8(lexer.Token_Kind.Eof)          = true,
	u8(lexer.Token_Kind.Host_Stop)    = true,
}

// Compile-time LUT of the 12 single-token leaf TS keyword types.
@(private = "file", rodata)
_LEAF_TS_KEYWORD_LUT := [256]bool{
	u8(lexer.Token_Kind.String)    = true,
	u8(lexer.Token_Kind.Number)    = true,
	u8(lexer.Token_Kind.Boolean)   = true,
	u8(lexer.Token_Kind.Void)      = true,
	u8(lexer.Token_Kind.Any)       = true,
	u8(lexer.Token_Kind.Unknown)   = true,
	u8(lexer.Token_Kind.Never)     = true,
	u8(lexer.Token_Kind.Null)      = true,
	u8(lexer.Token_Kind.Undefined) = true,
	u8(lexer.Token_Kind.Object)    = true,
	u8(lexer.Token_Kind.Symbol)    = true,
	u8(lexer.Token_Kind.Bigint)    = true,
}

// Compile-time LUTs for type argument closing (`>`, `>>`, `>>>`, `>=`, `>>=`, `>>>=`) and stop tokens.
@(private = "file", rodata)
_TS_TYPE_ARG_CLOSE_LUT := [256]bool{
	u8(lexer.Token_Kind.R_Angle)        = true,
	u8(lexer.Token_Kind.Shift_Right)    = true,
	u8(lexer.Token_Kind.Shift_Right3)   = true,
	u8(lexer.Token_Kind.Shift_Right_Eq) = true,
	u8(lexer.Token_Kind.Shift_Right3_Eq) = true,
}

@(private = "file", rodata)
_TS_TYPE_ARG_STOP_LUT := [256]bool{
	u8(lexer.Token_Kind.R_Angle)         = true,
	u8(lexer.Token_Kind.Shift_Right)     = true,
	u8(lexer.Token_Kind.Shift_Right3)    = true,
	u8(lexer.Token_Kind.Shift_Right_Eq)  = true,
	u8(lexer.Token_Kind.Shift_Right3_Eq) = true,
	u8(lexer.Token_Kind.Eof)             = true,
	u8(lexer.Token_Kind.Host_Stop)       = true,
}

#assert(size_of(ast.Ts_String_Keyword)    == 16 && offset_of(ast.Ts_String_Keyword, span)    == 0 && offset_of(ast.Ts_String_Keyword, id)    == 8)
#assert(size_of(ast.Ts_Number_Keyword)    == 16 && offset_of(ast.Ts_Number_Keyword, span)    == 0 && offset_of(ast.Ts_Number_Keyword, id)    == 8)
#assert(size_of(ast.Ts_Boolean_Keyword)   == 16 && offset_of(ast.Ts_Boolean_Keyword, span)   == 0 && offset_of(ast.Ts_Boolean_Keyword, id)   == 8)
#assert(size_of(ast.Ts_Void_Keyword)      == 16 && offset_of(ast.Ts_Void_Keyword, span)      == 0 && offset_of(ast.Ts_Void_Keyword, id)      == 8)
#assert(size_of(ast.Ts_Any_Keyword)       == 16 && offset_of(ast.Ts_Any_Keyword, span)       == 0 && offset_of(ast.Ts_Any_Keyword, id)       == 8)
#assert(size_of(ast.Ts_Unknown_Keyword)   == 16 && offset_of(ast.Ts_Unknown_Keyword, span)   == 0 && offset_of(ast.Ts_Unknown_Keyword, id)   == 8)
#assert(size_of(ast.Ts_Never_Keyword)     == 16 && offset_of(ast.Ts_Never_Keyword, span)     == 0 && offset_of(ast.Ts_Never_Keyword, id)     == 8)
#assert(size_of(ast.Ts_Null_Keyword)      == 16 && offset_of(ast.Ts_Null_Keyword, span)      == 0 && offset_of(ast.Ts_Null_Keyword, id)      == 8)
#assert(size_of(ast.Ts_Undefined_Keyword) == 16 && offset_of(ast.Ts_Undefined_Keyword, span) == 0 && offset_of(ast.Ts_Undefined_Keyword, id) == 8)
#assert(size_of(ast.Ts_Object_Keyword)    == 16 && offset_of(ast.Ts_Object_Keyword, span)    == 0 && offset_of(ast.Ts_Object_Keyword, id)    == 8)
#assert(size_of(ast.Ts_Symbol_Keyword)    == 16 && offset_of(ast.Ts_Symbol_Keyword, span)    == 0 && offset_of(ast.Ts_Symbol_Keyword, id)    == 8)
#assert(size_of(ast.Ts_BigInt_Keyword)    == 16 && offset_of(ast.Ts_BigInt_Keyword, span)    == 0 && offset_of(ast.Ts_BigInt_Keyword, id)    == 8)

// Allocate any of the 12 layout-identical 16B TS keyword AST nodes with a single arena bump.
@(private = "file", require_results)
_alloc_ts_keyword_type :: #force_inline proc "contextless" (p: ^Parser, k: lexer.Token_Kind, span: sp.Span) -> ast.Ts_Type {
	raw := &alloc_uninit_slice_1(p, ast.Ts_String_Keyword)[0]
	raw.span = span
	raw.id = next_id(p)
	raw._pad = 0
	#partial switch k {
	case .String:
		p.present_kinds += {.Ts_String_Keyword}
		return raw
	case .Number:
		p.present_kinds += {.Ts_Number_Keyword}
		return (^ast.Ts_Number_Keyword)(raw)
	case .Boolean:
		p.present_kinds += {.Ts_Boolean_Keyword}
		return (^ast.Ts_Boolean_Keyword)(raw)
	case .Void:
		p.present_kinds += {.Ts_Void_Keyword}
		return (^ast.Ts_Void_Keyword)(raw)
	case .Any:
		p.present_kinds += {.Ts_Any_Keyword}
		return (^ast.Ts_Any_Keyword)(raw)
	case .Unknown:
		p.present_kinds += {.Ts_Unknown_Keyword}
		return (^ast.Ts_Unknown_Keyword)(raw)
	case .Never:
		p.present_kinds += {.Ts_Never_Keyword}
		return (^ast.Ts_Never_Keyword)(raw)
	case .Null:
		p.present_kinds += {.Ts_Null_Keyword}
		return (^ast.Ts_Null_Keyword)(raw)
	case .Undefined:
		p.present_kinds += {.Ts_Undefined_Keyword}
		return (^ast.Ts_Undefined_Keyword)(raw)
	case .Object:
		p.present_kinds += {.Ts_Object_Keyword}
		return (^ast.Ts_Object_Keyword)(raw)
	case .Symbol:
		p.present_kinds += {.Ts_Symbol_Keyword}
		return (^ast.Ts_Symbol_Keyword)(raw)
	case .Bigint:
		p.present_kinds += {.Ts_BigInt_Keyword}
		return (^ast.Ts_BigInt_Keyword)(raw)
	}
	return make_invalid_ts_type(p, span, last_diag_idx(p))
}

@(private = "file", require_results)
_parse_ts_type_annotation_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	bump_any(p) // consume `:`
	return parse_ts_type(p)
}

// Parse an optional `: ReturnType` annotation (supporting type predicates `x is T`, `this is T`, `asserts x [is T]`).
@(require_results)
parse_ts_return_type_annotation :: #force_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	if is_ts(p) && at(p, .Colon) {
		return _parse_ts_return_type_annotation_slow(p)
	}
	return nil
}

@(private = "file", require_results)
_parse_ts_return_type_annotation_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	return _parse_return_type(p, .Colon)
}

@(private = "file", cold, require_results)
_parse_ts_type_depth_exceeded :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	_ = enter_depth(p)
	return make_invalid_ts_type(p, lexer.token_span(p.cur_tok), last_diag_idx(p))
}

// Parse any TypeScript type expression (function/constructor type, conditional, union, intersection, operator, postfix, primary).
// Keeps the hot 1-token leaf fast-paths (Ident and 12 TS keyword types) tiny and non-recursive;
// all compound/recursive paths are outlined into `#force_no_inline` tail helpers.
@(require_results)
parse_ts_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type #no_bounds_check {
	if intrinsics.unlikely(p.depth >= p.max_depth) {
		return _parse_ts_type_depth_exceeded(p)
	}

	tok := p.cur_tok
	k := tok.kind

	// 1-frame fast-exit for simple non-generic Ident type references (`: Foo`, `Array<Bar>`, etc.).
	if k == .Ident {
		span := lexer.token_span(tok)
		name := cur_ident_str(p)
		bump_any(p)
		if intrinsics.likely(_LEAF_TS_TYPE_STOP_LUT[u8(cur_kind(p))]) {
			return alloc_ts_type_reference_ident(p, span, span, name, nil)
		}
		return _parse_ts_type_from_ident_entry(p, span, name)
	}

	// 1-frame fast-exit for simple TS keyword types (`string`, `number`, `boolean`, `void`, etc.).
	if _LEAF_TS_KEYWORD_LUT[u8(k)] && intrinsics.likely(!lexer.token_is_escaped(tok)) {
		span := lexer.token_span(tok)
		bump_any(p)
		if intrinsics.likely(_LEAF_TS_TYPE_STOP_LUT[u8(cur_kind(p))]) {
			return _alloc_ts_keyword_type(p, k, span)
		}
		return _parse_ts_type_from_keyword_entry(p, k, span)
	}

	return _parse_ts_type_slow(p)
}

@(private = "file", require_results)
_parse_ts_type_from_ident_entry :: #force_no_inline proc "contextless" (
	p: ^Parser,
	ident_span: sp.Span,
	name: string,
) -> ast.Ts_Type #no_bounds_check {
	p.depth += 1
	defer exit_depth(p)

	saved_ctx := p.ctx
	p.ctx = saved_ctx - {.Await, .Yield, .Disallow_Conditional_Types}
	defer ctx_restore(p, saved_ctx)

	start := ident_span.start
	k := cur_kind(p)

	// Hot path: generic type reference `Ident<T>` / `Ident<K, V>` at depth 0.
	if k == .L_Angle && intrinsics.likely(!lexer.token_is_on_new_line(p.cur_tok) && p.state.type_argument_depth == 0) {
		args_open_span := lexer.token_span(p.cur_tok)
		bump_any(p) // consume `<`
		params, trailing_comma_pos, has_trailing_comma := parse_ts_type_argument_list(p, args_open_span)
		if intrinsics.likely(at(p, .R_Angle)) {
			bump_any(p)
		} else {
			_ = re_lex_ts_r_angle(p)
			_ = expect_closing(p, .R_Angle, args_open_span)
		}
		type_args: ^ast.Ts_Type_Parameter_Instantiation
		if intrinsics.likely(len(params) > 0 && !has_trailing_comma && !has_any_error(p)) {
			type_args = alloc_node(p, ast.Ts_Type_Parameter_Instantiation{
				span   = end_span(p, args_open_span.start),
				params = params,
			}, .Ts_Type_Parameter_Instantiation)
		} else {
			type_args = finish_ts_type_arguments(p, args_open_span.start, params, trailing_comma_pos, has_trailing_comma)
		}
		ref_span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			ref_span = span_enclosing(ref_span, ident_span, type_args.span)
		}
		ty: ast.Ts_Type = alloc_ts_type_reference_ident(p, ref_span, ident_span, name, type_args)
		if intrinsics.likely(_LEAF_TS_TYPE_STOP_LUT[u8(cur_kind(p))]) {
			return ty
		}
		ty = _parse_postfix_type_rest(p, start, ty)
		p.ctx = saved_ctx - {.Await, .Yield}
		return _parse_ts_type_after_postfix(p, start, ty)
	}

	// Non-generic Ident continued by `[`, `|`, `&`, `extends`, `!`, `?`.
	if k != .Dot && k != .L_Angle && k != .Shift_Left && k != .Shift_Left_Eq {
		ty: ast.Ts_Type = alloc_ts_type_reference_ident(p, ident_span, ident_span, name, nil)
		ty = _parse_postfix_type_rest(p, start, ty)
		p.ctx = saved_ctx - {.Await, .Yield}
		return _parse_ts_type_after_postfix(p, start, ty)
	}

	return _parse_ts_type_from_ident_complex(p, ident_span, name, saved_ctx)
}

@(private = "file", require_results)
_parse_ts_type_from_ident_complex :: #force_no_inline proc "contextless" (
	p: ^Parser,
	ident_span: sp.Span,
	name: string,
	saved_ctx: Context,
) -> ast.Ts_Type {
	start := ident_span.start
	ty: ast.Ts_Type
	if at(p, .Dot) {
		ref: ast.Ts_Type_Name = alloc_ident_ref(p, ident_span, name)
		ref = parse_ts_qualified_type_name(p, start, ref)
		ty = _parse_type_reference_with_name(p, start, ref)
	} else {
		type_args := _parse_type_arguments_of_type_reference(p)
		span := enclose_span(end_span(p, start), ident_span)
		if type_args != nil {
			span = enclose_span(span, type_args.span)
		}
		ty = alloc_ts_type_reference_ident(p, span, ident_span, name, type_args)
	}
	ty = _parse_postfix_type_rest(p, start, ty)
	p.ctx = saved_ctx - {.Await, .Yield}
	return _parse_ts_type_after_postfix(p, start, ty)
}

@(private = "file", require_results)
_parse_ts_type_from_keyword_entry :: #force_no_inline proc "contextless" (
	p: ^Parser,
	k: lexer.Token_Kind,
	span: sp.Span,
) -> ast.Ts_Type {
	p.depth += 1
	defer exit_depth(p)

	saved_ctx := p.ctx
	p.ctx = saved_ctx - {.Await, .Yield, .Disallow_Conditional_Types}
	defer ctx_restore(p, saved_ctx)

	ty: ast.Ts_Type
	if intrinsics.unlikely(at(p, .Dot)) && k != .Void && k != .Null {
		ident := alloc_ident_ref(p, span, lexer.keyword_to_str(k))
		qname := parse_ts_qualified_type_name(p, span.start, ident)
		ty = _parse_type_reference_with_name(p, span.start, qname)
	} else {
		ty = _alloc_ts_keyword_type(p, k, span)
	}
	ty = _parse_postfix_type_rest(p, span.start, ty)
	p.ctx = saved_ctx - {.Await, .Yield}
	return _parse_ts_type_after_postfix(p, span.start, ty)
}

@(private = "file", require_results)
_parse_ts_type_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	p.depth += 1
	defer exit_depth(p)

	prev_ctx := ctx_with(p, {}, {.Await, .Yield})
	defer ctx_restore(p, prev_ctx)

	k := cur_kind(p)
	if intrinsics.unlikely(k == .L_Paren || k == .L_Angle || k == .New || k == .Abstract) {
		if _is_start_of_function_or_constructor_type(p) {
			return _parse_function_or_constructor_type(p)
		}
	}
	start := cur_start(p)
	ty := _parse_union_type_or_higher(p)
	return _parse_conditional_type(p, start, ty)
}

// Parse an optional `<T extends U = V, ...>` type parameter declaration (span covers `<...>`).
@(require_results)
parse_ts_type_parameters :: #force_inline proc "contextless" (
	p: ^Parser,
	allow_variance: bool,
	allow_const: bool,
) -> ^ast.Ts_Type_Parameter_Declaration {
	if is_ts(p) && at(p, .L_Angle) {
		decl, _ := parse_ts_type_parameters_with_trailing_comma(p, allow_variance, allow_const)
		return decl
	}
	return nil
}

// Parse an optional `<T, ...>` type parameter declaration and report whether a trailing comma was present.
@(require_results)
parse_ts_type_parameters_with_trailing_comma :: proc "contextless" (
	p: ^Parser,
	allow_variance: bool,
	allow_const: bool,
) -> (
	^ast.Ts_Type_Parameter_Declaration,
	bool,
) {
	if !is_ts(p) || !at(p, .L_Angle) {
		return nil, false
	}
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `<`
	return parse_ts_type_parameters_after_l_angle(p, start, open_span, allow_variance, allow_const)
}

// Parse `<T, ...>` type parameter declaration after `<` has already been consumed.
@(require_results)
parse_ts_type_parameters_after_l_angle :: proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	allow_variance: bool,
	allow_const: bool,
) -> (
	^ast.Ts_Type_Parameter_Declaration,
	bool,
) {
	param_slice: []ast.Ts_Type_Parameter
	has_trailing_comma := false

	if !at(p, .R_Angle) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		first_slice := alloc_uninit_slice_1(p, ast.Ts_Type_Parameter)
		_parse_ts_type_parameter_into(p, &first_slice[0], allow_variance, allow_const)
		if eat(p, .Comma) {
			if at(p, .R_Angle) {
				has_trailing_comma = true
				param_slice = first_slice
			} else {
				param_slice, has_trailing_comma = _parse_remaining_ts_type_parameters(p, &first_slice[0], allow_variance, allow_const)
			}
		} else {
			param_slice = first_slice
		}
	}

	_ = re_lex_ts_r_angle(p)
	_ = expect_closing(p, .R_Angle, open_span)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for &pr in param_slice {
			span = enclose_span(span, pr.span)
		}
	}
	if len(param_slice) == 0 {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_PARAM,
			span,
			"empty_type_parameter_list",
			expected = "type_parameter",
		)
	}
	return alloc_node(p, ast.Ts_Type_Parameter_Declaration{
		span   = span,
		params = param_slice,
	}, .Ts_Type_Parameter_Declaration), has_trailing_comma
}

@(private = "file", require_results)
_parse_remaining_ts_type_parameters :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first: ^ast.Ts_Type_Parameter,
	allow_variance: bool,
	allow_const: bool,
) -> (
	[]ast.Ts_Type_Parameter,
	bool,
) {
	params: Small_Buf(ast.Ts_Type_Parameter, 4) = ---
	small_buf_init(&params)
	if first_slot := small_buf_push_slot(&params, p); first_slot != nil {
		first_slot^ = first^
	} else {
		handle_oom(p)
		return nil, false
	}
	has_trailing_comma := false
	for !at(p, .R_Angle) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		slot := small_buf_push_slot(&params, p)
		if intrinsics.unlikely(slot == nil) {
			handle_oom(p)
			break
		}
		_parse_ts_type_parameter_into(p, slot, allow_variance, allow_const)
		if eat(p, .Comma) {
			if at(p, .R_Angle) {
				has_trailing_comma = true
				break
			}
		} else {
			break
		}
	}
	return small_buf_finish(p, &params), has_trailing_comma
}

// Parse `<T, ...>` type parameter declaration after `<` and the first type parameter identifier `T`
// have already been consumed (used by zero-checkpoint TSX generic arrow disambiguation).
@(require_results)
parse_ts_type_parameters_after_first_param :: proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	first_kind: lexer.Token_Kind,
	first_span: sp.Span,
	first_name: string,
) -> ^ast.Ts_Type_Parameter_Declaration {
	if intrinsics.unlikely(first_kind == .Await) && !ctx_has_await(p.ctx) {
		p.state.mentions_await = true
		p.state.encountered_await_identifier = true
	}
	if first_kind != .Ident {
		check_reserved_ts_type_name(p, first_kind, first_span, "type_parameter")
	}
	bi := alloc_binding_ident(p, first_span, first_name)

	constraint: ast.Ts_Type
	if eat(p, .Extends) {
		constraint = parse_ts_type(p)
	}
	default_ty: ast.Ts_Type
	if eat(p, .Eq) {
		default_ty = parse_ts_type(p)
	}
	first_param_span := end_span(p, first_span.start)
	if intrinsics.unlikely(has_any_error(p)) {
		first_param_span = enclose_span(first_param_span, bi.span)
		if constraint != nil {
			first_param_span = enclose_span(first_param_span, ast.ts_type_span(constraint))
		}
		if default_ty != nil {
			first_param_span = enclose_span(first_param_span, ast.ts_type_span(default_ty))
		}
	}

	first_slice := alloc_uninit_slice_1(p, ast.Ts_Type_Parameter)
	init_ts_type_parameter_slot(p, &first_slice[0], first_param_span, {}, bi, constraint, default_ty)

	param_slice: []ast.Ts_Type_Parameter
	if eat(p, .Comma) && !at(p, .R_Angle) {
		param_slice, _ = _parse_remaining_ts_type_parameters(p, &first_slice[0], false, true)
	} else {
		param_slice = first_slice
	}

	_ = re_lex_ts_r_angle(p)
	_ = expect_closing(p, .R_Angle, open_span)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for &pr in param_slice {
			span = enclose_span(span, pr.span)
		}
	}
	return alloc_node(p, ast.Ts_Type_Parameter_Declaration{
		span   = span,
		params = param_slice,
	}, .Ts_Type_Parameter_Declaration)
}

// Parse a bare comma-separated TypeScript type parameter list (`T extends Foo, U = Bar`)
// without surrounding `<...>` delimiters until `.Eof` or `.Host_Stop`.
@(require_results)
parse_ts_type_parameter_list :: proc "contextless" (
	p: ^Parser,
	allow_variance: bool,
	allow_const: bool,
) -> (
	params: []ast.Ts_Type_Parameter,
	has_trailing_comma: bool,
) {
	buf: Small_Buf(ast.Ts_Type_Parameter, 4) = ---
	small_buf_init(&buf)

	for !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		slot := small_buf_push_slot(&buf, p)
		if intrinsics.unlikely(slot == nil) {
			handle_oom(p)
			break
		}
		_parse_ts_type_parameter_into(p, slot, allow_variance, allow_const)
		if eat(p, .Comma) {
			if at(p, .Eof) || at(p, .Host_Stop) {
				has_trailing_comma = true
				break
			}
		} else {
			break
		}
	}

	return small_buf_finish(p, &buf), has_trailing_comma
}

// Parse an optional `<T, U>` type argument instantiation (used in heritage clauses, `typeof`, `import(...)`, etc.).
@(require_results)
parse_ts_type_arguments :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
	k := cur_kind(p)
	if k != .L_Angle && k != .Shift_Left && k != .Shift_Left_Eq {
		return nil
	}
	args := _parse_type_arguments_worker(p)
	if args != nil && !is_ts(p) {
		_ = error_at(p, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, args.span, "type_arguments_in_js")
	}
	return args
}

// Parse `TypeName`: `Ident_Ref`, `This_Expr`, or dotted `Ts_Qualified_Name`.
@(require_results)
parse_ts_type_name :: proc "contextless" (p: ^Parser) -> ast.Ts_Type_Name {
	start := cur_start(p)
	left: ast.Ts_Type_Name
	if at(p, .This) {
		tok_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		left = alloc_node(p, ast.This_Expr{span = tok_span}, .This_Expr)
	} else if lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		name := cur_ident_str(p)
		bump_any(p)
		left = alloc_ident_ref(p, tok_span, name)
	} else {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return alloc_ident_ref(p, sp.empty_at(tok_span.start), "")
	}
	if at(p, .Dot) {
		return parse_ts_qualified_type_name(p, start, left)
	}
	return left
}

@(require_results)
parse_ts_qualified_type_name :: proc "contextless" (
	p: ^Parser,
	start: u32,
	left_in: ast.Ts_Type_Name,
) -> ast.Ts_Type_Name {
	left := left_in
	for at(p, .Dot) && !has_fatal_error(p) {
		advance_ident_name(p)
		right: ^ast.Ident_Name
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			right = parse_identifier_name(p)
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			_ = _fail_or_error(p, diag.Diagnostic{
				span     = tok_span,
				code     = diag.DIAG_P_EXPECTED_TOKEN,
				severity = .Error,
				tag      = "expected_qualified_type_name",
				expected = "identifier",
				found    = token_display_name(p, p.cur_tok),
			})
			right = alloc_ident_name(p, sp.empty_at(tok_span.start), {}, "")
		}
		q_span := span_enclosing(end_span(p, start), ts_type_name_span(left), right.span)
		left = alloc_node(p, ast.Ts_Qualified_Name{
			span  = q_span,
			left  = left,
			right = right,
		}, .Ts_Qualified_Name)
	}
	return left
}

// Parse a comma-separated list of type arguments after `<` has been consumed.
// Uses zero-Small_Buf direct-arena fast-paths for 1-arg and 2-arg lists (~90%+ of TS generics).
@(require_results)
parse_ts_type_argument_list :: proc "contextless" (
	p: ^Parser,
	open_span: sp.Span,
) -> (
	params: []ast.Ts_Type,
	trailing_comma_pos: u32,
	has_trailing_comma: bool,
) #no_bounds_check {
	_ = open_span
	if intrinsics.unlikely(_TS_TYPE_ARG_STOP_LUT[u8(cur_kind(p))] || has_fatal_error(p)) {
		return nil, 0, false
	}

	first := _parse_type_argument(p)
	if !at(p, .Comma) {
		out := alloc_uninit_slice_1(p, ast.Ts_Type)
		out[0] = first
		return out, 0, false
	}

	comma1_pos := cur_start(p)
	bump_any(p) // consume `,`
	k2 := cur_kind(p)
	if intrinsics.unlikely(_TS_TYPE_ARG_CLOSE_LUT[u8(k2)]) {
		out := alloc_uninit_slice_1(p, ast.Ts_Type)
		out[0] = first
		return out, comma1_pos, true
	}
	if intrinsics.unlikely(_TS_TYPE_ARG_STOP_LUT[u8(k2)] || has_fatal_error(p)) {
		out := alloc_uninit_slice_1(p, ast.Ts_Type)
		out[0] = first
		return out, 0, false
	}

	second := _parse_type_argument(p)
	if !at(p, .Comma) {
		pair := alloc_uninit_slice_1(p, [2]ast.Ts_Type)
		pair[0][0] = first
		pair[0][1] = second
		return pair[0][:], 0, false
	}

	return _parse_ts_type_argument_list_rest(p, first, second)
}

@(private = "file", require_results)
_parse_ts_type_argument_list_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first: ast.Ts_Type,
	second: ast.Ts_Type,
) -> (
	params: []ast.Ts_Type,
	trailing_comma_pos: u32,
	has_trailing_comma: bool,
) #no_bounds_check {
	comma2_pos := cur_start(p)
	bump_any(p) // consume `,` after second arg
	k3 := cur_kind(p)
	if _TS_TYPE_ARG_CLOSE_LUT[u8(k3)] {
		pair := alloc_uninit_slice_1(p, [2]ast.Ts_Type)
		pair[0][0] = first
		pair[0][1] = second
		return pair[0][:], comma2_pos, true
	}
	if _TS_TYPE_ARG_STOP_LUT[u8(k3)] || has_fatal_error(p) {
		pair := alloc_uninit_slice_1(p, [2]ast.Ts_Type)
		pair[0][0] = first
		pair[0][1] = second
		return pair[0][:], 0, false
	}

	buf: Small_Buf(ast.Ts_Type, 4) = ---
	small_buf_init(&buf)
	small_buf_push(&buf, first, p)
	small_buf_push(&buf, second, p)

	for !_TS_TYPE_ARG_STOP_LUT[u8(cur_kind(p))] && !has_fatal_error(p) {
		ty := _parse_type_argument(p)
		small_buf_push(&buf, ty, p)

		if at(p, .Comma) {
			comma_pos := cur_start(p)
			bump_any(p)
			if _TS_TYPE_ARG_CLOSE_LUT[u8(cur_kind(p))] {
				trailing_comma_pos = comma_pos
				has_trailing_comma = true
				break
			}
		} else {
			break
		}
	}

	return small_buf_finish(p, &buf), trailing_comma_pos, has_trailing_comma
}

@(require_results)
finish_ts_type_arguments :: proc "contextless" (
	p: ^Parser,
	start: u32,
	params: []ast.Ts_Type,
	trailing_comma_pos: u32,
	has_trailing_comma: bool,
) -> ^ast.Ts_Type_Parameter_Instantiation {
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for pr in params {
			if pr != nil {
				span = enclose_span(span, ast.ts_type_span(pr))
			}
		}
	}
	if len(params) == 0 {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_PARAM,
			span,
			"empty_type_argument_list",
			expected = "type",
		)
	} else if has_trailing_comma {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_PARAM,
			sp.from_bounds(trailing_comma_pos, trailing_comma_pos + 1),
			"trailing_comma_in_type_arguments",
		)
	}
	return alloc_node(p, ast.Ts_Type_Parameter_Instantiation{
		span   = span,
		params = params,
	}, .Ts_Type_Parameter_Instantiation)
}

// Return true iff `kind` is a reserved keyword that cannot begin a type argument.
@(require_results)
is_reserved_type_argument_start :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if intrinsics.likely(!lexer.kind_is_reserved_keyword(kind)) {
		return false
	}
	return _is_reserved_type_argument_start_slow(p, kind)
}

@(private = "file", require_results)
_is_reserved_type_argument_start_slow :: #force_no_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if _is_reserved_non_type_start(kind) {
		return true
	}
	if kind == .Await && ctx_has_await(p.ctx) {
		return true
	}
	if kind == .Yield && ctx_has_yield(p.ctx) {
		return true
	}
	return false
}

// Parse a single interface / type-literal member (call sig, construct sig, index sig, getter/setter/method sig, property sig).
// Fast-paths the ~85%+ `[readonly] ident [?] : Type [;|,]` property signature without allocating `Modifiers` on the stack.
@(require_results)
parse_ts_type_member :: proc "contextless" (p: ^Parser) -> ast.Ts_Signature {
	tok := p.cur_tok
	k := tok.kind
	start := tok.start
	readonly := false

	if k == .Readonly && intrinsics.likely(!lexer.token_is_escaped(tok)) {
		ro_tok := tok
		bump_any(p)
		tok = p.cur_tok
		if intrinsics.unlikely(tok.kind != .Ident || lexer.token_is_on_new_line(tok)) {
			return _parse_ts_type_member_after_readonly(p, start, ro_tok)
		}
		readonly = true
	} else if k != .Ident {
		return _parse_ts_type_member_slow(p, start)
	}

	ident_span := lexer.token_span(tok)
	ident_name := cur_ident_str(p)
	ident_flags: ast.Ident_Flags
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		ident_flags += {.Has_Escapes}
	}
	bump_any(p)
	return _finish_ident_type_member(p, start, ident_span, ident_flags, ident_name, readonly)
}

@(private = "file", require_results)
_finish_ident_type_member :: #force_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	ident_span: sp.Span,
	ident_flags: ast.Ident_Flags,
	ident_name: string,
	readonly: bool,
) -> ast.Ts_Signature {
	optional := eat(p, .Question)
	if intrinsics.unlikely(at(p, .L_Paren) || at(p, .L_Angle)) {
		key := alloc_ident_name(p, ident_span, ident_flags, ident_name)
		return _parse_method_signature_after_ident(p, start, key, optional, readonly)
	}
	type_ann: ast.Ts_Type
	if intrinsics.likely(at(p, .Colon) && is_ts(p)) {
		bump_any(p)
		type_ann = parse_ts_type(p)
	}
	if !eat(p, .Semicolon) {
		parse_type_member_semicolon(p)
	}
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ident_span)
		if type_ann != nil {
			span = enclose_span(span, ast.ts_type_span(type_ann))
		}
	}
	return alloc_ts_property_signature_ident(p, span, optional, readonly, ident_span, ident_flags, ident_name, type_ann)
}

@(private = "file", require_results)
_parse_method_signature_after_ident :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	key: ^ast.Ident_Name,
	optional: bool,
	readonly: bool,
) -> ast.Ts_Signature {
	if readonly {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_MODIFIER,
			sp.from_bounds(start, start + MODIFIER_LENGTHS[Modifier_Kind.Readonly]),
			"readonly_on_method_signature",
			found = "readonly",
		)
	}
	type_params := parse_ts_type_parameters(p, false, true)
	this_param, params := parse_formal_parameters_with_this(p, .Signature, false)
	ret_type := parse_ts_return_type_annotation(p)
	parse_type_member_semicolon(p)

	span := span_enclosing(end_span(p, start), key.span, params.span)
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	if ret_type != nil {
		span = enclose_span(span, ast.ts_type_span(ret_type))
	}
	return alloc_node(p, ast.Ts_Method_Signature{
		span            = span,
		key             = key,
		this_param      = this_param,
		type_parameters = type_params,
		params          = params,
		return_type     = ret_type,
		kind            = .Method,
		computed        = false,
		optional        = optional,
	}, .Ts_Method_Signature)
}

@(private = "file", require_results)
_can_follow_readonly_type_member :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	#partial switch k {
	case .Private_Ident, .L_Brack, .L_Curly, .Star, .Dot3, .Str:
		return true
	}
	return lexer.kind_is_identifier_name(k) || lexer.kind_is_number(k)
}

@(private = "file", require_results)
_parse_ts_type_member_after_readonly :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	ro_tok: lexer.Token,
) -> ast.Ts_Signature {
	if lexer.token_is_on_new_line(p.cur_tok) || !_can_follow_readonly_type_member(cur_kind(p)) {
		return _finish_ident_type_member(p, start, lexer.token_span(ro_tok), {}, "readonly", false)
	}

	mods := modifiers_single(.Readonly, start)
	if is_modifier_token_kind(cur_kind(p)) {
		extra: Modifiers = ---
		parse_modifiers_into(p, &extra, true, false)
		if extra.kinds != {} {
			for mk in Modifier_Kind {
				if mk not_in extra.kinds {
					continue
				}
				m := Modifier{start = extra.offsets[mk], kind = mk}
				if mk == .Readonly {
					_ = error_at(
						p,
						diag.DIAG_T_DUPLICATE_MODIFIER,
						modifier_span(m),
						"modifier_already_seen",
						found = "readonly",
					)
				} else {
					if .Readonly in ILLEGAL_PRECEDING_MODIFIERS[mk] {
						_ = error_at(
							p,
							diag.DIAG_T_INVALID_MODIFIER_ORDER,
							modifier_span(m),
							"modifier_order",
							expected = MODIFIER_NAMES[mk],
							found = "readonly",
						)
					}
					modifiers_add(&mods, mk, extra.offsets[mk])
				}
			}
		}
	}

	if is_ts_index_signature(p) {
		verify_modifiers(p, &mods, {.Readonly}, "invalid_index_signature_modifier")
		return parse_ts_index_signature(p, start, &mods)
	}
	if parse_contextual_modifier(p, .Get) {
		return _parse_getter_setter_signature_member(p, start, .Get, &mods)
	}
	if parse_contextual_modifier(p, .Set) {
		return _parse_getter_setter_signature_member(p, start, .Set, &mods)
	}
	verify_modifiers(p, &mods, {.Readonly}, "invalid_type_member_modifier")
	return _parse_property_or_method_signature(p, start, &mods)
}

@(private = "file", require_results)
_parse_ts_type_member_slow :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ast.Ts_Signature {
	k := cur_kind(p)

	if k == .L_Paren || k == .L_Angle {
		return _parse_signature_member(p, start, false)
	}

	if k == .New && !lexer.token_is_escaped(p.cur_tok) {
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			if b == '(' {
				bump_any(p)
				return _parse_signature_member(p, start, true)
			}
			if b != '<' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '-' {
				// Not `new(...)` or `new<...>(...)`; fall through to property/method named `new`.
			} else {
				lex_cp := lex_checkpoint(p)
				next := lex_next_token(p)
				if next.kind == .L_Paren || next.kind == .L_Angle {
					advance_to(p, next)
					return _parse_signature_member(p, start, true)
				}
				lex_rewind(p, lex_cp)
			}
		} else {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if next.kind == .L_Paren || next.kind == .L_Angle {
				advance_to(p, next)
				return _parse_signature_member(p, start, true)
			}
			lex_rewind(p, lex_cp)
		}
	}

	mods: Modifiers = ---
	parse_modifiers_into(p, &mods, true, false)

	if is_ts_index_signature(p) {
		verify_modifiers(p, &mods, {.Readonly}, "invalid_index_signature_modifier")
		return parse_ts_index_signature(p, start, &mods)
	}

	if parse_contextual_modifier(p, .Get) {
		return _parse_getter_setter_signature_member(p, start, .Get, &mods)
	}
	if parse_contextual_modifier(p, .Set) {
		return _parse_getter_setter_signature_member(p, start, .Set, &mods)
	}

	verify_modifiers(p, &mods, {.Readonly}, "invalid_type_member_modifier")
	return _parse_property_or_method_signature(p, start, &mods)
}

// Look ahead without consuming to determine whether `[` starts an index signature `[k: string]: T`.
@(require_results)
is_ts_index_signature :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .L_Brack) {
		return false
	}
	return _is_ts_index_signature_slow(p)
}

@(private = "file", require_results)
_is_ts_index_signature_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
		if b == '\'' || b == '"' || (b >= '0' && b <= '9') || b == ']' || b == '[' || b == '{' || b == '(' || b == '`' {
			return false
		}
	}
	lex_cp := lex_checkpoint(p)
	is_idx := _is_unambiguously_index_signature(p)
	lex_rewind(p, lex_cp)
	return is_idx
}

// Parse an index signature `[key: string]: Value;` (used in both interfaces/type literals and classes).
@(require_results)
parse_ts_index_signature :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ^ast.Ts_Index_Signature {
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Brack)

	params: Small_Buf(^ast.Ts_Index_Signature_Name, 2) = ---
	small_buf_init(&params)
	has_trailing_comma := false
	comma_span := sp.SPAN_NONE

	if !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		first := _parse_ts_index_signature_name(p)
		small_buf_push(&params, first, p)

		for !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
			if !at(p, .Comma) {
				_ = expect_closing(p, .R_Brack, open_span)
				break
			}
			comma_span = lexer.token_span(p.cur_tok)
			bump_any(p) // consume `,`
			if at(p, .R_Brack) {
				has_trailing_comma = true
				break
			}
			extra := _parse_ts_index_signature_name(p)
			small_buf_push(&params, extra, p)
		}
	}

	if has_trailing_comma {
		_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, comma_span, "index_signature_trailing_comma")
	}

	_ = expect_closing(p, .R_Brack, open_span)
	param_slice := small_buf_finish(p, &params)

	if len(param_slice) != 1 {
		_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, end_span(p, start), "index_signature_one_parameter")
	} else if param_slice[0] != nil && param_slice[0].type_annotation != nil {
		#partial switch t in param_slice[0].type_annotation {
		case ^ast.Ts_Literal_Type:
			if t != nil {
				_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, t.span, "index_signature_literal_type")
			}
		case ^ast.Ts_BigInt_Keyword,
		     ^ast.Ts_Boolean_Keyword,
		     ^ast.Ts_Never_Keyword,
		     ^ast.Ts_Null_Keyword,
		     ^ast.Ts_Object_Keyword,
		     ^ast.Ts_Undefined_Keyword,
		     ^ast.Ts_Unknown_Keyword,
		     ^ast.Ts_Void_Keyword:
			_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, param_slice[0].span, "index_signature_invalid_param_type")
		}
	}

	type_ann := parse_ts_type_annotation(p)
	if type_ann == nil {
		err_span := end_span(p, start)
		diag_idx := error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_ANNOTATION,
			err_span,
			"index_signature_missing_type_annotation",
			expected = ":",
		)
		type_ann = make_invalid_ts_type(p, sp.empty_at(cur_start(p)), diag_idx)
	}

	parse_type_member_semicolon(p)

	span := enclose_span(end_span(p, start), ast.ts_type_span(type_ann))
	for pr in param_slice {
		if pr != nil {
			span = enclose_span(span, pr.span)
		}
	}
	return alloc_node(p, ast.Ts_Index_Signature{
		span            = span,
		readonly        = modifiers_contains(mods, .Readonly),
		static          = modifiers_contains(mods, .Static),
		parameters      = param_slice,
		type_annotation = type_ann,
	}, .Ts_Index_Signature)
}

// Consume `,` or `;` or ASI terminating a type member inside interfaces and type literals.
parse_type_member_semicolon :: proc "contextless" (p: ^Parser) {
	if eat(p, .Comma) {
		return
	}
	_ = asi(p)
}

// Parse a class `implements A, B<T>` heritage clause.
@(require_results)
parse_ts_implements_clause :: proc "contextless" (p: ^Parser) -> []^ast.Ts_Class_Implements {
	_ = expect(p, .Implements)
	items: Small_Buf(^ast.Ts_Class_Implements, 4) = ---
	small_buf_init(&items)

	if at(p, .L_Curly) {
		_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, lexer.token_span(p.cur_tok), "empty_implements_clause")
		return nil
	}

	for !has_fatal_error(p) {
		item := _parse_ts_class_implement_item(p)
		small_buf_push(&items, item, p)
		if !eat(p, .Comma) {
			break
		}
		if at(p, .L_Curly) {
			_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, sp.from_bounds(p.prev_token_end - 1, p.prev_token_end), "trailing_comma_in_implements")
			break
		}
	}
	return small_buf_finish(p, &items)
}

// --- Internal Type Grammar Implementation ---

@(private = "file", require_results)
_parse_conditional_type :: #force_inline proc "contextless" (p: ^Parser, start: u32, check_ty: ast.Ts_Type) -> ast.Ts_Type {
	if intrinsics.unlikely(at(p, .Extends)) {
		return _parse_conditional_type_slow(p, start, check_ty)
	}
	return check_ty
}

@(private = "file", require_results)
_parse_conditional_type_slow :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, check_ty: ast.Ts_Type) -> ast.Ts_Type {
	if ctx_has_disallow_conditional_types(p.ctx) ||
		lexer.token_is_on_new_line(p.cur_tok) ||
		!eat(p, .Extends) {
		return check_ty
	}

	prev_dis := ctx_with(p, {.Disallow_Conditional_Types})
	extends_ty := parse_ts_type(p)
	ctx_restore(p, prev_dis)

	_ = expect(p, .Question)

	prev_allow := ctx_with(p, {}, {.Disallow_Conditional_Types})
	true_ty := parse_ts_type(p)
	_ = expect(p, .Colon)
	false_ty := parse_ts_type(p)
	ctx_restore(p, prev_allow)

	span := span_enclosing(
		end_span(p, start),
		ast.ts_type_span(check_ty),
		ast.ts_type_span(extends_ty),
		ast.ts_type_span(true_ty),
		ast.ts_type_span(false_ty),
	)
	return alloc_node(p, ast.Ts_Conditional_Type{
		span         = span,
		check_type   = check_ty,
		extends_type = extends_ty,
		true_type    = true_ty,
		false_type   = false_ty,
	}, .Ts_Conditional_Type)
}

@(private = "file", require_results)
_parse_function_or_constructor_type :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	is_abstract := eat(p, .Abstract)
	is_ctor := eat(p, .New)
	type_params := parse_ts_type_parameters(p, false, true)

	prev_ctx := ctx_with(p, {}, {.Disallow_Conditional_Types})
	this_param, params := parse_formal_parameters_with_this(p, .Signature, false)
	ctx_restore(p, prev_ctx)

	ret_ann := _parse_return_type(p, .Arrow)

	span := span_enclosing(end_span(p, start), params.span, ast.ts_type_span(ret_ann))
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}

	if is_ctor {
		if this_param != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "constructor_type_this_param")
		}
		return alloc_node(p, ast.Ts_Constructor_Type{
			span            = span,
			type_parameters = type_params,
			params          = params,
			return_type     = ret_ann,
			is_abstract     = is_abstract,
		}, .Ts_Constructor_Type)
	}

	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	return alloc_node(p, ast.Ts_Function_Type{
		span            = span,
		this_param      = this_param,
		type_parameters = type_params,
		params          = params,
		return_type     = ret_ann,
	}, .Ts_Function_Type)
}

@(private = "file", require_results)
_is_start_of_function_or_constructor_type :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	#partial switch cur_kind(p) {
	case .L_Angle, .New:
		return true
	case .Abstract:
		if lexer.token_is_escaped(p.cur_tok) {
			return false
		}
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b &&
			b != 'n' && b != '\\' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '<' && b != '-' {
			return false
		}
		return peek_token(p).kind == .New
	case .L_Paren:
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			if b == ')' {
				return true
			}
			if b == '(' || b == '\'' || b == '"' || b == '`' || (b >= '0' && b <= '9') || b == '|' || b == '&' || b == '*' || b == '!' || b == '?' {
				return false
			}
		}
		// Fast lexer-only lookahead for common cases: `()`, `(...`, `(x: ...)`, `(x, ...)`, `(x?)`, `(x) =>`,
		// plus quick rejection of object type literals `({ ok: true; ... })` before full binding-pattern rollback.
		lex_cp := lex_checkpoint(p)
		second := lex_next_token(p).kind
		decided := false
		result := false
		if second == .R_Paren || second == .Dot3 {
			decided = true
			result = true
		} else if (is_binding_identifier(p, second) && !is_modifier_token_kind(second)) || second == .This {
			third := lex_next_token(p).kind
			if third == .Colon || third == .Comma || third == .Question || third == .Eq {
				decided = true
				result = true
			} else if third == .R_Paren {
				fourth := lex_next_token(p).kind
				decided = true
				result = fourth == .Arrow
			} else {
				decided = true
				result = false
			}
		} else if second == .L_Curly {
			t1 := lex_next_token(p).kind
			if lexer.kind_is_identifier_name(t1) {
				t2 := lex_next_token(p).kind
				if t2 != .Colon && t2 != .Comma && t2 != .R_Curly && t2 != .Eq {
					decided = true
					result = false
				} else if t2 == .Colon {
					t3 := lex_next_token(p).kind
					if !is_binding_identifier(p, t3) && t3 != .L_Curly && t3 != .L_Brack {
						decided = true
						result = false
					} else if is_binding_identifier(p, t3) {
						t4 := lex_next_token(p).kind
						if t4 != .Comma && t4 != .R_Curly && t4 != .Eq {
							decided = true
							result = false
						}
					}
				}
			}
		}
		lex_rewind(p, lex_cp)
		if decided {
			return result
		}

		// Fallback full checkpoint lookahead for destructuring/modifier parameter starts.
		cp := checkpoint(p)
		bump_any(p) // consume `(`
		is_fn := false
		if _skip_parameter_start(p) {
			k := cur_kind(p)
			if k == .Colon || k == .Comma || k == .Question || k == .Eq {
				is_fn = true
			} else if eat(p, .R_Paren) && at(p, .Arrow) {
				is_fn = true
			}
		}
		rewind(p, cp)
		return is_fn
	}
	return false
}

@(private = "file", require_results)
_skip_parameter_start :: proc "contextless" (p: ^Parser) -> bool {
	if is_modifier_token_kind(cur_kind(p)) {
		_ = parse_modifiers(p, false, false)
	}
	k := cur_kind(p)
	if is_binding_identifier(p, k) || k == .This {
		bump_any(p)
		return true
	}
	if k == .L_Brack || k == .L_Curly {
		before_diags := len(p.bag.items) if p.bag != nil else 0
		_ = parse_binding_pattern(p)
		after_diags := len(p.bag.items) if p.bag != nil else 0
		return !has_fatal_error(p) && after_diags == before_diags
	}
	return false
}

@(private = "file")
_parse_ts_type_parameter_into :: proc "contextless" (
	p: ^Parser,
	slot: ^ast.Ts_Type_Parameter,
	allow_variance: bool,
	allow_const: bool,
) {
	start := cur_start(p)
	mods: Modifiers = ---
	parse_modifiers_into(p, &mods, true, false)

	allowed: Modifier_Kinds
	if allow_variance {
		allowed += {.In, .Out}
	}
	if allow_const {
		allowed += {.Const}
	}
	verify_modifiers(p, &mods, allowed, "invalid_type_parameter_modifier")

	name := parse_ts_type_binding_identifier(p, "type_parameter")

	constraint: ast.Ts_Type
	if eat(p, .Extends) {
		constraint = parse_ts_type(p)
	}

	default_ty: ast.Ts_Type
	if eat(p, .Eq) {
		default_ty = parse_ts_type(p)
	}

	flags: ast.Ts_Type_Param_Flags
	if modifiers_contains(&mods, .In) {
		flags += {.In}
	}
	if modifiers_contains(&mods, .Out) {
		flags += {.Out}
	}
	if modifiers_contains(&mods, .Const) {
		flags += {.Const}
	}

	span := enclose_span(end_span(p, start), name.span)
	if constraint != nil {
		span = enclose_span(span, ast.ts_type_span(constraint))
	}
	if default_ty != nil {
		span = enclose_span(span, ast.ts_type_span(default_ty))
	}
	init_ts_type_parameter_slot(p, slot, span, flags, name, constraint, default_ty)
}

@(private = "file", require_results)
_parse_union_type_or_higher :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	has_leading := eat(p, .Pipe)
	first := _parse_intersection_type_or_higher(p)
	if !at(p, .Pipe) && !has_leading {
		return first
	}
	return _parse_union_type_rest(p, start, first)
}

@(private = "file", require_results)
_parse_union_type_rest :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, first: ast.Ts_Type) -> ast.Ts_Type {
	if !eat(p, .Pipe) {
		slice := alloc_uninit_slice_1(p, ast.Ts_Type)
		slice[0] = first
		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) && first != nil {
			span = enclose_span(span, ast.ts_type_span(first))
		}
		return alloc_node(p, ast.Ts_Union_Type{
			span  = span,
			types = slice,
		}, .Ts_Union_Type)
	}

	second := _parse_intersection_type_or_higher(p)
	if !at(p, .Pipe) {
		pair := alloc_uninit_slice_1(p, [2]ast.Ts_Type)
		pair[0][0] = first
		pair[0][1] = second
		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			if first != nil {
				span = enclose_span(span, ast.ts_type_span(first))
			}
			if second != nil {
				span = enclose_span(span, ast.ts_type_span(second))
			}
		}
		return alloc_node(p, ast.Ts_Union_Type{
			span  = span,
			types = pair[0][:],
		}, .Ts_Union_Type)
	}

	return _parse_union_type_rest_many(p, start, first, second)
}

@(private = "file", require_results)
_parse_union_type_rest_many :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	first: ast.Ts_Type,
	second: ast.Ts_Type,
) -> ast.Ts_Type {
	buf: Small_Buf(ast.Ts_Type, 4) = ---
	small_buf_init(&buf)
	small_buf_push(&buf, first, p)
	small_buf_push(&buf, second, p)
	for eat(p, .Pipe) && !has_fatal_error(p) {
		small_buf_push(&buf, _parse_intersection_type_or_higher(p), p)
	}
	slice := small_buf_finish(p, &buf)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for ty in slice {
			if ty != nil {
				span = enclose_span(span, ast.ts_type_span(ty))
			}
		}
	}
	return alloc_node(p, ast.Ts_Union_Type{
		span  = span,
		types = slice,
	}, .Ts_Union_Type)
}

@(private = "file", require_results)
_parse_intersection_type_or_higher :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	has_leading := eat(p, .Amp)
	first := _parse_type_operator_or_higher(p)
	if !at(p, .Amp) && !has_leading {
		return first
	}
	return _parse_intersection_type_rest(p, start, first)
}

@(private = "file", require_results)
_parse_intersection_type_rest :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, first: ast.Ts_Type) -> ast.Ts_Type {
	if !eat(p, .Amp) {
		slice := alloc_uninit_slice_1(p, ast.Ts_Type)
		slice[0] = first
		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) && first != nil {
			span = enclose_span(span, ast.ts_type_span(first))
		}
		return alloc_node(p, ast.Ts_Intersection_Type{
			span  = span,
			types = slice,
		}, .Ts_Intersection_Type)
	}

	second := _parse_type_operator_or_higher(p)
	if !at(p, .Amp) {
		pair := alloc_uninit_slice_1(p, [2]ast.Ts_Type)
		pair[0][0] = first
		pair[0][1] = second
		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			if first != nil {
				span = enclose_span(span, ast.ts_type_span(first))
			}
			if second != nil {
				span = enclose_span(span, ast.ts_type_span(second))
			}
		}
		return alloc_node(p, ast.Ts_Intersection_Type{
			span  = span,
			types = pair[0][:],
		}, .Ts_Intersection_Type)
	}

	return _parse_intersection_type_rest_many(p, start, first, second)
}

@(private = "file", require_results)
_parse_intersection_type_rest_many :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	first: ast.Ts_Type,
	second: ast.Ts_Type,
) -> ast.Ts_Type {
	buf: Small_Buf(ast.Ts_Type, 4) = ---
	small_buf_init(&buf)
	small_buf_push(&buf, first, p)
	small_buf_push(&buf, second, p)
	for eat(p, .Amp) && !has_fatal_error(p) {
		small_buf_push(&buf, _parse_type_operator_or_higher(p), p)
	}
	slice := small_buf_finish(p, &buf)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for ty in slice {
			if ty != nil {
				span = enclose_span(span, ast.ts_type_span(ty))
			}
		}
	}
	return alloc_node(p, ast.Ts_Intersection_Type{
		span  = span,
		types = slice,
	}, .Ts_Intersection_Type)
}

@(private = "file", require_results)
_parse_type_operator_or_higher :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	tok := p.cur_tok
	is_op_kw := tok.kind == .Keyof || tok.kind == .Unique || tok.kind == .Readonly || tok.kind == .Infer
	if !is_op_kw || (lexer.token_is_escaped(tok) && peek_token(p).kind == .Dot) {
		prev := ctx_with(p, {}, {.Disallow_Conditional_Types})
		ty := _parse_postfix_type_or_higher(p)
		ctx_restore(p, prev)
		return ty
	}

	op_span := lexer.token_span(tok)
	op_name := cur_ident_str(p)
	bump_any(p)

	// Qualified type reference starting with `keyof.X`, `unique.X`, `readonly.X`, or `infer.X`.
	if at(p, .Dot) {
		prev := ctx_with(p, {}, {.Disallow_Conditional_Types})
		ident := alloc_node(p, ast.Ident_Ref{span = op_span, name = op_name}, .Ident_Ref)
		qname := parse_ts_qualified_type_name(p, op_span.start, ident)
		ty := _parse_type_reference_with_name(p, op_span.start, qname)
		ty = _parse_postfix_type_rest(p, op_span.start, ty)
		ctx_restore(p, prev)
		return ty
	}

	#partial switch tok.kind {
	case .Keyof:
		return _parse_type_operator(p, op_span, .Keyof)
	case .Unique:
		return _parse_type_operator(p, op_span, .Unique)
	case .Readonly:
		return _parse_type_operator(p, op_span, .Readonly)
	case .Infer:
		return _parse_infer_type(p, op_span.start)
	}
	return make_invalid_ts_type(p, op_span, last_diag_idx(p))
}

@(private = "file", require_results)
_parse_type_operator :: proc "contextless" (p: ^Parser, op_span: sp.Span, op: ast.Ts_Type_Operator_Op) -> ast.Ts_Type {
	if !enter_depth(p) {
		return make_invalid_ts_type(p, op_span, last_diag_idx(p))
	}
	defer exit_depth(p)

	ty := _parse_type_operator_or_higher(p)
	if op == .Readonly {
		_, is_arr := ty.(^ast.Ts_Array_Type)
		_, is_tup := ty.(^ast.Ts_Tuple_Type)
		if !is_arr && !is_tup {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_TYPE_ANNOTATION,
				op_span,
				"readonly_only_on_array_or_tuple",
				expected = "array or tuple type",
			)
		}
	}
	span := enclose_span(end_span(p, op_span.start), ast.ts_type_span(ty))
	return alloc_node(p, ast.Ts_Type_Operator{
		span            = span,
		op              = op,
		type_annotation = ty,
	}, .Ts_Type_Operator)
}

@(private = "file", require_results)
_parse_infer_type :: proc "contextless" (p: ^Parser, start: u32) -> ast.Ts_Type {
	param_start := cur_start(p)
	name := parse_ts_type_binding_identifier(p, "type_parameter")
	constraint := _parse_constraint_of_infer_type(p)

	param_span := enclose_span(end_span(p, param_start), name.span)
	if constraint != nil {
		param_span = enclose_span(param_span, ast.ts_type_span(constraint))
	}
	tp := alloc_node(p, ast.Ts_Type_Parameter{
		span       = param_span,
		name       = name,
		constraint = constraint,
	}, .Ts_Type_Parameter)

	span := enclose_span(end_span(p, start), tp.span)
	return alloc_node(p, ast.Ts_Infer_Type{
		span           = span,
		type_parameter = tp,
	}, .Ts_Infer_Type)
}

@(private = "file", require_results)
_parse_constraint_of_infer_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	if !at(p, .Extends) {
		return nil
	}
	if ctx_has_disallow_conditional_types(p.ctx) {
		bump_any(p) // consume `extends`
		return parse_ts_type(p)
	}
	cp := checkpoint(p)
	bump_any(p) // consume `extends`
	prev := ctx_with(p, {.Disallow_Conditional_Types})
	constraint := parse_ts_type(p)
	ctx_restore(p, prev)
	if at(p, .Question) {
		rewind(p, cp)
		return nil
	}
	return constraint
}

@(private = "file", require_results)
_parse_postfix_type_or_higher :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	ty := _parse_non_array_type(p)
	return _parse_postfix_type_rest(p, start, ty)
}

@(private = "file", require_results)
_parse_postfix_type_rest :: #force_inline proc "contextless" (p: ^Parser, start: u32, ty: ast.Ts_Type) -> ast.Ts_Type {
	k := cur_kind(p)
	if intrinsics.unlikely(k == .L_Brack || k == .Bang || k == .Question) {
		return _parse_postfix_type_rest_slow(p, start, ty)
	}
	return ty
}

@(private = "file", require_results)
_parse_postfix_type_rest_slow :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, ty_in: ast.Ts_Type) -> ast.Ts_Type {
	ty := ty_in
	for !lexer.token_is_on_new_line(p.cur_tok) && !has_fatal_error(p) {
		k := cur_kind(p)
		if intrinsics.likely(k == .L_Brack) {
			open_span := lexer.token_span(p.cur_tok)
			bump_any(p) // consume `[`
			if eat(p, .R_Brack) {
				span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					span = enclose_span(span, ast.ts_type_span(ty))
				}
				ty = alloc_node(p, ast.Ts_Array_Type{
					span         = span,
					element_type = ty,
				}, .Ts_Array_Type)
			} else if cur_kind(p) == .Ident || _is_start_of_type(p) {
				idx_ty := parse_ts_type(p)
				if intrinsics.likely(at(p, .R_Brack)) {
					bump_any(p)
				} else {
					_ = expect_closing(p, .R_Brack, open_span)
				}
				span := end_span(p, start)
				if intrinsics.unlikely(has_any_error(p)) {
					span = span_enclosing(span, ast.ts_type_span(ty), ast.ts_type_span(idx_ty))
				}
				ty = alloc_node(p, ast.Ts_Indexed_Access_Type{
					span        = span,
					object_type = ty,
					index_type  = idx_ty,
				}, .Ts_Indexed_Access_Type)
			} else {
				_ = expect_closing(p, .R_Brack, open_span)
				span := enclose_span(end_span(p, start), ast.ts_type_span(ty))
				ty = alloc_node(p, ast.Ts_Array_Type{
					span         = span,
					element_type = ty,
				}, .Ts_Array_Type)
			}
			continue
		}
		if k == .Bang || k == .Question {
			keep := false
			ty, keep = _parse_postfix_jsdoc_type(p, start, ty)
			if !keep {
				return ty
			}
			continue
		}
		return ty
	}
	return ty
}

@(private = "file", require_results)
_parse_postfix_jsdoc_type :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, ty: ast.Ts_Type) -> (ast.Ts_Type, bool) {
	if at(p, .Bang) {
		bump_any(p)
		span := enclose_span(end_span(p, start), ast.ts_type_span(ty))
		return alloc_node(p, ast.Jsdoc_Non_Nullable_Type{
			span            = span,
			postfix         = true,
			type_annotation = ty,
		}, .Jsdoc_Non_Nullable_Type), true
	}

	// `.Question`
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
		if (b >= 'A' && b <= 'Z') || b == '_' || b == '$' || b == '{' || b == '[' || b == '"' || b == '\'' || (b >= '0' && b <= '9') {
			return ty, false
		}
		if b == ',' || b == ']' || b == ')' || b == '}' || b == ';' || b == '>' || b == ':' || b == '=' {
			bump_any(p)
			span := enclose_span(end_span(p, start), ast.ts_type_span(ty))
			return alloc_node(p, ast.Jsdoc_Nullable_Type{
				span            = span,
				postfix         = true,
				type_annotation = ty,
			}, .Jsdoc_Nullable_Type), true
		}
	}
	lex_cp := lex_checkpoint(p)
	next := lex_next_token(p)
	if _is_start_of_type_tok(p, next.kind) {
		lex_rewind(p, lex_cp)
		return ty, false
	}
	advance_to(p, next)
	span := enclose_span(end_span(p, start), ast.ts_type_span(ty))
	return alloc_node(p, ast.Jsdoc_Nullable_Type{
		span            = span,
		postfix         = true,
		type_annotation = ty,
	}, .Jsdoc_Nullable_Type), true
}

@(private = "file", require_results)
_parse_non_array_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	k := cur_kind(p)
	#partial switch k {
	case .Any,
	     .Unknown,
	     .String,
	     .Number,
	     .Bigint,
	     .Symbol,
	     .Boolean,
	     .Undefined,
	     .Never,
	     .Object:
		return _parse_keyword_type(p)

	case .Null:
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		return alloc_node(p, ast.Ts_Null_Keyword{span = span}, .Ts_Null_Keyword)

	case .Void:
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		return alloc_node(p, ast.Ts_Void_Keyword{span = span}, .Ts_Void_Keyword)

	case .Star:
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		return alloc_node(p, ast.Jsdoc_Unknown_Type{span = span}, .Jsdoc_Unknown_Type)

	case .Question:
		return _parse_jsdoc_unknown_or_nullable_type(p)

	case .Bang:
		return _parse_jsdoc_non_nullable_type(p)

	case .Str, .True, .False:
		return _parse_literal_type(p)

	case .No_Sub_Template:
		start := cur_start(p)
		tpl := parse_template_literal(p, false)
		return alloc_node(p, ast.Ts_Literal_Type{
			span    = enclose_span(end_span(p, start), tpl.span),
			literal = tpl,
		}, .Ts_Literal_Type)

	case .Template_Head:
		return _parse_template_literal_type(p)

	case .Minus, .Plus:
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b && b >= '0' && b <= '9' {
			return _parse_signed_literal_type(p)
		}
		next := peek_token(p)
		if lexer.kind_is_number(next.kind) {
			return _parse_signed_literal_type(p)
		}
		return _parse_type_reference(p)

	case .This:
		start := cur_start(p)
		tok_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		this_ty := alloc_node(p, ast.Ts_This_Type{span = tok_span}, .Ts_This_Type)
		if at(p, .Is) && !lexer.token_is_on_new_line(p.cur_tok) && !lexer.token_is_escaped(p.cur_tok) {
			return _parse_this_type_predicate(p, start, this_ty)
		}
		return this_ty

	case .Typeof:
		return _parse_type_query(p)

	case .L_Curly:
		open_span := lexer.token_span(p.cur_tok)
		bump_any(p) // consume `{`
		if _is_start_of_mapped_type(p) {
			return _parse_mapped_type(p, open_span)
		}
		return _parse_type_literal(p, open_span)

	case .L_Brack:
		return _parse_tuple_type(p)

	case .L_Paren:
		return _parse_parenthesized_type(p)

	case .Import:
		return _parse_ts_import_type(p)

	case .Asserts:
		asserts_start := cur_start(p)
		if !lexer.token_is_escaped(p.cur_tok) {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if !lexer.token_is_on_new_line(next) && lexer.kind_is_identifier_name(next.kind) {
				advance_to(p, next)
				return _parse_asserts_type_predicate(p, asserts_start)
			}
			lex_rewind(p, lex_cp)
		}
		return _parse_type_reference(p)
	}

	if lexer.kind_is_number(k) {
		return _parse_literal_type(p)
	}
	return _parse_type_reference(p)
}

@(private = "file", require_results)
_parse_keyword_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	tok := p.cur_tok
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) && peek_token(p).kind == .Dot {
		return _parse_type_reference(p)
	}
	bump_any(p)
	return _parse_keyword_type_after_token(p, tok)
}

@(private = "file", require_results)
_parse_keyword_type_after_token :: proc "contextless" (p: ^Parser, tok: lexer.Token) -> ast.Ts_Type {
	span := lexer.token_span(tok)
	if intrinsics.unlikely(at(p, .Dot)) {
		name := lexer.token_ident_str(&p.lex, tok)
		ident := alloc_node(p, ast.Ident_Ref{span = span, name = name}, .Ident_Ref)
		qname := parse_ts_qualified_type_name(p, span.start, ident)
		return _parse_type_reference_with_name(p, span.start, qname)
	}
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		_ = error_at(p, diag.DIAG_P_ESCAPED_KEYWORD, span, "escaped_keyword_type")
	}
	#partial switch tok.kind {
	case .Any:       return alloc_node(p, ast.Ts_Any_Keyword{span = span}, .Ts_Any_Keyword)
	case .Bigint:    return alloc_node(p, ast.Ts_BigInt_Keyword{span = span}, .Ts_BigInt_Keyword)
	case .Boolean:   return alloc_node(p, ast.Ts_Boolean_Keyword{span = span}, .Ts_Boolean_Keyword)
	case .Never:     return alloc_node(p, ast.Ts_Never_Keyword{span = span}, .Ts_Never_Keyword)
	case .Number:    return alloc_node(p, ast.Ts_Number_Keyword{span = span}, .Ts_Number_Keyword)
	case .Object:    return alloc_node(p, ast.Ts_Object_Keyword{span = span}, .Ts_Object_Keyword)
	case .String:    return alloc_node(p, ast.Ts_String_Keyword{span = span}, .Ts_String_Keyword)
	case .Symbol:    return alloc_node(p, ast.Ts_Symbol_Keyword{span = span}, .Ts_Symbol_Keyword)
	case .Undefined: return alloc_node(p, ast.Ts_Undefined_Keyword{span = span}, .Ts_Undefined_Keyword)
	case .Unknown:   return alloc_node(p, ast.Ts_Unknown_Keyword{span = span}, .Ts_Unknown_Keyword)
	}
	return make_invalid_ts_type(p, span, last_diag_idx(p))
}

@(private = "file", require_results)
_parse_literal_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	k := cur_kind(p)
	lit: ast.Ts_Literal
	#partial switch k {
	case .True:
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		lit = alloc_node(p, ast.Boolean_Literal{span = span, value = true}, .Boolean_Literal)
	case .False:
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		lit = alloc_node(p, ast.Boolean_Literal{span = span, value = false}, .Boolean_Literal)
	case .Str:
		lit = parse_string_literal(p)
	case .Decimal, .Float, .Binary, .Octal, .Hex, .Pos_Exp, .Neg_Exp:
		lit = parse_numeric_literal(p)
	case .Decimal_BigInt, .Binary_BigInt, .Octal_BigInt, .Hex_BigInt:
		lit = parse_bigint_literal(p)
	case:
		unexpected(p)
		return make_invalid_ts_type(p, lexer.token_span(p.cur_tok), last_diag_idx(p))
	}
	span := enclose_span(end_span(p, start), ts_literal_span(lit))
	return alloc_node(p, ast.Ts_Literal_Type{
		span    = span,
		literal = lit,
	}, .Ts_Literal_Type)
}

@(private = "file", require_results)
_parse_signed_literal_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	is_minus := at(p, .Minus)
	bump_any(p) // consume `-` or `+`

	arg: ast.Expr
	if lexer.kind_is_bigint(cur_kind(p)) {
		arg = parse_bigint_literal(p)
	} else {
		arg = parse_numeric_literal(p)
	}
	span := enclose_span(end_span(p, start), ast.expr_span(arg))
	un := alloc_node(p, ast.Unary_Expr{
		span     = span,
		op       = .Unary_Negation if is_minus else .Unary_Plus,
		argument = arg,
	}, .Unary_Expr)
	return alloc_node(p, ast.Ts_Literal_Type{
		span    = span,
		literal = un,
	}, .Ts_Literal_Type)
}

@(private = "file", require_results)
_parse_template_literal_type :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	quasis: Small_Buf(ast.Template_Element, 4) = ---
	small_buf_init(&quasis)
	types: Small_Buf(ast.Ts_Type, 4) = ---
	small_buf_init(&types)

	if head_slot := small_buf_push_slot(&quasis, p); head_slot != nil {
		_make_ts_template_element_into(p, head_slot, p.cur_tok, false)
	} else {
		handle_oom(p)
	}
	bump_any(p) // consume Template_Head

	for !has_fatal_error(p) {
		ty := parse_ts_type(p)
		small_buf_push(&types, ty, p)

		if !at(p, .R_Curly) {
			_ = expect(p, .R_Curly)
			if tail_slot := small_buf_push_slot(&quasis, p); tail_slot != nil {
				init_template_element_slot(p, tail_slot, sp.empty_at(p.prev_token_end), {.Tail}, "", "")
			} else {
				handle_oom(p)
			}
			break
		}

		re_lex_template_substitution_tail(p)
		if at(p, .Template_Tail) {
			if tail_slot := small_buf_push_slot(&quasis, p); tail_slot != nil {
				_make_ts_template_element_into(p, tail_slot, p.cur_tok, true)
			} else {
				handle_oom(p)
			}
			bump_any(p)
			break
		}
		if at(p, .Template_Middle) {
			if mid_slot := small_buf_push_slot(&quasis, p); mid_slot != nil {
				_make_ts_template_element_into(p, mid_slot, p.cur_tok, false)
			} else {
				handle_oom(p)
			}
			bump_any(p)
			continue
		}

		if tail_slot := small_buf_push_slot(&quasis, p); tail_slot != nil {
			init_template_element_slot(p, tail_slot, sp.empty_at(p.prev_token_end), {.Tail}, "", "")
		} else {
			handle_oom(p)
		}
		break
	}

	q_slice := small_buf_finish(p, &quasis)
	t_slice := small_buf_finish(p, &types)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for &q in q_slice {
			span = enclose_span(span, q.span)
		}
		for t in t_slice {
			if t != nil {
				span = enclose_span(span, ast.ts_type_span(t))
			}
		}
	}
	return alloc_node(p, ast.Ts_Template_Literal_Type{
		span   = span,
		quasis = q_slice,
		types  = t_slice,
	}, .Ts_Template_Literal_Type)
}

@(private = "file")
_make_ts_template_element_into :: proc "contextless" (
	p: ^Parser,
	slot: ^ast.Template_Element,
	tok: lexer.Token,
	is_tail: bool,
) {
	q_start := tok.start + 1
	end_trim: u32 = 1 if (tok.kind == .No_Sub_Template || tok.kind == .Template_Tail) else 2
	q_end := tok.end - end_trim if tok.end >= tok.start + 1 + end_trim else q_start
	if q_end < q_start {
		q_end = q_start
	}
	q_span := sp.from_bounds(q_start, q_end)

	flags: ast.Template_Element_Flags
	if is_tail {
		flags += {.Tail}
	}

	if intrinsics.likely(!lexer.token_is_escaped(tok)) {
		base := p.lex.base_offset
		raw_str := ""
		if intrinsics.likely(q_start >= base && q_end >= q_start && uint(q_end - base) <= uint(len(p.lex.bytes))) {
			#no_bounds_check raw_str = string(p.lex.bytes[q_start - base : q_end - base])
		}
		init_template_element_slot(p, slot, q_span, flags, raw_str, str.JS_String(raw_str))
		return
	}

	raw_str, _, _ := lex_template_raw(p, tok)
	cooked := lex_template_cooked(p, tok)
	flags += {.Has_Escapes}
	if !cooked.valid {
		flags += {.Cooked_Invalid}
	}
	if cooked.has_lone_surrogate {
		flags += {.Has_Lone_Surrogate}
	}
	init_template_element_slot(
		p,
		slot,
		q_span,
		flags,
		raw_str,
		cooked.value if cooked.valid else str.JS_String(""),
	)
}

@(private = "file", require_results)
_parse_type_query :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	bump_any(p) // consume `typeof`

	expr_name: ast.Ts_Type_Query_Expr_Name
	type_args: ^ast.Ts_Type_Parameter_Instantiation
	if at(p, .Import) {
		expr_name = _parse_ts_import_type(p)
	} else {
		tn := parse_ts_type_name(p)
		switch v in tn {
		case ^ast.Ident_Ref:
			expr_name = v
		case ^ast.Ts_Qualified_Name:
			expr_name = v
		case ^ast.This_Expr:
			expr_name = v
		}
		if !lexer.token_is_on_new_line(p.cur_tok) {
			type_args = parse_ts_type_arguments(p)
		}
	}

	span := enclose_span(end_span(p, start), ts_type_query_expr_name_span(expr_name))
	if type_args != nil {
		span = enclose_span(span, type_args.span)
	}
	return alloc_node(p, ast.Ts_Type_Query{
		span           = span,
		expr_name      = expr_name,
		type_arguments = type_args,
	}, .Ts_Type_Query)
}

@(private = "file", require_results)
_parse_ts_import_type :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Ts_Import_Type {
	start := cur_start(p)
	_ = expect(p, .Import)
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	src: ^ast.String_Literal
	if at(p, .Str) {
		src = parse_string_literal(p)
	} else {
		bad_ty := parse_ts_type(p)
		bad_span := ast.ts_type_span(bad_ty)
		if sp.is_none(bad_span) || bad_span.end <= bad_span.start {
			bad_span = lexer.token_span(p.cur_tok)
		}
		_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, bad_span, "import_type_string_expected", expected = "string")
		src = alloc_node(p, ast.String_Literal{span = bad_span}, .String_Literal)
	}

	options: ^ast.Object_Expr
	if eat(p, .Comma) {
		options = _parse_ts_import_type_options(p)
	}

	_ = expect_closing(p, .R_Paren, open_span)

	qualifier: ast.Ts_Import_Type_Qualifier
	if eat(p, .Dot) {
		qualifier = _parse_ts_import_type_qualifier(p)
	}

	type_args := _parse_type_arguments_of_type_reference(p)

	span := enclose_span(end_span(p, start), src.span)
	if options != nil {
		span = enclose_span(span, options.span)
	}
	if qualifier != nil {
		span = enclose_span(span, ts_import_type_qualifier_span(qualifier))
	}
	if type_args != nil {
		span = enclose_span(span, type_args.span)
	}
	return alloc_node(p, ast.Ts_Import_Type{
		span           = span,
		source         = src,
		options        = options,
		qualifier      = qualifier,
		type_arguments = type_args,
	}, .Ts_Import_Type)
}

@(private = "file", require_results)
_parse_ts_import_type_qualifier :: proc "contextless" (p: ^Parser) -> ast.Ts_Import_Type_Qualifier {
	start := cur_start(p)
	first: ^ast.Ident_Name
	if lexer.kind_is_identifier_name(cur_kind(p)) {
		first = parse_identifier_name(p)
	} else {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		first = alloc_node(p, ast.Ident_Name{span = sp.empty_at(tok_span.start)}, .Ident_Name)
	}
	left: ast.Ts_Import_Type_Qualifier = first
	for eat(p, .Dot) && !has_fatal_error(p) {
		right: ^ast.Ident_Name
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			right = parse_identifier_name(p)
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			unexpected(p)
			right = alloc_node(p, ast.Ident_Name{span = sp.empty_at(tok_span.start)}, .Ident_Name)
		}
		q_span := span_enclosing(end_span(p, start), ts_import_type_qualifier_span(left), right.span)
		left = alloc_node(p, ast.Ts_Import_Type_Qualified_Name{
			span  = q_span,
			left  = left,
			right = right,
		}, .Ts_Import_Type_Qualified_Name)
	}
	return left
}

@(private = "file", require_results)
_parse_ts_import_type_options :: proc "contextless" (p: ^Parser) -> ^ast.Object_Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Object_Expr{span = end_span(p, start)}, .Object_Expr)
	}

	key_tok := p.cur_tok
	key_span := lexer.token_span(key_tok)
	is_with := key_tok.kind == .With
	is_assert := key_tok.kind == .Assert
	if (!is_with && !is_assert) || lexer.token_is_escaped(key_tok) {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_ANNOTATION,
			key_span,
			"import_type_options_expected_with",
			expected = "with",
			found = token_display_name(p, key_tok),
		)
	}
	key_name := cur_ident_str(p)
	key_start := cur_start(p)
	bump_any(p)

	_ = expect(p, .Colon)
	val: ast.Expr
	if at(p, .L_Curly) {
		val = _parse_ts_import_type_attributes(p)
	} else {
		val = parse_assignment_expression_or_higher(p)
	}

	prop_span := span_enclosing(end_span(p, key_start), key_span, ast.expr_span(val))
	prop := alloc_object_property_ident(p, prop_span, .Init, {}, key_span, {}, key_name, val)

	_ = eat(p, .Comma)
	_ = expect_closing(p, .R_Curly, open_span)

	props := [1]ast.Object_Property_Kind{prop}
	return alloc_node(p, ast.Object_Expr{
		span       = enclose_span(end_span(p, start), prop.span),
		properties = alloc_slice_from_buf(p, props[:]),
	}, .Object_Expr)
}

@(private = "file", require_results)
_parse_ts_import_type_attributes :: proc "contextless" (p: ^Parser) -> ^ast.Object_Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `{`

	props: Small_Buf(ast.Object_Property_Kind, 4) = ---
	small_buf_init(&props)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if at(p, .Dot3) {
			_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, lexer.token_span(p.cur_tok), "import_type_options_no_spread")
			bump_any(p)
			_ = parse_assignment_expression_or_higher(p)
			if !eat(p, .Comma) {
				break
			}
			continue
		}

		prop_start := cur_start(p)
		key: ast.Property_Key
		if at(p, .L_Brack) {
			br_span := lexer.token_span(p.cur_tok)
			_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, br_span, "import_type_options_computed_key")
			bump_any(p)
			_ = parse_assignment_expression_or_higher(p)
			_ = expect(p, .R_Brack)
			key = alloc_node(p, ast.String_Literal{span = br_span}, .String_Literal)
		} else if at(p, .Str) {
			key = parse_string_literal(p)
		} else if lexer.kind_is_identifier_name(cur_kind(p)) {
			key = parse_identifier_name(p)
		} else {
			unexpected(p)
			break
		}

		_ = expect(p, .Colon)
		val := parse_assignment_expression_or_higher(p)
		prop := alloc_object_property_key(
			p,
			span_enclosing(end_span(p, prop_start), ast.property_key_span(key), ast.expr_span(val)),
			.Init,
			{},
			key,
			val,
		)
		small_buf_push(&props, ast.Object_Property_Kind(prop), p)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	prop_slice := small_buf_finish(p, &props)
	span := end_span(p, start)
	for pr in prop_slice {
		if pr != nil {
			span = enclose_span(span, ast.object_property_kind_span(pr))
		}
	}
	return alloc_node(p, ast.Object_Expr{
		span       = span,
		properties = prop_slice,
	}, .Object_Expr)
}

@(private = "file", require_results)
_is_start_of_mapped_type :: proc "contextless" (p: ^Parser) -> bool {
	#partial switch cur_kind(p) {
	case .Plus, .Minus:
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b &&
			b != 'r' && b != '\\' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '<' && b != '-' {
			return false
		}
		return peek_token(p).kind == .Readonly
	case .Readonly:
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b &&
			b != '[' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '<' && b != '-' {
			return false
		}
		lex_cp := lex_checkpoint(p)
		ok :=
			lex_next_token(p).kind == .L_Brack &&
			is_binding_identifier(p, lex_next_token(p).kind) &&
			lex_next_token(p).kind == .In
		lex_rewind(p, lex_cp)
		return ok
	case .L_Brack:
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b &&
			(b == '\'' || b == '"' || (b >= '0' && b <= '9') || b == ']' || b == '[' || b == '{' || b == '(' || b == '`' || b == '.') {
			return false
		}
		lex_cp := lex_checkpoint(p)
		ok :=
			is_binding_identifier(p, lex_next_token(p).kind) &&
			lex_next_token(p).kind == .In
		lex_rewind(p, lex_cp)
		return ok
	}
	return false
}

@(private = "file", require_results)
_parse_mapped_type :: #force_no_inline proc "contextless" (p: ^Parser, open_span: sp.Span) -> ast.Ts_Type {
	start := open_span.start
	readonly_mod := ast.Ts_Mapped_Type_Modifier.None
	if eat(p, .Readonly) {
		readonly_mod = .True
	} else if eat(p, .Plus) {
		_ = expect(p, .Readonly)
		readonly_mod = .Plus
	} else if eat(p, .Minus) {
		_ = expect(p, .Readonly)
		readonly_mod = .Minus
	}

	brack_open := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Brack)

	param_start := cur_start(p)
	key: ^ast.Binding_Ident
	if lexer.kind_is_identifier_name(cur_kind(p)) {
		key = parse_binding_identifier(p)
	} else {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		key = alloc_node(p, ast.Binding_Ident{span = sp.empty_at(tok_span.start)}, .Binding_Ident)
	}

	_ = expect(p, .In)
	constraint := parse_ts_type(p)

	tp_span := span_enclosing(end_span(p, param_start), key.span, ast.ts_type_span(constraint))
	type_param := alloc_node(p, ast.Ts_Type_Parameter{
		span       = tp_span,
		name       = key,
		constraint = constraint,
	}, .Ts_Type_Parameter)

	name_type: ast.Ts_Type
	if eat(p, .As) {
		name_type = parse_ts_type(p)
	}
	_ = expect_closing(p, .R_Brack, brack_open)

	opt_mod := ast.Ts_Mapped_Type_Modifier.None
	#partial switch cur_kind(p) {
	case .Question:
		bump_any(p)
		opt_mod = .True
	case .Minus:
		bump_any(p)
		_ = expect(p, .Question)
		opt_mod = .Minus
	case .Plus:
		bump_any(p)
		_ = expect(p, .Question)
		opt_mod = .Plus
	}

	type_ann: ast.Ts_Type
	if eat(p, .Colon) {
		type_ann = parse_ts_type(p)
	}
	_ = eat(p, .Semicolon)
	_ = expect_closing(p, .R_Curly, open_span)

	span := enclose_span(end_span(p, start), type_param.span)
	if name_type != nil {
		span = enclose_span(span, ast.ts_type_span(name_type))
	}
	if type_ann != nil {
		span = enclose_span(span, ast.ts_type_span(type_ann))
	}
	return alloc_node(p, ast.Ts_Mapped_Type{
		span            = span,
		type_parameter  = type_param,
		name_type       = name_type,
		type_annotation = type_ann,
		optional        = opt_mod,
		readonly        = readonly_mod,
	}, .Ts_Mapped_Type)
}

@(private = "file", require_results)
_parse_type_literal_member_checked :: #force_inline proc "contextless" (p: ^Parser) -> ast.Ts_Signature {
	before_start := cur_start(p)
	before_kind := cur_kind(p)
	sig := parse_ts_type_member(p)
	if intrinsics.unlikely(cur_start(p) == before_start && cur_kind(p) == before_kind) {
		if !has_fatal_error(p) && !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) {
			bump_any(p)
		}
	}
	return sig
}

@(private = "file", require_results)
_parse_type_literal :: #force_no_inline proc "contextless" (p: ^Parser, open_span: sp.Span) -> ast.Ts_Type {
	if p.opts.lazy_dts_bodies && p.is_dts_flag && !p.opts.retain_tokens && !p.opts.attach_comments && !at(p, .R_Curly) {
		start_local := open_span.end - p.base_offset
		if close_end, is_empty, ok := lexer.skip_balanced_curly_body_from(&p.lex, start_local); ok {
			close_tok := lexer.Token{kind = .R_Curly, start = close_end - 1, end = close_end}
			p.cur_tok = close_tok
			p.lex.trivia.previous_token = close_tok
			advance(p)
			return alloc_node(p, ast.Ts_Type_Literal{
				span = sp.from_bounds(open_span.start, close_end),
				lazy = !is_empty,
			}, .Ts_Type_Literal)
		}
	}
	member_slice: []ast.Ts_Signature

	if !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		m0 := _parse_type_literal_member_checked(p)
		if at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
			s := alloc_uninit_slice_1(p, ast.Ts_Signature)
			s[0] = m0
			member_slice = s
		} else {
			m1 := _parse_type_literal_member_checked(p)
			if at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
				pair := alloc_uninit_slice_1(p, [2]ast.Ts_Signature)
				pair[0][0] = m0
				pair[0][1] = m1
				member_slice = pair[0][:]
			} else {
				m2 := _parse_type_literal_member_checked(p)
				if at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
					triple := alloc_uninit_slice_1(p, [3]ast.Ts_Signature)
					triple[0][0] = m0
					triple[0][1] = m1
					triple[0][2] = m2
					member_slice = triple[0][:]
				} else {
					member_slice = _parse_type_literal_rest(p, m0, m1, m2)
				}
			}
		}
	}

	if intrinsics.likely(at(p, .R_Curly)) {
		bump_any(p)
	} else {
		_ = expect_closing(p, .R_Curly, open_span)
	}
	span := end_span(p, open_span.start)
	if intrinsics.unlikely(has_any_error(p)) {
		for m in member_slice {
			if m != nil {
				span = enclose_span(span, ast.ts_signature_span(m))
			}
		}
	}
	return alloc_node(p, ast.Ts_Type_Literal{
		span    = span,
		members = member_slice,
	}, .Ts_Type_Literal)
}

@(private = "file", require_results)
_parse_type_literal_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
	m0: ast.Ts_Signature,
	m1: ast.Ts_Signature,
	m2: ast.Ts_Signature,
) -> []ast.Ts_Signature {
	members: Small_Buf(ast.Ts_Signature, 8) = ---
	small_buf_init(&members)
	small_buf_push(&members, m0, p)
	small_buf_push(&members, m1, p)
	small_buf_push(&members, m2, p)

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
	return small_buf_finish(p, &members)
}

@(private = "file")
_check_tuple_elem_optional :: #force_inline proc "contextless" (p: ^Parser, elem: ast.Ts_Tuple_Elem, has_seen_optional: ^bool) {
	is_opt_or_rest := false
	is_opt := false
	#partial switch v in elem {
	case ^ast.Ts_Optional_Type:
		is_opt_or_rest = true
		is_opt = true
	case ^ast.Ts_Rest_Type:
		is_opt_or_rest = true
	case ^ast.Ts_Named_Tuple_Member:
		if v != nil && v.optional {
			is_opt_or_rest = true
			is_opt = true
		}
	}
	if intrinsics.unlikely(!is_opt_or_rest && has_seen_optional^) {
		_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, ast.ts_tuple_elem_span(elem), "required_after_optional_tuple_element")
	}
	if is_opt {
		has_seen_optional^ = true
	}
}

@(private = "file", require_results)
_parse_tuple_type :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `[`

	elem_slice: []ast.Ts_Tuple_Elem
	has_seen_optional := false

	if !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		e0 := _parse_tuple_element(p)
		_check_tuple_elem_optional(p, e0, &has_seen_optional)
		if !eat(p, .Comma) || at(p, .R_Brack) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
			s := alloc_uninit_slice_1(p, ast.Ts_Tuple_Elem)
			s[0] = e0
			elem_slice = s
		} else {
			e1 := _parse_tuple_element(p)
			_check_tuple_elem_optional(p, e1, &has_seen_optional)
			if !eat(p, .Comma) || at(p, .R_Brack) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
				pair := alloc_uninit_slice_1(p, [2]ast.Ts_Tuple_Elem)
				pair[0][0] = e0
				pair[0][1] = e1
				elem_slice = pair[0][:]
			} else {
				e2 := _parse_tuple_element(p)
				_check_tuple_elem_optional(p, e2, &has_seen_optional)
				if !eat(p, .Comma) || at(p, .R_Brack) || at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
					triple := alloc_uninit_slice_1(p, [3]ast.Ts_Tuple_Elem)
					triple[0][0] = e0
					triple[0][1] = e1
					triple[0][2] = e2
					elem_slice = triple[0][:]
				} else {
					elem_slice = _parse_tuple_type_rest(p, e0, e1, e2, has_seen_optional)
				}
			}
		}
	}

	if intrinsics.likely(at(p, .R_Brack)) {
		bump_any(p)
	} else {
		_ = expect_closing(p, .R_Brack, open_span)
	}
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for e in elem_slice {
			span = enclose_span(span, ast.ts_tuple_elem_span(e))
		}
	}
	return alloc_node(p, ast.Ts_Tuple_Type{
		span          = span,
		element_types = elem_slice,
	}, .Ts_Tuple_Type)
}

@(private = "file", require_results)
_parse_tuple_type_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
	e0: ast.Ts_Tuple_Elem,
	e1: ast.Ts_Tuple_Elem,
	e2: ast.Ts_Tuple_Elem,
	has_seen_optional_in: bool,
) -> []ast.Ts_Tuple_Elem {
	elems: Small_Buf(ast.Ts_Tuple_Elem, 8) = ---
	small_buf_init(&elems)
	small_buf_push(&elems, e0, p)
	small_buf_push(&elems, e1, p)
	small_buf_push(&elems, e2, p)

	has_seen_optional := has_seen_optional_in
	for !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		elem := _parse_tuple_element(p)
		_check_tuple_elem_optional(p, elem, &has_seen_optional)
		small_buf_push(&elems, elem, p)
		if !eat(p, .Comma) {
			break
		}
	}
	return small_buf_finish(p, &elems)
}

@(private = "file", require_results)
_parse_tuple_element :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Tuple_Elem {
	start := cur_start(p)
	is_rest := eat(p, .Dot3)

	label: ^ast.Ident_Name
	label_optional := false

	if at(p, .Ident) {
		tok := p.cur_tok
		ident_span := lexer.token_span(tok)
		ident_name := cur_ident_str(p)
		ident_flags: ast.Ident_Flags
		if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
			ident_flags += {.Has_Escapes}
		}
		bump_any(p)
		if at(p, .Colon) {
			if !is_rest {
				bump_any(p) // consume `:`
				label = alloc_ident_name(p, ident_span, ident_flags, ident_name)
				if intrinsics.unlikely(at(p, .Dot3)) {
					type_start := cur_start(p)
					bump_any(p)
					ty := parse_ts_type(p)
					_, is_jsdoc_null := ty.(^ast.Jsdoc_Nullable_Type)
					elem := _convert_type_to_tuple_element(p, ty)
					_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, end_span(p, type_start), "rest_after_tuple_member_name")
					if is_jsdoc_null {
						_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, end_span(p, type_start), "optional_after_tuple_member_name")
					}
					member_span := span_enclosing(end_span(p, ident_span.start), label.span, ast.ts_tuple_elem_span(elem))
					return alloc_node(p, ast.Ts_Named_Tuple_Member{
						span         = member_span,
						optional     = false,
						label        = label,
						element_type = elem,
					}, .Ts_Named_Tuple_Member)
				}
				type_start := cur_start(p)
				ty := parse_ts_type(p)
				_, is_jsdoc_null := ty.(^ast.Jsdoc_Nullable_Type)
				elem := _convert_type_to_tuple_element(p, ty)
				if intrinsics.unlikely(is_jsdoc_null) {
					_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, end_span(p, type_start), "optional_after_tuple_member_name")
				}
				member_span := end_span(p, ident_span.start)
				if intrinsics.unlikely(has_any_error(p)) {
					member_span = span_enclosing(member_span, label.span, ast.ts_tuple_elem_span(elem))
				}
				return alloc_node(p, ast.Ts_Named_Tuple_Member{
					span         = member_span,
					optional     = false,
					label        = label,
					element_type = elem,
				}, .Ts_Named_Tuple_Member)
			}
			label = alloc_ident_name(p, ident_span, ident_flags, ident_name)
		} else if at(p, .Question) && eat_if_next(p, .Colon) {
			label = alloc_ident_name(p, ident_span, ident_flags, ident_name)
			label_optional = true
		} else {
			ty := _parse_ts_type_from_identifier(p, ident_span, ident_name)
			if is_rest {
				return alloc_node(p, ast.Ts_Rest_Type{
					span            = enclose_span(end_span(p, start), ast.ts_type_span(ty)),
					type_annotation = ty,
				}, .Ts_Rest_Type)
			}
			return _convert_type_to_tuple_element(p, ty)
		}
	} else if lexer.kind_is_identifier_name(cur_kind(p)) && _is_next_colon_or_question_colon(p) {
		label = parse_identifier_name(p)
		label_optional = eat(p, .Question)
	}

	if label != nil {
		member_start := label.span.start
		_ = expect(p, .Colon)
		type_start := cur_start(p)
		rest_after_label := eat(p, .Dot3)
		ty := parse_ts_type(p)
		_, is_jsdoc_null := ty.(^ast.Jsdoc_Nullable_Type)
		elem := _convert_type_to_tuple_element(p, ty)

		if rest_after_label {
			_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, end_span(p, type_start), "rest_after_tuple_member_name")
		}
		if is_jsdoc_null {
			_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, end_span(p, type_start), "optional_after_tuple_member_name")
		}

		member_span := span_enclosing(end_span(p, member_start), label.span, ast.ts_tuple_elem_span(elem))
		named := alloc_node(p, ast.Ts_Named_Tuple_Member{
			span         = member_span,
			optional     = label_optional,
			label        = label,
			element_type = elem,
		}, .Ts_Named_Tuple_Member)

		if is_rest {
			rest_span := enclose_span(end_span(p, start), named.span)
			if label_optional {
				_ = error_at(p, diag.DIAG_T_INVALID_TUPLE_ELEMENT, rest_span, "optional_and_rest_tuple_member")
			}
			return alloc_node(p, ast.Ts_Rest_Type{
				span            = rest_span,
				type_annotation = named,
			}, .Ts_Rest_Type)
		}
		return named
	}

	ty := parse_ts_type(p)
	if is_rest {
		return alloc_node(p, ast.Ts_Rest_Type{
			span            = enclose_span(end_span(p, start), ast.ts_type_span(ty)),
			type_annotation = ty,
		}, .Ts_Rest_Type)
	}
	return _convert_type_to_tuple_element(p, ty)
}

@(private = "file", require_results)
_convert_type_to_tuple_element :: proc "contextless" (p: ^Parser, ty: ast.Ts_Type) -> ast.Ts_Tuple_Elem {
	if jn, ok := ty.(^ast.Jsdoc_Nullable_Type); ok && jn != nil && jn.postfix {
		return alloc_node(p, ast.Ts_Optional_Type{
			span            = jn.span,
			type_annotation = jn.type_annotation,
		}, .Ts_Optional_Type)
	}
	return ast.ts_type_to_tuple_elem(ty)
}

@(private = "file", require_results)
_is_next_colon_or_question_colon :: proc "contextless" (p: ^Parser) -> bool {
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
		if b == ':' {
			return true
		}
		if b != '?' && b != '/' && b != '\n' && b != '\r' && b != '\v' && b != '\f' && b != '<' && b != '-' {
			return false
		}
	}
	lex_cp := lex_checkpoint(p)
	next := lex_next_token(p).kind
	ok := next == .Colon || (next == .Question && lex_next_token(p).kind == .Colon)
	lex_rewind(p, lex_cp)
	return ok
}

@(private = "file", require_results)
_parse_ts_type_from_identifier :: proc "contextless" (p: ^Parser, ident_span: sp.Span, name: string) -> ast.Ts_Type #no_bounds_check {
	start := ident_span.start
	k := cur_kind(p)
	if intrinsics.likely(_LEAF_TS_TYPE_STOP_LUT[u8(k)]) {
		return alloc_ts_type_reference_ident(p, ident_span, ident_span, name, nil)
	}
	prev := ctx_with(p, {}, {.Disallow_Conditional_Types})
	ty: ast.Ts_Type
	if k == .L_Angle && intrinsics.likely(!lexer.token_is_on_new_line(p.cur_tok) && p.state.type_argument_depth == 0) {
		args_open_span := lexer.token_span(p.cur_tok)
		bump_any(p) // consume `<`
		params, trailing_comma_pos, has_trailing_comma := parse_ts_type_argument_list(p, args_open_span)
		if intrinsics.likely(at(p, .R_Angle)) {
			bump_any(p)
		} else {
			_ = re_lex_ts_r_angle(p)
			_ = expect_closing(p, .R_Angle, args_open_span)
		}
		type_args: ^ast.Ts_Type_Parameter_Instantiation
		if intrinsics.likely(len(params) > 0 && !has_trailing_comma && !has_any_error(p)) {
			type_args = alloc_node(p, ast.Ts_Type_Parameter_Instantiation{
				span   = end_span(p, args_open_span.start),
				params = params,
			}, .Ts_Type_Parameter_Instantiation)
		} else {
			type_args = finish_ts_type_arguments(p, args_open_span.start, params, trailing_comma_pos, has_trailing_comma)
		}
		ref_span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			ref_span = span_enclosing(ref_span, ident_span, type_args.span)
		}
		ty = alloc_ts_type_reference_ident(p, ref_span, ident_span, name, type_args)
		if intrinsics.likely(_LEAF_TS_TYPE_STOP_LUT[u8(cur_kind(p))]) {
			ctx_restore(p, prev)
			return ty
		}
	} else if k == .Dot {
		ref: ast.Ts_Type_Name = alloc_ident_ref(p, ident_span, name)
		ref = parse_ts_qualified_type_name(p, start, ref)
		ty = _parse_type_reference_with_name(p, start, ref)
	} else if k == .L_Angle || k == .Shift_Left || k == .Shift_Left_Eq {
		type_args := _parse_type_arguments_of_type_reference(p)
		span := enclose_span(end_span(p, start), ident_span)
		if type_args != nil {
			span = enclose_span(span, type_args.span)
		}
		ty = alloc_ts_type_reference_ident(p, span, ident_span, name, type_args)
	} else {
		ty = alloc_ts_type_reference_ident(p, ident_span, ident_span, name, nil)
	}
	ty = _parse_postfix_type_rest(p, start, ty)
	ctx_restore(p, prev)
	return _parse_ts_type_after_postfix(p, start, ty)
}

@(private = "file", require_results)
_parse_ts_type_after_postfix :: proc "contextless" (p: ^Parser, start: u32, ty_in: ast.Ts_Type) -> ast.Ts_Type {
	ty := ty_in
	if at(p, .Amp) {
		ty = _parse_intersection_type_rest(p, start, ty)
	}
	if at(p, .Pipe) {
		ty = _parse_union_type_rest(p, start, ty)
	}
	return _parse_conditional_type(p, start, ty)
}

@(private = "file", require_results)
_parse_parenthesized_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `(`
	inner := parse_ts_type(p)
	_ = expect_closing(p, .R_Paren, open_span)
	if !p.opts.omit_parens {
		return alloc_node(p, ast.Ts_Parenthesized_Type{
			span            = enclose_span(end_span(p, start), ast.ts_type_span(inner)),
			type_annotation = inner,
		}, .Ts_Parenthesized_Type)
	}
	return inner
}

@(private = "file", require_results)
_parse_type_reference :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	if !at(p, .This) && !lexer.kind_is_identifier_name(cur_kind(p)) {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		return make_invalid_ts_type(p, tok_span, last_diag_idx(p))
	}
	if lexer.kind_is_identifier_name(cur_kind(p)) {
		ident_span := lexer.token_span(p.cur_tok)
		name := cur_ident_str(p)
		bump_any(p)
		if at(p, .Dot) {
			ref := parse_ts_qualified_type_name(p, start, alloc_ident_ref(p, ident_span, name))
			return _parse_type_reference_with_name(p, start, ref)
		}
		type_args := _parse_type_arguments_of_type_reference(p)
		span := enclose_span(end_span(p, start), ident_span)
		if type_args != nil {
			span = enclose_span(span, type_args.span)
		}
		return alloc_ts_type_reference_ident(p, span, ident_span, name, type_args)
	}
	tn := parse_ts_type_name(p)
	return _parse_type_reference_with_name(p, start, tn)
}

@(private = "file", require_results)
_parse_type_reference_with_name :: proc "contextless" (
	p: ^Parser,
	start: u32,
	tn: ast.Ts_Type_Name,
) -> ast.Ts_Type {
	type_args := _parse_type_arguments_of_type_reference(p)
	span := enclose_span(end_span(p, start), ts_type_name_span(tn))
	if type_args != nil {
		span = enclose_span(span, type_args.span)
	}
	if q, ok := tn.(^ast.Ts_Qualified_Name); ok && q != nil {
		return alloc_ts_type_reference_qualified(p, span, q, type_args)
	}
	if id, ok := tn.(^ast.Ident_Ref); ok && id != nil {
		return alloc_ts_type_reference_ident(p, span, id.span, id.name, type_args)
	}
	return alloc_ts_type_reference_ident(p, span, ts_type_name_span(tn), "", type_args)
}

@(private = "file", require_results)
_parse_type_arguments_of_type_reference :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
	if lexer.token_is_on_new_line(p.cur_tok) {
		return nil
	}
	k := cur_kind(p)
	if k != .L_Angle && k != .Shift_Left && k != .Shift_Left_Eq {
		return nil
	}
	depth := p.state.type_argument_depth
	if depth == 0 || has_fatal_error(p) {
		return _parse_type_arguments_worker(p)
	}
	start := cur_start(p)
	ctx := p.ctx
	if lookahead_has_failed(p.state.type_argument_lookahead, start, ctx, .Type) ||
		(depth >= TYPE_ARGUMENT_LOOKAHEAD_DEPTH && !speculative_type_arguments_can_close(p)) {
		_ = expect(p, .R_Angle)
		return nil
	}

	p.state.type_argument_depth = depth + 1
	before_diags := len(p.bag.items) if p.bag != nil else 0
	res := _parse_type_arguments_worker(p)
	p.state.type_argument_depth = depth

	failed := has_fatal_error(p) || (p.opts.recovery_mode == .Sync_Statements && p.bag != nil && len(p.bag.items) > before_diags)
	if failed {
		record_type_argument_failure(p, start, ctx, .Type, depth)
	}
	return res
}

@(private = "file", require_results)
_parse_type_arguments_worker :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
	if !re_lex_ts_l_angle(p) {
		return nil
	}
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `.L_Angle`

	params, trailing_comma_pos, has_trailing_comma := parse_ts_type_argument_list(p, open_span)
	_ = re_lex_ts_r_angle(p)
	_ = expect_closing(p, .R_Angle, open_span)
	return finish_ts_type_arguments(p, start, params, trailing_comma_pos, has_trailing_comma)
}

@(private = "file", cold, require_results)
_parse_type_argument_reserved_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	tok_span := lexer.token_span(p.cur_tok)
	unexpected(p)
	return make_invalid_ts_type(p, tok_span, last_diag_idx(p))
}

@(private = "file", require_results)
_parse_type_argument :: #force_inline proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	if intrinsics.unlikely(is_reserved_type_argument_start(p, cur_kind(p))) {
		return _parse_type_argument_reserved_error(p)
	}
	return parse_ts_type(p)
}

@(private = "file", require_results)
_parse_return_type :: proc "contextless" (p: ^Parser, sep: lexer.Token_Kind) -> ast.Ts_Type {
	_ = expect(p, sep)
	prev := ctx_with(p, {}, {.Disallow_Conditional_Types, .Await, .Yield})
	defer ctx_restore(p, prev)
	return _parse_type_or_type_predicate(p)
}

@(private = "file", require_results)
_parse_type_or_type_predicate :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	tok := p.cur_tok
	pred_name: ast.Ts_Type_Predicate_Name

	#partial switch tok.kind {
	case .Ident:
		span := lexer.token_span(tok)
		name := cur_ident_str(p)
		flags: ast.Ident_Flags
		if lexer.token_is_escaped(tok) {
			flags += {.Has_Escapes}
		}
		bump_any(p)
		if !at(p, .Is) || lexer.token_is_on_new_line(p.cur_tok) || lexer.token_is_escaped(p.cur_tok) {
			return _parse_ts_type_from_identifier(p, span, name)
		}
		pred_name = alloc_node(p, ast.Ident_Name{span = span, flags = flags, name = name}, .Ident_Name)
		bump_any(p) // consume `is`

	case .Void,
	     .String,
	     .Number,
	     .Boolean,
	     .Any,
	     .Unknown,
	     .Never,
	     .Undefined,
	     .Null,
	     .Object,
	     .Symbol,
	     .Bigint,
	     .This,
	     .True,
	     .False:
		if !lexer.token_is_escaped(tok) {
			span := lexer.token_span(tok)
			bump_any(p)
			if intrinsics.unlikely(at(p, .Is)) && !lexer.token_is_on_new_line(p.cur_tok) && !lexer.token_is_escaped(p.cur_tok) {
				if tok.kind == .This {
					pred_name = alloc_node(p, ast.Ts_This_Type{span = span}, .Ts_This_Type)
				} else {
					ident := alloc_node(p, ast.Ident_Name{span = span, name = lexer.keyword_to_str(tok.kind)}, .Ident_Name)
					pred_name = _check_type_predicate_ident(p, tok.kind, ident)
				}
				bump_any(p) // consume `is`
			} else {
				ty: ast.Ts_Type
				#partial switch tok.kind {
				case .Void:
					ty = alloc_node(p, ast.Ts_Void_Keyword{span = span}, .Ts_Void_Keyword)
				case .Null:
					ty = alloc_node(p, ast.Ts_Null_Keyword{span = span}, .Ts_Null_Keyword)
				case .This:
					ty = alloc_node(p, ast.Ts_This_Type{span = span}, .Ts_This_Type)
				case .True, .False:
					bl := alloc_node(p, ast.Boolean_Literal{span = span, value = tok.kind == .True}, .Boolean_Literal)
					ty = alloc_node(p, ast.Ts_Literal_Type{span = span, literal = bl}, .Ts_Literal_Type)
				case:
					ty = _parse_keyword_type_after_token(p, tok)
				}
				ty = _parse_postfix_type_rest(p, start, ty)
				return _parse_ts_type_after_postfix(p, start, ty)
			}
		} else {
			pred_name = _try_parse_type_predicate_prefix(p)
		}

	case .Typeof:
		// Never a type predicate variable name.

	case:
		pred_name = _try_parse_type_predicate_prefix(p)
	}

	ty := parse_ts_type(p)
	if pred_name != nil {
		ty_span := ast.ts_type_span(ty)
		span := span_enclosing(end_span(p, start), ts_type_predicate_name_span(pred_name), ty_span)
		return alloc_node(p, ast.Ts_Type_Predicate{
			span            = span,
			asserts         = false,
			parameter_name  = pred_name,
			type_annotation = ty,
		}, .Ts_Type_Predicate)
	}
	return ty
}

@(private = "file", require_results)
_try_parse_type_predicate_prefix :: proc "contextless" (p: ^Parser) -> ast.Ts_Type_Predicate_Name {
	if !lexer.kind_is_identifier_name(cur_kind(p)) {
		return nil
	}
	if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b &&
		b != 'i' && b != '/' && b != '\v' && b != '\f' && b != '<' && b != '-' {
		return nil
	}
	next := peek_token(p)
	if next.kind != .Is || lexer.token_is_on_new_line(next) || lexer.token_is_escaped(next) {
		return nil
	}
	param_name := _parse_type_predicate_name(p)
	bump_any(p) // consume `is`
	return param_name
}

@(private = "file", require_results)
_parse_type_predicate_name :: proc "contextless" (p: ^Parser) -> ast.Ts_Type_Predicate_Name {
	k := cur_kind(p)
	if k == .This {
		span := lexer.token_span(p.cur_tok)
		bump_any(p)
		return alloc_node(p, ast.Ts_This_Type{span = span}, .Ts_This_Type)
	}
	ident := parse_identifier_name(p)
	return _check_type_predicate_ident(p, k, ident)
}

@(private = "file", require_results)
_check_type_predicate_ident :: proc "contextless" (
	p: ^Parser,
	kind: lexer.Token_Kind,
	ident: ^ast.Ident_Name,
) -> ast.Ts_Type_Predicate_Name {
	if !is_binding_identifier(p, kind) {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_TYPE_PREDICATE,
			ident.span,
			"reserved_word_in_type_predicate",
			found = ident.name,
		)
	}
	return ident
}

@(private = "file", require_results)
_parse_this_type_predicate :: proc "contextless" (p: ^Parser, start: u32, this_ty: ^ast.Ts_This_Type) -> ast.Ts_Type {
	bump_any(p) // consume `is`
	ty := parse_ts_type(p)
	span := span_enclosing(end_span(p, start), this_ty.span, ast.ts_type_span(ty))
	return alloc_node(p, ast.Ts_Type_Predicate{
		span            = span,
		asserts         = false,
		parameter_name  = this_ty,
		type_annotation = ty,
	}, .Ts_Type_Predicate)
}

@(private = "file", require_results)
_parse_asserts_type_predicate :: proc "contextless" (p: ^Parser, asserts_start: u32) -> ast.Ts_Type {
	param_name := _parse_type_predicate_name(p)
	ann: ast.Ts_Type
	if at(p, .Is) && !lexer.token_is_on_new_line(p.cur_tok) && !lexer.token_is_escaped(p.cur_tok) {
		bump_any(p) // consume `is`
		ann = parse_ts_type(p)
	}
	span := enclose_span(end_span(p, asserts_start), ts_type_predicate_name_span(param_name))
	if ann != nil {
		span = enclose_span(span, ast.ts_type_span(ann))
	}
	return alloc_node(p, ast.Ts_Type_Predicate{
		span            = span,
		asserts         = true,
		parameter_name  = param_name,
		type_annotation = ann,
	}, .Ts_Type_Predicate)
}

@(private = "file", require_results)
_parse_jsdoc_unknown_or_nullable_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	start := cur_start(p)
	bump_any(p) // consume `?`
	#partial switch cur_kind(p) {
	case .Comma, .R_Curly, .R_Paren, .R_Angle, .Eq, .Pipe:
		return alloc_node(p, ast.Jsdoc_Unknown_Type{span = end_span(p, start)}, .Jsdoc_Unknown_Type)
	}
	inner := parse_ts_type(p)
	return alloc_node(p, ast.Jsdoc_Nullable_Type{
		span            = enclose_span(end_span(p, start), ast.ts_type_span(inner)),
		postfix         = false,
		type_annotation = inner,
	}, .Jsdoc_Nullable_Type)
}

@(private = "file", require_results)
_parse_jsdoc_non_nullable_type :: proc "contextless" (p: ^Parser) -> ast.Ts_Type {
	if !enter_depth(p) {
		return make_invalid_ts_type(p, lexer.token_span(p.cur_tok), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	bump_any(p) // consume `!`
	inner := _parse_non_array_type(p)
	return alloc_node(p, ast.Jsdoc_Non_Nullable_Type{
		span            = enclose_span(end_span(p, start), ast.ts_type_span(inner)),
		postfix         = false,
		type_annotation = inner,
	}, .Jsdoc_Non_Nullable_Type)
}

// --- Type Member Signature Helpers ---

@(private = "file", require_results)
_parse_signature_member :: proc "contextless" (p: ^Parser, start: u32, is_ctor: bool) -> ast.Ts_Signature {
	type_params := parse_ts_type_parameters(p, false, true)
	this_param, params := parse_formal_parameters_with_this(p, .Signature, false)
	if is_ctor && this_param != nil {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "construct_signature_this_param")
	}
	ret_type := parse_ts_return_type_annotation(p)
	parse_type_member_semicolon(p)

	span := enclose_span(end_span(p, start), params.span)
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if ret_type != nil {
		span = enclose_span(span, ast.ts_type_span(ret_type))
	}
	if is_ctor {
		return alloc_node(p, ast.Ts_Construct_Signature_Declaration{
			span            = span,
			type_parameters = type_params,
			params          = params,
			return_type     = ret_type,
		}, .Ts_Construct_Signature_Declaration)
	}
	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	return alloc_node(p, ast.Ts_Call_Signature_Declaration{
		span            = span,
		this_param      = this_param,
		type_parameters = type_params,
		params          = params,
		return_type     = ret_type,
	}, .Ts_Call_Signature_Declaration)
}

@(private = "file", require_results)
_parse_getter_setter_signature_member :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Ts_Method_Signature_Kind,
	mods: ^Modifiers,
) -> ast.Ts_Signature {
	if mods.kinds != {} {
		first_start := modifiers_first_start(mods, start)
		_ = error_at(p, diag.DIAG_T_INVALID_MODIFIER, sp.from_bounds(first_start, first_start + 1), "modifier_on_accessor_signature")
	}
	key, computed := parse_property_key(p)
	this_param, params := parse_formal_parameters_with_this(p, .Signature, false)
	ret_type := parse_ts_return_type_annotation(p)
	parse_type_member_semicolon(p)

	if this_param != nil {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "accessor_this_param")
	}
	if kind == .Get {
		if len(params.items) != 0 || params.rest != nil {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, params.span, "getter_must_have_zero_params")
		}
	} else if kind == .Set {
		if ret_type != nil {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, ast.ts_type_span(ret_type), "setter_return_type_forbidden")
		}
		if params.rest != nil {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, params.rest.span, "setter_rest_param_forbidden")
		}
		if len(params.items) != 1 {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, params.span, "setter_must_have_one_param")
		} else if .Optional in params.items[0].flags {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, params.items[0].span, "setter_optional_param_forbidden")
		}
	}

	span := span_enclosing(end_span(p, start), ast.property_key_span(key), params.span)
	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	if ret_type != nil {
		span = enclose_span(span, ast.ts_type_span(ret_type))
	}
	return alloc_node(p, ast.Ts_Method_Signature{
		span        = span,
		key         = key,
		this_param  = this_param,
		params      = params,
		return_type = ret_type,
		kind        = kind,
		computed    = computed,
		optional    = false,
	}, .Ts_Method_Signature)
}

@(private = "file", require_results)
_parse_property_or_method_signature :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ast.Ts_Signature {
	key, computed := parse_property_key(p)
	optional := eat(p, .Question)

	if at(p, .L_Paren) || at(p, .L_Angle) {
		if modifiers_contains(mods, .Readonly) {
			if m, ok := modifiers_get(mods, .Readonly); ok {
				_ = error_at(p, diag.DIAG_T_INVALID_MODIFIER, modifier_span(m), "readonly_on_method_signature", found = "readonly")
			}
		}
		type_params := parse_ts_type_parameters(p, false, true)
		this_param, params := parse_formal_parameters_with_this(p, .Signature, false)
		ret_type := parse_ts_return_type_annotation(p)
		parse_type_member_semicolon(p)

		span := span_enclosing(end_span(p, start), ast.property_key_span(key), params.span)
		if type_params != nil {
			span = enclose_span(span, type_params.span)
		}
		if this_param != nil {
			span = enclose_span(span, this_param.span)
		}
		if ret_type != nil {
			span = enclose_span(span, ast.ts_type_span(ret_type))
		}
		return alloc_node(p, ast.Ts_Method_Signature{
			span            = span,
			key             = key,
			this_param      = this_param,
			type_parameters = type_params,
			params          = params,
			return_type     = ret_type,
			kind            = .Method,
			computed        = computed,
			optional        = optional,
		}, .Ts_Method_Signature)
	}

	type_ann := parse_ts_type_annotation(p)
	parse_type_member_semicolon(p)

	span := enclose_span(end_span(p, start), ast.property_key_span(key))
	if type_ann != nil {
		span = enclose_span(span, ast.ts_type_span(type_ann))
	}
	return alloc_ts_property_signature_key(
		p,
		span,
		computed,
		optional,
		modifiers_contains(mods, .Readonly),
		key,
		type_ann,
	)
}

@(private = "file", require_results)
_is_unambiguously_index_signature :: proc "contextless" (p: ^Parser) -> bool {
	k := lex_next_token(p).kind
	if k == .Dot3 {
		return true
	}
	if is_modifier_token_kind(k) {
		k = lex_next_token(p).kind
		if is_binding_identifier(p, k) {
			return true
		}
	} else if !is_binding_identifier(p, k) {
		return false
	} else {
		k = lex_next_token(p).kind
	}
	if k == .Colon || k == .Comma {
		return true
	}
	if k != .Question {
		return false
	}
	after_q := lex_next_token(p).kind
	return after_q == .Colon || after_q == .Comma || after_q == .R_Brack
}

@(private = "file", require_results)
_parse_ts_index_signature_name :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Index_Signature_Name {
	start := cur_start(p)
	ident := parse_binding_identifier(p)
	if at(p, .Question) {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, lexer.token_span(p.cur_tok), "index_signature_optional_param")
		bump_any(p)
	}
	ann := parse_ts_type_annotation(p)
	if ann == nil {
		tok_span := lexer.token_span(p.cur_tok)
		unexpected(p)
		ann = make_invalid_ts_type(p, sp.empty_at(tok_span.start), last_diag_idx(p))
	}
	return alloc_node(p, ast.Ts_Index_Signature_Name{
		span            = span_enclosing(end_span(p, start), ident.span, ast.ts_type_span(ann)),
		name            = ident.name,
		type_annotation = ann,
	}, .Ts_Index_Signature_Name)
}

@(private = "file", require_results)
_parse_ts_class_implement_item :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Class_Implements {
	start := cur_start(p)
	k := cur_kind(p)
	if !is_identifier_reference(p, k) {
		if k == .This || k == .True || k == .False || k == .Null {
			_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, lexer.token_span(p.cur_tok), "invalid_class_implements_name")
		} else {
			tok_span := lexer.token_span(p.cur_tok)
			unexpected(p)
			return alloc_node(p, ast.Ts_Class_Implements{
				span       = sp.empty_at(tok_span.start),
				expression = alloc_node(p, ast.Ident_Ref{span = sp.empty_at(tok_span.start)}, .Ident_Ref),
			}, .Ts_Class_Implements)
		}
	}
	tn := parse_ts_type_name(p)
	type_args := parse_ts_type_arguments(p)
	span := enclose_span(end_span(p, start), ts_type_name_span(tn))
	if type_args != nil {
		span = enclose_span(span, type_args.span)
	}
	return alloc_node(p, ast.Ts_Class_Implements{
		span           = span,
		expression     = tn,
		type_arguments = type_args,
	}, .Ts_Class_Implements)
}

@(private = "file", require_results)
_is_start_of_type_token :: proc "contextless" (k: lexer.Token_Kind) -> bool {
	if lexer.kind_is_number(k) {
		return true
	}
	#partial switch k {
	case .Any,
	     .Unknown,
	     .String,
	     .Number,
	     .Bigint,
	     .Boolean,
	     .Readonly,
	     .Symbol,
	     .Unique,
	     .Void,
	     .Undefined,
	     .Null,
	     .This,
	     .Typeof,
	     .Never,
	     .L_Curly,
	     .L_Brack,
	     .L_Angle,
	     .Pipe,
	     .Amp,
	     .New,
	     .Str,
	     .True,
	     .False,
	     .Object,
	     .Star,
	     .Question,
	     .Bang,
	     .Dot3,
	     .Infer,
	     .Import,
	     .Asserts,
	     .No_Sub_Template,
	     .Template_Head,
	     .Await,
	     .Yield,
	     .Function:
		return true
	}
	return lexer.kind_is_identifier(k)
}

@(private = "file", require_results)
_is_start_of_type :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return _is_start_of_type_tok(p, cur_kind(p))
}

@(private = "file", require_results)
_is_start_of_type_tok :: proc "contextless" (p: ^Parser, k: lexer.Token_Kind) -> bool {
	#partial switch k {
	case .Minus, .Plus:
		return lexer.kind_is_number(peek_token(p).kind)
	case .L_Paren:
		lex_cp := lex_checkpoint(p)
		defer lex_rewind(p, lex_cp)
		inner_k := lex_next_token(p).kind
		for inner_k == .L_Paren {
			inner_k = lex_next_token(p).kind
		}
		if inner_k == .Minus || inner_k == .Plus {
			return lexer.kind_is_number(lex_next_token(p).kind)
		}
		return(
			inner_k == .R_Paren ||
			inner_k == .At ||
			inner_k == .L_Brack ||
			inner_k == .L_Curly ||
			is_binding_identifier(p, inner_k) ||
			is_modifier_token_kind(inner_k) ||
			_is_start_of_type_token(inner_k) \
		)
	}
	return _is_start_of_type_token(k)
}

@(private = "file", require_results)
_is_reserved_non_type_start :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	if !lexer.kind_is_reserved_keyword(k) {
		return false
	}
	#partial switch k {
	case .Await,
	     .False,
	     .Function,
	     .Import,
	     .New,
	     .Null,
	     .This,
	     .True,
	     .Typeof,
	     .Void,
	     .Yield:
		return false
	}
	return true
}
