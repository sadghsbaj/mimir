#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Expand parent span to enclose child span while ignoring SPAN_NONE sentinels.
@(require_results)
enclose_span :: #force_inline proc "contextless" (parent, child: sp.Span) -> sp.Span {
	if sp.is_none(child) {
		return parent
	}
	if sp.is_none(parent) {
		return child
	}
	return sp.from_bounds(min(parent.start, child.start), max(parent.end, child.end))
}

// Return the index of the most recently emitted diagnostic in p.bag, or 0 if empty/absent.
@(require_results)
last_diag_idx :: #force_inline proc "contextless" (p: ^Parser) -> u32 {
	if p.bag != nil && len(p.bag.items) > 0 {
		return u32(len(p.bag.items) - 1)
	}
	return 0
}

// Upgrade an Unambiguous top-level parse to ES Module semantics (enabling top-level await).
mark_top_level_module_syntax :: proc "contextless" (p: ^Parser) {
	if p.sf != nil && (p.sf.desc.module_kind == .Script || p.sf.desc.module_kind == .CommonJS) {
		return
	}
	p.state.has_module_syntax = true
	if ctx_has_top_level(p.ctx) && p.sf != nil && p.sf.desc.module_kind == .Unambiguous {
		set_await_context(p, true)
	}
}

// --- Public (package-private) Track 3 Statement Entry Points ---

@(require_results)
parse_program_body :: proc "contextless" (p: ^Parser) -> ([]^ast.Directive, []ast.Stmt) {
	return parse_directives_and_statements(p, true)
}

// Compile-time 256-byte LUT of tokens that terminate a braced statement list (`}`, EOF, Host_Stop).
@(private = "file", rodata)
_STMT_LIST_STOP_LUT := [256]bool{
	u8(lexer.Token_Kind.R_Curly)   = true,
	u8(lexer.Token_Kind.Eof)       = true,
	u8(lexer.Token_Kind.Host_Stop) = true,
}

@(require_results)
parse_directives_and_statements :: proc "contextless" (
	p: ^Parser,
	is_top_level: bool,
) -> (
	[]^ast.Directive,
	[]ast.Stmt,
) #no_bounds_check {
	if is_top_level && p.sf != nil && p.sf.desc.module_kind == .Unambiguous {
		return _parse_unambiguous_program_body(p)
	}

	// Fast exit for empty function/namespace bodies `{}`.
	if !is_top_level && at(p, .R_Curly) {
		return nil, nil
	}

	dirs: []^ast.Directive
	first_stmt: ast.Stmt
	has_first := false
	if intrinsics.unlikely(at(p, .Str)) {
		dirs, first_stmt, has_first = _parse_leading_directives(p, is_top_level)
	}

	check_ts_stmts := is_ts(p) && (p.state.in_ts_namespace_body || ctx_has_ambient(p.ctx))

	// Fast path for non-top-level function/method/arrow bodies (no directives-turned-expr, no TS ambient/namespace checks).
	if !is_top_level && !has_first && !check_ts_stmts {
		if _STMT_LIST_STOP_LUT[u8(cur_kind(p))] || intrinsics.unlikely(has_fatal_error(p)) {
			return dirs, nil
		}
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		s0 := parse_statement(p, .Statement_List)

		// 1-statement function body fast path: zero Small_Buf init/copy.
		if _STMT_LIST_STOP_LUT[u8(cur_kind(p))] && intrinsics.likely(cur_start(p) != before_start && !has_fatal_error(p)) {
			body := alloc_uninit_slice_1(p, ast.Stmt)
			body[0] = s0
			return dirs, body
		}
		return dirs, _parse_func_body_statements_multi(p, s0, before_start)
	}

	return dirs, _parse_statements_loop(p, is_top_level, check_ts_stmts, first_stmt, has_first)
}

@(private = "file", require_results)
_parse_leading_directives :: #force_no_inline proc "contextless" (
	p: ^Parser,
	is_top_level: bool,
) -> (
	dirs: []^ast.Directive,
	first_stmt: ast.Stmt,
	has_first: bool,
) {
	dir_buf: Small_Buf(^ast.Directive, 2) = ---
	small_buf_init(&dir_buf)

	for at(p, .Str) && !has_fatal_error(p) {
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		start := before_start
		prev_ctx := ctx_with(p, {.In})
		expr := parse_expr(p)
		ctx_restore(p, prev_ctx)
		_ = asi(p)

		span := enclose_span(end_span(p, start), ast.expr_span(expr))
		if str_lit, is_str := expr.(^ast.String_Literal); is_str && str_lit != nil {
			dir := alloc_node(p, ast.Directive{
				span       = span,
				expression = str_lit,
				directive  = _directive_raw_text(str_lit.raw),
			}, .Directive)
			small_buf_push(&dir_buf, dir, p)
			if intrinsics.unlikely(cur_start(p) == before_start && cur_kind(p) == before_kind) {
				break
			}
		} else {
			first_stmt = alloc_expr_stmt(p, span, expr)
			has_first = true
			break
		}
		if !is_top_level && at(p, .R_Curly) {
			break
		}
	}

	return small_buf_finish(p, &dir_buf), first_stmt, has_first
}

@(private = "file", require_results)
_parse_func_body_statements_multi :: #force_no_inline proc "contextless" (
	p: ^Parser,
	first_stmt: ast.Stmt,
	first_before_start: u32,
) -> []ast.Stmt #no_bounds_check {
	stmts: Small_Buf(ast.Stmt, 8) = ---
	small_buf_init(&stmts)
	small_buf_push(&stmts, first_stmt, p)

	// Caller already verified cur_kind(p) is NOT a stop token whenever progress was made and no
	// fatal error occurred, so the hot path enters a post-tested loop directly (eliminating the
	// redundant top-of-loop stop check on statement #2 and duplicate `small_buf_finish` expansion).
	enter_loop := true
	if intrinsics.unlikely(cur_start(p) == first_before_start) {
		enter_loop = !_handle_no_progress_slow(p, first_before_start, true, &stmts) &&
			!_STMT_LIST_STOP_LUT[u8(cur_kind(p))] &&
			!has_fatal_error(p)
	} else if intrinsics.unlikely(has_fatal_error(p)) {
		enter_loop = false
	}

	if enter_loop {
		for {
			state_clear_parenthesized_targets_from(&p.state, 0)
			before_start := cur_start(p)

			stmt := parse_statement(p, .Statement_List)
			small_buf_push(&stmts, stmt, p)

			if intrinsics.unlikely(cur_start(p) == before_start) {
				if _handle_no_progress_slow(p, before_start, true, &stmts) {
					break
				}
			}
			if _STMT_LIST_STOP_LUT[u8(cur_kind(p))] || intrinsics.unlikely(has_fatal_error(p)) {
				break
			}
		}
	}

	return small_buf_finish(p, &stmts)
}

