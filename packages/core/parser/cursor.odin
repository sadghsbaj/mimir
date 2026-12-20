#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"
import "mimir:str"

// Lightweight snapshot of parser, lexer, diagnostic, and cover state for speculative lookahead.
Parser_Checkpoint :: struct {
	lex_cp:                     lexer.Lexer_Checkpoint,
	cur_tok:                    lexer.Token,
	prev_token_end:             u32,
	cover_parenthesized_len:    int,
	parenthesized_targets_len:  int,
	dynamic_imports_len:        int,
	import_metas_len:           int,
	deferred_script_errors_len: int,
	deferred_module_errors_len: int,
	has_module_syntax:          bool,
	fatal_error_set:            bool,
}

// --- Dialect predicates ---

@(require_results)
is_ts :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.is_ts_flag
}

@(require_results)
is_dts :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.is_dts_flag
}

@(require_results)
is_jsx :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	return p.is_jsx_flag
}

// --- Current token accessors ---

@(require_results)
cur_token :: #force_inline proc "contextless" (p: ^Parser) -> lexer.Token {
	return p.cur_tok
}

@(require_results)
cur_kind :: #force_inline proc "contextless" (p: ^Parser) -> lexer.Token_Kind {
	return p.cur_tok.kind
}

@(require_results)
cur_start :: #force_inline proc "contextless" (p: ^Parser) -> u32 {
	return p.cur_tok.start
}

@(require_results)
cur_end :: #force_inline proc "contextless" (p: ^Parser) -> u32 {
	return p.cur_tok.end
}

// Build a valid span [start, max(start, prev_token_end)] ending at the last consumed token.
@(require_results)
end_span :: #force_inline proc "contextless" (p: ^Parser, start: u32) -> sp.Span {
	end := p.prev_token_end
	if end < start {
		end = start
	}
	return sp.from_bounds(start, end)
}

@(require_results)
cur_src :: #force_inline proc "contextless" (p: ^Parser) -> string {
	return lexer.token_raw_unchecked(&p.lex, p.cur_tok)
}

@(require_results)
cur_ident_str :: #force_inline proc "contextless" (p: ^Parser) -> string {
	return lexer.token_ident_str_unchecked(&p.lex, p.cur_tok)
}

@(require_results)
cur_plain_ident_str :: #force_inline proc "contextless" (p: ^Parser) -> string {
	return lexer.token_plain_ident_str_unchecked(&p.lex, p.cur_tok)
}

@(require_results)
cur_string_val :: #force_inline proc "contextless" (p: ^Parser) -> str.JS_String {
	return lexer.token_string_value(&p.lex, p.cur_tok)
}

@(require_results)
at :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	return p.cur_tok.kind == kind
}

// --- Cursor movement & expectations ---

// Emit DIAG_P_ESCAPED_KEYWORD if tok contains Unicode escape sequences in a keyword position.
reject_escaped_keyword :: #force_inline proc "contextless" (p: ^Parser, tok: lexer.Token) {
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		_reject_escaped_keyword_cold(p, tok)
	}
}

@(private = "file", cold)
_reject_escaped_keyword_cold :: #force_no_inline proc "contextless" (p: ^Parser, tok: lexer.Token) {
	_ = error_at(
		p,
		diag.DIAG_P_ESCAPED_KEYWORD,
		lexer.token_span(tok),
		"escaped_keyword",
		found = token_display_name(p, tok),
	)
}

// Advance the cursor by one token in place (2-arg Token_Cursor, 64-bit span store).
advance :: #force_inline proc "contextless" (p: ^Parser) {
	lexer.advance_token_into(&p.lex, (^lexer.Token_Cursor)(&p.cur_tok))
}

// Advance the cursor using IdentifierName fast path (skips PHF keyword probe when tokens aren't retained).
advance_ident_name :: #force_inline proc "contextless" (p: ^Parser) {
	lexer.advance_ident_name_token_into(&p.lex, (^lexer.Token_Cursor)(&p.cur_tok))
}

// Advance the cursor to the next JSX child token (does not skip whitespace/comments).
advance_for_jsx_child :: #force_inline proc "contextless" (p: ^Parser) {
	lexer.advance_jsx_child_into(&p.lex, (^lexer.Token_Cursor)(&p.cur_tok))
}

