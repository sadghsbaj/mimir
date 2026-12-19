#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:str"
import "mimir:syntax"

// 256-byte LUT for ASCII IdentifierPartChar (`[A-Za-z0-9_$]`), eliminating `b < 128` checks.
@(private, rodata, align = 64)
ASCII_ID_CONTINUE_LUT := [256]bool{
	'$'          = true,
	'0' ..= '9'  = true,
	'A' ..= 'Z'  = true,
	'_'          = true,
	'a' ..= 'z'  = true,
}

// --- Public RegExp re-lexer ---

// Re-tokenize a `/` (.Slash) or `/=` (.Slash_Eq) token as a RegularExpressionLiteral.
// Stores parsed flags on l.last_regex_flags and closing '/' host offset on l.last_regex_pattern_end.
@(require_results)
next_regex :: proc(l: ^Lexer, prev_kind: Token_Kind) -> Token {
	back: u32 = 2 if prev_kind == .Slash_Eq else 1
	l.token_start = l.pos - back
	l.pos = l.token_start + 1

	pattern_end, flags := _read_regex(l)
	l.last_regex_flags = flags
	l.last_regex_pattern_end = pattern_end + l.base_offset
	return _finish_next_retokenized(l, .RegExp)
}

// --- Internal hashbang & comment scanners ---

// Read a `#!` hashbang comment at byte 0 (caller verified bytes[0:2] == "#!").
@(private, require_results)
_read_hashbang :: proc(l: ^Lexer) -> Token_Kind {
	l.pos += 2
	for l.pos < u32(len(l.bytes)) {
		b := l.bytes[l.pos]
		if b == '\n' || b == '\r' {
			break
		}
		if b == 0xE2 && _is_ls_or_ps_at(l.bytes, l.pos) {
			break
		}
		l.pos += 1
	}
	return .Hashbang
}

// Skip a single-line comment (//, <!--, -->) starting from content position l.pos.
@(private, require_results)
_skip_single_line_comment :: proc(l: ^Lexer, kind: Comment_Kind) -> Token_Kind #no_bounds_check {
	_set_follows_comment(l)
	bytes := l.bytes
	n := len(bytes)
	raw := raw_data(bytes)
	i := int(l.pos)
	has_legal_tag := false
	need_legal := !l.trivia.skip_trivia

	end_idx := -1
	end_break_len: u32 = 0

	if i + 16 <= n {
		v_cr := simd.u8x16('\r')
		v_lf := simd.u8x16('\n')
		v_e2 := simd.u8x16(0xE2)

		if need_legal {
			v_at := simd.u8x16('@')
			simd_legal_loop: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_e2) |
					simd.lanes_eq(chunk, v_at)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					b := raw[p]
					if b == '\n' {
						end_idx = p
						end_break_len = 1
						break simd_legal_loop
					}
					if b == '\r' {
						end_idx = p
						end_break_len = 2 if (p + 1 < n && raw[p + 1] == '\n') else 1
						break simd_legal_loop
					}
					if b == '@' {
						if !has_legal_tag && _starts_with_legal_tag(bytes[p + 1:]) {
							has_legal_tag = true
							need_legal = false
						}
					} else if _is_ls_or_ps_at(bytes, u32(p)) {
						end_idx = p
						end_break_len = 3
						break simd_legal_loop
					}
				}
				i += 16
				if !need_legal {
					break
				}
			}
		}

		if end_idx < 0 && !need_legal {
			simd_fast_loop: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_e2)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					b := raw[p]
					if b == '\n' {
						end_idx = p
						end_break_len = 1
						break simd_fast_loop
					}
					if b == '\r' {
						end_idx = p
						end_break_len = 2 if (p + 1 < n && raw[p + 1] == '\n') else 1
						break simd_fast_loop
					}
					if _is_ls_or_ps_at(bytes, u32(p)) {
						end_idx = p
						end_break_len = 3
						break simd_fast_loop
					}
				}
				i += 16
			}
		}
	}

	if end_idx < 0 {
		for i < n {
			b := raw[i]
			if b == '\n' {
				end_idx = i
				end_break_len = 1
				break
			}
			if b == '\r' {
				end_idx = i
				end_break_len = 2 if (i + 1 < n && raw[i + 1] == '\n') else 1
				break
			}
			if b == '@' {
				if need_legal && _starts_with_legal_tag(bytes[i + 1:]) {
					has_legal_tag = true
					need_legal = false
				}
			} else if b == 0xE2 && _is_ls_or_ps_at(bytes, u32(i)) {
				end_idx = i
				end_break_len = 3
				break
			}
			i += 1
		}
	}

	if end_idx < 0 {
		l.pos = u32(n)
		trivia_add_line_comment(
			&l.trivia,
			l.token_start + l.base_offset,
			l.pos + l.base_offset,
			l.base_offset,
			kind,
			has_legal_tag,
			string(bytes),
			&l.pending,
		)
		if intrinsics.unlikely(l.trivia.annotation_comments.ends != {}) {
			l.fast_flags += {.Has_Annotations}
		}
		return .Skip
	}

	comment_end := u32(end_idx)
	trivia_add_line_comment(
		&l.trivia,
		l.token_start + l.base_offset,
		comment_end + l.base_offset,
		l.base_offset,
		kind,
		has_legal_tag,
		string(bytes),
		&l.pending,
	)
	if intrinsics.unlikely(l.trivia.annotation_comments.ends != {}) {
		l.fast_flags += {.Has_Annotations}
	}
	if end_break_len == 3 {
		trivia_add_irregular_whitespace(
			&l.trivia,
			comment_end + l.base_offset,
			(comment_end + 3) + l.base_offset,
		)
	}
	l.pos = comment_end + end_break_len
	l.pending += {.On_New_Line}
	return .Skip
}

