#+vet explicit-allocators
package fmt_js

import "mimir:ast"
import sp "mimir:span"
import ir "mimir_fmt:ir"

// =============================================================================
// Program & Statement Lists
// =============================================================================

@(private = "package")
_emit_program :: proc "contextless" (f: ^Formatter, prog: ^ast.Program) {
	if prog == nil || f.b.oom_hit {
		return
	}

	has_output := false
	prev_end := prog.span.start

	if prog.hashbang != nil {
		ir.doc_text(&f.b, "#!")
		ir.doc_text(&f.b, ir.trim_trailing_ws_line(prog.hashbang.value))
		has_output = true
		prev_end = prog.hashbang.span.end
	}

	has_output, prev_end = _emit_directives_and_stmts(
		f,
		prog.directives,
		prog.body,
		prev_end,
		prog.span.end,
		has_output,
		sort_imports = f.import_order != nil,
	)

	// Emit any remaining comments (including EOF comments or comments in an empty file).
	_emit_remaining_comments(f, prev_end, has_output)
}

@(private = "package")
_emit_directives_and_stmts :: proc "contextless" (
	f: ^Formatter,
	directives: []^ast.Directive,
	stmts: []ast.Stmt,
	initial_prev_end: u32,
	container_end: u32,
	initial_has_output: bool,
	sort_imports: bool = false,
) -> (
	has_output: bool,
	prev_end: u32,
) {
	has_output = initial_has_output
	prev_end = initial_prev_end
	prev_omitted_semi := false

	for dir in directives {
		if dir == nil || f.b.oom_hit {
			continue
		}
		if has_output {
			next_target := _first_unemitted_start_or(f, prev_end, dir.span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		ign_range, _, _ := _emit_comments_in_range(f, prev_end, dir.span.start, .Leading)
		ign_lead := _emit_leading_comments(f, rawptr(dir), dir.span.start)
		if ign_range || ign_lead {
			_emit_ignored_node(f, dir.span)
			prev_omitted_semi = f.opts.semicolons == .As_Needed
			prev_end = _finalize_stmt_trailing(f, rawptr(dir), dir.span, false, 0)
		} else {
			has_detached, code_end, semi_pos := _detect_detached_semi(f, dir.span)
			prev_limit := f.comment_emit_limit
			if has_detached {
				cut := _detached_same_line_end(f, code_end, semi_pos)
				if cut < f.comment_emit_limit {
					f.comment_emit_limit = cut
				}
			}
			_emit_directive(f, dir)
			f.comment_emit_limit = prev_limit
			prev_omitted_semi = f.opts.semicolons == .As_Needed
			prev_end = _finalize_stmt_trailing(f, rawptr(dir), dir.span, has_detached, code_end)
		}
		has_output = true
	}

	for stmt_idx := 0; stmt_idx < len(stmts); {
		if f.b.oom_hit {
			break
		}

		if sort_imports {
			run_end := _detect_import_run(f, stmts, stmt_idx, prev_end)
			if run_end - stmt_idx >= 2 {
				has_output, prev_end = _emit_import_run(
					f,
					stmts,
					stmt_idx,
					run_end,
					prev_end,
					container_end,
					has_output,
				)
				prev_omitted_semi = f.opts.semicolons == .As_Needed
				stmt_idx = run_end
				continue
			}
		}

		stmt := stmts[stmt_idx]
		stmt_idx += 1
		if stmt == nil {
			continue
		}
		stmt_ptr := ast.stmt_rawptr(stmt)
		stmt_span := _stmt_effective_span(stmt)

		// Skip bare commentless Empty_Stmt inside statement lists to keep ASI leading `;` idempotent.
		if _, is_empty := stmt.(^ast.Empty_Stmt); is_empty {
			if _has_unemitted_comment_in_range(f, prev_end, stmt_span.start) ||
				_node_has_any_unemitted_comments(f, stmt_ptr) {
				if has_output {
					next_target := _first_unemitted_start_or(f, prev_end, stmt_span.start)
					if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
						ir.doc_empty_line(&f.b)
					} else {
						ir.doc_hardline(&f.b)
					}
				}
				_, _, _ = _emit_comments_in_range(f, prev_end, stmt_span.start, .Leading)
				_ = _emit_leading_comments(f, stmt_ptr, stmt_span.start)
				_ = _emit_stmt_trailing_comments(f, stmt_ptr, stmt_span.end)
				has_output = true
				prev_end = stmt_span.end
			}
			continue
		}

		if has_output {
			next_target := _first_unemitted_start_or(f, prev_end, stmt_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		ign_range, _, _ := _emit_comments_in_range(f, prev_end, stmt_span.start, .Leading)
		ign_lead := _emit_leading_comments(f, stmt_ptr, stmt_span.start)
		ignored := ign_range || ign_lead

		if f.opts.semicolons == .As_Needed && prev_omitted_semi && _stmt_needs_leading_semi(f, stmt, ignored) {
			ir.doc_text(&f.b, ";")
		}

		if ignored {
			_emit_ignored_node(f, stmt_span)
			prev_omitted_semi = f.opts.semicolons == .As_Needed && _stmt_ends_without_semi_in_as_needed(stmt)
			prev_end = _finalize_stmt_trailing(f, stmt_ptr, stmt_span, false, 0)
		} else {
			has_detached, code_end, semi_pos := _detect_detached_semi(f, stmt_span)
			prev_limit := f.comment_emit_limit
			if has_detached {
				cut := _detached_same_line_end(f, code_end, semi_pos)
				if cut < f.comment_emit_limit {
					f.comment_emit_limit = cut
				}
			}
			_emit_stmt(f, stmt)
			f.comment_emit_limit = prev_limit
			prev_omitted_semi = f.opts.semicolons == .As_Needed && _stmt_ends_without_semi_in_as_needed(stmt)
			prev_end = _finalize_stmt_trailing(f, stmt_ptr, stmt_span, has_detached, code_end)
		}
		has_output = true
	}

	_ = container_end
	return has_output, prev_end
}

@(private = "file")
_emit_directive :: proc "contextless" (f: ^Formatter, dir: ^ast.Directive) {
	if dir.expression != nil {
		_emit_string_literal(f, dir.expression, is_directive = true)
	} else {
		ir.doc_text(&f.b, _slice(f, dir.span))
	}
	_emit_semi(f)
}

// =============================================================================
// Statement Dispatch
// =============================================================================

@(private = "package")
_emit_stmt :: proc "contextless" (f: ^Formatter, stmt: ast.Stmt) {
	if stmt == nil || f.b.oom_hit {
		return
	}

	switch s in stmt {
	case ^ast.Invalid_Stmt:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, s.span))

	case ^ast.Block_Stmt:
		_emit_block_stmt(f, s)

	case ^ast.Empty_Stmt:
		ir.doc_text(&f.b, ";")

	case ^ast.Expr_Stmt:
		_emit_expr_stmt(f, s)

	case ^ast.Variable_Declaration:
		_emit_variable_declaration(f, s, emit_semi = true)

	case ^ast.If_Stmt:
		_emit_if_stmt(f, s)

	case ^ast.Do_While_Stmt:
		_emit_do_while_stmt(f, s)

	case ^ast.While_Stmt:
		_emit_while_stmt(f, s)

	case ^ast.For_Stmt:
		_emit_for_stmt(f, s)

	case ^ast.For_In_Stmt:
		_emit_for_in_stmt(f, s)

	case ^ast.For_Of_Stmt:
		_emit_for_of_stmt(f, s)

	case ^ast.Continue_Stmt:
		ir.doc_text(&f.b, "continue")
		if s.label != nil {
			ir.doc_space(&f.b)
			_emit_label_ident(f, s.label)
		}
		_emit_semi(f)

	case ^ast.Break_Stmt:
		ir.doc_text(&f.b, "break")
		if s.label != nil {
			ir.doc_space(&f.b)
			_emit_label_ident(f, s.label)
		}
		_emit_semi(f)

	case ^ast.Return_Stmt:
		_emit_return_or_throw_stmt(f, "return", s.argument, s.span)

	case ^ast.Throw_Stmt:
		_emit_return_or_throw_stmt(f, "throw", s.argument, s.span)

	case ^ast.With_Stmt:
		_emit_with_stmt(f, s)

	case ^ast.Switch_Stmt:
		_emit_switch_stmt(f, s)

	case ^ast.Labeled_Stmt:
		_emit_labeled_stmt(f, s)

	case ^ast.Try_Stmt:
		_emit_try_stmt(f, s)

	case ^ast.Debugger_Stmt:
		ir.doc_text(&f.b, "debugger")
		_emit_semi(f)

	case ^ast.Function_Node:
		_emit_function(f, s, is_method = false)

	case ^ast.Class_Node:
		_emit_class(f, s, skip_decorators = false)

	case ^ast.Import_Declaration:
		_emit_import_declaration(f, s)

	case ^ast.Export_Declaration:
		_emit_export_declaration(f, s)

	case ^ast.Export_Named_Declaration:
		_emit_export_named_declaration(f, s)

	case ^ast.Export_From_Declaration:
		_emit_export_from_declaration(f, s)

	case ^ast.Export_Default_Declaration:
		_emit_export_default_declaration(f, s)

	case ^ast.Export_All_Declaration:
		_emit_export_all_declaration(f, s)

	case ^ast.Ts_Enum_Declaration:
		_emit_ts_enum_declaration(f, s)

	case ^ast.Ts_Type_Alias_Declaration:
		_emit_ts_type_alias_declaration(f, s)

	case ^ast.Ts_Interface_Declaration:
		_emit_ts_interface_declaration(f, s)

	case ^ast.Ts_Module_Declaration:
		_emit_ts_module_declaration(f, s)

	case ^ast.Ts_Import_Equals_Declaration:
		_emit_ts_import_equals_declaration(f, s)

	case ^ast.Ts_Export_Assignment:
		_emit_ts_export_assignment(f, s)

	case ^ast.Ts_Namespace_Export_Declaration:
		_emit_ts_namespace_export_declaration(f, s)
	}
}

@(private = "package")
_emit_block_stmt :: proc "contextless" (f: ^Formatter, b: ^ast.Block_Stmt) {
	if b == nil {
		return
	}
	if len(b.body) == 0 || _all_commentless_empty_stmts(f, b.body, b.span.start + 1) {
		_emit_empty_delimited(f, "{", "}", b.span)
		return
	}
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)
	has_out, prev_end := _emit_directives_and_stmts(f, nil, b.body, b.span.start + 1, b.span.end - 1, false)
	close_pos := b.span.end - 1 if b.span.end > b.span.start else b.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		if has_out {
			first_c := _first_unemitted_start_or(f, prev_end, close_pos)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, first_c) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file")
_emit_expr_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.Expr_Stmt) {
	inner := _unwrap_parens_peek(s.expression)
	needs_paren := _expr_needs_parens_in_expr_stmt(inner)
	_emit_child_expr(f, s.expression, wrap_parens = needs_paren)
	_emit_semi(f)
}

