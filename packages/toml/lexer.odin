#+vet explicit-allocators
package mimir_toml

import "core:math"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

@(private)
Lexer :: struct {
	src:             string,
	pos:             u32,
	base_offset:     u32,
	source_id:       sp.Source_Id,
	a:               ^arena.Arena,
	bag:             ^diag.Diag_Bag,
	comments:        []Comment,
	comments_cap:    u32,
	error_count:     u32,
	max_errors:      u32,
	retain_comments: bool,
	has_errors:      bool,
	oom_hit:         bool,
	error_limit_hit: bool,
}

@(private)
lexer_init :: proc(
	l: ^Lexer,
	a: ^arena.Arena,
	src: string,
	source_id: sp.Source_Id,
	base_offset: u32,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
) {
	max_errs := opts.max_errors if opts.max_errors > 0 else DEFAULT_MAX_ERRORS
	l^ = Lexer{
		src             = src,
		pos             = 0,
		base_offset     = base_offset,
		source_id       = source_id,
		a               = a,
		bag             = bag,
		max_errors      = max_errs,
		retain_comments = opts.retain_comments,
	}

	// Skip UTF-8 BOM at byte offset 0 while preserving exact host-coordinate offsets.
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		l.pos = 3
	}
}

@(private, require_results)
lexer_span :: #force_inline proc "contextless" (l: ^Lexer, start, end: u32) -> sp.Span {
	return sp.from_bounds(l.base_offset + start, l.base_offset + end)
}

@(private, require_results)
lexer_at_eof :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return int(l.pos) >= len(l.src)
}

@(private, require_results)
lexer_stopped :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return l.oom_hit || l.error_limit_hit
}

@(private, require_results)
lexer_peek :: #force_inline proc "contextless" (l: ^Lexer) -> u8 {
	if int(l.pos) >= len(l.src) {
		return 0
	}
	return l.src[l.pos]
}

@(private, require_results)
lexer_peek_at :: #force_inline proc "contextless" (l: ^Lexer, offset: u32) -> u8 {
	idx := u64(l.pos) + u64(offset)
	if idx >= u64(len(l.src)) {
		return 0
	}
	return l.src[idx]
}

@(private)
lexer_emit_oom :: proc(l: ^Lexer) {
	if l.oom_hit {
		return
	}
	l.oom_hit = true
	l.has_errors = true
	if l.bag != nil {
		pos := l.base_offset + l.pos
		diag.bag_push(l.bag, diag.Diagnostic{
			span      = sp.empty_at(pos),
			source_id = l.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "toml.oom",
			hint      = "arena exhausted while parsing TOML",
		})
	}
}

@(private)
lexer_emit_error :: proc(
	l: ^Lexer,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected := "",
	found := "",
	hint := "",
) {
	l.has_errors = true
	if l.oom_hit || l.error_limit_hit {
		return
	}
	if l.error_count >= l.max_errors {
		l.error_limit_hit = true
		if l.bag != nil {
			diag.bag_push(l.bag, diag.Diagnostic{
				span      = span,
				source_id = l.source_id,
				code      = DIAG_M_ERROR_LIMIT,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "toml.error_limit",
				hint      = "maximum parse error limit reached",
			})
		}
		return
	}
	l.error_count += 1
	if l.bag != nil {
		diag.bag_push(l.bag, diag.Diagnostic{
			span      = span,
			source_id = l.source_id,
			code      = code,
			severity  = .Error,
			tag       = tag,
			expected  = expected,
			found     = found,
			hint      = hint,
		})
	}
}

@(private)
lexer_emit_error_with_label :: proc(
	l: ^Lexer,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
	prev_span: sp.Span,
	label_kind: diag.Label_Kind,
) {
	l.has_errors = true
	if l.oom_hit || l.error_limit_hit {
		return
	}
	if l.error_count >= l.max_errors {
		l.error_limit_hit = true
		if l.bag != nil {
			diag.bag_push(l.bag, diag.Diagnostic{
				span      = span,
				source_id = l.source_id,
				code      = DIAG_M_ERROR_LIMIT,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "toml.error_limit",
				hint      = "maximum parse error limit reached",
			})
		}
		return
	}
	l.error_count += 1
	if l.bag != nil {
		labels: []diag.Diag_Label
		if !sp.is_none(prev_span) && l.a != nil {
			lbl_slice, err := arena.alloc_slice(l.a, diag.Diag_Label, 1)
			if err != nil {
				lexer_emit_oom(l)
				return
			}
			lbl_slice[0] = diag.Diag_Label{
				span      = prev_span,
				source_id = l.source_id,
				kind      = label_kind,
			}
			labels = lbl_slice
		}
		diag.bag_push(l.bag, diag.Diagnostic{
			span      = span,
			source_id = l.source_id,
			code      = code,
			severity  = .Error,
			tag       = tag,
			expected  = expected,
			found     = found,
			hint      = hint,
			labels    = labels,
		})
	}
}

// Skip horizontal whitespace (space 0x20 and tab 0x09 only).
@(private)
lexer_skip_ws :: proc "contextless" (l: ^Lexer) {
	n := u32(len(l.src))
	for l.pos < n {
		b := l.src[l.pos]
		if b != ' ' && b != '\t' {
			break
		}
		l.pos += 1
	}
}

// Consume a line break (\n or \r\n). Reports bare \r as invalid control char and advances past it.
@(private, require_results)
lexer_consume_newline :: proc(l: ^Lexer) -> bool {
	n := u32(len(l.src))
	if l.pos >= n {
		return false
	}
	b := l.src[l.pos]
	if b == '\n' {
		l.pos += 1
		return true
	}
	if b == '\r' {
		if l.pos + 1 < n && l.src[l.pos + 1] == '\n' {
			l.pos += 2
			return true
		}
		cr_pos := l.pos
		l.pos += 1
		lexer_emit_error(
			l,
			DIAG_M_INVALID_CONTROL_CHAR,
			lexer_span(l, cr_pos, cr_pos + 1),
			"toml.bare_cr",
			"LF or CRLF",
			"CR",
			"bare carriage return is not allowed in TOML 1.0",
		)
		return true
	}
	return false
}

