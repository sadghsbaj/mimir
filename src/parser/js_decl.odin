#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Return true iff current `.Let` token initiates a lexical `let` declaration in stmt_ctx (Oxc/ECMA-262 parity).
@(require_results)
is_let_declaration :: proc(p: ^Parser, stmt_ctx: Statement_Context) -> bool {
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
is_using_declaration :: proc(p: ^Parser) -> bool {
	if !at(p, .Using) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	next := peek_token(p)
	if lexer.token_is_on_new_line(next) {
		return false
	}
	return is_binding_identifier(p, next.kind) || next.kind == .L_Curly
}

// Return true iff current `.Await` token initiates an `await using` declaration (2-token lookahead under one checkpoint).
@(require_results)
is_await_using_declaration :: proc(p: ^Parser) -> bool {
	if !at(p, .Await) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	cp := checkpoint(p)
	bump_any(p) // consume `await`
	ok := false
	if at(p, .Using) && !lexer.token_is_escaped(p.cur_tok) && !lexer.token_is_on_new_line(p.cur_tok) {
		next := peek_token(p)
		if !lexer.token_is_on_new_line(next) &&
			(is_binding_identifier(p, next.kind) || next.kind == .L_Curly) {
			ok = true
		}
	}
	rewind(p, cp)
	return ok
}

// Parse a `var`/`let`/`const`/`using`/`await using` statement, enforcing single-statement restrictions and ASI.
@(require_results)
parse_variable_statement :: proc(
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

	decl := parse_variable_declaration(p, kind, false)
	_ = asi(p)
	decl.span = enclose_span(end_span(p, decl.span.start), decl.span)
	return decl
}

// Parse a variable/lexical/using declaration list (`is_for` defers initializer checks for `for..in`/`for..of`).
@(require_results)
parse_variable_declaration :: proc(
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
) -> ^ast.Variable_Declaration {
	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	if kind == .Await_Using {
		bump_any(p) // `.Await`
		_ = expect(p, .Using)
	} else {
		bump_any(p) // `.Var` / `.Let` / `.Const` / `.Using`
	}

	decls: Small_Buf(^ast.Variable_Declarator, 4) = ---
	small_buf_init(&decls)
	needs_init_by_kind := kind == .Const || kind == .Using || kind == .Await_Using

	for !has_fatal_error(p) {
		d_start := cur_start(p)
		binding := parse_binding_pattern(p)

		if kind == .Using || kind == .Await_Using {
			if _, is_ident := binding.(^ast.Binding_Ident); !is_ident {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_USING_DECL,
					ast.pattern_span(binding),
					"using_destructuring_forbidden",
					expected = "identifier",
				)
			}
		}

		init: ast.Expr
		if eat(p, .Eq) {
			init = parse_assignment_expression_or_higher(p)
		} else if !is_for {
			is_destructuring := false
			#partial switch _ in binding {
			case ^ast.Object_Pattern, ^ast.Array_Pattern:
				is_destructuring = true
			}
			if needs_init_by_kind || is_destructuring {
				_ = error_at(
					p,
					diag.DIAG_P_MISSING_INITIALIZER,
					ast.pattern_span(binding),
					"missing_initializer",
					expected = "=",
				)
			}
		}

		d_span := enclose_span(end_span(p, d_start), ast.pattern_span(binding))
		if init != nil {
			d_span = enclose_span(d_span, ast.expr_span(init))
		}
		declarator := alloc_node(p, ast.Variable_Declarator{
			span    = d_span,
			kind    = kind,
			binding = binding,
			init    = init,
		}, .Variable_Declarator)
		small_buf_push(&decls, declarator, p.alloc)

		if !eat(p, .Comma) {
			break
		}
	}

	decl_slice := small_buf_finish(p, &decls)
	span := end_span(p, start)
	for d in decl_slice {
		if d != nil {
			span = enclose_span(span, d.span)
		}
	}
	return alloc_node(p, ast.Variable_Declaration{
		span         = span,
		kind         = kind,
		declarations = decl_slice,
	}, .Variable_Declaration)
}

// Parse a declaration following `export` (`var`/`let`/`const`/`function`/`async function`/`class`).
// Rejects `export using` / `export await using` and duplicate decorators before & after `export`.
@(require_results)
parse_declaration :: proc(p: ^Parser, decorators: []^ast.Decorator) -> ast.Decl {
	#partial switch cur_kind(p) {
	case .Var, .Let, .Const:
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
				"decorator_only_on_class",
				expected = "class",
			)
		}
		return parse_variable_statement(p, .Program)
	case .Using:
		if is_using_declaration(p) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_USING_DECL,
				lexer.token_span(p.cur_tok),
				"export_using_forbidden",
			)
			return parse_variable_statement(p, .Program)
		}
	case .Await:
		if is_await_using_declaration(p) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_USING_DECL,
				lexer.token_span(p.cur_tok),
				"export_await_using_forbidden",
			)
			return parse_variable_statement(p, .Program)
		}
	case .Function:
		if len(decorators) > 0 {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECORATOR,
				decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
				"decorator_only_on_class",
				expected = "class",
			)
		}
		return parse_function(p, cur_start(p), .Declaration, false)
	case .Async:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if next.kind == .Function && !lexer.token_is_on_new_line(next) {
				if len(decorators) > 0 {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_DECORATOR,
						decorators[0].span if decorators[0] != nil else lexer.token_span(p.cur_tok),
						"decorator_only_on_class",
						expected = "class",
					)
				}
				return parse_function(p, cur_start(p), .Declaration, true)
			}
		}
	case .Class:
		start := cur_start(p)
		if len(decorators) > 0 && decorators[0] != nil && decorators[0].span.start < start {
			start = decorators[0].span.start
		}
		return parse_class_declaration(p, start, decorators)
	case .At:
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
			start := cur_start(p)
			if len(used_decs) > 0 && used_decs[0] != nil && used_decs[0].span.start < start {
				start = used_decs[0].span.start
			}
			return parse_class_declaration(p, start, used_decs)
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

	unexpected(p)
	return alloc_node(p, ast.Variable_Declaration{
		span = sp.empty_at(p.prev_token_end),
	}, .Variable_Declaration)
}