@(private = "file", require_results)
_should_wrap_return_parens :: proc "contextless" (inner: ast.Expr) -> bool {
	#partial switch _ in inner {
	case ^ast.Binary_Expr, ^ast.Logical_Expr, ^ast.Conditional_Expr, ^ast.Sequence_Expr, ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		return true
	}
	return false
}

@(private = "file")
_emit_return_or_throw_stmt :: proc "contextless" (
	f: ^Formatter,
	kw: string,
	arg: ast.Expr,
	stmt_span: sp.Span,
) {
	_ = stmt_span
	ir.doc_text(&f.b, kw)
	if arg == nil {
		_emit_semi(f)
		return
	}
	ir.doc_space(&f.b)

	arg_ptr := ast.expr_rawptr(arg)
	arg_span := ast.expr_span(arg)
	inner := _unwrap_parens_peek(arg)
	inner_span := ast.expr_span(inner)

	has_leading_nl := _node_has_multiline_leading_comment(f, arg_ptr, arg_span.start)
	has_trailing_line_c := false
	outer_paren, is_outer_paren := arg.(^ast.Paren_Expr)
	if is_outer_paren && outer_paren != nil {
		if _has_unemitted_comment_in_range(f, outer_paren.span.start + 1, inner_span.start) ||
			_node_has_multiline_leading_comment(f, ast.expr_rawptr(inner), inner_span.start) {
			has_leading_nl = true
		}
		if outer_paren.span.end > 0 && _has_unemitted_line_comment_in_range(f, inner_span.end, outer_paren.span.end - 1) {
			has_trailing_line_c = true
		}
	}

	use_hard_parens := has_leading_nl || has_trailing_line_c
	use_cond_parens := !use_hard_parens && _should_wrap_return_parens(inner)

	if use_hard_parens || use_cond_parens {
		if is_outer_paren && outer_paren != nil {
			_ = _emit_leading_comments(f, rawptr(outer_paren), outer_paren.span.start)
		}

		// Wrap in parens (unconditionally for ASI-sensitive comments, or conditionally on break
		// for binary/logical/conditional/sequence/JSX expressions).
		g := ir.doc_hard_group_begin(&f.b) if has_trailing_line_c else ir.doc_group_begin(&f.b)
		if use_hard_parens {
			ir.doc_text(&f.b, "(")
		} else {
			ir.doc_if_break_text(&f.b, "(", "", g.id)
		}
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)

		prev_suppress := f.suppress_binary_indent
		f.suppress_binary_indent = _is_binary_or_logical(inner)
		if is_outer_paren && outer_paren != nil {
			child_span := ast.expr_span(outer_paren.expression)
			_, _, _ = _emit_comments_in_range(f, outer_paren.span.start + 1, child_span.start, .Leading)
			_emit_child_expr(f, outer_paren.expression, wrap_parens = false)
			_, _, _ = _emit_comments_in_range(f, child_span.end, outer_paren.span.end - 1, .Trailing)
		} else {
			_emit_expr(f, arg)
		}
		f.suppress_binary_indent = prev_suppress

		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
		if use_hard_parens {
			ir.doc_text(&f.b, ")")
		} else {
			ir.doc_if_break_text(&f.b, ")", "", g.id)
		}
		ir.doc_group_end(&f.b, g)

		if is_outer_paren && outer_paren != nil {
			_ = _emit_trailing_comments(f, rawptr(outer_paren))
		}
	} else {
		_emit_expr(f, arg)
	}
	_emit_semi(f)
}

// =============================================================================
// Control Flow Statements
// =============================================================================

@(private = "file")
_emit_paren_condition :: proc "contextless" (f: ^Formatter, cond: ast.Expr) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "(")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)
	prev_suppress := f.suppress_binary_indent
	f.suppress_binary_indent = _is_binary_or_logical(_unwrap_parens_peek(cond))
	_emit_expr(f, cond)
	f.suppress_binary_indent = prev_suppress
	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_sub_stmt :: proc "contextless" (f: ^Formatter, body: ast.Stmt, after_pos: u32) {
	if body == nil {
		return
	}
	body_span := ast.stmt_span(body)
	if _, is_empty := body.(^ast.Empty_Stmt); is_empty {
		if _has_unemitted_comment_in_range(f, after_pos, body_span.start) {
			ir.doc_space(&f.b)
			_, _, _ = _emit_comments_in_range(f, after_pos, body_span.start, .Inline)
		}
		ir.doc_text(&f.b, ";")
		return
	}
	if _, is_block := body.(^ast.Block_Stmt); is_block {
		ir.doc_space(&f.b)
		_, _, _ = _emit_comments_in_range(f, after_pos, body_span.start, .Inline)
		_ = _emit_leading_comments(f, ast.stmt_rawptr(body), body_span.start, inline_only = true)
		_emit_stmt(f, body)
		return
	}
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)
	_, _, _ = _emit_comments_in_range(f, after_pos, body_span.start, .Leading)
	_ = _emit_leading_comments(f, ast.stmt_rawptr(body), body_span.start)
	_emit_stmt(f, body)
	_ = _emit_stmt_trailing_comments(f, ast.stmt_rawptr(body), body_span.end)
	ir.doc_indent_end(&f.b, ind)
}

@(private = "file")
_emit_if_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.If_Stmt) {
	ir.doc_text(&f.b, "if ")
	_emit_paren_condition(f, s.test)
	test_end := ast.expr_span(s.test).end
	_emit_sub_stmt(f, s.consequent, test_end)

	if s.alternate == nil {
		return
	}
	cons_end := ast.stmt_span(s.consequent).end
	alt_span := ast.stmt_span(s.alternate)

	_, cons_is_block := s.consequent.(^ast.Block_Stmt)
	else_pos := _find_keyword_in_range(f, cons_end, alt_span.start, "else")
	has_before_else := _has_unemitted_comment_in_range(f, cons_end, else_pos)
	if cons_is_block {
		ir.doc_space(&f.b)
		if has_before_else {
			_, _, _ = _emit_comments_in_range(f, cons_end, else_pos, .Inline)
		}
		ir.doc_text(&f.b, "else")
	} else {
		ir.doc_hardline(&f.b)
		if has_before_else {
			_, _, _ = _emit_comments_in_range(f, cons_end, else_pos, .Leading)
		}
		ir.doc_text(&f.b, "else")
	}

	after_else := else_pos + 4 if else_pos < alt_span.start else cons_end
	if _, alt_is_if := s.alternate.(^ast.If_Stmt); alt_is_if {
		ir.doc_space(&f.b)
		if _has_unemitted_comment_in_range(f, after_else, alt_span.start) {
			_, _, _ = _emit_comments_in_range(f, after_else, alt_span.start, .Inline)
		}
		_emit_stmt(f, s.alternate)
	} else {
		_emit_sub_stmt(f, s.alternate, after_else)
	}
}

@(private = "file")
_emit_while_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.While_Stmt) {
	ir.doc_text(&f.b, "while ")
	_emit_paren_condition(f, s.test)
	_emit_sub_stmt(f, s.body, ast.expr_span(s.test).end)
}

@(private = "file")
_emit_do_while_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.Do_While_Stmt) {
	ir.doc_text(&f.b, "do")
	_emit_sub_stmt(f, s.body, s.span.start + 2)
	_, body_is_block := s.body.(^ast.Block_Stmt)
	if body_is_block {
		ir.doc_text(&f.b, " while ")
	} else {
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, "while ")
	}
	_emit_paren_condition(f, s.test)
	_emit_semi(f)
}

@(private = "file")
_emit_for_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.For_Stmt) {
	ir.doc_text(&f.b, "for ")
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "(")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	if s.init != nil {
		prev_for_init := f.in_for_init
		switch init in s.init {
		case ^ast.Variable_Declaration:
			f.in_for_init = true
			_emit_variable_declaration(f, init, emit_semi = false)
		case ast.Expr:
			if _expr_contains_top_level_in(init) || _expr_starts_with_let_bracket(init) {
				ir.doc_text(&f.b, "(")
				f.in_for_init = false
				_emit_expr(f, init)
				ir.doc_text(&f.b, ")")
			} else {
				f.in_for_init = true
				_emit_expr(f, init)
			}
		}
		f.in_for_init = prev_for_init
	}
	ir.doc_text(&f.b, ";")
	if s.test != nil {
		ir.doc_line(&f.b)
		_emit_expr(f, s.test)
	}
	ir.doc_text(&f.b, ";")
	if s.update != nil {
		ir.doc_line(&f.b)
		_emit_expr(f, s.update)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)

	after_pos := s.span.start + 3
	if s.update != nil {
		after_pos = ast.expr_span(s.update).end
	} else if s.test != nil {
		after_pos = ast.expr_span(s.test).end
	}
	_emit_sub_stmt(f, s.body, after_pos)
}

