#+vet explicit-allocators
package mimir_md

import "base:intrinsics"
import "core:mem"
import "core:simd"
import "core:strconv"
import sp "mimir:span"

// Hard recursion depth ceiling for HTML rendering to guarantee stack safety.
MAX_RENDER_DEPTH :: u32(512)

// Render a parsed Markdown Document into CommonMark 0.31.2 spec-compliant HTML using `allocator`.
@(require_results)
render_html :: proc(doc: ^Document, allocator: mem.Allocator) -> (string, mem.Allocator_Error) {
	if doc == nil {
		return "", .None
	}
	// Pre-size output buffer (~1.75x input span) with non-zeroed memory to avoid
	// repeated bump-arena doublings and dead-buffer copies on GFM tables/links/footnotes.
	est_cap := max(256, int(sp.length(doc.span)) * 7 / 4)
	buf, err := non_zero_make([]u8, est_cap, allocator)
	if err != .None {
		return "", err
	}
	w := Html_Writer{
		out_buf   = buf,
		allocator = allocator,
		fn_hint   = u32(len(doc.footnote_defs)),
	}
	defer if w.fn_entries != nil {
		delete(w.fn_entries, allocator)
	}
	render_blocks(&w, doc.blocks, tight = false, depth = 0)
	if w.err != .None {
		if w.out_buf != nil {
			delete(w.out_buf, allocator)
		}
		return "", w.err
	}
	if w.out_len == 0 {
		delete(w.out_buf, allocator)
		return "", .None
	}
	return string(w.out_buf[:w.out_len]), .None
}

// =============================================================================
// Internal HTML Writer (Pre-Sized Non-Zeroed Buffer + O(1) Footnote Hash Map)
// =============================================================================

@(private = "file")
Footnote_Num_Entry :: struct {
	hash: u64,
	key:  string,
	num:  u32, // 1-based footnote number; 0 means empty slot
}

@(private = "file")
Html_Writer :: struct {
	out_buf:    []u8,
	out_len:    int,
	allocator:  mem.Allocator,
	fn_entries: []Footnote_Num_Entry,
	fn_seed:    u64,
	fn_count:   u32,
	fn_hint:    u32,
	err:        mem.Allocator_Error,
}

@(private = "file", require_results)
html_mix_u64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	z := x
	z ~= z >> 30
	z *= 0xbf58476d1ce4e5b9
	z ~= z >> 27
	z *= 0x94d049bb133111eb
	z ~= z >> 31
	return z
}

@(private = "file", require_results)
html_hash_string :: proc "contextless" (s: string, seed: u64) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325 ~ seed
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	return html_mix_u64(h)
}

@(private = "file", require_results)
hw_footnote_grow :: proc(w: ^Html_Writer) -> bool {
	new_cap: int
	if len(w.fn_entries) == 0 {
		w.fn_seed = html_mix_u64((u64(uintptr(w)) ~ (u64(w.fn_hint) << 32)) | 1)
		new_cap = 16
		target := max(16, int(w.fn_hint) * 2)
		for new_cap < target {
			new_cap <<= 1
		}
	} else {
		new_cap = len(w.fn_entries) * 2
	}

	new_entries, err := make([]Footnote_Num_Entry, new_cap, w.allocator)
	if err != .None {
		w.err = err
		return false
	}

	if len(w.fn_entries) > 0 {
		mask := u64(new_cap - 1)
		for old in w.fn_entries {
			if old.num == 0 {
				continue
			}
			idx := old.hash & mask
			for new_entries[idx].num != 0 {
				idx = (idx + 1) & mask
			}
			new_entries[idx] = old
		}
		delete(w.fn_entries, w.allocator)
	}
	w.fn_entries = new_entries
	return true
}

@(private = "file", require_results)
hw_footnote_number :: proc(w: ^Html_Writer, norm_label: string) -> u32 #no_bounds_check {
	if w.err != .None {
		return 1
	}
	if len(w.fn_entries) == 0 || (u64(w.fn_count) + 1) * 10 > u64(len(w.fn_entries)) * 7 {
		if !hw_footnote_grow(w) {
			return 1
		}
	}
	h := html_hash_string(norm_label, w.fn_seed)
	mask := u64(len(w.fn_entries) - 1)
	idx := h & mask
	for {
		e := &w.fn_entries[idx]
		if e.num == 0 {
			w.fn_count += 1
			e.hash = h
			e.key = norm_label
			e.num = w.fn_count
			return e.num
		}
		if e.hash == h && e.key == norm_label {
			return e.num
		}
		idx = (idx + 1) & mask
	}
}

