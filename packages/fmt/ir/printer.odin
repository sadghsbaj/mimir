#+vet explicit-allocators
package fmt_ir

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "mimir:arena"

@(private = "file")
PRINT_STACK_INLINE :: 256
@(private = "file")
SUFFIX_QUEUE_INLINE :: 16
@(private = "file")
GROUP_MODES_INLINE :: 128
@(private = "file")
OUT_BUF_INLINE :: 512

@(private = "file")
GROUP_MODE_UNSET :: u8(0)
@(private = "file")
GROUP_MODE_FLAT :: u8(1)
@(private = "file")
GROUP_MODE_BREAK :: u8(2)

@(private = "file", rodata)
SPACES_64 := [64]u8{
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
	' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
}

@(private = "file", rodata)
TABS_64 := [64]u8{
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
	'\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t', '\t',
}

@(private = "file")
Print_Mode :: enum u8 {
	Flat  = 0,
	Break = 1,
}

@(private = "file")
Print_Frame_Kind :: enum u8 {
	Normal      = 0,
	Fill_Cursor = 1,
}

@(private = "file")
Indent_State :: struct {
	levels:       u16,
	align_spaces: u16,
}

@(private = "file")
Print_Frame :: struct {
	start:  u32,
	end:    u32,
	indent: Indent_State,
	mode:   Print_Mode,
	kind:   Print_Frame_Kind,
	_pad:   [2]u8,
}

#assert(size_of(Print_Frame) == 16 && align_of(Print_Frame) == 4)

@(private = "file")
Frame_Stack :: struct {
	data:       [^]Print_Frame,
	len:        int,
	cap:        int,
	heap_slice: []Print_Frame,
	alloc:      mem.Allocator,
}

@(private = "file")
Out_Buf :: struct {
	data:       [^]u8,
	len:        int,
	cap:        int,
	heap_slice: []u8,
	alloc:      mem.Allocator,
}

// Prints the Doc-IR in `b` iteratively using Wadler-Lindig layout.
// Writes the final formatted string into `out_arena` (or `alloc` if `out_arena == nil`).
// When `scratch_arena` is provided and distinct from the output target, temporary buffers
// (stacks and `Out_Buf`) allocate from `scratch_arena` inside a `temp_begin`/`temp_end` scope.
// Returns `("", false)` cleanly without panicking on OOM or invalid inputs.
@(require_results)
doc_print :: proc(
	b: ^Doc_Builder,
	opts: Format_Options,
	out_arena: ^arena.Arena,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
) -> (
	output: string,
	ok: bool,
) {
	if b == nil || b.oom_hit {
		return "", false
	}
	if out_arena == nil && alloc.procedure == nil {
		return "", false
	}

	use_temp_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(out_arena != nil || alloc.data != rawptr(scratch_arena))
	tmp: arena.Temp
	scratch_alloc := alloc
	if use_temp_scratch {
		tmp = arena.temp_begin(scratch_arena)
		scratch_alloc = arena.allocator(scratch_arena)
	} else if scratch_alloc.procedure == nil {
		scratch_alloc = arena.allocator(out_arena)
	}
	defer if use_temp_scratch {
		arena.temp_end(tmp)
	}

	cmds := doc_builder_commands(b)
	if len(cmds) == 0 {
		return "", true
	}

	line_width := i32(opts.line_width if opts.line_width > 0 else DEFAULT_LINE_WIDTH)
	indent_width := u32(opts.indent_width if opts.indent_width > 0 else DEFAULT_INDENT_WIDTH)
	indent_style := opts.indent_style

	// Stack-backed work/lookahead/suffix buffers with zero upfront memset (slots are written before read).
	stack_inline: [PRINT_STACK_INLINE]Print_Frame = ---
	stack := Frame_Stack{
		data  = &stack_inline[0],
		len   = 0,
		cap   = PRINT_STACK_INLINE,
		alloc = scratch_alloc,
	}
	defer if !use_temp_scratch && len(stack.heap_slice) > 0 {
		delete(stack.heap_slice, stack.alloc)
	}

	fit_inline: [PRINT_STACK_INLINE]Print_Frame = ---
	fit_stack := Frame_Stack{
		data  = &fit_inline[0],
		len   = 0,
		cap   = PRINT_STACK_INLINE,
		alloc = scratch_alloc,
	}
	defer if !use_temp_scratch && len(fit_stack.heap_slice) > 0 {
		delete(fit_stack.heap_slice, fit_stack.alloc)
	}

	suffix_inline: [SUFFIX_QUEUE_INLINE]Print_Frame = ---
	suffixes := Frame_Stack{
		data  = &suffix_inline[0],
		len   = 0,
		cap   = SUFFIX_QUEUE_INLINE,
		alloc = scratch_alloc,
	}
	defer if !use_temp_scratch && len(suffixes.heap_slice) > 0 {
		delete(suffixes.heap_slice, suffixes.alloc)
	}

	// Dense O(1) group-id -> mode lookup table, allocated ONLY when explicit group_id references exist.
	group_modes_inline: [GROUP_MODES_INLINE]u8 = ---
	group_modes_heap: []u8
	defer if !use_temp_scratch && len(group_modes_heap) > 0 {
		delete(group_modes_heap, scratch_alloc)
	}
	group_modes: []u8
	if b.has_group_id_ref {
		needed_groups := int(b.next_group_id) + 1
		if needed_groups <= GROUP_MODES_INLINE {
			mem.zero(&group_modes_inline[0], needed_groups)
			group_modes = group_modes_inline[:needed_groups]
		} else {
			alloc_err: mem.Allocator_Error
			group_modes_heap, alloc_err = make([]u8, needed_groups, scratch_alloc)
			if alloc_err != .None {
				return "", false
			}
			group_modes = group_modes_heap
		}
	}

	// Pre-size output buffer from accumulated text bytes so typical inputs incur zero reallocations.
	out_inline: [OUT_BUF_INLINE]u8 = ---
	out := Out_Buf{
		data  = &out_inline[0],
		len   = 0,
		cap   = OUT_BUF_INLINE,
		alloc = scratch_alloc,
	}
	defer if !use_temp_scratch && len(out.heap_slice) > 0 {
		delete(out.heap_slice, out.alloc)
	}

	est_u64 := b.text_bytes + (b.text_bytes >> 1) + u64(len(cmds)) + 64
	if est_u64 > OUT_BUF_INLINE && est_u64 <= u64(max(int) / 2) {
		pre_buf, pre_err := non_zero_make([]u8, int(est_u64), scratch_alloc)
		if pre_err == .None {
			out.heap_slice = pre_buf
			out.data = raw_data(pre_buf)
			out.cap = len(pre_buf)
		}
		// On pre-allocation failure (e.g. tight arena), fall back cleanly to inline + exact growth.
	}

	if !_doc_print_loop(
		cmds,
		line_width,
		indent_width,
		indent_style,
		group_modes,
		&stack,
		&fit_stack,
		&suffixes,
		&out,
	) {
		return "", false
	}

	if out.len == 0 {
		return "", true
	}

	final_bytes := out.data[:out.len]
	if out_arena != nil {
		res, err := arena.alloc_string(out_arena, string(final_bytes))
		if err != nil {
			return "", false
		}
		return res, true
	}

	dst, err := non_zero_make([]u8, len(final_bytes), alloc)
	if err != .None {
		return "", false
	}
	mem.copy_non_overlapping(raw_data(dst), raw_data(final_bytes), len(final_bytes))
	return string(dst), true
}

