#+vet explicit-allocators
#+private
package parser

import "base:runtime"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Push a diagnostic to p.bag, populating source_id and Host_Span_Adjusted flag, and return its index.
@(cold)
error_push :: #force_no_inline proc "contextless" (p: ^Parser, d: diag.Diagnostic) -> u32 {
	out := d
	if sp.source_id_is_none(out.source_id) || out.source_id == 0 {
		out.source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE
	}
	if p.base_offset != 0 {
		out.flags += {.Host_Span_Adjusted}
	}
	if p.bag == nil {
		return 0
	}
	context = runtime.default_context()
	idx := u32(len(p.bag.items))
	diag.bag_push(p.bag, out)
	return idx
}

// Construct and push a parser Error diagnostic at span with structured AI-agent-first fields.
@(cold)
error_at :: #force_no_inline proc "contextless" (
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected := "",
	found := "",
	hint := "",
) -> u32 {
	return error_push(p, diag.Diagnostic{
		span     = span,
		code     = code,
		severity = .Error,
		tag      = tag,
		expected = expected,
		found    = found,
		hint     = hint,
	})
}

// Emit d immediately in Script/CommonJS mode, defer under Unambiguous mode, or ignore in Module mode.
@(cold)
error_on_script :: #force_no_inline proc "contextless" (p: ^Parser, d: diag.Diagnostic) {
	if p.sf == nil {
		_ = error_push(p, d)
		return
	}
	switch p.sf.desc.module_kind {
	case .Script, .CommonJS:
		_ = error_push(p, d)
	case .Unambiguous:
		deferred := d
		deferred.source_id = p.sf.id
		deferred.flags += {.Deferred_Script}
		if p.base_offset != 0 {
			deferred.flags += {.Host_Span_Adjusted}
		}
		context = runtime.default_context()
		_, _ = append(&p.state.deferred_script_errors, deferred)
	case .Module:
		// Valid in ES Module goal.
	}
}

// Emit d immediately in Module mode (or when module syntax was seen), defer under Unambiguous mode,
// or ignore in Script/CommonJS mode.
@(cold)
error_on_module :: #force_no_inline proc "contextless" (p: ^Parser, d: diag.Diagnostic) {
	if p.sf == nil {
		return
	}
	switch p.sf.desc.module_kind {
	case .Module:
		_ = error_push(p, d)
	case .Unambiguous:
		if p.state.has_module_syntax {
			_ = error_push(p, d)
		} else {
			deferred := d
			deferred.source_id = p.sf.id
			if p.base_offset != 0 {
				deferred.flags += {.Host_Span_Adjusted}
			}
			context = runtime.default_context()
			_, _ = append(&p.state.deferred_module_errors, deferred)
		}
	case .Script, .CommonJS:
		// Allowed in sloppy script/CommonJS goals.
	}
}

// Record a fatal error (idempotent). In Fail_Fast mode, advances lexer to EOF for clean unwinding.
@(cold)
set_fatal_error :: #force_no_inline proc "contextless" (p: ^Parser, d: diag.Diagnostic) {
	if p.fatal_error_set {
		return
	}

	fatal := d
	fatal.source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE
	fatal.severity = .Error
	fatal.flags += {.Fatal}
	if p.base_offset != 0 {
		fatal.flags += {.Host_Span_Adjusted}
	}

	p.fatal_error_set = true
	p.fatal_diag = fatal
	p.fatal_diag_pos = len(p.bag.items) if p.bag != nil else 0

	if p.opts.recovery_mode == .Fail_Fast {
		lexer.advance_to_end(&p.lex)
		eof_off := p.base_offset + u32(len(p.lex.bytes))
		p.cur_tok = lexer.Token{
			start = eof_off,
			end   = eof_off,
			kind  = .Eof,
		}
	} else {
		_ = error_push(p, fatal)
		if fatal.code == diag.DIAG_P_DEPTH_LIMIT ||
			fatal.code == diag.DIAG_P_RECOVERY_LIMIT ||
			fatal.code == diag.DIAG_P_MERGE_CONFLICT ||
			fatal.code == diag.DIAG_X_ENGINE_OOM {
			lexer.advance_to_end(&p.lex)
			eof_off := p.base_offset + u32(len(p.lex.bytes))
			p.cur_tok = lexer.Token{
				start = eof_off,
				end   = eof_off,
				kind  = .Eof,
			}
		}
	}
}

// Return true iff a fatal parser error has been recorded.
@(require_results)
has_fatal_error :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.fatal_error_set
}

