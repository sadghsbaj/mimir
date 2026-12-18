#+vet explicit-allocators
package mimir_json

import "core:math"
import "core:strconv"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Exact powers of 10 representable without rounding in IEEE 754 binary64 (10^0..10^22).
@(private = "file", rodata)
POW10_TABLE := [23]f64{
	1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
	1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
	1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
}

// Maximum exact integer significand representable in IEEE 754 binary64 (2^53).
@(private = "file")
MAX_EXACT_MANT :: u64(1) << 53

// Exact integer powers of 10 from 10^0..10^15 (all <= 2^53).
@(private = "file", rodata)
POW10_U64 := [16]u64{
	1,
	10,
	100,
	1_000,
	10_000,
	100_000,
	1_000_000,
	10_000_000,
	100_000_000,
	1_000_000_000,
	10_000_000_000,
	100_000_000_000,
	1_000_000_000_000,
	10_000_000_000_000,
	100_000_000_000_000,
	1_000_000_000_000_000,
}

// Maximum mantissa m such that m * 10^k <= (1 << 53) for k in 0..=15.
@(private = "file", rodata)
MAX_MANT_FOR_POW10 := [16]u64{
	MAX_EXACT_MANT / 1,
	MAX_EXACT_MANT / 10,
	MAX_EXACT_MANT / 100,
	MAX_EXACT_MANT / 1_000,
	MAX_EXACT_MANT / 10_000,
	MAX_EXACT_MANT / 100_000,
	MAX_EXACT_MANT / 1_000_000,
	MAX_EXACT_MANT / 10_000_000,
	MAX_EXACT_MANT / 100_000_000,
	MAX_EXACT_MANT / 1_000_000_000,
	MAX_EXACT_MANT / 10_000_000_000,
	MAX_EXACT_MANT / 100_000_000_000,
	MAX_EXACT_MANT / 1_000_000_000_000,
	MAX_EXACT_MANT / 10_000_000_000_000,
	MAX_EXACT_MANT / 100_000_000_000_000,
	MAX_EXACT_MANT / 1_000_000_000_000_000,
}

// Lookup table mapping ASCII hex digit byte -> 0..15, or 0xFF for non-hex.
@(private = "file", rodata, align = 64)
HEX_LUT := [256]u8{
	0 ..< '0'       = 0xFF,
	'0' = 0,  '1' = 1,  '2' = 2,  '3' = 3,  '4' = 4,
	'5' = 5,  '6' = 6,  '7' = 7,  '8' = 8,  '9' = 9,
	'9' + 1 ..< 'A' = 0xFF,
	'A' = 10, 'B' = 11, 'C' = 12, 'D' = 13, 'E' = 14, 'F' = 15,
	'F' + 1 ..< 'a' = 0xFF,
	'a' = 10, 'b' = 11, 'c' = 12, 'd' = 13, 'e' = 14, 'f' = 15,
	'f' + 1 ..= 255 = 0xFF,
}

@(private)
Lexer :: struct {
	src:                   string,
	bytes:                 []u8,
	pos:                   u32,
	base_offset:           u32,
	source_id:             sp.Source_Id,
	a:                     ^arena.Arena,
	bag:                   ^diag.Diag_Bag,
	comments:              []Comment,
	comments_cap:          u32,
	error_count:           u32,
	max_errors:            u32,
	allow_comments:        bool,
	retain_comments:       bool,
	allow_lone_surrogates: bool,
	has_errors:            bool,
	oom_hit:               bool,
	error_limit_hit:       bool,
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
		src                   = src,
		bytes                 = transmute([]u8)src,
		pos                   = 0,
		base_offset           = base_offset,
		source_id             = source_id,
		a                     = a,
		bag                   = bag,
		max_errors            = max_errs,
		allow_comments        = opts.allow_comments,
		retain_comments       = opts.retain_comments,
		allow_lone_surrogates = opts.allow_lone_surrogates,
	}

	// Skip UTF-8 BOM at byte offset 0 unless disallowed, keeping host-coordinate spans exact.
	if !opts.disallow_bom && len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		l.pos = 3
	}
}

@(private, require_results)
lexer_span :: #force_inline proc "contextless" (l: ^Lexer, start, end: u32) -> sp.Span {
	return sp.from_bounds(l.base_offset + start, l.base_offset + end)
}

@(private, require_results)
lexer_at_eof :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return int(l.pos) >= len(l.bytes)
}

@(private, require_results)
lexer_stopped :: #force_inline proc "contextless" (l: ^Lexer) -> bool {
	return l.oom_hit || l.error_limit_hit
}

