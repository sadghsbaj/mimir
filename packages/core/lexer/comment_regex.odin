#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:source"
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
next_regex :: proc "contextless" (l: ^Lexer, prev_kind: Token_Kind) -> Token {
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
_read_hashbang :: proc "contextless" (l: ^Lexer) -> Token_Kind {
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

// --- Architecture-specific 16-byte SIMD mask helpers ---
// ARM64 NEON uses 4-bit nibble masks via `shrn v.8b, v.8h, #4` (2 ops vs ~9 for extract_msbs).
// x86_64 uses 1-bit masks via `pmovmskb` (`extract_msbs`).
when ODIN_ARCH == .arm64 && ODIN_ENDIAN == .Little {
	@(private = "file")
	_Simd_Mask :: u64
	@(private = "file")
	_SIMD_LANE_BITS :: 4
	@(private = "file")
	_SIMD_LANE_SHIFT :: 2
	@(private = "file")
	_SIMD_LAST_LANE_SHIFT :: 60

	@(private = "file", require_results)
	_simd_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u64 {
		return transmute(u64)(#simd[8]u8)(simd.shr(transmute(simd.u16x8)v, simd.u16x8(4)))
	}

	@(private = "file", require_results)
	_simd_any_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u64 {
		return u64(simd.reduce_max(v))
	}

	@(private = "file", require_results)
	_simd_any :: #force_inline proc "contextless" (v: simd.u8x16) -> bool {
		return simd.reduce_max(v) != 0
	}

	@(private = "file", require_results)
	_simd_clear_lane :: #force_inline proc "contextless" (m: u64, bit: u64) -> u64 {
		return m & ~(u64(0xF) << bit)
	}
} else {
	@(private = "file")
	_Simd_Mask :: u32
	@(private = "file")
	_SIMD_LANE_BITS :: 1
	@(private = "file")
	_SIMD_LANE_SHIFT :: 0
	@(private = "file")
	_SIMD_LAST_LANE_SHIFT :: 15

	@(private = "file", require_results)
	_simd_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u32 {
		return u32(transmute(u16)simd.extract_msbs(v))
	}

	@(private = "file", require_results)
	_simd_any_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u32 {
		return u32(transmute(u16)simd.extract_msbs(v))
	}

	@(private = "file", require_results)
	_simd_any :: #force_inline proc "contextless" (v: simd.u8x16) -> bool {
		return transmute(u16)simd.extract_msbs(v) != 0
	}

	@(private = "file", require_results)
	_simd_clear_lane :: #force_inline proc "contextless" (m: u32, bit: u32) -> u32 {
		return m & ~(u32(1) << bit)
	}
}

@(private = "file")
_set_has_annotations_flag_branchless :: #force_inline proc "contextless" (l: ^Lexer) {
	has_ann := u8(transmute(u64)l.trivia.annotation_comments.ends != 0)
	bits := transmute(u8)l.fast_flags | (has_ann << u8(Lexer_Fast_Flag.Has_Annotations))
	l.fast_flags = transmute(Lexer_Fast_Flags)bits
}

