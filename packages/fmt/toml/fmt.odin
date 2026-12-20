#+vet explicit-allocators
package fmt_toml

import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import toml "../../toml"

@(private = "file")
MAX_FMT_DEPTH :: u32(256)

// Formats a TOML v1.0.0 source string using `mimir_fmt:ir` and `packages/toml`.
// Allocates `res.output` in `out_arena` when non-nil, otherwise on `alloc`.
// On syntax errors, copies parser diagnostics to `diags` (if non-nil) and returns
// `ir.Format_Result{ok = false, skipped_syntax_error = true}`.
@(require_results)
format_toml :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.no_allocator", "no output allocator provided")
		return ir.Format_Result{ok = false}
	}

	norm_opts := ir.normalize_format_options(opts)

	// Per-call or caller-supplied scratch arena for TOML AST, collected items, and Doc-IR commands.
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
		init_reserve := max(uint(len(src)) * 8, uint(256 * 1024))
		if err := arena.init(&local_work, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = init_reserve,
			commit_size  = 64 * 1024,
		}); err != nil {
			_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.oom", "failed to initialize formatter work arena")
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

	sf, sf_err := source.from_string(source_id, "<toml>", src, {})
	if sf_err != nil {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_PARSE_ERROR, "fmt.toml.file_too_large", "input exceeds maximum supported source length")
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, work_alloc); bag_err == .None {
			parse_bag_ptr = &parse_bag
		}
	}

	parse_res := toml.parse(active_work, &sf, parse_bag_ptr, toml.Parse_Options{
		retain_comments = true,
	})

	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		} else {
			_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.parse_oom", "arena exhausted while parsing TOML")
		}
		return ir.Format_Result{ok = false}
	}

	if parse_res.has_errors || parse_res.doc == nil || parse_res.doc.root == nil {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	doc := parse_res.doc
	comments_in := u32(len(doc.comments))

	f: Formatter
	f.src = src
	f.opts = norm_opts
	f.work_arena = active_work
	f.work_alloc = work_alloc
	f.comments = doc.comments
	f.bom_offset = 3 if sf.has_bom else 0
	f.source_id = source_id
	f.diags = diags

	init_cmds := u32(max(len(src) / 4, int(ir.DOC_DEFAULT_CAP)))
	if !ir.doc_builder_init(&f.b, active_work, init_cmds) {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.oom", "failed to initialize Doc-IR builder")
		return ir.Format_Result{
			comments_in = comments_in,
			ok          = false,
		}
	}

	_format_document(&f, doc.root)

	if f.depth_limit_hit {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_DEPTH_LIMIT, "fmt.toml.depth_limit", "maximum TOML nesting depth exceeded")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = f.b.comment_count,
			ok           = false,
		}
	}

	if f.oom_hit || f.b.oom_hit {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.oom", "arena exhausted while formatting TOML")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = f.b.comment_count,
			ok           = false,
		}
	}

	comments_out := f.b.comment_count
	if comments_out != comments_in {
		_emit_fmt_diag(
			diags,
			source_id,
			ir.DIAG_F_COMMENT_LOSS,
			"fmt.toml.comment_loss",
			"formatted output comment count does not match input comment count",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	output, print_ok := ir.doc_print(&f.b, norm_opts, out_arena, alloc, active_work)
	if !print_ok {
		_emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.toml.print_oom", "failed to print formatted TOML output")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	return ir.Format_Result{
		output       = output,
		comments_in  = comments_in,
		comments_out = comments_out,
		changed      = (output != src),
		ok           = true,
	}
}

// =============================================================================
// Internal State & Source-Ordered Top-Level Model
// =============================================================================

@(private = "file")
Top_Item_Kind :: enum u8 {
	Header = 0,
	Entry  = 1,
}

@(private = "file")
Top_Item :: struct {
	start:       u32,
	end:         u32,
	key_end:     u32,
	is_aot:      bool,
	kind:        Top_Item_Kind,
	val:         ^toml.Value,
}

@(private = "file")
Inline_Entry :: struct {
	key_start: u32,
	key_end:   u32,
	val:       ^toml.Value,
}

@(private = "file")
Formatter :: struct {
	src:             string,
	opts:            ir.Format_Options,
	work_arena:      ^arena.Arena,
	work_alloc:      mem.Allocator,
	b:               ir.Doc_Builder,
	comments:        []toml.Comment,
	comment_idx:     int,
	bom_offset:      u32,
	last_end:        u32,
	emitted_any:     bool,
	prev_was_header: bool,
	oom_hit:         bool,
	depth_limit_hit: bool,
	source_id:       sp.Source_Id,
	diags:           ^diag.Diag_Bag,
}

// =============================================================================
// Document & Top-Level Item Formatting
// =============================================================================

@(private = "file")
_format_document :: proc(f: ^Formatter, root: ^toml.Table) {
	items: [dynamic]Top_Item
	items.allocator = f.work_alloc
	_collect_top_items(f, root, &items, 0)
	if f.oom_hit || f.depth_limit_hit {
		return
	}

	if len(items) > 1 {
		slice.sort_by(items[:], _top_item_less)
	}

	i := 0
	for i < len(items) {
		item := items[i]
		c_start := f.comment_idx
		c_end := c_start
		for c_end < len(f.comments) && f.comments[c_end].span.start < item.start {
			c_end += 1
		}

		ignore_next := false

		if item.kind == .Header {
			// Partition leading comments into detached (belonging to previous section)
			// and attached (directly preceding the table header with no blank line).
			attach_start := c_end
			next_anchor := item.start
			for attach_start > c_start {
				prev_c := f.comments[attach_start - 1]
				if ir.has_blank_line_between(f.src, prev_c.span.end, next_anchor) {
					break
				}
				attach_start -= 1
				next_anchor = prev_c.span.start
			}

			// Emit detached comments with preserved blank lines (max 1).
			for k in c_start ..< attach_start {
				_emit_standalone_comment(f, f.comments[k])
			}

			// Always separate a new section (including its attached doc comments) from prior content.
			if f.emitted_any {
				ir.doc_empty_line(&f.b)
			}

			for k in attach_start ..< c_end {
				if k > attach_start {
					ir.doc_hardline(&f.b)
				}
				c := f.comments[k]
				ctext := _comment_text_trimmed(f.src, c)
				if ir.has_ignore_directive(ctext) {
					ignore_next = true
				}
				ir.doc_text(&f.b, ctext)
				ir.doc_comment_marker(&f.b)
				f.emitted_any = true
				f.last_end = c.span.end
			}
			f.comment_idx = c_end

			if attach_start < c_end {
				ir.doc_hardline(&f.b)
			}

			if ignore_next {
				// Emit entire table section (header + its entries up to next header) verbatim.
				sec_end := i + 1
				for sec_end < len(items) && items[sec_end].kind == .Entry {
					sec_end += 1
				}
				raw_start := item.start
				raw_end := _extend_to_line_end_trimmed(f.src, items[sec_end - 1].end)
				_emit_ignored_span(f, raw_start, raw_end)
				f.emitted_any = true
				f.prev_was_header = false
				f.last_end = raw_end
				i = sec_end
				continue
			}

			_emit_table_header(f, item)
			f.emitted_any = true
			f.prev_was_header = true
			f.last_end = item.end
			_emit_trailing_comment_if_same_line(f, item.end)
			i += 1
			continue
		}

		// Top-level or section Entry.
		for k in c_start ..< c_end {
			c := f.comments[k]
			if f.emitted_any && ir.has_blank_line_between(f.src, f.last_end, c.span.start) {
				ignore_next = false
			}
			_emit_standalone_comment(f, c)
			ctext := _comment_text_trimmed(f.src, c)
			if ir.has_ignore_directive(ctext) {
				ignore_next = true
			}
		}
		f.comment_idx = c_end

		if f.emitted_any {
			has_blank := ir.has_blank_line_between(f.src, f.last_end, item.start)
			if has_blank {
				ignore_next = false
			}
			if f.prev_was_header && c_start == c_end {
				ir.doc_hardline(&f.b)
			} else if has_blank {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}

		if ignore_next {
			raw_start := item.start
			raw_end := _extend_to_line_end_trimmed(f.src, item.end)
			_emit_ignored_span(f, raw_start, raw_end)
			f.emitted_any = true
			f.prev_was_header = false
			f.last_end = raw_end
			i += 1
			continue
		}

		_emit_normalized_key_path(&f.b, _slice_bounds(f.src, item.start, item.key_end))
		ir.doc_text(&f.b, " = ")
		_format_value(f, item.val, in_inline = false, depth = 0)
		f.emitted_any = true
		f.prev_was_header = false
		f.last_end = item.end
		_emit_trailing_comment_if_same_line(f, item.end)
		i += 1
	}

	// Flush remaining EOF comments preserving single blank lines.
	for f.comment_idx < len(f.comments) {
		_emit_standalone_comment(f, f.comments[f.comment_idx])
		f.comment_idx += 1
	}
}

@(private = "file")
_collect_top_items :: proc(
	f: ^Formatter,
	tbl: ^toml.Table,
	out: ^[dynamic]Top_Item,
	depth: u32,
) {
	if tbl == nil || f.oom_hit || f.depth_limit_hit {
		return
	}
	if depth > MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}

	for &entry in tbl.entries {
		v := &entry.value
		if v.kind == .Table && v.table != nil && v.table.kind != .Inline {
			sub := v.table
			if sub.kind == .Standard && !sp.is_none(sub.header_span) {
				if _, err := append(out, Top_Item{
					start  = sub.header_span.start,
					end    = sub.header_span.end,
					is_aot = false,
					kind   = .Header,
				}); err != .None {
					f.oom_hit = true
					return
				}
			}
			_collect_top_items(f, sub, out, depth + 1)
			continue
		}

		if v.kind == .Array && v.is_array_of_tables {
			for &elem in v.array {
				if elem.kind == .Table && elem.table != nil {
					sub := elem.table
					if !sp.is_none(sub.header_span) {
						if _, err := append(out, Top_Item{
							start  = sub.header_span.start,
							end    = sub.header_span.end,
							is_aot = true,
							kind   = .Header,
						}); err != .None {
							f.oom_hit = true
							return
						}
					}
					_collect_top_items(f, sub, out, depth + 1)
				}
			}
			continue
		}

		stmt_start := _find_line_stmt_start(f.src, entry.key_span.start, f.bom_offset)
		if _, err := append(out, Top_Item{
			start   = stmt_start,
			end     = v.span.end,
			key_end = entry.key_span.end,
			kind    = .Entry,
			val     = v,
		}); err != .None {
			f.oom_hit = true
			return
		}
	}
}

@(private = "file", require_results)
_top_item_less :: proc(a, b: Top_Item) -> bool {
	if a.start != b.start {
		return a.start < b.start
	}
	return a.end < b.end
}

// =============================================================================
// Headers, Keys & Comments
// =============================================================================

@(private = "file")
_emit_table_header :: proc(f: ^Formatter, item: Top_Item) {
	raw := _slice_bounds(f.src, item.start, item.end)
	if item.is_aot {
		ir.doc_text(&f.b, "[[")
		if len(raw) >= 4 {
			_emit_normalized_key_path(&f.b, raw[2:len(raw) - 2])
		}
		ir.doc_text(&f.b, "]]")
	} else {
		ir.doc_text(&f.b, "[")
		if len(raw) >= 2 {
			_emit_normalized_key_path(&f.b, raw[1:len(raw) - 1])
		}
		ir.doc_text(&f.b, "]")
	}
}

// Emits a normalized TOML key path (bare, basic-quoted, or literal-quoted segments)
// stripping whitespace around '.' while preserving each segment's exact quoting zero-copy.
@(private = "file")
_emit_normalized_key_path :: proc(b: ^ir.Doc_Builder, raw: string) #no_bounds_check {
	n := len(raw)
	i := 0
	seg_count := 0

	for i < n {
		for i < n && (raw[i] == ' ' || raw[i] == '\t') {
			i += 1
		}
		if i >= n {
			break
		}
		if raw[i] == '.' {
			i += 1
			continue
		}
		if seg_count > 0 {
			ir.doc_text(b, ".")
		}

		seg_start := i
		if raw[i] == '"' {
			i += 1
			for i < n {
				if raw[i] == '\\' && i + 1 < n {
					i += 2
					continue
				}
				if raw[i] == '"' {
					i += 1
					break
				}
				i += 1
			}
		} else if raw[i] == '\'' {
			i += 1
			for i < n {
				if raw[i] == '\'' {
					i += 1
					break
				}
				i += 1
			}
		} else {
			for i < n && raw[i] != ' ' && raw[i] != '\t' && raw[i] != '.' {
				i += 1
			}
		}

		ir.doc_text(b, raw[seg_start:i])
		seg_count += 1
	}
}