@(private = "file")
_emit_for_in_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.For_In_Stmt) {
	ir.doc_text(&f.b, "for (")
	_emit_for_left(f, s.left, is_for_of = false)
	ir.doc_text(&f.b, " in ")
	_emit_expr(f, s.right)
	ir.doc_text(&f.b, ")")
	_emit_sub_stmt(f, s.body, ast.expr_span(s.right).end)
}

@(private = "file")
_emit_for_of_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.For_Of_Stmt) {
	if s.await {
		ir.doc_text(&f.b, "for await (")
	} else {
		ir.doc_text(&f.b, "for (")
	}
	_emit_for_left(f, s.left, is_for_of = true)
	ir.doc_text(&f.b, " of ")
	_emit_expr_allow_assign(f, s.right)
	ir.doc_text(&f.b, ")")
	_emit_sub_stmt(f, s.body, ast.expr_span(s.right).end)
}

@(private = "file")
_emit_for_left :: proc "contextless" (f: ^Formatter, left: ast.For_Left, is_for_of: bool) {
	switch l in left {
	case ^ast.Variable_Declaration:
		_emit_variable_declaration(f, l, emit_semi = false)
	case ast.Assign_Target:
		needs_paren := false
		if is_for_of {
			if id, is_id := l.(^ast.Ident_Ref); is_id && id != nil && id.name == "async" {
				needs_paren = true
			} else if _assign_target_starts_with_let(l) {
				needs_paren = true
			}
		} else {
			needs_paren = _assign_target_starts_with_let_bracket(l)
		}
		if needs_paren {
			ir.doc_text(&f.b, "(")
			_emit_assign_target(f, l)
			ir.doc_text(&f.b, ")")
			return
		}
		_emit_assign_target(f, l)
	}
}

@(private = "file")
_emit_with_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.With_Stmt) {
	ir.doc_text(&f.b, "with ")
	_emit_paren_condition(f, s.object)
	_emit_sub_stmt(f, s.body, ast.expr_span(s.object).end)
}

@(private = "file")
_emit_labeled_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.Labeled_Stmt) {
	_emit_label_ident(f, s.label)
	ir.doc_text(&f.b, ":")
	if s.body == nil {
		return
	}
	if _, is_empty := s.body.(^ast.Empty_Stmt); is_empty {
		ir.doc_text(&f.b, ";")
		return
	}
	ir.doc_space(&f.b)
	_emit_stmt(f, s.body)
}

@(private = "file")
_emit_switch_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.Switch_Stmt) {
	ir.doc_text(&f.b, "switch ")
	_emit_paren_condition(f, s.discriminant)
	ir.doc_space(&f.b)

	disc_end := ast.expr_span(s.discriminant).end
	brace_start := _find_byte_in_range(f, disc_end, s.span.end, '{')
	if len(s.cases) == 0 {
		_emit_empty_delimited(f, "{", "}", sp.from_bounds(brace_start, s.span.end))
		return
	}

	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)
	prev_end := brace_start + 1

	for c, i in s.cases {
		if c == nil {
			continue
		}
		if i > 0 {
			next_target := _first_unemitted_start_or(f, prev_end, c.span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_, _, _ = _emit_comments_in_range(f, prev_end, c.span.start, .Leading)
		_ = _emit_leading_comments(f, rawptr(c), c.span.start)

		if c.test != nil {
			ir.doc_text(&f.b, "case ")
			_emit_expr(f, c.test)
			ir.doc_text(&f.b, ":")
		} else {
			ir.doc_text(&f.b, "default:")
		}

		colon_after := ast.expr_span(c.test).end if c.test != nil else c.span.start + 7
		if len(c.consequent) == 1 {
			if blk, is_blk := c.consequent[0].(^ast.Block_Stmt); is_blk && blk != nil {
				ir.doc_space(&f.b)
				_emit_block_stmt(f, blk)
				_ = _emit_stmt_trailing_comments(f, rawptr(c), c.span.end)
				prev_end = c.span.end
				continue
			}
		}

		if len(c.consequent) > 0 {
			cind := ir.doc_indent_begin(&f.b)
			ir.doc_hardline(&f.b)
			_, c_prev := _emit_directives_and_stmts(f, nil, c.consequent, colon_after, c.span.end, false)
			_ = c_prev
			ir.doc_indent_end(&f.b, cind)
		}
		_ = _emit_stmt_trailing_comments(f, rawptr(c), c.span.end)
		prev_end = c.span.end
	}

	close_pos := s.span.end - 1 if s.span.end > s.span.start else s.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file")
_emit_try_stmt :: proc "contextless" (f: ^Formatter, s: ^ast.Try_Stmt) {
	ir.doc_text(&f.b, "try ")
	_emit_block_stmt(f, s.block)
	prev_end := s.block.span.end if s.block != nil else s.span.start + 3

	if s.handler != nil {
		h := s.handler
		if _has_unemitted_comment_in_range(f, prev_end, h.span.start) {
			ir.doc_space(&f.b)
			_, _, _ = _emit_comments_in_range(f, prev_end, h.span.start, .Inline)
		} else {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, "catch")
		if h.param != nil {
			ir.doc_text(&f.b, " (")
			_emit_binding_pattern(f, h.param.pattern)
			if h.param.type_annotation != nil {
				ir.doc_text(&f.b, ": ")
				_emit_ts_type(f, h.param.type_annotation)
			}
			ir.doc_text(&f.b, ")")
		}
		ir.doc_space(&f.b)
		_emit_block_stmt(f, h.body)
		prev_end = h.span.end
	}

	if s.finalizer != nil {
		if _has_unemitted_comment_in_range(f, prev_end, s.finalizer.span.start) {
			ir.doc_space(&f.b)
			_, _, _ = _emit_comments_in_range(f, prev_end, s.finalizer.span.start, .Inline)
		} else {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, "finally ")
		_emit_block_stmt(f, s.finalizer)
	}
}

// =============================================================================
// Variable Declarations
// =============================================================================

@(private = "package")
_emit_variable_declaration :: proc "contextless" (
	f: ^Formatter,
	d: ^ast.Variable_Declaration,
	emit_semi: bool,
) {
	if d == nil {
		return
	}
	if d.declare {
		ir.doc_text(&f.b, "declare ")
	}
	switch d.kind {
	case .Var:
		ir.doc_text(&f.b, "var ")
	case .Let:
		ir.doc_text(&f.b, "let ")
	case .Const:
		ir.doc_text(&f.b, "const ")
	case .Using:
		ir.doc_text(&f.b, "using ")
	case .Await_Using:
		ir.doc_text(&f.b, "await using ")
	}

	n := len(d.declarations)
	if n == 1 {
		_emit_variable_declarator(f, &d.declarations[0])
	} else if n > 1 {
		g := ir.doc_group_begin(&f.b)
		_emit_variable_declarator(f, &d.declarations[0])
		ind := ir.doc_indent_begin(&f.b)
		for i in 1 ..< n {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
			_emit_variable_declarator(f, &d.declarations[i])
		}
		ir.doc_indent_end(&f.b, ind)
		ir.doc_group_end(&f.b, g)
	}

	if emit_semi {
		_emit_semi(f)
	}
}

@(private = "file")
_emit_variable_declarator :: proc "contextless" (f: ^Formatter, decl: ^ast.Variable_Declarator) {
	_ = _emit_leading_comments(f, rawptr(decl), decl.span.start)
	_emit_binding_pattern(f, decl.binding)
	if decl.definite {
		ir.doc_text(&f.b, "!")
	}
	if decl.type_annotation != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, decl.type_annotation)
	}
	if decl.init != nil {
		ir.doc_text(&f.b, " = ")
		if f.in_for_init && _expr_contains_top_level_in(decl.init) {
			prev_for_init := f.in_for_init
			f.in_for_init = false
			_emit_child_expr(f, decl.init, wrap_parens = true)
			f.in_for_init = prev_for_init
		} else {
			_emit_expr_allow_assign(f, decl.init)
		}
	}
	_ = _emit_trailing_comments(f, rawptr(decl))
}

// =============================================================================
// Functions & Parameters
// =============================================================================

@(private = "package")
_emit_function :: proc "contextless" (f: ^Formatter, fn: ^ast.Function_Node, is_method: bool) {
	if fn == nil {
		return
	}
	if !is_method {
		if .Declare in fn.flags {
			ir.doc_text(&f.b, "declare ")
		}
		if .Async in fn.flags {
			ir.doc_text(&f.b, "async ")
		}
		ir.doc_text(&f.b, "function")
		if .Generator in fn.flags {
			ir.doc_text(&f.b, "*")
		}
		if fn.name != nil {
			ir.doc_space(&f.b)
			_emit_binding_ident(f, fn.name)
		}
	}

	if fn.type_parameters != nil {
		_emit_ts_type_parameter_declaration(f, fn.type_parameters, force_tsx_comma = false)
	}

	_emit_formal_parameters(f, fn.params, fn.this_param)

	if fn.return_type != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, fn.return_type)
	}

	if fn.body != nil {
		ir.doc_space(&f.b)
		_emit_function_body(f, fn.body)
	} else {
		_emit_semi(f)
	}
}

