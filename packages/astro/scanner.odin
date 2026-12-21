#+vet explicit-allocators
package mimir_astro

import "base:intrinsics"
import "core:simd"
import "core:unicode"
import "core:unicode/utf8"
import "mimir:arena"
import sp "mimir:span"
import html "../html"

// Lightweight byte cursor over an Astro source string with host-offset span projection.
Scanner :: struct {
	src:         string,
	pos:         int,
	end:         int,
	base_offset: u32,
}

@(require_results)
scanner_init :: proc "contextless" (src: string, base_offset: u32) -> Scanner {
	return Scanner{
		src         = src,
		pos         = 0,
		end         = len(src),
		base_offset = base_offset,
	}
}

@(require_results)
sc_at_eof :: #force_inline proc "contextless" (s: ^Scanner) -> bool {
	return s.pos >= s.end
}

@(require_results)
sc_peek :: #force_inline proc "contextless" (s: ^Scanner, offset := 0) -> u8 #no_bounds_check {
	idx := s.pos + offset
	if idx < 0 || idx >= s.end {
		return 0
	}
	return s.src[idx]
}

@(require_results)
sc_host_offset :: #force_inline proc "contextless" (s: ^Scanner, local_pos: int) -> u32 {
	return s.base_offset + u32(local_pos)
}

@(require_results)
sc_span :: #force_inline proc "contextless" (s: ^Scanner, start, end: int) -> sp.Span {
	return sp.from_bounds(s.base_offset + u32(start), s.base_offset + u32(end))
}

@(require_results)
sc_starts_with :: #force_inline proc "contextless" (s: ^Scanner, lit: string) -> bool #no_bounds_check {
	if s.pos + len(lit) > s.end {
		return false
	}
	return s.src[s.pos:s.pos + len(lit)] == lit
}

@(require_results)
sc_starts_with_ci :: #force_inline proc "contextless" (s: ^Scanner, lit: string) -> bool #no_bounds_check {
	if s.pos + len(lit) > s.end {
		return false
	}
	return html.ascii_eq_ignore_case(s.src[s.pos:s.pos + len(lit)], lit)
}

// Skip HTML/ASCII whitespace with O(1) 0-space and 1-space fast paths before entering SIMD.
sc_skip_ws :: #force_inline proc "contextless" (s: ^Scanner) #no_bounds_check {
	pos := s.pos
	end := s.end
	if pos >= end {
		return
	}
	raw := raw_data(s.src)
	b0 := raw[pos]
	if b0 > ' ' {
		return
	}
	if b0 == ' ' {
		pos += 1
		if pos >= end || raw[pos] > ' ' {
			s.pos = pos
			return
		}
		s.pos = html.simd_skip_html_ws(s.src, pos, end)
		return
	}
	if html.is_html_whitespace(b0) {
		s.pos = html.simd_skip_html_ws(s.src, pos + 1, end)
	}
}

// Fast 0/1-space whitespace skip returning new offset (avoids non-inlined SIMD call on common 0-ws sites).
@(require_results)
fast_skip_ws_at :: #force_inline proc "contextless" (src: string, pos, end: int) -> int #no_bounds_check {
	if pos >= end {
		return pos
	}
	raw := raw_data(src)
	b0 := raw[pos]
	if b0 > ' ' {
		return pos
	}
	if b0 == ' ' {
		p1 := pos + 1
		if p1 >= end || raw[p1] > ' ' {
			return p1
		}
		return html.simd_skip_html_ws(src, p1, end)
	}
	if html.is_html_whitespace(b0) {
		return html.simd_skip_html_ws(src, pos + 1, end)
	}
	return pos
}

// Single-pass 256-byte LUT for Astro tag & attribute name scanning.
NAME_FLAG_TAG_STOP  :: u8(1 << 0)
NAME_FLAG_ATTR_STOP :: u8(1 << 1)
NAME_FLAG_UPPER     :: u8(1 << 2)
NAME_FLAG_COLON     :: u8(1 << 3)
NAME_FLAG_DOT       :: u8(1 << 4)
NAME_FLAG_HYPHEN    :: u8(1 << 5)

@(rodata)
ASTRO_NAME_LUT := [256]u8{
	0           = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	' '         = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'\t'        = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'\n'        = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'\r'        = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'\f'        = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'/'         = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'>'         = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'<'         = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'{'         = NAME_FLAG_TAG_STOP | NAME_FLAG_ATTR_STOP,
	'='         = NAME_FLAG_ATTR_STOP,
	'"'         = NAME_FLAG_ATTR_STOP,
	'\''        = NAME_FLAG_ATTR_STOP,
	'}'         = NAME_FLAG_ATTR_STOP,
	'A' ..= 'Z' = NAME_FLAG_UPPER,
	':'         = NAME_FLAG_COLON,
	'.'         = NAME_FLAG_DOT,
	'-'         = NAME_FLAG_HYPHEN,
}

// Single-pass tag-name scan returning end offset and accumulated ASCII feature flags.
@(require_results)
scan_tag_name_fast :: #force_inline proc "contextless" (src: string, start, end: int) -> (name_end: int, flags: u8) #no_bounds_check {
	raw := raw_data(src)
	i := start
	f: u8 = 0
	for i < end {
		fl := ASTRO_NAME_LUT[raw[i]]
		if (fl & NAME_FLAG_TAG_STOP) != 0 {
			break
		}
		f |= fl
		i += 1
	}
	return i, f
}

