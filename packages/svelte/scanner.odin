#+vet explicit-allocators
package mimir_svelte

import "base:intrinsics"
import "core:simd"
import "core:unicode"
import "core:unicode/utf8"
import "mimir:arena"
import sp "mimir:span"
import html "../html"

// Lightweight byte cursor over a Svelte source string with host-offset span projection.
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
sc_starts_with :: proc "contextless" (s: ^Scanner, lit: string) -> bool #no_bounds_check {
	if s.pos + len(lit) > s.end {
		return false
	}
	return s.src[s.pos:s.pos + len(lit)] == lit
}

@(require_results)
sc_starts_with_ci :: proc "contextless" (s: ^Scanner, lit: string) -> bool #no_bounds_check {
	if s.pos + len(lit) > s.end {
		return false
	}
	return html.ascii_eq_ignore_case(s.src[s.pos:s.pos + len(lit)], lit)
}

// Skip HTML/ASCII whitespace using the shared NEON/SIMD scanner from mimir_html.
sc_skip_ws :: #force_inline proc "contextless" (s: ^Scanner) {
	s.pos = html.simd_skip_html_ws(s.src, s.pos, s.end)
}

// Skip HTML whitespace plus JavaScript `// ...` and `/* ... */` comments inside Svelte opening tags (5.13+).
// Returns `(unterminated_comment, unterminated_start)`.
@(require_results)
sc_skip_tag_ws_and_comments :: proc "contextless" (s: ^Scanner) -> (unterminated: bool, comment_start: int) #no_bounds_check {
	for s.pos < s.end {
		s.pos = html.simd_skip_html_ws(s.src, s.pos, s.end)
		if s.pos + 1 >= s.end {
			break
		}
		if s.src[s.pos] == '/' && s.src[s.pos + 1] == '/' {
			// Line comment inside opening tag: skip until '\n' or '\r' or EOF.
			s.pos += 2
			for s.pos < s.end && s.src[s.pos] != '\n' && s.src[s.pos] != '\r' {
				s.pos += 1
			}
			continue
		}
		if s.src[s.pos] == '/' && s.src[s.pos + 1] == '*' {
			// Block comment inside opening tag: skip until `*/`.
			c_start := s.pos
			s.pos += 2
			closed := false
			for s.pos + 1 < s.end {
				if s.src[s.pos] == '*' && s.src[s.pos + 1] == '/' {
					s.pos += 2
					closed = true
					break
				}
				s.pos += 1
			}
			if !closed {
				s.pos = s.end
				return true, c_start
			}
			continue
		}
		break
	}
	return false, 0
}

// =============================================================================
// Identifier, Keyword, Tag Name & Directive Classification Helpers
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

// Match `kw` at `src[pos:]` followed by a JS identifier word boundary (next byte is NOT ident continue).
@(require_results)
match_keyword_boundary :: proc(src: string, pos: int, kw: string) -> bool #no_bounds_check {
	if pos < 0 || pos + len(kw) > len(src) {
		return false
	}
	if src[pos:pos + len(kw)] != kw {
		return false
	}
	next := pos + len(kw)
	if next >= len(src) {
		return true
	}
	return !is_js_ident_continue_at(src, next)
}

// Return true iff `b` terminates a Svelte HTML/component tag name.
@(require_results)
is_tag_name_stop :: #force_inline proc "contextless" (b: u8) -> bool {
	return html.is_html_whitespace(b) || b == '/' || b == '>' || b == '<' || b == '{' || b == 0
}

// Return true iff `b` terminates a Svelte attribute / directive name before `=`, whitespace, `/`, `>`, `{`, `}`.
@(require_results)
is_attr_name_stop :: #force_inline proc "contextless" (b: u8) -> bool {
	return html.is_html_whitespace(b) || b == '=' || b == '/' || b == '>' || b == '<' || b == '"' || b == '\'' || b == '{' || b == '}' || b == 0
}

// Return true iff `lower_tag` is one of Svelte's 16 void elements (14 HTML5 + legacy `command`, `keygen`).
@(require_results)
is_svelte_void_element :: proc "contextless" (lower_tag: string) -> bool {
	if html.is_void_element(lower_tag) {
		return true
	}
	return lower_tag == "command" || lower_tag == "keygen"
}

// Classify a `svelte:*` special element tag name.
@(require_results)
classify_svelte_meta_tag :: proc "contextless" (name: string) -> (kind: Svelte_Element_Kind, is_meta: bool) {
	if len(name) < 7 || name[:7] != "svelte:" {
		return .Unknown, false
	}
	sub := name[7:]
	switch sub {
	case "head":      return .Head, true
	case "window":    return .Window, true
	case "document":  return .Document, true
	case "body":      return .Body, true
	case "element":   return .Element, true
	case "boundary":  return .Boundary, true
	case "options":   return .Options, true
	case "component": return .Component, true
	case "fragment":  return .Fragment, true
	case "self":      return .Self, true
	}
	return .Unknown, true
}