@(private = "package")
_emit_function_body :: proc "contextless" (f: ^Formatter, body: ^ast.Function_Body) {
	if body == nil {
		return
	}
	if len(body.directives) == 0 &&
		(len(body.statements) == 0 || _all_commentless_empty_stmts(f, body.statements, body.span.start + 1)) {
		_emit_empty_delimited(f, "{", "}", body.span)
		return
	}
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)
	has_out, prev_end := _emit_directives_and_stmts(
		f,
		body.directives,
		body.statements,
		body.span.start + 1,
		body.span.end - 1,
		false,
	)
	close_pos := body.span.end - 1 if body.span.end > body.span.start else body.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		if has_out {
			first_c := _first_unemitted_start_or(f, prev_end, close_pos)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, first_c) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "package")
_emit_formal_parameters :: proc "contextless" (
	f: ^Formatter,
	params: ^ast.Formal_Parameters,
	this_param: ^ast.Ts_This_Parameter,
) {
	total := (1 if this_param != nil else 0) +
		(len(params.items) if params != nil else 0) +
		(1 if (params != nil && params.rest != nil) else 0)

	if total == 0 {
		if params != nil {
			_emit_empty_delimited(f, "(", ")", params.span)
		} else {
			ir.doc_text(&f.b, "()")
		}
		return
	}

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "(")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	emitted := 0
	if this_param != nil {
		_ = _emit_leading_comments(f, rawptr(this_param), this_param.span.start)
		ir.doc_text(&f.b, "this")
		if this_param.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, this_param.type_annotation)
		}
		_ = _emit_trailing_comments(f, rawptr(this_param))
		emitted += 1
	}

	if params != nil {
		for &param in params.items {
			if emitted > 0 {
				ir.doc_text(&f.b, ",")
				ir.doc_line(&f.b)
			}
			_emit_formal_parameter(f, &param)
			emitted += 1
		}

		if params.rest != nil {
			if emitted > 0 {
				ir.doc_text(&f.b, ",")
				ir.doc_line(&f.b)
			}
			_emit_formal_parameter_rest(f, params.rest)
		} else {
			// Trailing comma is valid ONLY when there is no `...rest` parameter!
			_emit_trailing_comma(f, g.id)
		}
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, ")")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_formal_parameter :: proc "contextless" (f: ^Formatter, param: ^ast.Formal_Parameter) {
	_ = _emit_leading_comments(f, rawptr(param), param.span.start)
	for dec in param.decorators {
		_emit_decorator(f, dec, inline = true)
		ir.doc_space(&f.b)
	}
	_emit_ts_accessibility(f, param.accessibility)
	if .Override in param.flags {
		ir.doc_text(&f.b, "override ")
	}
	if .Readonly in param.flags {
		ir.doc_text(&f.b, "readonly ")
	}
	_emit_binding_pattern(f, param.pattern)
	if .Optional in param.flags {
		ir.doc_text(&f.b, "?")
	}
	if param.type_annotation != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, param.type_annotation)
	}
	if param.initializer != nil {
		ir.doc_text(&f.b, " = ")
		_emit_expr_allow_assign(f, param.initializer)
	}
	_ = _emit_trailing_comments(f, rawptr(param))
}

@(private = "file")
_emit_formal_parameter_rest :: proc "contextless" (f: ^Formatter, rest: ^ast.Formal_Parameter_Rest) {
	_ = _emit_leading_comments(f, rawptr(rest), rest.span.start)
	for dec in rest.decorators {
		_emit_decorator(f, dec, inline = true)
		ir.doc_space(&f.b)
	}
	if rest.rest != nil {
		ir.doc_text(&f.b, "...")
		_emit_binding_pattern(f, rest.rest.argument)
	}
	if rest.type_annotation != nil {
		ir.doc_text(&f.b, ": ")
		_emit_ts_type(f, rest.type_annotation)
	}
	_ = _emit_trailing_comments(f, rawptr(rest))
}

// =============================================================================
// Classes & Decorators
// =============================================================================

@(private = "package")
_emit_decorator :: proc "contextless" (f: ^Formatter, dec: ^ast.Decorator, inline: bool) {
	if dec == nil {
		return
	}
	_ = _emit_leading_comments(f, rawptr(dec), dec.span.start)
	ir.doc_text(&f.b, "@")
	inner := _unwrap_parens_peek(dec.expression)
	_emit_child_expr(f, dec.expression, wrap_parens = _decorator_expr_needs_parens(inner))
	_ = _emit_trailing_comments(f, rawptr(dec))
	if !inline {
		ir.doc_hardline(&f.b)
	}
}

@(private = "file", require_results)
_decorator_expr_needs_parens :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch x in e {
	case ^ast.Ident_Ref:
		return false
	case ^ast.Static_Member_Expr:
		if x.optional {
			return true
		}
		return _decorator_member_chain_needs_parens(x.object)
	case ^ast.Call_Expr:
		if x.optional {
			return true
		}
		return _decorator_member_chain_needs_parens(x.callee)
	}
	return true
}

@(private = "file", require_results)
_decorator_member_chain_needs_parens :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch x in _unwrap_parens_peek(e) {
	case ^ast.Ident_Ref:
		return false
	case ^ast.Static_Member_Expr:
		if x.optional {
			return true
		}
		return _decorator_member_chain_needs_parens(x.object)
	}
	return true
}

@(private = "package")
_emit_class :: proc "contextless" (f: ^Formatter, cls: ^ast.Class_Node, skip_decorators: bool) {
	if cls == nil {
		return
	}
	if !skip_decorators {
		for dec in cls.decorators {
			_emit_decorator(f, dec, inline = cls.kind == .Expression && len(cls.decorators) == 0)
		}
	}
	if .Declare in cls.flags {
		ir.doc_text(&f.b, "declare ")
	}
	if .Abstract in cls.flags {
		ir.doc_text(&f.b, "abstract ")
	}
	ir.doc_text(&f.b, "class")
	if cls.name != nil {
		ir.doc_space(&f.b)
		_emit_binding_ident(f, cls.name)
	}
	if cls.type_parameters != nil {
		_emit_ts_type_parameter_declaration(f, cls.type_parameters, force_tsx_comma = false)
	}
	if cls.super_class != nil {
		ir.doc_text(&f.b, " extends ")
		inner := _unwrap_parens_peek(cls.super_class)
		_emit_child_expr(f, cls.super_class, wrap_parens = _expr_prec(inner) < .Call || _is_chain_expr(inner))
		if cls.super_type_arguments != nil {
			_emit_ts_type_parameter_instantiation(f, cls.super_type_arguments)
		}
	}
	if len(cls.implements) > 0 {
		ir.doc_text(&f.b, " implements ")
		for impl, i in cls.implements {
			if i > 0 {
				ir.doc_text(&f.b, ", ")
			}
			_emit_ts_type_name(f, impl.expression)
			if impl.type_arguments != nil {
				_emit_ts_type_parameter_instantiation(f, impl.type_arguments)
			}
		}
	}
	ir.doc_space(&f.b)
	_emit_class_body(f, cls.body)
}

@(private = "file")
_emit_class_body :: proc "contextless" (f: ^Formatter, body: ^ast.Class_Body) {
	if body == nil {
		ir.doc_text(&f.b, "{}")
		return
	}
	if len(body.body) == 0 {
		_emit_empty_delimited(f, "{", "}", body.span)
		return
	}

	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	prev_end := body.span.start + 1
	n := len(body.body)
	for i in 0 ..< n {
		elem := body.body[i]
		elem_ptr := _class_element_rawptr(elem)
		elem_span := ast.class_element_span(elem)

		if i > 0 {
			next_target := _first_unemitted_start_or(f, prev_end, elem_span.start)
			if _has_blank_line_between(f.src, f.base_offset, prev_end, next_target) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		ign_r, _, _ := _emit_comments_in_range(f, prev_end, elem_span.start, .Leading)
		ign_l := _emit_leading_comments(f, elem_ptr, elem_span.start)

		// ASI safety in class bodies: keep `;` if next member starts with `[` or `*`,
		// or if this element is a bare property named like a contextual modifier (`static`, `get`, `async`, etc.).
		force_semi := false
		if f.opts.semicolons == .As_Needed && i + 1 < n {
			force_semi = _class_element_starts_with_bracket_or_star(body.body[i + 1]) ||
				_class_element_is_bare_modifier_field(f, elem)
		}

		if ign_r || ign_l {
			_emit_ignored_node(f, elem_span)
		} else {
			_emit_class_element(f, elem, force_semi)
		}

		_ = _emit_stmt_trailing_comments(f, elem_ptr, elem_span.end)
		prev_end = elem_span.end
	}

	close_pos := body.span.end - 1 if body.span.end > body.span.start else body.span.end
	if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
		ir.doc_hardline(&f.b)
		_emit_dangling_comment_lines(f, prev_end, close_pos)
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "}")
}

