#+vet explicit-allocators
package mimir_md

import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// =============================================================================
// Internal Parser State & Block Builder (Arena-Only, Zero Heap)
// =============================================================================

@(private)
Text_Chunk :: struct {
	next:         ^Text_Chunk,
	text:         string,
	src_start:    u32,
	src_end:      u32,
	lead_indent:  u16,
	has_newline:  bool,
	is_synthetic: bool,
}

@(private)
Block_Builder :: struct {
	kind:               Node_Kind,
	parent:             ^Block_Builder,
	first_child:        ^Block_Builder,
	last_child:         ^Block_Builder,
	next_sibling:       ^Block_Builder,
	prev_sibling:       ^Block_Builder,
	child_count:        u32,

	start_offset:       u32,
	end_offset:         u32,
	start_line:         u32,
	open:               bool,
	last_line_blank:    bool,
	last_line_checked:  bool,

	// Line text accumulation for leaf blocks (Paragraph, Heading, Code_Block, Html_Block).
	lines_head:         ^Text_Chunk,
	lines_tail:         ^Text_Chunk,
	lines_total_bytes:  u32,
	line_count:         u32,

	// List / List_Item metadata.
	list_ordered:       bool,
	list_marker:        u8,
	list_start:         u32,
	list_tight:         bool,
	item_marker_offset: int,
	item_padding:       int,

	// Heading metadata.
	heading_level:      u8,
	heading_style:      Heading_Style,
	content_start:      u32,
	content_end:        u32,

	// Code_Block metadata.
	code_fenced:        bool,
	code_fence_char:    u8,
	code_fence_len:     u16,
	code_fence_offset:  int,
	code_unclosed:      bool,
	info_start:         u32,
	info_end:           u32,
	info_raw:           string,
	body_start:         u32,
	body_end:           u32,
	body_has_lines:     bool,
	body_contiguous:    bool,

	// Html_Block metadata.
	html_kind:          u8,

	// Thematic_Break metadata.
	tb_marker:          u8,

	// Link_Ref_Def node (created when link ref defs are stripped from a paragraph).
	link_def:           ^Link_Ref_Def,

	// Phase 2 extension metadata (Frontmatter, Table, Block_Quote Alert, Footnote_Def).
	frontmatter:        ^Frontmatter,
	table_aligns:       []Table_Align,
	alert_kind:         Alert_Kind,
	fn_label:           string,
	fn_norm_label:      string,
	fn_label_start:     u32,
	fn_label_end:       u32,
}

@(private)
Parser :: struct {
	a:                       ^arena.Arena,
	src:                     string,
	source_id:               sp.Source_Id,
	base_offset:             u32,
	bag:                     ^diag.Diag_Bag,
	opts:                    Parse_Options,
	max_depth:               u32,
	max_link_paren_depth:    u32,
	max_ref_expansion_bytes: u32,

	root:                    ^Block_Builder,
	current:                 ^Block_Builder,
	refmap:                  Link_Ref_Map,
	fn_labels:               Footnote_Label_Set,
	fnmap:                   Footnote_Map,
	next_node_id:            u32,
	line_num:                u32,

	// Inline-phase DoS & OOM guards.
	ref_expansion_bytes:     u64,
	has_errors:              bool,
	oom_hit:                 bool,
	depth_limit_emitted:     bool,
	ref_limit_emitted:       bool,
}

@(private)
Line_Cursor :: struct {
	src:                    string,
	line_start:             int,
	line_end:               int, // before \r / \n
	next_line_start:        int, // after \r\n / \n / \r
	offset:                 int,
	column:                 int,
	first_nonspace:         int,
	first_nonspace_col:     int,
	indent:                 int,
	blank:                  bool,
	partially_consumed_tab: bool,
	has_crlf_or_cr:         bool,
}

@(private, require_results)
parser_next_id :: #force_inline proc "contextless" (p: ^Parser) -> Node_Id {
	id := Node_Id(p.next_node_id)
	p.next_node_id += 1
	return id
}

@(private, require_results)
parser_span :: #force_inline proc "contextless" (p: ^Parser, start, end: u32) -> sp.Span {
	max_local := u32(len(p.src))
	s := min(start, max_local)
	e := min(max(end, s), max_local)
	return sp.from_bounds(p.base_offset + s, p.base_offset + e)
}

@(private)
parser_emit_oom :: proc(p: ^Parser) {
	if p.oom_hit {
		return
	}
	p.oom_hit = true
	p.has_errors = true
	if p.bag != nil {
		diag.bag_push(p.bag, diag.Diagnostic{
			span      = sp.empty_at(p.base_offset),
			source_id = p.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "md.oom",
			hint      = "arena exhausted during Markdown parsing",
		})
	}
}

@(private)
parser_emit_diag :: proc(
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	severity: diag.Severity,
	tag, hint: string,
) {
	if severity == .Error {
		p.has_errors = true
	}
	if p.bag != nil {
		diag.bag_push(p.bag, diag.Diagnostic{
			span      = span,
			source_id = p.source_id,
			code      = code,
			severity  = severity,
			tag       = tag,
			hint      = hint,
		})
	}
}

// =============================================================================
// Line Cursor Operations (Exact CommonMark §2.2 4-Column Tab Stops)
// =============================================================================

@(private = "file")
line_cursor_init :: proc "contextless" (cur: ^Line_Cursor, src: string, pos: int) {
	end := simd_find_line_end(src, pos)
	next_pos := end
	has_cr := false
	if end < len(src) {
		if src[end] == '\r' {
			has_cr = true
			if end + 1 < len(src) && src[end + 1] == '\n' {
				next_pos = end + 2
			} else {
				next_pos = end + 1
			}
		} else if src[end] == '\n' {
			next_pos = end + 1
		}
	}
	cur^ = Line_Cursor{
		src             = src,
		line_start      = pos,
		line_end        = end,
		next_line_start = next_pos,
		offset          = pos,
		column          = 0,
		has_crlf_or_cr  = has_cr,
	}
	line_cursor_find_next_nonspace(cur)
}

@(private = "file")
line_cursor_find_next_nonspace :: proc "contextless" (cur: ^Line_Cursor) #no_bounds_check {
	i := cur.offset
	cols := cur.column
	src := cur.src
	end := cur.line_end

	for i < end {
		c := src[i]
		if c == ' ' {
			i += 1
			cols += 1
		} else if c == '\t' {
			i += 1
			cols += 4 - (cols % 4)
		} else {
			break
		}
	}

	cur.blank = i >= end
	cur.first_nonspace = i
	cur.first_nonspace_col = cols
	cur.indent = cols - cur.column
}

@(private = "file")
line_cursor_advance_offset :: proc "contextless" (
	cur: ^Line_Cursor,
	count: int,
	columns: bool,
) #no_bounds_check {
	rem := count
	src := cur.src
	end := cur.line_end

	for rem > 0 && cur.offset < end {
		c := src[cur.offset]
		if c == '\t' {
			chars_to_tab := 4 - (cur.column % 4)
			if columns {
				cur.partially_consumed_tab = chars_to_tab > rem
				chars_to_advance := rem if cur.partially_consumed_tab else chars_to_tab
				cur.column += chars_to_advance
				if !cur.partially_consumed_tab {
					cur.offset += 1
				}
				rem -= chars_to_advance
			} else {
				cur.partially_consumed_tab = false
				cur.column += chars_to_tab
				cur.offset += 1
				rem -= 1
			}
		} else {
			cur.partially_consumed_tab = false
			cur.offset += 1
			cur.column += 1
			rem -= 1
		}
	}
}

@(private = "file")
line_cursor_advance_next_nonspace :: #force_inline proc "contextless" (cur: ^Line_Cursor) {
	cur.offset = cur.first_nonspace
	cur.column = cur.first_nonspace_col
	cur.partially_consumed_tab = false
}

// =============================================================================
// Block Builder Tree & Chunk Helpers
// =============================================================================

@(private = "file", require_results)
alloc_block :: proc(p: ^Parser, kind: Node_Kind, start_offset: u32) -> ^Block_Builder {
	b, err := arena.alloc_clone(p.a, Block_Builder{
		kind         = kind,
		start_offset = start_offset,
		end_offset   = start_offset,
		start_line   = p.line_num,
		open         = true,
	})
	if err != nil {
		parser_emit_oom(p)
		return nil
	}
	return b
}

@(private = "file")
append_child_block :: proc "contextless" (parent, child: ^Block_Builder) {
	child.parent = parent
	child.prev_sibling = parent.last_child
	child.next_sibling = nil
	if parent.last_child != nil {
		parent.last_child.next_sibling = child
	} else {
		parent.first_child = child
	}
	parent.last_child = child
	parent.child_count += 1
}

@(private = "file")
unlink_child_block :: proc "contextless" (parent, child: ^Block_Builder) {
	if child.prev_sibling != nil {
		child.prev_sibling.next_sibling = child.next_sibling
	} else {
		parent.first_child = child.next_sibling
	}
	if child.next_sibling != nil {
		child.next_sibling.prev_sibling = child.prev_sibling
	} else {
		parent.last_child = child.prev_sibling
	}
	child.parent = nil
	child.prev_sibling = nil
	child.next_sibling = nil
	if parent.child_count > 0 {
		parent.child_count -= 1
	}
}

@(private = "file")
insert_before_block :: proc "contextless" (parent, ref, node: ^Block_Builder) {
	node.parent = parent
	node.next_sibling = ref
	node.prev_sibling = ref.prev_sibling
	if ref.prev_sibling != nil {
		ref.prev_sibling.next_sibling = node
	} else {
		parent.first_child = node
	}
	ref.prev_sibling = node
	parent.child_count += 1
}

@(private = "file", require_results)
block_depth :: proc "contextless" (b: ^Block_Builder) -> u32 {
	d: u32 = 0
	for cur := b; cur != nil; cur = cur.parent {
		d += 1
	}
	return d
}