@(private = "file")
_emit_standalone_comment :: proc(f: ^Formatter, c: toml.Comment) {
	if f.emitted_any {
		if ir.has_blank_line_between(f.src, f.last_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}
	ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
	ir.doc_comment_marker(&f.b)
	f.emitted_any = true
	f.prev_was_header = false
	f.last_end = c.span.end
}

@(private = "file")
_emit_trailing_comment_if_same_line :: proc(f: ^Formatter, item_end: u32) {
	if f.comment_idx >= len(f.comments) {
		return
	}
	c := f.comments[f.comment_idx]
	if ir.count_newlines_between(f.src, item_end, c.span.start) != 0 {
		return
	}
	sf := ir.doc_line_suffix_begin(&f.b)
	ir.doc_space(&f.b)
	ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
	ir.doc_comment_marker(&f.b)
	ir.doc_line_suffix_end(&f.b, sf)
	f.comment_idx += 1
	f.last_end = c.span.end
}

@(private = "file")
_emit_ignored_span :: proc(f: ^Formatter, raw_start: u32, raw_end: u32) {
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < raw_end {
		if f.comments[f.comment_idx].span.start >= raw_start {
			ir.doc_comment_marker(&f.b)
		}
		f.comment_idx += 1
	}
	raw := _slice_bounds(f.src, raw_start, raw_end)
	// Normalize structural CRLF -> LF outside multiline string literals so string values stay bit-exact.
	if _has_cr(raw) && !_contains_multiline_quote(raw) {
		_emit_verbatim_normalized(f, raw)
	} else {
		ir.doc_verbatim(&f.b, raw)
	}
}

@(private = "file")
_emit_verbatim_normalized :: proc(f: ^Formatter, s: string) {
	if len(s) == 0 || f.b.oom_hit {
		return
	}
	if !_has_cr(s) {
		ir.doc_verbatim(&f.b, s)
		return
	}
	buf, err := arena.alloc_slice(f.work_arena, u8, len(s))
	if err != nil {
		f.oom_hit = true
		return
	}
	bytes := transmute([]u8)s
	w := 0
	for i := 0; i < len(bytes); i += 1 {
		b := bytes[i]
		if b == '\r' {
			if i + 1 < len(bytes) && bytes[i + 1] == '\n' {
				continue
			}
			buf[w] = '\n'
			w += 1
		} else {
			buf[w] = b
			w += 1
		}
	}
	ir.doc_verbatim(&f.b, string(buf[:w]))
}

// =============================================================================
// Value Formatting: Scalars, Arrays, Inline Tables
// =============================================================================

@(private = "file")
_format_value :: proc(f: ^Formatter, v: ^toml.Value, in_inline: bool, depth: u32) {
	if v == nil || f.oom_hit || f.depth_limit_hit {
		return
	}
	if depth > MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}

	switch v.kind {
	case .String:
		raw := _slice_span(f.src, v.span)
		if _has_newline(raw) {
			// TOML v1.0.0 preserves raw CRLF inside multiline strings; emit verbatim to keep exact string value.
			ir.doc_verbatim(&f.b, raw)
		} else {
			ir.doc_text(&f.b, raw)
		}

	case .Integer, .Float, .Bool, .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		ir.doc_text(&f.b, _slice_span(f.src, v.span))

	case .Array:
		_format_array(f, v, in_inline, depth + 1)

	case .Table:
		_format_inline_table(f, v.table, depth + 1)
	}
}

