package str

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
test_ident_hashing_and_equality :: proc(t: ^testing.T) {
	// Empty ident invariants.
	testing.expect_value(t, ident_hash(nil), u32(0))
	testing.expect_value(t, ident_hash([]u8{}), u32(0))
	empty := ident_from_string("")
	testing.expect_value(t, empty, IDENT_EMPTY)
	testing.expect_value(t, ident_str(empty), "")
	testing.expect(t, ident_eq(empty, IDENT_EMPTY))

	// Deterministic non-zero hash across lengths: 1, 3, 4, 8, 16, 40 bytes.
	samples := [?]string{
		"x",
		"let",
		"eval",
		"function",
		"0123456789abcdef",
		"abcdefghijklmnopqrstuvwxyz0123456789ABCD",
	}
	expected_lens := [?]u32{1, 3, 4, 8, 16, 40}

	for i in 0 ..< len(samples) {
		s := samples[i]
		id1 := ident_from_string(s)
		id2 := ident_from_string(s)

		testing.expect_value(t, id1.len, expected_lens[i])
		testing.expect(t, id1.hash != 0)
		testing.expect_value(t, id1.hash, id2.hash)
		testing.expect_value(t, ident_str(id1), s)
		testing.expect(t, ident_eq(id1, id2))
	}

	// Same content in distinct memory buffers must compare equal.
	buf_a := [8]u8{'i', 'd', '_', 'a', 'l', 'p', 'h', 'a'}
	buf_b := [8]u8{'i', 'd', '_', 'a', 'l', 'p', 'h', 'a'}
	buf_c := [8]u8{'i', 'd', '_', 'a', 'l', 'p', 'h', 'b'}

	id_a := ident_from_string(string(buf_a[:]))
	id_b := ident_from_string(string(buf_b[:]))
	id_c := ident_from_string(string(buf_c[:]))

	testing.expect(t, id_a.data != id_b.data)
	testing.expect(t, ident_eq(id_a, id_b))
	testing.expect(t, !ident_eq(id_a, id_c))
	testing.expect(t, !ident_eq(id_a, empty))

	// Forced hash collision must still compare bytes.
	fake_collision := Ident{
		data = id_c.data,
		len  = id_c.len,
		hash = id_a.hash,
	}
	testing.expect(t, !ident_eq(id_a, fake_collision))
}

