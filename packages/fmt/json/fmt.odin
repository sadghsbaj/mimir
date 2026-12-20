#+vet explicit-allocators
package fmt_json

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import json "../../json"

// Formats RFC 8259 JSON (`is_jsonc == false`) or JSONC (`is_jsonc == true`) using
// `packages/json` and the shared Wadler-Lindig Doc-IR (`mimir_fmt:ir`).
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
// - Strict JSON never emits trailing commas regardless of `opts.trailing_commas`.
// - JSONC preserves 100% of `//` and `/* */` comments and emits no trailing commas
//   for maximum compatibility across JSONC consumers.
@(require_results)
format_json :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	is_jsonc: bool = false,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.json.no_allocator",
			"either out_arena or alloc must be non-nil",
		)
		return ir.Format_Result{ok = false}
	}

	norm_opts := ir.normalize_format_options(opts)

	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(diags == nil || diags.allocator.data != rawptr(scratch_arena)) &&
		(out_arena != nil || alloc.data != rawptr(scratch_arena))
	if use_ext_scratch {
		active_scratch = scratch_arena
		tmp = arena.temp_begin(active_scratch)
	} else {
		est_reserve := max(uint(1 * mem.Megabyte), uint(len(src)) * 6)
		est_commit := min(est_reserve, max(uint(64 * mem.Kilobyte), uint(len(src)) * 5))
		if init_err := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = est_reserve,
			commit_size  = est_commit,
		}); init_err != nil {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.json.oom",
				"failed to initialize formatter scratch arena",
			)
			return ir.Format_Result{ok = false}
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	sf, sf_err := source.from_string(source_id, "<json>", src, {})
	if sf_err != nil {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_PARSE_ERROR,
			"fmt.json.source_too_large",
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
		if bag_err := diag.bag_init(&parse_bag, {}, arena.allocator(active_scratch)); bag_err != .None {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.json.oom",
				"failed to initialize diagnostic buffer",
			)
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	parse_opts := json.Parse_Options{
		allow_comments        = is_jsonc,
		allow_trailing_commas = is_jsonc,
		retain_comments       = is_jsonc,
		max_depth             = json.MAX_ALLOWED_DEPTH,
	}

	parse_res := json.parse(active_scratch, &sf, parse_bag_ptr, parse_opts)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil && diags.allocator.procedure != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.json.oom",
			"arena exhausted while parsing JSON",
		)
		return ir.Format_Result{ok = false}
	}

	if parse_res.has_errors || parse_res.doc == nil || !parse_res.doc.has_root {
		if diags != nil && parse_bag_ptr != nil && diags.allocator.procedure != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	doc := parse_res.doc
	comments_in := u32(len(doc.comments))

	// Fast path: comment-free JSON / JSONC formats directly into a pre-sized buffer
	// with O(1) bounded flat-width lookahead, producing byte-for-byte identical output
	// to the Doc-IR path without allocating Doc_Cmd arrays.
	if comments_in == 0 {
		output, direct_ok := _format_pure_json_direct(
			src,
			&doc.root,
			norm_opts,
			out_arena,
			alloc,
			active_scratch,
		)
		if !direct_ok {
			_emit_fmt_error(
				diags,
				source_id,
				sp.SPAN_EMPTY,
				ir.DIAG_F_OOM,
				"fmt.json.oom",
				"failed to print formatted JSON output",
			)
			return ir.Format_Result{ok = false}
		}
		return ir.Format_Result{
			output       = output,
			comments_in  = 0,
			comments_out = 0,
			changed      = output != src,
			ok           = true,
		}
	}

	return _format_via_doc_ir(
		src,
		doc,
		norm_opts,
		is_jsonc,
		active_scratch,
		out_arena,
		diags,
		source_id,
		alloc,
	)
}

@(private = "package", require_results)
_format_via_doc_ir :: proc(
	src: string,
	doc: ^json.Document,
	norm_opts: ir.Format_Options,
	is_jsonc: bool,
	scratch: ^arena.Arena,
	out_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	alloc: mem.Allocator,
) -> ir.Format_Result {
	comments_in := u32(len(doc.comments))

	f := Formatter{
		src      = src,
		comments = doc.comments,
		is_jsonc = is_jsonc,
	}

	// Estimate Doc-IR capacity proportional to input size to minimize builder reallocations.
	est_cap := max(ir.DOC_DEFAULT_CAP, u32(min(len(src) / 2 + 32, 65536)))
	if !ir.doc_builder_init(&f.b, scratch, est_cap) {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.json.oom",
			"failed to initialize Doc-IR builder",
		)
		return ir.Format_Result{
			comments_in = comments_in,
			ok          = false,
		}
	}

	ignore_root := false
	if is_jsonc && len(f.comments) > 0 {
		ignore_root = _emit_root_leading_comments(&f, doc.root.span.start)
	}

	if ignore_root {
		_emit_ignored_span(&f, doc.root.span)
	} else {
		_emit_value(&f, &doc.root)
	}

	if is_jsonc && f.comment_idx < len(f.comments) {
		_emit_eof_comments(&f, doc.root.span.end)
	}

	if f.b.oom_hit {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.json.oom",
			"arena exhausted while building Doc-IR",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = f.b.comment_count,
			ok           = false,
		}
	}

	comments_out := f.b.comment_count
	if comments_in != comments_out || f.comment_idx != len(f.comments) {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_COMMENT_LOSS,
			"fmt.json.comment_loss",
			"comment count mismatch between input and formatted output",
		)
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	output, print_ok := ir.doc_print(&f.b, norm_opts, out_arena, alloc, scratch)
	if !print_ok {
		_emit_fmt_error(
			diags,
			source_id,
			sp.SPAN_EMPTY,
			ir.DIAG_F_OOM,
			"fmt.json.oom",
			"failed to print formatted JSON output",
		)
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
		changed      = output != src,
		ok           = true,
	}
}