// Scan a `# ...` comment to line end (without consuming the newline), validating control chars and UTF-8.
@(private)
lexer_scan_comment :: proc(l: ^Lexer) {
	n := u32(len(l.src))
	if l.pos >= n || l.src[l.pos] != '#' {
		return
	}
	start := l.pos
	l.pos += 1

	for l.pos < n {
		b := l.src[l.pos]
		if b == '\n' {
			break
		}
		if b == '\r' {
			if l.pos + 1 < n && l.src[l.pos + 1] == '\n' {
				break
			}
			err_start := l.pos
			l.pos += 1
			lexer_emit_error(
				l,
				DIAG_M_INVALID_CONTROL_CHAR,
				lexer_span(l, err_start, l.pos),
				"toml.comment_control_char",
				"valid comment char",
				"CR",
				"bare carriage return is not allowed in comments",
			)
			continue
		}
		if b < 0x80 {
			if is_forbidden_singleline_ctrl(b) {
				err_start := l.pos
				l.pos += 1
				lexer_emit_error(
					l,
					DIAG_M_INVALID_CONTROL_CHAR,
					lexer_span(l, err_start, l.pos),
					"toml.comment_control_char",
					"printable char or tab",
					"control char",
					"control characters (0x00..0x08, 0x0A..0x1F, 0x7F) are forbidden in comments",
				)
				continue
			}
			l.pos += 1
			continue
		}
		_, width, ok := decode_utf8_at(l.src, l.pos)
		if !ok {
			err_start := l.pos
			l.pos += 1
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UTF8,
				lexer_span(l, err_start, l.pos),
				"toml.invalid_utf8",
				"valid UTF-8",
				"invalid byte",
				"TOML documents must be valid UTF-8",
			)
			continue
		}
		l.pos += width
	}

	if l.retain_comments && !l.oom_hit {
		lexer_push_comment(l, Comment{
			span         = lexer_span(l, start, l.pos),
			content_span = lexer_span(l, start + 1, l.pos),
		})
	}
}

// Skip horizontal whitespace and an optional trailing `# comment`.
@(private)
lexer_skip_ws_and_comment :: proc(l: ^Lexer) {
	lexer_skip_ws(l)
	if !lexer_at_eof(l) && l.src[l.pos] == '#' {
		lexer_scan_comment(l)
	}
}

// Skip any sequence of horizontal whitespace, comments, and newlines (top-level and inside arrays).
@(private)
lexer_skip_ws_comments_newlines :: proc(l: ^Lexer) {
	for !lexer_at_eof(l) && !lexer_stopped(l) {
		lexer_skip_ws(l)
		if lexer_at_eof(l) {
			break
		}
		b := l.src[l.pos]
		if b == '#' {
			lexer_scan_comment(l)
			continue
		}
		if b == '\n' || b == '\r' {
			_ = lexer_consume_newline(l)
			continue
		}
		break
	}
}

// Error recovery helper: advance past the next newline or to EOF.
@(private)
lexer_skip_to_next_line :: proc(l: ^Lexer) {
	n := u32(len(l.src))
	for l.pos < n {
		b := l.src[l.pos]
		if b == '\n' {
			l.pos += 1
			return
		}
		if b == '\r' {
			l.pos += 1
			if l.pos < n && l.src[l.pos] == '\n' {
				l.pos += 1
			}
			return
		}
		l.pos += 1
	}
}

// Scan a single key segment (bare key, basic string, or literal string).
// Multi-line strings are explicitly rejected as keys per TOML v1.0.0.
@(private, require_results)
lexer_scan_key :: proc(l: ^Lexer) -> (key: string, span: sp.Span, ok: bool) {
	lexer_skip_ws(l)
	if lexer_at_eof(l) {
		return "", sp.SPAN_NONE, false
	}

	b := l.src[l.pos]
	if b == '"' {
		if lexer_peek_at(l, 1) == '"' && lexer_peek_at(l, 2) == '"' {
			_, ml_span, _ := lexer_scan_multiline_basic_string(l)
			lexer_emit_error(
				l,
				DIAG_M_INVALID_KEY,
				ml_span,
				"toml.multiline_key",
				"bare or single-line quoted key",
				"multi-line basic string",
				"multi-line strings cannot be used as keys",
			)
			return "", ml_span, false
		}
		return lexer_scan_basic_string(l)
	}
	if b == '\'' {
		if lexer_peek_at(l, 1) == '\'' && lexer_peek_at(l, 2) == '\'' {
			_, ml_span, _ := lexer_scan_multiline_literal_string(l)
			lexer_emit_error(
				l,
				DIAG_M_INVALID_KEY,
				ml_span,
				"toml.multiline_key",
				"bare or single-line quoted key",
				"multi-line literal string",
				"multi-line strings cannot be used as keys",
			)
			return "", ml_span, false
		}
		return lexer_scan_literal_string(l)
	}
	if is_bare_key_byte(b) {
		start := l.pos
		n := u32(len(l.src))
		for l.pos < n && is_bare_key_byte(l.src[l.pos]) {
			l.pos += 1
		}
		return l.src[start:l.pos], lexer_span(l, start, l.pos), true
	}

	return "", sp.SPAN_NONE, false
}

