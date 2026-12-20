#+vet explicit-allocators
#+private
package regex

import "core:unicode/utf8"
import "mimir:arena"
import sp "mimir:span"

READER_INLINE_CAP :: 256

// Tracks how a decoded code point originated in constructor string/template literals.
Escape_Kind :: enum u8 {
	None        = 0,
	Unicode     = 1,
	Hexadecimal = 2,
}

// Decoded code point (Unicode scalar in u/v mode, or UTF-16 code unit in Annex B mode).
Code_Point :: struct {
	span:        sp.Span,
	value:       u32,
	escape_kind: Escape_Kind,
}

#assert(size_of(Code_Point) == 16 && align_of(Code_Point) == 8)

Reader_Checkpoint :: struct {
	index:  int,
	offset: u32,
}

// Decoded code-point stream backed by inline stack storage spilling to the arena for large patterns.
Reader :: struct {
	source_text: string,
	inline_buf:  [dynamic; READER_INLINE_CAP]Code_Point,
	heap_buf:    [dynamic]Code_Point,
	units:       []Code_Point,
	index:       int,
	offset:      u32,
	spilled:     bool,
	oom:         bool,
}

// Surrogate pair utilities (ECMA-262 §11.1.3).
@(require_results)
is_lead_surrogate :: #force_inline proc "contextless" (cp: u32) -> bool {
	return cp >= 0xD800 && cp <= 0xDBFF
}

@(require_results)
is_trail_surrogate :: #force_inline proc "contextless" (cp: u32) -> bool {
	return cp >= 0xDC00 && cp <= 0xDFFF
}

@(require_results)
is_surrogate :: #force_inline proc "contextless" (cp: u32) -> bool {
	return cp >= 0xD800 && cp <= 0xDFFF
}

@(require_results)
combine_surrogate_pair :: #force_inline proc "contextless" (lead, trail: u32) -> u32 {
	return ((lead - 0xD800) << 10) + (trail - 0xDC00) + 0x10000
}

// Initialize `r` for a raw `/pattern/` literal.
reader_init_literal :: proc(
	r: ^Reader,
	source_text: string,
	unicode_mode: bool,
	a: ^arena.Arena,
) {
	r.source_text = source_text
	clear(&r.inline_buf)
	r.heap_buf = nil
	r.units = nil
	r.index = 0
	r.offset = 0
	r.spilled = false
	r.oom = false

	pos := 0
	n := len(source_text)
	for pos < n && !r.oom {
		b := source_text[pos]
		if b < 0x80 {
			start := u32(pos)
			pos += 1
			reader_buf_push(r, Code_Point{
				span        = sp.from_bounds(start, u32(pos)),
				value       = u32(b),
				escape_kind = .None,
			}, a)
			continue
		}

		ch, width := utf8.decode_rune_in_string(source_text[pos:])
		start := u32(pos)
		pos += width
		span := sp.from_bounds(start, u32(pos))
		cp := u32(ch)
		reader_push_split_code_point(r, span, cp, .None, unicode_mode, a)
	}

	r.units = reader_buf_slice(r)
}

// Initialize `r` for a `RegExp` constructor string (`"..."` / `'...'`) or untagged template (`` `...` ``).
// Returns false on invalid JS string/template syntax or template substitutions (`${...}`).
@(require_results)
reader_init_constructor :: proc(
	r: ^Reader,
	source_text: string,
	unicode_mode: bool,
	a: ^arena.Arena,
) -> bool {
	r.source_text = source_text
	clear(&r.inline_buf)
	r.heap_buf = nil
	r.units = nil
	r.index = 0
	r.offset = 1 // skip opening quote/backtick
	r.spilled = false
	r.oom = false

	if len(source_text) < 2 {
		return false
	}

	first := source_text[0]
	ok: bool
	if first == '`' {
		ok = decode_template_literal(r, source_text, unicode_mode, a)
	} else if first == '"' || first == '\'' {
		ok = decode_string_literal(r, source_text, first, unicode_mode, a)
	} else {
		return false
	}

	if !ok || r.oom {
		return false
	}

	r.units = reader_buf_slice(r)
	return true
}

@(require_results)
reader_checkpoint :: #force_inline proc "contextless" (r: ^Reader) -> Reader_Checkpoint {
	return Reader_Checkpoint{index = r.index, offset = r.offset}
}

reader_rewind :: #force_inline proc "contextless" (r: ^Reader, cp: Reader_Checkpoint) {
	r.index = cp.index
	r.offset = cp.offset
}

reader_advance :: #force_inline proc "contextless" (r: ^Reader) {
	if r.index < len(r.units) {
		r.offset = r.units[r.index].span.end
		r.index += 1
	}
}

