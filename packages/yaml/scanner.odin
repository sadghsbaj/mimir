#+vet explicit-allocators
package mimir_yaml

import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

@(private)
TOKEN_QUEUE_STACK_CAP :: 512

@(private)
INDENT_STACK_CAP :: int(MAX_ALLOWED_DEPTH) + 32

@(private)
Token_Kind :: enum u8 {
	None = 0,
	Stream_Start,
	Stream_End,
	Version_Directive,
	Tag_Directive,
	Reserved_Directive,
	Document_Start,
	Document_End,
	Block_Seq_Start,
	Block_Map_Start,
	Block_End,
	Flow_Seq_Start,
	Flow_Seq_End,
	Flow_Map_Start,
	Flow_Map_End,
	Block_Entry,
	Flow_Entry,
	Key,
	Value,
	Alias,
	Anchor,
	Tag,
	Scalar,
}

@(private)
Token_Flag :: enum u8 {
	Escaped      = 0, // Scalar was decoded into arena rather than zero-copy sliced.
	Explicit_Key = 1, // Key token came from explicit `?` rather than synthetic simple key.
	Verbatim_Tag = 2, // Tag token was written in verbatim `!<...>` form.
	Flow_Context = 3, // Token occurred inside flow_level > 0.
}

@(private)
Token_Flags :: bit_set[Token_Flag; u8]

@(private)
Token :: struct {
	span:       sp.Span,
	text:       string, // Scalar text, anchor/alias name, tag suffix (or full verbatim URI), directive name/version.
	extra:      string, // Tag handle (e.g. "!", "!!", "!e!"), raw tag source, or %TAG prefix.
	extra2:     string, // Raw tag token for Node_Props.tag_raw.
	start_line: u32,
	end_line:   u32,
	start_col:  i32,
	kind:       Token_Kind,
	style:      Scalar_Style,
	flags:      Token_Flags,
}

@(private)
Simple_Key :: struct {
	possible:     bool,
	required:     bool,
	token_number: u32,
	offset:       u32,
	line:         u32,
	col:          i32,
}

@(private)
Scanner :: struct {
	a:                        ^arena.Arena,
	bag:                      ^diag.Diag_Bag,
	src:                      string,
	bytes:                    []u8,
	source_id:                sp.Source_Id,
	base_offset:              u32,

	pos:                      u32,
	line:                     u32,
	col:                      i32,

	// Circular token queue (stack-backed up to TOKEN_QUEUE_STACK_CAP, spills to arena if needed).
	tokens:                   []Token,
	queue_head:               u32,
	queue_len:                u32,
	tokens_parsed:            u32,

	// Indentation stack (stack-backed).
	indent:                   i32,
	indents:                  []i32,
	indent_len:               u32,

	// Flow & simple-key state (stack-backed).
	flow_level:                i32,
	flow_min_indent:           i32,
	flow_is_map:               []bool,
	simple_keys:               []Simple_Key,
	simple_keys_len:           u32,
	simple_key_allowed:        bool,
	adjacent_value_allowed_at: u32,
	has_adjacent_value_at:     bool,
	json_key_just_ended:       bool,

	// Tab-after-indicator guard (YAML 1.2.2 Y79Y/004..009).
	seen_tab_after_indicator: bool,
	tab_after_indicator_line: u32,
	// Whether the current position is immediately after whitespace or at start of line.
	saw_ws_before_token:      bool,
	// Track whether we're inside a document (after `---` or content, cleared at `...`) for BOM checks.
	in_document:              bool,

	stream_start_produced:    bool,
	stream_end_produced:      bool,

	// Optional retained comments side-table.
	retain_comments:          bool,
	comments:                 []Comment,
	comments_len:             u32,

	// Error and limit tracking.
	max_depth:                u32,
	max_errors:               u32,
	error_count:              u32,
	has_errors:               bool,
	oom_hit:                  bool,
	stopped:                  bool,
}

@(private)
scanner_init :: proc(
	s: ^Scanner,
	a: ^arena.Arena,
	src: string,
	source_id: sp.Source_Id,
	base_offset: u32,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
	token_buf: []Token,
	indent_buf: []i32,
	simple_key_buf: []Simple_Key,
	flow_map_buf: []bool,
) {
	s^ = {}
	s.a = a
	s.bag = bag
	s.src = src
	s.bytes = transmute([]u8)src
	s.source_id = source_id
	s.base_offset = base_offset

	s.tokens = token_buf
	s.indent = -1
	s.indents = indent_buf
	s.flow_is_map = flow_map_buf
	s.simple_keys = simple_key_buf
	s.simple_keys_len = 1
	s.simple_keys[0] = {}
	s.simple_key_allowed = true
	s.saw_ws_before_token = true

	s.retain_comments = opts.retain_comments
	req_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	s.max_depth = min(req_depth, MAX_ALLOWED_DEPTH)
	s.max_errors = opts.max_errors if opts.max_errors > 0 else DEFAULT_MAX_ERRORS
}

@(private, require_results)
scanner_span :: #force_inline proc "contextless" (s: ^Scanner, start: u32, end: u32) -> sp.Span {
	return sp.from_bounds(s.base_offset + start, s.base_offset + end)
}

@(private)
scanner_emit_oom :: proc(s: ^Scanner) {
	if s.oom_hit {
		return
	}
	s.oom_hit = true
	s.has_errors = true
	s.stopped = true
	if s.bag != nil {
		pos := min(s.pos, u32(len(s.bytes)))
		diag.bag_push(s.bag, diag.Diagnostic{
			span      = scanner_span(s, pos, pos),
			source_id = s.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "yaml.oom",
			hint      = "arena exhausted during YAML parsing",
		})
	}
}

@(private)
scanner_emit_error :: proc(
	s: ^Scanner,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
) {
	s.has_errors = true
	if s.oom_hit || s.stopped {
		return
	}
	if s.error_count >= s.max_errors {
		s.stopped = true
		if s.bag != nil {
			diag.bag_push(s.bag, diag.Diagnostic{
				span      = span,
				source_id = s.source_id,
				code      = DIAG_M_YAML_ERROR_LIMIT,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "yaml.error_limit",
				hint      = "maximum YAML diagnostic limit reached",
			})
		}
		return
	}
	s.error_count += 1
	if s.bag != nil {
		diag.bag_push(s.bag, diag.Diagnostic{
			span      = span,
			source_id = s.source_id,
			code      = code,
			severity  = .Error,
			tag       = tag,
			expected  = expected,
			found     = found,
			hint      = hint,
		})
	}
}

@(private)
scanner_record_comment :: proc(s: ^Scanner, start: u32, end: u32) {
	if !s.retain_comments || s.oom_hit || s.a == nil {
		return
	}
	if int(s.comments_len) >= len(s.comments) {
		new_cap := max(len(s.comments) * 2, 16)
		dst, err := arena.alloc_slice(s.a, Comment, new_cap)
		if err != nil {
			scanner_emit_oom(s)
			return
		}
		if s.comments_len > 0 {
			copy(dst[:s.comments_len], s.comments[:s.comments_len])
		}
		s.comments = dst
	}
	content_start := start + 1 if start < end else start
	s.comments[s.comments_len] = Comment{
		span         = scanner_span(s, start, end),
		content_span = scanner_span(s, content_start, end),
	}
	s.comments_len += 1
}

// =============================================================================
// Low-Level Character Classification & Cursor Helpers
// =============================================================================

@(private, require_results)
is_eol_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '\n' || b == '\r'
}

@(private, require_results)
is_blank_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t'
}

@(private, require_results)
is_blank_or_eol :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private, require_results)
is_flow_indicator :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case ',', '[', ']', '{', '}':
		return true
	}
	return false
}

@(private, require_results)
is_plain_safe :: #force_inline proc "contextless" (b: u8, in_flow: bool) -> bool {
	if is_blank_or_eol(b) {
		return false
	}
	if in_flow && is_flow_indicator(b) {
		return false
	}
	return true
}

@(private, require_results)
is_uri_char :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z',
	     '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '_', '.', '!', '~', '*', '\'', '(', ')', '[', ']', '-', '%':
		return true
	}
	return false
}

@(private, require_results)
is_tag_char :: #force_inline proc "contextless" (b: u8) -> bool {
	if b == '!' || is_flow_indicator(b) {
		return false
	}
	return is_uri_char(b)
}

@(private, require_results)
is_word_char :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '-':
		return true
	}
	return false
}

@(private, require_results)
is_anchor_char :: #force_inline proc "contextless" (b: u8) -> bool {
	if is_blank_or_eol(b) || is_flow_indicator(b) || b < 0x20 || b == 0x7F {
		return false
	}
	return true
}

@(private, require_results)
is_bom_at :: #force_inline proc "contextless" (bytes: []u8, pos: u32) -> bool #no_bounds_check {
	return int(pos) + 3 <= len(bytes) &&
		bytes[pos] == 0xEF &&
		bytes[pos + 1] == 0xBB &&
		bytes[pos + 2] == 0xBF
}

@(private, require_results)
is_doc_marker_at :: proc "contextless" (bytes: []u8, pos: u32, ch: u8) -> bool #no_bounds_check {
	n := len(bytes)
	i := int(pos)
	if i + 3 > n {
		return false
	}
	if bytes[i] != ch || bytes[i + 1] != ch || bytes[i + 2] != ch {
		return false
	}
	return i + 3 == n || is_blank_or_eol(bytes[i + 3])
}

@(private, require_results)
at_eof :: #force_inline proc "contextless" (s: ^Scanner) -> bool {
	return int(s.pos) >= len(s.bytes)
}

@(private, require_results)
peek_byte :: #force_inline proc "contextless" (s: ^Scanner, offset: u32 = 0) -> (u8, bool) #no_bounds_check {
	idx := u64(s.pos) + u64(offset)
	if idx >= u64(len(s.bytes)) {
		return 0, false
	}
	return s.bytes[idx], true
}

// Advance one ASCII or UTF-8 rune (non-newline). Increments col by 1 per codepoint.
@(private)
advance_char :: #force_inline proc "contextless" (s: ^Scanner) #no_bounds_check {
	if int(s.pos) >= len(s.bytes) {
		return
	}
	b := s.bytes[s.pos]
	if b < 0x80 {
		s.pos += 1
		s.col += 1
		return
	}
	_, sz := utf8.decode_rune(s.bytes[s.pos:])
	if sz <= 0 {
		sz = 1
	}
	s.pos += u32(sz)
	s.col += 1
}

// Advance over `\r\n`, `\n`, or `\r`. Increments line and resets col to 0.
@(private)
advance_line_break :: #force_inline proc "contextless" (s: ^Scanner) -> bool #no_bounds_check {
	n := len(s.bytes)
	if int(s.pos) >= n {
		return false
	}
	b := s.bytes[s.pos]
	if b == '\r' {
		if int(s.pos) + 1 < n && s.bytes[s.pos + 1] == '\n' {
			s.pos += 2
		} else {
			s.pos += 1
		}
		s.line += 1
		s.col = 0
		return true
	}
	if b == '\n' {
		s.pos += 1
		s.line += 1
		s.col = 0
		return true
	}
	return false
}

// Advance cursor from s.pos to target_pos within the same line, counting UTF-8 columns accurately.
@(private)
advance_to_same_line :: #force_inline proc "contextless" (s: ^Scanner, target: u32) #no_bounds_check {
	p := s.pos
	if target <= p {
		return
	}
	bytes := s.bytes
	cols: i32 = 0
	for p < target {
		if (bytes[p] & 0xC0) != 0x80 {
			cols += 1
		}
		p += 1
	}
	s.pos = target
	s.col += cols
}

