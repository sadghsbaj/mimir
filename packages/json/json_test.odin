package mimir_json

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	return a
}

@(private = "file")
make_test_bag :: proc(t: ^testing.T, a: ^arena.Arena) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, arena.allocator(a))
	testing.expect_value(t, err, mem.Allocator_Error.None)
	return bag
}

@(private = "file")
expect_has_code :: proc(t: ^testing.T, bag: ^diag.Diag_Bag, code: diag.Diag_Code) {
	found := false
	for d in bag.items {
		if d.code == code {
			found = true
			break
		}
	}
	testing.expectf(t, found, "expected diagnostic code %d in bag (got %d items)", u16(code), len(bag.items))
}

// =============================================================================
// 1. All Value Kinds & Zero-Alloc Query API
// =============================================================================

@(test)
test_value_kinds_and_queries :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src := `{
		"null_v": null,
		"true_v": true,
		"false_v": false,
		"int_v": 42,
		"neg_int_v": -9001,
		"float_v": 3.14159,
		"str_v": "hello world",
		"empty_str": "",
		"empty_arr": [],
		"empty_obj": {},
		"arr": [1, "two", true, null, {"nested": [10, 20.5]}],
		"deep": {"a": {"b": {"c": "leaf"}}}
	}`

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, res.doc != nil && res.doc.has_root, "expected valid root")

	root, obj_ok := value_object(&res.doc.root)
	testing.expect_value(t, obj_ok, true)

	// Null
	m_null, ok := object_get(root, "null_v")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, value_is_null(&m_null.value), true)
	testing.expect_value(t, object_has_key(root, "null_v"), true)
	testing.expect_value(t, object_has_key(root, "missing"), false)

	// Booleans
	bv, ok_b := object_get_bool(root, "true_v")
	testing.expect_value(t, ok_b, true)
	testing.expect_value(t, bv, true)

	bv, ok_b = object_get_bool(root, "false_v")
	testing.expect_value(t, ok_b, true)
	testing.expect_value(t, bv, false)

	// Numbers
	iv, ok_i := object_get_int(root, "int_v")
	testing.expect_value(t, ok_i, true)
	testing.expect_value(t, iv, i64(42))

	iv, ok_i = object_get_int(root, "neg_int_v")
	testing.expect_value(t, ok_i, true)
	testing.expect_value(t, iv, i64(-9001))

	fv, ok_f := object_get_float(root, "float_v")
	testing.expect_value(t, ok_f, true)
	testing.expect(t, math.abs(fv - 3.14159) < 1e-12, "float_v mismatch")

	// value_number / object_get_number works on BOTH Int and Float
	nv, ok_n := object_get_number(root, "int_v")
	testing.expect_value(t, ok_n, true)
	testing.expect_value(t, nv, f64(42))

	nv, ok_n = object_get_number(root, "float_v")
	testing.expect_value(t, ok_n, true)
	testing.expect(t, math.abs(nv - 3.14159) < 1e-12, "number mismatch")

	// Kind mismatch returns false
	_, wrong := object_get_int(root, "float_v")
	testing.expect_value(t, wrong, false)
	_, wrong = object_get_float(root, "int_v")
	testing.expect_value(t, wrong, false)
	_, wrong = object_get_string(root, "int_v")
	testing.expect_value(t, wrong, false)

	// Strings
	sv, ok_s := object_get_string(root, "str_v")
	testing.expect_value(t, ok_s, true)
	testing.expect_value(t, sv, "hello world")

	sv, ok_s = object_get_string(root, "empty_str")
	testing.expect_value(t, ok_s, true)
	testing.expect_value(t, sv, "")

	// Empty containers
	arr, ok_a := object_get_array(root, "empty_arr")
	testing.expect_value(t, ok_a, true)
	testing.expect_value(t, len(arr), 0)

	eo, ok_eo := object_get_object(root, "empty_obj")
	testing.expect_value(t, ok_eo, true)
	testing.expect_value(t, len(eo.members), 0)

	// Array indexing & bounds
	arr, ok_a = object_get_array(root, "arr")
	testing.expect_value(t, ok_a, true)
	testing.expect_value(t, len(arr), 5)

	e0, e0_ok := array_get(arr, 0)
	testing.expect_value(t, e0_ok, true)
	e0_i, _ := value_int(e0)
	testing.expect_value(t, e0_i, i64(1))

	_, oob_neg := array_get(arr, -1)
	testing.expect_value(t, oob_neg, false)
	_, oob_hi := array_get(arr, 5)
	testing.expect_value(t, oob_hi, false)

	// Deep path traversal
	leaf, leaf_ok := object_get_path(root, "deep", "a", "b", "c")
	testing.expect_value(t, leaf_ok, true)
	leaf_s, _ := value_string(leaf)
	testing.expect_value(t, leaf_s, "leaf")

	_, miss_ok := object_get_path(root, "deep", "a", "missing")
	testing.expect_value(t, miss_ok, false)

	// Nil safety
	testing.expect_value(t, value_span(nil), sp.SPAN_NONE)
	testing.expect_value(t, value_is_null(nil), false)
	testing.expect_value(t, is_json_diag_code(DIAG_M_JSON_UNEXPECTED_CHAR), true)
	testing.expect_value(t, is_json_diag_code(DIAG_M_JSON_ERROR_LIMIT), true)
	testing.expect_value(t, is_json_diag_code(diag.DIAG_NONE), false)
}