// Skip a block comment `/* ... */` starting from content position right after `/*`.
@(private, require_results)
_skip_block_comment :: proc(l: ^Lexer) -> Token_Kind #no_bounds_check {
	_set_follows_comment(l)
	bytes := l.bytes
	n := len(bytes)
	raw := raw_data(bytes)
	content_start := int(l.pos)
	i := content_start
	has_line_break := false
	has_legal_tag := false
	need_legal := !l.trivia.skip_trivia
	close_slash := -1

	if i + 16 <= n {
		v_slash := simd.u8x16('/')
		v_cr := simd.u8x16('\r')
		v_lf := simd.u8x16('\n')
		v_e2 := simd.u8x16(0xE2)

		// Phase 1a: before first line break, still looking for @license/@preserve.
		if need_legal {
			v_at := simd.u8x16('@')
			phase_1a: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_slash) |
					simd.lanes_eq(chunk, v_at) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_e2)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					b := raw[p]
					if b == '/' {
						if p > content_start && raw[p - 1] == '*' {
							close_slash = p
							break phase_1a
						}
					} else if b == '@' {
						if !has_legal_tag && _starts_with_legal_tag(bytes[p + 1:]) {
							has_legal_tag = true
							need_legal = false
						}
					} else if b == '\r' || b == '\n' {
						has_line_break = true
					} else if b == 0xE2 && _is_ls_or_ps_at(bytes, u32(p)) {
						has_line_break = true
					}
				}
				i += 16
				if has_line_break || !need_legal {
					break
				}
			}
		}

		// Phase 1b: before first line break, no @ check needed (skip_trivia or already legal).
		if close_slash < 0 && !has_line_break && !need_legal {
			phase_1b: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_slash) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_e2)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					b := raw[p]
					if b == '/' {
						if p > content_start && raw[p - 1] == '*' {
							close_slash = p
							break phase_1b
						}
					} else if b == '\r' || b == '\n' {
						has_line_break = true
					} else if b == 0xE2 && _is_ls_or_ps_at(bytes, u32(p)) {
						has_line_break = true
					}
				}
				i += 16
				if has_line_break {
					break
				}
			}
		}

		// Phase 2a: after line break, still looking for @license/@preserve.
		if close_slash < 0 && has_line_break && need_legal {
			v_at := simd.u8x16('@')
			phase_2a: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq := simd.lanes_eq(chunk, v_slash) | simd.lanes_eq(chunk, v_at)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					b := raw[p]
					if b == '/' {
						if p > content_start && raw[p - 1] == '*' {
							close_slash = p
							break phase_2a
						}
					} else if !has_legal_tag && _starts_with_legal_tag(bytes[p + 1:]) {
						has_legal_tag = true
						need_legal = false
					}
				}
				i += 16
				if !need_legal {
					break
				}
			}
		}

		// Phase 2b: after line break, no @ check needed — scan for '/' only.
		if close_slash < 0 && has_line_break && !need_legal {
			phase_2b: for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq := simd.lanes_eq(chunk, v_slash)
				mask := transmute(u16)simd.extract_msbs(eq)
				for mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					mask &= mask - 1
					p := i + bit
					if p > content_start && raw[p - 1] == '*' {
						close_slash = p
						break phase_2b
					}
				}
				i += 16
			}
		}
	}

	if close_slash < 0 {
		for i < n {
			b := raw[i]
			if b == '/' {
				if i > content_start && raw[i - 1] == '*' {
					close_slash = i
					break
				}
			} else if b == '@' {
				if need_legal && _starts_with_legal_tag(bytes[i + 1:]) {
					has_legal_tag = true
					need_legal = false
				}
			} else if b == '\r' || b == '\n' {
				has_line_break = true
			} else if b == 0xE2 && _is_ls_or_ps_at(bytes, u32(i)) {
				has_line_break = true
			}
			i += 1
		}
	}

	kind := Comment_Kind.Single_Line_Block
	if has_line_break {
		l.pending += {.On_New_Line}
		kind = .Multi_Line_Block
	}

	if close_slash < 0 {
		l.pos = u32(n)
		_emit_error(l, diag.DIAG_L_UNTERMINATED_COMMENT, "unterminated_comment", l.token_start, l.pos)
		return .Eof
	}

	l.pos = u32(close_slash + 1)
	trivia_add_block_comment(
		&l.trivia,
		l.token_start + l.base_offset,
		l.pos + l.base_offset,
		l.base_offset,
		kind,
		has_legal_tag,
		string(bytes),
		&l.pending,
	)
	if intrinsics.unlikely(l.trivia.annotation_comments.ends != {}) {
		l.fast_flags += {.Has_Annotations}
	}
	return .Skip
}

