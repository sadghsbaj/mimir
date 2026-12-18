#+vet explicit-allocators
package mimir_md

import "mimir:arena"
import sp "mimir:span"

// Apply GFM §6.9 Extended Autolinks as a post-pass over materialized inline nodes.
// Descends into Emphasis, Strong, Strikethrough, and Image, but NEVER into Link,
// Code_Span, Autolink, or Html_Inline.
@(private, require_results)
apply_gfm_autolinks :: proc(p: ^Parser, nodes: []Inline_Node, depth: u32 = 0) -> []Inline_Node {
	if p == nil || p.oom_hit || len(nodes) == 0 || depth >= MAX_HARD_DEPTH {
		return nodes
	}

	// Fast check: see if any Text node contains '.' (every GFM extended autolink requires '.'),
	// or if any container node needs recursion.
	needs_rebuild := false
	for node in nodes {
		if p.oom_hit {
			return nodes
		}
		switch n in node {
		case ^Text:
			if text_has_autolink_candidate(n.text) {
				needs_rebuild = true
			}
		case ^Emphasis:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
		case ^Strong:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
		case ^Strikethrough:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
		case ^Image:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
		case ^Link, ^Code_Span, ^Autolink, ^Html_Inline, ^Soft_Break, ^Hard_Break, ^Footnote_Ref, ^Task_Marker:
			// Never autolink inside existing links, code spans, autolinks, or raw HTML.
		}
	}

	if !needs_rebuild || p.oom_hit {
		return nodes
	}

	// Expand Text nodes that actually contain one or more valid GFM extended autolinks.
	// Use a small arena-backed growing slice only when at least one split occurs.
	out_cap := len(nodes) + 8
	out, err := arena.alloc_slice(p.a, Inline_Node, out_cap)
	if err != nil {
		parser_emit_oom(p)
		return nodes
	}
	out_len := 0
	any_split := false

	append_out :: proc(p: ^Parser, out: ^[]Inline_Node, out_len: ^int, node: Inline_Node) -> bool {
		if out_len^ >= len(out^) {
			new_cap := max(len(out^) * 2, 16)
			nb, nerr := arena.alloc_slice(p.a, Inline_Node, new_cap)
			if nerr != nil {
				parser_emit_oom(p)
				return false
			}
			copy(nb, out^[:out_len^])
			out^ = nb
		}
		out^[out_len^] = node
		out_len^ += 1
		return true
	}

	for node in nodes {
		if p.oom_hit {
			return nodes
		}
		txt, is_txt := node.(^Text)
		if !is_txt || !text_has_autolink_candidate(txt.text) {
			if !append_out(p, &out, &out_len, node) {
				return nodes
			}
			continue
		}

		// Scan txt.text for extended autolinks.
		s := txt.text
		n := len(s)
		pos := 0
		seg_start := 0
		local_split := false

		for pos < n && !p.oom_hit {
			m_start, m_end, m_kind, m_ok := find_next_gfm_autolink(s, pos)
			if !m_ok {
				break
			}
			local_split = true
			any_split = true

			// Emit preceding plain text slice if non-empty.
			if m_start > seg_start {
				s0 := min(txt.span.start + u32(seg_start), txt.span.end)
				s1 := min(txt.span.start + u32(m_start), txt.span.end)
				pre_node, perr := arena.alloc_clone(p.a, Text{
					header = Node_Header{
						span = sp.from_bounds(s0, max(s1, s0)),
						id   = parser_next_id(p),
						kind = .Text,
					},
					text = s[seg_start:m_start],
				})
				if perr != nil {
					parser_emit_oom(p)
					return nodes
				}
				if !append_out(p, &out, &out_len, pre_node) {
					return nodes
				}
			}

			// Emit Autolink node.
			raw_match := s[m_start:m_end]
			dest: string
			is_email := false
			switch m_kind {
			case .Www:
				d, derr := arena.alloc_concat(p.a, "http://", raw_match)
				if derr != nil {
					parser_emit_oom(p)
					return nodes
				}
				dest = d
			case .Url:
				dest = raw_match
			case .Email:
				d, derr := arena.alloc_concat(p.a, "mailto:", raw_match)
				if derr != nil {
					parser_emit_oom(p)
					return nodes
				}
				dest = d
				is_email = true
			}

			a0 := min(txt.span.start + u32(m_start), txt.span.end)
			a1 := min(txt.span.start + u32(m_end), txt.span.end)
			al_node, aerr := arena.alloc_clone(p.a, Autolink{
				header = Node_Header{
					span = sp.from_bounds(a0, max(a1, a0)),
					id   = parser_next_id(p),
					kind = .Autolink,
				},
				dest     = dest,
				label    = raw_match,
				is_email = is_email,
			})
			if aerr != nil {
				parser_emit_oom(p)
				return nodes
			}
			if !append_out(p, &out, &out_len, al_node) {
				return nodes
			}

			seg_start = m_end
			pos = m_end
		}

		if !local_split {
			if !append_out(p, &out, &out_len, node) {
				return nodes
			}
		} else if seg_start < n {
			t0 := min(txt.span.start + u32(seg_start), txt.span.end)
			t1 := min(txt.span.start + u32(n), txt.span.end)
			tail_node, terr := arena.alloc_clone(p.a, Text{
				header = Node_Header{
					span = sp.from_bounds(t0, max(t1, t0)),
					id   = parser_next_id(p),
					kind = .Text,
				},
				text = s[seg_start:n],
			})
			if terr != nil {
				parser_emit_oom(p)
				return nodes
			}
			if !append_out(p, &out, &out_len, tail_node) {
				return nodes
			}
		}
	}

	if !any_split {
		return nodes
	}
	return out[:out_len]
}

