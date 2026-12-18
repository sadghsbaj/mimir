#+vet explicit-allocators
package mimir_md

import "core:unicode/utf8"
import "mimir:arena"
import sp "mimir:span"

// =============================================================================
// Internal Inline Parser State (Arena-Only, O(N) DoS-Guarded)
// =============================================================================

@(private = "file")
Inline_Item :: struct {
	prev:        ^Inline_Item,
	next:        ^Inline_Item,
	node:        Inline_Node,
	depth:       u16,
	is_raw_text: bool, // true only for literal unescaped text (used for hard-break trailing spaces)
}

@(private = "file")
Delim_Entry :: struct {
	prev:       ^Delim_Entry,
	next:       ^Delim_Entry,
	item:       ^Inline_Item,
	text_node:  ^Text,
	seq:        u32,
	delim_char: u8, // '*', '_', or '~'
	count:      u32,
	orig_count: u32,
	can_open:   bool,
	can_close:  bool,
}

@(private = "file")
Bracket_Entry :: struct {
	prev:              ^Bracket_Entry,
	item:              ^Inline_Item,
	prev_delim:        ^Delim_Entry,
	src_start:         int, // byte index of '[' or '!' in inline text
	content_start:     int, // byte index immediately after '['
	is_image:          bool,
	active:            bool,
	bracket_after:     bool,
}

// High-water failure guard preventing O(N^2) rescanning on unclosed inline HTML constructs.
@(private = "file")
Html_Scan_Guard :: struct {
	comment:       int,
	cdata:         int,
	declaration:   int,
	processing:    int,
	failed_dquote: int,
	failed_squote: int,
	close_tag:     int,
}

@(private = "file")
BACKTICK_CACHE_MAX :: 128

@(private = "file")
Inline_Parser :: struct {
	p:                     ^Parser,
	src:                   string,
	base_local:            u32,
	pos:                   int,

	head:                  ^Inline_Item,
	tail:                  ^Inline_Item,
	delim_top:             ^Delim_Entry,
	bracket_top:           ^Bracket_Entry,
	next_delim_seq:        u32,
	active_link_brackets:  u32,

	html_guard:            Html_Scan_Guard,
	// failed_backtick[k] == true means no closing run of exact length k exists after its last check.
	failed_backtick:       [BACKTICK_CACHE_MAX]bool,
	failed_backtick_large: int, // minimum length >= BACKTICK_CACHE_MAX already known absent
}

// =============================================================================
// Phase 2 Entry Point: Parse Inlines from Block Text
// =============================================================================

@(private, require_results)
parse_inlines :: proc(p: ^Parser, text: string, base_local: u32) -> []Inline_Node {
	if p.oom_hit || len(text) == 0 {
		return nil
	}

	ip := Inline_Parser{
		p          = p,
		src        = text,
		base_local = base_local,
		pos        = 0,
	}

	n := len(text)
	has_strike := .Strikethrough in p.opts.dialects
	for ip.pos < n && !p.oom_hit {
		b := text[ip.pos]
		switch b {
		case '\\':
			parse_backslash(&ip)
		case '`':
			parse_backticks(&ip)
		case '*', '_':
			parse_delim_run(&ip, b)
		case '~':
			if has_strike {
				parse_delim_run(&ip, b)
			} else {
				start := ip.pos
				end := simd_find_inline_special(text, start + 1, n)
				emit_text(&ip, text[start:end], start, end, is_raw = true)
				ip.pos = end
			}
		case '[':
			parse_open_bracket(&ip, is_image = false)
		case '!':
			if ip.pos + 1 < n && text[ip.pos + 1] == '[' {
				parse_open_bracket(&ip, is_image = true)
			} else {
				emit_text(&ip, text[ip.pos:ip.pos + 1], ip.pos, ip.pos + 1, is_raw = true)
				ip.pos += 1
			}
		case ']':
			parse_close_bracket(&ip)
		case '<':
			parse_angle_bracket(&ip)
		case '&':
			parse_entity(&ip)
		case '\n', '\r':
			parse_newline(&ip)
		case 0:
			emit_text(&ip, "\uFFFD", ip.pos, ip.pos + 1, is_raw = false)
			ip.pos += 1
		case:
			// SIMD fast-forward across plain text until next inline special byte!
			start := ip.pos
			end: int
			if has_strike {
				end = simd_find_inline_special_gfm(text, start + 1, n)
			} else {
				end = simd_find_inline_special(text, start + 1, n)
			}
			emit_text(&ip, text[start:end], start, end, is_raw = true)
			ip.pos = end
		}
	}

	if p.oom_hit {
		return nil
	}

	// Resolve all remaining emphasis & strikethrough delimiters across the entire inline list.
	process_emphasis(&ip, nil)

	nodes := materialize_inline_list(&ip, ip.head, nil)
	if !p.oom_hit && (.Autolinks in p.opts.dialects) && len(nodes) > 0 {
		nodes = apply_gfm_autolinks(p, nodes)
	}
	return nodes
}

// =============================================================================
// Inline List & Arena Helpers
// =============================================================================

@(private = "file", require_results)
append_inline_node :: proc(ip: ^Inline_Parser, node: Inline_Node, is_raw := false) -> ^Inline_Item {
	item, err := arena.alloc_clone(ip.p.a, Inline_Item{
		prev        = ip.tail,
		node        = node,
		is_raw_text = is_raw,
	})
	if err != nil {
		parser_emit_oom(ip.p)
		return nil
	}
	if ip.tail != nil {
		ip.tail.next = item
	} else {
		ip.head = item
	}
	ip.tail = item
	return item
}

@(private = "file")
emit_text :: proc(ip: ^Inline_Parser, s: string, start, end: int, is_raw: bool) {
	if len(s) == 0 || ip.p.oom_hit {
		return
	}
	node, err := arena.alloc_clone(ip.p.a, Text{
		header = Node_Header{
			span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end)),
			id   = parser_next_id(ip.p),
			kind = .Text,
		},
		text = s,
	})
	if err != nil {
		parser_emit_oom(ip.p)
		return
	}
	_ = append_inline_node(ip, node, is_raw = is_raw)
}

@(private = "file")
unlink_inline_item :: proc "contextless" (ip: ^Inline_Parser, item: ^Inline_Item) {
	if item.prev != nil {
		item.prev.next = item.next
	} else {
		ip.head = item.next
	}
	if item.next != nil {
		item.next.prev = item.prev
	} else {
		ip.tail = item.prev
	}
	item.prev = nil
	item.next = nil
}

