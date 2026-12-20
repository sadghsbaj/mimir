#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Return true iff current `.Let` token initiates a lexical `let` declaration in stmt_ctx (Oxc/ECMA-262 parity).
@(require_results)
is_let_declaration :: proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> bool {
	if !at(p, .Let) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	next := peek_token(p)
	// `let [` ALWAYS starts a lexical declaration per ECMA-262 `[lookahead != let []`,
	// even in single-statement contexts (where it is subsequently rejected).
	if next.kind == .L_Brack {
		return true
	}
	if stmt_ctx_is_single_statement(stmt_ctx) {
		return false
	}
	if next.kind == .L_Curly || is_binding_identifier(p, next.kind) {
		return true
	}
	if !lexer.token_is_on_new_line(next) && is_after_let(next.kind) {
		return true
	}
	return false
}

// Return true iff current `.Using` token initiates a `using` resource-management declaration.
@(require_results)
is_using_declaration :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Using) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	next := peek_token(p)
	if lexer.token_is_on_new_line(next) {
		return false
	}
	return is_binding_identifier(p, next.kind) || next.kind == .L_Curly
}

// Return true iff current `.Await` token initiates an `await using` declaration (2-token lexer-only lookahead).
@(require_results)
is_await_using_declaration :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Await) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	lex_cp := lex_checkpoint(p)
	t1 := lex_next_token(p)
	ok := false
	if t1.kind == .Using && !lexer.token_is_escaped(t1) && !lexer.token_is_on_new_line(t1) {
		t2 := lex_next_token(p)
		if !lexer.token_is_on_new_line(t2) &&
			(is_binding_identifier(p, t2.kind) || t2.kind == .L_Curly) {
			ok = true
		}
	}
	lex_rewind(p, lex_cp)
	return ok
}

// Parse a `var`/`let`/`const`/`using`/`await using` statement, enforcing single-statement restrictions and ASI.
@(require_results)
parse_variable_statement :: proc "contextless" (
	p: ^Parser,
	stmt_ctx: Statement_Context,
) -> ^ast.Variable_Declaration {
	kind := ast.Variable_Decl_Kind.Var
	#partial switch cur_kind(p) {
	case .Var:
		kind = .Var
	case .Let:
		kind = .Let
	case .Const:
		kind = .Const
	case .Using:
		kind = .Using
	case .Await:
		kind = .Await_Using
	}

	if intrinsics.unlikely(kind >= .Using || (kind != .Var && stmt_ctx_is_single_statement(stmt_ctx))) {
		_validate_variable_statement_cold(p, kind, stmt_ctx)
	}

	decl := parse_variable_declaration(p, kind, false)
	_ = asi(p)
	if intrinsics.likely(!p.oom_hit) {
		decl.span = end_span(p, decl.span.start) if intrinsics.likely(!has_any_error(p)) else enclose_span(end_span(p, decl.span.start), decl.span)
	}
	return decl
}

@(private = "file", cold)
_validate_variable_statement_cold :: #force_no_inline proc "contextless" (
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	stmt_ctx: Statement_Context,
) {
	if kind != .Var && stmt_ctx_is_single_statement(stmt_ctx) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			lexer.token_span(p.cur_tok),
			"lexical_decl_in_single_stmt",
			hint = "wrap_in_block",
		)
	}

	if kind == .Await_Using {
		if !ctx_has_await(p.ctx) {
			if ctx_has_top_level(p.ctx) && p.sf != nil && p.sf.desc.module_kind == .Unambiguous {
				mark_top_level_module_syntax(p)
			} else {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_AWAIT,
					lexer.token_span(p.cur_tok),
					"await_using_outside_async",
					hint = "mark_enclosing_function_async",
				)
			}
		} else if ctx_has_disallow_await_expr(p.ctx) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_AWAIT,
				lexer.token_span(p.cur_tok),
				"await_using_in_static_block",
			)
		}
	}

	// Per Explicit Resource Management spec, `using` is disallowed at Script top level
	// (allowed in ES Modules, CommonJS function wrapper, and any block/function scope).
	if kind == .Using && stmt_ctx == .Program && ctx_has_top_level(p.ctx) && p.sf != nil {
		if p.sf.desc.module_kind == .Script {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_USING_DECL,
				lexer.token_span(p.cur_tok),
				"using_top_level_in_script",
				hint = "wrap_in_block_or_use_module",
			)
		} else if p.sf.desc.module_kind == .Unambiguous && !p.state.has_module_syntax {
			error_on_script(p, diag.Diagnostic{
				span     = lexer.token_span(p.cur_tok),
				code     = diag.DIAG_P_INVALID_USING_DECL,
				severity = .Error,
				tag      = "using_top_level_in_script",
				hint     = "wrap_in_block_or_use_module",
			})
		}
	}
}

