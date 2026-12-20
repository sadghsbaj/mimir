#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:unicode/utf8"
import "mimir:span"
import "mimir:syntax"

// Syntactic kind of a source comment.
Comment_Kind :: enum u8 {
	Line              = 0,
	Single_Line_Block = 1,
	Multi_Line_Block  = 2,
	Html_Close        = 3,
	Html_Open         = 4,
}

// Attachment position relative to the anchor token offset in Trivia_Comment.attached_to.
Comment_Position :: enum u8 {
	Leading  = 0,
	Trailing = 1,
}

// Recognized semantic/bundler/tool annotation inside a comment.
Comment_Annotation :: enum u8 {
	None                        = 0,
	Legal,
	Jsdoc,
	Jsdoc_Legal,
	Pure,
	Pure_Not_Applied,
	No_Side_Effects,
	No_Side_Effects_Not_Applied,
	Webpack,
	Vite,
	Turbopack,
	Coverage_Ignore,
	Coverage_Ignore_File,
	Property_Key,
}

// Compact 24-byte comment record emitted by Trivia_Builder in source order.
Trivia_Comment :: struct {
	span:        span.Span,
	attached_to: u32,
	kind:        Comment_Kind,
	position:    Comment_Position,
	flags:       syntax.Comment_Flags,
	annotation:  Comment_Annotation,
	_pad:        [4]u8,
}

#assert(size_of(Trivia_Comment) == 24 && align_of(Trivia_Comment) == 8)

// Ranges of @__PURE__ (index 0) and @__NO_SIDE_EFFECTS__ (index 1) comments before current token.
// ends[i] == 0 indicates no annotation is active; non-zero stores exclusive end index (1..=N).
// `ends` is placed first so it sits at bytes 56..63 (Cache Line 0, 8-byte aligned) inside Lexer.
Annotation_Comments :: struct {
	ends:   [2]u32,
	starts: [2]u32,
}

// POD checkpoint state saved/restored across speculative parser lookahead.
Trivia_Checkpoint :: struct {
	comments_len:              int,
	irregular_whitespaces_len: int,
	token_comments_start:      u32,
	previous_token:            Token,
	annotation_comments:       Annotation_Comments,
}

// Tracks comments, comment attachment, annotations, and irregular whitespace spans.
// Hot per-token fields (`previous_token`, `token_comments_start`, `annotation_comments.ends`) are
// placed first so they fit inside Cache Line 0 of `Lexer`.
Trivia_Builder :: struct {
	previous_token:        Token,
	token_comments_start:  u32,
	annotation_comments:   Annotation_Comments,
	processed:             int,
	comments:              [dynamic]Trivia_Comment,
	irregular_whitespaces: [dynamic]span.Span,
	skip_trivia:           bool,
}

// Initialize tb without allocating; backing arrays grow lazily on first comment/irregular whitespace.
trivia_init :: proc "contextless" (
	tb: ^Trivia_Builder,
	allocator: mem.Allocator,
	skip_trivia := false,
) {
	tb^ = Trivia_Builder{
		previous_token = Token{kind = .Undetermined},
		skip_trivia    = skip_trivia,
	}
	tb.comments.allocator = allocator
	tb.irregular_whitespaces.allocator = allocator
}

// Release all dynamic buffers owned by tb and zero it.
trivia_destroy :: proc(tb: ^Trivia_Builder) {
	if tb == nil {
		return
	}
	delete(tb.comments)
	delete(tb.irregular_whitespaces)
	tb^ = {}
}

// Return the content span (excluding delimiters `//`, `/* */`, `<!--`, `-->`) of c.
@(require_results)
comment_content_span :: #force_inline proc "contextless" (c: Trivia_Comment) -> span.Span {
	switch c.kind {
	case .Line:
		start := min(c.span.start + 2, c.span.end)
		return span.from_bounds(start, c.span.end)
	case .Single_Line_Block, .Multi_Line_Block:
		start := min(c.span.start + 2, c.span.end)
		end := c.span.end - 2 if c.span.end >= start + 2 else start
		return span.from_bounds(start, end)
	case .Html_Open:
		start := min(c.span.start + 4, c.span.end)
		return span.from_bounds(start, c.span.end)
	case .Html_Close:
		start := min(c.span.start + 3, c.span.end)
		return span.from_bounds(start, c.span.end)
	}
	return c.span
}

