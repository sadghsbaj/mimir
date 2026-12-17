#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "core:mem"
import "core:simd"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:str"
import "mimir:syntax"

// Decoded cooked value of a template literal token.
// When valid == false, the template contains an invalid escape (allowed only in tagged templates).
Template_Cooked :: struct {
	value:              str.JS_String,
	valid:              bool,
	has_lone_surrogate: bool,
}

// --- Public template & string API ---

// Re-tokenize a closing `}` token as Template_Middle (`}...${`) or Template_Tail (`}...``).
@(require_results)
next_template_substitution_tail :: proc(l: ^Lexer) -> Token {
	l.token_start = l.pos - 1
	kind := _read_template_literal(l, .Template_Middle, .Template_Tail)
	return _finish_next_retokenized(l, kind)
}

// Return the decoded canonical WTF-8 value of a string literal token.
// Zero-copy when unescaped; looks up decoded value when .Escaped is set.
@(require_results)
token_string_value :: proc(l: ^Lexer, tok: Token) -> str.JS_String {
	if .Escaped in tok.flags {
		if v, ok := l.escaped_strings[tok.start]; ok {
			return v
		}
		return str.JS_String("")
	}
	if l == nil || tok.start < l.base_offset || tok.end < tok.start {
		return str.JS_String("")
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	if local_end < local_start + 2 || uint(local_end) > uint(len(l.bytes)) {
		return str.JS_String("")
	}
	return str.JS_String(string(l.bytes[local_start + 1:local_end - 1]))
}

// Return the decoded cooked value of a template token (No_Sub_Template, Template_Head, Middle, Tail).
@(require_results)
token_template_cooked :: proc(l: ^Lexer, tok: Token) -> Template_Cooked {
	if .Escaped in tok.flags {
		if v, ok := l.escaped_templates[tok.start]; ok {
			return v
		}
		return Template_Cooked{value = str.JS_String(""), valid = false}
	}
	inner := _template_inner_raw(l, tok)
	return Template_Cooked{
		value              = str.JS_String(inner),
		valid              = true,
		has_lone_surrogate = false,
	}
}

// Return the ECMAScript raw template value (with CRLF and lone CR normalized to LF).
// Returns (raw, owned=false, .None) zero-copy when no '\r' is present; otherwise allocates on allocator.
@(require_results)
token_template_raw :: proc(
	l: ^Lexer,
	tok: Token,
	allocator: mem.Allocator,
) -> (
	raw: string,
	owned: bool,
	err: mem.Allocator_Error,
) {
	inner := _template_inner_raw(l, tok)
	bytes := transmute([]u8)inner
	first_cr := _find_byte_simd(bytes, '\r')
	if first_cr < 0 {
		return inner, false, .None
	}

	buf, alloc_err := non_zero_make([]u8, len(bytes), allocator)
	if alloc_err != .None {
		return "", false, alloc_err
	}

	copy(buf[:first_cr], bytes[:first_cr])
	w := first_cr
	i := first_cr
	n := len(bytes)
	for i < n {
		b := bytes[i]
		if b == '\r' {
			buf[w] = '\n'
			w += 1
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
		} else {
			buf[w] = b
			w += 1
			i += 1
		}
	}
	if w == len(buf) {
		return string(buf), true, .None
	}
	// Trim exact length so delete(raw, allocator) matches the allocated size cleanly under tracking allocators.
	exact, exact_err := non_zero_make([]u8, w, allocator)
	if exact_err != .None {
		delete(buf, allocator)
		return "", false, exact_err
	}
	copy(exact, buf[:w])
	delete(buf, allocator)
	return string(exact), true, .None
}

// --- Internal string & template scanners ---

// Read a single- or double-quoted string literal (l.pos is on the opening quote).
@(private, require_results)
_read_string_literal :: #force_inline proc(l: ^Lexer, $QUOTE: u8) -> Token_Kind {
	l.pos += 1
	content_start := l.pos

	hit_pos, hit_byte, found := _scan_string_plain(l.bytes, l.pos, QUOTE)
	if intrinsics.unlikely(!found) {
		l.pos = u32(len(l.bytes))
		_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
		return .Undetermined
	}

	if intrinsics.likely(hit_byte == QUOTE) {
		l.pos = hit_pos + 1
		return .Str
	}

	if hit_byte == '\r' || hit_byte == '\n' {
		l.pos = hit_pos + 1
		_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
		return .Undetermined
	}

	// Escape sequence encountered (`\`).
	l.pos = hit_pos
	return _read_string_escaped(l, content_start, QUOTE)
}

