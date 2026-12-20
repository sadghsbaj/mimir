#+vet explicit-allocators
package fmt_yaml

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import yaml "../../yaml"

@(private = "file")
MAX_FORMAT_DEPTH :: u32(512)

@(private = "file")
WORK_ARENA_RESERVE :: uint(2 * 1024 * 1024)

@(private = "file")
WORK_ARENA_COMMIT :: uint(64 * 1024)

// Formats a YAML 1.2 source string using `packages/yaml` and `mimir_fmt:ir`.
// Always uses spaces for YAML block indentation (YAML 1.2 forbids tab indentation)
// even when `opts.indent_style == .Tab`.
// If `out_arena != nil`, `res.output` is allocated in `out_arena`; otherwise on `alloc`.
@(require_results)
format_yaml :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		return ir.Format_Result{ok = false}
	}

	eff_source_id := source_id if source_id != sp.SOURCE_ID_NONE else sp.SOURCE_ID_FIRST

	local_work: arena.Arena
	active_work: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(diags == nil || diags.allocator.data != rawptr(scratch_arena)) &&
		(out_arena != nil || alloc.data != rawptr(scratch_arena))
	if use_ext_scratch {
		active_work = scratch_arena
		tmp = arena.temp_begin(active_work)
	} else {
		if a_err := arena.init(&local_work, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = max(uint(len(src)) * 8, WORK_ARENA_RESERVE),
			commit_size  = WORK_ARENA_COMMIT,
		}); a_err != nil {
			_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "failed to initialize formatter arena")
			return ir.Format_Result{ok = false}
		}
		active_work = &local_work
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_work)
	}

	work_alloc := arena.allocator(active_work)

	parse_bag: diag.Diag_Bag
	use_parse_bag := diags != nil
	if use_parse_bag {
		if b_err := diag.bag_init(&parse_bag, {}, work_alloc); b_err != .None {
			_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "failed to initialize diagnostic bag")
			return ir.Format_Result{ok = false}
		}
	}

	parse_res := yaml.parse_embedded(
		active_work,
		src,
		eff_source_id,
		0,
		&parse_bag if use_parse_bag else nil,
		yaml.Parse_Options{retain_comments = true},
	)

	if parse_res.oom_hit {
		_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "arena exhausted while parsing YAML")
		return ir.Format_Result{ok = false}
	}

	if parse_res.has_errors || parse_res.stream == nil {
		if diags != nil {
			_ = diag.bag_merge_cloned(diags, &parse_bag)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	stream := parse_res.stream
	comments_in := u32(len(stream.comments))

	// Empty / whitespace-only stream with zero comments -> canonical empty output.
	if len(stream.documents) == 0 && comments_in == 0 {
		return ir.Format_Result{
			output       = "",
			comments_in  = 0,
			comments_out = 0,
			changed      = len(src) > 0,
			ok           = true,
		}
	}

	// Normalize options and ALWAYS enforce space indentation per YAML 1.2 §6.1.
	eff_opts := ir.normalize_format_options(opts)
	eff_opts.indent_style = .Space

	f: Yaml_Fmt
	f.src = src
	f.bytes = transmute([]u8)src
	f.stream = stream
	f.comments = stream.comments
	f.opts = eff_opts
	f.work_arena = active_work

	init_cap := max(u32(len(src) / 2), ir.DOC_DEFAULT_CAP)
	if !ir.doc_builder_init(&f.b, active_work, init_cap) {
		_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "failed to initialize Doc_Builder")
		return ir.Format_Result{comments_in = comments_in, ok = false}
	}

	_format_stream(&f)

	if f.depth_exceeded {
		_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_DEPTH_LIMIT, "fmt.yaml.depth_limit", "YAML nesting depth exceeded formatter limit")
		return ir.Format_Result{comments_in = comments_in, comments_out = f.comments_emitted, ok = false}
	}
	if f.b.oom_hit {
		_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "arena exhausted while building YAML Doc-IR")
		return ir.Format_Result{comments_in = comments_in, comments_out = f.comments_emitted, ok = false}
	}

	comments_out := f.comments_emitted
	if comments_out != comments_in || f.b.comment_count != comments_in {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_COMMENT_LOSS,
			"fmt.yaml.comment_loss",
			"comment count mismatch between parsed YAML and formatted output",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	output, print_ok := ir.doc_print(&f.b, eff_opts, out_arena, alloc, active_work)
	if !print_ok {
		_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "failed to print YAML Doc-IR")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	// Preserve extra trailing newlines for a trailing `|+` / `>+` block scalar at EOF.
	if f.keep_eof_newlines > 0 {
		ext, ext_ok := _append_eof_newlines(output, f.keep_eof_newlines, out_arena, alloc)
		if !ext_ok {
			if out_arena == nil && len(output) > 0 {
				delete(output, alloc)
			}
			_push_fmt_diag(diags, eff_source_id, sp.SPAN_EMPTY, ir.DIAG_F_OOM, "fmt.yaml.oom", "failed to append EOF newlines for keep block scalar")
			return ir.Format_Result{
				comments_in  = comments_in,
				comments_out = comments_out,
				ok           = false,
			}
		}
		output = ext
	}

	return ir.Format_Result{
		output       = output,
		comments_in  = comments_in,
		comments_out = comments_out,
		changed      = output != src,
		ok           = true,
	}
}

// =============================================================================
// Formatter State & Comment Primitives
// =============================================================================

@(private = "file")
Yaml_Fmt :: struct {
	src:                       string,
	bytes:                     []u8,
	stream:                    ^yaml.Stream,
	comments:                  []yaml.Comment,
	comment_idx:               int,
	comments_emitted:          u32,
	opts:                      ir.Format_Options,
	b:                         ir.Doc_Builder,
	work_arena:                ^arena.Arena,
	depth:                     u32,
	depth_exceeded:            bool,
	has_emitted_any:           bool,
	last_emitted_src_end:      u32,
	last_was_keep_block_scalar: bool,
	keep_eof_newlines:         u32,
}

@(private = "file")
Block_Chomp :: enum u8 {
	Clip  = 0,
	Strip = 1,
	Keep  = 2,
}

@(private = "file")
_push_fmt_diag :: proc(
	bag: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	span: sp.Span,
	code: diag.Diag_Code,
	tag: string,
	hint: string,
) {
	if bag == nil {
		return
	}
	diag.bag_push(bag, diag.Diagnostic{
		span      = span,
		source_id = source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}

@(private = "file", require_results)
_append_eof_newlines :: proc(
	base: string,
	extra_nl: u32,
	out_arena: ^arena.Arena,
	alloc: mem.Allocator,
) -> (string, bool) {
	total := len(base) + int(extra_nl)
	if out_arena != nil {
		buf, err := arena.alloc_slice(out_arena, u8, total)
		if err != nil {
			return "", false
		}
		copy(buf[:len(base)], base)
		for i in len(base) ..< total {
			buf[i] = '\n'
		}
		return string(buf), true
	}
	buf, err := make([]u8, total, alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(base)], base)
	for i in len(base) ..< total {
		buf[i] = '\n'
	}
	if len(base) > 0 {
		delete(base, alloc)
	}
	return string(buf), true
}

@(private = "file")
_mark_content_emitted :: #force_inline proc "contextless" (f: ^Yaml_Fmt, end_pos: u32) {
	f.has_emitted_any = true
	if end_pos > f.last_emitted_src_end {
		f.last_emitted_src_end = end_pos
	}
	f.last_was_keep_block_scalar = false
	f.keep_eof_newlines = 0
}

@(private = "file")
_emit_comment_token :: proc "contextless" (f: ^Yaml_Fmt, c: yaml.Comment) {
	raw := ir.trim_trailing_ws_line(_slice(f.src, c.span.start, c.span.end))
	ir.doc_comment_marker(&f.b)
	ir.doc_text(&f.b, raw)
	f.comments_emitted += 1
	_mark_content_emitted(f, c.span.end)
}