@(private = "file", require_results)
block_add_line :: proc(
	p: ^Parser,
	b: ^Block_Builder,
	cur: ^Line_Cursor,
	include_newline: bool,
) -> bool {
	if p.oom_hit {
		return false
	}

	line_bytes_start := cur.offset
	text: string
	is_synth := false

	if cur.partially_consumed_tab {
		// Remaining spaces from a partially consumed tab + bytes after the tab.
		spaces := 4 - (cur.column % 4)
		rest_start := min(cur.offset + 1, cur.line_end)
		rest := cur.src[rest_start:cur.line_end]
		buf, err := arena.alloc_slice(p.a, u8, spaces + len(rest))
		if err != nil {
			parser_emit_oom(p)
			return false
		}
		for s in 0 ..< spaces {
			buf[s] = ' '
		}
		if len(rest) > 0 {
			copy(buf[spaces:], rest)
		}
		text = string(buf)
		is_synth = true
	} else {
		text = cur.src[cur.offset:cur.line_end]
	}

	// Replace NUL (0x00) with U+FFFD per CommonMark §2.3.
	if simd_find_byte(text, 0, len(text), 0) < len(text) {
		replaced, ok := replace_nul_bytes(p.a, text)
		if !ok {
			parser_emit_oom(p)
			return false
		}
		text = replaced
		is_synth = true
	}

	chunk, err := arena.alloc_clone(p.a, Text_Chunk{
		text         = text,
		src_start    = u32(line_bytes_start),
		src_end      = u32(cur.line_end),
		lead_indent  = u16(min(max(cur.indent, 0), int(max(u16)))),
		has_newline  = include_newline,
		is_synthetic = is_synth || cur.has_crlf_or_cr,
	})
	if err != nil {
		parser_emit_oom(p)
		return false
	}

	add_bytes := u64(len(text)) + (u64(1) if include_newline else u64(0))
	if u64(b.lines_total_bytes) + add_bytes > u64(max(u32)) {
		parser_emit_oom(p)
		return false
	}

	if b.lines_tail != nil {
		b.lines_tail.next = chunk
	} else {
		b.lines_head = chunk
	}
	b.lines_tail = chunk
	b.lines_total_bytes += u32(add_bytes)
	b.line_count += 1
	b.end_offset = u32(cur.next_line_start)

	if b.kind == .Code_Block {
		if !b.body_has_lines {
			b.body_start = u32(line_bytes_start)
			b.body_has_lines = true
			if is_synth || cur.has_crlf_or_cr || !b.code_fenced {
				b.body_contiguous = false
			}
		} else if b.body_contiguous {
			// Contiguous iff this line starts immediately after the previous line's '\n'.
			if is_synth || cur.has_crlf_or_cr || u32(line_bytes_start) != b.body_end {
				b.body_contiguous = false
			}
		}
		b.body_end = u32(cur.next_line_start)
	}

	return true
}

@(private, require_results)
replace_nul_bytes :: proc(a: ^arena.Arena, s: string) -> (string, bool) {
	nul_count := 0
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			nul_count += 1
		}
	}
	if nul_count == 0 {
		return s, true
	}
	buf, err := arena.alloc_slice(a, u8, len(s) + nul_count * 2)
	if err != nil {
		return "", false
	}
	w := 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b == 0 {
			buf[w] = 0xEF
			buf[w + 1] = 0xBF
			buf[w + 2] = 0xBD
			w += 3
		} else {
			buf[w] = b
			w += 1
		}
	}
	return string(buf[:w]), true
}

// Join accumulated Text_Chunks into a single arena string.
@(private = "file", require_results)
chunks_to_string :: proc(p: ^Parser, head: ^Text_Chunk, total_bytes: u32) -> string {
	if head == nil || total_bytes == 0 {
		return ""
	}
	// Zero-copy fast path: single chunk without trailing newline.
	if head.next == nil && !head.has_newline {
		return head.text
	}
	buf, err := arena.alloc_slice(p.a, u8, int(total_bytes))
	if err != nil {
		parser_emit_oom(p)
		return ""
	}
	w := 0
	for ch := head; ch != nil; ch = ch.next {
		if len(ch.text) > 0 {
			copy(buf[w:], ch.text)
			w += len(ch.text)
		}
		if ch.has_newline {
			buf[w] = '\n'
			w += 1
		}
	}
	return string(buf[:w])
}

// =============================================================================
// Phase 1 Entry Point: Line-by-Line Block Structure Parsing
// =============================================================================

@(private)
parse_blocks :: proc(p: ^Parser, start_pos: int) {
	root := alloc_block(p, .Document, u32(start_pos))
	if root == nil {
		return
	}
	p.root = root
	p.current = root

	pos := start_pos
	n := len(p.src)

	// Optional leading Frontmatter block (line 1 only, before any other blocks).
	if .Frontmatter in p.opts.dialects {
		if fm, fm_next, fm_ok := try_parse_frontmatter(p, pos); fm_ok {
			fm_blk := alloc_block(p, .Frontmatter, u32(pos))
			if fm_blk == nil {
				return
			}
			fm_blk.open = false
			fm_blk.end_offset = u32(fm_next)
			fm_blk.frontmatter = fm
			append_child_block(root, fm_blk)
			pos = fm_next
		}
		if p.oom_hit {
			return
		}
	}

	for pos < n && !p.oom_hit {
		p.line_num += 1
		cur: Line_Cursor
		line_cursor_init(&cur, p.src, pos)
		process_line(p, &cur)
		pos = cur.next_line_start
	}

	// Finalize all remaining open blocks down to root.
	end_off := u32(len(p.src))
	for p.current != nil && !p.oom_hit {
		finalize_block(p, p.current, end_off)
		p.current = p.current.parent
	}
	root.end_offset = end_off
}

// =============================================================================
// Line Processing (CommonMark Appendix A)
// =============================================================================