// Return true iff c is a line-style comment (`//`, `<!--`, `-->`).
@(require_results)
comment_is_line :: #force_inline proc "contextless" (c: Trivia_Comment) -> bool {
	return c.kind == .Line || c.kind == .Html_Open || c.kind == .Html_Close
}

// Return true iff c is a block comment (`/* ... */`).
@(require_results)
comment_is_block :: #force_inline proc "contextless" (c: Trivia_Comment) -> bool {
	return c.kind == .Single_Line_Block || c.kind == .Multi_Line_Block
}

// Capture trivia state at a token boundary.
@(require_results)
trivia_checkpoint :: #force_inline proc "contextless" (tb: ^Trivia_Builder) -> Trivia_Checkpoint {
	return Trivia_Checkpoint{
		comments_len              = len(tb.comments),
		irregular_whitespaces_len = len(tb.irregular_whitespaces),
		token_comments_start      = tb.token_comments_start,
		previous_token            = tb.previous_token,
		annotation_comments       = tb.annotation_comments,
	}
}

// Rewind trivia state back to cp, discarding comments and irregular whitespace lexed after cp.
trivia_rewind :: proc(tb: ^Trivia_Builder, cp: Trivia_Checkpoint) {
	if len(tb.comments) > cp.comments_len {
		resize(&tb.comments, cp.comments_len)
	}
	if len(tb.irregular_whitespaces) > cp.irregular_whitespaces_len {
		resize(&tb.irregular_whitespaces, cp.irregular_whitespaces_len)
	}
	tb.token_comments_start = cp.token_comments_start
	tb.processed = len(tb.comments)
	tb.previous_token = cp.previous_token
	tb.annotation_comments = cp.annotation_comments
	if tb.annotation_comments.ends[0] != 0 || tb.annotation_comments.ends[1] != 0 {
		_unapply_annotation_comments(tb)
	}
}

// Resume trivia state after cp while retaining comments already collected.
trivia_resume :: proc "contextless" (tb: ^Trivia_Builder, cp: Trivia_Checkpoint) {
	tb.processed = len(tb.comments)
	tb.previous_token = cp.previous_token
	tb.annotation_comments = cp.annotation_comments
	if tb.annotation_comments.ends[0] != 0 || tb.annotation_comments.ends[1] != 0 {
		cur_len := u32(len(tb.comments))
		cp_len := u32(cp.comments_len)
		for idx in 0 ..< 2 {
			if tb.annotation_comments.ends[idx] != 0 {
				tb.annotation_comments.starts[idx] = tb.annotation_comments.starts[idx] + cur_len - cp_len
				tb.annotation_comments.ends[idx] = tb.annotation_comments.ends[idx] + cur_len - cp_len
			}
		}
		_unapply_annotation_comments(tb)
	}
}

// Clear active per-token annotation ranges before lexing the next token.
trivia_clear_annotations :: #force_inline proc "contextless" (tb: ^Trivia_Builder) {
	if intrinsics.unlikely(tb.annotation_comments.ends != {}) {
		tb.annotation_comments.ends = {}
	}
}

// Return the active @__PURE__ comment range [start, end) preceding the previous token, if any.
@(require_results)
trivia_previous_token_pure_comments :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
) -> (
	start, end: u32,
	ok: bool,
) {
	if tb.annotation_comments.ends[0] == 0 {
		return 0, 0, false
	}
	return tb.annotation_comments.starts[0], tb.annotation_comments.ends[0], true
}

// Return the active @__NO_SIDE_EFFECTS__ comment range [start, end) preceding the previous token, if any.
@(require_results)
trivia_previous_token_no_side_effects_comments :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
) -> (
	start, end: u32,
	ok: bool,
) {
	if tb.annotation_comments.ends[1] == 0 {
		return 0, 0, false
	}
	return tb.annotation_comments.starts[1], tb.annotation_comments.ends[1], true
}

