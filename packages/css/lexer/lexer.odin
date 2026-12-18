#+vet explicit-allocators
package css_lexer

import "base:intrinsics"
import "core:mem"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// Token.aux value on Token_Kind.R_Angle when lexed as the Vue scoped `>>>` deep combinator.
R_ANGLE_AUX_VUE_DEEP :: u16(3)

// Contextual lexing modes required by CSS Syntax L3 and Tailwind v4 microgrammars.
Lex_Context :: enum u8 {
	Regular               = 0,
	Unicode_Range         = 1,
	Nth                   = 2,
	Tailwind_Utility      = 3,
	Tailwind_Utility_Name = 4,
}

#assert(size_of(Lex_Context) == 1)

// Configuration for Lexer; zero value {} is standard CSS Stylesheet mode with comment recording enabled.
Lexer_Options :: struct {
	source_opts:     css_syntax.Css_Source_Options,
	skip_comments:   bool,
	emit_whitespace: bool,
	host_stop_tag:   string, // e.g., "</style>" for .Embedded_Style (matched ASCII case-insensitively)
}

// Compact POD checkpoint saved and restored across speculative parser lookahead.
Lexer_Checkpoint :: struct {
	pos:           u32,
	prev_end:      u32,
	comments_len:  int,
	diag_len:      int,
	pending_flags: css_syntax.Token_Flags,
}

// High-performance CSS Syntax L3 + Modern CSS lexer with NEON SIMD fast paths,
// comment trivia side-table, checkpoint/rewind, host offsets, and contextual re-lexing.
Lexer :: struct {
	sf:            ^source.Source_File,
	bag:           ^diag.Diag_Bag,
	allocator:     mem.Allocator,
	opts:          Lexer_Options,
	bytes:         []u8,
	base_offset:   u32,
	source_id:     sp.Source_Id,
	pos:           u32,
	prev_end:      u32,
	pending_flags: css_syntax.Token_Flags,
	comments:      [dynamic]Css_Trivia_Comment,
}

// Initialize l over sf with optional diagnostic sink bag and options opts on allocator.
// Performs zero allocations on init; the comments buffer grows lazily on first comment when !opts.skip_comments.
init :: proc(
	l: ^Lexer,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Lexer_Options = {},
	allocator: mem.Allocator = context.allocator,
) {
	if l == nil {
		return
	}
	text := sf.text if sf != nil else ""
	base_offset := sf.desc.base_offset if sf != nil else 0
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	init_string(l, text, bag, opts, base_offset, source_id, allocator)
	l.sf = sf
}

// Initialize l directly over a UTF-8 string slice without requiring a Source_File wrapper.
// Performs zero allocations on init.
init_string :: proc(
	l: ^Lexer,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Lexer_Options = {},
	base_offset: u32 = 0,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	allocator: mem.Allocator = context.allocator,
) {
	if l == nil {
		return
	}
	bytes := transmute([]u8)text
	max_len := uint(max(u32) - 1 - base_offset) if base_offset < max(u32) - 1 else 0
	if uint(len(bytes)) > max_len {
		bytes = bytes[:max_len]
	}
	start_pos: u32 = 0
	// Strip UTF-8 BOM at local offset 0 (CSS Syntax L3 §3.2) without setting .Preceding_Whitespace.
	if len(bytes) >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
		start_pos = 3
	}

	l^ = Lexer{
		bag         = bag,
		allocator   = allocator,
		opts        = opts,
		bytes       = bytes,
		base_offset = base_offset,
		source_id   = source_id,
		pos         = start_pos,
		prev_end    = start_pos,
	}
	l.comments.allocator = allocator
}

// Release all dynamic buffers owned by l and zero it.
destroy :: proc(l: ^Lexer) {
	if l == nil {
		return
	}
	delete(l.comments)
	l^ = {}
}

// Return true iff tok is a Vue scoped `>>>` deep combinator token.
@(require_results)
token_is_vue_deep :: #force_inline proc "contextless" (tok: css_syntax.Token) -> bool {
	return tok.kind == .R_Angle && tok.aux == R_ANGLE_AUX_VUE_DEEP
}