// =============================================================================
// Direct Pure-JSON Pretty-Printer (Comment-Free Fast Path)
// =============================================================================

@(private = "file")
DIRECT_INLINE_CAP :: 512

@(private = "file", rodata)
JSON_SPACES_64 := [64]u8{
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
}

@(private = "file", rodata)
JSON_TABS_64 := [64]u8{
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
}

@(private = "file")
Direct_Writer :: struct {
	data:         [^]u8,
	len:          int,
	cap:          int,
	src:          string,
	heap_slice:   []u8,
	alloc:        mem.Allocator,
	line_width:   i32,
	indent_width: u32,
	indent_style: ir.Indent_Style,
	oom_hit:      bool,
}

@(private = "package", require_results)
_format_pure_json_direct :: proc(
	src: string,
	root: ^json.Value,
	opts: ir.Format_Options,
	out_arena: ^arena.Arena,
	out_alloc: mem.Allocator,
	scratch_arena: ^arena.Arena = nil,
) -> (
	output: string,
	ok: bool,
) {
	use_temp_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(out_arena != nil || out_alloc.data != rawptr(scratch_arena))
	tmp: arena.Temp
	buf_alloc := out_alloc
	if use_temp_scratch {
		tmp = arena.temp_begin(scratch_arena)
		buf_alloc = arena.allocator(scratch_arena)
	} else if buf_alloc.procedure == nil {
		buf_alloc = arena.allocator(out_arena)
	}
	defer if use_temp_scratch {
		arena.temp_end(tmp)
	}

	inline_buf: [DIRECT_INLINE_CAP]u8 = ---
	w := Direct_Writer{
		data         = &inline_buf[0],
		len          = 0,
		cap          = DIRECT_INLINE_CAP,
		src          = src,
		alloc        = buf_alloc,
		line_width   = i32(opts.line_width),
		indent_width = u32(opts.indent_width),
		indent_style = opts.indent_style,
	}
	defer if !use_temp_scratch && len(w.heap_slice) > 0 {
		delete(w.heap_slice, w.alloc)
	}

	est_cap := len(src) + (len(src) >> 1) + 256
	if est_cap > DIRECT_INLINE_CAP {
		pre_buf, pre_err := non_zero_make([]u8, est_cap, buf_alloc)
		if pre_err == .None {
			w.heap_slice = pre_buf
			w.data = raw_data(pre_buf)
			w.cap = len(pre_buf)
		}
	}

	_dw_write_value(&w, root, 0, 0, false)
	if w.len > 0 {
		_dw_byte(&w, '\n')
	}
	if w.oom_hit {
		return "", false
	}
	if w.len == 0 {
		return "", true
	}

	final_bytes := w.data[:w.len]
	if out_arena != nil {
		res, err := arena.alloc_string(out_arena, string(final_bytes))
		if err != nil {
			return "", false
		}
		return res, true
	}

	dst, err := non_zero_make([]u8, len(final_bytes), out_alloc)
	if err != .None {
		return "", false
	}
	mem.copy_non_overlapping(raw_data(dst), raw_data(final_bytes), len(final_bytes))
	return string(dst), true
}

// Bounded O(line_width) lookahead checking whether `v` fits on one line within `rem` columns
// without any intentional blank lines inside `v` or its descendants.
@(private = "file", require_results)
_dw_flat_fits :: proc "contextless" (src: string, v: ^json.Value, rem_in: i32) -> (rem_out: i32, fits: bool) #no_bounds_check {
	rem := rem_in
	if rem < 0 {
		return -1, false
	}
	switch v.kind {
	case .Null, .Bool, .Int, .Float:
		rem -= i32(v.span.end - v.span.start)
		return rem, rem >= 0

	case .String:
		raw := _slice(src, v.span)
		if len(raw) > int(rem) * 4 {
			return -1, false
		}
		rem -= i32(ir.doc_width_utf8(raw))
		return rem, rem >= 0

	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			rem -= 2
			return rem, rem >= 0
		}
		// Minimum flat width of an array with `count` elements is 3*count (1+1 brackets, 2*(count-1) seps, >=count chars).
		if count > int(rem) || rem < 3 * i32(count) {
			return -1, false
		}
		rem -= 2
		for i in 0 ..< count {
			if i > 0 {
				prev_end := elems[i - 1].span.end
				cur_start := elems[i].span.start
				if cur_start >= prev_end + 3 && ir.has_blank_line_between(src, prev_end, cur_start) {
					return -1, false
				}
				rem -= 2
				if rem < 0 {
					return -1, false
				}
			}
			ok: bool
			rem, ok = _dw_flat_fits(src, &elems[i], rem)
			if !ok {
				return -1, false
			}
		}
		return rem, true

	case .Object:
		obj, ok_obj := json.value_object(v)
		if !ok_obj || obj == nil || len(obj.members) == 0 {
			rem -= 2
			return rem, rem >= 0
		}
		members := obj.members
		count := len(members)
		// Minimum flat width of an object with `count` members is 2 + 7*count.
		if count > int(rem) || rem < 2 + 7 * i32(count) {
			return -1, false
		}
		rem -= 4 // "{ " and " }"
		for i in 0 ..< count {
			if i > 0 {
				prev_end := members[i - 1].span.end
				cur_start := members[i].key_span.start
				if cur_start >= prev_end + 3 && ir.has_blank_line_between(src, prev_end, cur_start) {
					return -1, false
				}
				rem -= 2
			}
			key_raw := _slice(src, members[i].key_span)
			if len(key_raw) > int(rem) * 4 {
				return -1, false
			}
			rem -= i32(ir.doc_width_utf8(key_raw)) + 2
			if rem < 0 {
				return -1, false
			}
			ok: bool
			rem, ok = _dw_flat_fits(src, &members[i].value, rem)
			if !ok {
				return -1, false
			}
		}
		return rem, true
	}
	return -1, false
}