// Expect `kind` and advance directly into JSX child lexing mode.
expect_jsx_child :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if intrinsics.likely(p.cur_tok.kind == kind) {
		advance_for_jsx_child(p)
		return true
	}
	return _expect_error(p, kind)
}

// Advance past `=` in a JSX attribute, lexing the attribute value (supports raw JSX strings).
advance_for_jsx_attribute_value :: #force_inline proc "contextless" (p: ^Parser) {
	lexer.advance_jsx_attribute_value_into(&p.lex, (^lexer.Token_Cursor)(&p.cur_tok))
}

// Capture a lexer-only checkpoint after syncing the lazily tracked `previous_token`.
@(require_results)
lex_checkpoint :: #force_inline proc "contextless" (p: ^Parser) -> lexer.Lexer_Checkpoint {
	p.lex.trivia.previous_token = p.cur_tok
	return lexer.checkpoint(&p.lex)
}

// Speculatively lex the next token using contextless `advance_token_into` without overwriting `p.cur_tok`.
// Precondition: `lex_checkpoint(p)` (or a prior `lex_next_token(p)`) has synced `p.lex.trivia.previous_token`.
@(require_results)
lex_next_token :: #force_inline proc "contextless" (p: ^Parser) -> lexer.Token {
	tmp := lexer.Token_Cursor{tok = p.lex.trivia.previous_token}
	lexer.advance_token_into(&p.lex, &tmp)
	p.lex.trivia.previous_token = tmp.tok
	return tmp.tok
}

// Contextless lexer rewind with fast-path field restore and cold shim fallback.
lex_rewind :: #force_inline proc "contextless" (p: ^Parser, cp: lexer.Lexer_Checkpoint) {
	l := &p.lex
	l.pos = cp.pos
	l.host_brace_depth = cp.host_brace_depth
	l.pending = cp.pending
	if intrinsics.likely(
		l.fast_flags == {} &&
		len(l.trivia.comments) == cp.trivia.comments_len &&
		len(l.trivia.irregular_whitespaces) == cp.trivia.irregular_whitespaces_len &&
		(l.bag == nil || len(l.bag.items) == cp.diag_len) &&
		len(l.escaped_strings) == int(cp.escaped_strings_len) &&
		len(l.escaped_templates) == int(cp.escaped_templates_len) &&
		len(l.deferred_module_errors) == cp.deferred_module_errors_len &&
		cp.trivia.annotation_comments.ends == {},
	) {
		l.trivia.token_comments_start = cp.trivia.token_comments_start
		l.trivia.processed = cp.trivia.comments_len
		l.trivia.previous_token = cp.trivia.previous_token
		l.trivia.annotation_comments = cp.trivia.annotation_comments
		return
	}
	_lex_rewind_ctx(p, cp)
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold)
_lex_rewind_ctx :: #force_no_inline proc "contextless" (p: ^Parser, cp: lexer.Lexer_Checkpoint) {
	context = runtime.default_context()
	lexer.rewind(&p.lex, cp)
}

// Continue lexing the current identifier/keyword token as a hyphenated JSX identifier if `-` follows.
@(require_results)
continue_lex_jsx_identifier :: #force_inline proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	if intrinsics.likely(p.lex.pos >= u32(len(p.lex.bytes)) || raw_data(p.lex.bytes)[p.lex.pos] != '-') {
		return false
	}
	return _continue_lex_jsx_identifier_ctx(p)
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_continue_lex_jsx_identifier_ctx :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	context = runtime.default_context()
	new_tok, contains_dash := lexer.continue_lex_jsx_identifier(&p.lex, p.cur_tok)
	if contains_dash {
		lexer.store_token(&p.cur_tok, new_tok)
	}
	return contains_dash
}

// Commit a speculatively lexed next token as the current token without re-lexing.
advance_to :: #force_inline proc "contextless" (p: ^Parser, next_tok: lexer.Token) {
	p.prev_token_end = p.cur_tok.end
	lexer.store_token(&p.cur_tok, next_tok)
}