// Parse a variable/lexical/using declaration list (`is_for` defers initializer checks for `for..in`/`for..of`).
@(require_results)
parse_variable_declaration :: proc "contextless" (
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
	is_declare := false,
	start_override: u32 = 0,
	has_start_override := false,
) -> ^ast.Variable_Declaration {
	start := start_override if has_start_override else cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	if intrinsics.unlikely(kind == .Await_Using) {
		bump_any(p) // `.Await`
		_ = expect(p, .Using)
	} else {
		bump_any(p) // `.Var` / `.Let` / `.Const` / `.Using`
	}
	return parse_variable_declaration_after_keyword(p, kind, is_for, is_declare, start)
}

// Same as `parse_variable_declaration` after the leading keyword (`var`/`let`/`const`/`using`/`await using`) has been consumed.
@(require_results)
parse_variable_declaration_after_keyword :: proc "contextless" (
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
	is_declare: bool,
	start: u32,
) -> ^ast.Variable_Declaration {
	ts := is_ts(p)
	ambient := ts && (is_declare || ctx_has_ambient(p.ctx))
	if intrinsics.unlikely(ambient && kind >= .Using) {
		_var_using_in_ambient_error(p, start)
	}

	decl_slice: []ast.Variable_Declarator
	if intrinsics.likely(!has_fatal_error(p)) {
		// 1-declarator direct arena fast-path (~95% of const/let/var): zero Small_Buf stack copy.
		first_slice := alloc_uninit_slice_1(p, ast.Variable_Declarator)
		_parse_variable_declarator_into(p, &first_slice[0], kind, is_for, ts, ambient)
		if intrinsics.unlikely(!has_fatal_error(p) && eat(p, .Comma)) {
			decl_slice = _parse_remaining_variable_declarators(p, &first_slice[0], kind, is_for, ts, ambient)
		} else {
			decl_slice = first_slice
		}
	}

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		for &d in decl_slice {
			span = enclose_span(span, d.span)
		}
	}
	return alloc_node(p, ast.Variable_Declaration{
		span         = span,
		kind         = kind,
		declare      = is_declare,
		declarations = decl_slice,
	}, .Variable_Declaration)
}

@(private = "file")
_parse_variable_declarator_into :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Variable_Declarator,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
	ts: bool,
	ambient: bool,
) {
	// Fast path (~85% of JS/TS declarations): plain unescaped `.Ident` binding (`const x = ...;`).
	// Allocate Binding_Ident and store slot fields BEFORE bumping / parsing init to minimize live
	// callee-saved registers across `bump_any` and `parse_assignment_expression_or_higher`.
	tok := p.cur_tok
	if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok) && p.depth < p.max_depth) {
		d_start := tok.start
		bi := alloc_binding_ident(p, lexer.token_span(tok), lexer.token_raw_unchecked(&p.lex, tok))
		bump_any(p)

		slot.kind = kind
		slot.definite = false
		slot.binding = bi
		slot.type_annotation = nil

		if ts {
			k_after := cur_kind(p)
			if k_after == .Colon {
				slot.type_annotation = parse_ts_type_annotation(p)
			} else if intrinsics.unlikely(k_after == .Bang && !is_for) {
				slot.definite, slot.type_annotation = _parse_var_definite_and_type(p, bi.span, ambient, true)
			}
		}

		init: ast.Expr
		if intrinsics.likely(eat(p, .Eq)) {
			init = parse_assignment_expression_or_higher(p)
			if ts && intrinsics.unlikely(slot.definite || ambient) {
				_check_ts_var_init_errors(p, kind, slot.definite, ambient, slot.type_annotation, init)
			}
		} else if intrinsics.unlikely(!is_for && !ambient && kind >= .Const) {
			_missing_initializer_error(p, ast.pattern_span(slot.binding))
		}

		d_span := end_span(p, d_start)
		if intrinsics.unlikely(has_any_error(p)) {
			d_span = _enclose_declarator_span(d_span, slot.binding, slot.type_annotation, init)
		}
		slot.span = d_span
		slot.id = next_id(p)
		slot.init = init
		p.present_kinds += {.Variable_Declarator}
		return
	}
	_parse_variable_declarator_slow(p, slot, kind, is_for, ts, ambient)
}