// Skip a single-line comment (//, <!--, -->) starting from content position l.pos.
@(private, require_results)
_skip_single_line_comment :: proc "contextless" (l: ^Lexer, kind: Comment_Kind) -> Token_Kind #no_bounds_check {
	_set_follows_comment(l)
	bytes := l.bytes
	n := len(bytes)
	raw := raw_data(bytes)
	content_start := int(l.pos)
	i := content_start
	has_at := false

	end_idx := -1
	end_break_len: u32 = 0

	if i + 16 <= n {
		v_cr := simd.u8x16('\r')
		v_lf := simd.u8x16('\n')
		v_e2 := simd.u8x16(0xE2)
		v_at := simd.u8x16('@')
		at_acc := simd.u8x16(0)

		simd_loop: for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			break_m := _simd_mask(
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_e2),
			)
			if break_m != 0 {
				for break_m != 0 {
					bit := intrinsics.count_trailing_zeros(break_m)
					p := i + int(bit >> _SIMD_LANE_SHIFT)
					b := raw[p]
					if b == '\n' {
						end_idx = p
						end_break_len = 1
						before := (_Simd_Mask(1) << bit) - 1
						has_at = ((_simd_mask(simd.lanes_eq(chunk, v_at)) & before) | _simd_any_mask(at_acc)) != 0
						break simd_loop
					}
					if b == '\r' {
						end_idx = p
						end_break_len = 2 if (p + 1 < n && raw[p + 1] == '\n') else 1
						before := (_Simd_Mask(1) << bit) - 1
						has_at = ((_simd_mask(simd.lanes_eq(chunk, v_at)) & before) | _simd_any_mask(at_acc)) != 0
						break simd_loop
					}
					if _is_ls_or_ps_at(bytes, u32(p)) {
						end_idx = p
						end_break_len = 3
						before := (_Simd_Mask(1) << bit) - 1
						has_at = ((_simd_mask(simd.lanes_eq(chunk, v_at)) & before) | _simd_any_mask(at_acc)) != 0
						break simd_loop
					}
					break_m = _simd_clear_lane(break_m, bit)
				}
			}
			at_acc |= simd.lanes_eq(chunk, v_at)
			i += 16
		}

		if end_idx < 0 {
			has_at = _simd_any(at_acc)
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
				has_at = true
			} else if b == 0xE2 && _is_ls_or_ps_at(bytes, u32(i)) {
				end_idx = i
				end_break_len = 3
				break
			}
			i += 1
		}
	}

	content_end := end_idx if end_idx >= 0 else n
	has_legal_tag := false
	if intrinsics.unlikely(has_at) && !l.trivia.skip_trivia && content_start < content_end && raw[content_start] != '!' {
		has_legal_tag = _scan_legal_tag(raw, content_start, content_end)
	}

	if intrinsics.unlikely(end_idx < 0) {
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
		_set_has_annotations_flag_branchless(l)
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
	_set_has_annotations_flag_branchless(l)
	if intrinsics.unlikely(end_break_len == 3) {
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

#assert(u8(Pending_Flag.On_New_Line) == 0)
#assert(u8(Comment_Kind.Single_Line_Block) == 1 && u8(Comment_Kind.Multi_Line_Block) == 2)

// Check `@license` / `@preserve` at the exact `@` positions encoded in a 16-byte SIMD mask `at_m`.
@(private = "file", cold, require_results)
_scan_legal_tag_mask :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	base: int,
	end: int,
	at_m_in: _Simd_Mask,
) -> bool #no_bounds_check {
	limit := end - 7
	at_m := at_m_in
	for at_m != 0 {
		bit := intrinsics.count_trailing_zeros(at_m)
		p := base + int(bit >> _SIMD_LANE_SHIFT)
		if p < limit && _is_legal_tag_at(raw, p, end) {
			return true
		}
		at_m = _simd_clear_lane(at_m, bit)
	}
	return false
}

