#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Parse a function declaration or expression starting at `start` (handles both consumed and unconsumed `async`).
@(require_results)
parse_function :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Function_Kind,
	is_async: bool,
) -> ^ast.Function_Node {
	empty := modifiers_empty()
	return parse_function_impl(p, start, kind, is_async, false, &empty)
}

// Parse a function declaration whose identifier is optional (used by `export default function() {}`).
@(require_results)
parse_function_opt_name :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Function_Kind,
	is_async: bool,
) -> ^ast.Function_Node {
	empty := modifiers_empty()
	return parse_function_impl(p, start, kind, is_async, true, &empty)
}

// Parse a TS function declaration with parsed leading modifiers (e.g. `declare function`, `declare async function`).
@(require_results)
parse_function_with_modifiers :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Function_Kind,
	allow_unnamed_decl: bool,
	mods: ^Modifiers,
) -> ^ast.Function_Node {
	is_async := modifiers_contains(mods, .Async)
	return parse_function_impl(p, start, kind, is_async, allow_unnamed_decl, mods)
}

// Parse a function body `{ directives... statements... }`, resetting cover_depth while inside.
@(require_results)
parse_function_body :: proc "contextless" (p: ^Parser) -> ^ast.Function_Body {
	if !enter_depth(p) {
		return alloc_node(p, ast.Function_Body{span = sp.empty_at(p.prev_token_end)}, .Function_Body)
	}
	defer exit_depth(p)

	saved_cover_depth := p.state.cover_depth
	p.state.cover_depth = 0
	defer p.state.cover_depth = saved_cover_depth

	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Function_Body{span = end_span(p, start)}, .Function_Body)
	}

	directives, statements := parse_directives_and_statements(p, false)
	_ = expect_closing(p, .R_Curly, open_span)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for d in directives {
			if d != nil {
				span = enclose_span(span, d.span)
			}
		}
		for s in statements {
			if s != nil {
				span = enclose_span(span, ast.stmt_span(s))
			}
		}
	}
	return alloc_node(p, ast.Function_Body{
		span       = span,
		directives = directives,
		statements = statements,
	}, .Function_Body)
}