@(private = "file")
_parse_variable_declarator_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Variable_Declarator,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
	ts: bool,
	ambient: bool,
) {
	d_start := cur_start(p)
	binding := parse_binding_pattern(p)

	if kind != .Var {
		if bi, ok := binding.(^ast.Binding_Ident); ok {
			if intrinsics.unlikely(bi != nil && bi.name == "let") {
				_check_lexical_let_binding(bi, p)
			}
		} else {
			_check_lexical_let_binding_pattern(p, binding)
		}
	}

	_, is_ident := binding.(^ast.Binding_Ident)
	if kind >= .Using && !is_ident {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_USING_DECL,
			ast.pattern_span(binding),
			"using_destructuring_forbidden",
			expected = "identifier",
		)
	}

	definite := false
	type_ann: ast.Ts_Type
	if ts {
		if !is_for && at(p, .Bang) {
			definite, type_ann = _parse_var_definite_and_type(p, ast.pattern_span(binding), ambient, is_ident)
		} else {
			type_ann = parse_ts_type_annotation(p)
		}
	}

	init: ast.Expr
	if eat(p, .Eq) {
		init = parse_assignment_expression_or_higher(p)
		if ts && (definite || ambient) {
			_check_ts_var_init_errors(p, kind, definite, ambient, type_ann, init)
		}
	} else if !is_for && !(ts && ambient) {
		is_destructuring := false
		#partial switch _ in binding {
		case ^ast.Object_Pattern, ^ast.Array_Pattern:
			is_destructuring = true
		}
		if kind >= .Const || is_destructuring {
			_missing_initializer_error(p, ast.pattern_span(binding))
		}
	}

	d_span := end_span(p, d_start)
	if intrinsics.unlikely(has_any_error(p)) {
		d_span = _enclose_declarator_span(d_span, binding, type_ann, init)
	}
	init_variable_declarator_slot(p, slot, d_span, kind, definite, binding, type_ann, init)
}

@(private = "file", cold)
_var_using_in_ambient_error :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) {
	_ = error_at(
		p,
		diag.DIAG_T_INVALID_AMBIENT_CONTEXT,
		end_span(p, start),
		"using_in_ambient_context",
	)
}

@(private = "file", cold, require_results)
_parse_var_definite_and_type :: #force_no_inline proc "contextless" (
	p: ^Parser,
	pat_span: sp.Span,
	ambient: bool,
	is_ident: bool,
) -> (
	definite: bool,
	type_ann: ast.Ts_Type,
) {
	bang_span := lexer.token_span(p.cur_tok)
	bump_any(p)
	definite = true
	if ambient {
		_ = error_at(p, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, bang_span, "definite_in_ambient_context")
	} else if !is_ident {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, bang_span, "definite_on_destructuring")
	}
	type_ann = parse_ts_type_annotation(p)
	if type_ann == nil {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, pat_span, "definite_requires_type_annotation")
	}
	return
}

@(private = "file", cold)
_check_ts_var_init_errors :: #force_no_inline proc "contextless" (
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	definite: bool,
	ambient: bool,
	type_ann: ast.Ts_Type,
	init: ast.Expr,
) {
	if definite {
		_ = error_at(p, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE, ast.expr_span(init), "definite_with_initializer")
	}
	if ambient && (kind != .Const || type_ann != nil) {
		_ = error_at(p, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, ast.expr_span(init), "initializer_in_ambient_context")
	}
}