@(private = "file", require_results)
_parse_statements_loop :: #force_no_inline proc "contextless" (
	p: ^Parser,
	is_top_level: bool,
	check_ts_stmts: bool,
	first_stmt: ast.Stmt,
	has_first: bool,
) -> []ast.Stmt {
	stmts: Small_Buf(ast.Stmt, 8) = ---
	small_buf_init(&stmts)
	if is_top_level && len(p.lex.bytes) > 0 {
		init_cap := max(32, len(p.lex.bytes) / 256)
		if raw, err := arena.alloc_bytes_raw(
			p.a,
			uint(init_cap) * size_of(ast.Stmt),
			align_of(ast.Stmt),
		); err == nil && raw != nil {
			stmts.overflow_ptr = ([^]ast.Stmt)(raw)
			stmts.overflow_cap = init_cap
		}
	}
	if has_first {
		small_buf_push(&stmts, first_stmt, p)
	}
	stmt_ctx := Statement_Context.Program if is_top_level else Statement_Context.Statement_List

	for !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if !is_top_level && at(p, .R_Curly) {
			break
		}
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)

		stmt := parse_statement(p, stmt_ctx)
		if intrinsics.unlikely(check_ts_stmts) {
			if p.state.in_ts_namespace_body {
				check_namespace_body_statement(p, stmt)
			}
			if ctx_has_ambient(p.ctx) {
				check_ambient_statement(p, stmt)
			}
		}
		small_buf_push(&stmts, stmt, p)

		if intrinsics.unlikely(cur_start(p) == before_start) {
			if _handle_no_progress_slow(p, before_start, !is_top_level, &stmts) {
				break
			}
		}
	}

	return small_buf_finish(p, &stmts)
}

@(private = "file", require_results)
_parse_unambiguous_program_body :: #force_no_inline proc "contextless" (
	p: ^Parser,
) -> (
	[]^ast.Directive,
	[]ast.Stmt,
) {
	dirs: Small_Buf(^ast.Directive, 2) = ---
	small_buf_init(&dirs)
	stmts: Small_Buf(ast.Stmt, 8) = ---
	small_buf_init(&stmts)
	track_await_reparse := true
	expecting_directives := true

	for !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		have_cp := false
		stmt_cp: Statement_Checkpoint
		if track_await_reparse {
			if p.state.has_module_syntax {
				track_await_reparse = false
				set_await_context(p, true)
				if len(p.state.statement_checkpoints) > 0 {
					break
				}
			} else {
				p.state.encountered_await_identifier = false
				stmt_cp = statement_checkpoint(p, small_buf_len(&stmts))
				have_cp = true
			}
		}

		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		if expecting_directives && at(p, .Str) {
			start := cur_start(p)
			prev_ctx := ctx_with(p, {.In})
			expr := parse_expr(p)
			ctx_restore(p, prev_ctx)
			_ = asi(p)

			span := enclose_span(end_span(p, start), ast.expr_span(expr))
			if str_lit, is_str := expr.(^ast.String_Literal); is_str && str_lit != nil {
				dir := alloc_node(p, ast.Directive{
					span       = span,
					expression = str_lit,
					directive  = _directive_raw_text(str_lit.raw),
				}, .Directive)
				small_buf_push(&dirs, dir, p)
			} else {
				expecting_directives = false
				expr_stmt := alloc_expr_stmt(p, span, expr)
				if have_cp {
					stmt_cp.has_await_identifier = p.state.encountered_await_identifier
					if stmt_cp.has_await_identifier || len(p.state.statement_checkpoints) > 0 {
						push_statement_checkpoint(p, stmt_cp)
					}
				}
				small_buf_push(&stmts, ast.Stmt(expr_stmt), p)
			}
		} else {
			expecting_directives = false
			stmt := parse_statement(p, .Program)
			defer_ambient := false
			if have_cp {
				stmt_cp.has_await_identifier = p.state.encountered_await_identifier
				if stmt_cp.has_await_identifier || len(p.state.statement_checkpoints) > 0 {
					push_statement_checkpoint(p, stmt_cp)
					defer_ambient = true
				}
			}
			if is_ts(p) {
				if p.state.in_ts_namespace_body {
					check_namespace_body_statement(p, stmt)
				}
				if ctx_has_ambient(p.ctx) && !defer_ambient {
					check_ambient_statement(p, stmt)
				}
			}
			small_buf_push(&stmts, stmt, p)
		}

		if check_no_progress(p, before_start, before_kind, before_diag_len, false, &stmts) {
			break
		}
	}

	if len(p.state.statement_checkpoints) > 0 {
		finish_top_level_statements(p, &stmts)
	}

	return small_buf_finish(p, &dirs), small_buf_finish(p, &stmts)
}

@(require_results)
parse_statement_list_item :: #force_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	return parse_statement(p, stmt_ctx)
}

@(private = "file", require_results)
_parse_const_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	start := cur_start(p)
	kw_tok := p.cur_tok
	escaped := lexer.token_is_escaped(kw_tok)
	reject_escaped_keyword(p, kw_tok)
	bump_any(p) // consume `const`
	if is_ts(p) && !escaped && at(p, .Enum) && !lexer.token_is_escaped(p.cur_tok) {
		empty := modifiers_empty()
		decl := parse_ts_enum_declaration(p, start, &empty, true)
		if stmt_ctx_is_single_statement(stmt_ctx) {
			_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
		}
		return decl
	}
	if intrinsics.unlikely(stmt_ctx_is_single_statement(stmt_ctx)) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			lexer.token_span(kw_tok),
			"lexical_decl_in_single_stmt",
			hint = "wrap_in_block",
		)
	}
	decl := parse_variable_declaration_after_keyword(p, .Const, false, false, start)
	_ = asi(p)
	if !p.oom_hit {
		decl.span = enclose_span(end_span(p, decl.span.start), decl.span)
	}
	return decl
}

@(private = "file", require_results)
_parse_async_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	if !lexer.token_is_escaped(p.cur_tok) {
		next := peek_token(p)
		if next.kind == .Function && !lexer.token_is_on_new_line(next) {
			return _parse_function_declaration_stmt(p, stmt_ctx, true)
		}
	}
	return _parse_expression_or_labeled_statement(p, stmt_ctx)
}

@(private = "file", require_results)
_parse_class_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	start := cur_start(p)
	if intrinsics.unlikely(stmt_ctx_is_single_statement(stmt_ctx)) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			lexer.token_span(p.cur_tok),
			"class_in_single_stmt",
			hint = "wrap_in_block",
		)
	}
	return parse_class_declaration(p, start, nil)
}

@(private = "file", require_results)
_parse_decorated_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	start := cur_start(p)
	decorators := parse_decorators(p)
	if at(p, .Export) {
		if stmt_ctx != .Program {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECL_CONTEXT,
				lexer.token_span(p.cur_tok),
				"export_outside_top_level",
			)
		}
		return parse_export_declaration(p, decorators)
	}
	if at(p, .Class) {
		if stmt_ctx_is_single_statement(stmt_ctx) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECL_CONTEXT,
				lexer.token_span(p.cur_tok),
				"class_in_single_stmt",
				hint = "wrap_in_block",
			)
		}
		return parse_class_declaration(p, start, decorators)
	}
	if is_ts(p) && (at(p, .Abstract) || at(p, .Declare)) && at_start_of_ts_declaration(p) {
		return parse_ts_declaration_statement(p, start, stmt_ctx, decorators)
	}
	diag_idx := error_at(
		p,
		diag.DIAG_P_INVALID_DECORATOR,
		lexer.token_span(p.cur_tok),
		"invalid_decorator_target",
		expected = "class or export",
		found = token_display_name(p, p.cur_tok),
	)
	return make_invalid_stmt(p, end_span(p, start), diag_idx)
}