@(private = "file")
_emit_line_break_sep :: proc "contextless" (f: ^Yaml_Fmt, prev_end: u32, next_start: u32, allow_blank: bool) {
	if !f.has_emitted_any {
		return
	}
	if allow_blank && !f.last_was_keep_block_scalar && ir.has_blank_line_between(f.src, prev_end, next_start) {
		ir.doc_empty_line(&f.b)
	} else {
		ir.doc_hardline(&f.b)
	}
}

// Emits all unconsumed comments starting strictly before `limit_pos`.
// If `cursor_at_fresh_line` is true, the first emitted comment is placed directly at the
// current cursor without prepending a newline (used when the parent already broke to a new line).
// Returns whether any comment was emitted and whether an active `# mimir-fmt-ignore`
// directive immediately precedes `limit_pos` (with no intervening blank line).
@(private = "file")
_emit_leading_comments :: proc "contextless" (
	f: ^Yaml_Fmt,
	limit_pos: u32,
	allow_blank_before_first: bool,
	cursor_at_fresh_line: bool = false,
) -> (emitted: bool, has_ignore: bool) {
	first := true
	ignore_active := false

	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start >= limit_pos {
			break
		}
		f.comment_idx += 1

		if f.has_emitted_any {
			if first && cursor_at_fresh_line {
				// Parent already emitted a hardline; emit one extra blank line only if allowed and present.
				if allow_blank_before_first && !f.last_was_keep_block_scalar && ir.has_blank_line_between(f.src, f.last_emitted_src_end, c.span.start) {
					ir.doc_hardline(&f.b)
				}
			} else {
				allow_b := allow_blank_before_first if first else true
				_emit_line_break_sep(f, f.last_emitted_src_end, c.span.start, allow_b)
			}
		}

		raw := _slice(f.src, c.span.start, c.span.end)
		if ir.has_ignore_directive(raw) {
			ignore_active = true
		} else if !first && ir.has_blank_line_between(f.src, f.last_emitted_src_end, c.span.start) {
			ignore_active = false
		}

		_emit_comment_token(f, c)
		emitted = true
		first = false
	}

	if ignore_active && ir.has_blank_line_between(f.src, f.last_emitted_src_end, limit_pos) {
		ignore_active = false
	}

	return emitted, ignore_active
}

// Emits a single trailing comment on the same line as `ref_end` (block context),
// optionally bounded so it never steals a comment that appears at or after `max_pos`.
@(private = "file")
_emit_trailing_line_comment :: proc "contextless" (
	f: ^Yaml_Fmt,
	ref_end: u32,
	max_pos: u32 = max(u32),
) -> bool {
	if f.comment_idx >= len(f.comments) {
		return false
	}
	c := f.comments[f.comment_idx]
	if c.span.start < ref_end || c.span.start >= max_pos {
		return false
	}
	if ir.count_newlines_between(f.src, ref_end, c.span.start) != 0 {
		return false
	}
	f.comment_idx += 1
	ir.doc_space(&f.b)
	_emit_comment_token(f, c)
	return true
}

// Emits a trailing comment on the same line as `ref_end` inside a flow collection (bounded by `max_pos`),
// using `Line_Suffix` + `Expand_Parent` so the comment never swallows `,`, `]`, or `}`.
@(private = "file")
_emit_flow_trailing_comment :: proc "contextless" (f: ^Yaml_Fmt, ref_end: u32, max_pos: u32) -> bool {
	if f.comment_idx >= len(f.comments) {
		return false
	}
	c := f.comments[f.comment_idx]
	if c.span.start < ref_end || c.span.start >= max_pos {
		return false
	}
	if ir.count_newlines_between(f.src, ref_end, c.span.start) != 0 {
		return false
	}
	f.comment_idx += 1
	ir.doc_expand_parent(&f.b)
	ls := ir.doc_line_suffix_begin(&f.b)
	ir.doc_space(&f.b)
	_emit_comment_token(f, c)
	ir.doc_line_suffix_end(&f.b, ls)
	return true
}

// Emits trailing comments inside a block collection whose original column is >= `min_col`
// and whose start offset is strictly before `limit_pos`.
@(private = "file")
_emit_indented_trailing_comments :: proc "contextless" (
	f: ^Yaml_Fmt,
	limit_pos: u32,
	min_col: i32,
) {
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start >= limit_pos {
			break
		}
		if _line_column_of(f.bytes, c.span.start) < min_col {
			break
		}
		f.comment_idx += 1
		_emit_line_break_sep(f, f.last_emitted_src_end, c.span.start, true)
		_emit_comment_token(f, c)
	}
}

@(private = "file", require_results)
_has_comment_in_range :: proc "contextless" (f: ^Yaml_Fmt, start_pos: u32, end_pos: u32) -> bool {
	for i := f.comment_idx; i < len(f.comments); i += 1 {
		c := f.comments[i]
		if c.span.start >= end_pos {
			break
		}
		if c.span.start >= start_pos {
			return true
		}
	}
	return false
}

// =============================================================================
// Stream & Document Formatting
// =============================================================================

@(private = "file")
_format_stream :: proc(f: ^Yaml_Fmt) {
	docs := f.stream.documents

	for i in 0 ..< len(docs) {
		doc := &docs[i]
		_format_document(f, doc)
		if f.depth_exceeded || f.b.oom_hit {
			return
		}
	}

	// Emit all remaining EOF comments at column 0.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if f.has_emitted_any {
			_emit_line_break_sep(f, f.last_emitted_src_end, c.span.start, true)
		}
		_emit_comment_token(f, c)
	}
}

@(private = "file")
_format_document :: proc(f: ^Yaml_Fmt, doc: ^yaml.Document) {
	// 1. Emit optional directives (`%YAML`, `%TAG`, reserved).
	after_dirs := doc.span.start
	for &d in doc.directives {
		_, _ = _emit_leading_comments(f, d.span.start, true)
		if f.has_emitted_any {
			_emit_line_break_sep(f, f.last_emitted_src_end, d.span.start, true)
		}
		switch d.kind {
		case .YAML:
			ir.doc_text(&f.b, "%YAML ")
			ir.doc_text(&f.b, d.prefix)
		case .TAG:
			ir.doc_text(&f.b, "%TAG ")
			ir.doc_text(&f.b, d.handle)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, d.prefix)
		case .Reserved:
			ir.doc_text(&f.b, ir.trim_trailing_ws_line(_slice(f.src, d.span.start, d.span.end)))
		}
		_mark_content_emitted(f, d.span.end)
		_ = _emit_trailing_line_comment(f, d.span.end)
		after_dirs = d.span.end
	}

	// 2. Emit explicit `---` document start marker if present.
	doc_start_marker_end := after_dirs
	if doc.has_explicit_start {
		marker_start := doc.span.start
		if len(doc.directives) > 0 {
			marker_start = _find_doc_marker_forward(f.bytes, after_dirs, doc.span.end, '-')
		}
		marker_end := min(marker_start + 3, u32(len(f.bytes)))
		_, _ = _emit_leading_comments(f, marker_start, true)
		if f.has_emitted_any {
			_emit_line_break_sep(f, f.last_emitted_src_end, marker_start, true)
		}
		ir.doc_text(&f.b, "---")
		_mark_content_emitted(f, marker_end)
		_ = _emit_trailing_line_comment(f, marker_end)
		doc_start_marker_end = marker_end
	}

	// 3. Emit document root node (skip empty implicit null without properties).
	root_is_empty := !doc.has_root || (.Implicit_Null in doc.root.flags && doc.root.props == nil)
	if !root_is_empty {
		root_start := _node_start_offset(&doc.root)

		// For unpropped block collections at document root, let the collection itself consume
		// leading comments before entry/item 0 so `# mimir-fmt-ignore` scopes to entry 0 only!
		if _is_block_collection(&doc.root) && !_has_props(&doc.root) {
			if f.has_emitted_any {
				next_pos := root_start
				if f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < next_pos {
					next_pos = f.comments[f.comment_idx].span.start
				}
				_emit_line_break_sep(f, f.last_emitted_src_end, next_pos, true)
			}
			_format_node(f, &doc.root, false, false, -1)
		} else {
			_, has_ignore := _emit_leading_comments(f, root_start, true)

			// Edge case: plain scalar equal to "---" or "..." at col 0 must stay on same line as `---`.
			inline_after_doc_start := doc.has_explicit_start &&
				!has_ignore &&
				f.last_emitted_src_end == doc_start_marker_end &&
				doc.root.style == .Plain &&
				doc.root.kind == .String &&
				_starts_with_doc_marker_text(f.src, doc.root.span)

			if inline_after_doc_start {
				ir.doc_space(&f.b)
			} else if f.has_emitted_any {
				_emit_line_break_sep(f, f.last_emitted_src_end, root_start, true)
			}

			if has_ignore {
				tight_end := _tight_node_end(f, &doc.root)
				_emit_ignored_slice(f, root_start, tight_end)
				_ = _emit_trailing_line_comment(f, tight_end)
			} else {
				_format_node(f, &doc.root, false, false, -1)
				if !_is_block_collection(&doc.root) && !_is_block_scalar(&doc.root) {
					_ = _emit_trailing_line_comment(f, doc.root.span.end)
				}
			}
		}
	}

	// 4. Emit explicit `...` document end marker if present.
	if doc.has_explicit_end {
		end_marker_start := doc.span.end - 3 if doc.span.end >= 3 else 0
		end_marker_end := doc.span.end
		_, _ = _emit_leading_comments(f, end_marker_start, true)
		if f.has_emitted_any {
			_emit_line_break_sep(f, f.last_emitted_src_end, end_marker_start, true)
		}
		ir.doc_text(&f.b, "...")
		_mark_content_emitted(f, end_marker_end)
		_ = _emit_trailing_line_comment(f, end_marker_end)
	}
}