// Scan a single-line basic string `"..."` (zero-copy when unescaped; arena-allocated when escaped).
@(private, require_results)
lexer_scan_basic_string :: proc(l: ^Lexer) -> (val: string, span: sp.Span, ok: bool) {
	n := u32(len(l.src))
	start := l.pos
	l.pos += 1 // consume opening '"'
	content_start := l.pos

	buf: String_Builder = ---
	buf.heap_buf = nil
	buf.length = 0
	buf.on_heap = false
	using_buf := false
	had_err := false

	for l.pos < n {
		b := l.src[l.pos]
		if b == '"' {
			content_end := l.pos
			l.pos += 1
			span = lexer_span(l, start, l.pos)
			if !using_buf {
				return l.src[content_start:content_end], span, !had_err
			}
			str, alloc_ok := sb_finish(&buf, l)
			if !alloc_ok {
				return "", span, false
			}
			return str, span, !had_err
		}
		if b == '\n' || b == '\r' {
			span = lexer_span(l, start, l.pos)
			lexer_emit_error(
				l,
				DIAG_M_UNTERMINATED_STRING,
				span,
				"toml.unterminated_string",
				"closing '\"'",
				"newline",
				"basic strings cannot span multiple lines",
			)
			return "", span, false
		}
		if b == '\\' {
			if !using_buf {
				using_buf = true
				if !sb_append_string(&buf, l, l.src[content_start:l.pos]) {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			if !lexer_decode_escape(l, &buf, is_multiline = false) {
				had_err = true
				if l.oom_hit {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			continue
		}
		if b < 0x80 {
			if is_forbidden_singleline_ctrl(b) {
				err_start := l.pos
				l.pos += 1
				had_err = true
				lexer_emit_error(
					l,
					DIAG_M_INVALID_CONTROL_CHAR,
					lexer_span(l, err_start, l.pos),
					"toml.string_control_char",
					"printable char or escape",
					"control char",
					"unescaped control characters are forbidden in basic strings",
				)
				continue
			}
			if using_buf {
				if !sb_append_byte(&buf, l, b) {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			l.pos += 1
			continue
		}
		_, width, utf8_ok := decode_utf8_at(l.src, l.pos)
		if !utf8_ok {
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UTF8,
				lexer_span(l, err_start, l.pos),
				"toml.invalid_utf8",
				"valid UTF-8",
				"invalid byte",
				"TOML strings must contain valid UTF-8",
			)
			continue
		}
		if using_buf {
			if !sb_append_string(&buf, l, l.src[l.pos:l.pos + width]) {
				return "", lexer_span(l, start, l.pos), false
			}
		}
		l.pos += width
	}

	span = lexer_span(l, start, l.pos)
	lexer_emit_error(
		l,
		DIAG_M_UNTERMINATED_STRING,
		span,
		"toml.unterminated_string",
		"closing '\"'",
		"EOF",
		"unterminated basic string",
	)
	return "", span, false
}

// Scan a multi-line basic string `"""..."""`.
@(private, require_results)
lexer_scan_multiline_basic_string :: proc(l: ^Lexer) -> (val: string, span: sp.Span, ok: bool) {
	n := u32(len(l.src))
	start := l.pos
	l.pos += 3 // consume opening '"""'

	// Trim immediate newline after opening delimiter per TOML v1.0.0.
	if l.pos < n && l.src[l.pos] == '\n' {
		l.pos += 1
	} else if l.pos + 1 < n && l.src[l.pos] == '\r' && l.src[l.pos + 1] == '\n' {
		l.pos += 2
	}

	content_start := l.pos
	buf: String_Builder = ---
	buf.heap_buf = nil
	buf.length = 0
	buf.on_heap = false
	using_buf := false
	had_err := false

	for l.pos < n {
		b := l.src[l.pos]
		if b == '"' {
			q_start := l.pos
			for l.pos < n && l.src[l.pos] == '"' {
				l.pos += 1
			}
			q_count := l.pos - q_start
			if q_count < 3 {
				if using_buf {
					for _ in 0 ..< q_count {
						if !sb_append_byte(&buf, l, '"') {
							return "", lexer_span(l, start, l.pos), false
						}
					}
				}
				continue
			}
			if q_count <= 5 {
				trailing := q_count - 3
				span = lexer_span(l, start, l.pos)
				if !using_buf {
					return l.src[content_start:q_start + trailing], span, !had_err
				}
				for _ in 0 ..< trailing {
					if !sb_append_byte(&buf, l, '"') {
						return "", span, false
					}
				}
				str, alloc_ok := sb_finish(&buf, l)
				if !alloc_ok {
					return "", span, false
				}
				return str, span, !had_err
			}
			// 6+ quotes in a row at closing delimiter is invalid in TOML 1.0.
			span = lexer_span(l, start, l.pos)
			lexer_emit_error(
				l,
				DIAG_M_UNTERMINATED_STRING,
				lexer_span(l, q_start, l.pos),
				"toml.too_many_quotes",
				"at most 5 closing quotes",
				"6 or more quotes",
				"escape quotes with '\\\"' when 3 or more appear consecutively",
			)
			return "", span, false
		}
		if b == '\\' {
			if !using_buf {
				using_buf = true
				if !sb_append_string(&buf, l, l.src[content_start:l.pos]) {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			if !lexer_decode_escape(l, &buf, is_multiline = true) {
				had_err = true
				if l.oom_hit {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			continue
		}
		if b == '\r' {
			if l.pos + 1 < n && l.src[l.pos + 1] == '\n' {
				if using_buf {
					if !sb_append_byte(&buf, l, '\r') || !sb_append_byte(&buf, l, '\n') {
						return "", lexer_span(l, start, l.pos), false
					}
				}
				l.pos += 2
				continue
			}
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_CONTROL_CHAR,
				lexer_span(l, err_start, l.pos),
				"toml.bare_cr",
				"LF or CRLF",
				"CR",
				"bare carriage return is not allowed in multi-line basic strings",
			)
			continue
		}
		if b < 0x80 {
			if is_forbidden_multiline_ctrl(b) {
				err_start := l.pos
				l.pos += 1
				had_err = true
				lexer_emit_error(
					l,
					DIAG_M_INVALID_CONTROL_CHAR,
					lexer_span(l, err_start, l.pos),
					"toml.string_control_char",
					"printable char, tab, or newline",
					"control char",
					"unescaped control characters are forbidden in multi-line basic strings",
				)
				continue
			}
			if using_buf {
				if !sb_append_byte(&buf, l, b) {
					return "", lexer_span(l, start, l.pos), false
				}
			}
			l.pos += 1
			continue
		}
		_, width, utf8_ok := decode_utf8_at(l.src, l.pos)
		if !utf8_ok {
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UTF8,
				lexer_span(l, err_start, l.pos),
				"toml.invalid_utf8",
				"valid UTF-8",
				"invalid byte",
				"TOML strings must contain valid UTF-8",
			)
			continue
		}
		if using_buf {
			if !sb_append_string(&buf, l, l.src[l.pos:l.pos + width]) {
				return "", lexer_span(l, start, l.pos), false
			}
		}
		l.pos += width
	}

	span = lexer_span(l, start, l.pos)
	lexer_emit_error(
		l,
		DIAG_M_UNTERMINATED_STRING,
		span,
		"toml.unterminated_string",
		"closing '\"\"\"'",
		"EOF",
		"unterminated multi-line basic string",
	)
	return "", span, false
}

// Scan a single-line literal string `'...'` (always zero-copy).
@(private, require_results)
lexer_scan_literal_string :: proc(l: ^Lexer) -> (val: string, span: sp.Span, ok: bool) {
	n := u32(len(l.src))
	start := l.pos
	l.pos += 1 // consume opening '\''
	content_start := l.pos
	had_err := false

	for l.pos < n {
		b := l.src[l.pos]
		if b == '\'' {
			content_end := l.pos
			l.pos += 1
			span = lexer_span(l, start, l.pos)
			return l.src[content_start:content_end], span, !had_err
		}
		if b == '\n' || b == '\r' {
			span = lexer_span(l, start, l.pos)
			lexer_emit_error(
				l,
				DIAG_M_UNTERMINATED_STRING,
				span,
				"toml.unterminated_string",
				"closing '\\''",
				"newline",
				"literal strings cannot span multiple lines",
			)
			return "", span, false
		}
		if b < 0x80 {
			if is_forbidden_singleline_ctrl(b) {
				err_start := l.pos
				l.pos += 1
				had_err = true
				lexer_emit_error(
					l,
					DIAG_M_INVALID_CONTROL_CHAR,
					lexer_span(l, err_start, l.pos),
					"toml.string_control_char",
					"printable char or tab",
					"control char",
					"control characters are forbidden in literal strings",
				)
				continue
			}
			l.pos += 1
			continue
		}
		_, width, utf8_ok := decode_utf8_at(l.src, l.pos)
		if !utf8_ok {
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UTF8,
				lexer_span(l, err_start, l.pos),
				"toml.invalid_utf8",
				"valid UTF-8",
				"invalid byte",
				"TOML strings must contain valid UTF-8",
			)
			continue
		}
		l.pos += width
	}

	span = lexer_span(l, start, l.pos)
	lexer_emit_error(
		l,
		DIAG_M_UNTERMINATED_STRING,
		span,
		"toml.unterminated_string",
		"closing '\\''",
		"EOF",
		"unterminated literal string",
	)
	return "", span, false
}

// Scan a multi-line literal string `'''...'''` (always zero-copy).
@(private, require_results)
lexer_scan_multiline_literal_string :: proc(l: ^Lexer) -> (val: string, span: sp.Span, ok: bool) {
	n := u32(len(l.src))
	start := l.pos
	l.pos += 3 // consume opening "'''"

	// Trim immediate newline after opening delimiter per TOML v1.0.0.
	if l.pos < n && l.src[l.pos] == '\n' {
		l.pos += 1
	} else if l.pos + 1 < n && l.src[l.pos] == '\r' && l.src[l.pos + 1] == '\n' {
		l.pos += 2
	}

	content_start := l.pos
	had_err := false

	for l.pos < n {
		b := l.src[l.pos]
		if b == '\'' {
			q_start := l.pos
			for l.pos < n && l.src[l.pos] == '\'' {
				l.pos += 1
			}
			q_count := l.pos - q_start
			if q_count < 3 {
				continue
			}
			if q_count <= 5 {
				trailing := q_count - 3
				span = lexer_span(l, start, l.pos)
				return l.src[content_start:q_start + trailing], span, !had_err
			}
			span = lexer_span(l, start, l.pos)
			lexer_emit_error(
				l,
				DIAG_M_UNTERMINATED_STRING,
				lexer_span(l, q_start, l.pos),
				"toml.too_many_quotes",
				"at most 5 closing single quotes",
				"6 or more single quotes",
				"at most 2 single quotes may precede closing '''",
			)
			return "", span, false
		}
		if b == '\r' {
			if l.pos + 1 < n && l.src[l.pos + 1] == '\n' {
				l.pos += 2
				continue
			}
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_CONTROL_CHAR,
				lexer_span(l, err_start, l.pos),
				"toml.bare_cr",
				"LF or CRLF",
				"CR",
				"bare carriage return is not allowed in multi-line literal strings",
			)
			continue
		}
		if b < 0x80 {
			if is_forbidden_multiline_ctrl(b) {
				err_start := l.pos
				l.pos += 1
				had_err = true
				lexer_emit_error(
					l,
					DIAG_M_INVALID_CONTROL_CHAR,
					lexer_span(l, err_start, l.pos),
					"toml.string_control_char",
					"printable char, tab, or newline",
					"control char",
					"control characters are forbidden in multi-line literal strings",
				)
				continue
			}
			l.pos += 1
			continue
		}
		_, width, utf8_ok := decode_utf8_at(l.src, l.pos)
		if !utf8_ok {
			err_start := l.pos
			l.pos += 1
			had_err = true
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UTF8,
				lexer_span(l, err_start, l.pos),
				"toml.invalid_utf8",
				"valid UTF-8",
				"invalid byte",
				"TOML strings must contain valid UTF-8",
			)
			continue
		}
		l.pos += width
	}

	span = lexer_span(l, start, l.pos)
	lexer_emit_error(
		l,
		DIAG_M_UNTERMINATED_STRING,
		span,
		"toml.unterminated_string",
		"closing \"'''\"",
		"EOF",
		"unterminated multi-line literal string",
	)
	return "", span, false
}

// Scan a non-string, non-container scalar value: boolean, integer, float, or RFC 3339 date/time.
@(private, require_results)
lexer_scan_scalar :: proc(l: ^Lexer) -> (val: Value, ok: bool) {
	n := u32(len(l.src))
	start := l.pos

	for l.pos < n && !is_value_delim(l.src[l.pos]) {
		l.pos += 1
	}

	// RFC 3339 / TOML 1.0 allows a single space between YYYY-MM-DD and HH:MM:SS.
	if l.pos - start == 10 &&
		looks_like_date_prefix(l.src[start:l.pos]) &&
		l.pos < n &&
		l.src[l.pos] == ' ' &&
		l.pos + 1 < n &&
		is_digit(l.src[l.pos + 1]) {
		l.pos += 1 // consume space separator
		for l.pos < n && !is_value_delim(l.src[l.pos]) {
			l.pos += 1
		}
	}

	end := l.pos
	span := lexer_span(l, start, end)
	raw := l.src[start:end]

	if len(raw) == 0 {
		lexer_emit_error(
			l,
			DIAG_M_EXPECTED_TOKEN,
			span,
			"toml.expected_value",
			"TOML value",
			"empty",
			"expected a TOML value",
		)
		return Value{span = span}, false
	}

	// 1. Booleans (case-sensitive).
	if raw == "true" {
		v := Value{span = span, kind = .Bool}
		v.bool_val = true
		return v, true
	}
	if raw == "false" {
		v := Value{span = span, kind = .Bool}
		v.bool_val = false
		return v, true
	}

	// 2. Special floats (case-sensitive).
	if raw == "inf" || raw == "+inf" {
		v := Value{span = span, kind = .Float}
		v.float_val = math.inf_f64(1)
		return v, true
	}
	if raw == "-inf" {
		v := Value{span = span, kind = .Float}
		v.float_val = math.inf_f64(-1)
		return v, true
	}
	if raw == "nan" || raw == "+nan" || raw == "-nan" {
		v := Value{span = span, kind = .Float}
		v.float_val = math.nan_f64()
		return v, true
	}

	// 3. Date & Time values.
	if len(raw) >= 3 && is_digit(raw[0]) && is_digit(raw[1]) && raw[2] == ':' {
		dt, dt_ok := parse_local_time_full(raw)
		if !dt_ok {
			lexer_emit_error(
				l,
				DIAG_M_INVALID_DATETIME,
				span,
				"toml.invalid_local_time",
				"HH:MM:SS[.frac]",
				raw,
				"invalid TOML 1.0 local time",
			)
			return Value{span = span}, false
		}
		v := Value{span = span, kind = .Local_Time}
		v.dt_val = dt
		return v, true
	}

	if len(raw) >= 5 &&
		is_digit(raw[0]) &&
		is_digit(raw[1]) &&
		is_digit(raw[2]) &&
		is_digit(raw[3]) &&
		raw[4] == '-' {
		dt, dt_ok := parse_date_or_datetime(raw)
		if !dt_ok {
			lexer_emit_error(
				l,
				DIAG_M_INVALID_DATETIME,
				span,
				"toml.invalid_datetime",
				"RFC 3339 date or date-time",
				raw,
				"invalid TOML 1.0 date or date-time",
			)
			return Value{span = span}, false
		}
		kind: Value_Kind
		switch dt.kind {
		case .Offset_Date_Time:
			kind = .Offset_Date_Time
		case .Local_Date_Time:
			kind = .Local_Date_Time
		case .Local_Date:
			kind = .Local_Date
		case .Local_Time:
			kind = .Local_Time
		}
		v := Value{span = span, kind = kind}
		v.dt_val = dt
		return v, true
	}

	// 4. Numbers (prefixed int, float, decimal int).
	first := raw[0]
	if first == '+' || first == '-' || is_digit(first) {
		if len(raw) >= 2 && raw[0] == '0' && (raw[1] == 'x' || raw[1] == 'o' || raw[1] == 'b') {
			base: u64 = 16
			if raw[1] == 'o' {
				base = 8
			} else if raw[1] == 'b' {
				base = 2
			}
			iv, status := parse_prefixed_int(raw[2:], base)
			switch status {
			case .Ok:
				v := Value{span = span, kind = .Integer}
				v.int_val = iv
				return v, true
			case .Overflow:
				lexer_emit_error(
					l,
					DIAG_M_INTEGER_OVERFLOW,
					span,
					"toml.int_overflow",
					"64-bit signed integer",
					raw,
					"integer literal overflows signed i64",
				)
				return Value{span = span}, false
			case .Invalid:
				lexer_emit_error(
					l,
					DIAG_M_INVALID_NUMBER,
					span,
					"toml.invalid_int",
					"valid prefixed integer",
					raw,
					"invalid hex/octal/binary integer literal",
				)
				return Value{span = span}, false
			}
		}

		if contains_float_marker(raw) {
			fv, f_ok := parse_toml_float(l, raw)
			if !f_ok {
				if !l.oom_hit {
					lexer_emit_error(
						l,
						DIAG_M_INVALID_NUMBER,
						span,
						"toml.invalid_float",
						"valid TOML 1.0 float",
						raw,
						"invalid floating-point literal",
					)
				}
				return Value{span = span}, false
			}
			v := Value{span = span, kind = .Float}
			v.float_val = fv
			return v, true
		}

		iv, status := parse_decimal_int(raw)
		switch status {
		case .Ok:
			v := Value{span = span, kind = .Integer}
			v.int_val = iv
			return v, true
		case .Overflow:
			lexer_emit_error(
				l,
				DIAG_M_INTEGER_OVERFLOW,
				span,
				"toml.int_overflow",
				"64-bit signed integer",
				raw,
				"integer literal overflows signed i64",
			)
			return Value{span = span}, false
		case .Invalid:
			lexer_emit_error(
				l,
				DIAG_M_INVALID_NUMBER,
				span,
				"toml.invalid_int",
				"valid TOML 1.0 integer",
				raw,
				"invalid integer literal",
			)
			return Value{span = span}, false
		}
	}

	lexer_emit_error(
		l,
		DIAG_M_UNEXPECTED_TOKEN,
		span,
		"toml.invalid_value",
		"string, number, boolean, datetime, array, or inline table",
		raw,
		"invalid TOML value",
	)
	return Value{span = span}, false
}

// =============================================================================
// Internal String Builder (Stack Fast-Path + Arena Spill)
// =============================================================================

@(private = "file")
String_Builder :: struct {
	inline_buf: [256]u8,
	heap_buf:   []u8,
	length:     u32,
	on_heap:    bool,
}

@(private = "file", require_results)
sb_ensure :: proc(sb: ^String_Builder, l: ^Lexer, extra: u32) -> bool {
	needed := u64(sb.length) + u64(extra)
	if !sb.on_heap {
		if needed <= u64(len(sb.inline_buf)) {
			return true
		}
		if l.a == nil {
			lexer_emit_oom(l)
			return false
		}
		new_cap := max(u64(512), needed * 2)
		if new_cap > u64(sp.MAX_SOURCE_LEN) {
			lexer_emit_oom(l)
			return false
		}
		buf, err := arena.alloc_slice(l.a, u8, int(new_cap))
		if err != nil {
			lexer_emit_oom(l)
			return false
		}
		copy(buf[:sb.length], sb.inline_buf[:sb.length])
		sb.heap_buf = buf
		sb.on_heap = true
		return true
	}

	if needed <= u64(len(sb.heap_buf)) {
		return true
	}
	if l.a == nil {
		lexer_emit_oom(l)
		return false
	}
	new_cap := max(u64(len(sb.heap_buf)) * 2, needed)
	if new_cap > u64(sp.MAX_SOURCE_LEN) {
		lexer_emit_oom(l)
		return false
	}
	buf, err := arena.alloc_slice(l.a, u8, int(new_cap))
	if err != nil {
		lexer_emit_oom(l)
		return false
	}
	copy(buf[:sb.length], sb.heap_buf[:sb.length])
	sb.heap_buf = buf
	return true
}

@(private = "file", require_results)
sb_append_byte :: #force_inline proc(sb: ^String_Builder, l: ^Lexer, b: u8) -> bool {
	if !sb_ensure(sb, l, 1) {
		return false
	}
	if sb.on_heap {
		sb.heap_buf[sb.length] = b
	} else {
		sb.inline_buf[sb.length] = b
	}
	sb.length += 1
	return true
}

@(private = "file", require_results)
sb_append_string :: proc(sb: ^String_Builder, l: ^Lexer, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	if !sb_ensure(sb, l, u32(len(s))) {
		return false
	}
	if sb.on_heap {
		copy(sb.heap_buf[sb.length:], s)
	} else {
		copy(sb.inline_buf[sb.length:], s)
	}
	sb.length += u32(len(s))
	return true
}

@(private = "file", require_results)
sb_finish :: proc(sb: ^String_Builder, l: ^Lexer) -> (string, bool) {
	if sb.length == 0 {
		return "", true
	}
	if sb.on_heap {
		return string(sb.heap_buf[:sb.length]), true
	}
	if l.a == nil {
		lexer_emit_oom(l)
		return "", false
	}
	s, err := arena.alloc_string(l.a, string(sb.inline_buf[:sb.length]))
	if err != nil {
		lexer_emit_oom(l)
		return "", false
	}
	return s, true
}

// =============================================================================
// Internal Escape, Number, Date/Time, and Character Helpers
// =============================================================================

@(private = "file")
lexer_push_comment :: proc(l: ^Lexer, c: Comment) {
	if l.a == nil {
		lexer_emit_oom(l)
		return
	}
	cur_len := u32(len(l.comments))
	if cur_len == l.comments_cap {
		new_cap := max(u32(8), l.comments_cap * 2)
		buf, err := arena.alloc_slice(l.a, Comment, int(new_cap))
		if err != nil {
			lexer_emit_oom(l)
			return
		}
		if cur_len > 0 {
			copy(buf[:cur_len], l.comments)
		}
		l.comments = buf[:cur_len]
		l.comments_cap = new_cap
	}
	l.comments = ([^]Comment)(raw_data(l.comments))[:cur_len + 1]
	l.comments[cur_len] = c
}

@(private = "file", require_results)
lexer_decode_escape :: proc(l: ^Lexer, sb: ^String_Builder, is_multiline: bool) -> bool {
	n := u32(len(l.src))
	esc_start := l.pos
	l.pos += 1 // consume '\\'
	if l.pos >= n {
		lexer_emit_error(
			l,
			DIAG_M_INVALID_ESCAPE,
			lexer_span(l, esc_start, l.pos),
			"toml.invalid_escape",
			"escape sequence",
			"EOF",
			"incomplete escape sequence",
		)
		return false
	}

	ch := l.src[l.pos]
	switch ch {
	case 'b':
		l.pos += 1
		return sb_append_byte(sb, l, 0x08)
	case 't':
		l.pos += 1
		return sb_append_byte(sb, l, '\t')
	case 'n':
		l.pos += 1
		return sb_append_byte(sb, l, '\n')
	case 'f':
		l.pos += 1
		return sb_append_byte(sb, l, 0x0C)
	case 'r':
		l.pos += 1
		return sb_append_byte(sb, l, '\r')
	case '"':
		l.pos += 1
		return sb_append_byte(sb, l, '"')
	case '\\':
		l.pos += 1
		return sb_append_byte(sb, l, '\\')
	case 'u':
		l.pos += 1
		return lexer_decode_unicode_escape(l, sb, esc_start, 4)
	case 'U':
		l.pos += 1
		return lexer_decode_unicode_escape(l, sb, esc_start, 8)
	case ' ', '\t', '\n', '\r':
		if is_multiline {
			// Line-ending backslash: skip ws, require newline, then skip all ws & newlines.
			for l.pos < n && (l.src[l.pos] == ' ' || l.src[l.pos] == '\t') {
				l.pos += 1
			}
			if !lexer_consume_newline(l) {
				lexer_emit_error(
					l,
					DIAG_M_INVALID_ESCAPE,
					lexer_span(l, esc_start, l.pos),
					"toml.invalid_line_escape",
					"newline after line-ending backslash",
					"non-whitespace",
					"line-ending backslash may only be followed by spaces/tabs and a newline",
				)
				return false
			}
			for l.pos < n {
				c := l.src[l.pos]
				if c == ' ' || c == '\t' {
					l.pos += 1
				} else if c == '\n' || c == '\r' {
					_ = lexer_consume_newline(l)
				} else {
					break
				}
			}
			return true
		}
		if ch == '\n' || ch == '\r' {
			// Do not consume the line break in a single-line string so recovery terminates on this line.
			lexer_emit_error(
				l,
				DIAG_M_INVALID_ESCAPE,
				lexer_span(l, esc_start, l.pos),
				"toml.invalid_escape",
				"valid escape sequence",
				"\\",
				"line-ending backslash is only valid in multi-line basic strings",
			)
			return false
		}
	}

	l.pos += 1
	lexer_emit_error(
		l,
		DIAG_M_INVALID_ESCAPE,
		lexer_span(l, esc_start, l.pos),
		"toml.invalid_escape",
		"valid TOML escape (\\b, \\t, \\n, \\f, \\r, \\\", \\\\, \\uXXXX, \\UXXXXXXXX)",
		l.src[esc_start:l.pos],
		"unknown escape sequence",
	)
	return false
}

@(private = "file", require_results)
lexer_decode_unicode_escape :: proc(
	l: ^Lexer,
	sb: ^String_Builder,
	esc_start: u32,
	digits: u32,
) -> bool {
	n := u32(len(l.src))
	if u64(l.pos) + u64(digits) > u64(n) {
		l.pos = n
		lexer_emit_error(
			l,
			DIAG_M_INVALID_UNICODE_ESCAPE,
			lexer_span(l, esc_start, l.pos),
			"toml.invalid_unicode_escape",
			"4 or 8 hex digits",
			"EOF",
			"truncated unicode escape sequence",
		)
		return false
	}

	cp: u32 = 0
	for _ in 0 ..< digits {
		d, ok := hex_digit_val(l.src[l.pos])
		if !ok {
			end := l.pos + 1
			l.pos = end
			lexer_emit_error(
				l,
				DIAG_M_INVALID_UNICODE_ESCAPE,
				lexer_span(l, esc_start, end),
				"toml.invalid_unicode_escape",
				"hexadecimal digit",
				l.src[esc_start:end],
				"invalid hex digit in unicode escape",
			)
			return false
		}
		cp = (cp << 4) | u32(d)
		l.pos += 1
	}

	// Reject UTF-16 surrogates (0xD800..=0xDFFF) and out-of-range code points (> 0x10FFFF).
	if (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
		lexer_emit_error(
			l,
			DIAG_M_INVALID_UNICODE_ESCAPE,
			lexer_span(l, esc_start, l.pos),
			"toml.invalid_unicode_scalar",
			"Unicode scalar value",
			l.src[esc_start:l.pos],
			"unicode escape must be a valid non-surrogate Unicode scalar value",
		)
		return false
	}

	encoded, width := utf8.encode_rune(rune(cp))
	return sb_append_string(sb, l, string(encoded[:width]))
}

@(private = "file")
Int_Parse_Status :: enum u8 {
	Ok       = 0,
	Invalid  = 1,
	Overflow = 2,
}

@(private = "file", require_results)
parse_decimal_int :: proc "contextless" (raw: string) -> (i64, Int_Parse_Status) {
	if len(raw) == 0 {
		return 0, .Invalid
	}
	i := 0
	neg := false
	if raw[0] == '+' {
		i = 1
	} else if raw[0] == '-' {
		neg = true
		i = 1
	}
	if i >= len(raw) {
		return 0, .Invalid
	}
	// Leading zero check: only a single '0' is permitted.
	if raw[i] == '0' {
		if i + 1 != len(raw) {
			return 0, .Invalid
		}
		return 0, .Ok
	}
	if !is_digit(raw[i]) {
		return 0, .Invalid
	}

	limit := u64(max(i64)) + 1 if neg else u64(max(i64))
	mag: u64 = 0
	prev_underscore := false

	for ; i < len(raw); i += 1 {
		b := raw[i]
		if b == '_' {
			if prev_underscore || i + 1 >= len(raw) {
				return 0, .Invalid
			}
			prev_underscore = true
			continue
		}
		if !is_digit(b) {
			return 0, .Invalid
		}
		prev_underscore = false
		d := u64(b - '0')
		if mag > (limit - d) / 10 {
			return 0, .Overflow
		}
		mag = mag * 10 + d
	}

	if neg {
		if mag == u64(max(i64)) + 1 {
			return min(i64), .Ok
		}
		return -i64(mag), .Ok
	}
	return i64(mag), .Ok
}

@(private = "file", require_results)
parse_prefixed_int :: proc "contextless" (digits: string, base: u64) -> (i64, Int_Parse_Status) {
	if len(digits) == 0 {
		return 0, .Invalid
	}
	if digits[0] == '_' || digits[len(digits) - 1] == '_' {
		return 0, .Invalid
	}

	limit := u64(max(i64))
	mag: u64 = 0
	prev_underscore := false

	for i in 0 ..< len(digits) {
		b := digits[i]
		if b == '_' {
			if prev_underscore {
				return 0, .Invalid
			}
			prev_underscore = true
			continue
		}
		d, d_ok := digit_val_in_base(b, base)
		if !d_ok {
			return 0, .Invalid
		}
		prev_underscore = false
		if mag > (limit - d) / base {
			return 0, .Overflow
		}
		mag = mag * base + d
	}
	return i64(mag), .Ok
}

@(private = "file", require_results)
parse_toml_float :: proc(l: ^Lexer, raw: string) -> (f64, bool) {
	n := len(raw)
	if n == 0 {
		return 0, false
	}

	i := 0
	if raw[i] == '+' || raw[i] == '-' {
		i += 1
	}
	if i >= n || !is_digit(raw[i]) {
		return 0, false
	}

	// Integer part: no leading zeros except single '0', underscores strictly between digits.
	if raw[i] == '0' {
		i += 1
		if i < n && (is_digit(raw[i]) || raw[i] == '_') {
			return 0, false
		}
	} else {
		i += 1
		prev_us := false
		for i < n {
			b := raw[i]
			if is_digit(b) {
				prev_us = false
				i += 1
			} else if b == '_' {
				if prev_us || i + 1 >= n || !is_digit(raw[i + 1]) {
					return 0, false
				}
				prev_us = true
				i += 1
			} else {
				break
			}
		}
	}

	has_frac := false
	has_exp := false

	// Optional fractional part: '.' followed by 1+ digits (underscores strictly between digits).
	if i < n && raw[i] == '.' {
		has_frac = true
		i += 1
		if i >= n || !is_digit(raw[i]) {
			return 0, false
		}
		i += 1
		prev_us := false
		for i < n {
			b := raw[i]
			if is_digit(b) {
				prev_us = false
				i += 1
			} else if b == '_' {
				if prev_us || i + 1 >= n || !is_digit(raw[i + 1]) {
					return 0, false
				}
				prev_us = true
				i += 1
			} else {
				break
			}
		}
	}

	// Optional exponent part: ('e'|'E') ['+'|'-'] 1+ digits (leading zeros allowed per TOML 1.0).
	if i < n && (raw[i] == 'e' || raw[i] == 'E') {
		has_exp = true
		i += 1
		if i < n && (raw[i] == '+' || raw[i] == '-') {
			i += 1
		}
		if i >= n || !is_digit(raw[i]) {
			return 0, false
		}
		i += 1
		prev_us := false
		for i < n {
			b := raw[i]
			if is_digit(b) {
				prev_us = false
				i += 1
			} else if b == '_' {
				if prev_us || i + 1 >= n || !is_digit(raw[i + 1]) {
					return 0, false
				}
				prev_us = true
				i += 1
			} else {
				break
			}
		}
	}

	if i != n || (!has_frac && !has_exp) {
		return 0, false
	}

	// Strip underscores into a stack buffer (or arena temp for unusually long float literals).
	has_underscore := false
	for j in 0 ..< n {
		if raw[j] == '_' {
			has_underscore = true
			break
		}
	}

	clean := raw
	stack_buf: [256]u8 = ---
	if has_underscore {
		if n <= len(stack_buf) {
			w := 0
			for j in 0 ..< n {
				if raw[j] != '_' {
					stack_buf[w] = raw[j]
					w += 1
				}
			}
			clean = string(stack_buf[:w])
		} else {
			if l.a == nil {
				lexer_emit_oom(l)
				return 0, false
			}
			tmp := arena.temp_begin(l.a)
			defer arena.temp_end(tmp)
			heap_buf, err := arena.alloc_slice(l.a, u8, n)
			if err != nil {
				lexer_emit_oom(l)
				return 0, false
			}
			w := 0
			for j in 0 ..< n {
				if raw[j] != '_' {
					heap_buf[w] = raw[j]
					w += 1
				}
			}
			val, _ := strconv.parse_f64(string(heap_buf[:w]))
			return val, true
		}
	}

	val, _ := strconv.parse_f64(clean)
	return val, true
}

@(private = "file", require_results)
parse_date_or_datetime :: proc "contextless" (raw: string) -> (Date_Time, bool) {
	if len(raw) < 10 {
		return {}, false
	}
	year, y_ok := parse_u16_digits(raw[0:4])
	if !y_ok || raw[4] != '-' {
		return {}, false
	}
	month, m_ok := parse_u8_digits(raw[5:7])
	if !m_ok || raw[7] != '-' {
		return {}, false
	}
	day, d_ok := parse_u8_digits(raw[8:10])
	if !d_ok {
		return {}, false
	}

	if month < 1 || month > 12 {
		return {}, false
	}
	if day < 1 || day > days_in_month(i16(year), month) {
		return {}, false
	}

	dt := Date_Time{
		year  = i16(year),
		month = month,
		day   = day,
		kind  = .Local_Date,
	}

	if len(raw) == 10 {
		return dt, true
	}

	sep := raw[10]
	if sep != 'T' && sep != 't' && sep != ' ' {
		return {}, false
	}

	rest := raw[11:]
	hour, minute, second, nano, consumed, t_ok := parse_time_prefix(rest)
	if !t_ok {
		return {}, false
	}
	dt.hour = hour
	dt.minute = minute
	dt.second = second
	dt.nanosecond = nano

	tail := rest[consumed:]
	if len(tail) == 0 {
		dt.kind = .Local_Date_Time
		return dt, true
	}

	if len(tail) == 1 && (tail[0] == 'Z' || tail[0] == 'z') {
		dt.kind = .Offset_Date_Time
		dt.has_offset = true
		dt.tz_offset_minutes = 0
		return dt, true
	}

	if len(tail) == 6 && (tail[0] == '+' || tail[0] == '-') && tail[3] == ':' {
		tz_h, h_ok := parse_u8_digits(tail[1:3])
		tz_m, min_ok := parse_u8_digits(tail[4:6])
		if !h_ok || !min_ok || tz_h > 23 || tz_m > 59 {
			return {}, false
		}
		total := i16(tz_h) * 60 + i16(tz_m)
		dt.kind = .Offset_Date_Time
		dt.has_offset = true
		dt.tz_offset_minutes = -total if tail[0] == '-' else total
		return dt, true
	}

	return {}, false
}

@(private = "file", require_results)
parse_local_time_full :: proc "contextless" (raw: string) -> (Date_Time, bool) {
	hour, minute, second, nano, consumed, ok := parse_time_prefix(raw)
	if !ok || consumed != len(raw) {
		return {}, false
	}
	return Date_Time{
		hour       = hour,
		minute     = minute,
		second     = second,
		nanosecond = nano,
		kind       = .Local_Time,
	}, true
}

@(private = "file", require_results)
parse_time_prefix :: proc "contextless" (
	s: string,
) -> (
	hour, minute, second: u8,
	nanosecond: u32,
	consumed: int,
	ok: bool,
) {
	if len(s) < 8 || s[2] != ':' || s[5] != ':' {
		return 0, 0, 0, 0, 0, false
	}
	h, h_ok := parse_u8_digits(s[0:2])
	m, m_ok := parse_u8_digits(s[3:5])
	sec, s_ok := parse_u8_digits(s[6:8])
	if !h_ok || !m_ok || !s_ok || h > 23 || m > 59 || sec > 59 {
		return 0, 0, 0, 0, 0, false
	}

	pos := 8
	nano: u32 = 0
	if pos < len(s) && s[pos] == '.' {
		pos += 1
		if pos >= len(s) || !is_digit(s[pos]) {
			return 0, 0, 0, 0, 0, false
		}
		scale: u32 = 100_000_000
		for pos < len(s) && is_digit(s[pos]) {
			if scale > 0 {
				nano += u32(s[pos] - '0') * scale
				scale /= 10
			}
			pos += 1
		}
	}

	return h, m, sec, nano, pos, true
}

@(private = "file", require_results)
parse_u8_digits :: #force_inline proc "contextless" (s: string) -> (u8, bool) {
	if len(s) != 2 || !is_digit(s[0]) || !is_digit(s[1]) {
		return 0, false
	}
	return (s[0] - '0') * 10 + (s[1] - '0'), true
}

@(private = "file", require_results)
parse_u16_digits :: #force_inline proc "contextless" (s: string) -> (u16, bool) {
	if len(s) != 4 || !is_digit(s[0]) || !is_digit(s[1]) || !is_digit(s[2]) || !is_digit(s[3]) {
		return 0, false
	}
	v :=
		u16(s[0] - '0') * 1000 +
		u16(s[1] - '0') * 100 +
		u16(s[2] - '0') * 10 +
		u16(s[3] - '0')
	return v, true
}

@(private = "file", require_results)
is_leap_year :: #force_inline proc "contextless" (year: i16) -> bool {
	return (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

@(private = "file", require_results)
days_in_month :: proc "contextless" (year: i16, month: u8) -> u8 {
	switch month {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	case 2:
		return 29 if is_leap_year(year) else 28
	}
	return 0
}

@(private = "file", require_results)
looks_like_date_prefix :: #force_inline proc "contextless" (s: string) -> bool {
	if len(s) != 10 {
		return false
	}
	return(
		is_digit(s[0]) &&
		is_digit(s[1]) &&
		is_digit(s[2]) &&
		is_digit(s[3]) &&
		s[4] == '-' &&
		is_digit(s[5]) &&
		is_digit(s[6]) &&
		s[7] == '-' &&
		is_digit(s[8]) &&
		is_digit(s[9]) \
	)
}

@(private = "file", require_results)
decode_utf8_at :: #force_inline proc "contextless" (src: string, pos: u32) -> (rune, u32, bool) {
	b := src[pos]
	if b < 0x80 {
		return rune(b), 1, true
	}
	r, w := utf8.decode_rune_in_string(src[pos:])
	if r == utf8.RUNE_ERROR && w <= 1 {
		return r, 1, false
	}
	return r, u32(w), true
}

