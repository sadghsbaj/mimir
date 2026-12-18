#+vet explicit-allocators
package css_parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Direct-mapped cache size for nested if() / disambiguation memoization (power of two, zero heap allocs).
@(private)
IF_MEMO_SLOTS :: 64

@(private)
If_Memo_Result :: enum u8 {
	Unknown  = 0,
	Is_Decl  = 1,
	Not_Decl = 2,
}

@(private)
If_Memo_Entry :: struct {
	offset: u32,
	result: If_Memo_Result,
	_pad:   [3]u8,
}

// Auxiliary parser state for if() speculation abort and bounded linear-time disambiguation memoization.
@(private)
Parser_State :: struct {
	encountered_if_function: bool,
	speculative_saw_comment: bool,
	if_memo:                 [IF_MEMO_SLOTS]If_Memo_Entry,
}

@(private)
state_init :: proc "contextless" (s: ^Parser_State) {
	s.encountered_if_function = false
	s.speculative_saw_comment = false
	for i in 0 ..< IF_MEMO_SLOTS {
		s.if_memo[i] = If_Memo_Entry{
			offset = max(u32),
			result = .Unknown,
		}
	}
}

@(private, require_results)
memo_lookup :: #force_inline proc "contextless" (p: ^Parser, offset: u32) -> If_Memo_Result {
	idx := (offset ~ (offset >> 6)) & (IF_MEMO_SLOTS - 1)
	entry := p.state.if_memo[idx]
	if entry.offset == offset {
		return entry.result
	}
	return .Unknown
}

@(private)
memo_store :: #force_inline proc "contextless" (p: ^Parser, offset: u32, result: If_Memo_Result) {
	idx := (offset ~ (offset >> 6)) & (IF_MEMO_SLOTS - 1)
	p.state.if_memo[idx] = If_Memo_Entry{
		offset = offset,
		result = result,
	}
}

// Compact POD snapshot of parser, lexer, arena, and diagnostic state for bounded speculative backtracking.
@(private)
Parser_Checkpoint :: struct {
	lex_cp:                        css_lexer.Lexer_Checkpoint,
	cur_tok:                       css_syntax.Token,
	prev_token_end:                u32,
	next_node_id:                  u32,
	diag_len:                      int,
	present_kinds:                 css_ast.Css_Node_Kind_Set,
	recovery_count:                u32,
	arena_tmp:                     arena.Temp,
	tokens_len:                    int,
	sheet_flags:                   css_ast.Stylesheet_Flags,
	saved_speculative:             bool,
	saved_skip_comments:           bool,
	saved_encountered_if:          bool,
	saved_speculative_saw_comment: bool,
}

// Capture a lightweight checkpoint including an arena Temp rollback scope.
// Every checkpoint MUST be paired with either rewind(p, cp) or commit_checkpoint(p, cp).
@(private, require_results)
checkpoint :: proc(p: ^Parser) -> Parser_Checkpoint {
	flush_lookahead(p)
	tmp: arena.Temp
	if p.a != nil && !p.oom_hit {
		tmp = arena.temp_begin(p.a)
	}
	return Parser_Checkpoint{
		lex_cp                        = css_lexer.checkpoint(&p.lex),
		cur_tok                       = p.cur_tok,
		prev_token_end                = p.prev_token_end,
		next_node_id                  = p.next_node_id,
		diag_len                      = len(p.bag.items) if p.bag != nil else 0,
		present_kinds                 = p.present_kinds,
		recovery_count                = p.recovery_count,
		arena_tmp                     = tmp,
		tokens_len                    = len(p.tokens),
		sheet_flags                   = p.sheet_flags,
		saved_speculative             = p.speculative,
		saved_skip_comments           = p.lex.opts.skip_comments,
		saved_encountered_if          = p.state.encountered_if_function,
		saved_speculative_saw_comment = p.state.speculative_saw_comment,
	}
}

// Begin a speculative lookahead checkpoint: suppresses diagnostics, comment buffer growth, and token retention
// so arena.temp_end can safely reclaim speculative bytes without dangling dynamic-array pointers.
@(private, require_results)
begin_speculative :: proc(p: ^Parser) -> Parser_Checkpoint {
	cp := checkpoint(p)
	p.speculative = true
	p.lex.opts.skip_comments = true
	p.state.encountered_if_function = false
	p.state.speculative_saw_comment = false
	return cp
}

