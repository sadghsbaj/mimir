#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Parse a class declaration (name required).
@(require_results)
parse_class_declaration :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	empty := modifiers_empty()
	return _parse_class(p, start, .Declaration, &empty, decorators, false)
}

// Parse a class declaration whose name is optional (used by `export default class {}`).
@(require_results)
parse_class_declaration_opt_name :: proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	empty := modifiers_empty()
	return _parse_class(p, start, .Declaration, &empty, decorators, true)
}

// Parse a TypeScript class declaration with parsed modifiers (`abstract`, `declare`).
@(require_results)
parse_class_declaration_with_modifiers :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
	decorators: []^ast.Decorator,
	allow_unnamed: bool,
) -> ^ast.Class_Node {
	return _parse_class(p, start, .Declaration, mods, decorators, allow_unnamed)
}

// Parse a class expression (name optional).
@(require_results)
parse_class_expression :: proc "contextless" (
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	empty := modifiers_empty()
	return _parse_class(p, start, .Expression, &empty, decorators, true)
}

// --- Internal Class Implementation ---

@(private = "file", require_results)
_parse_class :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	kind: ast.Class_Kind,
	mods: ^Modifiers,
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

	ts := is_ts(p)
	if ts {
		verify_modifiers(p, mods, {.Declare, .Abstract}, "invalid_class_modifier")
	}

	_ = expect(p, .Class)

	// Optional or required class identifier (fast-path plain unescaped `.Ident`).
	name: ^ast.Binding_Ident
	name_tok := p.cur_tok
	if intrinsics.likely(name_tok.kind == .Ident && !lexer.token_is_escaped(name_tok)) {
		name_span := lexer.token_span(name_tok)
		name_str := lexer.token_raw_unchecked(&p.lex, name_tok)
		bump_any(p)
		name = alloc_binding_ident(p, name_span, name_str)
	} else {
		name = _parse_class_name_slow(p, ts, allow_unnamed)
	}

	type_params: ^ast.Ts_Type_Parameter_Declaration
	if ts && at(p, .L_Angle) {
		type_params = parse_ts_type_parameters(p, true, true)
	}

	// Optional `extends` and TS `implements` heritage clauses.
	super_class: ast.Expr
	super_type_args: ^ast.Ts_Type_Parameter_Instantiation
	implements: []^ast.Ts_Class_Implements

	if !ts {
		if eat(p, .Extends) {
			super_class = parse_lhs_expression_or_higher(p)
			if intrinsics.unlikely(at(p, .Comma)) {
				_recover_multiple_extends(p)
			}
		}
	} else if at(p, .Extends) || at(p, .Implements) {
		super_class, super_type_args, implements = _parse_ts_class_heritage(p)
	}

	is_abstract := modifiers_contains(mods, .Abstract)
	is_declare := modifiers_contains(mods, .Declare)
	body := _parse_class_body(p, is_abstract)

	class_flags: ast.Class_Flags
	if is_abstract {
		class_flags += {.Abstract}
	}
	if is_declare {
		class_flags += {.Declare}
	}

	span := end_span(p, class_start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = _enclose_class_span_cold(
			span,
			body,
			decorators,
			name,
			type_params,
			super_class,
			super_type_args,
			implements,
		)
	}
	return alloc_node(p, ast.Class_Node{
		span                 = span,
		kind                 = kind,
		flags                = class_flags,
		decorators           = decorators,
		name                 = name,
		type_parameters      = type_params,
		super_class          = super_class,
		super_type_arguments = super_type_args,
		implements           = implements,
		body                 = body,
	}, .Class_Node)
}

@(private = "file", require_results)
_parse_class_name_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	ts: bool,
	allow_unnamed: bool,
) -> ^ast.Binding_Ident {
	at_class_clause := at(p, .Extends) || at(p, .L_Curly) || (ts && (at(p, .Implements) || at(p, .L_Angle)))
	if !at_class_clause {
		if is_binding_identifier(p, cur_kind(p)) || lexer.kind_is_identifier_name(cur_kind(p)) {
			return parse_binding_identifier(p)
		}
	}
	if !allow_unnamed {
		_ = error_at(
			p,
			diag.DIAG_P_EXPECTED_TOKEN,
			lexer.token_span(p.cur_tok),
			"missing_class_name",
			expected = "identifier",
			found = token_display_name(p, p.cur_tok),
		)
	}
	return nil
}