@(private = "file", rodata, align = 64)
STRING_STOP_DQUOTE_LUT := [256]bool{
	'"'  = true,
	'\\' = true,
	'\r' = true,
	'\n' = true,
}

@(private = "file", rodata, align = 64)
STRING_STOP_SQUOTE_LUT := [256]bool{
	'\'' = true,
	'\\' = true,
	'\r' = true,
	'\n' = true,
}

@(private = "file", require_results)
_scan_string_plain :: #force_inline proc "contextless" (
	bytes: []u8,
	start: u32,
	$QUOTE: u8,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		// Peel first 4 scalar bytes before NEON to avoid SIMD setup on short strings.
		peel_end := i + 4
		for i < peel_end {
			b := raw[i]
			when QUOTE == '"' {
				if STRING_STOP_DQUOTE_LUT[b] {
					return u32(i), b, true
				}
			} else when QUOTE == '\'' {
				if STRING_STOP_SQUOTE_LUT[b] {
					return u32(i), b, true
				}
			} else {
				if b == QUOTE || b == '\\' || b == '\r' || b == '\n' {
					return u32(i), b, true
				}
			}
			i += 1
		}
		if i + 16 <= n {
			v_quote := simd.u8x16(QUOTE)
			v_bs := simd.u8x16('\\')
			v_cr := simd.u8x16('\r')
			v_lf := simd.u8x16('\n')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_quote) |
					simd.lanes_eq(chunk, v_bs) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf)
				mask := transmute(u16)simd.extract_msbs(eq)
				if mask != 0 {
					bit := int(intrinsics.count_trailing_zeros(mask))
					p := i + bit
					return u32(p), raw[p], true
				}
				i += 16
			}
		}
	}

	for i < n {
		b := raw[i]
		when QUOTE == '"' {
			if STRING_STOP_DQUOTE_LUT[b] {
				return u32(i), b, true
			}
		} else when QUOTE == '\'' {
			if STRING_STOP_SQUOTE_LUT[b] {
				return u32(i), b, true
			}
		} else {
			if b == QUOTE || b == '\\' || b == '\r' || b == '\n' {
				return u32(i), b, true
			}
		}
		i += 1
	}
	return u32(n), 0, false
}

@(private = "file", require_results)
_read_string_escaped :: #force_no_inline proc(l: ^Lexer, content_start: u32, $QUOTE: u8) -> Token_Kind {
	// Single-escape fast path for literals like `"\""`, `"\'"`, `"\\"`, `"\n"`, `"\t"`, `"\0"`.
	if l.pos == content_start && l.pos + 2 < u32(len(l.bytes)) && l.bytes[l.pos + 2] == QUOTE {
		esc := l.bytes[l.pos + 1]
		switch esc {
		case '\'', '"', '\\':
			s := string(l.bytes[l.pos + 1:l.pos + 2])
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String(s), false)
			return .Str
		case 'b':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\b"), false)
			return .Str
		case 'f':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\f"), false)
			return .Str
		case 'n':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\n"), false)
			return .Str
		case 'r':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\r"), false)
			return .Str
		case 't':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\t"), false)
			return .Str
		case 'v':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\v"), false)
			return .Str
		case '0':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\x00"), false)
			return .Str
		}
	}

	sb, sb_err := _ensure_str_builder(l)
	if sb_err != .None {
		l.pos = u32(len(l.bytes))
		return .Undetermined
	}
	str.js_builder_reset(sb)

	if l.pos > content_start {
		_ = str.js_builder_push_str(sb, string(l.bytes[content_start:l.pos]))
	}

	for {
		// Consume '\' and decode escape sequence.
		esc_start := l.pos
		l.pos += 1
		valid := true
		unterminated := false
		_decode_string_escape(l, sb, false, &valid, &unterminated)
		if unterminated {
			_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
			return .Undetermined
		}
		if !valid {
			_emit_error(l, diag.DIAG_L_INVALID_ESCAPE, "invalid_escape_sequence", esc_start, l.pos)
		}

		chunk_start := l.pos
		hit_pos, hit_byte, found := _scan_string_plain(l.bytes, l.pos, QUOTE)
		if !found {
			l.pos = u32(len(l.bytes))
			_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
			return .Undetermined
		}

		if hit_pos > chunk_start {
			_ = str.js_builder_push_str(sb, string(l.bytes[chunk_start:hit_pos]))
		}

		if hit_byte == QUOTE {
			l.pos = hit_pos + 1
			decoded, _, clone_err := str.js_builder_finish_clone(sb, l.allocator)
			if clone_err == .None {
				_save_escaped_js_string(l, decoded, len(decoded) > 0)
			}
			return .Str
		}

		if hit_byte == '\\' {
			l.pos = hit_pos
			continue
		}

		// Line break inside string literal.
		l.pos = hit_pos + 1
		_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
		return .Undetermined
	}
}