@(private = "file", require_results)
_parse_import_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	next := peek_token(p)
	if next.kind == .Dot || next.kind == .L_Paren {
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	}
	if stmt_ctx != .Program && !(is_ts(p) && (ctx_has_ambient(p.ctx) || p.state.in_ts_namespace_body)) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			lexer.token_span(p.cur_tok),
			"import_outside_top_level",
		)
	}
	return parse_import_declaration(p)
}

@(private = "file", require_results)
_parse_export_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	if stmt_ctx != .Program && !(is_ts(p) && (ctx_has_ambient(p.ctx) || p.state.in_ts_namespace_body)) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECL_CONTEXT,
			lexer.token_span(p.cur_tok),
			"export_outside_top_level",
		)
	}
	return parse_export_declaration(p, nil)
}

@(private = "file", require_results)
_parse_ts_keyword_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	if !is_ts(p) {
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	}
	#partial switch cur_kind(p) {
	case .Interface:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if !lexer.token_is_on_new_line(next) && is_binding_identifier(p, next.kind) {
				empty := modifiers_empty()
				decl := parse_ts_interface_declaration(p, cur_start(p), &empty)
				if stmt_ctx_is_single_statement(stmt_ctx) {
					_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
				}
				return decl
			}
		}
	case .Type:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if !lexer.token_is_on_new_line(next) && is_binding_identifier(p, next.kind) {
				empty := modifiers_empty()
				decl := parse_ts_type_alias_declaration(p, cur_start(p), &empty)
				if stmt_ctx_is_single_statement(stmt_ctx) {
					_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
				}
				return decl
			}
		}
	case .Enum:
		if !lexer.token_is_escaped(p.cur_tok) {
			empty := modifiers_empty()
			decl := parse_ts_enum_declaration(p, cur_start(p), &empty, false)
			if stmt_ctx_is_single_statement(stmt_ctx) {
				_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
			}
			return decl
		}
	case .Namespace, .Module:
		if !lexer.token_is_escaped(p.cur_tok) {
			next := peek_token(p)
			if !lexer.token_is_on_new_line(next) && (is_binding_identifier(p, next.kind) || (cur_kind(p) == .Module && next.kind == .Str)) {
				empty := modifiers_empty()
				decl := parse_ts_module_declaration(p, cur_start(p), &empty)
				if stmt_ctx_is_single_statement(stmt_ctx) {
					_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
				}
				return decl
			}
		}
	case .Global:
		if !lexer.token_is_escaped(p.cur_tok) && peek_token(p).kind == .L_Curly {
			empty := modifiers_empty()
			decl := parse_ts_module_declaration(p, cur_start(p), &empty)
			if stmt_ctx_is_single_statement(stmt_ctx) {
				_ = error_at(p, diag.DIAG_P_INVALID_DECL_CONTEXT, decl.span, "ts_declaration_in_single_stmt", hint = "wrap_in_block")
			}
			return decl
		}
	case .Declare, .Abstract:
		if at_start_of_ts_declaration(p) {
			return parse_ts_declaration_statement(p, cur_start(p), stmt_ctx, nil)
		}
	}
	return _parse_expression_or_labeled_statement(p, stmt_ctx)
}

@(private = "file")
_Stmt_Dispatch :: enum u8 {
	Expr_Or_Labeled = 0,
	Const           = 1,
	Return          = 2,
	If              = 3,
	L_Curly         = 4,
	Let             = 5,
	For             = 6,
	Var             = 7,
	Semicolon       = 8,
	Export          = 9,
	Import          = 10,
	Function        = 11,
	Async           = 12,
	Class           = 13,
	Throw           = 14,
	Try             = 15,
	Switch          = 16,
	While           = 17,
	Break           = 18,
	Continue        = 19,
	Do              = 20,
	At              = 21,
	Using           = 22,
	Await           = 23,
	Ts_Keyword      = 24,
	With            = 25,
	Debugger        = 26,
}

@(private = "file", rodata)
_STMT_DISPATCH_LUT := [256]_Stmt_Dispatch{
	u8(lexer.Token_Kind.Const)     = .Const,
	u8(lexer.Token_Kind.Return)    = .Return,
	u8(lexer.Token_Kind.If)        = .If,
	u8(lexer.Token_Kind.L_Curly)   = .L_Curly,
	u8(lexer.Token_Kind.Let)       = .Let,
	u8(lexer.Token_Kind.For)       = .For,
	u8(lexer.Token_Kind.Var)       = .Var,
	u8(lexer.Token_Kind.Semicolon) = .Semicolon,
	u8(lexer.Token_Kind.Export)    = .Export,
	u8(lexer.Token_Kind.Import)    = .Import,
	u8(lexer.Token_Kind.Function)  = .Function,
	u8(lexer.Token_Kind.Async)     = .Async,
	u8(lexer.Token_Kind.Class)     = .Class,
	u8(lexer.Token_Kind.Throw)     = .Throw,
	u8(lexer.Token_Kind.Try)       = .Try,
	u8(lexer.Token_Kind.Switch)    = .Switch,
	u8(lexer.Token_Kind.While)     = .While,
	u8(lexer.Token_Kind.Break)     = .Break,
	u8(lexer.Token_Kind.Continue)  = .Continue,
	u8(lexer.Token_Kind.Do)        = .Do,
	u8(lexer.Token_Kind.At)        = .At,
	u8(lexer.Token_Kind.Using)     = .Using,
	u8(lexer.Token_Kind.Await)     = .Await,
	u8(lexer.Token_Kind.Interface) = .Ts_Keyword,
	u8(lexer.Token_Kind.Type)      = .Ts_Keyword,
	u8(lexer.Token_Kind.Enum)      = .Ts_Keyword,
	u8(lexer.Token_Kind.Namespace) = .Ts_Keyword,
	u8(lexer.Token_Kind.Module)    = .Ts_Keyword,
	u8(lexer.Token_Kind.Global)    = .Ts_Keyword,
	u8(lexer.Token_Kind.Declare)   = .Ts_Keyword,
	u8(lexer.Token_Kind.Abstract)  = .Ts_Keyword,
	u8(lexer.Token_Kind.With)      = .With,
	u8(lexer.Token_Kind.Debugger)  = .Debugger,
}

