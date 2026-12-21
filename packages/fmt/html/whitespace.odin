#+vet explicit-allocators
package fmt_html

import "mimir:arena"
import ir "mimir_fmt:ir"

// CSS/HTML display classification for whitespace sensitivity and layout decisions.
// Shared across HTML5, Svelte 5, and Astro formatters.
Tag_Display :: enum u8 {
	Block        = 0,
	Inline       = 1,
	Preformatted = 2,
	Raw_Embedded = 3,
	Void_Inline  = 4,
	Void_Block   = 5,
	Inline_Block = 6,
}

// Fast ASCII case-insensitive lookup classifying standard HTML5 tags.
// Unknown / custom elements default to `.Inline` (safe in `.Css` mode — never breaks inline web components).
@(require_results)
classify_html_tag :: proc "contextless" (tag_name: string) -> Tag_Display #no_bounds_check {
	n := len(tag_name)
	if n == 0 || n > 10 {
		return .Inline
	}

	buf: [10]u8 = ---
	for i in 0 ..< n {
		b := tag_name[i]
		if b >= 'A' && b <= 'Z' {
			b += 'a' - 'A'
		}
		buf[i] = b
	}
	lower := string(buf[:n])

	switch n {
	case 1:
		switch lower[0] {
		case 'p':
			return .Block
		case 'a', 'b', 'i', 'q', 's', 'u':
			return .Inline
		}
	case 2:
		switch lower[0] {
		case 'b':
			if lower[1] == 'r' {
				return .Void_Inline
			}
		case 'h':
			switch lower[1] {
			case 'r':
				return .Void_Block
			case '1', '2', '3', '4', '5', '6':
				return .Block
			}
		case 'd':
			switch lower[1] {
			case 'l', 't', 'd':
				return .Block
			}
		case 'l':
			if lower[1] == 'i' {
				return .Block
			}
		case 'o':
			if lower[1] == 'l' {
				return .Block
			}
		case 't':
			switch lower[1] {
			case 'r', 'h', 'd':
				return .Block
			}
		case 'u':
			if lower[1] == 'l' {
				return .Block
			}
		case 'e':
			if lower[1] == 'm' {
				return .Inline
			}
		case 'r':
			switch lower[1] {
			case 't', 'p':
				return .Inline
			}
		}
	case 3:
		switch lower[0] {
		case 'i':
			if lower == "img" {
				return .Void_Inline
			}
			if lower == "ins" {
				return .Inline
			}
		case 'w':
			if lower == "wbr" {
				return .Void_Inline
			}
		case 'c':
			if lower == "col" {
				return .Void_Block
			}
		case 'p':
			if lower == "pre" {
				return .Preformatted
			}
		case 'x':
			if lower == "xmp" {
				return .Preformatted
			}
		case 'd':
			if lower == "div" {
				return .Block
			}
			if lower == "del" || lower == "dfn" {
				return .Inline
			}
		case 'n':
			if lower == "nav" {
				return .Block
			}
		case 's':
			if lower == "svg" {
				return .Block
			}
			if lower == "sub" || lower == "sup" {
				return .Inline
			}
		case 'm':
			if lower == "map" {
				return .Block
			}
		}
	case 4:
		switch lower[0] {
		case 'm':
			if lower == "meta" {
				return .Void_Block
			}
			if lower == "main" || lower == "math" || lower == "menu" {
				return .Block
			}
		case 'l':
			if lower == "link" {
				return .Void_Block
			}
		case 'b':
			if lower == "base" {
				return .Void_Block
			}
			if lower == "body" {
				return .Block
			}
		case 'a':
			if lower == "area" {
				return .Void_Block
			}
		case 'h':
			if lower == "html" || lower == "head" {
				return .Block
			}
		case 'f':
			if lower == "form" {
				return .Block
			}
		}
	case 5:
		switch lower[0] {
		case 'i':
			if lower == "input" {
				return .Void_Inline
			}
		case 'e':
			if lower == "embed" {
				return .Void_Inline
			}
		case 't':
			if lower == "track" {
				return .Void_Block
			}
			if lower == "table" || lower == "thead" || lower == "tbody" || lower == "tfoot" || lower == "title" {
				return .Block
			}
		case 'p':
			if lower == "param" {
				return .Void_Block
			}
		case 's':
			if lower == "style" {
				return .Raw_Embedded
			}
		case 'a':
			if lower == "aside" || lower == "audio" {
				return .Block
			}
		case 'v':
			if lower == "video" {
				return .Block
			}
		case 'f':
			if lower == "frame" {
				return .Block
			}
		case 'l':
			if lower == "label" {
				return .Inline_Block
			}
		case 'm':
			if lower == "meter" {
				return .Inline_Block
			}
		}
	case 6:
		switch lower[0] {
		case 's':
			if lower == "script" {
				return .Raw_Embedded
			}
			if lower == "source" {
				return .Void_Block
			}
			if lower == "select" || lower == "search" {
				return .Block
			}
		case 'h':
			if lower == "header" || lower == "hgroup" {
				return .Block
			}
		case 'f':
			if lower == "footer" || lower == "figure" {
				return .Block
			}
		case 'd':
			if lower == "dialog" {
				return .Block
			}
		case 'i':
			if lower == "iframe" {
				return .Block
			}
		case 'c':
			if lower == "canvas" || lower == "center" {
				return .Block
			}
		case 'o':
			if lower == "option" {
				return .Block
			}
			if lower == "object" {
				return .Inline_Block
			}
			if lower == "output" {
				return .Inline
			}
		case 'l':
			if lower == "legend" {
				return .Block
			}
		case 'b':
			if lower == "button" {
				return .Inline_Block
			}
		}
	case 7:
		switch lower[0] {
		case 'l':
			if lower == "listing" {
				return .Preformatted
			}
		case 's':
			if lower == "section" || lower == "summary" {
				return .Block
			}
		case 'a':
			if lower == "article" || lower == "address" {
				return .Block
			}
		case 'c':
			if lower == "caption" {
				return .Block
			}
		case 'd':
			if lower == "details" {
				return .Block
			}
		case 'p':
			if lower == "picture" {
				return .Block
			}
		case 'n':
			if lower == "noembed" {
				return .Block
			}
		}
	case 8:
		switch lower[0] {
		case 't':
			if lower == "textarea" {
				return .Preformatted
			}
			if lower == "template" {
				return .Block
			}
		case 'c':
			if lower == "colgroup" {
				return .Block
			}
		case 'f':
			if lower == "fieldset" || lower == "frameset" {
				return .Block
			}
		case 'n':
			if lower == "noscript" || lower == "noframes" {
				return .Block
			}
		case 'o':
			if lower == "optgroup" {
				return .Block
			}
		case 'd':
			if lower == "datalist" {
				return .Block
			}
		case 'p':
			if lower == "progress" {
				return .Inline_Block
			}
		}
	case 9:
		if lower == "plaintext" {
			return .Preformatted
		}
	case 10:
		switch lower[0] {
		case 'b':
			if lower == "blockquote" {
				return .Block
			}
		case 'f':
			if lower == "figcaption" {
				return .Block
			}
		}
	}

	return .Inline
}