@(test)
test_interner_well_known_atoms :: proc(t: ^testing.T) {
	it: Interner
	err := interner_init(&it, {}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer interner_destroy(&it)

	Case :: struct {
		atom: Atom,
		text: string,
	}
	cases := [?]Case{
		{ATOM_EMPTY, ""},
		{ATOM_EVAL, "eval"},
		{ATOM_ARGUMENTS, "arguments"},
		{ATOM_DEFAULT, "default"},
		{ATOM_CONSTRUCTOR, "constructor"},
		{ATOM_PROTOTYPE, "prototype"},
		{ATOM_UNDEFINED, "undefined"},
		{ATOM_THIS, "this"},
		{ATOM_SUPER, "super"},
		{ATOM_ASYNC, "async"},
		{ATOM_AWAIT, "await"},
		{ATOM_YIELD, "yield"},
		{ATOM_OF, "of"},
		{ATOM_AS, "as"},
		{ATOM_FROM, "from"},
		{ATOM_TYPE, "type"},
		{ATOM_SATISFIES, "satisfies"},
		{ATOM_USING, "using"},
		{ATOM_GET, "get"},
		{ATOM_SET, "set"},
		{ATOM_STATIC, "static"},
		{ATOM_LET, "let"},
	}

	testing.expect_value(t, interner_len(&it), u32(len(cases)))

	for tc in cases {
		testing.expect_value(t, interner_str(&it, tc.atom), tc.text)
		testing.expect_value(t, ident_str(interner_ident(&it, tc.atom)), tc.text)

		looked_up, ok := interner_lookup(&it, tc.text)
		testing.expect(t, ok)
		testing.expect_value(t, looked_up, tc.atom)

		interned, ierr := interner_intern_slice(&it, tc.text)
		testing.expect_value(t, ierr, mem.Allocator_Error.None)
		testing.expect_value(t, interned, tc.atom)
	}

	// Out-of-bounds and ATOM_NONE queries return empty safely.
	testing.expect_value(t, interner_str(&it, ATOM_NONE), "")
	testing.expect_value(t, interner_str(&it, Atom(9999)), "")
	testing.expect_value(t, interner_ident(&it, ATOM_NONE), IDENT_EMPTY)
	testing.expect_value(t, interner_ident(&it, Atom(9999)), IDENT_EMPTY)

	missing, ok := interner_lookup(&it, "does_not_exist")
	testing.expect(t, !ok)
	testing.expect_value(t, missing, ATOM_NONE)
}

@(test)
test_interner_resize_stress_10000 :: proc(t: ^testing.T) {
	COUNT :: 10_000

	it: Interner
	err := interner_init(&it, {}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer interner_destroy(&it)

	base_len := interner_len(&it)
	atoms := make([]Atom, COUNT, context.allocator)
	defer delete(atoms, context.allocator)

	scratch: [32]u8
	for i in 0 ..< COUNT {
		name := fmt.bprintf(scratch[:], "ident_%d", i)
		atom, ierr := interner_intern_copy(&it, name)
		testing.expect_value(t, ierr, mem.Allocator_Error.None)
		testing.expect_value(t, atom, Atom(base_len + u32(i)))
		atoms[i] = atom
	}

	testing.expect_value(t, interner_len(&it), base_len + COUNT)

	// Re-verify every single atom survives multiple table resizes intact.
	for i in 0 ..< COUNT {
		name := fmt.bprintf(scratch[:], "ident_%d", i)
		looked_up, ok := interner_lookup(&it, name)
		testing.expect(t, ok)
		testing.expect_value(t, looked_up, atoms[i])
		testing.expect_value(t, interner_str(&it, atoms[i]), name)

		// Re-interning returns identical Atom without growing.
		again, aerr := interner_intern_copy(&it, name)
		testing.expect_value(t, aerr, mem.Allocator_Error.None)
		testing.expect_value(t, again, atoms[i])
	}

	testing.expect_value(t, interner_len(&it), base_len + COUNT)
}

@(test)
test_interner_zero_copy_and_cache_hit_zero_allocs :: proc(t: ^testing.T) {
	backing := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, backing, backing)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	// Scope context.allocator to panic_allocator to prove zero hidden context.allocator use.
	{
		context.allocator = runtime.panic_allocator()

		it: Interner
		err := interner_init(&it, {}, tracked)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		defer interner_destroy(&it)

		// 1. Zero-copy pointer identity for interner_intern_slice.
		src_buf := [12]u8{'z', 'e', 'r', 'o', '_', 'c', 'o', 'p', 'y', '_', 'i', 'd'}
		src_str := string(src_buf[:])
		slice_atom, serr := interner_intern_slice(&it, src_str)
		testing.expect_value(t, serr, mem.Allocator_Error.None)
		stored_id := interner_ident(&it, slice_atom)
		testing.expect(t, stored_id.data == raw_data(src_buf[:]))
		testing.expect_value(t, ident_str(stored_id), src_str)

		// 2. interner_intern_copy allocates on miss and stores an independent copy.
		tmp_buf := [10]u8{'c', 'o', 'p', 'i', 'e', 'd', '_', 's', 't', 'r'}
		tmp_str := string(tmp_buf[:])
		allocs_before_miss := track.total_allocation_count
		copy_atom, cerr := interner_intern_copy(&it, tmp_str)
		testing.expect_value(t, cerr, mem.Allocator_Error.None)
		testing.expect(t, track.total_allocation_count > allocs_before_miss)

		copied_id := interner_ident(&it, copy_atom)
		testing.expect(t, copied_id.data != raw_data(tmp_buf[:]))

		// Mutate caller stack buffer; interned copy must remain intact.
		tmp_buf[0] = 'X'
		testing.expect_value(t, interner_str(&it, copy_atom), "copied_str")

		// 3. Cache hits on interner_intern_copy MUST perform 0 allocations.
		allocs_before_hit := track.total_allocation_count
		bytes_before_hit := track.total_memory_allocated

		hit1, h1err := interner_intern_copy(&it, "copied_str")
		hit2, h2err := interner_intern_copy(&it, src_str)
		hit3, h3err := interner_intern_copy(&it, "constructor")
		hit4, h4err := interner_intern_copy(&it, "")

		testing.expect_value(t, h1err, mem.Allocator_Error.None)
		testing.expect_value(t, h2err, mem.Allocator_Error.None)
		testing.expect_value(t, h3err, mem.Allocator_Error.None)
		testing.expect_value(t, h4err, mem.Allocator_Error.None)
		testing.expect_value(t, hit1, copy_atom)
		testing.expect_value(t, hit2, slice_atom)
		testing.expect_value(t, hit3, ATOM_CONSTRUCTOR)
		testing.expect_value(t, hit4, ATOM_EMPTY)

		testing.expect_value(t, track.total_allocation_count, allocs_before_hit)
		testing.expect_value(t, track.total_memory_allocated, bytes_before_hit)

		// 4. Lookup also performs 0 allocations.
		found, ok := interner_lookup(&it, "copied_str")
		testing.expect(t, ok)
		testing.expect_value(t, found, copy_atom)
		testing.expect_value(t, track.total_allocation_count, allocs_before_hit)
	}

	// Verify 0 leaks and 0 bad frees after interner_destroy.
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_js_string_surrogate_pairing_and_empty_str :: proc(t: ^testing.T) {
	b: JS_String_Builder
	err := js_builder_init(&b, context.allocator, 16)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer js_builder_destroy(&b)

	// 0xD800 + "" + 0xDC00 must pair into U+10000 with has_lone_surrogate == false.
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xD800), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_str(&b, ""), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_js_str(&b, JS_String("")), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xDC00), mem.Allocator_Error.None)

	s, has_lone, ferr := js_builder_finish(&b)
	testing.expect_value(t, ferr, mem.Allocator_Error.None)
	testing.expect(t, !has_lone)
	testing.expect(t, !js_str_has_lone_surrogate(s))

	expected_bytes, expected_n := utf8.encode_rune(rune(0x10000))
	testing.expect_value(t, string(s), string(expected_bytes[:expected_n]))

	as_utf8, is_utf8 := js_str_as_utf8(s)
	testing.expect(t, is_utf8)
	testing.expect_value(t, as_utf8, string(expected_bytes[:expected_n]))
	testing.expect_value(t, js_str_len_utf16(s), u32(2))

	// Reversed surrogates: 0xDC00 + 0xD800 -> two lone surrogates (6 WTF-8 bytes, 2 UTF-16 units).
	js_builder_reset(&b)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xDC00), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xD800), mem.Allocator_Error.None)

	rev, rev_lone, rerr := js_builder_finish(&b)
	testing.expect_value(t, rerr, mem.Allocator_Error.None)
	testing.expect(t, rev_lone)
	testing.expect(t, js_str_has_lone_surrogate(rev))
	testing.expect_value(t, len(rev), 6)
	testing.expect_value(t, js_str_len_utf16(rev), u32(2))

	_, rev_utf8 := js_str_as_utf8(rev)
	testing.expect(t, !rev_utf8)

	// Verify exact canonical WTF-8 byte encoding of 0xDC00 followed by 0xD800.
	rev_bytes := transmute([]u8)rev
	testing.expect_value(t, rev_bytes[0], u8(0xED))
	testing.expect_value(t, rev_bytes[1], u8(0xB0))
	testing.expect_value(t, rev_bytes[2], u8(0x80))
	testing.expect_value(t, rev_bytes[3], u8(0xED))
	testing.expect_value(t, rev_bytes[4], u8(0xA0))
	testing.expect_value(t, rev_bytes[5], u8(0x80))

	// Two consecutive leads followed by a trail: first lead is lone, second pairs with trail.
	js_builder_reset(&b)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xD800), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xD83D), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xDE00), mem.Allocator_Error.None)

	s2, lone2, err2 := js_builder_finish(&b)
	testing.expect_value(t, err2, mem.Allocator_Error.None)
	testing.expect(t, lone2)
	testing.expect(t, js_str_has_lone_surrogate(s2))
	testing.expect_value(t, len(s2), 3 + 4)
	testing.expect_value(t, js_str_len_utf16(s2), u32(3))
}