// =============================================================================
// Node Dispatch & Properties
// =============================================================================

@(private = "file")
_format_node :: proc(
	f: ^Yaml_Fmt,
	v: ^yaml.Value,
	in_flow: bool,
	skip_props: bool,
	parent_orig_indent: i32,
) {
	if f.depth >= MAX_FORMAT_DEPTH {
		f.depth_exceeded = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	switch v.kind {
	case .Alias:
		aref := v.payload.alias_ptr
		if aref != nil {
			ir.doc_text(&f.b, "*")
			ir.doc_text(&f.b, aref.name)
		}
		_mark_content_emitted(f, v.span.end)

	case .Mapping:
		if .Flow in v.flags {
			_format_flow_mapping(f, v, skip_props)
		} else {
			_format_block_mapping(f, v, skip_props)
		}

	case .Sequence:
		if .Flow in v.flags {
			_format_flow_sequence(f, v, skip_props)
		} else {
			_format_block_sequence(f, v, skip_props)
		}

	case .Null, .Bool, .Int, .Float, .String:
		_format_scalar(f, v, in_flow, skip_props, parent_orig_indent)
	}
}

@(private = "file")
_emit_props :: proc "contextless" (f: ^Yaml_Fmt, props: ^yaml.Node_Props) -> u32 {
	if props == nil {
		return 0
	}
	has_anchor := len(props.anchor) > 0
	has_tag := len(props.tag_raw) > 0
	if !has_anchor && !has_tag {
		return 0
	}

	end_pos: u32 = 0
	if has_anchor && has_tag {
		if props.anchor_span.start <= props.tag_span.start {
			ir.doc_text(&f.b, "&")
			ir.doc_text(&f.b, props.anchor)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, props.tag_raw)
			end_pos = max(props.anchor_span.end, props.tag_span.end)
		} else {
			ir.doc_text(&f.b, props.tag_raw)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, "&")
			ir.doc_text(&f.b, props.anchor)
			end_pos = max(props.anchor_span.end, props.tag_span.end)
		}
	} else if has_anchor {
		ir.doc_text(&f.b, "&")
		ir.doc_text(&f.b, props.anchor)
		end_pos = props.anchor_span.end
	} else {
		ir.doc_text(&f.b, props.tag_raw)
		end_pos = props.tag_span.end
	}
	_mark_content_emitted(f, end_pos)
	return end_pos
}

@(private = "file", require_results)
_has_props :: #force_inline proc "contextless" (v: ^yaml.Value) -> bool {
	return v.props != nil && (len(v.props.anchor) > 0 || len(v.props.tag_raw) > 0)
}

@(private = "file", require_results)
_props_end_offset :: proc "contextless" (v: ^yaml.Value) -> u32 {
	if v.props == nil {
		return v.span.start
	}
	end_pos: u32 = 0
	if len(v.props.anchor) > 0 && v.props.anchor_span.end > end_pos {
		end_pos = v.props.anchor_span.end
	}
	if len(v.props.tag_raw) > 0 && v.props.tag_span.end > end_pos {
		end_pos = v.props.tag_span.end
	}
	return end_pos
}

@(private = "file", require_results)
_node_start_offset :: proc "contextless" (v: ^yaml.Value) -> u32 {
	start := v.span.start
	if v.props != nil {
		if len(v.props.anchor) > 0 && v.props.anchor_span.start < start {
			start = v.props.anchor_span.start
		}
		if len(v.props.tag_raw) > 0 && v.props.tag_span.start < start {
			start = v.props.tag_span.start
		}
	}
	return start
}

@(private = "file", require_results)
_entry_start_offset :: proc "contextless" (e: ^yaml.Mapping_Entry) -> u32 {
	ks := _node_start_offset(&e.key)
	if e.span.start < ks {
		return e.span.start
	}
	return ks
}

@(private = "file", require_results)
_is_block_collection :: proc "contextless" (v: ^yaml.Value) -> bool {
	if .Flow in v.flags {
		return false
	}
	if v.kind == .Mapping {
		return v.payload.map_ptr != nil && len(v.payload.map_ptr.entries) > 0
	}
	if v.kind == .Sequence {
		return v._len > 0 && v.payload.seq_ptr != nil
	}
	return false
}

@(private = "file", require_results)
_is_block_scalar :: #force_inline proc "contextless" (v: ^yaml.Value) -> bool {
	return (v.kind == .String || v.kind == .Null || v.kind == .Bool || v.kind == .Int || v.kind == .Float) &&
		(v.style == .Literal || v.style == .Folded)
}

@(private = "file", require_results)
_tight_node_end :: proc "contextless" (f: ^Yaml_Fmt, v: ^yaml.Value) -> u32 {
	switch v.kind {
	case .Mapping:
		if .Flow in v.flags {
			return v.span.end
		}
		m := v.payload.map_ptr
		if m != nil && len(m.entries) > 0 {
			return _tight_entry_end(f, &m.entries[len(m.entries) - 1])
		}
		return v.span.end
	case .Sequence:
		if .Flow in v.flags {
			return v.span.end
		}
		if v._len > 0 && v.payload.seq_ptr != nil {
			return _tight_node_end(f, &v.payload.seq_ptr[v._len - 1])
		}
		return v.span.end
	case .Alias:
		return v.span.end
	case .Null, .Bool, .Int, .Float, .String:
		if v.style == .Literal || v.style == .Folded {
			return _tight_block_scalar_end(f, v)
		}
		if .Implicit_Null in v.flags {
			return max(v.span.end, _props_end_offset(v))
		}
		return v.span.end
	}
	return v.span.end
}

@(private = "file", require_results)
_tight_entry_end :: proc "contextless" (f: ^Yaml_Fmt, e: ^yaml.Mapping_Entry) -> u32 {
	if .Implicit_Null in e.value.flags && !_has_props(&e.value) {
		return max(e.span.end, _tight_node_end(f, &e.key))
	}
	return _tight_node_end(f, &e.value)
}

// =============================================================================
// Block Mappings & Block Sequences
// =============================================================================