// Single-pass attribute-name scan returning end offset and accumulated ASCII feature flags.
@(require_results)
scan_attr_name_fast :: #force_inline proc "contextless" (src: string, start, end: int) -> (name_end: int, flags: u8) #no_bounds_check {
	raw := raw_data(src)
	i := start
	f: u8 = 0
	for i < end {
		fl := ASTRO_NAME_LUT[raw[i]]
		if (fl & NAME_FLAG_ATTR_STOP) != 0 {
			break
		}
		f |= fl
		i += 1
	}
	return i, f
}

// =============================================================================
// Identifier, Tag Name, Element & Directive Classification Helpers
// =============================================================================

@(require_results)
is_js_ident_start_at :: proc(src: string, pos: int) -> bool #no_bounds_check {
	if pos < 0 || pos >= len(src) {
		return false
	}
	b := src[pos]
	if b < 0x80 {
		return html.is_ascii_alpha(b) || b == '_' || b == '$'
	}
	r, _ := utf8.decode_rune_in_string(src[pos:])
	return r != utf8.RUNE_ERROR && unicode.is_letter(r)
}

@(require_results)
is_js_ident_continue_at :: proc(src: string, pos: int) -> bool #no_bounds_check {
	if pos < 0 || pos >= len(src) {
		return false
	}
	b := src[pos]
	if b < 0x80 {
		return html.is_ascii_alnum(b) || b == '_' || b == '$'
	}
	r, _ := utf8.decode_rune_in_string(src[pos:])
	return r != utf8.RUNE_ERROR && (unicode.is_letter(r) || unicode.is_digit(r) || unicode.is_number(r))
}

// Return true iff `b` terminates an Astro HTML/component tag name.
@(require_results)
is_tag_name_stop :: #force_inline proc "contextless" (b: u8) -> bool {
	return html.is_html_whitespace(b) || b == '/' || b == '>' || b == '<' || b == '{' || b == 0
}

// Return true iff `b` terminates an Astro attribute / directive name before `=`, ws, `/`, `>`, `{`.
@(require_results)
is_attr_name_stop :: #force_inline proc "contextless" (b: u8) -> bool {
	return html.is_html_whitespace(b) || b == '=' || b == '/' || b == '>' || b == '<' || b == '"' || b == '\'' || b == '{' || b == '}' || b == 0
}

// Return true iff `lower_tag` is an Astro void element (HTML5 void + legacy `command`/`keygen` + `selectedcontent`).
@(require_results)
is_astro_void_element :: proc "contextless" (lower_tag: string) -> bool {
	if html.is_void_element(lower_tag) {
		return true
	}
	return lower_tag == "command" || lower_tag == "keygen" || lower_tag == "selectedcontent"
}

// Return true iff `lower_tag` has pure raw text content in Astro (no nested tags, no `{expr}`).
@(require_results)
is_astro_raw_tag :: proc "contextless" (lower_tag: string) -> bool {
	switch lower_tag {
	case "iframe", "noembed", "noframes", "plaintext", "xmp":
		return true
	}
	return false
}

// Return true iff `lower_tag` is RCDATA with `{expr}` interpolation support (`<title>`, `<textarea>`).
@(require_results)
is_astro_rcdata_tag :: proc "contextless" (lower_tag: string) -> bool {
	return lower_tag == "title" || lower_tag == "textarea"
}

// Return true iff `lower_tag` creates a non-hoistable context for nested `<script>` / `<style>`.
@(require_results)
is_non_hoistable_container :: proc "contextless" (lower_tag: string) -> bool {
	return lower_tag == "svg" || lower_tag == "noscript" || lower_tag == "template"
}

// Classify whether `name` is an Astro Component:
// starts with ASCII `A-Z`, or contains `.`, or contains `:` (e.g. `<Card>`, `<Fragment>`, `<ns.Comp>`, `<svg:g>`).
@(require_results)
classify_component_name :: proc "contextless" (
	name: string,
) -> (is_comp: bool, is_fragment_named: bool, is_member_expr: bool) #no_bounds_check {
	if len(name) == 0 {
		return false, false, false
	}
	if name == "Fragment" {
		return true, true, false
	}
	has_dot := false
	has_colon := false
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '.' {
			has_dot = true
		} else if c == ':' {
			has_colon = true
		}
	}
	starts_upper := html.is_ascii_upper(name[0])
	if starts_upper || has_dot || has_colon {
		return true, false, has_dot
	}
	return false, false, false
}

// Classify an Astro built-in directive attribute name (`class:list`, `set:html`, `set:text`,
// `client:*`, `server:defer`, `transition:*`, `is:raw`, `is:inline`, `is:global`, `define:vars`).
// Other colon attributes (`xlink:href`, `xml:lang`, `x-on:click`, `:class`) return `ok = false`.
@(require_results)
classify_astro_directive :: proc "contextless" (
	name: string,
) -> (prefix: Directive_Prefix, sub_name: string, ok: bool) #no_bounds_check {
	colon := -1
	for i in 0 ..< len(name) {
		if name[i] == ':' {
			colon = i
			break
		}
	}
	if colon <= 0 || colon + 1 >= len(name) {
		return .Class_List, "", false
	}
	head := name[:colon]
	tail := name[colon + 1:]

	switch head {
	case "class":
		if tail == "list" {
			return .Class_List, tail, true
		}
	case "set":
		if tail == "html" {
			return .Set_Html, tail, true
		}
		if tail == "text" {
			return .Set_Text, tail, true
		}
	case "client":
		return .Client, tail, true
	case "server":
		if tail == "defer" {
			return .Server_Defer, tail, true
		}
	case "transition":
		return .Transition, tail, true
	case "is":
		switch tail {
		case "raw":
			return .Is_Raw, tail, true
		case "inline":
			return .Is_Inline, tail, true
		case "global":
			return .Is_Global, tail, true
		}
	case "define":
		if tail == "vars" {
			return .Define_Vars, tail, true
		}
	}
	return .Class_List, "", false
}