// --- Internal RegExp scanner ---

@(private = "file", require_results)
_read_regex :: proc(l: ^Lexer) -> (pattern_end: u32, flags: RegExp_Flags) {
	terminated := _read_regex_pattern(l)
	if !terminated {
		return l.pos, {}
	}
	pattern_end = l.pos - 1

	for l.pos < u32(len(l.bytes)) {
		b := l.bytes[l.pos]
		if b < 0x80 {
			if !syntax.is_ascii_id_continue(b) {
				break
			}
			flag_start := l.pos
			l.pos += 1
			f, ok := _byte_to_regex_flag(b)
			if !ok {
				_emit_error(
					l,
					diag.DIAG_R_INVALID_FLAGS,
					"unknown_regex_flag",
					flag_start,
					l.pos,
					found = string(l.bytes[flag_start:l.pos]),
				)
				continue
			}
			if f in flags {
				_emit_error(
					l,
					diag.DIAG_R_INVALID_FLAGS,
					"duplicate_regex_flag",
					flag_start,
					l.pos,
					found = string(l.bytes[flag_start:l.pos]),
				)
				continue
			}
			flags += {f}
			continue
		}

		// Non-ASCII identifier continue after regex closing slash -> invalid flag.
		r, w := utf8.decode_rune(l.bytes[l.pos:])
		if !syntax.is_id_continue(r) {
			break
		}
		flag_start := l.pos
		l.pos += u32(w)
		_emit_error(
			l,
			diag.DIAG_R_INVALID_FLAGS,
			"unknown_regex_flag",
			flag_start,
			l.pos,
			found = string(l.bytes[flag_start:l.pos]),
		)
	}

	return pattern_end, flags
}

