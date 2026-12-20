#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "base:runtime"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:syntax"

// Snapshot of parser/lexer/module/metadata state before a top-level statement in Unambiguous mode.
Statement_Checkpoint :: struct {
	parser_cp:                        Parser_Checkpoint,
	stmt_index:                       int,
	lexer_deferred_module_errors_len: int,
	ts_import_equals_len:             int,
	program_flags:                    syntax.Program_Flags,
	present_kinds:                    ast.Ast_Kind_Set,
	next_node_id:                     u32,
	recovery_count:                   u32,
	reported_ambient_statement:       bool,
	has_await_identifier:             bool,
}

// Capture state before parsing the top-level statement at `stmt_index`.
@(require_results)
statement_checkpoint :: proc "contextless" (p: ^Parser, stmt_index: int) -> Statement_Checkpoint {
	return Statement_Checkpoint{
		parser_cp                        = checkpoint(p),
		stmt_index                       = stmt_index,
		lexer_deferred_module_errors_len = len(p.lex.deferred_module_errors),
		ts_import_equals_len             = 0 if p.opts.skip_module_record else len(p.module_builder.record.ts_import_equals),
		program_flags                    = p.program_flags,
		present_kinds                    = p.present_kinds,
		next_node_id                     = p.next_node_id,
		recovery_count                   = p.recovery_count,
		reported_ambient_statement       = p.state.reported_ambient_statement,
		has_await_identifier             = false,
	}
}

// Append a top-level statement checkpoint (cold: only runs in Unambiguous mode after top-level `await`).
@(cold)
push_statement_checkpoint :: #force_no_inline proc "contextless" (p: ^Parser, cp: Statement_Checkpoint) {
	context = runtime.default_context()
	_, _ = append(&p.state.statement_checkpoints, cp)
}

// Toggle Context.Await and invalidate script/module-sensitive lookahead caches.
set_await_context :: proc "contextless" (p: ^Parser, val: bool) {
	if val {
		p.ctx += {.Await}
	} else {
		p.ctx -= {.Await}
	}
	if intrinsics.unlikely(len(p.state.not_parenthesized_arrow) > 0) {
		_clear_not_parenthesized_arrow_ctx(&p.state)
	}
	p.state.type_argument_lookahead = nil
}

@(private = "file", cold)
_clear_not_parenthesized_arrow_ctx :: #force_no_inline proc "contextless" (s: ^Parser_State) {
	context = runtime.default_context()
	clear(&s.not_parenthesized_arrow)
}

// Finalize Unambiguous top-level statements after at least one statement parsed `await` as an identifier.
// Implements the 3-way goal resolution (Module syntax found / Script errors -> retry as Module / Pure Script).
finish_top_level_statements :: #force_inline proc "contextless" (p: ^Parser, stmts: ^Small_Buf(ast.Stmt, $N)) {
	if intrinsics.unlikely(len(p.state.statement_checkpoints) > 0) {
		_finish_top_level_statements_cold(p, stmts)
	}
}