// Zero-copy lowercase conversion into `a` using `html.simd_find_uppercase`.
@(require_results)
ascii_lower_in_arena :: proc(a: ^arena.Arena, s: string) -> (lower: string, oom: bool) #no_bounds_check {
	first_up := html.simd_find_uppercase(s, 0, len(s))
	if first_up >= len(s) {
		return s, false
	}
	if a == nil {
		return s, true
	}
	buf, err := arena.alloc_slice(a, u8, len(s))
	if err != nil {
		return s, true
	}
	for i in 0 ..< first_up {
		buf[i] = s[i]
	}
	for i in first_up ..< len(s) {
		buf[i] = html.ascii_to_lower(s[i])
	}
	return string(buf), false
}

// =============================================================================
// Frontmatter Fence Scanner (JS Strings, Templates, Comments, Regex-Aware)
// =============================================================================

MAX_SCANNER_RECURSION_DEPTH :: 256

Frontmatter_Scan_Result :: struct {
	content_start:            int,
	content_end:              int,
	close_start:              int,
	close_end:                int,
	has_close:                bool,
	unterminated_comment:     bool,
	unterminated_comment_pos: int,
}

// Return true iff `src[pos:]` starts with an exact 3-dash fence `---` (not 4+ dashes).
@(require_results)
is_exact_fence_at :: proc "contextless" (src: string, pos, end: int) -> bool #no_bounds_check {
	if pos < 0 || pos + 3 > end {
		return false
	}
	if src[pos] != '-' || src[pos + 1] != '-' || src[pos + 2] != '-' {
		return false
	}
	if pos + 3 < end && src[pos + 3] == '-' {
		return false
	}
	return true
}

@(private = "file", require_results)
_js_keyword_allows_regex :: proc "contextless" (ident: string) -> bool {
	switch ident {
	case "return", "case", "throw", "in", "instanceof", "typeof", "void",
	     "delete", "new", "of", "await", "yield", "else", "do", "export",
	     "default", "extends":
		return true
	}
	return false
}

// Skip a JS regex literal starting at `src[start] == '/'`.
// Returns exclusive end position (after closing `/` + regex flags, or at newline/EOF if unterminated).
@(private = "file", require_results)
_skip_js_regex :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start + 1
	in_class := false
	for i < end {
		c := src[i]
		if c == '\\' && i + 1 < end {
			if src[i + 1] == '\n' || src[i + 1] == '\r' {
				return i + 1
			}
			i += 2
			continue
		}
		if c == '\n' || c == '\r' {
			return i
		}
		if c == '[' {
			in_class = true
			i += 1
			continue
		}
		if c == ']' {
			in_class = false
			i += 1
			continue
		}
		if c == '/' && !in_class {
			i += 1
			// Consume regex flags (e.g. `gimsuvy`).
			for i < end && html.is_ascii_alpha(src[i]) {
				i += 1
			}
			return i
		}
		i += 1
	}
	return end
}

// Return true iff a `)` at `rparen_pos` closes a control-flow header (`if (...)`, `while (...)`,
// `for (...)`, `with (...)`) so a following `/` begins a regex literal rather than division.
@(private = "file", require_results)
_rparen_allows_regex :: proc "contextless" (src: string, region_start: int, rparen_pos: int) -> bool #no_bounds_check {
	raw := raw_data(src)
	depth := 1
	k := rparen_pos - 1
	for k >= region_start {
		c := raw[k]
		if c == '\'' || c == '"' {
			// Skip backward over simple quoted string literal (respecting backslash escapes).
			quote := c
			k -= 1
			for k >= region_start {
				if raw[k] == quote {
					bs := 0
					p := k - 1
					for p >= region_start && raw[p] == '\\' {
						bs += 1
						p -= 1
					}
					if (bs & 1) == 0 {
						break
					}
				}
				k -= 1
			}
			k -= 1
			continue
		}
		if c == ')' {
			depth += 1
		} else if c == '(' {
			depth -= 1
			if depth == 0 {
				break
			}
		}
		k -= 1
	}
	if depth != 0 || k <= region_start {
		return false
	}

	// Inspect the identifier immediately preceding the matching `(`.
	p := k - 1
	for p >= region_start && html.is_html_whitespace(raw[p]) {
		p -= 1
	}
	if p < region_start || !(html.is_ascii_alnum(raw[p]) || raw[p] == '_' || raw[p] == '$') {
		return false
	}
	ident_end := p + 1
	for p > region_start && (html.is_ascii_alnum(raw[p - 1]) || raw[p - 1] == '_' || raw[p - 1] == '$') {
		p -= 1
	}
	kw := src[p:ident_end]
	if kw != "if" && kw != "while" && kw != "for" && kw != "with" {
		return false
	}

	// Reject member calls like `obj.if(...) / 2` or `obj.for(...) / 2`.
	q := p - 1
	for q >= region_start && html.is_html_whitespace(raw[q]) {
		q -= 1
	}
	if q >= region_start && raw[q] == '.' {
		return false
	}
	return true
}