// Read template literal after opening `` ` `` or `}`.
@(private, require_results)
_read_template_literal :: proc(l: ^Lexer, substitute, tail: Token_Kind) -> Token_Kind {
	content_start := l.pos

	for {
		hit_pos, hit_byte, found := _scan_template_special(l.bytes, l.pos)
		if !found {
			l.pos = u32(len(l.bytes))
			_emit_error(l, diag.DIAG_L_UNTERMINATED_TEMPLATE, "unterminated_template", l.token_start, l.pos)
			return .Undetermined
		}

		switch hit_byte {
		case '`':
			l.pos = hit_pos + 1
			return tail
		case '$':
			if hit_pos + 1 < u32(len(l.bytes)) && l.bytes[hit_pos + 1] == '{' {
				l.pos = hit_pos + 2
				if intrinsics.unlikely(.R_Curly in l.opts.host_stops) {
					l.host_brace_depth += 1
				}
				return substitute
			}
			l.pos = hit_pos + 1
		case '\r', '\\':
			return _read_template_escaped(l, content_start, hit_pos, hit_byte, substitute, tail)
		}
	}
}

@(private = "file", require_results)
_scan_template_special :: #force_inline proc "contextless" (
	bytes: []u8,
	start: u32,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_dollar := simd.u8x16('$')
		v_tick := simd.u8x16('`')
		v_cr := simd.u8x16('\r')
		v_bs := simd.u8x16('\\')
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			eq :=
				simd.lanes_eq(chunk, v_dollar) |
				simd.lanes_eq(chunk, v_tick) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_bs)
			mask := transmute(u16)simd.extract_msbs(eq)
			if mask != 0 {
				bit := int(intrinsics.count_trailing_zeros(mask))
				p := i + bit
				return u32(p), raw[p], true
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '$' || b == '`' || b == '\r' || b == '\\' {
			return u32(i), b, true
		}
		i += 1
	}
	return u32(n), 0, false
}

@(private = "file", require_results)
_read_template_escaped :: proc(
	l: ^Lexer,
	content_start: u32,
	first_hit_pos: u32,
	first_hit_byte: u8,
	substitute, tail: Token_Kind,
) -> Token_Kind {
	sb, sb_err := _ensure_str_builder(l)
	if sb_err != .None {
		l.pos = u32(len(l.bytes))
		return .Undetermined
	}
	str.js_builder_reset(sb)

	if first_hit_pos > content_start {
		_ = str.js_builder_push_str(sb, string(l.bytes[content_start:first_hit_pos]))
	}

	valid := true
	hit_pos := first_hit_pos
	hit_byte := first_hit_byte

	for {
		switch hit_byte {
		case '\r':
			l.pos = hit_pos + 1
			if l.pos < u32(len(l.bytes)) && l.bytes[l.pos] == '\n' {
				l.pos += 1
			}
			_ = str.js_builder_push_byte(sb, '\n')
		case '\\':
			l.pos = hit_pos + 1
			unterminated := false
			_decode_string_escape(l, sb, true, &valid, &unterminated)
			if unterminated {
				_emit_error(l, diag.DIAG_L_UNTERMINATED_TEMPLATE, "unterminated_template", l.token_start, l.pos)
				return .Undetermined
			}
		case '`':
			l.pos = hit_pos + 1
			return _finish_escaped_template(l, sb, valid, tail)
		case '$':
			if hit_pos + 1 < u32(len(l.bytes)) && l.bytes[hit_pos + 1] == '{' {
				l.pos = hit_pos + 2
				if intrinsics.unlikely(.R_Curly in l.opts.host_stops) {
					l.host_brace_depth += 1
				}
				return _finish_escaped_template(l, sb, valid, substitute)
			}
			_ = str.js_builder_push_byte(sb, '$')
			l.pos = hit_pos + 1
		}

		chunk_start := l.pos
		next_pos, next_byte, found := _scan_template_special(l.bytes, l.pos)
		if !found {
			l.pos = u32(len(l.bytes))
			_emit_error(l, diag.DIAG_L_UNTERMINATED_TEMPLATE, "unterminated_template", l.token_start, l.pos)
			return .Undetermined
		}
		if next_pos > chunk_start {
			_ = str.js_builder_push_str(sb, string(l.bytes[chunk_start:next_pos]))
		}
		hit_pos = next_pos
		hit_byte = next_byte
	}
}