@(require_results)
parse_statement :: #force_no_inline proc "contextless" (p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt #no_bounds_check {
	d := _STMT_DISPATCH_LUT[u8(cur_kind(p))]
	if d == .Expr_Or_Labeled {
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	}
	switch d {
	case .Expr_Or_Labeled:
		unreachable()
	case .Const:
		return _parse_const_statement(p, stmt_ctx)
	case .Return:
		return _parse_return_statement(p)
	case .If:
		return _parse_if_statement(p)
	case .L_Curly:
		return parse_block_statement(p)
	case .Let:
		if is_let_declaration(p, stmt_ctx) {
			return parse_variable_statement(p, stmt_ctx)
		}
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	case .For:
		return _parse_for_statement(p)
	case .Var:
		return parse_variable_statement(p, stmt_ctx)
	case .Semicolon:
		node := alloc_node(p, ast.Empty_Stmt{span = lexer.token_span(p.cur_tok)}, .Empty_Stmt)
		bump_any(p)
		return node
	case .Export:
		return _parse_export_statement(p, stmt_ctx)
	case .Import:
		return _parse_import_statement(p, stmt_ctx)
	case .Function:
		return _parse_function_declaration_stmt(p, stmt_ctx, false)
	case .Async:
		return _parse_async_statement(p, stmt_ctx)
	case .Class:
		return _parse_class_statement(p, stmt_ctx)
	case .Throw:
		return _parse_throw_statement(p)
	case .Try:
		return _parse_try_statement(p)
	case .Switch:
		return _parse_switch_statement(p)
	case .While:
		return _parse_while_statement(p)
	case .Break:
		return _parse_break_statement(p)
	case .Continue:
		return _parse_continue_statement(p)
	case .Do:
		return _parse_do_while_statement(p)
	case .At:
		return _parse_decorated_statement(p, stmt_ctx)
	case .Using:
		if is_using_declaration(p) {
			return parse_variable_statement(p, stmt_ctx)
		}
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	case .Await:
		if is_await_using_declaration(p) {
			return parse_variable_statement(p, stmt_ctx)
		}
		return _parse_expression_or_labeled_statement(p, stmt_ctx)
	case .Ts_Keyword:
		return _parse_ts_keyword_statement(p, stmt_ctx)
	case .With:
		return _parse_with_statement(p)
	case .Debugger:
		return _parse_debugger_statement(p)
	}
	unreachable()
}

@(require_results)
parse_block_statement :: proc "contextless" (p: ^Parser) -> ^ast.Block_Stmt #no_bounds_check {
	if !enter_depth(p) {
		return alloc_node(p, ast.Block_Stmt{span = sp.empty_at(p.prev_token_end)}, .Block_Stmt)
	}
	defer exit_depth(p)

	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Block_Stmt{span = end_span(p, start)}, .Block_Stmt)
	}

	// 0-statement block fast path: `{}` with zero ctx touch and zero Small_Buf.
	if at(p, .R_Curly) {
		bump_any(p)
		return alloc_node(p, ast.Block_Stmt{span = end_span(p, start)}, .Block_Stmt)
	}

	if intrinsics.unlikely(_STMT_LIST_STOP_LUT[u8(cur_kind(p))] || has_fatal_error(p)) {
		_ = expect_closing(p, .R_Curly, open_span)
		return alloc_node(p, ast.Block_Stmt{span = end_span(p, start)}, .Block_Stmt)
	}

	prev_ctx := ctx_with(p, {}, {.Top_Level})

	state_clear_parenthesized_targets_from(&p.state, 0)
	before_start := cur_start(p)
	first_stmt := parse_statement(p, .Statement_List)

	// 1-statement block fast path: `{ stmt; }` with zero Small_Buf init/copy.
	if at(p, .R_Curly) && intrinsics.likely(cur_start(p) != before_start && !has_fatal_error(p)) {
		ctx_restore(p, prev_ctx)
		bump_any(p)
		body := alloc_uninit_slice_1(p, ast.Stmt)
		body[0] = first_stmt
		span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = _enclose_stmt_slice(span, body)
		}
		return alloc_node(p, ast.Block_Stmt{
			span = span,
			body = body,
		}, .Block_Stmt)
	}

	return _finish_block_statement_multi(p, start, open_span, prev_ctx, first_stmt, before_start)
}

@(private = "file", require_results)
_finish_block_statement_multi :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	prev_ctx: Context,
	first_stmt: ast.Stmt,
	first_before_start: u32,
) -> ^ast.Block_Stmt #no_bounds_check {
	defer ctx_restore(p, prev_ctx)

	stmts: Small_Buf(ast.Stmt, 8) = ---
	small_buf_init(&stmts)
	small_buf_push(&stmts, first_stmt, p)

	enter_loop := true
	if intrinsics.unlikely(cur_start(p) == first_before_start) {
		enter_loop = !_handle_no_progress_slow(p, first_before_start, true, &stmts) &&
			!_STMT_LIST_STOP_LUT[u8(cur_kind(p))] &&
			!has_fatal_error(p)
	} else if intrinsics.unlikely(_STMT_LIST_STOP_LUT[u8(cur_kind(p))] || has_fatal_error(p)) {
		enter_loop = false
	}

	if enter_loop {
		for {
			state_clear_parenthesized_targets_from(&p.state, 0)
			before_start := cur_start(p)

			stmt := parse_statement(p, .Statement_List)
			small_buf_push(&stmts, stmt, p)

			if intrinsics.unlikely(cur_start(p) == before_start) {
				if _handle_no_progress_slow(p, before_start, true, &stmts) {
					break
				}
			}
			if _STMT_LIST_STOP_LUT[u8(cur_kind(p))] || intrinsics.unlikely(has_fatal_error(p)) {
				break
			}
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	body := small_buf_finish(p, &stmts)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = _enclose_stmt_slice(span, body)
	}
	return alloc_node(p, ast.Block_Stmt{
		span = span,
		body = body,
	}, .Block_Stmt)
}

// --- Internal Statement Parsers ---

@(private = "file", cold, require_results)
_finish_labeled_statement :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	ident: ^ast.Ident_Ref,
) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	bump_any(p) // consume `:`
	label := alloc_node(p, ast.Label_Ident{
		span = ident.span,
		name = ident.name,
	}, .Label_Ident)
	body := parse_statement(p, .Label)
	span := enclose_span(enclose_span(end_span(p, start), label.span), ast.stmt_span(body))
	return alloc_node(p, ast.Labeled_Stmt{
		span  = span,
		label = label,
		body  = body,
	}, .Labeled_Stmt)
}

@(private = "file", require_results)
_parse_expression_or_labeled_statement :: #force_no_inline proc "contextless" (
	p: ^Parser,
	stmt_ctx: Statement_Context,
) -> ast.Stmt {
	_ = stmt_ctx
	start := cur_start(p)
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	expr := parse_assignment_expression_or_higher(p)
	if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
		expr = parse_sequence_expr_rest(p, start, expr)
	}
	ctx_restore(p, prev_ctx)

	// Zero-lookahead labeled statement: bare Ident_Ref starting at `start` followed by `:`.
	// Check `at(p, .Colon)` first so 99.9% of expression statements skip the union check.
	if intrinsics.unlikely(at(p, .Colon)) {
		if ident, ok := expr.(^ast.Ident_Ref); ok && ident != nil && ident.span.start == start {
			return _finish_labeled_statement(p, start, ident)
		}
	}

	_ = asi(p)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ast.expr_span(expr))
	}
	return alloc_expr_stmt(p, span, expr)
}