// Parse an object or class method/getter/setter `(params) { body }`, validating getter/setter arity.
@(require_results)
parse_method :: proc "contextless" (
	p: ^Parser,
	is_async: bool,
	is_generator: bool,
	is_getter: bool,
	is_setter: bool,
	is_constructor := false,
	is_abstract := false,
	is_overload_allowed := false,
) -> ^ast.Function_Node {
	start := cur_start(p)
	if !enter_depth(p) {
		empty_sp := sp.empty_at(p.prev_token_end)
		return alloc_node(p, ast.Function_Node{
			span   = empty_sp,
			params = alloc_node(p, ast.Formal_Parameters{span = empty_sp, kind = .Unique_Formal}, .Formal_Parameters),
			body   = alloc_node(p, ast.Function_Body{span = empty_sp}, .Function_Body),
			kind   = .Expression,
		}, .Function_Node)
	}
	defer exit_depth(p)

	ts := is_ts(p)
	type_params: ^ast.Ts_Type_Parameter_Declaration
	if ts {
		type_params = parse_ts_type_parameters(p, false, true)
		if type_params != nil && (is_getter || is_setter || is_constructor) {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_TYPE_PARAM,
				type_params.span,
				"type_params_not_allowed_on_accessor_or_constructor",
			)
		}
	}

	param_add, param_rem := _func_context_delta(is_async, is_generator, false)
	prev_param_ctx := ctx_with(p, param_add, param_rem)
	this_param, params := parse_formal_parameters_with_this(p, .Unique_Formal, is_constructor, is_overload_allowed)
	ctx_restore(p, prev_param_ctx)

	if this_param != nil && (is_constructor || is_getter || is_setter) {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "this_param_not_allowed")
	}

	if is_getter {
		if len(params.items) != 0 || params.rest != nil {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_GETTER_SETTER,
				params.span,
				"getter_must_have_zero_params",
				expected = "0 parameters",
			)
		}
	} else if is_setter {
		if len(params.items) != 1 || params.rest != nil {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_GETTER_SETTER,
				params.span,
				"setter_must_have_one_param",
				expected = "1 parameter",
			)
		}
	}

	ret_type: ast.Ts_Type
	if ts {
		ret_type = parse_ts_return_type_annotation(p)
		if is_setter && ret_type != nil {
			_ = error_at(p, diag.DIAG_P_INVALID_GETTER_SETTER, ast.ts_type_span(ret_type), "setter_return_type_forbidden")
		}
		if is_constructor && ret_type != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_TYPE_ANNOTATION, ast.ts_type_span(ret_type), "constructor_return_type_forbidden")
		}
	}

	fn_kind := ast.Function_Kind.Expression
	body: ^ast.Function_Body
	if ts && is_overload_allowed && !at(p, .L_Curly) {
		fn_kind = .TS_Empty_Body_Function
		_ = asi(p)
	} else {
		if ts && (is_abstract || ctx_has_ambient(p.ctx)) && at(p, .L_Curly) {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
				lexer.token_span(p.cur_tok),
				"implementation_in_abstract_or_ambient",
			)
		}
		body_add, body_rem := _func_context_delta(is_async, is_generator, true)
		prev_body_ctx := ctx_with(p, body_add, body_rem)
		body = parse_function_body(p)
		ctx_restore(p, prev_body_ctx)
	}

	flags: ast.Function_Flags
	if is_async {
		flags += {.Async}
	}
	if is_generator {
		flags += {.Generator}
	}

	span := enclose_span(end_span(p, start), params.span)
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	if ret_type != nil {
		span = enclose_span(span, ast.ts_type_span(ret_type))
	}
	if body != nil {
		span = enclose_span(span, body.span)
	}
	return alloc_node(p, ast.Function_Node{
		span            = span,
		this_param      = this_param,
		type_parameters = type_params,
		params          = params,
		return_type     = ret_type,
		body            = body,
		kind            = fn_kind,
		flags           = flags,
	}, .Function_Node)
}

// --- Internal helpers ---