@(private = "file")
Gfm_Autolink_Kind :: enum u8 {
	Www   = 0,
	Url   = 1,
	Email = 2,
}

// Fast SIMD pre-check: every valid GFM extended autolink contains at least one '.'.
@(private = "file", require_results)
text_has_autolink_candidate :: #force_inline proc "contextless" (s: string) -> bool {
	if len(s) < 5 {
		return false
	}
	return simd_find_byte(s, 0, len(s), '.') < len(s)
}

@(private = "file", require_results)
is_url_prefix_boundary :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '(' || b == '*' || b == '_' || b == '~'
}

@(private = "file", require_results)
is_email_local_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return is_ascii_alnum(b) || b == '.' || b == '-' || b == '_' || b == '+'
}

@(private = "file", require_results)
is_domain_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return is_ascii_alnum(b) || b == '-' || b == '_' || b == '.' || b >= 0x80
}

// Find the earliest valid GFM extended autolink starting at or after `floor` in `s`.
@(private = "file", require_results)
find_next_gfm_autolink :: proc "contextless" (
	s: string,
	floor: int,
) -> (
	start: int,
	end: int,
	kind: Gfm_Autolink_Kind,
	ok: bool,
) {
	n := len(s)
	i := floor
	for i < n {
		b := s[i]

		// 1. Check `www.`
		if b == 'w' && i + 4 < n && s[i + 1] == 'w' && s[i + 2] == 'w' && s[i + 3] == '.' {
			if i == floor || is_url_prefix_boundary(s[i - 1]) {
				if mend, mok := match_gfm_url(s, i, i + 4, require_dot_in_rest = true); mok {
					return i, mend, .Www, true
				}
			}
			i += 1
			continue
		}

		// 2. Check `http://` or `https://`
		if b == 'h' && i + 8 < n && s[i + 1] == 't' && s[i + 2] == 't' && s[i + 3] == 'p' {
			prefix_len := 0
			if s[i + 4] == ':' && s[i + 5] == '/' && s[i + 6] == '/' {
				prefix_len = 7
			} else if i + 9 < n && s[i + 4] == 's' && s[i + 5] == ':' && s[i + 6] == '/' && s[i + 7] == '/' {
				prefix_len = 8
			}
			if prefix_len > 0 && (i == floor || is_url_prefix_boundary(s[i - 1])) {
				if mend, mok := match_gfm_url(s, i, i + prefix_len, require_dot_in_rest = true); mok {
					return i, mend, .Url, true
				}
			}
			i += 1
			continue
		}

		// 3. Check email `local@domain`
		if b == '@' && i > floor && i + 3 <= n {
			if mstart, mend, mok := match_gfm_email(s, floor, i); mok {
				return mstart, mend, .Email, true
			}
		}

		i += 1
	}
	return 0, 0, .Www, false
}

// Match a GFM §6.9 URL starting at `start` with domain beginning at `dom_start`.
@(private = "file", require_results)
match_gfm_url :: proc "contextless" (
	s: string,
	start: int,
	dom_start: int,
	require_dot_in_rest: bool,
) -> (
	end: int,
	ok: bool,
) {
	n := len(s)
	if dom_start >= n {
		return 0, false
	}

	// Scan domain characters.
	d_end := dom_start
	for d_end < n && is_domain_char(s[d_end]) {
		d_end += 1
	}

	// Trim trailing '.' from domain candidate (sentence period).
	dom_trim := d_end
	for dom_trim > dom_start && s[dom_trim - 1] == '.' {
		dom_trim -= 1
	}

	if !is_valid_gfm_domain(s[dom_start:dom_trim], require_dot_in_rest) {
		return 0, false
	}

	// Consume path/query/fragment: any non-whitespace, non-'<', non-DEL characters.
	u_end := d_end
	for u_end < n {
		c := s[u_end]
		if c <= 0x20 || c == '<' || c == 0x7F {
			break
		}
		u_end += 1
	}

	// Apply GFM §6.9 trailing punctuation, unmatched ')' and trailing `&entity;` trimming!
	u_end = trim_gfm_url_trailing(s, start, u_end)
	if u_end <= dom_start {
		return 0, false
	}

	// Re-verify domain portion after trimming (in case trailing `_` / `.` trimmed into domain).
	final_dom_end := min(dom_trim, u_end)
	for final_dom_end > dom_start && s[final_dom_end - 1] == '.' {
		final_dom_end -= 1
	}
	if !is_valid_gfm_domain(s[dom_start:final_dom_end], require_dot_in_rest) {
		return 0, false
	}

	return u_end, true
}