@(private = "file")
process_line :: proc(p: ^Parser, cur: ^Line_Cursor) {
	container := p.root
	all_matched := true
	last_matched_container := p.root

	// Step 1: Check open blocks along the spine from root to tip.
	for container.last_child != nil && container.last_child.open {
		container = container.last_child
		line_cursor_find_next_nonspace(cur)

		switch container.kind {
		case .Block_Quote:
			if !cur.blank && cur.indent <= 3 && cur.src[cur.first_nonspace] == '>' {
				line_cursor_advance_next_nonspace(cur)
				line_cursor_advance_offset(cur, 1, false) // consume '>'
				// Optional single space or 1 column of tab after '>'.
				if cur.offset < cur.line_end {
					next_b := cur.src[cur.offset]
					if next_b == ' ' || next_b == '\t' {
						line_cursor_advance_offset(cur, 1, true)
					}
				}
			} else {
				all_matched = false
			}

		case .List_Item:
			if cur.blank {
				if container.first_child == nil {
					// CommonMark §5.2: A list item can begin with at most one blank line.
					all_matched = false
				} else {
					line_cursor_advance_next_nonspace(cur)
				}
			} else if cur.indent >= container.item_padding {
				line_cursor_advance_offset(cur, container.item_padding, true)
			} else {
				all_matched = false
			}

		case .List:
			// List continues as long as its open List_Item child matches (or new item opens below).

		case .Code_Block:
			if !container.code_fenced {
				// Indented code block.
				if cur.indent >= 4 {
					line_cursor_advance_offset(cur, 4, true)
				} else if cur.blank {
					line_cursor_advance_next_nonspace(cur)
				} else {
					all_matched = false
				}
			} else {
				// Fenced code block: check for closing fence!
				if !cur.blank && cur.indent <= 3 &&
					cur.src[cur.first_nonspace] == container.code_fence_char {
					if is_closing_code_fence(cur, container.code_fence_char, int(container.code_fence_len)) {
						// Closing fence matched: finalize fenced code block and finish line!
						container.code_unclosed = false
						container.end_offset = u32(cur.next_line_start)
						finalize_block(p, container, u32(cur.next_line_start))
						p.current = container.parent
						return
					}
				}
				// Strip up to code_fence_offset leading columns.
				if container.code_fence_offset > 0 {
					cols_to_strip := min(container.code_fence_offset, cur.indent)
					if cols_to_strip > 0 {
						line_cursor_advance_offset(cur, cols_to_strip, true)
					}
				}
			}

		case .Html_Block:
			if cur.blank && (container.html_kind == 6 || container.html_kind == 7) {
				all_matched = false
			}

		case .Paragraph:
			if cur.blank {
				all_matched = false
			}

		case .Table:
			if cur.blank {
				all_matched = false
			}

		case .Footnote_Def:
			if cur.blank {
				line_cursor_advance_next_nonspace(cur)
			} else if cur.indent >= 4 {
				line_cursor_advance_offset(cur, 4, true)
			} else {
				all_matched = false
			}

		case .Heading, .Thematic_Break, .Link_Ref_Def, .Document,
			.Frontmatter, .Table_Row, .Table_Cell,
			.Invalid, .Text, .Soft_Break, .Hard_Break, .Code_Span, .Emphasis,
			.Strong, .Link, .Image, .Autolink, .Html_Inline, .Strikethrough,
			.Footnote_Ref, .Task_Marker:
			// Leaf blocks that close immediately (Heading, Thematic_Break) are never open here.
		}

		if !all_matched {
			container = container.parent
			break
		}
		last_matched_container = container
	}

	old_tip := p.current
	tip := last_matched_container

	// Helper closure-equivalent: close unmatched blocks above `last_matched_container`.
	close_unmatched :: proc(p: ^Parser, old_tip, last_matched: ^Block_Builder, end_off: u32) {
		cur_b := old_tip
		for cur_b != nil && cur_b != last_matched && !p.oom_hit {
			parent := cur_b.parent
			finalize_block(p, cur_b, end_off)
			cur_b = parent
		}
		p.current = last_matched
	}

	// Step 2: Check for new block starts (unless inside a non-container leaf like code/html).
	maybe_lazy := old_tip.kind == .Paragraph
	unmatched_closed := false

	for !block_is_leaf_preserving(tip) {
		line_cursor_find_next_nonspace(cur)
		indented := cur.indent >= 4

		if !indented && !cur.blank {
			b := cur.src[cur.first_nonspace]

			// 2a. Block Quote (`>`)
			if b == '>' {
				if !unmatched_closed {
					close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
					if p.oom_hit {
						return
					}
					unmatched_closed = true
				}
				if block_depth(tip) >= p.max_depth {
					emit_depth_limit(p, u32(cur.first_nonspace))
					break
				}
				line_cursor_advance_next_nonspace(cur)
				line_cursor_advance_offset(cur, 1, false)
				if cur.offset < cur.line_end {
					nb := cur.src[cur.offset]
					if nb == ' ' || nb == '\t' {
						line_cursor_advance_offset(cur, 1, true)
					}
				}
				bq := add_child_block(p, tip, .Block_Quote, u32(cur.line_start))
				if bq == nil {
					return
				}
				tip = bq
				maybe_lazy = false
				continue
			}

			// 2b. ATX Heading (`#`..`######`)
			if b == '#' {
				if level, content_start, content_end, ok := match_atx_heading(cur); ok {
					if !unmatched_closed {
						close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						unmatched_closed = true
					}
					h := add_child_block(p, tip, .Heading, u32(cur.first_nonspace))
					if h == nil {
						return
					}
					h.heading_level = level
					h.heading_style = .ATX
					h.content_start = u32(content_start)
					h.content_end = u32(content_end)
					h.end_offset = u32(cur.next_line_start)
					// Store trimmed content as a single chunk.
					if content_end > content_start {
						text := cur.src[content_start:content_end]
						if simd_find_byte(text, 0, len(text), 0) < len(text) {
							rep, rep_ok := replace_nul_bytes(p.a, text)
							if !rep_ok {
								parser_emit_oom(p)
								return
							}
							text = rep
						}
						if u64(len(text)) > u64(max(u32)) {
							parser_emit_oom(p)
							return
						}
						ch, ch_err := arena.alloc_clone(p.a, Text_Chunk{
							text      = text,
							src_start = u32(content_start),
							src_end   = u32(content_end),
						})
						if ch_err != nil {
							parser_emit_oom(p)
							return
						}
						h.lines_head = ch
						h.lines_tail = ch
						h.lines_total_bytes = u32(len(text))
						h.line_count = 1
					}
					finalize_block(p, h, u32(cur.next_line_start))
					if p.oom_hit {
						return
					}
					p.current = h.parent
					set_last_line_blank_chain(h.parent, false)
					return
				}
			}

			// 2c. Fenced Code Block (``` or ~~~)
			if b == '`' || b == '~' {
				if fence_char, fence_len, info_start, info_end, ok := match_code_fence_open(cur); ok {
					if !unmatched_closed {
						close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						unmatched_closed = true
					}
					cb := add_child_block(p, tip, .Code_Block, u32(cur.first_nonspace))
					if cb == nil {
						return
					}
					cb.code_fenced = true
					cb.code_unclosed = true
					cb.code_fence_char = fence_char
					cb.code_fence_len = u16(min(fence_len, int(max(u16))))
					cb.code_fence_offset = cur.indent
					cb.info_start = u32(info_start)
					cb.info_end = u32(info_end)
					cb.info_raw = cur.src[info_start:info_end]
					cb.body_contiguous = (cur.indent == 0 && cb.parent == p.root)
					cb.body_start = u32(cur.next_line_start)
					cb.body_end = u32(cur.next_line_start)
					cb.end_offset = u32(cur.next_line_start)
					p.current = cb
					set_last_line_blank_chain(cb, false)
					return
				}
			}

			// 2d. HTML Block (types 1–7; type 7 cannot interrupt a paragraph or table!)
			if b == '<' {
				if html_kind, ok := match_html_block_open(cur, can_interrupt_paragraph = (tip.kind != .Paragraph && tip.kind != .Table && !maybe_lazy)); ok {
					// Wait: if maybe_lazy is true (old_tip is Paragraph) and unmatched is NOT closed,
					// only types 1-6 can interrupt old_tip! Type 7 cannot interrupt old_tip.
					if html_kind < 7 || (!maybe_lazy && tip.kind != .Paragraph && tip.kind != .Table) {
						if !unmatched_closed {
							close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
							if p.oom_hit {
								return
							}
							unmatched_closed = true
						}
						hb := add_child_block(p, tip, .Html_Block, u32(cur.offset))
						if hb == nil {
							return
						}
						hb.html_kind = html_kind
						tip = hb
						break // leave line content to be added to HTML block below!
					}
				}
			}

			// 2e. Setext Heading Underline (only if tip is a Paragraph and unmatched wasn't broken!)
			if tip.kind == .Paragraph && (b == '=' || b == '-') {
				if level, ok := match_setext_underline(cur); ok {
					// First strip any leading Link Reference Definitions from the paragraph!
					if !strip_link_ref_defs_from_paragraph(p, tip) {
						return
					}
					// Only convert to Setext Heading if non-empty paragraph content remains!
					if tip.lines_head != nil && tip.lines_total_bytes > 0 {
						tip.kind = .Heading
						tip.heading_level = level
						tip.heading_style = .Setext
						tip.content_start = tip.lines_head.src_start
						tip.content_end = tip.lines_tail.src_end
						tip.end_offset = u32(cur.next_line_start)
						finalize_block(p, tip, u32(cur.next_line_start))
						if p.oom_hit {
							return
						}
						p.current = tip.parent
						set_last_line_blank_chain(tip.parent, false)
						return
					}
					// If paragraph became empty (it was 100% link ref defs), unlink the empty paragraph
					// and let this line fall through to thematic break / new paragraph!
					parent := tip.parent
					unlink_child_block(parent, tip)
					tip = parent
					p.current = parent
					last_matched_container = parent
					old_tip = parent
					maybe_lazy = false
				}
			}

			// 2e-bis. GFM Table Delimiter Row (only when .Tables enabled and tip is an open Paragraph)
			if .Tables in p.opts.dialects && tip.kind == .Paragraph && (b == '|' || b == '-' || b == ':') {
				if aligns, tbl_ok := match_table_delimiter_row(p, cur); tbl_ok {
					if p.oom_hit {
						return
					}
					if tip.lines_tail != nil {
						hdr := tip.lines_tail
						can_start_table := false
						if tip.line_count == 1 {
							can_start_table = true
						} else if hdr.lead_indent <= 3 && len(hdr.text) > 0 && hdr.text[0] == '|' {
							// Interrupt a multi-line paragraph only when the header line starts with '|'.
							can_start_table = true
						}

						if can_start_table && count_table_row_cells(hdr.text) == len(aligns) {
							if tip.line_count == 1 {
								tip.kind = .Table
								tip.table_aligns = aligns
								tip.end_offset = u32(cur.next_line_start)
								p.current = tip
								set_last_line_blank_chain(tip, false)
								return
							}
							// Split off hdr from the preceding paragraph lines.
							prev_ch := tip.lines_head
							for prev_ch != nil && prev_ch.next != hdr {
								prev_ch = prev_ch.next
							}
							if prev_ch != nil {
								prev_ch.next = nil
								tip.lines_tail = prev_ch
								tip.line_count -= 1
								hdr_bytes := u32(len(hdr.text)) + (1 if hdr.has_newline else 0)
								if tip.lines_total_bytes >= hdr_bytes {
									tip.lines_total_bytes -= hdr_bytes
								}
								parent := tip.parent
								finalize_block(p, tip, hdr.src_start)
								if p.oom_hit {
									return
								}
								tbl := add_child_block(p, parent, .Table, hdr.src_start)
								if tbl == nil {
									return
								}
								hdr.next = nil
								tbl.lines_head = hdr
								tbl.lines_tail = hdr
								tbl.lines_total_bytes = u32(len(hdr.text))
								tbl.line_count = 1
								tbl.table_aligns = aligns
								tbl.end_offset = u32(cur.next_line_start)
								p.current = tbl
								set_last_line_blank_chain(tbl, false)
								return
							}
						}
					}
				}
				if p.oom_hit {
					return
				}
			}

			// 2f. Thematic Break (`***`, `---`, `___`)
			if b == '*' || b == '-' || b == '_' {
				if marker, ok := match_thematic_break(cur); ok {
					if !unmatched_closed {
						close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						unmatched_closed = true
					}
					tb := add_child_block(p, tip, .Thematic_Break, u32(cur.first_nonspace))
					if tb == nil {
						return
					}
					tb.tb_marker = marker
					tb.end_offset = u32(cur.next_line_start)
					finalize_block(p, tb, u32(cur.next_line_start))
					if p.oom_hit {
						return
					}
					p.current = tb.parent
					set_last_line_blank_chain(tb.parent, false)
					return
				}
			}

			// 2g. List Item (`-`, `+`, `*`, `1.`, `1)`)
			in_para := tip.kind == .Paragraph
			if lm, ok := match_list_marker(cur, in_para); ok {
				if !unmatched_closed {
					close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
					if p.oom_hit {
						return
					}
					unmatched_closed = true
				}
				if block_depth(tip) >= p.max_depth {
					emit_depth_limit(p, u32(cur.first_nonspace))
					break
				}
				// Advance cursor past marker + delimiter spaces (already computed in lm).
				line_cursor_advance_next_nonspace(cur)
				line_cursor_advance_offset(cur, lm.marker_bytes, false)
				if lm.spaces_to_consume > 0 {
					line_cursor_advance_offset(cur, lm.spaces_to_consume, true)
				}

				// If tip is not a matching List, close non-matching List or open a new List.
				if tip.kind != .List || tip.list_ordered != lm.ordered || tip.list_marker != lm.marker {
					if tip.kind == .List {
						finalize_block(p, tip, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						tip = tip.parent
						p.current = tip
					}
					lst := add_child_block(p, tip, .List, u32(cur.line_start))
					if lst == nil {
						return
					}
					lst.list_ordered = lm.ordered
					lst.list_marker = lm.marker
					lst.list_start = lm.start
					lst.list_tight = true
					tip = lst
				}

				item := add_child_block(p, tip, .List_Item, u32(cur.line_start))
				if item == nil {
					return
				}
				item.item_marker_offset = lm.marker_offset
				item.item_padding = lm.padding
				tip = item
				maybe_lazy = false
				continue
			}

			// 2g-bis. Footnote Definition (`[^label]: ...`) when .Footnotes enabled.
			if .Footnotes in p.opts.dialects && b == '[' {
				if lstart, lend, after_colon, fn_ok := match_footnote_def_open(cur); fn_ok {
					if !unmatched_closed {
						close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						unmatched_closed = true
					}
					// Footnote definitions cannot nest directly inside another Footnote_Def.
					if tip.kind == .Footnote_Def {
						finalize_block(p, tip, u32(cur.line_start))
						if p.oom_hit {
							return
						}
						tip = tip.parent
						p.current = tip
					}
					if block_depth(tip) >= p.max_depth {
						emit_depth_limit(p, u32(cur.first_nonspace))
						break
					}

					raw_label := cur.src[lstart:lend]
					norm_label, norm_oom := normalize_footnote_label(p.a, raw_label)
					if norm_oom {
						parser_emit_oom(p)
						return
					}
					if !fnlabel_set_insert(&p.fn_labels, p.a, norm_label, raw_label) {
						parser_emit_oom(p)
						return
					}

					// Advance cursor past `[^label]:` and any spaces/tabs immediately after ':'.
					cur.offset = after_colon
					cur.column = cur.first_nonspace_col + (after_colon - cur.first_nonspace)
					cur.partially_consumed_tab = false
					for cur.offset < cur.line_end && (cur.src[cur.offset] == ' ' || cur.src[cur.offset] == '\t') {
						line_cursor_advance_offset(cur, 1, false)
					}

					fn := add_child_block(p, tip, .Footnote_Def, u32(cur.line_start))
					if fn == nil {
						return
					}
					fn.fn_label = raw_label
					fn.fn_norm_label = norm_label
					fn.fn_label_start = u32(lstart)
					fn.fn_label_end = u32(lend)
					tip = fn
					maybe_lazy = false
					continue
				}
			}
		}

		// 2h. Indented Code Block (4+ spaces when NOT interrupting a paragraph/table and not blank)
		if indented && !cur.blank && tip.kind != .Paragraph && tip.kind != .Table && !maybe_lazy && (unmatched_closed || old_tip.kind != .Table) {
			if !unmatched_closed {
				close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
				if p.oom_hit {
					return
				}
				unmatched_closed = true
			}
			line_cursor_advance_offset(cur, 4, true)
			cb := add_child_block(p, tip, .Code_Block, u32(cur.offset))
			if cb == nil {
				return
			}
			cb.code_fenced = false
			cb.body_contiguous = false
			tip = cb
			break
		}

		// No new container or leaf block started on this line.
		break
	}

	// Step 3: Incorporate remaining line text into the appropriate leaf block!
	line_cursor_find_next_nonspace(cur)

	// Lazy paragraph continuation: if unmatched blocks weren't closed, the line is non-blank,
	// and old_tip is a Paragraph, append lazily to old_tip!
	if !unmatched_closed && !cur.blank && old_tip.kind == .Paragraph {
		line_cursor_advance_next_nonspace(cur)
		if !block_add_line(p, old_tip, cur, include_newline = true) {
			return
		}
		set_last_line_blank_chain(old_tip, false)
		return
	}

	// Close any unmatched blocks now.
	if !unmatched_closed {
		close_unmatched(p, old_tip, last_matched_container, u32(cur.line_start))
		if p.oom_hit {
			return
		}
	}

	// Handle blank line!
	if cur.blank {
		if tip.kind == .Code_Block {
			// Inside fenced or indented code block: add blank line to code content!
			if !block_add_line(p, tip, cur, include_newline = true) {
				return
			}
			if !tip.code_fenced {
				// Indented code block tracks last_line_blank for loose-list detection.
				set_last_line_blank_chain(tip, true)
			} else {
				set_last_line_blank_chain(tip, false)
			}
			return
		}
		if tip.kind == .Html_Block {
			// HTML blocks 1-5 preserve blank lines and check end condition.
			if !block_add_line(p, tip, cur, include_newline = true) {
				return
			}
			if match_html_block_end(cur, tip.html_kind) {
				finalize_block(p, tip, u32(cur.next_line_start))
				if p.oom_hit {
					return
				}
				p.current = tip.parent
			}
			set_last_line_blank_chain(tip, false)
			return
		}
		// Mark last_line_blank on tip and ancestors (respecting CommonMark exceptions).
		if should_mark_last_line_blank(tip, p.line_num) {
			set_last_line_blank_chain(tip, true)
		}
		return
	}

	// Non-blank line!
	switch tip.kind {
	case .Code_Block:
		if !block_add_line(p, tip, cur, include_newline = true) {
			return
		}
		set_last_line_blank_chain(tip, false)

	case .Html_Block:
		if !block_add_line(p, tip, cur, include_newline = true) {
			return
		}
		set_last_line_blank_chain(tip, false)
		if tip.html_kind <= 5 && match_html_block_end(cur, tip.html_kind) {
			finalize_block(p, tip, u32(cur.next_line_start))
			if p.oom_hit {
				return
			}
			p.current = tip.parent
		}

	case .Paragraph:
		line_cursor_advance_next_nonspace(cur)
		if !block_add_line(p, tip, cur, include_newline = true) {
			return
		}
		set_last_line_blank_chain(tip, false)

	case .Table:
		line_cursor_advance_next_nonspace(cur)
		if !block_add_line(p, tip, cur, include_newline = false) {
			return
		}
		set_last_line_blank_chain(tip, false)

	case .Document, .Block_Quote, .List, .List_Item, .Footnote_Def:
		// Open a new Paragraph!
		line_cursor_advance_next_nonspace(cur)
		para := add_child_block(p, tip, .Paragraph, u32(cur.offset))
		if para == nil {
			return
		}
		if !block_add_line(p, para, cur, include_newline = true) {
			return
		}
		p.current = para
		set_last_line_blank_chain(para, false)

	case .Heading, .Thematic_Break, .Link_Ref_Def, .Frontmatter, .Table_Row,
		.Table_Cell, .Invalid, .Text, .Soft_Break, .Hard_Break, .Code_Span,
		.Emphasis, .Strong, .Link, .Image, .Autolink, .Html_Inline, .Strikethrough,
		.Footnote_Ref, .Task_Marker:
		// Never open at this point.
	}
}

@(private = "file", require_results)
block_is_leaf_preserving :: #force_inline proc "contextless" (b: ^Block_Builder) -> bool {
	return b.kind == .Code_Block || b.kind == .Html_Block
}