// Report an unexpected current token (detecting git merge conflict markers first).
@(cold)
unexpected :: #force_no_inline proc "contextless" (p: ^Parser) {
	if _check_merge_conflict_marker(p) {
		return
	}
	d := diag.Diagnostic{
		span     = lexer.token_span(p.cur_tok),
		code     = diag.DIAG_P_UNEXPECTED_TOKEN,
		severity = .Error,
		tag      = "unexpected_token",
		found    = token_display_name(p, p.cur_tok),
	}
	if p.opts.recovery_mode == .Fail_Fast {
		set_fatal_error(p, d)
	} else {
		_ = error_push(p, d)
	}
}

// Advance to the next statement boundary in Sync_Statements mode; returns false if recovery is exhausted or EOF.
@(cold, require_results)
sync_statement :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	if p.opts.recovery_mode != .Sync_Statements || p.fatal_error_set {
		return false
	}
	if p.recovery_count >= p.max_recoveries {
		set_fatal_error(p, diag.Diagnostic{
			span     = lexer.token_span(p.cur_tok),
			code     = diag.DIAG_P_RECOVERY_LIMIT,
			severity = .Error,
			tag      = "recovery_limit_reached",
			hint     = "fix_earlier_syntax_errors",
		})
		return false
	}
	p.recovery_count += 1

	for p.cur_tok.kind != .Eof && p.cur_tok.kind != .Host_Stop {
		if p.cur_tok.kind == .Semicolon {
			advance(p)
			return true
		}
		if p.cur_tok.kind == .R_Curly {
			return true
		}
		advance(p)
		if lexer.token_is_on_new_line(p.cur_tok) && _is_statement_sync_keyword(p.cur_tok.kind, is_ts(p)) {
			return true
		}
	}
	return false
}

// Allocate an Invalid_Expr recovery placeholder (or reuse shared sentinel during Fail_Fast unwind).
@(cold, require_results)
make_invalid_expr :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span, diag_idx: u32) -> ast.Expr {
	if p.fatal_error_set && p.opts.recovery_mode == .Fail_Fast {
		if p.shared_invalid_expr == nil {
			p.shared_invalid_expr = alloc_node(p, ast.Invalid_Expr{
				span       = _clamp_span(p, span),
				diag_index = diag_idx,
			}, .Invalid_Expr)
		}
		return p.shared_invalid_expr
	}
	return alloc_node(p, ast.Invalid_Expr{
		span       = _clamp_span(p, span),
		diag_index = diag_idx,
	}, .Invalid_Expr)
}

// Allocate an Invalid_Stmt recovery placeholder (or reuse shared sentinel during Fail_Fast unwind).
@(cold, require_results)
make_invalid_stmt :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span, diag_idx: u32) -> ast.Stmt {
	if p.fatal_error_set && p.opts.recovery_mode == .Fail_Fast {
		if p.shared_invalid_stmt == nil {
			p.shared_invalid_stmt = alloc_node(p, ast.Invalid_Stmt{
				span       = _clamp_span(p, span),
				diag_index = diag_idx,
			}, .Invalid_Stmt)
		}
		return p.shared_invalid_stmt
	}
	return alloc_node(p, ast.Invalid_Stmt{
		span       = _clamp_span(p, span),
		diag_index = diag_idx,
	}, .Invalid_Stmt)
}

// Allocate an Invalid_Binding recovery placeholder (or reuse shared sentinel during Fail_Fast unwind).
@(cold, require_results)
make_invalid_binding :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span, diag_idx: u32) -> ast.Binding_Pattern {
	if p.fatal_error_set && p.opts.recovery_mode == .Fail_Fast {
		if p.shared_invalid_binding == nil {
			p.shared_invalid_binding = alloc_node(p, ast.Invalid_Binding{
				span       = _clamp_span(p, span),
				diag_index = diag_idx,
			}, .Invalid_Binding)
		}
		return p.shared_invalid_binding
	}
	return alloc_node(p, ast.Invalid_Binding{
		span       = _clamp_span(p, span),
		diag_index = diag_idx,
	}, .Invalid_Binding)
}