// Classify whether `name` is a Svelte Component (Unicode uppercase start or dot-member chain).
@(require_results)
classify_component_name :: proc(name: string) -> (is_comp: bool, is_member: bool, is_store: bool) #no_bounds_check {
	if len(name) == 0 {
		return false, false, false
	}
	has_dot := false
	for i in 0 ..< len(name) {
		if name[i] == '.' {
			has_dot = true
			break
		}
	}
	b0 := name[0]
	store := b0 == '$'
	starts_upper := false
	if b0 < 0x80 {
		starts_upper = b0 >= 'A' && b0 <= 'Z'
	} else {
		r, _ := utf8.decode_rune_in_string(name)
		starts_upper = r != utf8.RUNE_ERROR && unicode.is_upper(r)
	}
	if starts_upper || has_dot || store {
		return true, has_dot, store
	}
	return false, false, false
}

// Classify a Svelte directive prefix (the slice strictly before `:`).
@(require_results)
classify_directive_prefix :: proc "contextless" (prefix: string) -> (kind: Directive_Kind, ok: bool) {
	switch prefix {
	case "on":         return .On, true
	case "bind":       return .Bind, true
	case "class":      return .Class, true
	case "style":      return .Style, true
	case "use":        return .Use, true
	case "transition": return .Transition, true
	case "in":         return .In, true
	case "out":        return .Out, true
	case "animate":    return .Animate, true
	case "let":        return .Let, true
	}
	return .On, false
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
// Early `<script lang="ts">` Pre-Scanner
// =============================================================================

// Fast pre-scan for any top-level `<script ... lang="ts"|"typescript">` tag before parsing
// template markup, skipping HTML comments (`<!-- ... -->`) and `<style>...</style>` bodies.
@(require_results)
prescan_has_typescript :: proc "contextless" (src: string) -> bool #no_bounds_check {
	n := len(src)
	i := 0
	for i < n {
		i = html.simd_find_rawtext_lt(src, i, n)
		if i >= n {
			break
		}
		if src[i] != '<' {
			i += 1
			continue
		}
		// Skip HTML comments `<!-- ... -->`.
		if i + 4 <= n && src[i:i + 4] == "<!--" {
			j := i + 4
			closed := false
			for j + 2 < n {
				j = html.simd_find_comment_dash(src, j, n)
				if j + 2 < n && src[j] == '-' && src[j + 1] == '-' && src[j + 2] == '>' {
					i = j + 3
					closed = true
					break
				}
				j += 1
			}
			if !closed {
				return false
			}
			continue
		}
		// Skip `<style ...>...</style>` so CSS content never false-matches.
		if i + 6 <= n && html.ascii_eq_ignore_case(src[i:i + 6], "<style") &&
		   (i + 6 == n || html.is_html_whitespace(src[i + 6]) || src[i + 6] == '>' || src[i + 6] == '/') {
			gt := _find_tag_gt(src, i + 6, n)
			if gt >= n {
				return false
			}
			_, close_end, found := scan_style_close_tag(src, gt + 1, n)
			if !found {
				return false
			}
			i = close_end
			continue
		}
		// Match `<script` followed by whitespace, `>`, or `/`.
		if i + 7 <= n && html.ascii_eq_ignore_case(src[i:i + 7], "<script") &&
		   (i + 7 == n || html.is_html_whitespace(src[i + 7]) || src[i + 7] == '>' || src[i + 7] == '/') {
			gt := _find_tag_gt(src, i + 7, n)
			if gt > i + 7 && _script_open_tag_has_ts(src[i + 7:gt]) {
				return true
			}
			if gt >= n {
				return false
			}
			_, close_end, found := scan_rawtext_close_tag(src, gt + 1, n, "script")
			if !found {
				return false
			}
			i = close_end
			continue
		}
		i += 1
	}
	return false
}

@(private = "file", require_results)
_skip_ws_and_js_comments :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	tmp := Scanner{src = src, pos = start, end = end}
	_, _ = sc_skip_tag_ws_and_comments(&tmp)
	return tmp.pos
}

@(private = "file", require_results)
_find_tag_gt :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	for i < end {
		b := src[i]
		if b == '>' {
			return i
		}
		if b == '"' || b == '\'' {
			q := b
			i += 1
			for i < end && src[i] != q {
				i += 1
			}
			if i < end {
				i += 1
			}
			continue
		}
		if b == '/' && i + 1 < end {
			if src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
				continue
			}
			if src[i + 1] == '*' {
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
					return end
				}
				continue
			}
		}
		i += 1
	}
	return end
}

