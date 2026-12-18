#+vet explicit-allocators
package mimir_md

import "mimir:arena"

// Attempt to parse a leading YAML (`---`) or TOML (`+++`) frontmatter block at document start.
// Only matches at column 0 of line 1 (after optional UTF-8 BOM).
// Returns (fm, next_pos_after_closing_line, true) on valid closed frontmatter.
// On unclosed frontmatter, emits DIAG_M_MD_UNCLOSED_FRONTMATTER and returns (nil, start_pos, false)
// so the caller falls back to standard CommonMark block parsing.
@(private, require_results)
try_parse_frontmatter :: proc(
	p: ^Parser,
	start_pos: int,
) -> (
	fm: ^Frontmatter,
	next_pos: int,
	ok: bool,
) {
	if p == nil || p.oom_hit || !(.Frontmatter in p.opts.dialects) {
		return nil, start_pos, false
	}

	src := p.src
	n := len(src)
	if start_pos + 3 > n {
		return nil, start_pos, false
	}

	// Opening delimiter MUST start at column 0 (no leading whitespace).
	format: Frontmatter_Format
	delim: string
	if src[start_pos] == '-' && src[start_pos + 1] == '-' && src[start_pos + 2] == '-' {
		format = .YAML
		delim = "---"
	} else if src[start_pos] == '+' && src[start_pos + 1] == '+' && src[start_pos + 2] == '+' {
		format = .TOML
		delim = "+++"
	} else {
		return nil, start_pos, false
	}

	// Verify only optional spaces/tabs follow opening delimiter before line ending.
	open_line_end := simd_find_line_end(src, start_pos)
	for i := start_pos + 3; i < open_line_end; i += 1 {
		if src[i] != ' ' && src[i] != '\t' {
			return nil, start_pos, false
		}
	}

	// Opening delimiter MUST be followed by a line ending (otherwise EOF -> HR / text).
	if open_line_end >= n {
		return nil, start_pos, false
	}
	body_start := advance_eol(src, open_line_end)

	// Scan forward for matching closing delimiter line.
	pos := body_start
	first_body_line := true
	found_close := false
	close_line_start := body_start
	close_next_start := body_start

	for pos < n {
		line_end := simd_find_line_end(src, pos)
		line_next := advance_eol(src, line_end)
		line := src[pos:line_end]

		is_close := is_frontmatter_close_line(line, format)
		if first_body_line {
			first_body_line = false
			if format == .YAML {
				// Per pulldown-cmark / CommonMark disambiguation:
				// `---\n---\n` and `---\n\n...` are thematic breaks, not YAML frontmatter.
				if is_close || is_spaces_tabs_only(line) {
					return nil, start_pos, false
				}
			}
		}

		if is_close {
			found_close = true
			close_line_start = pos
			close_next_start = line_next
			break
		}

		pos = line_next
	}

	if !found_close {
		// Unclosed frontmatter: emit warning diagnostic and fall back to standard block parsing.
		// If YAML ended immediately after opening line (`---\n` at EOF), treat as plain HR without diag.
		if format == .TOML || body_start < n {
			parser_emit_diag(
				p,
				DIAG_M_MD_UNCLOSED_FRONTMATTER,
				parser_span(p, u32(start_pos), u32(open_line_end)),
				.Warning,
				"md.unclosed_frontmatter",
				"frontmatter block is missing its closing delimiter",
			)
		}
		return nil, start_pos, false
	}

	raw := src[body_start:close_line_start]
	if simd_find_byte(raw, 0, len(raw), 0) < len(raw) {
		rep, rep_ok := replace_nul_bytes(p.a, raw)
		if !rep_ok {
			parser_emit_oom(p)
			return nil, start_pos, false
		}
		raw = rep
	}

	entries: []Frontmatter_Entry
	if format == .YAML {
		entries = parse_yaml_kv_frontmatter(p, body_start, close_line_start)
		if p.oom_hit {
			return nil, start_pos, false
		}
	}

	node, err := arena.alloc_clone(p.a, Frontmatter{
		header = Node_Header{
			span = parser_span(p, u32(start_pos), u32(close_next_start)),
			id   = parser_next_id(p),
			kind = .Frontmatter,
			meta = u16(format),
		},
		body_span = parser_span(p, u32(body_start), u32(close_line_start)),
		raw       = raw,
		delimiter = delim,
		entries   = entries,
		format    = format,
		unclosed  = false,
	})
	if err != nil {
		parser_emit_oom(p)
		return nil, start_pos, false
	}

	return node, close_next_start, true
}

