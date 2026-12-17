#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Parse a class declaration (name required).
@(require_results)
parse_class_declaration :: proc(
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	return _parse_class(p, start, .Declaration, decorators, false)
}

// Parse a class declaration whose name is optional (used by `export default class {}`).
@(require_results)
parse_class_declaration_opt_name :: proc(
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	return _parse_class(p, start, .Declaration, decorators, true)
}

// Parse a class expression (name optional).
@(require_results)
parse_class_expression :: proc(
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	return _parse_class(p, start, .Expression, decorators, true)
}

// --- Internal Class Implementation ---

@(private = "file", require_results)
_parse_class :: proc(
	p: ^Parser,
	start: u32,
	kind: ast.Class_Kind,
	decorators: []^ast.Decorator,
	allow_unnamed: bool,
) -> ^ast.Class_Node {
	class_start := start
	if len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < class_start {
		class_start = decorators[0].span.start
	}

	if !enter_depth(p) {
		empty_sp := sp.empty_at(p.prev_token_end)
		body := alloc_node(p, ast.Class_Body{span = empty_sp}, .Class_Body)
		return alloc_node(p, ast.Class_Node{
			span       = enclose_span(end_span(p, class_start), empty_sp),
			kind       = kind,
			decorators = decorators,
			body       = body,
		}, .Class_Node)
	}
	defer exit_depth(p)

	_ = expect(p, .Class)

	// Optional or required class identifier.
	name: ^ast.Binding_Ident
	if !at(p, .Extends) && !at(p, .L_Curly) {
		if is_binding_identifier(p, cur_kind(p)) {
			name = parse_binding_identifier(p)
		} else if lexer.kind_is_identifier_name(cur_kind(p)) {
			_ = error_at(
				p,
				diag.DIAG_P_UNEXPECTED_IDENTIFIER,
				lexer.token_span(p.cur_tok),
				"invalid_class_name",
				expected = "identifier",
				found = token_display_name(p, p.cur_tok),
			)
			name = parse_binding_identifier(p)
		} else if !allow_unnamed {
			_ = error_at(
				p,
				diag.DIAG_P_EXPECTED_TOKEN,
				lexer.token_span(p.cur_tok),
				"missing_class_name",
				expected = "identifier",
				found = token_display_name(p, p.cur_tok),
			)
		}
	} else if !allow_unnamed {
		_ = error_at(
			p,
			diag.DIAG_P_EXPECTED_TOKEN,
			lexer.token_span(p.cur_tok),
			"missing_class_name",
			expected = "identifier",
			found = token_display_name(p, p.cur_tok),
		)
	}

	// Optional `extends` heritage clause (single LeftHandSideExpression).
	super_class: ast.Expr
	if eat(p, .Extends) {
		super_class = parse_lhs_expression_or_higher(p)
		if at(p, .Comma) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_CLASS_ELEMENT,
				lexer.token_span(p.cur_tok),
				"multiple_class_extends",
				hint = "class_can_only_extend_one_base",
			)
			for eat(p, .Comma) && !has_fatal_error(p) {
				_ = parse_lhs_expression_or_higher(p)
			}
		}
	}

	body := _parse_class_body(p)

	span := enclose_span(end_span(p, class_start), body.span)
	for dec in decorators {
		if dec != nil {
			span = enclose_span(span, dec.span)
		}
	}
	if name != nil {
		span = enclose_span(span, name.span)
	}
	if super_class != nil {
		span = enclose_span(span, ast.expr_span(super_class))
	}
	return alloc_node(p, ast.Class_Node{
		span        = span,
		kind        = kind,
		decorators  = decorators,
		name        = name,
		super_class = super_class,
		body        = body,
	}, .Class_Node)
}

@(private = "file", require_results)
_parse_class_body :: proc(p: ^Parser) -> ^ast.Class_Body {
	body_start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Class_Body{span = end_span(p, body_start)}, .Class_Body)
	}

	prev_ctx := ctx_with(p, {}, {.Decorator, .Top_Level})
	defer ctx_restore(p, prev_ctx)

	elements: Spill_Buf(ast.Class_Element, 16)
	has_constructor := false

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if eat(p, .Semicolon) {
			continue
		}

		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		elem, ok := _parse_class_element(p, &has_constructor)
		if ok {
			spill_buf_push(&elements, p.alloc, elem)
		}

		// Forward-progress guard inside class body.
		if cur_start(p) == before_start && cur_kind(p) == before_kind {
			if has_fatal_error(p) || at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
				break
			}
			cur_diag_len := len(p.bag.items) if p.bag != nil else 0
			if cur_diag_len == before_diag_len {
				unexpected(p)
			}
			if has_fatal_error(p) {
				break
			}
			bump_any(p)
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	elem_slice := spill_buf_finish(&elements, p)
	span := end_span(p, body_start)
	for el in elem_slice {
		if el != nil {
			span = enclose_span(span, ast.class_element_span(el))
		}
	}
	return alloc_node(p, ast.Class_Body{
		span = span,
		body = elem_slice,
	}, .Class_Body)
}