// Speculatively lex the next token; if its kind matches `expected_next`, commit it and return true.
// Otherwise rewind the lexer cleanly and return false.
@(require_results)
eat_if_next :: #force_inline proc "contextless" (p: ^Parser, expected_next: lexer.Token_Kind) -> bool {
	lex_cp := lex_checkpoint(p)
	next := lex_next_token(p)
	if next.kind == expected_next {
		advance_to(p, next)
		return true
	}
	lex_rewind(p, lex_cp)
	return false
}

// Consume current token if it matches `kind`; return true iff consumed.
// Rejects Unicode-escaped tokens when `kind` is a keyword.
@(require_results)
eat :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if p.cur_tok.kind == kind {
		if intrinsics.unlikely(lexer.kind_is_any_keyword(kind) && lexer.token_is_escaped(p.cur_tok)) {
			_reject_escaped_keyword_cold(p, p.cur_tok)
		}
		advance(p)
		return true
	}
	return false
}

// Consume current token if it matches `kind` (ignoring whether it matched).
// Rejects Unicode-escaped tokens when `kind` is a keyword.
bump :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) {
	if p.cur_tok.kind == kind {
		if intrinsics.unlikely(lexer.kind_is_any_keyword(kind) && lexer.token_is_escaped(p.cur_tok)) {
			_reject_escaped_keyword_cold(p, p.cur_tok)
		}
		advance(p)
	}
}

// Unconditionally consume the current token.
bump_any :: #force_inline proc "contextless" (p: ^Parser) {
	advance(p)
}

// Expect and consume `kind`, or emit DIAG_P_EXPECTED_TOKEN (fatal in Fail_Fast mode).
// Rejects Unicode-escaped tokens when `kind` is a keyword.
expect :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if intrinsics.likely(p.cur_tok.kind == kind) {
		if intrinsics.unlikely(lexer.kind_is_any_keyword(kind) && lexer.token_is_escaped(p.cur_tok)) {
			_reject_escaped_keyword_cold(p, p.cur_tok)
		}
		advance(p)
		return true
	}
	return _expect_error(p, kind)
}

@(private = "file", cold)
_expect_error :: #force_no_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	d := diag.Diagnostic{
		span     = lexer.token_span(p.cur_tok),
		code     = diag.DIAG_P_EXPECTED_TOKEN,
		severity = .Error,
		tag      = "expected_token",
		expected = token_kind_str(kind),
		found    = token_display_name(p, p.cur_tok),
	}
	if p.opts.recovery_mode == .Fail_Fast {
		set_fatal_error(p, d)
	} else {
		_ = error_push(p, d)
	}
	return false
}

// Expect `kind` without advancing, or emit DIAG_P_EXPECTED_TOKEN (fatal in Fail_Fast mode).
expect_without_advance :: proc "contextless" (p: ^Parser, kind: lexer.Token_Kind) -> bool {
	if p.cur_tok.kind == kind {
		return true
	}
	return _expect_error(p, kind)
}

// Expect and consume closing delimiter `kind`, attaching an Opened_At label for `opening_span` on mismatch.
expect_closing :: #force_inline proc "contextless" (p: ^Parser, kind: lexer.Token_Kind, opening_span: sp.Span) -> bool {
	if intrinsics.likely(p.cur_tok.kind == kind) {
		advance(p)
		return true
	}
	return _expect_closing_error(p, kind, opening_span)
}

@(private = "file", cold)
_expect_closing_error :: #force_no_inline proc "contextless" (
	p: ^Parser,
	kind: lexer.Token_Kind,
	opening_span: sp.Span,
) -> bool {
	labels, _ := arena.alloc_slice(p.a, diag.Diag_Label, 1)
	if len(labels) == 1 {
		labels[0] = diag.Diag_Label{
			span      = opening_span,
			source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
			kind      = .Opened_At,
		}
	}
	d := diag.Diagnostic{
		span     = lexer.token_span(p.cur_tok),
		code     = diag.DIAG_P_UNCLOSED_DELIM,
		severity = .Error,
		tag      = "unclosed_delimiter",
		expected = token_kind_str(kind),
		found    = token_display_name(p, p.cur_tok),
		labels   = labels,
	}
	if p.opts.recovery_mode == .Fail_Fast {
		set_fatal_error(p, d)
	} else {
		_ = error_push(p, d)
	}
	return false
}