@(private = "file")
_dw_write_flat :: proc "contextless" (w: ^Direct_Writer, v: ^json.Value) #no_bounds_check {
	switch v.kind {
	case .Null, .Bool, .Int, .Float, .String:
		_dw_str(w, _slice(w.src, v.span))

	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			_dw_2bytes(w, '[', ']')
			return
		}
		_dw_byte(w, '[')
		for i in 0 ..< count {
			if i > 0 {
				_dw_2bytes(w, ',', ' ')
			}
			elem := &elems[i]
			#partial switch elem.kind {
			case .Null, .Bool, .Int, .Float, .String:
				_dw_str(w, _slice(w.src, elem.span))
			case:
				_dw_write_flat(w, elem)
			}
		}
		_dw_byte(w, ']')

	case .Object:
		obj, ok := json.value_object(v)
		if !ok || obj == nil || len(obj.members) == 0 {
			_dw_2bytes(w, '{', '}')
			return
		}
		members := obj.members
		count := len(members)
		_dw_2bytes(w, '{', ' ')
		for i in 0 ..< count {
			if i > 0 {
				_dw_2bytes(w, ',', ' ')
			}
			m := &members[i]
			_dw_str(w, _slice(w.src, m.key_span))
			_dw_2bytes(w, ':', ' ')
			val := &m.value
			#partial switch val.kind {
			case .Null, .Bool, .Int, .Float, .String:
				_dw_str(w, _slice(w.src, val.span))
			case:
				_dw_write_flat(w, val)
			}
		}
		_dw_2bytes(w, ' ', '}')
	}
}

@(private = "file")
_dw_write_value :: proc "contextless" (
	w: ^Direct_Writer,
	v: ^json.Value,
	depth: u32,
	col: i32,
	has_comma: bool,
) #no_bounds_check {
	if intrinsics.unlikely(w.oom_hit) {
		return
	}
	switch v.kind {
	case .Null, .Bool, .Int, .Float, .String:
		_dw_str(w, _slice(w.src, v.span))

	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			_dw_2bytes(w, '[', ']')
			return
		}
		budget := w.line_width - col - (1 if has_comma else 0)
		if _, fits := _dw_flat_fits(w.src, v, budget); fits {
			_dw_write_flat(w, v)
			return
		}

		_dw_byte(w, '[')
		child_depth := depth + 1
		child_col := i32(child_depth * w.indent_width)
		_dw_nl_indent(w, child_depth)

		for i in 0 ..< count {
			elem := &elems[i]
			elem_has_comma := i + 1 < count
			#partial switch elem.kind {
			case .Null, .Bool, .Int, .Float, .String:
				_dw_str(w, _slice(w.src, elem.span))
			case:
				_dw_write_value(w, elem, child_depth, child_col, elem_has_comma)
			}
			if elem_has_comma {
				next_start := elems[i + 1].span.start
				if intrinsics.unlikely(next_start >= elem.span.end + 3 && ir.has_blank_line_between(w.src, elem.span.end, next_start)) {
					_dw_comma_nl2_indent(w, child_depth)
				} else {
					_dw_comma_nl_indent(w, child_depth)
				}
			}
		}

		_dw_nl_indent(w, depth)
		_dw_byte(w, ']')

	case .Object:
		obj, ok := json.value_object(v)
		if !ok || obj == nil || len(obj.members) == 0 {
			_dw_2bytes(w, '{', '}')
			return
		}
		members := obj.members
		count := len(members)
		budget := w.line_width - col - (1 if has_comma else 0)
		if _, fits := _dw_flat_fits(w.src, v, budget); fits {
			_dw_write_flat(w, v)
			return
		}

		_dw_byte(w, '{')
		child_depth := depth + 1
		base_col := i32(child_depth * w.indent_width)
		child_spaces := int(child_depth * w.indent_width)
		use_space_indent := (w.indent_style == .Space)
		_dw_nl_indent(w, child_depth)

		for i in 0 ..< count {
			m := &members[i]
			key_raw := _slice(w.src, m.key_span)
			val := &m.value
			member_has_comma := i + 1 < count
			#partial switch val.kind {
			case .Null, .Bool, .Int, .Float, .String:
				val_raw := _slice(w.src, val.span)
				has_blank := member_has_comma &&
					members[i + 1].key_span.start >= m.span.end + 3 &&
					ir.has_blank_line_between(w.src, m.span.end, members[i + 1].key_span.start)
				if intrinsics.likely(use_space_indent && !has_blank) {
					key_len := len(key_raw)
					val_len := len(val_raw)
					sep_len := (2 + child_spaces) if member_has_comma else 0
					need := key_len + 2 + val_len + sep_len
					n := w.len
					new_len := n + need
					if intrinsics.unlikely(new_len > w.cap) {
						if !_dw_grow(w, new_len) {
							return
						}
					}
					dst := w.data[n:]
					_dw_copy_bytes(dst, raw_data(key_raw), key_len)
					pos := key_len
					dst[pos] = ':'
					dst[pos + 1] = ' '
					pos += 2
					_dw_copy_bytes(dst[pos:], raw_data(val_raw), val_len)
					pos += val_len
					if member_has_comma {
						dst[pos] = ','
						dst[pos + 1] = '\n'
						if child_spaces > 0 {
							_dw_fill_spaces(dst[pos + 2:], child_spaces)
						}
					}
					w.len = new_len
					continue
				}
				_dw_str(w, key_raw)
				_dw_2bytes(w, ':', ' ')
				_dw_str(w, val_raw)
				if member_has_comma {
					if has_blank {
						_dw_comma_nl2_indent(w, child_depth)
					} else {
						_dw_comma_nl_indent(w, child_depth)
					}
				}
				continue
			case:
				_dw_str(w, key_raw)
				_dw_2bytes(w, ':', ' ')
				key_w := w.line_width + 1 if len(key_raw) > int(w.line_width) * 4 else i32(ir.doc_width_utf8(key_raw))
				_dw_write_value(w, val, child_depth, base_col + key_w + 2, member_has_comma)
			}
			if member_has_comma {
				next_start := members[i + 1].key_span.start
				if intrinsics.unlikely(next_start >= m.span.end + 3 && ir.has_blank_line_between(w.src, m.span.end, next_start)) {
					_dw_comma_nl2_indent(w, child_depth)
				} else {
					_dw_comma_nl_indent(w, child_depth)
				}
			}
		}

		_dw_nl_indent(w, depth)
		_dw_byte(w, '}')
	}
}