@(private = "file", require_results)
_parse_class_element :: proc(
	p: ^Parser,
	has_constructor: ^bool,
) -> (
	ast.Class_Element,
	bool,
) {
	elem_start := cur_start(p)

	decorators: []^ast.Decorator
	if at(p, .At) {
		decorators = parse_decorators(p)
		if len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < elem_start {
			elem_start = decorators[0].span.start
		}
	}

	if at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				lexer.token_span(p.cur_tok),
				"trailing_decorator",
				expected = "class member",
			)
		}
		return nil, false
	}
	if at(p, .Semicolon) {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				lexer.token_span(p.cur_tok),
				"decorator_on_empty_member",
				expected = "class member",
			)
		}
		bump_any(p)
		return nil, false
	}

	// `static` modifier or `static { ... }` static initialization block.
	is_static := false
	if at(p, .Static) && !lexer.token_is_escaped(p.cur_tok) {
		next := peek_token(p)
		if next.kind == .L_Curly {
			if len(decorators) > 0 {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DECORATOR,
					decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
					"decorator_on_static_block",
				)
			}
			return _parse_static_block(p, elem_start), true
		}
		if !_is_class_modifier_terminator(next.kind) {
			is_static = true
			bump_any(p)
		}
	}

	// `accessor` modifier (subject to `[no LineTerminator here]` ASI rule).
	is_accessor := false
	if at(p, .Accessor) && !lexer.token_is_escaped(p.cur_tok) {
		next := peek_token(p)
		if !lexer.token_is_on_new_line(next) && !_is_class_modifier_terminator(next.kind) {
			is_accessor = true
			bump_any(p)
		}
	}

	// Method modifiers (`async`, `*`, `get`, `set`) — never apply after `accessor`.
	is_async := false
	is_generator := false
	method_kind := ast.Method_Definition_Kind.Method

	if !is_accessor {
		if at(p, .Async) && !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if !lexer.token_is_on_new_line(next) && !_is_class_modifier_terminator(next.kind) {
				is_async = true
				bump_any(p)
			}
		}

		if eat(p, .Star) {
			is_generator = true
		}

		if !is_async && !is_generator && (at(p, .Get) || at(p, .Set)) && !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if !_is_class_modifier_terminator(next.kind) {
				method_kind = .Get if at(p, .Get) else .Set
				bump_any(p)
			}
		}
	}

	// Validate that current token can start a class property key.
	if !_can_start_class_key(cur_kind(p)) {
		unexpected(p)
		return nil, false
	}

	key: ast.Property_Key
	computed := false
	if at(p, .Private_Ident) {
		key = parse_private_identifier(p)
	} else {
		key, computed = parse_property_key(p)
	}

	key_name, is_private, has_static_name := _class_key_static_name(key, computed)
	key_span := ast.property_key_span(key)

	flags: ast.Class_Member_Flags
	if is_static {
		flags += {.Static}
	}
	if computed {
		flags += {.Computed}
	}

	// 1. Auto-accessor property: `accessor x [= init]`
	if is_accessor {
		if has_static_name && key_name == "constructor" {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_CLASS_ELEMENT,
				key_span,
				"accessor_named_constructor_forbidden",
			)
		}
		if is_static && !is_private && has_static_name && key_name == "prototype" {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_CLASS_ELEMENT,
				key_span,
				"static_prototype_forbidden",
			)
		}
		init := _parse_class_field_initializer(p)
		_ = asi(p)
		span := enclose_span(end_span(p, elem_start), key_span)
		span = _enclose_decorators(span, decorators)
		if init != nil {
			span = enclose_span(span, ast.expr_span(init))
		}
		return alloc_node(p, ast.Accessor_Property{
			span       = span,
			flags      = flags,
			decorators = decorators,
			key        = key,
			value      = init,
		}, .Accessor_Property), true
	}

	// 2. Method / Getter / Setter / Constructor
	if at(p, .L_Paren) || is_async || is_generator || method_kind == .Get || method_kind == .Set {
		if is_private && has_static_name && key_name == "constructor" {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_CLASS_ELEMENT,
				key_span,
				"private_constructor_forbidden",
			)
		}
		if is_static && !is_private && has_static_name && key_name == "prototype" {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_CLASS_ELEMENT,
				key_span,
				"static_prototype_forbidden",
			)
		}
		if !is_static && !computed && !is_private && has_static_name && key_name == "constructor" {
			if is_async || is_generator || method_kind == .Get || method_kind == .Set {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_CLASS_ELEMENT,
					key_span,
					"invalid_constructor_modifier",
				)
			}
			if len(decorators) > 0 {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DECORATOR,
					decorators[0].span if decorators[0] != nil else key_span,
					"decorator_on_constructor",
				)
			}
			if has_constructor^ {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_CLASS_ELEMENT,
					key_span,
					"duplicate_constructor",
				)
			}
			has_constructor^ = true
			method_kind = .Constructor
		}

		fn := parse_method(p, is_async, is_generator, method_kind == .Get, method_kind == .Set)
		span := enclose_span(enclose_span(end_span(p, elem_start), key_span), fn.span)
		span = _enclose_decorators(span, decorators)
		return alloc_node(p, ast.Method_Definition{
			span       = span,
			kind       = method_kind,
			flags      = flags,
			decorators = decorators,
			key        = key,
			value      = fn,
		}, .Method_Definition), true
	}

	// 3. Class field (Property_Definition)
	if has_static_name && key_name == "constructor" {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_CLASS_ELEMENT,
			key_span,
			"field_named_constructor_forbidden",
		)
	}
	if is_static && !is_private && has_static_name && key_name == "prototype" {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_CLASS_ELEMENT,
			key_span,
			"static_prototype_forbidden",
		)
	}

	init := _parse_class_field_initializer(p)
	_ = asi(p)
	span := enclose_span(end_span(p, elem_start), key_span)
	span = _enclose_decorators(span, decorators)
	if init != nil {
		span = enclose_span(span, ast.expr_span(init))
	}
	return alloc_node(p, ast.Property_Definition{
		span       = span,
		flags      = flags,
		decorators = decorators,
		key        = key,
		value      = init,
	}, .Property_Definition), true
}

