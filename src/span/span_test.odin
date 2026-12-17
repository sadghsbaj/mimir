package span

import "base:runtime"
import "core:testing"

@(test)
test_layout_and_sentinels :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Span), 8)
	testing.expect_value(t, align_of(Span), 8)
	testing.expect_value(t, size_of(Source_Id), 4)
	testing.expect_value(t, align_of(Source_Id), 4)

	testing.expect(t, SPAN_NONE != SPAN_EMPTY, "SPAN_NONE must be distinct from SPAN_EMPTY")
	testing.expect_value(t, SPAN_EMPTY, Span{0, 0})
	testing.expect_value(t, SPAN_NONE, Span{max(u32), max(u32)})
	testing.expect_value(t, MAX_SOURCE_LEN, u32(max(u32) - 256))

	testing.expect_value(t, is_none(SPAN_NONE), true)
	testing.expect_value(t, is_none(SPAN_EMPTY), false)
	testing.expect_value(t, is_valid(SPAN_NONE), false)
	testing.expect_value(t, is_valid(SPAN_EMPTY), true)
	testing.expect_value(t, is_empty(SPAN_NONE), true)
	testing.expect_value(t, is_empty(SPAN_EMPTY), true)
	testing.expect_value(t, length(SPAN_NONE), u32(0))
	testing.expect_value(t, length(SPAN_EMPTY), u32(0))

	testing.expect_value(t, source_id_is_none(SOURCE_ID_NONE), true)
	testing.expect_value(t, source_id_is_none(SOURCE_ID_FIRST), false)
	testing.expect_value(t, source_id_is_none(Source_Id(42)), false)
	testing.expect_value(t, SOURCE_ID_FIRST, Source_Id(0))
	testing.expect_value(t, SOURCE_ID_NONE, Source_Id(max(u32)))
}

@(test)
test_constructors_and_validity :: proc(t: ^testing.T) {
	// from_bounds normal and inverted
	normal := from_bounds(3, 10)
	testing.expect_value(t, normal, Span{3, 10})
	testing.expect_value(t, is_none(normal), false)
	testing.expect_value(t, is_valid(normal), true)
	testing.expect_value(t, is_empty(normal), false)
	testing.expect_value(t, length(normal), u32(7))

	inverted := from_bounds(10, 3)
	testing.expect_value(t, is_none(inverted), false)
	testing.expect_value(t, is_valid(inverted), false)
	testing.expect_value(t, is_empty(inverted), true)
	testing.expect_value(t, length(inverted), u32(0))

	sentinel := from_bounds(max(u32), max(u32))
	testing.expect_value(t, sentinel, SPAN_NONE)
	testing.expect_value(t, is_none(sentinel), true)
	testing.expect_value(t, is_valid(sentinel), false)

	// empty_at
	e0 := empty_at(0)
	testing.expect_value(t, e0, SPAN_EMPTY)
	testing.expect_value(t, is_valid(e0), true)
	testing.expect_value(t, is_empty(e0), true)
	testing.expect_value(t, length(e0), u32(0))

	e42 := empty_at(42)
	testing.expect_value(t, e42, Span{42, 42})
	testing.expect_value(t, is_valid(e42), true)
	testing.expect_value(t, is_empty(e42), true)
	testing.expect_value(t, length(e42), u32(0))

	emax := empty_at(max(u32))
	testing.expect_value(t, emax, SPAN_NONE)
	testing.expect_value(t, is_valid(emax), false)

	// sized normal and boundary/overflow cases
	s, ok := sized(10, 5)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, Span{10, 15})

	s, ok = sized(0, 0)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, SPAN_EMPTY)

	s, ok = sized(0, MAX_SOURCE_LEN)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, Span{0, MAX_SOURCE_LEN})

	s, ok = sized(MAX_SOURCE_LEN, 0)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, Span{MAX_SOURCE_LEN, MAX_SOURCE_LEN})

	s, ok = sized(100, MAX_SOURCE_LEN - 100)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, Span{100, MAX_SOURCE_LEN})

	s, ok = sized(MAX_SOURCE_LEN, 1)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)

	s, ok = sized(MAX_SOURCE_LEN + 1, 0)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)

	s, ok = sized(100, MAX_SOURCE_LEN - 99)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)

	s, ok = sized(max(u32), 0)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)

	s, ok = sized(1, max(u32))
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)

	s, ok = sized(max(u32), max(u32))
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, SPAN_NONE)
}