@(private = "file", require_results)
parse_function_impl :: proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Function_Kind,
	is_async: bool,
	allow_unnamed_decl: bool,
	mods: ^Modifiers,
) -> ^ast.Function_Node {
	if !enter_depth(p) {
		empty_sp := sp.empty_at(p.prev_token_end)
		return alloc_node(p, ast.Function_Node{
			span   = empty_sp,
			params = alloc_node(p, ast.Formal_Parameters{span = empty_sp, kind = .Formal}, .Formal_Parameters),
			body   = alloc_node(p, ast.Function_Body{span = empty_sp}, .Function_Body),
			kind   = kind,
		}, .Function_Node)
	}
	defer exit_depth(p)

	ts := is_ts(p)
	is_declare := modifiers_contains(mods, .Declare)
	is_pure := take_no_side_effects_comment(p)
	if is_async && at(p, .Async) {
		bump_any(p)
	}
	_ = expect(p, .Function)
	is_generator := eat(p, .Star)
	if ts && is_generator && (ctx_has_ambient(p.ctx) || is_declare) {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
			sp.from_bounds(p.prev_token_end - 1, p.prev_token_end),
			"generator_in_ambient_context",
		)
	}

	// Function name context:
	// - FunctionExpression checks its own BindingIdentifier under its own Await/Yield flags.
	// - FunctionDeclaration checks its BindingIdentifier under the enclosing context.
	name: ^ast.Binding_Ident
	if kind == .Expression {
		id_add: Context
		id_rem: Context
		if is_async {
			id_add += {.Await}
		} else {
			id_rem += {.Await}
		}
		if is_generator {
			id_add += {.Yield}
		} else {
			id_rem += {.Yield}
		}
		prev_id_ctx := ctx_with(p, id_add, id_rem)
		name = _parse_function_name(p, false)
		ctx_restore(p, prev_id_ctx)
	} else {
		require_name := (kind == .Declaration || kind == .TS_Declare_Function) && !allow_unnamed_decl
		name = _parse_function_name(p, require_name)
	}

	type_params: ^ast.Ts_Type_Parameter_Declaration
	if ts {
		type_params = parse_ts_type_parameters(p, false, true)
	}

	param_add, param_rem := _func_context_delta(is_async, is_generator, false)
	prev_param_ctx := ctx_with(p, param_add, param_rem)
	this_param, params := parse_formal_parameters_with_this(p, .Formal, false)
	ctx_restore(p, prev_param_ctx)

	ret_type: ast.Ts_Type
	if ts {
		ret_type = parse_ts_return_type_annotation(p)
	}

	actual_kind := kind
	body: ^ast.Function_Body
	if ts && kind != .Expression && !at(p, .L_Curly) {
		actual_kind = .TS_Declare_Function
		_ = asi(p)
	} else {
		if ts && (ctx_has_ambient(p.ctx) || is_declare) && at(p, .L_Curly) {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
				lexer.token_span(p.cur_tok),
				"implementation_in_ambient_context",
			)
		}
		body_add, body_rem := _func_context_delta(is_async, is_generator, true)
		prev_body_ctx := ctx_with(p, body_add, body_rem)
		body = parse_function_body(p)
		ctx_restore(p, prev_body_ctx)
	}

	flags: ast.Function_Flags
	if is_async {
		flags += {.Async}
	}
	if is_generator {
		flags += {.Generator}
	}
	if is_declare {
		flags += {.Declare}
	}
	if is_pure {
		flags += {.Pure}
	}

	span := enclose_span(end_span(p, start), params.span)
	if name != nil {
		span = enclose_span(span, name.span)
	}
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if this_param != nil {
		span = enclose_span(span, this_param.span)
	}
	if ret_type != nil {
		span = enclose_span(span, ast.ts_type_span(ret_type))
	}
	if body != nil {
		span = enclose_span(span, body.span)
	}
	return alloc_node(p, ast.Function_Node{
		span            = span,
		name            = name,
		this_param      = this_param,
		type_parameters = type_params,
		params          = params,
		return_type     = ret_type,
		body            = body,
		kind            = actual_kind,
		flags           = flags,
	}, .Function_Node)
}

@(private = "file", require_results)
_parse_function_name :: proc "contextless" (p: ^Parser, required: bool) -> ^ast.Binding_Ident {
	if at(p, .L_Paren) || (is_ts(p) && at(p, .L_Angle)) {
		if required {
			_ = error_at(
				p,
				diag.DIAG_P_EXPECTED_TOKEN,
				lexer.token_span(p.cur_tok),
				"missing_function_name",
				expected = "identifier",
				found = token_display_name(p, p.cur_tok),
			)
		}
		return nil
	}
	if is_binding_identifier(p, cur_kind(p)) || lexer.kind_is_identifier_name(cur_kind(p)) {
		return parse_binding_identifier(p)
	}
	if required {
		_ = error_at(
			p,
			diag.DIAG_P_EXPECTED_TOKEN,
			lexer.token_span(p.cur_tok),
			"missing_function_name",
			expected = "identifier",
			found = token_display_name(p, p.cur_tok),
		)
	}
	return nil
}

@(private = "file", require_results)
_func_context_delta :: proc "contextless" (
	is_async: bool,
	is_generator: bool,
	allow_return: bool,
) -> (
	add: Context,
	rem: Context,
) {
	add = Context{.In, .New_Target}
	rem = Context{.Top_Level, .Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	if allow_return {
		add += {.Return}
		rem += {.Disallow_Await_Expr, .Disallow_Yield_Expr}
	} else {
		rem += {.Return}
		if is_async {
			add += {.Disallow_Await_Expr}
		} else {
			rem += {.Disallow_Await_Expr}
		}
		if is_generator {
			add += {.Disallow_Yield_Expr}
		} else {
			rem += {.Disallow_Yield_Expr}
		}
	}
	if is_async {
		add += {.Await}
	} else {
		rem += {.Await}
	}
	if is_generator {
		add += {.Yield}
	} else {
		rem += {.Yield}
	}
	return add, rem
}