// Returns true iff `tag_name` is one of the 14 HTML5 void elements (ASCII case-insensitive).
@(require_results)
is_html_void_tag :: #force_inline proc "contextless" (tag_name: string) -> bool {
	d := classify_html_tag(tag_name)
	return d == .Void_Inline || d == .Void_Block
}

// Returns true iff `tag_name`'s inner content is preformatted or raw embedded (`pre`, `textarea`, `script`, `style`, etc.).
@(require_results)
is_html_preformatted_tag :: #force_inline proc "contextless" (tag_name: string) -> bool {
	d := classify_html_tag(tag_name)
	return d == .Preformatted || d == .Raw_Embedded
}

// Returns true iff `tag_name` is an embedded raw-text language host (`script` or `style`).
@(require_results)
is_html_raw_embedded_tag :: #force_inline proc "contextless" (tag_name: string) -> bool {
	return classify_html_tag(tag_name) == .Raw_Embedded
}

// Returns true iff `tag_name`'s inner boundary is whitespace-sensitive under `mode`.
// - Root document (`tag_name == ""`) -> false.
// - Preformatted / Raw_Embedded (`pre`, `textarea`, `script`, `style`) -> always true.
// - `.Strict` -> true for all elements.
// - `.Ignore` -> false for non-preformatted elements.
// - `.Css` -> true for `Inline` / `Void_Inline`, false for `Block` / `Void_Block` / `Inline_Block`
//   (CSS `inline-block` UI elements such as `button`, `label`, `meter`, `progress`, `object` establish
//   an inner formatting context whose leading/trailing boundary whitespace is never visually significant,
//   while remaining outer-inline via `is_outer_block_tag`).
@(require_results)
is_whitespace_sensitive_tag :: proc "contextless" (tag_name: string, mode: ir.Html_Whitespace_Mode) -> bool {
	if len(tag_name) == 0 {
		return false
	}
	d := classify_html_tag(tag_name)
	if d == .Preformatted || d == .Raw_Embedded {
		return true
	}
	switch mode {
	case .Strict:
		return true
	case .Ignore:
		return false
	case .Css:
		return d == .Inline || d == .Void_Inline
	}
	return true
}