// =============================================================================
// Token Queue Operations (Circular Ring Buffer with Arena Spill)
// =============================================================================

@(private)
queue_ensure_cap :: proc(s: ^Scanner, needed: u32) -> bool {
	if int(needed) <= len(s.tokens) {
		return true
	}
	if s.a == nil {
		scanner_emit_oom(s)
		return false
	}
	new_cap := max(len(s.tokens) * 2, int(needed))
	dst, err := arena.alloc_slice(s.a, Token, new_cap)
	if err != nil {
		scanner_emit_oom(s)
		return false
	}
	old_cap := u32(len(s.tokens))
	for i in u32(0) ..< s.queue_len {
		dst[i] = s.tokens[(s.queue_head + i) % old_cap]
	}
	s.tokens = dst
	s.queue_head = 0
	return true
}

@(private)
queue_push_back :: proc(s: ^Scanner, tok: Token) {
	if !queue_ensure_cap(s, s.queue_len + 1) {
		return
	}
	cap := u32(len(s.tokens))
	idx := (s.queue_head + s.queue_len) % cap
	s.tokens[idx] = tok
	s.queue_len += 1
}

// Insert tok at global token index `target_number` (must be >= s.tokens_parsed).
@(private)
queue_insert_at :: proc(s: ^Scanner, target_number: u32, tok: Token) {
	if !queue_ensure_cap(s, s.queue_len + 1) {
		return
	}
	rel: u32 = 0
	if target_number > s.tokens_parsed {
		rel = target_number - s.tokens_parsed
	}
	if rel > s.queue_len {
		rel = s.queue_len
	}
	cap := u32(len(s.tokens))
	for i := s.queue_len; i > rel; i -= 1 {
		dst_idx := (s.queue_head + i) % cap
		src_idx := (s.queue_head + i - 1) % cap
		s.tokens[dst_idx] = s.tokens[src_idx]
	}
	s.tokens[(s.queue_head + rel) % cap] = tok
	s.queue_len += 1
}

@(private, require_results)
scanner_peek :: proc(s: ^Scanner) -> (^Token, bool) {
	for need_more_tokens(s) {
		if s.stopped || s.oom_hit {
			if s.queue_len > 0 {
				return &s.tokens[s.queue_head], true
			}
			return nil, false
		}
		fetch_next_token(s)
	}
	if s.queue_len == 0 {
		return nil, false
	}
	return &s.tokens[s.queue_head], true
}

@(private)
scanner_pop :: proc(s: ^Scanner) -> Token {
	if s.queue_len == 0 {
		return Token{kind = .Stream_End}
	}
	tok := s.tokens[s.queue_head]
	s.queue_head = (s.queue_head + 1) % u32(len(s.tokens))
	s.queue_len -= 1
	s.tokens_parsed += 1
	return tok
}

@(private, require_results)
need_more_tokens :: proc(s: ^Scanner) -> bool {
	if s.stream_end_produced {
		return false
	}
	if s.queue_len == 0 {
		return true
	}
	stale_simple_keys(s)
	for i in u32(0) ..< s.simple_keys_len {
		sk := s.simple_keys[i]
		if sk.possible && sk.token_number == s.tokens_parsed {
			return true
		}
	}
	return false
}

// =============================================================================
// Simple-Key & Indentation Stack Management
// =============================================================================

@(private)
stale_simple_keys :: proc(s: ^Scanner) {
	for i in u32(0) ..< s.simple_keys_len {
		sk := &s.simple_keys[i]
		if sk.possible && (sk.line < s.line || s.pos - sk.offset > 1024) {
			if sk.required {
				scanner_emit_error(
					s,
					DIAG_M_YAML_SIMPLE_KEY_TOO_LONG,
					scanner_span(s, sk.offset, min(s.pos, u32(len(s.bytes)))),
					"yaml.simple_key_stale",
					"':' on same line within 1024 bytes",
					"",
					"could not find expected ':' for simple key",
				)
			}
			sk.possible = false
		}
	}
}

@(private)
save_simple_key :: proc(s: ^Scanner) {
	required := s.flow_level == 0 && s.indent == s.col
	if !s.simple_key_allowed {
		return
	}
	remove_simple_key(s)
	token_number := s.tokens_parsed + s.queue_len
	idx := s.simple_keys_len - 1
	s.simple_keys[idx] = Simple_Key{
		possible     = true,
		required     = required,
		token_number = token_number,
		offset       = s.pos,
		line         = s.line,
		col          = s.col,
	}
}

@(private)
remove_simple_key :: proc(s: ^Scanner) {
	if s.simple_keys_len == 0 {
		return
	}
	sk := &s.simple_keys[s.simple_keys_len - 1]
	if sk.possible && sk.required {
		scanner_emit_error(
			s,
			DIAG_M_YAML_EXPECTED_TOKEN,
			scanner_span(s, sk.offset, min(s.pos, u32(len(s.bytes)))),
			"yaml.expected_colon",
			"':'",
			"",
			"could not find expected ':' after block mapping key",
		)
	}
	sk.possible = false
}

@(private)
increase_flow_level :: proc(s: ^Scanner, is_map: bool) -> bool {
	if u32(s.flow_level + 1) > s.max_depth || int(s.simple_keys_len) >= len(s.simple_keys) {
		scanner_emit_error(
			s,
			DIAG_M_YAML_DEPTH_LIMIT,
			scanner_span(s, s.pos, s.pos),
			"yaml.depth_limit",
			"",
			"",
			"flow collection nesting exceeds maximum depth",
		)
		s.stopped = true
		return false
	}
	if s.flow_level == 0 {
		s.flow_min_indent = s.indent + 1
	}
	s.flow_level += 1
	s.flow_is_map[s.flow_level] = is_map
	s.simple_keys[s.simple_keys_len] = {}
	s.simple_keys_len += 1
	return true
}

@(private)
decrease_flow_level :: proc(s: ^Scanner) {
	if s.flow_level > 0 {
		s.flow_level -= 1
		if s.simple_keys_len > 1 {
			s.simple_keys_len -= 1
		}
	}
}

// Push current indent onto stack if col > s.indent and emit Block_Seq_Start / Block_Map_Start.
// If insert_number >= 0, splices the token at global index u32(insert_number).
@(private)
roll_indent :: proc(
	s: ^Scanner,
	column: i32,
	insert_number: i64,
	kind: Token_Kind,
	offset: u32,
	line: u32,
) -> bool {
	if s.flow_level > 0 {
		return true
	}
	if s.indent < column {
		if u32(s.indent_len) >= s.max_depth || int(s.indent_len) >= len(s.indents) {
			scanner_emit_error(
				s,
				DIAG_M_YAML_DEPTH_LIMIT,
				scanner_span(s, offset, offset),
				"yaml.depth_limit",
				"",
				"",
				"block collection nesting exceeds maximum depth",
			)
			s.stopped = true
			return false
		}
		s.indents[s.indent_len] = s.indent
		s.indent_len += 1
		s.indent = column

		tok := Token{
			span       = scanner_span(s, offset, offset),
			start_line = line,
			end_line   = line,
			start_col  = column,
			kind       = kind,
		}
		if insert_number < 0 {
			queue_push_back(s, tok)
		} else {
			queue_insert_at(s, u32(insert_number), tok)
		}
	}
	return true
}

@(private)
unroll_indent :: proc(s: ^Scanner, column: i32) {
	if s.flow_level > 0 {
		return
	}
	for s.indent > column {
		if s.indent_len == 0 {
			s.indent = -1
			break
		}
		s.indent_len -= 1
		s.indent = s.indents[s.indent_len]
		queue_push_back(s, Token{
			span       = scanner_span(s, s.pos, s.pos),
			start_line = s.line,
			end_line   = s.line,
			start_col  = s.col,
			kind       = .Block_End,
		})
	}
}

// =============================================================================
// Whitespace, Comment & BOM Skipping
// =============================================================================

@(private)
scan_to_next_token :: proc(s: ^Scanner) #no_bounds_check {
	n := len(s.bytes)
	s.saw_ws_before_token = (s.col == 0)

	for int(s.pos) < n && !s.stopped {
		// Check UTF-8 BOM at column 0 in block context.
		if s.col == 0 && s.flow_level == 0 && is_bom_at(s.bytes, s.pos) {
			after := s.pos + 3
			allowed_bom := (s.pos == 0) || !s.in_document ||
				is_doc_marker_at(s.bytes, after, '-') ||
				is_doc_marker_at(s.bytes, after, '.') ||
				(int(after) < n && s.bytes[after] == '%')
			if allowed_bom {
				s.pos += 3
				s.saw_ws_before_token = true
				continue
			}
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_BOM,
				scanner_span(s, s.pos, s.pos + 3),
				"yaml.invalid_bom",
				"",
				"UTF-8 BOM",
				"UTF-8 BOM is not allowed inside a YAML document",
			)
			s.pos += 3
			continue
		}

		// Track whether we started at column 0 on this line.
		at_line_start := (s.col == 0)

		// Skip spaces via NEON fast path.
		if s.bytes[s.pos] == ' ' {
			next_pos := scan_spaces_simd(s.bytes, s.pos)
			s.col += i32(next_pos - s.pos)
			s.pos = next_pos
			s.saw_ws_before_token = true
			if int(s.pos) >= n {
				break
			}
		}

		b := s.bytes[s.pos]

		// Handle tabs: YAML 1.2.2 §6.1 strict tab rules.
		if b == '\t' {
			tab_start := s.pos
			tab_col := s.col
			after_ws := scan_ws_inline_simd(s.bytes, s.pos)
			next_is_eol := int(after_ws) >= n || is_eol_byte(s.bytes[after_ws])
			next_is_comment := int(after_ws) < n && s.bytes[after_ws] == '#'

			if at_line_start {
				if next_is_eol {
					// Blank line containing tabs: allowed outside block scalars.
					s.col += i32(after_ws - s.pos)
					s.pos = after_ws
					s.saw_ws_before_token = true
					continue
				}
				if s.flow_level == 0 {
					if next_is_comment {
						// Line-start tab before `#` at `tab_col <= s.indent` inside a block container
						// violates indentation (matches libyaml & Biome).
						if s.indent >= 0 && tab_col <= s.indent {
							scanner_emit_error(
								s,
								DIAG_M_YAML_TAB_INDENT,
								scanner_span(s, tab_start, tab_start + 1),
								"yaml.tab_indent_comment",
								"spaces",
								"tab",
								"tab character violates indentation before comment",
							)
						}
						s.col += i32(after_ws - s.pos)
						s.pos = after_ws
						s.saw_ws_before_token = true
						continue
					}
					// Non-blank, non-comment line in block context with leading tab!
					// 1. Root-level flow collection (`6CA3`: `\t[\n\t]\n`) when indent == -1.
					next_b := s.bytes[after_ws]
					if s.indent == -1 && (next_b == '[' || next_b == '{') {
						s.col += i32(after_ws - s.pos)
						s.pos = after_ws
						s.saw_ws_before_token = true
						continue
					}
					// 2. Tab after strictly-greater-than-parent space indentation (`DK95/00`, `tab_after_required_indentation`):
					// valid separation before scalars/flow, but forbidden before nested block collections!
					if s.indent >= 0 && tab_col > s.indent {
						s.seen_tab_after_indicator = true
						s.tab_after_indicator_line = s.line
						s.col += i32(after_ws - s.pos)
						s.pos = after_ws
						s.saw_ws_before_token = true
						continue
					}
					scanner_emit_error(
						s,
						DIAG_M_YAML_TAB_INDENT,
						scanner_span(s, tab_start, tab_start + 1),
						"yaml.tab_indent",
						"spaces",
						"tab",
						"tab characters cannot be used for YAML block indentation",
					)
					s.col += i32(after_ws - s.pos)
					s.pos = after_ws
					s.saw_ws_before_token = true
					continue
				} else {
					// Flow context continuation line: MUST have at least flow_min_indent spaces before tab
					// (except closing `]`/`}` preceded by at least parent indent spaces + tab).
					next_b := s.bytes[after_ws] if int(after_ws) < n else u8(0)
					closing_ok := (next_b == ']' || next_b == '}') && tab_col >= s.indent
					if !next_is_comment && !closing_ok && tab_col < s.flow_min_indent {
						scanner_emit_error(
							s,
							DIAG_M_YAML_TAB_INDENT,
							scanner_span(s, tab_start, tab_start + 1),
							"yaml.tab_indent",
							"indentation spaces",
							"tab",
							"insufficient space indentation before tab inside flow collection",
						)
					}
					s.col += i32(after_ws - s.pos)
					s.pos = after_ws
					s.saw_ws_before_token = true
					continue
				}
			} else {
				// Inline tab after content/indicator on the same line: valid separation whitespace!
				if s.flow_level == 0 && s.tab_after_indicator_line == s.line && s.seen_tab_after_indicator {
					// Already recorded.
				} else if s.flow_level == 0 && s.tab_after_indicator_line == s.line {
					s.seen_tab_after_indicator = true
				}
				s.col += i32(after_ws - s.pos)
				s.pos = after_ws
				s.saw_ws_before_token = true
				continue
			}
		}

		// Comment `#` (only valid if preceded by whitespace or at column 0).
		if b == '#' && s.saw_ws_before_token {
			c_start := s.pos
			c_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_record_comment(s, c_start, c_end)
			advance_to_same_line(s, c_end)
			s.saw_ws_before_token = true
			continue
		}

		// Line break.
		if is_eol_byte(b) {
			advance_line_break(s)
			s.saw_ws_before_token = true
			s.seen_tab_after_indicator = false
			if s.flow_level == 0 {
				s.simple_key_allowed = true
			}
			continue
		}

		// Inside flow context at line start (after spaces): check YAML 1.2.2 §7.4 flow indentation!
		// Non-comment content inside flow collection on a new line must be indented > parent block indent.
		if at_line_start && s.flow_level > 0 && s.col < s.flow_min_indent {
			// Document markers at col 0 inside flow collection are caught separately.
			if s.col == 0 && (is_doc_marker_at(s.bytes, s.pos, '-') || is_doc_marker_at(s.bytes, s.pos, '.')) {
				break
			}
			// Closing `]` or `}` at column < flow_min_indent: YAML 1.2.2 requires even `]`/`}` to be
			// at >= flow_min_indent when flow_min_indent > 0 (actually §7.4 s-separate(n, flow-out) requires n+1!).
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_INDENT,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.flow_indent",
				"indented flow content",
				"",
				"flow collection line is less indented than its parent block node",
			)
		}

		break
	}
}