@(private = "file")
_emit_class_element :: proc "contextless" (f: ^Formatter, elem: ast.Class_Element, force_semi: bool) {
	switch e in elem {
	case ^ast.Static_Block:
		ir.doc_text(&f.b, "static ")
		if len(e.body) == 0 || _all_commentless_empty_stmts(f, e.body, e.span.start + 6) {
			brace_pos := _find_byte_in_range(f, e.span.start + 6, e.span.end, '{')
			_emit_empty_delimited(f, "{", "}", sp.from_bounds(brace_pos, e.span.end))
			return
		}
		brace_pos := _find_byte_in_range(f, e.span.start + 6, e.span.end, '{')
		ir.doc_text(&f.b, "{")
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_hardline(&f.b)
		_, prev_end := _emit_directives_and_stmts(f, nil, e.body, brace_pos + 1, e.span.end - 1, false)
		close_pos := e.span.end - 1 if e.span.end > e.span.start else e.span.end
		if _has_unemitted_comment_in_range(f, prev_end, close_pos) {
			ir.doc_hardline(&f.b)
			_emit_dangling_comment_lines(f, prev_end, close_pos)
		}
		ir.doc_indent_end(&f.b, ind)
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, "}")

	case ^ast.Method_Definition:
		for dec in e.decorators {
			_emit_decorator(f, dec, inline = false)
		}
		_emit_ts_accessibility(f, e.accessibility)
		if .Static in e.flags {
			ir.doc_text(&f.b, "static ")
		}
		if .Override in e.flags {
			ir.doc_text(&f.b, "override ")
		}
		if .Abstract in e.flags {
			ir.doc_text(&f.b, "abstract ")
		}
		if e.value != nil && (.Async in e.value.flags) {
			ir.doc_text(&f.b, "async ")
		}
		switch e.kind {
		case .Get:
			ir.doc_text(&f.b, "get ")
		case .Set:
			ir.doc_text(&f.b, "set ")
		case .Method, .Constructor:
		}
		if e.value != nil && (.Generator in e.value.flags) {
			ir.doc_text(&f.b, "*")
		}
		_emit_property_key(f, e.key, .Computed in e.flags)
		if .Optional in e.flags {
			ir.doc_text(&f.b, "?")
		}
		if e.value != nil {
			if e.value.type_parameters != nil {
				_emit_ts_type_parameter_declaration(f, e.value.type_parameters, force_tsx_comma = false)
			}
			_emit_formal_parameters(f, e.value.params, e.value.this_param)
			if e.value.return_type != nil {
				ir.doc_text(&f.b, ": ")
				_emit_ts_type(f, e.value.return_type)
			}
			if e.value.body != nil {
				ir.doc_space(&f.b)
				_emit_function_body(f, e.value.body)
			} else if force_semi {
				ir.doc_text(&f.b, ";")
			} else {
				_emit_semi(f)
			}
		}

	case ^ast.Property_Definition:
		for dec in e.decorators {
			_emit_decorator(f, dec, inline = false)
		}
		if .Declare in e.flags {
			ir.doc_text(&f.b, "declare ")
		}
		_emit_ts_accessibility(f, e.accessibility)
		if .Static in e.flags {
			ir.doc_text(&f.b, "static ")
		}
		if .Override in e.flags {
			ir.doc_text(&f.b, "override ")
		}
		if .Abstract in e.flags {
			ir.doc_text(&f.b, "abstract ")
		}
		if .Readonly in e.flags {
			ir.doc_text(&f.b, "readonly ")
		}
		_emit_property_key(f, e.key, .Computed in e.flags)
		if .Optional in e.flags {
			ir.doc_text(&f.b, "?")
		} else if .Definite in e.flags {
			ir.doc_text(&f.b, "!")
		}
		if e.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, e.type_annotation)
		}
		if e.value != nil {
			ir.doc_text(&f.b, " = ")
			_emit_expr_allow_assign(f, e.value)
		}
		if force_semi {
			ir.doc_text(&f.b, ";")
		} else {
			_emit_semi(f)
		}

	case ^ast.Accessor_Property:
		for dec in e.decorators {
			_emit_decorator(f, dec, inline = false)
		}
		if .Declare in e.flags {
			ir.doc_text(&f.b, "declare ")
		}
		_emit_ts_accessibility(f, e.accessibility)
		if .Static in e.flags {
			ir.doc_text(&f.b, "static ")
		}
		if .Override in e.flags {
			ir.doc_text(&f.b, "override ")
		}
		if .Abstract in e.flags {
			ir.doc_text(&f.b, "abstract ")
		}
		ir.doc_text(&f.b, "accessor ")
		_emit_property_key(f, e.key, .Computed in e.flags)
		if .Optional in e.flags {
			ir.doc_text(&f.b, "?")
		} else if .Definite in e.flags {
			ir.doc_text(&f.b, "!")
		}
		if e.type_annotation != nil {
			ir.doc_text(&f.b, ": ")
			_emit_ts_type(f, e.type_annotation)
		}
		if e.value != nil {
			ir.doc_text(&f.b, " = ")
			_emit_expr_allow_assign(f, e.value)
		}
		if force_semi {
			ir.doc_text(&f.b, ";")
		} else {
			_emit_semi(f)
		}

	case ^ast.Ts_Index_Signature:
		_emit_ts_index_signature(f, e, force_semi || f.opts.semicolons == .Always)
	}
}

@(private = "file", require_results)
_class_element_is_bare_modifier_field :: proc "contextless" (f: ^Formatter, elem: ast.Class_Element) -> bool {
	prop, ok := elem.(^ast.Property_Definition)
	if !ok || prop == nil {
		return false
	}
	if prop.value != nil || prop.type_annotation != nil || (.Computed in prop.flags) || (.Optional in prop.flags) || (.Definite in prop.flags) {
		return false
	}
	id, is_id := prop.key.(^ast.Ident_Name)
	if !is_id || id == nil {
		return false
	}
	name := _ident_text(f, id.span, id.name)
	switch name {
	case "static", "accessor", "abstract", "declare", "override", "readonly", "public", "private", "protected", "get", "set", "async":
		return true
	}
	return false
}

@(private = "file", require_results)
_class_element_starts_with_bracket_or_star :: proc "contextless" (elem: ast.Class_Element) -> bool {
	switch e in elem {
	case ^ast.Static_Block:
		return false
	case ^ast.Ts_Index_Signature:
		return !e.readonly && !e.static
	case ^ast.Property_Definition:
		if len(e.decorators) > 0 || e.accessibility != .None {
			return false
		}
		if (.Declare in e.flags) || (.Static in e.flags) || (.Override in e.flags) || (.Abstract in e.flags) || (.Readonly in e.flags) {
			return false
		}
		return .Computed in e.flags
	case ^ast.Accessor_Property:
		return false
	case ^ast.Method_Definition:
		if len(e.decorators) > 0 || e.accessibility != .None {
			return false
		}
		if (.Static in e.flags) || (.Override in e.flags) || (.Abstract in e.flags) {
			return false
		}
		if e.value != nil && (.Async in e.value.flags) {
			return false
		}
		if e.kind == .Get || e.kind == .Set {
			return false
		}
		if e.value != nil && (.Generator in e.value.flags) {
			return true
		}
		return .Computed in e.flags
	}
	return false
}

// =============================================================================
// ES Modules (import / export)
// =============================================================================

@(private = "package")
_emit_import_declaration :: proc "contextless" (f: ^Formatter, imp: ^ast.Import_Declaration) {
	ir.doc_text(&f.b, "import")
	if imp.import_kind == .Type {
		ir.doc_text(&f.b, " type")
	}
	switch imp.phase {
	case .None:
	case .Source:
		ir.doc_text(&f.b, " source")
	case .Defer:
		ir.doc_text(&f.b, " defer")
	}

	if len(imp.specifiers) == 0 {
		// Distinguish `import {} from "mod"` from side-effect `import "mod"`.
		has_braces := false
		if imp.source != nil {
			has_braces = _find_byte_in_range(f, imp.span.start + 6, imp.source.span.start, '{') < imp.source.span.start
		}
		if has_braces {
			ir.doc_text(&f.b, " {} from ")
		} else {
			ir.doc_space(&f.b)
		}
		_emit_string_literal(f, imp.source)
		if imp.with_clause != nil {
			ir.doc_space(&f.b)
			_emit_with_clause(f, imp.with_clause)
		}
		_emit_semi(f)
		return
	}

	ir.doc_space(&f.b)

	// Partition specifiers into default, namespace, and named.
	def_spec: ^ast.Import_Default_Specifier = nil
	ns_spec: ^ast.Import_Namespace_Specifier = nil
	named_count := 0
	for spec in imp.specifiers {
		switch sp_node in spec {
		case ^ast.Import_Default_Specifier:
			def_spec = sp_node
		case ^ast.Import_Namespace_Specifier:
			ns_spec = sp_node
		case ^ast.Import_Specifier:
			named_count += 1
		}
	}

	emitted_part := false
	if def_spec != nil {
		_ = _emit_leading_comments(f, rawptr(def_spec), def_spec.span.start)
		_emit_binding_ident(f, def_spec.local)
		_ = _emit_trailing_comments(f, rawptr(def_spec))
		emitted_part = true
	}

	if ns_spec != nil {
		if emitted_part {
			ir.doc_text(&f.b, ", ")
		}
		_ = _emit_leading_comments(f, rawptr(ns_spec), ns_spec.span.start)
		ir.doc_text(&f.b, "* as ")
		_emit_binding_ident(f, ns_spec.local)
		_ = _emit_trailing_comments(f, rawptr(ns_spec))
		emitted_part = true
	}

	if named_count > 0 {
		if emitted_part {
			ir.doc_text(&f.b, ", ")
		}
		if !_try_emit_sorted_named_specifiers(f, imp, named_count) {
			g := ir.doc_group_begin(&f.b)
			ir.doc_text(&f.b, "{")
			ind := ir.doc_indent_begin(&f.b)
			ir.doc_line(&f.b)
			first := true
			for spec in imp.specifiers {
				named, ok := spec.(^ast.Import_Specifier)
				if !ok || named == nil {
					continue
				}
				if !first {
					ir.doc_text(&f.b, ",")
					ir.doc_line(&f.b)
				}
				_ = _emit_leading_comments(f, rawptr(named), named.span.start)
				if named.import_kind == .Type {
					ir.doc_text(&f.b, "type ")
				}
				if _import_spec_is_shorthand(f, named) {
					_emit_binding_ident(f, named.local)
				} else {
					_emit_module_export_name(f, named.imported)
					ir.doc_text(&f.b, " as ")
					_emit_binding_ident(f, named.local)
				}
				_ = _emit_trailing_comments(f, rawptr(named))
				first = false
			}
			_emit_trailing_comma(f, g.id)
			ir.doc_indent_end(&f.b, ind)
			ir.doc_line(&f.b)
			ir.doc_text(&f.b, "}")
			ir.doc_group_end(&f.b, g)
		}
	}

	ir.doc_text(&f.b, " from ")
	_emit_string_literal(f, imp.source)
	if imp.with_clause != nil {
		ir.doc_space(&f.b)
		_emit_with_clause(f, imp.with_clause)
	}
	_emit_semi(f)
}