// Returns true iff `tag_name` behaves as a block-level box on its *outer* boundary under `mode`
// (i.e., whitespace immediately outside the element is collapsed by CSS/HTML rendering).
// Differs from `!is_whitespace_sensitive_tag` for `pre`/`script`/`style` (outer Block, inner verbatim)
// while `textarea` remains outer Inline_Block in `.Css` mode.
@(require_results)
is_outer_block_tag :: proc "contextless" (tag_name: string, mode: ir.Html_Whitespace_Mode) -> bool {
	if len(tag_name) == 0 {
		return false
	}
	switch mode {
	case .Strict:
		return false
	case .Ignore:
		return true
	case .Css:
		d := classify_html_tag(tag_name)
		switch d {
		case .Block, .Void_Block, .Raw_Embedded:
			return true
		case .Preformatted:
			return !_ascii_eq_ignore_case(tag_name, "textarea")
		case .Inline, .Inline_Block, .Void_Inline:
			return false
		}
	}
	return false
}

// =============================================================================
// Whitespace & Inline Text Boundary Analysis Helpers
// =============================================================================

// Returns true iff `b` is a WHATWG HTML ASCII whitespace byte (' ', '\t', '\n', '\r', '\f').
@(require_results)
is_html_ws_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f'
}

// Returns true iff `s` starts with an HTML ASCII whitespace byte.
@(require_results)
has_leading_html_ws :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	return len(s) > 0 && is_html_ws_byte(s[0])
}

// Returns true iff `s` ends with an HTML ASCII whitespace byte.
@(require_results)
has_trailing_html_ws :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	return len(s) > 0 && is_html_ws_byte(s[len(s) - 1])
}

// Returns true iff `s` is empty or consists solely of HTML ASCII whitespace bytes.
@(require_results)
is_all_html_ws :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if !is_html_ws_byte(s[i]) {
			return false
		}
	}
	return true
}

// Trims leading and trailing HTML ASCII whitespace from `s` zero-copy.
@(require_results)
trim_html_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	lo := 0
	hi := len(s)
	for lo < hi && is_html_ws_byte(s[lo]) {
		lo += 1
	}
	for hi > lo && is_html_ws_byte(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

// Scans the next non-whitespace word slice starting at or after `start` zero-copy.
@(require_results)
next_inline_word :: proc "contextless" (s: string, start: int) -> (word: string, next_pos: int, ok: bool) #no_bounds_check {
	n := len(s)
	i := start
	for i < n && is_html_ws_byte(s[i]) {
		i += 1
	}
	if i >= n {
		return "", n, false
	}
	w_start := i
	for i < n && !is_html_ws_byte(s[i]) {
		i += 1
	}
	return s[w_start:i], i, true
}