@(private = "file")
_format_array :: proc(f: ^Formatter, v: ^toml.Value, in_inline: bool, depth: u32) {
	elems := v.array
	has_comments := _has_comments_before(f, v.span.end)

	if len(elems) == 0 {
		if !has_comments {
			ir.doc_text(&f.b, "[]")
			return
		}
		_format_empty_array_with_comments(f, v)
		return
	}

	if has_comments {
		_format_array_with_comments(f, v, depth)
		return
	}

	// Inside an inline table, keep comment-free single-line arrays compact on one line
	// so TOML 1.0 inline tables stay single-line without trailing commas.
	if in_inline && !_value_has_multiline_string(f.src, v, 0) {
		ir.doc_text(&f.b, "[")
		for i in 0 ..< len(elems) {
			if i > 0 {
				ir.doc_text(&f.b, ", ")
			}
			_format_value(f, &elems[i], in_inline = true, depth = depth)
		}
		ir.doc_text(&f.b, "]")
		return
	}

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "[")
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_softline(&f.b)
	for i in 0 ..< len(elems) {
		if i > 0 {
			ir.doc_text(&f.b, ",")
			ir.doc_line(&f.b)
		}
		_format_value(f, &elems[i], in_inline = false, depth = depth)
	}
	if f.opts.trailing_commas == .All {
		ir.doc_if_break_text(&f.b, ",")
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_format_empty_array_with_comments :: proc(f: ^Formatter, v: ^toml.Value) {
	ir.doc_text(&f.b, "[")
	prev_end := v.span.start + 1

	// Preserve a comment on the same line as '['.
	if f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start < v.span.end && ir.count_newlines_between(f.src, v.span.start, c.span.start) == 0 {
			sf := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
			ir.doc_comment_marker(&f.b)
			ir.doc_line_suffix_end(&f.b, sf)
			f.comment_idx += 1
			prev_end = c.span.end
		}
	}

	ind := ir.doc_indent_begin(&f.b)
	first := true
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < v.span.end {
		c := f.comments[f.comment_idx]
		if !first && ir.has_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
		ir.doc_comment_marker(&f.b)
		f.comment_idx += 1
		prev_end = c.span.end
		first = false
	}
	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "]")
}

