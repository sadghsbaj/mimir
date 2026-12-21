#+vet explicit-allocators
package fmt_md

import "base:intrinsics"
import "core:mem"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import md "../../md"

@(private = "file")
MAX_FORMAT_DEPTH :: u32(512)

@(private = "file")
WORK_ARENA_RESERVE :: uint(2 * 1024 * 1024)

@(private = "file")
WORK_ARENA_COMMIT :: uint(64 * 1024)

@(private = "file")
PREFIX_INLINE_CAP :: 32

@(private = "file")
BATCH_CHUNK_MAX :: 128

@(private = "file")
Batched_Code_Entry :: struct {
	cb:        ^md.Code_Block,
	formatted: string,
	lang:      ir.Embedded_Lang,
	has_res:   bool,
}

// Formats a CommonMark + GFM Markdown document cleanly and idempotently using `packages/md`.
//
// Features:
// - Canonical ATX headings (`#`..`######`), thematic breaks (`---`), and `-` / `N.` lists.
// - Semantic-safe inline formatting (emphasis, strong, strikethrough, minimal code spans,
//   links/images, autolinks, hard breaks, inline HTML, and context-aware punctuation escaping).
// - UTF-8 display-width aligned GFM tables (`---`, `:---`, `:---:`, `---:`).
// - Fenced code block formatting with optional embedded language delegation via `embedded`.
// - Verbatim HTML blocks, `<!-- mimir-fmt-ignore -->` next-block preservation, and YAML/TOML frontmatter.
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
@(require_results)
format_md :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	embedded: ir.Embedded_Hook = {},
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	batch_embedded: bool = false,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		_push_fmt_diag(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.md.no_allocator",
			"either out_arena or alloc must be non-nil",
		)
		return ir.Format_Result{ok = false}
	}

	eff_source_id := source_id if source_id != sp.SOURCE_ID_NONE else sp.SOURCE_ID_FIRST
	eff_opts := ir.normalize_format_options(opts)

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
			_push_fmt_diag(
				diags,
				eff_source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.md.oom",
				"failed to initialize Markdown formatter arena",
			)
			return ir.Format_Result{ok = false}
		}
		active_work = &local_work
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_work)
	}

	sf, sf_err := source.from_string(eff_source_id, "<md>", src, {})
	if sf_err != nil {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_PARSE_ERROR,
			"fmt.md.source_too_large",
			"input exceeds maximum supported source length",
		)
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if b_err := diag.bag_init(&parse_bag, {}, arena.allocator(active_work)); b_err != .None {
			_push_fmt_diag(
				diags,
				eff_source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.md.oom",
				"failed to initialize Markdown parse diagnostic bag",
			)
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	parse_res := md.parse(active_work, &sf, parse_bag_ptr, md.MD_OPTIONS_DOCS)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.md.oom",
			"arena exhausted while parsing Markdown",
		)
		return ir.Format_Result{ok = false}
	}

	if parse_res.has_errors || parse_res.doc == nil {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	doc := parse_res.doc
	if len(doc.blocks) == 0 {
		return ir.Format_Result{
			output  = "",
			changed = len(src) > 0,
			ok      = true,
		}
	}

	f: Md_Fmt
	f.src = src
	f.doc = doc
	f.opts = eff_opts
	f.embedded = embedded
	f.work_arena = active_work
	f.w.at_line_start = true
	f.w.buf.a = active_work

	init_cap := max(len(src) + len(src) / 4 + 64, 256)
	if !_buf_init(&f.w.buf, active_work, init_cap) {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.md.oom",
			"failed to initialize Markdown output buffer",
		)
		return ir.Format_Result{ok = false}
	}

	if batch_embedded && f.embedded.proc_ != nil {
		_preformat_batched_code_blocks(&f, doc.blocks)
	}

	_format_block_list(&f, doc.blocks, tight = false)
	if !f.oom_hit && !f.depth_exceeded && f.w.buf.len > 0 && !f.w.at_line_start {
		_w_newline(&f.w)
	}

	if f.depth_exceeded {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_DEPTH_LIMIT,
			"fmt.md.depth_limit",
			"Markdown nesting depth exceeded formatter limit",
		)
		return ir.Format_Result{ok = false}
	}
	if f.oom_hit || f.w.buf.oom_hit {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.md.oom",
			"arena exhausted while formatting Markdown",
		)
		return ir.Format_Result{ok = false}
	}

	raw_out := _buf_string(&f.w.buf)
	if len(raw_out) == 0 {
		return ir.Format_Result{
			output  = "",
			changed = len(src) > 0,
			ok      = true,
		}
	}

	final_out, copy_ok := _copy_output(raw_out, out_arena, alloc)
	if !copy_ok {
		_push_fmt_diag(
			diags,
			eff_source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.md.oom",
			"failed to allocate formatted Markdown output",
		)
		return ir.Format_Result{ok = false}
	}

	return ir.Format_Result{
		output  = final_out,
		changed = final_out != src,
		ok      = true,
	}
}

// =============================================================================
// Formatter State & Prefix-Aware Arena Writer
// =============================================================================

@(private = "file")
Byte_Buf :: struct {
	a:       ^arena.Arena,
	data:    []u8,
	len:     int,
	oom_hit: bool,
}

@(private = "file")
Prefix_Segment :: struct {
	first_line: string,
	cont_line:  string,
	blank_line: string,
	used_first: bool,
}

@(private = "file")
Md_Writer :: struct {
	buf:               Byte_Buf,
	prefixes_overflow: []Prefix_Segment,
	prefix_len:        int,
	at_line_start:     bool,
	prefixes_inline:   [PREFIX_INLINE_CAP]Prefix_Segment,
}

@(private = "file")
Inline_Ctx :: struct {
	in_heading:            bool,
	in_table_cell:         bool,
	in_link_label:         bool,
	line_start_ready:      bool,
	has_link_defs:         bool,
	parent_emph_char:      u8,
	parent_strong:         bool,
	prev_emph_char:        u8,
	prev_was_shortcut_ref: bool,
	has_bracket_tail:      bool,
}

@(private = "file")
Md_Fmt :: struct {
	src:             string,
	doc:             ^md.Document,
	work_arena:      ^arena.Arena,
	embedded:        ir.Embedded_Hook,
	batched_entries: []Batched_Code_Entry,
	batch_cursor:    int,
	opts:            ir.Format_Options,
	w:               Md_Writer,
	depth:           u32,
	depth_exceeded:  bool,
	oom_hit:         bool,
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
_copy_output :: proc(
	s: string,
	out_arena: ^arena.Arena,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	if out_arena != nil {
		cloned, err := arena.alloc_string(out_arena, s)
		if err != nil {
			return "", false
		}
		return cloned, true
	}
	buf, err := make([]u8, len(s), alloc)
	if err != .None {
		return "", false
	}
	copy(buf, s)
	return string(buf), true
}

@(private = "file", require_results)
_buf_init :: proc "contextless" (b: ^Byte_Buf, a: ^arena.Arena, initial_cap: int) -> bool {
	b.a = a
	b.len = 0
	b.oom_hit = false
	if a == nil {
		b.oom_hit = true
		return false
	}
	cap_val := max(initial_cap, 64)
	slice, err := arena.alloc_slice(a, u8, cap_val)
	if err != nil {
		b.oom_hit = true
		return false
	}
	b.data = slice
	return true
}

@(private = "file", cold, require_results)
_buf_grow :: #force_no_inline proc "contextless" (b: ^Byte_Buf, extra: int) -> bool {
	if b.oom_hit || b.a == nil {
		b.oom_hit = true
		return false
	}
	needed, ov := intrinsics.overflow_add(b.len, extra)
	if ov {
		b.oom_hit = true
		return false
	}
	new_cap := max(len(b.data) * 2, 128)
	for new_cap < needed {
		doubled, dov := intrinsics.overflow_mul(new_cap, 2)
		if dov {
			b.oom_hit = true
			return false
		}
		new_cap = doubled
	}
	next_data, err := arena.alloc_slice(b.a, u8, new_cap)
	if err != nil {
		b.oom_hit = true
		return false
	}
	if b.len > 0 {
		copy(next_data[:b.len], b.data[:b.len])
	}
	b.data = next_data
	return true
}

@(private = "file")
_buf_write_byte :: #force_inline proc "contextless" (b: ^Byte_Buf, c: u8) #no_bounds_check {
	if intrinsics.unlikely(b.oom_hit) {
		return
	}
	if intrinsics.unlikely(b.len >= len(b.data)) {
		if !_buf_grow(b, 1) {
			return
		}
	}
	b.data[b.len] = c
	b.len += 1
}

@(private = "file")
_buf_write_str :: #force_inline proc "contextless" (b: ^Byte_Buf, s: string) #no_bounds_check {
	n := len(s)
	if n == 0 || intrinsics.unlikely(b.oom_hit) {
		return
	}
	cur := b.len
	if intrinsics.unlikely(cur + n > len(b.data)) {
		if !_buf_grow(b, n) {
			return
		}
	}
	if n <= 8 {
		for i in 0 ..< n {
			b.data[cur + i] = s[i]
		}
	} else {
		copy(b.data[cur:cur + n], s)
	}
	b.len = cur + n
}

@(private = "file")
_buf_write_repeat :: proc "contextless" (b: ^Byte_Buf, c: u8, count: int) #no_bounds_check {
	if count <= 0 || intrinsics.unlikely(b.oom_hit) {
		return
	}
	if intrinsics.unlikely(b.len + count > len(b.data)) {
		if !_buf_grow(b, count) {
			return
		}
	}
	for i in 0 ..< count {
		b.data[b.len + i] = c
	}
	b.len += count
}

@(private = "file", require_results)
_buf_string :: #force_inline proc "contextless" (b: ^Byte_Buf) -> string {
	if b.len == 0 || len(b.data) == 0 {
		return ""
	}
	return string(b.data[:b.len])
}

@(private = "file", require_results)
_w_prefix_ptr :: #force_inline proc "contextless" (w: ^Md_Writer, idx: int) -> ^Prefix_Segment #no_bounds_check {
	if idx < PREFIX_INLINE_CAP {
		return &w.prefixes_inline[idx]
	}
	return &w.prefixes_overflow[idx - PREFIX_INLINE_CAP]
}

@(private = "file")
_w_push_prefix :: proc "contextless" (w: ^Md_Writer, seg: Prefix_Segment) {
	if w.buf.oom_hit {
		return
	}
	pos := w.prefix_len
	if pos < PREFIX_INLINE_CAP {
		w.prefixes_inline[pos] = seg
		w.prefix_len = pos + 1
		return
	}
	ov_idx := pos - PREFIX_INLINE_CAP
	if ov_idx >= len(w.prefixes_overflow) {
		new_cap := max(len(w.prefixes_overflow) * 2, 32)
		next_slice, err := arena.alloc_slice(w.buf.a, Prefix_Segment, new_cap)
		if err != nil {
			w.buf.oom_hit = true
			return
		}
		if ov_idx > 0 {
			copy(next_slice[:ov_idx], w.prefixes_overflow[:ov_idx])
		}
		w.prefixes_overflow = next_slice
	}
	w.prefixes_overflow[ov_idx] = seg
	w.prefix_len = pos + 1
}

@(private = "file")
_w_pop_prefix :: #force_inline proc "contextless" (w: ^Md_Writer) {
	if w.prefix_len > 0 {
		w.prefix_len -= 1
	}
}

@(private = "file")
_w_ensure_prefix :: proc "contextless" (w: ^Md_Writer) {
	if !w.at_line_start || w.buf.oom_hit {
		return
	}
	for i in 0 ..< w.prefix_len {
		seg := _w_prefix_ptr(w, i)
		if !seg.used_first {
			_buf_write_str(&w.buf, seg.first_line)
			seg.used_first = true
		} else {
			_buf_write_str(&w.buf, seg.cont_line)
		}
	}
	w.at_line_start = false
}