// Return true iff Automatic Semicolon Insertion (ECMAScript §12.10) permits a semicolon at the current token.
@(require_results)
can_insert_semicolon :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	k := p.cur_tok.kind
	return(
		k == .Semicolon ||
		k == .R_Curly ||
		k == .Eof ||
		k == .Host_Stop ||
		lexer.token_is_on_new_line(p.cur_tok) \
	)
}

// Consume `;` or apply Automatic Semicolon Insertion; emits DIAG_P_AUTO_SEMICOLON on failure.
asi :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.likely(p.cur_tok.kind == .Semicolon) {
		advance(p)
		return true
	}
	if intrinsics.likely(can_insert_semicolon(p)) {
		return true
	}
	return _asi_error(p)
}

@(private = "file", cold)
_asi_error :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	d := diag.Diagnostic{
		span     = lexer.token_span(p.cur_tok),
		code     = diag.DIAG_P_AUTO_SEMICOLON,
		severity = .Error,
		tag      = "missing_semicolon",
		expected = ";",
		found    = token_display_name(p, p.cur_tok),
	}
	if p.opts.recovery_mode == .Fail_Fast {
		set_fatal_error(p, d)
	} else {
		_ = error_push(p, d)
	}
	return false
}

// --- Contextual re-lexing ---

// Re-lex current `/` or `/=` token as a RegExp literal in place, returning (pattern, flags).
// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(cold, require_results)
read_regex :: #force_no_inline proc "contextless" (p: ^Parser) -> (pattern: string, flags: ast.RegExp_Flags) {
	p.lex.trivia.previous_token = p.cur_tok
	{
		context = runtime.default_context()
		p.cur_tok = lexer.next_regex(&p.lex, p.cur_tok.kind)
	}
	raw := lexer.token_raw(&p.lex, p.cur_tok)
	if len(raw) >= 1 && p.lex.last_regex_pattern_end > p.cur_tok.start {
		pat_end_rel := p.lex.last_regex_pattern_end - p.cur_tok.start
		if pat_end_rel >= 1 && int(pat_end_rel) <= len(raw) {
			pattern = raw[1:pat_end_rel]
		}
	}
	flags = _lexer_to_ast_regex_flags(p.lex.last_regex_flags)
	return pattern, flags
}

// Re-lex current `}` closing a template `${...}` substitution into Template_Middle or Template_Tail.
// TODO(wave5-merge): remove context shim once lexer proc is contextless
re_lex_template_substitution_tail :: #force_no_inline proc "contextless" (p: ^Parser) {
	p.lex.trivia.previous_token = p.cur_tok
	context = runtime.default_context()
	p.cur_tok = lexer.next_template_substitution_tail(&p.lex)
}

// Re-lex a single `>` into `>`, `>=`, `>>`, `>>=`, `>>>`, or `>>>=` and return the new Token_Kind.
// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(require_results)
re_lex_right_angle :: #force_no_inline proc "contextless" (p: ^Parser) -> lexer.Token_Kind {
	p.lex.trivia.previous_token = p.cur_tok
	context = runtime.default_context()
	p.cur_tok = lexer.re_lex_right_angle(&p.lex)
	return p.cur_tok.kind
}

// Split `<`, `<<` (offset=2), or `<<=` (offset=3) into a single `.L_Angle` for TS generics.
// Returns true iff p.cur_tok is now `.L_Angle`.
@(require_results)
re_lex_ts_l_angle :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.likely(p.cur_tok.kind == .L_Angle) {
		return true
	}
	if p.cur_tok.kind == .Shift_Left || p.cur_tok.kind == .Shift_Left_Eq {
		return _re_lex_ts_l_angle_ctx(p)
	}
	return false
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_re_lex_ts_l_angle_ctx :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	offset: u32 = 2 if p.cur_tok.kind == .Shift_Left else 3
	p.lex.trivia.previous_token = p.cur_tok
	context = runtime.default_context()
	p.cur_tok = lexer.re_lex_as_typescript_l_angle(&p.lex, offset)
	return true
}