// =============================================================================
// Token Fetching Dispatch
// =============================================================================

@(private)
fetch_next_token :: proc(s: ^Scanner) #no_bounds_check {
	if !s.stream_start_produced {
		s.stream_start_produced = true
		queue_push_back(s, Token{
			span       = scanner_span(s, s.pos, s.pos),
			start_line = s.line,
			end_line   = s.line,
			start_col  = s.col,
			kind       = .Stream_Start,
		})
		return
	}

	scan_to_next_token(s)
	if s.stopped || s.oom_hit {
		return
	}

	stale_simple_keys(s)
	unroll_indent(s, s.col)

	if at_eof(s) {
		fetch_stream_end(s)
		return
	}

	b := s.bytes[s.pos]

	if s.col == 0 {
		if b == '%' {
			fetch_directive(s)
			return
		}
		if is_doc_marker_at(s.bytes, s.pos, '-') {
			fetch_document_indicator(s, .Document_Start)
			return
		}
		if is_doc_marker_at(s.bytes, s.pos, '.') {
			fetch_document_indicator(s, .Document_End)
			return
		}
	}

	switch b {
	case '[':
		fetch_flow_collection_start(s, .Flow_Seq_Start)
		return
	case '{':
		fetch_flow_collection_start(s, .Flow_Map_Start)
		return
	case ']':
		fetch_flow_collection_end(s, .Flow_Seq_End)
		return
	case '}':
		fetch_flow_collection_end(s, .Flow_Map_End)
		return
	case ',':
		fetch_flow_entry(s)
		return
	case '-':
		next_b, has_next := peek_byte(s, 1)
		if !has_next || !is_plain_safe(next_b, s.flow_level > 0) {
			fetch_block_entry(s)
			return
		}
	case '?':
		next_b, has_next := peek_byte(s, 1)
		if !has_next || !is_plain_safe(next_b, s.flow_level > 0) {
			fetch_key(s)
			return
		}
	case ':':
		next_b, has_next := peek_byte(s, 1)
		is_adj := s.flow_level > 0 && (
			(s.has_adjacent_value_at && s.pos == s.adjacent_value_allowed_at) ||
			(s.json_key_just_ended && s.flow_is_map[s.flow_level])
		)
		if is_adj || !has_next || !is_plain_safe(next_b, s.flow_level > 0) {
			fetch_value(s)
			return
		}
	case '*':
		fetch_alias(s)
		return
	case '&':
		fetch_anchor(s)
		return
	case '!':
		fetch_tag(s)
		return
	case '|':
		if s.flow_level == 0 {
			fetch_block_scalar(s, .Literal)
			return
		}
	case '>':
		if s.flow_level == 0 {
			fetch_block_scalar(s, .Folded)
			return
		}
	case '\'':
		fetch_single_quoted_scalar(s)
		return
	case '"':
		fetch_double_quoted_scalar(s)
		return
	case '#':
		// Reached only when '#' was NOT preceded by whitespace (invalid unseparated comment).
		c_start := s.pos
		c_end := scan_line_end_simd(s.bytes, s.pos)
		scanner_emit_error(
			s,
			DIAG_M_YAML_INVALID_COMMENT,
			scanner_span(s, c_start, c_end),
			"yaml.comment_without_separation",
			"whitespace before '#'",
			"#",
			"comments must be separated from preceding tokens by whitespace",
		)
		advance_to_same_line(s, c_end)
		return
	}

	// Plain scalar start check: YAML 1.2.2 forbids reserved `@`, `` ` ``, `%` at start,
	// `|` / `>` in flow context, and non-printable control characters.
	if b == '@' || b == '`' || b == '%' || ((b == '|' || b == '>') && s.flow_level > 0) ||
	   (b < 0x20 && b != '\t') || b == 0x7F {
		err_start := s.pos
		advance_char(s)
		scanner_emit_error(
			s,
			DIAG_M_YAML_UNEXPECTED_CHAR,
			scanner_span(s, err_start, s.pos),
			"yaml.unexpected_char",
			"YAML token",
			s.src[err_start:s.pos],
			"character cannot start a plain YAML scalar",
		)
		return
	}

	fetch_plain_scalar(s)
}

@(private)
fetch_stream_end :: proc(s: ^Scanner) {
	unroll_indent(s, -1)
	remove_simple_key(s)
	s.simple_key_allowed = false
	s.stream_end_produced = true
	queue_push_back(s, Token{
		span       = scanner_span(s, s.pos, s.pos),
		start_line = s.line,
		end_line   = s.line,
		start_col  = s.col,
		kind       = .Stream_End,
	})
}

@(private)
fetch_document_indicator :: proc(s: ^Scanner, kind: Token_Kind) #no_bounds_check {
	unroll_indent(s, -1)
	remove_simple_key(s)
	s.simple_key_allowed = false

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 3
	s.col += 3

	if kind == .Document_Start {
		s.in_document = true
		s.tab_after_indicator_line = s.line
		s.seen_tab_after_indicator = false
	} else {
		s.in_document = false
		// After `...`, only whitespace and optional `#` comment are allowed on the same line.
		ws_end := scan_ws_inline_simd(s.bytes, s.pos)
		s.col += i32(ws_end - s.pos)
		s.pos = ws_end
		if int(s.pos) < len(s.bytes) && !is_eol_byte(s.bytes[s.pos]) {
			if s.bytes[s.pos] == '#' {
				c_start := s.pos
				c_end := scan_line_end_simd(s.bytes, s.pos)
				scanner_record_comment(s, c_start, c_end)
				advance_to_same_line(s, c_end)
			} else {
				err_start := s.pos
				line_end := scan_line_end_simd(s.bytes, s.pos)
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_DOC_MARKER,
					scanner_span(s, err_start, line_end),
					"yaml.doc_end_trailing",
					"line break or comment",
					s.src[err_start:line_end],
					"unexpected content after '...' document end marker",
				)
				advance_to_same_line(s, line_end)
			}
		}
	}

	queue_push_back(s, Token{
		span       = scanner_span(s, start, start + 3),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = kind,
	})
}