@(private = "file", cold)
_finish_top_level_statements_cold :: #force_no_inline proc "contextless" (
	p: ^Parser,
	stmts: ^Small_Buf(ast.Stmt, $N),
) {
	context = runtime.default_context()

	if p.oom_hit {
		clear(&p.state.statement_checkpoints)
		return
	}

	first_cp := p.state.statement_checkpoints[0]
	clear(&p.state.statement_checkpoints)

	// Path A: Module syntax was discovered after an earlier top-level `await` identifier.
	// Rewind cleanly to `first_cp` and reparse forward to EOF under `+.Await`.
	if p.state.has_module_syntax {
		_rewind_to_statement(p, first_cp, stmts)
		set_await_context(p, true)
		p.state.has_module_syntax = true
		if !p.opts.skip_module_record {
			p.module_builder.record.has_module_syntax = true
		}
		_parse_remaining_top_level_statements(p, stmts)
		// Preserve Module goal even if reparsing absorbed an `export` into a RegExp (e.g. `await /x; export {}; y/u`).
		p.state.has_module_syntax = true
		if !p.opts.skip_module_record {
			p.module_builder.record.has_module_syntax = true
		}
		return
	}

	// Path B: No module syntax found, but errors occurred since `first_cp`.
	// Speculatively retry from `first_cp` as a Module; commit iff module syntax appears or
	// parsing succeeds with zero errors (including deferred module errors such as HTML comments).
	if _has_script_errors_since(p, first_cp) {
		_retry_as_module(p, first_cp, stmts)
		return
	}

	// Path C: Pure Script — keep the first parse intact and run deferred ambient statement checks.
	if is_ts(p) && ctx_has_ambient(p.ctx) {
		slice := small_buf_slice(stmts)
		if first_cp.stmt_index < len(slice) {
			for stmt in slice[first_cp.stmt_index:] {
				check_ambient_statement(p, stmt)
			}
		}
	}
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file")
_Saved_Cover_Init :: struct {
	key: u32,
	val: Cover_Initialized_Name,
}

@(private = "file")
_Saved_Trailing_Comma :: struct {
	key: u32,
	val: sp.Span,
}

// Complete snapshot of first-parse output from `first_cp` onward so Path B can restore it verbatim
// if retrying as a Module also fails. All slices live in the parse arena `p.a`.
@(private = "file")
_First_Parse_Snapshot :: struct {
	stmts_tail:                     []ast.Stmt,
	diag_tail:                      []diag.Diagnostic,
	tokens_tail:                    []lexer.Token,
	first_token_in_stream:          lexer.Token,
	has_first_token_in_stream:      bool,
	comments_snap_start:            int,
	comments_snap:                  []lexer.Trivia_Comment,
	irregular_ws_tail:              []sp.Span,
	escaped_strings_tail:           []lexer.Escaped_String_Entry,
	escaped_templates_tail:         []lexer.Escaped_Template_Entry,
	lex_deferred_mod_tail:          []diag.Diagnostic,
	deferred_script_tail:           []diag.Diagnostic,
	deferred_module_tail:           []diag.Diagnostic,
	cover_initialized_names:        []_Saved_Cover_Init,
	trailing_commas:                []_Saved_Trailing_Comma,
	cover_parenthesized_tail:       []u32,
	parenthesized_targets_tail:     []Parenthesized_Target,
	dynamic_imports_tail:           []syntax.Dynamic_Import_Entry,
	import_metas_tail:              []sp.Span,
	ts_import_equals_tail:          []syntax.Ts_Import_Equals_Entry,
	end_lex_pos:                    u32,
	end_lex_host_brace_depth:       u32,
	end_lex_pending:                lexer.Pending_Flags,
	end_cur_tok:                    lexer.Token,
	end_prev_token_end:             u32,
	end_trivia_processed:           int,
	end_trivia_token_comments_start: u32,
	end_trivia_previous_token:      lexer.Token,
	end_trivia_annotation_comments: lexer.Annotation_Comments,
	fatal_error_set:                bool,
	fatal_diag:                     diag.Diagnostic,
	fatal_diag_pos:                 int,
	program_flags:                  syntax.Program_Flags,
	present_kinds:                  ast.Ast_Kind_Set,
	next_node_id:                   u32,
	recovery_count:                 u32,
	reported_ambient_statement:     bool,
}

@(private = "file")
_retry_as_module :: proc(
	p: ^Parser,
	first_cp: Statement_Checkpoint,
	stmts: ^Small_Buf(ast.Stmt, $N),
) {
	snap := _snapshot_first_parse(p, first_cp, stmts)

	_rewind_to_statement(p, first_cp, stmts)
	set_await_context(p, true)
	_parse_remaining_top_level_statements(p, stmts)

	if p.state.has_module_syntax ||
		(!_has_errors_since(p, first_cp) && !_has_any_deferred_module_errors(p)) {
		p.state.has_module_syntax = true
		if !p.opts.skip_module_record {
			p.module_builder.record.has_module_syntax = true
		}
		return
	}

	_restore_first_parse(p, first_cp, snap, stmts)
}

@(private = "file")
_rewind_to_statement :: proc(
	p: ^Parser,
	cp: Statement_Checkpoint,
	stmts: ^Small_Buf(ast.Stmt, $N),
) {
	small_buf_truncate(stmts, cp.stmt_index)
	rewind(p, cp.parser_cp)

	p.fatal_error_set = false
	p.fatal_diag = {}
	p.fatal_diag_pos = 0
	p.shared_invalid_expr = nil
	p.shared_invalid_stmt = nil
	p.shared_invalid_binding = nil
	p.shared_invalid_ts_type = nil

	p.program_flags = cp.program_flags
	p.present_kinds = cp.present_kinds
	p.next_node_id = cp.next_node_id
	p.recovery_count = cp.recovery_count
	p.state.reported_ambient_statement = cp.reported_ambient_statement

	// `cp` was captured before any module syntax existed, so module declaration tables were empty.
	if !p.opts.skip_module_record {
		b := &p.module_builder
		b.record.has_module_syntax = false
		b.record.has_ts_export_assignment = false
		b.has_module_req_export = false
		clear(&b.record.requested_modules)
		clear(&b.record.import_entries)
		clear(&b.record.exported_bindings)
		clear(&b.export_entries)
		clear(&b.skipped_exported_bindings)
		clear(&b.skipped_default_exports)
		if len(b.record.ts_import_equals) > cp.ts_import_equals_len {
			resize(&b.record.ts_import_equals, cp.ts_import_equals_len)
		}
	}
}

@(private = "file")
_parse_remaining_top_level_statements :: proc(p: ^Parser, stmts: ^Small_Buf(ast.Stmt, $N)) {
	for !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		state_clear_parenthesized_targets_from(&p.state, 0)
		before_start := cur_start(p)
		before_kind := cur_kind(p)
		before_diag_len := len(p.bag.items) if p.bag != nil else 0

		stmt := parse_statement_list_item(p, .Program)
		if is_ts(p) {
			if p.state.in_ts_namespace_body {
				check_namespace_body_statement(p, stmt)
			}
			if ctx_has_ambient(p.ctx) {
				check_ambient_statement(p, stmt)
			}
		}
		small_buf_push(stmts, stmt, p)

		if check_no_progress(p, before_start, before_kind, before_diag_len, false, stmts) {
			break
		}
	}
}

