#+vet explicit-allocators
package fmt_ir

import "base:intrinsics"
import "mimir:arena"

DOC_FLAG_EXPANDED  :: u8(1 << 0)
DOC_FLAG_MULTILINE :: u8(1 << 1)

DOC_OPEN_GROUPS_INLINE :: 64
DOC_DEFAULT_CAP        :: u32(256)

Doc_Kind :: enum u8 {
	Text = 0,
	Verbatim,
	Space,
	Line,
	Softline,
	Hardline,
	Empty_Line,
	Literal_Line,
	Group_Start,
	Group_End,
	Indent_Start,
	Indent_End,
	Dedent_Start,
	Dedent_End,
	Align_Start,
	Align_End,
	If_Break_Start,
	If_Break_Else,
	If_Break_End,
	Fill_Start,
	Fill_End,
	Fill_Item_Start,
	Fill_Item_End,
	Line_Suffix_Start,
	Line_Suffix_End,
	Line_Suffix_Boundary,
	Expand_Parent,
	Comment_Marker,
}

// Flat 32-byte Wadler-Lindig Doc-IR command packed descending by alignment.
Doc_Cmd :: struct {
	text:  string,
	aux_a: u32,
	aux_b: u32,
	kind:  Doc_Kind,
	flags: u8,
	_pad:  [6]u8,
}

#assert(size_of(Doc_Cmd) == 32 && align_of(Doc_Cmd) == 8)

// Scoped handle returned by doc_group_begin / doc_hard_group_begin.
Doc_Group :: struct {
	start_idx: u32,
	id:        u32,
}

// Scoped handle returned by indent/dedent/align/fill/line_suffix begin procs.
Doc_Mark :: struct {
	start_idx: u32,
}

// Scoped handle returned by doc_if_break_begin.
Doc_If_Break :: struct {
	start_idx:         u32,
	prev_expand_floor: u32,
}

// Flat arena-backed Doc-IR builder with amortized O(1) expand propagation.
Doc_Builder :: struct {
	a:                    ^arena.Arena,
	cmds:                 []Doc_Cmd,
	open_groups_overflow: []u32,
	text_bytes:           u64,
	len:                  u32,
	cap:                  u32,
	next_group_id:        u32,
	comment_count:        u32,
	open_groups_len:      u32,
	expand_floor:         u32,
	oom_hit:              bool,
	has_group_id_ref:     bool,
	open_groups_inline:   [DOC_OPEN_GROUPS_INLINE]u32,
}

// Initializes `b` backed by `a` with `initial_cap` pre-allocated commands.
@(require_results)
doc_builder_init :: proc "contextless" (
	b: ^Doc_Builder,
	a: ^arena.Arena,
	initial_cap: u32 = DOC_DEFAULT_CAP,
) -> bool {
	b.a = a
	b.cmds = nil
	b.open_groups_overflow = nil
	b.text_bytes = 0
	b.len = 0
	b.cap = 0
	b.next_group_id = 0
	b.comment_count = 0
	b.open_groups_len = 0
	b.expand_floor = 0
	b.oom_hit = false
	b.has_group_id_ref = false
	if a == nil {
		b.oom_hit = true
		return false
	}
	if initial_cap == 0 {
		return true
	}
	byte_size, ov := intrinsics.overflow_mul(uint(initial_cap), uint(size_of(Doc_Cmd)))
	if ov {
		b.oom_hit = true
		return false
	}
	raw, err := arena.alloc_bytes_raw(a, byte_size, align_of(Doc_Cmd))
	if err != nil {
		b.oom_hit = true
		return false
	}
	b.cmds = ([^]Doc_Cmd)(raw)[:initial_cap]
	b.cap = initial_cap
	return true
}

// Resets logical builder state while keeping allocated backing buffers for reuse on the same arena.
doc_builder_reset :: proc "contextless" (b: ^Doc_Builder) {
	b.text_bytes = 0
	b.len = 0
	b.next_group_id = 0
	b.comment_count = 0
	b.open_groups_len = 0
	b.expand_floor = 0
	b.oom_hit = (b.a == nil)
	b.has_group_id_ref = false
}