// Emits active prefix for an empty container (e.g. empty list item `-` or empty blockquote `>`)
// without trailing spaces.
@(private = "file")
_w_emit_empty_marker :: proc "contextless" (w: ^Md_Writer) {
	if w.buf.oom_hit {
		return
	}
	last_nonempty := -1
	for i in 0 ..< w.prefix_len {
		seg := _w_prefix_ptr(w, i)
		piece := seg.first_line if !seg.used_first else seg.cont_line
		if len(ir.trim_trailing_ws_line(piece)) > 0 {
			last_nonempty = i
		}
	}
	if last_nonempty >= 0 {
		for i in 0 ..< last_nonempty {
			seg := _w_prefix_ptr(w, i)
			if !seg.used_first {
				_buf_write_str(&w.buf, seg.first_line)
				seg.used_first = true
			} else {
				_buf_write_str(&w.buf, seg.cont_line)
			}
		}
		last_seg := _w_prefix_ptr(w, last_nonempty)
		piece := last_seg.first_line if !last_seg.used_first else last_seg.cont_line
		last_seg.used_first = true
		_buf_write_str(&w.buf, ir.trim_trailing_ws_line(piece))
	}
	w.at_line_start = false
}

// Emits blank-line prefixes (e.g. `>` inside blockquotes, `  >` for blockquote in list item,
// or empty string inside pure lists/document root).
@(private = "file")
_w_emit_blank_line_prefix :: proc "contextless" (w: ^Md_Writer) {
	if w.buf.oom_hit {
		return
	}
	last_visible := -1
	for i in 0 ..< w.prefix_len {
		seg := _w_prefix_ptr(w, i)
		if len(seg.blank_line) > 0 {
			last_visible = i
		}
	}
	if last_visible < 0 {
		return
	}
	for i in 0 ..< last_visible {
		seg := _w_prefix_ptr(w, i)
		if !seg.used_first {
			_buf_write_str(&w.buf, seg.first_line)
			seg.used_first = true
		} else {
			_buf_write_str(&w.buf, seg.cont_line)
		}
	}
	last_seg := _w_prefix_ptr(w, last_visible)
	last_seg.used_first = true
	_buf_write_str(&w.buf, last_seg.blank_line)
}

@(private = "file")
_w_write_byte :: #force_inline proc "contextless" (w: ^Md_Writer, c: u8) {
	_w_ensure_prefix(w)
	_buf_write_byte(&w.buf, c)
}

@(private = "file")
_w_write_str :: #force_inline proc "contextless" (w: ^Md_Writer, s: string) {
	if len(s) == 0 {
		return
	}
	_w_ensure_prefix(w)
	_buf_write_str(&w.buf, s)
}

@(private = "file")
_w_write_repeat :: proc "contextless" (w: ^Md_Writer, c: u8, count: int) {
	if count <= 0 {
		return
	}
	_w_ensure_prefix(w)
	_buf_write_repeat(&w.buf, c, count)
}

@(private = "file")
_w_newline :: #force_inline proc "contextless" (w: ^Md_Writer) {
	_buf_write_byte(&w.buf, '\n')
	w.at_line_start = true
}

@(private = "file")
_w_blank_line :: proc "contextless" (w: ^Md_Writer) {
	_w_newline(w)
	_w_emit_blank_line_prefix(w)
	_w_newline(w)
}

// =============================================================================
// Block Formatting
// =============================================================================

@(private = "file")
_format_block_list :: proc(f: ^Md_Fmt, blocks: []md.Block_Node, tight: bool) {
	prev_list_valid := false
	prev_list_ordered := false
	prev_list_marker: u8 = 0

	i := 0
	for i < len(blocks) {
		if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
			return
		}
		bn := blocks[i]
		if bn == nil {
			i += 1
			continue
		}

		// Emit inter-block separator before block i > 0.
		if i > 0 {
			prev_bn := blocks[i - 1]
			if tight {
				_w_newline(&f.w)
			} else if _is_link_ref_def(prev_bn) && _is_link_ref_def(bn) {
				_w_newline(&f.w)
			} else {
				_w_blank_line(&f.w)
			}
		}

		// Check for `<!-- mimir-fmt-ignore -->` HTML block preceding another block.
		if hb, is_hb := bn.(^md.Html_Block); is_hb && _is_ignore_html_block(hb) && i + 1 < len(blocks) {
			_format_html_block(f, hb)
			next_bn := blocks[i + 1]
			next_span := md.block_span(next_bn)
			if !tight && ir.count_newlines_between(f.src, hb.span.end, next_span.start) >= 1 {
				_w_blank_line(&f.w)
			} else {
				_w_newline(&f.w)
			}
			_emit_ignored_block(f, hb.span.end, next_bn)
			prev_list_valid = false
			if next_list, is_nl := next_bn.(^md.List); is_nl {
				prev_list_valid = true
				prev_list_ordered = next_list.ordered
				prev_list_marker = next_list.marker
			}
			i += 2
			continue
		}

		// Determine safe list marker alternation for adjacent sibling lists of the same kind.
		override_list_marker: u8 = 0
		if lst, is_list := bn.(^md.List); is_list {
			if prev_list_valid && prev_list_ordered == lst.ordered {
				if lst.ordered {
					override_list_marker = ')' if prev_list_marker == '.' else '.'
				} else {
					override_list_marker = '*' if prev_list_marker == '-' else '-'
				}
			} else {
				override_list_marker = '.' if lst.ordered else '-'
			}
			prev_list_valid = true
			prev_list_ordered = lst.ordered
			prev_list_marker = override_list_marker
		} else {
			prev_list_valid = false
		}

		// Avoid Setext H2 ambiguity when a Thematic_Break follows a Paragraph with no blank line.
		tb_after_tight_para := false
		if tight && i > 0 {
			_, prev_is_para := blocks[i - 1].(^md.Paragraph)
			_, cur_is_tb := bn.(^md.Thematic_Break)
			tb_after_tight_para = prev_is_para && cur_is_tb
		}

		_format_block(f, bn, override_list_marker, tb_after_tight_para)
		i += 1
	}
}

@(private = "file", require_results)
_is_link_ref_def :: #force_inline proc "contextless" (bn: md.Block_Node) -> bool {
	if bn == nil {
		return false
	}
	_, ok := bn.(^md.Link_Ref_Def)
	return ok
}

@(private = "file")
_format_block :: proc(
	f: ^Md_Fmt,
	bn: md.Block_Node,
	list_marker_override: u8,
	tb_after_tight_para: bool,
) {
	if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
		return
	}
	if f.depth >= MAX_FORMAT_DEPTH {
		f.depth_exceeded = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	switch n in bn {
	case ^md.Document:
		_format_block_list(f, n.blocks, tight = false)

	case ^md.Frontmatter:
		_format_frontmatter(f, n)

	case ^md.Heading:
		_format_heading(f, n)

	case ^md.Paragraph:
		_format_paragraph(f, n)

	case ^md.Block_Quote:
		_format_block_quote(f, n)

	case ^md.List:
		_format_list(f, n, list_marker_override)

	case ^md.List_Item:
		_format_list_item(f, n, "- ", "  ", tight = false)

	case ^md.Code_Block:
		_format_code_block(f, n)

	case ^md.Html_Block:
		_format_html_block(f, n)

	case ^md.Thematic_Break:
		if tb_after_tight_para || _w_on_dash_list_marker_line(&f.w) {
			_w_write_str(&f.w, "***")
		} else {
			_w_write_str(&f.w, "---")
		}

	case ^md.Link_Ref_Def:
		_format_link_ref_def(f, n)

	case ^md.Table:
		_format_table(f, n)

	case ^md.Table_Row, ^md.Table_Cell:
		// Handled inside _format_table.

	case ^md.Footnote_Def:
		_format_footnote_def(f, n)
	}
}

@(private = "file")
_format_frontmatter :: proc(f: ^Md_Fmt, fm: ^md.Frontmatter) {
	delim := "---" if fm.format == .YAML else "+++"
	body := fm.raw

	if f.embedded.proc_ != nil && len(body) > 0 {
		lang: ir.Embedded_Lang = .YAML if fm.format == .YAML else .TOML
		formatted, ok := f.embedded.proc_(f.embedded.user_data, lang, body, f.opts, f.work_arena)
		if ok && _is_safe_frontmatter_body(formatted, fm.format) {
			body = formatted
		}
	}

	_w_write_str(&f.w, delim)
	_emit_code_lines(f, body)
	_w_newline(&f.w)
	_w_write_str(&f.w, delim)
}

@(private = "file", require_results)
_is_safe_frontmatter_body :: proc "contextless" (body: string, format: md.Frontmatter_Format) -> bool {
	if len(body) == 0 {
		return false
	}
	// First line of YAML frontmatter must not be blank or a delimiter line per md/frontmatter.odin.
	first_end := 0
	for first_end < len(body) && body[first_end] != '\n' && body[first_end] != '\r' {
		first_end += 1
	}
	first_line := body[:first_end]
	if format == .YAML {
		if _is_spaces_tabs_only(first_line) {
			return false
		}
	}
	// Ensure no line in body matches the closing delimiter prematurely.
	pos := 0
	n := len(body)
	for pos < n {
		end := pos
		for end < n && body[end] != '\n' && body[end] != '\r' {
			end += 1
		}
		line := body[pos:end]
		if _is_fm_delimiter_line(line, format) {
			return false
		}
		pos = _advance_eol(body, end)
	}
	return true
}

@(private = "file", require_results)
_is_fm_delimiter_line :: proc "contextless" (line: string, format: md.Frontmatter_Format) -> bool {
	if len(line) < 3 {
		return false
	}
	if format == .YAML {
		is_d := line[0] == '-' && line[1] == '-' && line[2] == '-'
		is_p := line[0] == '.' && line[1] == '.' && line[2] == '.'
		if !is_d && !is_p {
			return false
		}
	} else {
		if !(line[0] == '+' && line[1] == '+' && line[2] == '+') {
			return false
		}
	}
	return _is_spaces_tabs_only(line[3:])
}

@(private = "file")
_format_heading :: proc(f: ^Md_Fmt, h: ^md.Heading) {
	level := int(clamp(h.level, 1, 6))
	_w_write_repeat(&f.w, '#', level)
	if len(h.inlines) == 0 {
		return
	}
	_w_write_byte(&f.w, ' ')
	ctx := Inline_Ctx{
		in_heading       = true,
		has_link_defs    = len(f.doc.link_defs) > 0,
		has_bracket_tail = _inlines_have_bracket_tail(h.inlines),
	}
	_format_inlines(f, h.inlines, &ctx)
}

@(private = "file")
_format_paragraph :: proc(f: ^Md_Fmt, p: ^md.Paragraph) {
	if len(p.inlines) == 0 {
		_w_emit_empty_marker(&f.w)
		return
	}
	ctx := Inline_Ctx{
		line_start_ready = true,
		has_link_defs    = len(f.doc.link_defs) > 0,
		has_bracket_tail = _inlines_have_bracket_tail(p.inlines),
	}
	_format_inlines(f, p.inlines, &ctx)
}

@(private = "file")
@(rodata)
ALERT_TAGS := [md.Alert_Kind]string{
	.None      = "",
	.Note      = "[!NOTE]",
	.Tip       = "[!TIP]",
	.Important = "[!IMPORTANT]",
	.Warning   = "[!WARNING]",
	.Caution   = "[!CAUTION]",
}