reader_advance_by :: #force_inline proc "contextless" (r: ^Reader, count: int) {
	if count > 0 {
		next := r.index + count
		r.offset = r.units[next - 1].span.end
		r.index = next
	}
}

@(require_results)
reader_peek :: #force_inline proc "contextless" (r: ^Reader) -> (u32, bool) {
	if r.index < len(r.units) {
		return r.units[r.index].value, true
	}
	return 0, false
}

@(require_results)
reader_peek2 :: #force_inline proc "contextless" (r: ^Reader) -> (u32, bool) {
	if r.index + 1 < len(r.units) {
		return r.units[r.index + 1].value, true
	}
	return 0, false
}

@(require_results)
reader_peek_nth :: #force_inline proc "contextless" (r: ^Reader, n: int) -> (u32, bool) {
	idx := r.index + n
	if idx < len(r.units) {
		return r.units[idx].value, true
	}
	return 0, false
}

@(require_results)
reader_peek_escape_kind :: #force_inline proc "contextless" (r: ^Reader) -> Escape_Kind {
	if r.index < len(r.units) {
		return r.units[r.index].escape_kind
	}
	return .None
}

@(require_results)
reader_eat :: #force_inline proc "contextless" (r: ^Reader, ch: u32) -> bool {
	if r.index < len(r.units) && r.units[r.index].value == ch {
		r.offset = r.units[r.index].span.end
		r.index += 1
		return true
	}
	return false
}

@(require_results)
reader_eat2 :: #force_inline proc "contextless" (r: ^Reader, c1, c2: u32) -> bool {
	if r.index + 1 < len(r.units) &&
	   r.units[r.index].value == c1 &&
	   r.units[r.index + 1].value == c2 {
		r.offset = r.units[r.index + 1].span.end
		r.index += 2
		return true
	}
	return false
}

@(require_results)
reader_eat3 :: #force_inline proc "contextless" (r: ^Reader, c1, c2, c3: u32) -> bool {
	if r.index + 2 < len(r.units) &&
	   r.units[r.index].value == c1 &&
	   r.units[r.index + 1].value == c2 &&
	   r.units[r.index + 2].value == c3 {
		r.offset = r.units[r.index + 2].span.end
		r.index += 3
		return true
	}
	return false
}

@(require_results)
reader_eat4 :: #force_inline proc "contextless" (r: ^Reader, c1, c2, c3, c4: u32) -> bool {
	if r.index + 3 < len(r.units) &&
	   r.units[r.index].value == c1 &&
	   r.units[r.index + 1].value == c2 &&
	   r.units[r.index + 2].value == c3 &&
	   r.units[r.index + 3].value == c4 {
		r.offset = r.units[r.index + 3].span.end
		r.index += 4
		return true
	}
	return false
}

@(require_results)
reader_contains :: proc "contextless" (r: ^Reader, ch: u32) -> bool {
	for u in r.units {
		if u.value == ch {
			return true
		}
	}
	return false
}

@(require_results)
reader_slice :: #force_inline proc "contextless" (r: ^Reader, start, end: u32) -> string {
	s := int(start)
	e := int(end)
	if s < 0 || e < s || e > len(r.source_text) {
		return ""
	}
	return r.source_text[s:e]
}

@(require_results)
reader_units_since :: #force_inline proc "contextless" (r: ^Reader, cp: Reader_Checkpoint) -> []Code_Point {
	return r.units[cp.index:r.index]
}

@(require_results)
reader_remaining_units :: #force_inline proc "contextless" (r: ^Reader) -> []Code_Point {
	return r.units[r.index:]
}

// --- Internal buffer & literal decoding helpers ---

@(private = "file")
reader_buf_push :: #force_inline proc(r: ^Reader, item: Code_Point, a: ^arena.Arena) {
	if r.oom {
		return
	}
	if !r.spilled {
		if len(r.inline_buf) < READER_INLINE_CAP {
			append(&r.inline_buf, item)
			return
		}
		heap_buf, make_err := make([dynamic]Code_Point, 0, READER_INLINE_CAP * 2, arena.allocator(a))
		if make_err != nil {
			r.oom = true
			return
		}
		if _, copy_err := append(&heap_buf, ..r.inline_buf[:]); copy_err != nil {
			r.oom = true
			return
		}
		r.heap_buf = heap_buf
		r.spilled = true
	}
	if _, err := append(&r.heap_buf, item); err != nil {
		r.oom = true
	}
}