@(private = "file")
_format_array_with_comments :: proc(f: ^Formatter, v: ^toml.Value, depth: u32) {
	elems := v.array
	ir.doc_text(&f.b, "[")
	prev_end := v.span.start + 1

	// Preserve a trailing comment on the opening '[' line.
	if f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.start < elems[0].span.start && ir.count_newlines_between(f.src, v.span.start, c.span.start) == 0 {
			sf := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
			ir.doc_comment_marker(&f.b)
			ir.doc_line_suffix_end(&f.b, sf)
			f.comment_idx += 1
			prev_end = c.span.end
		}
	}

	ind := ir.doc_indent_begin(&f.b)
	first_in_body := true

	for i in 0 ..< len(elems) {
		elem := &elems[i]
		ignore_elem := false

		// Emit comments before this element.
		for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < elem.span.start {
			c := f.comments[f.comment_idx]
			has_blank := !first_in_body && _has_true_blank_line_between(f.src, prev_end, c.span.start)
			if has_blank {
				ignore_elem = false
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
			ctext := _comment_text_trimmed(f.src, c)
			if ir.has_ignore_directive(ctext) {
				ignore_elem = true
			}
			ir.doc_text(&f.b, ctext)
			ir.doc_comment_marker(&f.b)
			f.comment_idx += 1
			prev_end = c.span.end
			first_in_body = false
		}

		has_blank_before_elem := !first_in_body && _has_true_blank_line_between(f.src, prev_end, elem.span.start)
		if has_blank_before_elem {
			ignore_elem = false
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}

		if ignore_elem {
			_emit_ignored_span(f, elem.span.start, elem.span.end)
		} else {
			_format_value(f, elem, in_inline = false, depth = depth)
		}

		is_last := (i == len(elems) - 1)
		if !is_last || f.opts.trailing_commas == .All {
			ir.doc_text(&f.b, ",")
		}
		prev_end = elem.span.end
		first_in_body = false

		// Attach a same-line trailing comment after this element (before or after comma in source).
		next_limit := elems[i + 1].span.start if !is_last else v.span.end
		if f.comment_idx < len(f.comments) {
			c := f.comments[f.comment_idx]
			if c.span.start < next_limit && ir.count_newlines_between(f.src, elem.span.end, c.span.start) == 0 {
				sf := ir.doc_line_suffix_begin(&f.b)
				ir.doc_space(&f.b)
				ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
				ir.doc_comment_marker(&f.b)
				ir.doc_line_suffix_end(&f.b, sf)
				f.comment_idx += 1
				prev_end = c.span.end
			}
		}
	}

	// Emit trailing comments inside array before closing ']'.
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < v.span.end {
		c := f.comments[f.comment_idx]
		if !first_in_body && _has_true_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		ir.doc_text(&f.b, _comment_text_trimmed(f.src, c))
		ir.doc_comment_marker(&f.b)
		f.comment_idx += 1
		prev_end = c.span.end
		first_in_body = false
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, "]")
}