@(test)
test_js_string_push_js_str_boundary_repair :: proc(t: ^testing.T) {
	// Construct standalone lone lead (0xD83D) and lone trail (0xDE00) JS_Strings.
	lead_b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&lead_b, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&lead_b)
	testing.expect_value(t, js_builder_push_code_unit(&lead_b, 0xD83D), mem.Allocator_Error.None)
	lead_js, lead_lone, lead_err := js_builder_finish(&lead_b)
	testing.expect_value(t, lead_err, mem.Allocator_Error.None)
	testing.expect(t, lead_lone)

	trail_b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&trail_b, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&trail_b)
	testing.expect_value(t, js_builder_push_code_unit(&trail_b, 0xDE00), mem.Allocator_Error.None)
	trail_js, trail_lone, trail_err := js_builder_finish(&trail_b)
	testing.expect_value(t, trail_err, mem.Allocator_Error.None)
	testing.expect(t, trail_lone)

	// 1. Pure boundary repair: lead + trail -> "😀" with has_lone_surrogate == false.
	out: JS_String_Builder
	testing.expect_value(t, js_builder_init(&out, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&out)

	testing.expect_value(t, js_builder_push_js_str(&out, lead_js), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_js_str(&out, trail_js), mem.Allocator_Error.None)

	repaired, rep_lone, rep_err := js_builder_finish_clone(&out, context.allocator)
	testing.expect_value(t, rep_err, mem.Allocator_Error.None)
	defer delete(string(repaired), context.allocator)

	testing.expect(t, !rep_lone)
	testing.expect(t, !js_str_has_lone_surrogate(repaired))
	testing.expect_value(t, string(repaired), "😀")
	testing.expect_value(t, js_str_len_utf16(repaired), u32(2))

	// 2. Interior lone surrogate must keep has_lone_surrogate == true even when boundary repairs!
	// Part A: "\uDC01\uD83D", Part B: "\uDE00!" -> "\uDC01😀!" (has_lone_surrogate == true).
	part_a_b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&part_a_b, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&part_a_b)
	testing.expect_value(t, js_builder_push_code_unit(&part_a_b, 0xDC01), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&part_a_b, 0xD83D), mem.Allocator_Error.None)
	part_a, _, pa_err := js_builder_finish(&part_a_b)
	testing.expect_value(t, pa_err, mem.Allocator_Error.None)

	part_b_b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&part_b_b, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&part_b_b)
	testing.expect_value(t, js_builder_push_code_unit(&part_b_b, 0xDE00), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_byte(&part_b_b, '!'), mem.Allocator_Error.None)
	part_b, _, pb_err := js_builder_finish(&part_b_b)
	testing.expect_value(t, pb_err, mem.Allocator_Error.None)

	js_builder_reset(&out)
	testing.expect_value(t, js_builder_push_js_str(&out, part_a), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_js_str(&out, part_b), mem.Allocator_Error.None)

	combined, comb_lone, comb_err := js_builder_finish(&out)
	testing.expect_value(t, comb_err, mem.Allocator_Error.None)
	testing.expect(t, comb_lone)
	testing.expect(t, js_str_has_lone_surrogate(combined))
	// 3 bytes (0xDC01) + 4 bytes (😀) + 1 byte (!) = 8 bytes; 1 + 2 + 1 = 4 UTF-16 units.
	testing.expect_value(t, len(combined), 8)
	testing.expect_value(t, js_str_len_utf16(combined), u32(4))

	// 3. Trailing lone surrogate in second part also sets has_lone_surrogate == true.
	js_builder_reset(&out)
	testing.expect_value(t, js_builder_push_js_str(&out, lead_js), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_js_str(&out, part_a), mem.Allocator_Error.None)
	// lead (0xD83D) + trail (0xDC01) repairs, then trailing lead (0xD83D) flushes as lone.
	comb2, comb2_lone, comb2_err := js_builder_finish(&out)
	testing.expect_value(t, comb2_err, mem.Allocator_Error.None)
	testing.expect(t, comb2_lone)
	testing.expect(t, js_str_has_lone_surrogate(comb2))
	testing.expect_value(t, js_str_len_utf16(comb2), u32(3))
}