@(private = "file", require_results)
reader_buf_slice :: #force_inline proc "contextless" (r: ^Reader) -> []Code_Point {
	if r.spilled {
		return r.heap_buf[:]
	}
	return r.inline_buf[:]
}

@(private = "file", require_results)
reader_buf_last_ptr :: #force_inline proc "contextless" (r: ^Reader) -> ^Code_Point {
	if r.spilled {
		if len(r.heap_buf) == 0 {
			return nil
		}
		return &r.heap_buf[len(r.heap_buf) - 1]
	}
	if len(r.inline_buf) == 0 {
		return nil
	}
	return &r.inline_buf[len(r.inline_buf) - 1]
}

@(private = "file")
reader_push_split_code_point :: proc(
	r: ^Reader,
	span: sp.Span,
	cp: u32,
	escape_kind: Escape_Kind,
	unicode_mode: bool,
	a: ^arena.Arena,
) {
	if unicode_mode || cp <= 0xFFFF {
		reader_buf_push(r, Code_Point{span = span, value = cp, escape_kind = escape_kind}, a)
		return
	}
	// Non-Unicode mode: split supplementary code point into UTF-16 surrogate pair sharing `span`.
	lead := 0xD800 + ((cp - 0x10000) >> 10)
	trail := 0xDC00 + ((cp - 0x10000) & 0x3FF)
	reader_buf_push(r, Code_Point{span = span, value = lead, escape_kind = escape_kind}, a)
	reader_buf_push(r, Code_Point{span = span, value = trail, escape_kind = escape_kind}, a)
}

@(private = "file")
reader_handle_constructor_cp :: proc(
	r: ^Reader,
	start, end: u32,
	cp: u32,
	escape_kind: Escape_Kind,
	unicode_mode: bool,
	a: ^arena.Arena,
) {
	span := sp.from_bounds(start, end)
	// In u/v mode, combine adjacent UTF-16 surrogate halves (e.g. `\uD83D\uDE00`) into one scalar.
	if unicode_mode && is_trail_surrogate(cp) {
		if prev := reader_buf_last_ptr(r); prev != nil && is_lead_surrogate(prev.value) {
			prev.value = combine_surrogate_pair(prev.value, cp)
			prev.span = sp.merge(prev.span, span)
			return
		}
	}
	reader_push_split_code_point(r, span, cp, escape_kind, unicode_mode, a)
}

@(private = "file")
Raw_Cursor :: struct {
	text: string,
	pos:  int,
}

@(private = "file", require_results)
cursor_peek_rune :: #force_inline proc "contextless" (c: ^Raw_Cursor) -> (r: rune, width: int, ok: bool) {
	if c.pos >= len(c.text) {
		return 0, 0, false
	}
	b := c.text[c.pos]
	if b < 0x80 {
		return rune(b), 1, true
	}
	r, width = utf8.decode_rune_in_string(c.text[c.pos:])
	return r, width, true
}

@(private = "file", require_results)
cursor_peek_next_rune :: #force_inline proc "contextless" (c: ^Raw_Cursor, first_width: int) -> (r: rune, width: int, ok: bool) {
	next_pos := c.pos + first_width
	if next_pos >= len(c.text) {
		return 0, 0, false
	}
	b := c.text[next_pos]
	if b < 0x80 {
		return rune(b), 1, true
	}
	r, width = utf8.decode_rune_in_string(c.text[next_pos:])
	return r, width, true
}

@(private = "file", require_results)
is_js_line_terminator :: #force_inline proc "contextless" (ch: rune) -> bool {
	return ch == '\n' || ch == '\r' || ch == 0x2028 || ch == 0x2029
}

@(private = "file", require_results)
map_js_single_escape :: #force_inline proc "contextless" (ch: rune) -> (u32, bool) {
	switch ch {
	case 'b':
		return 0x08, true
	case 't':
		return 0x09, true
	case 'n':
		return 0x0A, true
	case 'v':
		return 0x0B, true
	case 'f':
		return 0x0C, true
	case 'r':
		return 0x0D, true
	case '\'', '"', '\\':
		return u32(ch), true
	}
	return 0, false
}

@(private = "file", require_results)
is_js_non_escape_char :: #force_inline proc "contextless" (ch: rune) -> bool {
	if _, is_single := map_js_single_escape(ch); is_single {
		return false
	}
	if (ch >= '0' && ch <= '9') || ch == 'x' || ch == 'u' || is_js_line_terminator(ch) {
		return false
	}
	return true
}