@(private = "file")
_format_inline_table :: proc(f: ^Formatter, tbl: ^toml.Table, depth: u32) {
	if tbl == nil || len(tbl.entries) == 0 {
		ir.doc_text(&f.b, "{}")
		return
	}
	if depth > MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}

	// Collect all leaf entries inside this inline table (expanding implicit dotted sub-tables),
	// then sort by source byte offset so interleaved dotted keys keep exact source order.
	entries: [dynamic]Inline_Entry
	entries.allocator = f.work_alloc
	_collect_inline_entries(f, tbl, &entries, depth)
	if f.oom_hit || f.depth_limit_hit {
		return
	}
	if len(entries) == 0 {
		ir.doc_text(&f.b, "{}")
		return
	}
	if len(entries) > 1 {
		slice.sort_by(entries[:], _inline_entry_less)
	}

	// TOML v1.0.0 forbids newlines and trailing commas inside inline tables.
	ir.doc_text(&f.b, "{ ")
	for i in 0 ..< len(entries) {
		if i > 0 {
			ir.doc_text(&f.b, ", ")
		}

		// Locate exact start of the (possibly dotted) key by scanning forward from '{' or previous ','.
		key_start: u32
		if i == 0 {
			key_start = _skip_ws_forward(f.src, tbl.span.start + 1, entries[i].key_end)
		} else {
			pos := _skip_ws_forward(f.src, entries[i - 1].val.span.end, entries[i].key_end)
			if int(pos) < len(f.src) && f.src[pos] == ',' {
				pos += 1
			}
			key_start = _skip_ws_forward(f.src, pos, entries[i].key_end)
		}

		_emit_normalized_key_path(&f.b, _slice_bounds(f.src, key_start, entries[i].key_end))
		ir.doc_text(&f.b, " = ")
		_format_value(f, entries[i].val, in_inline = true, depth = depth)
	}
	ir.doc_text(&f.b, " }")
}