@(private = "file")
_format_block_mapping :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, skip_props: bool) {
	m := v.payload.map_ptr
	if m == nil || len(m.entries) == 0 {
		if !skip_props && _has_props(v) {
			_ = _emit_props(f, v.props)
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, "{}")
		_mark_content_emitted(f, v.span.end)
		return
	}

	// Properties on a standalone block mapping (e.g. root `&a\nk: v`) MUST precede a line break.
	if !skip_props && _has_props(v) {
		prop_end := _emit_props(f, v.props)
		_ = _emit_trailing_line_comment(f, prop_end)
		ir.doc_hardline(&f.b)
	}

	orig_map_col := _line_column_of(f.bytes, _entry_start_offset(&m.entries[0]))

	for i in 0 ..< len(m.entries) {
		entry := &m.entries[i]
		entry_start := _entry_start_offset(entry)
		entry_col := _line_column_of(f.bytes, entry_start)

		emitted_lead, has_ignore := _emit_leading_comments(f, entry_start, i > 0, i == 0)
		if i > 0 || emitted_lead {
			_emit_line_break_sep(f, f.last_emitted_src_end, entry_start, true)
		}

		if has_ignore {
			tight_end := _tight_entry_end(f, entry)
			_emit_ignored_slice(f, entry_start, tight_end)
			_ = _emit_trailing_line_comment(f, tight_end)
			continue
		}

		_format_block_mapping_entry(f, entry, entry_col)
		if f.depth_exceeded || f.b.oom_hit {
			return
		}
	}

	// Emit trailing comments inside this block mapping (only those indented >= orig_map_col).
	_emit_indented_trailing_comments(f, v.span.end, orig_map_col)
}

@(private = "file")
_format_block_mapping_entry :: proc(f: ^Yaml_Fmt, entry: ^yaml.Mapping_Entry, entry_col: i32) {
	key := &entry.key
	val := &entry.value
	explicit_key := _needs_explicit_key(f, key)

	if explicit_key {
		ir.doc_text(&f.b, "?")
		if !(.Implicit_Null in key.flags && !_has_props(key)) {
			if _is_block_collection(key) {
				if _has_props(key) {
					ir.doc_space(&f.b)
					prop_end := _emit_props(f, key.props)
					_ = _emit_trailing_line_comment(f, prop_end, key.span.start)
					ind := ir.doc_indent_begin(&f.b, 1)
					ir.doc_hardline(&f.b)
					_format_node(f, key, false, true, entry_col)
					ir.doc_indent_end(&f.b, ind)
				} else {
					ir.doc_space(&f.b)
					al := ir.doc_align_begin(&f.b, 2)
					_format_node(f, key, false, false, entry_col)
					ir.doc_align_end(&f.b, al)
				}
			} else {
				ir.doc_space(&f.b)
				_format_node(f, key, false, false, entry_col)
				if !_is_block_scalar(key) {
					_ = _emit_trailing_line_comment(f, key.span.end)
				}
			}
		}
		key_tight_end := _tight_node_end(f, key)
		colon_pos, has_colon := _find_colon_pos_after(f.bytes, max(key_tight_end, key.span.end), entry.span.end)
		if !has_colon && .Implicit_Null in val.flags && !_has_props(val) {
			_mark_content_emitted(f, max(key_tight_end, entry.span.start + 1))
			return
		}
		if has_colon {
			_, _ = _emit_leading_comments(f, colon_pos, true)
		}
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, ":")
		colon_end := (colon_pos + 1) if has_colon else max(key_tight_end, entry.span.start + 1)
		_mark_content_emitted(f, colon_end)
	} else {
		if !(.Implicit_Null in key.flags && !_has_props(key)) {
			_format_node(f, key, false, false, entry_col)
		}
		if _key_needs_space_before_colon(key) {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, ":")
		colon_end := _find_colon_after(f.bytes, key.span.end, entry.span.end)
		_mark_content_emitted(f, colon_end)
	}

	colon_ref := _find_colon_after(f.bytes, max(_tight_node_end(f, key), key.span.end), entry.span.end)
	val_start := _node_start_offset(val)

	// Case 1: Empty implicit null value without properties.
	if .Implicit_Null in val.flags && !_has_props(val) {
		_ = _emit_trailing_line_comment(f, colon_ref)
		return
	}

	// Case 2: Block collection value (Mapping or Sequence) -> always indented on next line.
	if _is_block_collection(val) {
		if _has_props(val) {
			ir.doc_space(&f.b)
			prop_end := _emit_props(f, val.props)
			_ = _emit_trailing_line_comment(f, prop_end, val.span.start)
		} else {
			_ = _emit_trailing_line_comment(f, colon_ref, val_start)
		}
		ind := ir.doc_indent_begin(&f.b, 1)
		ir.doc_hardline(&f.b)
		_format_node(f, val, false, true, entry_col)
		ir.doc_indent_end(&f.b, ind)
		return
	}

	// Case 3: Block scalar value (`|` or `>`).
	if _is_block_scalar(val) {
		ir.doc_space(&f.b)
		_format_node(f, val, false, false, entry_col)
		return
	}

	// Case 4: Flow collection value (`[...]` or `{...}`) -> YAML 1.2 §7.4 requires broken flow
	// lines (including closing `]`/`}`) to be indented strictly > parent block indent.
	// Keep empty uncommented `[]` / `{}` inline on the `key:` line.
	if _is_flow_collection(val) {
		if _is_empty_uncommented_flow(f, val) {
			ir.doc_space(&f.b)
			_format_node(f, val, false, false, entry_col)
			_ = _emit_trailing_line_comment(f, val.span.end)
			return
		}
		if _has_props(val) {
			ir.doc_space(&f.b)
			_ = _emit_props(f, val.props)
		}
		_format_block_entry_flow_value(f, val)
		_ = _emit_trailing_line_comment(f, val.span.end)
		return
	}

	// Case 5: Inline scalar or alias.
	ir.doc_space(&f.b)
	_format_node(f, val, false, false, entry_col)
	_ = _emit_trailing_line_comment(f, val.span.end)
}

@(private = "file")
_format_block_sequence :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, skip_props: bool) {
	if v._len == 0 || v.payload.seq_ptr == nil {
		if !skip_props && _has_props(v) {
			_ = _emit_props(f, v.props)
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, "[]")
		_mark_content_emitted(f, v.span.end)
		return
	}

	if !skip_props && _has_props(v) {
		prop_end := _emit_props(f, v.props)
		_ = _emit_trailing_line_comment(f, prop_end)
		ir.doc_hardline(&f.b)
	}

	elems := v.payload.seq_ptr[:v._len]
	search_from := v.span.start
	first_dash := _find_next_dash(f.bytes, search_from, _node_start_offset(&elems[0]))
	orig_seq_col := _line_column_of(f.bytes, first_dash)

	for i in 0 ..< len(elems) {
		elem := &elems[i]
		elem_start := _node_start_offset(elem)
		dash_pos := first_dash if i == 0 else _find_next_dash(f.bytes, search_from, elem_start)
		dash_col := _line_column_of(f.bytes, dash_pos)

		emitted_lead, has_ignore := _emit_leading_comments(f, dash_pos, i > 0, i == 0)
		if i > 0 || emitted_lead {
			_emit_line_break_sep(f, f.last_emitted_src_end, dash_pos, true)
		}

		if has_ignore {
			tight_end := max(_tight_node_end(f, elem), dash_pos + 1)
			_emit_ignored_slice(f, dash_pos, tight_end)
			_ = _emit_trailing_line_comment(f, tight_end)
			search_from = tight_end
			continue
		}

		ir.doc_text(&f.b, "-")
		_mark_content_emitted(f, dash_pos + 1)

		// Check if any comment exists between `-` and `elem_start`.
		has_comment_after_dash := _has_comment_in_range(f, dash_pos + 1, elem_start)

		if .Implicit_Null in elem.flags && !_has_props(elem) {
			_ = _emit_trailing_line_comment(f, dash_pos + 1)
			search_from = dash_pos + 1
			continue
		}

		if has_comment_after_dash {
			_ = _emit_trailing_line_comment(f, dash_pos + 1)
			ind := ir.doc_indent_begin(&f.b, 1)
			ir.doc_hardline(&f.b)
			emitted_mid, _ := _emit_leading_comments(f, elem_start, false, true)
			if emitted_mid {
				_emit_line_break_sep(f, f.last_emitted_src_end, elem_start, true)
			}
			_format_node(f, elem, false, false, dash_col)
			if !_is_block_collection(elem) && !_is_block_scalar(elem) {
				_ = _emit_trailing_line_comment(f, elem.span.end)
			}
			ir.doc_indent_end(&f.b, ind)
			search_from = max(_tight_node_end(f, elem), dash_pos + 1)
			continue
		}

		// Compact mapping-in-sequence (`- key: val`) and sequence-in-sequence (`- - a`) when unpropped!
		if _is_block_collection(elem) {
			if _has_props(elem) {
				ir.doc_space(&f.b)
				prop_end := _emit_props(f, elem.props)
				_ = _emit_trailing_line_comment(f, prop_end)
				ind := ir.doc_indent_begin(&f.b, 1)
				ir.doc_hardline(&f.b)
				_format_node(f, elem, false, true, dash_col)
				ir.doc_indent_end(&f.b, ind)
			} else {
				ir.doc_space(&f.b)
				al := ir.doc_align_begin(&f.b, 2)
				_format_node(f, elem, false, false, dash_col)
				ir.doc_align_end(&f.b, al)
			}
			search_from = max(_tight_node_end(f, elem), dash_pos + 1)
			continue
		}

		// Block scalar directly inside sequence (`- |`).
		if _is_block_scalar(elem) {
			ir.doc_space(&f.b)
			_format_node(f, elem, false, false, dash_col)
			search_from = max(_tight_node_end(f, elem), dash_pos + 1)
			continue
		}

		// Flow collection inside sequence (`- [...]` / `- {...}`): align +2 so closing `]`/`}`
		// stays strictly > `-`'s block indent per YAML 1.2 §7.4!
		if _is_flow_collection(elem) {
			ir.doc_space(&f.b)
			al := ir.doc_align_begin(&f.b, 2)
			_format_node(f, elem, false, false, dash_col)
			ir.doc_align_end(&f.b, al)
			_ = _emit_trailing_line_comment(f, elem.span.end)
			search_from = max(_tight_node_end(f, elem), dash_pos + 1)
			continue
		}

		// Inline scalar or alias.
		ir.doc_space(&f.b)
		_format_node(f, elem, false, false, dash_col)
		_ = _emit_trailing_line_comment(f, elem.span.end)
		search_from = max(_tight_node_end(f, elem), dash_pos + 1)
	}

	_emit_indented_trailing_comments(f, v.span.end, orig_seq_col)
}