@(private = "file", require_results)
_parse_function_declaration_stmt :: #force_no_inline proc "contextless" (
	p: ^Parser,
	stmt_ctx: Statement_Context,
	is_async: bool,
) -> ^ast.Function_Node {
	start := cur_start(p)
	if stmt_ctx_is_single_statement(stmt_ctx) {
		if is_async {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECL_CONTEXT,
				lexer.token_span(p.cur_tok),
				"async_function_in_single_stmt",
				hint = "wrap_in_block",
			)
		} else if peek_token(p).kind == .Star {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECL_CONTEXT,
				lexer.token_span(p.cur_tok),
				"generator_in_single_stmt",
				hint = "wrap_in_block",
			)
		} else if stmt_ctx != .If && stmt_ctx != .Label {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DECL_CONTEXT,
				lexer.token_span(p.cur_tok),
				"function_in_single_stmt",
				hint = "wrap_in_block",
			)
		}
	}
	return parse_function(p, start, .Declaration, is_async)
}

@(private = "file", require_results)
_parse_if_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.If`
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	test_start := cur_start(p)
	test := parse_assignment_expression_or_higher(p)
	if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
		test = parse_sequence_expr_rest(p, test_start, test)
	}
	ctx_restore(p, prev_ctx)

	_ = expect_closing(p, .R_Paren, open_span)
	consequent := parse_statement(p, .If)

	alternate: ast.Stmt
	if eat(p, .Else) {
		alternate = parse_statement(p, .If)
	}

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(enclose_span(span, ast.expr_span(test)), ast.stmt_span(consequent))
		if alternate != nil {
			span = enclose_span(span, ast.stmt_span(alternate))
		}
	}
	return alloc_node(p, ast.If_Stmt{
		span       = span,
		test       = test,
		consequent = consequent,
		alternate  = alternate,
	}, .If_Stmt)
}

@(private = "file", require_results)
_parse_do_while_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Do`
	body := parse_statement(p, .Do)
	_ = expect(p, .While)

	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	test_start := cur_start(p)
	test := parse_assignment_expression_or_higher(p)
	if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
		test = parse_sequence_expr_rest(p, test_start, test)
	}
	ctx_restore(p, prev_ctx)

	_ = expect_closing(p, .R_Paren, open_span)
	// ES2015+ always allows ASI immediately after `do ... while (...)` even on the same line.
	_ = eat(p, .Semicolon)

	span := enclose_span(enclose_span(end_span(p, start), ast.stmt_span(body)), ast.expr_span(test))
	return alloc_node(p, ast.Do_While_Stmt{
		span = span,
		body = body,
		test = test,
	}, .Do_While_Stmt)
}

@(private = "file", require_results)
_parse_while_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.While`
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	test_start := cur_start(p)
	test := parse_assignment_expression_or_higher(p)
	if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
		test = parse_sequence_expr_rest(p, test_start, test)
	}
	ctx_restore(p, prev_ctx)

	_ = expect_closing(p, .R_Paren, open_span)
	body := parse_statement(p, .While)

	span := enclose_span(enclose_span(end_span(p, start), ast.expr_span(test)), ast.stmt_span(body))
	return alloc_node(p, ast.While_Stmt{
		span = span,
		test = test,
		body = body,
	}, .While_Stmt)
}

@(private = "file", require_results)
_parse_for_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.For`

	is_await := false
	await_span := sp.SPAN_NONE
	if at(p, .Await) {
		await_span = lexer.token_span(p.cur_tok)
		if lexer.token_is_escaped(p.cur_tok) {
			_ = error_at(p, diag.DIAG_P_ESCAPED_KEYWORD, await_span, "escaped_await_keyword")
		}
		if !ctx_has_await(p.ctx) {
			if ctx_has_top_level(p.ctx) && p.sf != nil && p.sf.desc.module_kind == .Unambiguous {
				mark_top_level_module_syntax(p)
			} else {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_AWAIT,
					await_span,
					"for_await_outside_async",
					hint = "mark_enclosing_function_async",
				)
			}
		} else if ctx_has_disallow_await_expr(p.ctx) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_AWAIT,
				await_span,
				"for_await_in_static_block",
			)
		}
		is_await = true
		bump_any(p)
	}

	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	// Empty init: `for (; test; update) body`
	if at(p, .Semicolon) {
		if is_await {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_FOR_HEAD,
				await_span,
				"for_await_requires_of",
				expected = "of",
			)
		}
		return _finish_for_c_style(p, start, open_span, nil)
	}

	// Check whether the init clause begins a variable/lexical/using declaration.
	decl_kind: ast.Variable_Decl_Kind
	is_decl := false
	#partial switch cur_kind(p) {
	case .Var:
		decl_kind = .Var
		is_decl = true
	case .Const:
		decl_kind = .Const
		is_decl = true
	case .Let:
		if !lexer.token_is_escaped(p.cur_tok) && is_after_let(peek_token(p).kind) {
			decl_kind = .Let
			is_decl = true
		}
	case .Using:
		if _is_for_using_declaration(p) {
			decl_kind = .Using
			is_decl = true
		}
	case .Await:
		if is_await_using_declaration(p) {
			if !ctx_has_await(p.ctx) {
				if ctx_has_top_level(p.ctx) && p.sf != nil && p.sf.desc.module_kind == .Unambiguous {
					mark_top_level_module_syntax(p)
				} else {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_AWAIT,
						lexer.token_span(p.cur_tok),
						"await_using_outside_async",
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
			decl_kind = .Await_Using
			is_decl = true
		}
	}

	if is_decl {
		prev_no_in := ctx_with(p, {}, {.In})
		decl := parse_variable_declaration(p, decl_kind, true)
		ctx_restore(p, prev_no_in)

		if eat(p, .In) {
			if is_await {
				_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, await_span, "for_await_in")
			}
			if decl_kind == .Using || decl_kind == .Await_Using {
				_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, decl.span, "using_in_for_in")
			}
			if len(decl.declarations) > 1 {
				_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, decl.span, "for_in_multiple_declarators")
			}
			if len(decl.declarations) >= 1 && decl.declarations[0].init != nil {
				_, is_ident := decl.declarations[0].binding.(^ast.Binding_Ident)
				if decl_kind != .Var || !is_ident {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_FOR_HEAD,
						ast.expr_span(decl.declarations[0].init),
						"for_in_initializer",
					)
				}
			}
			prev_in := ctx_with(p, {.In})
			right := parse_expr(p)
			ctx_restore(p, prev_in)
			_ = expect_closing(p, .R_Paren, open_span)
			body := parse_statement(p, .For)
			span := enclose_span(
				enclose_span(enclose_span(end_span(p, start), decl.span), ast.expr_span(right)),
				ast.stmt_span(body),
			)
			return alloc_node(p, ast.For_In_Stmt{
				span  = span,
				left  = decl,
				right = right,
				body  = body,
			}, .For_In_Stmt)
		}

		if eat(p, .Of) {
			if decl_kind == .Using && len(decl.declarations) == 1 {
				if bi, is_bi := decl.declarations[0].binding.(^ast.Binding_Ident); is_bi && bi != nil && bi.name == "of" {
					_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, bi.span, "for_of_using_of_binding")
				}
			}
			if len(decl.declarations) > 1 {
				_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, decl.span, "for_of_multiple_declarators")
			}
			for &d in decl.declarations {
				if d.init != nil {
					_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, ast.expr_span(d.init), "for_of_initializer")
				}
			}
			prev_in := ctx_with(p, {.In})
			right := parse_assignment_expression_or_higher(p)
			ctx_restore(p, prev_in)
			_ = expect_closing(p, .R_Paren, open_span)
			body := parse_statement(p, .For)
			span := enclose_span(
				enclose_span(enclose_span(end_span(p, start), decl.span), ast.expr_span(right)),
				ast.stmt_span(body),
			)
			return alloc_node(p, ast.For_Of_Stmt{
				span  = span,
				left  = decl,
				right = right,
				body  = body,
				await = is_await,
			}, .For_Of_Stmt)
		}

		if is_await {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_FOR_HEAD,
				await_span,
				"for_await_requires_of",
				expected = "of",
			)
		}
		_validate_for_c_style_decl(p, decl)
		return _finish_for_c_style(p, start, open_span, decl)
	}

	// Expression init: track leading `let`, `async`, and `(` for `for..in`/`for..of` checks.
	init_start := cur_start(p)
	init_is_let := at(p, .Let) && !lexer.token_is_escaped(p.cur_tok)
	init_is_async := at(p, .Async) && !lexer.token_is_escaped(p.cur_tok)
	init_is_paren := at(p, .L_Paren)

	prev_no_in := ctx_with(p, {}, {.In})
	init_expr := parse_expr(p)
	ctx_restore(p, prev_no_in)

	if eat(p, .In) {
		if is_await {
			_ = error_at(p, diag.DIAG_P_INVALID_FOR_HEAD, await_span, "for_await_in")
		}
		target := _for_expr_to_assign_target(p, init_expr, init_is_paren)
		prev_in := ctx_with(p, {.In})
		right := parse_expr(p)
		ctx_restore(p, prev_in)
		_ = expect_closing(p, .R_Paren, open_span)
		body := parse_statement(p, .For)
		span := enclose_span(
			enclose_span(enclose_span(end_span(p, start), ast.assign_target_span(target)), ast.expr_span(right)),
			ast.stmt_span(body),
		)
		return alloc_node(p, ast.For_In_Stmt{
			span  = span,
			left  = target,
			right = right,
			body  = body,
		}, .For_In_Stmt)
	}

	if eat(p, .Of) {
		if init_is_let {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_FOR_HEAD,
				ast.expr_span(init_expr),
				"for_of_let_lhs",
			)
		} else if !is_await && init_is_async {
			if ident, ok := init_expr.(^ast.Ident_Ref); ok && ident != nil && ident.span.start == init_start {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_FOR_HEAD,
					ident.span,
					"for_of_async_lhs",
				)
			}
		}
		target := _for_expr_to_assign_target(p, init_expr, init_is_paren)
		prev_in := ctx_with(p, {.In})
		right := parse_assignment_expression_or_higher(p)
		ctx_restore(p, prev_in)
		_ = expect_closing(p, .R_Paren, open_span)
		body := parse_statement(p, .For)
		span := enclose_span(
			enclose_span(enclose_span(end_span(p, start), ast.assign_target_span(target)), ast.expr_span(right)),
			ast.stmt_span(body),
		)
		return alloc_node(p, ast.For_Of_Stmt{
			span  = span,
			left  = target,
			right = right,
			body  = body,
			await = is_await,
		}, .For_Of_Stmt)
	}

	if is_await {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_FOR_HEAD,
			await_span,
			"for_await_requires_of",
			expected = "of",
		)
	}
	return _finish_for_c_style(p, start, open_span, init_expr)
}