// =============================================================================
// 2. Strings, Escapes, UTF-16 Surrogates, UTF-8 Validation & SIMD Boundaries
// =============================================================================

@(test)
test_strings_escapes_and_surrogates :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src := `{
		"escapes": "\"\\\/\b\f\n\r\t",
		"bmp": "\u0041\u03B1\u4E2D\u0000",
		"pair": "\uD83D\uDE00\uD834\uDd1e\uDBFF\uDFFF",
		"utf8": "héllo 🌍 日本語",
		"del": "a` + "\x7f" + `b",
		"s15": "123456789012345",
		"s16": "1234567890123456",
		"s17": "12345678901234567",
		"s32": "12345678901234567890123456789012",
		"s33": "123456789012345678901234567890123"
	}`

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	root, _ := value_object(&res.doc.root)

	s, ok := object_get_string(root, "escapes")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\"\\/\x08\x0c\n\r\t")

	// Check Escaped flag
	m_esc, _ := object_get(root, "escapes")
	testing.expect(t, .Escaped in m_esc.value.flags, "expected .Escaped flag on escaped string")

	m_plain, _ := object_get(root, "s16")
	testing.expect(t, .Escaped not_in m_plain.value.flags, "unescaped string should not have .Escaped flag")

	s, _ = object_get_string(root, "bmp")
	testing.expect_value(t, s, "A\u03B1\u4E2D\x00")

	s, _ = object_get_string(root, "pair")
	testing.expect_value(t, s, "\U0001F600\U0001D11E\U0010FFFF")

	s, _ = object_get_string(root, "utf8")
	testing.expect_value(t, s, "héllo 🌍 日本語")

	s, _ = object_get_string(root, "del")
	testing.expect_value(t, s, "a\x7fb")

	s, _ = object_get_string(root, "s15")
	testing.expect_value(t, len(s), 15)
	s, _ = object_get_string(root, "s16")
	testing.expect_value(t, len(s), 16)
	s, _ = object_get_string(root, "s17")
	testing.expect_value(t, len(s), 17)
	s, _ = object_get_string(root, "s32")
	testing.expect_value(t, len(s), 32)
	s, _ = object_get_string(root, "s33")
	testing.expect_value(t, len(s), 33)

	// Long escaped string (> 512 bytes) to exercise heap spill in Str_Buf
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `"`)
	for _ in 0 ..< 60 {
		strings.write_string(&sb, `abcdefghij\n`)
	}
	strings.write_string(&sb, `"`)
	long_res := parse_string(&a, strings.to_string(sb), &bag)
	testing.expect_value(t, long_res.has_errors, false)
	long_s, long_ok := value_string(&long_res.doc.root)
	testing.expect_value(t, long_ok, true)
	testing.expect_value(t, len(long_s), 60 * 11)
}

@(test)
test_lone_surrogates_and_invalid_strings :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Strict mode rejects lone surrogates
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `"\uD800"`, &bag, JSON_OPTIONS_STRICT)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_LONE_SURROGATE)
	}
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `"\uDFFF"`, &bag, JSON_OPTIONS_STRICT)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_LONE_SURROGATE)
	}
	// Permissive lone surrogates emit U+FFFD replacement
	{
		bag := make_test_bag(t, &a)
		opts := Parse_Options{allow_lone_surrogates = true}
		res := parse_string(&a, `["\uD800", "\uDC00", "\uD800\uD83D\uDE00"]`, &bag, opts)
		testing.expect_value(t, res.has_errors, false)
		arr, _ := value_array(&res.doc.root)
		s0, _ := value_string(&arr[0])
		s1, _ := value_string(&arr[1])
		s2, _ := value_string(&arr[2])
		testing.expect_value(t, s0, "\uFFFD")
		testing.expect_value(t, s1, "\uFFFD")
		testing.expect_value(t, s2, "\uFFFD\U0001F600")
	}

	// Invalid UTF-8, unescaped control chars, invalid escapes
	Invalid_Case :: struct {
		src:  string,
		code: diag.Diag_Code,
	}
	cases := [?]Invalid_Case{
		{src = `"unterminated`, code = DIAG_M_JSON_UNTERMINATED_STRING},
		{src = "\"ctrl\x01char\"", code = DIAG_M_JSON_INVALID_CONTROL_CHAR},
		{src = "\"tab\tchar\"", code = DIAG_M_JSON_INVALID_CONTROL_CHAR},
		{src = `"\x20"`, code = DIAG_M_JSON_INVALID_ESCAPE},
		{src = `"\u123G"`, code = DIAG_M_JSON_INVALID_UNICODE_ESCAPE},
		{src = `"\u12"`, code = DIAG_M_JSON_INVALID_UNICODE_ESCAPE},
		{src = "\"\xff\"", code = DIAG_M_JSON_INVALID_UTF8},
		{src = "\"\xc0\xaf\"", code = DIAG_M_JSON_INVALID_UTF8},
		{src = "\"\xed\xa0\x80\"", code = DIAG_M_JSON_INVALID_UTF8},
		{src = "\"\xf4\x90\x80\x80\"", code = DIAG_M_JSON_INVALID_UTF8},
	}
	for c in cases {
		bag := make_test_bag(t, &a)
		res := parse_string(&a, c.src, &bag)
		testing.expectf(t, res.has_errors, "expected error for %q", c.src)
		expect_has_code(t, &bag, c.code)
	}
}