@(private = "file", require_results)
is_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private = "file", require_results)
is_bare_key_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return(
		(b >= 'A' && b <= 'Z') ||
		(b >= 'a' && b <= 'z') ||
		(b >= '0' && b <= '9') ||
		b == '-' ||
		b == '_' \
	)
}

@(private = "file", require_results)
is_value_delim :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case ' ', '\t', '\n', '\r', '#', ',', ']', '}':
		return true
	}
	return false
}

@(private = "file", require_results)
is_forbidden_singleline_ctrl :: #force_inline proc "contextless" (b: u8) -> bool {
	return b <= 0x08 || (b >= 0x0A && b <= 0x1F) || b == 0x7F
}

@(private = "file", require_results)
is_forbidden_multiline_ctrl :: #force_inline proc "contextless" (b: u8) -> bool {
	return b <= 0x08 || b == 0x0B || b == 0x0C || (b >= 0x0E && b <= 0x1F) || b == 0x7F
}

@(private = "file", require_results)
contains_float_marker :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '.' || b == 'e' || b == 'E' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
hex_digit_val :: #force_inline proc "contextless" (b: u8) -> (u64, bool) {
	if b >= '0' && b <= '9' {
		return u64(b - '0'), true
	}
	if b >= 'a' && b <= 'f' {
		return u64(b - 'a') + 10, true
	}
	if b >= 'A' && b <= 'F' {
		return u64(b - 'A') + 10, true
	}
	return 0, false
}

@(private = "file", require_results)
digit_val_in_base :: #force_inline proc "contextless" (b: u8, base: u64) -> (u64, bool) {
	switch base {
	case 2:
		if b == '0' || b == '1' {
			return u64(b - '0'), true
		}
		return 0, false
	case 8:
		if b >= '0' && b <= '7' {
			return u64(b - '0'), true
		}
		return 0, false
	case 16:
		return hex_digit_val(b)
	}
	return 0, false
}