@(private = "file", require_results)
_finish_for_c_style :: proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	init: ast.For_Init,
) -> ^ast.For_Stmt {
	_ = expect(p, .Semicolon)

	test: ast.Expr
	if !at(p, .Semicolon) && !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		prev := ctx_with(p, {.In})
		test = parse_expr(p)
		ctx_restore(p, prev)
	}
	_ = expect(p, .Semicolon)

	update: ast.Expr
	if !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		prev := ctx_with(p, {.In})
		update = parse_expr(p)
		ctx_restore(p, prev)
	}
	_ = expect_closing(p, .R_Paren, open_span)

	body := parse_statement(p, .For)
	span := enclose_span(end_span(p, start), ast.stmt_span(body))
	if init != nil {
		span = enclose_span(span, ast.for_init_span(init))
	}
	if test != nil {
		span = enclose_span(span, ast.expr_span(test))
	}
	if update != nil {
		span = enclose_span(span, ast.expr_span(update))
	}
	return alloc_node(p, ast.For_Stmt{
		span   = span,
		init   = init,
		test   = test,
		update = update,
		body   = body,
	}, .For_Stmt)
}

@(private = "file", require_results)
_is_for_using_declaration :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Using) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	lex_cp := lex_checkpoint(p)
	t1 := lex_next_token(p)
	ok := false
	if !lexer.token_is_on_new_line(t1) &&
		(is_binding_identifier(p, t1.kind) || t1.kind == .L_Curly) {
		if t1.kind == .Of {
			t2 := lex_next_token(p)
			// `for (using of of xs)` and `for (using of = 1;;)` are `using` decls;
			// `for (using of xs)` is an identifier `using` in a `for..of` loop.
			ok = t2.kind == .Of || t2.kind == .Eq
		} else {
			ok = true
		}
	}
	lex_rewind(p, lex_cp)
	return ok
}

@(private = "file")
_validate_for_c_style_decl :: proc "contextless" (p: ^Parser, decl: ^ast.Variable_Declaration) {
	if decl == nil {
		return
	}
	needs_by_kind := decl.kind == .Const || decl.kind == .Using || decl.kind == .Await_Using
	for &d in decl.declarations {
		if d.init != nil {
			continue
		}
		is_destructuring := false
		#partial switch _ in d.binding {
		case ^ast.Object_Pattern, ^ast.Array_Pattern:
			is_destructuring = true
		}
		if needs_by_kind || is_destructuring {
			_ = error_at(
				p,
				diag.DIAG_P_MISSING_INITIALIZER,
				ast.pattern_span(d.binding),
				"missing_initializer",
				expected = "=",
			)
		}
	}
}