// =============================================================================
// Hot Contextless Print Loop
// =============================================================================

@(private = "file", require_results)
_doc_print_loop :: proc "contextless" (
	cmds: []Doc_Cmd,
	line_width: i32,
	indent_width: u32,
	indent_style: Indent_Style,
	group_modes: []u8,
	stack: ^Frame_Stack,
	fit_stack: ^Frame_Stack,
	suffixes: ^Frame_Stack,
	out: ^Out_Buf,
) -> bool #no_bounds_check {
	cmd_len := u32(len(cmds))
	cur_start: u32 = 0
	cur_end: u32 = cmd_len
	cur_mode: Print_Mode = .Break
	cur_indent: Indent_State = {}

	col: i32 = 0
	pending_indent: Indent_State = {}
	has_pending_indent := false
	protected_len := 0

	for {
		if cur_start >= cur_end {
			if stack.len == 0 {
				if suffixes.len == 0 {
					break
				}
				if !_flush_suffixes_to_stack(stack, suffixes) {
					return false
				}
			}
			stack.len -= 1
			next_f := stack.data[stack.len]
			if intrinsics.unlikely(next_f.kind == .Fill_Cursor) {
				stack.len += 1
				if !_step_fill_cursor(
					cmds,
					stack,
					fit_stack,
					stack.len - 1,
					line_width,
					col,
					group_modes,
					suffixes.len > 0,
				) {
					return false
				}
				continue
			}
			cur_start = next_f.start
			cur_end = next_f.end
			cur_mode = next_f.mode
			cur_indent = next_f.indent
			continue
		}

		idx := cur_start
		cmd := cmds[idx]
		cur_start = idx + 1

		switch cmd.kind {
		case .Text:
			if intrinsics.unlikely(len(cmd.text) == 0) {
				continue
			}
			if has_pending_indent {
				if !_emit_indent(out, pending_indent, indent_width, indent_style) {
					return false
				}
				has_pending_indent = false
			}
			if !_out_append_string(out, cmd.text) {
				return false
			}
			col += i32(cmd.aux_a)

		case .Space:
			if has_pending_indent {
				if !_emit_indent(out, pending_indent, indent_width, indent_style) {
					return false
				}
				has_pending_indent = false
			}
			if !_out_append_byte(out, ' ') {
				return false
			}
			col += 1

		case .Line:
			if cur_mode == .Flat {
				if has_pending_indent {
					if !_emit_indent(out, pending_indent, indent_width, indent_style) {
						return false
					}
					has_pending_indent = false
				}
				if !_out_append_byte(out, ' ') {
					return false
				}
				col += 1
			} else {
				if intrinsics.unlikely(suffixes.len > 0) {
					if !_stack_push(stack, Print_Frame{
						start  = idx,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
					if !_flush_suffixes_to_stack(stack, suffixes) {
						return false
					}
					cur_start = cur_end
					continue
				}
				_out_trim_trailing_line_ws(out, protected_len)
				if !_out_append_byte(out, '\n') {
					return false
				}
				pending_indent = cur_indent
				has_pending_indent = true
				col = _indent_display_width(cur_indent, indent_width)
			}

		case .Softline:
			if cur_mode == .Break {
				if intrinsics.unlikely(suffixes.len > 0) {
					if !_stack_push(stack, Print_Frame{
						start  = idx,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
					if !_flush_suffixes_to_stack(stack, suffixes) {
						return false
					}
					cur_start = cur_end
					continue
				}
				_out_trim_trailing_line_ws(out, protected_len)
				if !_out_append_byte(out, '\n') {
					return false
				}
				pending_indent = cur_indent
				has_pending_indent = true
				col = _indent_display_width(cur_indent, indent_width)
			}

		case .Hardline:
			if intrinsics.unlikely(suffixes.len > 0) {
				if !_stack_push(stack, Print_Frame{
					start  = idx,
					end    = cur_end,
					indent = cur_indent,
					mode   = cur_mode,
					kind   = .Normal,
				}) {
					return false
				}
				if !_flush_suffixes_to_stack(stack, suffixes) {
					return false
				}
				cur_start = cur_end
				continue
			}
			_out_trim_trailing_line_ws(out, protected_len)
			if !_out_append_byte(out, '\n') {
				return false
			}
			pending_indent = cur_indent
			has_pending_indent = true
			col = _indent_display_width(cur_indent, indent_width)

		case .Group_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			after_group := min(end_idx + 1, cur_end)
			group_id := cmd.aux_b

			group_mode: Print_Mode
			pushed_parent := false
			if (cmd.flags & DOC_FLAG_EXPANDED) != 0 {
				group_mode = .Break
			} else if cur_mode == .Flat {
				group_mode = .Flat
			} else {
				if after_group < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after_group,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
					pushed_parent = true
				}
				fits_ok, no_oom := _fits_single(
					cmds,
					idx + 1,
					end_idx,
					stack,
					stack.len,
					line_width - col,
					group_modes,
					suffixes.len > 0,
					fit_stack,
				)
				if !no_oom {
					return false
				}
				group_mode = .Flat if fits_ok else .Break
			}

			if len(group_modes) > 0 && group_id != 0 && int(group_id) < len(group_modes) {
				group_modes[group_id] = GROUP_MODE_FLAT if group_mode == .Flat else GROUP_MODE_BREAK
			}
			if idx + 1 < end_idx {
				if !pushed_parent && after_group < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after_group,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				cur_start = idx + 1
				cur_end = end_idx
				cur_mode = group_mode
			} else if pushed_parent {
				cur_start = cur_end
			} else {
				cur_start = after_group
			}

		case .Indent_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			after := min(end_idx + 1, cur_end)
			if idx + 1 < end_idx {
				if after < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				cur_indent.levels = u16(min(u32(cur_indent.levels) + cmd.aux_b, u32(max(u16))))
				cur_start = idx + 1
				cur_end = end_idx
			} else {
				cur_start = after
			}

		case .If_Break_Start:
			mid := min(cmd.aux_a, cmd_len)
			has_else := mid < cmd_len && cmds[mid].kind == .If_Break_Else
			end_idx := min(cmds[mid].aux_a, cmd_len) if has_else else mid
			after := min(end_idx + 1, cur_end)

			group_id := cmd.aux_b
			is_broken: bool
			if group_id == 0 {
				is_broken = (cur_mode == .Break)
			} else {
				is_broken = int(group_id) < len(group_modes) && group_modes[group_id] == GROUP_MODE_BREAK
			}

			child_start: u32 = 0
			child_end: u32 = 0
			if is_broken {
				child_start = idx + 1
				child_end = mid
			} else if has_else {
				child_start = mid + 1
				child_end = end_idx
			}

			if child_start < child_end {
				if after < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				cur_start = child_start
				cur_end = child_end
			} else {
				cur_start = after
			}

		case .Empty_Line:
			if intrinsics.unlikely(suffixes.len > 0) {
				if !_stack_push(stack, Print_Frame{
					start  = idx,
					end    = cur_end,
					indent = cur_indent,
					mode   = cur_mode,
					kind   = .Normal,
				}) {
					return false
				}
				if !_flush_suffixes_to_stack(stack, suffixes) {
					return false
				}
				cur_start = cur_end
				continue
			}
			_out_trim_trailing_line_ws(out, protected_len)
			if !_out_append_2bytes(out, '\n', '\n') {
				return false
			}
			pending_indent = cur_indent
			has_pending_indent = true
			col = _indent_display_width(cur_indent, indent_width)

		case .Verbatim:
			if len(cmd.text) == 0 {
				continue
			}
			if has_pending_indent {
				if cmd.text[0] != '\n' && cmd.text[0] != '\r' {
					if !_emit_indent(out, pending_indent, indent_width, indent_style) {
						return false
					}
				}
				has_pending_indent = false
			}
			if !_out_append_string(out, cmd.text) {
				return false
			}
			protected_len = out.len
			if (cmd.flags & DOC_FLAG_MULTILINE) == 0 {
				col += i32(cmd.aux_a)
			} else {
				col = i32(_tail_width_after_last_newline(cmd.text))
			}

		case .Literal_Line:
			if intrinsics.unlikely(suffixes.len > 0) {
				if !_stack_push(stack, Print_Frame{
					start  = idx,
					end    = cur_end,
					indent = cur_indent,
					mode   = cur_mode,
					kind   = .Normal,
				}) {
					return false
				}
				if !_flush_suffixes_to_stack(stack, suffixes) {
					return false
				}
				cur_start = cur_end
				continue
			}
			_out_trim_trailing_line_ws(out, protected_len)
			if !_out_append_byte(out, '\n') {
				return false
			}
			pending_indent = {}
			has_pending_indent = false
			col = 0

		case .Dedent_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			after := min(end_idx + 1, cur_end)
			if idx + 1 < end_idx {
				if after < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				if u32(cur_indent.levels) >= cmd.aux_b {
					cur_indent.levels -= u16(cmd.aux_b)
				} else {
					cur_indent.levels = 0
				}
				cur_start = idx + 1
				cur_end = end_idx
			} else {
				cur_start = after
			}

		case .Align_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			after := min(end_idx + 1, cur_end)
			if idx + 1 < end_idx {
				if after < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				cur_indent.align_spaces = u16(min(u32(cur_indent.align_spaces) + cmd.aux_b, u32(max(u16))))
				cur_start = idx + 1
				cur_end = end_idx
			} else {
				cur_start = after
			}

		case .Fill_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			after := min(end_idx + 1, cur_end)
			if idx + 1 < end_idx {
				if after < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = after,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				if cur_mode == .Flat {
					cur_start = idx + 1
					cur_end = end_idx
				} else {
					if !_stack_push(stack, Print_Frame{
						start  = idx + 1,
						end    = end_idx,
						indent = cur_indent,
						mode   = .Break,
						kind   = .Fill_Cursor,
					}) {
						return false
					}
					cur_start = cur_end
				}
			} else {
				cur_start = after
			}

		case .Line_Suffix_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			cur_start = min(end_idx + 1, cur_end)
			if idx + 1 < end_idx {
				if !_stack_push(suffixes, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = cur_indent,
					mode   = cur_mode,
					kind   = .Normal,
				}) {
					return false
				}
			}

		case .Line_Suffix_Boundary:
			if suffixes.len > 0 {
				if cur_start < cur_end {
					if !_stack_push(stack, Print_Frame{
						start  = cur_start,
						end    = cur_end,
						indent = cur_indent,
						mode   = cur_mode,
						kind   = .Normal,
					}) {
						return false
					}
				}
				if !_flush_suffixes_to_stack(stack, suffixes) {
					return false
				}
				cur_start = cur_end
			}

		case .Group_End,
			.Indent_End,
			.Dedent_End,
			.Align_End,
			.If_Break_Else,
			.If_Break_End,
			.Fill_End,
			.Fill_Item_Start,
			.Fill_Item_End,
			.Line_Suffix_End,
			.Expand_Parent,
			.Comment_Marker:
			// Structural markers handled by their matching start command or builder.
		}
	}

	// Trailing whitespace & EOF newline normalization:
	// Empty output -> ""; non-empty output -> exactly one trailing '\n'.
	_out_trim_trailing_line_ws(out, protected_len)
	return _out_normalize_eof(out, protected_len)
}

// =============================================================================
// Fill Layout Stepper (Cold — Out-of-Line to Keep Main Loop L1i-Compact)
// =============================================================================

@(private = "file", cold, require_results)
_step_fill_cursor :: #force_no_inline proc "contextless" (
	cmds: []Doc_Cmd,
	stack: ^Frame_Stack,
	fit_stack: ^Frame_Stack,
	top: int,
	line_width: i32,
	col: i32,
	group_modes: []u8,
	has_line_suffix: bool,
) -> bool #no_bounds_check {
	frame := &stack.data[top]
	pos := frame.start
	limit := frame.end
	indent := frame.indent

	c0_s, c0_e, p1, has_c0 := _next_fill_item(cmds, pos, limit)
	if !has_c0 {
		stack.len -= 1
		return true
	}

	s0_s, s0_e, p2, has_s0 := _next_fill_item(cmds, p1, limit)
	if !has_s0 {
		// Last content item in Fill: account for outer continuation after Fill.
		stack.len -= 1
		fits_ok, no_oom := _fits_single(
			cmds,
			c0_s,
			c0_e,
			stack,
			stack.len,
			line_width - col,
			group_modes,
			has_line_suffix,
			fit_stack,
		)
		if !no_oom {
			return false
		}
		if c0_s < c0_e {
			return _stack_push(stack, Print_Frame{
				start  = c0_s,
				end    = c0_e,
				indent = indent,
				mode   = .Flat if fits_ok else .Break,
				kind   = .Normal,
			})
		}
		return true
	}

	c1_s, c1_e, _, has_c1 := _next_fill_item(cmds, p2, limit)
	if !has_c1 {
		// Trailing (content, sep) pair with no following content.
		stack.len -= 1
		c0_fits, no_oom := _fits_single(
			cmds,
			c0_s,
			c0_e,
			nil,
			0,
			line_width - col,
			group_modes,
			has_line_suffix,
			fit_stack,
		)
		if !no_oom {
			return false
		}
		pair_fits := false
		if c0_fits {
			pair_cand := [2]Print_Frame{
				{start = c0_s, end = c0_e, indent = indent, mode = .Flat, kind = .Normal},
				{start = s0_s, end = s0_e, indent = indent, mode = .Flat, kind = .Normal},
			}
			pair_fits, no_oom = _fits_frames(
				cmds,
				pair_cand[:],
				stack,
				stack.len,
				line_width - col,
				group_modes,
				has_line_suffix,
				fit_stack,
			)
			if !no_oom {
				return false
			}
		}
		if s0_s < s0_e {
			if !_stack_push(stack, Print_Frame{
				start  = s0_s,
				end    = s0_e,
				indent = indent,
				mode   = .Flat if pair_fits else .Break,
				kind   = .Normal,
			}) {
				return false
			}
		}
		if c0_s < c0_e {
			if !_stack_push(stack, Print_Frame{
				start  = c0_s,
				end    = c0_e,
				indent = indent,
				mode   = .Flat if c0_fits else .Break,
				kind   = .Normal,
			}) {
				return false
			}
		}
		return true
	}

	// Standard (content_i, sep_i, content_{i+1}, ...rest) triple.
	frame.start = p2

	c0_fits, no_oom := _fits_single(
		cmds,
		c0_s,
		c0_e,
		nil,
		0,
		line_width - col,
		group_modes,
		has_line_suffix,
		fit_stack,
	)
	if !no_oom {
		return false
	}

	triple_fits := false
	if c0_fits {
		triple_cand := [3]Print_Frame{
			{start = c0_s, end = c0_e, indent = indent, mode = .Flat, kind = .Normal},
			{start = s0_s, end = s0_e, indent = indent, mode = .Flat, kind = .Normal},
			{start = c1_s, end = c1_e, indent = indent, mode = .Flat, kind = .Normal},
		}
		triple_fits, no_oom = _fits_frames(
			cmds,
			triple_cand[:],
			nil,
			0,
			line_width - col,
			group_modes,
			has_line_suffix,
			fit_stack,
		)
		if !no_oom {
			return false
		}
	}

	if s0_s < s0_e {
		if !_stack_push(stack, Print_Frame{
			start  = s0_s,
			end    = s0_e,
			indent = indent,
			mode   = .Flat if triple_fits else .Break,
			kind   = .Normal,
		}) {
			return false
		}
	}
	if c0_s < c0_e {
		if !_stack_push(stack, Print_Frame{
			start  = c0_s,
			end    = c0_e,
			indent = indent,
			mode   = .Flat if c0_fits else .Break,
			kind   = .Normal,
		}) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_next_fill_item :: proc "contextless" (
	cmds: []Doc_Cmd,
	pos: u32,
	limit: u32,
) -> (
	item_start: u32,
	item_end: u32,
	next_pos: u32,
	ok: bool,
) #no_bounds_check {
	if pos >= limit {
		return 0, 0, limit, false
	}
	cmd := cmds[pos]
	#partial switch cmd.kind {
	case .Fill_Item_Start:
		end_idx := min(cmd.aux_a, limit)
		return pos + 1, end_idx, min(end_idx + 1, limit), true
	case .Group_Start, .Indent_Start, .Dedent_Start, .Align_Start, .Fill_Start, .Line_Suffix_Start:
		end_idx := min(cmd.aux_a, limit)
		next := min(end_idx + 1, limit)
		return pos, next, next, true
	case .If_Break_Start:
		mid := min(cmd.aux_a, limit)
		end_idx := min(cmds[mid].aux_a, limit) if (mid < limit && cmds[mid].kind == .If_Break_Else) else mid
		next := min(end_idx + 1, limit)
		return pos, next, next, true
	case:
		return pos, pos + 1, pos + 1, true
	}
}