@(private = "file")
_format_block_quote :: proc(f: ^Md_Fmt, bq: ^md.Block_Quote) {
	_w_push_prefix(&f.w, Prefix_Segment{
		first_line = "> ",
		cont_line  = "> ",
		blank_line = ">",
	})
	defer _w_pop_prefix(&f.w)

	if bq.alert_kind != .None {
		_w_write_str(&f.w, ALERT_TAGS[bq.alert_kind])
		if len(bq.blocks) == 0 {
			return
		}
		if _, first_is_para := bq.blocks[0].(^md.Paragraph); first_is_para {
			_w_newline(&f.w)
		} else {
			_w_blank_line(&f.w)
		}
		_format_block_list(f, bq.blocks, tight = false)
		return
	}

	if len(bq.blocks) == 0 {
		_w_emit_empty_marker(&f.w)
		return
	}

	_format_block_list(f, bq.blocks, tight = false)
}

@(private = "file")
_format_list :: proc(f: ^Md_Fmt, lst: ^md.List, marker_override: u8) {
	if len(lst.items) == 0 {
		return
	}

	delim := marker_override
	if delim == 0 {
		delim = '.' if lst.ordered else '-'
	}

	for item, idx in lst.items {
		if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
			return
		}
		if idx > 0 {
			if lst.tight {
				_w_newline(&f.w)
			} else {
				_w_blank_line(&f.w)
			}
		}

		first_marker: string
		cont_indent: string
		if lst.ordered {
			num := u64(lst.start) + u64(idx)
			num_buf: [24]u8 = ---
			num_str := strconv.write_uint(num_buf[:], num, 10)
			marker_len := len(num_str) + 2
			m_slice, m_err := arena.alloc_slice(f.work_arena, u8, marker_len)
			if m_err != nil {
				f.oom_hit = true
				return
			}
			copy(m_slice[:len(num_str)], num_str)
			m_slice[len(num_str)] = delim
			m_slice[len(num_str) + 1] = ' '
			first_marker = string(m_slice)
			cont_indent = _spaces_str(f, marker_len)
			if f.oom_hit {
				return
			}
		} else {
			if delim == '*' {
				first_marker = "* "
			} else {
				first_marker = "- "
			}
			cont_indent = "  "
		}

		_format_list_item(f, item, first_marker, cont_indent, lst.tight)
	}
}

@(private = "file")
_format_list_item :: proc(
	f: ^Md_Fmt,
	item: ^md.List_Item,
	first_marker: string,
	cont_indent: string,
	tight: bool,
) {
	_w_push_prefix(&f.w, Prefix_Segment{
		first_line = first_marker,
		cont_line  = cont_indent,
		blank_line = "",
	})
	defer _w_pop_prefix(&f.w)

	if item == nil || len(item.blocks) == 0 {
		_w_emit_empty_marker(&f.w)
		return
	}

	_format_block_list(f, item.blocks, tight = tight)
}

@(private = "file")
_format_code_block :: proc(f: ^Md_Fmt, cb: ^md.Code_Block) {
	body := cb.body

	// Delegate to embedded language formatter if hooked and recognized.
	// Use pre-batched result when available (O(1) traversal-order cursor).
	if f.embedded.proc_ != nil && len(cb.lang) > 0 && len(body) > 0 {
		used_batch := false
		if f.batch_cursor < len(f.batched_entries) {
			if f.batched_entries[f.batch_cursor].cb == cb {
				entry := f.batched_entries[f.batch_cursor]
				f.batch_cursor += 1
				if entry.has_res {
					body = entry.formatted
					used_batch = true
				}
			} else {
				for k := f.batch_cursor + 1; k < len(f.batched_entries); k += 1 {
					if f.batched_entries[k].cb == cb {
						entry := f.batched_entries[k]
						f.batch_cursor = k + 1
						if entry.has_res {
							body = entry.formatted
							used_batch = true
						}
						break
					}
				}
			}
		}

		if !used_batch {
			if emb_lang, matched := _map_embedded_lang(cb.lang); matched {
				formatted, ok := f.embedded.proc_(f.embedded.user_data, emb_lang, body, f.opts, f.work_arena)
				if ok {
					body = formatted
				}
			}
		}
	}

	// Canonical fence char is '`' unless info string itself contains '`' (CommonMark §4.5).
	fence_char: u8 = '`'
	if _contains_byte(cb.info, '`') {
		fence_char = '~'
	}

	// Choose minimal fence length >= 3 that cannot be prematurely closed by any line in body.
	fence_len := max(3, _max_leading_fence_run(body, fence_char) + 1)

	_w_write_repeat(&f.w, fence_char, fence_len)
	if len(cb.info) > 0 {
		_w_write_str(&f.w, cb.info)
	}

	_emit_code_lines(f, body)

	_w_newline(&f.w)
	_w_write_repeat(&f.w, fence_char, fence_len)
}

// Emits body lines for fenced code blocks / frontmatter, starting each line with a newline
// and preserving exact empty-line counts without trailing spaces on blank lines.
@(private = "file")
_emit_code_lines :: proc(f: ^Md_Fmt, body: string) {
	if len(body) == 0 {
		return
	}

	// Strip one final trailing line ending (since closing fence starts on its own newline).
	eff := body
	if eff[len(eff) - 1] == '\n' {
		eff = eff[:len(eff) - 1]
		if len(eff) > 0 && eff[len(eff) - 1] == '\r' {
			eff = eff[:len(eff) - 1]
		}
	} else if eff[len(eff) - 1] == '\r' {
		eff = eff[:len(eff) - 1]
	}

	// Fast path: top-level code block (`prefix_len == 0`) with LF-only line endings.
	if f.w.prefix_len == 0 && !_contains_byte(eff, '\r') {
		_buf_write_byte(&f.w.buf, '\n')
		if len(eff) > 0 {
			_buf_write_str(&f.w.buf, eff)
			f.w.at_line_start = (eff[len(eff) - 1] == '\n')
		} else {
			f.w.at_line_start = true
		}
		return
	}

	pos := 0
	n := len(eff)
	for {
		end := pos
		for end < n && eff[end] != '\n' && eff[end] != '\r' {
			end += 1
		}
		line := eff[pos:end]
		_w_newline(&f.w)
		if len(line) == 0 {
			_w_emit_blank_line_prefix(&f.w)
		} else {
			_w_write_str(&f.w, line)
		}
		if end >= n {
			break
		}
		pos = _advance_eol(eff, end)
	}
}

@(private = "file")
_format_html_block :: proc(f: ^Md_Fmt, hb: ^md.Html_Block) {
	raw := hb.raw
	if len(raw) == 0 {
		return
	}
	// Strip one trailing line ending (block separator emits newlines).
	if raw[len(raw) - 1] == '\n' {
		raw = raw[:len(raw) - 1]
		if len(raw) > 0 && raw[len(raw) - 1] == '\r' {
			raw = raw[:len(raw) - 1]
		}
	} else if raw[len(raw) - 1] == '\r' {
		raw = raw[:len(raw) - 1]
	}

	pos := 0
	n := len(raw)
	first := true
	for {
		end := pos
		for end < n && raw[end] != '\n' && raw[end] != '\r' {
			end += 1
		}
		line := raw[pos:end]
		if !first {
			_w_newline(&f.w)
		}
		first = false
		if len(line) == 0 {
			_w_emit_blank_line_prefix(&f.w)
		} else {
			_w_write_str(&f.w, line)
		}
		if end >= n {
			break
		}
		pos = _advance_eol(raw, end)
	}
}

@(private = "file", require_results)
_is_ignore_html_block :: proc "contextless" (hb: ^md.Html_Block) -> bool {
	if hb == nil {
		return false
	}
	trimmed := _trim_ws(hb.raw)
	if len(trimmed) < 7 {
		return false
	}
	if trimmed[:4] != "<!--" || trimmed[len(trimmed) - 3:] != "-->" {
		return false
	}
	// Ensure it is a single HTML comment with no trailing content after the first `-->`.
	inner := trimmed[4:len(trimmed) - 3]
	for i := 0; i + 2 < len(inner); i += 1 {
		if inner[i] == '-' && inner[i + 1] == '-' && inner[i + 2] == '>' {
			return false
		}
	}
	return ir.has_ignore_directive(trimmed)
}

@(private = "file")
_emit_ignored_block :: proc(f: ^Md_Fmt, after_ignore_end: u32, bn: md.Block_Node) {
	span := md.block_span(bn)
	src_len := u32(len(f.src))
	start := min(span.start, src_len)
	end := min(span.end, src_len)
	if start >= end {
		return
	}

	// At top level, preserve leading spaces/tabs on line 1 if they belong to this block's line.
	if f.w.prefix_len == 0 {
		ls := int(start)
		for ls > int(after_ignore_end) && (f.src[ls - 1] == ' ' || f.src[ls - 1] == '\t') {
			ls -= 1
		}
		if ls == 0 || f.src[ls - 1] == '\n' || f.src[ls - 1] == '\r' {
			start = u32(ls)
		}
	}

	raw := f.src[start:end]
	// Strip trailing line endings (and trailing blank lines absorbed into container spans).
	for len(raw) > 0 && (raw[len(raw) - 1] == '\n' || raw[len(raw) - 1] == '\r') {
		raw = raw[:len(raw) - 1]
	}

	if len(raw) == 0 {
		return
	}

	// Line 1 always needs active container prefix; lines 2..N inside containers already carry
	// their original source prefixes from column 0, so emit them verbatim without double-prefixing.
	pos := 0
	n := len(raw)
	first := true
	for {
		line_end := pos
		for line_end < n && raw[line_end] != '\n' && raw[line_end] != '\r' {
			line_end += 1
		}
		line := raw[pos:line_end]
		if first {
			first = false
			if len(line) == 0 {
				_w_emit_blank_line_prefix(&f.w)
			} else {
				_w_write_str(&f.w, line)
			}
		} else {
			_w_newline(&f.w)
			if len(line) > 0 {
				_buf_write_str(&f.w.buf, line)
				f.w.at_line_start = false
			} else if f.w.prefix_len == 0 {
				// Top-level blank line inside an ignored container (e.g. loose list).
			} else {
				_w_emit_blank_line_prefix(&f.w)
			}
		}
		if line_end >= n {
			break
		}
		pos = _advance_eol(raw, line_end)
	}
}

@(private = "file")
_format_link_ref_def :: proc(f: ^Md_Fmt, def: ^md.Link_Ref_Def) {
	_w_write_byte(&f.w, '[')
	_w_write_str(&f.w, def.label)
	_w_write_str(&f.w, "]: ")
	_emit_link_dest(f, def.dest, allow_empty = false)
	if len(def.title) > 0 {
		_w_write_byte(&f.w, ' ')
		_emit_link_title(f, def.title)
	}
}

@(private = "file")
_format_footnote_def :: proc(f: ^Md_Fmt, fn_def: ^md.Footnote_Def) {
	if len(fn_def.blocks) == 0 {
		_w_write_str(&f.w, "[^")
		_w_write_str(&f.w, fn_def.label)
		_w_write_str(&f.w, "]:")
		return
	}

	prefix_len := len(fn_def.label) + 5 // "[^" + label + "]: "
	pbuf, err := arena.alloc_slice(f.work_arena, u8, prefix_len)
	if err != nil {
		f.oom_hit = true
		return
	}
	pbuf[0] = '['
	pbuf[1] = '^'
	copy(pbuf[2:2 + len(fn_def.label)], fn_def.label)
	pbuf[2 + len(fn_def.label)] = ']'
	pbuf[3 + len(fn_def.label)] = ':'
	pbuf[4 + len(fn_def.label)] = ' '

	_w_push_prefix(&f.w, Prefix_Segment{
		first_line = string(pbuf),
		cont_line  = "    ",
		blank_line = "",
	})
	defer _w_pop_prefix(&f.w)

	_format_block_list(f, fn_def.blocks, tight = false)
}

// =============================================================================
// GFM Table Formatting (UTF-8 Display-Width Column Alignment)
// =============================================================================