@(private = "file", require_results)
_snapshot_first_parse :: proc(
	p: ^Parser,
	cp: Statement_Checkpoint,
	stmts: ^Small_Buf(ast.Stmt, $N),
) -> _First_Parse_Snapshot {
	snap := _First_Parse_Snapshot{
		end_lex_pos                     = p.lex.pos,
		end_lex_host_brace_depth        = p.lex.host_brace_depth,
		end_lex_pending                 = p.lex.pending,
		end_cur_tok                     = p.cur_tok,
		end_prev_token_end              = p.prev_token_end,
		end_trivia_processed            = p.lex.trivia.processed,
		end_trivia_token_comments_start = p.lex.trivia.token_comments_start,
		end_trivia_previous_token       = p.cur_tok,
		end_trivia_annotation_comments  = p.lex.trivia.annotation_comments,
		fatal_error_set                 = p.fatal_error_set,
		fatal_diag                      = p.fatal_diag,
		fatal_diag_pos                  = p.fatal_diag_pos,
		program_flags                   = p.program_flags,
		present_kinds                   = p.present_kinds,
		next_node_id                    = p.next_node_id,
		recovery_count                  = p.recovery_count,
		reported_ambient_statement      = p.state.reported_ambient_statement,
	}

	stmt_slice := small_buf_slice(stmts)
	if cp.stmt_index < len(stmt_slice) {
		snap.stmts_tail, _ = arena.alloc_slice_clone(p.a, stmt_slice[cp.stmt_index:])
	}

	if p.bag != nil && cp.parser_cp.lex_cp.diag_len < len(p.bag.items) {
		snap.diag_tail, _ = arena.alloc_slice_clone(p.a, p.bag.items[cp.parser_cp.lex_cp.diag_len:])
	}

	lex_cp := cp.parser_cp.lex_cp
	if p.lex.opts.collect_tokens {
		if lex_cp.tokens_len > 0 && lex_cp.tokens_len <= len(p.lex.tokens) {
			snap.first_token_in_stream = p.lex.tokens[lex_cp.tokens_len - 1]
			snap.has_first_token_in_stream = true
		}
		if lex_cp.tokens_len < len(p.lex.tokens) {
			snap.tokens_tail, _ = arena.alloc_slice_clone(p.a, p.lex.tokens[lex_cp.tokens_len:])
		}
	}

	// Include any leading @__PURE__/@__NO_SIDE_EFFECTS__ comments before `cp.cur_tok` whose
	// annotation state was mutated during the first parse and will be un-applied by rewind.
	c_start := lex_cp.trivia.comments_len
	for slot in 0 ..< 2 {
		if lex_cp.trivia.annotation_comments.ends[slot] != 0 {
			ann_start := int(lex_cp.trivia.annotation_comments.starts[slot])
			if ann_start < c_start {
				c_start = ann_start
			}
		}
	}
	snap.comments_snap_start = c_start
	if c_start < len(p.lex.trivia.comments) {
		snap.comments_snap, _ = arena.alloc_slice_clone(p.a, p.lex.trivia.comments[c_start:])
	}

	if lex_cp.trivia.irregular_whitespaces_len < len(p.lex.trivia.irregular_whitespaces) {
		snap.irregular_ws_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.lex.trivia.irregular_whitespaces[lex_cp.trivia.irregular_whitespaces_len:],
		)
	}
	if int(lex_cp.escaped_strings_len) < len(p.lex.escaped_strings) {
		snap.escaped_strings_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.lex.escaped_strings[int(lex_cp.escaped_strings_len):],
		)
	}
	if int(lex_cp.escaped_templates_len) < len(p.lex.escaped_templates) {
		snap.escaped_templates_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.lex.escaped_templates[int(lex_cp.escaped_templates_len):],
		)
	}
	if cp.lexer_deferred_module_errors_len < len(p.lex.deferred_module_errors) {
		snap.lex_deferred_mod_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.lex.deferred_module_errors[cp.lexer_deferred_module_errors_len:],
		)
	}

	if cp.parser_cp.deferred_script_errors_len < len(p.state.deferred_script_errors) {
		snap.deferred_script_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.state.deferred_script_errors[cp.parser_cp.deferred_script_errors_len:],
		)
	}
	if cp.parser_cp.deferred_module_errors_len < len(p.state.deferred_module_errors) {
		snap.deferred_module_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.state.deferred_module_errors[cp.parser_cp.deferred_module_errors_len:],
		)
	}

	min_start := cp.parser_cp.cur_tok.start
	if len(p.state.cover_initialized_name) > 0 {
		count := 0
		for k in p.state.cover_initialized_name {
			if k >= min_start {
				count += 1
			}
		}
		if count > 0 {
			saved, _ := arena.alloc_slice(p.a, _Saved_Cover_Init, count)
			idx := 0
			for k, v in p.state.cover_initialized_name {
				if k >= min_start && idx < len(saved) {
					saved[idx] = _Saved_Cover_Init{key = k, val = v}
					idx += 1
				}
			}
			snap.cover_initialized_names = saved[:idx]
		}
	}
	if len(p.state.trailing_commas) > 0 {
		count := 0
		for k in p.state.trailing_commas {
			if k >= min_start {
				count += 1
			}
		}
		if count > 0 {
			saved, _ := arena.alloc_slice(p.a, _Saved_Trailing_Comma, count)
			idx := 0
			for k, v in p.state.trailing_commas {
				if k >= min_start && idx < len(saved) {
					saved[idx] = _Saved_Trailing_Comma{key = k, val = v}
					idx += 1
				}
			}
			snap.trailing_commas = saved[:idx]
		}
	}

	if cp.parser_cp.cover_parenthesized_len < p.state.cover_parenthesized.len {
		snap.cover_parenthesized_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.state.cover_parenthesized.data[cp.parser_cp.cover_parenthesized_len:p.state.cover_parenthesized.len],
		)
	}
	if cp.parser_cp.parenthesized_targets_len < len(p.state.parenthesized_targets) {
		snap.parenthesized_targets_tail, _ = arena.alloc_slice_clone(
			p.a,
			p.state.parenthesized_targets[cp.parser_cp.parenthesized_targets_len:],
		)
	}

	if !p.opts.skip_module_record {
		b := &p.module_builder
		if cp.parser_cp.dynamic_imports_len < len(b.record.dynamic_imports) {
			snap.dynamic_imports_tail, _ = arena.alloc_slice_clone(
				p.a,
				b.record.dynamic_imports[cp.parser_cp.dynamic_imports_len:],
			)
		}
		if cp.parser_cp.import_metas_len < len(b.record.import_metas) {
			snap.import_metas_tail, _ = arena.alloc_slice_clone(
				p.a,
				b.record.import_metas[cp.parser_cp.import_metas_len:],
			)
		}
		if cp.ts_import_equals_len < len(b.record.ts_import_equals) {
			snap.ts_import_equals_tail, _ = arena.alloc_slice_clone(
				p.a,
				b.record.ts_import_equals[cp.ts_import_equals_len:],
			)
		}
	}

	return snap
}

