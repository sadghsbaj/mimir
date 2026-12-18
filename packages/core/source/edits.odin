#+vet explicit-allocators
package source

import "core:mem"
import "core:strings"
import "mimir:span"

// Unified text edit unit (24 bytes, directly aliased by diag.Fix_Edit).
Text_Edit :: struct {
	replacement: string,
	span:        span.Span,
}

#assert(size_of(Text_Edit) == 24 && align_of(Text_Edit) == 8)

// Structural validation errors for a slice of Text_Edit.
Edit_Validation_Error :: enum u8 {
	None                    = 0,
	Invalid_Span            = 1,
	Out_Of_Bounds           = 2,
	Unsorted_Or_Overlapping = 3,
}

// Unified error returned by apply_edits.
Edit_Error :: union #shared_nil {
	mem.Allocator_Error,
	Edit_Validation_Error,
}

// Validate that every edit span is valid, within [base_offset, base_offset + text_len],
// sorted non-overlapping (prev.end <= cur.start), with no duplicate zero-width insertions
// at identical offsets.
@(require_results)
edits_are_valid :: proc "contextless" (
	text_len: u32,
	edits: []Text_Edit,
	base_offset: u32 = 0,
) -> Edit_Validation_Error {
	prev: span.Span
	for edit, i in edits {
		if !span.is_valid(edit.span) {
			return .Invalid_Span
		}

		local, ok := span.unshift(edit.span, base_offset)
		if !ok || local.end > text_len {
			return .Out_Of_Bounds
		}

		if i > 0 {
			if local.start < prev.end {
				return .Unsorted_Or_Overlapping
			}
			if prev.start == prev.end && local.start == local.end && prev.start == local.start {
				return .Unsorted_Or_Overlapping
			}
		}

		prev = local
	}
	return .None
}

// Validate and apply sorted, non-overlapping edits to text in a single exact-size allocation.
// Clones text when len(edits) == 0 so caller ownership is uniform.
@(require_results)
apply_edits :: proc(
	text: string,
	edits: []Text_Edit,
	allocator: mem.Allocator,
	base_offset: u32 = 0,
) -> (string, Edit_Error) {
	if uint(len(text)) > uint(span.MAX_SOURCE_LEN) {
		return "", Edit_Validation_Error.Out_Of_Bounds
	}

	if verr := edits_are_valid(u32(len(text)), edits, base_offset); verr != .None {
		return "", verr
	}

	if len(edits) == 0 {
		cloned, clone_err := strings.clone(text, allocator)
		if clone_err != .None {
			return "", clone_err
		}
		return cloned, nil
	}

	out_len := len(text)
	for edit in edits {
		removed := int(edit.span.end - edit.span.start)
		out_len = out_len - removed + len(edit.replacement)
	}

	if out_len == 0 {
		return "", nil
	}

	buf, alloc_err := make([]u8, out_len, allocator)
	if alloc_err != .None {
		return "", alloc_err
	}

	cursor := 0
	dst := 0
	for edit in edits {
		start := int(edit.span.start - base_offset)
		end := int(edit.span.end - base_offset)
		if start > cursor {
			dst += copy(buf[dst:], text[cursor:start])
		}
		if len(edit.replacement) > 0 {
			dst += copy(buf[dst:], edit.replacement)
		}
		cursor = end
	}
	if cursor < len(text) {
		dst += copy(buf[dst:], text[cursor:])
	}

	return string(buf), nil
}