@(private = "file", cold, require_results)
_dw_grow :: #force_no_inline proc "contextless" (w: ^Direct_Writer, min_cap: int) -> bool #no_bounds_check {
	context = runtime.default_context()
	if w.oom_hit || min_cap <= 0 {
		w.oom_hit = true
		return false
	}
	doubled, ov := intrinsics.overflow_mul(w.cap, 2)
	target_cap := min_cap if ov else max(min_cap, doubled)
	new_slice, err := non_zero_make([]u8, target_cap, w.alloc)
	if err != .None {
		if target_cap > min_cap {
			new_slice, err = non_zero_make([]u8, min_cap, w.alloc)
		}
		if err != .None {
			w.oom_hit = true
			return false
		}
	}
	if w.len > 0 {
		mem.copy_non_overlapping(raw_data(new_slice), w.data, w.len)
	}
	if len(w.heap_slice) > 0 {
		delete(w.heap_slice, w.alloc)
	}
	w.heap_slice = new_slice
	w.data = raw_data(new_slice)
	w.cap = len(new_slice)
	return true
}

@(private = "file")
_dw_byte :: #force_inline proc "contextless" (w: ^Direct_Writer, c: u8) #no_bounds_check {
	n := w.len
	if intrinsics.unlikely(n >= w.cap) {
		if !_dw_grow(w, n + 1) {
			return
		}
	}
	w.data[n] = c
	w.len = n + 1
}

@(private = "file")
_dw_2bytes :: #force_inline proc "contextless" (w: ^Direct_Writer, a, b: u8) #no_bounds_check {
	n := w.len
	new_len := n + 2
	if intrinsics.unlikely(new_len > w.cap) {
		if !_dw_grow(w, new_len) {
			return
		}
	}
	w.data[n] = a
	w.data[n + 1] = b
	w.len = new_len
}

@(private = "file")
_dw_copy_bytes :: #force_inline proc "contextless" (dst_in, src_in: [^]u8, n: int) #no_bounds_check {
	if intrinsics.likely(n <= 32) {
		dst := dst_in
		src := src_in
		rem := n
		for rem >= 8 {
			intrinsics.unaligned_store((^u64)(dst), intrinsics.unaligned_load((^u64)(src)))
			dst = dst[8:]
			src = src[8:]
			rem -= 8
		}
		if rem >= 4 {
			intrinsics.unaligned_store((^u32)(dst), intrinsics.unaligned_load((^u32)(src)))
			dst = dst[4:]
			src = src[4:]
			rem -= 4
		}
		if rem >= 2 {
			intrinsics.unaligned_store((^u16)(dst), intrinsics.unaligned_load((^u16)(src)))
			dst = dst[2:]
			src = src[2:]
			rem -= 2
		}
		if rem == 1 {
			dst[0] = src[0]
		}
		return
	}
	mem.copy_non_overlapping(dst_in, src_in, n)
}

@(private = "file")
_dw_str :: #force_inline proc "contextless" (w: ^Direct_Writer, s: string) #no_bounds_check {
	slen := len(s)
	if intrinsics.unlikely(slen == 0) {
		return
	}
	n := w.len
	new_len := n + slen
	if intrinsics.unlikely(new_len > w.cap) {
		if !_dw_grow(w, new_len) {
			return
		}
	}
	_dw_copy_bytes(w.data[n:], raw_data(s), slen)
	w.len = new_len
}