@(test)
test_contains_and_contains_offset :: proc(t: ^testing.T) {
	outer := from_bounds(2, 8)
	inverted := from_bounds(8, 2)

	// contains matrix
	testing.expect_value(t, contains(outer, from_bounds(2, 8)), true)
	testing.expect_value(t, contains(outer, from_bounds(3, 7)), true)
	testing.expect_value(t, contains(outer, from_bounds(2, 5)), true)
	testing.expect_value(t, contains(outer, from_bounds(5, 8)), true)
	testing.expect_value(t, contains(outer, empty_at(2)), true)
	testing.expect_value(t, contains(outer, empty_at(5)), true)
	testing.expect_value(t, contains(outer, empty_at(8)), true)

	testing.expect_value(t, contains(outer, empty_at(1)), false)
	testing.expect_value(t, contains(outer, empty_at(9)), false)
	testing.expect_value(t, contains(outer, from_bounds(1, 5)), false)
	testing.expect_value(t, contains(outer, from_bounds(5, 9)), false)
	testing.expect_value(t, contains(from_bounds(3, 7), outer), false)

	testing.expect_value(t, contains(empty_at(5), empty_at(5)), true)
	testing.expect_value(t, contains(empty_at(5), from_bounds(5, 6)), false)

	testing.expect_value(t, contains(SPAN_NONE, outer), false)
	testing.expect_value(t, contains(outer, SPAN_NONE), false)
	testing.expect_value(t, contains(SPAN_NONE, SPAN_NONE), false)
	testing.expect_value(t, contains(inverted, from_bounds(3, 5)), false)
	testing.expect_value(t, contains(outer, inverted), false)

	// contains_offset matrix: non-empty span [2, 5)
	s := from_bounds(2, 5)
	testing.expect_value(t, contains_offset(s, 1), false)
	testing.expect_value(t, contains_offset(s, 2), true)
	testing.expect_value(t, contains_offset(s, 3), true)
	testing.expect_value(t, contains_offset(s, 4), true)
	testing.expect_value(t, contains_offset(s, 5), false)
	testing.expect_value(t, contains_offset(s, 6), false)

	testing.expect_value(t, contains_offset(s, 1, inclusive_end = true), false)
	testing.expect_value(t, contains_offset(s, 2, inclusive_end = true), true)
	testing.expect_value(t, contains_offset(s, 4, inclusive_end = true), true)
	testing.expect_value(t, contains_offset(s, 5, inclusive_end = true), true)
	testing.expect_value(t, contains_offset(s, 6, inclusive_end = true), false)

	// contains_offset matrix: empty span [5, 5)
	e := empty_at(5)
	testing.expect_value(t, contains_offset(e, 4), false)
	testing.expect_value(t, contains_offset(e, 5), false)
	testing.expect_value(t, contains_offset(e, 6), false)
	testing.expect_value(t, contains_offset(e, 4, inclusive_end = true), false)
	testing.expect_value(t, contains_offset(e, 5, inclusive_end = true), true)
	testing.expect_value(t, contains_offset(e, 6, inclusive_end = true), false)

	// contains_offset: SPAN_NONE and inverted
	testing.expect_value(t, contains_offset(SPAN_NONE, 0), false)
	testing.expect_value(t, contains_offset(SPAN_NONE, max(u32)), false)
	testing.expect_value(t, contains_offset(SPAN_NONE, max(u32), inclusive_end = true), false)
	testing.expect_value(t, contains_offset(inverted, 5), false)
	testing.expect_value(t, contains_offset(inverted, 5, inclusive_end = true), false)
}