// Split `>`, `>>` (offset=2), `>>>`/`>>=` (offset=3), or `>>>=` (offset=4) into a single `.R_Angle`.
// Returns true iff p.cur_tok is now `.R_Angle`.
@(require_results)
re_lex_ts_r_angle :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.likely(p.cur_tok.kind == .R_Angle) {
		return true
	}
	#partial switch p.cur_tok.kind {
	case .Shift_Right, .Shift_Right3, .Shift_Right_Eq, .Shift_Right3_Eq:
		return _re_lex_ts_r_angle_ctx(p)
	}
	return false
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_re_lex_ts_r_angle_ctx :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	offset: u32 = 2
	#partial switch p.cur_tok.kind {
	case .Shift_Right:
		offset = 2
	case .Shift_Right3, .Shift_Right_Eq:
		offset = 3
	case .Shift_Right3_Eq:
		offset = 4
	}
	p.lex.trivia.previous_token = p.cur_tok
	context = runtime.default_context()
	p.cur_tok = lexer.re_lex_as_typescript_r_angle(&p.lex, offset)
	return true
}

// Contextless numeric / template value shims (fast inline paths avoid runtime.default_context()).
@(require_results)
lex_parse_int :: #force_inline proc "contextless" (
	raw: string,
	kind: lexer.Token_Kind,
	has_separator: bool,
) -> (
	f64,
	bool,
) #no_bounds_check {
	if intrinsics.likely(kind == .Decimal && !has_separator && len(raw) > 0 && len(raw) <= 19) {
		result: u64 = 0
		for i in 0 ..< len(raw) {
			d := raw[i] - '0'
			if intrinsics.unlikely(d > 9) {
				return 0, false
			}
			result = result * 10 + u64(d)
		}
		return f64(result), true
	}
	return _lex_parse_int_ctx(raw, kind, has_separator)
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_lex_parse_int_ctx :: #force_no_inline proc "contextless" (
	raw: string,
	kind: lexer.Token_Kind,
	has_separator: bool,
) -> (
	f64,
	bool,
) {
	context = runtime.default_context()
	return lexer.parse_int(raw, kind, has_separator)
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(cold, require_results)
lex_parse_float :: #force_no_inline proc "contextless" (
	raw: string,
	has_separator: bool,
	alloc: mem.Allocator,
) -> (
	f64,
	bool,
) {
	context = runtime.default_context()
	return lexer.parse_float(raw, has_separator, alloc)
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(cold, require_results)
lex_parse_bigint_canonical :: #force_no_inline proc "contextless" (
	raw: string,
	kind: lexer.Token_Kind,
	alloc: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	context = runtime.default_context()
	return lexer.parse_bigint_canonical(raw, kind, alloc)
}

@(private = "file", require_results)
_template_inner_raw :: #force_inline proc "contextless" (l: ^lexer.Lexer, tok: lexer.Token) -> string {
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	trail: u32 = 2 if (tok.kind == .Template_Head || tok.kind == .Template_Middle) else 1
	if tok.start < l.base_offset ||
		tok.end < tok.start ||
		local_end - local_start < 1 + trail ||
		uint(local_end) > uint(len(l.bytes)) {
		return ""
	}
	#no_bounds_check return string(l.bytes[local_start + 1:local_end - trail])
}

@(require_results)
lex_template_cooked :: #force_inline proc "contextless" (p: ^Parser, tok: lexer.Token) -> lexer.Template_Cooked {
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		return _lex_template_cooked_ctx(p, tok)
	}
	return lexer.Template_Cooked{
		value              = str.JS_String(_template_inner_raw(&p.lex, tok)),
		valid              = true,
		has_lone_surrogate = false,
	}
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_lex_template_cooked_ctx :: #force_no_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
) -> lexer.Template_Cooked {
	context = runtime.default_context()
	return lexer.token_template_cooked(&p.lex, tok)
}

@(require_results)
lex_template_raw :: #force_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
) -> (
	raw: string,
	owned: bool,
	err: mem.Allocator_Error,
) #no_bounds_check {
	inner := _template_inner_raw(&p.lex, tok)
	bytes := transmute([]u8)inner
	for i in 0 ..< len(bytes) {
		if intrinsics.unlikely(bytes[i] == '\r') {
			return _lex_template_raw_ctx(p, tok)
		}
	}
	return inner, false, .None
}