@(private)
fetch_directive :: proc(s: ^Scanner) #no_bounds_check {
	unroll_indent(s, -1)
	remove_simple_key(s)
	s.simple_key_allowed = false

	start := s.pos
	start_line := s.line
	n := len(s.bytes)
	s.pos += 1 // skip '%'
	s.col += 1

	// Scan directive name (non-blank printable chars).
	name_start := s.pos
	for int(s.pos) < n && !is_blank_or_eol(s.bytes[s.pos]) {
		advance_char(s)
	}
	name := s.src[name_start:s.pos]
	if len(name) == 0 {
		scanner_emit_error(
			s,
			DIAG_M_YAML_INVALID_DIRECTIVE,
			scanner_span(s, start, s.pos),
			"yaml.empty_directive",
			"directive name",
			"",
			"expected directive name after '%'",
		)
		return
	}

	if name == "YAML" {
		// Require inline whitespace before version.
		if int(s.pos) >= n || !is_blank_byte(s.bytes[s.pos]) {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.invalid_yaml_directive",
				"YAML version (e.g. 1.2)",
				"",
				"expected whitespace and version after %YAML",
			)
			advance_to_same_line(s, line_end)
			return
		}
		ws_end := scan_ws_inline_simd(s.bytes, s.pos)
		s.col += i32(ws_end - s.pos)
		s.pos = ws_end

		ver_start := s.pos
		maj_digits := 0
		for int(s.pos) < n && s.bytes[s.pos] >= '0' && s.bytes[s.pos] <= '9' {
			maj_digits += 1
			s.pos += 1
			s.col += 1
		}
		has_dot := int(s.pos) < n && s.bytes[s.pos] == '.'
		if has_dot {
			s.pos += 1
			s.col += 1
		}
		min_digits := 0
		for int(s.pos) < n && s.bytes[s.pos] >= '0' && s.bytes[s.pos] <= '9' {
			min_digits += 1
			s.pos += 1
			s.col += 1
		}
		ver_end := s.pos
		if maj_digits == 0 || !has_dot || min_digits == 0 {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.invalid_yaml_version",
				"major.minor",
				s.src[ver_start:line_end],
				"invalid %YAML version syntax",
			)
			advance_to_same_line(s, line_end)
			return
		}
		// Must be followed by whitespace/EOL/EOF, then only optional comment.
		scan_directive_trailing(s, start, ver_end)
		queue_push_back(s, Token{
			span       = scanner_span(s, start, ver_end),
			text       = s.src[ver_start:ver_end],
			start_line = start_line,
			end_line   = start_line,
			start_col  = 0,
			kind       = .Version_Directive,
		})
		return
	}

	if name == "TAG" {
		if int(s.pos) >= n || !is_blank_byte(s.bytes[s.pos]) {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.invalid_tag_directive",
				"tag handle and prefix",
				"",
				"expected tag handle after %TAG",
			)
			advance_to_same_line(s, line_end)
			return
		}
		ws_end := scan_ws_inline_simd(s.bytes, s.pos)
		s.col += i32(ws_end - s.pos)
		s.pos = ws_end

		// Scan handle: `!`, `!!`, or `!word!`
		handle_start := s.pos
		if int(s.pos) >= n || s.bytes[s.pos] != '!' {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.invalid_tag_handle",
				"'!'",
				"",
				"%TAG handle must start with '!'",
			)
			advance_to_same_line(s, line_end)
			return
		}
		s.pos += 1
		s.col += 1
		if int(s.pos) < n && !is_blank_or_eol(s.bytes[s.pos]) {
			for int(s.pos) < n && is_word_char(s.bytes[s.pos]) {
				s.pos += 1
				s.col += 1
			}
			if int(s.pos) >= n || s.bytes[s.pos] != '!' {
				line_end := scan_line_end_simd(s.bytes, s.pos)
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_DIRECTIVE,
					scanner_span(s, handle_start, line_end),
					"yaml.invalid_tag_handle",
					"closing '!'",
					"",
					"named %TAG handle must end with '!'",
				)
				advance_to_same_line(s, line_end)
				return
			}
			s.pos += 1
			s.col += 1
		}
		handle := s.src[handle_start:s.pos]

		// Require whitespace before prefix.
		if int(s.pos) >= n || !is_blank_byte(s.bytes[s.pos]) {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.invalid_tag_prefix",
				"tag prefix",
				"",
				"expected whitespace and tag prefix after %TAG handle",
			)
			advance_to_same_line(s, line_end)
			return
		}
		ws2 := scan_ws_inline_simd(s.bytes, s.pos)
		s.col += i32(ws2 - s.pos)
		s.pos = ws2

		prefix_start := s.pos
		for int(s.pos) < n && !is_blank_or_eol(s.bytes[s.pos]) {
			advance_char(s)
		}
		prefix := s.src[prefix_start:s.pos]
		if len(prefix) == 0 {
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, start, line_end),
				"yaml.empty_tag_prefix",
				"tag prefix",
				"",
				"expected non-empty tag prefix in %TAG directive",
			)
			advance_to_same_line(s, line_end)
			return
		}
		tok_end := s.pos
		scan_directive_trailing(s, start, tok_end)
		queue_push_back(s, Token{
			span       = scanner_span(s, start, tok_end),
			text       = handle,
			extra      = prefix,
			start_line = start_line,
			end_line   = start_line,
			start_col  = 0,
			kind       = .Tag_Directive,
		})
		return
	}

	// Reserved directive (%FOO ...): YAML 1.2.2 §6.8.1 allows unknown directives (ignored).
	line_end := scan_line_end_simd(s.bytes, s.pos)
	advance_to_same_line(s, line_end)
	queue_push_back(s, Token{
		span       = scanner_span(s, start, line_end),
		text       = name,
		start_line = start_line,
		end_line   = start_line,
		start_col  = 0,
		kind       = .Reserved_Directive,
	})
}

// Validate trailing content on a %YAML / %TAG directive line (only whitespace + optional comment).
@(private)
scan_directive_trailing :: proc(s: ^Scanner, dir_start: u32, arg_end: u32) #no_bounds_check {
	n := len(s.bytes)
	if int(s.pos) >= n || is_eol_byte(s.bytes[s.pos]) {
		return
	}
	if !is_blank_byte(s.bytes[s.pos]) {
		line_end := scan_line_end_simd(s.bytes, s.pos)
		code := DIAG_M_YAML_INVALID_COMMENT if s.bytes[s.pos] == '#' else DIAG_M_YAML_INVALID_DIRECTIVE
		scanner_emit_error(
			s,
			code,
			scanner_span(s, arg_end, line_end),
			"yaml.directive_trailing",
			"whitespace or line break",
			s.src[s.pos:line_end],
			"unexpected trailing characters in directive",
		)
		advance_to_same_line(s, line_end)
		return
	}
	ws_end := scan_ws_inline_simd(s.bytes, s.pos)
	s.col += i32(ws_end - s.pos)
	s.pos = ws_end
	if int(s.pos) < n && !is_eol_byte(s.bytes[s.pos]) {
		if s.bytes[s.pos] == '#' {
			c_start := s.pos
			c_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_record_comment(s, c_start, c_end)
			advance_to_same_line(s, c_end)
		} else {
			err_start := s.pos
			line_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				scanner_span(s, dir_start, line_end),
				"yaml.directive_extra_arg",
				"line break or comment",
				s.src[err_start:line_end],
				"unexpected extra parameter in directive",
			)
			advance_to_same_line(s, line_end)
		}
	}
}

@(private)
fetch_flow_collection_start :: proc(s: ^Scanner, kind: Token_Kind) {
	save_simple_key(s)
	if !increase_flow_level(s, kind == .Flow_Map_Start) {
		return
	}
	s.simple_key_allowed = true
	s.in_document = true
	s.has_adjacent_value_at = false
	s.json_key_just_ended = false

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1

	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = kind,
		flags      = {.Flow_Context},
	})
}

@(private)
fetch_flow_collection_end :: proc(s: ^Scanner, kind: Token_Kind) {
	remove_simple_key(s)
	decrease_flow_level(s)
	s.simple_key_allowed = false

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1
	if s.flow_level > 0 {
		s.adjacent_value_allowed_at = s.pos
		s.has_adjacent_value_at = true
		s.json_key_just_ended = true
	} else {
		s.has_adjacent_value_at = false
		s.json_key_just_ended = false
	}

	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = kind,
		flags      = {.Flow_Context},
	})
}

@(private)
fetch_flow_entry :: proc(s: ^Scanner) {
	remove_simple_key(s)
	s.simple_key_allowed = true
	s.has_adjacent_value_at = false
	s.json_key_just_ended = false

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1

	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = .Flow_Entry,
		flags      = {.Flow_Context},
	})
}

@(private)
fetch_block_entry :: proc(s: ^Scanner) {
	if s.flow_level == 0 {
		if !s.simple_key_allowed {
			scanner_emit_error(
				s,
				DIAG_M_YAML_UNEXPECTED_TOKEN,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.block_seq_not_allowed",
				"",
				"-",
				"block sequence entries are not allowed in this context",
			)
		}
		if s.seen_tab_after_indicator && s.tab_after_indicator_line == s.line {
			scanner_emit_error(
				s,
				DIAG_M_YAML_TAB_INDENT,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.tab_before_block_seq",
				"spaces",
				"tab",
				"tab cannot separate a block indicator from a nested block sequence",
			)
		}
		if !roll_indent(s, s.col, -1, .Block_Seq_Start, s.pos, s.line) {
			return
		}
	} else {
		scanner_emit_error(
			s,
			DIAG_M_YAML_UNEXPECTED_TOKEN,
			scanner_span(s, s.pos, s.pos + 1),
			"yaml.block_entry_in_flow",
			"",
			"-",
			"block sequence indicator '-' is not allowed inside flow collections",
		)
	}

	remove_simple_key(s)
	s.simple_key_allowed = true
	s.in_document = true
	s.tab_after_indicator_line = s.line
	s.seen_tab_after_indicator = false

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1

	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = .Block_Entry,
	})
}

@(private)
fetch_key :: proc(s: ^Scanner) {
	if s.flow_level == 0 {
		if !s.simple_key_allowed {
			scanner_emit_error(
				s,
				DIAG_M_YAML_UNEXPECTED_TOKEN,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.mapping_key_not_allowed",
				"",
				"?",
				"mapping keys are not allowed in this context",
			)
		}
		if s.seen_tab_after_indicator && s.tab_after_indicator_line == s.line {
			scanner_emit_error(
				s,
				DIAG_M_YAML_TAB_INDENT,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.tab_before_block_map",
				"spaces",
				"tab",
				"tab cannot separate a block indicator from a nested block mapping",
			)
		}
		if !roll_indent(s, s.col, -1, .Block_Map_Start, s.pos, s.line) {
			return
		}
	}

	remove_simple_key(s)
	s.simple_key_allowed = (s.flow_level == 0)
	s.in_document = true
	if s.flow_level == 0 {
		s.tab_after_indicator_line = s.line
		s.seen_tab_after_indicator = false
	}

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1

	flags: Token_Flags = {.Explicit_Key}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}
	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = .Key,
		flags      = flags,
	})
}

@(private)
fetch_value :: proc(s: ^Scanner) {
	sk := &s.simple_keys[s.simple_keys_len - 1]
	s.has_adjacent_value_at = false
	s.json_key_just_ended = false
	s.in_document = true

	if sk.possible {
		// Check tab-after-indicator before compact block mapping (`-\ta: 1`, `?\ta: 1`, `:\ta: 1`).
		if s.flow_level == 0 && s.seen_tab_after_indicator && sk.line == s.tab_after_indicator_line {
			scanner_emit_error(
				s,
				DIAG_M_YAML_TAB_INDENT,
				scanner_span(s, sk.offset, s.pos + 1),
				"yaml.tab_before_block_map",
				"spaces",
				"tab",
				"tab cannot separate a block indicator from a nested block mapping",
			)
		}

		// Splice synthetic Key token before the simple key's first token.
		key_tok := Token{
			span       = scanner_span(s, sk.offset, sk.offset),
			start_line = sk.line,
			end_line   = sk.line,
			start_col  = sk.col,
			kind       = .Key,
		}
		if s.flow_level > 0 {
			key_tok.flags += {.Flow_Context}
		}
		queue_insert_at(s, sk.token_number, key_tok)

		// If in block context and simple key starts a deeper mapping, splice Block_Map_Start right before Key.
		if s.flow_level == 0 {
			if !roll_indent(s, sk.col, i64(sk.token_number), .Block_Map_Start, sk.offset, sk.line) {
				return
			}
		}

		sk.possible = false
		s.simple_key_allowed = false
	} else {
		// Complex/explicit mapping value or empty key (`: value`).
		if s.flow_level == 0 {
			if !s.simple_key_allowed {
				scanner_emit_error(
					s,
					DIAG_M_YAML_UNEXPECTED_TOKEN,
					scanner_span(s, s.pos, s.pos + 1),
					"yaml.mapping_value_not_allowed",
					"",
					":",
					"mapping values are not allowed in this context",
				)
			}
			if s.seen_tab_after_indicator && s.tab_after_indicator_line == s.line {
				scanner_emit_error(
					s,
					DIAG_M_YAML_TAB_INDENT,
					scanner_span(s, s.pos, s.pos + 1),
					"yaml.tab_before_block_map",
					"spaces",
					"tab",
					"tab cannot separate a block indicator from a nested block mapping",
				)
			}
			if !roll_indent(s, s.col, -1, .Block_Map_Start, s.pos, s.line) {
				return
			}
		}
		s.simple_key_allowed = (s.flow_level == 0)
	}

	if s.flow_level == 0 {
		s.tab_after_indicator_line = s.line
		s.seen_tab_after_indicator = false
	}

	start := s.pos
	start_line := s.line
	start_col := s.col
	s.pos += 1
	s.col += 1

	flags: Token_Flags = {}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}
	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = .Value,
		flags      = flags,
	})
}