// Determine whether a `/` at `slash_pos` starts a JS regex literal vs division operator
// by inspecting only the single token immediately preceding `slash_pos` (lazy backward check).
@(private = "file", require_results)
_backward_allows_regex :: proc "contextless" (
	src: string,
	region_start: int,
	slash_pos: int,
	comment_run_start: int,
	comment_run_end: int,
	last_lit_end: int,
) -> bool #no_bounds_check {
	raw := raw_data(src)
	j := slash_pos - 1
	for j >= region_start {
		// Skip whitespace backward.
		for j >= region_start && html.is_html_whitespace(raw[j]) {
			j -= 1
		}
		if j < region_start {
			return true
		}
		// Jump back across the most recent skipped comment run if we landed right at its end.
		if comment_run_end > 0 && j + 1 == comment_run_end {
			j = comment_run_start - 1
			continue
		}
		// If we landed right at the end of a string / template / regex literal, `/` is division.
		if last_lit_end > 0 && j + 1 == last_lit_end {
			return false
		}
		b := raw[j]
		switch b {
		case ')':
			return _rparen_allows_regex(src, region_start, j)
		case ']', '}':
			return false
		case '+':
			return !(j > region_start && raw[j - 1] == '+')
		case '-':
			return !(j > region_start && raw[j - 1] == '-')
		case '(', '[', '{', ',', ';', ':', '?', '=', '!', '&', '|', '^', '~', '*', '%', '<', '>', '/':
			return true
		case:
			if html.is_ascii_alnum(b) || b == '_' || b == '$' {
				tok_end := j + 1
				for j > region_start && (html.is_ascii_alnum(raw[j - 1]) || raw[j - 1] == '_' || raw[j - 1] == '$') {
					j -= 1
				}
				if html.is_ascii_digit(raw[j]) {
					return false
				}
				return _js_keyword_allows_regex(src[j:tok_end])
			}
			return true
		}
	}
	return true
}

@(private = "file", require_results)
_simd_find_fm_delim :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	raw := raw_data(src)
	if i + 16 <= end {
		v_dash := simd.u8x16('-')
		v_sl := simd.u8x16('/')
		v_sq := simd.u8x16('\'')
		v_dq := simd.u8x16('"')
		v_bt := simd.u8x16('`')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_dash) |
				simd.lanes_eq(chunk, v_sl) |
				simd.lanes_eq(chunk, v_sq) |
				simd.lanes_eq(chunk, v_dq) |
				simd.lanes_eq(chunk, v_bt)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '-' || b == '/' || b == '\'' || b == '"' || b == '`' {
			return i
		}
		i += 1
	}
	return end
}

@(private = "file", require_results)
_simd_find_script_delim :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt := simd.u8x16('<')
		v_sl := simd.u8x16('/')
		v_sq := simd.u8x16('\'')
		v_dq := simd.u8x16('"')
		v_bt := simd.u8x16('`')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_sl) |
				simd.lanes_eq(chunk, v_sq) |
				simd.lanes_eq(chunk, v_dq) |
				simd.lanes_eq(chunk, v_bt)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '/' || b == '\'' || b == '"' || b == '`' {
			return i
		}
		i += 1
	}
	return end
}

@(private = "file", require_results)
_simd_skip_js_string :: proc "contextless" (src: string, start, end: int, quote: u8) -> int #no_bounds_check {
	i := start + 1
	raw := raw_data(src)
	v_q := simd.u8x16(quote)
	v_bs := simd.u8x16('\\')
	v_nl := simd.u8x16('\n')
	v_cr := simd.u8x16('\r')
	for i < end {
		if i + 16 <= end {
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_q) |
					simd.lanes_eq(chunk, v_bs) |
					simd.lanes_eq(chunk, v_nl) |
					simd.lanes_eq(chunk, v_cr)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					i += int(intrinsics.count_trailing_zeros(mask))
					break
				}
				i += 16
			}
			if i >= end {
				return end
			}
		}
		c := raw[i]
		if c == '\\' && i + 1 < end {
			i += 2
			continue
		}
		if c == quote {
			return i + 1
		}
		if c == '\n' || c == '\r' {
			return i
		}
		i += 1
	}
	return end
}