// Capture a lightweight POD checkpoint of the lexer, trivia side-table, and diagnostic bag.
@(require_results)
checkpoint :: proc "contextless" (l: ^Lexer) -> Lexer_Checkpoint {
	diag_len := len(l.bag.items) if l.bag != nil else 0
	return Lexer_Checkpoint{
		pos           = l.pos,
		prev_end      = l.prev_end,
		comments_len  = len(l.comments),
		diag_len      = diag_len,
		pending_flags = l.pending_flags,
	}
}

// Restore lexer cursor, pending flags, comments slice, and diagnostic bag back to cp.
rewind :: proc(l: ^Lexer, cp: Lexer_Checkpoint) {
	l.pos = cp.pos
	l.prev_end = cp.prev_end
	l.pending_flags = cp.pending_flags
	if len(l.comments) > cp.comments_len {
		resize(&l.comments, cp.comments_len)
	}
	if l.bag != nil {
		diag.bag_rewind(l.bag, cp.diag_len)
	}
}

// Return the raw source slice covered by tok (zero-copy).
@(require_results)
token_raw :: #force_inline proc "contextless" (l: ^Lexer, tok: css_syntax.Token) -> string {
	if l == nil || tok.start < l.base_offset || tok.end < tok.start {
		return ""
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	if uint(local_end) > uint(len(l.bytes)) {
		return ""
	}
	#no_bounds_check return string(l.bytes[local_start:local_end])
}

// Return all comments collected by l in source order.
@(require_results)
lexer_comments :: #force_inline proc "contextless" (l: ^Lexer) -> []Css_Trivia_Comment {
	return l.comments[:]
}

// Speculatively peek the next token in .Regular context without mutating lexer state, comments, or diagnostics.
@(require_results)
peek_token :: proc(l: ^Lexer) -> css_syntax.Token {
	cp := checkpoint(l)
	tok := next_token(l)
	rewind(l, cp)
	return tok
}

// Speculatively peek the next token in ctx without mutating lexer state, comments, or diagnostics.
@(require_results)
peek_token_in :: proc(l: ^Lexer, ctx: Lex_Context) -> css_syntax.Token {
	cp := checkpoint(l)
	tok := next_token_in(l, ctx)
	rewind(l, cp)
	return tok
}

// Lex the next token in .Regular context (hot path).
@(require_results)
next_token :: proc(l: ^Lexer) -> css_syntax.Token {
	return next_token_in(l, .Regular)
}

// Lex the next token in the specified contextual mode ctx.
@(require_results)
next_token_in :: proc(l: ^Lexer, ctx: Lex_Context) -> css_syntax.Token {
	flags, ws_tok, emitted_ws := _skip_trivia_or_emit_ws(l)
	if emitted_ws {
		return ws_tok
	}

	bytes := l.bytes
	n := u32(len(bytes))
	start := l.pos

	if start >= n {
		l.prev_end = n
		return css_syntax.Token{
			start = n + l.base_offset,
			end   = n + l.base_offset,
			kind  = .Eof,
			flags = flags,
		}
	}

	if intrinsics.unlikely(len(l.opts.host_stop_tag) > 0) && _matches_host_stop(bytes, start, l.opts.host_stop_tag) {
		l.prev_end = start
		return css_syntax.Token{
			start = start + l.base_offset,
			end   = start + l.base_offset,
			kind  = .Host_Stop,
			flags = flags,
		}
	}

	switch ctx {
	case .Regular:
		return _lex_regular_token(l, start, flags)
	case .Unicode_Range:
		return _lex_unicode_range_token(l, start, flags)
	case .Nth:
		return _lex_nth_token(l, start, flags)
	case .Tailwind_Utility:
		return _lex_tailwind_utility_token(l, start, flags)
	case .Tailwind_Utility_Name:
		return _lex_tailwind_utility_name_token(l, start, flags)
	}

	return _lex_regular_token(l, start, flags)
}

// Re-lex a previously consumed token (e.g., .Ident "U") starting from prev_tok.start in .Unicode_Range context.
@(require_results)
relex_unicode_range :: proc(l: ^Lexer, prev_tok: css_syntax.Token) -> css_syntax.Token {
	return _relex_in(l, prev_tok, .Unicode_Range)
}