@(private = "file", require_results)
hex_digit_value :: #force_inline proc "contextless" (ch: rune) -> (u32, bool) {
	switch ch {
	case '0' ..= '9':
		return u32(ch - '0'), true
	case 'a' ..= 'f':
		return u32(ch - 'a' + 10), true
	case 'A' ..= 'F':
		return u32(ch - 'A' + 10), true
	}
	return 0, false
}

@(private = "file", require_results)
consume_js_line_continuation :: proc "contextless" (c: ^Raw_Cursor) -> bool {
	if c.pos >= len(c.text) || c.text[c.pos] != '\\' {
		return false
	}
	ch, w, ok := cursor_peek_next_rune(c, 1)
	if !ok || !is_js_line_terminator(ch) {
		return false
	}
	c.pos += 1 + w
	if ch == '\r' && c.pos < len(c.text) && c.text[c.pos] == '\n' {
		c.pos += 1
	}
	return true
}

@(private = "file", require_results)
consume_js_hex_n :: proc "contextless" (c: ^Raw_Cursor, count: int) -> (u32, bool) {
	saved := c.pos
	val: u32 = 0
	for _ in 0 ..< count {
		ch, w, ok := cursor_peek_rune(c)
		if !ok {
			c.pos = saved
			return 0, false
		}
		d, is_hex := hex_digit_value(ch)
		if !is_hex {
			c.pos = saved
			return 0, false
		}
		val = val * 16 + d
		c.pos += w
	}
	return val, true
}

@(private = "file", require_results)
consume_js_unicode_escape :: proc "contextless" (c: ^Raw_Cursor) -> (u32, bool) {
	// Expects leading 'u' already matched or checks 'u' here.
	if c.pos >= len(c.text) || c.text[c.pos] != 'u' {
		return 0, false
	}
	saved := c.pos
	c.pos += 1

	if c.pos < len(c.text) && c.text[c.pos] == '{' {
		c.pos += 1
		val: u32 = 0
		digits := 0
		for {
			ch, w, ok := cursor_peek_rune(c)
			if !ok {
				c.pos = saved
				return 0, false
			}
			d, is_hex := hex_digit_value(ch)
			if !is_hex {
				break
			}
			if val > 0x10FFFF {
				c.pos = saved
				return 0, false
			}
			val = val * 16 + d
			digits += 1
			c.pos += w
		}
		if digits == 0 || val > 0x10FFFF || c.pos >= len(c.text) || c.text[c.pos] != '}' {
			c.pos = saved
			return 0, false
		}
		c.pos += 1
		return val, true
	}

	val, ok := consume_js_hex_n(c, 4)
	if !ok {
		c.pos = saved
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
decode_string_literal :: proc(
	r: ^Reader,
	source_text: string,
	quote: u8,
	unicode_mode: bool,
	a: ^arena.Arena,
) -> bool {
	c := Raw_Cursor{text = source_text, pos = 1}

	for !r.oom {
		if consume_js_line_continuation(&c) {
			continue
		}

		ch, w, ok := cursor_peek_rune(&c)
		if !ok {
			return false
		}
		if ch == rune(quote) {
			c.pos += w
			return c.pos == len(source_text)
		}
		// Unescaped CR or LF is invalid in JS string literals; LS/PS are allowed (ES2019).
		if ch == '\n' || ch == '\r' {
			return false
		}

		start := u32(c.pos)
		if ch != '\\' {
			c.pos += w
			reader_handle_constructor_cp(r, start, u32(c.pos), u32(ch), .None, unicode_mode, a)
			continue
		}

		// Backslash escape sequence.
		c.pos += 1
		esc_ch, esc_w, esc_ok := cursor_peek_rune(&c)
		if !esc_ok {
			return false
		}

		if single_val, is_single := map_js_single_escape(esc_ch); is_single {
			c.pos += esc_w
			reader_handle_constructor_cp(r, start, u32(c.pos), single_val, .None, unicode_mode, a)
			continue
		}

		if is_js_non_escape_char(esc_ch) {
			c.pos += esc_w
			reader_handle_constructor_cp(r, start, u32(c.pos), u32(esc_ch), .None, unicode_mode, a)
			continue
		}

		if esc_ch == '0' {
			next_ch, _, next_ok := cursor_peek_next_rune(&c, esc_w)
			if !next_ok || next_ch < '0' || next_ch > '9' {
				c.pos += esc_w
				reader_handle_constructor_cp(r, start, u32(c.pos), 0x00, .None, unicode_mode, a)
				continue
			}
		}

		// Legacy octal escape sequence (sloppy string literals in new RegExp("...")).
		if esc_ch >= '0' && esc_ch <= '7' {
			first := u32(esc_ch - '0')
			c.pos += esc_w
			val := first
			if first == 0 {
				next_ch, _, next_ok := cursor_peek_rune(&c)
				if next_ok && (next_ch == '8' || next_ch == '9') {
					reader_handle_constructor_cp(r, start, u32(c.pos), 0, .None, unicode_mode, a)
					continue
				}
			}
			if d2, w2, ok2 := cursor_peek_rune(&c); ok2 && d2 >= '0' && d2 <= '7' {
				second := u32(d2 - '0')
				c.pos += w2
				val = first * 8 + second
				if first <= 3 {
					if d3, w3, ok3 := cursor_peek_rune(&c); ok3 && d3 >= '0' && d3 <= '7' {
						third := u32(d3 - '0')
						c.pos += w3
						val = first * 64 + second * 8 + third
					}
				}
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), val, .None, unicode_mode, a)
			continue
		}

		if esc_ch == '8' || esc_ch == '9' {
			c.pos += esc_w
			reader_handle_constructor_cp(r, start, u32(c.pos), u32(esc_ch), .None, unicode_mode, a)
			continue
		}

		if esc_ch == 'x' {
			c.pos += 1
			val, hex_ok := consume_js_hex_n(&c, 2)
			if !hex_ok {
				return false
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), val, .Hexadecimal, unicode_mode, a)
			continue
		}

		if esc_ch == 'u' {
			val, u_ok := consume_js_unicode_escape(&c)
			if !u_ok {
				return false
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), val, .Unicode, unicode_mode, a)
			continue
		}

		return false
	}
	return false
}