@(private = "file", require_results)
add_child_block :: proc(
	p: ^Parser,
	parent: ^Block_Builder,
	kind: Node_Kind,
	start_offset: u32,
) -> ^Block_Builder {
	// If parent is a container that cannot directly contain `kind` (e.g. List can only contain List_Item),
	// finalize parent first.
	target := parent
	for target != nil && !can_contain(target.kind, kind) {
		finalize_block(p, target, start_offset)
		if p.oom_hit {
			return nil
		}
		target = target.parent
	}
	if target == nil {
		target = p.root
	}
	child := alloc_block(p, kind, start_offset)
	if child == nil {
		return nil
	}
	append_child_block(target, child)
	p.current = child
	return child
}

@(private = "file", require_results)
can_contain :: #force_inline proc "contextless" (parent_kind, child_kind: Node_Kind) -> bool {
	switch parent_kind {
	case .Document, .Block_Quote, .List_Item:
		return child_kind != .List_Item
	case .Footnote_Def:
		return child_kind != .List_Item && child_kind != .Footnote_Def
	case .List:
		return child_kind == .List_Item
	case .Paragraph, .Heading, .Code_Block, .Html_Block, .Thematic_Break, .Link_Ref_Def,
		.Frontmatter, .Table, .Table_Row, .Table_Cell,
		.Invalid, .Text, .Soft_Break, .Hard_Break, .Code_Span, .Emphasis, .Strong,
		.Link, .Image, .Autolink, .Html_Inline, .Strikethrough, .Footnote_Ref, .Task_Marker:
		return false
	}
	return false
}

@(private = "file", require_results)
should_mark_last_line_blank :: #force_inline proc "contextless" (
	b: ^Block_Builder,
	line_num: u32,
) -> bool {
	if b == nil {
		return false
	}
	if b.kind == .Block_Quote || b.kind == .Heading || b.kind == .Thematic_Break {
		return false
	}
	if b.kind == .Code_Block && b.code_fenced {
		return false
	}
	if b.kind == .List_Item && b.first_child == nil && b.start_line == line_num {
		return false
	}
	return true
}

@(private = "file")
set_last_line_blank_chain :: proc "contextless" (b: ^Block_Builder, is_blank: bool) {
	// For blank lines, also mark the last closed child of a container if applicable
	// (e.g. a blank line after a paragraph or blockquote inside a list item marks that child
	// as ending with a blank line for tight/loose list detection!).
	if is_blank && b != nil && (b.kind == .List_Item || b.kind == .List || b.kind == .Block_Quote || b.kind == .Document) {
		if b.last_child != nil && !b.last_child.open {
			b.last_child.last_line_blank = true
		}
	}
	for cur := b; cur != nil; cur = cur.parent {
		cur.last_line_blank = is_blank
	}
}

@(private)
emit_depth_limit :: proc(p: ^Parser, local_off: u32) {
	if p.depth_limit_emitted {
		return
	}
	p.depth_limit_emitted = true
	clamped := min(local_off, u32(len(p.src)))
	parser_emit_diag(
		p,
		DIAG_M_MD_DEPTH_LIMIT,
		sp.empty_at(p.base_offset + clamped),
		.Warning,
		"md.depth_limit",
		"maximum container nesting depth reached",
	)
}

// =============================================================================
// Block Finalization (CommonMark §4.4, §4.5, §4.7, §5.3)
// =============================================================================

@(private = "file")
finalize_block :: proc(p: ^Parser, b: ^Block_Builder, end_offset: u32) {
	if p.oom_hit || b == nil || !b.open {
		return
	}
	b.open = false
	if end_offset > b.end_offset {
		b.end_offset = end_offset
	}

	switch b.kind {
	case .Paragraph:
		// Check for GitHub Blockquote Alert marker on first line of a Block_Quote's first paragraph!
		if .Blockquote_Alerts in p.opts.dialects &&
			b.parent != nil &&
			b.parent.kind == .Block_Quote &&
			b.parent.first_child == b &&
			b.parent.alert_kind == .None &&
			b.lines_head != nil {
			if ak, ak_ok := match_blockquote_alert(b.lines_head.text); ak_ok {
				b.parent.alert_kind = ak
				popped := b.lines_head
				b.lines_head = popped.next
				if b.lines_head == nil {
					b.lines_tail = nil
					b.lines_total_bytes = 0
					b.line_count = 0
				} else {
					popped_bytes := u32(len(popped.text)) + (1 if popped.has_newline else 0)
					if b.lines_total_bytes >= popped_bytes {
						b.lines_total_bytes -= popped_bytes
					}
					if b.line_count > 0 {
						b.line_count -= 1
					}
				}
			}
		}

		// Strip any leading Link Reference Definitions from the paragraph!
		if !strip_link_ref_defs_from_paragraph(p, b) {
			return
		}
		// If paragraph is now empty (100% link reference definitions or alert tag only), unlink it from its parent!
		if b.lines_head == nil || b.lines_total_bytes == 0 {
			if b.parent != nil {
				unlink_child_block(b.parent, b)
			}
		}

	case .Code_Block:
		if b.code_fenced {
			// Check if fenced code block was never explicitly closed (reached EOF/parent close).
			if p.opts.strict_diagnostics && b.code_unclosed {
				parser_emit_diag(
					p,
					DIAG_M_MD_UNCLOSED_FENCE,
					parser_span(p, b.start_offset, b.end_offset),
					.Warning,
					"md.unclosed_fence",
					"fenced code block reached end of container without closing fence",
				)
			}
		} else {
			// Indented code block: strip trailing blank lines!
			strip_trailing_blank_chunks(b)
		}

	case .List:
		// Determine exact tight vs loose list status per CommonMark §5.3.
		b.list_tight = true
		for item := b.first_child; item != nil; item = item.next_sibling {
			// Check for blank line between items.
			if ends_with_blank_line(item) && item.next_sibling != nil {
				b.list_tight = false
				break
			}
			// Check for blank line directly between two block-level elements in item.
			for sub := item.first_child; sub != nil; sub = sub.next_sibling {
				if ends_with_blank_line(sub) && (item.next_sibling != nil || sub.next_sibling != nil) {
					b.list_tight = false
					break
				}
			}
			if !b.list_tight {
				break
			}
		}

	case .Document, .Block_Quote, .List_Item, .Heading, .Html_Block, .Thematic_Break, .Link_Ref_Def,
		.Frontmatter, .Table, .Table_Row, .Table_Cell, .Footnote_Def,
		.Invalid, .Text, .Soft_Break, .Hard_Break, .Code_Span, .Emphasis, .Strong,
		.Link, .Image, .Autolink, .Html_Inline, .Strikethrough, .Footnote_Ref, .Task_Marker:
	}
}

@(private = "file", require_results)
ends_with_blank_line :: proc "contextless" (b: ^Block_Builder) -> bool {
	cur := b
	for cur != nil {
		if cur.last_line_blank {
			return true
		}
		if cur.kind == .List || cur.kind == .List_Item {
			cur = cur.last_child
		} else {
			return false
		}
	}
	return false
}

@(private = "file")
strip_trailing_blank_chunks :: proc "contextless" (b: ^Block_Builder) {
	// Find the last non-blank chunk.
	last_nonblank: ^Text_Chunk = nil
	new_total: u32 = 0
	running: u32 = 0
	new_count: u32 = 0
	running_count: u32 = 0

	for ch := b.lines_head; ch != nil; ch = ch.next {
		running += u32(len(ch.text)) + (1 if ch.has_newline else 0)
		running_count += 1
		if !is_blank_str(ch.text) {
			last_nonblank = ch
			new_total = running
			new_count = running_count
		}
	}

	if last_nonblank == nil {
		b.lines_head = nil
		b.lines_tail = nil
		b.lines_total_bytes = 0
		b.line_count = 0
	} else {
		last_nonblank.next = nil
		b.lines_tail = last_nonblank
		b.lines_total_bytes = new_total
		b.line_count = new_count
		b.body_end = last_nonblank.src_end
	}
}

@(private = "file", require_results)
is_blank_str :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

// =============================================================================
// Link Reference Definition Extraction from Paragraph Start (CommonMark §4.7)
// =============================================================================

