#+vet explicit-allocators
package span

// Half-open UTF-8 byte range [start, end) within a source file.
// Fits in a single 64-bit register; 8-byte aligned for fast copies and comparisons.
Span :: struct #align (8) {
	start: u32,
	end:   u32,
}

#assert(size_of(Span) == 8 && align_of(Span) == 8)

// Zero-width span at byte 0.
SPAN_EMPTY :: Span{0, 0}

// Explicit absent / synthesized node sentinel.
SPAN_NONE :: Span{max(u32), max(u32)}

// Maximum representable source length in bytes (reserves room for SPAN_NONE & SIMD padding).
MAX_SOURCE_LEN :: u32(max(u32) - 256)

// Dense 0-based source file identifier; max(u32) is SOURCE_ID_NONE.
Source_Id :: distinct u32

#assert(size_of(Source_Id) == 4 && align_of(Source_Id) == 4)

SOURCE_ID_NONE :: Source_Id(max(u32))
SOURCE_ID_FIRST :: Source_Id(0)

// Construct a span directly from half-open byte bounds [start, end).
@(require_results)
from_bounds :: #force_inline proc "contextless" (start, end: u32) -> Span {
	return Span{start = start, end = end}
}

// Construct a span [start, start + byte_len), failing with (SPAN_NONE, false) if end exceeds MAX_SOURCE_LEN.
@(require_results)
sized :: #force_inline proc "contextless" (start, byte_len: u32) -> (Span, bool) {
	end := u64(start) + u64(byte_len)
	if end > u64(MAX_SOURCE_LEN) {
		return SPAN_NONE, false
	}
	return Span{start = start, end = u32(end)}, true
}

// Construct a zero-width span at byte offset.
@(require_results)
empty_at :: #force_inline proc "contextless" (offset: u32) -> Span {
	return Span{start = offset, end = offset}
}

// Return true iff s is the SPAN_NONE sentinel.
@(require_results)
is_none :: #force_inline proc "contextless" (s: Span) -> bool {
	return s == SPAN_NONE
}

// Return true iff s is not SPAN_NONE and satisfies start <= end.
@(require_results)
is_valid :: #force_inline proc "contextless" (s: Span) -> bool {
	return s != SPAN_NONE && s.start <= s.end
}

// Return true iff s is SPAN_NONE or has zero/negative width (start >= end).
@(require_results)
is_empty :: #force_inline proc "contextless" (s: Span) -> bool {
	return s == SPAN_NONE || s.start >= s.end
}

// Return byte length of s, or 0 if s is invalid.
@(require_results)
length :: #force_inline proc "contextless" (s: Span) -> u32 {
	if !is_valid(s) {
		return 0
	}
	return s.end - s.start
}

// Return true iff both spans are valid and outer encloses inner.
@(require_results)
contains :: #force_inline proc "contextless" (outer, inner: Span) -> bool {
	if !is_valid(outer) || !is_valid(inner) {
		return false
	}
	return outer.start <= inner.start && inner.end <= outer.end
}

// Return true iff s is valid and contains byte offset.
// When inclusive_end is true, offset == s.end (including empty spans at offset) matches.
@(require_results)
contains_offset :: #force_inline proc "contextless" (
	s: Span,
	offset: u32,
	inclusive_end := false,
) -> bool {
	if !is_valid(s) {
		return false
	}
	if inclusive_end {
		return s.start <= offset && offset <= s.end
	}
	return s.start <= offset && offset < s.end
}

// Return true iff both spans are valid and strictly overlap (a.start < b.end && b.start < a.end).
@(require_results)
overlaps :: #force_inline proc "contextless" (a, b: Span) -> bool {
	if !is_valid(a) || !is_valid(b) {
		return false
	}
	return a.start < b.end && b.start < a.end
}

// Return the minimal enclosing span of a and b, treating SPAN_NONE as identity.
@(require_results)
merge :: #force_inline proc "contextless" (a, b: Span) -> Span {
	if is_none(a) {
		return b
	}
	if is_none(b) {
		return a
	}
	return Span{start = min(a.start, b.start), end = max(a.end, b.end)}
}

// Shift span forward by base_offset (e.g. embedded section -> host file coordinates).
// Preserves SPAN_NONE; fails with (SPAN_NONE, false) if either bound exceeds max(u32) - 1.
@(require_results)
shift :: #force_inline proc "contextless" (s: Span, base_offset: u32) -> (Span, bool) {
	if is_none(s) {
		return SPAN_NONE, true
	}
	max_valid :: u64(max(u32) - 1)
	new_start := u64(s.start) + u64(base_offset)
	new_end := u64(s.end) + u64(base_offset)
	if new_start > max_valid || new_end > max_valid {
		return SPAN_NONE, false
	}
	return Span{start = u32(new_start), end = u32(new_end)}, true
}

// Shift span backward by base_offset (e.g. host file -> embedded section coordinates).
// Preserves SPAN_NONE; fails with (SPAN_NONE, false) on underflow.
@(require_results)
unshift :: #force_inline proc "contextless" (s: Span, base_offset: u32) -> (Span, bool) {
	if is_none(s) {
		return SPAN_NONE, true
	}
	if s.start < base_offset || s.end < base_offset {
		return SPAN_NONE, false
	}
	return Span{start = s.start - base_offset, end = s.end - base_offset}, true
}

// Bijective endian-independent packing of Span into u64: (end << 32) | start.
@(require_results)
as_u64 :: #force_inline proc "contextless" (s: Span) -> u64 {
	return (u64(s.end) << 32) | u64(s.start)
}

// Lexicographic comparison by start then end, returning -1, 0, or 1.
@(require_results)
compare :: #force_inline proc "contextless" (a, b: Span) -> int {
	if a.start != b.start {
		return -1 if a.start < b.start else 1
	}
	if a.end != b.end {
		return -1 if a.end < b.end else 1
	}
	return 0
}

// Extract text[s.start:s.end] if s is valid and in bounds; otherwise ("", false).
@(require_results)
slice :: #force_inline proc "contextless" (s: Span, text: string) -> (string, bool) {
	if !is_valid(s) || uint(s.end) > uint(len(text)) {
		return "", false
	}
	return text[s.start:s.end], true
}

// Return true iff id is SOURCE_ID_NONE.
@(require_results)
source_id_is_none :: #force_inline proc "contextless" (id: Source_Id) -> bool {
	return id == SOURCE_ID_NONE
}
