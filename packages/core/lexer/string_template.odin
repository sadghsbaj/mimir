#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "base:runtime"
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
next_template_substitution_tail :: proc "contextless" (l: ^Lexer) -> Token {
	l.token_start = l.pos - 1
	kind := _read_template_literal(l, .Template_Middle, .Template_Tail)
	return _finish_next_retokenized(l, kind)
}

// Return the decoded canonical WTF-8 value of a string literal token.
// Zero-copy when unescaped; looks up decoded value when .Escaped is set.
@(require_results)
token_string_value :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> str.JS_String {
	if intrinsics.unlikely(.Escaped in tok.flags) {
		return _token_string_value_escaped(l, tok)
	}
	if l == nil {
		return str.JS_String("")
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	if tok.start < l.base_offset ||
		tok.end < tok.start ||
		local_end - local_start < 2 ||
		uint(local_end) > uint(len(l.bytes)) {
		return str.JS_String("")
	}
	#no_bounds_check return str.JS_String(string(l.bytes[local_start + 1:local_end - 1]))
}

@(private = "file", cold, require_results)
_token_string_value_escaped :: proc "contextless" (l: ^Lexer, tok: Token) -> str.JS_String {
	if l == nil {
		return str.JS_String("")
	}
	if v, ok := _lookup_escaped_string(l.escaped_strings[:], tok.start); ok {
		return v
	}
	return str.JS_String("")
}

// Return the decoded cooked value of a template token (No_Sub_Template, Template_Head, Middle, Tail).
@(require_results)
token_template_cooked :: proc "contextless" (l: ^Lexer, tok: Token) -> Template_Cooked {
	if .Escaped in tok.flags {
		if l == nil {
			return Template_Cooked{value = str.JS_String(""), valid = false}
		}
		if v, ok := _lookup_escaped_template(l.escaped_templates[:], tok.start); ok {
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
token_template_raw :: proc "contextless" (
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
	if intrinsics.likely(first_cr < 0) {
		return inner, false, .None
	}
	return _token_template_raw_normalize_cr(bytes, first_cr, allocator)
}

@(private = "file", cold, require_results)
_token_template_raw_normalize_cr :: #force_no_inline proc "contextless" (
	bytes: []u8,
	first_cr: int,
	allocator: mem.Allocator,
) -> (
	raw: string,
	owned: bool,
	err: mem.Allocator_Error,
) {
	context = runtime.default_context()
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
_read_string_literal :: #force_inline proc "contextless" (l: ^Lexer, $QUOTE: u8) -> Token_Kind {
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

@(private = "file", rodata, align = 64)
TEMPLATE_STOP_LUT := [256]bool{
	'$'  = true,
	'`'  = true,
	'\r' = true,
	'\\' = true,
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
		// Peel first 4 scalar bytes before NEON to avoid SIMD setup on tiny strings.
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

			// Single 16B reduce_or probe for common 5..20B strings before entering 64B loop.
			{
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_quote) |
					simd.lanes_eq(chunk, v_bs) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf)
				if simd.reduce_or(eq) != 0 {
					mask := transmute(u16)simd.extract_msbs(eq)
					p := i + int(intrinsics.count_trailing_zeros(mask))
					return u32(p), raw[p], true
				}
				i += 16
			}

			// 64-byte unrolled NEON fast loop: one reduce_or per 64 bytes, zero extract_msbs when clean.
			for i + 64 <= n {
				c0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				c1 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 16:]))
				c2 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 32:]))
				c3 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 48:]))

				eq0 :=
					simd.lanes_eq(c0, v_quote) |
					simd.lanes_eq(c0, v_bs) |
					simd.lanes_eq(c0, v_cr) |
					simd.lanes_eq(c0, v_lf)
				eq1 :=
					simd.lanes_eq(c1, v_quote) |
					simd.lanes_eq(c1, v_bs) |
					simd.lanes_eq(c1, v_cr) |
					simd.lanes_eq(c1, v_lf)
				eq2 :=
					simd.lanes_eq(c2, v_quote) |
					simd.lanes_eq(c2, v_bs) |
					simd.lanes_eq(c2, v_cr) |
					simd.lanes_eq(c2, v_lf)
				eq3 :=
					simd.lanes_eq(c3, v_quote) |
					simd.lanes_eq(c3, v_bs) |
					simd.lanes_eq(c3, v_cr) |
					simd.lanes_eq(c3, v_lf)

				any_eq := (eq0 | eq1) | (eq2 | eq3)
				if simd.reduce_or(any_eq) != 0 {
					if simd.reduce_or(eq0) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq0)
						p := i + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					if simd.reduce_or(eq1) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq1)
						p := i + 16 + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					if simd.reduce_or(eq2) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq2)
						p := i + 32 + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					mask := transmute(u16)simd.extract_msbs(eq3)
					p := i + 48 + int(intrinsics.count_trailing_zeros(mask))
					return u32(p), raw[p], true
				}
				i += 64
			}

			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_quote) |
					simd.lanes_eq(chunk, v_bs) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_lf)
				if simd.reduce_or(eq) != 0 {
					mask := transmute(u16)simd.extract_msbs(eq)
					p := i + int(intrinsics.count_trailing_zeros(mask))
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

@(private = "file")
_copy_bytes :: #force_inline proc "contextless" (
	dst: []u8,
	src: []u8,
	n: int,
) #no_bounds_check {
	d := raw_data(dst)
	s := raw_data(src)
	if n <= 32 {
		if n >= 16 {
			intrinsics.unaligned_store((^simd.u8x16)(d), intrinsics.unaligned_load((^simd.u8x16)(s)))
			intrinsics.unaligned_store(
				(^simd.u8x16)(d[n - 16:]),
				intrinsics.unaligned_load((^simd.u8x16)(s[n - 16:])),
			)
			return
		}
		if n >= 8 {
			intrinsics.unaligned_store((^u64)(d), intrinsics.unaligned_load((^u64)(s)))
			intrinsics.unaligned_store((^u64)(d[n - 8:]), intrinsics.unaligned_load((^u64)(s[n - 8:])))
			return
		}
		if n >= 4 {
			intrinsics.unaligned_store((^u32)(d), intrinsics.unaligned_load((^u32)(s)))
			intrinsics.unaligned_store((^u32)(d[n - 4:]), intrinsics.unaligned_load((^u32)(s[n - 4:])))
			return
		}
		for i := 0; i < n; i += 1 {
			d[i] = s[i]
		}
		return
	}
	copy(dst[:n], src[:n])
}