// =============================================================================
// 3. Numbers (-0, i64.min/max, Clinger fast path, extreme floats, overflow)
// =============================================================================

@(test)
test_numbers_comprehensive :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src := `{
		"zero": 0,
		"neg_zero": -0,
		"neg_zero_f": -0.0,
		"i64_max": 9223372036854775807,
		"i64_min": -9223372036854775808,
		"u64_big": 9223372036854775808,
		"clinger_pos": 1.25e+10,
		"clinger_neg": -123456789.012345,
		"exp_large": 1.7976931348623157e+308,
		"subnormal": 5e-324,
		"underflow": 1e-400,
		"neg_underflow": -1e-400
	}`

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	root, _ := value_object(&res.doc.root)

	z, ok := object_get_int(root, "zero")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, z, i64(0))

	// -0 preserves IEEE 754 negative zero bit
	nz, ok_nz := object_get_float(root, "neg_zero")
	testing.expect_value(t, ok_nz, true)
	testing.expect_value(t, nz, f64(0.0))
	testing.expect_value(t, math.sign_bit(nz), true)
	m_nz, _ := object_get(root, "neg_zero")
	testing.expect(t, .Negative_Zero in m_nz.value.flags, "expected .Negative_Zero flag")

	nzf, ok_nzf := object_get_float(root, "neg_zero_f")
	testing.expect_value(t, ok_nzf, true)
	testing.expect_value(t, math.sign_bit(nzf), true)

	imax, ok_max := object_get_int(root, "i64_max")
	testing.expect_value(t, ok_max, true)
	testing.expect_value(t, imax, max(i64))

	imin, ok_min := object_get_int(root, "i64_min")
	testing.expect_value(t, ok_min, true)
	testing.expect_value(t, imin, min(i64))

	// i64.max + 1 promotes to Float cleanly
	big_f, ok_big := object_get_float(root, "u64_big")
	testing.expect_value(t, ok_big, true)
	testing.expect_value(t, big_f, 9223372036854775808.0)

	cp, _ := object_get_float(root, "clinger_pos")
	testing.expect_value(t, cp, 1.25e+10)

	cn, _ := object_get_float(root, "clinger_neg")
	testing.expect(t, math.abs(cn - (-123456789.012345)) < 1e-9, "clinger_neg mismatch")

	el, _ := object_get_float(root, "exp_large")
	testing.expect_value(t, el, 1.7976931348623157e+308)

	sub, _ := object_get_float(root, "subnormal")
	testing.expect_value(t, sub, 5e-324)

	uf, _ := object_get_float(root, "underflow")
	testing.expect_value(t, uf, 0.0)
	testing.expect_value(t, math.sign_bit(uf), false)

	nuf, _ := object_get_float(root, "neg_underflow")
	testing.expect_value(t, nuf, 0.0)
	testing.expect_value(t, math.sign_bit(nuf), true)

	// Overflow emits DIAG_M_JSON_NUMBER_OVERFLOW
	for ovf in ([?]string{"1e309", "-1e309", "1e99999999"}) {
		ov_bag := make_test_bag(t, &a)
		ov_res := parse_string(&a, ovf, &ov_bag)
		testing.expectf(t, ov_res.has_errors, "expected overflow error for %s", ovf)
		expect_has_code(t, &ov_bag, DIAG_M_JSON_NUMBER_OVERFLOW)
	}

	// Invalid number syntax
	for bad in ([?]string{"01", "-01", "1.", ".5", "+1", "1e", "1e+", "-"}) {
		nbag := make_test_bag(t, &a)
		nres := parse_string(&a, bad, &nbag)
		testing.expectf(t, nres.has_errors, "expected invalid number error for %s", bad)
	}
}

// =============================================================================
// 4. JSONC Comments, Trailing Commas, Retained Comment Spans
// =============================================================================