// Scan frontmatter body starting immediately after the opening `---` until the closing `---`.
// Uses 16-byte SIMD delimiter scanning and lazy backward regex-vs-division detection.
@(require_results)
scan_frontmatter_body :: proc "contextless" (src: string, start, end: int) -> Frontmatter_Scan_Result #no_bounds_check {
	i := start
	raw := raw_data(src)
	comment_run_start := -1
	comment_run_end := -1
	last_lit_end := -1

	for i < end {
		i = _simd_find_fm_delim(src, i, end)
		if i >= end {
			break
		}
		b := raw[i]

		if b == '-' {
			dash_start := i
			for i < end && raw[i] == '-' {
				i += 1
			}
			if i - dash_start == 3 {
				// Closing `---` fence must occupy its own line:
				// (1) all bytes from start-of-line to `dash_start` are horizontal whitespace (' ' / '\t')
				// (2) all bytes from `dash_start + 3` to `\n`/`\r`/EOF are horizontal whitespace (' ' / '\t')
				bol_ok := true
				k := dash_start - 1
				for k >= 0 {
					c := raw[k]
					if c == '\n' || c == '\r' {
						break
					}
					if c != ' ' && c != '\t' {
						bol_ok = false
						break
					}
					k -= 1
				}
				if bol_ok {
					eol_ok := true
					j := i
					for j < end {
						c := raw[j]
						if c == '\n' || c == '\r' {
							break
						}
						if c != ' ' && c != '\t' {
							eol_ok = false
							break
						}
						j += 1
					}
					if eol_ok {
						return Frontmatter_Scan_Result{
							content_start = start,
							content_end   = dash_start,
							close_start   = dash_start,
							close_end     = i,
							has_close     = true,
						}
					}
				}
			}
			continue
		}

		if b == '\'' || b == '"' {
			i = _simd_skip_js_string(src, i, end, b)
			last_lit_end = i
			continue
		}

		if b == '`' {
			i, _ = scan_template_literal(src, i, end, 0)
			last_lit_end = i
			continue
		}

		// Slash: line comment, block comment, regex literal, or division operator.
		if i + 1 < end && raw[i + 1] == '/' {
			c_start := i
			i += 2
			for i < end && raw[i] != '\n' && raw[i] != '\r' {
				i += 1
			}
			// Extend previous comment run if only ws separated them.
			ws_only := comment_run_end >= 0 && fast_skip_ws_at(src, comment_run_end, c_start) == c_start
			if !ws_only {
				comment_run_start = c_start
			}
			comment_run_end = i
			continue
		}
		if i + 1 < end && raw[i + 1] == '*' {
			c_start := i
			i += 2
			closed := false
			for i + 1 < end {
				if raw[i] == '*' && raw[i + 1] == '/' {
					i += 2
					closed = true
					break
				}
				i += 1
			}
			if !closed {
				return Frontmatter_Scan_Result{
					content_start            = start,
					content_end              = end,
					close_start              = end,
					close_end                = end,
					has_close                = false,
					unterminated_comment     = true,
					unterminated_comment_pos = c_start,
				}
			}
			ws_only := comment_run_end >= 0 && fast_skip_ws_at(src, comment_run_end, c_start) == c_start
			if !ws_only {
				comment_run_start = c_start
			}
			comment_run_end = i
			continue
		}

		if _backward_allows_regex(src, start, i, comment_run_start, comment_run_end, last_lit_end) {
			i = _skip_js_regex(src, i, end)
			last_lit_end = i
		} else {
			i += 1
		}
	}

	return Frontmatter_Scan_Result{
		content_start = start,
		content_end   = end,
		close_start   = end,
		close_end     = end,
		has_close     = false,
	}
}

// =============================================================================
// SIMD Template Text & Attribute Value Scanners (Fused `&`/`\r` Entity Tracking)
// =============================================================================

// Scan forward in `src[start:end]` for the next Astro template stop byte:
// `'<'`, `'{'` (when `allow_expr`), or `'}'` (when `stop_on_rbrace`),
// while simultaneously tracking whether `'&'` or `'\r'` appeared (to skip `decode_html_entities`).
@(require_results)
simd_find_astro_text_stop_with_ent :: proc "contextless" (
	src: string,
	start, end: int,
	allow_expr: bool,
	stop_on_rbrace: bool,
) -> (stop_pos: int, needs_decode: bool) #no_bounds_check {
	i := start
	if i >= end {
		return end, false
	}
	raw := raw_data(src)
	ent_seen: u32 = 0

	if i + 16 <= end {
		v_lt := simd.u8x16('<')
		v_amp := simd.u8x16('&')
		v_cr := simd.u8x16('\r')
		if allow_expr && !stop_on_rbrace {
			v_lb := simd.u8x16('{')
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit := simd.lanes_eq(chunk, v_lt) | simd.lanes_eq(chunk, v_lb)
				ent := simd.lanes_eq(chunk, v_amp) | simd.lanes_eq(chunk, v_cr)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := intrinsics.count_trailing_zeros(mask)
					if tz > 0 {
						em := transmute(u16)simd.extract_msbs(ent)
						before_mask := (u16(1) << tz) - 1
						ent_seen |= u32(em & before_mask)
					}
					return i + int(tz), ent_seen != 0
				}
				ent_seen |= u32(transmute(u16)simd.extract_msbs(ent))
				i += 16
			}
		} else if allow_expr && stop_on_rbrace {
			v_lb := simd.u8x16('{')
			v_rb := simd.u8x16('}')
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit := simd.lanes_eq(chunk, v_lt) | simd.lanes_eq(chunk, v_lb) | simd.lanes_eq(chunk, v_rb)
				ent := simd.lanes_eq(chunk, v_amp) | simd.lanes_eq(chunk, v_cr)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := intrinsics.count_trailing_zeros(mask)
					if tz > 0 {
						em := transmute(u16)simd.extract_msbs(ent)
						before_mask := (u16(1) << tz) - 1
						ent_seen |= u32(em & before_mask)
					}
					return i + int(tz), ent_seen != 0
				}
				ent_seen |= u32(transmute(u16)simd.extract_msbs(ent))
				i += 16
			}
		} else if !allow_expr && stop_on_rbrace {
			v_rb := simd.u8x16('}')
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit := simd.lanes_eq(chunk, v_lt) | simd.lanes_eq(chunk, v_rb)
				ent := simd.lanes_eq(chunk, v_amp) | simd.lanes_eq(chunk, v_cr)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := intrinsics.count_trailing_zeros(mask)
					if tz > 0 {
						em := transmute(u16)simd.extract_msbs(ent)
						before_mask := (u16(1) << tz) - 1
						ent_seen |= u32(em & before_mask)
					}
					return i + int(tz), ent_seen != 0
				}
				ent_seen |= u32(transmute(u16)simd.extract_msbs(ent))
				i += 16
			}
		} else {
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit := simd.lanes_eq(chunk, v_lt)
				ent := simd.lanes_eq(chunk, v_amp) | simd.lanes_eq(chunk, v_cr)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := intrinsics.count_trailing_zeros(mask)
					if tz > 0 {
						em := transmute(u16)simd.extract_msbs(ent)
						before_mask := (u16(1) << tz) - 1
						ent_seen |= u32(em & before_mask)
					}
					return i + int(tz), ent_seen != 0
				}
				ent_seen |= u32(transmute(u16)simd.extract_msbs(ent))
				i += 16
			}
		}
	}

	for i < end {
		b := raw[i]
		if b == '<' || (allow_expr && b == '{') || (stop_on_rbrace && b == '}') {
			return i, ent_seen != 0
		}
		if b == '&' || b == '\r' {
			ent_seen = 1
		}
		i += 1
	}
	return end, ent_seen != 0
}