@(private = "file", require_results)
_read_regex_pattern :: proc(l: ^Lexer) -> bool {
	bytes := l.bytes
	n := len(bytes)
	raw := raw_data(bytes)
	i := int(l.pos)
	in_char_class := false

	v_slash := simd.u8x16('/')
	v_lbrack := simd.u8x16('[')
	v_rbrack := simd.u8x16(']')
	v_bs := simd.u8x16('\\')
	v_cr := simd.u8x16('\r')
	v_lf := simd.u8x16('\n')
	v_e2 := simd.u8x16(0xE2)

	for i < n {
		if i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			eq :=
				simd.lanes_eq(chunk, v_slash) |
				simd.lanes_eq(chunk, v_lbrack) |
				simd.lanes_eq(chunk, v_rbrack) |
				simd.lanes_eq(chunk, v_bs) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_e2)
			mask := transmute(u16)simd.extract_msbs(eq)
			if mask == 0 {
				i += 16
				continue
			}
			i += int(intrinsics.count_trailing_zeros(mask))
		}

		b := raw[i]
		switch b {
		case '/':
			i += 1
			if !in_char_class {
				l.pos = u32(i)
				return true
			}
		case '[':
			in_char_class = true
			i += 1
		case ']':
			in_char_class = false
			i += 1
		case '\\':
			i += 1
			if i >= n {
				l.pos = u32(n)
				_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
				return false
			}
			nb := raw[i]
			if nb == '\r' || nb == '\n' {
				l.pos = u32(i + 1)
				_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
				l.pos = u32(n)
				return false
			}
			if nb < 0x80 {
				i += 1
			} else {
				r, w := utf8.decode_rune(bytes[i:])
				if r == syntax.CHAR_LS || r == syntax.CHAR_PS {
					l.pos = u32(i + w)
					_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
					l.pos = u32(n)
					return false
				}
				i += w
			}
		case '\r', '\n':
			l.pos = u32(i + 1)
			_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
			l.pos = u32(n)
			return false
		case 0xE2:
			if _is_ls_or_ps_at(bytes, u32(i)) {
				l.pos = u32(i + 3)
				_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
				l.pos = u32(n)
				return false
			}
			i += 1
		case:
			i += 1
		}
	}

	l.pos = u32(n)
	_emit_error(l, diag.DIAG_L_UNTERMINATED_REGEX, "unterminated_regex", l.token_start, l.pos)
	return false
}

@(private = "file", require_results)
_byte_to_regex_flag :: #force_inline proc "contextless" (b: u8) -> (RegExp_Flag, bool) {
	switch b {
	case 'g': return .G, true
	case 'i': return .I, true
	case 'm': return .M, true
	case 's': return .S, true
	case 'u': return .U, true
	case 'y': return .Y, true
	case 'd': return .D, true
	case 'v': return .V, true
	}
	return .G, false
}

// --- Internal identifier & Unicode handlers ---

// Scan ASCII identifier starting at l.pos (caller guaranteed l.bytes[l.pos] is ASCII ID start).
@(private, require_results)
_read_ascii_ident :: proc(l: ^Lexer, $CHECK_KEYWORD: bool) -> Token_Kind {
	start := l.pos
	l.pos = _scan_ascii_id_continue(l.bytes, start + 1)

	if l.pos < u32(len(l.bytes)) {
		next := l.bytes[l.pos]
		if intrinsics.unlikely(next >= 0x80) {
			return _read_ident_unicode_tail(l, start, false)
		}
		if intrinsics.unlikely(next == '\\') {
			return _read_ident_escape_tail(l, start, false, false)
		}
	}

	when CHECK_KEYWORD {
		return match_keyword(l.bytes[start:l.pos])
	} else {
		return .Ident
	}
}