@(test)
test_jsonc_comments_and_trailing_commas :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src := `// top line comment
{
  /* block comment */
  "a": [1, 2, /* inner */ ],
  "b": true, // inline note
}
/* footer */`

	// Strict mode rejects comments
	strict_res := parse_string(&a, src, &bag, JSON_OPTIONS_STRICT)
	testing.expect_value(t, strict_res.has_errors, true)

	// JSONC mode with retain_comments accepts and records exact comment spans
	jbag := make_test_bag(t, &a)
	opts := JSON_OPTIONS_JSONC
	opts.retain_comments = true
	res := parse_string(&a, src, &jbag, opts)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(jbag.items), 0)
	testing.expect_value(t, len(res.doc.comments), 5)

	// Verify exact comment kinds & slices
	testing.expect_value(t, res.doc.comments[0].kind, Comment_Kind.Line)
	c0, _ := sp.slice(res.doc.comments[0].content_span, src)
	testing.expect_value(t, c0, " top line comment")

	testing.expect_value(t, res.doc.comments[1].kind, Comment_Kind.Block)
	c1, _ := sp.slice(res.doc.comments[1].content_span, src)
	testing.expect_value(t, c1, " block comment ")

	testing.expect_value(t, res.doc.comments[2].kind, Comment_Kind.Block)
	c2, _ := sp.slice(res.doc.comments[2].content_span, src)
	testing.expect_value(t, c2, " inner ")

	testing.expect_value(t, res.doc.comments[3].kind, Comment_Kind.Line)
	c3, _ := sp.slice(res.doc.comments[3].content_span, src)
	testing.expect_value(t, c3, " inline note")

	testing.expect_value(t, res.doc.comments[4].kind, Comment_Kind.Block)
	c4, _ := sp.slice(res.doc.comments[4].content_span, src)
	testing.expect_value(t, c4, " footer ")

	// Verify .Has_Trailing_Comma flags
	testing.expect(t, .Has_Trailing_Comma in res.doc.root.flags, "root object should record trailing comma")
	root, _ := value_object(&res.doc.root)
	m_a, _ := object_get(root, "a")
	testing.expect(t, .Has_Trailing_Comma in m_a.value.flags, "array should record trailing comma")

	// Unterminated block comment fails cleanly
	ubag := make_test_bag(t, &a)
	ures := parse_string(&a, `/* unterminated`, &ubag, JSON_OPTIONS_JSONC)
	testing.expect_value(t, ures.has_errors, true)
	expect_has_code(t, &ubag, DIAG_M_JSON_UNTERMINATED_COMMENT)
}

// =============================================================================
// 5. Duplicate Keys (Allow Last-Write-Wins vs Reject with .Prev_Decl Label)
// =============================================================================

@(test)
test_duplicate_keys_small_and_large_objects :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Small object (< 16 members): default allows & last-write-wins
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `{"x": 1, "y": 2, "x": 99}`, &bag)
		testing.expect_value(t, res.has_errors, false)
		root, _ := value_object(&res.doc.root)
		testing.expect_value(t, len(root.members), 3)
		testing.expect_value(t, len(root._index), 0)
		xv, ok := object_get_int(root, "x")
		testing.expect_value(t, ok, true)
		testing.expect_value(t, xv, i64(99))
	}

	// Small object with reject_duplicate_keys: emits DIAG_M_JSON_DUPLICATE_KEY + .Prev_Decl
	{
		bag := make_test_bag(t, &a)
		src := `{"x": 1, "y": 2, "x": 99}`
		opts := Parse_Options{reject_duplicate_keys = true}
		res := parse_string(&a, src, &bag, opts)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_DUPLICATE_KEY)
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, len(bag.items[0].labels), 1)
		testing.expect_value(t, bag.items[0].labels[0].kind, diag.Label_Kind.Prev_Decl)
		prev_s, _ := sp.slice(bag.items[0].labels[0].span, src)
		testing.expect_value(t, prev_s, `"x"`)
		testing.expect_value(t, bag.items[0].labels[0].span, sp.from_bounds(1, 4))
		testing.expect_value(t, bag.items[0].span, sp.from_bounds(17, 20))
	}

	// Large object (>= 16 members, triggers FNV-1a open-addressing index)
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "{")
	for i in 0 ..< 40 {
		fmt.sbprintf(&sb, `"key_%d": %d,`, i, i)
	}
	strings.write_string(&sb, `"key_5": 777}`)
	large_src := strings.to_string(sb)

	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, large_src, &bag)
		testing.expect_value(t, res.has_errors, false)
		root, _ := value_object(&res.doc.root)
		testing.expect_value(t, len(root.members), 41)
		testing.expect(t, len(root._index) >= 64, "expected FNV-1a index for large object")
		v5, ok5 := object_get_int(root, "key_5")
		testing.expect_value(t, ok5, true)
		testing.expect_value(t, v5, i64(777))
		v39, ok39 := object_get_int(root, "key_39")
		testing.expect_value(t, ok39, true)
		testing.expect_value(t, v39, i64(39))
	}

	{
		bag := make_test_bag(t, &a)
		opts := Parse_Options{reject_duplicate_keys = true}
		res := parse_string(&a, large_src, &bag, opts)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_DUPLICATE_KEY)
		testing.expect_value(t, len(bag.items[0].labels), 1)
		testing.expect_value(t, bag.items[0].labels[0].kind, diag.Label_Kind.Prev_Decl)
	}
}