// Backwards-compatible wrapper for callers that only need the stop offset.
@(require_results)
simd_find_astro_text_stop :: #force_inline proc "contextless" (
	src: string,
	start, end: int,
	allow_expr: bool,
	stop_on_rbrace: bool,
) -> int #no_bounds_check {
	stop, _ := simd_find_astro_text_stop_with_ent(src, start, end, allow_expr, stop_on_rbrace)
	return stop
}

// Scan a quoted attribute value starting right after the opening `quote` (`"` or `'`),
// returning `val_end`, `closed`, and whether `&` or `\r` appeared in `src[start:val_end]`.
@(require_results)
simd_scan_quoted_attr :: proc "contextless" (
	src: string,
	start, end: int,
	quote: u8,
) -> (val_end: int, closed: bool, needs_decode: bool) #no_bounds_check {
	i := start
	raw := raw_data(src)
	ent_seen: u32 = 0
	if i + 16 <= end {
		v_q := simd.u8x16(quote)
		v_amp := simd.u8x16('&')
		v_cr := simd.u8x16('\r')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit := simd.lanes_eq(chunk, v_q)
			ent := simd.lanes_eq(chunk, v_amp) | simd.lanes_eq(chunk, v_cr)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				tz := intrinsics.count_trailing_zeros(mask)
				if tz > 0 {
					em := transmute(u16)simd.extract_msbs(ent)
					before_mask := (u16(1) << tz) - 1
					ent_seen |= u32(em & before_mask)
				}
				return i + int(tz), true, ent_seen != 0
			}
			ent_seen |= u32(transmute(u16)simd.extract_msbs(ent))
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == quote {
			return i, true, ent_seen != 0
		}
		if b == '&' || b == '\r' {
			ent_seen = 1
		}
		i += 1
	}
	return end, false, ent_seen != 0
}

// =============================================================================
// Raw / Script / Style Close-Tag Scanners
// =============================================================================

// Find the next `</tag_name\s*>` starting at `start`.
@(require_results)
scan_rawtext_close_tag :: proc "contextless" (
	src: string,
	start, end: int,
	tag_name: string,
	case_sensitive := false,
) -> (close_start: int, close_end: int, found: bool) #no_bounds_check {
	tlen := len(tag_name)
	i := start
	for i < end {
		i = html.simd_find_rawtext_lt(src, i, end)
		if i >= end {
			break
		}
		if src[i] == '<' && i + 2 + tlen <= end && src[i + 1] == '/' {
			cand := src[i + 2:i + 2 + tlen]
			matched := (cand == tag_name) if case_sensitive else html.ascii_eq_ignore_case(cand, tag_name)
			if matched {
				j := i + 2 + tlen
				if j < end && (html.is_html_whitespace(src[j]) || src[j] == '>' || src[j] == '/') {
					j = html.simd_skip_html_ws(src, j, end)
					if j < end && src[j] == '>' {
						return i, j + 1, true
					}
				}
			}
		}
		i += 1
	}
	return end, end, false
}

// Find the next `</script\s*>` starting at `start` (ASCII case-insensitive), skipping JS strings,
// template literals (including `${...}`), `//` line comments, `/* */` block comments, and regexes
// Find the next `</script\s*>` starting at `start` (ASCII case-insensitive),
// using 16-byte SIMD delimiter scanning and lazy backward regex-vs-division detection.
@(require_results)
scan_script_close_tag :: proc "contextless" (
	src: string,
	start, end: int,
) -> (close_start: int, close_end: int, found: bool) #no_bounds_check {
	i := start
	raw := raw_data(src)
	comment_run_start := -1
	comment_run_end := -1
	last_lit_end := -1

	for i < end {
		i = _simd_find_script_delim(src, i, end)
		if i >= end {
			break
		}
		b := raw[i]
		switch b {
		case '<':
			if i + 8 <= end && raw[i + 1] == '/' && html.ascii_eq_ignore_case(src[i + 2:i + 8], "script") {
				j := i + 8
				if j < end && (html.is_html_whitespace(raw[j]) || raw[j] == '>' || raw[j] == '/') {
					j = fast_skip_ws_at(src, j, end)
					if j < end && raw[j] == '>' {
						return i, j + 1, true
					}
				}
			}
			i += 1
		case '\'', '"':
			i = _simd_skip_js_string(src, i, end, b)
			last_lit_end = i
		case '`':
			i, _ = scan_template_literal(src, i, end, 0)
			last_lit_end = i
		case '/':
			if i + 1 < end && raw[i + 1] == '/' {
				c_start := i
				i += 2
				for i < end && raw[i] != '\n' && raw[i] != '\r' {
					i += 1
				}
				ws_only := comment_run_end >= 0 && fast_skip_ws_at(src, comment_run_end, c_start) == c_start
				if !ws_only {
					comment_run_start = c_start
				}
				comment_run_end = i
			} else if i + 1 < end && raw[i + 1] == '*' {
				c_start := i
				i += 2
				closed := false
				for i + 1 < end {
					if raw[i] == '*' && raw[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					i = end
				}
				ws_only := comment_run_end >= 0 && fast_skip_ws_at(src, comment_run_end, c_start) == c_start
				if !ws_only {
					comment_run_start = c_start
				}
				comment_run_end = i
			} else if _backward_allows_regex(src, start, i, comment_run_start, comment_run_end, last_lit_end) {
				i = _skip_js_regex(src, i, end)
				last_lit_end = i
			} else {
				i += 1
			}
		}
	}
	return end, end, false
}