@(test)
test_js_string_len_utf16_and_write_escaped :: proc(t: ^testing.T) {
	// UTF-16 lengths across ASCII (short & >8B SWAR path), BMP, emoji, and lone surrogates.
	testing.expect_value(t, js_str_len_utf16(JS_String("")), u32(0))
	testing.expect_value(t, js_str_len_utf16(JS_String("hello")), u32(5))
	testing.expect_value(t, js_str_len_utf16(JS_String("0123456789abcdef_long_ascii")), u32(27))
	testing.expect_value(t, js_str_len_utf16(JS_String("café")), u32(4))
	testing.expect_value(t, js_str_len_utf16(JS_String("日本語")), u32(3))
	testing.expect_value(t, js_str_len_utf16(JS_String("😀🚀")), u32(4))

	// Build a mixed JS_String containing quotes, backslash, control chars, UTF-8, emoji, and lone surrogates.
	b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&b, context.allocator), mem.Allocator_Error.None)
	defer js_builder_destroy(&b)

	testing.expect_value(t, js_builder_push_str(&b, "a\"b\\c\n\r\t\b\f"), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_byte(&b, 0x00), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_byte(&b, 0x1F), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_byte(&b, 0x7F), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_rune(&b, '😀'), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xD800), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_byte(&b, 'z'), mem.Allocator_Error.None)
	testing.expect_value(t, js_builder_push_code_unit(&b, 0xDFFF), mem.Allocator_Error.None)

	js, has_lone, ferr := js_builder_finish(&b)
	testing.expect_value(t, ferr, mem.Allocator_Error.None)
	testing.expect(t, has_lone)
	// 10 ASCII + 3 control + 2 (emoji) + 1 (0xD800) + 1 ('z') + 1 (0xDFFF) = 18 UTF-16 units.
	testing.expect_value(t, js_str_len_utf16(js), u32(18))

	sb: strings.Builder
	_, sb_err := strings.builder_init(&sb, context.allocator)
	testing.expect_value(t, sb_err, mem.Allocator_Error.None)
	defer strings.builder_destroy(&sb)

	w_err := js_str_write_escaped(strings.to_writer(&sb), js)
	testing.expect_value(t, w_err, nil)

	escaped := strings.to_string(sb)
	testing.expect(t, utf8.valid_string(escaped))
	testing.expect_value(
		t,
		escaped,
		`a\"b\\c\n\r\t\b\f\u0000\u001F\u007F😀\uD800z\uDFFF`,
	)
}