@(private = "file")
_format_table :: proc(f: ^Md_Fmt, tbl: ^md.Table) {
	num_cols := len(tbl.alignments)
	num_rows := len(tbl.rows)
	if num_cols == 0 || num_rows == 0 {
		return
	}

	total_cells, ov := intrinsics.overflow_mul(num_rows, num_cols)
	if ov {
		f.oom_hit = true
		return
	}

	cell_texts, ct_err := arena.alloc_slice(f.work_arena, string, total_cells)
	if ct_err != nil {
		f.oom_hit = true
		return
	}
	cell_widths, cw_err := arena.alloc_slice(f.work_arena, u32, total_cells)
	if cw_err != nil {
		f.oom_hit = true
		return
	}
	col_widths, col_err := arena.alloc_slice(f.work_arena, u32, num_cols)
	if col_err != nil {
		f.oom_hit = true
		return
	}

	// Set minimum column widths to accommodate canonical alignment markers:
	// `---` (3), `:---` (4), `---:` (4), `:---:` (5).
	for c in 0 ..< num_cols {
		switch tbl.alignments[c] {
		case .None:
			col_widths[c] = 3
		case .Left, .Right:
			col_widths[c] = 4
		case .Center:
			col_widths[c] = 5
		}
	}

	// Render every cell into a single shared arena-backed scratch buffer (zero per-cell allocs,
	// zero 1.8 KiB Md_Writer copies) and measure UTF-8 display widths.
	cell_buf: Byte_Buf
	if !_buf_init(&cell_buf, f.work_arena, max(total_cells * 16, 256)) {
		f.oom_hit = true
		return
	}

	saved_buf := f.w.buf
	saved_prefix_len := f.w.prefix_len
	saved_at_line_start := f.w.at_line_start
	has_link_defs := len(f.doc.link_defs) > 0

	f.w.buf = cell_buf
	f.w.prefix_len = 0
	f.w.at_line_start = false

	cell_oom := false
	for r in 0 ..< num_rows {
		row := tbl.rows[r]
		if row == nil {
			continue
		}
		for c in 0 ..< num_cols {
			idx := r * num_cols + c
			if c >= len(row.cells) || row.cells[c] == nil {
				cell_texts[idx] = ""
				cell_widths[idx] = 0
				continue
			}
			inlines := row.cells[c].inlines
			if len(inlines) == 0 {
				cell_texts[idx] = ""
				cell_widths[idx] = 0
				continue
			}

			start_len := f.w.buf.len
			ctx := Inline_Ctx{
				in_table_cell    = true,
				has_link_defs    = has_link_defs,
				has_bracket_tail = _inlines_have_bracket_tail(inlines),
			}
			_format_inlines(f, inlines, &ctx)
			if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
				cell_oom = f.oom_hit || f.w.buf.oom_hit
				break
			}
			end_len := f.w.buf.len
			raw_cell := string(f.w.buf.data[start_len:end_len]) if end_len > start_len else ""
			rendered := _trim_spaces_tabs(raw_cell)
			w := _display_width_utf8(rendered)
			cell_texts[idx] = rendered
			cell_widths[idx] = w
			if w > col_widths[c] {
				col_widths[c] = w
			}
		}
		if cell_oom || f.depth_exceeded {
			break
		}
	}

	f.w.buf = saved_buf
	f.w.prefix_len = saved_prefix_len
	f.w.at_line_start = saved_at_line_start
	if cell_oom {
		f.oom_hit = true
		return
	}
	if f.depth_exceeded {
		return
	}

	// Emit header row (row 0).
	_emit_table_data_row(f, tbl.alignments, col_widths, cell_texts[:num_cols], cell_widths[:num_cols])
	_w_newline(&f.w)

	// Emit alignment delimiter row.
	_w_write_byte(&f.w, '|')
	for c in 0 ..< num_cols {
		_w_write_byte(&f.w, ' ')
		cw := int(col_widths[c])
		switch tbl.alignments[c] {
		case .None:
			_w_write_repeat(&f.w, '-', cw)
		case .Left:
			_w_write_byte(&f.w, ':')
			_w_write_repeat(&f.w, '-', cw - 1)
		case .Right:
			_w_write_repeat(&f.w, '-', cw - 1)
			_w_write_byte(&f.w, ':')
		case .Center:
			_w_write_byte(&f.w, ':')
			_w_write_repeat(&f.w, '-', cw - 2)
			_w_write_byte(&f.w, ':')
		}
		_w_write_str(&f.w, " |")
	}

	// Emit body rows (row 1..N-1).
	for r in 1 ..< num_rows {
		_w_newline(&f.w)
		base := r * num_cols
		_emit_table_data_row(
			f,
			tbl.alignments,
			col_widths,
			cell_texts[base:base + num_cols],
			cell_widths[base:base + num_cols],
		)
	}
}

@(private = "file")
_emit_table_data_row :: proc(
	f: ^Md_Fmt,
	aligns: []md.Table_Align,
	col_widths: []u32,
	texts: []string,
	widths: []u32,
) {
	_w_write_byte(&f.w, '|')
	for c in 0 ..< len(col_widths) {
		_w_write_byte(&f.w, ' ')
		text := texts[c]
		pad := int(col_widths[c] - widths[c])
		switch aligns[c] {
		case .None, .Left:
			_w_write_str(&f.w, text)
			_w_write_repeat(&f.w, ' ', pad)
		case .Right:
			_w_write_repeat(&f.w, ' ', pad)
			_w_write_str(&f.w, text)
		case .Center:
			left_pad := pad / 2
			right_pad := pad - left_pad
			_w_write_repeat(&f.w, ' ', left_pad)
			_w_write_str(&f.w, text)
			_w_write_repeat(&f.w, ' ', right_pad)
		}
		_w_write_str(&f.w, " |")
	}
}

// =============================================================================
// Inline Formatting
// =============================================================================

@(private = "file")
_format_inlines :: proc(f: ^Md_Fmt, inlines: []md.Inline_Node, ctx: ^Inline_Ctx) {
	if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
		return
	}
	if f.depth >= MAX_FORMAT_DEPTH {
		f.depth_exceeded = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	for node, idx in inlines {
		if f.oom_hit || f.w.buf.oom_hit || f.depth_exceeded {
			return
		}
		is_last := idx == len(inlines) - 1
		next_node: md.Inline_Node = inlines[idx + 1] if !is_last else nil

		switch n in node {
		case ^md.Text:
			_format_text_node(f, n, ctx, is_first = (idx == 0), is_last = is_last, next_node = next_node)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Soft_Break:
			if ctx.in_heading || ctx.in_table_cell {
				_w_write_byte(&f.w, ' ')
			} else {
				_w_newline(&f.w)
				ctx.line_start_ready = true
			}
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false

		case ^md.Hard_Break:
			if ctx.in_heading || ctx.in_table_cell {
				_w_write_str(&f.w, "<br />")
			} else {
				_w_write_byte(&f.w, '\\')
				_w_newline(&f.w)
				ctx.line_start_ready = true
			}
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false

		case ^md.Code_Span:
			_format_code_span(f, n, ctx.in_table_cell)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Emphasis:
			marker := _choose_emphasis_marker(n, ctx, idx == 0, is_last, is_strong = false)
			_w_write_byte(&f.w, marker)
			child_ctx := ctx^
			child_ctx.line_start_ready = false
			child_ctx.parent_emph_char = marker
			child_ctx.parent_strong = false
			child_ctx.prev_emph_char = 0
			child_ctx.prev_was_shortcut_ref = false
			_format_inlines(f, n.children, &child_ctx)
			_w_write_byte(&f.w, marker)
			ctx.prev_emph_char = marker
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Strong:
			marker := _choose_emphasis_marker(nil, ctx, idx == 0, is_last, is_strong = true)
			_w_write_byte(&f.w, marker)
			_w_write_byte(&f.w, marker)
			child_ctx := ctx^
			child_ctx.line_start_ready = false
			child_ctx.parent_emph_char = marker
			child_ctx.parent_strong = true
			child_ctx.prev_emph_char = 0
			child_ctx.prev_was_shortcut_ref = false
			_format_inlines(f, n.children, &child_ctx)
			_w_write_byte(&f.w, marker)
			_w_write_byte(&f.w, marker)
			ctx.prev_emph_char = marker
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Strikethrough:
			_w_write_str(&f.w, "~~")
			child_ctx := ctx^
			child_ctx.line_start_ready = false
			child_ctx.prev_emph_char = 0
			child_ctx.prev_was_shortcut_ref = false
			_format_inlines(f, n.children, &child_ctx)
			_w_write_str(&f.w, "~~")
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Link:
			_format_link_or_image(
				f,
				is_image = false,
				children = n.children,
				dest = n.dest,
				title = n.title,
				label = n.label,
				kind = n.link_kind,
				ctx = ctx,
			)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = (n.link_kind == .Shortcut_Ref)
			ctx.line_start_ready = false

		case ^md.Image:
			_format_link_or_image(
				f,
				is_image = true,
				children = n.children,
				dest = n.dest,
				title = n.title,
				label = n.label,
				kind = n.link_kind,
				ctx = ctx,
			)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = (n.link_kind == .Shortcut_Ref)
			ctx.line_start_ready = false

		case ^md.Autolink:
			_format_autolink(f, n)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Html_Inline:
			_format_html_inline(f, n)
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Footnote_Ref:
			_w_write_str(&f.w, "[^")
			_w_write_str(&f.w, n.label)
			_w_write_byte(&f.w, ']')
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false

		case ^md.Task_Marker:
			if n.checked {
				_w_write_str(&f.w, "[x]")
			} else {
				_w_write_str(&f.w, "[ ]")
			}
			if !is_last {
				_, next_sb := next_node.(^md.Soft_Break)
				_, next_hb := next_node.(^md.Hard_Break)
				if !next_sb && !next_hb {
					_w_write_byte(&f.w, ' ')
				}
			}
			ctx.prev_emph_char = 0
			ctx.prev_was_shortcut_ref = false
			ctx.line_start_ready = false
		}
	}
}

@(private = "file", require_results)
_choose_emphasis_marker :: proc "contextless" (
	em: ^md.Emphasis,
	ctx: ^Inline_Ctx,
	is_first: bool,
	is_last: bool,
	is_strong: bool,
) -> u8 {
	// Default canonical marker is '*' (`*...*` / `**...**`).
	marker: u8 = '*'

	// Avoid ambiguous touching delimiters:
	// 1. Touching sibling Emphasis/Strong (`*a*_b_`, `**a**__b__`).
	if ctx.prev_emph_char == '*' {
		marker = '_'
	}

	// 2. Emphasis directly at the boundary of an enclosing Strong or Emphasis using '*':
	//    `Strong([Emphasis(...)])` -> `**_foo_**` (not `***foo***` which parses as `<em><strong>`).
	//    `Emphasis([Emphasis(...)])` -> `*_foo_*` (not `**foo**` which parses as `<strong>`).
	if !is_strong && ctx.parent_emph_char == '*' && (is_first || is_last) {
		marker = '_'
	}

	// Preserve '_' if requested by parent conflict and em exists; otherwise canonical.
	_ = em
	return marker
}

@(private = "file")
_format_code_span :: proc(f: ^Md_Fmt, cs: ^md.Code_Span, in_table_cell: bool) {
	code := cs.code
	if in_table_cell && _contains_byte(code, '|') {
		code = _escape_pipes_to_arena(f, code)
		if f.oom_hit {
			return
		}
	}

	tick_count := _min_safe_backtick_count(code)
	needs_pad := _code_span_needs_space_padding(code)

	_w_write_repeat(&f.w, '`', tick_count)
	if needs_pad {
		_w_write_byte(&f.w, ' ')
	}
	_w_write_str(&f.w, code)
	if needs_pad {
		_w_write_byte(&f.w, ' ')
	}
	_w_write_repeat(&f.w, '`', tick_count)
}