// Materialize Inline_Items in the half-open chain [first, stop) into a contiguous arena slice.
// Coalesces consecutive Text nodes for a clean, compact AST.
@(private = "file", require_results)
materialize_inline_list :: proc(
	ip: ^Inline_Parser,
	first: ^Inline_Item,
	stop: ^Inline_Item,
) -> []Inline_Node {
	if ip.p.oom_hit || first == nil || first == stop {
		return nil
	}

	// Pass 1: count output nodes after coalescing consecutive Text nodes.
	count := 0
	prev_was_text := false
	for cur := first; cur != nil && cur != stop; cur = cur.next {
		_, is_txt := cur.node.(^Text)
		if is_txt && prev_was_text {
			continue
		}
		count += 1
		prev_was_text = is_txt
	}
	if count == 0 {
		return nil
	}

	out, err := arena.alloc_slice(ip.p.a, Inline_Node, count)
	if err != nil {
		parser_emit_oom(ip.p)
		return nil
	}

	// Pass 2: fill output slice, merging adjacent Text runs into a single Text node.
	idx := 0
	cur := first
	for cur != nil && cur != stop && !ip.p.oom_hit {
		if t0, is_txt := cur.node.(^Text); is_txt {
			// Check if next item is also Text.
			run_end := cur.next
			total_len := len(t0.text)
			run_count := 1
			last_span := t0.span
			for run_end != nil && run_end != stop {
				if tn, ok := run_end.node.(^Text); ok {
					total_len += len(tn.text)
					last_span = tn.span
					run_count += 1
					run_end = run_end.next
				} else {
					break
				}
			}
			if run_count == 1 {
				out[idx] = t0
			} else {
				buf, berr := arena.alloc_slice(ip.p.a, u8, total_len)
				if berr != nil {
					parser_emit_oom(ip.p)
					return nil
				}
				w := 0
				for it := cur; it != run_end; it = it.next {
					tt := it.node.(^Text)
					copy(buf[w:], tt.text)
					w += len(tt.text)
				}
				merged, merr := arena.alloc_clone(ip.p.a, Text{
					header = Node_Header{
						span = sp.merge(t0.span, last_span),
						id   = t0.id,
						kind = .Text,
					},
					text = string(buf[:w]),
				})
				if merr != nil {
					parser_emit_oom(ip.p)
					return nil
				}
				out[idx] = merged
			}
			idx += 1
			cur = run_end
		} else {
			out[idx] = cur.node
			idx += 1
			cur = cur.next
		}
	}

	return out[:idx]
}

// =============================================================================
// Backslash Escapes & Line Breaks (§2.4, §6.7, §6.8)
// =============================================================================

@(private = "file")
parse_backslash :: proc(ip: ^Inline_Parser) {
	start := ip.pos
	n := len(ip.src)
	if start + 1 >= n {
		emit_text(ip, "\\", start, start + 1, is_raw = true)
		ip.pos += 1
		return
	}
	next_b := ip.src[start + 1]
	if next_b == '\n' || next_b == '\r' {
		// Hard line break (`\` immediately before line ending)!
		end := start + 2
		if next_b == '\r' && start + 2 < n && ip.src[start + 2] == '\n' {
			end = start + 3
		}
		// Skip leading spaces/tabs on the next line per CommonMark §6.7.
		for end < n && (ip.src[end] == ' ' || ip.src[end] == '\t') {
			end += 1
		}
		node, err := arena.alloc_clone(ip.p.a, Hard_Break{
			header = Node_Header{
				span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end)),
				id   = parser_next_id(ip.p),
				kind = .Hard_Break,
			},
			is_backslash = true,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
		ip.pos = end
		return
	}
	if is_ascii_punctuation(next_b) {
		// Escaped ASCII punctuation: literal single char, NOT raw-space eligible, marked Backslash_Esc.
		node, err := arena.alloc_clone(ip.p.a, Text{
			header = Node_Header{
				span  = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(start + 2)),
				id    = parser_next_id(ip.p),
				kind  = .Text,
				flags = {.Backslash_Esc},
			},
			text = ip.src[start + 1:start + 2],
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node, is_raw = false)
		ip.pos += 2
		return
	}
	// Literal backslash.
	emit_text(ip, "\\", start, start + 1, is_raw = true)
	ip.pos += 1
}