@(cold, private = "file", require_results)
hw_grow :: #force_no_inline proc(w: ^Html_Writer, extra: int) -> bool {
	if w.err != .None {
		return false
	}
	needed := w.out_len + extra
	new_cap := max(len(w.out_buf) * 2, 256)
	for new_cap < needed {
		new_cap *= 2
	}
	new_buf, err := non_zero_make([]u8, new_cap, w.allocator)
	if err != .None {
		if w.out_buf != nil {
			delete(w.out_buf, w.allocator)
			w.out_buf = nil
		}
		w.out_len = 0
		w.err = err
		return false
	}
	if w.out_len > 0 {
		mem.copy_non_overlapping(raw_data(new_buf), raw_data(w.out_buf), w.out_len)
	}
	if w.out_buf != nil {
		delete(w.out_buf, w.allocator)
	}
	w.out_buf = new_buf
	return true
}

@(cold, private = "file")
hw_write_str_slow :: #force_no_inline proc(w: ^Html_Writer, s: string) #no_bounds_check {
	n := len(s)
	if !hw_grow(w, n) {
		return
	}
	cur := w.out_len
	mem.copy_non_overlapping(raw_data(w.out_buf)[cur:], raw_data(s), n)
	w.out_len = cur + n
}

@(cold, private = "file")
hw_write_byte_slow :: #force_no_inline proc(w: ^Html_Writer, c: u8) #no_bounds_check {
	if !hw_grow(w, 1) {
		return
	}
	cur := w.out_len
	raw_data(w.out_buf)[cur] = c
	w.out_len = cur + 1
}

@(private = "file")
hw_write_str :: #force_inline proc(w: ^Html_Writer, s: string) #no_bounds_check {
	n := len(s)
	if n == 0 {
		return
	}
	cur := w.out_len
	if n <= len(w.out_buf) - cur {
		mem.copy_non_overlapping(raw_data(w.out_buf)[cur:], raw_data(s), n)
		w.out_len = cur + n
		return
	}
	hw_write_str_slow(w, s)
}

@(private = "file")
hw_write_byte :: #force_inline proc(w: ^Html_Writer, c: u8) #no_bounds_check {
	cur := w.out_len
	if cur < len(w.out_buf) {
		raw_data(w.out_buf)[cur] = c
		w.out_len = cur + 1
		return
	}
	hw_write_byte_slow(w, c)
}

@(private = "file", require_results)
hw_emit_html_entity :: #force_inline proc "contextless" (dst: [^]u8, c: u8) -> int #no_bounds_check {
	switch c {
	case '&':
		dst[0] = '&'
		dst[1] = 'a'
		dst[2] = 'm'
		dst[3] = 'p'
		dst[4] = ';'
		return 5
	case '<':
		dst[0] = '&'
		dst[1] = 'l'
		dst[2] = 't'
		dst[3] = ';'
		return 4
	case '>':
		dst[0] = '&'
		dst[1] = 'g'
		dst[2] = 't'
		dst[3] = ';'
		return 4
	case '"':
		dst[0] = '&'
		dst[1] = 'q'
		dst[2] = 'u'
		dst[3] = 'o'
		dst[4] = 't'
		dst[5] = ';'
		return 6
	}
	dst[0] = c
	return 1
}