@(private, require_results)
lexer_peek :: #force_inline proc "contextless" (l: ^Lexer) -> u8 {
	if int(l.pos) >= len(l.bytes) {
		return 0
	}
	return l.bytes[l.pos]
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
			tag       = "json.oom",
			hint      = "arena exhausted while parsing JSON",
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
				code      = DIAG_M_JSON_ERROR_LIMIT,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "json.error_limit",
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
				code      = DIAG_M_JSON_ERROR_LIMIT,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "json.error_limit",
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

@(private)
lexer_push_comment :: proc(l: ^Lexer, c: Comment) {
	if !l.retain_comments || l.a == nil || l.oom_hit {
		return
	}
	cur_len := u32(len(l.comments))
	if cur_len >= l.comments_cap {
		new_cap: u32 = 16 if l.comments_cap == 0 else l.comments_cap * 2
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
	backing := raw_data(l.comments)
	backing[cur_len] = c
	l.comments = backing[:cur_len + 1]
}

// Skip RFC 8259 whitespace and (when allow_comments is true) JSONC // and /* */ comments.
@(private)
lexer_skip_trivia :: #force_inline proc(l: ^Lexer) #no_bounds_check {
	if int(l.pos) < len(l.bytes) {
		b := l.bytes[l.pos]
		if !JSON_WS_LUT[b] && !(l.allow_comments && b == '/') {
			return
		}
	}
	l.pos = scan_ws_simd(l.bytes, l.pos)
	if l.allow_comments && int(l.pos) + 1 < len(l.bytes) && l.bytes[l.pos] == '/' {
		lexer_skip_comments_loop(l)
	}
}

@(private = "file")
lexer_skip_comments_loop :: proc(l: ^Lexer) #no_bounds_check {
	n := len(l.bytes)
	raw := raw_data(l.bytes)

	for int(l.pos) + 1 < n && raw[l.pos] == '/' {
		next := raw[l.pos + 1]
		if next == '/' {
			start := l.pos
			end := scan_line_comment_simd(l.bytes, start + 2)
			if l.retain_comments {
				lexer_push_comment(l, Comment{
					span         = lexer_span(l, start, end),
					content_span = lexer_span(l, start + 2, end),
					kind         = .Line,
				})
				if l.oom_hit {
					return
				}
			}
			l.pos = scan_ws_simd(l.bytes, end)
		} else if next == '*' {
			start := l.pos
			end, terminated := scan_block_comment_simd(l.bytes, start + 2)
			if !terminated {
				lexer_emit_error(
					l,
					DIAG_M_JSON_UNTERMINATED_COMMENT,
					lexer_span(l, start, end),
					"json.unterminated_comment",
					"'*/'",
					"EOF",
					"unterminated block comment",
				)
				l.pos = end
				return
			}
			if l.retain_comments {
				lexer_push_comment(l, Comment{
					span         = lexer_span(l, start, end),
					content_span = lexer_span(l, start + 2, end - 2),
					kind         = .Block,
				})
				if l.oom_hit {
					return
				}
			}
			l.pos = scan_ws_simd(l.bytes, end)
		} else {
			return
		}
	}
}

// =============================================================================
// Strict UTF-8 Validation (RFC 3629 / RFC 8259)
// =============================================================================