// =============================================================================
// 6. Host base_offset Span Shifting & UTF-8 BOM
// =============================================================================

@(test)
test_base_offset_and_bom :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	// Embedded JSONC slice starting at host offset 1000 with leading UTF-8 BOM.
	src := "\xEF\xBB\xBF// note\n{\"k\": 123}"
	desc := source.Source_Descriptor{base_offset = 1000}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "embedded.jsonc", src, desc)
	testing.expect_value(t, sf_err, nil)

	opts := JSON_OPTIONS_JSONC
	opts.retain_comments = true
	res := parse(&a, &sf, &bag, opts)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, res.doc.span, sp.from_bounds(1000, 1000 + u32(len(src))))

	// Comment starts immediately after 3-byte BOM at 1003..1010
	testing.expect_value(t, len(res.doc.comments), 1)
	testing.expect_value(t, res.doc.comments[0].span, sp.from_bounds(1003, 1010))
	testing.expect_value(t, res.doc.comments[0].content_span, sp.from_bounds(1005, 1010))

	// Object starts after "\n" at 1011
	root, _ := value_object(&res.doc.root)
	testing.expect_value(t, root.span, sp.from_bounds(1011, 1000 + u32(len(src))))
	m, _ := object_get(root, "k")
	testing.expect_value(t, m.key_span, sp.from_bounds(1012, 1015))
	testing.expect_value(t, m.value.span, sp.from_bounds(1017, 1020))

	// With disallow_bom = true, BOM is rejected
	bom_bag := make_test_bag(t, &a)
	bom_res := parse_string(&a, "\xEF\xBB\xBF{}", &bom_bag, Parse_Options{disallow_bom = true})
	testing.expect_value(t, bom_res.has_errors, true)
	expect_has_code(t, &bom_bag, DIAG_M_JSON_UNEXPECTED_CHAR)
}

// =============================================================================
// 7. Error Recovery, max_depth, max_errors
// =============================================================================

@(test)
test_error_recovery_and_limits :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Error recovery preserves valid sibling values
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `[1, tru, 3, "ok"]`, &bag)
		testing.expect_value(t, res.has_errors, true)
		arr, ok := value_array(&res.doc.root)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, len(arr), 3)
		v0, _ := value_int(&arr[0])
		v1, _ := value_int(&arr[1])
		v2, _ := value_string(&arr[2])
		testing.expect_value(t, v0, i64(1))
		testing.expect_value(t, v1, i64(3))
		testing.expect_value(t, v2, "ok")
	}

	// max_depth guard
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `[[[[[[1]]]]]]`, &bag, Parse_Options{max_depth = 4})
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_DEPTH_LIMIT)
	}

	// max_errors guard
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, `[a, b, c, d, e, f, g]`, &bag, Parse_Options{max_errors = 3})
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_ERROR_LIMIT)
		testing.expect_value(t, len(bag.items), 4) // 3 errors + 1 fatal error_limit
	}
}

// =============================================================================
// 8. Zero Implicit Allocator Proof (runtime.panic_allocator) & Tight 4 KiB OOM
// =============================================================================

@(test)
test_zero_implicit_allocator_and_tight_oom :: proc(t: ^testing.T) {
	// Prove parse + query never touch context.allocator.
	{
		a := make_test_arena(t)
		defer arena.destroy(&a)
		bag := make_test_bag(t, &a)

		src := `// comment
		{"a": [1, 2.5, "hello\nworld", "\uD83D\uDE00", true, false, null], "b": {"c": -0}}`
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "panic.jsonc", src, {})

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer { context.allocator = prev_alloc }

		opts := JSON_OPTIONS_JSONC
		opts.retain_comments = true
		res := parse(&a, &sf, &bag, opts)
		testing.expect_value(t, res.has_errors, false)
		root, _ := value_object(&res.doc.root)
		arr, _ := object_get_array(root, "a")
		testing.expect_value(t, len(arr), 7)
		s, _ := value_string(&arr[2])
		testing.expect_value(t, s, "hello\nworld")
	}

	// Tight 4 KiB Static_VM arena OOM test: must report oom_hit cleanly with DIAG_X_ENGINE_OOM.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "[")
		for i in 0 ..< 500 {
			if i > 0 {
				strings.write_string(&sb, ",")
			}
			fmt.sbprintf(&sb, `{{"k_%d": "val_%d", "n": %d}}`, i, i, i)
		}
		strings.write_string(&sb, "]")
		big := strings.to_string(sb)

		tight: arena.Arena
		err := arena.init(&tight, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 4 * mem.Kilobyte,
			commit_size  = 4 * mem.Kilobyte,
		})
		testing.expect_value(t, err, nil)
		defer arena.destroy(&tight)

		diag_arena := make_test_arena(t)
		defer arena.destroy(&diag_arena)
		bag := make_test_bag(t, &diag_arena)

		res := parse_string(&tight, big, &bag)
		testing.expect_value(t, res.oom_hit, true)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, diag.DIAG_X_ENGINE_OOM)
	}
}