// Splits inline text `s` into zero-copy word slices allocated in `a`, reporting leading and trailing
// HTML ASCII whitespace presence. Preserves raw entity escapes and non-ASCII whitespace (e.g. U+00A0).
@(require_results)
collapse_inline_text_words :: proc "contextless" (
	s: string,
	a: ^arena.Arena,
) -> (
	words: []string,
	has_leading_ws: bool,
	has_trailing_ws: bool,
	ok: bool,
) #no_bounds_check {
	if len(s) == 0 {
		return nil, false, false, true
	}
	has_leading_ws = is_html_ws_byte(s[0])
	has_trailing_ws = is_html_ws_byte(s[len(s) - 1])

	count := 0
	pos := 0
	for {
		_, next_pos, found := next_inline_word(s, pos)
		if !found {
			break
		}
		count += 1
		pos = next_pos
	}
	if count == 0 {
		return nil, has_leading_ws, has_trailing_ws, true
	}
	if a == nil {
		return nil, has_leading_ws, has_trailing_ws, false
	}

	out, err := arena.alloc_slice(a, string, count)
	if err != nil {
		return nil, has_leading_ws, has_trailing_ws, false
	}
	idx := 0
	pos = 0
	for idx < count {
		w, next_pos, found := next_inline_word(s, pos)
		if !found {
			break
		}
		out[idx] = w
		idx += 1
		pos = next_pos
	}
	return out, has_leading_ws, has_trailing_ws, true
}

// Returns true iff inserting a space or newline between adjacent siblings `left_tag` and `right_tag`
// would introduce browser-visible whitespace where none existed in source.
// Pass `""` for text nodes, expressions (`{expr}`), or other inline non-element tokens.
@(require_results)
is_dangling_ws_sensitive_boundary :: proc "contextless" (
	left_tag: string,
	right_tag: string,
	has_ws_between: bool,
	mode: ir.Html_Whitespace_Mode,
) -> bool {
	if has_ws_between {
		return false
	}
	switch mode {
	case .Ignore:
		return false
	case .Strict:
		return true
	case .Css:
		left_inline := (len(left_tag) == 0) || !is_outer_block_tag(left_tag, .Css)
		right_inline := (len(right_tag) == 0) || !is_outer_block_tag(right_tag, .Css)
		return left_inline && right_inline
	}
	return true
}

// Returns true iff inserting whitespace between `parent_tag`'s inner edge (`>` or `</tag>`)
// and an adjacent first/last `child_tag` would introduce browser-visible whitespace.
// Pass `""` for `parent_tag` at the document root, and `""` for `child_tag` for text/expression children.
@(require_results)
is_parent_edge_ws_sensitive :: proc "contextless" (
	parent_tag: string,
	child_tag: string,
	has_ws_at_edge: bool,
	mode: ir.Html_Whitespace_Mode,
) -> bool {
	if len(parent_tag) == 0 {
		return false
	}
	if is_html_preformatted_tag(parent_tag) {
		return true
	}
	if has_ws_at_edge {
		return false
	}
	switch mode {
	case .Ignore:
		return false
	case .Strict:
		return true
	case .Css:
		if !is_whitespace_sensitive_tag(parent_tag, .Css) {
			return false
		}
		return (len(child_tag) == 0) || !is_outer_block_tag(child_tag, .Css)
	}
	return true
}

// Inner boundary separator strategy for an element's opening/closing edge.
Inner_Edge_Sep :: enum u8 {
	Hug        = 0, // Bracket-hug `>` or `</tag\n>` to avoid inserting visible whitespace.
	Softline   = 1, // Trim boundary whitespace when flat; indent on break (`doc_softline`).
	Line       = 2, // Preserve collapsible boundary whitespace (`doc_line`).
	Hard_Space = 3, // Preserve explicit horizontal space without converting to newline (`doc_space`).
}