@(private = "file", require_results)
_is_parenthesized_destructuring_expr :: proc "contextless" (
	p: ^Parser,
	expr: ast.Expr,
	started_with_paren: bool,
) -> bool {
	if paren, ok := expr.(^ast.Paren_Expr); ok && paren != nil {
		inner := paren.expression
		for {
			if next_p, is_p := inner.(^ast.Paren_Expr); is_p && next_p != nil {
				inner = next_p.expression
			} else {
				break
			}
		}
		#partial switch _ in inner {
		case ^ast.Array_Expr, ^ast.Object_Expr:
			return true
		}
		return false
	}
	if started_with_paren || state_is_cover_parenthesized(&p.state, ast.expr_span(expr).start) {
		#partial switch _ in expr {
		case ^ast.Array_Expr, ^ast.Object_Expr:
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_for_expr_to_assign_target :: proc "contextless" (
	p: ^Parser,
	expr: ast.Expr,
	started_with_paren: bool,
) -> ast.Assign_Target {
	if _is_parenthesized_destructuring_expr(p, expr, started_with_paren) {
		expr_sp := ast.expr_span(expr)
		_, _ = state_pop_parenthesized_target_error(&p.state, expr_sp.start)
		diag_idx := error_at(
			p,
			diag.DIAG_P_INVALID_ASSIGN_TARGET,
			expr_sp,
			"invalid_for_lhs_parenthesized",
		)
		return alloc_node(p, ast.Invalid_Expr{
			span       = expr_sp,
			diag_index = diag_idx,
		}, .Invalid_Expr)
	}
	return expr_to_assign_target(p, expr)
}

@(private = "file", require_results)
_parse_continue_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Continue_Stmt {
	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Continue`
	label: ^ast.Label_Ident
	if !can_insert_semicolon(p) {
		label = _parse_label_identifier(p)
	}
	_ = asi(p)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && label != nil {
		span = enclose_span(span, label.span)
	}
	return alloc_node(p, ast.Continue_Stmt{
		span  = span,
		label = label,
	}, .Continue_Stmt)
}

@(private = "file", require_results)
_parse_break_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Break_Stmt {
	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Break`
	label: ^ast.Label_Ident
	if !can_insert_semicolon(p) {
		label = _parse_label_identifier(p)
	}
	_ = asi(p)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && label != nil {
		span = enclose_span(span, label.span)
	}
	return alloc_node(p, ast.Break_Stmt{
		span  = span,
		label = label,
	}, .Break_Stmt)
}

@(private = "file", require_results)
_parse_return_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Return_Stmt {
	start := cur_start(p)
	kw_span := lexer.token_span(p.cur_tok)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Return`
	if intrinsics.unlikely(!ctx_has_return(p.ctx)) {
		_ = error_at(p, diag.DIAG_P_UNEXPECTED_RETURN, kw_span, "return_outside_function")
	}

	argument: ast.Expr
	if !can_insert_semicolon(p) {
		prev := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
		arg_start := cur_start(p)
		argument = parse_assignment_expression_or_higher(p)
		if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
			argument = parse_sequence_expr_rest(p, arg_start, argument)
		}
		ctx_restore(p, prev)
	}
	_ = asi(p)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && argument != nil {
		span = enclose_span(span, ast.expr_span(argument))
	}
	return alloc_node(p, ast.Return_Stmt{
		span     = span,
		argument = argument,
	}, .Return_Stmt)
}

@(private = "file", require_results)
_parse_throw_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Throw_Stmt {
	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Throw`
	if intrinsics.unlikely(lexer.token_is_on_new_line(p.cur_tok)) {
		_ = error_at(
			p,
			diag.DIAG_P_ILLEGAL_NEWLINE,
			lexer.token_span(p.cur_tok),
			"illegal_newline_after_throw",
			hint = "remove_newline_after_throw",
		)
	}

	prev := ctx_with(p, {.In})
	argument := parse_expr(p)
	ctx_restore(p, prev)
	_ = asi(p)

	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = enclose_span(span, ast.expr_span(argument))
	}
	return alloc_node(p, ast.Throw_Stmt{
		span     = span,
		argument = argument,
	}, .Throw_Stmt)
}

@(private = "file", require_results)
_parse_with_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.With`
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev := ctx_with(p, {.In})
	object := parse_expr(p)
	ctx_restore(p, prev)

	_ = expect_closing(p, .R_Paren, open_span)
	body := parse_statement(p, .With)

	span := enclose_span(enclose_span(end_span(p, start), ast.expr_span(object)), ast.stmt_span(body))
	return alloc_node(p, ast.With_Stmt{
		span   = span,
		object = object,
		body   = body,
	}, .With_Stmt)
}

@(private = "file", require_results)
_parse_switch_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Switch`
	open_paren := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev_in := ctx_with(p, {.In})
	discriminant := parse_expr(p)
	ctx_restore(p, prev_in)

	_ = expect_closing(p, .R_Paren, open_paren)

	open_brace := lexer.token_span(p.cur_tok)
	if !expect(p, .L_Curly) {
		return alloc_node(p, ast.Switch_Stmt{
			span         = enclose_span(end_span(p, start), ast.expr_span(discriminant)),
			discriminant = discriminant,
		}, .Switch_Stmt)
	}

	prev_tl := ctx_with(p, {}, {.Top_Level})
	defer ctx_restore(p, prev_tl)

	cases: Small_Buf(^ast.Switch_Case, 4) = ---
	small_buf_init(&cases)
	has_default := false

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		case_start := cur_start(p)
		test: ast.Expr

		if eat(p, .Case) {
			prev := ctx_with(p, {.In})
			test = parse_expr(p)
			ctx_restore(p, prev)
			_ = expect(p, .Colon)
		} else if at(p, .Default) {
			def_span := lexer.token_span(p.cur_tok)
			reject_escaped_keyword(p, p.cur_tok)
			bump_any(p)
			if has_default {
				_ = error_at(
					p,
					diag.DIAG_P_DUPLICATE_DEFAULT_CLAUSE,
					def_span,
					"duplicate_default_clause",
				)
			}
			has_default = true
			_ = expect(p, .Colon)
		} else {
			unexpected(p)
			if has_fatal_error(p) {
				break
			}
			if !sync_statement(p) {
				break
			}
			if cur_start(p) == case_start && !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) {
				bump_any(p)
			}
			continue
		}

		consequent: Small_Buf(ast.Stmt, 4) = ---
		small_buf_init(&consequent)
		for !at(p, .Case) &&
			!at(p, .Default) &&
			!at(p, .R_Curly) &&
			!at(p, .Eof) &&
			!at(p, .Host_Stop) &&
			!has_fatal_error(p) {
			state_clear_parenthesized_targets_from(&p.state, 0)
			before_start := cur_start(p)

			if (at(p, .Using) && is_using_declaration(p)) ||
				(at(p, .Await) && is_await_using_declaration(p)) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DECL_CONTEXT,
					lexer.token_span(p.cur_tok),
					"using_in_switch_case",
					hint = "wrap_case_in_block",
				)
			}

			stmt := parse_statement_list_item(p, .Statement_List)
			small_buf_push(&consequent, stmt, p)

			if intrinsics.unlikely(cur_start(p) == before_start) {
				if _handle_no_progress_slow(p, before_start, true, &consequent) {
					break
				}
			}
		}

		cons_slice := small_buf_finish(p, &consequent)
		case_span := end_span(p, case_start)
		if intrinsics.unlikely(has_any_error(p)) {
			case_span = _enclose_stmt_slice(case_span, cons_slice)
		}
		if test != nil {
			case_span = enclose_span(case_span, ast.expr_span(test))
		}
		sc := alloc_node(p, ast.Switch_Case{
			span       = case_span,
			test       = test,
			consequent = cons_slice,
		}, .Switch_Case)
		small_buf_push(&cases, sc, p)
	}

	_ = expect_closing(p, .R_Curly, open_brace)
	case_slice := small_buf_finish(p, &cases)
	span := enclose_span(end_span(p, start), ast.expr_span(discriminant))
	if intrinsics.unlikely(has_any_error(p)) {
		for sc in case_slice {
			if sc != nil {
				span = enclose_span(span, sc.span)
			}
		}
	}
	return alloc_node(p, ast.Switch_Stmt{
		span         = span,
		discriminant = discriminant,
		cases        = case_slice,
	}, .Switch_Stmt)
}