// =============================================================================
// Iterative Wadler-Lindig Lookahead (`_fits_single` / `_fits_frames`)
// =============================================================================

@(private = "file", require_results)
_fits_single :: proc "contextless" (
	cmds: []Doc_Cmd,
	cand_start: u32,
	cand_end: u32,
	outer_stack: ^Frame_Stack,
	outer_len: int,
	rem_width: i32,
	group_modes: []u8,
	has_line_suffix_init: bool,
	fit_stack: ^Frame_Stack,
) -> (
	fits: bool,
	ok: bool,
) #no_bounds_check {
	if rem_width < 0 {
		return false, true
	}
	fit_stack.len = 0
	return _fits_run(
		cmds,
		cand_start,
		cand_end,
		.Flat,
		outer_stack,
		outer_len,
		rem_width,
		group_modes,
		has_line_suffix_init,
		fit_stack,
	)
}

@(private = "file", cold, require_results)
_fits_frames :: proc "contextless" (
	cmds: []Doc_Cmd,
	first_frames: []Print_Frame,
	outer_stack: ^Frame_Stack,
	outer_len: int,
	rem_width: i32,
	group_modes: []u8,
	has_line_suffix_init: bool,
	fit_stack: ^Frame_Stack,
) -> (
	fits: bool,
	ok: bool,
) #no_bounds_check {
	if rem_width < 0 {
		return false, true
	}
	fit_stack.len = 0
	for i := len(first_frames) - 1; i >= 0; i -= 1 {
		if first_frames[i].start < first_frames[i].end {
			if !_stack_push(fit_stack, first_frames[i]) {
				return false, false
			}
		}
	}
	return _fits_run(
		cmds,
		0,
		0,
		.Flat,
		outer_stack,
		outer_len,
		rem_width,
		group_modes,
		has_line_suffix_init,
		fit_stack,
	)
}