@(test)
test_overlaps :: proc(t: ^testing.T) {
	// Disjoint
	testing.expect_value(t, overlaps(from_bounds(0, 5), from_bounds(6, 10)), false)
	testing.expect_value(t, overlaps(from_bounds(6, 10), from_bounds(0, 5)), false)

	// Adjacent half-open intervals do not overlap
	testing.expect_value(t, overlaps(from_bounds(0, 5), from_bounds(5, 10)), false)
	testing.expect_value(t, overlaps(from_bounds(5, 10), from_bounds(0, 5)), false)

	// Partial overlap
	testing.expect_value(t, overlaps(from_bounds(0, 6), from_bounds(5, 10)), true)
	testing.expect_value(t, overlaps(from_bounds(5, 10), from_bounds(0, 6)), true)

	// Identical and nested
	testing.expect_value(t, overlaps(from_bounds(2, 7), from_bounds(2, 7)), true)
	testing.expect_value(t, overlaps(from_bounds(0, 10), from_bounds(3, 7)), true)
	testing.expect_value(t, overlaps(from_bounds(3, 7), from_bounds(0, 10)), true)

	// Empty spans: boundary touches do not overlap; strictly interior point does
	testing.expect_value(t, overlaps(empty_at(5), empty_at(5)), false)
	testing.expect_value(t, overlaps(from_bounds(0, 10), empty_at(0)), false)
	testing.expect_value(t, overlaps(from_bounds(0, 10), empty_at(10)), false)
	testing.expect_value(t, overlaps(from_bounds(0, 10), empty_at(5)), true)
	testing.expect_value(t, overlaps(empty_at(5), from_bounds(0, 10)), true)

	// Invalid / SPAN_NONE
	inverted := from_bounds(10, 2)
	testing.expect_value(t, overlaps(SPAN_NONE, from_bounds(0, 10)), false)
	testing.expect_value(t, overlaps(from_bounds(0, 10), SPAN_NONE), false)
	testing.expect_value(t, overlaps(SPAN_NONE, SPAN_NONE), false)
	testing.expect_value(t, overlaps(inverted, from_bounds(0, 10)), false)
	testing.expect_value(t, overlaps(from_bounds(0, 10), inverted), false)
}

@(test)
test_merge :: proc(t: ^testing.T) {
	// Disjoint (ordered and reversed)
	testing.expect_value(t, merge(from_bounds(1, 4), from_bounds(8, 12)), from_bounds(1, 12))
	testing.expect_value(t, merge(from_bounds(8, 12), from_bounds(1, 4)), from_bounds(1, 12))

	// Overlapping and nested
	testing.expect_value(t, merge(from_bounds(2, 7), from_bounds(5, 10)), from_bounds(2, 10))
	testing.expect_value(t, merge(from_bounds(0, 20), from_bounds(4, 8)), from_bounds(0, 20))
	testing.expect_value(t, merge(from_bounds(4, 8), from_bounds(0, 20)), from_bounds(0, 20))

	// Empty with non-empty
	testing.expect_value(t, merge(empty_at(5), from_bounds(10, 12)), from_bounds(5, 12))

	// SPAN_NONE identity (left, right, both)
	s := from_bounds(3, 9)
	testing.expect_value(t, merge(SPAN_NONE, s), s)
	testing.expect_value(t, merge(s, SPAN_NONE), s)
	testing.expect_value(t, merge(SPAN_NONE, SPAN_NONE), SPAN_NONE)
}