@(private = "file")
parse_newline :: proc(ip: ^Inline_Parser) {
	start := ip.pos
	n := len(ip.src)
	end := start + 1
	if ip.src[start] == '\r' && end < n && ip.src[end] == '\n' {
		end += 1
	}

	// Count and strip trailing spaces (and check for >= 2 spaces -> Hard_Break) on preceding raw Text node!
	trailing_spaces := 0
	if ip.tail != nil && ip.tail.is_raw_text {
		if t, ok := ip.tail.node.(^Text); ok {
			tlen := len(t.text)
			j := tlen
			for j > 0 && t.text[j - 1] == ' ' {
				j -= 1
			}
			trailing_spaces = tlen - j
			if trailing_spaces > 0 {
				t.text = t.text[:j]
				if len(t.text) == 0 {
					unlink_inline_item(ip, ip.tail)
				}
			}
		}
	}

	// Strip leading spaces/tabs on the next line per CommonMark §6.7/§6.8.
	for end < n && (ip.src[end] == ' ' || ip.src[end] == '\t') {
		end += 1
	}

	span := parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end))
	if trailing_spaces >= 2 {
		node, err := arena.alloc_clone(ip.p.a, Hard_Break{
			header = Node_Header{
				span = span,
				id   = parser_next_id(ip.p),
				kind = .Hard_Break,
			},
			is_backslash = false,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
	} else {
		node, err := arena.alloc_clone(ip.p.a, Soft_Break{
			header = Node_Header{
				span = span,
				id   = parser_next_id(ip.p),
				kind = .Soft_Break,
			},
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
	}
	ip.pos = end
}

// =============================================================================
// Backtick Code Spans (§6.1) with O(N) Failed-Closer Cache
// =============================================================================

@(private = "file")
parse_backticks :: proc(ip: ^Inline_Parser) {
	src := ip.src
	n := len(src)
	start := ip.pos

	// Count opening backtick run.
	i := start
	for i < n && src[i] == '`' {
		i += 1
	}
	tick_count := i - start
	after_open := i

	// O(N) failed-closer fast reject!
	if tick_count < BACKTICK_CACHE_MAX && ip.failed_backtick[tick_count] {
		emit_text(ip, src[start:after_open], start, after_open, is_raw = false)
		ip.pos = after_open
		return
	}
	if tick_count >= BACKTICK_CACHE_MAX && ip.failed_backtick_large > 0 && tick_count >= ip.failed_backtick_large {
		emit_text(ip, src[start:after_open], start, after_open, is_raw = false)
		ip.pos = after_open
		return
	}

	// Scan forward for a matching closing run of exact length `tick_count`.
	cur := after_open
	found_close := false
	close_start := 0
	close_end := 0
	max_seen_run := 0

	for cur < n {
		bt := simd_find_byte(src, cur, n, '`')
		if bt >= n {
			break
		}
		run_end := bt
		for run_end < n && src[run_end] == '`' {
			run_end += 1
		}
		run_len := run_end - bt
		if run_len > max_seen_run {
			max_seen_run = run_len
		}
		if run_len == tick_count {
			found_close = true
			close_start = bt
			close_end = run_end
			break
		}
		cur = run_end
	}

	if !found_close {
		if tick_count < BACKTICK_CACHE_MAX {
			ip.failed_backtick[tick_count] = true
		} else {
			if ip.failed_backtick_large == 0 || max_seen_run + 1 < ip.failed_backtick_large {
				ip.failed_backtick_large = max(max_seen_run + 1, BACKTICK_CACHE_MAX)
			}
		}
		emit_text(ip, src[start:after_open], start, after_open, is_raw = false)
		ip.pos = after_open
		return
	}

	// Extract code span content, convert line endings to spaces, and strip one matching outer space pair.
	raw_code := src[after_open:close_start]
	code_str, oom := normalize_code_span(ip.p.a, raw_code)
	if oom {
		parser_emit_oom(ip.p)
		return
	}

	node, err := arena.alloc_clone(ip.p.a, Code_Span{
		header = Node_Header{
			span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(close_end)),
			id   = parser_next_id(ip.p),
			kind = .Code_Span,
		},
		code       = code_str,
		tick_count = u16(min(tick_count, int(max(u16)))),
	})
	if err != nil {
		parser_emit_oom(ip.p)
		return
	}
	_ = append_inline_node(ip, node)
	ip.pos = close_end
}

@(private = "file", require_results)
normalize_code_span :: proc(a: ^arena.Arena, raw: string) -> (res: string, oom: bool) {
	if len(raw) == 0 {
		return "", false
	}

	// Check whether raw contains '\n', '\r', or '\x00' and count NUL bytes for exact sizing.
	has_nl := false
	nul_count := 0
	for i in 0 ..< len(raw) {
		b := raw[i]
		if b == '\n' || b == '\r' {
			has_nl = true
		} else if b == 0 {
			nul_count += 1
		}
	}

	s := raw
	if has_nl || nul_count > 0 {
		// Exact upper bound: each NUL expands 1 -> 3 bytes U+FFFD (+2 bytes); CR/LF -> 1 byte space.
		buf, err := arena.alloc_slice(a, u8, len(raw) + nul_count * 2)
		if err != nil {
			return "", true
		}
		w := 0
		i := 0
		for i < len(raw) {
			b := raw[i]
			if b == '\r' {
				if i + 1 < len(raw) && raw[i + 1] == '\n' {
					i += 2
				} else {
					i += 1
				}
				buf[w] = ' '
				w += 1
			} else if b == '\n' {
				buf[w] = ' '
				w += 1
				i += 1
			} else if b == 0 {
				buf[w] = 0xEF
				buf[w + 1] = 0xBF
				buf[w + 2] = 0xBD
				w += 3
				i += 1
			} else {
				buf[w] = b
				w += 1
				i += 1
			}
		}
		s = string(buf[:w])
	}

	// CommonMark §6.1: If string begins and ends with a space AND does not consist entirely of spaces,
	// strip one space from the front and one from the back.
	if len(s) >= 2 && s[0] == ' ' && s[len(s) - 1] == ' ' {
		all_spaces := true
		for i in 0 ..< len(s) {
			if s[i] != ' ' {
				all_spaces = false
				break
			}
		}
		if !all_spaces {
			s = s[1:len(s) - 1]
		}
	}

	return s, false
}

// =============================================================================
// Emphasis & Strong Delimiter Runs (§6.2)
// =============================================================================

@(private = "file")
parse_delim_run :: proc(ip: ^Inline_Parser, delim: u8) {
	src := ip.src
	n := len(src)
	start := ip.pos

	i := start
	for i < n && src[i] == delim {
		i += 1
	}
	count := i - start

	// Decode Unicode rune immediately before and after the delimiter run.
	before_rune: rune = '\n'
	if start > 0 {
		before_rune = decode_prev_rune(src, start)
	}
	after_rune: rune = '\n'
	if i < n {
		r, _ := utf8.decode_rune_in_string(src[i:])
		after_rune = r
	}

	before_is_ws := is_unicode_whitespace(before_rune)
	after_is_ws := is_unicode_whitespace(after_rune)
	before_is_punct := is_unicode_punctuation(before_rune)
	after_is_punct := is_unicode_punctuation(after_rune)

	left_flanking := !after_is_ws && (!after_is_punct || before_is_ws || before_is_punct)
	right_flanking := !before_is_ws && (!before_is_punct || after_is_ws || after_is_punct)

	can_open: bool
	can_close: bool
	if delim == '_' {
		can_open = left_flanking && (!right_flanking || before_is_punct)
		can_close = right_flanking && (!left_flanking || after_is_punct)
	} else if delim == '~' {
		if count == 2 {
			// GFM double-tilde strikethrough (`~~...~~`) requires only non-whitespace inside.
			can_open = !after_is_ws
			can_close = !before_is_ws
		} else if count == 1 {
			// GFM single-tilde strikethrough (`~...~`) uses underscore-style intraword rules.
			can_open = left_flanking && (!right_flanking || before_is_punct)
			can_close = right_flanking && (!left_flanking || after_is_punct)
		} else {
			// Runs of 3+ tildes never open or close strikethrough per GFM §6.5.
			can_open = false
			can_close = false
		}
	} else {
		can_open = left_flanking
		can_close = right_flanking
	}

	text_node, err := arena.alloc_clone(ip.p.a, Text{
		header = Node_Header{
			span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(i)),
			id   = parser_next_id(ip.p),
			kind = .Text,
		},
		text = src[start:i],
	})
	if err != nil {
		parser_emit_oom(ip.p)
		return
	}
	item := append_inline_node(ip, text_node, is_raw = false)
	if item == nil {
		return
	}

	if can_open || can_close {
		ip.next_delim_seq += 1
		entry, derr := arena.alloc_clone(ip.p.a, Delim_Entry{
			prev       = ip.delim_top,
			item       = item,
			text_node  = text_node,
			seq        = ip.next_delim_seq,
			delim_char = delim,
			count      = u32(count),
			orig_count = u32(count),
			can_open   = can_open,
			can_close  = can_close,
		})
		if derr != nil {
			parser_emit_oom(ip.p)
			return
		}
		if ip.delim_top != nil {
			ip.delim_top.next = entry
		}
		ip.delim_top = entry
	}

	ip.pos = i
}

@(private = "file", require_results)
decode_prev_rune :: proc "contextless" (s: string, pos: int) -> rune {
	if pos <= 0 {
		return '\n'
	}
	if s[pos - 1] < 0x80 {
		return rune(s[pos - 1])
	}
	// Walk back at most 4 bytes to UTF-8 lead byte.
	start := pos - 1
	steps := 0
	for start > 0 && steps < 3 && (s[start] & 0xC0) == 0x80 {
		start -= 1
		steps += 1
	}
	r, _ := utf8.decode_rune_in_string(s[start:pos])
	return r
}

@(private = "file")
remove_delim :: proc "contextless" (ip: ^Inline_Parser, d: ^Delim_Entry) {
	if d.prev != nil {
		d.prev.next = d.next
	}
	if d.next != nil {
		d.next.prev = d.prev
	} else {
		ip.delim_top = d.prev
	}
	d.prev = nil
	d.next = nil
}

// CommonMark §6.2 process_emphasis with O(N) openers_bottom[char][mod3][can_open] table.
@(private = "file")
process_emphasis :: proc(ip: ^Inline_Parser, stack_bottom: ^Delim_Entry) {
	if ip.delim_top == nil || ip.delim_top == stack_bottom {
		return
	}

	// Find first delimiter above stack_bottom.
	closer := ip.delim_top
	for closer.prev != nil && closer.prev != stack_bottom {
		closer = closer.prev
	}

	// O(N) bottom sequence numbers indexed by [delim_idx (*=0, _=1, ~=2, ~~=3)][closer.orig_count % 3][closer.can_open ? 1 : 0].
	// Storing monotonic seq numbers instead of raw ^Delim_Entry pointers remains valid even when entries are unlinked!
	stack_bottom_seq := stack_bottom.seq if stack_bottom != nil else u32(0)
	openers_bottom: [4][3][2]u32
	for c in 0 ..< 4 {
		for m in 0 ..< 3 {
			for o in 0 ..< 2 {
				openers_bottom[c][m][o] = stack_bottom_seq
			}
		}
	}
	max_inline_depth := u16(min(ip.p.max_depth, MAX_HARD_DEPTH))

	for closer != nil && !ip.p.oom_hit {
		if !closer.can_close {
			closer = closer.next
			continue
		}

		c_idx: int
		if closer.delim_char == '*' {
			c_idx = 0
		} else if closer.delim_char == '_' {
			c_idx = 1
		} else if closer.orig_count == 1 {
			c_idx = 2
		} else {
			c_idx = 3
		}
		m_idx := int(closer.orig_count % 3)
		o_idx := 1 if closer.can_open else 0
		bottom := openers_bottom[c_idx][m_idx][o_idx]

		// Search backwards for matching opener.
		opener := closer.prev
		opener_found := false
		for opener != nil && opener != stack_bottom && opener.seq > bottom {
			if opener.can_open && opener.delim_char == closer.delim_char {
				if closer.delim_char == '~' {
					// GFM §6.5: strikethrough requires exact matching tilde run length (1 or 2).
					if opener.orig_count == closer.orig_count {
						opener_found = true
						break
					}
				} else {
					// CommonMark Rule of 3:
					odd_match :=
						(closer.can_open || opener.can_close) &&
						closer.orig_count % 3 != 0 &&
						(opener.orig_count + closer.orig_count) % 3 == 0
					if !odd_match {
						opener_found = true
						break
					}
				}
			}
			opener = opener.prev
		}

		if !opener_found {
			// Record lower bound so future closers of the same class skip scanning past here (O(N) guarantee!).
			prev_seq := closer.prev.seq if closer.prev != nil else stack_bottom_seq
			if prev_seq > openers_bottom[c_idx][m_idx][o_idx] {
				openers_bottom[c_idx][m_idx][o_idx] = prev_seq
			}
			if !closer.can_open {
				next_c := closer.next
				remove_delim(ip, closer)
				closer = next_c
			} else {
				closer = closer.next
			}
			continue
		}

		// Guard inline AST nesting depth so pathological nested emphasis cannot overflow stacks downstream.
		inner_max_depth: u16 = 0
		for it := opener.item.next; it != nil && it != closer.item; it = it.next {
			if it.depth > inner_max_depth {
				inner_max_depth = it.depth
				if inner_max_depth >= max_inline_depth {
					break
				}
			}
		}
		if inner_max_depth >= max_inline_depth {
			emit_depth_limit(ip.p, ip.base_local + u32(ip.pos))
			opener.item.depth = max_inline_depth
			closer.item.depth = max_inline_depth
			for d := opener.next; d != nil && d != closer; {
				dn := d.next
				remove_delim(ip, d)
				d = dn
			}
			next_c := closer.next
			remove_delim(ip, opener)
			remove_delim(ip, closer)
			closer = next_c
			continue
		}

		// Matched opener & closer! Determine Strong (2), Emphasis (1), or Strikethrough (1 or 2).
		use_delims: u32
		if closer.delim_char == '~' {
			use_delims = closer.count
		} else {
			use_delims = u32(2) if (opener.count >= 2 && closer.count >= 2) else u32(1)
		}
		opener.count -= use_delims
		closer.count -= use_delims

		// Trim consumed delimiter bytes from opener's tail and closer's head (clamped to valid host bounds).
		opener_txt := opener.text_node
		closer_txt := closer.text_node
		max_host_end := ip.p.base_offset + u32(len(ip.p.src))
		opener_use_start := opener_txt.span.end - use_delims if opener_txt.span.end >= opener_txt.span.start + use_delims else opener_txt.span.start
		closer_use_end := min(closer_txt.span.start + use_delims, max_host_end)
		if closer_use_end < opener_use_start {
			closer_use_end = opener_use_start
		}

		opener_txt.text = opener_txt.text[:len(opener_txt.text) - int(use_delims)]
		opener_txt.span.end = opener_use_start

		closer_txt.text = closer_txt.text[int(use_delims):]
		closer_txt.span.start = min(closer_use_end, closer_txt.span.end)

		// Materialize inner Inline_Items between opener.item and closer.item into Strikethrough / Strong / Emphasis node.
		children := materialize_inline_list(ip, opener.item.next, closer.item)
		if ip.p.oom_hit {
			return
		}

		emph_span := sp.from_bounds(opener_use_start, closer_use_end)
		emph_node: Inline_Node
		if closer.delim_char == '~' {
			stn, sterr := arena.alloc_clone(ip.p.a, Strikethrough{
				header = Node_Header{
					span = emph_span,
					id   = parser_next_id(ip.p),
					kind = .Strikethrough,
					meta = u16(use_delims),
				},
				children   = children,
				marker_len = u8(use_delims),
			})
			if sterr != nil {
				parser_emit_oom(ip.p)
				return
			}
			emph_node = stn
		} else if use_delims == 2 {
			sn, serr := arena.alloc_clone(ip.p.a, Strong{
				header = Node_Header{
					span = emph_span,
					id   = parser_next_id(ip.p),
					kind = .Strong,
				},
				children = children,
				marker   = closer.delim_char,
			})
			if serr != nil {
				parser_emit_oom(ip.p)
				return
			}
			emph_node = sn
		} else {
			en, eerr := arena.alloc_clone(ip.p.a, Emphasis{
				header = Node_Header{
					span = emph_span,
					id   = parser_next_id(ip.p),
					kind = .Emphasis,
				},
				children = children,
				marker   = closer.delim_char,
			})
			if eerr != nil {
				parser_emit_oom(ip.p)
				return
			}
			emph_node = en
		}

		// Replace range (opener.item.next ..< closer.item) with a single Inline_Item holding emph_node!
		emph_item, ierr := arena.alloc_clone(ip.p.a, Inline_Item{
			prev  = opener.item,
			next  = closer.item,
			node  = emph_node,
			depth = inner_max_depth + 1,
		})
		if ierr != nil {
			parser_emit_oom(ip.p)
			return
		}
		opener.item.next = emph_item
		closer.item.prev = emph_item

		// Remove all delimiters strictly between opener and closer.
		for d := opener.next; d != nil && d != closer; {
			dn := d.next
			remove_delim(ip, d)
			d = dn
		}

		// Remove exhausted opener / closer items & delim entries.
		if opener.count == 0 {
			unlink_inline_item(ip, opener.item)
			remove_delim(ip, opener)
		}
		if closer.count == 0 {
			next_c := closer.next
			unlink_inline_item(ip, closer.item)
			remove_delim(ip, closer)
			closer = next_c
		}
	}

	// Clean up any remaining delimiters above stack_bottom.
	for ip.delim_top != nil && ip.delim_top != stack_bottom {
		remove_delim(ip, ip.delim_top)
	}
}

// =============================================================================
// Brackets, Links & Images (§6.3, §6.4)
// =============================================================================

@(private = "file")
parse_open_bracket :: proc(ip: ^Inline_Parser, is_image: bool) {
	start := ip.pos

	// Footnote reference `[^label]` when .Footnotes is enabled and a matching Footnote_Def exists.
	if !is_image && (.Footnotes in ip.p.opts.dialects) && ip.p.fn_labels.count > 0 {
		src := ip.src
		n := len(src)
		if start + 3 < n && src[start] == '[' && src[start + 1] == '^' {
			lstart := start + 2
			j := lstart
			valid_fn := true
			for j < n {
				c := src[j]
				if c == ']' {
					break
				}
				if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '[' {
					valid_fn = false
					break
				}
				j += 1
			}
			if valid_fn && j > lstart && j < n && src[j] == ']' {
				raw_lbl := src[lstart:j]
				norm_lbl, norm_oom := normalize_footnote_label(ip.p.a, raw_lbl)
				if norm_oom {
					parser_emit_oom(ip.p)
					return
				}
				if fnlabel_set_contains(&ip.p.fn_labels, norm_lbl) {
					fn_ref, ferr := arena.alloc_clone(ip.p.a, Footnote_Ref{
						header = Node_Header{
							span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(j + 1)),
							id   = parser_next_id(ip.p),
							kind = .Footnote_Ref,
						},
						label            = raw_lbl,
						normalized_label = norm_lbl,
					})
					if ferr != nil {
						parser_emit_oom(ip.p)
						return
					}
					_ = append_inline_node(ip, fn_ref, is_raw = false)
					ip.pos = j + 1
					return
				}
			}
		}
	}

	end := start + (2 if is_image else 1)
	lit := "![" if is_image else "["

	text_node, err := arena.alloc_clone(ip.p.a, Text{
		header = Node_Header{
			span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end)),
			id   = parser_next_id(ip.p),
			kind = .Text,
		},
		text = lit,
	})
	if err != nil {
		parser_emit_oom(ip.p)
		return
	}
	item := append_inline_node(ip, text_node, is_raw = false)
	if item == nil {
		return
	}

	// Mark previous bracket entry as having a bracket after it (not needed for link-in-link,
	// useful if needed for reference checks).
	if ip.bracket_top != nil {
		ip.bracket_top.bracket_after = true
	}

	br, berr := arena.alloc_clone(ip.p.a, Bracket_Entry{
		prev          = ip.bracket_top,
		item          = item,
		prev_delim    = ip.delim_top,
		src_start     = start,
		content_start = end,
		is_image      = is_image,
		active        = true,
	})
	if berr != nil {
		parser_emit_oom(ip.p)
		return
	}
	ip.bracket_top = br
	if !is_image {
		ip.active_link_brackets += 1
	}
	ip.pos = end
}