// Register-resident linear lookahead: well-formed nested Group/Indent/Dedent/Align/Fill/If_Break
// execute inline with ZERO stack pushes/pops.
@(private = "file", require_results)
_fits_run :: #force_inline proc "contextless" (
	cmds: []Doc_Cmd,
	init_start: u32,
	init_end: u32,
	init_mode: Print_Mode,
	outer_stack: ^Frame_Stack,
	outer_len: int,
	rem_width: i32,
	group_modes: []u8,
	has_line_suffix_init: bool,
	fit_stack: ^Frame_Stack,
) -> (
	fits: bool,
	ok: bool,
) #no_bounds_check {
	cmd_len := u32(len(cmds))
	outer_idx := outer_len - 1
	rem := rem_width
	has_line_suffix := has_line_suffix_init

	f_start := init_start
	f_end := init_end
	f_mode := init_mode

	for {
		if f_start >= f_end {
			if fit_stack.len > 0 {
				fit_stack.len -= 1
				nf := fit_stack.data[fit_stack.len]
				f_start = nf.start
				f_end = nf.end
				f_mode = nf.mode
				continue
			}
			for outer_idx >= 0 {
				of := outer_stack.data[outer_idx]
				outer_idx -= 1
				if of.start < of.end {
					if of.kind == .Fill_Cursor {
						// Outer Fill breaks between its own items.
						return true, true
					}
					f_start = of.start
					f_end = of.end
					f_mode = of.mode
					break
				}
			}
			if f_start >= f_end {
				return true, true
			}
		}

		idx := f_start
		cmd := cmds[idx]
		f_start = idx + 1

		switch cmd.kind {
		case .Text:
			rem -= i32(cmd.aux_a)
			if rem < 0 {
				return false, true
			}

		case .Space:
			rem -= 1
			if rem < 0 {
				return false, true
			}

		case .Line:
			if f_mode == .Break {
				return true, true
			}
			rem -= 1
			if rem < 0 {
				return false, true
			}

		case .Softline:
			if f_mode == .Break {
				return true, true
			}

		case .Hardline, .Empty_Line, .Literal_Line:
			return f_mode != .Flat, true

		case .Group_Start:
			if (cmd.flags & DOC_FLAG_EXPANDED) != 0 && f_mode == .Flat {
				return false, true
			}
			end_idx := min(cmd.aux_a, cmd_len)
			if intrinsics.unlikely(end_idx > f_end) {
				next_parent := min(end_idx + 1, f_end)
				if next_parent < f_end {
					if !_stack_push(fit_stack, Print_Frame{
						start = next_parent,
						end   = f_end,
						mode  = f_mode,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
				if idx + 1 < end_idx {
					f_start = idx + 1
					f_end = end_idx
				} else {
					f_start = f_end
				}
			}

		case .Indent_Start, .Dedent_Start, .Align_Start, .Fill_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			if intrinsics.unlikely(end_idx > f_end) {
				next_parent := min(end_idx + 1, f_end)
				if next_parent < f_end {
					if !_stack_push(fit_stack, Print_Frame{
						start = next_parent,
						end   = f_end,
						mode  = f_mode,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
				if idx + 1 < end_idx {
					f_start = idx + 1
					f_end = end_idx
				} else {
					f_start = f_end
				}
			}

		case .If_Break_Start:
			mid := min(cmd.aux_a, cmd_len)
			has_else := mid < cmd_len && cmds[mid].kind == .If_Break_Else
			end_idx := min(cmds[mid].aux_a, cmd_len) if has_else else mid

			group_id := cmd.aux_b
			is_broken: bool
			if group_id == 0 {
				is_broken = (f_mode == .Break)
			} else {
				is_broken = int(group_id) < len(group_modes) && group_modes[group_id] == GROUP_MODE_BREAK
			}

			if intrinsics.likely(end_idx <= f_end && idx < mid) {
				if is_broken {
					if idx + 1 >= mid {
						f_start = min(end_idx + 1, f_end)
					}
					// Otherwise continue linearly into [idx+1, mid); If_Break_Else jumps to end_idx+1.
				} else if has_else && mid + 1 < end_idx {
					f_start = mid + 1
				} else {
					f_start = min(end_idx + 1, f_end)
				}
			} else {
				next_parent := min(end_idx + 1, f_end)
				if next_parent < f_end {
					if !_stack_push(fit_stack, Print_Frame{
						start = next_parent,
						end   = f_end,
						mode  = f_mode,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
				if is_broken && idx + 1 < mid {
					f_start = idx + 1
					f_end = mid
				} else if !is_broken && has_else && mid + 1 < end_idx {
					f_start = mid + 1
					f_end = end_idx
				} else {
					f_start = f_end
				}
			}

		case .If_Break_Else:
			// Reached end of a taken broken branch during linear scan: jump past flat branch.
			if cmd.aux_a > idx {
				end_idx := min(cmd.aux_a, cmd_len)
				f_start = min(end_idx + 1, f_end)
			}

		case .Verbatim:
			if (cmd.flags & DOC_FLAG_MULTILINE) != 0 {
				return false, true
			}
			rem -= i32(cmd.aux_a)
			if rem < 0 {
				return false, true
			}

		case .Expand_Parent:
			if f_mode == .Flat {
				return false, true
			}

		case .Line_Suffix_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			f_start = min(end_idx + 1, f_end)
			has_line_suffix = true

		case .Line_Suffix_Boundary:
			if has_line_suffix {
				return false, true
			}

		case .Group_End,
			.Indent_End,
			.Dedent_End,
			.Align_End,
			.If_Break_End,
			.Fill_End,
			.Fill_Item_Start,
			.Fill_Item_End,
			.Line_Suffix_End,
			.Comment_Marker:
		}
	}
}

// =============================================================================
// Stack, Suffix Queue & Output Buffer Helpers
// =============================================================================

@(private = "file", require_results)
_stack_push :: #force_inline proc "contextless" (s: ^Frame_Stack, frame: Print_Frame) -> bool #no_bounds_check {
	n := s.len
	if intrinsics.likely(n < s.cap) {
		s.data[n] = frame
		s.len = n + 1
		return true
	}
	return _stack_push_grow(s, frame)
}

@(private = "file", cold, require_results)
_stack_push_grow :: #force_no_inline proc "contextless" (s: ^Frame_Stack, frame: Print_Frame) -> bool #no_bounds_check {
	context = runtime.default_context()
	new_cap, ov := intrinsics.overflow_mul(s.cap, 2)
	if ov || new_cap <= s.len {
		return false
	}
	new_slice, err := non_zero_make([]Print_Frame, new_cap, s.alloc)
	if err != .None {
		return false
	}
	if s.len > 0 {
		mem.copy_non_overlapping(raw_data(new_slice), s.data, s.len * size_of(Print_Frame))
	}
	if len(s.heap_slice) > 0 {
		delete(s.heap_slice, s.alloc)
	}
	s.heap_slice = new_slice
	s.data = raw_data(new_slice)
	s.cap = new_cap
	s.data[s.len] = frame
	s.len += 1
	return true
}

@(private = "file", cold, require_results)
_flush_suffixes_to_stack :: #force_no_inline proc "contextless" (stack: ^Frame_Stack, q: ^Frame_Stack) -> bool #no_bounds_check {
	count := q.len
	q.len = 0
	for i := count - 1; i >= 0; i -= 1 {
		if !_stack_push(stack, q.data[i]) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_indent_display_width :: #force_inline proc "contextless" (indent: Indent_State, indent_width: u32) -> i32 {
	return i32(u32(indent.levels) * indent_width + u32(indent.align_spaces))
}

@(private = "file", require_results)
_emit_indent :: #force_inline proc "contextless" (
	out: ^Out_Buf,
	indent: Indent_State,
	indent_width: u32,
	style: Indent_Style,
) -> bool #no_bounds_check {
	if indent.levels == 0 && indent.align_spaces == 0 {
		return true
	}
	if intrinsics.likely(style == .Space) {
		spaces := int(u32(indent.levels) * indent_width + u32(indent.align_spaces))
		return _out_append_spaces(out, spaces)
	}
	return _emit_indent_tab(out, indent)
}

@(private = "file", cold, require_results)
_emit_indent_tab :: #force_no_inline proc "contextless" (out: ^Out_Buf, indent: Indent_State) -> bool #no_bounds_check {
	if indent.levels > 0 {
		if !_out_append_chunked(out, &TABS_64[0], int(indent.levels)) {
			return false
		}
	}
	if indent.align_spaces > 0 {
		if !_out_append_spaces(out, int(indent.align_spaces)) {
			return false
		}
	}
	return true
}

@(private = "file", cold, require_results)
_out_grow :: #force_no_inline proc "contextless" (out: ^Out_Buf, min_cap: int) -> bool #no_bounds_check {
	context = runtime.default_context()
	if min_cap <= 0 {
		return false
	}
	doubled, ov := intrinsics.overflow_mul(out.cap, 2)
	target_cap := min_cap if ov else max(min_cap, doubled)
	new_slice, err := non_zero_make([]u8, target_cap, out.alloc)
	if err != .None {
		if target_cap > min_cap {
			new_slice, err = non_zero_make([]u8, min_cap, out.alloc)
		}
		if err != .None {
			return false
		}
	}
	if out.len > 0 {
		mem.copy_non_overlapping(raw_data(new_slice), out.data, out.len)
	}
	if len(out.heap_slice) > 0 {
		delete(out.heap_slice, out.alloc)
	}
	out.heap_slice = new_slice
	out.data = raw_data(new_slice)
	out.cap = len(new_slice)
	return true
}

@(private = "file", require_results)
_out_append_byte :: #force_inline proc "contextless" (out: ^Out_Buf, c: u8) -> bool #no_bounds_check {
	n := out.len
	if intrinsics.unlikely(n >= out.cap) {
		if !_out_grow(out, n + 1) {
			return false
		}
	}
	out.data[n] = c
	out.len = n + 1
	return true
}

@(private = "file", require_results)
_out_append_2bytes :: #force_inline proc "contextless" (out: ^Out_Buf, a, b: u8) -> bool #no_bounds_check {
	n := out.len
	new_len := n + 2
	if intrinsics.unlikely(new_len > out.cap) {
		if !_out_grow(out, new_len) {
			return false
		}
	}
	out.data[n] = a
	out.data[n + 1] = b
	out.len = new_len
	return true
}