// Returns the emitted command slice.
@(require_results)
doc_builder_commands :: #force_inline proc "contextless" (b: ^Doc_Builder) -> []Doc_Cmd {
	if b.len == 0 || len(b.cmds) == 0 {
		return nil
	}
	return b.cmds[:b.len]
}

// Allocates a fresh nonzero group identifier for forward-referencing in `If_Break`.
@(require_results)
doc_next_group_id :: #force_inline proc "contextless" (b: ^Doc_Builder) -> u32 {
	b.next_group_id += 1
	return b.next_group_id
}

// Computes UTF-8 display width (codepoint count) with an 8-byte SWAR ASCII fast path.
@(require_results)
doc_width_utf8 :: proc "contextless" (s: string) -> u32 #no_bounds_check {
	n := len(s)
	if n == 0 {
		return 0
	}
	ptr := raw_data(s)
	i := 0
	for i + 8 <= n {
		word := intrinsics.unaligned_load((^u64)(ptr[i:]))
		if (word & 0x8080808080808080) != 0 {
			break
		}
		i += 8
	}
	if i + 4 <= n {
		word4 := intrinsics.unaligned_load((^u32)(ptr[i:]))
		if (word4 & 0x80808080) == 0 {
			i += 4
		}
	}
	for i < n {
		if ptr[i] >= 0x80 {
			width := u32(i)
			for i < n {
				if (ptr[i] & 0xC0) != 0x80 {
					width += 1
				}
				i += 1
			}
			return width
		}
		i += 1
	}
	return u32(n)
}

// Emits single-line text borrowing `s` zero-copy.
doc_text :: #force_inline proc "contextless" (b: ^Doc_Builder, s: string) #no_bounds_check {
	n := len(s)
	if n == 0 {
		return
	}
	w: u32
	if n == 1 && raw_data(s)[0] < 0x80 {
		w = 1
	} else if n == 2 && (raw_data(s)[0] | raw_data(s)[1]) < 0x80 {
		w = 2
	} else {
		w = doc_width_utf8(s)
	}
	b.text_bytes += u64(n)
	_ = _doc_push(b, Doc_Cmd{
		text  = s,
		aux_a = w,
		kind  = .Text,
	})
}

// Clones transient `s` into `b.a` and emits it as single-line text.
doc_text_owned :: proc "contextless" (b: ^Doc_Builder, s: string) {
	if len(s) == 0 || b.oom_hit {
		return
	}
	if b.a == nil {
		b.oom_hit = true
		return
	}
	cloned, err := arena.alloc_string(b.a, s)
	if err != nil {
		b.oom_hit = true
		return
	}
	b.text_bytes += u64(len(cloned))
	_ = _doc_push(b, Doc_Cmd{
		text  = cloned,
		aux_a = doc_width_utf8(cloned),
		kind  = .Text,
	})
}

// Emits raw multi-line text verbatim; propagates break to enclosing groups if `s` contains '\n'.
doc_verbatim :: proc "contextless" (b: ^Doc_Builder, s: string) {
	if len(s) == 0 || b.oom_hit {
		return
	}
	has_nl := _has_newline(s)
	flags := DOC_FLAG_MULTILINE if has_nl else u8(0)
	width := u32(0) if has_nl else doc_width_utf8(s)
	b.text_bytes += u64(len(s))
	_ = _doc_push(b, Doc_Cmd{
		text  = s,
		aux_a = width,
		kind  = .Verbatim,
		flags = flags,
	})
	if has_nl {
		_propagate_expand(b)
	}
}

// Clones transient `s` into `b.a` and emits it verbatim.
doc_verbatim_owned :: proc "contextless" (b: ^Doc_Builder, s: string) {
	if len(s) == 0 || b.oom_hit {
		return
	}
	if b.a == nil {
		b.oom_hit = true
		return
	}
	cloned, err := arena.alloc_string(b.a, s)
	if err != nil {
		b.oom_hit = true
		return
	}
	doc_verbatim(b, cloned)
}

doc_space :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	_ = _doc_push(b, Doc_Cmd{kind = .Space})
}