@(private = "file")
_emit_with_clause :: proc "contextless" (f: ^Formatter, wc: ^ast.With_Clause) {
	if wc == nil {
		return
	}
	if wc.keyword == .Assert {
		ir.doc_text(&f.b, "assert ")
	} else {
		ir.doc_text(&f.b, "with ")
	}
	if len(wc.with_entries) == 0 {
		ir.doc_text(&f.b, "{}")
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)
	for entry, i in wc.with_entries {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		switch k in entry.key {
		case ^ast.Ident_Name:
			ir.doc_text(&f.b, k.name)
		case ^ast.String_Literal:
			_emit_string_literal(f, k)
		}
		ir.doc_text(&f.b, ": ")
		_emit_string_literal(f, entry.value)
	}
	_emit_trailing_comma(f, g.id)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_export_declaration :: proc "contextless" (f: ^Formatter, exp: ^ast.Export_Declaration) {
	// Handle `@dec export class C {}` where decorators precede `export`.
	skip_cls_decs := false
	if cls, is_cls := exp.declaration.(^ast.Class_Node); is_cls && cls != nil && len(cls.decorators) > 0 {
		if cls.decorators[0].span.start <= exp.span.start {
			for dec in cls.decorators {
				_emit_decorator(f, dec, inline = false)
			}
			skip_cls_decs = true
		}
	}

	ir.doc_text(&f.b, "export ")
	if exp.export_kind == .Type {
		ir.doc_text(&f.b, "type ")
	}

	switch d in exp.declaration {
	case ^ast.Variable_Declaration:
		_emit_variable_declaration(f, d, emit_semi = true)
	case ^ast.Function_Node:
		_emit_function(f, d, is_method = false)
	case ^ast.Class_Node:
		_emit_class(f, d, skip_decorators = skip_cls_decs)
	case ^ast.Ts_Enum_Declaration:
		_emit_ts_enum_declaration(f, d)
	case ^ast.Ts_Type_Alias_Declaration:
		_emit_ts_type_alias_declaration(f, d)
	case ^ast.Ts_Interface_Declaration:
		_emit_ts_interface_declaration(f, d)
	case ^ast.Ts_Module_Declaration:
		_emit_ts_module_declaration(f, d)
	case ^ast.Ts_Import_Equals_Declaration:
		_emit_ts_import_equals_declaration(f, d)
	}
}

@(private = "file")
_emit_export_named_declaration :: proc "contextless" (f: ^Formatter, exp: ^ast.Export_Named_Declaration) {
	ir.doc_text(&f.b, "export ")
	if exp.export_kind == .Type {
		ir.doc_text(&f.b, "type ")
	}
	_emit_export_specifiers(f, exp.specifiers, exp.span)
	_emit_semi(f)
}

@(private = "file")
_emit_export_from_declaration :: proc "contextless" (f: ^Formatter, exp: ^ast.Export_From_Declaration) {
	ir.doc_text(&f.b, "export ")
	if exp.export_kind == .Type {
		ir.doc_text(&f.b, "type ")
	}
	_emit_export_specifiers(f, exp.specifiers, exp.span)
	ir.doc_text(&f.b, " from ")
	_emit_string_literal(f, exp.source)
	if exp.with_clause != nil {
		ir.doc_space(&f.b)
		_emit_with_clause(f, exp.with_clause)
	}
	_emit_semi(f)
}

@(private = "file")
_emit_export_specifiers :: proc "contextless" (
	f: ^Formatter,
	specs: []^ast.Export_Specifier,
	parent_span: sp.Span,
) {
	if len(specs) == 0 {
		brace_s := _find_byte_in_range(f, parent_span.start, parent_span.end, '{')
		brace_e := _find_byte_in_range(f, brace_s, parent_span.end, '}')
		if brace_s < brace_e {
			_emit_empty_delimited(f, "{", "}", sp.from_bounds(brace_s, brace_e + 1))
		} else {
			ir.doc_text(&f.b, "{}")
		}
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)
	for spec, i in specs {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_ = _emit_leading_comments(f, rawptr(spec), spec.span.start)
		if spec.export_kind == .Type {
			ir.doc_text(&f.b, "type ")
		}
		if _export_spec_is_shorthand(f, spec) {
			_emit_module_export_name(f, spec.local)
		} else {
			_emit_module_export_name(f, spec.local)
			ir.doc_text(&f.b, " as ")
			_emit_module_export_name(f, spec.exported)
		}
		_ = _emit_trailing_comments(f, rawptr(spec))
	}
	_emit_trailing_comma(f, g.id)
	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_export_default_declaration :: proc "contextless" (f: ^Formatter, exp: ^ast.Export_Default_Declaration) {
	skip_cls_decs := false
	if cls, is_cls := exp.declaration.(^ast.Class_Node); is_cls && cls != nil && len(cls.decorators) > 0 {
		if cls.decorators[0].span.start <= exp.span.start {
			for dec in cls.decorators {
				_emit_decorator(f, dec, inline = false)
			}
			skip_cls_decs = true
		}
	}

	ir.doc_text(&f.b, "export default ")
	switch d in exp.declaration {
	case ^ast.Function_Node:
		_emit_function(f, d, is_method = false)
	case ^ast.Class_Node:
		_emit_class(f, d, skip_decorators = skip_cls_decs)
	case ^ast.Ts_Interface_Declaration:
		_emit_ts_interface_declaration(f, d)
	case ast.Expr:
		inner := _unwrap_parens_peek(d)
		needs_paren := false
		#partial switch _ in inner {
		case ^ast.Sequence_Expr, ^ast.Function_Node, ^ast.Class_Node:
			needs_paren = true
		}
		_emit_child_expr(f, d, wrap_parens = needs_paren)
		_emit_semi(f)
	}
}

@(private = "file")
_emit_export_all_declaration :: proc "contextless" (f: ^Formatter, exp: ^ast.Export_All_Declaration) {
	ir.doc_text(&f.b, "export ")
	if exp.export_kind == .Type {
		ir.doc_text(&f.b, "type ")
	}
	ir.doc_text(&f.b, "*")
	if exp.exported != nil {
		ir.doc_text(&f.b, " as ")
		_emit_module_export_name(f, exp.exported)
	}
	ir.doc_text(&f.b, " from ")
	_emit_string_literal(f, exp.source)
	if exp.with_clause != nil {
		ir.doc_space(&f.b)
		_emit_with_clause(f, exp.with_clause)
	}
	_emit_semi(f)
}

@(private = "package")
_emit_module_export_name :: proc "contextless" (f: ^Formatter, m: ast.Module_Export_Name) {
	switch x in m {
	case ^ast.Ident_Name:
		ir.doc_text(&f.b, _ident_text(f, x.span, x.name))
	case ^ast.Ident_Ref:
		ir.doc_text(&f.b, _ident_text(f, x.span, x.name))
	case ^ast.String_Literal:
		_emit_string_literal(f, x)
	}
}

@(private = "package", require_results)
_import_spec_is_shorthand :: proc "contextless" (f: ^Formatter, spec: ^ast.Import_Specifier) -> bool {
	if spec.local == nil {
		return false
	}
	local_text := _ident_text(f, spec.local.span, spec.local.name)
	switch imp in spec.imported {
	case ^ast.Ident_Name:
		return imp != nil && _ident_text(f, imp.span, imp.name) == local_text
	case ^ast.Ident_Ref:
		return imp != nil && _ident_text(f, imp.span, imp.name) == local_text
	case ^ast.String_Literal:
		return false
	}
	return false
}

@(private = "file", require_results)
_export_spec_is_shorthand :: proc "contextless" (f: ^Formatter, spec: ^ast.Export_Specifier) -> bool {
	local_name: string
	switch l in spec.local {
	case ^ast.Ident_Name:
		if l == nil {
			return false
		}
		local_name = _ident_text(f, l.span, l.name)
	case ^ast.Ident_Ref:
		if l == nil {
			return false
		}
		local_name = _ident_text(f, l.span, l.name)
	case ^ast.String_Literal:
		return false
	}
	switch e in spec.exported {
	case ^ast.Ident_Name:
		return e != nil && _ident_text(f, e.span, e.name) == local_name
	case ^ast.Ident_Ref:
		return e != nil && _ident_text(f, e.span, e.name) == local_name
	case ^ast.String_Literal:
		return false
	}
	return false
}

// =============================================================================
// Binding Patterns & Assignment Targets
// =============================================================================

@(private = "package")
_emit_binding_ident :: proc "contextless" (f: ^Formatter, id: ^ast.Binding_Ident) {
	if id == nil {
		return
	}
	_ = _emit_leading_comments(f, rawptr(id), id.span.start, inline_only = true)
	ir.doc_text(&f.b, _ident_text(f, id.span, id.name))
	_ = _emit_trailing_comments(f, rawptr(id))
}

@(private = "package")
_emit_label_ident :: proc "contextless" (f: ^Formatter, id: ^ast.Label_Ident) {
	if id == nil {
		return
	}
	ir.doc_text(&f.b, _ident_text(f, id.span, id.name))
}

@(private = "package")
_emit_binding_pattern :: proc "contextless" (f: ^Formatter, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, p.span))
	case ^ast.Binding_Ident:
		_emit_binding_ident(f, p)
	case ^ast.Assignment_Pattern:
		_emit_binding_pattern(f, p.left)
		ir.doc_text(&f.b, " = ")
		if f.in_for_init && _expr_contains_top_level_in(p.right) {
			prev_for_init := f.in_for_init
			f.in_for_init = false
			_emit_child_expr(f, p.right, wrap_parens = true)
			f.in_for_init = prev_for_init
		} else {
			_emit_expr_allow_assign(f, p.right)
		}
	case ^ast.Object_Pattern:
		_emit_object_pattern(f, p)
	case ^ast.Array_Pattern:
		_emit_array_pattern(f, p)
	}
}