@(private = "file", cold)
_recover_multiple_extends :: #force_no_inline proc "contextless" (p: ^Parser) {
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

@(private = "file", require_results)
_parse_ts_class_heritage :: #force_no_inline proc "contextless" (
	p: ^Parser,
) -> (
	super_class: ast.Expr,
	super_type_args: ^ast.Ts_Type_Parameter_Instantiation,
	implements: []^ast.Ts_Class_Implements,
) {
	has_extends := false
	has_implements := false
	for !has_fatal_error(p) {
		if eat(p, .Extends) {
			if has_extends {
				_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, sp.from_bounds(p.prev_token_end - 7, p.prev_token_end), "duplicate_extends_clause")
			}
			if has_implements {
				_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, sp.from_bounds(p.prev_token_end - 7, p.prev_token_end), "extends_must_precede_implements")
			}
			has_extends = true
			super_start := cur_start(p)
			sc := parse_lhs_expression_or_higher(p)
			super_class, super_type_args = split_unparenthesized_instantiation(sc, super_start)
			if super_type_args == nil && !has_fatal_error(p) {
				super_type_args = parse_ts_type_arguments(p)
			}
			if intrinsics.unlikely(at(p, .Comma)) {
				_recover_multiple_extends(p)
			}
		} else if at(p, .Implements) {
			if has_implements {
				_ = error_at(p, diag.DIAG_T_INVALID_INTERFACE, lexer.token_span(p.cur_tok), "duplicate_implements_clause")
			}
			has_implements = true
			implements = parse_ts_implements_clause(p)
		} else {
			break
		}
	}
	return super_class, super_type_args, implements
}

@(private = "file", cold, require_results)
_enclose_class_span_cold :: #force_no_inline proc "contextless" (
	base: sp.Span,
	body: ^ast.Class_Body,
	decorators: []^ast.Decorator,
	name: ^ast.Binding_Ident,
	type_params: ^ast.Ts_Type_Parameter_Declaration,
	super_class: ast.Expr,
	super_type_args: ^ast.Ts_Type_Parameter_Instantiation,
	implements: []^ast.Ts_Class_Implements,
) -> sp.Span {
	span := enclose_span(base, body.span)
	for dec in decorators {
		if dec != nil {
			span = enclose_span(span, dec.span)
		}
	}
	if name != nil {
		span = enclose_span(span, name.span)
	}
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if super_class != nil {
		span = enclose_span(span, ast.expr_span(super_class))
	}
	if super_type_args != nil {
		span = enclose_span(span, super_type_args.span)
	}
	for impl in implements {
		if impl != nil {
			span = enclose_span(span, impl.span)
		}
	}
	return span
}

// Split an unparenthesized `Base<T>` instantiation expression into `(Base, <T>)` for `extends` and `new`.
@(require_results)
split_unparenthesized_instantiation :: proc "contextless" (
	expr: ast.Expr,
	expr_start: u32,
) -> (
	base: ast.Expr,
	type_args: ^ast.Ts_Type_Parameter_Instantiation,
) {
	if inst, ok := expr.(^ast.Ts_Instantiation_Expr); ok && inst != nil && inst.span.start == expr_start {
		return inst.expression, inst.type_arguments
	}
	return expr, nil
}