// Finds the smallest backtick count `k >= 1` that does not occur as an exact run of `k` backticks in `s`.
@(private = "file", require_results)
_min_safe_backtick_count :: proc "contextless" (s: string) -> int {
	seen_mask: u64 = 0 // bit (k-1) set if run length k in 1..=64 occurs
	max_run := 0

	i := 0
	n := len(s)
	for i < n {
		if s[i] != '`' {
			i += 1
			continue
		}
		start := i
		for i < n && s[i] == '`' {
			i += 1
		}
		run := i - start
		if run > max_run {
			max_run = run
		}
		if run >= 1 && run <= 64 {
			seen_mask |= (u64(1) << u64(run - 1))
		}
	}

	for k in 1 ..= 64 {
		if (seen_mask & (u64(1) << u64(k - 1))) == 0 {
			return k
		}
	}
	return max_run + 1
}

// CommonMark §6.1: pad with a single leading & trailing space iff content starts or ends with '`',
// OR starts and ends with ' ' while containing at least one non-space byte.
@(private = "file", require_results)
_code_span_needs_space_padding :: proc "contextless" (code: string) -> bool {
	n := len(code)
	if n == 0 {
		return false
	}
	if code[0] == '`' || code[n - 1] == '`' {
		return true
	}
	if n >= 2 && code[0] == ' ' && code[n - 1] == ' ' {
		for i in 0 ..< n {
			if code[i] != ' ' {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_format_link_or_image :: proc(
	f: ^Md_Fmt,
	is_image: bool,
	children: []md.Inline_Node,
	dest: string,
	title: string,
	label: string,
	kind: md.Link_Kind,
	ctx: ^Inline_Ctx,
) {
	if is_image {
		_w_write_byte(&f.w, '!')
	}
	_w_write_byte(&f.w, '[')
	child_start := f.w.buf.len
	child_ctx := ctx^
	child_ctx.in_link_label = true
	child_ctx.line_start_ready = false
	child_ctx.prev_emph_char = 0
	_format_inlines(f, children, &child_ctx)
	child_end := f.w.buf.len
	emitted_children := string(f.w.buf.data[child_start:child_end]) if (f.w.buf.data != nil && child_end >= child_start) else ""
	_w_write_byte(&f.w, ']')

	switch kind {
	case .Inline, .Autolink:
		_w_write_byte(&f.w, '(')
		_emit_link_dest(f, dest, allow_empty = (len(title) == 0))
		if len(title) > 0 {
			_w_write_byte(&f.w, ' ')
			_emit_link_title(f, title)
		}
		_w_write_byte(&f.w, ')')
	case .Full_Ref:
		_w_write_byte(&f.w, '[')
		_w_write_str(&f.w, label)
		_w_write_byte(&f.w, ']')
	case .Collapsed_Ref:
		if len(label) > 0 && !_md_labels_match(emitted_children, label) {
			_w_write_byte(&f.w, '[')
			_w_write_str(&f.w, label)
			_w_write_byte(&f.w, ']')
		} else {
			_w_write_str(&f.w, "[]")
		}
	case .Shortcut_Ref:
		// If backslash-escaping inside children changed the normalized label (e.g. `[foo*]` -> `[foo\*]`),
		// upgrade to an explicit full reference link so the reference definition still matches.
		if len(label) > 0 && !_md_labels_match(emitted_children, label) {
			_w_write_byte(&f.w, '[')
			_w_write_str(&f.w, label)
			_w_write_byte(&f.w, ']')
		}
	}
}

@(private = "file")
_emit_link_dest :: proc(f: ^Md_Fmt, dest: string, allow_empty: bool) {
	if len(dest) == 0 {
		if !allow_empty {
			_w_write_str(&f.w, "<>")
		}
		return
	}

	if _dest_needs_angle_brackets(dest) {
		_w_write_byte(&f.w, '<')
		for i in 0 ..< len(dest) {
			c := dest[i]
			if c == '<' || c == '>' || c == '\\' {
				_w_write_byte(&f.w, '\\')
			}
			_w_write_byte(&f.w, c)
		}
		_w_write_byte(&f.w, '>')
		return
	}

	for i in 0 ..< len(dest) {
		c := dest[i]
		if c == '\\' && i + 1 < len(dest) && _is_ascii_punctuation(dest[i + 1]) {
			_w_write_byte(&f.w, '\\')
		}
		_w_write_byte(&f.w, c)
	}
}

@(private = "file", require_results)
_dest_needs_angle_brackets :: proc "contextless" (dest: string) -> bool {
	if len(dest) == 0 {
		return true
	}
	if dest[0] == '<' {
		return true
	}
	paren_depth := 0
	for i in 0 ..< len(dest) {
		c := dest[i]
		if c <= 0x20 || c == 0x7F {
			return true
		}
		if c == '(' {
			paren_depth += 1
		} else if c == ')' {
			if paren_depth == 0 {
				return true
			}
			paren_depth -= 1
		}
	}
	return paren_depth != 0
}

@(private = "file")
_emit_link_title :: proc(f: ^Md_Fmt, title: string) {
	_w_write_byte(&f.w, '"')
	for i in 0 ..< len(title) {
		c := title[i]
		if c == '"' || c == '\\' {
			_w_write_byte(&f.w, '\\')
		}
		_w_write_byte(&f.w, c)
	}
	_w_write_byte(&f.w, '"')
}

@(private = "file")
_format_autolink :: proc(f: ^Md_Fmt, al: ^md.Autolink) {
	if al.is_email {
		_w_write_byte(&f.w, '<')
		_w_write_str(&f.w, al.label)
		_w_write_byte(&f.w, '>')
		return
	}
	// Standard CommonMark URI autolink `<scheme:...>` when label == dest with a URI scheme.
	if al.label == al.dest && _has_uri_scheme(al.label) {
		_w_write_byte(&f.w, '<')
		_w_write_str(&f.w, al.label)
		_w_write_byte(&f.w, '>')
		return
	}
	// GFM bare `www.` autolink (`dest` has implicit `http://` prefix).
	_w_write_str(&f.w, al.label)
}

@(private = "file")
_format_html_inline :: proc(f: ^Md_Fmt, hi: ^md.Html_Inline) {
	raw := hi.raw
	if len(raw) == 0 {
		return
	}
	pos := 0
	n := len(raw)
	first := true
	for {
		end := pos
		for end < n && raw[end] != '\n' && raw[end] != '\r' {
			end += 1
		}
		if !first {
			_w_newline(&f.w)
		}
		first = false
		_w_write_str(&f.w, raw[pos:end])
		if end >= n {
			break
		}
		pos = _advance_eol(raw, end)
	}
}

@(private = "file", rodata)
MD_TEXT_SPECIAL := [256]u8{
	'\n' = 1,
	'\r' = 1,
	'\\' = 1,
	'!'  = 1,
	'`'  = 1,
	'*'  = 1,
	'_'  = 1,
	'~'  = 1,
	'['  = 1,
	']'  = 1,
	'<'  = 1,
	'&'  = 1,
	'|'  = 1,
}

@(private = "file")
_format_text_node :: proc(
	f: ^Md_Fmt,
	t: ^md.Text,
	ctx: ^Inline_Ctx,
	is_first: bool,
	is_last: bool,
	next_node: md.Inline_Node,
) #no_bounds_check {
	s := t.text
	n := len(s)
	if n == 0 {
		return
	}

	// Determine whether a leading ordered-list marker (`123. ` or `123) `) needs escaping at line start.
	ol_delim_pos := -1
	if ctx.line_start_ready {
		ol_delim_pos = _find_line_start_ol_delim(s, is_last)
	}

	// Determine whether trailing `#` in an ATX heading needs escaping so it isn't stripped as closing `#`.
	heading_escape_last_hash := false
	if ctx.in_heading && is_last && s[n - 1] == '#' {
		j := n - 1
		for j > 0 && s[j - 1] == '#' {
			j -= 1
		}
		if (j == 0 && is_first) || (j > 0 && (s[j - 1] == ' ' || s[j - 1] == '\t')) {
			heading_escape_last_hash = true
		}
	}

	// Ensure line prefix is emitted once before bulk-writing clean runs.
	_w_ensure_prefix(&f.w)

	i := 0
	for i < n {
		// Bulk-emit maximal clean run of bytes that cannot need escaping or entity encoding.
		if i > 0 || !(ctx.line_start_ready || (ctx.in_heading && is_first) || ctx.prev_was_shortcut_ref) {
			scan_limit := n
			if ol_delim_pos >= i && ol_delim_pos < scan_limit {
				scan_limit = ol_delim_pos
			}
			if heading_escape_last_hash && n - 1 >= i && n - 1 < scan_limit {
				scan_limit = n - 1
			}
			run_start := i
			for i < scan_limit && MD_TEXT_SPECIAL[s[i]] == 0 {
				i += 1
			}
			if i > run_start {
				_buf_write_str(&f.w.buf, s[run_start:i])
				if i >= n {
					break
				}
			}
		}

		c := s[i]

		// 0. Preserve decoded control/whitespace entities that would alter block structure if emitted raw
		// (e.g. `&#10;` splitting a paragraph or leading `&#9;` turning a paragraph into an indented code block).
		if c == '\n' {
			_buf_write_str(&f.w.buf, "&#10;")
			i += 1
			continue
		}
		if c == '\r' {
			_buf_write_str(&f.w.buf, "&#13;")
			i += 1
			continue
		}
		if i == 0 && (ctx.line_start_ready || (ctx.in_heading && is_first)) {
			if c == '\t' {
				_buf_write_str(&f.w.buf, "&#9;")
				i += 1
				continue
			}
			if c == ' ' {
				_buf_write_str(&f.w.buf, "&#32;")
				i += 1
				continue
			}
		}

		need_escape := false

		// 1. Line-start block-syntax disambiguation inside paragraphs.
		if ctx.line_start_ready && i == 0 {
			switch c {
			case '#', '>':
				need_escape = true
			case '-', '+', '*':
				if n == 1 || s[1] == ' ' || s[1] == '\t' || s[1] == c {
					need_escape = true
				}
			case '=':
				// Prevent Setext H1 underline on line 2+ of a paragraph.
				if _is_all_char_then_ws(s, '=') {
					need_escape = true
				}
			case '_':
				if _is_thematic_break_like(s, '_') {
					need_escape = true
				}
			case '[':
				if (n > 1 && s[1] == '^') || _looks_like_link_ref_def_start(s) {
					need_escape = true
				}
			}
		}

		if i == ol_delim_pos {
			need_escape = true
		}

		// 2. Trailing `#` protection in ATX headings.
		if heading_escape_last_hash && i == n - 1 {
			need_escape = true
		}

		// 3. Inline-level CommonMark + GFM punctuation protection.
		if !need_escape {
			if i == 0 && ctx.prev_was_shortcut_ref && (c == '(' || c == '[') {
				need_escape = true
			}
		}

		if !need_escape {
			switch c {
			case '\\':
				if i + 1 == n {
					// Trailing backslash before EOL or another inline node could escape next marker or trigger hard break!
					need_escape = true
				} else if _is_ascii_punctuation(s[i + 1]) {
					need_escape = true
				}

			case '!':
				if i + 1 == n {
					if _, next_is_link := next_node.(^md.Link); next_is_link {
						need_escape = true
					}
				}

			case '`':
				need_escape = true

			case '*':
				prev_ws := (i > 0 && (s[i - 1] == ' ' || s[i - 1] == '\t'))
				next_ws := (i + 1 < n && (s[i + 1] == ' ' || s[i + 1] == '\t'))
				if !(prev_ws && next_ws) {
					need_escape = true
				}

			case '_':
				prev_alnum := (i > 0 && _is_ascii_alnum(s[i - 1]))
				next_alnum := (i + 1 < n && _is_ascii_alnum(s[i + 1]))
				if !(prev_alnum && next_alnum) {
					need_escape = true
				}

			case '~':
				prev_ws := (i > 0 && (s[i - 1] == ' ' || s[i - 1] == '\t'))
				next_ws := (i + 1 < n && (s[i + 1] == ' ' || s[i + 1] == '\t'))
				if !(prev_ws && next_ws) {
					need_escape = true
				}

			case '[':
				if ctx.in_link_label || ctx.has_bracket_tail || (i + 1 < n && s[i + 1] == '^') {
					need_escape = true
				} else if ctx.has_link_defs && _bracket_matches_link_def(f.doc.link_defs, s, i) {
					need_escape = true
				}

			case ']':
				if ctx.in_link_label {
					need_escape = true
				} else if i + 1 < n && (s[i + 1] == '(' || s[i + 1] == '[') {
					need_escape = true
				}

			case '<':
				if _could_start_angle_construct(s, i) {
					need_escape = true
				}

			case '&':
				if _looks_like_html_entity(s, i) {
					need_escape = true
				}

			case '|':
				if ctx.in_table_cell {
					need_escape = true
				}
			}
		}

		if need_escape {
			_buf_write_byte(&f.w.buf, '\\')
		}
		_buf_write_byte(&f.w.buf, c)
		i += 1
	}
}

// =============================================================================
// Scanning, Language Mapping & Escaping Helpers
// =============================================================================

@(private = "file", require_results)
_map_embedded_lang :: proc "contextless" (lang: string) -> (ir.Embedded_Lang, bool) {
	if len(lang) == 0 || len(lang) > 16 {
		return .JS, false
	}
	buf: [16]u8 = ---
	for i in 0 ..< len(lang) {
		c := lang[i]
		buf[i] = c + 32 if ('A' <= c && c <= 'Z') else c
	}
	low := string(buf[:len(lang)])
	switch low {
	case "js", "javascript", "mjs", "cjs":
		return .JS, true
	case "ts", "typescript", "mts", "cts":
		return .TS, true
	case "jsx":
		return .JSX, true
	case "tsx":
		return .TSX, true
	case "css":
		return .CSS, true
	case "html", "htm":
		return .HTML, true
	case "json":
		return .JSON, true
	case "jsonc":
		return .JSONC, true
	case "toml":
		return .TOML, true
	case "yaml", "yml":
		return .YAML, true
	case "xml":
		return .XML, true
	case "svelte":
		return .Svelte, true
	case "astro":
		return .Astro, true
	}
	return .JS, false
}

@(private = "file", require_results)
_spaces_str :: proc "contextless" (f: ^Md_Fmt, count: int) -> string {
	switch count {
	case 0:
		return ""
	case 1:
		return " "
	case 2:
		return "  "
	case 3:
		return "   "
	case 4:
		return "    "
	case 5:
		return "     "
	case 6:
		return "      "
	}
	buf, err := arena.alloc_slice(f.work_arena, u8, count)
	if err != nil {
		f.oom_hit = true
		return ""
	}
	for i in 0 ..< count {
		buf[i] = ' '
	}
	return string(buf)
}

@(private = "file", require_results)
_escape_pipes_to_arena :: proc "contextless" (f: ^Md_Fmt, s: string) -> string {
	pipe_count := 0
	for i in 0 ..< len(s) {
		if s[i] == '|' {
			pipe_count += 1
		}
	}
	if pipe_count == 0 {
		return s
	}
	buf, err := arena.alloc_slice(f.work_arena, u8, len(s) + pipe_count)
	if err != nil {
		f.oom_hit = true
		return ""
	}
	w := 0
	for i in 0 ..< len(s) {
		if s[i] == '|' {
			buf[w] = '\\'
			buf[w + 1] = '|'
			w += 2
		} else {
			buf[w] = s[i]
			w += 1
		}
	}
	return string(buf[:w])
}

// Scans every line of `body` and returns the longest run of `fence_char` starting a line
// (after optional leading spaces/tabs).
@(private = "file", require_results)
_max_leading_fence_run :: proc "contextless" (body: string, fence_char: u8) -> int {
	max_run := 0
	pos := 0
	n := len(body)
	for pos < n {
		end := pos
		for end < n && body[end] != '\n' && body[end] != '\r' {
			end += 1
		}
		i := pos
		for i < end && (body[i] == ' ' || body[i] == '\t') {
			i += 1
		}
		if i < end && body[i] == fence_char {
			start := i
			for i < end && body[i] == fence_char {
				i += 1
			}
			run := i - start
			if run > max_run {
				max_run = run
			}
		}
		pos = _advance_eol(body, end)
	}
	return max_run
}

@(private = "file", require_results)
_inlines_have_bracket_tail :: proc "contextless" (inlines: []md.Inline_Node) -> bool {
	for node in inlines {
		if t, ok := node.(^md.Text); ok {
			s := t.text
			for i := 0; i + 1 < len(s); i += 1 {
				if s[i] == ']' && (s[i + 1] == '(' || s[i + 1] == '[') {
					return true
				}
			}
		}
	}
	return false
}

// Checks whether `[...]` starting at `s[open_pos]` matches any defined link reference label
// (case-insensitive, collapsed ASCII whitespace) so normal `[arr]` prose is left unescaped.
@(private = "file", require_results)
_bracket_matches_link_def :: proc "contextless" (
	defs: []^md.Link_Ref_Def,
	s: string,
	open_pos: int,
) -> bool {
	if len(defs) == 0 || open_pos >= len(s) || s[open_pos] != '[' {
		return false
	}
	close_pos := -1
	for i := open_pos + 1; i < len(s); i += 1 {
		if s[i] == ']' {
			close_pos = i
			break
		}
		if s[i] == '[' {
			return false
		}
	}
	if close_pos < 0 {
		return false
	}
	inner := s[open_pos + 1:close_pos]
	// Collapse and lowercase inner into a stack buffer for fast exact comparison.
	norm_buf: [256]u8 = ---
	w := 0
	in_ws := true
	for i in 0 ..< len(inner) {
		c := inner[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			if !in_ws && w < len(norm_buf) {
				norm_buf[w] = ' '
				w += 1
				in_ws = true
			}
			continue
		}
		in_ws = false
		if w >= len(norm_buf) {
			return true // conservative escape for unusually long bracketed label
		}
		norm_buf[w] = c + 32 if ('A' <= c && c <= 'Z') else c
		w += 1
	}
	for w > 0 && norm_buf[w - 1] == ' ' {
		w -= 1
	}
	if w == 0 {
		return false
	}
	cand := string(norm_buf[:w])
	for def in defs {
		if def != nil && def.normalized_label == cand {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_find_line_start_ol_delim :: proc "contextless" (s: string, is_last: bool) -> int {
	n := len(s)
	if n < 2 || !_is_ascii_digit(s[0]) {
		return -1
	}
	i := 0
	for i < n && _is_ascii_digit(s[i]) && i < 9 {
		i += 1
	}
	if i == 0 || i >= n {
		return -1
	}
	if s[i] != '.' && s[i] != ')' {
		return -1
	}
	if i + 1 == n {
		return i if is_last else -1
	}
	if s[i + 1] == ' ' || s[i + 1] == '\t' {
		return i
	}
	return -1
}

@(private = "file", require_results)
_is_all_char_then_ws :: proc "contextless" (s: string, ch: u8) -> bool {
	i := 0
	for i < len(s) && s[i] == ch {
		i += 1
	}
	if i == 0 {
		return false
	}
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	return i == len(s)
}

@(private = "file", require_results)
_is_thematic_break_like :: proc "contextless" (s: string, ch: u8) -> bool {
	count := 0
	for i in 0 ..< len(s) {
		if s[i] == ch {
			count += 1
		} else if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return count >= 3
}

@(private = "file", require_results)
_looks_like_link_ref_def_start :: proc "contextless" (s: string) -> bool {
	if len(s) < 4 || s[0] != '[' {
		return false
	}
	for i := 1; i + 1 < len(s); i += 1 {
		if s[i] == ']' {
			return s[i + 1] == ':'
		}
		if s[i] == '[' {
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_could_start_angle_construct :: proc "contextless" (s: string, pos: int) -> bool {
	n := len(s)
	if pos + 2 >= n {
		return false
	}
	next_b := s[pos + 1]
	if _is_ascii_alpha(next_b) || next_b == '/' || next_b == '!' || next_b == '?' {
		return true
	}
	// Check for email autolink pattern `<...@...>` starting with non-alpha local-part char.
	saw_at := false
	for i := pos + 1; i < n; i += 1 {
		c := s[i]
		if c == '>' {
			return saw_at
		}
		if c <= 0x20 || c == '<' {
			return false
		}
		if c == '@' {
			saw_at = true
		}
	}
	return false
}

@(private = "file", require_results)
_looks_like_html_entity :: proc "contextless" (s: string, pos: int) -> bool {
	n := len(s)
	if pos + 3 >= n {
		return false
	}
	if s[pos + 1] == '#' {
		i := pos + 2
		if i < n && (s[i] == 'x' || s[i] == 'X') {
			i += 1
			dstart := i
			for i < n && _is_ascii_hex(s[i]) && (i - dstart) < 6 {
				i += 1
			}
			return i > dstart && i < n && s[i] == ';'
		}
		dstart := i
		for i < n && _is_ascii_digit(s[i]) && (i - dstart) < 7 {
			i += 1
		}
		return i > dstart && i < n && s[i] == ';'
	}
	if !_is_ascii_alpha(s[pos + 1]) {
		return false
	}
	i := pos + 2
	for i < n && _is_ascii_alnum(s[i]) && (i - (pos + 1)) <= 31 {
		i += 1
	}
	return i < n && s[i] == ';'
}

@(private = "file", require_results)
_has_uri_scheme :: proc "contextless" (s: string) -> bool {
	if len(s) < 3 || !_is_ascii_alpha(s[0]) {
		return false
	}
	i := 1
	for i < len(s) && i <= 32 {
		c := s[i]
		if c == ':' {
			return i >= 2
		}
		if !(_is_ascii_alnum(c) || c == '+' || c == '.' || c == '-') {
			return false
		}
		i += 1
	}
	return false
}

@(private = "file", require_results)
_advance_eol :: #force_inline proc "contextless" (s: string, pos: int) -> int {
	n := len(s)
	if pos >= n {
		return n
	}
	if s[pos] == '\r' {
		if pos + 1 < n && s[pos + 1] == '\n' {
			return pos + 2
		}
		return pos + 1
	}
	if s[pos] == '\n' {
		return pos + 1
	}
	return pos
}

@(private = "file", require_results)
_contains_byte :: proc "contextless" (s: string, target: u8) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == target {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_spaces_tabs_only :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_trim_ws :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "file", require_results)
_trim_spaces_tabs :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t') {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "file", require_results)
_is_ascii_alpha :: #force_inline proc "contextless" (c: u8) -> bool {
	return ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z')
}

@(private = "file", require_results)
_is_ascii_digit :: #force_inline proc "contextless" (c: u8) -> bool {
	return '0' <= c && c <= '9'
}

@(private = "file", require_results)
_is_ascii_alnum :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_ascii_alpha(c) || _is_ascii_digit(c)
}

@(private = "file", require_results)
_is_ascii_hex :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_ascii_digit(c) || ('a' <= c && c <= 'f') || ('A' <= c && c <= 'F')
}

@(private = "file", require_results)
_w_on_dash_list_marker_line :: proc "contextless" (w: ^Md_Writer) -> bool {
	if !w.at_line_start || w.prefix_len == 0 {
		return false
	}
	has_dash := false
	for i := w.prefix_len - 1; i >= 0; i -= 1 {
		seg := _w_prefix_ptr(w, i)
		piece := seg.first_line if !seg.used_first else seg.cont_line
		if piece == "> " {
			break
		}
		for j in 0 ..< len(piece) {
			ch := piece[j]
			if ch == ' ' || ch == '\t' {
				continue
			}
			if ch == '-' {
				has_dash = true
			} else {
				return false
			}
		}
	}
	return has_dash
}

// Compares two Markdown link labels under CommonMark §4.7 normalization (trimmed whitespace,
// internal whitespace collapsed to a single space, ASCII case-folded).
@(private = "file", require_results)
_md_labels_match :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	ia := 0
	na := len(a)
	for ia < na && _is_md_label_ws(a[ia]) {
		ia += 1
	}
	for na > ia && _is_md_label_ws(a[na - 1]) {
		na -= 1
	}

	ib := 0
	nb := len(b)
	for ib < nb && _is_md_label_ws(b[ib]) {
		ib += 1
	}
	for nb > ib && _is_md_label_ws(b[nb - 1]) {
		nb -= 1
	}

	for ia < na && ib < nb {
		ws_a := _is_md_label_ws(a[ia])
		ws_b := _is_md_label_ws(b[ib])
		if ws_a || ws_b {
			if ws_a != ws_b {
				return false
			}
			for ia < na && _is_md_label_ws(a[ia]) {
				ia += 1
			}
			for ib < nb && _is_md_label_ws(b[ib]) {
				ib += 1
			}
			continue
		}
		ca := a[ia]
		cb := b[ib]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
		ia += 1
		ib += 1
	}
	return ia == na && ib == nb
}

@(private = "file", require_results)
_is_md_label_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

// Computes terminal display column width for UTF-8 text (East Asian Wide / Fullwidth / Emoji = 2,
// combining marks / variation selectors / ZWJ = 0, standard printable chars = 1).
@(private = "file", require_results)
_display_width_utf8 :: proc "contextless" (s: string) -> u32 #no_bounds_check {
	n := len(s)
	i := 0
	// Fast path: pure printable ASCII (0x20..0x7E) — 1 column per byte, zero UTF-8 decoding.
	for i < n {
		b := s[i]
		if b < 0x20 || b >= 0x7F {
			break
		}
		i += 1
	}
	if i == n {
		return u32(n)
	}

	width := u32(i)
	for i < n {
		b := s[i]
		if b < 0x80 {
			if b >= 0x20 && b != 0x7F {
				width += 1
			}
			i += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(s[i:])
		if size <= 0 {
			i += 1
			continue
		}
		i += size
		width += _rune_display_width(r)
	}
	return width
}

@(private = "file", require_results)
_rune_display_width :: proc "contextless" (r: rune) -> u32 {
	if r < 0x20 || (r >= 0x7F && r < 0xA0) {
		return 0
	}
	// Combining marks, zero-width joiners, and variation selectors.
	if (r >= 0x0300 && r <= 0x036F) ||
	   (r >= 0x1AB0 && r <= 0x1AFF) ||
	   (r >= 0x1DC0 && r <= 0x1DFF) ||
	   (r >= 0x20D0 && r <= 0x20FF) ||
	   (r >= 0xFE20 && r <= 0xFE2F) ||
	   (r >= 0xFE00 && r <= 0xFE0F) ||
	   (r >= 0xE0100 && r <= 0xE01EF) ||
	   r == 0x200B || r == 0x200C || r == 0x200D || r == 0xFEFF {
		return 0
	}
	// East Asian Wide / Fullwidth and Emoji pictographs.
	if (r >= 0x1100 && r <= 0x115F) ||
	   (r == 0x2329 || r == 0x232A) ||
	   (r >= 0x2E80 && r <= 0x303E) ||
	   (r >= 0x3040 && r <= 0xA4CF) ||
	   (r >= 0xAC00 && r <= 0xD7A3) ||
	   (r >= 0xF900 && r <= 0xFAFF) ||
	   (r >= 0xFE10 && r <= 0xFE19) ||
	   (r >= 0xFE30 && r <= 0xFE6F) ||
	   (r >= 0xFF00 && r <= 0xFF60) ||
	   (r >= 0xFFE0 && r <= 0xFFE6) ||
	   (r >= 0x1F300 && r <= 0x1FAFF) ||
	   (r >= 0x20000 && r <= 0x3FFFD) {
		return 2
	}
	return 1
}

@(private = "file", require_results)
_is_ascii_punctuation :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= '!' && c <= '/') ||
		(c >= ':' && c <= '@') ||
		(c >= '[' && c <= '`') ||
		(c >= '{' && c <= '~')
}

// =============================================================================
// Safe Multi-Block Embedded Code Batching (JS/TS/JSX/TSX & CSS)
// =============================================================================

@(private = "file")
_BATCH_LANG_COUNT :: 5

@(private = "file", require_results)
_batch_lang_slot :: #force_inline proc "contextless" (lang: ir.Embedded_Lang) -> int {
	#partial switch lang {
	case .JS:  return 0
	case .TS:  return 1
	case .JSX: return 2
	case .TSX: return 3
	case .CSS: return 4
	}
	return -1
}