// =============================================================================
// 9. Deterministic 500-Case PRNG Fuzzer (Zero Panics, Crashes, or Leaks)
// =============================================================================

@(private = "file")
xorshift64 :: proc "contextless" (state: ^u64) -> u64 {
	x := state^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	state^ = x
	return x
}

@(test)
test_deterministic_prng_fuzzer :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	alphabet := `{}[],:"'\/bfnrtu0123456789.-+eE truefalsnull/*#` + "\n\r\t\x00\x01\x7f\x80\xc2\xed\xf4\xff"
	seeds := [?]string{
		`{"a":[1,2,3],"b":"hello\uD83D\uDE00"}`,
		`[true, false, null, -0, 1e-308, 9223372036854775807]`,
		`/* c */ {"x": 1, // line` + "\n" + `"y": [1, 2, ],}`,
		`"\uD800\uDC00\u1234\n\t\"\\"`,
	}

	rng: u64 = 0x5EED_CAFE_BEEF_1234
	buf: [512]u8

	for case_idx in 0 ..< 500 {
		n: int
		mode := case_idx % 4
		if mode == 0 {
			// Pure random bytes from JSON + invalid UTF-8 alphabet.
			n = int(xorshift64(&rng) % 160)
			for j in 0 ..< n {
				buf[j] = alphabet[int(xorshift64(&rng) % u64(len(alphabet)))]
			}
		} else if mode == 1 {
			// Mutated valid seed.
			seed := seeds[int(xorshift64(&rng) % u64(len(seeds)))]
			n = min(len(seed), len(buf))
			copy(buf[:n], seed[:n])
			mutations := 1 + int(xorshift64(&rng) % 6)
			for _ in 0 ..< mutations {
				if n == 0 {
					break
				}
				pos := int(xorshift64(&rng) % u64(n))
				buf[pos] = alphabet[int(xorshift64(&rng) % u64(len(alphabet)))]
			}
		} else if mode == 2 {
			// Deeply nested brackets/braces + random tail.
			depth := 1 + int(xorshift64(&rng) % 200)
			for j in 0 ..< depth {
				buf[j] = '[' if (xorshift64(&rng) & 1) == 0 else '{'
			}
			n = depth
		} else {
			// Random escape & number soup.
			n = int(xorshift64(&rng) % 128)
			buf[0] = '"' if n > 0 else '0'
			for j in 1 ..< n {
				buf[j] = alphabet[int(xorshift64(&rng) % u64(len(alphabet)))]
			}
		}

		arena.reset(&a)
		bag := make_test_bag(t, &a)
		opts := Parse_Options{
			allow_comments        = (case_idx & 1) != 0,
			allow_trailing_commas = (case_idx & 2) != 0,
			reject_duplicate_keys = (case_idx & 4) != 0,
			retain_comments       = (case_idx & 8) != 0,
			allow_lone_surrogates = (case_idx & 16) != 0,
			max_depth             = 64,
			max_errors            = 16,
		}
		res := parse_string(&a, string(buf[:n]), &bag, opts)
		testing.expect(t, !res.oom_hit, "fuzzer should not OOM on 1 MiB growing arena")
	}
}

// =============================================================================
// 10. Hardening Regressions (Depth Ceiling, Span Bounds, Recovery OOM, Clinger, P2 #15)
// =============================================================================

@(test)
test_max_depth_hard_ceiling :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Deeply nested arrays exceeding MAX_ALLOWED_DEPTH with opts.max_depth = 100_000 must clamp safely.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 2000 {
			strings.write_byte(&sb, '[')
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< 2000 {
			strings.write_byte(&sb, ']')
		}

		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{max_depth = 100_000})
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		expect_has_code(t, &bag, DIAG_M_JSON_DEPTH_LIMIT)
	}

	// Deeply nested objects exceeding MAX_ALLOWED_DEPTH with opts.max_depth = 100_000 must clamp safely.
	{
		arena.reset(&a)
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 1500 {
			strings.write_string(&sb, `{"a":`)
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< 1500 {
			strings.write_byte(&sb, '}')
		}

		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{max_depth = 100_000})
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		expect_has_code(t, &bag, DIAG_M_JSON_DEPTH_LIMIT)
	}
}