// TODO(wave5-merge): remove context shim once lexer proc is contextless
@(private = "file", cold, require_results)
_lex_template_raw_ctx :: #force_no_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
) -> (
	raw: string,
	owned: bool,
	err: mem.Allocator_Error,
) {
	context = runtime.default_context()
	return lexer.token_template_raw(&p.lex, tok, p.alloc)
}

// --- Speculative lookahead & checkpoints ---

// Capture a lightweight checkpoint of parser, lexer, diagnostics, and auxiliary state.
@(require_results)
checkpoint :: proc "contextless" (p: ^Parser) -> Parser_Checkpoint {
	return Parser_Checkpoint{
		lex_cp                     = lex_checkpoint(p),
		cur_tok                    = p.cur_tok,
		prev_token_end             = p.prev_token_end,
		cover_parenthesized_len    = p.state.cover_parenthesized.len,
		parenthesized_targets_len  = len(p.state.parenthesized_targets),
		dynamic_imports_len        = 0 if p.opts.skip_module_record else len(p.module_builder.record.dynamic_imports),
		import_metas_len           = 0 if p.opts.skip_module_record else len(p.module_builder.record.import_metas),
		deferred_script_errors_len = len(p.state.deferred_script_errors),
		deferred_module_errors_len = len(p.state.deferred_module_errors),
		has_module_syntax          = p.state.has_module_syntax,
		fatal_error_set            = p.fatal_error_set,
	}
}

// Roll back parser, lexer, diagnostics, cover state, and module expression records to cp.
// Note: `lex_rewind` rewinds the shared `p.lex.bag` (== `p.bag`) back to `cp.lex_cp.diag_len`.
rewind :: proc "contextless" (p: ^Parser, cp: Parser_Checkpoint) {
	lex_rewind(p, cp.lex_cp)
	p.cur_tok = cp.cur_tok
	lexer.rewrite_last_collected_token(&p.lex, p.cur_tok)
	p.prev_token_end = cp.prev_token_end
	if p.state.cover_parenthesized.len > cp.cover_parenthesized_len {
		p.state.cover_parenthesized.len = cp.cover_parenthesized_len
	}
	if intrinsics.unlikely(
		len(p.state.parenthesized_targets) > cp.parenthesized_targets_len ||
		(!p.opts.skip_module_record &&
			(len(p.module_builder.record.dynamic_imports) > cp.dynamic_imports_len ||
				len(p.module_builder.record.import_metas) > cp.import_metas_len)) ||
		len(p.state.deferred_script_errors) > cp.deferred_script_errors_len ||
		len(p.state.deferred_module_errors) > cp.deferred_module_errors_len,
	) {
		_rewind_trim_dynamic_state_ctx(p, cp)
	}
	state_trim_maps_from(&p.state, cp.cur_tok.start)
	p.state.has_module_syntax = cp.has_module_syntax
	p.fatal_error_set = cp.fatal_error_set
}

@(private = "file", cold)
_rewind_trim_dynamic_state_ctx :: #force_no_inline proc "contextless" (p: ^Parser, cp: Parser_Checkpoint) {
	context = runtime.default_context()
	if len(p.state.parenthesized_targets) > cp.parenthesized_targets_len {
		resize(&p.state.parenthesized_targets, cp.parenthesized_targets_len)
	}
	if !p.opts.skip_module_record {
		if len(p.module_builder.record.dynamic_imports) > cp.dynamic_imports_len {
			resize(&p.module_builder.record.dynamic_imports, cp.dynamic_imports_len)
		}
		if len(p.module_builder.record.import_metas) > cp.import_metas_len {
			resize(&p.module_builder.record.import_metas, cp.import_metas_len)
		}
	}
	if len(p.state.deferred_script_errors) > cp.deferred_script_errors_len {
		resize(&p.state.deferred_script_errors, cp.deferred_script_errors_len)
	}
	if len(p.state.deferred_module_errors) > cp.deferred_module_errors_len {
		resize(&p.state.deferred_module_errors, cp.deferred_module_errors_len)
	}
}