// Multi-chunk (>= 16B) and EOF-tail block comment scanner with 32-byte (2x16B) unrolled SIMD loop.
@(private = "file", require_results)
_skip_block_comment_multi :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	content_start, n: int,
	has_chunk0: bool,
	chunk0: simd.u8x16,
	star_m0: _Simd_Mask,
) -> (
	close_slash: int,
	has_line_break: bool,
	has_at: bool,
	has_e2: bool,
) #no_bounds_check {
	v_star := simd.u8x16('*')
	v_slash := simd.u8x16('/')
	v_lf := simd.u8x16('\n')
	v_cr := simd.u8x16('\r')
	v_at := simd.u8x16('@')
	v_e2 := simd.u8x16(0xE2)

	close_slash = -1
	i := content_start

	if intrinsics.likely(has_chunk0) {
		nl_acc := simd.lanes_eq(chunk0, v_lf) | simd.lanes_eq(chunk0, v_cr)
		at_acc := simd.lanes_eq(chunk0, v_at)
		e2_acc := simd.lanes_eq(chunk0, v_e2)
		prev_star := star_m0 >> _SIMD_LAST_LANE_SHIFT
		i = content_start + 16

		// 32-byte (2x16B) unrolled SIMD loop halves loop exit branch frequency on JSDoc / multi-line comments.
		for i + 32 <= n {
			c0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			s0 := _simd_mask(simd.lanes_eq(c0, v_star))
			sl0 := _simd_mask(simd.lanes_eq(c0, v_slash))
			end0 := ((s0 << _SIMD_LANE_BITS) | prev_star) & sl0

			c1 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 16:]))
			s1 := _simd_mask(simd.lanes_eq(c1, v_star))
			sl1 := _simd_mask(simd.lanes_eq(c1, v_slash))
			end1 := ((s1 << _SIMD_LANE_BITS) | (s0 >> _SIMD_LAST_LANE_SHIFT)) & sl1

			if (end0 | end1) != 0 {
				if end0 != 0 {
					bit := intrinsics.count_trailing_zeros(end0)
					before := (_Simd_Mask(1) << bit) - 1
					close_slash = i + int(bit >> _SIMD_LANE_SHIFT)
					nl_m := _simd_mask(simd.lanes_eq(c0, v_lf) | simd.lanes_eq(c0, v_cr)) & before
					at_m := _simd_mask(simd.lanes_eq(c0, v_at)) & before
					e2_m := _simd_mask(simd.lanes_eq(c0, v_e2)) & before
					has_line_break = (nl_m | _simd_any_mask(nl_acc)) != 0
					has_at = (at_m | _simd_any_mask(at_acc)) != 0
					has_e2 = (e2_m | _simd_any_mask(e2_acc)) != 0
					return
				}
				nl_acc |= simd.lanes_eq(c0, v_lf) | simd.lanes_eq(c0, v_cr)
				at_acc |= simd.lanes_eq(c0, v_at)
				e2_acc |= simd.lanes_eq(c0, v_e2)
				bit := intrinsics.count_trailing_zeros(end1)
				before := (_Simd_Mask(1) << bit) - 1
				close_slash = i + 16 + int(bit >> _SIMD_LANE_SHIFT)
				nl_m := _simd_mask(simd.lanes_eq(c1, v_lf) | simd.lanes_eq(c1, v_cr)) & before
				at_m := _simd_mask(simd.lanes_eq(c1, v_at)) & before
				e2_m := _simd_mask(simd.lanes_eq(c1, v_e2)) & before
				has_line_break = (nl_m | _simd_any_mask(nl_acc)) != 0
				has_at = (at_m | _simd_any_mask(at_acc)) != 0
				has_e2 = (e2_m | _simd_any_mask(e2_acc)) != 0
				return
			}

			nl_acc |= simd.lanes_eq(c0, v_lf) | simd.lanes_eq(c0, v_cr) | simd.lanes_eq(c1, v_lf) | simd.lanes_eq(c1, v_cr)
			at_acc |= simd.lanes_eq(c0, v_at) | simd.lanes_eq(c1, v_at)
			e2_acc |= simd.lanes_eq(c0, v_e2) | simd.lanes_eq(c1, v_e2)
			prev_star = s1 >> _SIMD_LAST_LANE_SHIFT
			i += 32
		}

		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			star_m := _simd_mask(simd.lanes_eq(chunk, v_star))
			slash_m := _simd_mask(simd.lanes_eq(chunk, v_slash))
			end_m := ((star_m << _SIMD_LANE_BITS) | prev_star) & slash_m
			if end_m != 0 {
				bit := intrinsics.count_trailing_zeros(end_m)
				before := (_Simd_Mask(1) << bit) - 1
				close_slash = i + int(bit >> _SIMD_LANE_SHIFT)
				nl_m := _simd_mask(simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)) & before
				at_m := _simd_mask(simd.lanes_eq(chunk, v_at)) & before
				e2_m := _simd_mask(simd.lanes_eq(chunk, v_e2)) & before
				has_line_break = (nl_m | _simd_any_mask(nl_acc)) != 0
				has_at = (at_m | _simd_any_mask(at_acc)) != 0
				has_e2 = (e2_m | _simd_any_mask(e2_acc)) != 0
				return
			}
			nl_acc |= simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)
			at_acc |= simd.lanes_eq(chunk, v_at)
			e2_acc |= simd.lanes_eq(chunk, v_e2)
			prev_star = star_m >> _SIMD_LAST_LANE_SHIFT
			i += 16
		}

		has_line_break = _simd_any(nl_acc)
		has_at = _simd_any(at_acc)
		has_e2 = _simd_any(e2_acc)
	}

	for i < n {
		b := raw[i]
		if b == '/' {
			if i > content_start && raw[i - 1] == '*' {
				close_slash = i
				break
			}
		} else if b == '\n' || b == '\r' {
			has_line_break = true
		} else if b == '@' {
			has_at = true
		} else if b == 0xE2 {
			has_e2 = true
		}
		i += 1
	}
	return
}