@(test)
test_high_base_offset_span_bounds :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Exact maximum valid end: base_offset + len("{}") == max(u32) - 1.
	{
		bag := make_test_bag(t, &a)
		src := "{}"
		base := max(u32) - 3
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "hi_ok.json", src, source.Source_Descriptor{
			base_offset = base,
		})
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag)
		testing.expect_value(t, res.has_errors, false)
		testing.expect(t, res.doc != nil && res.doc.has_root, "expected valid root at max valid base_offset")
		testing.expect_value(t, res.doc.span, sp.from_bounds(base, max(u32) - 1))
		testing.expect_value(t, sp.is_none(res.doc.span), false)
	}

	// base_offset + len(src) == max(u32) (would touch SPAN_NONE) -> rejected cleanly.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		src := "{}"
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "hi_none.json", src, source.Source_Descriptor{
			base_offset = max(u32) - 2,
		})
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect(t, res.doc == nil, "expected nil doc on span overflow")
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, sp.is_none(bag.items[0].span), false)
	}

	// base_offset + len(src) wraps past max(u32) -> rejected cleanly without u32 wraparound.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		src := `{"k": 1234567890}`
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "hi_wrap.json", src, source.Source_Descriptor{
			base_offset = max(u32) - 5,
		})
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect(t, res.doc == nil, "expected nil doc on base_offset wraparound")
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, sp.is_none(bag.items[0].span), false)
	}

	// base_offset == max(u32) even with empty input -> rejected cleanly (no SPAN_NONE).
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "hi_max.json", "", source.Source_Descriptor{
			base_offset = max(u32),
		})
		testing.expect_value(t, sf_err, nil)

		res := parse(&a, &sf, &bag)
		testing.expect_value(t, res.has_errors, true)
		testing.expect(t, res.doc == nil, "expected nil doc when base_offset == max(u32)")
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, sp.is_none(bag.items[0].span), false)
	}
}

@(test)
test_recover_to_delim_stops_on_comment_oom :: proc(t: ^testing.T) {
	// Build malformed array where recover_to_delim skips hundreds of comments while retain_comments is on.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "[@ ")
	for i in 0 ..< 400 {
		fmt.sbprintf(&sb, "/* comment %d */ ", i)
	}
	strings.write_string(&sb, ", 1, @, 2]")
	src := strings.to_string(sb)

	tight: arena.Arena
	err := arena.init(&tight, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Kilobyte,
		commit_size  = 4 * mem.Kilobyte,
	})
	testing.expect_value(t, err, nil)
	defer arena.destroy(&tight)

	diag_arena := make_test_arena(t)
	defer arena.destroy(&diag_arena)
	bag := make_test_bag(t, &diag_arena)

	opts := JSON_OPTIONS_JSONC
	opts.retain_comments = true
	res := parse_string(&tight, src, &bag, opts)
	testing.expect_value(t, res.oom_hit, true)
	testing.expect_value(t, res.has_errors, true)
	expect_has_code(t, &bag, diag.DIAG_X_ENGINE_OOM)
	// Must stop right after the initial '@' error + OOM without continuing to the second '@' after ','.
	testing.expect_value(t, len(bag.items), 2)
}

@(test)
test_clinger_geojson_floats_bit_exact :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	samples := [?]string{
		"-122.41941550000001",
		"-122.4194155000001",
		"-122.41941550000000",
		"-122.4194155",
		"37.77492950000000",
		"37.77492950000001",
		"-82.41941550000001",
		"900719925474099.2",
		"900719925474099.3",
		"9007199254740992.0000",
		"9007199254740992.0001",
		"90071992547409.02",
		"0.0000000000000000000005",
		"1.5000000000000000000000",
		"1.23e+30",
		"9e+37",
		"9.007199254740992e+22",
		"-1.234567890123456e-10",
		"0.0000000000000001234567890123456",
		"1.482910e+4",
	}

	for s in samples {
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, s, &bag)
		testing.expectf(t, !res.has_errors, "unexpected error parsing %q", s)
		got, ok := value_float(&res.doc.root)
		testing.expectf(t, ok, "expected float for %q", s)

		expected, std_ok := strconv.parse_f64(s)
		testing.expectf(t, std_ok, "strconv.parse_f64 failed on %q", s)
		testing.expectf(
			t,
			transmute(u64)got == transmute(u64)expected,
			"bit mismatch for %q: got 0x%016x (%.17g), expected 0x%016x (%.17g)",
			s,
			transmute(u64)got,
			got,
			transmute(u64)expected,
			expected,
		)
	}
}