// Validate a GFM §6.9 domain:
// - Non-empty dot-separated segments of [A-Za-z0-9_-] or non-ASCII UTF-8.
// - At least one '.' when require_dot is true.
// - No underscores ('_') in the last two segments.
@(private = "file", require_results)
is_valid_gfm_domain :: proc "contextless" (dom: string, require_dot: bool) -> bool {
	if len(dom) == 0 || dom[0] == '.' || dom[len(dom) - 1] == '.' {
		return false
	}

	seg_count := 0
	prev_seg_has_us := false
	cur_seg_has_us := false
	cur_seg_len := 0

	for i in 0 ..< len(dom) {
		c := dom[i]
		if c == '.' {
			if cur_seg_len == 0 {
				return false // empty segment `..`
			}
			seg_count += 1
			prev_seg_has_us = cur_seg_has_us
			cur_seg_has_us = false
			cur_seg_len = 0
		} else {
			if c == '_' {
				cur_seg_has_us = true
			}
			cur_seg_len += 1
		}
	}
	if cur_seg_len == 0 {
		return false
	}
	seg_count += 1

	if require_dot && seg_count < 2 {
		return false
	}
	if cur_seg_has_us || prev_seg_has_us {
		return false
	}
	return true
}

// GFM §6.9 trailing punctuation stripping:
// 1. Trailing `?`, `!`, `.`, `,`, `:`, `*`, `_`, `~`
// 2. Unmatched trailing `)`
// 3. Trailing entity reference `&[A-Za-z0-9]+;` (or numeric `&#...;`)
@(private = "file", require_results)
trim_gfm_url_trailing :: proc "contextless" (s: string, start: int, end_in: int) -> int {
	end := end_in
	for end > start {
		last := s[end - 1]
		switch last {
		case '?', '!', '.', ',', ':', '*', '_', '~':
			end -= 1
			continue
		case ')':
			opens := 0
			closes := 0
			for k := start; k < end; k += 1 {
				if s[k] == '(' {
					opens += 1
				} else if s[k] == ')' {
					closes += 1
				}
			}
			if closes > opens {
				end -= 1
				continue
			}
		case ';':
			// Check for trailing `&[A-Za-z0-9]+;` or `&#[0-9]+;` / `&#[xX][0-9A-Fa-f]+;`.
			j := end - 2
			for j >= start && is_ascii_alnum(s[j]) {
				j -= 1
			}
			if j >= start && s[j] == '#' && j > start && s[j - 1] == '&' && (end - 2) > j {
				end = j - 1
				continue
			}
			if j >= start && s[j] == '&' && (end - 2) > j {
				end = j
				continue
			}
		}
		break
	}
	return end
}

// Match a GFM §6.9 email autolink centered at `s[at_pos] == '@'`.
@(private = "file", require_results)
match_gfm_email :: proc "contextless" (
	s: string,
	floor: int,
	at_pos: int,
) -> (
	start: int,
	end: int,
	ok: bool,
) {
	n := len(s)

	// Scan backwards over local-part characters `[A-Za-z0-9._+-]`.
	lstart := at_pos
	for lstart > floor && is_email_local_char(s[lstart - 1]) {
		lstart -= 1
	}
	if lstart == at_pos {
		return 0, 0, false
	}
	// Do not trigger inside URL credentials (`http://user@host`) or after `@`.
	if lstart > floor && (s[lstart - 1] == '/' || s[lstart - 1] == '@') {
		return 0, 0, false
	}

	// Scan forwards over domain characters `[A-Za-z0-9._-]`.
	dstart := at_pos + 1
	dend := dstart
	for dend < n && (is_ascii_alnum(s[dend]) || s[dend] == '.' || s[dend] == '-' || s[dend] == '_') {
		dend += 1
	}

	// Strip trailing periods (sentence-ending punctuation).
	for dend > dstart && s[dend - 1] == '.' {
		dend -= 1
	}
	if dend <= dstart {
		return 0, 0, false
	}

	// Per GFM §6.9: `-` and `_` may not be the last character of an email autolink;
	// if present at the end, the entire candidate fails to match!
	if s[dend - 1] == '-' || s[dend - 1] == '_' {
		return 0, 0, false
	}

	dom := s[dstart:dend]
	if !is_valid_gfm_domain(dom, require_dot = true) {
		return 0, 0, false
	}

	// Ensure no trailing `-` or `_` immediately before any '.' in email domain either?
	// GFM §6.9 allows `-` inside segments; `is_valid_gfm_domain` already forbids `..`, leading/trailing `.`, and `_` in last two segments.
	return lstart, dend, true
}