@(private = "file", require_results)
_parse_class_body :: #force_no_inline proc "contextless" (p: ^Parser, class_is_abstract: bool) -> ^ast.Class_Body {
	body_start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Class_Body{span = end_span(p, body_start)}, .Class_Body)
	}
	if at(p, .R_Curly) {
		bump_any(p)
		return alloc_node(p, ast.Class_Body{span = end_span(p, body_start)}, .Class_Body)
	}

	prev_ctx := ctx_with(p, {}, {.Decorator, .Top_Level, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	elements: Small_Buf(ast.Class_Element, 8) = ---
	small_buf_init(&elements)
	has_constructor := false
	ts := is_ts(p)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if eat(p, .Semicolon) {
			continue
		}

		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		elem: ast.Class_Element
		ok: bool
		if ts {
			elem, ok = _parse_ts_class_element(p, class_is_abstract, &has_constructor)
		} else {
			elem, ok = _parse_js_class_element(p, &has_constructor)
		}
		if ok {
			small_buf_push(&elements, elem, p)
		}

		// Forward-progress guard inside class body.
		if intrinsics.unlikely(cur_start(p) == before_start && cur_kind(p) == before_kind) {
			if !_recover_class_body_stall(p, before_diag_len) {
				break
			}
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	elem_slice := small_buf_finish(p, &elements)
	span := end_span(p, body_start)
	if intrinsics.unlikely(has_any_error(p)) {
		for el in elem_slice {
			if el != nil {
				span = enclose_span(span, ast.class_element_span(el))
			}
		}
	}
	return alloc_node(p, ast.Class_Body{
		span = span,
		body = elem_slice,
	}, .Class_Body)
}

@(private = "file", cold, require_results)
_recover_class_body_stall :: #force_no_inline proc "contextless" (p: ^Parser, before_diag_len: int) -> bool {
	if has_fatal_error(p) || at(p, .R_Curly) || at(p, .Eof) || at(p, .Host_Stop) {
		return false
	}
	cur_diag_len := len(p.bag.items) if p.bag != nil else 0
	if cur_diag_len == before_diag_len {
		unexpected(p)
	}
	if has_fatal_error(p) {
		return false
	}
	bump_any(p)
	return true
}

// 1-byte classification LUT for zero-checkpoint JS/TS class modifier lookahead:
// +1: definitely starts a same-line class member key or next modifier (`a..z`, `A..Z`, `0..9`, `_`, `$`, `[`, `"`, `'`, `#`).
// -1: definitely a JS & TS class modifier terminator (`(`, `=`, `;`, `}`).
// -2: newline (`\n`, `\r`) — terminator for newline-disallowed modifiers (`accessor`, `async`), checkpoint fallback for `static`/`get`/`set`.
//  0: ambiguous (`{`, `*`, `/`, `\`, `:`, `?`, `!`, `<`, etc.) — fall back to lexer checkpoint.
@(private = "file", rodata)
_CLASS_MOD_PEEK_LUT := [128]i8{
	'a' ..= 'z' = 1,
	'A' ..= 'Z' = 1,
	'0' ..= '9' = 1,
	'_'         = 1,
	'$'         = 1,
	'['         = 1,
	'"'         = 1,
	'\''        = 1,
	'#'         = 1,
	'('         = -1,
	'='         = -1,
	';'         = -1,
	'}'         = -1,
	'\n'        = -2,
	'\r'        = -2,
}

@(private = "file", require_results)
_parse_js_class_element :: #force_no_inline proc "contextless" (
	p: ^Parser,
	has_constructor: ^bool,
) -> (
	ast.Class_Element,
	bool,
) {
	tok := p.cur_tok
	// Hot path 1: plain unescaped `.Ident` (cannot be `@`, modifier, `static`, `accessor`,
	// `async`, `*`, `get`, `set`, `#priv`, `[computed]`, or `"constructor"`).
	if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok)) {
		elem_start := tok.start
		key_span := lexer.token_span(tok)
		key_name := lexer.token_raw_unchecked(&p.lex, tok)
		bump_any(p)
		key := alloc_ident_name(p, key_span, {}, key_name)

		if at(p, .L_Paren) {
			fn := parse_method(p, false, false, false, false)
			span := end_span(p, elem_start)
			if intrinsics.unlikely(has_any_error(p)) {
				span = enclose_span(enclose_span(span, key_span), fn.span)
			}
			return alloc_node(p, ast.Method_Definition{
				span  = span,
				kind  = .Method,
				key   = key,
				value = fn,
			}, .Method_Definition), true
		}

		init: ast.Expr
		if at(p, .Eq) {
			init = _parse_class_field_initializer(p)
		}
		_ = asi(p)
		span := end_span(p, elem_start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = enclose_span(span, key_span)
			if init != nil {
				span = enclose_span(span, ast.expr_span(init))
			}
		}
		return alloc_node(p, ast.Property_Definition{
			span  = span,
			key   = key,
			value = init,
		}, .Property_Definition), true
	}

	// Hot path 2: plain `constructor(...) { ... }`.
	if tok.kind == .Constructor && !lexer.token_is_escaped(tok) {
		elem_start := tok.start
		key_span := lexer.token_span(tok)
		key_name := lexer.token_raw_unchecked(&p.lex, tok)
		bump_any(p)
		key := alloc_ident_name(p, key_span, {}, key_name)

		if intrinsics.likely(at(p, .L_Paren)) {
			if intrinsics.unlikely(has_constructor^) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_CLASS_ELEMENT,
					key_span,
					"duplicate_constructor",
				)
			}
			has_constructor^ = true
			fn := parse_method(p, false, false, false, false)
			span := end_span(p, elem_start)
			if intrinsics.unlikely(has_any_error(p)) {
				span = enclose_span(enclose_span(span, key_span), fn.span)
			}
			return alloc_node(p, ast.Method_Definition{
				span  = span,
				kind  = .Constructor,
				key   = key,
				value = fn,
			}, .Method_Definition), true
		}

		_ = error_at(
			p,
			diag.DIAG_P_INVALID_CLASS_ELEMENT,
			key_span,
			"field_named_constructor_forbidden",
		)
		init: ast.Expr
		if at(p, .Eq) {
			init = _parse_class_field_initializer(p)
		}
		_ = asi(p)
		span := enclose_span(end_span(p, elem_start), key_span)
		if init != nil {
			span = enclose_span(span, ast.expr_span(init))
		}
		return alloc_node(p, ast.Property_Definition{
			span  = span,
			key   = key,
			value = init,
		}, .Property_Definition), true
	}

	return _parse_js_class_element_slow(p, has_constructor)
}