@(private = "file", require_results)
strip_link_ref_defs_from_paragraph :: proc(p: ^Parser, para: ^Block_Builder) -> bool {
	if para.lines_head == nil {
		return true
	}
	// Quick reject: a link ref def MUST begin with '[' (paragraph lines already had leading ws stripped).
	if len(para.lines_head.text) == 0 || para.lines_head.text[0] != '[' {
		return true
	}

	// Flatten paragraph lines into a single contiguous string (with '\n' between lines, no trailing '\n' on last line).
	raw := join_paragraph_lines_raw(p, para)
	if p.oom_hit {
		return false
	}

	pos := 0
	n := len(raw)
	base_src_start := para.lines_head.src_start
	any_def := false

	for pos < n {
		// Skip up to 3 leading spaces (only relevant after first def if next line had leading spaces).
		ws_start := pos
		spaces := 0
		for pos < n && raw[pos] == ' ' && spaces < 3 {
			pos += 1
			spaces += 1
		}
		if pos >= n || raw[pos] != '[' {
			pos = ws_start
			break
		}

		def_start := pos
		def, consumed, ok := parse_link_ref_def_at(p, raw, pos, base_src_start)
		if p.oom_hit {
			return false
		}
		if !ok {
			pos = ws_start
			break
		}

		any_def = true
		pos = def_start + consumed

		inserted, oom := refmap_insert(&p.refmap, p.a, def)
		if oom {
			parser_emit_oom(p)
			return false
		}
		if !inserted && p.opts.strict_diagnostics {
			parser_emit_diag(
				p,
				DIAG_M_MD_DUPLICATE_LINK_REF,
				def.span,
				.Warning,
				"md.duplicate_link_ref",
				"duplicate link reference definition (first definition wins)",
			)
		}

		// Record the Link_Ref_Def block sibling before the paragraph so AST preserves it!
		if para.parent != nil {
			def_blk := alloc_block(p, .Link_Ref_Def, def.span.start - p.base_offset)
			if def_blk == nil {
				return false
			}
			def_blk.open = false
			def_blk.end_offset = def.span.end - p.base_offset
			def_blk.link_def = def
			insert_before_block(para.parent, para, def_blk)
		}
	}

	if !any_def {
		return true
	}

	// Skip leading spaces/tabs on the first remaining line if any.
	rem := raw[pos:]
	// Trim leading spaces/tabs of the first remaining line? Wait: raw came from lines whose leading spaces
	// were already stripped, EXCEPT if a link ref def ended mid-line (not possible — link ref def always ends at EOL!).
	if len(rem) == 0 {
		para.lines_head = nil
		para.lines_tail = nil
		para.lines_total_bytes = 0
		para.line_count = 0
		return true
	}

	ch, err := arena.alloc_clone(p.a, Text_Chunk{
		text         = rem,
		src_start    = base_src_start + u32(pos),
		src_end      = para.lines_tail.src_end,
		has_newline  = false,
		is_synthetic = true,
	})
	if err != nil {
		parser_emit_oom(p)
		return false
	}
	para.lines_head = ch
	para.lines_tail = ch
	para.lines_total_bytes = u32(len(rem))
	para.line_count = 1
	return true
}

@(private = "file", require_results)
join_paragraph_lines_raw :: proc(p: ^Parser, para: ^Block_Builder) -> string {
	// Total bytes excluding trailing newline on the last chunk.
	if para.lines_head == nil {
		return ""
	}
	if para.lines_head.next == nil {
		return para.lines_head.text
	}
	total := 0
	for ch := para.lines_head; ch != nil; ch = ch.next {
		total += len(ch.text)
		if ch.next != nil {
			total += 1
		}
	}
	buf, err := arena.alloc_slice(p.a, u8, total)
	if err != nil {
		parser_emit_oom(p)
		return ""
	}
	w := 0
	for ch := para.lines_head; ch != nil; ch = ch.next {
		if len(ch.text) > 0 {
			copy(buf[w:], ch.text)
			w += len(ch.text)
		}
		if ch.next != nil {
			buf[w] = '\n'
			w += 1
		}
	}
	return string(buf[:w])
}

// Parse a single Link Reference Definition starting at `raw[start] == '['`.
// Returns (def, bytes_consumed_including_eol, ok).
@(private = "file", require_results)
parse_link_ref_def_at :: proc(
	p: ^Parser,
	raw: string,
	start: int,
	base_local: u32,
) -> (
	def: ^Link_Ref_Def,
	consumed: int,
	ok: bool,
) {
	n := len(raw)
	if start >= n || raw[start] != '[' {
		return nil, 0, false
	}

	// 1. Scan link label `[...]` (max 999 chars, no unescaped `[` or `]`, at least one non-ws char).
	label_start := start + 1
	label_end, label_ok := scan_link_label_end(raw, start)
	if !label_ok {
		return nil, 0, false
	}
	pos := label_end + 1 // after ']'

	// 2. Must be followed by ':'.
	if pos >= n || raw[pos] != ':' {
		return nil, 0, false
	}
	pos += 1

	// 3. Optional whitespace (spaces/tabs and up to ONE line ending).
	pos, _ = skip_optional_ws_one_eol(raw, pos)

	// 4. Link destination (required!).
	dest_start := pos
	dest_raw, dest_end, dest_ok := scan_link_destination(raw, pos, int(p.max_link_paren_depth))
	if !dest_ok {
		return nil, 0, false
	}
	pos = dest_end

	// Check if there's whitespace before optional title (and remember position after dest in case title fails!).
	after_dest_pos := pos
	ws_pos, saw_eol_after_dest := skip_optional_ws_one_eol(raw, pos)
	has_ws_after_dest := ws_pos > pos

	title_raw := ""
	title_start := pos
	title_end := pos
	has_title := false

	// 5. Optional link title (only if preceded by whitespace).
	if has_ws_after_dest && ws_pos < n {
		tb := raw[ws_pos]
		if tb == '"' || tb == '\'' || tb == '(' {
			t_raw, t_end, t_ok := scan_link_title(raw, ws_pos)
			if t_ok {
				// Title MUST be followed by only spaces/tabs up to EOL or EOF!
				eol_pos, at_eol := skip_spaces_to_eol(raw, t_end)
				if at_eol {
					title_raw = t_raw
					title_start = ws_pos
					title_end = t_end
					has_title = true
					pos = eol_pos
				} else if saw_eol_after_dest {
					// CommonMark §4.7: If title started on a new line and had trailing non-ws,
					// backtrack to end of destination line and accept def WITHOUT title!
					eol2, at_eol2 := skip_spaces_to_eol(raw, after_dest_pos)
					if !at_eol2 {
						return nil, 0, false
					}
					pos = eol2
				} else {
					// Title on same line as dest had trailing non-ws -> entire def invalid!
					return nil, 0, false
				}
			} else if saw_eol_after_dest {
				// Failed title on next line -> backtrack to after destination!
				eol2, at_eol2 := skip_spaces_to_eol(raw, after_dest_pos)
				if !at_eol2 {
					return nil, 0, false
				}
				pos = eol2
			} else {
				return nil, 0, false
			}
		} else {
			// Non-title char after whitespace: only valid if we already crossed an EOL!
			eol2, at_eol2 := skip_spaces_to_eol(raw, after_dest_pos)
			if !at_eol2 {
				return nil, 0, false
			}
			pos = eol2
		}
	} else {
		// No whitespace or at EOF: must be followed by only spaces/tabs to EOL/EOF.
		eol2, at_eol2 := skip_spaces_to_eol(raw, after_dest_pos)
		if !at_eol2 {
			return nil, 0, false
		}
		pos = eol2
	}

	// Normalize label.
	raw_label := raw[label_start:label_end]
	norm_label, norm_ok, norm_oom := normalize_link_label(p.a, raw_label)
	if norm_oom {
		parser_emit_oom(p)
		return nil, 0, false
	}
	if !norm_ok {
		return nil, 0, false
	}

	// Unescape destination and title.
	dest_unesc, dest_oom := unescape_and_resolve_entities(p.a, dest_raw)
	if dest_oom {
		parser_emit_oom(p)
		return nil, 0, false
	}
	title_unesc := ""
	if has_title {
		t_oom: bool
		title_unesc, t_oom = unescape_and_resolve_entities(p.a, title_raw)
		if t_oom {
			parser_emit_oom(p)
			return nil, 0, false
		}
	}

	def_end_local := base_local + u32(pos)
	node, err := arena.alloc_clone(p.a, Link_Ref_Def{
		header = Node_Header{
			span = parser_span(p, base_local + u32(start), def_end_local),
			id   = parser_next_id(p),
			kind = .Link_Ref_Def,
		},
		label_span       = parser_span(p, base_local + u32(label_start), base_local + u32(label_end)),
		dest_span        = parser_span(p, base_local + u32(dest_start), base_local + u32(dest_end)),
		title_span       = parser_span(p, base_local + u32(title_start), base_local + u32(title_end)) if has_title else sp.SPAN_NONE,
		label            = raw_label,
		normalized_label = norm_label,
		dest             = dest_unesc,
		title            = title_unesc,
	})
	if err != nil {
		parser_emit_oom(p)
		return nil, 0, false
	}
	return node, pos - start, true
}

@(private = "file", require_results)
skip_spaces_to_eol :: proc "contextless" (s: string, start: int) -> (end_pos: int, ok: bool) {
	i := start
	n := len(s)
	for i < n && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i >= n {
		return i, true
	}
	if s[i] == '\n' {
		return i + 1, true
	}
	if s[i] == '\r' {
		if i + 1 < n && s[i + 1] == '\n' {
			return i + 2, true
		}
		return i + 1, true
	}
	return i, false
}

// =============================================================================
// Leaf & Container Open/Close Matchers (CommonMark 0.31.2 §4.1–§5.2)
// =============================================================================

// §4.1 Thematic Breaks: 3+ matching '*', '-', or '_', optional spaces/tabs.
@(private = "file", require_results)
match_thematic_break :: proc "contextless" (cur: ^Line_Cursor) -> (marker: u8, ok: bool) {
	i := cur.first_nonspace
	end := cur.line_end
	if i >= end {
		return 0, false
	}
	m := cur.src[i]
	if m != '*' && m != '-' && m != '_' {
		return 0, false
	}
	count := 0
	for i < end {
		b := cur.src[i]
		if b == m {
			count += 1
		} else if b != ' ' && b != '\t' {
			return 0, false
		}
		i += 1
	}
	if count >= 3 {
		return m, true
	}
	return 0, false
}

// §4.2 ATX Headings: 1..6 '#' followed by space/tab/EOL, optional closing '#' sequence.
@(private = "file", require_results)
match_atx_heading :: proc "contextless" (
	cur: ^Line_Cursor,
) -> (
	level: u8,
	content_start: int,
	content_end: int,
	ok: bool,
) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src

	hashes := 0
	for i < end && src[i] == '#' {
		hashes += 1
		i += 1
	}
	if hashes < 1 || hashes > 6 {
		return 0, 0, 0, false
	}
	if i < end && src[i] != ' ' && src[i] != '\t' {
		return 0, 0, 0, false
	}

	// Skip leading spaces/tabs after opening '#'.
	for i < end && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	cstart := i

	// Trim trailing spaces/tabs.
	cend := end
	for cend > cstart && (src[cend - 1] == ' ' || src[cend - 1] == '\t') {
		cend -= 1
	}

	// Strip optional closing sequence of '#' preceded by space/tab (or covering entire content).
	if cend > cstart && src[cend - 1] == '#' {
		j := cend
		for j > cstart && src[j - 1] == '#' {
			j -= 1
		}
		if j == cstart {
			// Entire content was '#'s -> empty heading!
			cend = cstart
		} else if src[j - 1] == ' ' || src[j - 1] == '\t' {
			cend = j - 1
			for cend > cstart && (src[cend - 1] == ' ' || src[cend - 1] == '\t') {
				cend -= 1
			}
		}
	}

	return u8(hashes), cstart, cend, true
}