// Decode an escape sequence directly into dst[w..w+4) when it produces valid UTF-8
// with no lone surrogates and no diagnostics (simple ASCII escapes, line continuations,
// valid \xHH, and valid non-surrogate \uXXXX / \u{H...}).
// Caller guarantees w + 4 <= len(dst) and l.pos points at `\`.
// Returns (new_w, true) on success (advancing l.pos past the escape),
// or (w, false) leaving l.pos unchanged at `\` so caller falls back to JS_String_Builder.
@(private = "file", require_results)
_try_decode_escape_to_slab :: #force_inline proc "contextless" (
	l: ^Lexer,
	dst: []u8,
	w: int,
	$IN_TEMPLATE: bool,
) -> (
	new_w: int,
	ok: bool,
) #no_bounds_check {
	bytes := l.bytes
	n := u32(len(bytes))
	esc_idx := l.pos + 1
	if intrinsics.unlikely(esc_idx >= n) {
		return w, false
	}

	b := bytes[esc_idx]
	if intrinsics.unlikely(b >= 0x80) {
		return w, false
	}

	switch b {
	case '\n':
		l.pos = esc_idx + 1
		return w, true
	case '\r':
		next := esc_idx + 1
		if next < n && bytes[next] == '\n' {
			next += 1
		}
		l.pos = next
		return w, true
	case '\'', '"', '\\':
		l.pos = esc_idx + 1
		dst[w] = b
		return w + 1, true
	case 'b':
		l.pos = esc_idx + 1
		dst[w] = '\b'
		return w + 1, true
	case 'f':
		l.pos = esc_idx + 1
		dst[w] = '\f'
		return w + 1, true
	case 'n':
		l.pos = esc_idx + 1
		dst[w] = '\n'
		return w + 1, true
	case 'r':
		l.pos = esc_idx + 1
		dst[w] = '\r'
		return w + 1, true
	case 't':
		l.pos = esc_idx + 1
		dst[w] = '\t'
		return w + 1, true
	case 'v':
		l.pos = esc_idx + 1
		dst[w] = '\v'
		return w + 1, true
	case '0':
		next := esc_idx + 1
		if next < n && bytes[next] >= '0' && bytes[next] <= '9' {
			return w, false
		}
		l.pos = next
		dst[w] = 0
		return w + 1, true
	case '1' ..= '7':
		return w, false
	case '8', '9':
		when IN_TEMPLATE {
			return w, false
		} else {
			l.pending += {.Has_Legacy_Octal}
			l.pos = esc_idx + 1
			dst[w] = b
			return w + 1, true
		}
	case 'x':
		if esc_idx + 2 >= n {
			return w, false
		}
		d1, ok1 := _decode_hex_digit(bytes[esc_idx + 1])
		d2, ok2 := _decode_hex_digit(bytes[esc_idx + 2])
		if !(ok1 && ok2) {
			return w, false
		}
		val := (d1 << 4) | d2
		l.pos = esc_idx + 3
		if val < 0x80 {
			dst[w] = u8(val)
			return w + 1, true
		}
		dst[w] = 0xC0 | u8(val >> 6)
		dst[w + 1] = 0x80 | u8(val & 0x3F)
		return w + 2, true
	case 'u':
		p := esc_idx + 1
		if p >= n {
			return w, false
		}
		cp: u32
		if bytes[p] == '{' {
			p += 1
			if p >= n {
				return w, false
			}
			d0, ok0 := _decode_hex_digit(bytes[p])
			if !ok0 {
				return w, false
			}
			cp = d0
			p += 1
			for p < n {
				d, okd := _decode_hex_digit(bytes[p])
				if !okd {
					break
				}
				cp = (cp << 4) | d
				if cp > 0x0010_FFFF {
					return w, false
				}
				p += 1
			}
			if p >= n || bytes[p] != '}' {
				return w, false
			}
			p += 1
		} else {
			if p + 3 >= n {
				return w, false
			}
			d0, ok0 := _decode_hex_digit(bytes[p])
			d1, ok1 := _decode_hex_digit(bytes[p + 1])
			d2, ok2 := _decode_hex_digit(bytes[p + 2])
			d3, ok3 := _decode_hex_digit(bytes[p + 3])
			if !(ok0 && ok1 && ok2 && ok3) {
				return w, false
			}
			cp = (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
			p += 4
		}
		// Defer surrogates (0xD800..0xDFFF) to JS_String_Builder for canonical WTF-8 pairing.
		if cp >= 0xD800 && cp <= 0xDFFF {
			return w, false
		}
		l.pos = p
		if cp < 0x80 {
			dst[w] = u8(cp)
			return w + 1, true
		}
		if cp < 0x800 {
			dst[w] = 0xC0 | u8(cp >> 6)
			dst[w + 1] = 0x80 | u8(cp & 0x3F)
			return w + 2, true
		}
		if cp < 0x10000 {
			dst[w] = 0xE0 | u8(cp >> 12)
			dst[w + 1] = 0x80 | u8((cp >> 6) & 0x3F)
			dst[w + 2] = 0x80 | u8(cp & 0x3F)
			return w + 3, true
		}
		dst[w] = 0xF0 | u8(cp >> 18)
		dst[w + 1] = 0x80 | u8((cp >> 12) & 0x3F)
		dst[w + 2] = 0x80 | u8((cp >> 6) & 0x3F)
		dst[w + 3] = 0x80 | u8(cp & 0x3F)
		return w + 4, true
	case:
		l.pos = esc_idx + 1
		dst[w] = b
		return w + 1, true
	}
}