// Re-lex a previously consumed token (e.g., .Dimension "2n") starting from prev_tok.start in .Nth context.
@(require_results)
relex_nth :: proc(l: ^Lexer, prev_tok: css_syntax.Token) -> css_syntax.Token {
	return _relex_in(l, prev_tok, .Nth)
}

// --- Internal helpers ---

@(private = "file", require_results)
_relex_in :: proc(l: ^Lexer, prev_tok: css_syntax.Token, ctx: Lex_Context) -> css_syntax.Token {
	if prev_tok.start < l.base_offset {
		return prev_tok
	}
	local_start := prev_tok.start - l.base_offset
	if local_start > u32(len(l.bytes)) {
		return prev_tok
	}
	l.pos = local_start
	l.prev_end = local_start
	l.pending_flags = prev_tok.flags & {.Preceding_Whitespace, .Preceding_Newline, .Follows_Comment}
	if l.bag != nil {
		keep := len(l.bag.items)
		for keep > 0 && l.bag.items[keep - 1].span.start >= prev_tok.start {
			keep -= 1
		}
		if keep < len(l.bag.items) {
			diag.bag_rewind(l.bag, keep)
		}
	}
	return next_token_in(l, ctx)
}

@(private = "file", require_results)
_finish_token :: #force_inline proc "contextless" (
	l: ^Lexer,
	kind: css_syntax.Token_Kind,
	local_start, local_end: u32,
	flags: css_syntax.Token_Flags,
	aux: u16 = 0,
) -> css_syntax.Token {
	l.pos = local_end
	l.prev_end = local_end
	return css_syntax.Token{
		start = local_start + l.base_offset,
		end   = local_end + l.base_offset,
		kind  = kind,
		flags = flags,
		aux   = aux,
	}
}

// Skip comments and (when !emit_whitespace) CSS whitespace, returning accumulated Token_Flags.
// When emit_whitespace is true and whitespace is reached, returns a .Whitespace token directly.
@(private = "file", require_results)
_skip_trivia_or_emit_ws :: proc(
	l: ^Lexer,
) -> (
	flags: css_syntax.Token_Flags,
	ws_tok: css_syntax.Token,
	emitted_ws: bool,
) {
	bytes := l.bytes
	n := u32(len(bytes))
	pos := l.pos
	flags = l.pending_flags
	l.pending_flags = {}
	allow_line_comments := css_syntax.css_options_has_dialect(l.opts.source_opts, .Allow_Line_Comments)

	for pos < n {
		b := bytes[pos]

		// CSS whitespace.
		if CSS_WHITESPACE_LUT[b] {
			ws_end, has_nl := scan_whitespace_simd(bytes, pos)
			if l.opts.emit_whitespace {
				l.pos = ws_end
				l.prev_end = ws_end
				next_pending := css_syntax.Token_Flags{.Preceding_Whitespace}
				if has_nl {
					next_pending += {.Preceding_Newline}
				}
				l.pending_flags = next_pending
				return {}, css_syntax.Token{
					start = pos + l.base_offset,
					end   = ws_end + l.base_offset,
					kind  = .Whitespace,
					flags = flags,
				}, true
			}
			flags += {.Preceding_Whitespace}
			if has_nl {
				flags += {.Preceding_Newline}
			}
			pos = ws_end
			continue
		}

		// Comments: `/* ... */` and optional `// ...`.
		if b == '/' && pos + 1 < n {
			b1 := bytes[pos + 1]
			if b1 == '*' {
				c_end, terminated, has_nl := scan_block_comment_simd(bytes, pos + 2)
				if !terminated {
					_emit_error(l, css_syntax.DIAG_C_UNTERMINATED_COMMENT, "unterminated_comment", pos, c_end)
				}
				if !l.opts.skip_comments {
					content_end := c_end - 2 if terminated else c_end
					_, _ = append(&l.comments, Css_Trivia_Comment{
						span                = sp.from_bounds(pos + l.base_offset, c_end + l.base_offset),
						content_span        = sp.from_bounds(pos + 2 + l.base_offset, content_end + l.base_offset),
						kind                = .Block,
						preceded_by_newline = .Preceding_Newline in flags,
					})
				}
				flags += {.Follows_Comment}
				if has_nl {
					flags += {.Preceding_Newline}
				}
				pos = c_end
				continue
			}
			if b1 == '/' && allow_line_comments {
				c_end := scan_line_comment_simd(bytes, pos + 2)
				if !l.opts.skip_comments {
					_, _ = append(&l.comments, Css_Trivia_Comment{
						span                = sp.from_bounds(pos + l.base_offset, c_end + l.base_offset),
						content_span        = sp.from_bounds(pos + 2 + l.base_offset, c_end + l.base_offset),
						kind                = .Line,
						preceded_by_newline = .Preceding_Newline in flags,
					})
				}
				flags += {.Follows_Comment}
				pos = c_end
				continue
			}
		}

		break
	}

	l.pos = pos
	return flags, {}, false
}

