#+vet explicit-allocators
package fmt_ir

import "base:intrinsics"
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
Print_Stack :: struct {
	inline_buf: [PRINT_STACK_INLINE]Print_Frame,
	overflow:   [dynamic]Print_Frame,
	len:        int,
}

@(private = "file")
Suffix_Queue :: struct {
	inline_buf: [SUFFIX_QUEUE_INLINE]Print_Frame,
	overflow:   [dynamic]Print_Frame,
	len:        int,
}

@(private = "file")
Out_Buf :: struct {
	inline_buf: [OUT_BUF_INLINE]u8,
	heap_buf:   [dynamic]u8,
	len:        int,
	using_heap: bool,
	alloc:      mem.Allocator,
}

// Prints the Doc-IR in `b` iteratively using Wadler-Lindig layout.
// Writes the final formatted string into `out_arena` (or `alloc` if `out_arena == nil`).
// Returns `("", false)` cleanly without panicking on OOM or invalid inputs.
@(require_results)
doc_print :: proc(
	b: ^Doc_Builder,
	opts: Format_Options,
	out_arena: ^arena.Arena,
	alloc: mem.Allocator = context.allocator,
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
	scratch_alloc := alloc
	if scratch_alloc.procedure == nil {
		scratch_alloc = arena.allocator(out_arena)
	}

	cmds := doc_builder_commands(b)
	if len(cmds) == 0 {
		return "", true
	}

	line_width := i32(opts.line_width if opts.line_width > 0 else DEFAULT_LINE_WIDTH)
	indent_width := u32(opts.indent_width if opts.indent_width > 0 else DEFAULT_INDENT_WIDTH)
	indent_style := opts.indent_style

	// Reusable explicit work stack and lookahead scratch stack (zero recursion).
	stack: Print_Stack
	stack.overflow.allocator = scratch_alloc
	defer delete(stack.overflow)

	fit_stack: Print_Stack
	fit_stack.overflow.allocator = scratch_alloc
	defer delete(fit_stack.overflow)

	suffixes: Suffix_Queue
	suffixes.overflow.allocator = scratch_alloc
	defer delete(suffixes.overflow)

	// Dense O(1) group-id -> mode lookup table.
	group_modes_inline: [GROUP_MODES_INLINE]u8
	group_modes_heap: []u8
	defer if len(group_modes_heap) > 0 {
		delete(group_modes_heap, scratch_alloc)
	}
	group_modes: []u8
	needed_groups := int(b.next_group_id) + 1
	if needed_groups <= GROUP_MODES_INLINE {
		group_modes = group_modes_inline[:needed_groups]
	} else {
		alloc_err: mem.Allocator_Error
		group_modes_heap, alloc_err = make([]u8, needed_groups, scratch_alloc)
		if alloc_err != .None {
			return "", false
		}
		group_modes = group_modes_heap
	}

	out: Out_Buf
	out.alloc = scratch_alloc
	defer if out.using_heap {
		delete(out.heap_buf)
	}

	cmd_len := u32(len(cmds))
	if !_stack_push(&stack, Print_Frame{
		start = 0,
		end   = cmd_len,
		mode  = .Break,
		kind  = .Normal,
	}) {
		return "", false
	}

	col: i32 = 0
	pending_indent: Indent_State
	has_pending_indent := false
	protected_len := 0

	for {
		if stack.len == 0 {
			if suffixes.len == 0 {
				break
			}
			if !_flush_suffixes_to_stack(&stack, &suffixes) {
				return "", false
			}
		}

		top := stack.len - 1
		frame := _stack_get_ptr(&stack, top)
		if frame.start >= frame.end {
			stack.len -= 1
			continue
		}

		if frame.kind == .Fill_Cursor {
			if !_step_fill_cursor(
				cmds,
				&stack,
				&fit_stack,
				top,
				line_width,
				col,
				group_modes,
				suffixes.len > 0,
			) {
				return "", false
			}
			continue
		}

		idx := frame.start
		cmd := cmds[idx]
		mode := frame.mode
		indent := frame.indent
		frame.start = idx + 1

		switch cmd.kind {
		case .Text:
			if len(cmd.text) == 0 {
				continue
			}
			if has_pending_indent {
				if !_emit_indent(&out, pending_indent, indent_width, indent_style) {
					return "", false
				}
				has_pending_indent = false
			}
			if !_out_append_string(&out, cmd.text) {
				return "", false
			}
			col += i32(cmd.aux_a)

		case .Verbatim:
			if len(cmd.text) == 0 {
				continue
			}
			if has_pending_indent {
				if cmd.text[0] != '\n' && cmd.text[0] != '\r' {
					if !_emit_indent(&out, pending_indent, indent_width, indent_style) {
						return "", false
					}
				}
				has_pending_indent = false
			}
			if !_out_append_string(&out, cmd.text) {
				return "", false
			}
			protected_len = out.len
			if (cmd.flags & DOC_FLAG_MULTILINE) == 0 {
				col += i32(cmd.aux_a)
			} else {
				col = i32(_tail_width_after_last_newline(cmd.text))
			}

		case .Space:
			if has_pending_indent {
				if !_emit_indent(&out, pending_indent, indent_width, indent_style) {
					return "", false
				}
				has_pending_indent = false
			}
			if !_out_append_byte(&out, ' ') {
				return "", false
			}
			col += 1

		case .Line:
			if mode == .Flat {
				if has_pending_indent {
					if !_emit_indent(&out, pending_indent, indent_width, indent_style) {
						return "", false
					}
					has_pending_indent = false
				}
				if !_out_append_byte(&out, ' ') {
					return "", false
				}
				col += 1
			} else {
				if suffixes.len > 0 {
					frame.start = idx
					if !_flush_suffixes_to_stack(&stack, &suffixes) {
						return "", false
					}
					continue
				}
				_out_trim_trailing_line_ws(&out, protected_len)
				if !_out_append_byte(&out, '\n') {
					return "", false
				}
				pending_indent = indent
				has_pending_indent = true
				col = _indent_display_width(indent, indent_width)
			}

		case .Softline:
			if mode == .Break {
				if suffixes.len > 0 {
					frame.start = idx
					if !_flush_suffixes_to_stack(&stack, &suffixes) {
						return "", false
					}
					continue
				}
				_out_trim_trailing_line_ws(&out, protected_len)
				if !_out_append_byte(&out, '\n') {
					return "", false
				}
				pending_indent = indent
				has_pending_indent = true
				col = _indent_display_width(indent, indent_width)
			}

		case .Hardline:
			if suffixes.len > 0 {
				frame.start = idx
				if !_flush_suffixes_to_stack(&stack, &suffixes) {
					return "", false
				}
				continue
			}
			_out_trim_trailing_line_ws(&out, protected_len)
			if !_out_append_byte(&out, '\n') {
				return "", false
			}
			pending_indent = indent
			has_pending_indent = true
			col = _indent_display_width(indent, indent_width)

		case .Empty_Line:
			if suffixes.len > 0 {
				frame.start = idx
				if !_flush_suffixes_to_stack(&stack, &suffixes) {
					return "", false
				}
				continue
			}
			_out_trim_trailing_line_ws(&out, protected_len)
			if !_out_append_string(&out, "\n\n") {
				return "", false
			}
			pending_indent = indent
			has_pending_indent = true
			col = _indent_display_width(indent, indent_width)

		case .Literal_Line:
			if suffixes.len > 0 {
				frame.start = idx
				if !_flush_suffixes_to_stack(&stack, &suffixes) {
					return "", false
				}
				continue
			}
			_out_trim_trailing_line_ws(&out, protected_len)
			if !_out_append_byte(&out, '\n') {
				return "", false
			}
			pending_indent = {}
			has_pending_indent = false
			col = 0

		case .Group_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			group_id := cmd.aux_b

			group_mode: Print_Mode
			if (cmd.flags & DOC_FLAG_EXPANDED) != 0 {
				group_mode = .Break
			} else if mode == .Flat {
				group_mode = .Flat
			} else {
				cand := [1]Print_Frame{
					{
						start  = idx + 1,
						end    = end_idx,
						indent = indent,
						mode   = .Flat,
						kind   = .Normal,
					},
				}
				fits_ok, no_oom := _fits(
					cmds,
					cand[:],
					&stack,
					stack.len,
					line_width - col,
					group_modes,
					suffixes.len > 0,
					&fit_stack,
				)
				if !no_oom {
					return "", false
				}
				group_mode = .Flat if fits_ok else .Break
			}

			if group_id != 0 && int(group_id) < len(group_modes) {
				group_modes[group_id] = GROUP_MODE_FLAT if group_mode == .Flat else GROUP_MODE_BREAK
			}
			if idx + 1 < end_idx {
				if !_stack_push(&stack, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = indent,
					mode   = group_mode,
					kind   = .Normal,
				}) {
					return "", false
				}
			}

		case .Indent_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			new_indent := indent
			new_indent.levels = u16(min(u32(indent.levels) + cmd.aux_b, u32(max(u16))))
			if idx + 1 < end_idx {
				if !_stack_push(&stack, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = new_indent,
					mode   = mode,
					kind   = .Normal,
				}) {
					return "", false
				}
			}

		case .Dedent_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			new_indent := indent
			if u32(new_indent.levels) >= cmd.aux_b {
				new_indent.levels -= u16(cmd.aux_b)
			} else {
				new_indent.levels = 0
			}
			if idx + 1 < end_idx {
				if !_stack_push(&stack, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = new_indent,
					mode   = mode,
					kind   = .Normal,
				}) {
					return "", false
				}
			}

		case .Align_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			new_indent := indent
			new_indent.align_spaces = u16(min(u32(indent.align_spaces) + cmd.aux_b, u32(max(u16))))
			if idx + 1 < end_idx {
				if !_stack_push(&stack, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = new_indent,
					mode   = mode,
					kind   = .Normal,
				}) {
					return "", false
				}
			}

		case .If_Break_Start:
			mid := min(cmd.aux_a, cmd_len)
			has_else := mid < cmd_len && cmds[mid].kind == .If_Break_Else
			end_idx := min(cmds[mid].aux_a, cmd_len) if has_else else mid
			frame.start = min(end_idx + 1, frame.end)

			group_id := cmd.aux_b
			is_broken: bool
			if group_id == 0 {
				is_broken = (mode == .Break)
			} else {
				is_broken = int(group_id) < len(group_modes) && group_modes[group_id] == GROUP_MODE_BREAK
			}

			if is_broken {
				if idx + 1 < mid {
					if !_stack_push(&stack, Print_Frame{
						start  = idx + 1,
						end    = mid,
						indent = indent,
						mode   = mode,
						kind   = .Normal,
					}) {
						return "", false
					}
				}
			} else if has_else {
				if mid + 1 < end_idx {
					if !_stack_push(&stack, Print_Frame{
						start  = mid + 1,
						end    = end_idx,
						indent = indent,
						mode   = mode,
						kind   = .Normal,
					}) {
						return "", false
					}
				}
			}

		case .Fill_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			if idx + 1 < end_idx {
				if mode == .Flat {
					if !_stack_push(&stack, Print_Frame{
						start  = idx + 1,
						end    = end_idx,
						indent = indent,
						mode   = .Flat,
						kind   = .Normal,
					}) {
						return "", false
					}
				} else {
					if !_stack_push(&stack, Print_Frame{
						start  = idx + 1,
						end    = end_idx,
						indent = indent,
						mode   = .Break,
						kind   = .Fill_Cursor,
					}) {
						return "", false
					}
				}
			}

		case .Line_Suffix_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			frame.start = min(end_idx + 1, frame.end)
			if idx + 1 < end_idx {
				if !_suffix_push(&suffixes, Print_Frame{
					start  = idx + 1,
					end    = end_idx,
					indent = indent,
					mode   = mode,
					kind   = .Normal,
				}) {
					return "", false
				}
			}

		case .Line_Suffix_Boundary:
			if suffixes.len > 0 {
				if !_flush_suffixes_to_stack(&stack, &suffixes) {
					return "", false
				}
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
	_out_trim_trailing_line_ws(&out, protected_len)
	if !_out_normalize_eof(&out, protected_len) {
		return "", false
	}
	if out.len == 0 {
		return "", true
	}

	final_bytes := _out_bytes(&out)
	if out_arena != nil {
		res, err := arena.alloc_string(out_arena, string(final_bytes))
		if err != nil {
			return "", false
		}
		return res, true
	}

	dst, err := make([]u8, len(final_bytes), alloc)
	if err != .None {
		return "", false
	}
	copy(dst, final_bytes)
	return string(dst), true
}