// Scan an identifier beginning with `\` unicode escape (l.pos is on `\`).
@(private, require_results)
_read_ident_backslash :: proc(l: ^Lexer) -> Token_Kind {
	return _read_ident_escape_tail(l, l.pos, true, false)
}

// Scan a `#private` identifier (caller already consumed `#`).
@(private, require_results)
_read_private_ident :: proc(l: ^Lexer) -> Token_Kind {
	if l.pos >= u32(len(l.bytes)) {
		_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "unexpected_eof_after_hash", l.token_start, l.pos)
		return .Undetermined
	}

	name_start := l.pos
	b := l.bytes[name_start]

	if b < 0x80 {
		if syntax.is_ascii_id_start(b) {
			l.pos = _scan_ascii_id_continue(l.bytes, name_start + 1)
			if l.pos < u32(len(l.bytes)) {
				next := l.bytes[l.pos]
				if next >= 0x80 {
					_ = _read_ident_unicode_tail(l, name_start, true)
					return .Private_Ident
				}
				if next == '\\' {
					_ = _read_ident_escape_tail(l, name_start, false, true)
					return .Private_Ident
				}
			}
			return .Private_Ident
		}
		if b == '\\' {
			_ = _read_ident_escape_tail(l, name_start, true, true)
			return .Private_Ident
		}
		err_start := l.pos
		l.pos += 1
		_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "invalid_private_ident", err_start, l.pos)
		return .Undetermined
	}

	// Non-ASCII start after `#`.
	r, w := utf8.decode_rune(l.bytes[name_start:])
	if syntax.is_id_start(r) {
		l.pending += {.Has_Non_Ascii}
		l.pos = name_start + u32(w)
		_ = _read_ident_unicode_loop(l, name_start, true)
		return .Private_Ident
	}

	err_start := l.pos
	l.pos += u32(w)
	_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "invalid_private_ident", err_start, l.pos)
	return .Undetermined
}

// Handle a non-ASCII UTF-8 leading byte at l.pos (Unicode ident, whitespace, LS/PS, or error).
@(private, require_results)
_read_unicode_char :: proc(l: ^Lexer) -> Token_Kind {
	r, w := utf8.decode_rune(l.bytes[l.pos:])
	if r == utf8.RUNE_ERROR && w == 1 {
		l.pos += 1
		_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "invalid_utf8_byte", l.token_start, l.pos)
		return .Undetermined
	}
	if r == 0xFFFD {
		_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "unexpected_replacement_char", l.token_start, l.token_start + u32(w))
		l.pos = u32(len(l.bytes))
		return .Eof
	}

	if syntax.is_id_start(r) {
		start := l.pos
		l.pending += {.Has_Non_Ascii}
		l.pos += u32(w)
		return _read_ident_unicode_loop(l, start, false)
	}

	if syntax.is_white_space(r) {
		l.pos += u32(w)
		trivia_add_irregular_whitespace(&l.trivia, l.token_start + l.base_offset, l.pos + l.base_offset)
		return .Skip
	}

	if syntax.is_irregular_line_terminator(r) {
		l.pos += u32(w)
		l.pending += {.On_New_Line}
		trivia_handle_newline(&l.trivia, &l.pending)
		trivia_add_irregular_whitespace(&l.trivia, l.token_start + l.base_offset, l.pos + l.base_offset)
		return .Skip
	}

	l.pos += u32(w)
	_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "invalid_unicode_char", l.token_start, l.pos)
	return .Undetermined
}

// Scalar-LUT peeled + NEON SIMD scanner for ASCII IdentifierPartChar runs (`[A-Za-z0-9_$]`).
@(private, require_results)
_scan_ascii_id_continue :: #force_inline proc "contextless" (bytes: []u8, start: u32) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		// Peel first 16 bytes scalar via 256-byte LUT so typical JS/TS idents/keywords never pay SIMD call+splat overhead.
		peel_end := i + 16
		for i < peel_end {
			if !ASCII_ID_CONTINUE_LUT[raw[i]] {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			return _scan_ascii_id_continue_simd(raw, i, n)
		}
	}

	for i < n && ASCII_ID_CONTINUE_LUT[raw[i]] {
		i += 1
	}
	return u32(i)
}