// Computes the inner boundary separator strategy for one edge (opening or closing) of a
// non-preformatted container element with children.
//
// In `.Css` mode:
// - Block and `inline-block` UI elements (`e_sensitive == false`) always trim boundary whitespace (`.Softline`).
// - True inline elements standing alone (`standalone_inline == true`) trim newline-bearing boundary
//   whitespace (author multiline indentation -> `.Softline`) while preserving explicit horizontal
//   whitespace (`<span> hi </span>` -> `.Hard_Space`, preventing pass-1/pass-2 wrap flip).
// - True inline elements adjacent to running prose (`standalone_inline == false`) preserve boundary
//   whitespace (`.Line`) or bracket-hug (`.Hug`) when no whitespace existed.
@(require_results)
classify_inner_edge_sep :: proc "contextless" (
	parent_tag: string,
	e_sensitive: bool,
	child_tag: string,
	child_is_outer_block: bool,
	has_ws: bool,
	has_nl: bool,
	standalone_inline: bool,
	mode: ir.Html_Whitespace_Mode,
) -> Inner_Edge_Sep {
	if is_parent_edge_ws_sensitive(parent_tag, child_tag, has_ws, mode) {
		return .Hug
	}
	if !e_sensitive || !has_ws {
		return .Softline
	}
	if len(child_tag) > 0 && child_is_outer_block {
		return .Softline
	}
	if mode == .Css && standalone_inline {
		if has_nl {
			return .Softline
		}
		return .Hard_Space
	}
	return .Line
}

// =============================================================================
// Lexer-Aware Indented Embedded Code Emission (Shared by HTML, Svelte, Astro)
// =============================================================================

// Emits formatted embedded code lines inside an indented Doc-IR block while preserving exact
// line-start bytes (`doc_literal_line`) for newlines inside multi-line `/* ... */` block comments,
// backslash-continued quoted strings, and JS/TS template-literal text (`` `...` ``), so embedded
// formatting never corrupts runtime string values or drifts indentation across repeated passes.
emit_indented_embedded_lines :: proc "contextless" (
	b: ^ir.Doc_Builder,
	s: string,
	lang: ir.Embedded_Lang = .JS,
) #no_bounds_check {
	is_js := lang == .JS || lang == .TS || lang == .JSX || lang == .TSX
	is_css := lang == .CSS
	is_jsonc := lang == .JSONC

	in_block_comment := false
	in_line_comment := false
	quote: u8 = 0
	in_regex := false
	in_regex_class := false
	can_start_regex := true

	tpl_brace_depth: [32]u32
	tpl_depth := 0
	in_tpl_text := false

	pos := 0
	n := len(s)
	line_idx := 0
	for pos <= n {
		nl := pos
		for nl < n && s[nl] != '\n' {
			nl += 1
		}
		line_end := nl
		if line_end > pos && s[line_end - 1] == '\r' {
			line_end -= 1
		}
		if line_idx > 0 {
			if in_block_comment || quote != 0 || in_tpl_text {
				ir.doc_literal_line(b)
			} else {
				ir.doc_hardline(b)
			}
		}
		if line_end > pos {
			line := s[pos:line_end]
			ir.doc_verbatim(b, line)

			if is_js || is_css || is_jsonc {
				_scan_embedded_line(
					line,
					is_js,
					is_css,
					&in_block_comment,
					&in_line_comment,
					&quote,
					&in_regex,
					&in_regex_class,
					&can_start_regex,
					&tpl_brace_depth,
					&tpl_depth,
					&in_tpl_text,
				)
			}
		}

		// Line comments and regex literals never cross newlines; quoted strings only cross
		// newlines when the line ends with an odd number of trailing backslashes.
		in_line_comment = false
		in_regex = false
		in_regex_class = false
		if quote != 0 {
			bs_count := 0
			j := line_end
			for j > pos && s[j - 1] == '\\' {
				bs_count += 1
				j -= 1
			}
			if (bs_count & 1) == 0 {
				quote = 0
			}
		}

		line_idx += 1
		if nl >= n {
			break
		}
		pos = nl + 1
	}
}