@(private = "file", require_results)
advance_eol :: #force_inline proc "contextless" (src: string, line_end: int) -> int {
	n := len(src)
	if line_end >= n {
		return n
	}
	if src[line_end] == '\r' {
		if line_end + 1 < n && src[line_end + 1] == '\n' {
			return line_end + 2
		}
		return line_end + 1
	}
	if src[line_end] == '\n' {
		return line_end + 1
	}
	return line_end
}

@(private = "file", require_results)
is_spaces_tabs_only :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
is_frontmatter_close_line :: proc "contextless" (line: string, format: Frontmatter_Format) -> bool {
	if len(line) < 3 {
		return false
	}
	switch format {
	case .YAML:
		is_dashes := line[0] == '-' && line[1] == '-' && line[2] == '-'
		is_dots := line[0] == '.' && line[1] == '.' && line[2] == '.'
		if !is_dashes && !is_dots {
			return false
		}
	case .TOML:
		if !(line[0] == '+' && line[1] == '+' && line[2] == '+') {
			return false
		}
	}
	for i := 3; i < len(line); i += 1 {
		if line[i] != ' ' && line[i] != '\t' {
			return false
		}
	}
	return true
}

// =============================================================================
// Lightweight Flat Key-Value YAML Frontmatter Parser
// =============================================================================

@(private = "file", require_results)
parse_yaml_kv_frontmatter :: proc(
	p: ^Parser,
	body_start: int,
	body_end: int,
) -> []Frontmatter_Entry {
	src := p.src
	if body_start >= body_end {
		return nil
	}

	// Count upper bound on candidate KV lines so we perform at most one arena slice allocation.
	max_entries := 0
	pos := body_start
	for pos < body_end {
		line_end := min(simd_find_line_end(src, pos), body_end)
		line_next := min(advance_eol(src, line_end), body_end)
		if pos < line_end && src[pos] != ' ' && src[pos] != '\t' && src[pos] != '#' && src[pos] != '-' {
			max_entries += 1
		}
		if line_next <= pos {
			break
		}
		pos = line_next
	}
	if max_entries == 0 {
		return nil
	}

	entries, err := arena.alloc_slice(p.a, Frontmatter_Entry, max_entries)
	if err != nil {
		parser_emit_oom(p)
		return nil
	}

	count := 0
	pos = body_start
	for pos < body_end && !p.oom_hit {
		line_end := min(simd_find_line_end(src, pos), body_end)
		line_next := min(advance_eol(src, line_end), body_end)
		if line_next <= pos {
			break
		}

		// Skip blank lines and comment lines.
		first_non_ws := simd_skip_spaces_tabs(src, pos, line_end)
		if first_non_ws >= line_end || src[first_non_ws] == '#' {
			pos = line_next
			continue
		}

		// Skip indented continuation/nested lines and top-level YAML sequence items (`- ...`).
		if first_non_ws > pos {
			pos = line_next
			continue
		}
		if src[pos] == '-' && (pos + 1 >= line_end || src[pos + 1] == ' ' || src[pos + 1] == '\t') {
			pos = line_next
			continue
		}

		// Find key:value separator ':'.
		colon := simd_find_byte(src, pos, line_end, ':')
		if colon >= line_end {
			parser_emit_diag(
				p,
				DIAG_M_MD_INVALID_FRONTMATTER,
				parser_span(p, u32(pos), u32(line_end)),
				.Warning,
				"md.invalid_frontmatter",
				"expected 'key: value' entry in YAML frontmatter",
			)
			pos = line_next
			continue
		}

		// Trim trailing spaces/tabs from key.
		key_start := pos
		key_end := colon
		for key_end > key_start && (src[key_end - 1] == ' ' || src[key_end - 1] == '\t') {
			key_end -= 1
		}
		if key_end <= key_start {
			parser_emit_diag(
				p,
				DIAG_M_MD_INVALID_FRONTMATTER,
				parser_span(p, u32(pos), u32(line_end)),
				.Warning,
				"md.invalid_frontmatter",
				"empty key before ':' in YAML frontmatter",
			)
			pos = line_next
			continue
		}

		// Parse value after ':'.
		val_pos := simd_skip_spaces_tabs(src, colon + 1, line_end)
		val_str, val_start, val_end, val_ok := parse_yaml_scalar_value(p, src, val_pos, line_end)
		if p.oom_hit {
			return nil
		}
		if !val_ok {
			parser_emit_diag(
				p,
				DIAG_M_MD_INVALID_FRONTMATTER,
				parser_span(p, u32(pos), u32(line_end)),
				.Warning,
				"md.invalid_frontmatter",
				"malformed quoted value in YAML frontmatter",
			)
			pos = line_next
			continue
		}

		entries[count] = Frontmatter_Entry{
			key        = src[key_start:key_end],
			key_span   = parser_span(p, u32(key_start), u32(key_end)),
			value      = val_str,
			value_span = parser_span(p, u32(val_start), u32(val_end)),
			span       = parser_span(p, u32(pos), u32(line_end)),
		}
		count += 1
		pos = line_next
	}

	return entries[:count]
}