// Lex one token in .Regular context starting at start (guaranteed start < len(l.bytes)).
@(private = "file", require_results)
_lex_regular_token :: proc(
	l: ^Lexer,
	start: u32,
	flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	n := u32(len(bytes))
	b := bytes[start]

	// Fast ASCII identifier path.
	if ASCII_IDENT_START_LUT[b] {
		kind, end, extra, aux := _scan_ident_like_token(l, start)
		return _finish_token(l, kind, start, end, flags | extra, aux)
	}

	// Fast ASCII digit path.
	if b >= '0' && b <= '9' {
		kind, end, extra, aux := _scan_numeric_token(l, start)
		return _finish_token(l, kind, start, end, flags | extra, aux)
	}

	switch b {
	case '(':
		return _finish_token(l, .L_Paren, start, start + 1, flags)
	case ')':
		return _finish_token(l, .R_Paren, start, start + 1, flags)
	case '[':
		return _finish_token(l, .L_Brack, start, start + 1, flags)
	case ']':
		return _finish_token(l, .R_Brack, start, start + 1, flags)
	case '{':
		return _finish_token(l, .L_Curly, start, start + 1, flags)
	case '}':
		return _finish_token(l, .R_Curly, start, start + 1, flags)
	case ';':
		return _finish_token(l, .Semicolon, start, start + 1, flags)
	case ',':
		return _finish_token(l, .Comma, start, start + 1, flags)
	case '/':
		return _finish_token(l, .Slash, start, start + 1, flags)
	case '%':
		return _finish_token(l, .Percent, start, start + 1, flags)
	case '!':
		return _finish_token(l, .Bang, start, start + 1, flags)
	case '?':
		return _finish_token(l, .Question, start, start + 1, flags)
	case '=':
		return _finish_token(l, .Eq, start, start + 1, flags)

	case ':':
		if start + 1 < n && bytes[start + 1] == ':' {
			return _finish_token(l, .Colon2, start, start + 2, flags)
		}
		return _finish_token(l, .Colon, start, start + 1, flags)

	case '.':
		if start + 1 < n && _is_ascii_digit(bytes[start + 1]) {
			kind, end, extra, aux := _scan_numeric_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		return _finish_token(l, .Dot, start, start + 1, flags)

	case '+':
		if is_number_start_at(bytes, start) {
			kind, end, extra, aux := _scan_numeric_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		return _finish_token(l, .Plus, start, start + 1, flags)

	case '-':
		if is_number_start_at(bytes, start) {
			kind, end, extra, aux := _scan_numeric_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		if start + 2 < n && bytes[start + 1] == '-' && bytes[start + 2] == '>' {
			return _finish_token(l, .Cdc, start, start + 3, flags)
		}
		if is_ident_start_at(bytes, start) {
			kind, end, extra, aux := _scan_ident_like_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		return _finish_token(l, .Minus, start, start + 1, flags)

	case '<':
		if start + 3 < n && bytes[start + 1] == '!' && bytes[start + 2] == '-' && bytes[start + 3] == '-' {
			return _finish_token(l, .Cdo, start, start + 4, flags)
		}
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Lt_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .L_Angle, start, start + 1, flags)

	case '>':
		if css_syntax.css_options_has_dialect(l.opts.source_opts, .Vue_Scoped) &&
			start + 2 < n &&
			bytes[start + 1] == '>' &&
			bytes[start + 2] == '>' {
			return _finish_token(l, .R_Angle, start, start + 3, flags, R_ANGLE_AUX_VUE_DEEP)
		}
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Gt_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .R_Angle, start, start + 1, flags)

	case '*':
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Star_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .Star, start, start + 1, flags)

	case '~':
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Tilde_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .Tilde, start, start + 1, flags)

	case '|':
		if start + 1 < n {
			b1 := bytes[start + 1]
			if b1 == '|' {
				return _finish_token(l, .Pipe2, start, start + 2, flags)
			}
			if b1 == '=' {
				return _finish_token(l, .Pipe_Eq, start, start + 2, flags)
			}
		}
		return _finish_token(l, .Pipe, start, start + 1, flags)

	case '^':
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Caret_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .Caret, start, start + 1, flags)

	case '$':
		if start + 1 < n && bytes[start + 1] == '=' {
			return _finish_token(l, .Dollar_Eq, start, start + 2, flags)
		}
		return _finish_token(l, .Dollar, start, start + 1, flags)

	case '&':
		if css_syntax.css_options_has_dialect(l.opts.source_opts, .Html_Quote_Entities) {
			if quote, ent_len, ok := match_html_quote_entity(bytes, start); ok {
				return _scan_string_token(l, start, quote, ent_len, flags)
			}
		}
		return _finish_token(l, .Amp, start, start + 1, flags)

	case '"', '\'':
		return _scan_string_token(l, start, b, 1, flags)

	case '@':
		if is_ident_start_at(bytes, start + 1) {
			ident_end, ident_flags, has_eof_escape := _scan_ident_sequence(bytes, start + 1)
			if has_eof_escape {
				_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", ident_end - 1, ident_end)
			}
			return _finish_token(l, .At_Keyword, start, ident_end, flags | ident_flags)
		}
		return _finish_token(l, .At, start, start + 1, flags)

	case '#':
		if is_ident_char_or_escape_at(bytes, start + 1) {
			is_id := is_ident_start_at(bytes, start + 1)
			ident_end, ident_flags, has_eof_escape := _scan_ident_sequence(bytes, start + 1)
			if has_eof_escape {
				_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", ident_end - 1, ident_end)
			}
			if is_id {
				ident_flags += {.Hash_Id_Type}
			}
			return _finish_token(l, .Hash, start, ident_end, flags | ident_flags)
		}
		return _finish_token(l, .Delim, start, start + 1, flags, u16('#'))

	case '\\':
		if is_valid_escape_at(bytes, start) {
			kind, end, extra, aux := _scan_ident_like_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", start, start + 1)
		return _finish_token(l, .Delim, start, start + 1, flags, u16('\\'))
	}

	if b >= 0x80 {
		r, w := utf8.decode_rune_in_bytes(bytes[start:])
		if w > 0 && is_css_non_ascii_ident_rune(r) {
			kind, end, extra, aux := _scan_ident_like_token(l, start)
			return _finish_token(l, kind, start, end, flags | extra, aux)
		}
		step := u32(max(w, 1))
		delim_aux := u16(r) if (r >= 0 && r <= 0xFFFF) else 0
		return _finish_token(l, .Delim, start, start + step, flags | {.Has_Non_Ascii}, delim_aux)
	}

	return _finish_token(l, .Delim, start, start + 1, flags, u16(b))
}