@(private = "file", require_results)
_slot_to_batch_lang :: #force_inline proc "contextless" (slot: int) -> ir.Embedded_Lang {
	switch slot {
	case 0: return .JS
	case 1: return .TS
	case 2: return .JSX
	case 3: return .TSX
	case 4: return .CSS
	}
	return .JS
}

@(private = "file")
_preformat_batched_code_blocks :: proc(f: ^Md_Fmt, blocks: []md.Block_Node) {
	if f.embedded.proc_ == nil || len(blocks) == 0 {
		return
	}

	// Pass 1: count batch-eligible code blocks per language in traversal order.
	counts: [_BATCH_LANG_COUNT]int
	total := 0
	_count_batchable_blocks(blocks, 0, &counts, &total)
	if total < 2 {
		return
	}

	has_any_multi := false
	for c in counts {
		if c >= 2 {
			has_any_multi = true
			break
		}
	}
	if !has_any_multi {
		return
	}

	entries, err := arena.alloc_slice(f.work_arena, Batched_Code_Entry, total)
	if err != nil {
		return
	}

	// Pass 2: collect entries in exact DFS formatting traversal order.
	filled := 0
	_collect_batchable_blocks(blocks, 0, entries, &filled)
	if filled < 2 {
		return
	}
	entries = entries[:filled]
	f.batched_entries = entries
	f.batch_cursor = 0

	// Build compact per-language index lists and format in bounded chunks of BATCH_CHUNK_MAX.
	idx_buf, idx_err := arena.alloc_slice(f.work_arena, int, filled)
	if idx_err != nil {
		return
	}

	for slot in 0 ..< _BATCH_LANG_COUNT {
		if counts[slot] < 2 {
			continue
		}
		lang := _slot_to_batch_lang(slot)
		n_lang := 0
		for i in 0 ..< filled {
			if entries[i].lang == lang {
				idx_buf[n_lang] = i
				n_lang += 1
			}
		}
		if n_lang < 2 {
			continue
		}

		for offset := 0; offset < n_lang; offset += BATCH_CHUNK_MAX {
			chunk_end := min(offset + BATCH_CHUNK_MAX, n_lang)
			chunk_indices := idx_buf[offset:chunk_end]
			if len(chunk_indices) < 2 {
				break
			}
			if lang == .CSS {
				_run_css_batch_chunk(f, entries, chunk_indices)
			} else {
				_run_js_batch_chunk(f, lang, entries, chunk_indices)
			}
		}
	}
}