@(private = "file")
_dw_fill_spaces :: #force_inline proc "contextless" (dst_in: [^]u8, count: int) #no_bounds_check {
	dst := dst_in
	rem := count
	if intrinsics.likely(rem <= 64) {
		for rem >= 8 {
			intrinsics.unaligned_store((^u64)(dst), 0x2020202020202020)
			dst = dst[8:]
			rem -= 8
		}
		if rem >= 4 {
			intrinsics.unaligned_store((^u32)(dst), 0x20202020)
			dst = dst[4:]
			rem -= 4
		}
		if rem >= 2 {
			intrinsics.unaligned_store((^u16)(dst), 0x2020)
			dst = dst[2:]
			rem -= 2
		}
		if rem == 1 {
			dst[0] = ' '
		}
		return
	}
	_dw_fill_chunked(dst, &JSON_SPACES_64[0], count)
}

@(private = "file", cold)
_dw_fill_chunked :: #force_no_inline proc "contextless" (dst_in: [^]u8, chunk64: ^u8, count: int) #no_bounds_check {
	dst := dst_in
	rem := count
	for rem >= 64 {
		mem.copy_non_overlapping(dst, chunk64, 64)
		dst = dst[64:]
		rem -= 64
	}
	if rem > 0 {
		mem.copy_non_overlapping(dst, chunk64, rem)
	}
}

@(private = "file")
_dw_nl_indent :: #force_inline proc "contextless" (w: ^Direct_Writer, depth: u32) #no_bounds_check {
	if intrinsics.likely(w.indent_style == .Space) {
		spaces := int(depth * w.indent_width)
		n := w.len
		new_len := n + 1 + spaces
		if intrinsics.unlikely(new_len > w.cap) {
			if !_dw_grow(w, new_len) {
				return
			}
		}
		w.data[n] = '\n'
		if spaces > 0 {
			_dw_fill_spaces(w.data[n + 1:], spaces)
		}
		w.len = new_len
		return
	}
	_dw_prefix_tabs(w, '\n', 0, 1, int(depth))
}

@(private = "file")
_dw_comma_nl_indent :: #force_inline proc "contextless" (w: ^Direct_Writer, depth: u32) #no_bounds_check {
	if intrinsics.likely(w.indent_style == .Space) {
		spaces := int(depth * w.indent_width)
		n := w.len
		new_len := n + 2 + spaces
		if intrinsics.unlikely(new_len > w.cap) {
			if !_dw_grow(w, new_len) {
				return
			}
		}
		w.data[n] = ','
		w.data[n + 1] = '\n'
		if spaces > 0 {
			_dw_fill_spaces(w.data[n + 2:], spaces)
		}
		w.len = new_len
		return
	}
	_dw_prefix_tabs(w, ',', '\n', 2, int(depth))
}

@(private = "file", cold)
_dw_comma_nl2_indent :: #force_no_inline proc "contextless" (w: ^Direct_Writer, depth: u32) #no_bounds_check {
	if w.indent_style == .Space {
		spaces := int(depth * w.indent_width)
		n := w.len
		new_len := n + 3 + spaces
		if new_len > w.cap {
			if !_dw_grow(w, new_len) {
				return
			}
		}
		w.data[n] = ','
		w.data[n + 1] = '\n'
		w.data[n + 2] = '\n'
		if spaces > 0 {
			_dw_fill_spaces(w.data[n + 3:], spaces)
		}
		w.len = new_len
		return
	}
	n := w.len
	tabs := int(depth)
	new_len := n + 3 + tabs
	if new_len > w.cap {
		if !_dw_grow(w, new_len) {
			return
		}
	}
	w.data[n] = ','
	w.data[n + 1] = '\n'
	w.data[n + 2] = '\n'
	if tabs > 0 {
		_dw_fill_chunked(w.data[n + 3:], &JSON_TABS_64[0], tabs)
	}
	w.len = new_len
}

@(private = "file", cold)
_dw_prefix_tabs :: #force_no_inline proc "contextless" (
	w: ^Direct_Writer,
	b0, b1: u8,
	prefix_len: int,
	tabs: int,
) #no_bounds_check {
	n := w.len
	new_len := n + prefix_len + tabs
	if new_len > w.cap {
		if !_dw_grow(w, new_len) {
			return
		}
	}
	w.data[n] = b0
	if prefix_len == 2 {
		w.data[n + 1] = b1
	}
	if tabs > 0 {
		_dw_fill_chunked(w.data[n + prefix_len:], &JSON_TABS_64[0], tabs)
	}
	w.len = new_len
}

// =============================================================================
// Internal Formatter State & Value Emission
// =============================================================================

@(private = "file")
Formatter :: struct {
	src:         string,
	comments:    []json.Comment,
	comment_idx: int,
	b:           ir.Doc_Builder,
	is_jsonc:    bool,
}

@(private = "file")
_emit_value :: proc(f: ^Formatter, v: ^json.Value) {
	if f.b.oom_hit {
		return
	}
	switch v.kind {
	case .Null, .Bool, .Int, .Float, .String:
		ir.doc_text(&f.b, _slice(f.src, v.span))
	case .Array:
		_emit_array(f, v)
	case .Object:
		_emit_object(f, v)
	}
}