doc_line :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	_ = _doc_push(b, Doc_Cmd{kind = .Line})
}

doc_softline :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	_ = _doc_push(b, Doc_Cmd{kind = .Softline})
}

doc_hardline :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	if _doc_push_ok(b, Doc_Cmd{kind = .Hardline}) {
		_propagate_expand(b)
	}
}

doc_empty_line :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	if _doc_push_ok(b, Doc_Cmd{kind = .Empty_Line}) {
		_propagate_expand(b)
	}
}

doc_literal_line :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	if _doc_push_ok(b, Doc_Cmd{kind = .Literal_Line}) {
		_propagate_expand(b)
	}
}

doc_expand_parent :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	if _doc_push_ok(b, Doc_Cmd{kind = .Expand_Parent}) {
		_propagate_expand(b)
	}
}

doc_line_suffix_boundary :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	_ = _doc_push(b, Doc_Cmd{kind = .Line_Suffix_Boundary})
}

doc_comment_marker :: #force_inline proc "contextless" (b: ^Doc_Builder) {
	if _doc_push_ok(b, Doc_Cmd{kind = .Comment_Marker}) {
		b.comment_count += 1
	}
}

// Opens a layout group (auto-allocates a group_id if `id == 0`).
@(require_results)
doc_group_begin :: proc "contextless" (b: ^Doc_Builder, id: u32 = 0) -> Doc_Group {
	gid := id
	if gid == 0 {
		b.next_group_id += 1
		gid = b.next_group_id
	} else if gid > b.next_group_id {
		b.next_group_id = gid
	}
	idx := _doc_push(b, Doc_Cmd{
		aux_b = gid,
		kind  = .Group_Start,
	})
	if !b.oom_hit {
		_open_groups_push(b, idx)
	}
	return Doc_Group{start_idx = idx, id = gid}
}

// Opens a pre-expanded group that always breaks and propagates break to enclosing groups.
@(require_results)
doc_hard_group_begin :: proc "contextless" (b: ^Doc_Builder, id: u32 = 0) -> Doc_Group {
	gid := id
	if gid == 0 {
		b.next_group_id += 1
		gid = b.next_group_id
	} else if gid > b.next_group_id {
		b.next_group_id = gid
	}
	idx := _doc_push(b, Doc_Cmd{
		aux_b = gid,
		kind  = .Group_Start,
		flags = DOC_FLAG_EXPANDED,
	})
	if !b.oom_hit {
		_propagate_expand(b)
		_open_groups_push(b, idx)
	}
	return Doc_Group{start_idx = idx, id = gid}
}

doc_group_end :: proc "contextless" (b: ^Doc_Builder, g: Doc_Group) {
	if b.oom_hit {
		return
	}
	end_idx := _doc_push(b, Doc_Cmd{kind = .Group_End})
	if b.oom_hit {
		return
	}
	if g.start_idx < b.len {
		b.cmds[g.start_idx].aux_a = end_idx
	}
	if b.open_groups_len > 0 {
		b.open_groups_len -= 1
	}
}

@(require_results)
doc_indent_begin :: proc "contextless" (b: ^Doc_Builder, levels: u32 = 1) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{
		aux_b = levels,
		kind  = .Indent_Start,
	})
	return Doc_Mark{start_idx = idx}
}

doc_indent_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Indent_End)
}

@(require_results)
doc_dedent_begin :: proc "contextless" (b: ^Doc_Builder, levels: u32 = 1) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{
		aux_b = levels,
		kind  = .Dedent_Start,
	})
	return Doc_Mark{start_idx = idx}
}

doc_dedent_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Dedent_End)
}

@(require_results)
doc_align_begin :: proc "contextless" (b: ^Doc_Builder, extra_spaces: u32) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{
		aux_b = extra_spaces,
		kind  = .Align_Start,
	})
	return Doc_Mark{start_idx = idx}
}

doc_align_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Align_End)
}