@(private = "file")
_collect_inline_entries :: proc(
	f: ^Formatter,
	tbl: ^toml.Table,
	out: ^[dynamic]Inline_Entry,
	depth: u32,
) {
	if tbl == nil || f.oom_hit || f.depth_limit_hit {
		return
	}
	if depth > MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	for &entry in tbl.entries {
		v := &entry.value
		if v.kind == .Table && v.table != nil && v.table.kind == .Implicit_Dotted {
			_collect_inline_entries(f, v.table, out, depth + 1)
			continue
		}
		if _, err := append(out, Inline_Entry{
			key_start = entry.key_span.start,
			key_end   = entry.key_span.end,
			val       = v,
		}); err != .None {
			f.oom_hit = true
			return
		}
	}
}

@(private = "file", require_results)
_inline_entry_less :: proc(a, b: Inline_Entry) -> bool {
	return a.key_start < b.key_start
}

// =============================================================================
// Span, Whitespace & Diagnostic Helpers
// =============================================================================

@(private = "file", require_results)
_slice_span :: #force_inline proc "contextless" (src: string, span: sp.Span) -> string {
	return _slice_bounds(src, span.start, span.end)
}

@(private = "file", require_results)
_slice_bounds :: #force_inline proc "contextless" (src: string, start: u32, end: u32) -> string {
	n := u32(len(src))
	s := min(start, n)
	e := min(end, n)
	if s >= e {
		return ""
	}
	return src[s:e]
}