@(private = "file", require_results)
_simd_find_style_delim :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt := simd.u8x16('<')
		v_sl := simd.u8x16('/')
		v_dq := simd.u8x16('"')
		v_sq := simd.u8x16('\'')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_sl) |
				simd.lanes_eq(chunk, v_dq) |
				simd.lanes_eq(chunk, v_sq)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '/' || b == '"' || b == '\'' {
			return i
		}
		i += 1
	}
	return end
}

// Find the next `</style\s*>` starting at `start` (ASCII case-insensitive), skipping CSS
// block comments (`/* ... */`) and quoted CSS string literals (`"..."`, `'...'`).
@(require_results)
scan_style_close_tag :: proc "contextless" (
	src: string,
	start, end: int,
) -> (close_start: int, close_end: int, found: bool) #no_bounds_check {
	i := start
	for i < end {
		i = _simd_find_style_delim(src, i, end)
		if i >= end {
			break
		}
		b := src[i]
		switch b {
		case '/':
			if i + 1 < end && src[i + 1] == '*' {
				i += 2
				closed := false
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					i = end
				}
			} else {
				i += 1
			}
		case '"', '\'':
			q := b
			i += 1
			for i < end {
				c := src[i]
				if c == '\\' && i + 1 < end {
					i += 2
					continue
				}
				if c == q {
					i += 1
					break
				}
				if c == '\n' || c == '\r' {
					break
				}
				i += 1
			}
		case '<':
			if i + 7 <= end && src[i + 1] == '/' && html.ascii_eq_ignore_case(src[i + 2:i + 7], "style") {
				j := i + 7
				if j < end && (html.is_html_whitespace(src[j]) || src[j] == '>' || src[j] == '/') {
					j = html.simd_skip_html_ws(src, j, end)
					if j < end && src[j] == '>' {
						return i, j + 1, true
					}
				}
			}
			i += 1
		case:
			i += 1
		}
	}
	return end, end, false
}

// =============================================================================
// Balanced Brace, Template Literal & Recovery Scanners
// =============================================================================

// Scan a balanced JS template literal starting at `src[start] == '`'`.
// Returns `(end_pos_after_closing_backtick, closed)`.
@(require_results)
scan_template_literal :: proc "contextless" (
	src: string,
	start, end: int,
	rec_depth: int = 0,
) -> (end_pos: int, closed: bool) #no_bounds_check {
	if rec_depth >= MAX_SCANNER_RECURSION_DEPTH || start >= end || src[start] != '`' {
		return end, false
	}
	i := start + 1
	for i < end {
		c := src[i]
		if c == '\\' && i + 1 < end {
			i += 2
			continue
		}
		if c == '`' {
			return i + 1, true
		}
		if c == '$' && i + 1 < end && src[i + 1] == '{' {
			close_pos, ok := find_matching_rbrace(src, i + 2, end, rec_depth + 1)
			if !ok {
				return end, false
			}
			i = close_pos + 1
			continue
		}
		i += 1
	}
	return end, false
}

// Scan forward from `start` (inside an already-opened `{`) to find the matching `}` at depth 0.
// Respects JS strings, template literals (including `${...}`), `//`, `/* */` comments.
@(require_results)
find_matching_rbrace :: proc "contextless" (
	src: string,
	start, end: int,
	rec_depth: int = 0,
) -> (close_pos: int, found: bool) #no_bounds_check {
	if rec_depth >= MAX_SCANNER_RECURSION_DEPTH {
		return end, false
	}
	depth := 1
	i := start
	for i < end {
		b := src[i]
		switch b {
		case '{':
			depth += 1
			i += 1
		case '}':
			depth -= 1
			if depth == 0 {
				return i, true
			}
			i += 1
		case '\'', '"':
			q := b
			i += 1
			for i < end {
				c := src[i]
				if c == '\\' && i + 1 < end {
					i += 2
					continue
				}
				if c == q {
					i += 1
					break
				}
				if c == '\n' || c == '\r' {
					break
				}
				i += 1
			}
		case '`':
			i, _ = scan_template_literal(src, i, end, rec_depth + 1)
		case '/':
			if i + 1 < end && src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
			} else if i + 1 < end && src[i + 1] == '*' {
				i += 2
				closed := false
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					i = end
				}
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return end, false
}