// Scan a CSS string token starting at start with opening delimiter length open_len and quote byte ('"' or '\'').
@(private = "file", require_results)
_scan_string_token :: proc(
	l: ^Lexer,
	start: u32,
	quote: u8,
	open_len: u32,
	base_flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	n := u32(len(bytes))
	pos := start + open_len
	flags := base_flags
	html_entities := css_syntax.css_options_has_dialect(l.opts.source_opts, .Html_Quote_Entities)

	for {
		stop_pos, stop_kind, non_ascii := scan_string_simd(bytes, pos, quote, html_entities)
		if non_ascii {
			flags += {.Has_Non_Ascii}
		}

		switch stop_kind {
		case .Quote:
			return _finish_token(l, .Str, start, stop_pos + 1, flags)

		case .Amp:
			if q, ent_len, ok := match_html_quote_entity(bytes, stop_pos); ok && q == quote {
				return _finish_token(l, .Str, start, stop_pos + ent_len, flags)
			}
			pos = stop_pos + 1

		case .Backslash:
			flags += {.Escaped}
			if stop_pos + 1 >= n {
				// Unterminated string ending with '\' at EOF.
				_emit_error(l, css_syntax.DIAG_C_UNTERMINATED_STRING, "unterminated_string", start, n)
				return _finish_token(l, .Bad_Str, start, n, flags)
			}
			next := bytes[stop_pos + 1]
			if CSS_NEWLINE_LUT[next] {
				// Escaped line continuation inside string (CSS Syntax L3 §4.3.5).
				if next == '\r' && stop_pos + 2 < n && bytes[stop_pos + 2] == '\n' {
					pos = stop_pos + 3
				} else {
					pos = stop_pos + 2
				}
				continue
			}
			next_pos, _, esc_non_ascii := _consume_escape_raw(bytes, stop_pos)
			if esc_non_ascii {
				flags += {.Has_Non_Ascii}
			}
			pos = next_pos

		case .Newline:
			// Do not consume unescaped newline (CSS Syntax L3 §4.3.5).
			_emit_error(l, css_syntax.DIAG_C_UNTERMINATED_STRING, "unterminated_string", start, stop_pos)
			return _finish_token(l, .Bad_Str, start, stop_pos, flags)

		case .Nul:
			// NUL inside string triggers decode path to replace with U+FFFD.
			flags += {.Escaped}
			pos = stop_pos + 1

		case .Eof:
			_emit_error(l, css_syntax.DIAG_C_UNTERMINATED_STRING, "unterminated_string", start, n)
			return _finish_token(l, .Bad_Str, start, n, flags)
		}
	}
}