// Rewind parser, lexer, diagnostics, and speculative arena allocations back to cp.
@(private)
rewind :: proc(p: ^Parser, cp: Parser_Checkpoint) {
	if cp.arena_tmp.arena != nil {
		arena.temp_end(cp.arena_tmp)
	}
	p.lookahead_len = 0
	css_lexer.rewind(&p.lex, cp.lex_cp)
	p.cur_tok = cp.cur_tok
	p.prev_token_end = cp.prev_token_end
	p.next_node_id = cp.next_node_id
	p.present_kinds = cp.present_kinds
	p.recovery_count = cp.recovery_count
	p.sheet_flags = cp.sheet_flags
	p.speculative = cp.saved_speculative
	p.lex.opts.skip_comments = cp.saved_skip_comments
	p.state.encountered_if_function = cp.saved_encountered_if
	p.state.speculative_saw_comment = cp.saved_speculative_saw_comment
	if p.bag != nil {
		diag.bag_rewind(p.bag, cp.diag_len)
	}
	if len(p.tokens) > cp.tokens_len {
		resize(&p.tokens, cp.tokens_len)
	}
}

// Commit a speculative checkpoint, keeping all allocated AST nodes and releasing the arena Temp lock.
@(private)
commit_checkpoint :: proc "contextless" (p: ^Parser, cp: Parser_Checkpoint) {
	if cp.arena_tmp.arena != nil && cp.arena_tmp.arena.temp_count > 0 {
		cp.arena_tmp.arena.temp_count -= 1
	}
	p.speculative = cp.saved_speculative
	p.lex.opts.skip_comments = cp.saved_skip_comments
	p.state.speculative_saw_comment = cp.saved_speculative_saw_comment
}

// --- Cursor predicates & token accessors ---

@(private, require_results)
at_eof :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.cur_tok.kind == .Eof || p.cur_tok.kind == .Host_Stop || p.oom_hit
}

@(private, require_results)
at :: #force_inline proc "contextless" (p: ^Parser, kind: css_syntax.Token_Kind) -> bool {
	return p.cur_tok.kind == kind
}

@(private, require_results)
cur_span :: #force_inline proc "contextless" (p: ^Parser) -> sp.Span {
	return css_syntax.token_span(p.cur_tok)
}

@(private, require_results)
end_span :: #force_inline proc "contextless" (p: ^Parser, start: u32) -> sp.Span {
	end := p.prev_token_end
	if end < start {
		end = start
	}
	return sp.from_bounds(start, end)
}

@(private, require_results)
token_raw :: #force_inline proc "contextless" (p: ^Parser, tok: css_syntax.Token) -> string {
	return css_lexer.token_raw(&p.lex, tok)
}

@(private, require_results)
has_dialect :: #force_inline proc "contextless" (p: ^Parser, flag: css_syntax.Css_Dialect_Flag) -> bool {
	return css_syntax.css_options_has_dialect(p.source_opts, flag)
}

// --- Cursor movement, 2-slot cached lookahead & contextual re-lexing ---

// Discard any buffered lookahead tokens and rewind the lexer cleanly back to right after p.cur_tok.
@(private)
flush_lookahead :: #force_inline proc(p: ^Parser) {
	if intrinsics.unlikely(p.lookahead_len > 0) {
		css_lexer.rewind(&p.lex, p.lookahead_cp[0])
		p.lookahead_len = 0
	}
}

// Advance to the next token in .Regular lexer context (draining cached lookahead without double-lexing).
@(private)
advance :: #force_inline proc(p: ^Parser) {
	if intrinsics.unlikely(p.oom_hit) {
		return
	}
	if intrinsics.unlikely(p.opts.retain_tokens && !p.speculative) {
		_record_token(p, p.cur_tok)
	}
	p.prev_token_end = p.cur_tok.end
	if p.lookahead_len > 0 {
		p.cur_tok = p.lookahead[0]
		p.lookahead_len -= 1
		if p.lookahead_len == 1 {
			p.lookahead[0] = p.lookahead[1]
			p.lookahead_cp[0] = p.lookahead_cp[1]
		}
	} else {
		p.cur_tok = css_lexer.next_token(&p.lex)
	}
	if intrinsics.unlikely(p.speculative && (.Follows_Comment in p.cur_tok.flags)) {
		p.state.speculative_saw_comment = true
	}
}