@(test)
test_js_string_surrogate_adjacent_scalars_and_explicit_allocator :: proc(t: ^testing.T) {
	backing := context.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, backing, backing)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	{
		context.allocator = runtime.panic_allocator()

		b: JS_String_Builder
		testing.expect_value(t, js_builder_init(&b, tracked, 8), mem.Allocator_Error.None)
		defer js_builder_destroy(&b)

		// U+D7FF (0xED 0x9F 0xBF) and U+E000 (0xEE 0x80 0x80) immediately bracket the surrogate range.
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xD7FF), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xE000), mem.Allocator_Error.None)
		// Max supplementary pair: 0xDBFF + 0xDFFF -> U+10FFFF.
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xDBFF), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xDFFF), mem.Allocator_Error.None)

		s, has_lone, ferr := js_builder_finish_clone(&b, tracked)
		testing.expect_value(t, ferr, mem.Allocator_Error.None)
		defer delete(string(s), tracked)

		testing.expect(t, !has_lone)
		testing.expect(t, !js_str_has_lone_surrogate(s))
		as_utf8, ok := js_str_as_utf8(s)
		testing.expect(t, ok)
		testing.expect(t, utf8.valid_string(as_utf8))
		// 1 (U+D7FF) + 1 (U+E000) + 2 (U+10FFFF) = 4 UTF-16 code units.
		testing.expect_value(t, js_str_len_utf16(s), u32(4))

		// Verify chained push_js_str with middle string both starting with trail and ending with lead.
		mid_b: JS_String_Builder
		testing.expect_value(t, js_builder_init(&mid_b, tracked), mem.Allocator_Error.None)
		defer js_builder_destroy(&mid_b)
		testing.expect_value(t, js_builder_push_code_unit(&mid_b, 0xDE00), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_code_unit(&mid_b, 0xD83D), mem.Allocator_Error.None)
		mid_js, mid_lone, mid_err := js_builder_finish(&mid_b)
		testing.expect_value(t, mid_err, mem.Allocator_Error.None)
		testing.expect(t, mid_lone)

		js_builder_reset(&b)
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xD83D), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_js_str(&b, mid_js), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xDE01), mem.Allocator_Error.None)

		chained, ch_lone, ch_err := js_builder_finish(&b)
		testing.expect_value(t, ch_err, mem.Allocator_Error.None)
		testing.expect(t, !ch_lone)
		testing.expect(t, !js_str_has_lone_surrogate(chained))
		testing.expect_value(t, string(chained), "😀😁")
		testing.expect_value(t, js_str_len_utf16(chained), u32(4))
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_ident_hash_lengths_0_to_32_and_bit_sensitivity :: proc(t: ^testing.T) {
	// Length 0 must return 0.
	testing.expect_value(t, ident_hash(nil), u32(0))
	testing.expect_value(t, ident_hash([]u8{}), u32(0))

	base_buf: [32]u8
	copy_buf: [32]u8
	mut_buf: [32]u8
	for i in 0 ..< 32 {
		base_buf[i] = u8('a' + (i % 26))
	}

	// Exhaustively test every length 1..=32 across 1..3, 4..7, 8..16, and >16 hash/eq paths.
	for n in 1 ..= 32 {
		src := base_buf[:n]
		copy(copy_buf[:n], src)
		dst := copy_buf[:n]

		h1 := ident_hash(src)
		h2 := ident_hash(dst)
		testing.expect(t, h1 != 0)
		testing.expect_value(t, h1, h2)

		id1 := ident_from_string(string(src))
		id2 := ident_from_string(string(dst))
		testing.expect_value(t, id1.len, u32(n))
		testing.expect_value(t, id1.hash, h1)
		testing.expect(t, ident_eq(id1, id2))

		// Single-bit flip sensitivity at first, middle, and last byte positions.
		positions := [3]int{0, n / 2, n - 1}
		for pos in positions {
			for bit in u8(0) ..< 8 {
				copy(mut_buf[:n], src)
				mut_buf[pos] ~= (u8(1) << bit)
				mut_slice := mut_buf[:n]

				hm := ident_hash(mut_slice)
				testing.expect(t, hm != 0)
				testing.expectf(
					t,
					hm != h1,
					"ident_hash collision on single-bit flip: len=%d pos=%d bit=%d hash=0x%08x",
					n,
					pos,
					bit,
					h1,
				)

				// Forced-hash equality check must also reject the single-bit mismatch.
				forced := Ident{
					data = raw_data(mut_slice),
					len  = u32(n),
					hash = h1,
				}
				testing.expectf(
					t,
					!ident_eq(id1, forced),
					"ident_eq missed byte difference: len=%d pos=%d bit=%d",
					n,
					pos,
					bit,
				)
			}
		}
	}

	// Repeated-character strings of lengths 1..=20 must hash distinctly despite overlapping head/tail loads.
	same_buf: [20]u8
	for i in 0 ..< len(same_buf) {
		same_buf[i] = 'a'
	}
	seen_hashes: [20]u32
	for n in 1 ..= 20 {
		h := ident_hash(same_buf[:n])
		testing.expect(t, h != 0)
		for prev in 0 ..< (n - 1) {
			testing.expectf(
				t,
				h != seen_hashes[prev],
				"ident_hash collision between 'a'*%d and 'a'*%d (0x%08x)",
				n,
				prev + 1,
				h,
			)
		}
		seen_hashes[n - 1] = h
	}
}