@(private = "file", cold, require_results)
_read_string_escaped :: #force_no_inline proc "contextless" (l: ^Lexer, content_start: u32, $QUOTE: u8) -> Token_Kind {
	context = runtime.default_context()
	bytes := l.bytes
	n := u32(len(bytes))

	// Single-escape fast path for literals like `"\""`, `"\'"`, `"\\"`, `"\n"`, `"\t"`, `"\0"`.
	if l.pos == content_start && l.pos + 2 < n && bytes[l.pos + 2] == QUOTE {
		esc := bytes[l.pos + 1]
		switch esc {
		case '\'', '"', '\\':
			s := string(bytes[l.pos + 1:l.pos + 2])
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String(s))
			return .Str
		case 'b':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\b"))
			return .Str
		case 'f':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\f"))
			return .Str
		case 'n':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\n"))
			return .Str
		case 'r':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\r"))
			return .Str
		case 't':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\t"))
			return .Str
		case 'v':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\v"))
			return .Str
		case '0':
			l.pos += 3
			_save_escaped_js_string(l, str.JS_String("\x00"))
			return .Str
		}
	}

	// Fast direct-to-slab path for ASCII escapes, line continuations, \xHH, and non-surrogate \u.
	// Falls back to JS_String_Builder on surrogates, legacy octal, invalid escapes, non-ASCII after \, or slab overflow.
	prefix_len := int(l.pos - content_start)
	if !_slab_ensure_cur(l, prefix_len + 4) {
		return _read_string_escaped_slow(l, bytes[content_start:l.pos], nil, QUOTE)
	}

	slab := l.slab_cur
	slab_start := l.slab_pos
	slab_cap := len(slab)
	w := slab_start
	if prefix_len > 0 {
		_copy_bytes(slab[w:], bytes[content_start:], prefix_len)
		w += prefix_len
	}

	for {
		next_w, ok := _try_decode_escape_to_slab(l, slab, w, false)
		if intrinsics.unlikely(!ok) {
			return _read_string_escaped_slow(l, slab[slab_start:w], nil, QUOTE)
		}
		w = next_w

		chunk_start := l.pos
		hit_pos, hit_byte, found := _scan_string_plain(bytes, l.pos, QUOTE)
		if !found {
			l.pos = n
			_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
			return .Undetermined
		}

		chunk_len := int(hit_pos - chunk_start)
		need := chunk_len + (4 if hit_byte == '\\' else 0)
		if intrinsics.unlikely(w + need > slab_cap) {
			if hit_byte == QUOTE {
				l.pos = hit_pos + 1
				prefix_written := w - slab_start
				total := prefix_written + chunk_len
				dst, alloc_err := _slab_alloc(l, total)
				if alloc_err == .None {
					if prefix_written > 0 {
						copy(dst[:prefix_written], slab[slab_start:w])
					}
					if chunk_len > 0 {
						copy(dst[prefix_written:], bytes[chunk_start:hit_pos])
					}
					_save_escaped_js_string(l, str.JS_String(string(dst)))
				}
				return .Str
			}
			if hit_byte == '\\' {
				l.pos = hit_pos
				return _read_string_escaped_slow(l, slab[slab_start:w], bytes[chunk_start:hit_pos], QUOTE)
			}
			l.pos = hit_pos + 1
			_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_string", l.token_start, l.pos)
			return .Undetermined
		}

		if chunk_len > 0 {
			_copy_bytes(slab[w:], bytes[chunk_start:], chunk_len)
			w += chunk_len
		}

		if hit_byte == QUOTE {
			l.pos = hit_pos + 1
			l.slab_pos = w
			decoded := str.JS_String(string(slab[slab_start:w])) if w > slab_start else str.JS_String("")
			_save_escaped_js_string(l, decoded)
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

@(private = "file", require_results)
_read_string_escaped_slow :: #force_no_inline proc(
	l: ^Lexer,
	prefix1: []u8,
	prefix2: []u8,
	$QUOTE: u8,
) -> Token_Kind {
	sb, sb_err := _ensure_str_builder(l)
	if sb_err != .None {
		l.pos = u32(len(l.bytes))
		return .Undetermined
	}
	str.js_builder_reset(sb)

	if len(prefix1) > 0 {
		_ = str.js_builder_push_str(sb, string(prefix1))
	}
	if len(prefix2) > 0 {
		_ = str.js_builder_push_str(sb, string(prefix2))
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
			decoded, has_lone, fin_err := str.js_builder_finish(sb)
			if fin_err == .None {
				cloned, clone_err := _slab_clone_bytes(l, transmute([]u8)decoded)
				if clone_err == .None {
					_save_escaped_js_string(l, cloned)
				}
				if has_lone {
					l.pending += {.Has_Lone_Surrogate}
				}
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
_read_template_literal :: proc "contextless" (l: ^Lexer, substitute, tail: Token_Kind) -> Token_Kind {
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
		// Peel first 4 scalar bytes before NEON for short template segments between ${...}.
		peel_end := i + 4
		for i < peel_end {
			b := raw[i]
			if TEMPLATE_STOP_LUT[b] {
				return u32(i), b, true
			}
			i += 1
		}

		if i + 16 <= n {
			v_dollar := simd.u8x16('$')
			v_tick := simd.u8x16('`')
			v_cr := simd.u8x16('\r')
			v_bs := simd.u8x16('\\')

			// Single 16B reduce_or probe before entering 64B loop.
			{
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_dollar) |
					simd.lanes_eq(chunk, v_tick) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_bs)
				if simd.reduce_or(eq) != 0 {
					mask := transmute(u16)simd.extract_msbs(eq)
					p := i + int(intrinsics.count_trailing_zeros(mask))
					return u32(p), raw[p], true
				}
				i += 16
			}

			// 64-byte unrolled NEON fast loop: one reduce_or per 64 bytes.
			for i + 64 <= n {
				c0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				c1 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 16:]))
				c2 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 32:]))
				c3 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 48:]))

				eq0 :=
					simd.lanes_eq(c0, v_dollar) |
					simd.lanes_eq(c0, v_tick) |
					simd.lanes_eq(c0, v_cr) |
					simd.lanes_eq(c0, v_bs)
				eq1 :=
					simd.lanes_eq(c1, v_dollar) |
					simd.lanes_eq(c1, v_tick) |
					simd.lanes_eq(c1, v_cr) |
					simd.lanes_eq(c1, v_bs)
				eq2 :=
					simd.lanes_eq(c2, v_dollar) |
					simd.lanes_eq(c2, v_tick) |
					simd.lanes_eq(c2, v_cr) |
					simd.lanes_eq(c2, v_bs)
				eq3 :=
					simd.lanes_eq(c3, v_dollar) |
					simd.lanes_eq(c3, v_tick) |
					simd.lanes_eq(c3, v_cr) |
					simd.lanes_eq(c3, v_bs)

				any_eq := (eq0 | eq1) | (eq2 | eq3)
				if simd.reduce_or(any_eq) != 0 {
					if simd.reduce_or(eq0) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq0)
						p := i + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					if simd.reduce_or(eq1) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq1)
						p := i + 16 + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					if simd.reduce_or(eq2) != 0 {
						mask := transmute(u16)simd.extract_msbs(eq2)
						p := i + 32 + int(intrinsics.count_trailing_zeros(mask))
						return u32(p), raw[p], true
					}
					mask := transmute(u16)simd.extract_msbs(eq3)
					p := i + 48 + int(intrinsics.count_trailing_zeros(mask))
					return u32(p), raw[p], true
				}
				i += 64
			}

			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq :=
					simd.lanes_eq(chunk, v_dollar) |
					simd.lanes_eq(chunk, v_tick) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_bs)
				if simd.reduce_or(eq) != 0 {
					mask := transmute(u16)simd.extract_msbs(eq)
					p := i + int(intrinsics.count_trailing_zeros(mask))
					return u32(p), raw[p], true
				}
				i += 16
			}
		}
	}

	for i < n {
		b := raw[i]
		if TEMPLATE_STOP_LUT[b] {
			return u32(i), b, true
		}
		i += 1
	}
	return u32(n), 0, false
}