// Advance to the next token in contextual lexer mode ctx.
@(private)
advance_in :: proc(p: ^Parser, ctx: css_lexer.Lex_Context) {
	if intrinsics.unlikely(p.oom_hit) {
		return
	}
	flush_lookahead(p)
	if intrinsics.unlikely(p.opts.retain_tokens && !p.speculative) {
		_record_token(p, p.cur_tok)
	}
	p.prev_token_end = p.cur_tok.end
	p.cur_tok = css_lexer.next_token_in(&p.lex, ctx)
	if intrinsics.unlikely(p.speculative && (.Follows_Comment in p.cur_tok.flags)) {
		p.state.speculative_saw_comment = true
	}
}

@(private = "file")
_record_token :: proc(p: ^Parser, tok: css_syntax.Token) {
	if tok.kind == .Eof || tok.kind == .Host_Stop {
		return
	}
	if _, err := append(&p.tokens, tok); err != .None {
		handle_oom(p)
	}
}

// Peek the next token (1st lookahead) in .Regular context, caching it to eliminate double-lexing.
@(private, require_results)
peek :: #force_inline proc(p: ^Parser) -> css_syntax.Token {
	if p.lookahead_len == 0 {
		if intrinsics.unlikely(at_eof(p)) {
			return p.cur_tok
		}
		p.lookahead_cp[0] = css_lexer.checkpoint(&p.lex)
		p.lookahead[0] = css_lexer.next_token(&p.lex)
		p.lookahead_len = 1
	}
	return p.lookahead[0]
}

// Peek the 2nd lookahead token in .Regular context, caching both slots to eliminate double-lexing.
@(private, require_results)
peek2 :: #force_inline proc(p: ^Parser) -> css_syntax.Token {
	if p.lookahead_len < 2 {
		if p.lookahead_len == 0 {
			if intrinsics.unlikely(at_eof(p)) {
				return p.cur_tok
			}
			p.lookahead_cp[0] = css_lexer.checkpoint(&p.lex)
			p.lookahead[0] = css_lexer.next_token(&p.lex)
			p.lookahead_len = 1
		}
		t0 := p.lookahead[0]
		if intrinsics.unlikely(t0.kind == .Eof || t0.kind == .Host_Stop) {
			return t0
		}
		p.lookahead_cp[1] = css_lexer.checkpoint(&p.lex)
		p.lookahead[1] = css_lexer.next_token(&p.lex)
		p.lookahead_len = 2
	}
	return p.lookahead[1]
}

// Peek the next token in contextual lexer mode ctx without advancing.
@(private, require_results)
peek_in :: #force_inline proc(p: ^Parser, ctx: css_lexer.Lex_Context) -> css_syntax.Token {
	flush_lookahead(p)
	return css_lexer.peek_token_in(&p.lex, ctx)
}

// Consume current token iff its kind matches kind.
@(private, require_results)
eat :: #force_inline proc(p: ^Parser, kind: css_syntax.Token_Kind) -> bool {
	if p.cur_tok.kind == kind {
		advance(p)
		return true
	}
	return false
}

// Consume current token if its kind matches kind; otherwise emit DIAG_C_EXPECTED_TOKEN and return false.
@(private)
expect :: #force_inline proc(p: ^Parser, kind: css_syntax.Token_Kind) -> bool {
	if intrinsics.likely(p.cur_tok.kind == kind) {
		advance(p)
		return true
	}
	_ = emit_error(
		p,
		css_syntax.DIAG_C_EXPECTED_TOKEN,
		cur_span(p),
		"expected_token",
		expected = css_syntax.token_kind_name(kind),
		found = css_syntax.token_kind_name(p.cur_tok.kind),
	)
	return false
}

// Re-lex the current token in .Nth (An+B) context.
@(private)
relex_nth :: proc(p: ^Parser) {
	if at_eof(p) {
		return
	}
	flush_lookahead(p)
	p.cur_tok = css_lexer.relex_nth(&p.lex, p.cur_tok)
}

// Re-lex the current token in .Unicode_Range context.
@(private)
relex_unicode_range :: proc(p: ^Parser) {
	if at_eof(p) {
		return
	}
	flush_lookahead(p)
	p.cur_tok = css_lexer.relex_unicode_range(&p.lex, p.cur_tok)
}

// --- Recursion depth guard ---

@(private, require_results)
enter_depth :: #force_inline proc(p: ^Parser) -> bool {
	if intrinsics.unlikely(p.depth >= p.max_depth) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_DEPTH_LIMIT,
			cur_span(p),
			"recursion_depth_limit",
		)
		return false
	}
	p.depth += 1
	return true
}

@(private)
leave_depth :: #force_inline proc "contextless" (p: ^Parser) {
	if p.depth > 0 {
		p.depth -= 1
	}
}