// §4.3 Setext Heading Underline: 1+ '=' or '-', trailing spaces/tabs only.
@(private = "file", require_results)
match_setext_underline :: proc "contextless" (cur: ^Line_Cursor) -> (level: u8, ok: bool) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	if i >= end {
		return 0, false
	}
	ch := src[i]
	if ch != '=' && ch != '-' {
		return 0, false
	}
	for i < end && src[i] == ch {
		i += 1
	}
	for i < end && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	if i != end {
		return 0, false
	}
	return 1 if ch == '=' else 2, true
}

// §4.5 Fenced Code Block Opening Fence: 3+ '`' or '~'.
@(private = "file", require_results)
match_code_fence_open :: proc "contextless" (
	cur: ^Line_Cursor,
) -> (
	fence_char: u8,
	fence_len: int,
	info_start: int,
	info_end: int,
	ok: bool,
) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	if i >= end {
		return 0, 0, 0, 0, false
	}
	fc := src[i]
	if fc != '`' && fc != '~' {
		return 0, 0, 0, 0, false
	}
	flen := 0
	for i < end && src[i] == fc {
		flen += 1
		i += 1
	}
	if flen < 3 {
		return 0, 0, 0, 0, false
	}

	// Info string: trim leading/trailing spaces & tabs.
	istart := i
	for istart < end && (src[istart] == ' ' || src[istart] == '\t') {
		istart += 1
	}
	iend := end
	for iend > istart && (src[iend - 1] == ' ' || src[iend - 1] == '\t') {
		iend -= 1
	}

	// Backtick fence info strings cannot contain backtick characters!
	if fc == '`' {
		if simd_find_byte(src, istart, iend, '`') < iend {
			return 0, 0, 0, 0, false
		}
	}

	return fc, flen, istart, iend, true
}

// §4.5 Closing Code Fence: 0..3 indent, same fence char, length >= open_len, only spaces/tabs after.
@(private = "file", require_results)
is_closing_code_fence :: proc "contextless" (cur: ^Line_Cursor, fc: u8, min_len: int) -> bool {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	flen := 0
	for i < end && src[i] == fc {
		flen += 1
		i += 1
	}
	if flen < min_len {
		return false
	}
	for i < end && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	return i == end
}

// §5.2 List Marker Matcher.
@(private = "file")
List_Marker_Match :: struct {
	ordered:           bool,
	marker:            u8,
	start:             u32,
	marker_offset:     int,
	marker_bytes:      int,
	spaces_to_consume: int,
	padding:           int,
}

@(private = "file", require_results)
match_list_marker :: proc "contextless" (
	cur: ^Line_Cursor,
	interrupting_paragraph: bool,
) -> (
	res: List_Marker_Match,
	ok: bool,
) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	if i >= end {
		return {}, false
	}

	b := src[i]
	marker_bytes := 0
	ordered := false
	marker: u8 = 0
	start_val: u32 = 1

	if b == '-' || b == '+' || b == '*' {
		marker = b
		marker_bytes = 1
	} else if is_ascii_digit(b) {
		j := i
		val: u64 = 0
		digits := 0
		for j < end && is_ascii_digit(src[j]) && digits < 10 {
			val = val * 10 + u64(src[j] - '0')
			j += 1
			digits += 1
		}
		if digits == 0 || digits > 9 || j >= end {
			return {}, false
		}
		delim := src[j]
		if delim != '.' && delim != ')' {
			return {}, false
		}
		if interrupting_paragraph && val != 1 {
			return {}, false
		}
		ordered = true
		marker = delim
		start_val = u32(val)
		marker_bytes = digits + 1
	} else {
		return {}, false
	}

	after_marker := i + marker_bytes
	// Must be followed by space, tab, or EOL!
	if after_marker < end && src[after_marker] != ' ' && src[after_marker] != '\t' {
		return {}, false
	}

	// Measure spaces after marker using exact 4-column tab stops.
	col_after_marker := cur.first_nonspace_col + marker_bytes
	col := col_after_marker
	k := after_marker
	for k < end {
		c := src[k]
		if c == ' ' {
			col += 1
			k += 1
		} else if c == '\t' {
			col += 4 - (col % 4)
			k += 1
		} else {
			break
		}
	}

	is_blank_after := k >= end
	// Empty list item cannot interrupt a paragraph!
	if interrupting_paragraph && is_blank_after {
		return {}, false
	}

	spaces_after := col - col_after_marker
	spaces_to_consume := 0
	padding := cur.indent + marker_bytes

	if is_blank_after || spaces_after >= 5 {
		padding += 1
		if !is_blank_after {
			spaces_to_consume = 1
		} else if spaces_after > 0 {
			spaces_to_consume = 1
		}
	} else {
		padding += spaces_after
		spaces_to_consume = spaces_after
	}

	return List_Marker_Match{
		ordered           = ordered,
		marker            = marker,
		start             = start_val,
		marker_offset     = cur.indent,
		marker_bytes      = marker_bytes,
		spaces_to_consume = spaces_to_consume,
		padding           = padding,
	}, true
}

// =============================================================================
// §4.6 HTML Block Types 1–7 Open & Close Matchers
// =============================================================================

@(private = "file", require_results)
match_html_block_open :: proc "contextless" (
	cur: ^Line_Cursor,
	can_interrupt_paragraph: bool,
) -> (
	kind: u8,
	ok: bool,
) {
	i := cur.first_nonspace
	end := cur.line_end
	src := cur.src
	if i >= end || src[i] != '<' {
		return 0, false
	}
	rem := src[i:end]
	if len(rem) < 2 {
		return 0, false
	}

	// Type 2: <!--
	if len(rem) >= 4 && rem[:4] == "<!--" {
		return 2, true
	}
	// Type 3: <?
	if rem[1] == '?' {
		return 3, true
	}
	// Type 5: <![CDATA[
	if len(rem) >= 9 && rem[:9] == "<![CDATA[" {
		return 5, true
	}
	// Type 4: <! + ASCII letter
	if rem[1] == '!' && len(rem) >= 3 && is_ascii_alpha(rem[2]) {
		return 4, true
	}

	// Extract tag name for Types 1, 6, 7.
	is_close := rem[1] == '/'
	tag_start := 2 if is_close else 1
	if tag_start >= len(rem) || !is_ascii_alpha(rem[tag_start]) {
		return 0, false
	}
	tag_end := tag_start + 1
	for tag_end < len(rem) && (is_ascii_alnum(rem[tag_end]) || rem[tag_end] == '-') {
		tag_end += 1
	}
	tag_name := rem[tag_start:tag_end]

	// Type 1: <pre, <script, <style, <textarea (open tag only!) followed by space, tab, '>', or EOL.
	if !is_close && is_html_type1_tag(tag_name) {
		if tag_end == len(rem) || rem[tag_end] == ' ' || rem[tag_end] == '\t' || rem[tag_end] == '>' {
			return 1, true
		}
	}

	// Type 6: < or </ + one of 62 HTML_BLOCK_TAGS + space, tab, EOL, '>', or '/>'.
	if is_html_block_tag(tag_name) {
		if tag_end == len(rem) ||
			rem[tag_end] == ' ' ||
			rem[tag_end] == '\t' ||
			rem[tag_end] == '>' ||
			(tag_end + 1 < len(rem) && rem[tag_end] == '/' && rem[tag_end + 1] == '>') {
			return 6, true
		}
	}

	// Type 7: complete open tag (not type 1 tag!) or complete closing tag on a single line,
	// followed only by optional spaces/tabs to EOL. Cannot interrupt a paragraph!
	if can_interrupt_paragraph {
		if is_close {
			if close_end, close_ok := scan_html_closing_tag_single_line(rem); close_ok {
				if is_only_spaces_tabs(rem[close_end:]) {
					return 7, true
				}
			}
		} else if !is_html_type1_tag(tag_name) {
			if open_end, open_ok := scan_html_open_tag_single_line(rem); open_ok {
				if is_only_spaces_tabs(rem[open_end:]) {
					return 7, true
				}
			}
		}
	}

	return 0, false
}

@(private = "file", require_results)
match_html_block_end :: proc "contextless" (cur: ^Line_Cursor, html_kind: u8) -> bool {
	line := cur.src[cur.offset:cur.line_end]
	switch html_kind {
	case 1:
		return contains_html_type1_close(line)
	case 2:
		return contains_substr(line, "-->")
	case 3:
		return contains_substr(line, "?>")
	case 4:
		return simd_find_byte(line, 0, len(line), '>') < len(line)
	case 5:
		return contains_substr(line, "]]>")
	case 6, 7:
		return cur.blank
	}
	return false
}

@(private = "file", require_results)
is_html_type1_tag :: proc "contextless" (name: string) -> bool {
	return(
		ascii_eq_ci(name, "pre") ||
		ascii_eq_ci(name, "script") ||
		ascii_eq_ci(name, "style") ||
		ascii_eq_ci(name, "textarea") \
	)
}

@(private, require_results)
ascii_eq_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_to_lower(a[i]) != ascii_to_lower(b[i]) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
contains_substr :: proc "contextless" (haystack, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(haystack) < len(needle) {
		return false
	}
	first := needle[0]
	i := 0
	limit := len(haystack) - len(needle) + 1
	for i < limit {
		idx := simd_find_byte(haystack, i, limit, first)
		if idx >= limit {
			return false
		}
		if haystack[idx:idx + len(needle)] == needle {
			return true
		}
		i = idx + 1
	}
	return false
}

@(private = "file", require_results)
contains_html_type1_close :: proc "contextless" (line: string) -> bool {
	i := 0
	n := len(line)
	for i < n {
		idx := simd_find_byte(line, i, n, '<')
		if idx + 5 >= n {
			return false
		}
		if line[idx + 1] == '/' {
			rest := line[idx + 2:]
			if (len(rest) >= 4 && ascii_eq_ci(rest[:4], "pre>")) ||
				(len(rest) >= 7 && ascii_eq_ci(rest[:7], "script>")) ||
				(len(rest) >= 6 && ascii_eq_ci(rest[:6], "style>")) ||
				(len(rest) >= 9 && ascii_eq_ci(rest[:9], "textarea>")) {
				return true
			}
		}
		i = idx + 1
	}
	return false
}

@(private = "file", require_results)
is_only_spaces_tabs :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

