#+vet explicit-allocators
package svelte_check

import sp "mimir:span"

// Maps a half-open generated TypeScript byte range [gen_start, gen_end)
// back to its original Svelte SFC byte range [orig_start, orig_end).
// When (gen_end - gen_start) == (orig_end - orig_start), sub-spans map 1:1.
// Otherwise the entry acts as a diagnostic anchor mapping to [orig_start, orig_end).
Span_Map_Entry :: struct {
	gen_start:  u32,
	gen_end:    u32,
	orig_start: u32,
	orig_end:   u32,
}
#assert(size_of(Span_Map_Entry) == 16)

// Half-open generated TypeScript byte range [gen_start, gen_end) whose
// synthetic diagnostics (e.g., CFA widening stubs) must be suppressed.
Ignore_Range :: struct {
	gen_start: u32,
	gen_end:   u32,
}
#assert(size_of(Ignore_Range) == 8)

// Flat, sorted, non-overlapping byte-span table produced by `lower_svelte_to_ts`.
Span_Map :: struct {
	entries:       []Span_Map_Entry,
	ignore_ranges: []Ignore_Range,
}

// Return true iff `gen_span` falls inside any suppressed synthetic `Ignore_Range` in O(log N).
@(require_results)
span_map_is_ignored :: proc "contextless" (sm: ^Span_Map, gen_span: sp.Span) -> bool #no_bounds_check {
	if sm == nil || len(sm.ignore_ranges) == 0 || !sp.is_valid(gen_span) {
		return false
	}

	ranges := sm.ignore_ranges
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].gen_start <= gen_span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	idx := lo - 1
	if idx < 0 {
		return false
	}
	r := ranges[idx]
	if gen_span.start == gen_span.end {
		return r.gen_start <= gen_span.start && gen_span.start < r.gen_end
	}
	return r.gen_start <= gen_span.start && gen_span.end <= r.gen_end
}

// Map a generated TypeScript span back to original `.svelte` byte coordinates in O(log N).
// Returns `(sp.SPAN_EMPTY, false)` when `gen_span` lies purely in unmapped synthetic glue.
@(require_results)
span_map_to_original :: proc "contextless" (sm: ^Span_Map, gen_span: sp.Span) -> (orig: sp.Span, ok: bool) #no_bounds_check {
	if sm == nil || len(sm.entries) == 0 || !sp.is_valid(gen_span) {
		return sp.SPAN_EMPTY, false
	}

	entries := sm.entries
	lo := 0
	hi := len(entries)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if entries[mid].gen_start <= gen_span.start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}

	// Primary match: rightmost entry with `gen_start <= gen_span.start`.
	idx := lo - 1
	if idx >= 0 {
		e := entries[idx]
		if gen_span.start < e.gen_end {
			return _map_within_entry(e, gen_span), true
		}
	}

	// Overlap fallback: `gen_span` started in synthetic glue just before `entries[lo]`
	// and extends across one or more mapped entries (e.g., component props object literal `{ ... }`).
	if lo < len(entries) && gen_span.end > entries[lo].gen_start {
		first := entries[lo]
		mapped_first := _map_within_entry(first, sp.from_bounds(first.gen_start, min(gen_span.end, first.gen_end)))
		orig_start := mapped_first.start
		orig_end := mapped_first.end
		for j := lo + 1; j < len(entries) && entries[j].gen_start < gen_span.end; j += 1 {
			ej := entries[j]
			mj := _map_within_entry(ej, sp.from_bounds(ej.gen_start, min(gen_span.end, ej.gen_end)))
			if mj.start < orig_start {
				orig_start = mj.start
			}
			if mj.end > orig_end {
				orig_end = mj.end
			}
		}
		return sp.from_bounds(orig_start, orig_end), true
	}

	return sp.SPAN_EMPTY, false
}

@(private = "file", require_results)
_map_within_entry :: #force_inline proc "contextless" (e: Span_Map_Entry, gen_span: sp.Span) -> sp.Span {
	gen_len := e.gen_end - e.gen_start
	orig_len := e.orig_end - e.orig_start
	if gen_len == orig_len {
		rel_start := gen_span.start - e.gen_start
		rel_end := min(gen_span.end - e.gen_start, orig_len)
		return sp.from_bounds(e.orig_start + rel_start, e.orig_start + rel_end)
	}
	return sp.from_bounds(e.orig_start, e.orig_end)
}