@(test)
test_shift_and_unshift :: proc(t: ^testing.T) {
	// Embedded Svelte/Vue section round-trip (base_offset = 148)
	base :: u32(148)
	local := from_bounds(0, 12)
	host, ok := shift(local, base)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, host, from_bounds(148, 160))

	back, ok2 := unshift(host, base)
	testing.expect_value(t, ok2, true)
	testing.expect_value(t, back, local)

	// Empty span round-trip
	empty_local := empty_at(7)
	empty_host, ok3 := shift(empty_local, base)
	testing.expect_value(t, ok3, true)
	testing.expect_value(t, empty_host, empty_at(155))

	empty_back, ok4 := unshift(empty_host, base)
	testing.expect_value(t, ok4, true)
	testing.expect_value(t, empty_back, empty_local)

	// Zero offset identity
	same, ok5 := shift(local, 0)
	testing.expect_value(t, ok5, true)
	testing.expect_value(t, same, local)

	same_u, ok6 := unshift(local, 0)
	testing.expect_value(t, ok6, true)
	testing.expect_value(t, same_u, local)

	// SPAN_NONE preservation
	n1, nok1 := shift(SPAN_NONE, base)
	testing.expect_value(t, nok1, true)
	testing.expect_value(t, n1, SPAN_NONE)

	n2, nok2 := shift(SPAN_NONE, max(u32))
	testing.expect_value(t, nok2, true)
	testing.expect_value(t, n2, SPAN_NONE)

	n3, nok3 := unshift(SPAN_NONE, base)
	testing.expect_value(t, nok3, true)
	testing.expect_value(t, n3, SPAN_NONE)

	n4, nok4 := unshift(SPAN_NONE, max(u32))
	testing.expect_value(t, nok4, true)
	testing.expect_value(t, n4, SPAN_NONE)

	// Overflow near max(u32) (max valid coordinate is max(u32) - 1)
	max_valid := u32(max(u32) - 1)
	edge, ok_edge := shift(from_bounds(0, max_valid), 0)
	testing.expect_value(t, ok_edge, true)
	testing.expect_value(t, edge, from_bounds(0, max_valid))

	edge2, ok_edge2 := shift(from_bounds(max_valid - 9, max_valid - 4), 4)
	testing.expect_value(t, ok_edge2, true)
	testing.expect_value(t, edge2, from_bounds(max_valid - 5, max_valid))

	ov1, ov_ok1 := shift(from_bounds(0, max_valid), 1)
	testing.expect_value(t, ov_ok1, false)
	testing.expect_value(t, ov1, SPAN_NONE)

	ov2, ov_ok2 := shift(from_bounds(max_valid, max_valid), 1)
	testing.expect_value(t, ov_ok2, false)
	testing.expect_value(t, ov2, SPAN_NONE)

	ov3, ov_ok3 := shift(from_bounds(10, 20), max(u32))
	testing.expect_value(t, ov_ok3, false)
	testing.expect_value(t, ov3, SPAN_NONE)

	ov4, ov_ok4 := shift(from_bounds(max(u32), 0), 0)
	testing.expect_value(t, ov_ok4, false)
	testing.expect_value(t, ov4, SPAN_NONE)

	// Underflow in unshift
	uf1, uf_ok1 := unshift(from_bounds(147, 160), base)
	testing.expect_value(t, uf_ok1, false)
	testing.expect_value(t, uf1, SPAN_NONE)

	uf2, uf_ok2 := unshift(from_bounds(0, 10), 1)
	testing.expect_value(t, uf_ok2, false)
	testing.expect_value(t, uf2, SPAN_NONE)

	uf3, uf_ok3 := unshift(from_bounds(200, 100), base)
	testing.expect_value(t, uf_ok3, false)
	testing.expect_value(t, uf3, SPAN_NONE)
}