@(private = "file", require_results)
_parse_static_block :: proc(p: ^Parser, start: u32) -> ^ast.Static_Block {
	bump_any(p) // `.Static`
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Static_Block{span = end_span(p, start)}, .Static_Block)
	}

	// Static block context: `In | Await | New_Target`, disallowing `Yield | Return | Top_Level | Decorator`.
	prev_ctx := ctx_with(p, {.In, .Await, .New_Target}, {.Yield, .Return, .Top_Level, .Decorator})
	defer ctx_restore(p, prev_ctx)

	stmts: Spill_Buf(ast.Stmt, 16)
	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		stmt := parse_statement_list_item(p, .Statement_List)
		spill_buf_push(&stmts, p.alloc, stmt)

		if cur_start(p) == before_start && cur_kind(p) == before_kind {
			if has_fatal_error(p) || at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
				break
			}
			cur_diag_len := len(p.bag.items) if p.bag != nil else 0
			if cur_diag_len == before_diag_len {
				unexpected(p)
			}
			if has_fatal_error(p) {
				break
			}
			if p.opts.recovery_mode == .Sync_Statements {
				sync_start := cur_start(p)
				_ = sync_statement(p)
				if cur_start(p) == before_start && cur_kind(p) == before_kind {
					if at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
						break
					}
					bump_any(p)
				}
				spill_buf_push(&stmts, p.alloc, make_invalid_stmt(p, end_span(p, sync_start), last_diag_idx(p)))
			} else {
				unexpected(p)
				break
			}
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	body := spill_buf_finish(&stmts, p)
	span := end_span(p, start)
	for s in body {
		if s != nil {
			span = enclose_span(span, ast.stmt_span(s))
		}
	}
	return alloc_node(p, ast.Static_Block{
		span = span,
		body = body,
	}, .Static_Block)
}

@(private = "file", require_results)
_parse_class_field_initializer :: proc(p: ^Parser) -> ast.Expr {
	if !eat(p, .Eq) {
		return nil
	}
	prev_ctx := ctx_with(p, {.In, .New_Target}, {.Yield, .Await, .Top_Level, .Decorator})
	init := parse_assignment_expression_or_higher(p)
	ctx_restore(p, prev_ctx)
	return init
}

@(private = "file", require_results)
_is_class_modifier_terminator :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	return(
		k == .L_Paren ||
		k == .Eq ||
		k == .Semicolon ||
		k == .R_Curly ||
		k == .Eof ||
		k == .Host_Stop \
	)
}

@(private = "file", require_results)
_can_start_class_key :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	return(
		lexer.kind_is_identifier_name(k) ||
		k == .Private_Ident ||
		k == .L_Brack ||
		k == .Str ||
		lexer.kind_is_number(k) \
	)
}

@(private = "file", require_results)
_class_key_static_name :: proc "contextless" (
	key: ast.Property_Key,
	computed: bool,
) -> (
	name: string,
	is_private: bool,
	ok: bool,
) {
	if computed {
		return "", false, false
	}
	switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name, false, true
		}
	case ^ast.Private_Ident:
		if k != nil {
			return k.name, true, true
		}
	case ast.Expr:
		if sl, is_str := k.(^ast.String_Literal); is_str && sl != nil {
			return string(sl.value), false, true
		}
	}
	return "", false, false
}

@(private = "file", require_results)
_enclose_decorators :: proc "contextless" (base: sp.Span, decorators: []^ast.Decorator) -> sp.Span {
	out := base
	for d in decorators {
		if d != nil {
			out = enclose_span(out, d.span)
		}
	}
	return out
}