@(private = "file", cold)
_missing_initializer_error :: #force_no_inline proc "contextless" (p: ^Parser, pat_span: sp.Span) {
	_ = error_at(
		p,
		diag.DIAG_P_MISSING_INITIALIZER,
		pat_span,
		"missing_initializer",
		expected = "=",
	)
}

@(private = "file", cold, require_results)
_enclose_declarator_span :: #force_no_inline proc "contextless" (
	d_span: sp.Span,
	binding: ast.Binding_Pattern,
	type_ann: ast.Ts_Type,
	init: ast.Expr,
) -> sp.Span {
	span := enclose_span(d_span, ast.pattern_span(binding))
	if type_ann != nil {
		span = enclose_span(span, ast.ts_type_span(type_ann))
	}
	if init != nil {
		span = enclose_span(span, ast.expr_span(init))
	}
	return span
}

@(private = "file", require_results)
_parse_remaining_variable_declarators :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first: ^ast.Variable_Declarator,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
	ts: bool,
	ambient: bool,
) -> []ast.Variable_Declarator {
	decls: Small_Buf(ast.Variable_Declarator, 4) = ---
	small_buf_init(&decls)
	first_slot := small_buf_push_slot(&decls, p.a)
	if intrinsics.unlikely(first_slot == nil) {
		handle_oom(p)
		return nil
	}
	first_slot^ = first^

	for !has_fatal_error(p) {
		slot := small_buf_push_slot(&decls, p.a)
		if intrinsics.unlikely(slot == nil) {
			handle_oom(p)
			break
		}
		_parse_variable_declarator_into(p, slot, kind, is_for, ts, ambient)
		if !eat(p, .Comma) {
			break
		}
	}
	return small_buf_finish(p, &decls)
}

// Parse a declaration following `export` (`var`/`let`/`const`/`function`/`async function`/`class` and TS decls).
// Rejects `export using` / `export await using` and duplicate decorators before & after `export`.
@(require_results)
parse_declaration :: proc "contextless" (p: ^Parser, decorators: []^ast.Decorator) -> ast.Decl {
	start := cur_start(p)
	if intrinsics.unlikely(len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < start) {
		start = decorators[0].span.start
	}
	if is_ts(p) {
		used_decs := decorators
		if intrinsics.unlikely(at(p, .At)) {
			used_decs, start = _parse_after_export_decorators(p, decorators, start)
		}
		prev_ctx := p.ctx
		mods: Modifiers = ---
		eat_modifiers_before_declaration_into(p, &mods)
		if intrinsics.unlikely(modifiers_contains(&mods, .Declare)) {
			p.ctx += {.Ambient}
		}
		if intrinsics.unlikely(modifiers_contains(&mods, .Async)) {
			p.ctx += {.Await}
		}
		decl := parse_declaration_with_modifiers(p, start, &mods, used_decs)
		p.ctx = prev_ctx
		return decl
	}
	empty := modifiers_empty()
	return parse_declaration_with_modifiers(p, start, &empty, decorators)
}

@(private = "file", cold, require_results)
_parse_after_export_decorators :: #force_no_inline proc "contextless" (
	p: ^Parser,
	decorators: []^ast.Decorator,
	start: u32,
) -> (
	used_decs: []^ast.Decorator,
	new_start: u32,
) {
	new_start = start
	after_decs := parse_decorators(p)
	if len(decorators) > 0 {
		err_span := after_decs[0].span if (len(after_decs) > 0 && after_decs[0] != nil) else lexer.token_span(p.cur_tok)
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECORATOR,
			err_span,
			"decorators_before_and_after_export",
			hint = "place_decorators_either_before_or_after_export",
		)
		return decorators, new_start
	}
	if len(after_decs) > 0 && after_decs[0] != nil && after_decs[0].span.start < new_start {
		new_start = after_decs[0].span.start
	}
	return after_decs, new_start
}