// Skip a block comment `/* ... */` starting from content position right after `/*`.
// Peels the first 16-byte chunk for short inline comments (`/* @__PURE__ */`, `/* foo */`) with
// zero loop/accumulator overhead and direct `@`-mask legal-tag checking; delegates multi-chunk
// comments to the 32-byte unrolled SIMD loop in `_skip_block_comment_multi`.
@(private, require_results)
_skip_block_comment :: proc "contextless" (l: ^Lexer) -> Token_Kind #no_bounds_check {
	_set_follows_comment(l)
	bytes := l.bytes
	n := len(bytes)
	raw := raw_data(bytes)
	content_start := int(l.pos)

	close_slash := -1
	has_line_break := false
	has_e2 := false
	has_legal_tag := false

	if intrinsics.likely(content_start + 16 <= n) {
		v_star := simd.u8x16('*')
		v_slash := simd.u8x16('/')
		chunk0 := intrinsics.unaligned_load((^simd.u8x16)(raw[content_start:]))
		star_m0 := _simd_mask(simd.lanes_eq(chunk0, v_star))
		slash_m0 := _simd_mask(simd.lanes_eq(chunk0, v_slash))
		end_m0 := (star_m0 << _SIMD_LANE_BITS) & slash_m0

		if end_m0 != 0 {
			bit := intrinsics.count_trailing_zeros(end_m0)
			before := (_Simd_Mask(1) << bit) - 1
			close_slash = content_start + int(bit >> _SIMD_LANE_SHIFT)
			has_line_break = (_simd_mask(simd.lanes_eq(chunk0, simd.u8x16('\n')) | simd.lanes_eq(chunk0, simd.u8x16('\r'))) & before) != 0
			at_m := _simd_mask(simd.lanes_eq(chunk0, simd.u8x16('@'))) & before
			has_e2 = (_simd_mask(simd.lanes_eq(chunk0, simd.u8x16(0xE2))) & before) != 0
			content_end := close_slash - 1
			if intrinsics.unlikely(at_m != 0 && !l.trivia.skip_trivia && content_end - content_start >= 8 && raw[content_start] != '!') {
				has_legal_tag = _scan_legal_tag_mask(raw, content_start, content_end, at_m)
			}
		} else {
			has_at: bool
			close_slash, has_line_break, has_at, has_e2 = _skip_block_comment_multi(raw, content_start, n, true, chunk0, star_m0)
			if intrinsics.unlikely(has_at && close_slash >= 0 && !l.trivia.skip_trivia && raw[content_start] != '!') {
				has_legal_tag = _scan_legal_tag(raw, content_start, close_slash - 1)
			}
		}
	} else {
		has_at: bool
		close_slash, has_line_break, has_at, has_e2 = _skip_block_comment_multi(raw, content_start, n, false, {}, 0)
		if intrinsics.unlikely(has_at && close_slash >= 0 && !l.trivia.skip_trivia && content_start < close_slash - 1 && raw[content_start] != '!') {
			has_legal_tag = _scan_legal_tag(raw, content_start, close_slash - 1)
		}
	}

	content_end := close_slash - 1 if close_slash >= 0 else n
	if intrinsics.unlikely(has_e2 && !has_line_break) {
		has_line_break = _scan_ls_or_ps(raw, content_start, content_end)
	}

	l.pending = transmute(Pending_Flags)(transmute(u16)l.pending | u16(has_line_break))
	kind := Comment_Kind(u8(Comment_Kind.Single_Line_Block) + u8(has_line_break))

	if intrinsics.unlikely(close_slash < 0) {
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
	_set_has_annotations_flag_branchless(l)
	return .Skip
}

// --- Internal RegExp scanner ---