// =============================================================================
// Anchors, Aliases & Tags
// =============================================================================

@(private)
fetch_anchor :: proc(s: ^Scanner) {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.in_document = true
	scan_anchor_or_alias(s, .Anchor)
}

@(private)
fetch_alias :: proc(s: ^Scanner) {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.in_document = true
	scan_anchor_or_alias(s, .Alias)
}

@(private)
scan_anchor_or_alias :: proc(s: ^Scanner, kind: Token_Kind) #no_bounds_check {
	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)

	s.pos += 1 // skip '&' or '*'
	s.col += 1
	name_start := s.pos
	for int(s.pos) < n && is_anchor_char(s.bytes[s.pos]) {
		advance_char(s)
	}
	name := s.src[name_start:s.pos]
	if len(name) == 0 {
		code := DIAG_M_YAML_INVALID_ANCHOR if kind == .Anchor else DIAG_M_YAML_INVALID_ALIAS
		tag := "yaml.empty_anchor" if kind == .Anchor else "yaml.empty_alias"
		scanner_emit_error(
			s,
			code,
			scanner_span(s, start, s.pos),
			tag,
			"anchor name",
			"",
			"expected non-empty anchor/alias name",
		)
	}
	// Check termination: must be EOF, blank, EOL, or flow indicator.
	if int(s.pos) < n {
		nb := s.bytes[s.pos]
		if !is_blank_or_eol(nb) && !is_flow_indicator(nb) {
			code := DIAG_M_YAML_INVALID_ANCHOR if kind == .Anchor else DIAG_M_YAML_INVALID_ALIAS
			scanner_emit_error(
				s,
				code,
				scanner_span(s, start, s.pos + 1),
				"yaml.invalid_anchor_char",
				"whitespace or flow indicator",
				s.src[s.pos:s.pos + 1],
				"invalid character in anchor or alias name",
			)
		}
	}

	flags: Token_Flags = {}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}
	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		text       = name,
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = kind,
		flags      = flags,
	})
}

@(private)
fetch_tag :: proc(s: ^Scanner) #no_bounds_check {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.in_document = true

	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)

	s.pos += 1 // skip '!'
	s.col += 1

	flags: Token_Flags = {}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}

	// Verbatim tag `!<uri>`
	if int(s.pos) < n && s.bytes[s.pos] == '<' {
		s.pos += 1
		s.col += 1
		uri_start := s.pos
		for int(s.pos) < n && is_uri_char(s.bytes[s.pos]) {
			s.pos += 1
			s.col += 1
		}
		uri := s.src[uri_start:s.pos]
		if int(s.pos) >= n || s.bytes[s.pos] != '>' || len(uri) == 0 {
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_TAG,
				scanner_span(s, start, min(s.pos + 1, u32(n))),
				"yaml.invalid_verbatim_tag",
				"'>'",
				"",
				"invalid or unterminated verbatim tag",
			)
			if int(s.pos) < n && s.bytes[s.pos] == '>' {
				s.pos += 1
				s.col += 1
			}
		} else {
			s.pos += 1
			s.col += 1
		}
		// Must be followed by blank/EOL/EOF or flow indicator.
		if int(s.pos) < n && !is_blank_or_eol(s.bytes[s.pos]) && !is_flow_indicator(s.bytes[s.pos]) {
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_TAG,
				scanner_span(s, start, s.pos + 1),
				"yaml.invalid_tag_trailing",
				"whitespace",
				s.src[s.pos:s.pos + 1],
				"unexpected character immediately after verbatim tag",
			)
		}
		flags += {.Verbatim_Tag}
		queue_push_back(s, Token{
			span       = scanner_span(s, start, s.pos),
			text       = uri,
			extra      = "",
			extra2     = s.src[start:s.pos],
			start_line = start_line,
			end_line   = start_line,
			start_col  = start_col,
			kind       = .Tag,
			flags      = flags,
		})
		return
	}

	// Non-specific tag `!` followed by blank/EOL/EOF/flow-indicator
	if int(s.pos) >= n || is_blank_or_eol(s.bytes[s.pos]) || is_flow_indicator(s.bytes[s.pos]) {
		queue_push_back(s, Token{
			span       = scanner_span(s, start, s.pos),
			text       = "",
			extra      = "!",
			extra2     = "!",
			start_line = start_line,
			end_line   = start_line,
			start_col  = start_col,
			kind       = .Tag,
			flags      = flags,
		})
		return
	}

	// Shorthand tag: `!!suffix`, `!handle!suffix`, or `!local`
	handle := "!"
	suffix_start := s.pos

	if s.bytes[s.pos] == '!' {
		// Secondary tag handle `!!`
		s.pos += 1
		s.col += 1
		handle = "!!"
		suffix_start = s.pos
	} else {
		// Probe for named handle `!word!`
		probe := s.pos
		for int(probe) < n && is_word_char(s.bytes[probe]) {
			probe += 1
		}
		if int(probe) < n && s.bytes[probe] == '!' {
			handle = s.src[start:probe + 1]
			s.col += i32(probe + 1 - s.pos)
			s.pos = probe + 1
			suffix_start = s.pos
		}
	}

	for int(s.pos) < n && is_tag_char(s.bytes[s.pos]) {
		s.pos += 1
		s.col += 1
	}
	suffix := s.src[suffix_start:s.pos]

	if len(suffix) == 0 {
		scanner_emit_error(
			s,
			DIAG_M_YAML_INVALID_TAG,
			scanner_span(s, start, s.pos),
			"yaml.empty_tag_suffix",
			"tag suffix",
			"",
			"tag handle must be followed by a non-empty suffix",
		)
	} else if int(s.pos) < n && !is_blank_or_eol(s.bytes[s.pos]) && !is_flow_indicator(s.bytes[s.pos]) {
		scanner_emit_error(
			s,
			DIAG_M_YAML_INVALID_TAG,
			scanner_span(s, start, s.pos + 1),
			"yaml.invalid_tag_char",
			"whitespace or flow indicator",
			s.src[s.pos:s.pos + 1],
			"invalid character in tag",
		)
	}

	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		text       = suffix,
		extra      = handle,
		extra2     = s.src[start:s.pos],
		start_line = start_line,
		end_line   = start_line,
		start_col  = start_col,
		kind       = .Tag,
		flags      = flags,
	})
}

// =============================================================================
// Block Scalars: Literal (`|`) and Folded (`>`) — YAML 1.2.2 §8.1
// =============================================================================

@(private)
Chomp_Mode :: enum u8 {
	Clip  = 0, // Default: single trailing newline if non-empty.
	Strip = 1, // `-`: strip all trailing newlines.
	Keep  = 2, // `+`: keep all trailing newlines.
}