// Parse any JS/TS declaration given pre-parsed modifiers and decorators.
@(require_results)
parse_declaration_with_modifiers :: proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
	decorators: []^ast.Decorator,
) -> ast.Decl {
	ts := is_ts(p)
	k := cur_kind(p)

	if intrinsics.unlikely(len(decorators) > 0 && k != .Class && k != .At) {
		_decorator_only_on_class_error(p, decorators)
	}

	#partial switch k {
	case .Class:
		cls_start := start
		if intrinsics.unlikely(len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < cls_start) {
			cls_start = decorators[0].span.start
		}
		if ts {
			return parse_class_declaration_with_modifiers(p, cls_start, mods, decorators, false)
		}
		return parse_class_declaration(p, cls_start, decorators)

	case .Const:
		kw_tok := p.cur_tok
		escaped := lexer.token_is_escaped(kw_tok)
		reject_escaped_keyword(p, kw_tok)
		bump_any(p) // consume `const`
		if intrinsics.unlikely(ts && !escaped && at(p, .Enum) && !lexer.token_is_escaped(p.cur_tok)) {
			return parse_ts_enum_declaration(p, start, mods, true)
		}
		if ts {
			verify_modifiers(p, mods, {.Declare}, "invalid_variable_modifier")
		}
		decl := parse_variable_declaration_after_keyword(p, .Const, false, modifiers_contains(mods, .Declare), start)
		_ = asi(p)
		if intrinsics.likely(!p.oom_hit) {
			decl.span = end_span(p, start) if intrinsics.likely(!has_any_error(p)) else enclose_span(end_span(p, start), decl.span)
		}
		return decl

	case .Var, .Let:
		if ts {
			verify_modifiers(p, mods, {.Declare}, "invalid_variable_modifier")
		}
		var_kind := ast.Variable_Decl_Kind.Let if k == .Let else ast.Variable_Decl_Kind.Var
		decl := parse_variable_declaration(p, var_kind, false, modifiers_contains(mods, .Declare), start, true)
		_ = asi(p)
		if intrinsics.likely(!p.oom_hit) {
			decl.span = end_span(p, start) if intrinsics.likely(!has_any_error(p)) else enclose_span(end_span(p, start), decl.span)
		}
		return decl

	case .Function:
		if ts {
			verify_modifiers(p, mods, {.Declare, .Async}, "invalid_function_modifier")
			fn_kind := ast.Function_Kind.TS_Declare_Function if modifiers_contains(mods, .Declare) else ast.Function_Kind.Declaration
			return parse_function_with_modifiers(p, start, fn_kind, false, mods)
		}
		return parse_function(p, cur_start(p), .Declaration, false)

	case .Async:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if next.kind == .Function && !lexer.token_is_on_new_line(next) {
				if ts {
					modifiers_add(mods, .Async, cur_start(p))
					bump_any(p) // consume `async`
					verify_modifiers(p, mods, {.Declare, .Async}, "invalid_function_modifier")
					fn_kind := ast.Function_Kind.TS_Declare_Function if modifiers_contains(mods, .Declare) else ast.Function_Kind.Declaration
					return parse_function_with_modifiers(p, start, fn_kind, false, mods)
				}
				return parse_function(p, cur_start(p), .Declaration, true)
			}
		}

	case .Interface:
		if ts {
			return parse_ts_interface_declaration(p, start, mods)
		}

	case .Type:
		if ts {
			return parse_ts_type_alias_declaration(p, start, mods)
		}

	case .Enum:
		if ts {
			return parse_ts_enum_declaration(p, start, mods, false)
		}

	case .Module, .Namespace, .Global:
		if ts {
			return parse_ts_module_declaration(p, start, mods)
		}

	case .At:
		return _parse_declaration_at_decorator(p, mods, decorators, ts)

	case .Import:
		if ts {
			return _parse_declaration_ts_import_equals(p, start, mods)
		}

	case .Using:
		if is_using_declaration(p) {
			return _parse_declaration_using_error(p)
		}

	case .Await:
		if is_await_using_declaration(p) {
			return _parse_declaration_await_using_error(p)
		}
	}

	return _declaration_unexpected_error(p)
}

@(private = "file", cold)
_decorator_only_on_class_error :: #force_no_inline proc "contextless" (p: ^Parser, decorators: []^ast.Decorator) {
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_DECORATOR,
		decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
		"decorator_only_on_class",
		expected = "class",
	)
}