@(private = "file", require_results)
_read_regex :: proc "contextless" (l: ^Lexer) -> (pattern_end: u32, flags: RegExp_Flags) {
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
_read_regex_pattern :: proc "contextless" (l: ^Lexer) -> bool {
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
_read_ascii_ident :: proc "contextless" (l: ^Lexer, $CHECK_KEYWORD: bool) -> Token_Kind {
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
_read_ident_backslash :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_ident_escape_tail(l, l.pos, true, false)
}

// Scan a `#private` identifier (caller already consumed `#`).
@(private, require_results)
_read_private_ident :: proc "contextless" (l: ^Lexer) -> Token_Kind {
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
_read_unicode_char :: proc "contextless" (l: ^Lexer) -> Token_Kind {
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

	if syntax.is_white_space(r) || (r == 0x0085 && l.sf != nil && source.descriptor_is_ts(l.sf.desc)) {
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
_read_ident_unicode_tail :: proc "contextless" (l: ^Lexer, name_start: u32, is_private: bool) -> Token_Kind {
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
_read_ident_unicode_loop :: proc "contextless" (l: ^Lexer, name_start: u32, is_private: bool) -> Token_Kind {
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

@(private = "file", cold, require_results)
_read_ident_escape_tail :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	name_start: u32,
	is_start_in: bool,
	is_private: bool,
) -> Token_Kind {
	context = runtime.default_context()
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

@(private = "file")
_LEGAL_AT_LICENSE_U64 ::
	u64('@') |
	(u64('l') << 8) |
	(u64('i') << 16) |
	(u64('c') << 24) |
	(u64('e') << 32) |
	(u64('n') << 40) |
	(u64('s') << 48) |
	(u64('e') << 56)

@(private = "file")
_LEGAL_PRESERVE_U64 ::
	u64('p') |
	(u64('r') << 8) |
	(u64('e') << 16) |
	(u64('s') << 24) |
	(u64('e') << 32) |
	(u64('r') << 40) |
	(u64('v') << 48) |
	(u64('e') << 56)

// Caller guarantees `raw[p] == '@'` and `p + 8 <= end`.
@(private = "file", require_results)
_is_legal_tag_at :: #force_inline proc "contextless" (
	raw: [^]u8,
	p, end: int,
) -> bool #no_bounds_check {
	when ODIN_ENDIAN == .Little {
		if intrinsics.unaligned_load((^u64)(raw[p:])) == _LEGAL_AT_LICENSE_U64 {
			return true
		}
		if p + 9 <= end && intrinsics.unaligned_load((^u64)(raw[p + 1:])) == _LEGAL_PRESERVE_U64 {
			return true
		}
		return false
	} else {
		if raw[p + 1] == 'l' &&
			raw[p + 2] == 'i' &&
			raw[p + 3] == 'c' &&
			raw[p + 4] == 'e' &&
			raw[p + 5] == 'n' &&
			raw[p + 6] == 's' &&
			raw[p + 7] == 'e' {
			return true
		}
		return p + 9 <= end &&
			raw[p + 1] == 'p' &&
			raw[p + 2] == 'r' &&
			raw[p + 3] == 'e' &&
			raw[p + 4] == 's' &&
			raw[p + 5] == 'e' &&
			raw[p + 6] == 'r' &&
			raw[p + 7] == 'v' &&
			raw[p + 8] == 'e'
	}
}

// Fast SIMD scan for `@license` or `@preserve` inside comment content `[start, end)`.
@(private = "file", cold, require_results)
_scan_legal_tag :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start, end: int,
) -> bool #no_bounds_check {
	limit := end - 7
	if start >= limit {
		return false
	}
	i := start
	v_at := simd.u8x16('@')
	for i + 16 <= end {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		m := _simd_mask(simd.lanes_eq(chunk, v_at))
		for m != 0 {
			bit := intrinsics.count_trailing_zeros(m)
			p := i + int(bit >> _SIMD_LANE_SHIFT)
			if p < limit && _is_legal_tag_at(raw, p, end) {
				return true
			}
			m = _simd_clear_lane(m, bit)
		}
		i += 16
	}
	for i < limit {
		if raw[i] == '@' && _is_legal_tag_at(raw, i, end) {
			return true
		}
		i += 1
	}
	return false
}

// Cold scan for UTF-8 U+2028 (LS) or U+2029 (PS) inside comment content `[start, end)`.
@(private = "file", cold, require_results)
_scan_ls_or_ps :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start, end: int,
) -> bool #no_bounds_check {
	limit := end - 2
	for i := start; i < limit; i += 1 {
		if raw[i] == 0xE2 && raw[i + 1] == 0x80 && (raw[i + 2] == 0xA8 || raw[i + 2] == 0xA9) {
			return true
		}
	}
	return false
}