@(private = "file", require_results)
_finish_escaped_template :: proc(
	l: ^Lexer,
	sb: ^str.JS_String_Builder,
	valid: bool,
	kind: Token_Kind,
) -> Token_Kind {
	if !valid {
		_save_escaped_template(l, Template_Cooked{value = str.JS_String(""), valid = false}, false)
		return kind
	}
	decoded, has_lone, clone_err := str.js_builder_finish_clone(sb, l.allocator)
	if clone_err == .None {
		_save_escaped_template(
			l,
			Template_Cooked{
				value              = decoded,
				valid              = true,
				has_lone_surrogate = has_lone,
			},
			len(decoded) > 0,
		)
	}
	return kind
}

// Decode a string or template escape sequence after `\` has been consumed.
@(private = "file")
_decode_string_escape :: proc(
	l: ^Lexer,
	sb: ^str.JS_String_Builder,
	in_template: bool,
	valid: ^bool,
	unterminated: ^bool,
) {
	if l.pos >= u32(len(l.bytes)) {
		unterminated^ = true
		return
	}

	b := l.bytes[l.pos]
	if b < 0x80 {
		l.pos += 1
		switch b {
		case '\n':
			// Line continuation.
			return
		case '\r':
			// Line continuation (\r or \r\n).
			if l.pos < u32(len(l.bytes)) && l.bytes[l.pos] == '\n' {
				l.pos += 1
			}
			return
		case '\'', '"', '\\':
			_ = str.js_builder_push_byte(sb, b)
		case 'b':
			_ = str.js_builder_push_byte(sb, '\b')
		case 'f':
			_ = str.js_builder_push_byte(sb, '\f')
		case 'n':
			_ = str.js_builder_push_byte(sb, '\n')
		case 'r':
			_ = str.js_builder_push_byte(sb, '\r')
		case 't':
			_ = str.js_builder_push_byte(sb, '\t')
		case 'v':
			_ = str.js_builder_push_byte(sb, '\v')
		case 'x':
			d1, ok1 := _read_hex_digit(l)
			if !ok1 {
				valid^ = false
				return
			}
			d2, ok2 := _read_hex_digit(l)
			if !ok2 {
				valid^ = false
				return
			}
			_ = str.js_builder_push_code_unit(sb, u16((d1 << 4) | d2))
		case 'u':
			_decode_string_unicode_escape(l, sb, valid)
		case '0':
			next, has_next := _peek_byte(l)
			if !has_next || next < '0' || next > '9' {
				_ = str.js_builder_push_byte(sb, 0)
				return
			}
			if in_template {
				l.pos += 1
				valid^ = false
				return
			}
			// Legacy octal escape starting with 0 followed by decimal digit.
			val: u16 = 0
			if next >= '0' && next <= '7' {
				l.pos += 1
				val = u16(next - '0')
				if n2, ok2 := _peek_byte(l); ok2 && n2 >= '0' && n2 <= '7' {
					l.pos += 1
					val = val * 8 + u16(n2 - '0')
				}
			}
			_ = str.js_builder_push_code_unit(sb, val)
		case '1' ..= '7':
			if in_template {
				valid^ = false
				return
			}
			first_digit := b - '0'
			val := u16(first_digit)
			if n1, ok1 := _peek_byte(l); ok1 && n1 >= '0' && n1 <= '7' {
				l.pos += 1
				val = val * 8 + u16(n1 - '0')
				if first_digit < 4 {
					if n2, ok2 := _peek_byte(l); ok2 && n2 >= '0' && n2 <= '7' {
						l.pos += 1
						val = val * 8 + u16(n2 - '0')
					}
				}
			}
			_ = str.js_builder_push_code_unit(sb, val)
		case '8', '9':
			if in_template {
				valid^ = false
				return
			}
			_ = str.js_builder_push_byte(sb, b)
		case:
			_ = str.js_builder_push_byte(sb, b)
		}
		return
	}

	// Non-ASCII character after `\`.
	r, w := utf8.decode_rune(l.bytes[l.pos:])
	l.pos += u32(w)
	if r == syntax.CHAR_LS || r == syntax.CHAR_PS {
		// Line continuation.
		return
	}
	_ = str.js_builder_push_rune(sb, r)
}

