#+vet explicit-allocators
package mimir_md

import "mimir:arena"
import sp "mimir:span"

// Apply GFM §6.9 Extended Autolinks as a single-pass post-pass over materialized inline nodes.
// Descends into Emphasis, Strong, Strikethrough, and Image, but NEVER into Link,
// Code_Span, Autolink, or Html_Inline. Allocates an output slice lazily only when a match occurs.
@(private, require_results)
apply_gfm_autolinks :: proc(p: ^Parser, nodes: []Inline_Node, depth: u32 = 0) -> []Inline_Node {
	if p == nil || p.oom_hit || len(nodes) == 0 || depth >= MAX_HARD_DEPTH {
		return nodes
	}

	out: []Inline_Node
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

	for node, idx in nodes {
		if p.oom_hit {
			return nodes
		}

		switch n in node {
		case ^Emphasis:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
			if any_split {
				if !append_out(p, &out, &out_len, node) {
					return nodes
				}
			}
		case ^Strong:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
			if any_split {
				if !append_out(p, &out, &out_len, node) {
					return nodes
				}
			}
		case ^Strikethrough:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
			if any_split {
				if !append_out(p, &out, &out_len, node) {
					return nodes
				}
			}
		case ^Image:
			n.children = apply_gfm_autolinks(p, n.children, depth + 1)
			if any_split {
				if !append_out(p, &out, &out_len, node) {
					return nodes
				}
			}
		case ^Link, ^Code_Span, ^Autolink, ^Html_Inline, ^Soft_Break, ^Hard_Break, ^Footnote_Ref, ^Task_Marker:
			// Never autolink inside existing links, code spans, autolinks, or raw HTML.
			if any_split {
				if !append_out(p, &out, &out_len, node) {
					return nodes
				}
			}
		case ^Text:
			s := n.text
			slen := len(s)
			if slen < 5 {
				if any_split {
					if !append_out(p, &out, &out_len, node) {
						return nodes
					}
				}
				continue
			}

			// Single-pass fast pre-check (every GFM autolink requires '.') then SIMD trigger scan;
			// avoid allocating `out` until an actual match occurs.
			if simd_find_byte(s, 0, slen, '.') >= slen {
				if any_split {
					if !append_out(p, &out, &out_len, node) {
						return nodes
					}
				}
				continue
			}
			m_start, m_end, m_kind, m_ok := find_next_gfm_autolink(s, 0)
			if !m_ok {
				if any_split {
					if !append_out(p, &out, &out_len, node) {
						return nodes
					}
				}
				continue
			}

			if !any_split {
				out_cap := len(nodes) + 8
				nb, nerr := arena.alloc_slice(p.a, Inline_Node, out_cap)
				if nerr != nil {
					parser_emit_oom(p)
					return nodes
				}
				if idx > 0 {
					copy(nb[:idx], nodes[:idx])
				}
				out = nb
				out_len = idx
				any_split = true
			}

			seg_start := 0
			for !p.oom_hit {
				// Emit preceding plain text slice if non-empty.
				if m_start > seg_start {
					s0 := min(n.span.start + u32(seg_start), n.span.end)
					s1 := min(n.span.start + u32(m_start), n.span.end)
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

				a0 := min(n.span.start + u32(m_start), n.span.end)
				a1 := min(n.span.start + u32(m_end), n.span.end)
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
				if seg_start >= slen {
					break
				}
				m_start, m_end, m_kind, m_ok = find_next_gfm_autolink(s, seg_start)
				if !m_ok {
					break
				}
			}

			if p.oom_hit {
				return nodes
			}

			if seg_start < slen {
				t0 := min(n.span.start + u32(seg_start), n.span.end)
				t1 := min(n.span.start + u32(slen), n.span.end)
				tail_node, terr := arena.alloc_clone(p.a, Text{
					header = Node_Header{
						span = sp.from_bounds(t0, max(t1, t0)),
						id   = parser_next_id(p),
						kind = .Text,
					},
					text = s[seg_start:slen],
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
// Uses 16-byte SIMD scanning for trigger bytes ('.', ':', '@') and a high-water failed-domain
// end offset (`www_fail_dom_until`) to guarantee strict O(N) time even on `_www.` chains.
@(private, require_results)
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
	www_fail_dom_until := floor

	for i < n {
		pos := simd_find_autolink_trigger(s, i, n)
		if pos >= n {
			break
		}
		b := s[pos]

		// 1. Check `www.` triggered at '.'
		if b == '.' {
			if pos >= floor + 3 &&
			   pos + 1 < n &&
			   s[pos - 3] == 'w' &&
			   s[pos - 2] == 'w' &&
			   s[pos - 1] == 'w' {
				w_start := pos - 3
				dom_start := pos + 1
				if dom_start >= www_fail_dom_until &&
				   (w_start == floor || is_url_prefix_boundary(s[w_start - 1])) {
					mend, fail_until, mok := match_gfm_url(s, w_start, dom_start, require_dot_in_rest = true)
					if mok {
						return w_start, mend, .Www, true
					}
					if fail_until > www_fail_dom_until {
						www_fail_dom_until = fail_until
					}
				}
			}
			i = pos + 1
			continue
		}

		// 2. Check `http://` or `https://` triggered at ':'
		if b == ':' {
			if pos + 3 < n && s[pos + 1] == '/' && s[pos + 2] == '/' {
				u_start := -1
				if pos >= floor + 4 &&
				   s[pos - 4] == 'h' &&
				   s[pos - 3] == 't' &&
				   s[pos - 2] == 't' &&
				   s[pos - 1] == 'p' {
					u_start = pos - 4
				} else if pos >= floor + 5 &&
				   s[pos - 5] == 'h' &&
				   s[pos - 4] == 't' &&
				   s[pos - 3] == 't' &&
				   s[pos - 2] == 'p' &&
				   s[pos - 1] == 's' {
					u_start = pos - 5
				}
				if u_start >= 0 && (u_start == floor || is_url_prefix_boundary(s[u_start - 1])) {
					mend, fail_until, mok := match_gfm_url(s, u_start, pos + 3, require_dot_in_rest = true)
					if mok {
						return u_start, mend, .Url, true
					}
					if fail_until > www_fail_dom_until {
						www_fail_dom_until = fail_until
					}
				}
			}
			i = pos + 1
			continue
		}

		// 3. Check email `local@domain` triggered at '@'
		if b == '@' && pos > floor && pos + 3 <= n {
			if mstart, mend, mok := match_gfm_email(s, floor, pos); mok {
				return mstart, mend, .Email, true
			}
		}

		i = pos + 1
	}
	return 0, 0, .Www, false
}

// Match a GFM §6.9 URL starting at `start` with domain beginning at `dom_start`.
// On failure, returns `fail_dom_until` such that any later `www.` candidate whose
// `dom_start < fail_dom_until` is mathematically guaranteed to fail domain validation.
@(private = "file", require_results)
match_gfm_url :: proc "contextless" (
	s: string,
	start: int,
	dom_start: int,
	require_dot_in_rest: bool,
) -> (
	end: int,
	fail_dom_until: int,
	ok: bool,
) {
	n := len(s)
	if dom_start >= n {
		return 0, dom_start, false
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

	dom_ok, bad_dot_rel := validate_gfm_domain(s[dom_start:dom_trim], require_dot_in_rest)
	if !dom_ok {
		if bad_dot_rel >= 0 {
			// Any `www.` with dom_start <= dom_start + bad_dot_rel still hits this empty segment.
			return 0, dom_start + bad_dot_rel + 1, false
		}
		// Failed due to < 2 segments or '_' in last two segments: every `www.` suffix in [dom_start, d_end) fails.
		return 0, d_end, false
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
		return 0, dom_start, false
	}

	// Re-verify domain portion after trimming (in case trailing `_` / `.` trimmed into domain).
	final_dom_end := min(dom_trim, u_end)
	for final_dom_end > dom_start && s[final_dom_end - 1] == '.' {
		final_dom_end -= 1
	}
	if re_ok, _ := validate_gfm_domain(s[dom_start:final_dom_end], require_dot_in_rest); !re_ok {
		return 0, dom_start, false
	}

	return u_end, 0, true
}

// Validate a GFM §6.9 domain:
// - Non-empty dot-separated segments of [A-Za-z0-9_-] or non-ASCII UTF-8.
// - At least one '.' when require_dot is true.
// - No underscores ('_') in the last two segments.
// On failure due to leading '.' or '..', returns bad_dot_rel >= 0 (index of the offending '.');
// otherwise returns bad_dot_rel == -1.
@(private = "file", require_results)
validate_gfm_domain :: proc "contextless" (dom: string, require_dot: bool) -> (ok: bool, bad_dot_rel: int) {
	if len(dom) == 0 {
		return false, -1
	}
	if dom[0] == '.' {
		return false, 0
	}
	if dom[len(dom) - 1] == '.' {
		return false, len(dom) - 1
	}

	seg_count := 0
	prev_seg_has_us := false
	cur_seg_has_us := false
	cur_seg_len := 0

	for i in 0 ..< len(dom) {
		c := dom[i]
		if c == '.' {
			if cur_seg_len == 0 {
				return false, i // empty segment `..`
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
		return false, len(dom) - 1
	}
	seg_count += 1

	if require_dot && seg_count < 2 {
		return false, -1
	}
	if cur_seg_has_us || prev_seg_has_us {
		return false, -1
	}
	return true, -1
}

// GFM §6.9 trailing punctuation stripping (strict O(N)):
// 1. Trailing `?`, `!`, `.`, `,`, `:`, `*`, `_`, `~`
// 2. Unmatched trailing `)` (counts parens lazily at most once and decrements `closes` per stripped `)`)
// 3. Trailing entity reference `&[A-Za-z0-9]+;` (or numeric `&#...;`)
@(private = "file", require_results)
trim_gfm_url_trailing :: proc "contextless" (s: string, start: int, end_in: int) -> int {
	end := end_in
	parens_counted := false
	opens := 0
	closes := 0

	for end > start {
		last := s[end - 1]
		switch last {
		case '?', '!', '.', ',', ':', '*', '_', '~':
			end -= 1
			continue
		case ')':
			if !parens_counted {
				for k := start; k < end; k += 1 {
					if s[k] == '(' {
						opens += 1
					} else if s[k] == ')' {
						closes += 1
					}
				}
				parens_counted = true
			}
			if closes > opens {
				closes -= 1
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
	if dom_ok, _ := validate_gfm_domain(dom, require_dot = true); !dom_ok {
		return 0, 0, false
	}

	// Ensure no trailing `-` or `_` immediately before any '.' in email domain either?
	// GFM §6.9 allows `-` inside segments; `validate_gfm_domain` already forbids `..`, leading/trailing `.`, and `_` in last two segments.
	return lstart, dend, true
}