@(private = "file")
_copy_short :: #force_inline proc "contextless" (dst_in, src_in: [^]u8, n: int) #no_bounds_check {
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
}

@(private = "file", require_results)
_out_append_string :: #force_inline proc "contextless" (out: ^Out_Buf, s: string) -> bool #no_bounds_check {
	slen := len(s)
	if intrinsics.unlikely(slen == 0) {
		return true
	}
	n := out.len
	new_len := n + slen
	if intrinsics.unlikely(new_len > out.cap) {
		if !_out_grow(out, new_len) {
			return false
		}
	}
	dst := out.data[n:]
	src := raw_data(s)
	if slen == 1 {
		dst[0] = src[0]
	} else if slen <= 32 {
		_copy_short(dst, src, slen)
	} else {
		mem.copy_non_overlapping(dst, src, slen)
	}
	out.len = new_len
	return true
}

@(private = "file", require_results)
_out_append_spaces :: #force_inline proc "contextless" (out: ^Out_Buf, count: int) -> bool #no_bounds_check {
	if count <= 0 {
		return true
	}
	n := out.len
	new_len := n + count
	if intrinsics.unlikely(new_len > out.cap) {
		if !_out_grow(out, new_len) {
			return false
		}
	}
	if intrinsics.likely(count <= 64) {
		dst := out.data[n:]
		rem := count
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
		out.len = new_len
		return true
	}
	return _out_append_chunked_ensured(out, &SPACES_64[0], count)
}