@(private = "file")
_count_batchable_blocks :: proc "contextless" (
	blocks: []md.Block_Node,
	depth: u32,
	counts: ^[_BATCH_LANG_COUNT]int,
	total: ^int,
) {
	if depth >= MAX_FORMAT_DEPTH {
		return
	}
	i := 0
	for i < len(blocks) {
		bn := blocks[i]
		if bn == nil {
			i += 1
			continue
		}
		if hb, is_hb := bn.(^md.Html_Block); is_hb && _is_ignore_html_block(hb) && i + 1 < len(blocks) {
			i += 2
			continue
		}
		#partial switch n in bn {
		case ^md.Document:
			_count_batchable_blocks(n.blocks, depth + 1, counts, total)
		case ^md.Block_Quote:
			_count_batchable_blocks(n.blocks, depth + 1, counts, total)
		case ^md.List:
			for item in n.items {
				if item != nil {
					_count_batchable_blocks(item.blocks, depth + 1, counts, total)
				}
			}
		case ^md.List_Item:
			_count_batchable_blocks(n.blocks, depth + 1, counts, total)
		case ^md.Footnote_Def:
			_count_batchable_blocks(n.blocks, depth + 1, counts, total)
		case ^md.Code_Block:
			if len(n.lang) > 0 && len(n.body) > 0 {
				if lang, matched := _map_embedded_lang(n.lang); matched {
					slot := _batch_lang_slot(lang)
					if slot >= 0 && _is_code_block_batch_eligible(lang, n.body) {
						counts[slot] += 1
						total^ += 1
					}
				}
			}
		}
		i += 1
	}
}

@(private = "file")
_collect_batchable_blocks :: proc "contextless" (
	blocks: []md.Block_Node,
	depth: u32,
	entries: []Batched_Code_Entry,
	filled: ^int,
) {
	if depth >= MAX_FORMAT_DEPTH {
		return
	}
	i := 0
	for i < len(blocks) {
		bn := blocks[i]
		if bn == nil {
			i += 1
			continue
		}
		if hb, is_hb := bn.(^md.Html_Block); is_hb && _is_ignore_html_block(hb) && i + 1 < len(blocks) {
			i += 2
			continue
		}
		#partial switch n in bn {
		case ^md.Document:
			_collect_batchable_blocks(n.blocks, depth + 1, entries, filled)
		case ^md.Block_Quote:
			_collect_batchable_blocks(n.blocks, depth + 1, entries, filled)
		case ^md.List:
			for item in n.items {
				if item != nil {
					_collect_batchable_blocks(item.blocks, depth + 1, entries, filled)
				}
			}
		case ^md.List_Item:
			_collect_batchable_blocks(n.blocks, depth + 1, entries, filled)
		case ^md.Footnote_Def:
			_collect_batchable_blocks(n.blocks, depth + 1, entries, filled)
		case ^md.Code_Block:
			if len(n.lang) > 0 && len(n.body) > 0 {
				if lang, matched := _map_embedded_lang(n.lang); matched {
					slot := _batch_lang_slot(lang)
					if slot >= 0 && _is_code_block_batch_eligible(lang, n.body) && filled^ < len(entries) {
						entries[filled^] = Batched_Code_Entry{
							cb   = n,
							lang = lang,
						}
						filled^ += 1
					}
				}
			}
		}
		i += 1
	}
}

@(private = "file", require_results)
_is_code_block_batch_eligible :: proc "contextless" (lang: ir.Embedded_Lang, body: string) -> bool {
	if lang == .CSS {
		return _is_css_batch_eligible(body)
	}
	return _is_js_batch_eligible(body)
}

