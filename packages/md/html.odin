#+vet explicit-allocators
package mimir_md

import "core:mem"
import "core:strconv"
import "core:strings"

// Hard recursion depth ceiling for HTML rendering to guarantee stack safety.
MAX_RENDER_DEPTH :: u32(512)

// Render a parsed Markdown Document into CommonMark 0.31.2 spec-compliant HTML using `allocator`.
@(require_results)
render_html :: proc(doc: ^Document, allocator: mem.Allocator) -> (string, mem.Allocator_Error) {
	if doc == nil {
		return "", .None
	}
	b, err := strings.builder_make_len_cap(0, 256, allocator)
	if err != .None {
		return "", err
	}
	w := Html_Writer{
		sb        = b,
		allocator = allocator,
	}
	defer delete(w.fn_labels)
	render_blocks(&w, doc.blocks, tight = false, depth = 0)
	if w.err != .None {
		strings.builder_destroy(&w.sb)
		return "", w.err
	}
	return strings.to_string(w.sb), .None
}

// =============================================================================
// Internal HTML Writer
// =============================================================================

@(private = "file")
Html_Writer :: struct {
	sb:        strings.Builder,
	allocator: mem.Allocator,
	fn_labels: [dynamic]string,
	err:       mem.Allocator_Error,
}

@(private = "file", require_results)
hw_footnote_number :: proc(w: ^Html_Writer, norm_label: string) -> u32 {
	for lbl, i in w.fn_labels {
		if lbl == norm_label {
			return u32(i + 1)
		}
	}
	if w.fn_labels.allocator.procedure == nil {
		w.fn_labels.allocator = w.allocator
	}
	_, err := append(&w.fn_labels, norm_label)
	if err != .None {
		w.err = err
		return 1
	}
	return u32(len(w.fn_labels))
}

@(private = "file")
hw_write_str :: #force_inline proc(w: ^Html_Writer, s: string) {
	if w.err != .None || len(s) == 0 {
		return
	}
	_, err := append(&w.sb.buf, s)
	if err != .None {
		w.err = err
	}
}

@(private = "file")
hw_write_byte :: #force_inline proc(w: ^Html_Writer, c: u8) {
	if w.err != .None {
		return
	}
	_, err := append(&w.sb.buf, c)
	if err != .None {
		w.err = err
	}
}

@(private = "file")
hw_write_escaped :: proc(w: ^Html_Writer, s: string) {
	if w.err != .None || len(s) == 0 {
		return
	}
	n := len(s)
	pos := 0
	for pos < n {
		idx := simd_find_html_escape(s, pos, n)
		if idx > pos {
			hw_write_str(w, s[pos:idx])
		}
		if idx >= n {
			break
		}
		switch s[idx] {
		case '&':
			hw_write_str(w, "&amp;")
		case '<':
			hw_write_str(w, "&lt;")
		case '>':
			hw_write_str(w, "&gt;")
		case '"':
			hw_write_str(w, "&quot;")
		}
		pos = idx + 1
	}
}

@(private = "file")
@(rodata)
HEX_UPPER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

// CommonMark 0.31.2 URL percent-encoding table: safe unreserved + RFC 3986 reserved chars.
// '&' is handled specially (HTML-escaped as "&amp;"), and valid "%XX" is preserved verbatim.
@(private = "file", require_results)
is_href_safe :: #force_inline proc "contextless" (b: u8) -> bool {
	if is_ascii_alnum(b) {
		return true
	}
	switch b {
	case '-', '_', '.', '!', '~', '*', '\'', '(', ')', ';', '/', '?', ':', '@', '=', '+', '$', ',', '#':
		return true
	}
	return false
}

@(private = "file")
hw_write_href :: proc(w: ^Html_Writer, s: string) {
	if w.err != .None || len(s) == 0 {
		return
	}
	n := len(s)
	i := 0
	for i < n {
		b := s[i]
		if is_href_safe(b) {
			start := i
			i += 1
			for i < n && is_href_safe(s[i]) {
				i += 1
			}
			hw_write_str(w, s[start:i])
			continue
		}
		if b == '&' {
			hw_write_str(w, "&amp;")
			i += 1
			continue
		}
		if b == '%' && i + 2 < n && is_ascii_hex(s[i + 1]) && is_ascii_hex(s[i + 2]) {
			hw_write_str(w, s[i:i + 3])
			i += 3
			continue
		}
		pct: [3]u8 = {'%', HEX_UPPER[b >> 4], HEX_UPPER[b & 0x0F]}
		hw_write_str(w, string(pct[:]))
		i += 1
	}
}