@(private = "file")
_emit_array :: proc(f: ^Formatter, v: ^json.Value) {
	elems, _ := json.value_array(v)
	count := len(elems)
	if count == 0 {
		_emit_empty_container(f, "[", "]", "[]", v.span)
		return
	}

	close_pos := v.span.end - 1 if v.span.end > v.span.start else v.span.end
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "[")

	had_open_comment := false
	open_comment_end := v.span.start + 1
	if f.is_jsonc && f.comment_idx < len(f.comments) {
		had_open_comment, open_comment_end = _emit_open_delim_trailing_comments(
			f,
			v.span.start + 1,
			elems[0].span.start,
		)
	}

	ind := ir.doc_indent_begin(&f.b)
	if had_open_comment {
		next_target := _next_target_start(f, elems[0].span.start)
		if ir.has_blank_line_between(f.src, open_comment_end, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	} else {
		ir.doc_softline(&f.b)
	}

	for i in 0 ..< count {
		elem := &elems[i]
		ignore_elem := false
		if f.is_jsonc && f.comment_idx < len(f.comments) {
			ignore_elem = _emit_item_leading_comments(f, elem.span.start)
		}

		if ignore_elem {
			_emit_ignored_span(f, elem.span)
		} else {
			_emit_value(f, elem)
		}

		if i + 1 < count {
			_emit_between_items(f, elem.span.end, elems[i + 1].span.start)
		} else if f.is_jsonc && f.comment_idx < len(f.comments) {
			_emit_after_last_item(f, elem.span.end, close_pos)
		}
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_softline(&f.b)
	ir.doc_text(&f.b, "]")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_object :: proc(f: ^Formatter, v: ^json.Value) {
	obj, ok := json.value_object(v)
	if !ok || obj == nil || len(obj.members) == 0 {
		_emit_empty_container(f, "{", "}", "{}", v.span)
		return
	}

	members := obj.members
	count := len(members)
	close_pos := v.span.end - 1 if v.span.end > v.span.start else v.span.end

	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "{")

	had_open_comment := false
	open_comment_end := v.span.start + 1
	if f.is_jsonc && f.comment_idx < len(f.comments) {
		had_open_comment, open_comment_end = _emit_open_delim_trailing_comments(
			f,
			v.span.start + 1,
			members[0].key_span.start,
		)
	}

	ind := ir.doc_indent_begin(&f.b)
	if had_open_comment {
		next_target := _next_target_start(f, members[0].key_span.start)
		if ir.has_blank_line_between(f.src, open_comment_end, next_target) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	} else {
		ir.doc_line(&f.b)
	}

	for i in 0 ..< count {
		m := &members[i]
		ignore_member := false
		if f.is_jsonc && f.comment_idx < len(f.comments) {
			ignore_member = _emit_item_leading_comments(f, m.key_span.start)
		}

		if ignore_member {
			_emit_ignored_span(f, m.span)
		} else {
			_emit_member(f, m)
		}

		if i + 1 < count {
			_emit_between_items(f, m.span.end, members[i + 1].key_span.start)
		} else if f.is_jsonc && f.comment_idx < len(f.comments) {
			_emit_after_last_item(f, m.span.end, close_pos)
		}
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_line(&f.b)
	ir.doc_text(&f.b, "}")
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_member :: proc(f: ^Formatter, m: ^json.Member) {
	ir.doc_text(&f.b, _slice(f.src, m.key_span))

	val_start := m.value.span.start
	if !f.is_jsonc || f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > val_start {
		ir.doc_text(&f.b, ": ")
		_emit_value(f, &m.value)
		return
	}

	// Slow path: JSONC comments appear between key and value.
	colon_pos := _find_byte_outside_comments(
		f.src,
		f.comments[f.comment_idx:],
		m.key_span.end,
		val_start,
		':',
	)

	prev_end := m.key_span.end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > colon_pos {
			break
		}
		if c.kind != .Block ||
		   _is_multiline_comment(f.src, c) ||
		   _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		f.comment_idx += 1
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		prev_end = c.span.end
	}

	ir.doc_text(&f.b, ":")

	if f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > val_start {
		ir.doc_space(&f.b)
		_emit_value(f, &m.value)
		return
	}

	// Advance anchor past ':' only when the next comment lies after ':'.
	if f.comments[f.comment_idx].span.start > colon_pos {
		prev_end = colon_pos + 1
	}

	// Check whether all remaining comments before value are single-line block comments on one line.
	all_inline := !_has_newline_between(f.src, prev_end, val_start)
	if all_inline {
		for k := f.comment_idx; k < len(f.comments); k += 1 {
			c := f.comments[k]
			if c.span.end > val_start {
				break
			}
			if c.kind != .Block || _is_multiline_comment(f.src, c) {
				all_inline = false
				break
			}
		}
	}

	ignore_val := false
	if all_inline {
		for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= val_start {
			c := f.comments[f.comment_idx]
			f.comment_idx += 1
			ir.doc_space(&f.b)
			_emit_comment(f, c)
			if ir.has_ignore_directive(_slice(f.src, c.span)) {
				ignore_val = true
			}
		}
		ir.doc_space(&f.b)
		if ignore_val {
			_emit_ignored_span(f, m.value.span)
		} else {
			_emit_value(f, &m.value)
		}
		return
	}

	// Multi-line or line-comment path between ':' and value.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > val_start {
			break
		}
		if _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		f.comment_idx += 1
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		if ir.has_ignore_directive(_slice(f.src, c.span)) {
			ignore_val = true
		}
		prev_end = c.span.end
		if c.kind == .Line || _is_multiline_comment(f.src, c) {
			break
		}
	}

	ind := ir.doc_indent_begin(&f.b)
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= val_start {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		_emit_comment(f, c)
		if ir.has_ignore_directive(_slice(f.src, c.span)) {
			ignore_val = true
		}
		prev_end = c.span.end
	}

	if ir.has_blank_line_between(f.src, prev_end, val_start) {
		ir.doc_empty_line(&f.b)
	} else {
		ir.doc_hardline(&f.b)
	}

	if ignore_val {
		_emit_ignored_span(f, m.value.span)
	} else {
		_emit_value(f, &m.value)
	}
	ir.doc_indent_end(&f.b, ind)
}