@(private)
fetch_block_scalar :: proc(s: ^Scanner, style: Scalar_Style) #no_bounds_check {
	remove_simple_key(s)
	s.simple_key_allowed = true
	s.in_document = true

	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)

	s.pos += 1 // skip '|' or '>'
	s.col += 1

	chomp := Chomp_Mode.Clip
	has_chomp := false
	explicit_indent: i32 = 0
	has_indent := false

	// Parse chomping (`-`/`+`) and indentation (`1`..`9`) indicators in either order.
	for int(s.pos) < n {
		c := s.bytes[s.pos]
		if c == '-' || c == '+' {
			if has_chomp {
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_BLOCK_HEADER,
					scanner_span(s, s.pos, s.pos + 1),
					"yaml.duplicate_chomp",
					"line break",
					s.src[s.pos:s.pos + 1],
					"duplicate chomping indicator in block scalar header",
				)
			} else {
				chomp = .Strip if c == '-' else .Keep
				has_chomp = true
			}
			s.pos += 1
			s.col += 1
		} else if c >= '1' && c <= '9' {
			if has_indent {
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_BLOCK_HEADER,
					scanner_span(s, s.pos, s.pos + 1),
					"yaml.duplicate_block_indent",
					"line break",
					s.src[s.pos:s.pos + 1],
					"duplicate indentation indicator in block scalar header",
				)
			} else {
				explicit_indent = i32(c - '0')
				has_indent = true
			}
			s.pos += 1
			s.col += 1
		} else if c == '0' {
			scanner_emit_error(
				s,
				DIAG_M_YAML_INVALID_BLOCK_HEADER,
				scanner_span(s, s.pos, s.pos + 1),
				"yaml.zero_block_indent",
				"1..9",
				"0",
				"block scalar indentation indicator cannot be 0",
			)
			s.pos += 1
			s.col += 1
		} else {
			break
		}
	}

	// Trailing header whitespace + optional `#` comment (comment requires preceding whitespace!).
	had_ws := false
	if int(s.pos) < n && is_blank_byte(s.bytes[s.pos]) {
		ws_end := scan_ws_inline_simd(s.bytes, s.pos)
		s.col += i32(ws_end - s.pos)
		s.pos = ws_end
		had_ws = true
	}
	if int(s.pos) < n && !is_eol_byte(s.bytes[s.pos]) {
		if s.bytes[s.pos] == '#' && had_ws {
			c_start := s.pos
			c_end := scan_line_end_simd(s.bytes, s.pos)
			scanner_record_comment(s, c_start, c_end)
			advance_to_same_line(s, c_end)
		} else {
			err_start := s.pos
			line_end := scan_line_end_simd(s.bytes, s.pos)
			code := DIAG_M_YAML_INVALID_COMMENT if s.bytes[s.pos] == '#' else DIAG_M_YAML_INVALID_BLOCK_HEADER
			scanner_emit_error(
				s,
				code,
				scanner_span(s, err_start, line_end),
				"yaml.invalid_block_header",
				"line break or comment",
				s.src[err_start:line_end],
				"unexpected characters in block scalar header",
			)
			advance_to_same_line(s, line_end)
		}
	}

	// Consume the header line break (if any).
	if !advance_line_break(s) {
		// EOF right after header -> empty string.
		queue_push_back(s, Token{
			span       = scanner_span(s, start, s.pos),
			text       = "",
			start_line = start_line,
			end_line   = s.line,
			start_col  = start_col,
			kind       = .Scalar,
			style      = style,
		})
		return
	}

	// Compute content indentation (YAML 1.2.2 §8.1.1.1).
	// Base indentation is max(s.indent, 0); minimum allowed auto indent is max(s.indent + 1, 0).
	parent_indent := s.indent
	min_indent := max(parent_indent + 1, 0)
	content_indent: i32 = -1
	if has_indent {
		base := max(parent_indent, 0)
		content_indent = base + explicit_indent
	}

	inline_buf: [512]u8 = ---
	buf: Arena_Byte_Buf
	buf_init(&buf, s.a, inline_buf[:])

	// Track empty/leading lines before content & trailing blank lines for chomping.
	pending_empty_lines: u32 = 0
	max_leading_spaces: i32 = 0
	max_leading_pos: u32 = s.pos
	has_content := false
	prev_line_more_indented := false
	last_end_pos := s.pos
	last_end_line := s.line

	// Also track per-empty-line extra spaces when content_indent is known (e.g. space-only lines
	// with MORE spaces than content_indent carry those extra spaces as content!).
	// We handle that directly once content_indent is known; before content_indent is known,
	// any empty line with spaces > content_indent is illegal per §8.1.1.1!
	for int(s.pos) < n && !s.stopped {
		line_start := s.pos

		// Document markers `---` or `...` at column 0 always terminate block scalars!
		if is_doc_marker_at(s.bytes, line_start, '-') || is_doc_marker_at(s.bytes, line_start, '.') {
			break
		}

		// Count leading spaces.
		sp_end := scan_spaces_simd(s.bytes, line_start)
		spaces := i32(sp_end - line_start)
		next_b: u8 = 0
		has_next := int(sp_end) < n
		if has_next {
			next_b = s.bytes[sp_end]
		}

		// Case A: Line has only spaces until EOL/EOF (empty or space-only line).
		if !has_next || is_eol_byte(next_b) {
			if content_indent < 0 {
				// Auto-indent not yet determined: record max leading spaces for §8.1.1.1 check.
				if spaces > max_leading_spaces {
					max_leading_spaces = spaces
					max_leading_pos = line_start
				}
				pending_empty_lines += 1
				s.pos = sp_end
				s.col = spaces
				last_end_pos = s.pos
				last_end_line = s.line
				if !advance_line_break(s) {
					break
				}
				continue
			}

			// content_indent is known!
			if spaces <= content_indent {
				// Empty line (no content beyond content_indent).
				pending_empty_lines += 1
				s.pos = sp_end
				s.col = spaces
				last_end_pos = s.pos
				last_end_line = s.line
				if !advance_line_break(s) {
					break
				}
				continue
			}
			// spaces > content_indent: extra spaces ARE content on this line (more-indented line)!
			// Fall through to content line handling with content starting at line_start + content_indent!
		}

		// Case B: Non-space character found at sp_end.
		if content_indent < 0 {
			// Check for tab at insufficient indentation (`Y79Y/000`, `block_scalar_tab_indentation`).
			if next_b == '\t' && spaces < min_indent {
				scanner_emit_error(
					s,
					DIAG_M_YAML_TAB_INDENT,
					scanner_span(s, sp_end, sp_end + 1),
					"yaml.block_scalar_tab_indent",
					"spaces",
					"tab",
					"tab cannot be used as block scalar indentation",
				)
				break
			}
			if spaces < min_indent {
				// Dedented below parent: block scalar ends (has no content lines).
				// Biome/YAML §8.1.1.1: if an empty block scalar had leading empty lines MORE indented
				// than a following comment line (when next_b == '#'), wait: in YAML 1.2.2 §8.1.1.1,
				// if all lines are empty, max_leading_spaces is checked against trailing comment?
				// Actually if max_leading_spaces > max(parent_indent, 0) and next_b == '#' and spaces < max_leading_spaces:
				// wait — let's check Biome's `empty_scalar_over_indented_before_comment.yaml`!
				if next_b == '#' && max_leading_spaces > spaces && max_leading_spaces > parent_indent {
					scanner_emit_error(
						s,
						DIAG_M_YAML_INVALID_BLOCK_INDENT,
						scanner_span(s, max_leading_pos, max_leading_pos + u32(max_leading_spaces)),
						"yaml.block_over_indented_empty",
						"",
						"",
						"leading empty line in block scalar is more indented than following comment",
					)
				}
				break
			}
			// Auto-detect content_indent from first content line!
			content_indent = spaces
			// §8.1.1.1: no leading empty line may contain MORE spaces than content_indent!
			if max_leading_spaces > content_indent {
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_BLOCK_INDENT,
					scanner_span(s, max_leading_pos, max_leading_pos + u32(max_leading_spaces)),
					"yaml.block_over_indented_leading",
					"",
					"",
					"leading empty line has more spaces than block scalar content indentation",
				)
			}
		} else {
			// content_indent is already known!
			if spaces < content_indent {
				// If next char is tab, check if it's an illegal tab in indentation!
				if next_b == '\t' {
					// If inside explicit indent or above parent_indent, tab is illegal indentation.
					if has_indent || spaces > parent_indent || spaces == 0 {
						// Check if rest of line is blank or content.
						ws_end := scan_ws_inline_simd(s.bytes, sp_end)
						is_blank_tab := int(ws_end) >= n || is_eol_byte(s.bytes[ws_end])
						if !is_blank_tab || spaces > parent_indent || (has_indent && spaces < content_indent) {
							scanner_emit_error(
								s,
								DIAG_M_YAML_TAB_INDENT,
								scanner_span(s, sp_end, sp_end + 1),
								"yaml.block_scalar_tab_indent",
								"spaces",
								"tab",
								"tab cannot be used as block scalar indentation",
							)
						}
					}
				}
				// Dedented below content_indent: block scalar ends!
				// If next_b is non-comment content and spaces > parent_indent (and !has_content for explicit indent):
				if !has_content && has_indent && spaces > parent_indent && next_b != '#' && next_b != '\t' {
					scanner_emit_error(
						s,
						DIAG_M_YAML_INVALID_BLOCK_INDENT,
						scanner_span(s, line_start, sp_end + 1),
						"yaml.block_insufficient_indent",
						"explicitly indented content",
						"",
						"block scalar content is less indented than its explicit indentation indicator",
					)
				}
				break
			}
		}

		// Emit pending newlines/folding between previous content line and this content line.
		content_start := line_start + u32(content_indent)
		line_end := scan_line_end_simd(s.bytes, content_start)
		curr_more_indented := content_start < line_end &&
			(s.bytes[content_start] == ' ' || s.bytes[content_start] == '\t')

		if !has_content {
			// Leading empty lines before the very first content line are always literal '\n's.
			for _ in u32(0) ..< pending_empty_lines {
				buf_push_byte(&buf, '\n')
			}
			pending_empty_lines = 0
			has_content = true
		} else {
			if style == .Literal {
				buf_push_byte(&buf, '\n')
				for _ in u32(0) ..< pending_empty_lines {
					buf_push_byte(&buf, '\n')
				}
			} else {
				// Folded (`>`) YAML 1.2.2 §8.1.3 rules:
				// - If either previous or current line is more-indented, preserve ALL line breaks.
				// - Otherwise, if there were 0 empty lines between them, fold single break to ' '.
				// - Otherwise, fold the first break and emit each empty line as '\n'.
				if prev_line_more_indented || curr_more_indented {
					buf_push_byte(&buf, '\n')
					for _ in u32(0) ..< pending_empty_lines {
						buf_push_byte(&buf, '\n')
					}
				} else if pending_empty_lines == 0 {
					buf_push_byte(&buf, ' ')
				} else {
					for _ in u32(0) ..< pending_empty_lines {
						buf_push_byte(&buf, '\n')
					}
				}
			}
			pending_empty_lines = 0
		}

		buf_push_bytes(&buf, s.bytes[content_start:line_end])
		prev_line_more_indented = curr_more_indented

		advance_to_same_line(s, line_end)
		last_end_pos = s.pos
		last_end_line = s.line
		if !advance_line_break(s) {
			break
		}
	}

	// Apply chomping to trailing line breaks (YAML 1.2.2 §8.1.1.2).
	switch chomp {
	case .Strip:
		// No trailing newlines.
	case .Clip:
		if has_content {
			buf_push_byte(&buf, '\n')
		}
	case .Keep:
		if has_content {
			buf_push_byte(&buf, '\n')
		}
		for _ in u32(0) ..< pending_empty_lines {
			buf_push_byte(&buf, '\n')
		}
	}

	text, ok := buf_finish(&buf)
	if !ok {
		scanner_emit_oom(s)
		return
	}

	queue_push_back(s, Token{
		span       = scanner_span(s, start, last_end_pos),
		text       = text,
		start_line = start_line,
		end_line   = last_end_line,
		start_col  = start_col,
		kind       = .Scalar,
		style      = style,
		flags      = {.Escaped},
	})
}

// =============================================================================
// Single-Quoted Scalars (`'...'`) — YAML 1.2.2 §7.3.2
// =============================================================================

@(private)
fetch_single_quoted_scalar :: proc(s: ^Scanner) #no_bounds_check {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.in_document = true

	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)

	s.pos += 1 // skip opening '\''
	s.col += 1
	body_start := s.pos

	// Zero-copy fast path: single-line without `''` escape.
	stop := scan_single_quoted_simd(s.bytes, s.pos)
	if int(stop) < n && s.bytes[stop] == '\'' {
		if int(stop) + 1 >= n || s.bytes[stop + 1] != '\'' {
			text := s.src[body_start:stop]
			advance_to_same_line(s, stop)
			s.pos += 1 // closing '\''
			s.col += 1
			if s.flow_level > 0 {
				s.adjacent_value_allowed_at = s.pos
				s.has_adjacent_value_at = true
				s.json_key_just_ended = true
			}
			flags: Token_Flags = {}
			if s.flow_level > 0 {
				flags += {.Flow_Context}
			}
			queue_push_back(s, Token{
				span       = scanner_span(s, start, s.pos),
				text       = text,
				start_line = start_line,
				end_line   = s.line,
				start_col  = start_col,
				kind       = .Scalar,
				style      = .Single_Quoted,
				flags      = flags,
			})
			return
		}
	}

	// Slow path: escaped `''` or multiline folding.
	inline_buf: [256]u8 = ---
	buf: Arena_Byte_Buf
	buf_init(&buf, s.a, inline_buf[:])

	min_cont_indent := s.flow_min_indent if s.flow_level > 0 else (s.indent + 1)
	closed := false

	for int(s.pos) < n && !s.stopped {
		chunk_start := s.pos
		next_stop := scan_single_quoted_simd(s.bytes, s.pos)
		if next_stop > chunk_start {
			buf_push_bytes(&buf, s.bytes[chunk_start:next_stop])
			advance_to_same_line(s, next_stop)
		}
		if int(s.pos) >= n {
			break
		}
		b := s.bytes[s.pos]
		if b == '\'' {
			if int(s.pos) + 1 < n && s.bytes[s.pos + 1] == '\'' {
				buf_push_byte(&buf, '\'')
				s.pos += 2
				s.col += 2
				continue
			}
			s.pos += 1
			s.col += 1
			closed = true
			break
		}
		if is_eol_byte(b) {
			// Trim trailing spaces/tabs from the line before folding.
			buf_trim_trailing_blanks(&buf, 0)
			// Fold line breaks and skip leading indentation on continuation lines.
			breaks: u32 = 0
			for int(s.pos) < n {
				if !advance_line_break(s) {
					break
				}
				breaks += 1
				// Check document markers at col 0 inside multiline quoted scalar!
				if is_doc_marker_at(s.bytes, s.pos, '-') || is_doc_marker_at(s.bytes, s.pos, '.') {
					scanner_emit_error(
						s,
						DIAG_M_YAML_UNTERMINATED_STRING,
						scanner_span(s, start, s.pos),
						"yaml.unterminated_single_quoted",
						"'''",
						"document marker",
						"document marker encountered inside single-quoted scalar",
					)
					s.stopped = false // Allow recovery at doc marker
					break
				}
				// Skip leading spaces, validate continuation indentation.
				sp_end := scan_spaces_simd(s.bytes, s.pos)
				spaces := i32(sp_end - s.pos)
				s.col = spaces
				s.pos = sp_end
				ws_end := scan_ws_inline_simd(s.bytes, s.pos)
				is_blank_line := int(ws_end) >= n || is_eol_byte(s.bytes[ws_end])
				if is_blank_line {
					s.col += i32(ws_end - s.pos)
					s.pos = ws_end
					continue
				}
				// Non-blank continuation line: MUST have spaces >= min_cont_indent!
				if spaces < min_cont_indent {
					scanner_emit_error(
						s,
						DIAG_M_YAML_TAB_INDENT if (int(s.pos) < n && s.bytes[s.pos] == '\t') else DIAG_M_YAML_INVALID_INDENT,
						scanner_span(s, s.pos, min(s.pos + 1, u32(n))),
						"yaml.quoted_indent",
						"indented continuation line",
						"",
						"multiline single-quoted scalar continuation line is insufficiently indented",
					)
				}
				// Skip remaining leading inline whitespace (tabs/spaces) after indentation.
				s.col += i32(ws_end - s.pos)
				s.pos = ws_end
				break
			}
			if breaks == 1 {
				buf_push_byte(&buf, ' ')
			} else if breaks > 1 {
				for _ in u32(1) ..< breaks {
					buf_push_byte(&buf, '\n')
				}
			}
		}
	}

	if !closed {
		scanner_emit_error(
			s,
			DIAG_M_YAML_UNTERMINATED_STRING,
			scanner_span(s, start, s.pos),
			"yaml.unterminated_single_quoted",
			"'''",
			"EOF",
			"unterminated single-quoted scalar",
		)
	}

	if s.flow_level > 0 && closed {
		s.adjacent_value_allowed_at = s.pos
		s.has_adjacent_value_at = true
		s.json_key_just_ended = true
	}

	text, ok := buf_finish(&buf)
	if !ok {
		scanner_emit_oom(s)
		return
	}

	flags: Token_Flags = {.Escaped}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}
	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		text       = text,
		start_line = start_line,
		end_line   = s.line,
		start_col  = start_col,
		kind       = .Scalar,
		style      = .Single_Quoted,
		flags      = flags,
	})
}