// =============================================================================
// Block Rendering
// =============================================================================

@(private = "file", require_results)
is_visible_block :: #force_inline proc "contextless" (bn: Block_Node) -> bool {
	if bn == nil {
		return false
	}
	#partial switch _ in bn {
	case ^Link_Ref_Def, ^Frontmatter:
		return false
	}
	return true
}

@(private = "file")
render_blocks :: proc(w: ^Html_Writer, blocks: []Block_Node, tight: bool, depth: u32) {
	if w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	for bn in blocks {
		if w.err != .None {
			return
		}
		render_block(w, bn, tight, depth)
	}
}

@(private = "file")
render_block :: proc(w: ^Html_Writer, bn: Block_Node, tight: bool, depth: u32) {
	if w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	switch n in bn {
	case ^Document:
		render_blocks(w, n.blocks, tight = false, depth = depth + 1)

	case ^Heading:
		lvl := clamp(n.level, 1, 6)
		open_tag: [4]u8 = {'<', 'h', '0' + lvl, '>'}
		close_tag: [6]u8 = {'<', '/', 'h', '0' + lvl, '>', '\n'}
		hw_write_str(w, string(open_tag[:]))
		render_inlines(w, n.inlines, depth + 1)
		hw_write_str(w, string(close_tag[:]))

	case ^Paragraph:
		if tight {
			render_inlines(w, n.inlines, depth + 1)
		} else {
			hw_write_str(w, "<p>")
			render_inlines(w, n.inlines, depth + 1)
			hw_write_str(w, "</p>\n")
		}

	case ^Block_Quote:
		switch n.alert_kind {
		case .None:
			hw_write_str(w, "<blockquote>\n")
		case .Note:
			hw_write_str(w, "<blockquote class=\"markdown-alert-note\">\n")
		case .Tip:
			hw_write_str(w, "<blockquote class=\"markdown-alert-tip\">\n")
		case .Important:
			hw_write_str(w, "<blockquote class=\"markdown-alert-important\">\n")
		case .Warning:
			hw_write_str(w, "<blockquote class=\"markdown-alert-warning\">\n")
		case .Caution:
			hw_write_str(w, "<blockquote class=\"markdown-alert-caution\">\n")
		}
		render_blocks(w, n.blocks, tight = false, depth = depth + 1)
		hw_write_str(w, "</blockquote>\n")

	case ^List:
		if n.ordered {
			if n.start == 1 {
				hw_write_str(w, "<ol>\n")
			} else {
				hw_write_str(w, "<ol start=\"")
				num_buf: [16]u8
				hw_write_str(w, strconv.write_uint(num_buf[:], u64(n.start), 10))
				hw_write_str(w, "\">\n")
			}
		} else {
			hw_write_str(w, "<ul>\n")
		}

		for item in n.items {
			render_list_item(w, item, n.tight, depth + 1)
		}

		if n.ordered {
			hw_write_str(w, "</ol>\n")
		} else {
			hw_write_str(w, "</ul>\n")
		}

	case ^List_Item:
		render_list_item(w, n, tight, depth)

	case ^Code_Block:
		if len(n.lang) > 0 {
			hw_write_str(w, "<pre><code class=\"language-")
			hw_write_escaped(w, n.lang)
			hw_write_str(w, "\">")
		} else {
			hw_write_str(w, "<pre><code>")
		}
		hw_write_escaped(w, n.body)
		hw_write_str(w, "</code></pre>\n")

	case ^Html_Block:
		hw_write_str(w, n.raw)

	case ^Thematic_Break:
		hw_write_str(w, "<hr />\n")

	case ^Link_Ref_Def, ^Frontmatter:
		// Link reference definitions and frontmatter metadata emit no HTML output.

	case ^Table:
		hw_write_str(w, "<table>\n")
		if len(n.rows) > 0 {
			hw_write_str(w, "<thead>\n")
			render_table_row(w, n.rows[0], depth + 1)
			hw_write_str(w, "</thead>\n")
		}
		if len(n.rows) > 1 {
			hw_write_str(w, "<tbody>\n")
			for row in n.rows[1:] {
				render_table_row(w, row, depth + 1)
			}
			hw_write_str(w, "</tbody>\n")
		} else {
			hw_write_str(w, "<tbody></tbody>\n")
		}
		hw_write_str(w, "</table>\n")

	case ^Table_Row:
		render_table_row(w, n, depth)

	case ^Table_Cell:
		render_table_cell(w, n, depth)

	case ^Footnote_Def:
		num := hw_footnote_number(w, n.normalized_label)
		num_buf: [16]u8
		num_str := strconv.write_uint(num_buf[:], u64(num), 10)
		hw_write_str(w, "<div class=\"footnote-definition\" id=\"")
		hw_write_escaped(w, n.label)
		hw_write_str(w, "\"><sup class=\"footnote-definition-label\">")
		hw_write_str(w, num_str)
		hw_write_str(w, "</sup>")
		if len(n.blocks) == 0 {
			hw_write_str(w, "</div>\n")
		} else {
			hw_write_byte(w, '\n')
			render_blocks(w, n.blocks, tight = false, depth = depth + 1)
			hw_write_str(w, "</div>\n")
		}
	}
}