// Lex one token in .Unicode_Range context (CSS Fonts L4 `U+HHHHHH`, `U+HHHH-HHHH`, `U+4??`).
@(private = "file", require_results)
_lex_unicode_range_token :: proc(
	l: ^Lexer,
	start: u32,
	flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	n := u32(len(bytes))
	b := bytes[start]

	if (b == 'u' || b == 'U') && start + 1 < n && bytes[start + 1] == '+' {
		pos := start + 2
		hex_count := 0
		q_count := 0
		start_val: u32 = 0
		end_val: u32 = 0
		valid := true

		// Scan leading hex digits.
		for pos < n {
			d, is_hex := _hex_digit_value(bytes[pos])
			if !is_hex {
				break
			}
			if hex_count < 6 {
				start_val = (start_val << 4) | u32(d)
			}
			hex_count += 1
			pos += 1
		}

		// Scan optional trailing '?' wildcards.
		for pos < n && bytes[pos] == '?' {
			q_count += 1
			pos += 1
		}

		// Consume any stray hex digits following '?' as invalid.
		if q_count > 0 {
			for pos < n {
				if _, is_hex := _hex_digit_value(bytes[pos]); is_hex || bytes[pos] == '?' {
					valid = false
					pos += 1
				} else {
					break
				}
			}
		}

		total_first := hex_count + q_count
		if total_first == 0 || total_first > 6 {
			valid = false
		}

		if q_count > 0 {
			// A wildcard unicode-range cannot be followed by '-' (`U+????-2222`, `U+????-`).
			if pos < n && bytes[pos] == '-' {
				valid = false
				pos += 1
				for pos < n {
					if _, is_h := _hex_digit_value(bytes[pos]); is_h || bytes[pos] == '?' {
						pos += 1
					} else {
						break
					}
				}
			}
		} else if pos < n && bytes[pos] == '-' {
			// Explicit range form: U+start-end (1..6 hex digits, no wildcards, start <= end).
			if pos + 1 < n {
				if _, next_hex := _hex_digit_value(bytes[pos + 1]); next_hex {
					pos += 1
					end_hex_count := 0
					for pos < n {
						d, is_hex := _hex_digit_value(bytes[pos])
						if !is_hex {
							break
						}
						if end_hex_count < 6 {
							end_val = (end_val << 4) | u32(d)
						}
						end_hex_count += 1
						pos += 1
					}
					if pos < n && bytes[pos] == '?' {
						valid = false
						for pos < n {
							if _, is_h := _hex_digit_value(bytes[pos]); is_h || bytes[pos] == '?' {
								pos += 1
							} else {
								break
							}
						}
					}
					if end_hex_count == 0 || end_hex_count > 6 || start_val > end_val {
						valid = false
					}
				} else if bytes[pos + 1] == '?' {
					valid = false
					pos += 1
					for pos < n && bytes[pos] == '?' {
						pos += 1
					}
				} else {
					// Dangling '-' immediately after hex codepoint (`U+11-;`).
					valid = false
					pos += 1
				}
			} else {
				// Dangling '-' at EOF (`U+11-`).
				valid = false
				pos += 1
			}
		}

		if !valid {
			_emit_error(l, css_syntax.DIAG_C_INVALID_UNICODE_RANGE, "invalid_unicode_range", start, pos)
			if total_first == 0 {
				return _finish_token(l, .Invalid, start, pos, flags)
			}
		}
		return _finish_token(l, .Unicode_Range, start, pos, flags)
	}

	return _lex_regular_token(l, start, flags)
}