@(private = "file")
_scan_embedded_line :: proc "contextless" (
	line: string,
	is_js: bool,
	is_css: bool,
	in_block_comment: ^bool,
	in_line_comment: ^bool,
	quote: ^u8,
	in_regex: ^bool,
	in_regex_class: ^bool,
	can_start_regex: ^bool,
	tpl_brace_depth: ^[32]u32,
	tpl_depth: ^int,
	in_tpl_text: ^bool,
) #no_bounds_check {
	n := len(line)
	i := 0
	for i < n {
		c := line[i]

		if in_line_comment^ {
			return
		}

		if in_block_comment^ {
			if c == '*' && i + 1 < n && line[i + 1] == '/' {
				in_block_comment^ = false
				i += 2
			} else {
				i += 1
			}
			continue
		}

		if quote^ != 0 {
			if c == '\\' {
				i += 2
				continue
			}
			if c == quote^ {
				quote^ = 0
				can_start_regex^ = false
			}
			i += 1
			continue
		}

		if is_js && in_regex^ {
			if c == '\\' {
				i += 2
				continue
			}
			if in_regex_class^ {
				if c == ']' {
					in_regex_class^ = false
				}
			} else if c == '[' {
				in_regex_class^ = true
			} else if c == '/' {
				in_regex^ = false
				can_start_regex^ = false
			}
			i += 1
			continue
		}

		if is_js && in_tpl_text^ {
			if c == '\\' {
				i += 2
				continue
			}
			if c == '`' {
				in_tpl_text^ = false
				if tpl_depth^ > 0 {
					tpl_depth^ -= 1
				}
				can_start_regex^ = false
				i += 1
				continue
			}
			if c == '$' && i + 1 < n && line[i + 1] == '{' {
				in_tpl_text^ = false
				if tpl_depth^ > 0 && tpl_depth^ <= len(tpl_brace_depth^) {
					tpl_brace_depth[tpl_depth^ - 1] = 1
				}
				can_start_regex^ = true
				i += 2
				continue
			}
			i += 1
			continue
		}

		// Normal code state
		if c == ' ' || c == '\t' {
			i += 1
			continue
		}

		if c == '/' && i + 1 < n {
			next := line[i + 1]
			if next == '*' {
				in_block_comment^ = true
				i += 2
				continue
			}
			if !is_css && next == '/' {
				in_line_comment^ = true
				return
			}
		}

		if c == '"' || ((is_js || is_css) && c == '\'') {
			quote^ = c
			i += 1
			continue
		}

		if is_js && c == '`' {
			if tpl_depth^ < len(tpl_brace_depth^) {
				tpl_brace_depth[tpl_depth^] = 0
			}
			tpl_depth^ += 1
			in_tpl_text^ = true
			i += 1
			continue
		}

		if is_js && c == '/' && can_start_regex^ {
			in_regex^ = true
			in_regex_class^ = false
			i += 1
			continue
		}

		if is_js && tpl_depth^ > 0 {
			if c == '{' {
				if tpl_depth^ <= len(tpl_brace_depth^) {
					tpl_brace_depth[tpl_depth^ - 1] += 1
				}
				can_start_regex^ = true
				i += 1
				continue
			}
			if c == '}' {
				if tpl_depth^ <= len(tpl_brace_depth^) && tpl_brace_depth[tpl_depth^ - 1] > 0 {
					tpl_brace_depth[tpl_depth^ - 1] -= 1
					if tpl_brace_depth[tpl_depth^ - 1] == 0 {
						in_tpl_text^ = true
						i += 1
						continue
					}
				}
				can_start_regex^ = true
				i += 1
				continue
			}
		}

		if is_js {
			if _is_js_ident_start(c) {
				start := i
				i += 1
				for i < n && _is_js_ident_part(line[i]) {
					i += 1
				}
				can_start_regex^ = _is_js_regex_prefix_keyword(line[start:i])
				continue
			}
			if c >= '0' && c <= '9' {
				i += 1
				for i < n && (_is_js_ident_part(line[i]) || line[i] == '.') {
					i += 1
				}
				can_start_regex^ = false
				continue
			}
			switch c {
			case ')', ']':
				can_start_regex^ = false
			case:
				can_start_regex^ = true
			}
		}
		i += 1
	}
}

@(private = "file", require_results)
_is_js_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || c >= 0x80
}

@(private = "file", require_results)
_is_js_ident_part :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_js_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file", require_results)
_is_js_regex_prefix_keyword :: proc "contextless" (word: string) -> bool {
	switch word {
	case "return", "case", "throw", "typeof", "void", "delete", "in", "instanceof", "new", "yield", "await", "of", "else", "do":
		return true
	}
	return false
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_ascii_eq_ignore_case :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}