@(private = "file", require_results)
decode_template_literal :: proc(
	r: ^Reader,
	source_text: string,
	unicode_mode: bool,
	a: ^arena.Arena,
) -> bool {
	c := Raw_Cursor{text = source_text, pos = 1}

	for !r.oom {
		if consume_js_line_continuation(&c) {
			continue
		}

		ch, w, ok := cursor_peek_rune(&c)
		if !ok {
			return false
		}
		if ch == '`' {
			c.pos += w
			return c.pos == len(source_text)
		}

		start := u32(c.pos)

		// Reject template substitutions `${...}`.
		if ch == '$' {
			if next_ch, _, next_ok := cursor_peek_next_rune(&c, w); next_ok && next_ch == '{' {
				return false
			}
			c.pos += w
			reader_handle_constructor_cp(r, start, u32(c.pos), '$', .None, unicode_mode, a)
			continue
		}

		// LineTerminatorSequence: CR and CRLF normalize to single LF.
		if ch == '\r' {
			c.pos += w
			if c.pos < len(c.text) && c.text[c.pos] == '\n' {
				c.pos += 1
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), '\n', .None, unicode_mode, a)
			continue
		}

		if ch != '\\' {
			c.pos += w
			reader_handle_constructor_cp(r, start, u32(c.pos), u32(ch), .None, unicode_mode, a)
			continue
		}

		// TemplateEscapeSequence (untagged templates disallow legacy octals and invalid escapes).
		c.pos += 1
		esc_ch, esc_w, esc_ok := cursor_peek_rune(&c)
		if !esc_ok {
			return false
		}

		if single_val, is_single := map_js_single_escape(esc_ch); is_single {
			c.pos += esc_w
			reader_handle_constructor_cp(r, start, u32(c.pos), single_val, .None, unicode_mode, a)
			continue
		}

		if is_js_non_escape_char(esc_ch) {
			c.pos += esc_w
			reader_handle_constructor_cp(r, start, u32(c.pos), u32(esc_ch), .None, unicode_mode, a)
			continue
		}

		if esc_ch == '0' {
			next_ch, _, next_ok := cursor_peek_next_rune(&c, esc_w)
			if !next_ok || next_ch < '0' || next_ch > '9' {
				c.pos += esc_w
				reader_handle_constructor_cp(r, start, u32(c.pos), 0x00, .None, unicode_mode, a)
				continue
			}
			// `\00`..`\09` are NotEscapeSequence -> no cooked value in untagged template.
			return false
		}

		if esc_ch == 'x' {
			c.pos += 1
			val, hex_ok := consume_js_hex_n(&c, 2)
			if !hex_ok {
				return false
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), val, .Hexadecimal, unicode_mode, a)
			continue
		}

		if esc_ch == 'u' {
			val, u_ok := consume_js_unicode_escape(&c)
			if !u_ok {
				return false
			}
			reader_handle_constructor_cp(r, start, u32(c.pos), val, .Unicode, unicode_mode, a)
			continue
		}

		// Any other escape (e.g. `\1`..`\9`) has no cooked value in untagged templates.
		return false
	}
	return false
}