// =============================================================================
// Double-Quoted Scalars (`"..."`) — YAML 1.2.2 §7.3.1 & §5.7 Escapes
// =============================================================================

@(private)
fetch_double_quoted_scalar :: proc(s: ^Scanner) #no_bounds_check {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.in_document = true

	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)

	s.pos += 1 // skip opening '"'
	s.col += 1
	body_start := s.pos

	// Zero-copy fast path: single-line without escapes or control bytes.
	stop := scan_double_quoted_simd(s.bytes, s.pos)
	if int(stop) < n && s.bytes[stop] == '"' {
		text := s.src[body_start:stop]
		advance_to_same_line(s, stop)
		s.pos += 1 // closing '"'
		s.col += 1
		if s.flow_level > 0 {
			s.adjacent_value_allowed_at = s.pos
			s.has_adjacent_value_at = true
			s.json_key_just_ended = true
		}
		flags: Token_Flags = {}
		if s.flow_level > 0 {
			flags += {.Flow_Context}
		}
		queue_push_back(s, Token{
			span       = scanner_span(s, start, s.pos),
			text       = text,
			start_line = start_line,
			end_line   = s.line,
			start_col  = start_col,
			kind       = .Scalar,
			style      = .Double_Quoted,
			flags      = flags,
		})
		return
	}

	// Slow path: escapes, multiline folding, or control chars.
	inline_buf: [256]u8 = ---
	buf: Arena_Byte_Buf
	buf_init(&buf, s.a, inline_buf[:])

	min_cont_indent := s.flow_min_indent if s.flow_level > 0 else (s.indent + 1)
	closed := false
	// Track byte length in buf up to which whitespace was produced by escapes (must NOT be trimmed at line fold!).
	escaped_ws_floor: u32 = 0

	for int(s.pos) < n && !s.stopped {
		chunk_start := s.pos
		next_stop := scan_double_quoted_simd(s.bytes, s.pos)
		if next_stop > chunk_start {
			buf_push_bytes(&buf, s.bytes[chunk_start:next_stop])
			advance_to_same_line(s, next_stop)
		}
		if int(s.pos) >= n {
			break
		}
		b := s.bytes[s.pos]
		if b == '"' {
			s.pos += 1
			s.col += 1
			closed = true
			break
		}
		if b == '\\' {
			esc_start := s.pos
			s.pos += 1
			s.col += 1
			if int(s.pos) >= n {
				scanner_emit_error(
					s,
					DIAG_M_YAML_UNTERMINATED_STRING,
					scanner_span(s, esc_start, s.pos),
					"yaml.unterminated_escape",
					"escape sequence",
					"EOF",
					"unterminated escape sequence in double-quoted scalar",
				)
				break
			}
			eb := s.bytes[s.pos]
			// Escaped line break: `\<LF>`, `\<CRLF>`, `\<CR>` — consumes break + leading ws on next line!
			if is_eol_byte(eb) {
				advance_line_break(s)
				if is_doc_marker_at(s.bytes, s.pos, '-') || is_doc_marker_at(s.bytes, s.pos, '.') {
					scanner_emit_error(
						s,
						DIAG_M_YAML_UNTERMINATED_STRING,
						scanner_span(s, start, s.pos),
						"yaml.unterminated_double_quoted",
						"\"\"\"",
						"document marker",
						"document marker encountered inside double-quoted scalar",
					)
					break
				}
				sp_end := scan_spaces_simd(s.bytes, s.pos)
				spaces := i32(sp_end - s.pos)
				s.col = spaces
				s.pos = sp_end
				ws_end := scan_ws_inline_simd(s.bytes, s.pos)
				if int(ws_end) < n && !is_eol_byte(s.bytes[ws_end]) && spaces < min_cont_indent {
					scanner_emit_error(
						s,
						DIAG_M_YAML_TAB_INDENT if (int(s.pos) < n && s.bytes[s.pos] == '\t') else DIAG_M_YAML_INVALID_INDENT,
						scanner_span(s, s.pos, min(s.pos + 1, u32(n))),
						"yaml.quoted_indent",
						"indented continuation line",
						"",
						"escaped continuation line in double-quoted scalar is insufficiently indented",
					)
				}
				s.col += i32(ws_end - s.pos)
				s.pos = ws_end
				escaped_ws_floor = buf.len
				continue
			}

			s.pos += 1
			s.col += 1
			switch eb {
			case '0':
				buf_push_byte(&buf, 0x00)
			case 'a':
				buf_push_byte(&buf, 0x07)
			case 'b':
				buf_push_byte(&buf, 0x08)
			case 't', '\t':
				buf_push_byte(&buf, 0x09)
			case 'n':
				buf_push_byte(&buf, 0x0A)
			case 'v':
				buf_push_byte(&buf, 0x0B)
			case 'f':
				buf_push_byte(&buf, 0x0C)
			case 'r':
				buf_push_byte(&buf, 0x0D)
			case 'e':
				buf_push_byte(&buf, 0x1B)
			case ' ':
				buf_push_byte(&buf, ' ')
			case '"':
				buf_push_byte(&buf, '"')
			case '/':
				buf_push_byte(&buf, '/')
			case '\\':
				buf_push_byte(&buf, '\\')
			case 'N':
				buf_push_rune(&buf, rune(0x0085))
			case '_':
				buf_push_rune(&buf, rune(0x00A0))
			case 'L':
				buf_push_rune(&buf, rune(0x2028))
			case 'P':
				buf_push_rune(&buf, rune(0x2029))
			case 'x':
				cp, ok := parse_hex_digits(s.bytes, s.pos, 2)
				if !ok {
					scanner_emit_error(
						s,
						DIAG_M_YAML_INVALID_UNICODE_ESCAPE,
						scanner_span(s, esc_start, min(s.pos + 2, u32(n))),
						"yaml.invalid_hex_escape",
						"2 hex digits",
						"",
						"invalid \\xXX escape sequence",
					)
				} else {
					s.pos += 2
					s.col += 2
					buf_push_rune(&buf, rune(cp))
				}
			case 'u':
				cp, ok := parse_hex_digits(s.bytes, s.pos, 4)
				if !ok {
					scanner_emit_error(
						s,
						DIAG_M_YAML_INVALID_UNICODE_ESCAPE,
						scanner_span(s, esc_start, min(s.pos + 4, u32(n))),
						"yaml.invalid_unicode_escape",
						"4 hex digits",
						"",
						"invalid \\uXXXX escape sequence",
					)
				} else {
					s.pos += 4
					s.col += 4
					if cp >= 0xD800 && cp <= 0xDFFF {
						scanner_emit_error(
							s,
							DIAG_M_YAML_LONE_SURROGATE,
							scanner_span(s, esc_start, s.pos),
							"yaml.lone_surrogate",
							"valid Unicode scalar value",
							"",
							"UTF-16 surrogate code point is not allowed in YAML \\u escape",
						)
						buf_push_rune(&buf, utf8.RUNE_ERROR)
					} else {
						buf_push_rune(&buf, rune(cp))
					}
				}
			case 'U':
				cp, ok := parse_hex_digits(s.bytes, s.pos, 8)
				if !ok {
					scanner_emit_error(
						s,
						DIAG_M_YAML_INVALID_UNICODE_ESCAPE,
						scanner_span(s, esc_start, min(s.pos + 8, u32(n))),
						"yaml.invalid_unicode_escape",
						"8 hex digits",
						"",
						"invalid \\UXXXXXXXX escape sequence",
					)
				} else {
					s.pos += 8
					s.col += 8
					if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
						code := DIAG_M_YAML_LONE_SURROGATE if (cp >= 0xD800 && cp <= 0xDFFF) else DIAG_M_YAML_INVALID_UNICODE_ESCAPE
						scanner_emit_error(
							s,
							code,
							scanner_span(s, esc_start, s.pos),
							"yaml.invalid_unicode_cp",
							"valid Unicode scalar value",
							"",
							"out-of-range or surrogate code point in \\U escape",
						)
						buf_push_rune(&buf, utf8.RUNE_ERROR)
					} else {
						buf_push_rune(&buf, rune(cp))
					}
				}
			case:
				scanner_emit_error(
					s,
					DIAG_M_YAML_INVALID_ESCAPE,
					scanner_span(s, esc_start, s.pos),
					"yaml.invalid_escape",
					"valid YAML escape",
					s.src[esc_start:s.pos],
					"unknown escape sequence in double-quoted scalar",
				)
			}
			escaped_ws_floor = buf.len
			continue
		}
		if is_eol_byte(b) {
			// Trim unescaped trailing spaces/tabs before folding.
			buf_trim_trailing_blanks(&buf, escaped_ws_floor)
			breaks: u32 = 0
			hit_doc_marker := false
			for int(s.pos) < n {
				if !advance_line_break(s) {
					break
				}
				breaks += 1
				if is_doc_marker_at(s.bytes, s.pos, '-') || is_doc_marker_at(s.bytes, s.pos, '.') {
					scanner_emit_error(
						s,
						DIAG_M_YAML_UNTERMINATED_STRING,
						scanner_span(s, start, s.pos),
						"yaml.unterminated_double_quoted",
						"'\"'",
						"document marker",
						"document marker encountered inside double-quoted scalar",
					)
					hit_doc_marker = true
					break
				}
				sp_end := scan_spaces_simd(s.bytes, s.pos)
				spaces := i32(sp_end - s.pos)
				s.col = spaces
				s.pos = sp_end
				ws_end := scan_ws_inline_simd(s.bytes, s.pos)
				is_blank_line := int(ws_end) >= n || is_eol_byte(s.bytes[ws_end])
				if is_blank_line {
					s.col += i32(ws_end - s.pos)
					s.pos = ws_end
					continue
				}
				if spaces < min_cont_indent {
					scanner_emit_error(
						s,
						DIAG_M_YAML_TAB_INDENT if (int(s.pos) < n && s.bytes[s.pos] == '\t') else DIAG_M_YAML_INVALID_INDENT,
						scanner_span(s, s.pos, min(s.pos + 1, u32(n))),
						"yaml.quoted_indent",
						"indented continuation line",
						"",
						"multiline double-quoted scalar continuation line is insufficiently indented",
					)
				}
				s.col += i32(ws_end - s.pos)
				s.pos = ws_end
				break
			}
			if hit_doc_marker {
				break
			}
			if breaks == 1 {
				buf_push_byte(&buf, ' ')
			} else if breaks > 1 {
				for _ in u32(1) ..< breaks {
					buf_push_byte(&buf, '\n')
				}
			}
			escaped_ws_floor = buf.len
			continue
		}
		if b == '\t' {
			buf_push_byte(&buf, '\t')
			s.pos += 1
			s.col += 1
			continue
		}
		// Unescaped control character (< 0x20, excluding \t/\n/\r).
		scanner_emit_error(
			s,
			DIAG_M_YAML_INVALID_CONTROL_CHAR,
			scanner_span(s, s.pos, s.pos + 1),
			"yaml.control_char",
			"escaped control character",
			"",
			"unescaped control character inside double-quoted scalar",
		)
		s.pos += 1
		s.col += 1
	}

	if !closed {
		scanner_emit_error(
			s,
			DIAG_M_YAML_UNTERMINATED_STRING,
			scanner_span(s, start, s.pos),
			"yaml.unterminated_double_quoted",
			"'\"'",
			"EOF",
			"unterminated double-quoted scalar",
		)
	}

	if s.flow_level > 0 && closed {
		s.adjacent_value_allowed_at = s.pos
		s.has_adjacent_value_at = true
		s.json_key_just_ended = true
	}

	text, ok := buf_finish(&buf)
	if !ok {
		scanner_emit_oom(s)
		return
	}

	flags: Token_Flags = {.Escaped}
	if s.flow_level > 0 {
		flags += {.Flow_Context}
	}
	queue_push_back(s, Token{
		span       = scanner_span(s, start, s.pos),
		text       = text,
		start_line = start_line,
		end_line   = s.line,
		start_col  = start_col,
		kind       = .Scalar,
		style      = .Double_Quoted,
		flags      = flags,
	})
}