// Single-line HTML open tag for HTML block Type 7 (no line endings permitted).
@(private = "file", require_results)
scan_html_open_tag_single_line :: proc "contextless" (s: string) -> (end_pos: int, ok: bool) {
	n := len(s)
	if n < 3 || s[0] != '<' || !is_ascii_alpha(s[1]) {
		return 0, false
	}
	i := 2
	for i < n && (is_ascii_alnum(s[i]) || s[i] == '-') {
		i += 1
	}
	// Attributes (each preceded by >= 1 space/tab).
	for i < n {
		ws_start := i
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= n {
			return 0, false
		}
		if s[i] == '>' {
			return i + 1, true
		}
		if s[i] == '/' {
			if i + 1 < n && s[i + 1] == '>' {
				return i + 2, true
			}
			return 0, false
		}
		// Must have had whitespace before an attribute name!
		if i == ws_start {
			return 0, false
		}
		// Attribute name: [A-Za-z_:][A-Za-z0-9_.:-]*
		c := s[i]
		if !(is_ascii_alpha(c) || c == '_' || c == ':') {
			return 0, false
		}
		i += 1
		for i < n && (is_ascii_alnum(s[i]) || s[i] == '_' || s[i] == '.' || s[i] == ':' || s[i] == '-') {
			i += 1
		}
		// Optional attribute value specification: [ws]* '=' [ws]* value
		save := i
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i < n && s[i] == '=' {
			i += 1
			for i < n && (s[i] == ' ' || s[i] == '\t') {
				i += 1
			}
			if i >= n {
				return 0, false
			}
			q := s[i]
			if q == '\'' || q == '"' {
				i += 1
				close_q := simd_find_byte(s, i, n, q)
				if close_q >= n {
					return 0, false
				}
				i = close_q + 1
			} else {
				// Unquoted attribute value: 1+ chars not in space, tab, ", ', =, <, >, `
				vstart := i
				for i < n {
					vc := s[i]
					if vc == ' ' || vc == '\t' || vc == '"' || vc == '\'' || vc == '=' || vc == '<' || vc == '>' || vc == '`' {
						break
					}
					i += 1
				}
				if i == vstart {
					return 0, false
				}
			}
		} else {
			i = save
		}
	}
	return 0, false
}

// Single-line HTML closing tag for HTML block Type 7.
@(private = "file", require_results)
scan_html_closing_tag_single_line :: proc "contextless" (s: string) -> (end_pos: int, ok: bool) {
	n := len(s)
	if n < 4 || s[0] != '<' || s[1] != '/' || !is_ascii_alpha(s[2]) {
		return 0, false
	}
	i := 3
	for i < n && (is_ascii_alnum(s[i]) || s[i] == '-') {
		i += 1
	}
	for i < n && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i < n && s[i] == '>' {
		return i + 1, true
	}
	return 0, false
}

// =============================================================================
// AST Materialization (Phase 1 Builders -> Final Arena-Only AST + Phase 2 Inlines)
// =============================================================================

@(private = "file")
MAX_MATERIALIZE_DEPTH :: MAX_HARD_DEPTH + 8

@(private, require_results)
materialize_document :: proc(p: ^Parser) -> ^Document {
	if p.root == nil {
		return nil
	}
	doc_span := parser_span(p, p.root.start_offset, p.root.end_offset)
	blocks := materialize_children(p, p.root, 0)
	if p.oom_hit {
		return nil
	}
	doc, err := arena.alloc_clone(p.a, Document{
		header = Node_Header{
			span = doc_span,
			id   = parser_next_id(p),
			kind = .Document,
		},
		blocks        = blocks,
		link_defs     = p.refmap.defs,
		footnote_defs = p.fnmap.defs,
		source_id     = p.source_id,
		has_errors    = p.has_errors,
		oom_hit       = p.oom_hit,
	})
	if err != nil {
		parser_emit_oom(p)
		return nil
	}
	return doc
}

@(private = "file", require_results)
materialize_children :: proc(p: ^Parser, parent: ^Block_Builder, depth: u32) -> []Block_Node {
	if p.oom_hit || parent == nil || parent.child_count == 0 || depth >= MAX_MATERIALIZE_DEPTH {
		return nil
	}
	nodes, err := arena.alloc_slice(p.a, Block_Node, int(parent.child_count))
	if err != nil {
		parser_emit_oom(p)
		return nil
	}
	idx := 0
	for ch := parent.first_child; ch != nil && !p.oom_hit; ch = ch.next_sibling {
		bn := materialize_block(p, ch, depth + 1)
		if p.oom_hit {
			return nil
		}
		if bn != nil {
			nodes[idx] = bn
			idx += 1
		}
	}
	return nodes[:idx]
}