@(private = "file")
render_table_row :: proc(w: ^Html_Writer, row: ^Table_Row, depth: u32) {
	if row == nil || w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	hw_write_str(w, "<tr>\n")
	for cell in row.cells {
		render_table_cell(w, cell, depth + 1)
	}
	hw_write_str(w, "</tr>\n")
}

@(private = "file")
render_table_cell :: proc(w: ^Html_Writer, cell: ^Table_Cell, depth: u32) {
	if cell == nil || w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	tag := "th" if cell.is_header else "td"
	hw_write_byte(w, '<')
	hw_write_str(w, tag)
	switch cell.align {
	case .None:
	case .Left:
		hw_write_str(w, " style=\"text-align: left\"")
	case .Center:
		hw_write_str(w, " style=\"text-align: center\"")
	case .Right:
		hw_write_str(w, " style=\"text-align: right\"")
	}
	hw_write_byte(w, '>')
	render_inlines(w, cell.inlines, depth + 1)
	hw_write_str(w, "</")
	hw_write_str(w, tag)
	hw_write_str(w, ">\n")
}

@(private = "file")
render_list_item :: proc(w: ^Html_Writer, item: ^List_Item, tight: bool, depth: u32) {
	if item == nil || w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}

	// Find first and last visible (non-Link_Ref_Def) child blocks.
	first_idx := -1
	last_idx := -1
	for bn, i in item.blocks {
		if is_visible_block(bn) {
			if first_idx < 0 {
				first_idx = i
			}
			last_idx = i
		}
	}

	if first_idx < 0 {
		hw_write_str(w, "<li></li>\n")
		return
	}

	if !tight {
		hw_write_str(w, "<li>\n")
		render_blocks(w, item.blocks, tight = false, depth = depth + 1)
		hw_write_str(w, "</li>\n")
		return
	}

	// Tight list item rendering per CommonMark 0.31.2 §5.3:
	// - No newline after `<li>` if first visible block is a Paragraph.
	// - No `<p>...</p>` around Paragraphs; emit `\n` after a Paragraph only if another block follows it.
	_, first_is_para := item.blocks[first_idx].(^Paragraph)
	if first_is_para {
		hw_write_str(w, "<li>")
	} else {
		hw_write_str(w, "<li>\n")
	}

	for bn, i in item.blocks {
		if !is_visible_block(bn) {
			continue
		}
		if pnode, is_p := bn.(^Paragraph); is_p {
			render_inlines(w, pnode.inlines, depth + 1)
			if i != last_idx {
				hw_write_byte(w, '\n')
			}
		} else {
			render_block(w, bn, tight = false, depth = depth + 1)
		}
	}

	hw_write_str(w, "</li>\n")
}

// =============================================================================
// Inline Rendering
// =============================================================================

@(private = "file")
render_inlines :: proc(w: ^Html_Writer, inlines: []Inline_Node, depth: u32) {
	if w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	for node, i in inlines {
		if w.err != .None {
			return
		}
		render_inline(w, node, depth)
		if _, is_tm := node.(^Task_Marker); is_tm && i + 1 < len(inlines) {
			next_n := inlines[i + 1]
			_, is_sb := next_n.(^Soft_Break)
			_, is_hb := next_n.(^Hard_Break)
			if !is_sb && !is_hb {
				hw_write_byte(w, ' ')
			}
		}
	}
}