@(private = "file", cold, require_results)
_read_template_escaped :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	content_start: u32,
	first_hit_pos: u32,
	first_hit_byte: u8,
	substitute, tail: Token_Kind,
) -> Token_Kind {
	context = runtime.default_context()
	bytes := l.bytes
	n := u32(len(bytes))
	prefix_len := int(first_hit_pos - content_start)

	if !_slab_ensure_cur(l, prefix_len + 4) {
		return _read_template_escaped_slow(
			l,
			bytes[content_start:first_hit_pos],
			nil,
			first_hit_pos,
			first_hit_byte,
			substitute,
			tail,
		)
	}

	slab := l.slab_cur
	slab_start := l.slab_pos
	slab_cap := len(slab)
	w := slab_start
	if prefix_len > 0 {
		_copy_bytes(slab[w:], bytes[content_start:], prefix_len)
		w += prefix_len
	}

	hit_pos := first_hit_pos
	hit_byte := first_hit_byte

	for {
		switch hit_byte {
		case '\r':
			l.pos = hit_pos + 1
			if l.pos < n && bytes[l.pos] == '\n' {
				l.pos += 1
			}
			slab[w] = '\n'
			w += 1
		case '\\':
			l.pos = hit_pos
			next_w, ok := _try_decode_escape_to_slab(l, slab, w, true)
			if intrinsics.unlikely(!ok) {
				return _read_template_escaped_slow(
					l,
					slab[slab_start:w],
					nil,
					hit_pos,
					hit_byte,
					substitute,
					tail,
				)
			}
			w = next_w
		case '`':
			l.pos = hit_pos + 1
			l.slab_pos = w
			decoded := str.JS_String(string(slab[slab_start:w])) if w > slab_start else str.JS_String("")
			_save_escaped_template(
				l,
				Template_Cooked{value = decoded, valid = true, has_lone_surrogate = false},
			)
			return tail
		case '$':
			if hit_pos + 1 < n && bytes[hit_pos + 1] == '{' {
				l.pos = hit_pos + 2
				if intrinsics.unlikely(.R_Curly in l.opts.host_stops) {
					l.host_brace_depth += 1
				}
				l.slab_pos = w
				decoded := str.JS_String(string(slab[slab_start:w])) if w > slab_start else str.JS_String("")
				_save_escaped_template(
					l,
					Template_Cooked{value = decoded, valid = true, has_lone_surrogate = false},
				)
				return substitute
			}
			slab[w] = '$'
			w += 1
			l.pos = hit_pos + 1
		}

		chunk_start := l.pos
		next_pos, next_byte, found := _scan_template_special(bytes, l.pos)
		if !found {
			l.pos = n
			_emit_error(l, diag.DIAG_L_UNTERMINATED_TEMPLATE, "unterminated_template", l.token_start, l.pos)
			return .Undetermined
		}
		chunk_len := int(next_pos - chunk_start)
		need := chunk_len + (0 if next_byte == '`' else 4)
		if intrinsics.unlikely(w + need > slab_cap) {
			return _read_template_escaped_slow(
				l,
				slab[slab_start:w],
				bytes[chunk_start:next_pos],
				next_pos,
				next_byte,
				substitute,
				tail,
			)
		}
		if chunk_len > 0 {
			_copy_bytes(slab[w:], bytes[chunk_start:], chunk_len)
			w += chunk_len
		}
		hit_pos = next_pos
		hit_byte = next_byte
	}
}