@(private = "file", require_results)
_parse_js_class_element_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	has_constructor: ^bool,
) -> (
	ast.Class_Element,
	bool,
) #no_bounds_check {
	elem_start := cur_start(p)

	decorators: []^ast.Decorator
	if at(p, .At) {
		decorators = parse_decorators(p)
		if len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < elem_start {
			elem_start = decorators[0].span.start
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
	}

	// `static` modifier or `static { ... }` static initialization block.
	is_static := false
	if at(p, .Static) && !lexer.token_is_escaped(p.cur_tok) {
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _CLASS_MOD_PEEK_LUT[b]
			if cls > 0 {
				is_static = true
				bump_any(p)
				handled = true
			} else if cls == -1 {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if next.kind == .L_Curly {
				lex_rewind(p, lex_cp)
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
				advance_to(p, next)
			} else {
				lex_rewind(p, lex_cp)
			}
		}
	}

	// `accessor` modifier (subject to `[no LineTerminator here]` ASI rule).
	is_accessor := false
	if at(p, .Accessor) && !lexer.token_is_escaped(p.cur_tok) {
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _CLASS_MOD_PEEK_LUT[b]
			if cls > 0 {
				is_accessor = true
				bump_any(p)
				handled = true
			} else if cls < 0 {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if !lexer.token_is_on_new_line(next) && !_is_class_modifier_terminator(next.kind) {
				is_accessor = true
				advance_to(p, next)
			} else {
				lex_rewind(p, lex_cp)
			}
		}
	}

	// Method modifiers (`async`, `*`, `get`, `set`) — never apply after `accessor`.
	is_async := false
	is_generator := false
	method_kind := ast.Method_Definition_Kind.Method

	if !is_accessor {
		if at(p, .Async) && !lexer.token_is_escaped(p.cur_tok) {
			handled := false
			if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
				cls := _CLASS_MOD_PEEK_LUT[b]
				if cls > 0 {
					is_async = true
					bump_any(p)
					handled = true
				} else if cls < 0 {
					handled = true
				}
			}
			if !handled {
				lex_cp := lex_checkpoint(p)
				next := lex_next_token(p)
				if !lexer.token_is_on_new_line(next) && !_is_class_modifier_terminator(next.kind) {
					is_async = true
					advance_to(p, next)
				} else {
					lex_rewind(p, lex_cp)
				}
			}
		}

		if eat(p, .Star) {
			is_generator = true
		}

		if !is_async && !is_generator && (at(p, .Get) || at(p, .Set)) && !lexer.token_is_escaped(p.cur_tok) {
			handled := false
			if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
				cls := _CLASS_MOD_PEEK_LUT[b]
				if cls > 0 {
					method_kind = .Get if at(p, .Get) else .Set
					bump_any(p)
					handled = true
				} else if cls == -1 {
					handled = true
				}
			}
			if !handled {
				lex_cp := lex_checkpoint(p)
				next := lex_next_token(p)
				if !_is_class_modifier_terminator(next.kind) {
					method_kind = .Get if at(p, .Get) else .Set
					advance_to(p, next)
				} else {
					lex_rewind(p, lex_cp)
				}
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
		init: ast.Expr
		if at(p, .Eq) {
			init = _parse_class_field_initializer(p)
		}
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

	init: ast.Expr
	if at(p, .Eq) {
		init = _parse_class_field_initializer(p)
	}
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
_parse_ts_class_element :: #force_no_inline proc "contextless" (
	p: ^Parser,
	class_is_abstract: bool,
	has_constructor: ^bool,
) -> (
	ast.Class_Element,
	bool,
) {
	tok := p.cur_tok
	elem_start := tok.start
	accessibility := ast.Ts_Accessibility.None
	if tok.kind != .Ident {
		// Fast path for single accessibility modifier (`public`/`private`/`protected`) + unescaped same-line `.Ident`.
		if (tok.kind == .Private || tok.kind == .Public || tok.kind == .Protected) &&
		   intrinsics.likely(!lexer.token_is_escaped(tok)) {
			cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if next.kind == .Ident && !lexer.token_is_escaped(next) && !lexer.token_is_on_new_line(next) {
				#partial switch tok.kind {
				case .Private:
					accessibility = .Private
				case .Public:
					accessibility = .Public
				case .Protected:
					accessibility = .Protected
				}
				advance_to(p, next)
				tok = next
			} else {
				lex_rewind(p, cp)
				return _parse_ts_class_element_slow(p, class_is_abstract, has_constructor)
			}
		} else {
			return _parse_ts_class_element_slow(p, class_is_abstract, has_constructor)
		}
	} else if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		return _parse_ts_class_element_slow(p, class_is_abstract, has_constructor)
	}

	// Hot path: plain unescaped `.Ident` (with optional single accessibility modifier)
	// (cannot be `@`, other modifiers, `static {}`, `[index]`, `*`, `get`, `set`, `#priv`, or `"constructor"`).
	key_span := lexer.token_span(tok)
	key_name := lexer.token_raw_unchecked(&p.lex, tok)
	bump_any(p)
	key := alloc_ident_name(p, key_span, {}, key_name)

	flags: ast.Class_Member_Flags
	is_optional := eat(p, .Question)
	is_definite := false
	if is_optional {
		flags += {.Optional}
	} else if at(p, .Bang) && !lexer.token_is_on_new_line(p.cur_tok) {
		is_definite = true
		flags += {.Definite}
		bump_any(p)
	}

	if at(p, .L_Paren) || at(p, .L_Angle) {
		if intrinsics.unlikely(is_definite) {
			_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "definite_on_method")
		}
		fn := parse_method(p, false, false, false, false, false, false, true)
		span := end_span(p, elem_start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = enclose_span(enclose_span(span, key_span), fn.span)
		}
		return alloc_node(p, ast.Method_Definition{
			span          = span,
			kind          = .Method,
			accessibility = accessibility,
			flags         = flags,
			key           = key,
			value         = fn,
		}, .Method_Definition), true
	}

	type_ann := parse_ts_type_annotation(p)
	init: ast.Expr
	if at(p, .Eq) {
		init = _parse_class_field_initializer(p)
		if intrinsics.unlikely(init != nil && ctx_has_ambient(p.ctx)) {
			_ = error_at(p, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, ast.expr_span(init), "initializer_in_abstract_or_ambient")
		}
	}
	if intrinsics.unlikely(is_definite && type_ann == nil) {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "definite_requires_type_annotation")
	}
	_ = asi(p)
	span := end_span(p, elem_start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, key_span)
		if type_ann != nil { span = enclose_span(span, ast.ts_type_span(type_ann)) }
		if init != nil { span = enclose_span(span, ast.expr_span(init)) }
	}
	return alloc_node(p, ast.Property_Definition{
		span            = span,
		flags           = flags,
		accessibility   = accessibility,
		key             = key,
		type_annotation = type_ann,
		value           = init,
	}, .Property_Definition), true
}