// Allocate an Invalid_Ts_Type recovery placeholder (or reuse shared sentinel during Fail_Fast unwind).
@(cold, require_results)
make_invalid_ts_type :: #force_no_inline proc "contextless" (p: ^Parser, span: sp.Span, diag_idx: u32) -> ast.Ts_Type {
	if p.fatal_error_set && p.opts.recovery_mode == .Fail_Fast {
		if p.shared_invalid_ts_type == nil {
			p.shared_invalid_ts_type = alloc_node(p, ast.Invalid_Ts_Type{
				span       = _clamp_span(p, span),
				diag_index = diag_idx,
			}, .Invalid_Ts_Type)
		}
		return p.shared_invalid_ts_type
	}
	return alloc_node(p, ast.Invalid_Ts_Type{
		span       = _clamp_span(p, span),
		diag_index = diag_idx,
	}, .Invalid_Ts_Type)
}

// Flush unconsumed cover initialized names and goal-dependent deferred diagnostics at end of parse.
check_unfinished_errors :: proc "contextless" (p: ^Parser) {
	if p.fatal_error_set && p.opts.recovery_mode == .Fail_Fast {
		return
	}
	if len(p.state.cover_initialized_name) == 0 &&
	   len(p.state.deferred_script_errors) == 0 &&
	   len(p.state.deferred_module_errors) == 0 &&
	   len(lexer.lexer_deferred_module_errors(&p.lex)) == 0 {
		return
	}
	_check_unfinished_errors_slow(p)
}

@(private = "file", cold)
_check_unfinished_errors_slow :: #force_no_inline proc "contextless" (p: ^Parser) {
	for _, entry in p.state.cover_initialized_name {
		_ = error_at(
			p,
			diag.DIAG_P_COVER_INITIALIZED_NAME,
			entry.span,
			"cover_initialized_name",
			hint = "use_colon_for_property_value",
		)
	}
	clear(&p.state.cover_initialized_name)

	is_module := (p.sf != nil && p.sf.desc.module_kind == .Module) || p.state.has_module_syntax
	if !is_module {
		for d in p.state.deferred_script_errors {
			_ = error_push(p, d)
		}
	} else if p.bag != nil {
		for d in p.state.deferred_module_errors {
			_ = error_push(p, d)
		}
		deferred := lexer.lexer_deferred_module_errors(&p.lex)
		if len(deferred) > 0 {
			context = runtime.default_context()
			for d in deferred {
				diag.bag_push(p.bag, d)
			}
		}
	}
}

// --- Internal helpers ---

@(private = "file", require_results)
_clamp_span :: proc "contextless" (p: ^Parser, s: sp.Span) -> sp.Span {
	min_off := p.base_offset
	max_off := p.base_offset + u32(len(p.lex.bytes))
	if sp.is_none(s) {
		return sp.empty_at(min_off)
	}
	start := clamp(s.start, min_off, max_off)
	end := clamp(s.end, start, max_off)
	return sp.from_bounds(start, end)
}

@(private = "file", require_results)
_check_merge_conflict_marker :: proc "contextless" (p: ^Parser) -> bool {
	if p.cur_tok.start < p.base_offset {
		return false
	}
	local := p.cur_tok.start - p.base_offset
	bytes := p.lex.bytes
	if uint(local) + 7 > uint(len(bytes)) {
		return false
	}
	// Merge conflict markers appear at start of line (or byte 0): 7 repeated '<', '=', '>', or '|'.
	if local > 0 && bytes[local - 1] != '\n' && bytes[local - 1] != '\r' {
		return false
	}
	ch := bytes[local]
	if ch != '<' && ch != '=' && ch != '>' && ch != '|' {
		return false
	}
	for i in u32(1) ..< 7 {
		if bytes[local + i] != ch {
			return false
		}
	}
	marker_span := sp.from_bounds(p.cur_tok.start, p.cur_tok.start + 7)
	set_fatal_error(p, diag.Diagnostic{
		span     = marker_span,
		code     = diag.DIAG_P_MERGE_CONFLICT,
		severity = .Error,
		tag      = "merge_conflict_marker",
		found    = string(bytes[local:local + 7]),
		hint     = "resolve_git_merge_conflict",
	})
	return true
}

@(private = "file", require_results)
_is_statement_sync_keyword :: proc "contextless" (k: lexer.Token_Kind, ts: bool) -> bool {
	#partial switch k {
	case .Break,
	     .Class,
	     .Const,
	     .Continue,
	     .Debugger,
	     .Do,
	     .Export,
	     .For,
	     .Function,
	     .If,
	     .Import,
	     .Let,
	     .Return,
	     .Switch,
	     .Throw,
	     .Try,
	     .Var,
	     .While,
	     .With:
		return true
	case .Declare,
	     .Interface,
	     .Type,
	     .Enum,
	     .Namespace,
	     .Module,
	     .Abstract:
		return ts
	}
	return false
}