@(private = "file", cold, require_results)
_out_append_chunked :: #force_no_inline proc "contextless" (
	out: ^Out_Buf,
	chunk64: ^u8,
	count: int,
) -> bool #no_bounds_check {
	if count <= 0 {
		return true
	}
	new_len := out.len + count
	if new_len > out.cap {
		if !_out_grow(out, new_len) {
			return false
		}
	}
	return _out_append_chunked_ensured(out, chunk64, count)
}

@(private = "file", cold, require_results)
_out_append_chunked_ensured :: #force_no_inline proc "contextless" (
	out: ^Out_Buf,
	chunk64: ^u8,
	count: int,
) -> bool #no_bounds_check {
	dst := out.data[out.len:]
	rem := count
	for rem >= 64 {
		mem.copy_non_overlapping(dst, chunk64, 64)
		dst = dst[64:]
		rem -= 64
	}
	if rem > 0 {
		mem.copy_non_overlapping(dst, chunk64, rem)
	}
	out.len += count
	return true
}

@(private = "file")
_out_trim_trailing_line_ws :: #force_inline proc "contextless" (out: ^Out_Buf, min_len: int) #no_bounds_check {
	n := out.len
	floor := min(min_len, n)
	if intrinsics.likely(n <= floor || (out.data[n - 1] != ' ' && out.data[n - 1] != '\t')) {
		return
	}
	for n > floor {
		c := out.data[n - 1]
		if c != ' ' && c != '\t' {
			break
		}
		n -= 1
	}
	out.len = n
}

@(private = "file", require_results)
_out_normalize_eof :: proc "contextless" (out: ^Out_Buf, protected_len: int) -> bool #no_bounds_check {
	// Strip trailing blank lines / whitespace at EOF so non-empty output ends with one '\n'.
	for out.len > 0 {
		c := out.data[out.len - 1]
		if c == '\n' {
			out.len -= 1
			_out_trim_trailing_line_ws(out, protected_len)
			continue
		}
		break
	}
	if out.len > 0 {
		return _out_append_byte(out, '\n')
	}
	return true
}

@(private = "file", require_results)
_tail_width_after_last_newline :: proc "contextless" (s: string) -> u32 #no_bounds_check {
	bytes := transmute([]u8)s
	i := len(bytes)
	for i > 0 {
		i -= 1
		if bytes[i] == '\n' || bytes[i] == '\r' {
			return doc_width_utf8(s[i + 1:])
		}
	}
	return doc_width_utf8(s)
}