@(private = "file", require_results)
_parse_ts_class_element_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	class_is_abstract: bool,
	has_constructor: ^bool,
) -> (
	ast.Class_Element,
	bool,
) #no_bounds_check {
	elem_start := cur_start(p)

	decorators: []^ast.Decorator
	if at(p, .At) {
		decorators = parse_decorators(p)
		if len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < elem_start {
			elem_start = decorators[0].span.start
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
	}

	mods: Modifiers = ---
	parse_modifiers_into(p, &mods, false, true)

	// `static { ... }` static initialization block.
	if at(p, .Static) && !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .L_Curly {
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
				"decorator_on_static_block",
			)
		}
		if mods.kinds != {} {
			verify_modifiers(p, &mods, {}, "modifier_on_static_block")
		}
		return _parse_static_block(p, elem_start), true
	}

	// Class index signature: `[static] [readonly] [key: string]: Value;`
	if is_ts_index_signature(p) {
		verify_modifiers(p, &mods, {.Static, .Readonly}, "invalid_index_signature_modifier")
		if len(decorators) > 0 {
			_ = error_at(p, diag.DIAG_P_INVALID_DECORATOR, decorators[0].span, "decorator_on_index_signature")
		}
		return parse_ts_index_signature(p, elem_start, &mods), true
	}

	is_static := modifiers_contains(&mods, .Static)
	is_accessor := modifiers_contains(&mods, .Accessor)
	is_async := modifiers_contains(&mods, .Async)
	is_abstract := modifiers_contains(&mods, .Abstract)
	is_declare := modifiers_contains(&mods, .Declare)
	is_override := modifiers_contains(&mods, .Override)
	is_readonly := modifiers_contains(&mods, .Readonly)
	accessibility := modifiers_accessibility(&mods)

	if is_abstract && !class_is_abstract {
		if m, ok := modifiers_get(&mods, .Abstract); ok {
			_ = error_at(p, diag.DIAG_T_ABSTRACT_IN_CONCRETE, modifier_span(m), "abstract_member_in_concrete_class")
		}
	}

	is_generator := false
	method_kind := ast.Method_Definition_Kind.Method
	if !is_accessor {
		if eat(p, .Star) {
			is_generator = true
		}
	}
	if !is_async && !is_generator && (at(p, .Get) || at(p, .Set)) && !lexer.token_is_escaped(p.cur_tok) {
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _CLASS_MOD_PEEK_LUT[b]
			if cls > 0 {
				method_kind = .Get if at(p, .Get) else .Set
				bump_any(p)
				handled = true
			} else if cls == -1 || b == ':' || b == '?' || b == '!' || b == '<' {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lex_next_token(p)
			if !_is_ts_class_modifier_terminator(next.kind) {
				method_kind = .Get if at(p, .Get) else .Set
				advance_to(p, next)
			} else {
				lex_rewind(p, lex_cp)
			}
		}
	}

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

	is_optional := eat(p, .Question)
	is_definite := false
	if !is_optional && at(p, .Bang) && !lexer.token_is_on_new_line(p.cur_tok) {
		is_definite = true
		bump_any(p)
	}

	flags: ast.Class_Member_Flags
	if is_static { flags += {.Static} }
	if computed { flags += {.Computed} }
	if is_optional { flags += {.Optional} }
	if is_override { flags += {.Override} }
	if is_abstract { flags += {.Abstract} }
	if is_declare { flags += {.Declare} }
	if is_readonly { flags += {.Readonly} }
	if is_definite { flags += {.Definite} }

	// 1. Auto-accessor property (unless `get`/`set` modifier was seen, which routes to method diagnostics).
	if intrinsics.unlikely(is_accessor && method_kind != .Get && method_kind != .Set) {
		return _parse_ts_accessor_property(
			p,
			elem_start,
			&mods,
			decorators,
			key,
			key_span,
			key_name,
			is_private,
			has_static_name,
			flags,
			accessibility,
		), true
	}

	// 2. Method / Getter / Setter / Constructor.
	if at(p, .L_Paren) || at(p, .L_Angle) || is_async || is_generator || method_kind == .Get || method_kind == .Set {
		verify_modifiers(p, &mods, {.Public, .Private, .Protected, .Static, .Override, .Abstract, .Async}, "invalid_method_modifier")
		if is_definite {
			_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "definite_on_method")
		}
		if is_private && has_static_name && key_name == "constructor" {
			_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "private_constructor_forbidden")
		}
		if is_static && !is_private && has_static_name && key_name == "prototype" {
			_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "static_prototype_forbidden")
		}
		is_ctor := !is_static && !computed && !is_private && has_static_name && key_name == "constructor"
		if is_ctor {
			if is_async || is_generator || method_kind == .Get || method_kind == .Set {
				_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "invalid_constructor_modifier")
			}
			if len(decorators) > 0 {
				_ = error_at(p, diag.DIAG_P_INVALID_DECORATOR, decorators[0].span if decorators[0] != nil else key_span, "decorator_on_constructor")
			}
			method_kind = .Constructor
		}

		fn := parse_method(p, is_async, is_generator, method_kind == .Get, method_kind == .Set, is_ctor, is_abstract, true)
		if is_ctor && fn.body != nil {
			if has_constructor^ {
				_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "duplicate_constructor")
			}
			has_constructor^ = true
		}

		span := enclose_span(enclose_span(end_span(p, elem_start), key_span), fn.span)
		span = _enclose_decorators(span, decorators)
		return alloc_node(p, ast.Method_Definition{
			span          = span,
			kind          = method_kind,
			accessibility = accessibility,
			flags         = flags,
			decorators    = decorators,
			key           = key,
			value         = fn,
		}, .Method_Definition), true
	}

	// 3. Class field (Property_Definition).
	verify_modifiers(p, &mods, {.Public, .Private, .Protected, .Static, .Readonly, .Override, .Abstract, .Declare}, "invalid_property_modifier")
	if has_static_name && key_name == "constructor" {
		_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "field_named_constructor_forbidden")
	}
	if is_static && !is_private && has_static_name && key_name == "prototype" {
		_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "static_prototype_forbidden")
	}
	type_ann := parse_ts_type_annotation(p)
	init: ast.Expr
	if at(p, .Eq) {
		init = _parse_class_field_initializer(p)
		if init != nil && (is_abstract || is_declare || ctx_has_ambient(p.ctx)) {
			_ = error_at(p, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, ast.expr_span(init), "initializer_in_abstract_or_ambient")
		}
	}
	if is_definite && type_ann == nil {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "definite_requires_type_annotation")
	}
	_ = asi(p)
	span := enclose_span(end_span(p, elem_start), key_span)
	span = _enclose_decorators(span, decorators)
	if type_ann != nil { span = enclose_span(span, ast.ts_type_span(type_ann)) }
	if init != nil { span = enclose_span(span, ast.expr_span(init)) }
	return alloc_node(p, ast.Property_Definition{
		span            = span,
		flags           = flags,
		accessibility   = accessibility,
		decorators      = decorators,
		key             = key,
		type_annotation = type_ann,
		value           = init,
	}, .Property_Definition), true
}