// Single-pass 16-byte SIMD HTML text escaping (`&`, `<`, `>`, `"`).
// Loads each 16-byte chunk once and stores directly into the output buffer when clean.
@(private = "file")
hw_write_escaped :: proc(w: ^Html_Writer, s: string) #no_bounds_check {
	n := len(s)
	if n == 0 || w.err != .None {
		return
	}
	// Maintain invariant: out_cap - out_len >= (n - pos) + 6 (at least 16 + 6 in SIMD loop, >= 7 in scalar tail).
	if len(w.out_buf) - w.out_len < n + 6 {
		if !hw_grow(w, n + 6) {
			return
		}
	}

	src_ptr := raw_data(s)
	out_ptr := raw_data(w.out_buf)
	out_len := w.out_len
	out_cap := len(w.out_buf)
	pos := 0

	if n >= 16 {
		v_amp := simd.u8x16('&')
		v_lt  := simd.u8x16('<')
		v_gt  := simd.u8x16('>')
		v_qt  := simd.u8x16('"')
		for pos + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(src_ptr[pos:]))
			hit :=
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_gt) |
				simd.lanes_eq(chunk, v_qt)
			mask := transmute(u16)simd.extract_msbs(hit)
			intrinsics.unaligned_store((^simd.u8x16)(out_ptr[out_len:]), chunk)
			if mask == 0 {
				out_len += 16
				pos += 16
				continue
			}
			tz := int(intrinsics.count_trailing_zeros(mask))
			out_len += tz
			out_len += hw_emit_html_entity(out_ptr[out_len:], src_ptr[pos + tz])
			pos += tz + 1
			rem := n - pos
			if out_cap - out_len < rem + 6 {
				w.out_len = out_len
				if !hw_grow(w, rem + 6) {
					return
				}
				out_ptr = raw_data(w.out_buf)
				out_cap = len(w.out_buf)
			}
		}
	}

	for pos < n {
		b := src_ptr[pos]
		if (ASCII_CLASS_LUT[b] & ASCII_FLAG_HTML_ESCAPE) == 0 {
			out_ptr[out_len] = b
			out_len += 1
			pos += 1
			continue
		}
		out_len += hw_emit_html_entity(out_ptr[out_len:], b)
		pos += 1
		rem := n - pos
		if out_cap - out_len < rem + 6 {
			w.out_len = out_len
			if !hw_grow(w, rem + 6) {
				return
			}
			out_ptr = raw_data(w.out_buf)
			out_cap = len(w.out_buf)
		}
	}

	w.out_len = out_len
}

@(private = "file")
@(rodata)
HEX_UPPER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

// CommonMark 0.31.2 URL percent-encoding 256-byte LUT: safe unreserved + RFC 3986 reserved chars.
// '&' is handled specially (HTML-escaped as "&amp;"), and valid "%XX" is preserved verbatim.
@(private = "file")
@(rodata)
HREF_SAFE_LUT := [256]u8{
	'0' ..= '9' = 1,
	'A' ..= 'Z' = 1,
	'a' ..= 'z' = 1,
	'-' = 1, '_' = 1, '.' = 1, '!' = 1, '~' = 1, '*' = 1, '\'' = 1,
	'(' = 1, ')' = 1, ';' = 1, '/' = 1, '?' = 1, ':' = 1, '@' = 1,
	'=' = 1, '+' = 1, '$' = 1, ',' = 1, '#' = 1,
}

@(private, require_results)
is_href_safe :: #force_inline proc "contextless" (b: u8) -> bool #no_bounds_check {
	return HREF_SAFE_LUT[b] != 0
}

@(private = "file")
hw_write_href :: proc(w: ^Html_Writer, s: string) #no_bounds_check {
	n := len(s)
	if n == 0 || w.err != .None {
		return
	}
	// Maintain invariant: out_cap - out_len >= (n - i) + 5 ('&amp;' is 5 bytes, '%XX' is 3 bytes).
	if len(w.out_buf) - w.out_len < n + 5 {
		if !hw_grow(w, n + 5) {
			return
		}
	}
	src_ptr := raw_data(s)
	out_ptr := raw_data(w.out_buf)
	out_len := w.out_len
	out_cap := len(w.out_buf)
	i := 0
	for i < n {
		b := src_ptr[i]
		if is_href_safe(b) {
			out_ptr[out_len] = b
			out_len += 1
			i += 1
			continue
		}
		if b == '&' {
			out_ptr[out_len] = '&'
			out_ptr[out_len + 1] = 'a'
			out_ptr[out_len + 2] = 'm'
			out_ptr[out_len + 3] = 'p'
			out_ptr[out_len + 4] = ';'
			out_len += 5
			i += 1
		} else if b == '%' && i + 2 < n && is_ascii_hex(src_ptr[i + 1]) && is_ascii_hex(src_ptr[i + 2]) {
			out_ptr[out_len] = '%'
			out_ptr[out_len + 1] = src_ptr[i + 1]
			out_ptr[out_len + 2] = src_ptr[i + 2]
			out_len += 3
			i += 3
		} else {
			out_ptr[out_len] = '%'
			out_ptr[out_len + 1] = HEX_UPPER[b >> 4]
			out_ptr[out_len + 2] = HEX_UPPER[b & 0x0F]
			out_len += 3
			i += 1
		}
		rem := n - i
		if out_cap - out_len < rem + 5 {
			w.out_len = out_len
			if !hw_grow(w, rem + 5) {
				return
			}
			out_ptr = raw_data(w.out_buf)
			out_cap = len(w.out_buf)
		}
	}
	w.out_len = out_len
}