@(test)
test_unicode_escape_span_clamp_and_escaped_invalid_utf8_key :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// \uXXXX error span must never cross closing '"' or EOF.
	{
		bag := make_test_bag(t, &a)
		src := `["\u12", 1]`
		res := parse_string(&a, src, &bag)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_INVALID_UNICODE_ESCAPE)
		err_slice, ok := sp.slice(bag.items[0].span, src)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, err_slice, `\u12`)
	}
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		src := `"\uD800\u12"`
		res := parse_string(&a, src, &bag)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_INVALID_UNICODE_ESCAPE)
		err_slice, ok := sp.slice(bag.items[0].span, src)
		testing.expect_value(t, ok, true)
		testing.expect_value(t, err_slice, `\u12`)
	}

	// Escaped key with invalid UTF-8 must not leak invalid raw bytes into Member.key.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		src := "{\"a\\n\xff\": 1}"
		res := parse_string(&a, src, &bag)
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_JSON_INVALID_UTF8)
		root, obj_ok := value_object(&res.doc.root)
		testing.expect_value(t, obj_ok, true)
		testing.expect_value(t, len(root.members), 1)
		_, key_valid := validate_utf8_strict(transmute([]u8)root.members[0].key)
		testing.expect_value(t, key_valid, true)
		testing.expect_value(t, root.members[0].key, "")
	}
}

@(test)
test_seeded_object_hash_randomization_and_high_key_count :: proc(t: ^testing.T) {
	a: arena.Arena
	init_err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&a)

	// Build a high-key-count JSON object (5,000 keys).
	KEY_COUNT :: 5_000
	sb := strings.builder_make(0, KEY_COUNT * 24, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< KEY_COUNT {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `"key_%05d":%d`, i, i)
	}
	strings.write_byte(&sb, '}')
	src := strings.to_string(sb)

	// 1. Parse twice on the exact same reset arena and verify distinct non-zero hash seeds.
	t0 := time.tick_now()
	res1 := parse_string(&a, src)
	parse_elapsed := time.tick_since(t0)
	testing.expect_value(t, res1.has_errors, false)
	testing.expect_value(t, res1.oom_hit, false)
	obj1, ok1 := value_object(&res1.doc.root)
	testing.expect_value(t, ok1, true)
	testing.expect_value(t, len(obj1.members), KEY_COUNT)
	testing.expect(t, len(obj1._index) >= KEY_COUNT * 2)
	seed1 := obj1._hash_seed
	testing.expect(t, seed1 != 0)

	limit := 400 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 100 * time.Millisecond
	testing.expectf(t, parse_elapsed < limit, "high-key-count JSON object parse too slow: %v (limit %v)", parse_elapsed, limit)

	// Query every key via seeded hash index.
	key_buf: [32]u8
	for i in 0 ..< KEY_COUNT {
		k := fmt.bprintf(key_buf[:], "key_%05d", i)
		val, fok := object_get_int(obj1, k)
		testing.expect_value(t, fok, true)
		testing.expect_value(t, val, i64(i))
	}
	testing.expect_value(t, object_has_key(obj1, "key_nonexistent"), false)

	arena.reset(&a)
	res2 := parse_string(&a, src)
	testing.expect_value(t, res2.has_errors, false)
	obj2, ok2 := value_object(&res2.doc.root)
	testing.expect_value(t, ok2, true)
	seed2 := obj2._hash_seed
	testing.expect(t, seed2 != 0)
	testing.expectf(t, seed1 != seed2, "expected distinct hash seeds across parses, both were 0x%016x", seed1)
	testing.expect(t, hash_string_seeded("key_00001", seed1) != hash_string_seeded("key_00001", seed2))

	// 2. Verify strict duplicate-key detection uses seeded hashing cleanly at high key count.
	strings.pop_byte(&sb) // remove '}'
	strings.write_string(&sb, `,"key_02500":99999}`)
	dup_src := strings.to_string(sb)

	arena.reset(&a)
	bag := make_test_bag(t, &a)
	opts := Parse_Options{reject_duplicate_keys = true}
	t1 := time.tick_now()
	res3 := parse_string(&a, dup_src, &bag, opts)
	dup_elapsed := time.tick_since(t1)

	testing.expect_value(t, res3.has_errors, true)
	testing.expect_value(t, res3.oom_hit, false)
	expect_has_code(t, &bag, DIAG_M_JSON_DUPLICATE_KEY)
	testing.expectf(t, dup_elapsed < limit, "reject_duplicate_keys high-key-count parse too slow: %v (limit %v)", dup_elapsed, limit)

	obj3, ok3 := value_object(&res3.doc.root)
	testing.expect_value(t, ok3, true)
	testing.expect(t, obj3._hash_seed != 0)
	testing.expect(t, obj3._hash_seed != seed2)
	// Last-write-wins lookup on duplicate key still resolves cleanly.
	v_dup, v_dup_ok := object_get_int(obj3, "key_02500")
	testing.expect_value(t, v_dup_ok, true)
	testing.expect_value(t, v_dup, i64(99999))
}