@(private = "file")
_emit_object_pattern :: proc "contextless" (f: ^Formatter, obj: ^ast.Object_Pattern) {
	if len(obj.properties) == 0 && obj.rest == nil {
		_emit_empty_delimited(f, "{", "}", obj.span)
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)

	for &prop, i in obj.properties {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_ = _emit_leading_comments(f, rawptr(&prop), prop.span.start)
		if prop.shorthand {
			_emit_binding_pattern(f, prop.value)
		} else {
			_emit_property_key(f, ast.binding_property_key(&prop), prop.computed)
			ir.doc_text(&f.b, ": ")
			_emit_binding_pattern(f, prop.value)
		}
		_ = _emit_trailing_comments(f, rawptr(&prop))
	}

	if obj.rest != nil {
		if len(obj.properties) > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_ = _emit_leading_comments(f, rawptr(obj.rest), obj.rest.span.start)
		ir.doc_text(&f.b, "...")
		_emit_binding_pattern(f, obj.rest.argument)
		_ = _emit_trailing_comments(f, rawptr(obj.rest))
	} else {
		_emit_trailing_comma(f, g.id)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_array_pattern :: proc "contextless" (f: ^Formatter, arr: ^ast.Array_Pattern) {
	if len(arr.elements) == 0 && arr.rest == nil {
		_emit_empty_delimited(f, "[", "]", arr.span)
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "[")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	n := len(arr.elements)
	last_is_elision := false
	for elem, i in arr.elements {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		switch el in elem {
		case ^ast.Elision:
			last_is_elision = true
		case ast.Binding_Pattern:
			_emit_binding_pattern(f, el)
			last_is_elision = false
		}
	}

	if arr.rest != nil {
		if n > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_ = _emit_leading_comments(f, rawptr(arr.rest), arr.rest.span.start)
		ir.doc_text(&f.b, "...")
		_emit_binding_pattern(f, arr.rest.argument)
		_ = _emit_trailing_comments(f, rawptr(arr.rest))
	} else if last_is_elision {
		// Trailing elision always requires an explicit comma!
		ir.doc_text(&f.b, ",")
	} else {
		_emit_trailing_comma(f, g.id)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	ir.doc_group_end(&f.b, g)
}

@(private = "package")
_emit_assign_target :: proc "contextless" (f: ^Formatter, target: ast.Assign_Target) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, t.span))
	case ^ast.Ident_Ref:
		_emit_expr(f, t)
	case ^ast.Computed_Member_Expr:
		_emit_expr(f, t)
	case ^ast.Static_Member_Expr:
		_emit_expr(f, t)
	case ^ast.Private_Field_Expr:
		_emit_expr(f, t)
	case ^ast.Ts_As_Expr:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	case ^ast.Ts_Satisfies_Expr:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	case ^ast.Ts_Non_Null_Expr:
		_emit_expr(f, t)
	case ^ast.Ts_Type_Assertion:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	case ^ast.Array_Assign_Target:
		_emit_array_assign_target(f, t)
	case ^ast.Object_Assign_Target:
		_emit_object_assign_target(f, t)
	}
}

@(private = "package")
_emit_simple_assign_target :: proc "contextless" (f: ^Formatter, target: ast.Simple_Assign_Target) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		f.saw_invalid_node = true
		ir.doc_text(&f.b, _slice(f, t.span))
	case ^ast.Ident_Ref:
		_emit_expr(f, t)
	case ^ast.Computed_Member_Expr:
		_emit_expr(f, t)
	case ^ast.Static_Member_Expr:
		_emit_expr(f, t)
	case ^ast.Private_Field_Expr:
		_emit_expr(f, t)
	case ^ast.Ts_As_Expr:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	case ^ast.Ts_Satisfies_Expr:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	case ^ast.Ts_Non_Null_Expr:
		_emit_expr(f, t)
	case ^ast.Ts_Type_Assertion:
		ir.doc_text(&f.b, "(")
		_emit_expr(f, t)
		ir.doc_text(&f.b, ")")
	}
}