// Validate strict UTF-8 byte sequence (rejects overlongs, UTF-16 surrogates, > U+10FFFF, truncated).
@(private, require_results)
validate_utf8_strict :: proc "contextless" (bytes: []u8) -> (bad_offset: u32, ok: bool) #no_bounds_check {
	n := len(bytes)
	i := 0
	raw := raw_data(bytes)

	for i < n {
		b0 := raw[i]
		if b0 < 0x80 {
			i += 1
			continue
		}
		if b0 >= 0xC2 && b0 <= 0xDF {
			// 2-byte sequence: [C2..DF][80..BF]
			if i + 1 >= n || (raw[i + 1] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 2
			continue
		}
		if b0 == 0xE0 {
			// 3-byte non-overlong: [E0][A0..BF][80..BF]
			if i + 2 >= n || raw[i + 1] < 0xA0 || raw[i + 1] > 0xBF || (raw[i + 2] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 3
			continue
		}
		if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
			// 3-byte general: [E1..EC|EE..EF][80..BF][80..BF]
			if i + 2 >= n || (raw[i + 1] & 0xC0) != 0x80 || (raw[i + 2] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 3
			continue
		}
		if b0 == 0xED {
			// 3-byte pre-surrogate: [ED][80..9F][80..BF] (rejects U+D800..U+DFFF)
			if i + 2 >= n || raw[i + 1] < 0x80 || raw[i + 1] > 0x9F || (raw[i + 2] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 3
			continue
		}
		if b0 == 0xF0 {
			// 4-byte non-overlong: [F0][90..BF][80..BF][80..BF]
			if i + 3 >= n ||
			   raw[i + 1] < 0x90 ||
			   raw[i + 1] > 0xBF ||
			   (raw[i + 2] & 0xC0) != 0x80 ||
			   (raw[i + 3] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 4
			continue
		}
		if b0 >= 0xF1 && b0 <= 0xF3 {
			// 4-byte general: [F1..F3][80..BF][80..BF][80..BF]
			if i + 3 >= n ||
			   (raw[i + 1] & 0xC0) != 0x80 ||
			   (raw[i + 2] & 0xC0) != 0x80 ||
			   (raw[i + 3] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 4
			continue
		}
		if b0 == 0xF4 {
			// 4-byte up to U+10FFFF: [F4][80..8F][80..BF][80..BF]
			if i + 3 >= n ||
			   raw[i + 1] < 0x80 ||
			   raw[i + 1] > 0x8F ||
			   (raw[i + 2] & 0xC0) != 0x80 ||
			   (raw[i + 3] & 0xC0) != 0x80 {
				return u32(i), false
			}
			i += 4
			continue
		}
		return u32(i), false
	}
	return 0, true
}

// =============================================================================
// String Scanning (Zero-Copy ASCII Fast Path + Escaped Arena Slow Path)
// =============================================================================

@(private = "file")
Str_Buf :: struct {
	inline_buf: [512]u8,
	heap_buf:   []u8,
	length:     u32,
	on_heap:    bool,
}

@(private = "file", require_results)
str_buf_reserve :: proc(sb: ^Str_Buf, l: ^Lexer, extra: u32) -> bool {
	need := u64(sb.length) + u64(extra)
	if !sb.on_heap {
		if need <= u64(len(sb.inline_buf)) {
			return true
		}
		new_cap := max(u64(1024), need * 2)
		buf, err := arena.alloc_slice(l.a, u8, int(new_cap))
		if err != nil {
			lexer_emit_oom(l)
			return false
		}
		if sb.length > 0 {
			copy(buf[:sb.length], sb.inline_buf[:sb.length])
		}
		sb.heap_buf = buf
		sb.on_heap = true
		return true
	}
	if need <= u64(len(sb.heap_buf)) {
		return true
	}
	new_cap := max(u64(len(sb.heap_buf)) * 2, need * 2)
	buf, err := arena.alloc_slice(l.a, u8, int(new_cap))
	if err != nil {
		lexer_emit_oom(l)
		return false
	}
	if sb.length > 0 {
		copy(buf[:sb.length], sb.heap_buf[:sb.length])
	}
	sb.heap_buf = buf
	return true
}

@(private = "file", require_results)
str_buf_push_byte :: #force_inline proc(sb: ^Str_Buf, l: ^Lexer, b: u8) -> bool #no_bounds_check {
	if !str_buf_reserve(sb, l, 1) {
		return false
	}
	if !sb.on_heap {
		sb.inline_buf[sb.length] = b
	} else {
		sb.heap_buf[sb.length] = b
	}
	sb.length += 1
	return true
}

@(private = "file", require_results)
str_buf_push_bytes :: proc(sb: ^Str_Buf, l: ^Lexer, data: []u8) -> bool #no_bounds_check {
	if len(data) == 0 {
		return true
	}
	if !str_buf_reserve(sb, l, u32(len(data))) {
		return false
	}
	if !sb.on_heap {
		copy(sb.inline_buf[sb.length:], data)
	} else {
		copy(sb.heap_buf[sb.length:], data)
	}
	sb.length += u32(len(data))
	return true
}

@(private = "file", require_results)
str_buf_push_rune :: proc(sb: ^Str_Buf, l: ^Lexer, r: u32) -> bool #no_bounds_check {
	if r < 0x80 {
		return str_buf_push_byte(sb, l, u8(r))
	}
	if r < 0x800 {
		if !str_buf_reserve(sb, l, 2) {
			return false
		}
		b0 := u8(0xC0 | (r >> 6))
		b1 := u8(0x80 | (r & 0x3F))
		if !sb.on_heap {
			sb.inline_buf[sb.length] = b0
			sb.inline_buf[sb.length + 1] = b1
		} else {
			sb.heap_buf[sb.length] = b0
			sb.heap_buf[sb.length + 1] = b1
		}
		sb.length += 2
		return true
	}
	if r < 0x10000 {
		if !str_buf_reserve(sb, l, 3) {
			return false
		}
		b0 := u8(0xE0 | (r >> 12))
		b1 := u8(0x80 | ((r >> 6) & 0x3F))
		b2 := u8(0x80 | (r & 0x3F))
		if !sb.on_heap {
			sb.inline_buf[sb.length] = b0
			sb.inline_buf[sb.length + 1] = b1
			sb.inline_buf[sb.length + 2] = b2
		} else {
			sb.heap_buf[sb.length] = b0
			sb.heap_buf[sb.length + 1] = b1
			sb.heap_buf[sb.length + 2] = b2
		}
		sb.length += 3
		return true
	}
	if !str_buf_reserve(sb, l, 4) {
		return false
	}
	b0 := u8(0xF0 | (r >> 18))
	b1 := u8(0x80 | ((r >> 12) & 0x3F))
	b2 := u8(0x80 | ((r >> 6) & 0x3F))
	b3 := u8(0x80 | (r & 0x3F))
	if !sb.on_heap {
		sb.inline_buf[sb.length] = b0
		sb.inline_buf[sb.length + 1] = b1
		sb.inline_buf[sb.length + 2] = b2
		sb.inline_buf[sb.length + 3] = b3
	} else {
		sb.heap_buf[sb.length] = b0
		sb.heap_buf[sb.length + 1] = b1
		sb.heap_buf[sb.length + 2] = b2
		sb.heap_buf[sb.length + 3] = b3
	}
	sb.length += 4
	return true
}

@(private = "file", require_results)
parse_hex4 :: #force_inline proc "contextless" (raw: [^]u8, pos: u32) -> (u32, bool) #no_bounds_check {
	d0 := HEX_LUT[raw[pos]]
	d1 := HEX_LUT[raw[pos + 1]]
	d2 := HEX_LUT[raw[pos + 2]]
	d3 := HEX_LUT[raw[pos + 3]]
	if (d0 | d1 | d2 | d3) & 0x80 != 0 {
		return 0, false
	}
	return (u32(d0) << 12) | (u32(d1) << 8) | (u32(d2) << 4) | u32(d3), true
}