@(private = "file", require_results)
_scan_ascii_id_continue_simd :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start, n: int,
) -> u32 #no_bounds_check {
	i := start
	v_a := simd.u8x16('a')
	v_A := simd.u8x16('A')
	v_0 := simd.u8x16('0')
	v_az := simd.u8x16('z' - 'a')
	v_09 := simd.u8x16('9' - '0')
	v_us := simd.u8x16('_')
	v_dl := simd.u8x16('$')

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		is_lower := simd.lanes_le(simd.sub(chunk, v_a), v_az)
		is_upper := simd.lanes_le(simd.sub(chunk, v_A), v_az)
		is_digit := simd.lanes_le(simd.sub(chunk, v_0), v_09)
		is_extra := simd.lanes_eq(chunk, v_us) | simd.lanes_eq(chunk, v_dl)
		ok := is_lower | is_upper | is_digit | is_extra
		bad_mask := ~transmute(u16)simd.extract_msbs(ok)
		if bad_mask != 0 {
			return u32(i + int(intrinsics.count_trailing_zeros(bad_mask)))
		}
		i += 16
	}

	for i < n && ASCII_ID_CONTINUE_LUT[raw[i]] {
		i += 1
	}
	return u32(i)
}

@(private = "file", require_results)
_read_ident_unicode_tail :: proc(l: ^Lexer, name_start: u32, is_private: bool) -> Token_Kind {
	r, w := utf8.decode_rune(l.bytes[l.pos:])
	if !syntax.is_id_continue(r) {
		if is_private {
			return .Private_Ident
		}
		return match_keyword(l.bytes[name_start:l.pos])
	}
	l.pending += {.Has_Non_Ascii}
	l.pos += u32(w)
	return _read_ident_unicode_loop(l, name_start, is_private)
}

@(private = "file", require_results)
_read_ident_unicode_loop :: proc(l: ^Lexer, name_start: u32, is_private: bool) -> Token_Kind {
	for l.pos < u32(len(l.bytes)) {
		b := l.bytes[l.pos]
		if b < 0x80 {
			if syntax.is_ascii_id_continue(b) {
				l.pos += 1
				continue
			}
			if b == '\\' {
				return _read_ident_escape_tail(l, name_start, false, is_private)
			}
			break
		}
		r, w := utf8.decode_rune(l.bytes[l.pos:])
		if syntax.is_id_continue(r) {
			l.pos += u32(w)
			continue
		}
		break
	}
	return .Private_Ident if is_private else .Ident
}

@(private = "file", require_results)
_read_ident_escape_tail :: proc(
	l: ^Lexer,
	name_start: u32,
	is_start_in: bool,
	is_private: bool,
) -> Token_Kind {
	sb, sb_err := _ensure_str_builder(l)
	if sb_err != .None {
		l.pos = u32(len(l.bytes))
		return .Undetermined
	}
	str.js_builder_reset(sb)

	if l.pos > name_start {
		_ = str.js_builder_push_str(sb, string(l.bytes[name_start:l.pos]))
	}

	is_start := is_start_in
	for {
		// l.pos is on `\`.
		_read_ident_unicode_escape(l, sb, is_start)
		is_start = false

		chunk_start := l.pos
		for l.pos < u32(len(l.bytes)) {
			b := l.bytes[l.pos]
			if b < 0x80 {
				if syntax.is_ascii_id_continue(b) {
					l.pos += 1
					continue
				}
				break
			}
			r, w := utf8.decode_rune(l.bytes[l.pos:])
			if syntax.is_id_continue(r) {
				l.pending += {.Has_Non_Ascii}
				l.pos += u32(w)
				continue
			}
			break
		}

		if l.pos > chunk_start {
			_ = str.js_builder_push_str(sb, string(l.bytes[chunk_start:l.pos]))
		}

		if l.pos < u32(len(l.bytes)) && l.bytes[l.pos] == '\\' {
			continue
		}
		break
	}

	decoded, _, fin_err := str.js_builder_finish(sb)
	if fin_err != .None {
		return .Private_Ident if is_private else .Ident
	}
	cloned, clone_err := _slab_clone_bytes(l, transmute([]u8)decoded)
	if clone_err != .None {
		return .Private_Ident if is_private else .Ident
	}
	_save_escaped_js_string(l, cloned)

	if is_private {
		return .Private_Ident
	}
	return match_keyword(transmute([]u8)string(cloned))
}