@(private = "file", require_results)
_parse_ts_accessor_property :: #force_no_inline proc "contextless" (
	p: ^Parser,
	elem_start: u32,
	mods: ^Modifiers,
	decorators: []^ast.Decorator,
	key: ast.Property_Key,
	key_span: sp.Span,
	key_name: string,
	is_private: bool,
	has_static_name: bool,
	flags: ast.Class_Member_Flags,
	accessibility: ast.Ts_Accessibility,
) -> ^ast.Accessor_Property {
	verify_modifiers(p, mods, {.Public, .Private, .Protected, .Static, .Override, .Abstract, .Declare, .Accessor}, "invalid_accessor_modifier")
	is_static := .Static in flags
	is_optional := .Optional in flags
	is_definite := .Definite in flags
	is_abstract := .Abstract in flags
	is_declare := .Declare in flags
	if is_optional {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "optional_accessor_property")
	}
	if has_static_name && key_name == "constructor" {
		_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "accessor_named_constructor_forbidden")
	}
	if is_static && !is_private && has_static_name && key_name == "prototype" {
		_ = error_at(p, diag.DIAG_P_INVALID_CLASS_ELEMENT, key_span, "static_prototype_forbidden")
	}
	type_ann := parse_ts_type_annotation(p)
	init: ast.Expr
	if at(p, .Eq) {
		init = _parse_class_field_initializer(p)
	}
	if init != nil && (is_abstract || is_declare || ctx_has_ambient(p.ctx)) {
		_ = error_at(p, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, ast.expr_span(init), "initializer_in_abstract_or_ambient")
	}
	if is_definite && (init != nil || type_ann == nil || ctx_has_ambient(p.ctx) || is_static || is_abstract || is_declare) {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, key_span, "definite_on_accessor_property")
	}
	_ = asi(p)
	span := enclose_span(end_span(p, elem_start), key_span)
	span = _enclose_decorators(span, decorators)
	if type_ann != nil { span = enclose_span(span, ast.ts_type_span(type_ann)) }
	if init != nil { span = enclose_span(span, ast.expr_span(init)) }
	return alloc_node(p, ast.Accessor_Property{
		span            = span,
		flags           = flags,
		accessibility   = accessibility,
		decorators      = decorators,
		key             = key,
		type_annotation = type_ann,
		value           = init,
	}, .Accessor_Property)
}