// Lex one token in .Nth (An+B) context: separates '+', '-', 'n'/'N' (.Nth_N), unsigned integer digits (.Number),
// and `odd`/`even` (.Nth_Keyword) cleanly.
@(private = "file", require_results)
_lex_nth_token :: proc(
	l: ^Lexer,
	start: u32,
	flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	b := bytes[start]

	switch b {
	case '+':
		return _finish_token(l, .Plus, start, start + 1, flags)
	case '-':
		return _finish_token(l, .Minus, start, start + 1, flags)
	case 'n', 'N':
		return _finish_token(l, .Nth_N, start, start + 1, flags)
	case '0' ..= '9':
		kind, end, extra, aux := _scan_numeric_token(l, start, allow_unit = false)
		return _finish_token(l, kind, start, end, flags | extra, aux)
	}

	if ASCII_IDENT_START_LUT[b] {
		ident_end, ident_flags, has_eof_escape := _scan_ident_sequence(bytes, start)
		if has_eof_escape {
			_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", ident_end - 1, ident_end)
		}
		raw_ident := string(bytes[start:ident_end])
		if !(.Escaped in ident_flags) &&
			(css_syntax.ascii_ieq(raw_ident, "odd") || css_syntax.ascii_ieq(raw_ident, "even")) {
			return _finish_token(l, .Nth_Keyword, start, ident_end, flags | ident_flags)
		}
		if ident_end < u32(len(bytes)) && bytes[ident_end] == '(' {
			return _finish_token(l, .Function, start, ident_end + 1, flags | ident_flags)
		}
		return _finish_token(l, .Ident, start, ident_end, flags | ident_flags)
	}

	return _lex_regular_token(l, start, flags)
}