@(private = "file")
_emit_array_assign_target :: proc "contextless" (f: ^Formatter, arr: ^ast.Array_Assign_Target) {
	if len(arr.elements) == 0 && arr.rest == nil {
		_emit_empty_delimited(f, "[", "]", arr.span)
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "[")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)

	last_is_elision := false
	for elem, i in arr.elements {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		switch el in elem {
		case ^ast.Elision:
			last_is_elision = true
		case ^ast.Assign_Target_With_Default:
			_emit_assign_target(f, el.binding)
			ir.doc_text(&f.b, " = ")
			_emit_expr_allow_assign(f, el.init)
			last_is_elision = false
		case ast.Assign_Target:
			_emit_assign_target(f, el)
			last_is_elision = false
		}
	}

	if arr.rest != nil {
		if len(arr.elements) > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		ir.doc_text(&f.b, "...")
		_emit_assign_target(f, arr.rest.target)
	} else if last_is_elision {
		ir.doc_text(&f.b, ",")
	} else {
		_emit_trailing_comma(f, g.id)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_object_assign_target :: proc "contextless" (f: ^Formatter, obj: ^ast.Object_Assign_Target) {
	if len(obj.properties) == 0 && obj.rest == nil {
		_emit_empty_delimited(f, "{", "}", obj.span)
		return
	}
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_line(&f.b)

	for prop, i in obj.properties {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		switch p in prop {
		case ^ast.Assign_Target_Property_Ident:
			_emit_expr(f, p.binding)
			if p.init != nil {
				ir.doc_text(&f.b, " = ")
				_emit_expr_allow_assign(f, p.init)
			}
		case ^ast.Assign_Target_Property_Property:
			_emit_property_key(f, p.name, p.computed)
			ir.doc_text(&f.b, ": ")
			switch b in p.binding {
			case ^ast.Assign_Target_With_Default:
				_emit_assign_target(f, b.binding)
				ir.doc_text(&f.b, " = ")
				_emit_expr_allow_assign(f, b.init)
			case ast.Assign_Target:
				_emit_assign_target(f, b)
			}
		}
	}

	if obj.rest != nil {
		if len(obj.properties) > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		ir.doc_text(&f.b, "...")
		_emit_assign_target(f, obj.rest.target)
	} else {
		_emit_trailing_comma(f, g.id)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

// =============================================================================
// ASI Safety & Statement Helpers
// =============================================================================

@(private = "file", require_results)
_stmt_ends_without_semi_in_as_needed :: proc "contextless" (stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	switch s in stmt {
	case ^ast.Block_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.Switch_Stmt,
	     ^ast.Try_Stmt,
	     ^ast.Class_Node,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Invalid_Stmt:
		return false
	case ^ast.Function_Node:
		return s.body == nil
	case ^ast.Ts_Module_Declaration:
		return s.body == nil
	case ^ast.If_Stmt:
		if s.alternate != nil {
			return _stmt_ends_without_semi_in_as_needed(s.alternate)
		}
		return _stmt_ends_without_semi_in_as_needed(s.consequent)
	case ^ast.While_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.For_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.For_In_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.For_Of_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.With_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.Labeled_Stmt:
		return _stmt_ends_without_semi_in_as_needed(s.body)
	case ^ast.Export_Declaration:
		switch d in s.declaration {
		case ^ast.Variable_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Import_Equals_Declaration:
			return true
		case ^ast.Function_Node:
			return d.body == nil
		case ^ast.Ts_Module_Declaration:
			return d.body == nil
		case ^ast.Class_Node, ^ast.Ts_Enum_Declaration, ^ast.Ts_Interface_Declaration:
			return false
		}
		return false
	case ^ast.Export_Default_Declaration:
		switch d in s.declaration {
		case ^ast.Function_Node:
			return d.body == nil
		case ^ast.Class_Node, ^ast.Ts_Interface_Declaration:
			return false
		case ast.Expr:
			return true
		}
		return false
	case ^ast.Expr_Stmt,
	     ^ast.Variable_Declaration,
	     ^ast.Do_While_Stmt,
	     ^ast.Continue_Stmt,
	     ^ast.Break_Stmt,
	     ^ast.Return_Stmt,
	     ^ast.Throw_Stmt,
	     ^ast.Debugger_Stmt,
	     ^ast.Import_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Ts_Export_Assignment,
	     ^ast.Ts_Namespace_Export_Declaration:
		return true
	}
	return false
}

@(private = "file", require_results)
_stmt_needs_leading_semi :: proc "contextless" (f: ^Formatter, stmt: ast.Stmt, ignored: bool) -> bool {
	if ignored {
		raw := _slice(f, _stmt_effective_span(stmt))
		if len(raw) == 0 {
			return false
		}
		c := raw[0]
		return c == '(' || c == '[' || c == '`' || c == '/' || c == '+' || c == '-' || c == '<'
	}
	es, is_es := stmt.(^ast.Expr_Stmt)
	if !is_es || es == nil {
		return false
	}
	inner := _unwrap_parens_peek(es.expression)
	if _expr_needs_parens_in_expr_stmt(inner) {
		return true
	}
	return _expr_starts_with_asi_hazard(inner)
}

@(private = "package", require_results)
_stmt_effective_span :: proc "contextless" (stmt: ast.Stmt) -> sp.Span {
	span := ast.stmt_span(stmt)
	#partial switch s in stmt {
	case ^ast.Export_Declaration:
		if cls, ok := s.declaration.(^ast.Class_Node); ok && cls != nil && len(cls.decorators) > 0 {
			if cls.decorators[0].span.start < span.start {
				span.start = cls.decorators[0].span.start
			}
		}
	case ^ast.Export_Default_Declaration:
		if cls, ok := s.declaration.(^ast.Class_Node); ok && cls != nil && len(cls.decorators) > 0 {
			if cls.decorators[0].span.start < span.start {
				span.start = cls.decorators[0].span.start
			}
		}
	}
	return span
}

@(private = "file", require_results)
_all_commentless_empty_stmts :: proc "contextless" (f: ^Formatter, stmts: []ast.Stmt, prev_end: u32) -> bool {
	cur := prev_end
	for s in stmts {
		if _, is_empty := s.(^ast.Empty_Stmt); !is_empty {
			return false
		}
		ptr := ast.stmt_rawptr(s)
		span := ast.stmt_span(s)
		if _node_has_any_unemitted_comments(f, ptr) || _has_unemitted_comment_in_range(f, cur, span.start) {
			return false
		}
		cur = span.end
	}
	return true
}

@(private = "package", require_results)
_node_has_any_unemitted_comments :: proc "contextless" (f: ^Formatter, ptr: rawptr) -> bool {
	if ptr == nil || f.comment_table == nil || len(f.comments) == 0 {
		return false
	}
	for pl in ast.Comment_Placement {
		indices := ast.node_comments(f.comment_table, ptr, pl)
		for ci in indices {
			if int(ci) < len(f.emitted_comments) && !f.emitted_comments[ci] {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_first_unemitted_start_or :: proc "contextless" (f: ^Formatter, prev_end: u32, fallback: u32) -> u32 {
	if len(f.comments) == 0 || prev_end >= fallback {
		return fallback
	}
	idx := _lower_bound_comment(f.comments, prev_end)
	for i := idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= fallback {
			break
		}
		if c.span.end <= fallback && !f.emitted_comments[i] {
			return c.span.start
		}
	}
	return fallback
}

@(private = "package", require_results)
_find_byte_in_range :: proc "contextless" (f: ^Formatter, start_off: u32, end_off: u32, target: u8) -> u32 #no_bounds_check {
	if end_off <= start_off || start_off < f.base_offset {
		return end_off
	}
	n := u32(len(f.src))
	lo := min(start_off - f.base_offset, n)
	hi := min(end_off - f.base_offset, n)
	bytes := transmute([]u8)f.src
	ci := _lower_bound_comment(f.comments, start_off)
	pos := lo
	for pos < hi {
		abs_pos := pos + f.base_offset
		for ci < len(f.comments) && f.comments[ci].span.end <= abs_pos {
			ci += 1
		}
		if ci < len(f.comments) && f.comments[ci].span.start <= abs_pos {
			end_rel := f.comments[ci].span.end - f.base_offset
			pos = min(end_rel, hi)
			continue
		}
		if bytes[pos] == target {
			return abs_pos
		}
		pos += 1
	}
	return end_off
}

@(private = "package", require_results)
_find_keyword_in_range :: proc "contextless" (
	f: ^Formatter,
	start_off: u32,
	end_off: u32,
	kw: string,
) -> u32 #no_bounds_check {
	if end_off <= start_off || start_off < f.base_offset || len(kw) == 0 {
		return end_off
	}
	n := u32(len(f.src))
	lo := min(start_off - f.base_offset, n)
	hi := min(end_off - f.base_offset, n)
	kw_len := u32(len(kw))
	bytes := transmute([]u8)f.src
	kw_bytes := transmute([]u8)kw
	ci := _lower_bound_comment(f.comments, start_off)
	pos := lo
	for pos + kw_len <= hi {
		abs_pos := pos + f.base_offset
		for ci < len(f.comments) && f.comments[ci].span.end <= abs_pos {
			ci += 1
		}
		if ci < len(f.comments) && f.comments[ci].span.start <= abs_pos {
			end_rel := f.comments[ci].span.end - f.base_offset
			pos = min(end_rel, hi)
			continue
		}
		if bytes[pos] == kw_bytes[0] {
			matched := true
			for j in u32(1) ..< kw_len {
				if bytes[pos + j] != kw_bytes[j] {
					matched = false
					break
				}
			}
			if matched {
				return abs_pos
			}
		}
		pos += 1
	}
	return end_off
}

@(private = "package", require_results)
_detect_detached_semi :: proc "contextless" (f: ^Formatter, stmt_span: sp.Span) -> (has_detached: bool, code_end: u32, semi_pos: u32) #no_bounds_check {
	raw := _slice(f, stmt_span)
	if len(raw) == 0 || raw[len(raw) - 1] != ';' || stmt_span.end <= stmt_span.start || stmt_span.start < f.base_offset {
		return false, stmt_span.end, stmt_span.end
	}
	semi_pos = stmt_span.end - 1
	p := semi_pos - f.base_offset
	min_p := stmt_span.start - f.base_offset
	bytes := transmute([]u8)f.src
	for p > min_p {
		c := bytes[p - 1]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p -= 1
			continue
		}
		abs_p := p + f.base_offset
		hit_comment := false
		if len(f.comments) > 0 {
			ci := _lower_bound_comment(f.comments, abs_p)
			for k := ci - 1; k >= 0; k -= 1 {
				if f.comments[k].span.end == abs_p && f.comments[k].span.start >= stmt_span.start {
					p = f.comments[k].span.start - f.base_offset
					hit_comment = true
					break
				}
				if f.comments[k].span.end < abs_p {
					break
				}
			}
		}
		if !hit_comment {
			break
		}
	}
	code_end = p + f.base_offset
	if _has_newline_between(f.src, f.base_offset, code_end, semi_pos) {
		return true, code_end, semi_pos
	}
	return false, stmt_span.end, semi_pos
}

@(private = "package", require_results)
_detached_same_line_end :: proc "contextless" (f: ^Formatter, code_end: u32, semi_pos: u32) -> u32 {
	end_pos := code_end
	if len(f.comments) == 0 {
		return end_pos
	}
	idx := _lower_bound_comment(f.comments, code_end)
	for i := idx; i < len(f.comments); i += 1 {
		cm := f.comments[i]
		if cm.span.start >= semi_pos {
			break
		}
		if cm.span.end <= semi_pos {
			if _has_newline_between(f.src, f.base_offset, end_pos, cm.span.start) {
				break
			}
			end_pos = cm.span.end
		}
	}
	return end_pos
}

@(private = "file", require_results)
_finalize_stmt_trailing :: proc "contextless" (
	f: ^Formatter,
	stmt_ptr: rawptr,
	stmt_span: sp.Span,
	has_detached: bool,
	code_end: u32,
) -> u32 {
	if has_detached {
		semi_pos := stmt_span.end - 1
		logical_end := code_end
		if len(f.comments) > 0 {
			idx := _lower_bound_comment(f.comments, code_end)
			for i := idx; i < len(f.comments); i += 1 {
				cm := f.comments[i]
				if cm.span.start >= semi_pos {
					break
				}
				if cm.span.end <= semi_pos {
					if _has_newline_between(f.src, f.base_offset, logical_end, cm.span.start) {
						break
					}
					if !f.emitted_comments[i] {
						if cm.kind == .Line {
							ls := ir.doc_line_suffix_begin(&f.b)
							ir.doc_space(&f.b)
							_ = _emit_comment_idx(f, u32(i))
							ir.doc_line_suffix_end(&f.b, ls)
							ir.doc_expand_parent(&f.b)
						} else {
							ir.doc_space(&f.b)
							_ = _emit_comment_idx(f, u32(i))
						}
					}
					logical_end = cm.span.end
				}
			}
		}
		// Only emit attached trailing comments that fall on or before `logical_end` (same line);
		// comments on later lines before the detached `;` belong to the next statement.
		prev_limit := f.comment_emit_limit
		if logical_end < f.comment_emit_limit {
			f.comment_emit_limit = logical_end
		}
		trailing_end := _emit_stmt_trailing_comments(f, stmt_ptr, logical_end)
		f.comment_emit_limit = prev_limit
		return max(logical_end, trailing_end)
	}
	return _emit_stmt_trailing_comments(f, stmt_ptr, stmt_span.end)
}

@(private = "file", require_results)
_class_element_rawptr :: proc "contextless" (c: ast.Class_Element) -> rawptr {
	switch x in c {
	case ^ast.Static_Block:
		return rawptr(x)
	case ^ast.Method_Definition:
		return rawptr(x)
	case ^ast.Property_Definition:
		return rawptr(x)
	case ^ast.Accessor_Property:
		return rawptr(x)
	case ^ast.Ts_Index_Signature:
		return rawptr(x)
	}
	return nil
}