// Mark @__PURE__ comments in [start, end) as applied by the parser.
trivia_mark_pure_comments_applied :: proc "contextless" (tb: ^Trivia_Builder, start, end: u32) {
	hi := min(int(end), len(tb.comments))
	for i in int(start) ..< hi {
		if tb.comments[i].annotation == .Pure_Not_Applied {
			tb.comments[i].annotation = .Pure
		}
	}
}

// Mark @__NO_SIDE_EFFECTS__ comments in [start, end) as applied by the parser.
trivia_mark_no_side_effects_comments_applied :: proc "contextless" (
	tb: ^Trivia_Builder,
	start, end: u32,
) {
	hi := min(int(end), len(tb.comments))
	for i in int(start) ..< hi {
		if tb.comments[i].annotation == .No_Side_Effects_Not_Applied {
			tb.comments[i].annotation = .No_Side_Effects
		}
	}
}

// Record an irregular whitespace span (host coordinates) unless skip_trivia is set.
trivia_add_irregular_whitespace :: proc "contextless" (tb: ^Trivia_Builder, host_start, host_end: u32) {
	if tb.skip_trivia {
		return
	}
	_push_irregular_whitespace(tb, span.from_bounds(host_start, host_end))
}

@(private = "file", cold)
_push_irregular_whitespace :: #force_no_inline proc "contextless" (tb: ^Trivia_Builder, s: span.Span) {
	context = runtime.default_context()
	_, _ = append(&tb.irregular_whitespaces, s)
}

// Record a line comment (//, <!--, -->) with host coordinates and update pending attachment state.
trivia_add_line_comment :: proc "contextless" (
	tb: ^Trivia_Builder,
	host_start, host_end: u32,
	base_offset: u32,
	kind: Comment_Kind,
	has_legal_tag: bool,
	source_text: string,
	pending: ^Pending_Flags,
) #no_bounds_check {
	if tb.skip_trivia {
		pending^ += {.Saw_Newline, .Saw_Newline_For_Comment}
		return
	}

	c := Trivia_Comment{
		span = span.from_bounds(host_start, host_end),
		kind = kind,
	}
	prefix_len: u32 = 2
	if intrinsics.unlikely(kind != .Line) {
		prefix_len = 4 if kind == .Html_Open else 3
	}
	local_start := min(host_start + prefix_len, host_end) - base_offset
	local_end := host_end - base_offset
	content_str := source_text[local_start:local_end]
	content_bytes := transmute([]u8)content_str

	c.annotation = comment_content(content_bytes, false, has_legal_tag, content_str)

	prec_nl := .Saw_Newline_For_Comment in pending^
	is_triple := kind == .Line && len(content_bytes) > 0 && content_bytes[0] == '/'
	flag_bits :=
		(u8(1) << u8(syntax.Comment_Flag.Followed_By_Newline)) |
		(u8(prec_nl) << u8(syntax.Comment_Flag.Preceded_By_Newline)) |
		(u8(is_triple) << u8(syntax.Comment_Flag.Is_Triple_Slash))
	c.flags = transmute(syntax.Comment_Flags)flag_bits

	becomes_trailing := _should_be_treated_as_trailing_comment(tb, pending^) && !_should_stay_leading(c)
	pending^ += {.Saw_Newline, .Saw_Newline_For_Comment}

	_push_comment(tb, c)
	if becomes_trailing {
		_attach_pending_comments(tb, .Trailing, tb.previous_token.end, len(tb.comments), pending)
	} else {
		pending^ += {.Has_Pending_Comments}
	}
}