@(private = "file", require_results)
_is_flow_collection :: #force_inline proc "contextless" (v: ^yaml.Value) -> bool {
	return (.Flow in v.flags) && (v.kind == .Sequence || v.kind == .Mapping)
}

@(private = "file", require_results)
_is_empty_uncommented_flow :: proc "contextless" (f: ^Yaml_Fmt, v: ^yaml.Value) -> bool {
	if _has_comment_in_range(f, v.span.start, v.span.end) {
		return false
	}
	if v.kind == .Sequence {
		return v._len == 0
	}
	if v.kind == .Mapping {
		return v.payload.map_ptr == nil || len(v.payload.map_ptr.entries) == 0
	}
	return false
}

@(private = "file")
_format_block_entry_flow_value :: proc(f: ^Yaml_Fmt, val: ^yaml.Value) {
	has_inner_comments := _has_comment_in_range(f, val.span.start, val.span.end)
	g := ir.doc_hard_group_begin(&f.b) if has_inner_comments else ir.doc_group_begin(&f.b)
	ind := ir.doc_indent_begin(&f.b, 1)
	ir.doc_line(&f.b)
	if val.kind == .Sequence {
		_format_flow_sequence_inner(f, val)
	} else {
		_format_flow_mapping_inner(f, val)
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_group_end(&f.b, g)
}

@(private = "file", require_results)
_key_needs_space_before_colon :: #force_inline proc "contextless" (key: ^yaml.Value) -> bool {
	// YAML 1.2 §6.9.1/§6.9.2/§7.1: `:` is a valid anchor/tag/alias character, so
	// `*alias:`, `&anchor:`, and `!tag:` would swallow `:` into the token name!
	return key.kind == .Alias || (.Implicit_Null in key.flags && _has_props(key))
}

@(private = "file", require_results)
_needs_explicit_key :: proc "contextless" (f: ^Yaml_Fmt, key: ^yaml.Value) -> bool {
	if key.kind == .Mapping || key.kind == .Sequence {
		return true
	}
	if _is_block_scalar(key) {
		return true
	}
	if key.span.end - key.span.start > 1024 {
		return true
	}
	if _has_newline_in_span(f.bytes, key.span.start, key.span.end) {
		return true
	}
	return false
}

// Emits an ignored mapping entry or sequence item verbatim while adjusting continuation
// indentation relative to its original column so nested ignored items stay valid YAML.
@(private = "file")
_emit_ignored_slice :: proc "contextless" (f: ^Yaml_Fmt, start_pos: u32, end_pos: u32) {
	if end_pos <= start_pos {
		return
	}
	raw := _slice(f.src, start_pos, end_pos)
	orig_col := _line_column_of(f.bytes, start_pos)

	// Account for all comments embedded inside the verbatim ignored slice.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start >= end_pos {
			break
		}
		f.comment_idx += 1
		ir.doc_comment_marker(&f.b)
		f.comments_emitted += 1
	}

	// Emit line-by-line to normalize CRLF and preserve relative indentation cleanly.
	n := len(raw)
	pos := 0
	line_idx := 0
	for pos <= n {
		line_end := pos
		for line_end < n && raw[line_end] != '\n' && raw[line_end] != '\r' {
			line_end += 1
		}
		line := raw[pos:line_end]
		if line_idx == 0 {
			ir.doc_verbatim(&f.b, line)
		} else {
			if len(line) == 0 {
				ir.doc_literal_line(&f.b)
			} else {
				// Strip up to `orig_col` leading ASCII spaces so current indentation applies cleanly.
				strip := 0
				for strip < int(orig_col) && strip < len(line) && line[strip] == ' ' {
					strip += 1
				}
				ir.doc_hardline(&f.b)
				ir.doc_verbatim(&f.b, line[strip:])
			}
		}

		if line_end >= n {
			break
		}
		if raw[line_end] == '\r' && line_end + 1 < n && raw[line_end + 1] == '\n' {
			pos = line_end + 2
		} else {
			pos = line_end + 1
		}
		line_idx += 1
	}
	_mark_content_emitted(f, end_pos)
}

// =============================================================================
// Flow Sequences (`[...]`) & Flow Mappings (`{...}`)
// =============================================================================

@(private = "file")
_format_flow_sequence :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, skip_props: bool) {
	if !skip_props && _has_props(v) {
		_ = _emit_props(f, v.props)
		ir.doc_space(&f.b)
	}
	has_inner_comments := _has_comment_in_range(f, v.span.start, v.span.end)
	g := ir.doc_hard_group_begin(&f.b) if has_inner_comments else ir.doc_group_begin(&f.b)
	_format_flow_sequence_inner(f, v)
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_format_flow_sequence_inner :: proc(f: ^Yaml_Fmt, v: ^yaml.Value) {
	elems: []yaml.Value = nil
	if v._len > 0 && v.payload.seq_ptr != nil {
		elems = v.payload.seq_ptr[:v._len]
	}

	has_inner_comments := _has_comment_in_range(f, v.span.start, v.span.end)

	if len(elems) == 0 {
		if !has_inner_comments {
			ir.doc_text(&f.b, "[]")
			_mark_content_emitted(f, v.span.end)
			return
		}
		ir.doc_text(&f.b, "[")
		_mark_content_emitted(f, v.span.start + 1)
		ind := ir.doc_indent_begin(&f.b, 1)
		ir.doc_hardline(&f.b)
		_, _ = _emit_leading_comments(f, v.span.end, false, true)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, "]")
		_mark_content_emitted(f, v.span.end)
		return
	}

	ir.doc_text(&f.b, "[")
	_mark_content_emitted(f, v.span.start + 1)
	ind := ir.doc_indent_begin(&f.b, 1)
	ir.doc_softline(&f.b)

	for i in 0 ..< len(elems) {
		elem := &elems[i]
		elem_start := _node_start_offset(elem)
		emitted_c, _ := _emit_leading_comments(f, elem_start, i > 0, true)
		if emitted_c {
			ir.doc_hardline(&f.b)
		}

		_format_node(f, elem, true, false, -1)
		if f.depth_exceeded || f.b.oom_hit {
			ir.doc_indent_end(&f.b, ind)
			return
		}

		if i + 1 < len(elems) {
			ir.doc_text(&f.b, ",")
			comma_end := _find_comma_after(f.bytes, elem.span.end, _node_start_offset(&elems[i + 1]))
			_ = _emit_flow_trailing_comment(f, comma_end, v.span.end)
			ir.doc_line(&f.b)
		} else {
			_ = _emit_flow_trailing_comment(f, elem.span.end, v.span.end)
		}
	}

	// Flush any remaining comments inside `]`.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start >= v.span.end {
			break
		}
		f.comment_idx += 1
		ir.doc_hardline(&f.b)
		_emit_comment_token(f, c)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	_mark_content_emitted(f, v.span.end)
}