@(private = "file")
_decode_string_unicode_escape :: proc(l: ^Lexer, sb: ^str.JS_String_Builder, valid: ^bool) {
	if _next_byte_eq(l, '{') {
		cp, ok := _read_braced_code_point(l)
		if !ok {
			valid^ = false
			return
		}
		if cp >= 0xD800 && cp <= 0xDFFF {
			_ = str.js_builder_push_code_unit(sb, u16(cp))
		} else {
			_ = str.js_builder_push_rune(sb, rune(cp))
		}
		return
	}

	unit, ok := _read_hex_4_digits(l)
	if !ok {
		valid^ = false
		return
	}
	_ = str.js_builder_push_code_unit(sb, u16(unit))
}

@(private, require_results)
_decode_hex_digit :: #force_inline proc "contextless" (b: u8) -> (u32, bool) {
	if b >= '0' && b <= '9' {
		return u32(b - '0'), true
	}
	lo := b | 32
	if lo >= 'a' && lo <= 'f' {
		return u32(lo - 'a' + 10), true
	}
	return 0, false
}

@(private, require_results)
_read_hex_digit :: #force_inline proc "contextless" (l: ^Lexer) -> (u32, bool) {
	if l.pos >= u32(len(l.bytes)) {
		return 0, false
	}
	d, ok := _decode_hex_digit(l.bytes[l.pos])
	if !ok {
		return 0, false
	}
	l.pos += 1
	return d, true
}

@(private, require_results)
_read_hex_4_digits :: proc "contextless" (l: ^Lexer) -> (u32, bool) {
	val: u32 = 0
	for _ in 0 ..< 4 {
		d, ok := _read_hex_digit(l)
		if !ok {
			return 0, false
		}
		val = (val << 4) | d
	}
	return val, true
}

// Read hex digits followed by '}' for `\u{...}` with per-digit overflow check <= 0x10FFFF.
@(private, require_results)
_read_braced_code_point :: proc "contextless" (l: ^Lexer) -> (u32, bool) {
	val, ok := _read_hex_digit(l)
	if !ok {
		return 0, false
	}
	for {
		d, has_d := _read_hex_digit(l)
		if !has_d {
			break
		}
		val = (val << 4) | d
		if val > 0x0010_FFFF {
			return 0, false
		}
	}
	if !_next_byte_eq(l, '}') {
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
_template_inner_raw :: proc "contextless" (l: ^Lexer, tok: Token) -> string {
	if l == nil || tok.start < l.base_offset || tok.end < tok.start {
		return ""
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	if uint(local_end) > uint(len(l.bytes)) {
		return ""
	}
	lead: u32 = 1
	trail: u32 = 1
	#partial switch tok.kind {
	case .Template_Head, .Template_Middle:
		trail = 2
	case .No_Sub_Template, .Template_Tail:
		trail = 1
	}
	if local_end < local_start + lead + trail {
		return ""
	}
	return string(l.bytes[local_start + lead:local_end - trail])
}

@(private = "file", require_results)
_find_byte_simd :: proc "contextless" (bytes: []u8, target: u8) -> int #no_bounds_check {
	n := len(bytes)
	i := 0
	raw := raw_data(bytes)

	if n >= 16 {
		v_target := simd.u8x16(target)
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			eq := simd.lanes_eq(chunk, v_target)
			mask := transmute(u16)simd.extract_msbs(eq)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}

	for i < n {
		if raw[i] == target {
			return i
		}
		i += 1
	}
	return -1
}