@(private = "file", require_results)
_read_template_escaped_slow :: #force_no_inline proc(
	l: ^Lexer,
	prefix1: []u8,
	prefix2: []u8,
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

	if len(prefix1) > 0 {
		_ = str.js_builder_push_str(sb, string(prefix1))
	}
	if len(prefix2) > 0 {
		_ = str.js_builder_push_str(sb, string(prefix2))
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
		_save_escaped_template(l, Template_Cooked{value = str.JS_String(""), valid = false})
		return kind
	}
	decoded, has_lone, fin_err := str.js_builder_finish(sb)
	if fin_err == .None {
		cloned, clone_err := _slab_clone_bytes(l, transmute([]u8)decoded)
		if clone_err == .None {
			_save_escaped_template(
				l,
				Template_Cooked{
					value              = cloned,
					valid              = true,
					has_lone_surrogate = has_lone,
				},
			)
		}
		if has_lone {
			l.pending += {.Has_Lone_Surrogate}
		}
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
			// Legacy octal / non-octal decimal escape starting with 0 followed by decimal digit.
			l.pending += {.Has_Legacy_Octal}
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
			l.pending += {.Has_Legacy_Octal}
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
			l.pending += {.Has_Legacy_Octal}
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
_template_inner_raw :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string {
	if l == nil {
		return ""
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	lead: u32 = 1
	trail: u32 = 1
	#partial switch tok.kind {
	case .Template_Head, .Template_Middle:
		trail = 2
	case .No_Sub_Template, .Template_Tail:
		trail = 1
	}
	if tok.start < l.base_offset ||
		tok.end < tok.start ||
		local_end - local_start < lead + trail ||
		uint(local_end) > uint(len(l.bytes)) {
		return ""
	}
	#no_bounds_check return string(l.bytes[local_start + lead:local_end - trail])
}

@(private, require_results)
_find_byte_simd :: #force_inline proc "contextless" (bytes: []u8, target: u8) -> int #no_bounds_check {
	n := len(bytes)
	i := 0
	raw := raw_data(bytes)

	// Peel first 8 scalar bytes so short JSX attributes (`id="x"`, `className="btn"`) avoid SIMD setup.
	peel_end := min(8, n)
	for i < peel_end {
		if raw[i] == target {
			return i
		}
		i += 1
	}
	if i >= n {
		return -1
	}

	if i + 16 <= n {
		return _find_byte_simd_body(raw, i, n, target)
	}

	for i < n {
		if raw[i] == target {
			return i
		}
		i += 1
	}
	return -1
}

@(private = "file", require_results)
_find_byte_simd_body :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start, n: int,
	target: u8,
) -> int #no_bounds_check {
	i := start
	v_target := simd.u8x16(target)
	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		eq := simd.lanes_eq(chunk, v_target)
		if simd.reduce_or(eq) != 0 {
			mask := transmute(u16)simd.extract_msbs(eq)
			return i + int(intrinsics.count_trailing_zeros(mask))
		}
		i += 16
	}
	for i < n {
		if raw[i] == target {
			return i
		}
		i += 1
	}
	return -1
}