@(private = "file")
_format_flow_mapping :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, skip_props: bool) {
	m := v.payload.map_ptr

	// Implicit single-pair flow mapping inside a flow sequence (`[a: 1]`).
	if .Single_Pair in v.flags && m != nil && len(m.entries) == 1 {
		_format_flow_mapping_entry(f, &m.entries[0])
		_mark_content_emitted(f, v.span.end)
		return
	}

	if !skip_props && _has_props(v) {
		_ = _emit_props(f, v.props)
		ir.doc_space(&f.b)
	}

	has_inner_comments := _has_comment_in_range(f, v.span.start, v.span.end)
	g := ir.doc_hard_group_begin(&f.b) if has_inner_comments else ir.doc_group_begin(&f.b)
	_format_flow_mapping_inner(f, v)
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_format_flow_mapping_inner :: proc(f: ^Yaml_Fmt, v: ^yaml.Value) {
	m := v.payload.map_ptr
	has_inner_comments := _has_comment_in_range(f, v.span.start, v.span.end)

	if m == nil || len(m.entries) == 0 {
		if !has_inner_comments {
			ir.doc_text(&f.b, "{}")
			_mark_content_emitted(f, v.span.end)
			return
		}
		ir.doc_text(&f.b, "{")
		_mark_content_emitted(f, v.span.start + 1)
		ind := ir.doc_indent_begin(&f.b, 1)
		ir.doc_hardline(&f.b)
		_, _ = _emit_leading_comments(f, v.span.end, false, true)
		ir.doc_indent_end(&f.b, ind)
		ir.doc_hardline(&f.b)
		ir.doc_text(&f.b, "}")
		_mark_content_emitted(f, v.span.end)
		return
	}

	ir.doc_text(&f.b, "{")
	_mark_content_emitted(f, v.span.start + 1)
	ind := ir.doc_indent_begin(&f.b, 1)
	ir.doc_line(&f.b)

	for i in 0 ..< len(m.entries) {
		entry := &m.entries[i]
		entry_start := _entry_start_offset(entry)
		emitted_c, _ := _emit_leading_comments(f, entry_start, i > 0, true)
		if emitted_c {
			ir.doc_hardline(&f.b)
		}

		_format_flow_mapping_entry(f, entry)
		if f.depth_exceeded || f.b.oom_hit {
			ir.doc_indent_end(&f.b, ind)
			return
		}

		if i + 1 < len(m.entries) {
			ir.doc_text(&f.b, ",")
			comma_end := _find_comma_after(f.bytes, entry.span.end, _entry_start_offset(&m.entries[i + 1]))
			_ = _emit_flow_trailing_comment(f, comma_end, v.span.end)
			ir.doc_line(&f.b)
		} else {
			_ = _emit_flow_trailing_comment(f, entry.span.end, v.span.end)
		}
	}

	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start >= v.span.end {
			break
		}
		f.comment_idx += 1
		ir.doc_hardline(&f.b)
		_emit_comment_token(f, c)
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	_mark_content_emitted(f, v.span.end)
}

@(private = "file")
_format_flow_mapping_entry :: proc(f: ^Yaml_Fmt, entry: ^yaml.Mapping_Entry) {
	key := &entry.key
	val := &entry.value
	if _needs_explicit_key(f, key) {
		ir.doc_text(&f.b, "?")
		if !(.Implicit_Null in key.flags && !_has_props(key)) {
			ir.doc_space(&f.b)
			_format_node(f, key, true, false, -1)
		}
		if !(.Implicit_Null in val.flags && !_has_props(val)) {
			ir.doc_hardline(&f.b)
			ir.doc_text(&f.b, ":")
			ir.doc_space(&f.b)
			_format_node(f, val, true, false, -1)
		}
		return
	}
	if !(.Implicit_Null in key.flags && !_has_props(key)) {
		_format_node(f, key, true, false, -1)
	}
	if _key_needs_space_before_colon(key) {
		ir.doc_space(&f.b)
	}
	ir.doc_text(&f.b, ":")
	if !(.Implicit_Null in val.flags && !_has_props(val)) {
		ir.doc_space(&f.b)
		_format_node(f, val, true, false, -1)
	}
}

// =============================================================================
// Scalar Formatting (Plain, Quoted, Literal `|`, Folded `>`)
// =============================================================================

@(private = "file")
_format_scalar :: proc(
	f: ^Yaml_Fmt,
	v: ^yaml.Value,
	in_flow: bool,
	skip_props: bool,
	parent_orig_indent: i32,
) {
	if !skip_props && _has_props(v) {
		_ = _emit_props(f, v.props)
		if .Implicit_Null in v.flags {
			return
		}
		ir.doc_space(&f.b)
	}

	if .Implicit_Null in v.flags {
		return
	}

	switch v.style {
	case .Plain:
		_format_plain_scalar(f, v)
	case .Single_Quoted, .Double_Quoted:
		_format_quoted_scalar(f, v, in_flow)
	case .Literal, .Folded:
		_format_block_scalar(f, v, parent_orig_indent)
	}
}

@(private = "file")
_format_plain_scalar :: proc(f: ^Yaml_Fmt, v: ^yaml.Value) {
	raw := _slice(f.src, v.span.start, v.span.end)
	if !_has_newline_bytes(transmute([]u8)raw) {
		ir.doc_text(&f.b, ir.trim_trailing_ws_line(raw))
		_mark_content_emitted(f, v.span.end)
		return
	}

	// Multiline plain scalar: preserve line breaks and re-indent continuations with spaces.
	ind := ir.doc_indent_begin(&f.b, 1)
	n := len(raw)
	pos := 0
	line_idx := 0
	for pos <= n {
		line_end := pos
		for line_end < n && raw[line_end] != '\n' && raw[line_end] != '\r' {
			line_end += 1
		}
		line := _trim_inline_ws(raw[pos:line_end])
		if line_idx == 0 {
			ir.doc_text(&f.b, line)
		} else if len(line) == 0 {
			ir.doc_literal_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
			ir.doc_text(&f.b, line)
		}
		if line_end >= n {
			break
		}
		if raw[line_end] == '\r' && line_end + 1 < n && raw[line_end + 1] == '\n' {
			pos = line_end + 2
		} else {
			pos = line_end + 1
		}
		line_idx += 1
	}
	ir.doc_indent_end(&f.b, ind)
	_mark_content_emitted(f, v.span.end)
}

@(private = "file")
_format_quoted_scalar :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, in_flow: bool) {
	_ = in_flow
	raw := _slice(f.src, v.span.start, v.span.end)
	if len(raw) < 2 {
		ir.doc_text(&f.b, raw)
		_mark_content_emitted(f, v.span.end)
		return
	}

	// Multiline quoted scalar: re-indent continuation lines cleanly with spaces, preserving content.
	if _has_newline_bytes(transmute([]u8)raw) {
		ind := ir.doc_indent_begin(&f.b, 1)
		n := len(raw)
		pos := 0
		line_idx := 0
		for pos <= n {
			line_end := pos
			for line_end < n && raw[line_end] != '\n' && raw[line_end] != '\r' {
				line_end += 1
			}
			line := raw[pos:line_end]
			if line_idx == 0 {
				ir.doc_verbatim(&f.b, line)
			} else {
				trimmed := _trim_leading_inline_ws(line)
				if len(trimmed) == 0 {
					ir.doc_literal_line(&f.b)
				} else {
					ir.doc_hardline(&f.b)
					ir.doc_verbatim(&f.b, trimmed)
				}
			}
			if line_end >= n {
				break
			}
			if raw[line_end] == '\r' && line_end + 1 < n && raw[line_end + 1] == '\n' {
				pos = line_end + 2
			} else {
				pos = line_end + 1
			}
			line_idx += 1
		}
		ir.doc_indent_end(&f.b, ind)
		_mark_content_emitted(f, v.span.end)
		return
	}

	// Single-line quoted scalar: respect `opts.quotes` ONLY when 100% safe without changing
	// meaning or introducing escapes; otherwise preserve raw slice verbatim.
	want_single := f.opts.quotes == .Single
	is_single := v.style == .Single_Quoted && raw[0] == '\'' && raw[len(raw) - 1] == '\''
	is_double := v.style == .Double_Quoted && raw[0] == '"' && raw[len(raw) - 1] == '"'

	if is_single && !want_single {
		inner := raw[1:len(raw) - 1]
		if _can_safely_re_quote(inner) {
			ir.doc_text(&f.b, "\"")
			ir.doc_text(&f.b, inner)
			ir.doc_text(&f.b, "\"")
			_mark_content_emitted(f, v.span.end)
			return
		}
	} else if is_double && want_single {
		inner := raw[1:len(raw) - 1]
		if _can_safely_re_quote(inner) {
			ir.doc_text(&f.b, "'")
			ir.doc_text(&f.b, inner)
			ir.doc_text(&f.b, "'")
			_mark_content_emitted(f, v.span.end)
			return
		}
	}

	ir.doc_verbatim(&f.b, raw)
	_mark_content_emitted(f, v.span.end)
}