// =============================================================================
// Plain Scalars — YAML 1.2.2 §7.3.3 (Zero-Copy Single-Line Fast Path!)
// =============================================================================

@(private)
fetch_plain_scalar :: proc(s: ^Scanner) #no_bounds_check {
	save_simple_key(s)
	s.simple_key_allowed = false
	s.json_key_just_ended = false
	s.in_document = true

	start := s.pos
	start_line := s.line
	start_col := s.col
	n := len(s.bytes)
	in_flow := s.flow_level > 0
	min_indent := s.flow_min_indent if in_flow else (s.indent + 1)

	inline_buf: [256]u8 = ---
	buf: Arena_Byte_Buf
	buf_init(&buf, s.a, inline_buf[:])
	multiline := false

	end_pos := start
	end_line := start_line
	first_line_end := start

	for int(s.pos) < n && !s.stopped {
		// Scan non-blank plain content on current line until terminator or EOL.
		line_seg_start := s.pos
		ws_start := s.pos
		have_pending_ws := false
		// For first line, track if we can still stay zero-copy!
		for int(s.pos) < n {
			stop, has_non_ascii := scan_plain_stop_simd(s.bytes, s.pos, in_flow)
			if stop > s.pos {
				// Check for embedded UTF-8 BOM only when NEON saw a non-ASCII byte (>= 0x80).
				if has_non_ascii && stop - s.pos >= 3 {
					for bi := s.pos; bi + 3 <= stop; bi += 1 {
						if s.bytes[bi] == 0xEF && s.bytes[bi + 1] == 0xBB && s.bytes[bi + 2] == 0xBF {
							scanner_emit_error(
								s,
								DIAG_M_YAML_INVALID_BOM,
								scanner_span(s, bi, bi + 3),
								"yaml.bom_in_plain",
								"",
								"UTF-8 BOM",
								"UTF-8 BOM is not allowed inside a plain scalar",
							)
							break
						}
					}
				}
				if multiline {
					if have_pending_ws {
						buf_push_bytes(&buf, s.bytes[ws_start:s.pos])
						have_pending_ws = false
					}
					buf_push_bytes(&buf, s.bytes[s.pos:stop])
				} else {
					have_pending_ws = false
				}
				if has_non_ascii {
					advance_to_same_line(s, stop)
				} else {
					s.col += i32(stop - s.pos)
					s.pos = stop
				}
				end_pos = s.pos
				end_line = s.line
			}

			if int(s.pos) >= n {
				break
			}
			b := s.bytes[s.pos]

			// Flow indicators end plain scalar in flow context.
			if in_flow && is_flow_indicator(b) {
				break
			}

			// `:` ends plain scalar iff followed by EOF, blank, EOL, or (in flow) flow indicator.
			if b == ':' {
				nb, has_nb := peek_byte(s, 1)
				if !has_nb || !is_plain_safe(nb, in_flow) {
					break
				}
				if multiline {
					if have_pending_ws {
						buf_push_bytes(&buf, s.bytes[ws_start:s.pos])
						have_pending_ws = false
					}
					buf_push_byte(&buf, ':')
				} else {
					have_pending_ws = false
				}
				s.pos += 1
				s.col += 1
				end_pos = s.pos
				end_line = s.line
				continue
			}

			// `#` ends plain scalar ONLY when preceded by whitespace!
			if b == '#' {
				if have_pending_ws {
					break
				}
				if multiline {
					buf_push_byte(&buf, '#')
				}
				s.pos += 1
				s.col += 1
				end_pos = s.pos
				end_line = s.line
				continue
			}

			// Inline whitespace: defer emitting until we see more plain content on this line.
			if is_blank_byte(b) {
				if !have_pending_ws {
					ws_start = s.pos
					have_pending_ws = true
				}
				ws_end := scan_ws_inline_simd(s.bytes, s.pos)
				s.col += i32(ws_end - s.pos)
				s.pos = ws_end
				continue
			}

			// Line break ends the current line.
			break
		}

		if !multiline {
			first_line_end = end_pos
		}

		// Stop if we did NOT hit a line break (e.g. hit `:`, `#`, flow indicator, or EOF).
		if int(s.pos) >= n || !is_eol_byte(s.bytes[s.pos]) {
			break
		}

		// Probe ahead across line breaks/empty lines to see if plain scalar continues!
		save_pos := s.pos
		save_line := s.line
		save_col := s.col

		breaks: u32 = 0
		continues := false
		for int(s.pos) < n {
			if !advance_line_break(s) {
				break
			}
			breaks += 1
			// Document markers (or BOM followed by document marker) at col 0 terminate plain scalars!
			if is_doc_marker_at(s.bytes, s.pos, '-') || is_doc_marker_at(s.bytes, s.pos, '.') {
				break
			}
			if is_bom_at(s.bytes, s.pos) {
				after_bom := s.pos + 3
				if is_doc_marker_at(s.bytes, after_bom, '-') ||
				   is_doc_marker_at(s.bytes, after_bom, '.') ||
				   (int(after_bom) < n && s.bytes[after_bom] == '%') {
					break
				}
			}
			// Skip leading spaces.
			sp_end := scan_spaces_simd(s.bytes, s.pos)
			spaces := i32(sp_end - s.pos)
			s.col = spaces
			s.pos = sp_end
			ws_end := scan_ws_inline_simd(s.bytes, s.pos)
			// Blank line? Keep scanning for more lines.
			if int(ws_end) >= n || is_eol_byte(s.bytes[ws_end]) {
				s.col += i32(ws_end - s.pos)
				s.pos = ws_end
				continue
			}
			// Comment line terminates plain scalar (comments cannot appear inside multiline plain scalar!).
			if s.bytes[ws_end] == '#' {
				break
			}
			// Insufficient indentation terminates plain scalar!
			if spaces < min_indent {
				break
			}
			// Skip remaining leading inline whitespace (tabs/spaces after valid indent).
			s.col += i32(ws_end - s.pos)
			s.pos = ws_end

			// Check if first non-ws char on continuation line can continue a plain scalar!
			nb := s.bytes[s.pos]
			if in_flow && is_flow_indicator(nb) {
				break
			}
			if nb == ':' {
				n2, has_n2 := peek_byte(s, 1)
				if !has_n2 || !is_plain_safe(n2, in_flow) {
					break
				}
			}
			// At column 0 (when root indent == -1), `- ` or `? ` starts a new block collection.
			if !in_flow && s.col == 0 && (nb == '-' || nb == '?') {
				n2, has_n2 := peek_byte(s, 1)
				if !has_n2 || is_blank_or_eol(n2) {
					break
				}
			}
			continues = true
			break
		}

		if !continues {
			// Restore cursor to right after the trailing spaces/before the EOL so comments/next tokens
			// are scanned cleanly by scan_to_next_token!
			s.pos = save_pos
			s.line = save_line
			s.col = save_col
			break
		}

		// Plain scalar continues on the next line! Switch to arena buffer if this is line 2.
		if !multiline {
			multiline = true
			buf_push_bytes(&buf, s.bytes[start:first_line_end])
		}
		if breaks == 1 {
			buf_push_byte(&buf, ' ')
		} else if breaks > 1 {
			for _ in u32(1) ..< breaks {
				buf_push_byte(&buf, '\n')
			}
		}
		// Mark that simple_key is allowed on next line if flow_level == 0 (since we crossed a line break,
		// stale_simple_keys will invalidate this multiline plain scalar as a simple key!).
		_ = line_seg_start
	}

	// If we stopped at a comment or whitespace after trailing ws, rewind pos isn't needed:
	// scan_to_next_token will handle the comment/EOL. Wait: if we saw `#` after whitespace on the same line,
	// make sure s.saw_ws_before_token will be true (actually if pos points at `#`, scan_to_next_token resets
	// saw_ws_before_token to (col == 0)! So if pos is at `#`, let's rewind s.pos back to end_pos so
	// scan_to_next_token sees the whitespace before `#`!).
	if int(s.pos) < n && s.bytes[s.pos] == '#' && end_pos < s.pos {
		// Rewind to end_pos (same line) so scan_to_next_token sees the whitespace separating scalar and `#`!
		s.col -= i32(s.pos - end_pos)
		s.pos = end_pos
	}

	text: string
	flags: Token_Flags = {}
	if in_flow {
		flags += {.Flow_Context}
	}
	if !multiline {
		text = s.src[start:first_line_end]
	} else {
		ok: bool
		text, ok = buf_finish(&buf)
		if !ok {
			scanner_emit_oom(s)
			return
		}
		flags += {.Escaped}
	}

	queue_push_back(s, Token{
		span       = scanner_span(s, start, end_pos),
		text       = text,
		start_line = start_line,
		end_line   = end_line,
		start_col  = start_col,
		kind       = .Scalar,
		style      = .Plain,
		flags      = flags,
	})
}