// Compute clamped error span end for a malformed \uXXXX escape starting at u_pos (pointing at '\').
// Advances at most 4 bytes past "\u", never crossing a closing '"', next '\', control char, or EOF.
@(private = "file", require_results)
unicode_escape_error_end :: #force_inline proc "contextless" (raw: [^]u8, n: u32, u_pos: u32) -> u32 #no_bounds_check {
	limit := min(u_pos + 6, n)
	end := min(u_pos + 2, n)
	for end < limit {
		c := raw[end]
		if c == '"' || c == '\\' || c < 0x20 {
			break
		}
		end += 1
	}
	return end
}

// Scan a JSON string starting at l.pos (which must point at `"`).
// Fast path: unescaped ASCII strings return a zero-copy slice with zero arena allocation.
@(private, require_results)
lexer_scan_string :: #force_inline proc(l: ^Lexer) -> (str: string, span: sp.Span, escaped: bool, ok: bool) #no_bounds_check {
	start := l.pos
	body_start := start + 1

	stop_pos, stop_kind, has_non_ascii := scan_string_simd(l.bytes, body_start)
	if stop_kind == .Quote {
		l.pos = stop_pos + 1
		span = lexer_span(l, start, l.pos)
		if !has_non_ascii {
			return l.src[body_start:stop_pos], span, false, true
		}
		if bad_off, valid := validate_utf8_strict(l.bytes[body_start:stop_pos]); !valid {
			err_pos := body_start + bad_off
			lexer_emit_error(
				l,
				DIAG_M_JSON_INVALID_UTF8,
				lexer_span(l, err_pos, min(err_pos + 1, stop_pos)),
				"json.invalid_utf8",
				"valid UTF-8 sequence",
				"",
				"invalid UTF-8 byte sequence in string literal",
			)
			return "", span, false, false
		}
		return l.src[body_start:stop_pos], span, false, true
	}

	if stop_kind == .Eof {
		l.pos = stop_pos
		span = lexer_span(l, start, stop_pos)
		lexer_emit_error(
			l,
			DIAG_M_JSON_UNTERMINATED_STRING,
			span,
			"json.unterminated_string",
			"'\"'",
			"EOF",
			"unterminated string literal",
		)
		return "", span, false, false
	}

	return lexer_scan_string_slow(l, start, body_start, stop_pos, stop_kind, has_non_ascii)
}