// =============================================================================
// Static Tag Lookup Tables
// =============================================================================

@(private = "file")
@(rodata)
HEADING_OPEN := [6]string{"<h1>", "<h2>", "<h3>", "<h4>", "<h5>", "<h6>"}

@(private = "file")
@(rodata)
HEADING_CLOSE := [6]string{"</h1>\n", "</h2>\n", "</h3>\n", "</h4>\n", "</h5>\n", "</h6>\n"}

@(private = "file")
@(rodata)
BLOCKQUOTE_OPEN := [Alert_Kind]string{
	.None      = "<blockquote>\n",
	.Note      = "<blockquote class=\"markdown-alert-note\">\n",
	.Tip       = "<blockquote class=\"markdown-alert-tip\">\n",
	.Important = "<blockquote class=\"markdown-alert-important\">\n",
	.Warning   = "<blockquote class=\"markdown-alert-warning\">\n",
	.Caution   = "<blockquote class=\"markdown-alert-caution\">\n",
}

@(private = "file")
@(rodata)
TD_OPEN := [Table_Align]string{
	.None   = "<td>",
	.Left   = "<td style=\"text-align: left\">",
	.Center = "<td style=\"text-align: center\">",
	.Right  = "<td style=\"text-align: right\">",
}

@(private = "file")
@(rodata)
TH_OPEN := [Table_Align]string{
	.None   = "<th>",
	.Left   = "<th style=\"text-align: left\">",
	.Center = "<th style=\"text-align: center\">",
	.Right  = "<th style=\"text-align: right\">",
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
		idx := clamp(n.level, 1, 6) - 1
		hw_write_str(w, HEADING_OPEN[idx])
		render_inlines(w, n.inlines, depth + 1)
		hw_write_str(w, HEADING_CLOSE[idx])

	case ^Paragraph:
		if tight {
			render_inlines(w, n.inlines, depth + 1)
		} else {
			hw_write_str(w, "<p>")
			render_inlines(w, n.inlines, depth + 1)
			hw_write_str(w, "</p>\n")
		}

	case ^Block_Quote:
		hw_write_str(w, BLOCKQUOTE_OPEN[n.alert_kind])
		render_blocks(w, n.blocks, tight = false, depth = depth + 1)
		hw_write_str(w, "</blockquote>\n")

	case ^List:
		if n.ordered {
			if n.start == 1 {
				hw_write_str(w, "<ol>\n")
			} else {
				hw_write_str(w, "<ol start=\"")
				num_buf: [16]u8 = ---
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
		num_buf: [16]u8 = ---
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
	if cell.is_header {
		hw_write_str(w, TH_OPEN[cell.align])
		render_inlines(w, cell.inlines, depth + 1)
		hw_write_str(w, "</th>\n")
	} else {
		hw_write_str(w, TD_OPEN[cell.align])
		render_inlines(w, cell.inlines, depth + 1)
		hw_write_str(w, "</td>\n")
	}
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
			num_buf: [16]u8 = ---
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
			if i + 1 < len(inlines) {
				next_n := inlines[i + 1]
				_, is_sb := next_n.(^Soft_Break)
				_, is_hb := next_n.(^Hard_Break)
				if !is_sb && !is_hb {
					hw_write_byte(w, ' ')
				}
			}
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
			num_buf: [16]u8 = ---
			hw_write_byte(w, '[')
			hw_write_str(w, strconv.write_uint(num_buf[:], u64(num), 10))
			hw_write_byte(w, ']')
		case ^Task_Marker:
		}
	}
}