@(private = "file", require_results)
parse_yaml_scalar_value :: proc(
	p: ^Parser,
	src: string,
	start: int,
	line_end: int,
) -> (
	val: string,
	val_start: int,
	val_end: int,
	ok: bool,
) {
	if start >= line_end || src[start] == '#' {
		return "", start, start, true
	}

	q := src[start]
	if q == '"' {
		// Double-quoted YAML string with escape handling and optional trailing `# comment`.
		i := start + 1
		has_escape := false
		close_pos := -1
		for i < line_end {
			c := src[i]
			if c == '\\' && i + 1 < line_end {
				has_escape = true
				i += 2
				continue
			}
			if c == '"' {
				close_pos = i
				break
			}
			i += 1
		}
		if close_pos < 0 {
			return "", start, line_end, false
		}
		// Only spaces/tabs and optional `# comment` may follow closing quote.
		after := simd_skip_spaces_tabs(src, close_pos + 1, line_end)
		if after < line_end && src[after] != '#' {
			return "", start, line_end, false
		}
		inner_start := start + 1
		inner_end := close_pos
		if !has_escape {
			return src[inner_start:inner_end], inner_start, inner_end, true
		}
		unesc, uok := unescape_yaml_double_quoted(p.a, src[inner_start:inner_end])
		if !uok {
			parser_emit_oom(p)
			return "", inner_start, inner_end, false
		}
		return unesc, inner_start, inner_end, true
	}

	if q == '\'' {
		// Single-quoted YAML string (`''` escapes a literal `'`) + optional trailing `# comment`.
		i := start + 1
		has_escaped_quote := false
		close_pos := -1
		for i < line_end {
			if src[i] == '\'' {
				if i + 1 < line_end && src[i + 1] == '\'' {
					has_escaped_quote = true
					i += 2
					continue
				}
				close_pos = i
				break
			}
			i += 1
		}
		if close_pos < 0 {
			return "", start, line_end, false
		}
		after := simd_skip_spaces_tabs(src, close_pos + 1, line_end)
		if after < line_end && src[after] != '#' {
			return "", start, line_end, false
		}
		inner_start := start + 1
		inner_end := close_pos
		if !has_escaped_quote {
			return src[inner_start:inner_end], inner_start, inner_end, true
		}
		unesc, uok := unescape_yaml_single_quoted(p.a, src[inner_start:inner_end])
		if !uok {
			parser_emit_oom(p)
			return "", inner_start, inner_end, false
		}
		return unesc, inner_start, inner_end, true
	}

	// Unquoted scalar: strip trailing inline `# comment` only when preceded by space/tab.
	end := line_end
	for i := start; i < line_end; i += 1 {
		if src[i] == '#' && i > start && (src[i - 1] == ' ' || src[i - 1] == '\t') {
			end = i
			break
		}
	}
	for end > start && (src[end - 1] == ' ' || src[end - 1] == '\t') {
		end -= 1
	}
	return src[start:end], start, end, true
}

@(private = "file", require_results)
unescape_yaml_double_quoted :: proc(a: ^arena.Arena, raw: string) -> (string, bool) {
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return "", false
	}
	w := 0
	i := 0
	n := len(raw)
	for i < n {
		if raw[i] == '\\' && i + 1 < n {
			next_b := raw[i + 1]
			switch next_b {
			case '"', '\\', '/':
				buf[w] = next_b
			case 'n':
				buf[w] = '\n'
			case 'r':
				buf[w] = '\r'
			case 't':
				buf[w] = '\t'
			case:
				buf[w] = next_b
			}
			w += 1
			i += 2
			continue
		}
		buf[w] = raw[i]
		w += 1
		i += 1
	}
	return string(buf[:w]), true
}

@(private = "file", require_results)
unescape_yaml_single_quoted :: proc(a: ^arena.Arena, raw: string) -> (string, bool) {
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return "", false
	}
	w := 0
	i := 0
	n := len(raw)
	for i < n {
		if raw[i] == '\'' && i + 1 < n && raw[i + 1] == '\'' {
			buf[w] = '\''
			w += 1
			i += 2
			continue
		}
		buf[w] = raw[i]
		w += 1
		i += 1
	}
	return string(buf[:w]), true
}