// Record a block comment (/* ... */) with host coordinates and update pending attachment state.
trivia_add_block_comment :: proc "contextless" (
	tb: ^Trivia_Builder,
	host_start, host_end: u32,
	base_offset: u32,
	kind: Comment_Kind,
	has_legal_tag: bool,
	source_text: string,
	pending: ^Pending_Flags,
) #no_bounds_check {
	if tb.skip_trivia {
		pending^ -= {.Saw_Newline_For_Comment}
		return
	}

	c := Trivia_Comment{
		span = span.from_bounds(host_start, host_end),
		kind = kind,
	}
	content_start := min(host_start + 2, host_end)
	content_end := host_end - 2 if host_end >= content_start + 2 else content_start
	local_start := content_start - base_offset
	local_end := content_end - base_offset
	content_str := source_text[local_start:local_end]
	content_bytes := transmute([]u8)content_str

	c.annotation = comment_content(content_bytes, true, has_legal_tag, content_str)

	prec_nl := .Saw_Newline_For_Comment in pending^
	is_jsdoc := (u8(c.annotation) - u8(Comment_Annotation.Jsdoc)) <= 1
	flag_bits :=
		(u8(is_jsdoc) << u8(syntax.Comment_Flag.Is_Jsdoc)) |
		(u8(prec_nl) << u8(syntax.Comment_Flag.Preceded_By_Newline))
	c.flags = transmute(syntax.Comment_Flags)flag_bits

	pending^ -= {.Saw_Newline_For_Comment}

	_push_comment(tb, c)
	pending^ += {.Has_Pending_Comments}
}

// Handle a newline encountered between tokens (attaches trailing block comments on the same line).
trivia_handle_newline :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
	pending: ^Pending_Flags,
) {
	if intrinsics.unlikely(.Has_Pending_Comments in pending^) {
		_handle_newline_with_comments(tb, pending)
	}
	pending^ += {.Saw_Newline, .Saw_Newline_For_Comment}
}

// Attach any pending comments to token or previous_token and advance previous_token.
trivia_handle_token :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
	tok: Token,
	pending: Pending_Flags,
) {
	if intrinsics.unlikely(.Has_Pending_Comments in pending) {
		_attach_pending_comments_to_token(tb, tok)
	}
	tb.previous_token = tok
}

// Fast-path update of previous_token when no comments are pending.
trivia_set_previous_token :: #force_inline proc "contextless" (tb: ^Trivia_Builder, tok: Token) {
	tb.previous_token = tok
}

// Classify comment content (bytes excluding delimiters) into Comment_Annotation.
@(require_results)
comment_content :: proc "contextless" (
	bytes: []u8,
	is_block: bool,
	has_legal_tag: bool,
	content_str: string,
) -> Comment_Annotation {
	if len(bytes) == 0 {
		return .None
	}

	first := bytes[0]
	if first == '!' {
		return .Legal
	}
	if first == '*' && is_block {
		all_stars := true
		for i := 1; i < len(bytes); i += 1 {
			if bytes[i] != '*' {
				all_stars = false
				break
			}
		}
		if all_stars {
			return .None
		}
		return .Jsdoc_Legal if has_legal_tag else .Jsdoc
	}

	start := 0
	for start < len(bytes) && (COMMENT_BYTE_LUT[bytes[start]] & COMMENT_BYTE_WS) != 0 {
		start += 1
	}
	if start >= len(bytes) {
		return .None
	}

	first_non_ws := bytes[start]
	if (COMMENT_BYTE_LUT[first_non_ws] & COMMENT_BYTE_ANN) != 0 {
		if ann, matched := _annotation_content(bytes, start, content_str); matched {
			return ann
		}
	}

	return .Legal if has_legal_tag else .None
}

// --- Internal helpers ---

@(private = "file")
COMMENT_BYTE_WS :: u8(1 << 0)

@(private = "file")
COMMENT_BYTE_ANN :: u8(1 << 1)

// 256-byte LUT classifying ASCII comment trim whitespace and bytes that can start a comment annotation.
@(private = "file", rodata)
COMMENT_BYTE_LUT := [256]u8{
	' '           = COMMENT_BYTE_WS,
	'\t'          = COMMENT_BYTE_WS,
	'\n'          = COMMENT_BYTE_WS,
	'\r'          = COMMENT_BYTE_WS,
	'\f'          = COMMENT_BYTE_WS,
	'@'           = COMMENT_BYTE_ANN,
	'#'           = COMMENT_BYTE_ANN,
	'w'           = COMMENT_BYTE_ANN,
	't'           = COMMENT_BYTE_ANN,
	'v'           = COMMENT_BYTE_ANN,
	'c'           = COMMENT_BYTE_ANN,
	'n'           = COMMENT_BYTE_ANN,
	'i'           = COMMENT_BYTE_ANN,
	0x80 ..= 0xFF = COMMENT_BYTE_ANN,
}