@(private = "file", require_results)
materialize_block :: proc(p: ^Parser, b: ^Block_Builder, depth: u32) -> Block_Node {
	if p.oom_hit || b == nil || depth >= MAX_MATERIALIZE_DEPTH {
		return nil
	}
	span := parser_span(p, b.start_offset, b.end_offset)

	switch b.kind {
	case .Block_Quote:
		children := materialize_children(p, b, depth)
		if p.oom_hit {
			return nil
		}
		node, err := arena.alloc_clone(p.a, Block_Quote{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Block_Quote,
				meta = u16(b.alert_kind),
			},
			blocks     = children,
			alert_kind = b.alert_kind,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .List:
		items, items_err := arena.alloc_slice(p.a, ^List_Item, int(b.child_count))
		if items_err != nil {
			parser_emit_oom(p)
			return nil
		}
		idx := 0
		for ch := b.first_child; ch != nil && !p.oom_hit; ch = ch.next_sibling {
			if ch.kind != .List_Item {
				continue
			}
			item_blocks, task_state := materialize_list_item_children(p, ch, depth + 1)
			if p.oom_hit {
				return nil
			}
			item_node, err := arena.alloc_clone(p.a, List_Item{
				header = Node_Header{
					span = parser_span(p, ch.start_offset, ch.end_offset),
					id   = parser_next_id(p),
					kind = .List_Item,
					meta = u16(task_state),
				},
				blocks     = item_blocks,
				task_state = task_state,
			})
			if err != nil {
				parser_emit_oom(p)
				return nil
			}
			items[idx] = item_node
			idx += 1
		}
		if p.oom_hit {
			return nil
		}
		flags := Node_Flags{}
		if b.list_tight {
			flags += {.Tight}
		}
		if b.list_ordered {
			flags += {.Ordered}
		}
		node, err := arena.alloc_clone(p.a, List{
			header = Node_Header{
				span  = span,
				id    = parser_next_id(p),
				kind  = .List,
				flags = flags,
			},
			items   = items[:idx],
			start   = b.list_start,
			marker  = b.list_marker,
			ordered = b.list_ordered,
			tight   = b.list_tight,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Paragraph:
		raw := join_paragraph_lines_raw(p, b)
		if p.oom_hit {
			return nil
		}
		// Strip trailing spaces/tabs from final line of paragraph per CommonMark §4.8.
		trimmed := trim_trailing_spaces_tabs(raw)
		content_local_start := b.lines_head.src_start if b.lines_head != nil else b.start_offset
		inlines := parse_inlines(p, trimmed, content_local_start)
		if p.oom_hit {
			return nil
		}
		node, err := arena.alloc_clone(p.a, Paragraph{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Paragraph,
			},
			inlines = inlines,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Heading:
		raw := join_paragraph_lines_raw(p, b)
		if p.oom_hit {
			return nil
		}
		trimmed := trim_leading_trailing_spaces_tabs(raw)
		inlines := parse_inlines(p, trimmed, b.content_start)
		if p.oom_hit {
			return nil
		}
		node, err := arena.alloc_clone(p.a, Heading{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Heading,
				meta = u16(b.heading_level),
			},
			inlines      = inlines,
			content_span = parser_span(p, b.content_start, b.content_end),
			level        = b.heading_level,
			style        = b.heading_style,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Code_Block:
		body: string
		body_span := sp.SPAN_NONE
		contiguous := false
		if b.code_fenced {
			body_span = parser_span(p, b.body_start, b.body_end)
			if !b.body_has_lines {
				body = ""
				contiguous = true
			} else if b.body_contiguous && int(b.body_end) <= len(p.src) {
				body = p.src[b.body_start:b.body_end]
				// Ensure trailing newline if last line hit EOF without newline.
				if len(body) > 0 && body[len(body) - 1] != '\n' {
					body = chunks_to_string(p, b.lines_head, b.lines_total_bytes)
					if p.oom_hit {
						return nil
					}
					contiguous = false
				} else {
					contiguous = true
				}
			} else {
				body = chunks_to_string(p, b.lines_head, b.lines_total_bytes)
				if p.oom_hit {
					return nil
				}
				contiguous = false
			}
		} else {
			if b.lines_head != nil {
				body_span = parser_span(p, b.lines_head.src_start, b.body_end)
			}
			body = chunks_to_string(p, b.lines_head, b.lines_total_bytes)
			if p.oom_hit {
				return nil
			}
			contiguous = false
		}

		// Process info string (unescape + decode entities + split lang / meta_span).
		info_span := sp.SPAN_NONE
		meta_span := sp.SPAN_NONE
		info_str := ""
		lang := ""
		if b.code_fenced && b.info_end > b.info_start {
			info_span = parser_span(p, b.info_start, b.info_end)
			// Find first space/tab in raw info string to compute exact meta_span.
			raw_info := b.info_raw
			if simd_find_byte(raw_info, 0, len(raw_info), 0) < len(raw_info) {
				rep, ok := replace_nul_bytes(p.a, raw_info)
				if !ok {
					parser_emit_oom(p)
					return nil
				}
				raw_info = rep
			}
			info_unesc, info_oom := unescape_and_resolve_entities(p.a, raw_info)
			if info_oom {
				parser_emit_oom(p)
				return nil
			}
			info_str = info_unesc
			// First word (delimited by ASCII whitespace) is language.
			ws_idx := 0
			for ws_idx < len(info_str) && !is_ascii_whitespace(info_str[ws_idx]) {
				ws_idx += 1
			}
			lang = info_str[:ws_idx]

			// Compute meta_span from raw info string after first space/tab.
			raw_ws := 0
			for raw_ws < len(b.info_raw) && b.info_raw[raw_ws] != ' ' && b.info_raw[raw_ws] != '\t' {
				raw_ws += 1
			}
			for raw_ws < len(b.info_raw) && (b.info_raw[raw_ws] == ' ' || b.info_raw[raw_ws] == '\t') {
				raw_ws += 1
			}
			if raw_ws < len(b.info_raw) {
				meta_span = parser_span(p, b.info_start + u32(raw_ws), b.info_end)
			}
		}

		flags := Node_Flags{}
		if b.code_fenced {
			flags += {.Fenced}
		}
		if contiguous {
			flags += {.Contiguous}
		}
		if b.code_unclosed {
			flags += {.Unclosed}
		}

		node, err := arena.alloc_clone(p.a, Code_Block{
			header = Node_Header{
				span  = span,
				id    = parser_next_id(p),
				kind  = .Code_Block,
				flags = flags,
			},
			info_span       = info_span,
			meta_span       = meta_span,
			body_span       = body_span,
			info            = info_str,
			lang            = lang,
			body            = body,
			fence_len       = b.code_fence_len,
			fence_char      = b.code_fence_char,
			fenced          = b.code_fenced,
			body_contiguous = contiguous,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Html_Block:
		raw := chunks_to_string(p, b.lines_head, b.lines_total_bytes)
		if p.oom_hit {
			return nil
		}
		node, err := arena.alloc_clone(p.a, Html_Block{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Html_Block,
				meta = u16(b.html_kind),
			},
			raw       = raw,
			html_kind = b.html_kind,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Thematic_Break:
		node, err := arena.alloc_clone(p.a, Thematic_Break{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Thematic_Break,
			},
			marker = b.tb_marker,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Link_Ref_Def:
		return b.link_def

	case .Frontmatter:
		return b.frontmatter

	case .Table:
		return materialize_table(p, b)

	case .Footnote_Def:
		children := materialize_children(p, b, depth)
		if p.oom_hit {
			return nil
		}
		node, err := arena.alloc_clone(p.a, Footnote_Def{
			header = Node_Header{
				span = span,
				id   = parser_next_id(p),
				kind = .Footnote_Def,
			},
			label_span       = parser_span(p, b.fn_label_start, b.fn_label_end),
			label            = b.fn_label,
			normalized_label = b.fn_norm_label,
			blocks           = children,
		})
		if err != nil {
			parser_emit_oom(p)
			return nil
		}
		if !fnmap_insert(&p.fnmap, p.a, node) {
			parser_emit_oom(p)
			return nil
		}
		return node

	case .Document, .List_Item, .Table_Row, .Table_Cell,
		.Invalid, .Text, .Soft_Break, .Hard_Break, .Code_Span, .Emphasis, .Strong,
		.Link, .Image, .Autolink, .Html_Inline, .Strikethrough, .Footnote_Ref, .Task_Marker:
		return nil
	}
	return nil
}

// Materialize children of a List_Item, extracting a GFM Task_Marker from the first Paragraph if .Task_Lists is enabled.
@(private = "file", require_results)
materialize_list_item_children :: proc(
	p: ^Parser,
	item: ^Block_Builder,
	depth: u32,
) -> (
	blocks: []Block_Node,
	task_state: Task_State,
) {
	if p.oom_hit || item == nil || item.child_count == 0 || depth >= MAX_MATERIALIZE_DEPTH {
		return nil, .None
	}
	if !(.Task_Lists in p.opts.dialects) {
		return materialize_children(p, item, depth), .None
	}

	nodes, err := arena.alloc_slice(p.a, Block_Node, int(item.child_count))
	if err != nil {
		parser_emit_oom(p)
		return nil, .None
	}

	idx := 0
	checked_first_para := false
	for ch := item.first_child; ch != nil && !p.oom_hit; ch = ch.next_sibling {
		// Task list marker is only valid at the start of the first non-Link_Ref_Def child if it is a Paragraph.
		if !checked_first_para && ch.kind != .Link_Ref_Def {
			checked_first_para = true
			if ch.kind == .Paragraph {
				pnode, ts := materialize_task_paragraph(p, ch)
				if p.oom_hit {
					return nil, .None
				}
				if pnode != nil {
					task_state = ts
					nodes[idx] = pnode
					idx += 1
					continue
				}
			}
		}
		bn := materialize_block(p, ch, depth + 1)
		if p.oom_hit {
			return nil, .None
		}
		if bn != nil {
			nodes[idx] = bn
			idx += 1
		}
	}
	return nodes[:idx], task_state
}

@(private = "file", require_results)
materialize_task_paragraph :: proc(
	p: ^Parser,
	b: ^Block_Builder,
) -> (
	node: ^Paragraph,
	state: Task_State,
) {
	raw := join_paragraph_lines_raw(p, b)
	if p.oom_hit {
		return nil, .None
	}
	trimmed := trim_trailing_spaces_tabs(raw)
	content_local_start := b.lines_head.src_start if b.lines_head != nil else b.start_offset

	ts, marker_end, rest_start, ok := extract_task_list_prefix(trimmed)
	if !ok {
		inlines := parse_inlines(p, trimmed, content_local_start)
		if p.oom_hit {
			return nil, .None
		}
		pnode, perr := arena.alloc_clone(p.a, Paragraph{
			header = Node_Header{
				span = parser_span(p, b.start_offset, b.end_offset),
				id   = parser_next_id(p),
				kind = .Paragraph,
			},
			inlines = inlines,
		})
		if perr != nil {
			parser_emit_oom(p)
			return nil, .None
		}
		return pnode, .None
	}

	marker, merr := arena.alloc_clone(p.a, Task_Marker{
		header = Node_Header{
			span = parser_span(p, content_local_start, content_local_start + u32(marker_end)),
			id   = parser_next_id(p),
			kind = .Task_Marker,
			meta = u16(ts),
		},
		checked = ts == .Checked,
	})
	if merr != nil {
		parser_emit_oom(p)
		return nil, .None
	}

	rest_inlines := parse_inlines(p, trimmed[rest_start:], content_local_start + u32(rest_start))
	if p.oom_hit {
		return nil, .None
	}

	combined, cerr := arena.alloc_slice(p.a, Inline_Node, 1 + len(rest_inlines))
	if cerr != nil {
		parser_emit_oom(p)
		return nil, .None
	}
	combined[0] = marker
	if len(rest_inlines) > 0 {
		copy(combined[1:], rest_inlines)
	}

	pnode, perr := arena.alloc_clone(p.a, Paragraph{
		header = Node_Header{
			span = parser_span(p, b.start_offset, b.end_offset),
			id   = parser_next_id(p),
			kind = .Paragraph,
		},
		inlines = combined,
	})
	if perr != nil {
		parser_emit_oom(p)
		return nil, .None
	}
	return pnode, ts
}

@(private = "file", require_results)
trim_trailing_spaces_tabs :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 && (s[end - 1] == ' ' || s[end - 1] == '\t') {
		end -= 1
	}
	return s[:end]
}

@(private = "file", require_results)
trim_leading_trailing_spaces_tabs :: proc "contextless" (s: string) -> string {
	start := 0
	end := len(s)
	for start < end && (s[start] == ' ' || s[start] == '\t') {
		start += 1
	}
	for end > start && (s[end - 1] == ' ' || s[end - 1] == '\t') {
		end -= 1
	}
	return s[start:end]
}

// =============================================================================
// Shared Link Component Scanners (Used by both Block Ref Defs & Inline Links)
// =============================================================================

// Scan a CommonMark link label starting at `s[start] == '['`.
// Returns (closing_bracket_index, ok).
// Enforces <= 999 codepoints, no unescaped '[' or ']', and >= 1 non-[ \t\r\n] char.
@(private, require_results)
scan_link_label_end :: proc "contextless" (s: string, start: int) -> (end_idx: int, ok: bool) {
	n := len(s)
	if start >= n || s[start] != '[' {
		return 0, false
	}
	i := start + 1
	cp_count := 0
	has_non_ws := false

	for i < n {
		b := s[i]
		if b == ']' {
			if !has_non_ws {
				return 0, false
			}
			return i, true
		}
		if b == '[' {
			return 0, false
		}
		if b == '\\' {
			// Backslash escapes next ASCII punctuation (including '[' and ']' and '\\').
			if i + 1 < n && is_ascii_punctuation(s[i + 1]) {
				cp_count += 2
				if cp_count > 999 {
					return 0, false
				}
				has_non_ws = true
				i += 2
				continue
			}
			cp_count += 1
			if cp_count > 999 {
				return 0, false
			}
			has_non_ws = true
			i += 1
			continue
		}
		if b < 0x80 {
			if b != ' ' && b != '\t' && b != '\n' && b != '\r' {
				has_non_ws = true
			}
			i += 1
		} else {
			_, sz := utf8.decode_rune_in_string(s[i:])
			if sz <= 0 {
				sz = 1
			}
			has_non_ws = true
			i += sz
		}
		cp_count += 1
		if cp_count > 999 {
			return 0, false
		}
	}
	return 0, false
}

// Skip spaces, tabs, and at most ONE line ending (`\r\n`, `\n`, or `\r`).
@(private, require_results)
skip_optional_ws_one_eol :: proc "contextless" (s: string, start: int) -> (pos: int, saw_eol: bool) {
	i := start
	n := len(s)
	for i < n && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i < n && (s[i] == '\n' || s[i] == '\r') {
		saw_eol = true
		if s[i] == '\r' && i + 1 < n && s[i + 1] == '\n' {
			i += 2
		} else {
			i += 1
		}
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
	}
	return i, saw_eol
}

// Scan a CommonMark 0.31.2 link destination (angle-bracketed `<...>` or bare with balanced parens).
// Returns (inner_raw_dest, end_pos_after_dest, ok).
@(private, require_results)
scan_link_destination :: proc "contextless" (
	s: string,
	start: int,
	max_parens: int,
) -> (
	dest_raw: string,
	end_pos: int,
	ok: bool,
) {
	n := len(s)
	if start >= n {
		return "", start, false
	}

	// Angle-bracketed destination: `<...>` (no unescaped `<`, `>`, `\n`, `\r`).
	if s[start] == '<' {
		i := start + 1
		for i < n {
			b := s[i]
			if b == '>' {
				return s[start + 1:i], i + 1, true
			}
			if b == '<' || b == '\n' || b == '\r' {
				return "", start, false
			}
			if b == '\\' && i + 1 < n && is_ascii_punctuation(s[i + 1]) {
				i += 2
				continue
			}
			i += 1
		}
		return "", start, false
	}

	// Bare destination: non-empty sequence of non-space, non-control chars with balanced parens.
	i := start
	paren_depth := 0
	for i < n {
		b := s[i]
		if b == ' ' || b <= 0x1F || b == 0x7F {
			break
		}
		if b == '\\' {
			if i + 1 < n && is_ascii_punctuation(s[i + 1]) {
				i += 2
				continue
			}
			i += 1
			continue
		}
		if b == '(' {
			paren_depth += 1
			if paren_depth > max_parens {
				return "", start, false
			}
			i += 1
			continue
		}
		if b == ')' {
			if paren_depth == 0 {
				break
			}
			paren_depth -= 1
			i += 1
			continue
		}
		i += 1
	}

	if i == start || paren_depth != 0 {
		return "", start, false
	}
	return s[start:i], i, true
}

// Scan a CommonMark 0.31.2 link title: `"..."`, `'...'`, or `(...)`.
// No blank lines allowed inside a title; unescaped `(` not allowed inside `(...)`.
// Returns (inner_raw_title, end_pos_after_closing_delim, ok).
@(private, require_results)
scan_link_title :: proc "contextless" (
	s: string,
	start: int,
) -> (
	title_raw: string,
	end_pos: int,
	ok: bool,
) {
	n := len(s)
	if start >= n {
		return "", start, false
	}
	open_ch := s[start]
	close_ch: u8
	switch open_ch {
	case '"':
		close_ch = '"'
	case '\'':
		close_ch = '\''
	case '(':
		close_ch = ')'
	case:
		return "", start, false
	}

	i := start + 1
	for i < n {
		b := s[i]
		if b == close_ch {
			return s[start + 1:i], i + 1, true
		}
		if open_ch == '(' && b == '(' {
			return "", start, false
		}
		if b == '\\' && i + 1 < n && is_ascii_punctuation(s[i + 1]) {
			i += 2
			continue
		}
		if b == '\n' || b == '\r' {
			// Advance past line ending and reject if next line is blank!
			if b == '\r' && i + 1 < n && s[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			// Check for blank line inside title.
			j := i
			for j < n && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if j < n && (s[j] == '\n' || s[j] == '\r') {
				return "", start, false
			}
			continue
		}
		i += 1
	}
	return "", start, false
}