// Decode `\uXXXX` or `\u{H...}` inside an identifier (rejecting ALL surrogates 0xD800..=0xDFFF).
@(private = "file")
_read_ident_unicode_escape :: proc(l: ^Lexer, sb: ^str.JS_String_Builder, check_start: bool) {
	esc_start := l.pos
	l.pos += 1 // consume '\'

	if !_next_byte_eq(l, 'u') {
		if l.pos < u32(len(l.bytes)) {
			_, w := utf8.decode_rune(l.bytes[l.pos:])
			l.pos += u32(w)
		}
		_emit_error(l, diag.DIAG_L_INVALID_UNICODE_ESCAPE, "invalid_unicode_escape", esc_start, l.pos)
		return
	}

	cp: u32
	ok: bool
	is_braced := _next_byte_eq(l, '{')
	if is_braced {
		cp, ok = _read_braced_code_point(l)
	} else {
		cp, ok = _read_hex_4_digits(l)
		// Coalesce a well-formed `\uD800..DBFF\uDC00..DFFF` surrogate pair into one diagnostic.
		if ok && cp >= 0xD800 && cp <= 0xDBFF &&
			l.pos + 1 < u32(len(l.bytes)) &&
			l.bytes[l.pos] == '\\' &&
			l.bytes[l.pos + 1] == 'u' {
			before_second := l.pos
			l.pos += 2
			low, low_ok := _read_hex_4_digits(l)
			if !low_ok || low < 0xDC00 || low > 0xDFFF {
				l.pos = before_second
			}
		}
	}

	if !ok || (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x0010_FFFF {
		_emit_error(l, diag.DIAG_L_INVALID_UNICODE_ESCAPE, "invalid_unicode_escape", esc_start, l.pos)
		return
	}

	r := rune(cp)
	valid_id := syntax.is_id_start(r) if check_start else syntax.is_id_continue(r)
	if !valid_id {
		_emit_error(l, diag.DIAG_L_INVALID_UNICODE_ESCAPE, "invalid_ident_escape_char", esc_start, l.pos)
		return
	}

	if cp >= 0x80 {
		l.pending += {.Has_Non_Ascii}
	}
	_ = str.js_builder_push_rune(sb, r)
}

@(private = "file", require_results)
_is_ls_or_ps_at :: #force_inline proc "contextless" (bytes: []u8, pos: u32) -> bool {
	p := int(pos)
	return p + 2 < len(bytes) &&
		bytes[p] == 0xE2 &&
		bytes[p + 1] == 0x80 &&
		(bytes[p + 2] == 0xA8 || bytes[p + 2] == 0xA9)
}

@(private = "file", require_results)
_starts_with_legal_tag :: #force_inline proc "contextless" (rest: []u8) -> bool {
	return _bytes_match_lit(rest, "license") || _bytes_match_lit(rest, "preserve")
}

@(private = "file", require_results)
_bytes_match_lit :: #force_inline proc "contextless" (s: []u8, lit: string) -> bool {
	if len(s) < len(lit) {
		return false
	}
	p := transmute([]u8)lit
	for i in 0 ..< len(p) {
		if s[i] != p[i] {
			return false
		}
	}
	return true
}