#assert(u8(Comment_Annotation.Jsdoc_Legal) == u8(Comment_Annotation.Jsdoc) + 1)
#assert(u8(Comment_Annotation.Pure_Not_Applied) == u8(Comment_Annotation.Pure) + 1)
#assert(u8(Comment_Annotation.No_Side_Effects_Not_Applied) == u8(Comment_Annotation.No_Side_Effects) + 1)

@(private = "file")
_push_comment :: #force_inline proc "contextless" (tb: ^Trivia_Builder, c: Trivia_Comment) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(&tb.comments)
	cur_len := raw.len
	_set_annotation_flags(tb, c.annotation, cur_len)
	if intrinsics.likely(cur_len < raw.cap) {
		([^]Trivia_Comment)(raw.data)[cur_len] = c
		raw.len = cur_len + 1
		return
	}
	_push_comment_grow(tb, c)
}

@(private = "file", cold)
_push_comment_grow :: #force_no_inline proc "contextless" (tb: ^Trivia_Builder, c: Trivia_Comment) {
	context = runtime.default_context()
	_, _ = non_zero_append(&tb.comments, c)
}

@(private = "file")
_set_annotation_flags :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
	ann: Comment_Annotation,
	index: int,
) {
	idx := u32(index)
	next := idx + 1
	raw_ann := u8(ann)
	is_pure := (raw_ann - u8(Comment_Annotation.Pure)) <= 1
	is_nse := (raw_ann - u8(Comment_Annotation.No_Side_Effects)) <= 1

	when ODIN_ENDIAN == .Little {
		// Single 64-bit loads/stores prevent 4B+4B -> 8B Store-to-Load Forwarding stalls when
		// callers immediately inspect `annotation_comments.ends != {}`.
		ends_u64 := intrinsics.unaligned_load((^u64)(&tb.annotation_comments.ends))
		starts_u64 := intrinsics.unaligned_load((^u64)(&tb.annotation_comments.starts))
		e0 := u32(ends_u64)
		e1 := u32(ends_u64 >> 32)
		s0 := u32(starts_u64)
		s1 := u32(starts_u64 >> 32)

		set_s0 := (u32(is_pure) & u32(e0 == 0)) != 0
		set_s1 := (u32(is_nse) & u32(e1 == 0)) != 0

		new_e0 := next if is_pure else e0
		new_e1 := next if is_nse else e1
		new_s0 := idx if set_s0 else s0
		new_s1 := idx if set_s1 else s1

		intrinsics.unaligned_store((^u64)(&tb.annotation_comments.ends), u64(new_e0) | (u64(new_e1) << 32))
		intrinsics.unaligned_store((^u64)(&tb.annotation_comments.starts), u64(new_s0) | (u64(new_s1) << 32))
	} else {
		e0 := tb.annotation_comments.ends[0]
		e1 := tb.annotation_comments.ends[1]
		s0 := tb.annotation_comments.starts[0]
		s1 := tb.annotation_comments.starts[1]

		set_s0 := (u32(is_pure) & u32(e0 == 0)) != 0
		set_s1 := (u32(is_nse) & u32(e1 == 0)) != 0

		tb.annotation_comments.ends = {next if is_pure else e0, next if is_nse else e1}
		tb.annotation_comments.starts = {idx if set_s0 else s0, idx if set_s1 else s1}
	}
}

@(private = "file")
_unapply_annotation_comments :: proc "contextless" (tb: ^Trivia_Builder) {
	if end := tb.annotation_comments.ends[0]; end != 0 {
		hi := min(int(end), len(tb.comments))
		for i in int(tb.annotation_comments.starts[0]) ..< hi {
			if tb.comments[i].annotation == .Pure {
				tb.comments[i].annotation = .Pure_Not_Applied
			}
		}
	}
	if end := tb.annotation_comments.ends[1]; end != 0 {
		hi := min(int(end), len(tb.comments))
		for i in int(tb.annotation_comments.starts[1]) ..< hi {
			if tb.comments[i].annotation == .No_Side_Effects {
				tb.comments[i].annotation = .No_Side_Effects_Not_Applied
			}
		}
	}
}