// Opens an `If_Break` conditional (group_id == 0 tracks the immediate enclosing group/mode).
@(require_results)
doc_if_break_begin :: proc "contextless" (b: ^Doc_Builder, group_id: u32 = 0) -> Doc_If_Break {
	prev_floor := b.expand_floor
	if group_id != 0 {
		b.has_group_id_ref = true
	}
	idx := _doc_push(b, Doc_Cmd{
		aux_a = 0,
		aux_b = group_id,
		kind  = .If_Break_Start,
	})
	if !b.oom_hit {
		// Hardlines inside the broken branch must not statically force outer groups to expand.
		b.expand_floor = b.open_groups_len
	}
	return Doc_If_Break{
		start_idx         = idx,
		prev_expand_floor = prev_floor,
	}
}

// Begins the flat (else) branch of an open `If_Break`.
doc_if_break_else :: proc "contextless" (b: ^Doc_Builder, tok: Doc_If_Break) {
	if b.oom_hit {
		return
	}
	b.expand_floor = tok.prev_expand_floor
	else_idx := _doc_push(b, Doc_Cmd{kind = .If_Break_Else})
	if b.oom_hit {
		return
	}
	if tok.start_idx < b.len {
		b.cmds[tok.start_idx].aux_a = else_idx
	}
}

// Closes an open `If_Break`, patching O(1) jump offsets for both branches.
doc_if_break_end :: proc "contextless" (b: ^Doc_Builder, tok: Doc_If_Break) {
	if b.oom_hit {
		return
	}
	end_idx := _doc_push(b, Doc_Cmd{kind = .If_Break_End})
	if b.oom_hit {
		return
	}
	if tok.start_idx < b.len {
		mid := b.cmds[tok.start_idx].aux_a
		if mid == 0 {
			b.cmds[tok.start_idx].aux_a = end_idx
			b.expand_floor = tok.prev_expand_floor
		} else if mid < b.len {
			b.cmds[mid].aux_a = end_idx
		}
	}
}

// Convenience helper emitting single-line broken/flat text inside an `If_Break`.
doc_if_break_text :: proc "contextless" (
	b: ^Doc_Builder,
	broken: string,
	flat: string = "",
	group_id: u32 = 0,
) {
	ib := doc_if_break_begin(b, group_id)
	doc_text(b, broken)
	if len(flat) > 0 {
		doc_if_break_else(b, ib)
		doc_text(b, flat)
	}
	doc_if_break_end(b, ib)
}

@(require_results)
doc_fill_begin :: proc "contextless" (b: ^Doc_Builder) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{kind = .Fill_Start})
	return Doc_Mark{start_idx = idx}
}

doc_fill_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Fill_End)
}

@(require_results)
doc_fill_item_begin :: proc "contextless" (b: ^Doc_Builder) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{kind = .Fill_Item_Start})
	return Doc_Mark{start_idx = idx}
}

doc_fill_item_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Fill_Item_End)
}

@(require_results)
doc_line_suffix_begin :: proc "contextless" (b: ^Doc_Builder) -> Doc_Mark {
	idx := _doc_push(b, Doc_Cmd{kind = .Line_Suffix_Start})
	return Doc_Mark{start_idx = idx}
}

doc_line_suffix_end :: proc "contextless" (b: ^Doc_Builder, m: Doc_Mark) {
	_doc_end_block(b, m.start_idx, .Line_Suffix_End)
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file")
_doc_end_block :: #force_inline proc "contextless" (b: ^Doc_Builder, start_idx: u32, end_kind: Doc_Kind) {
	if b.oom_hit {
		return
	}
	end_idx := _doc_push(b, Doc_Cmd{kind = end_kind})
	if b.oom_hit {
		return
	}
	if start_idx < b.len {
		b.cmds[start_idx].aux_a = end_idx
	}
}

@(private = "file", require_results)
_doc_push :: #force_inline proc "contextless" (b: ^Doc_Builder, cmd: Doc_Cmd) -> u32 #no_bounds_check {
	if intrinsics.unlikely(b.oom_hit) {
		return 0
	}
	n := b.len
	if intrinsics.unlikely(n >= b.cap) {
		if !_doc_grow(b) {
			return 0
		}
	}
	b.cmds[n] = cmd
	b.len = n + 1
	return n
}