@(test)
test_well_known_atom_precomputed_hashes_match :: proc(t: ^testing.T) {
	#assert(len(WELL_KNOWN_ATOM_STRINGS) == len(WELL_KNOWN_ATOM_HASHES))

	for i in 0 ..< len(WELL_KNOWN_ATOM_STRINGS) {
		s := WELL_KNOWN_ATOM_STRINGS[i]
		computed := ident_hash(transmute([]u8)s)
		when ODIN_ENDIAN == .Little {
			testing.expect_value(t, WELL_KNOWN_ATOM_HASHES[i], computed)
		}
		testing.expect(t, computed != 0)
	}

	// Verify interner_init with non-default initial_cap also seeds every well-known atom identically.
	it: Interner
	err := interner_init(&it, Interner_Options{initial_cap = 256}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer interner_destroy(&it)

	for i in 0 ..< len(WELL_KNOWN_ATOM_STRINGS) {
		s := WELL_KNOWN_ATOM_STRINGS[i]
		atom, ok := interner_lookup(&it, s)
		testing.expect(t, ok)
		testing.expect_value(t, atom, Atom(i + 1))
		testing.expect_value(t, interner_ident(&it, atom).hash, ident_hash(transmute([]u8)s))
	}
}

@(test)
test_js_string_simd_chunk_boundaries :: proc(t: ^testing.T) {
	// Pure ASCII across 0..=40 bytes (exercising scalar, 8B SWAR, and 16B SIMD loops).
	ascii_buf: [40]u8
	for i in 0 ..< len(ascii_buf) {
		ascii_buf[i] = u8('a' + (i % 26))
	}
	for n in 0 ..= 40 {
		js := JS_String(string(ascii_buf[:n]))
		testing.expect_value(t, js_str_len_utf16(js), u32(n))
		testing.expect(t, !js_str_has_lone_surrogate(js))
	}

	b: JS_String_Builder
	testing.expect_value(t, js_builder_init(&b, context.allocator, 64), mem.Allocator_Error.None)
	defer js_builder_destroy(&b)

	// Multi-byte UTF-8 sequences (2B, 3B, 4B emoji) straddling 16-byte SIMD chunk boundaries.
	offsets := [?]int{0, 12, 13, 14, 15, 16, 17, 30, 31, 32}
	for prefix_len in offsets {
		// 4-byte emoji (2 UTF-16 units) + trailing ASCII after boundary.
		js_builder_reset(&b)
		testing.expect_value(t, js_builder_push_str(&b, string(ascii_buf[:prefix_len])), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_rune(&b, '😀'), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_str(&b, "é日!"), mem.Allocator_Error.None)
		s, has_lone, ferr := js_builder_finish(&b)
		testing.expect_value(t, ferr, mem.Allocator_Error.None)
		testing.expect(t, !has_lone)
		testing.expect(t, !js_str_has_lone_surrogate(s))
		// prefix_len + 2 (emoji) + 1 ('é') + 1 ('日') + 1 ('!')
		testing.expect_value(t, js_str_len_utf16(s), u32(prefix_len + 5))

		// Valid U+D7FF (0xED 0x9F 0xBF) at boundary must NOT false-positive as lone surrogate.
		js_builder_reset(&b)
		testing.expect_value(t, js_builder_push_str(&b, string(ascii_buf[:prefix_len])), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_code_unit(&b, 0xD7FF), mem.Allocator_Error.None)
		testing.expect_value(t, js_builder_push_str(&b, "ok"), mem.Allocator_Error.None)
		valid_ed, valid_lone, verr := js_builder_finish(&b)
		testing.expect_value(t, verr, mem.Allocator_Error.None)
		testing.expect(t, !valid_lone)
		testing.expect(t, !js_str_has_lone_surrogate(valid_ed))
		testing.expect_value(t, js_str_len_utf16(valid_ed), u32(prefix_len + 3))

		// Lone lead (0xD800) and lone trail (0xDFFF) at every boundary offset must be detected.
		for unit in ([2]u16{0xD800, 0xDFFF}) {
			js_builder_reset(&b)
			testing.expect_value(t, js_builder_push_str(&b, string(ascii_buf[:prefix_len])), mem.Allocator_Error.None)
			testing.expect_value(t, js_builder_push_code_unit(&b, unit), mem.Allocator_Error.None)
			testing.expect_value(t, js_builder_push_str(&b, "z"), mem.Allocator_Error.None)
			lone_s, lone_flag, lerr := js_builder_finish(&b)
			testing.expect_value(t, lerr, mem.Allocator_Error.None)
			testing.expect(t, lone_flag)
			testing.expect(t, js_str_has_lone_surrogate(lone_s))
			testing.expect_value(t, js_str_len_utf16(lone_s), u32(prefix_len + 2))
		}
	}
}

@(test)
test_interner_copy_geometric_growth :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	{
		it: Interner
		testing.expect_value(t, interner_init(&it, {}, tracked), mem.Allocator_Error.None)
		defer interner_destroy(&it)

		buf: [32]u8
		prev_owned_cap := cap(it.owned_copies)
		owned_resizes := 0
		prev_entries_cap := cap(it.entries)
		entries_resizes := 0

		COUNT :: 10_000
		for i in 0 ..< COUNT {
			s := fmt.bprintf(buf[:], "tpl_sym_%d", i)
			a, err := interner_intern_copy(&it, s)
			testing.expect_value(t, err, mem.Allocator_Error.None)
			testing.expect_value(t, interner_str(&it, a), s)

			if cap(it.owned_copies) != prev_owned_cap {
				owned_resizes += 1
				prev_owned_cap = cap(it.owned_copies)
			}
			if cap(it.entries) != prev_entries_cap {
				entries_resizes += 1
				prev_entries_cap = cap(it.entries)
			}
		}

		// Geometric doubling over 10,000 items takes O(log2 N) (~11-15) resizes, never O(N).
		testing.expectf(t, owned_resizes <= 20, "owned_copies resized %d times (expected geometric growth)", owned_resizes)
		testing.expectf(t, entries_resizes <= 20, "entries resized %d times (expected geometric growth)", entries_resizes)
		testing.expect(t, cap(it.owned_copies) >= COUNT)
		testing.expect(t, cap(it.entries) >= COUNT)

		// Verify lookup hits and exact round-trip for boundary items.
		a0, ok0 := interner_lookup(&it, "tpl_sym_0")
		a_last, ok_last := interner_lookup(&it, "tpl_sym_9999")
		testing.expect(t, ok0 && ok_last)
		testing.expect_value(t, interner_str(&it, a0), "tpl_sym_0")
		testing.expect_value(t, interner_str(&it, a_last), "tpl_sym_9999")
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