// Returns true iff `inner` can be switched between `'...'` and `"..."` without altering
// any escape sequence, introducing escapes, or changing meaning.
@(private = "file", require_results)
_can_safely_re_quote :: proc "contextless" (inner: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)inner
	n := len(bytes)
	for i := 0; i < n; i += 1 {
		b := bytes[i]
		if b == '\\' || b == '"' || b == '\'' || b < 0x20 || b == 0x7F {
			return false
		}
		// Reject C1 control characters (U+0080..U+009F) and Unicode line/paragraph separators (U+2028/U+2029).
		if b == 0xC2 && i + 1 < n && bytes[i + 1] >= 0x80 && bytes[i + 1] <= 0x9F {
			return false
		}
		if b == 0xE2 && i + 2 < n && bytes[i + 1] == 0x80 && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) {
			return false
		}
	}
	return true
}

@(private = "file")
_parse_block_scalar_header :: proc "contextless" (
	bytes: []u8,
	start: u32,
	end: u32,
) -> (
	indicator: u8,
	chomp: Block_Chomp,
	explicit_indent: i32,
	header_line_end: u32,
	body_start: u32,
) #no_bounds_check {
	n := min(end, u32(len(bytes)))
	if start >= n {
		return '|', .Clip, 0, start, start
	}
	indicator = bytes[start]
	p := start + 1
	for p < n {
		c := bytes[p]
		if c == '-' {
			chomp = .Strip
			p += 1
		} else if c == '+' {
			chomp = .Keep
			p += 1
		} else if c >= '1' && c <= '9' {
			explicit_indent = i32(c - '0')
			p += 1
		} else {
			break
		}
	}
	header_line_end = p
	for p < n && bytes[p] != '\n' && bytes[p] != '\r' {
		p += 1
	}
	body_start = p
	if body_start < n {
		if bytes[body_start] == '\r' && body_start + 1 < n && bytes[body_start + 1] == '\n' {
			body_start += 2
		} else {
			body_start += 1
		}
	}
	return indicator, chomp, explicit_indent, header_line_end, body_start
}

@(private = "file", require_results)
_tight_block_scalar_end :: proc "contextless" (f: ^Yaml_Fmt, v: ^yaml.Value) -> u32 #no_bounds_check {
	_, chomp, _, header_end, body_start := _parse_block_scalar_header(f.bytes, v.span.start, v.span.end)
	if chomp == .Keep {
		return v.span.end
	}
	// Strip trailing empty / space-only lines from Clip/Strip block scalars so blank lines
	// separating the block scalar from the next sibling remain visible to blank-line detection.
	n := min(v.span.end, u32(len(f.bytes)))
	if body_start >= n {
		return header_end
	}
	last_nonempty_end := header_end
	pos := body_start
	for pos <= n {
		line_end := pos
		for line_end < n && f.bytes[line_end] != '\n' && f.bytes[line_end] != '\r' {
			line_end += 1
		}
		has_nonspace := false
		for k := pos; k < line_end; k += 1 {
			if f.bytes[k] != ' ' {
				has_nonspace = true
				break
			}
		}
		if has_nonspace {
			last_nonempty_end = line_end
		}
		if line_end >= n {
			break
		}
		if f.bytes[line_end] == '\r' && line_end + 1 < n && f.bytes[line_end + 1] == '\n' {
			pos = line_end + 2
		} else {
			pos = line_end + 1
		}
	}
	return last_nonempty_end
}

@(private = "file")
_format_block_scalar :: proc(f: ^Yaml_Fmt, v: ^yaml.Value, parent_orig_indent: i32) {
	indicator, chomp, explicit_indent, header_end, body_start := _parse_block_scalar_header(
		f.bytes,
		v.span.start,
		v.span.end,
	)

	n := min(v.span.end, u32(len(f.bytes)))

	// Compute original content indentation per YAML 1.2 §8.1.1.1.
	orig_content_indent: i32 = -1
	if explicit_indent > 0 {
		base := max(parent_orig_indent, 0)
		orig_content_indent = base + explicit_indent
	}

	// Pass 1: Determine orig_content_indent (if auto), count total lines, last content line index,
	// and check whether the first content line starts with a space (requiring an explicit indent digit).
	total_lines := 0
	last_content_line := -1
	first_content_starts_with_space := false
	found_first_content := false

	if body_start < n && body_start > header_end {
		pos := body_start
		idx := 0
		for pos <= n {
			line_end := pos
			for line_end < n && f.bytes[line_end] != '\n' && f.bytes[line_end] != '\r' {
				line_end += 1
			}
			sp_count := _count_leading_spaces(f.bytes, pos, line_end)
			is_space_only := pos + u32(sp_count) == line_end

			if !is_space_only {
				if orig_content_indent < 0 {
					orig_content_indent = sp_count
				}
				if !found_first_content {
					found_first_content = true
					if sp_count > orig_content_indent {
						first_content_starts_with_space = true
					}
				}
				last_content_line = idx
			} else if orig_content_indent >= 0 && sp_count > orig_content_indent {
				// Space-only line with MORE spaces than content_indent carries content spaces!
				if !found_first_content {
					found_first_content = true
					first_content_starts_with_space = true
				}
				last_content_line = idx
			}

			total_lines += 1
			idx += 1
			if line_end >= n {
				break
			}
			if f.bytes[line_end] == '\r' && line_end + 1 < n && f.bytes[line_end + 1] == '\n' {
				pos = line_end + 2
			} else {
				pos = line_end + 1
			}
		}
	}

	// Build canonical block scalar header (e.g. `|`, `|-`, `|+`, `|2`, `|2-`, `>2+`).
	hdr_buf: [4]u8 = ---
	hdr_len := 0
	hdr_buf[hdr_len] = indicator
	hdr_len += 1
	if first_content_starts_with_space {
		hdr_buf[hdr_len] = u8('0') + f.opts.indent_width
		hdr_len += 1
	}
	switch chomp {
	case .Clip:
	case .Strip:
		hdr_buf[hdr_len] = '-'
		hdr_len += 1
	case .Keep:
		hdr_buf[hdr_len] = '+'
		hdr_len += 1
	}
	ir.doc_text_owned(&f.b, string(hdr_buf[:hdr_len]))
	_mark_content_emitted(f, header_end)

	// Emit optional trailing comment on the block scalar header line (`| # comment`).
	_ = _emit_trailing_line_comment(f, header_end)

	// Determine how many body lines to emit:
	// - Clip/Strip: emit through `last_content_line` (trailing empty lines are sibling separators).
	// - Keep (non-empty): emit ALL `total_lines` (trailing empty lines are semantically part of the scalar!).
	// - Keep (empty, no content lines): exact trailing empty line count equals '\n' count in parsed value.
	emit_lines := total_lines if chomp == .Keep else (last_content_line + 1)

	trailing_empty_lines: u32 = 0
	empty_keep_lines: u32 = 0
	if chomp == .Keep {
		if last_content_line < 0 {
			if v.kind == .String && v._len > 0 && v.payload.str_ptr != nil {
				sbytes := v.payload.str_ptr[:v._len]
				for b in sbytes {
					if b == '\n' {
						empty_keep_lines += 1
					}
				}
			}
			trailing_empty_lines = empty_keep_lines
			emit_lines = 0
		} else if total_lines > last_content_line + 1 {
			trailing_empty_lines = u32(total_lines - (last_content_line + 1))
		}
	}

	if empty_keep_lines > 0 {
		for _ in 0 ..< empty_keep_lines {
			ir.doc_literal_line(&f.b)
		}
	}

	// Pass 2: Emit content lines re-indented cleanly by 1 indent level (always spaces).
	if emit_lines > 0 && body_start < n && body_start > header_end {
		ind := ir.doc_indent_begin(&f.b, 1)
		pos := body_start
		idx := 0
		for pos <= n && idx < emit_lines {
			line_end := pos
			for line_end < n && f.bytes[line_end] != '\n' && f.bytes[line_end] != '\r' {
				line_end += 1
			}
			sp_count := _count_leading_spaces(f.bytes, pos, line_end)
			is_space_only := pos + u32(sp_count) == line_end

			if is_space_only && (orig_content_indent < 0 || sp_count <= orig_content_indent) {
				ir.doc_literal_line(&f.b)
			} else {
				strip := u32(max(orig_content_indent, 0))
				content_start := min(pos + strip, line_end)
				ir.doc_hardline(&f.b)
				// Use doc_verbatim so trailing spaces inside block scalar content are NEVER trimmed!
				ir.doc_verbatim(&f.b, f.src[content_start:line_end])
			}

			idx += 1
			if line_end >= n {
				break
			}
			if f.bytes[line_end] == '\r' && line_end + 1 < n && f.bytes[line_end + 1] == '\n' {
				pos = line_end + 2
			} else {
				pos = line_end + 1
			}
		}
		ir.doc_indent_end(&f.b, ind)
	}

	tight_end := _tight_block_scalar_end(f, v)
	_mark_content_emitted(f, tight_end)
	if chomp == .Keep {
		f.last_was_keep_block_scalar = true
		f.keep_eof_newlines = trailing_empty_lines
	}
}