@(private = "file", require_results)
_contains_substr :: proc "contextless" (s: string, sub: string) -> bool #no_bounds_check {
	n := len(s)
	m := len(sub)
	if m == 0 {
		return true
	}
	if n < m {
		return false
	}
	limit := n - m
	for i := 0; i <= limit; i += 1 {
		if s[i] != sub[0] {
			continue
		}
		ok := true
		for j in 1 ..< m {
			if s[i + j] != sub[j] {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_prefix_ci :: proc "contextless" (s: string, pos: int, word: string) -> bool #no_bounds_check {
	if pos + len(word) > len(s) {
		return false
	}
	for i in 0 ..< len(word) {
		c := s[pos + i]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		if c != word[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_js_batch_eligible :: proc "contextless" (body: string) -> bool #no_bounds_check {
	n := len(body)
	if n == 0 || n > 16384 {
		return false
	}
	trimmed := _trim_ws(body)
	if len(trimmed) == 0 || trimmed[len(trimmed) - 1] == '\\' || trimmed[0] == '"' || trimmed[0] == '\'' {
		return false
	}
	if _contains_substr(trimmed, "__mimir_bsep_") ||
	   _contains_substr(trimmed, "export default") ||
	   _contains_substr(trimmed, "use strict") {
		return false
	}

	braces := 0
	parens := 0
	brackets := 0
	quote: u8 = 0
	i := 0
	for i < len(trimmed) {
		c := trimmed[i]
		if quote != 0 {
			if c == '\\' {
				i += 2
				continue
			}
			if c == quote {
				quote = 0
			} else if quote != '`' && (c == '\n' || c == '\r') {
				return false
			}
			i += 1
			continue
		}
		if c == '\'' || c == '"' || c == '`' {
			if c == '`' {
				// Keep template-literal snippets standalone to avoid `${}` nesting ambiguity.
				return false
			}
			quote = c
			i += 1
			continue
		}
		if c == '/' && i + 1 < len(trimmed) {
			next_c := trimmed[i + 1]
			if next_c == '/' || next_c == '*' {
				// Keep blocks with comments standalone so comment attachment is 100% identical.
				return false
			}
		}
		switch c {
		case '{':
			braces += 1
		case '}':
			braces -= 1
			if braces < 0 { return false }
		case '(':
			parens += 1
		case ')':
			parens -= 1
			if parens < 0 { return false }
		case '[':
			brackets += 1
		case ']':
			brackets -= 1
			if brackets < 0 { return false }
		}
		i += 1
	}
	return quote == 0 && braces == 0 && parens == 0 && brackets == 0
}

@(private = "file", require_results)
_is_css_batch_eligible :: proc "contextless" (body: string) -> bool #no_bounds_check {
	n := len(body)
	if n == 0 || n > 16384 {
		return false
	}
	trimmed := _trim_ws(body)
	if len(trimmed) == 0 || _contains_substr(trimmed, "__mimir_csep_") {
		return false
	}

	braces := 0
	parens := 0
	quote: u8 = 0
	i := 0
	for i < len(trimmed) {
		c := trimmed[i]
		if quote != 0 {
			if c == '\\' {
				i += 2
				continue
			}
			if c == quote {
				quote = 0
			} else if c == '\n' || c == '\r' {
				return false
			}
			i += 1
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			i += 1
			continue
		}
		if c == '/' && i + 1 < len(trimmed) {
			next_c := trimmed[i + 1]
			if next_c == '*' || next_c == '/' {
				return false
			}
		}
		if c == '@' {
			if _has_prefix_ci(trimmed, i + 1, "charset") ||
			   _has_prefix_ci(trimmed, i + 1, "import") ||
			   _has_prefix_ci(trimmed, i + 1, "namespace") {
				return false
			}
		}
		switch c {
		case '{':
			braces += 1
		case '}':
			braces -= 1
			if braces < 0 { return false }
		case '(':
			parens += 1
		case ')':
			parens -= 1
			if parens < 0 { return false }
		}
		i += 1
	}
	return quote == 0 && braces == 0 && parens == 0
}

@(private = "file")
_run_js_batch_chunk :: proc(
	f: ^Md_Fmt,
	lang: ir.Embedded_Lang,
	entries: []Batched_Code_Entry,
	chunk_indices: []int,
) {
	k := len(chunk_indices)
	if k < 2 {
		return
	}

	// Build combined source separated by unique top-level Block_Stmt sentinels so `fmt_js`
	// always resets `prev_omitted_semi = false` under `semicolons = "as-needed"`.
	total_len := 0
	for idx, ci in chunk_indices {
		total_len += len(entries[idx].cb.body)
		if ci + 1 < k {
			total_len += 32 // "\n\n{ __mimir_bsep_XX__; }\n\n"
		}
	}

	buf: Byte_Buf
	if !_buf_init(&buf, f.work_arena, total_len + 32) {
		return
	}

	num_buf: [16]u8 = ---
	for idx, ci in chunk_indices {
		_buf_write_str(&buf, entries[idx].cb.body)
		if ci + 1 < k {
			_buf_write_str(&buf, "\n\n{ __mimir_bsep_")
			_buf_write_str(&buf, strconv.write_int(num_buf[:], i64(ci), 10))
			_buf_write_str(&buf, "__; }\n\n")
		}
	}
	if buf.oom_hit {
		return
	}

	formatted, ok := f.embedded.proc_(f.embedded.user_data, lang, _buf_string(&buf), f.opts, f.work_arena)
	if !ok || len(formatted) == 0 {
		return
	}

	// Split strictly on formatted 3-line sentinel blocks at col 0:
	//   {
	//     __mimir_bsep_<i>__[;]
	//   }
	pieces, p_err := arena.alloc_slice(f.work_arena, string, k)
	if p_err != nil {
		return
	}

	pos := 0
	fn := len(formatted)
	for ci in 0 ..< k - 1 {
		prefix_buf: [32]u8 = ---
		num_s := strconv.write_int(num_buf[:], i64(ci), 10)
		plen := 0
		copy(prefix_buf[plen:], "__mimir_bsep_")
		plen += len("__mimir_bsep_")
		copy(prefix_buf[plen:], num_s)
		plen += len(num_s)
		copy(prefix_buf[plen:], "__")
		plen += 2
		marker := string(prefix_buf[:plen])

		block_start, block_end, found := _find_js_block_sentinel(formatted, pos, marker)
		if !found {
			return
		}
		piece := _normalize_batch_piece(formatted[pos:block_start])
		if len(piece) == 0 {
			return
		}
		pieces[ci] = piece
		pos = block_end
	}
	last_piece := _normalize_batch_piece(formatted[pos:fn])
	if len(last_piece) == 0 {
		return
	}
	pieces[k - 1] = last_piece

	for idx, ci in chunk_indices {
		entries[idx].formatted = pieces[ci]
		entries[idx].has_res = true
	}
}

@(private = "file")
_run_css_batch_chunk :: proc(
	f: ^Md_Fmt,
	entries: []Batched_Code_Entry,
	chunk_indices: []int,
) {
	k := len(chunk_indices)
	if k < 2 {
		return
	}

	total_len := 0
	for idx, ci in chunk_indices {
		total_len += len(entries[idx].cb.body)
		if ci + 1 < k {
			total_len += 32 // "\n\n/*__mimir_csep_XX__*/\n\n"
		}
	}

	buf: Byte_Buf
	if !_buf_init(&buf, f.work_arena, total_len + 32) {
		return
	}

	num_buf: [16]u8 = ---
	for idx, ci in chunk_indices {
		_buf_write_str(&buf, entries[idx].cb.body)
		if ci + 1 < k {
			_buf_write_str(&buf, "\n\n/*__mimir_csep_")
			_buf_write_str(&buf, strconv.write_int(num_buf[:], i64(ci), 10))
			_buf_write_str(&buf, "__*/\n\n")
		}
	}
	if buf.oom_hit {
		return
	}

	formatted, ok := f.embedded.proc_(f.embedded.user_data, .CSS, _buf_string(&buf), f.opts, f.work_arena)
	if !ok || len(formatted) == 0 {
		return
	}

	pieces, p_err := arena.alloc_slice(f.work_arena, string, k)
	if p_err != nil {
		return
	}

	pos := 0
	fn := len(formatted)
	for ci in 0 ..< k - 1 {
		prefix_buf: [36]u8 = ---
		num_s := strconv.write_int(num_buf[:], i64(ci), 10)
		plen := 0
		copy(prefix_buf[plen:], "/*__mimir_csep_")
		plen += len("/*__mimir_csep_")
		copy(prefix_buf[plen:], num_s)
		plen += len(num_s)
		copy(prefix_buf[plen:], "__*/")
		plen += 4
		marker := string(prefix_buf[:plen])

		line_start, line_end, found := _find_sentinel_line(formatted, pos, marker, allow_semi = false)
		if !found {
			return
		}
		piece := _normalize_batch_piece(formatted[pos:line_start])
		if len(piece) == 0 {
			return
		}
		pieces[ci] = piece
		pos = line_end
	}
	last_piece := _normalize_batch_piece(formatted[pos:fn])
	if len(last_piece) == 0 {
		return
	}
	pieces[k - 1] = last_piece

	for idx, ci in chunk_indices {
		entries[idx].formatted = pieces[ci]
		entries[idx].has_res = true
	}
}

@(private = "file", require_results)
_find_js_block_sentinel :: proc "contextless" (
	s: string,
	from: int,
	marker: string,
) -> (
	block_start: int,
	block_end: int,
	ok: bool,
) #no_bounds_check {
	n := len(s)
	mlen := len(marker)
	p := from
	for p < n {
		eol1 := p
		for eol1 < n && s[eol1] != '\n' {
			eol1 += 1
		}
		end1 := eol1 - 1 if (eol1 > p && s[eol1 - 1] == '\r') else eol1
		next1 := eol1 + 1 if eol1 < n else n

		// Line 1 must be exact `{` at column 0.
		if end1 - p == 1 && s[p] == '{' && next1 < n {
			eol2 := next1
			for eol2 < n && s[eol2] != '\n' {
				eol2 += 1
			}
			end2 := eol2 - 1 if (eol2 > next1 && s[eol2 - 1] == '\r') else eol2
			next2 := eol2 + 1 if eol2 < n else n

			// Line 2 must be indented `<ws><marker>[;]`.
			m_start := next1
			for m_start < end2 && (s[m_start] == ' ' || s[m_start] == '\t') {
				m_start += 1
			}
			rem := end2 - m_start
			line2_ok := m_start > next1 &&
				((rem == mlen && s[m_start:m_start + mlen] == marker) ||
				 (rem == mlen + 1 && s[m_start + mlen] == ';' && s[m_start:m_start + mlen] == marker))

			if line2_ok && next2 < n {
				eol3 := next2
				for eol3 < n && s[eol3] != '\n' {
					eol3 += 1
				}
				end3 := eol3 - 1 if (eol3 > next2 && s[eol3 - 1] == '\r') else eol3
				next3 := eol3 + 1 if eol3 < n else n

				// Line 3 must be exact `}` at column 0.
				if end3 - next2 == 1 && s[next2] == '}' {
					return p, next3, true
				}
			}
		}
		p = next1
	}
	return 0, 0, false
}

@(private = "file", require_results)
_find_sentinel_line :: proc "contextless" (
	s: string,
	from: int,
	marker: string,
	allow_semi: bool,
) -> (
	line_start: int,
	line_end: int,
	ok: bool,
) #no_bounds_check {
	n := len(s)
	mlen := len(marker)
	p := from
	for p < n {
		eol := p
		for eol < n && s[eol] != '\n' {
			eol += 1
		}
		llen := eol - p
		matched := false
		if llen == mlen {
			matched = (s[p:p + mlen] == marker)
		} else if allow_semi && llen == mlen + 1 && s[p + mlen] == ';' {
			matched = (s[p:p + mlen] == marker)
		}
		next_p := eol + 1 if eol < n else n
		if matched {
			return p, next_p, true
		}
		p = next_p
	}
	return 0, 0, false
}

// Strips leading separator newlines and normalizes trailing separator newlines to a single `\n`.
@(private = "file", require_results)
_normalize_batch_piece :: proc "contextless" (s: string) -> string #no_bounds_check {
	lo := 0
	hi := len(s)
	for lo < hi && s[lo] == '\n' {
		lo += 1
	}
	for hi > lo && s[hi - 1] == '\n' {
		hi -= 1
	}
	if hi <= lo {
		return ""
	}
	// Preserve a single trailing `\n` from the formatted buffer when present.
	if hi < len(s) && s[hi] == '\n' {
		return s[lo:hi + 1]
	}
	return s[lo:hi]
}
