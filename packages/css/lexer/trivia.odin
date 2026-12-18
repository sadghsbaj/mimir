#+vet explicit-allocators
package css_lexer

import sp "mimir:span"

// Syntactic kind of a CSS comment recorded in the trivia side-table.
Css_Comment_Kind :: enum u8 {
	Block = 0, // /* ... */
	Line  = 1, // // ... (only when .Allow_Line_Comments is active)
}

#assert(size_of(Css_Comment_Kind) == 1)

// Compact 24-byte CSS comment record in host-file byte coordinates.
Css_Trivia_Comment :: struct {
	span:                sp.Span,
	content_span:        sp.Span,
	kind:                Css_Comment_Kind,
	preceded_by_newline: bool,
	_pad:                [6]u8,
}

#assert(size_of(Css_Trivia_Comment) == 24 && align_of(Css_Trivia_Comment) == 8)

// Extract the full comment slice (including delimiters) from source text given host base_offset.
@(require_results)
comment_text :: #force_inline proc "contextless" (
	text: string,
	c: Css_Trivia_Comment,
	base_offset: u32 = 0,
) -> string {
	local, ok := sp.unshift(c.span, base_offset)
	if !ok {
		return ""
	}
	res, slice_ok := sp.slice(local, text)
	if !slice_ok {
		return ""
	}
	return res
}

// Extract the comment body slice (excluding `/* */` or `//`) from source text given host base_offset.
@(require_results)
comment_content_text :: #force_inline proc "contextless" (
	text: string,
	c: Css_Trivia_Comment,
	base_offset: u32 = 0,
) -> string {
	local, ok := sp.unshift(c.content_span, base_offset)
	if !ok {
		return ""
	}
	res, slice_ok := sp.slice(local, text)
	if !slice_ok {
		return ""
	}
	return res
}