@(private = "file")
_handle_newline_with_comments :: proc "contextless" (
	tb: ^Trivia_Builder,
	pending: ^Pending_Flags,
) {
	n := len(tb.comments)
	if n == 0 {
		pending^ -= {.Has_Pending_Comments}
		return
	}
	last := &tb.comments[n - 1]
	last.flags += {.Followed_By_Newline}
	becomes_trailing := !(.Saw_Newline in pending^) && !_should_stay_leading(last^)
	if becomes_trailing {
		_attach_pending_comments(tb, .Trailing, tb.previous_token.end, n, pending)
	}
}

@(private = "file")
_attach_pending_comments_to_token :: proc "contextless" (tb: ^Trivia_Builder, tok: Token) {
	n := len(tb.comments)
	prev := tb.previous_token
	computed_can_attach := false
	can_attach := false

	for i in tb.processed ..< n {
		c := &tb.comments[i]
		if !(.Preceded_By_Newline in c.flags) && !_should_stay_leading(c^) {
			if !computed_can_attach {
				can_attach = _can_attach_to_previous(prev, tok)
				computed_can_attach = true
			}
			if can_attach {
				c.position = .Trailing
				c.attached_to = prev.end
				continue
			}
		}
		c.position = .Leading
		c.attached_to = tok.start
	}
	tb.processed = n
}

@(private = "file")
_attach_pending_comments :: proc "contextless" (
	tb: ^Trivia_Builder,
	pos: Comment_Position,
	attached_to: u32,
	end_len: int,
	pending: ^Pending_Flags,
) {
	for i in tb.processed ..< end_len {
		tb.comments[i].position = pos
		tb.comments[i].attached_to = attached_to
	}
	tb.processed = end_len
	pending^ -= {.Has_Pending_Comments}
}

@(private = "file", require_results)
_can_attach_to_previous :: proc "contextless" (prev, cur: Token) -> bool {
	if prev.kind == .Undetermined {
		return false
	}
	if cur.kind == .Eof {
		return true
	}
	return _can_end_expression(prev.kind) && _continues_previous_expression(cur.kind)
}

@(private = "file", require_results)
_can_end_expression :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	if kind_is_identifier(k) || kind_is_literal(k) {
		return true
	}
	#partial switch k {
	case .Private_Ident,
	     .This,
	     .Super,
	     .R_Paren,
	     .R_Brack,
	     .R_Curly,
	     .R_Angle,
	     .Plus2,
	     .Minus2,
	     .No_Sub_Template,
	     .Template_Tail,
	     .JSX_Text:
		return true
	}
	return false
}

@(private = "file", require_results)
_continues_previous_expression :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return kind_is_binary_op(k) || kind_is_logical_op(k) || kind_is_assignment_op(k)
}

@(private = "file", require_results)
_should_be_treated_as_trailing_comment :: #force_inline proc "contextless" (
	tb: ^Trivia_Builder,
	pending: Pending_Flags,
) -> bool {
	if .Saw_Newline in pending {
		return false
	}
	k := tb.previous_token.kind
	return k != .Eq && k != .L_Paren && k != .Colon
}

@(private = "file")
_STAY_LEADING_MASK :: u32(
	(1 << u8(Comment_Annotation.Legal)) |
	(1 << u8(Comment_Annotation.Jsdoc_Legal)) |
	(1 << u8(Comment_Annotation.Pure)) |
	(1 << u8(Comment_Annotation.Pure_Not_Applied)) |
	(1 << u8(Comment_Annotation.No_Side_Effects)) |
	(1 << u8(Comment_Annotation.No_Side_Effects_Not_Applied)) |
	(1 << u8(Comment_Annotation.Property_Key)),
)

@(private = "file", require_results)
_should_stay_leading :: #force_inline proc "contextless" (c: Trivia_Comment) -> bool {
	return ((u32(1) << u32(c.annotation)) & _STAY_LEADING_MASK) != 0
}