@(private = "file", require_results)
lexer_scan_string_slow :: proc(
	l: ^Lexer,
	start: u32,
	initial_seg_start: u32,
	initial_stop_pos: u32,
	initial_stop_kind: String_Scan_Stop,
	initial_has_non_ascii: bool,
) -> (
	str: string,
	span: sp.Span,
	escaped: bool,
	ok: bool,
) #no_bounds_check {
	n := u32(len(l.bytes))
	raw := raw_data(l.bytes)
	sb: Str_Buf
	had_error := false
	had_invalid_utf8 := false
	did_escape := false

	seg_start := initial_seg_start
	stop_pos := initial_stop_pos
	stop_kind := initial_stop_kind
	has_non_ascii := initial_has_non_ascii

	for {
		if stop_pos > seg_start {
			if has_non_ascii {
				if bad_off, valid := validate_utf8_strict(l.bytes[seg_start:stop_pos]); !valid {
					had_error = true
					had_invalid_utf8 = true
					err_pos := seg_start + bad_off
					lexer_emit_error(
						l,
						DIAG_M_JSON_INVALID_UTF8,
						lexer_span(l, err_pos, min(err_pos + 1, stop_pos)),
						"json.invalid_utf8",
						"valid UTF-8 sequence",
						"",
						"invalid UTF-8 byte sequence in string literal",
					)
					if lexer_stopped(l) {
						l.pos = stop_pos
						return "", lexer_span(l, start, stop_pos), did_escape, false
					}
				}
			}
			if !had_invalid_utf8 {
				if !str_buf_push_bytes(&sb, l, l.bytes[seg_start:stop_pos]) {
					l.pos = stop_pos
					return "", lexer_span(l, start, stop_pos), did_escape, false
				}
			}
		}

		switch stop_kind {
		case .Quote:
			l.pos = stop_pos + 1
			span = lexer_span(l, start, l.pos)
			if had_invalid_utf8 || sb.length == 0 {
				return "", span, did_escape, !had_error
			}
			if !sb.on_heap {
				dst, err := arena.alloc_slice_clone_fast(l.a, sb.inline_buf[:sb.length])
				if err != nil {
					lexer_emit_oom(l)
					return "", span, did_escape, false
				}
				return string(dst), span, did_escape, !had_error
			}
			return string(sb.heap_buf[:sb.length]), span, did_escape, !had_error

		case .Eof:
			l.pos = stop_pos
			span = lexer_span(l, start, stop_pos)
			lexer_emit_error(
				l,
				DIAG_M_JSON_UNTERMINATED_STRING,
				span,
				"json.unterminated_string",
				"'\"'",
				"EOF",
				"unterminated string literal",
			)
			return "", span, did_escape, false

		case .Control:
			had_error = true
			lexer_emit_error(
				l,
				DIAG_M_JSON_INVALID_CONTROL_CHAR,
				lexer_span(l, stop_pos, stop_pos + 1),
				"json.invalid_control_char",
				"escaped character",
				"",
				"unescaped control character (U+0000..U+001F) in string literal",
			)
			if lexer_stopped(l) {
				l.pos = stop_pos + 1
				return "", lexer_span(l, start, l.pos), did_escape, false
			}
			seg_start = stop_pos + 1

		case .Backslash:
			did_escape = true
			bs_pos := stop_pos
			if bs_pos + 1 >= n {
				l.pos = n
				span = lexer_span(l, start, n)
				lexer_emit_error(
					l,
					DIAG_M_JSON_UNTERMINATED_STRING,
					span,
					"json.unterminated_string",
					"escape sequence",
					"EOF",
					"unterminated escape sequence at end of string",
				)
				return "", span, did_escape, false
			}

			esc := raw[bs_pos + 1]
			switch esc {
			case '"':
				if !str_buf_push_byte(&sb, l, '"') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case '\\':
				if !str_buf_push_byte(&sb, l, '\\') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case '/':
				if !str_buf_push_byte(&sb, l, '/') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 'b':
				if !str_buf_push_byte(&sb, l, '\b') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 'f':
				if !str_buf_push_byte(&sb, l, '\f') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 'n':
				if !str_buf_push_byte(&sb, l, '\n') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 'r':
				if !str_buf_push_byte(&sb, l, '\r') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 't':
				if !str_buf_push_byte(&sb, l, '\t') {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			case 'u':
				if bs_pos + 6 > n {
					had_error = true
					err_end := unicode_escape_error_end(raw, n, bs_pos)
					lexer_emit_error(
						l,
						DIAG_M_JSON_INVALID_UNICODE_ESCAPE,
						lexer_span(l, bs_pos, err_end),
						"json.invalid_unicode_escape",
						"4 hex digits",
						"",
						"incomplete \\uXXXX unicode escape",
					)
					if lexer_stopped(l) {
						l.pos = err_end
						return "", lexer_span(l, start, err_end), did_escape, false
					}
					seg_start = bs_pos + 2
				} else if cu, hex_ok := parse_hex4(raw, bs_pos + 2); !hex_ok {
					had_error = true
					err_end := unicode_escape_error_end(raw, n, bs_pos)
					lexer_emit_error(
						l,
						DIAG_M_JSON_INVALID_UNICODE_ESCAPE,
						lexer_span(l, bs_pos, err_end),
						"json.invalid_unicode_escape",
						"4 hex digits",
						"",
						"invalid hex digit in \\uXXXX unicode escape",
					)
					if lexer_stopped(l) {
						l.pos = bs_pos + 2
						return "", lexer_span(l, start, l.pos), did_escape, false
					}
					seg_start = bs_pos + 2
				} else {
					cur := bs_pos + 6
					if cu >= 0xD800 && cu <= 0xDBFF {
						// High surrogate: look ahead for low surrogate `\uDC00..=\uDFFF`.
						if cur + 2 <= n && raw[cur] == '\\' && raw[cur + 1] == 'u' {
							if cur + 6 > n {
								had_error = true
								err_end := unicode_escape_error_end(raw, n, cur)
								lexer_emit_error(
									l,
									DIAG_M_JSON_INVALID_UNICODE_ESCAPE,
									lexer_span(l, cur, err_end),
									"json.invalid_unicode_escape",
									"4 hex digits",
									"",
									"incomplete \\uXXXX trailing surrogate escape",
								)
								if lexer_stopped(l) {
									l.pos = err_end
									return "", lexer_span(l, start, err_end), did_escape, false
								}
								seg_start = cur + 2
							} else if cu2, hex2_ok := parse_hex4(raw, cur + 2); !hex2_ok {
								had_error = true
								err_end := unicode_escape_error_end(raw, n, cur)
								lexer_emit_error(
									l,
									DIAG_M_JSON_INVALID_UNICODE_ESCAPE,
									lexer_span(l, cur, err_end),
									"json.invalid_unicode_escape",
									"4 hex digits",
									"",
									"invalid hex digit in trailing \\uXXXX surrogate escape",
								)
								if lexer_stopped(l) {
									l.pos = cur + 2
									return "", lexer_span(l, start, l.pos), did_escape, false
								}
								seg_start = cur + 2
							} else if cu2 >= 0xDC00 && cu2 <= 0xDFFF {
								cp := 0x10000 + ((cu - 0xD800) << 10) + (cu2 - 0xDC00)
								if !str_buf_push_rune(&sb, l, cp) {
									l.pos = cur + 6
									return "", lexer_span(l, start, l.pos), did_escape, false
								}
								seg_start = cur + 6
							} else {
								// Lone high surrogate followed by a valid non-low \uYYYY; leave \uYYYY for next iteration.
								if !l.allow_lone_surrogates {
									had_error = true
									lexer_emit_error(
										l,
										DIAG_M_JSON_LONE_SURROGATE,
										lexer_span(l, bs_pos, cur),
										"json.lone_surrogate",
										"low surrogate (\\uDC00..\\uDFFF)",
										"",
										"unpaired high UTF-16 surrogate escape",
									)
									if lexer_stopped(l) {
										l.pos = cur
										return "", lexer_span(l, start, cur), did_escape, false
									}
								} else if !str_buf_push_rune(&sb, l, 0xFFFD) {
									l.pos = cur
									return "", lexer_span(l, start, cur), did_escape, false
								}
								seg_start = cur
							}
						} else {
							if !l.allow_lone_surrogates {
								had_error = true
								lexer_emit_error(
									l,
									DIAG_M_JSON_LONE_SURROGATE,
									lexer_span(l, bs_pos, cur),
									"json.lone_surrogate",
									"low surrogate (\\uDC00..\\uDFFF)",
									"",
									"unpaired high UTF-16 surrogate escape",
								)
								if lexer_stopped(l) {
									l.pos = cur
									return "", lexer_span(l, start, cur), did_escape, false
								}
							} else if !str_buf_push_rune(&sb, l, 0xFFFD) {
								l.pos = cur
								return "", lexer_span(l, start, cur), did_escape, false
							}
							seg_start = cur
						}
					} else if cu >= 0xDC00 && cu <= 0xDFFF {
						if !l.allow_lone_surrogates {
							had_error = true
							lexer_emit_error(
								l,
								DIAG_M_JSON_LONE_SURROGATE,
								lexer_span(l, bs_pos, cur),
								"json.lone_surrogate",
								"valid Unicode scalar",
								"",
								"unpaired low UTF-16 surrogate escape",
							)
							if lexer_stopped(l) {
								l.pos = cur
								return "", lexer_span(l, start, cur), did_escape, false
							}
						} else if !str_buf_push_rune(&sb, l, 0xFFFD) {
							l.pos = cur
							return "", lexer_span(l, start, cur), did_escape, false
						}
						seg_start = cur
					} else {
						if !str_buf_push_rune(&sb, l, cu) {
							l.pos = cur
							return "", lexer_span(l, start, cur), did_escape, false
						}
						seg_start = cur
					}
				}

			case:
				had_error = true
				lexer_emit_error(
					l,
					DIAG_M_JSON_INVALID_ESCAPE,
					lexer_span(l, bs_pos, bs_pos + 2),
					"json.invalid_escape",
					"valid JSON escape (\", \\, /, b, f, n, r, t, u)",
					"",
					"invalid escape sequence in string literal",
				)
				if lexer_stopped(l) {
					l.pos = bs_pos + 2
					return "", lexer_span(l, start, l.pos), did_escape, false
				}
				seg_start = bs_pos + 2
			}
		}

		stop_pos, stop_kind, has_non_ascii = scan_string_simd(l.bytes, seg_start)
	}
}