@(private = "file")
parse_close_bracket :: proc(ip: ^Inline_Parser) {
	close_pos := ip.pos
	opener := ip.bracket_top
	if opener == nil {
		emit_text(ip, "]", close_pos, close_pos + 1, is_raw = false)
		ip.pos += 1
		return
	}

	if !opener.active {
		ip.bracket_top = opener.prev
		emit_text(ip, "]", close_pos, close_pos + 1, is_raw = false)
		ip.pos += 1
		return
	}

	src := ip.src
	n := len(src)
	after_close := close_pos + 1

	matched := false
	dest := ""
	title := ""
	label := ""
	dest_span := sp.SPAN_NONE
	title_span := sp.SPAN_NONE
	link_kind := Link_Kind.Inline
	end_pos := after_close

	// 1. Try Inline Link / Image: `[...]( dest "title" )`
	if after_close < n && src[after_close] == '(' {
		pos := after_close + 1
		pos = skip_inline_link_ws(src, pos)

		if pos < n && src[pos] == ')' {
			// Empty inline link `[]()`!
			matched = true
			end_pos = pos + 1
			link_kind = .Inline
		} else {
			d_start := pos
			d_raw, d_end, d_ok := scan_link_destination(src, pos, int(ip.p.max_link_paren_depth))
			if d_ok {
				pos_after_dest := d_end
				ws_after_dest := skip_inline_link_ws(src, pos_after_dest)
				has_ws := ws_after_dest > pos_after_dest

				t_raw := ""
				t_start := ws_after_dest
				t_end := ws_after_dest
				has_title := false
				final_pos := ws_after_dest

				if has_ws && ws_after_dest < n &&
					(src[ws_after_dest] == '"' || src[ws_after_dest] == '\'' || src[ws_after_dest] == '(') {
					tr, te, tok := scan_link_title(src, ws_after_dest)
					if tok {
						t_raw = tr
						t_end = te
						has_title = true
						final_pos = skip_inline_link_ws(src, te)
					}
				}

				if final_pos < n && src[final_pos] == ')' {
					d_unesc, d_oom := unescape_and_resolve_entities(ip.p.a, d_raw)
					if d_oom {
						parser_emit_oom(ip.p)
						return
					}
					t_unesc := ""
					if has_title {
						t_oom: bool
						t_unesc, t_oom = unescape_and_resolve_entities(ip.p.a, t_raw)
						if t_oom {
							parser_emit_oom(ip.p)
							return
						}
						title_span = parser_span(ip.p, ip.base_local + u32(t_start), ip.base_local + u32(t_end))
					}
					dest = d_unesc
					title = t_unesc
					dest_span = parser_span(ip.p, ip.base_local + u32(d_start), ip.base_local + u32(d_end))
					end_pos = final_pos + 1
					link_kind = .Inline
					matched = true
				}
			}
		}
	}

	// 2. If not inline link, try Full / Collapsed / Shortcut Reference Link!
	if !matched {
		ref_label_raw := ""
		ref_end_pos := after_close
		tried_full_or_collapsed := false

		if after_close < n && src[after_close] == '[' {
			if after_close + 1 < n && src[after_close + 1] == ']' {
				// Collapsed reference: `[text][]`
				tried_full_or_collapsed = true
				link_kind = .Collapsed_Ref
				ref_end_pos = after_close + 2
				// Label is the text inside the first `[...]` (must be a valid link label!).
				if is_valid_inner_link_label(src[opener.content_start:close_pos]) {
					ref_label_raw = src[opener.content_start:close_pos]
				}
			} else if lbl_end, lbl_ok := scan_link_label_end(src, after_close); lbl_ok {
				// If .Footnotes is enabled and `[label]` is a defined footnote `[^fn]` (not a link ref def),
				// let the preceding `[text]` resolve as a shortcut reference link so `[^fn]` parses next!
				is_following_footnote := false
				if (.Footnotes in ip.p.opts.dialects) && ip.p.fn_labels.count > 0 &&
					after_close + 2 < lbl_end && src[after_close + 1] == '^' {
					fn_cand := src[after_close + 2:lbl_end]
					fn_norm, fn_oom := normalize_footnote_label(ip.p.a, fn_cand)
					if fn_oom {
						parser_emit_oom(ip.p)
						return
					}
					if fnlabel_set_contains(&ip.p.fn_labels, fn_norm) {
						is_following_footnote = true
					}
				}
				if !is_following_footnote {
					// Full reference: `[text][label]`
					tried_full_or_collapsed = true
					link_kind = .Full_Ref
					ref_end_pos = lbl_end + 1
					ref_label_raw = src[after_close + 1:lbl_end]
				}
			}
		}

		// Shortcut reference: `[text]` — ONLY allowed if NOT followed by a valid `[label]` or `[]`!
		if !tried_full_or_collapsed {
			// Also per CommonMark §6.3, shortcut reference cannot be followed by `[]` (handled above).
			inner := src[opener.content_start:close_pos]
			if is_valid_inner_link_label(inner) {
				link_kind = .Shortcut_Ref
				ref_end_pos = after_close
				ref_label_raw = inner
			}
		}

		if len(ref_label_raw) > 0 {
			norm, norm_ok, norm_oom := normalize_link_label(ip.p.a, ref_label_raw)
			if norm_oom {
				parser_emit_oom(ip.p)
				return
			}
			if norm_ok {
				if def := refmap_get(&ip.p.refmap, norm); def != nil {
					// Reference expansion DoS guard!
					cost := u64(len(def.dest) + len(def.title) + 16)
					if ip.p.ref_expansion_bytes + cost > u64(ip.p.max_ref_expansion_bytes) {
						if !ip.p.ref_limit_emitted {
							ip.p.ref_limit_emitted = true
							parser_emit_diag(
								ip.p,
								DIAG_M_MD_REF_EXPANSION_LIMIT,
								parser_span(ip.p, ip.base_local + u32(opener.src_start), ip.base_local + u32(ref_end_pos)),
								.Warning,
								"md.ref_expansion_limit",
								"maximum link reference expansion byte limit exceeded",
							)
						}
					} else {
						ip.p.ref_expansion_bytes += cost
						dest = def.dest
						title = def.title
						label = ref_label_raw
						dest_span = def.dest_span
						title_span = def.title_span
						end_pos = ref_end_pos
						matched = true
					}
				}
			}
		}
	}

	// Pop opener from bracket stack.
	ip.bracket_top = opener.prev
	if !opener.is_image && ip.active_link_brackets > 0 {
		ip.active_link_brackets -= 1
	}

	if !matched {
		emit_text(ip, "]", close_pos, close_pos + 1, is_raw = false)
		ip.pos += 1
		return
	}

	// Matched link or image!
	// Process emphasis strictly inside this link/image.
	process_emphasis(ip, opener.prev_delim)
	if ip.p.oom_hit {
		return
	}

	// Guard combined inline AST nesting depth (e.g., nested emphasis + images).
	max_inline_depth := u16(min(ip.p.max_depth, MAX_HARD_DEPTH))
	inner_max_depth: u16 = 0
	for it := opener.item.next; it != nil; it = it.next {
		if it.depth > inner_max_depth {
			inner_max_depth = it.depth
			if inner_max_depth >= max_inline_depth {
				break
			}
		}
	}
	if inner_max_depth >= max_inline_depth {
		emit_depth_limit(ip.p, ip.base_local + u32(opener.src_start))
		opener.item.depth = max_inline_depth
		emit_text(ip, "]", close_pos, close_pos + 1, is_raw = false)
		ip.pos += 1
		return
	}

	children := materialize_inline_list(ip, opener.item.next, nil)
	if ip.p.oom_hit {
		return
	}

	span := parser_span(ip.p, ip.base_local + u32(opener.src_start), ip.base_local + u32(end_pos))
	node: Inline_Node
	if opener.is_image {
		img, err := arena.alloc_clone(ip.p.a, Image{
			header = Node_Header{
				span = span,
				id   = parser_next_id(ip.p),
				kind = .Image,
			},
			children   = children,
			dest       = dest,
			title      = title,
			label      = label,
			dest_span  = dest_span,
			title_span = title_span,
			link_kind  = link_kind,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		node = img
	} else {
		lnk, err := arena.alloc_clone(ip.p.a, Link{
			header = Node_Header{
				span = span,
				id   = parser_next_id(ip.p),
				kind = .Link,
			},
			children   = children,
			dest       = dest,
			title      = title,
			label      = label,
			dest_span  = dest_span,
			title_span = title_span,
			link_kind  = link_kind,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		node = lnk

		// CommonMark §6.3: Links may NOT contain other links! Deactivate all earlier non-image brackets.
		// Stop on the first already-inactive non-image bracket (or when none remain active) for strict O(N).
		if ip.active_link_brackets > 0 {
			for br := ip.bracket_top; br != nil && ip.active_link_brackets > 0; br = br.prev {
				if !br.is_image {
					if !br.active {
						break
					}
					br.active = false
					ip.active_link_brackets -= 1
				}
			}
		}
	}

	// Replace opener.item with the new Link/Image node and truncate tail to opener.item.
	opener.item.node = node
	opener.item.depth = inner_max_depth + 1
	opener.item.is_raw_text = false
	opener.item.next = nil
	ip.tail = opener.item
	ip.pos = end_pos
}

@(private = "file", require_results)
skip_inline_link_ws :: proc "contextless" (s: string, start: int) -> int {
	i := start
	n := len(s)
	for i < n && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
		i += 1
	}
	return i
}

// Validate inner text of a shortcut/collapsed link label (already stripped of outer '[' and ']').
@(private = "file", require_results)
is_valid_inner_link_label :: proc "contextless" (inner: string) -> bool {
	n := len(inner)
	if n == 0 {
		return false
	}
	i := 0
	cp_count := 0
	has_non_ws := false
	for i < n {
		b := inner[i]
		if b == '[' || b == ']' {
			return false
		}
		if b == '\\' {
			if i + 1 < n && is_ascii_punctuation(inner[i + 1]) {
				cp_count += 2
				if cp_count > 999 {
					return false
				}
				has_non_ws = true
				i += 2
				continue
			}
			cp_count += 1
			if cp_count > 999 {
				return false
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
			_, sz := utf8.decode_rune_in_string(inner[i:])
			if sz <= 0 {
				sz = 1
			}
			has_non_ws = true
			i += sz
		}
		cp_count += 1
		if cp_count > 999 {
			return false
		}
	}
	return has_non_ws
}

// =============================================================================
// Autolinks (§6.5) & Raw Inline HTML (§6.6) with Html_Scan_Guard
// =============================================================================

@(private = "file")
parse_angle_bracket :: proc(ip: ^Inline_Parser) {
	src := ip.src
	start := ip.pos

	// 1. Try URI Autolink: `<scheme:rest>`
	if end_pos, ok := scan_uri_autolink(src, start); ok {
		inner := src[start + 1:end_pos - 1]
		node, err := arena.alloc_clone(ip.p.a, Autolink{
			header = Node_Header{
				span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end_pos)),
				id   = parser_next_id(ip.p),
				kind = .Autolink,
			},
			dest     = inner,
			label    = inner,
			is_email = false,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
		ip.pos = end_pos
		return
	}

	// 2. Try Email Autolink: `<local@domain>`
	if end_pos, ok := scan_email_autolink(src, start); ok {
		inner := src[start + 1:end_pos - 1]
		dest, derr := arena.alloc_concat(ip.p.a, "mailto:", inner)
		if derr != nil {
			parser_emit_oom(ip.p)
			return
		}
		node, err := arena.alloc_clone(ip.p.a, Autolink{
			header = Node_Header{
				span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end_pos)),
				id   = parser_next_id(ip.p),
				kind = .Autolink,
			},
			dest     = dest,
			label    = inner,
			is_email = true,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
		ip.pos = end_pos
		return
	}

	// 3. Try Raw Inline HTML (comment, PI, declaration, CDATA, open tag, closing tag) with Html_Scan_Guard!
	if end_pos, ok := scan_inline_html(src, start, &ip.html_guard); ok {
		raw := src[start:end_pos]
		if simd_find_byte(raw, 0, len(raw), 0) < len(raw) {
			rep, rok := replace_nul_bytes(ip.p.a, raw)
			if !rok {
				parser_emit_oom(ip.p)
				return
			}
			raw = rep
		}
		node, err := arena.alloc_clone(ip.p.a, Html_Inline{
			header = Node_Header{
				span = parser_span(ip.p, ip.base_local + u32(start), ip.base_local + u32(end_pos)),
				id   = parser_next_id(ip.p),
				kind = .Html_Inline,
			},
			raw = raw,
		})
		if err != nil {
			parser_emit_oom(ip.p)
			return
		}
		_ = append_inline_node(ip, node)
		ip.pos = end_pos
		return
	}

	// Literal '<'.
	emit_text(ip, "<", start, start + 1, is_raw = true)
	ip.pos += 1
}

// §6.5 URI Autolink: `<` + scheme (2..32 chars, [A-Za-z][A-Za-z0-9+.-]*) + `:` + [^ \x00-\x20\x7F<>]* + `>`.
@(private = "file", require_results)
scan_uri_autolink :: proc "contextless" (s: string, start: int) -> (end_pos: int, ok: bool) {
	n := len(s)
	if start + 4 >= n || s[start] != '<' {
		return 0, false
	}
	i := start + 1
	if !is_ascii_alpha(s[i]) {
		return 0, false
	}
	scheme_start := i
	i += 1
	for i < n {
		b := s[i]
		if is_ascii_alnum(b) || b == '+' || b == '.' || b == '-' {
			i += 1
		} else {
			break
		}
	}
	scheme_len := i - scheme_start
	if scheme_len < 2 || scheme_len > 32 || i >= n || s[i] != ':' {
		return 0, false
	}
	i += 1 // consume ':'
	for i < n {
		b := s[i]
		if b == '>' {
			return i + 1, true
		}
		if b <= 0x20 || b == 0x7F || b == '<' {
			return 0, false
		}
		i += 1
	}
	return 0, false
}

// §6.5 Email Autolink: `<` + local + `@` + domain + `>`.
@(private = "file", require_results)
scan_email_autolink :: proc "contextless" (s: string, start: int) -> (end_pos: int, ok: bool) {
	n := len(s)
	if start + 4 >= n || s[start] != '<' {
		return 0, false
	}
	i := start + 1
	local_start := i
	for i < n {
		b := s[i]
		if is_ascii_alnum(b) ||
			b == '.' || b == '!' || b == '#' || b == '$' || b == '%' || b == '&' ||
			b == '\'' || b == '*' || b == '+' || b == '/' || b == '=' || b == '?' ||
			b == '^' || b == '_' || b == '`' || b == '{' || b == '|' || b == '}' ||
			b == '~' || b == '-' {
			i += 1
		} else {
			break
		}
	}
	if i == local_start || i >= n || s[i] != '@' {
		return 0, false
	}
	i += 1 // consume '@'

	// Domain: one or more dot-separated labels, each 1..63 chars of [A-Za-z0-9-],
	// starting and ending with [A-Za-z0-9].
	for {
		label_start := i
		if i >= n || !is_ascii_alnum(s[i]) {
			return 0, false
		}
		for i < n && (is_ascii_alnum(s[i]) || s[i] == '-') {
			i += 1
		}
		label_len := i - label_start
		if label_len == 0 || label_len > 63 || s[i - 1] == '-' {
			return 0, false
		}
		if i < n && s[i] == '.' {
			i += 1
			continue
		}
		break
	}

	if i < n && s[i] == '>' {
		return i + 1, true
	}
	return 0, false
}

// §6.6 Raw Inline HTML scanner with O(N) Html_Scan_Guard.
@(private = "file", require_results)
scan_inline_html :: proc "contextless" (
	s: string,
	start: int,
	guard: ^Html_Scan_Guard,
) -> (
	end_pos: int,
	ok: bool,
) {
	n := len(s)
	if start + 2 >= n || s[start] != '<' {
		return 0, false
	}
	b1 := s[start + 1]

	// 1. Comment / CDATA / Declaration (`<!...`)
	if b1 == '!' {
		if start + 2 >= n {
			return 0, false
		}
		b2 := s[start + 2]

		// Comment: `<!-->`, `<!--->`, or `<!--...-->` (CommonMark 0.31.2).
		if b2 == '-' {
			if start + 3 >= n || s[start + 3] != '-' {
				return 0, false
			}
			if start + 3 < guard.comment {
				return 0, false
			}
			// Start searching at start + 2 so `<!-->` and `<!--->` match!
			i := start + 2
			for i + 2 < n {
				idx := simd_find_byte(s, i, n, '-')
				if idx + 2 >= n {
					break
				}
				if s[idx + 1] == '-' && s[idx + 2] == '>' {
					return idx + 3, true
				}
				i = idx + 1
			}
			guard.comment = n
			return 0, false
		}

		// CDATA: `<![CDATA[...]]>`
		if b2 == '[' {
			if start + 9 <= n && s[start:start + 9] == "<![CDATA[" {
				if start + 9 < guard.cdata {
					return 0, false
				}
				i := start + 9
				for i + 2 < n {
					idx := simd_find_byte(s, i, n, ']')
					if idx + 2 >= n {
						break
					}
					if s[idx + 1] == ']' && s[idx + 2] == '>' {
						return idx + 3, true
					}
					i = idx + 1
				}
				guard.cdata = n
			}
			return 0, false
		}

		// Declaration: `<!` + ASCII letter + [^>]* + `>`
		if is_ascii_alpha(b2) {
			if start + 2 < guard.declaration {
				return 0, false
			}
			gt := simd_find_byte(s, start + 3, n, '>')
			if gt < n {
				return gt + 1, true
			}
			guard.declaration = n
			return 0, false
		}
		return 0, false
	}

	// 2. Processing Instruction: `<?...?>`
	if b1 == '?' {
		if start + 2 < guard.processing {
			return 0, false
		}
		i := start + 2
		for i + 1 < n {
			idx := simd_find_byte(s, i, n, '?')
			if idx + 1 >= n {
				break
			}
			if s[idx + 1] == '>' {
				return idx + 2, true
			}
			i = idx + 1
		}
		guard.processing = n
		return 0, false
	}

	// 3. Closing Tag: `</tagname [ws]*>` (optional spaces/tabs + up to 1 line ending).
	if b1 == '/' {
		if start + 2 < guard.close_tag {
			return 0, false
		}
		i := start + 2
		if i >= n || !is_ascii_alpha(s[i]) {
			return 0, false
		}
		i += 1
		for i < n && (is_ascii_alnum(s[i]) || s[i] == '-') {
			i += 1
		}
		i, _ = skip_optional_ws_one_eol(s, i)
		if i < n && s[i] == '>' {
			return i + 1, true
		}
		if i >= n {
			guard.close_tag = n
		}
		return 0, false
	}

	// 4. Open Tag: `<tagname (ws attr)* ws? /?>`
	if is_ascii_alpha(b1) {
		i := start + 2
		for i < n && (is_ascii_alnum(s[i]) || s[i] == '-') {
			i += 1
		}
		for i < n {
			ws_start := i
			i, _ = skip_optional_ws_one_eol(s, i)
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
			// Attribute requires preceding whitespace!
			if i == ws_start {
				return 0, false
			}
			c := s[i]
			if !(is_ascii_alpha(c) || c == '_' || c == ':') {
				return 0, false
			}
			i += 1
			for i < n && (is_ascii_alnum(s[i]) || s[i] == '_' || s[i] == '.' || s[i] == ':' || s[i] == '-') {
				i += 1
			}
			// Optional `= value`.
			save := i
			i, _ = skip_optional_ws_one_eol(s, i)
			if i < n && s[i] == '=' {
				i += 1
				i, _ = skip_optional_ws_one_eol(s, i)
				if i >= n {
					return 0, false
				}
				q := s[i]
				if q == '\'' || q == '"' {
					i += 1
					if q == '"' {
						if i < guard.failed_dquote {
							return 0, false
						}
					} else {
						if i < guard.failed_squote {
							return 0, false
						}
					}
					close_q := simd_find_byte(s, i, n, q)
					if close_q >= n {
						if q == '"' {
							guard.failed_dquote = n
						} else {
							guard.failed_squote = n
						}
						return 0, false
					}
					i = close_q + 1
				} else {
					vstart := i
					for i < n {
						vc := s[i]
						if vc == ' ' || vc == '\t' || vc == '\n' || vc == '\r' ||
							vc == '"' || vc == '\'' || vc == '=' || vc == '<' || vc == '>' || vc == '`' {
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

	return 0, false
}

// =============================================================================
// HTML5 Named Entities & Numeric Character References (§2.5)
// =============================================================================

@(private = "file")
parse_entity :: proc(ip: ^Inline_Parser) {
	start := ip.pos
	decoded, consumed, ok, oom := decode_entity_at(ip.p.a, ip.src, start)
	if oom {
		parser_emit_oom(ip.p)
		return
	}
	if !ok {
		emit_text(ip, "&", start, start + 1, is_raw = true)
		ip.pos += 1
		return
	}
	emit_text(ip, decoded, start, start + consumed, is_raw = false)
	ip.pos = start + consumed
}

// Decode a character reference starting at `s[start] == '&'`.
// Returns (decoded_utf8_string, bytes_consumed, ok, oom).
@(private, require_results)
decode_entity_at :: proc(
	a: ^arena.Arena,
	s: string,
	start: int,
) -> (
	decoded: string,
	consumed: int,
	ok: bool,
	oom: bool,
) {
	n := len(s)
	if start + 2 >= n || s[start] != '&' {
		return "", 0, false, false
	}

	// Numeric character reference: `&#...;` or `&#x...;` / `&#X...;`
	if s[start + 1] == '#' {
		i := start + 2
		if i >= n {
			return "", 0, false, false
		}
		val: u32 = 0
		if s[i] == 'x' || s[i] == 'X' {
			i += 1
			dstart := i
			for i < n && is_ascii_hex(s[i]) && (i - dstart) < 6 {
				b := s[i]
				d: u32
				if b >= '0' && b <= '9' {
					d = u32(b - '0')
				} else if b >= 'a' && b <= 'f' {
					d = u32(b - 'a' + 10)
				} else {
					d = u32(b - 'A' + 10)
				}
				val = (val << 4) | d
				i += 1
			}
			if i == dstart || i >= n || s[i] != ';' {
				return "", 0, false, false
			}
		} else {
			dstart := i
			for i < n && is_ascii_digit(s[i]) && (i - dstart) < 7 {
				val = val * 10 + u32(s[i] - '0')
				i += 1
			}
			if i == dstart || i >= n || s[i] != ';' {
				return "", 0, false, false
			}
		}

		// CommonMark §2.5: 0, surrogates, and > U+10FFFF map to U+FFFD!
		r: rune
		if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF) {
			r = 0xFFFD
		} else {
			r = rune(val)
		}
		enc, enc_len := utf8.encode_rune(r)
		buf, err := arena.alloc_slice(a, u8, enc_len)
		if err != nil {
			return "", 0, false, true
		}
		copy(buf, enc[:enc_len])
		return string(buf), (i + 1) - start, true, false
	}

	// Named HTML5 entity: `&[A-Za-z][A-Za-z0-9]{1,30};`
	i := start + 1
	if !is_ascii_alpha(s[i]) {
		return "", 0, false, false
	}
	name_start := i
	i += 1
	for i < n && is_ascii_alnum(s[i]) && (i - name_start) <= 31 {
		i += 1
	}
	if i >= n || s[i] != ';' {
		return "", 0, false, false
	}
	name := s[name_start:i]
	if val, found := lookup_html_entity(name); found {
		return val, (i + 1) - start, true, false
	}
	return "", 0, false, false
}

// =============================================================================
// Shared String Unescaper (Info Strings, Link Destinations, Link Titles)
// =============================================================================

// Unescape backslash-escaped ASCII punctuation, resolve HTML5 entities & numeric character refs,
// and replace NUL (0x00) with U+FFFD. Zero-copy when `s` contains no '\', '&', or '\x00'.
@(private, require_results)
unescape_and_resolve_entities :: proc(a: ^arena.Arena, s: string) -> (res: string, oom: bool) {
	if len(s) == 0 {
		return "", false
	}

	// Fast scan: check if any '\', '&', or '\x00' is present and compute exact safe upper bound.
	// - '\x00' expands 1 -> 3 bytes U+FFFD (+2)
	// - '&' expands at most +1 byte (HTML5 `&nGt;` / `&nLt;`: 5 -> 6 UTF-8 bytes)
	has_bs := false
	amp_count := 0
	nul_count := 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '\\' {
			has_bs = true
		} else if b == '&' {
			amp_count += 1
		} else if b == 0 {
			nul_count += 1
		}
	}
	if !has_bs && amp_count == 0 && nul_count == 0 {
		return s, false
	}

	buf, err := arena.alloc_slice(a, u8, len(s) + nul_count * 2 + amp_count)
	if err != nil {
		return "", true
	}

	w := 0
	i := 0
	n := len(s)
	for i < n {
		b := s[i]
		if b == '\\' && i + 1 < n && is_ascii_punctuation(s[i + 1]) {
			buf[w] = s[i + 1]
			w += 1
			i += 2
			continue
		}
		if b == '&' {
			// Check for numeric or named entity without extra arena allocation!
			if decoded_buf, dlen, consumed, ok := decode_entity_inline_buf(s, i); ok {
				copy(buf[w:], decoded_buf[:dlen])
				w += dlen
				i += consumed
				continue
			}
			buf[w] = '&'
			w += 1
			i += 1
			continue
		}
		if b == 0 {
			buf[w] = 0xEF
			buf[w + 1] = 0xBF
			buf[w + 2] = 0xBD
			w += 3
			i += 1
			continue
		}
		buf[w] = b
		w += 1
		i += 1
	}

	return string(buf[:w]), false
}

// Stack-only entity decoder (zero allocation) for use inside buffer builders.
@(private = "file", require_results)
decode_entity_inline_buf :: proc "contextless" (
	s: string,
	start: int,
) -> (
	out: [8]u8,
	out_len: int,
	consumed: int,
	ok: bool,
) {
	n := len(s)
	if start + 2 >= n || s[start] != '&' {
		return {}, 0, 0, false
	}
	if s[start + 1] == '#' {
		i := start + 2
		if i >= n {
			return {}, 0, 0, false
		}
		val: u32 = 0
		if s[i] == 'x' || s[i] == 'X' {
			i += 1
			dstart := i
			for i < n && is_ascii_hex(s[i]) && (i - dstart) < 6 {
				b := s[i]
				d: u32
				if b >= '0' && b <= '9' {
					d = u32(b - '0')
				} else if b >= 'a' && b <= 'f' {
					d = u32(b - 'a' + 10)
				} else {
					d = u32(b - 'A' + 10)
				}
				val = (val << 4) | d
				i += 1
			}
			if i == dstart || i >= n || s[i] != ';' {
				return {}, 0, 0, false
			}
		} else {
			dstart := i
			for i < n && is_ascii_digit(s[i]) && (i - dstart) < 7 {
				val = val * 10 + u32(s[i] - '0')
				i += 1
			}
			if i == dstart || i >= n || s[i] != ';' {
				return {}, 0, 0, false
			}
		}
		r: rune
		if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF) {
			r = 0xFFFD
		} else {
			r = rune(val)
		}
		enc, elen := utf8.encode_rune(r)
		copy(out[:elen], enc[:elen])
		return out, elen, (i + 1) - start, true
	}

	i := start + 1
	if !is_ascii_alpha(s[i]) {
		return {}, 0, 0, false
	}
	name_start := i
	i += 1
	for i < n && is_ascii_alnum(s[i]) && (i - name_start) <= 31 {
		i += 1
	}
	if i >= n || s[i] != ';' {
		return {}, 0, 0, false
	}
	if val, found := lookup_html_entity(s[name_start:i]); found {
		copy(out[:len(val)], val)
		return out, len(val), (i + 1) - start, true
	}
	return {}, 0, 0, false
}