// Resume lexing from cp while retaining trivia collected since cp.
// TODO(wave5-merge): remove context shim once lexer proc is contextless
resume :: #force_no_inline proc "contextless" (p: ^Parser, cp: Parser_Checkpoint) {
	{
		context = runtime.default_context()
		lexer.resume(&p.lex, cp.lex_cp)
	}
	p.cur_tok = cp.cur_tok
	p.prev_token_end = cp.prev_token_end
}

// Speculatively peek the next token after cur_tok without mutating parser/lexer state.
@(require_results)
peek_token :: proc "contextless" (p: ^Parser) -> lexer.Token {
	cp := lex_checkpoint(p)
	tok := lex_next_token(p)
	lex_rewind(p, cp)
	return tok
}

// --- Recursion depth guard ---

// Increment recursion depth; returns false and sets DIAG_P_DEPTH_LIMIT fatal error if max_depth is reached.
@(require_results)
enter_depth :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	if intrinsics.unlikely(p.depth >= p.max_depth) {
		_depth_limit_error(p)
		return false
	}
	p.depth += 1
	return true
}

@(private = "file", cold)
_depth_limit_error :: #force_no_inline proc "contextless" (p: ^Parser) {
	set_fatal_error(p, diag.Diagnostic{
		span     = lexer.token_span(p.cur_tok),
		code     = diag.DIAG_P_DEPTH_LIMIT,
		severity = .Error,
		tag      = "recursion_depth_limit",
		hint     = "simplify_nesting",
	})
}

// Decrement recursion depth on scope exit.
exit_depth :: #force_inline proc "contextless" (p: ^Parser) {
	if p.depth > 0 {
		p.depth -= 1
	}
}

// --- Token classification helpers (ECMAScript / Oxc parity) ---

// Return true iff `kind` is valid as an ECMAScript IdentifierReference in the current parser Context.
@(require_results)
is_identifier_reference :: #force_inline proc "contextless" (
	p: ^Parser,
	kind: lexer.Token_Kind,
) -> bool {
	if lexer.kind_is_identifier(kind) {
		return true
	}
	if kind == .Await {
		return !ctx_has_await(p.ctx)
	}
	if kind == .Yield {
		return !ctx_has_yield(p.ctx)
	}
	return false
}

// Return true iff `kind` is valid as an ECMAScript BindingIdentifier in the current parser Context.
@(require_results)
is_binding_identifier :: #force_inline proc "contextless" (
	p: ^Parser,
	kind: lexer.Token_Kind,
) -> bool {
	if lexer.kind_is_identifier(kind) {
		return true
	}
	if kind == .Await {
		return !ctx_has_await(p.ctx)
	}
	if kind == .Yield {
		return !ctx_has_yield(p.ctx)
	}
	return false
}

// Return true iff `kind` following `let` initiates a lexical `let` declaration rather than an expression.
@(require_results)
is_after_let :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> bool {
	return(
		kind != .In &&
		kind != .Instanceof &&
		(kind == .L_Curly || kind == .L_Brack || kind == .Ident || lexer.kind_is_any_keyword(kind)) \
	)
}

// Return true iff `kind` following `await` or `yield` indicates an operand rather than a binary operator.
@(require_results)
is_after_await_or_yield :: #force_inline proc "contextless" (kind: lexer.Token_Kind) -> bool {
	return(
		!lexer.kind_is_binary_op(kind) &&
		(lexer.kind_is_literal(kind) || lexer.kind_is_identifier_name(kind)) \
	)
}

// Scan a raw string literal (with or without surrounding quotes) for legacy octal (\1..\7, \00..\07)
// or non-octal decimal (\8, \9, \08, \09) escape sequences.
@(require_results)
cur_string_has_legacy_octal_escape :: proc "contextless" (raw: string) -> bool {
	bytes := transmute([]u8)raw
	n := len(bytes)
	i := 0
	for i < n {
		if bytes[i] == '\\' && i + 1 < n {
			next := bytes[i + 1]
			if next >= '1' && next <= '9' {
				return true
			}
			if next == '0' && i + 2 < n && bytes[i + 2] >= '0' && bytes[i + 2] <= '9' {
				return true
			}
			i += 2
			continue
		}
		i += 1
	}
	return false
}