@(private = "file", require_results)
_parse_try_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Stmt {
	if !enter_depth(p) {
		return make_invalid_stmt(p, sp.empty_at(p.prev_token_end), last_diag_idx(p))
	}
	defer exit_depth(p)

	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Try`
	block := parse_block_statement(p)

	handler: ^ast.Catch_Clause
	if at(p, .Catch) {
		catch_start := cur_start(p)
		reject_escaped_keyword(p, p.cur_tok)
		bump_any(p) // `.Catch`

		param: ^ast.Catch_Param
		if at(p, .L_Paren) {
			param_open := lexer.token_span(p.cur_tok)
			bump_any(p)
			pat := parse_binding_pattern(p)
			type_ann: ast.Ts_Type
			if is_ts(p) {
				type_ann = parse_ts_type_annotation(p)
			}
			_ = expect_closing(p, .R_Paren, param_open)
			param_span := ast.pattern_span(pat)
			if type_ann != nil {
				param_span = enclose_span(param_span, ast.ts_type_span(type_ann))
			}
			param = alloc_node(p, ast.Catch_Param{
				span            = param_span,
				pattern         = pat,
				type_annotation = type_ann,
			}, .Catch_Param)
		}

		catch_body := parse_block_statement(p)
		catch_span := enclose_span(end_span(p, catch_start), catch_body.span)
		if param != nil {
			catch_span = enclose_span(catch_span, param.span)
		}
		handler = alloc_node(p, ast.Catch_Clause{
			span  = catch_span,
			param = param,
			body  = catch_body,
		}, .Catch_Clause)
	}

	finalizer: ^ast.Block_Stmt
	if eat(p, .Finally) {
		finalizer = parse_block_statement(p)
	}

	if handler == nil && finalizer == nil {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_TRY_STMT,
			end_span(p, start),
			"try_without_catch_or_finally",
			expected = "catch or finally",
		)
	}

	span := enclose_span(end_span(p, start), block.span)
	if handler != nil {
		span = enclose_span(span, handler.span)
	}
	if finalizer != nil {
		span = enclose_span(span, finalizer.span)
	}
	return alloc_node(p, ast.Try_Stmt{
		span      = span,
		block     = block,
		handler   = handler,
		finalizer = finalizer,
	}, .Try_Stmt)
}

@(private = "file", require_results)
_parse_debugger_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Debugger_Stmt {
	start := cur_start(p)
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // `.Debugger`
	_ = asi(p)
	return alloc_node(p, ast.Debugger_Stmt{
		span = end_span(p, start),
	}, .Debugger_Stmt)
}

@(private = "file", require_results)
_parse_label_identifier :: proc "contextless" (p: ^Parser) -> ^ast.Label_Ident {
	if is_identifier_reference(p, cur_kind(p)) {
		if cur_kind(p) == .Await && !ctx_has_await(p.ctx) {
			p.state.encountered_await_identifier = true
		}
		span := lexer.token_span(p.cur_tok)
		name := cur_ident_str(p)
		bump_any(p)
		return alloc_node(p, ast.Label_Ident{
			span = span,
			name = name,
		}, .Label_Ident)
	}
	_ = error_at(
		p,
		diag.DIAG_P_EXPECTED_TOKEN,
		lexer.token_span(p.cur_tok),
		"expected_label_identifier",
		expected = "identifier",
		found = token_display_name(p, p.cur_tok),
	)
	return nil
}

// Strip surrounding quotes from a raw string literal while preserving escape sequences verbatim.
@(private = "file", require_results)
_directive_raw_text :: proc "contextless" (raw: string) -> string {
	n := len(raw)
	if n >= 2 && (raw[0] == '"' || raw[0] == '\'') && raw[n - 1] == raw[0] {
		return raw[1:n - 1]
	}
	if n >= 1 && (raw[0] == '"' || raw[0] == '\'') {
		return raw[1:]
	}
	return raw
}

@(private = "file", require_results)
_enclose_stmt_slice :: proc "contextless" (base: sp.Span, stmts: []ast.Stmt) -> sp.Span {
	out := base
	for s in stmts {
		if s != nil {
			out = enclose_span(out, ast.stmt_span(s))
		}
	}
	return out
}

// Guarantee forward progress in statement loops (prevents infinite loops on malformed input).
// Returns true iff the enclosing statement loop should terminate immediately.
@(require_results)
check_no_progress :: #force_inline proc "contextless" (
	p: ^Parser,
	before_start: u32,
	before_kind: lexer.Token_Kind,
	before_diag_len: int,
	stop_at_r_curly: bool,
	stmts: ^Small_Buf(ast.Stmt, $N),
) -> bool {
	if intrinsics.likely(cur_start(p) != before_start || cur_kind(p) != before_kind) {
		return false
	}
	return _check_no_progress_slow(p, before_start, before_kind, before_diag_len, stop_at_r_curly, stmts)
}

@(private = "file", cold, require_results)
_handle_no_progress_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	before_start: u32,
	stop_at_r_curly: bool,
	stmts: ^Small_Buf(ast.Stmt, $N),
) -> bool {
	if at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
		return true
	}
	if stop_at_r_curly && at(p, .R_Curly) {
		return true
	}

	has_diag_at_pos := false
	if p.bag != nil && len(p.bag.items) > 0 {
		last := p.bag.items[len(p.bag.items) - 1]
		if last.span.start == before_start {
			has_diag_at_pos = true
		}
	}
	if !has_diag_at_pos {
		unexpected(p)
	}
	if has_fatal_error(p) {
		return true
	}

	if p.opts.recovery_mode == .Sync_Statements {
		sync_start := cur_start(p)
		synced := sync_statement(p)
		if cur_start(p) == before_start {
			if stop_at_r_curly && at(p, .R_Curly) {
				return true
			}
			if at(p, .Eof) || at(p, .Host_Stop) {
				return true
			}
			bump_any(p)
		}
		small_buf_push(stmts, make_invalid_stmt(p, end_span(p, sync_start), last_diag_idx(p)), p)
		return !synced && has_fatal_error(p)
	}

	// Fail_Fast mode: ensure fatal error stops the loop cleanly.
	unexpected(p)
	return true
}

@(private = "file", require_results)
_check_no_progress_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	before_start: u32,
	before_kind: lexer.Token_Kind,
	before_diag_len: int,
	stop_at_r_curly: bool,
	stmts: ^Small_Buf(ast.Stmt, $N),
) -> bool {
	if at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p) {
		return true
	}
	if stop_at_r_curly && at(p, .R_Curly) {
		return true
	}

	cur_diag_len := len(p.bag.items) if p.bag != nil else 0
	if cur_diag_len == before_diag_len {
		unexpected(p)
	}
	if has_fatal_error(p) {
		return true
	}

	if p.opts.recovery_mode == .Sync_Statements {
		sync_start := cur_start(p)
		synced := sync_statement(p)
		if cur_start(p) == before_start && cur_kind(p) == before_kind {
			if stop_at_r_curly && at(p, .R_Curly) {
				return true
			}
			if at(p, .Eof) || at(p, .Host_Stop) {
				return true
			}
			bump_any(p)
		}
		small_buf_push(stmts, make_invalid_stmt(p, end_span(p, sync_start), last_diag_idx(p)), p)
		return !synced && has_fatal_error(p)
	}

	// Fail_Fast mode: ensure fatal error stops the loop cleanly.
	unexpected(p)
	return true
}