// =============================================================================
// Inline Fast RFC 8259 Number Scanner (i64 fast + Clinger f64 + strconv fallback)
// =============================================================================

@(private, require_results)
lexer_scan_number :: proc(l: ^Lexer) -> (val: Value, ok: bool) #no_bounds_check {
	start := l.pos
	n := len(l.bytes)
	i := int(start)
	raw := raw_data(l.bytes)

	neg := false
	if raw[i] == '-' {
		neg = true
		i += 1
	}

	if i >= n {
		l.pos = u32(i)
		lexer_emit_error(
			l,
			DIAG_M_JSON_INVALID_NUMBER,
			lexer_span(l, start, l.pos),
			"json.invalid_number",
			"digit",
			"EOF",
			"expected digit after '-'",
		)
		return {}, false
	}

	sig: u64 = 0
	sig_digits: u32 = 0
	int_overflow := false
	is_zero_int := false

	first := raw[i]
	if first == '0' {
		is_zero_int = true
		i += 1
		if i < n && raw[i] >= '0' && raw[i] <= '9' {
			// Leading zero followed by digit (e.g. 01, -01): consume remaining digits & fail.
			for i < n && raw[i] >= '0' && raw[i] <= '9' {
				i += 1
			}
			l.pos = u32(i)
			lexer_emit_error(
				l,
				DIAG_M_JSON_INVALID_NUMBER,
				lexer_span(l, start, l.pos),
				"json.leading_zero",
				"fraction, exponent, or delimiter",
				"",
				"leading zeros are not allowed in JSON numbers",
			)
			return {}, false
		}
	} else if first >= '1' && first <= '9' {
		for i < n {
			c := raw[i]
			if c < '0' || c > '9' {
				break
			}
			d := u64(c - '0')
			if sig_digits < 18 {
				sig = sig * 10 + d
				sig_digits += 1
			} else if sig_digits == 18 {
				max_last: u64 = 8 if neg else 7
				if sig < 922337203685477580 || (sig == 922337203685477580 && d <= max_last) {
					sig = sig * 10 + d
				} else {
					int_overflow = true
				}
				sig_digits += 1
			} else {
				int_overflow = true
				sig_digits += 1
			}
			i += 1
		}
	} else {
		l.pos = u32(i)
		lexer_emit_error(
			l,
			DIAG_M_JSON_INVALID_NUMBER,
			lexer_span(l, start, max(l.pos, start + 1)),
			"json.invalid_number",
			"digit",
			"",
			"invalid number literal",
		)
		return {}, false
	}

	// Fast pure-integer path: neither '.' nor 'e'/'E' follows.
	if i >= n || (raw[i] != '.' && raw[i] != 'e' && raw[i] != 'E') {
		l.pos = u32(i)
		span := lexer_span(l, start, l.pos)
		if !int_overflow {
			if neg {
				if is_zero_int {
					v := Value{
						span  = span,
						kind  = .Float,
						flags = {.Negative_Zero},
					}
					v.payload.float_val = -0.0
					return v, true
				}
				v := Value{
					span = span,
					kind = .Int,
				}
				v.payload.int_val = i64(0 - sig)
				return v, true
			}
			v := Value{
				span = span,
				kind = .Int,
			}
			v.payload.int_val = i64(sig)
			return v, true
		}

		// Integer outside i64 range -> fall back to f64 (IEEE 754).
		return lexer_finish_float_fallback(l, start, l.pos, neg)
	}

	// Float path: optional fraction and/or exponent.
	mant := sig
	exp10: i64 = 0
	can_fast_f64 := !int_overflow && mant <= MAX_EXACT_MANT

	if i < n && raw[i] == '.' {
		i += 1
		if i >= n || raw[i] - '0' > 9 {
			l.pos = u32(i)
			lexer_emit_error(
				l,
				DIAG_M_JSON_INVALID_NUMBER,
				lexer_span(l, start, l.pos),
				"json.invalid_fraction",
				"digit",
				"",
				"expected at least one digit after decimal point",
			)
			return {}, false
		}
		for i < n {
			d8 := raw[i] - '0'
			if d8 > 9 {
				break
			}
			if mant < MAX_EXACT_MANT / 10 {
				mant = mant * 10 + u64(d8)
				exp10 -= 1
			} else if can_fast_f64 {
				d := u64(d8)
				if mant == MAX_EXACT_MANT / 10 && d <= MAX_EXACT_MANT % 10 {
					mant = mant * 10 + d
					exp10 -= 1
				} else if d != 0 {
					can_fast_f64 = false
				}
			}
			i += 1
		}
	}

	exp_neg := false
	parsed_exp: i32 = 0
	if i < n && (raw[i] == 'e' || raw[i] == 'E') {
		i += 1
		if i < n && (raw[i] == '+' || raw[i] == '-') {
			exp_neg = raw[i] == '-'
			i += 1
		}
		if i >= n || raw[i] - '0' > 9 {
			l.pos = u32(i)
			lexer_emit_error(
				l,
				DIAG_M_JSON_INVALID_NUMBER,
				lexer_span(l, start, l.pos),
				"json.invalid_exponent",
				"digit",
				"",
				"expected at least one digit in exponent",
			)
			return {}, false
		}
		for i < n {
			d8 := raw[i] - '0'
			if d8 > 9 {
				break
			}
			if parsed_exp < 100000 {
				parsed_exp = parsed_exp * 10 + i32(d8)
			}
			i += 1
		}
		if exp_neg {
			exp10 -= i64(parsed_exp)
		} else {
			exp10 += i64(parsed_exp)
		}
	}

	l.pos = u32(i)
	span := lexer_span(l, start, l.pos)

	// Exact zero (e.g. 0.0, -0.0, 0e+9999).
	if mant == 0 {
		v := Value{
			span  = span,
			kind  = .Float,
			flags = {.Negative_Zero} if neg else {},
		}
		v.payload.float_val = -0.0 if neg else 0.0
		return v, true
	}

	// Clinger exact IEEE 754 fast path:
	// mant <= 2^53 and -22 <= exp10 <= 22, plus exact disguised fast path for 23 <= exp10 <= 37
	// whenever mant * 10^(exp10 - 22) <= 2^53.
	if can_fast_f64 {
		if exp10 >= -22 && exp10 <= 22 {
			f := f64(mant)
			if exp10 > 0 {
				f *= POW10_TABLE[exp10]
			} else if exp10 < 0 {
				f /= POW10_TABLE[-exp10]
			}
			if neg {
				f = -f
			}
			v := Value{
				span  = span,
				kind  = .Float,
				flags = {.Negative_Zero} if (neg && f == 0.0) else {},
			}
			v.payload.float_val = f
			return v, true
		}
		if exp10 > 22 && exp10 <= 37 {
			extra := exp10 - 22
			if mant <= MAX_MANT_FOR_POW10[extra] {
				f := f64(mant * POW10_U64[extra]) * POW10_TABLE[22]
				if neg {
					f = -f
				}
				v := Value{
					span  = span,
					kind  = .Float,
					flags = {},
				}
				v.payload.float_val = f
				return v, true
			}
		}
	}

	// Fast guard for astronomically huge exponents (avoids scanning 100+ digit exponents in strconv).
	if parsed_exp >= 10000 && int(l.pos - start) < 4000 {
		if !exp_neg {
			lexer_emit_error(
				l,
				DIAG_M_JSON_NUMBER_OVERFLOW,
				span,
				"json.number_overflow",
				"finite IEEE 754 number",
				"",
				"number literal overflows IEEE 754 float64",
			)
			return {}, false
		}
		// Extreme negative exponent -> exact underflow to ±0.0.
		v := Value{
			span  = span,
			kind  = .Float,
			flags = {.Negative_Zero} if neg else {},
		}
		v.payload.float_val = -0.0 if neg else 0.0
		return v, true
	}

	return lexer_finish_float_fallback(l, start, l.pos, neg)
}

@(private = "file", require_results)
lexer_finish_float_fallback :: proc(
	l: ^Lexer,
	start: u32,
	end: u32,
	neg: bool,
) -> (
	val: Value,
	ok: bool,
) {
	span := lexer_span(l, start, end)
	num_str := l.src[start:end]
	f, parsed_ok := strconv.parse_f64(num_str)
	if math.is_inf(f, 0) || math.is_nan(f) || (!parsed_ok && f != 0.0) {
		lexer_emit_error(
			l,
			DIAG_M_JSON_NUMBER_OVERFLOW,
			span,
			"json.number_overflow",
			"finite IEEE 754 number",
			"",
			"number literal overflows IEEE 754 float64",
		)
		return {}, false
	}
	if neg && f == 0.0 {
		f = -0.0
	}
	v := Value{
		span  = span,
		kind  = .Float,
		flags = {.Negative_Zero} if (neg && f == 0.0) else {},
	}
	v.payload.float_val = f
	return v, true
}