// =============================================================================
// Fill Layout Stepper
// =============================================================================

@(private = "file", require_results)
_step_fill_cursor :: proc(
	cmds: []Doc_Cmd,
	stack: ^Print_Stack,
	fit_stack: ^Print_Stack,
	top: int,
	line_width: i32,
	col: i32,
	group_modes: []u8,
	has_line_suffix: bool,
) -> bool {
	frame := _stack_get_ptr(stack, top)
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
		cand := [1]Print_Frame{
			{start = c0_s, end = c0_e, indent = indent, mode = .Flat, kind = .Normal},
		}
		fits_ok, no_oom := _fits(
			cmds,
			cand[:],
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
		c0_cand := [1]Print_Frame{
			{start = c0_s, end = c0_e, indent = indent, mode = .Flat, kind = .Normal},
		}
		c0_fits, no_oom := _fits(
			cmds,
			c0_cand[:],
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
			pair_fits, no_oom = _fits(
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

	c0_cand := [1]Print_Frame{
		{start = c0_s, end = c0_e, indent = indent, mode = .Flat, kind = .Normal},
	}
	c0_fits, no_oom := _fits(
		cmds,
		c0_cand[:],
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
		triple_fits, no_oom = _fits(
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
) {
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
// Iterative Wadler-Lindig Lookahead (`_fits`)
// =============================================================================

@(private = "file", require_results)
_fits :: proc(
	cmds: []Doc_Cmd,
	first_frames: []Print_Frame,
	outer_stack: ^Print_Stack,
	outer_len: int,
	rem_width: i32,
	group_modes: []u8,
	has_line_suffix_init: bool,
	fit_stack: ^Print_Stack,
) -> (
	fits: bool,
	ok: bool,
) {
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

	cmd_len := u32(len(cmds))
	outer_idx := outer_len - 1
	rem := rem_width
	has_line_suffix := has_line_suffix_init

	for {
		if fit_stack.len == 0 {
			for outer_idx >= 0 {
				of := _stack_get(outer_stack, outer_idx)
				outer_idx -= 1
				if of.start < of.end {
					if of.kind == .Fill_Cursor {
						// Outer Fill breaks between its own items.
						return true, true
					}
					if !_stack_push(fit_stack, of) {
						return false, false
					}
					break
				}
			}
			if fit_stack.len == 0 {
				return true, true
			}
		}

		top := fit_stack.len - 1
		f := _stack_get_ptr(fit_stack, top)
		if f.start >= f.end {
			fit_stack.len -= 1
			continue
		}

		idx := f.start
		cmd := cmds[idx]
		mode := f.mode
		f.start = idx + 1

		switch cmd.kind {
		case .Text:
			rem -= i32(cmd.aux_a)
			if rem < 0 {
				return false, true
			}

		case .Verbatim:
			if (cmd.flags & DOC_FLAG_MULTILINE) != 0 {
				return false, true
			}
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
			if mode == .Break {
				return true, true
			}
			rem -= 1
			if rem < 0 {
				return false, true
			}

		case .Softline:
			if mode == .Break {
				return true, true
			}

		case .Hardline, .Empty_Line, .Literal_Line:
			if mode == .Flat {
				return false, true
			}
			// Reached an outer hard line break: everything before it fits on the current line.
			return true, true

		case .Expand_Parent:
			if mode == .Flat {
				return false, true
			}

		case .Group_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			f.start = min(end_idx + 1, f.end)
			if (cmd.flags & DOC_FLAG_EXPANDED) != 0 {
				if mode == .Flat {
					return false, true
				}
				if idx + 1 < end_idx {
					if !_stack_push(fit_stack, Print_Frame{
						start = idx + 1,
						end   = end_idx,
						mode  = .Break,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
			} else if idx + 1 < end_idx {
				if !_stack_push(fit_stack, Print_Frame{
					start = idx + 1,
					end   = end_idx,
					mode  = mode,
					kind  = .Normal,
				}) {
					return false, false
				}
			}

		case .Indent_Start, .Dedent_Start, .Align_Start, .Fill_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			f.start = min(end_idx + 1, f.end)
			if idx + 1 < end_idx {
				if !_stack_push(fit_stack, Print_Frame{
					start = idx + 1,
					end   = end_idx,
					mode  = mode,
					kind  = .Normal,
				}) {
					return false, false
				}
			}

		case .If_Break_Start:
			mid := min(cmd.aux_a, cmd_len)
			has_else := mid < cmd_len && cmds[mid].kind == .If_Break_Else
			end_idx := min(cmds[mid].aux_a, cmd_len) if has_else else mid
			f.start = min(end_idx + 1, f.end)

			group_id := cmd.aux_b
			is_broken: bool
			if group_id == 0 {
				is_broken = (mode == .Break)
			} else {
				is_broken = int(group_id) < len(group_modes) && group_modes[group_id] == GROUP_MODE_BREAK
			}

			if is_broken {
				if idx + 1 < mid {
					if !_stack_push(fit_stack, Print_Frame{
						start = idx + 1,
						end   = mid,
						mode  = mode,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
			} else if has_else {
				if mid + 1 < end_idx {
					if !_stack_push(fit_stack, Print_Frame{
						start = mid + 1,
						end   = end_idx,
						mode  = mode,
						kind  = .Normal,
					}) {
						return false, false
					}
				}
			}

		case .Line_Suffix_Start:
			end_idx := min(cmd.aux_a, cmd_len)
			f.start = min(end_idx + 1, f.end)
			has_line_suffix = true

		case .Line_Suffix_Boundary:
			if has_line_suffix {
				return false, true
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
			.Comment_Marker:
		}
	}
}

// =============================================================================
// Stack, Suffix Queue & Output Buffer Helpers
// =============================================================================

@(private = "file", require_results)
_stack_push :: #force_inline proc(s: ^Print_Stack, frame: Print_Frame) -> bool {
	if intrinsics.likely(s.len < PRINT_STACK_INLINE) {
		s.inline_buf[s.len] = frame
		s.len += 1
		return true
	}
	return _stack_push_overflow(s, frame)
}

@(private = "file", cold, require_results)
_stack_push_overflow :: #force_no_inline proc(s: ^Print_Stack, frame: Print_Frame) -> bool {
	ov_idx := s.len - PRINT_STACK_INLINE
	if ov_idx < len(s.overflow) {
		s.overflow[ov_idx] = frame
		s.len += 1
		return true
	}
	_, err := append(&s.overflow, frame)
	if err != .None {
		return false
	}
	s.len += 1
	return true
}

@(private = "file", require_results)
_stack_get :: #force_inline proc "contextless" (s: ^Print_Stack, idx: int) -> Print_Frame #no_bounds_check {
	if intrinsics.likely(idx < PRINT_STACK_INLINE) {
		return s.inline_buf[idx]
	}
	return s.overflow[idx - PRINT_STACK_INLINE]
}

@(private = "file", require_results)
_stack_get_ptr :: #force_inline proc "contextless" (s: ^Print_Stack, idx: int) -> ^Print_Frame #no_bounds_check {
	if intrinsics.likely(idx < PRINT_STACK_INLINE) {
		return &s.inline_buf[idx]
	}
	return &s.overflow[idx - PRINT_STACK_INLINE]
}

@(private = "file", require_results)
_suffix_push :: proc(q: ^Suffix_Queue, frame: Print_Frame) -> bool {
	if q.len < SUFFIX_QUEUE_INLINE {
		q.inline_buf[q.len] = frame
		q.len += 1
		return true
	}
	ov_idx := q.len - SUFFIX_QUEUE_INLINE
	if ov_idx < len(q.overflow) {
		q.overflow[ov_idx] = frame
		q.len += 1
		return true
	}
	_, err := append(&q.overflow, frame)
	if err != .None {
		return false
	}
	q.len += 1
	return true
}

@(private = "file", require_results)
_suffix_get :: #force_inline proc "contextless" (q: ^Suffix_Queue, idx: int) -> Print_Frame #no_bounds_check {
	if idx < SUFFIX_QUEUE_INLINE {
		return q.inline_buf[idx]
	}
	return q.overflow[idx - SUFFIX_QUEUE_INLINE]
}

@(private = "file", require_results)
_flush_suffixes_to_stack :: proc(stack: ^Print_Stack, q: ^Suffix_Queue) -> bool {
	count := q.len
	q.len = 0
	for i := count - 1; i >= 0; i -= 1 {
		if !_stack_push(stack, _suffix_get(q, i)) {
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
_emit_indent :: proc(
	out: ^Out_Buf,
	indent: Indent_State,
	indent_width: u32,
	style: Indent_Style,
) -> bool {
	if indent.levels == 0 && indent.align_spaces == 0 {
		return true
	}
	if style == .Tab {
		if indent.levels > 0 {
			if !_out_append_repeat(out, '\t', int(indent.levels)) {
				return false
			}
		}
		if indent.align_spaces > 0 {
			if !_out_append_repeat(out, ' ', int(indent.align_spaces)) {
				return false
			}
		}
		return true
	}
	spaces := int(u32(indent.levels) * indent_width + u32(indent.align_spaces))
	if spaces > 0 {
		return _out_append_repeat(out, ' ', spaces)
	}
	return true
}

@(private = "file", require_results)
_out_bytes :: #force_inline proc "contextless" (out: ^Out_Buf) -> []u8 {
	if out.using_heap {
		return out.heap_buf[:out.len]
	}
	return out.inline_buf[:out.len]
}

@(private = "file", require_results)
_out_spill_to_heap :: #force_no_inline proc(out: ^Out_Buf, min_cap: int) -> bool {
	out.heap_buf.allocator = out.alloc
	target_cap := max(min_cap, OUT_BUF_INLINE * 2)
	err := non_zero_reserve(&out.heap_buf, target_cap)
	if err != .None {
		return false
	}
	if out.len > 0 {
		resize_err := non_zero_resize(&out.heap_buf, out.len)
		if resize_err != .None {
			return false
		}
		copy(out.heap_buf[:out.len], out.inline_buf[:out.len])
	}
	out.using_heap = true
	return true
}

@(private = "file", require_results)
_out_append_byte :: #force_inline proc(out: ^Out_Buf, c: u8) -> bool {
	if !out.using_heap {
		if intrinsics.likely(out.len < OUT_BUF_INLINE) {
			out.inline_buf[out.len] = c
			out.len += 1
			return true
		}
		if !_out_spill_to_heap(out, out.len + 1) {
			return false
		}
	}
	_, err := append(&out.heap_buf, c)
	if err != .None {
		return false
	}
	out.len = len(out.heap_buf)
	return true
}

@(private = "file", require_results)
_out_append_string :: proc(out: ^Out_Buf, s: string) -> bool {
	n := len(s)
	if n == 0 {
		return true
	}
	if !out.using_heap {
		if intrinsics.likely(out.len + n <= OUT_BUF_INLINE) {
			copy(out.inline_buf[out.len:out.len + n], s)
			out.len += n
			return true
		}
		if !_out_spill_to_heap(out, out.len + n) {
			return false
		}
	}
	_, err := append(&out.heap_buf, s)
	if err != .None {
		return false
	}
	out.len = len(out.heap_buf)
	return true
}

@(private = "file", require_results)
_out_append_repeat :: proc(out: ^Out_Buf, c: u8, count: int) -> bool {
	if count <= 0 {
		return true
	}
	if !out.using_heap {
		if intrinsics.likely(out.len + count <= OUT_BUF_INLINE) {
			for i in 0 ..< count {
				out.inline_buf[out.len + i] = c
			}
			out.len += count
			return true
		}
		if !_out_spill_to_heap(out, out.len + count) {
			return false
		}
	}
	old_len := len(out.heap_buf)
	err := non_zero_resize(&out.heap_buf, old_len + count)
	if err != .None {
		return false
	}
	for i in 0 ..< count {
		out.heap_buf[old_len + i] = c
	}
	out.len = len(out.heap_buf)
	return true
}

@(private = "file")
_out_trim_trailing_line_ws :: proc "contextless" (out: ^Out_Buf, min_len: int) #no_bounds_check {
	floor := min(min_len, out.len)
	buf := _out_bytes(out)
	n := len(buf)
	for n > floor {
		c := buf[n - 1]
		if c != ' ' && c != '\t' {
			break
		}
		n -= 1
	}
	out.len = n
	if out.using_heap {
		(^mem.Raw_Dynamic_Array)(&out.heap_buf).len = n
	}
}

@(private = "file", require_results)
_out_normalize_eof :: proc(out: ^Out_Buf, protected_len: int) -> bool {
	// Strip trailing blank lines / whitespace at EOF so non-empty output ends with one '\n'.
	for out.len > 0 {
		buf := _out_bytes(out)
		c := buf[out.len - 1]
		if c == '\n' {
			out.len -= 1
			if out.using_heap {
				(^mem.Raw_Dynamic_Array)(&out.heap_buf).len = out.len
			}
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