@(private = "file", require_results)
_is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return (COMMENT_BYTE_LUT[b] & COMMENT_BYTE_WS) != 0
}

@(private = "file", require_results)
_bytes_has_prefix :: #force_inline proc "contextless" (s: []u8, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	p := transmute([]u8)prefix
	for i in 0 ..< len(p) {
		if s[i] != p[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_annotation_content :: proc "contextless" (
	bytes: []u8,
	start_in: int,
	content_str: string,
) -> (
	Comment_Annotation,
	bool,
) {
	start := start_in
	rest := bytes[start:]
	if (_bytes_has_prefix(rest, "@__KEY__") ||
		_bytes_has_prefix(rest, "#__KEY__") ||
		rest[0] >= 0x80) &&
		_is_property_key_annotation(content_str) {
		return .Property_Key, true
	}

	switch bytes[start] {
	case '@':
		start += 1
		if start >= len(bytes) {
			return .None, true
		}
		after := bytes[start:]
		if _bytes_has_prefix(after, "vite") {
			return .Vite, true
		}
		if _bytes_has_prefix(after, "license") || _bytes_has_prefix(after, "preserve") {
			return .Legal, true
		}
	case '#':
		start += 1
	case 'w':
		if _bytes_has_prefix(rest, "webpack") &&
			len(rest) > 7 &&
			rest[7] >= 'A' &&
			rest[7] <= 'Z' {
			return .Webpack, true
		}
		return .None, false
	case 't':
		if _bytes_has_prefix(rest, "turbopack") &&
			len(rest) > 9 &&
			rest[9] >= 'A' &&
			rest[9] <= 'Z' {
			return .Turbopack, true
		}
		return .None, false
	case 'v', 'c', 'n', 'i':
		if _bytes_has_prefix(rest, "v8 ignore") ||
			_bytes_has_prefix(rest, "c8 ignore") ||
			_bytes_has_prefix(rest, "node:coverage") ||
			_bytes_has_prefix(rest, "istanbul ignore") {
			if _is_coverage_ignore_file(rest) {
				return .Coverage_Ignore_File, true
			}
			return .Coverage_Ignore, true
		}
		return .None, false
	case:
		return .None, false
	}

	// Check for __PURE__ or __NO_SIDE_EFFECTS__ after '@' or '#'.
	if start < len(bytes) && _bytes_has_prefix(bytes[start:], "__") {
		after := bytes[start + 2:]
		if _bytes_has_prefix(after, "PURE__") {
			return .Pure_Not_Applied, true
		}
		if _bytes_has_prefix(after, "NO_SIDE_EFFECTS__") {
			return .No_Side_Effects_Not_Applied, true
		}
	}

	return .None, false
}

@(private = "file", require_results)
_is_property_key_annotation :: proc "contextless" (s: string) -> bool {
	// Trim leading and trailing Unicode whitespace / line terminators.
	lo := 0
	for lo < len(s) {
		r, w := utf8.decode_rune_in_string(s[lo:])
		if syntax.is_white_space(r) || syntax.is_line_terminator(r) {
			lo += w
		} else {
			break
		}
	}
	hi := len(s)
	for hi > lo {
		r, w := utf8.decode_last_rune_in_string(s[lo:hi])
		if syntax.is_white_space(r) || syntax.is_line_terminator(r) {
			hi -= w
		} else {
			break
		}
	}
	trimmed := s[lo:hi]
	return trimmed == "@__KEY__" || trimmed == "#__KEY__"
}

@(private = "file", require_results)
_starts_with_directive :: proc "contextless" (s: []u8, directive: string) -> bool {
	if !_bytes_has_prefix(s, directive) {
		return false
	}
	if len(s) == len(directive) {
		return true
	}
	return _is_ascii_ws(s[len(directive)])
}

@(private = "file", require_results)
_is_coverage_ignore_file :: proc "contextless" (s: []u8) -> bool {
	return _starts_with_directive(s, "v8 ignore file") ||
		_starts_with_directive(s, "istanbul ignore file")
}