// =============================================================================
// Low-Level Source / Span Scanning Helpers
// =============================================================================

@(private = "file", require_results)
_slice :: #force_inline proc "contextless" (s: string, start: u32, end: u32) -> string #no_bounds_check {
	n := u32(len(s))
	a := min(start, n)
	b := min(max(end, a), n)
	return s[a:b]
}

@(private = "file", require_results)
_line_column_of :: proc "contextless" (bytes: []u8, offset: u32) -> i32 #no_bounds_check {
	pos := min(int(offset), len(bytes))
	line_start := pos
	for line_start > 0 {
		c := bytes[line_start - 1]
		if c == '\n' || c == '\r' {
			break
		}
		line_start -= 1
	}
	return i32(pos - line_start)
}

@(private = "file", require_results)
_count_leading_spaces :: proc "contextless" (bytes: []u8, start: u32, end: u32) -> i32 #no_bounds_check {
	p := start
	for p < end && bytes[p] == ' ' {
		p += 1
	}
	return i32(p - start)
}

@(private = "file", require_results)
_has_newline_bytes :: proc "contextless" (bytes: []u8) -> bool #no_bounds_check {
	for b in bytes {
		if b == '\n' || b == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_newline_in_span :: proc "contextless" (bytes: []u8, start: u32, end: u32) -> bool #no_bounds_check {
	n := u32(len(bytes))
	a := min(start, n)
	b := min(max(end, a), n)
	for i := a; i < b; i += 1 {
		if bytes[i] == '\n' || bytes[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_trim_leading_inline_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	return s[i:]
}

@(private = "file", require_results)
_trim_inline_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r') {
		hi -= 1
	}
	return s[lo:hi]
}

// Scans forward from `from` up to `limit`, skipping whitespace, newlines, and `# ...` comments,
// returning the offset of the next `-` block sequence entry indicator.
@(private = "file", require_results)
_find_next_dash :: proc "contextless" (bytes: []u8, from: u32, limit: u32) -> u32 #no_bounds_check {
	n := min(limit, u32(len(bytes)))
	p := min(from, n)
	for p < n {
		b := bytes[p]
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' {
			p += 1
			continue
		}
		if b == '#' {
			for p < n && bytes[p] != '\n' && bytes[p] != '\r' {
				p += 1
			}
			continue
		}
		if b == '-' {
			return p
		}
		p += 1
	}
	return min(from, u32(len(bytes)))
}

// Scans forward from `from` up to `limit` for the mapping `:` value indicator, returning offset and found flag.
@(private = "file", require_results)
_find_colon_pos_after :: proc "contextless" (bytes: []u8, from: u32, limit: u32) -> (pos: u32, found: bool) #no_bounds_check {
	n := min(limit, u32(len(bytes)))
	p := min(from, n)
	for p < n {
		b := bytes[p]
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' {
			p += 1
			continue
		}
		if b == '#' {
			for p < n && bytes[p] != '\n' && bytes[p] != '\r' {
				p += 1
			}
			continue
		}
		if b == ':' {
			return p, true
		}
		break
	}
	return min(from, u32(len(bytes))), false
}

// Scans forward from `from` up to `limit` for the mapping `:` value indicator, returning offset after `:`.
@(private = "file", require_results)
_find_colon_after :: proc "contextless" (bytes: []u8, from: u32, limit: u32) -> u32 #no_bounds_check {
	pos, found := _find_colon_pos_after(bytes, from, limit)
	return (pos + 1) if found else pos
}

// Scans forward from `from` up to `limit` for a flow `,` separator, returning offset after `,`.
@(private = "file", require_results)
_find_comma_after :: proc "contextless" (bytes: []u8, from: u32, limit: u32) -> u32 #no_bounds_check {
	n := min(limit, u32(len(bytes)))
	p := min(from, n)
	for p < n {
		b := bytes[p]
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' {
			p += 1
			continue
		}
		if b == '#' {
			for p < n && bytes[p] != '\n' && bytes[p] != '\r' {
				p += 1
			}
			continue
		}
		if b == ',' {
			return p + 1
		}
		break
	}
	return min(from, u32(len(bytes)))
}

// Scans forward from `from` up to `limit` for a document marker (`---` or `...`) at line start.
@(private = "file", require_results)
_find_doc_marker_forward :: proc "contextless" (bytes: []u8, from: u32, limit: u32, ch: u8) -> u32 #no_bounds_check {
	n := min(limit, u32(len(bytes)))
	p := min(from, n)
	for p + 3 <= n {
		at_bol := p == 0 || bytes[p - 1] == '\n' || bytes[p - 1] == '\r'
		if at_bol && bytes[p] == ch && bytes[p + 1] == ch && bytes[p + 2] == ch {
			after := p + 3
			if after == u32(len(bytes)) ||
			   bytes[after] == ' ' ||
			   bytes[after] == '\t' ||
			   bytes[after] == '\n' ||
			   bytes[after] == '\r' {
				return p
			}
		}
		p += 1
	}
	return min(from, u32(len(bytes)))
}

@(private = "file", require_results)
_starts_with_doc_marker_text :: proc "contextless" (src: string, span: sp.Span) -> bool {
	s := _slice(src, span.start, span.end)
	if len(s) < 3 {
		return false
	}
	if (s[0] == '-' && s[1] == '-' && s[2] == '-') || (s[0] == '.' && s[1] == '.' && s[2] == '.') {
		return len(s) == 3 || s[3] == ' ' || s[3] == '\t' || s[3] == '\n' || s[3] == '\r'
	}
	return false
}