@(private = "file")
_emit_empty_container :: proc(
	f: ^Formatter,
	open_tok: string,
	close_tok: string,
	empty_pair: string,
	span: sp.Span,
) {
	if !f.is_jsonc || f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > span.end {
		ir.doc_text(&f.b, empty_pair)
		return
	}

	ir.doc_text(&f.b, open_tok)
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	first := true
	prev_end := span.start + 1
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= span.end {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_emit_comment(f, c)
		prev_end = c.span.end
		first = false
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
	ir.doc_text(&f.b, close_tok)
}

// =============================================================================
// Comment & Gap Emission Helpers
// =============================================================================

@(private = "file", require_results)
_emit_root_leading_comments :: proc(f: ^Formatter, root_start: u32) -> (ignore_root: bool) {
	first := true
	prev_end: u32 = 0
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= root_start {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
		}
		_emit_comment(f, c)
		if ir.has_ignore_directive(_slice(f.src, c.span)) {
			ignore_root = true
		}
		prev_end = c.span.end
		first = false
	}

	if !first {
		if ir.has_blank_line_between(f.src, prev_end, root_start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
	}
	return ignore_root
}

@(private = "file")
_emit_eof_comments :: proc(f: ^Formatter, root_end: u32) {
	prev_end := root_end
	same_line_allowed := true
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if same_line_allowed && !_has_newline_between(f.src, prev_end, c.span.start) {
			ir.doc_space(&f.b)
			_emit_comment(f, c)
			if c.kind == .Line || _is_multiline_comment(f.src, c) {
				same_line_allowed = false
			}
		} else {
			same_line_allowed = false
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
			_emit_comment(f, c)
		}
		prev_end = c.span.end
	}
}

@(private = "file", require_results)
_emit_open_delim_trailing_comments :: proc(
	f: ^Formatter,
	open_end: u32,
	first_item_start: u32,
) -> (
	had_comment: bool,
	last_end: u32,
) {
	prev_end := open_end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > first_item_start {
			break
		}
		if _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		raw := _slice(f.src, c.span)
		if ir.has_ignore_directive(raw) {
			break
		}
		if c.kind != .Line && !_has_newline_between(f.src, c.span.end, first_item_start) {
			break
		}
		f.comment_idx += 1
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			_emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
			ir.doc_expand_parent(&f.b)
			return true, c.span.end
		}
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		ir.doc_expand_parent(&f.b)
		prev_end = c.span.end
		had_comment = true
	}
	return had_comment, prev_end
}

@(private = "file", require_results)
_emit_item_leading_comments :: proc(f: ^Formatter, item_start: u32) -> (ignore_item: bool) {
	first := true
	prev_end: u32 = 0
	prev_was_line := false
	prev_was_multiline := false

	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= item_start {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1
		if !first {
			if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
				ir.doc_empty_line(&f.b)
			} else if prev_was_line || prev_was_multiline || _has_newline_between(f.src, prev_end, c.span.start) {
				ir.doc_hardline(&f.b)
			} else {
				ir.doc_space(&f.b)
			}
		}
		_emit_comment(f, c)
		if ir.has_ignore_directive(_slice(f.src, c.span)) {
			ignore_item = true
		}
		prev_end = c.span.end
		prev_was_line = (c.kind == .Line)
		prev_was_multiline = _is_multiline_comment(f.src, c)
		first = false
	}

	if !first {
		if ir.has_blank_line_between(f.src, prev_end, item_start) {
			ir.doc_empty_line(&f.b)
		} else if prev_was_line || prev_was_multiline || _has_newline_between(f.src, prev_end, item_start) {
			ir.doc_hardline(&f.b)
		} else {
			ir.doc_space(&f.b)
		}
	}
	return ignore_item
}

@(private = "file")
_emit_between_items :: proc(f: ^Formatter, cur_end: u32, next_start: u32) {
	if !f.is_jsonc || f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > next_start {
		ir.doc_text(&f.b, ",")
		if ir.has_blank_line_between(f.src, cur_end, next_start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_line(&f.b)
		}
		return
	}

	comma_pos := _find_byte_outside_comments(
		f.src,
		f.comments[f.comment_idx:],
		cur_end,
		next_start,
		',',
	)

	// 1. Pre-comma inline single-line block comments on the same line as current item.
	prev_end := cur_end
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > comma_pos {
			break
		}
		if c.kind != .Block ||
		   _is_multiline_comment(f.src, c) ||
		   _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		if ir.has_ignore_directive(_slice(f.src, c.span)) {
			break
		}
		f.comment_idx += 1
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		prev_end = c.span.end
	}

	// 2. Emit separating comma.
	ir.doc_text(&f.b, ",")

	// 3. Same-line trailing comments attached to the current item.
	had_trailing := false
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > next_start {
			break
		}
		if _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		raw := _slice(f.src, c.span)
		if ir.has_ignore_directive(raw) {
			break
		}
		if c.kind != .Line && !_has_newline_between(f.src, c.span.end, next_start) {
			break
		}
		f.comment_idx += 1
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			_emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
			prev_end = c.span.end
			had_trailing = true
			break
		}
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		prev_end = c.span.end
		had_trailing = true
	}

	// 4. Separator before next item (or before next item's leading comments).
	has_next_leading := f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= next_start
	next_target := f.comments[f.comment_idx].span.start if has_next_leading else next_start

	if ir.has_blank_line_between(f.src, prev_end, next_target) {
		ir.doc_empty_line(&f.b)
	} else if had_trailing {
		ir.doc_hardline(&f.b)
	} else if has_next_leading &&
		(_has_newline_between(f.src, prev_end, next_target) ||
			f.comments[f.comment_idx].kind == .Line ||
			_is_multiline_comment(f.src, f.comments[f.comment_idx])) {
		ir.doc_hardline(&f.b)
	} else {
		ir.doc_line(&f.b)
	}
}