// Return canonical token spelling for diagnostic expected/found fields.
@(require_results)
token_kind_str :: proc "contextless" (kind: lexer.Token_Kind) -> string {
	if lexer.kind_is_any_keyword(kind) {
		return lexer.keyword_to_str(kind)
	}
	#partial switch kind {
	case .Eof:             return "EOF"
	case .Host_Stop:       return "host_stop"
	case .Ident:           return "identifier"
	case .Private_Ident:   return "private_identifier"
	case .Hashbang:        return "#!"
	case .L_Paren:         return "("
	case .R_Paren:         return ")"
	case .L_Brack:         return "["
	case .R_Brack:         return "]"
	case .L_Curly:         return "{"
	case .R_Curly:         return "}"
	case .Dot:             return "."
	case .Dot3:            return "..."
	case .Semicolon:       return ";"
	case .Comma:           return ","
	case .Colon:           return ":"
	case .At:              return "@"
	case .Tilde:           return "~"
	case .Bang:            return "!"
	case .Question:        return "?"
	case .Question2:       return "??"
	case .Question_Dot:    return "?."
	case .Arrow:           return "=>"
	case .Eq:              return "="
	case .Eq2:             return "=="
	case .Eq3:             return "==="
	case .Neq:             return "!="
	case .Neq2:            return "!=="
	case .L_Angle:         return "<"
	case .Lt_Eq:           return "<="
	case .R_Angle:         return ">"
	case .Gt_Eq:           return ">="
	case .Shift_Left:      return "<<"
	case .Shift_Right:     return ">>"
	case .Shift_Right3:    return ">>>"
	case .Plus:            return "+"
	case .Plus2:           return "++"
	case .Minus:           return "-"
	case .Minus2:          return "--"
	case .Star:            return "*"
	case .Star2:           return "**"
	case .Slash:           return "/"
	case .Percent:         return "%"
	case .Amp:             return "&"
	case .Amp2:            return "&&"
	case .Pipe:            return "|"
	case .Pipe2:           return "||"
	case .Caret:           return "^"
	case .Plus_Eq:         return "+="
	case .Minus_Eq:        return "-="
	case .Star_Eq:         return "*="
	case .Star2_Eq:        return "**="
	case .Slash_Eq:        return "/="
	case .Percent_Eq:      return "%="
	case .Shift_Left_Eq:   return "<<="
	case .Shift_Right_Eq:  return ">>="
	case .Shift_Right3_Eq: return ">>>="
	case .Amp_Eq:          return "&="
	case .Amp2_Eq:         return "&&="
	case .Pipe_Eq:         return "|="
	case .Pipe2_Eq:        return "||="
	case .Caret_Eq:        return "^="
	case .Question2_Eq:    return "??="
	case .Str:             return "string"
	case .RegExp:          return "regexp"
	case .No_Sub_Template, .Template_Head, .Template_Middle, .Template_Tail:
		return "template"
	}
	if lexer.kind_is_number(kind) {
		return "number"
	}
	return "token"
}

// Return concise token text for diagnostic `found` fields.
@(require_results)
token_display_name :: proc "contextless" (p: ^Parser, tok: lexer.Token) -> string {
	if tok.kind == .Eof {
		return "EOF"
	}
	if tok.kind == .Host_Stop {
		return "host_stop"
	}
	raw := lexer.token_raw(&p.lex, tok)
	if len(raw) > 0 && len(raw) <= 32 {
		return raw
	}
	return token_kind_str(tok.kind)
}

@(private = "file", require_results)
_lexer_to_ast_regex_flags :: #force_inline proc "contextless" (
	lf: lexer.RegExp_Flags,
) -> ast.RegExp_Flags {
	out: ast.RegExp_Flags
	if .G in lf { out += {.Global} }
	if .I in lf { out += {.Ignore_Case} }
	if .M in lf { out += {.Multiline} }
	if .S in lf { out += {.Dot_All} }
	if .U in lf { out += {.Unicode} }
	if .Y in lf { out += {.Sticky} }
	if .D in lf { out += {.Has_Indices} }
	if .V in lf { out += {.Unicode_Sets} }
	return out
}
