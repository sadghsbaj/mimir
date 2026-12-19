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

// Scan frontmatter body starting immediately after the opening `---` until the closing `---`.
// Properly skips JS strings (`'...'`, `"..."`), template literals (`` `...` `` with `${...}`),
// `// ...` line comments, `/* ... */` block comments, and `/.../` regex literals.
@(require_results)
scan_frontmatter_body :: proc "contextless" (src: string, start, end: int) -> Frontmatter_Scan_Result #no_bounds_check {
	i := start
	allows_regex := true

	for i < end {
		b := src[i]

		// Fast skip whitespace without changing `allows_regex`.
		if html.is_html_whitespace(b) {
			i = html.simd_skip_html_ws(src, i, end)
			continue
		}

		// Dash run: match exact 3-dash fence `---`, skip 4+ dashes completely.
		if b == '-' {
			dash_start := i
			for i < end && src[i] == '-' {
				i += 1
			}
			run_len := i - dash_start
			if run_len == 3 {
				return Frontmatter_Scan_Result{
					content_start = start,
					content_end   = dash_start,
					close_start   = dash_start,
					close_end     = i,
					has_close     = true,
				}
			}
			// `--` (decrement) disallows regex; `-` (minus) allows regex.
			allows_regex = run_len == 1
			continue
		}

		// Single/double-quoted JS string literal.
		if b == '\'' || b == '"' {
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
			allows_regex = false
			continue
		}

		// Template literal (multiline, `${...}` aware).
		if b == '`' {
			i, _ = scan_template_literal(src, i, end, 0)
			allows_regex = false
			continue
		}

		// Slash: line comment, block comment, regex literal, or division operator.
		if b == '/' {
			if i + 1 < end && src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
				continue
			}
			if i + 1 < end && src[i + 1] == '*' {
				c_start := i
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
				continue
			}
			if allows_regex {
				i = _skip_js_regex(src, i, end)
				allows_regex = false
				continue
			}
			i += 1
			allows_regex = true
			continue
		}

		// Identifiers / keywords update `allows_regex`.
		if html.is_ascii_alpha(b) || b == '_' || b == '$' {
			id_start := i
			i += 1
			for i < end && (html.is_ascii_alnum(src[i]) || src[i] == '_' || src[i] == '$') {
				i += 1
			}
			allows_regex = _js_keyword_allows_regex(src[id_start:i])
			continue
		}

		// Numbers disallow regex.
		if html.is_ascii_digit(b) {
			i += 1
			for i < end && (html.is_ascii_alnum(src[i]) || src[i] == '_' || src[i] == '.') {
				i += 1
			}
			allows_regex = false
			continue
		}

		switch b {
		case ')', ']', '}':
			allows_regex = false
			i += 1
		case '+':
			if i + 1 < end && src[i + 1] == '+' {
				allows_regex = false
				i += 2
			} else {
				allows_regex = true
				i += 1
			}
		case '(', '[', '{', ',', ';', ':', '?', '=', '!', '&', '|', '^', '~', '*', '%', '<', '>':
			allows_regex = true
			i += 1
		case:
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
// SIMD Template Text Scanner
// =============================================================================

// Scan forward in `src[start:end]` for the next Astro template stop byte:
// `'<'`, `'{'` (when `allow_expr`), or `'}'` (when `stop_on_rbrace`).
@(require_results)
simd_find_astro_text_stop :: proc "contextless" (
	src: string,
	start, end: int,
	allow_expr: bool,
	stop_on_rbrace: bool,
) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	if !allow_expr && !stop_on_rbrace {
		return html.simd_find_rawtext_lt(src, i, end)
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt := simd.u8x16('<')
		v_lb := simd.u8x16('{')
		v_rb := simd.u8x16('}')
		if allow_expr && stop_on_rbrace {
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_lt) |
					simd.lanes_eq(chunk, v_lb) |
					simd.lanes_eq(chunk, v_rb)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					return i + int(intrinsics.count_trailing_zeros(mask))
				}
				i += 16
			}
		} else if allow_expr {
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_lt) |
					simd.lanes_eq(chunk, v_lb)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					return i + int(intrinsics.count_trailing_zeros(mask))
				}
				i += 16
			}
		} else {
			for i + 16 <= end {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_lt) |
					simd.lanes_eq(chunk, v_rb)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					return i + int(intrinsics.count_trailing_zeros(mask))
				}
				i += 16
			}
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || (allow_expr && b == '{') || (stop_on_rbrace && b == '}') {
			return i
		}
		i += 1
	}
	return end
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
// so `</script>` inside JS literals/comments never terminates the `<script>` block prematurely.
@(require_results)
scan_script_close_tag :: proc "contextless" (
	src: string,
	start, end: int,
) -> (close_start: int, close_end: int, found: bool) #no_bounds_check {
	i := start
	allows_regex := true

	for i < end {
		b := src[i]
		if html.is_html_whitespace(b) {
			i = html.simd_skip_html_ws(src, i, end)
			continue
		}

		switch b {
		case '<':
			if i + 8 <= end && src[i + 1] == '/' && html.ascii_eq_ignore_case(src[i + 2:i + 8], "script") {
				j := i + 8
				if j < end && (html.is_html_whitespace(src[j]) || src[j] == '>' || src[j] == '/') {
					j = html.simd_skip_html_ws(src, j, end)
					if j < end && src[j] == '>' {
						return i, j + 1, true
					}
				}
			}
			allows_regex = true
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
			allows_regex = false
		case '`':
			i, _ = scan_template_literal(src, i, end, 0)
			allows_regex = false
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
			} else if allows_regex {
				i = _skip_js_regex(src, i, end)
				allows_regex = false
			} else {
				i += 1
				allows_regex = true
			}
		case ')', ']', '}':
			allows_regex = false
			i += 1
		case '+':
			if i + 1 < end && src[i + 1] == '+' {
				allows_regex = false
				i += 2
			} else {
				allows_regex = true
				i += 1
			}
		case '-':
			if i + 1 < end && src[i + 1] == '-' {
				allows_regex = false
				i += 2
			} else {
				allows_regex = true
				i += 1
			}
		case '(', '[', '{', ',', ';', ':', '?', '=', '!', '&', '|', '^', '~', '*', '%', '>':
			allows_regex = true
			i += 1
		case:
			if html.is_ascii_alpha(b) || b == '_' || b == '$' {
				id_start := i
				i += 1
				for i < end && (html.is_ascii_alnum(src[i]) || src[i] == '_' || src[i] == '$') {
					i += 1
				}
				allows_regex = _js_keyword_allows_regex(src[id_start:i])
			} else if html.is_ascii_digit(b) {
				i += 1
				for i < end && (html.is_ascii_alnum(src[i]) || src[i] == '_' || src[i] == '.') {
					i += 1
				}
				allows_regex = false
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