// Find matching `}` for error recovery while stopping early at `>` / `/>` inside tags
// if the brace is never closed on the same construct.
@(require_results)
recover_to_rbrace_or_stop :: proc "contextless" (
	src: string,
	start, end: int,
	in_tag: bool,
	rec_depth: int = 0,
) -> (stop_pos: int, found_rbrace: bool) #no_bounds_check {
	if rec_depth >= MAX_SCANNER_RECURSION_DEPTH {
		return end, false
	}
	depth := 1
	i := start
	for i < end {
		b := src[i]
		if depth == 1 && in_tag {
			if b == '>' || (b == '/' && i + 1 < end && src[i + 1] == '>') {
				return i, false
			}
		}
		switch b {
		case '{':
			depth += 1
			i += 1
		case '}':
			depth -= 1
			if depth == 0 {
				return i, true
			}
			i += 1
		case '\'', '"':
			q := b
			i += 1
			for i < end {
				c := src[i]
				if c == '\\' && i + 1 < end {
					i += 2
					continue
				}
				if c == q {
					i += 1
					break
				}
				if c == '\n' || c == '\r' {
					break
				}
				i += 1
			}
		case '`':
			i, _ = scan_template_literal(src, i, end, rec_depth + 1)
		case '/':
			if i + 1 < end && src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
			} else if i + 1 < end && src[i + 1] == '*' {
				i += 2
				closed := false
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					i = end
				}
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return end, false
}

// Lightweight lookahead at `src[lt_pos] == '<'` inside `{...}` to detect a TypeScript generic
// arrow function (`<T,>(x: T) => ...`, `<T extends Foo>(...) => ...`, `<T = X>(...) => ...`,
// `<const T>(...) => ...`) so it is routed to `mimir:parser` rather than implicit Astro markup.
@(require_results)
looks_like_ts_generic_arrow :: proc "contextless" (src: string, lt_pos, end: int) -> bool #no_bounds_check {
	if lt_pos >= end || src[lt_pos] != '<' {
		return false
	}
	// `<>` is always an Astro Fragment shorthand; `<!--` is an HTML comment.
	if lt_pos + 1 >= end || src[lt_pos + 1] == '>' || src[lt_pos + 1] == '!' || src[lt_pos + 1] == '/' {
		return false
	}

	i := lt_pos + 1
	angle_depth := 1
	has_comma := false
	has_extends := false
	has_default := false
	has_const := false

	// Skip leading ws inside `< ... >`.
	i = html.simd_skip_html_ws(src, i, end)
	if i + 6 <= end && src[i:i + 5] == "const" && html.is_html_whitespace(src[i + 5]) {
		has_const = true
	}

	steps := 0
	for i < end && angle_depth > 0 && steps < 512 {
		steps += 1
		c := src[i]
		switch c {
		case '<':
			angle_depth += 1
			i += 1
		case '>':
			angle_depth -= 1
			i += 1
		case '/':
			// Self-closing `/>` at depth 1 is definitely a tag, not a TS generic parameter list.
			if angle_depth == 1 && i + 1 < end && src[i + 1] == '>' {
				return false
			}
			i += 1
		case ',':
			if angle_depth == 1 {
				has_comma = true
			}
			i += 1
		case '=':
			if angle_depth == 1 && (i + 1 >= end || src[i + 1] != '>') {
				has_default = true
			}
			i += 1
		case '\'', '"':
			q := c
			i += 1
			for i < end && src[i] != q && src[i] != '\n' {
				if src[i] == '\\' && i + 1 < end {
					i += 2
					continue
				}
				i += 1
			}
			if i < end && src[i] == q {
				i += 1
			}
		case 'e':
			if angle_depth == 1 && i + 7 <= end && src[i:i + 7] == "extends" {
				prev_ok := i > lt_pos + 1 && html.is_html_whitespace(src[i - 1])
				next_ok := i + 7 < end && (html.is_html_whitespace(src[i + 7]) || src[i + 7] == '{' || src[i + 7] == '(' || src[i + 7] == '[')
				if prev_ok && next_ok {
					has_extends = true
				}
			}
			i += 1
		case:
			i += 1
		}
	}

	if angle_depth != 0 {
		return false
	}
	if !has_comma && !has_extends && !has_default && !has_const {
		return false
	}

	// Must be immediately followed (after optional ws) by `(`.
	i = html.simd_skip_html_ws(src, i, end)
	if i >= end || src[i] != '(' {
		return false
	}
	// Scan balanced `(...)` and confirm `=>` follows (optionally after `: ReturnType`).
	paren_depth := 1
	i += 1
	psteps := 0
	for i < end && paren_depth > 0 && psteps < 512 {
		psteps += 1
		c := src[i]
		switch c {
		case '(':
			paren_depth += 1
			i += 1
		case ')':
			paren_depth -= 1
			i += 1
		case '\'', '"':
			q := c
			i += 1
			for i < end && src[i] != q && src[i] != '\n' {
				if src[i] == '\\' && i + 1 < end {
					i += 2
					continue
				}
				i += 1
			}
			if i < end && src[i] == q {
				i += 1
			}
		case:
			i += 1
		}
	}
	if paren_depth != 0 {
		return false
	}
	i = html.simd_skip_html_ws(src, i, end)
	if i + 1 < end && src[i] == '=' && src[i + 1] == '>' {
		return true
	}
	// Allow optional return type annotation `: ... =>` before `{` or `}`.
	if i < end && src[i] == ':' {
		i += 1
		for i < end && psteps < 768 {
			psteps += 1
			if i + 1 < end && src[i] == '=' && src[i + 1] == '>' {
				return true
			}
			if src[i] == ';' || src[i] == '}' {
				break
			}
			i += 1
		}
	}
	return false
}