@(private = "file", require_results)
_is_ts_class_modifier_terminator :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	return(
		k == .L_Paren ||
		k == .L_Angle ||
		k == .Colon ||
		k == .Question ||
		k == .Bang ||
		k == .Eq ||
		k == .Semicolon ||
		k == .R_Curly ||
		k == .Eof ||
		k == .Host_Stop \
	)
}

@(private = "file", require_results)
_parse_static_block :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ^ast.Static_Block {
	bump_any(p) // `.Static`
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Static_Block{span = end_span(p, start)}, .Static_Block)
	}

	// Static block context: `In | Await | New_Target | Disallow_Await_Expr`,
	// disallowing `Yield | Return | Top_Level | Decorator | Disallow_Yield_Expr`.
	prev_ctx := ctx_with(
		p,
		{.In, .Await, .New_Target, .Disallow_Await_Expr},
		{.Yield, .Return, .Top_Level, .Decorator, .Disallow_Yield_Expr},
	)
	defer ctx_restore(p, prev_ctx)

	stmts: Small_Buf(ast.Stmt, 4) = ---
	small_buf_init(&stmts)
	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		stmt := parse_statement_list_item(p, .Statement_List)
		small_buf_push(&stmts, stmt, p)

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
				small_buf_push(&stmts, make_invalid_stmt(p, end_span(p, sync_start), last_diag_idx(p)), p)
			} else {
				unexpected(p)
				break
			}
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	body := small_buf_finish(p, &stmts)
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
_parse_class_field_initializer :: proc "contextless" (p: ^Parser) -> ast.Expr {
	if !eat(p, .Eq) {
		return nil
	}
	prev_ctx := ctx_with(
		p,
		{.In, .New_Target},
		{.Yield, .Await, .Top_Level, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr},
	)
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
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name, false, true
		}
	case ^ast.Private_Ident:
		if k != nil {
			return k.name, true, true
		}
	case ^ast.String_Literal:
		if k != nil {
			return string(k.value), false, true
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