@(private = "file")
_emit_after_last_item :: proc(f: ^Formatter, last_end: u32, close_pos: u32) {
	prev_end := last_end

	// 1. Same-line trailing comments on the final item.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > close_pos {
			break
		}
		if _has_newline_between(f.src, prev_end, c.span.start) {
			break
		}
		f.comment_idx += 1
		if c.kind == .Line {
			ls := ir.doc_line_suffix_begin(&f.b)
			ir.doc_space(&f.b)
			_emit_comment(f, c)
			ir.doc_line_suffix_end(&f.b, ls)
			ir.doc_expand_parent(&f.b)
			prev_end = c.span.end
			break
		}
		ir.doc_space(&f.b)
		_emit_comment(f, c)
		if _is_multiline_comment(f.src, c) || _has_newline_between(f.src, c.span.end, close_pos) {
			ir.doc_expand_parent(&f.b)
		}
		prev_end = c.span.end
	}

	// 2. Remaining own-line comments inside the container before closing delimiter.
	for f.comment_idx < len(f.comments) {
		c := f.comments[f.comment_idx]
		if c.span.end > close_pos {
			break
		}
		f.comment_idx += 1
		if ir.has_blank_line_between(f.src, prev_end, c.span.start) {
			ir.doc_empty_line(&f.b)
		} else {
			ir.doc_hardline(&f.b)
		}
		_emit_comment(f, c)
		prev_end = c.span.end
	}
}

@(private = "file")
_emit_ignored_span :: proc(f: ^Formatter, span: sp.Span) {
	_emit_verbatim_normalized(f, _slice(f.src, span))
	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= span.end {
		f.comment_idx += 1
		ir.doc_comment_marker(&f.b)
	}
}

@(private = "file")
_emit_comment :: proc(f: ^Formatter, c: json.Comment) {
	ir.doc_comment_marker(&f.b)
	raw := _slice(f.src, c.span)
	if c.kind == .Line {
		ir.doc_text(&f.b, ir.trim_trailing_ws_line(raw))
		return
	}
	if _is_multiline_comment(f.src, c) {
		_emit_verbatim_normalized(f, raw)
		return
	}
	ir.doc_text(&f.b, raw)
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

	// Slow path: normalize CRLF / bare CR to LF inside scratch arena.
	buf, err := arena.alloc_slice(f.b.a, u8, len(s))
	if err != nil {
		f.b.oom_hit = true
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
// Low-Level Utility Helpers
// =============================================================================

@(private = "file", require_results)
_slice :: #force_inline proc "contextless" (src: string, span: sp.Span) -> string #no_bounds_check {
	n := u32(len(src))
	lo := min(span.start, n)
	hi := min(span.end, n)
	if lo >= hi {
		return ""
	}
	return src[lo:hi]
}

@(private = "file", require_results)
_has_newline_between :: #force_inline proc "contextless" (src: string, start_off, end_off: u32) -> bool {
	return ir.count_newlines_between(src, start_off, end_off) > 0
}

@(private = "file", require_results)
_is_multiline_comment :: #force_inline proc "contextless" (src: string, c: json.Comment) -> bool {
	if c.kind == .Line {
		return false
	}
	return ir.count_newlines_between(src, c.span.start, c.span.end) > 0
}

@(private = "file", require_results)
_has_cr :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_next_target_start :: #force_inline proc "contextless" (f: ^Formatter, fallback_start: u32) -> u32 {
	if f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= fallback_start {
		return f.comments[f.comment_idx].span.start
	}
	return fallback_start
}

// Finds the first occurrence of `target` byte in `src[start_off:end_off]` outside any comment in `comments`.
@(private = "file", require_results)
_find_byte_outside_comments :: proc "contextless" (
	src: string,
	comments: []json.Comment,
	start_off: u32,
	end_off: u32,
	target: u8,
) -> u32 #no_bounds_check {
	n := u32(len(src))
	pos := min(start_off, n)
	limit := min(end_off, n)
	bytes := transmute([]u8)src
	ci := 0

	for pos < limit {
		for ci < len(comments) && comments[ci].span.end <= pos {
			ci += 1
		}
		if ci < len(comments) && comments[ci].span.start <= pos {
			pos = min(comments[ci].span.end, limit)
			continue
		}
		if bytes[pos] == target {
			return pos
		}
		pos += 1
	}
	return limit
}

@(private = "file")
_emit_fmt_error :: proc(
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	span: sp.Span,
	code: diag.Diag_Code,
	tag: string,
	hint: string,
) {
	if diags == nil {
		return
	}
	diag.bag_push(diags, diag.Diagnostic{
		span      = span,
		source_id = source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}