@(private = "file", require_results)
_doc_push_ok :: #force_inline proc "contextless" (b: ^Doc_Builder, cmd: Doc_Cmd) -> bool #no_bounds_check {
	if intrinsics.unlikely(b.oom_hit) {
		return false
	}
	n := b.len
	if intrinsics.unlikely(n >= b.cap) {
		if !_doc_grow(b) {
			return false
		}
	}
	b.cmds[n] = cmd
	b.len = n + 1
	return true
}

@(private = "file", cold, require_results)
_doc_grow :: #force_no_inline proc "contextless" (b: ^Doc_Builder) -> bool {
	if b.a == nil {
		b.oom_hit = true
		return false
	}
	new_cap: u32
	if b.cap == 0 {
		new_cap = DOC_DEFAULT_CAP
	} else {
		doubled, ov := intrinsics.overflow_mul(b.cap, u32(2))
		if ov {
			b.oom_hit = true
			return false
		}
		new_cap = doubled
	}
	byte_size, ov := intrinsics.overflow_mul(uint(new_cap), uint(size_of(Doc_Cmd)))
	if ov {
		b.oom_hit = true
		return false
	}
	raw, err := arena.alloc_bytes_raw(b.a, byte_size, align_of(Doc_Cmd))
	if err != nil {
		b.oom_hit = true
		return false
	}
	new_slice := ([^]Doc_Cmd)(raw)[:new_cap]
	if b.len > 0 {
		copy(new_slice[:b.len], b.cmds[:b.len])
	}
	b.cmds = new_slice
	b.cap = new_cap
	return true
}

@(private = "file")
_open_groups_push :: #force_inline proc "contextless" (b: ^Doc_Builder, cmd_idx: u32) #no_bounds_check {
	pos := b.open_groups_len
	if intrinsics.likely(pos < DOC_OPEN_GROUPS_INLINE) {
		b.open_groups_inline[pos] = cmd_idx
		b.open_groups_len = pos + 1
		return
	}
	_open_groups_push_overflow(b, cmd_idx)
}

@(private = "file", cold)
_open_groups_push_overflow :: #force_no_inline proc "contextless" (b: ^Doc_Builder, cmd_idx: u32) {
	if b.a == nil {
		b.oom_hit = true
		return
	}
	ov_idx := b.open_groups_len - DOC_OPEN_GROUPS_INLINE
	if int(ov_idx) >= len(b.open_groups_overflow) {
		new_cap := max(len(b.open_groups_overflow) * 2, 64)
		byte_size, ov := intrinsics.overflow_mul(uint(new_cap), uint(size_of(u32)))
		if ov {
			b.oom_hit = true
			return
		}
		raw, err := arena.alloc_bytes_raw(b.a, byte_size, align_of(u32))
		if err != nil {
			b.oom_hit = true
			return
		}
		new_slice := ([^]u32)(raw)[:new_cap]
		if ov_idx > 0 {
			copy(new_slice[:ov_idx], b.open_groups_overflow[:ov_idx])
		}
		b.open_groups_overflow = new_slice
	}
	b.open_groups_overflow[ov_idx] = cmd_idx
	b.open_groups_len += 1
}

@(private = "file")
_propagate_expand :: proc "contextless" (b: ^Doc_Builder) #no_bounds_check {
	i := b.open_groups_len
	floor := b.expand_floor
	for i > floor {
		i -= 1
		g_idx: u32
		if i < DOC_OPEN_GROUPS_INLINE {
			g_idx = b.open_groups_inline[i]
		} else {
			g_idx = b.open_groups_overflow[i - DOC_OPEN_GROUPS_INLINE]
		}
		if g_idx < b.len {
			if (b.cmds[g_idx].flags & DOC_FLAG_EXPANDED) != 0 {
				break
			}
			b.cmds[g_idx].flags |= DOC_FLAG_EXPANDED
		}
	}
}

@(private = "file", require_results)
_has_newline :: proc "contextless" (s: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)s
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\n' || bytes[i] == '\r' {
			return true
		}
	}
	return false
}