@(private = "file", require_results)
_comment_text_trimmed :: #force_inline proc "contextless" (src: string, c: toml.Comment) -> string {
	return ir.trim_trailing_ws_line(_slice_span(src, c.span))
}

@(private = "file", require_results)
_has_comments_before :: #force_inline proc "contextless" (f: ^Formatter, end_off: u32) -> bool {
	return f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < end_off
}

// Finds the byte offset of the first non-horizontal-whitespace byte on the line containing `key_start`.
@(private = "file", require_results)
_find_line_stmt_start :: proc "contextless" (src: string, key_start: u32, bom_offset: u32) -> u32 #no_bounds_check {
	n := u32(len(src))
	pos := min(key_start, n)
	for pos > bom_offset {
		c := src[pos - 1]
		if c == '\n' || c == '\r' {
			break
		}
		pos -= 1
	}
	for pos < key_start && pos < n {
		c := src[pos]
		if c != ' ' && c != '\t' {
			break
		}
		pos += 1
	}
	return pos
}

@(private = "file", require_results)
_skip_ws_forward :: proc "contextless" (src: string, pos: u32, limit: u32) -> u32 #no_bounds_check {
	n := min(limit, u32(len(src)))
	p := min(pos, n)
	for p < n {
		c := src[p]
		if c != ' ' && c != '\t' {
			break
		}
		p += 1
	}
	return p
}

// Extends `end_off` to the end of its line (before '\r'/'\n'), trimming trailing horizontal whitespace.
@(private = "file", require_results)
_extend_to_line_end_trimmed :: proc "contextless" (src: string, end_off: u32) -> u32 #no_bounds_check {
	n := u32(len(src))
	p := min(end_off, n)
	for p < n && src[p] != '\n' && src[p] != '\r' {
		p += 1
	}
	for p > end_off {
		c := src[p - 1]
		if c != ' ' && c != '\t' {
			break
		}
		p -= 1
	}
	return p
}

@(private = "file", require_results)
_has_true_blank_line_between :: proc "contextless" (src: string, start_off: u32, end_off: u32) -> bool #no_bounds_check {
	n := len(src)
	s := min(int(start_off), n)
	e := min(int(end_off), n)
	if s >= e {
		return false
	}
	seen_nl := false
	line_has_non_ws := false
	for i := s; i < e; i += 1 {
		c := src[i]
		if c == '\n' {
			if seen_nl && !line_has_non_ws {
				return true
			}
			seen_nl = true
			line_has_non_ws = false
		} else if c == '\r' {
			if i + 1 >= e || src[i + 1] != '\n' {
				if seen_nl && !line_has_non_ws {
					return true
				}
				seen_nl = true
				line_has_non_ws = false
			}
		} else if c != ' ' && c != '\t' {
			line_has_non_ws = true
		}
	}
	return false
}

@(private = "file", require_results)
_contains_multiline_quote :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) < 3 {
		return false
	}
	for i in 0 ..< len(s) - 2 {
		c := s[i]
		if (c == '"' || c == '\'') && s[i + 1] == c && s[i + 2] == c {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_cr :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_newline :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == '\n' || s[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_value_has_multiline_string :: proc "contextless" (src: string, v: ^toml.Value, depth: u32) -> bool {
	if v == nil || depth > 64 {
		return false
	}
	#partial switch v.kind {
	case .String:
		return _has_newline(_slice_span(src, v.span))
	case .Array:
		for i in 0 ..< len(v.array) {
			if _value_has_multiline_string(src, &v.array[i], depth + 1) {
				return true
			}
		}
	case .Table:
		if v.table != nil {
			for i in 0 ..< len(v.table.entries) {
				if _value_has_multiline_string(src, &v.table.entries[i].value, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
_emit_fmt_diag :: proc(
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	code: diag.Diag_Code,
	tag: string,
	hint: string,
) {
	if diags == nil {
		return
	}
	diag.bag_push(diags, diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}