@(private = "file")
_restore_first_parse :: proc(
	p: ^Parser,
	cp: Statement_Checkpoint,
	snap: _First_Parse_Snapshot,
	stmts: ^Small_Buf(ast.Stmt, $N),
) {
	_rewind_to_statement(p, cp, stmts)
	set_await_context(p, false)

	small_buf_append_slice(stmts, snap.stmts_tail, p)

	if p.bag != nil && len(snap.diag_tail) > 0 {
		for d in snap.diag_tail {
			diag.bag_push(p.bag, d)
		}
	}

	if p.lex.opts.collect_tokens {
		if snap.has_first_token_in_stream && len(p.lex.tokens) > 0 {
			p.lex.tokens[len(p.lex.tokens) - 1] = snap.first_token_in_stream
		}
		if len(snap.tokens_tail) > 0 {
			_, _ = append(&p.lex.tokens, ..snap.tokens_tail)
		}
	}

	if snap.comments_snap_start <= len(p.lex.trivia.comments) {
		resize(&p.lex.trivia.comments, snap.comments_snap_start)
		if len(snap.comments_snap) > 0 {
			_, _ = append(&p.lex.trivia.comments, ..snap.comments_snap)
		}
	}
	if len(snap.irregular_ws_tail) > 0 {
		_, _ = append(&p.lex.trivia.irregular_whitespaces, ..snap.irregular_ws_tail)
	}
	if len(snap.escaped_strings_tail) > 0 {
		_, _ = append(&p.lex.escaped_strings, ..snap.escaped_strings_tail)
	}
	if len(snap.escaped_templates_tail) > 0 {
		_, _ = append(&p.lex.escaped_templates, ..snap.escaped_templates_tail)
	}
	if len(snap.lex_deferred_mod_tail) > 0 {
		_, _ = append(&p.lex.deferred_module_errors, ..snap.lex_deferred_mod_tail)
	}

	p.lex.pos = snap.end_lex_pos
	p.lex.host_brace_depth = snap.end_lex_host_brace_depth
	p.lex.pending = snap.end_lex_pending
	p.cur_tok = snap.end_cur_tok
	p.prev_token_end = snap.end_prev_token_end
	p.lex.trivia.processed = snap.end_trivia_processed
	p.lex.trivia.token_comments_start = snap.end_trivia_token_comments_start
	p.lex.trivia.previous_token = snap.end_trivia_previous_token
	p.lex.trivia.annotation_comments = snap.end_trivia_annotation_comments

	if len(snap.deferred_script_tail) > 0 {
		_, _ = append(&p.state.deferred_script_errors, ..snap.deferred_script_tail)
	}
	if len(snap.deferred_module_tail) > 0 {
		_, _ = append(&p.state.deferred_module_errors, ..snap.deferred_module_tail)
	}
	for entry in snap.cover_initialized_names {
		p.state.cover_initialized_name[entry.key] = entry.val
	}
	for entry in snap.trailing_commas {
		p.state.trailing_commas[entry.key] = entry.val
	}
	for off in snap.cover_parenthesized_tail {
		state_add_cover_parenthesized(p, off)
	}
	if len(snap.parenthesized_targets_tail) > 0 {
		_, _ = append(&p.state.parenthesized_targets, ..snap.parenthesized_targets_tail)
	}

	if !p.opts.skip_module_record {
		b := &p.module_builder
		if len(snap.dynamic_imports_tail) > 0 {
			_, _ = append(&b.record.dynamic_imports, ..snap.dynamic_imports_tail)
		}
		if len(snap.import_metas_tail) > 0 {
			_, _ = append(&b.record.import_metas, ..snap.import_metas_tail)
		}
		if len(snap.ts_import_equals_tail) > 0 {
			_, _ = append(&b.record.ts_import_equals, ..snap.ts_import_equals_tail)
		}
	}

	p.fatal_error_set = snap.fatal_error_set
	p.fatal_diag = snap.fatal_diag
	p.fatal_diag_pos = snap.fatal_diag_pos
	p.program_flags = snap.program_flags
	p.present_kinds = snap.present_kinds
	p.next_node_id = snap.next_node_id
	p.recovery_count = snap.recovery_count
	p.state.reported_ambient_statement = snap.reported_ambient_statement

	if is_ts(p) && ctx_has_ambient(p.ctx) {
		slice := small_buf_slice(stmts)
		end_idx := len(slice)
		if p.fatal_error_set && end_idx > cp.stmt_index {
			end_idx -= 1
		}
		if cp.stmt_index < end_idx {
			for stmt in slice[cp.stmt_index:end_idx] {
				check_ambient_statement(p, stmt)
			}
		}
	}
}

@(private = "file", require_results)
_has_errors_since :: proc "contextless" (p: ^Parser, cp: Statement_Checkpoint) -> bool {
	if p.fatal_error_set {
		return true
	}
	if p.bag != nil && len(p.bag.items) > cp.parser_cp.lex_cp.diag_len {
		return true
	}
	start := cp.parser_cp.cur_tok.start
	for pos in p.state.cover_initialized_name {
		if pos >= start {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_script_errors_since :: proc "contextless" (p: ^Parser, cp: Statement_Checkpoint) -> bool {
	return _has_errors_since(p, cp) ||
		len(p.state.deferred_script_errors) > cp.parser_cp.deferred_script_errors_len
}

@(private = "file", require_results)
_has_any_deferred_module_errors :: proc "contextless" (p: ^Parser) -> bool {
	return len(p.state.deferred_module_errors) > 0 ||
		len(lexer.lexer_deferred_module_errors(&p.lex)) > 0
}