// Lex one token in .Tailwind_Utility context (e.g., `@apply bg-[#fff]/50 hover:text-sm;`).
@(private = "file", require_results)
_lex_tailwind_utility_token :: proc(
	l: ^Lexer,
	start: u32,
	flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	n := u32(len(bytes))
	b := bytes[start]

	switch b {
	case '{':
		return _finish_token(l, .L_Curly, start, start + 1, flags)
	case '}':
		return _finish_token(l, .R_Curly, start, start + 1, flags)
	case ';':
		return _finish_token(l, .Semicolon, start, start + 1, flags)
	}

	// Consume a single Tailwind utility token up to whitespace, ';', '{', '}', block comment, or host stop.
	// Respects nested [...] arbitrary value brackets (e.g., bg-[#fff]/50, bg-[url('a;b')]).
	pos := start
	bracket_depth := 0
	extra_flags: css_syntax.Token_Flags
	has_stop := len(l.opts.host_stop_tag) > 0

	for pos < n {
		if intrinsics.unlikely(has_stop) && _matches_host_stop(bytes, pos, l.opts.host_stop_tag) {
			break
		}
		c := bytes[pos]
		if bracket_depth == 0 {
			if CSS_WHITESPACE_LUT[c] || c == ';' || c == '{' || c == '}' {
				break
			}
			if c == '/' && pos + 1 < n && bytes[pos + 1] == '*' {
				break
			}
		}
		if c == '[' {
			bracket_depth += 1
		} else if c == ']' && bracket_depth > 0 {
			bracket_depth -= 1
		} else if c == '\\' {
			extra_flags += {.Escaped}
			if pos + 1 < n && !CSS_NEWLINE_LUT[bytes[pos + 1]] {
				pos += 2
				continue
			}
		} else if c >= 0x80 {
			extra_flags += {.Has_Non_Ascii}
			_, w := utf8.decode_rune_in_bytes(bytes[pos:])
			pos += u32(max(w, 1))
			continue
		}
		pos += 1
	}

	return _finish_token(l, .Ident, start, pos, flags | extra_flags)
}

// Lex one token in .Tailwind_Utility_Name context (e.g., `@utility 2xl`, `@utility w/2`, `@variant @xl`).
@(private = "file", require_results)
_lex_tailwind_utility_name_token :: proc(
	l: ^Lexer,
	start: u32,
	flags: css_syntax.Token_Flags,
) -> css_syntax.Token {
	bytes := l.bytes
	n := u32(len(bytes))
	b := bytes[start]

	if is_ident_start_at(bytes, start) {
		end, ident_flags, has_eof_escape := _scan_ident_sequence(bytes, start, allow_slash = true)
		if has_eof_escape {
			_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", end - 1, end)
		}
		kind := css_syntax.Token_Kind.Dashed_Ident if _ident_is_dashed(bytes, start, end, .Escaped in ident_flags) else .Ident
		return _finish_token(l, kind, start, end, flags | ident_flags)
	}

	// Digit-led utility/variant names such as `2xl`.
	if _is_ascii_digit(b) {
		end, ident_flags, _ := _scan_ident_sequence(bytes, start, allow_slash = true)
		return _finish_token(l, .Ident, start, end, flags | ident_flags)
	}

	// Container-query `@`-prefixed variant names such as `@xl` or `@2xl`.
	if b == '@' && start + 1 < n && (ASCII_IDENT_CHAR_LUT[bytes[start + 1]] || bytes[start + 1] >= 0x80) {
		end, ident_flags, _ := _scan_ident_sequence(bytes, start + 1, allow_slash = true)
		return _finish_token(l, .Ident, start, end, flags | ident_flags)
	}

	return _lex_regular_token(l, start, flags)
}

// Match host_stop_tag at bytes[pos:] ASCII case-insensitively.
@(private = "file", require_results)
_matches_host_stop :: proc "contextless" (bytes: []u8, pos: u32, stop_tag: string) -> bool #no_bounds_check {
	stop_len := len(stop_tag)
	if stop_len == 0 || int(pos) + stop_len > len(bytes) {
		return false
	}
	// Quick first-byte rejection (usually '<').
	if (bytes[pos] | 0x20) != (stop_tag[0] | 0x20) {
		return false
	}
	return css_syntax.ascii_ieq(string(bytes[pos:int(pos) + stop_len]), stop_tag)
}

@(private)
_emit_error :: proc(
	l: ^Lexer,
	code: diag.Diag_Code,
	tag: string,
	local_start, local_end: u32,
	found := "",
	expected := "",
) {
	if l.bag == nil {
		return
	}
	d := diag.Diagnostic{
		span      = sp.from_bounds(local_start + l.base_offset, local_end + l.base_offset),
		source_id = l.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
	}
	if l.base_offset != 0 {
		d.flags += {.Host_Span_Adjusted}
	}
	diag.bag_push(l.bag, d)
}