@(private = "file", cold, require_results)
_parse_declaration_at_decorator :: #force_no_inline proc "contextless" (
	p: ^Parser,
	mods: ^Modifiers,
	decorators: []^ast.Decorator,
	ts: bool,
) -> ast.Decl {
	after_decs := parse_decorators(p)
	if len(decorators) > 0 {
		err_span := after_decs[0].span if (len(after_decs) > 0 && after_decs[0] != nil) else lexer.token_span(p.cur_tok)
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECORATOR,
			err_span,
			"decorators_before_and_after_export",
			hint = "place_decorators_either_before_or_after_export",
		)
	}
	used_decs := decorators if len(decorators) > 0 else after_decs
	if at(p, .Class) {
		cls_start := cur_start(p)
		if len(used_decs) > 0 && used_decs[0] != nil && used_decs[0].span.start < cls_start {
			cls_start = used_decs[0].span.start
		}
		if ts {
			return parse_class_declaration_with_modifiers(p, cls_start, mods, used_decs, false)
		}
		return parse_class_declaration(p, cls_start, used_decs)
	}
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_DECORATOR,
		lexer.token_span(p.cur_tok),
		"decorator_only_on_class",
		expected = "class",
		found = token_display_name(p, p.cur_tok),
	)
	return alloc_node(p, ast.Variable_Declaration{
		span = sp.empty_at(p.prev_token_end),
	}, .Variable_Declaration)
}

@(private = "file", cold, require_results)
_parse_declaration_ts_import_equals :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	mods: ^Modifiers,
) -> ast.Decl {
	verify_modifiers(p, mods, {.Export}, "invalid_import_modifier")
	bump_any(p) // consume `import`
	tok := p.cur_tok
	import_kind := ast.Import_Or_Export_Kind.Value
	id := parse_binding_identifier(p)
	if tok.kind == .Type && !lexer.token_is_escaped(tok) && is_binding_identifier(p, cur_kind(p)) {
		id = parse_binding_identifier(p)
		import_kind = .Type
	}
	return parse_ts_import_equals_declaration(p, import_kind, id, start)
}

@(private = "file", cold, require_results)
_parse_declaration_using_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Decl {
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_USING_DECL,
		lexer.token_span(p.cur_tok),
		"export_using_forbidden",
	)
	return parse_variable_statement(p, .Program)
}

@(private = "file", cold, require_results)
_parse_declaration_await_using_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Decl {
	_ = error_at(
		p,
		diag.DIAG_P_INVALID_USING_DECL,
		lexer.token_span(p.cur_tok),
		"export_await_using_forbidden",
	)
	return parse_variable_statement(p, .Program)
}

@(private = "file", cold, require_results)
_declaration_unexpected_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Decl {
	unexpected(p)
	return alloc_node(p, ast.Variable_Declaration{
		span = sp.empty_at(p.prev_token_end),
	}, .Variable_Declaration)
}

@(private = "file")
_check_lexical_let_binding_pattern :: proc "contextless" (p: ^Parser, pat: ast.Binding_Pattern) {
	switch v in pat {
	case ^ast.Binding_Ident:
		if v != nil && v.name == "let" {
			_check_lexical_let_binding(v, p)
		}
	case ^ast.Object_Pattern:
		if v == nil {
			return
		}
		for &prop in v.properties {
			_check_lexical_let_binding_pattern(p, prop.value)
		}
		if v.rest != nil {
			_check_lexical_let_binding_pattern(p, v.rest.argument)
		}
	case ^ast.Array_Pattern:
		if v == nil {
			return
		}
		for el in v.elements {
			switch e in el {
			case ^ast.Elision:
			case ast.Binding_Pattern:
				_check_lexical_let_binding_pattern(p, e)
			}
		}
		if v.rest != nil {
			_check_lexical_let_binding_pattern(p, v.rest.argument)
		}
	case ^ast.Assignment_Pattern:
		if v != nil {
			_check_lexical_let_binding_pattern(p, v.left)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "file", cold)
_check_lexical_let_binding :: #force_no_inline proc "contextless" (ident: ^ast.Binding_Ident, p: ^Parser) {
	if ident == nil || ident.name != "let" {
		return
	}
	_ = error_at(
		p,
		diag.DIAG_P_UNEXPECTED_IDENTIFIER,
		ident.span,
		"let_in_lexical_declaration",
		found = "let",
	)
}