@(test)
test_slice :: proc(t: ^testing.T) {
	ascii := "const x = 42;"
	s, ok := slice(from_bounds(6, 7), ascii)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "x")

	// Empty slices at start, middle, end
	s, ok = slice(SPAN_EMPTY, ascii)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = slice(empty_at(5), ascii)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = slice(empty_at(u32(len(ascii))), ascii)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	// Full string
	s, ok = slice(from_bounds(0, u32(len(ascii))), ascii)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, ascii)

	// Empty input string
	s, ok = slice(SPAN_EMPTY, "")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = slice(from_bounds(0, 1), "")
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, "")

	// Multibyte UTF-8: 'h'(1) + 'é'(2) + "llo "(4) + '🦀'(4) = 11 bytes
	utf8 := "héllo 🦀"
	testing.expect_value(t, len(utf8), 11)

	s, ok = slice(from_bounds(1, 3), utf8)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "é")

	s, ok = slice(from_bounds(7, 11), utf8)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "🦀")

	s, ok = slice(from_bounds(0, 11), utf8)
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, utf8)

	// Out-of-bounds, inverted, SPAN_NONE
	s, ok = slice(from_bounds(7, 12), utf8)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, "")

	s, ok = slice(from_bounds(5, 2), ascii)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, "")

	s, ok = slice(SPAN_NONE, ascii)
	testing.expect_value(t, ok, false)
	testing.expect_value(t, s, "")
}

@(test)
test_as_u64_and_compare :: proc(t: ^testing.T) {
	// as_u64 packing & bijection
	testing.expect_value(t, as_u64(SPAN_EMPTY), u64(0))
	testing.expect_value(t, as_u64(SPAN_NONE), max(u64))
	testing.expect_value(
		t,
		as_u64(from_bounds(0x1234_5678, 0x9ABC_DEF0)),
		u64(0x9ABC_DEF0_1234_5678),
	)
	testing.expect(
		t,
		as_u64(from_bounds(1, 2)) != as_u64(from_bounds(2, 1)),
		"as_u64 must distinguish swapped bounds",
	)

	// compare strict weak ordering across sorted sequence
	ordered := [?]Span{
		from_bounds(0, 0),
		from_bounds(0, 5),
		from_bounds(0, 10),
		from_bounds(1, 1),
		from_bounds(1, 5),
		from_bounds(5, 5),
		from_bounds(5, 10),
		SPAN_NONE,
	}

	for i in 0 ..< len(ordered) {
		testing.expect_value(t, compare(ordered[i], ordered[i]), 0)
		for j in i + 1 ..< len(ordered) {
			testing.expect_value(t, compare(ordered[i], ordered[j]), -1)
			testing.expect_value(t, compare(ordered[j], ordered[i]), 1)
			testing.expect(
				t,
				as_u64(ordered[i]) != as_u64(ordered[j]),
				"distinct spans must map to distinct u64 values",
			)
		}
	}
}

@(test)
test_zero_allocations :: proc(t: ^testing.T) {
	text := "let x = 1;"
	prev := context.allocator
	context.allocator = runtime.panic_allocator()

	a := from_bounds(4, 5)
	b, ok_sized := sized(8, 1)
	e := empty_at(4)
	none := is_none(SPAN_NONE)
	valid := is_valid(a)
	empty := is_empty(e)
	n := length(a)
	c := contains(from_bounds(0, 10), a)
	co := contains_offset(a, 4, inclusive_end = true)
	ov := overlaps(a, from_bounds(0, 6))
	m := merge(a, b)
	sh, ok_sh := shift(m, 100)
	ush, ok_ush := unshift(sh, 100)
	packed := as_u64(ush)
	cmp := compare(a, b)
	sub, ok_sub := slice(a, text)
	id_none := source_id_is_none(SOURCE_ID_NONE)

	context.allocator = prev

	testing.expect_value(t, ok_sized, true)
	testing.expect_value(t, none, true)
	testing.expect_value(t, valid, true)
	testing.expect_value(t, empty, true)
	testing.expect_value(t, n, u32(1))
	testing.expect_value(t, c, true)
	testing.expect_value(t, co, true)
	testing.expect_value(t, ov, true)
	testing.expect_value(t, m, from_bounds(4, 9))
	testing.expect_value(t, ok_sh, true)
	testing.expect_value(t, ok_ush, true)
	testing.expect_value(t, ush, m)
	testing.expect_value(t, packed, (u64(9) << 32) | u64(4))
	testing.expect_value(t, cmp, -1)
	testing.expect_value(t, ok_sub, true)
	testing.expect_value(t, sub, "x")
	testing.expect_value(t, id_none, true)
}