@(private = "file")
render_inline :: proc(w: ^Html_Writer, node: Inline_Node, depth: u32) {
	if w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	switch n in node {
	case ^Text:
		hw_write_escaped(w, n.text)

	case ^Soft_Break:
		hw_write_byte(w, '\n')

	case ^Hard_Break:
		hw_write_str(w, "<br />\n")

	case ^Code_Span:
		hw_write_str(w, "<code>")
		hw_write_escaped(w, n.code)
		hw_write_str(w, "</code>")

	case ^Emphasis:
		hw_write_str(w, "<em>")
		render_inlines(w, n.children, depth + 1)
		hw_write_str(w, "</em>")

	case ^Strong:
		hw_write_str(w, "<strong>")
		render_inlines(w, n.children, depth + 1)
		hw_write_str(w, "</strong>")

	case ^Link:
		hw_write_str(w, "<a href=\"")
		hw_write_href(w, n.dest)
		hw_write_byte(w, '"')
		if len(n.title) > 0 {
			hw_write_str(w, " title=\"")
			hw_write_escaped(w, n.title)
			hw_write_byte(w, '"')
		}
		hw_write_byte(w, '>')
		render_inlines(w, n.children, depth + 1)
		hw_write_str(w, "</a>")

	case ^Image:
		hw_write_str(w, "<img src=\"")
		hw_write_href(w, n.dest)
		hw_write_str(w, "\" alt=\"")
		render_alt_text(w, n.children, depth + 1)
		hw_write_byte(w, '"')
		if len(n.title) > 0 {
			hw_write_str(w, " title=\"")
			hw_write_escaped(w, n.title)
			hw_write_byte(w, '"')
		}
		hw_write_str(w, " />")

	case ^Autolink:
		hw_write_str(w, "<a href=\"")
		hw_write_href(w, n.dest)
		hw_write_str(w, "\">")
		hw_write_escaped(w, n.label)
		hw_write_str(w, "</a>")

	case ^Html_Inline:
		hw_write_str(w, n.raw)

	case ^Strikethrough:
		hw_write_str(w, "<del>")
		render_inlines(w, n.children, depth + 1)
		hw_write_str(w, "</del>")

	case ^Footnote_Ref:
		num := hw_footnote_number(w, n.normalized_label)
		num_buf: [16]u8
		num_str := strconv.write_uint(num_buf[:], u64(num), 10)
		hw_write_str(w, "<sup class=\"footnote-reference\"><a href=\"#")
		hw_write_escaped(w, n.label)
		hw_write_str(w, "\">")
		hw_write_str(w, num_str)
		hw_write_str(w, "</a></sup>")

	case ^Task_Marker:
		if n.checked {
			hw_write_str(w, "<input disabled=\"\" type=\"checkbox\" checked=\"\">")
		} else {
			hw_write_str(w, "<input disabled=\"\" type=\"checkbox\">")
		}
	}
}

// Render plain text inside an `<img alt="...">` attribute per CommonMark §6.4.
@(private = "file")
render_alt_text :: proc(w: ^Html_Writer, inlines: []Inline_Node, depth: u32) {
	if w.err != .None || depth >= MAX_RENDER_DEPTH {
		return
	}
	for node in inlines {
		if w.err != .None {
			return
		}
		switch n in node {
		case ^Text:
			hw_write_escaped(w, n.text)
		case ^Soft_Break, ^Hard_Break:
			hw_write_byte(w, '\n')
		case ^Code_Span:
			hw_write_escaped(w, n.code)
		case ^Emphasis:
			render_alt_text(w, n.children, depth + 1)
		case ^Strong:
			render_alt_text(w, n.children, depth + 1)
		case ^Link:
			render_alt_text(w, n.children, depth + 1)
		case ^Image:
			render_alt_text(w, n.children, depth + 1)
		case ^Autolink:
			hw_write_escaped(w, n.label)
		case ^Html_Inline:
			// Raw HTML is omitted from image alt text per CommonMark §6.4.
		case ^Strikethrough:
			render_alt_text(w, n.children, depth + 1)
		case ^Footnote_Ref:
			num := hw_footnote_number(w, n.normalized_label)
			num_buf: [16]u8
			hw_write_byte(w, '[')
			hw_write_str(w, strconv.write_uint(num_buf[:], u64(num), 10))
			hw_write_byte(w, ']')
		case ^Task_Marker:
		}
	}
}