@(private = "file", require_results)
_script_open_tag_has_ts :: proc "contextless" (attrs_slice: string) -> bool #no_bounds_check {
	n := len(attrs_slice)
	i := 0
	for i < n {
		i = _skip_ws_and_js_comments(attrs_slice, i, n)
		if i >= n {
			break
		}
		if attrs_slice[i] == '/' {
			i += 1
			continue
		}
		name_start := i
		for i < n && !html.is_html_whitespace(attrs_slice[i]) && attrs_slice[i] != '=' && attrs_slice[i] != '/' {
			i += 1
		}
		name := attrs_slice[name_start:i]
		i = _skip_ws_and_js_comments(attrs_slice, i, n)
		val := ""
		if i < n && attrs_slice[i] == '=' {
			i += 1
			i = _skip_ws_and_js_comments(attrs_slice, i, n)
			if i < n && (attrs_slice[i] == '"' || attrs_slice[i] == '\'') {
				q := attrs_slice[i]
				i += 1
				v_start := i
				for i < n && attrs_slice[i] != q {
					i += 1
				}
				val = attrs_slice[v_start:i]
				if i < n {
					i += 1
				}
			} else {
				v_start := i
				for i < n && !html.is_html_whitespace(attrs_slice[i]) && attrs_slice[i] != '/' {
					i += 1
				}
				val = attrs_slice[v_start:i]
			}
		}
		if html.ascii_eq_ignore_case(name, "lang") {
			// Trim ASCII whitespace around value.
			lo := 0
			hi := len(val)
			for lo < hi && html.is_html_whitespace(val[lo]) {
				lo += 1
			}
			for hi > lo && html.is_html_whitespace(val[hi - 1]) {
				hi -= 1
			}
			trimmed := val[lo:hi]
			if html.ascii_eq_ignore_case(trimmed, "ts") || html.ascii_eq_ignore_case(trimmed, "typescript") {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Rawtext Close-Tag Scanner (`</script>`, `</style>`, `</textarea>`, etc.)
// =============================================================================

// Find the next `</tag_name\s*>` starting at `start` (ASCII case-insensitive).
// Returns `(close_tag_start, close_tag_end_after_gt, found)`.
@(require_results)
scan_rawtext_close_tag :: proc "contextless" (
	src: string,
	start, end: int,
	lower_tag: string,
) -> (close_start: int, close_end: int, found: bool) #no_bounds_check {
	tlen := len(lower_tag)
	i := start
	for i < end {
		i = html.simd_find_rawtext_lt(src, i, end)
		if i >= end {
			break
		}
		if src[i] == '<' && i + 2 + tlen <= end && src[i + 1] == '/' {
			if html.ascii_eq_ignore_case(src[i + 2:i + 2 + tlen], lower_tag) {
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
// block comments (`/* ... */`) and quoted CSS string literals (`"..."`, `'...'`) so
// `/* </style> */` and `content: "</style>"` never terminate the `<style>` block prematurely.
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
// Balanced Brace Recovery Scanner (Strings, Templates, Comments, Regex-Safe)
// =============================================================================

// Maximum mutual-recursion depth for `find_matching_rbrace` <-> `_skip_template_literal`.
MAX_SCANNER_RECURSION_DEPTH :: 256

// Scan forward from `start` (inside an already-opened `{`) to find the matching `}` at depth 0.
// Respects JS string literals, template literals (including `${...}`), `//` and `/* */` comments.
// Returns `(pos_of_r_brace, true)` if found, or `(end, false)` on EOF or recursion depth cap.
@(require_results)
find_matching_rbrace :: proc "contextless" (src: string, start, end: int, rec_depth: int = 0) -> (close_pos: int, found: bool) #no_bounds_check {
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
			i = _skip_template_literal(src, i, end, rec_depth + 1)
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

@(private = "file", require_results)
_skip_template_literal :: proc "contextless" (src: string, start, end: int, rec_depth: int = 0) -> int #no_bounds_check {
	if rec_depth >= MAX_SCANNER_RECURSION_DEPTH {
		return end
	}
	i := start + 1 // skip opening '`'
	for i < end {
		c := src[i]
		if c == '\\' && i + 1 < end {
			i += 2
			continue
		}
		if c == '`' {
			return i + 1
		}
		if c == '$' && i + 1 < end && src[i + 1] == '{' {
			close_pos, ok := find_matching_rbrace(src, i + 2, end, rec_depth + 1)
			if !ok {
				return end
			}
			i = close_pos + 1
			continue
		}
		i += 1
	}
	return end
}

// Find a matching `}` for loose/error recovery while stopping early at `stop_quote` / `>` / `/>`
// if the brace is never closed on the same construct.
@(require_results)
recover_to_rbrace_or_stop :: proc "contextless" (
	src: string,
	start, end: int,
	in_tag: bool,
	stop_quote: u8 = 0,
	rec_depth: int = 0,
) -> (stop_pos: int, found_rbrace: bool) #no_bounds_check {
	if rec_depth >= MAX_SCANNER_RECURSION_DEPTH {
		return end, false
	}
	depth := 1
	i := start
	for i < end {
		b := src[i]
		if depth == 1 {
			if stop_quote != 0 && b == stop_quote {
				return i, false
			}
			if in_tag && (b == '>' || (b == '/' && i + 1 < end && src[i + 1] == '>')) {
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
			i = _skip_template_literal(src, i, end, rec_depth + 1)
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
