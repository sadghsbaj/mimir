package mimir_toml

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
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
// 1. Strings (Basic, Multi-Line Basic, Literal, Multi-Line Literal)
// =============================================================================

@(test)
test_strings_valid :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"basic = \"hello world\"\n" +
		"escapes = \"\\b\\t\\n\\f\\r\\\"\\\\\"\n" +
		"unicode = \"\\u0041\\u03B1\\U0001F600\"\n" +
		"empty_basic = \"\"\n" +
		"lit = 'C:\\Users\\nodejs\\templates'\n" +
		"empty_lit = ''\n" +
		"ml_basic = \"\"\"\n" +
		"Roses are red\n" +
		"Violets are blue\"\"\"\n" +
		"ml_basic_crlf = \"\"\"\r\n" +
		"line1\r\n" +
		"line2\"\"\"\n" +
		"ml_trim = \"\"\"\n" +
		"The quick brown \\\n" +
		"\n" +
		"  fox jumps over \\\n" +
		"    the lazy dog.\"\"\"\n" +
		"ml_quotes_4 = \"\"\"\"foo\"\"\"\"\n" +
		"ml_quotes_5 = \"\"\"\"\"foo\"\"\"\"\"\n" +
		"ml_empty = \"\"\"\"\"\"\n" +
		"ml_one_q = \"\"\"\"\"\"\"\n" +
		"ml_two_q = \"\"\"\"\"\"\"\"\n" +
		"ml_inner_q = \"\"\"Here are two \"\" quotes\"\"\"\n" +
		"ml_lit = '''\n" +
		"The first newline is\n" +
		"trimmed in raw strings.\\n'''\n" +
		"ml_lit_q = ''''here''s' '''''\n"

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	root := res.doc.root
	s, ok := table_get_string(root, "basic")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "hello world")

	s, ok = table_get_string(root, "escapes")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\x08\t\n\x0c\r\"\\")

	s, ok = table_get_string(root, "unicode")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "A\u03B1\U0001F600")

	s, ok = table_get_string(root, "empty_basic")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = table_get_string(root, "lit")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, `C:\Users\nodejs\templates`)

	s, ok = table_get_string(root, "empty_lit")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = table_get_string(root, "ml_basic")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "Roses are red\nViolets are blue")

	s, ok = table_get_string(root, "ml_basic_crlf")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "line1\r\nline2")

	s, ok = table_get_string(root, "ml_trim")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "The quick brown fox jumps over the lazy dog.")

	s, ok = table_get_string(root, "ml_quotes_4")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\"foo\"")

	s, ok = table_get_string(root, "ml_quotes_5")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\"\"foo\"\"")

	s, ok = table_get_string(root, "ml_empty")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "")

	s, ok = table_get_string(root, "ml_one_q")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\"")

	s, ok = table_get_string(root, "ml_two_q")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "\"\"")

	s, ok = table_get_string(root, "ml_inner_q")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "Here are two \"\" quotes")

	s, ok = table_get_string(root, "ml_lit")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "The first newline is\ntrimmed in raw strings.\\n")

	s, ok = table_get_string(root, "ml_lit_q")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, s, "'here''s' ''")
}

@(test)
test_strings_invalid :: proc(t: ^testing.T) {
	Case :: struct {
		src:  string,
		code: diag.Diag_Code,
	}

	cases := [?]Case{
		{src = "a = \"unterminated\n", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = 'unterminated\n", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = \"\"\"unterminated", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = '''unterminated", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = \"bad \\x20\"", code = DIAG_M_INVALID_ESCAPE},
		{src = "a = \"bad \\'\"", code = DIAG_M_INVALID_ESCAPE},
		{src = "a = \"bad \\a\"", code = DIAG_M_INVALID_ESCAPE},
		{src = "a = \"\\uD800\"", code = DIAG_M_INVALID_UNICODE_ESCAPE},
		{src = "a = \"\\uDFFF\"", code = DIAG_M_INVALID_UNICODE_ESCAPE},
		{src = "a = \"\\U00110000\"", code = DIAG_M_INVALID_UNICODE_ESCAPE},
		{src = "a = \"\\u123\"", code = DIAG_M_INVALID_UNICODE_ESCAPE},
		{src = "a = \"\\u123G\"", code = DIAG_M_INVALID_UNICODE_ESCAPE},
		{src = "a = \"\"\"\"\"\"\"\"\"", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = '''''''''", code = DIAG_M_UNTERMINATED_STRING},
		{src = "a = \"ctrl\x07char\"", code = DIAG_M_INVALID_CONTROL_CHAR},
		{src = "a = \"del\x7fchar\"", code = DIAG_M_INVALID_CONTROL_CHAR},
		{src = "a = 'ctrl\x00char'", code = DIAG_M_INVALID_CONTROL_CHAR},
		{src = "a = \"\"\"bad \\ a\"\"\"", code = DIAG_M_INVALID_ESCAPE},
		{src = "a = \"\"\"bare\rcr\"\"\"", code = DIAG_M_INVALID_CONTROL_CHAR},
		{src = "a = \"bad\xffutf8\"", code = DIAG_M_INVALID_UTF8},
	}

	for c in cases {
		a := make_test_arena(t)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, c.src, &bag)
		testing.expectf(t, res.has_errors, "expected error for: %q", c.src)
		expect_has_code(t, &bag, c.code)
		arena.destroy(&a)
	}
}

// =============================================================================
// 2. Numbers (Integers & Floats)
// =============================================================================

@(test)
test_numbers_valid :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"i_zero = 0\n" +
		"i_pzero = +0\n" +
		"i_nzero = -0\n" +
		"i_pos = +99\n" +
		"i_neg = -17\n" +
		"i_us = 1_000_000\n" +
		"i_max = 9223372036854775807\n" +
		"i_min = -9223372036854775808\n" +
		"i_hex = 0xDEADBEEF\n" +
		"i_hex_us = 0xdead_beef\n" +
		"i_hex_lz = 0x00ff\n" +
		"i_oct = 0o01234567\n" +
		"i_bin = 0b1101_0110\n" +
		"f1 = +1.0\n" +
		"f2 = 3.1415\n" +
		"f3 = -0.01\n" +
		"f4 = 5e+22\n" +
		"f5 = 1e06\n" +
		"f6 = -2E-2\n" +
		"f7 = 6.626e-34\n" +
		"f8 = 224_617.445_991_228\n" +
		"f_zero = 0.0\n" +
		"f_nzero = -0.0\n" +
		"f_inf = inf\n" +
		"f_pinf = +inf\n" +
		"f_ninf = -inf\n" +
		"f_nan = nan\n" +
		"f_pnan = +nan\n" +
		"f_nnan = -nan\n"

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	root := res.doc.root

	iv, ok := table_get_int(root, "i_zero")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0))

	iv, ok = table_get_int(root, "i_pzero")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0))

	iv, ok = table_get_int(root, "i_nzero")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0))

	iv, ok = table_get_int(root, "i_pos")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(99))

	iv, ok = table_get_int(root, "i_neg")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(-17))

	iv, ok = table_get_int(root, "i_us")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(1_000_000))

	iv, ok = table_get_int(root, "i_max")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, max(i64))

	iv, ok = table_get_int(root, "i_min")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, min(i64))

	iv, ok = table_get_int(root, "i_hex")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0xDEADBEEF))

	iv, ok = table_get_int(root, "i_hex_us")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0xdeadbeef))

	iv, ok = table_get_int(root, "i_hex_lz")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0xff))

	iv, ok = table_get_int(root, "i_oct")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0o01234567))

	iv, ok = table_get_int(root, "i_bin")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, iv, i64(0b11010110))

	fv, fok := table_get_float(root, "f2")
	testing.expect_value(t, fok, true)
	testing.expect(t, math.abs(fv - 3.1415) < 1e-12)

	fv, fok = table_get_float(root, "f5")
	testing.expect_value(t, fok, true)
	testing.expect_value(t, fv, 1e6)

	fv, fok = table_get_float(root, "f8")
	testing.expect_value(t, fok, true)
	testing.expect(t, math.abs(fv - 224617.445991228) < 1e-9)

	fv, fok = table_get_float(root, "f_inf")
	testing.expect_value(t, fok, true)
	testing.expect(t, math.is_inf(fv, 1))

	fv, fok = table_get_float(root, "f_pinf")
	testing.expect_value(t, fok, true)
	testing.expect(t, math.is_inf(fv, 1))

	fv, fok = table_get_float(root, "f_ninf")
	testing.expect_value(t, fok, true)
	testing.expect(t, math.is_inf(fv, -1))

	for k in ([3]string{"f_nan", "f_pnan", "f_nnan"}) {
		nv, nok := table_get_float(root, k)
		testing.expect_value(t, nok, true)
		testing.expect(t, math.is_nan(nv))
	}
}

@(test)
test_numbers_invalid :: proc(t: ^testing.T) {
	Case :: struct {
		src:  string,
		code: diag.Diag_Code,
	}

	cases := [?]Case{
		{src = "a = 00", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 01", code = DIAG_M_INVALID_NUMBER},
		{src = "a = +01", code = DIAG_M_INVALID_NUMBER},
		{src = "a = -01", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0_0", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1__2", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1_", code = DIAG_M_INVALID_NUMBER},
		{src = "a = +_1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = +0x1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = -0x1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = +0o7", code = DIAG_M_INVALID_NUMBER},
		{src = "a = -0b1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0X1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0O7", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0B1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0x_1", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0x1_", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0b102", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0o78", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 9223372036854775808", code = DIAG_M_INTEGER_OVERFLOW},
		{src = "a = -9223372036854775809", code = DIAG_M_INTEGER_OVERFLOW},
		{src = "a = 0x8000000000000000", code = DIAG_M_INTEGER_OVERFLOW},
		{src = "a = 01.5", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 0_0.5", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1.", code = DIAG_M_INVALID_NUMBER},
		{src = "a = .5", code = DIAG_M_UNEXPECTED_TOKEN},
		{src = "a = 1.e5", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1._5", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1.5_", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1e_5", code = DIAG_M_INVALID_NUMBER},
		{src = "a = 1e", code = DIAG_M_INVALID_NUMBER},
		{src = "a = Inf", code = DIAG_M_UNEXPECTED_TOKEN},
		{src = "a = NaN", code = DIAG_M_UNEXPECTED_TOKEN},
		{src = "a = True", code = DIAG_M_UNEXPECTED_TOKEN},
	}

	for c in cases {
		a := make_test_arena(t)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, c.src, &bag)
		testing.expectf(t, res.has_errors, "expected error for: %q", c.src)
		expect_has_code(t, &bag, c.code)
		arena.destroy(&a)
	}
}

// =============================================================================
// 3. Dates & Times (All 4 Kinds + Leap Year & Range Validation)
// =============================================================================

@(test)
test_datetimes_valid :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"odt1 = 1979-05-27T07:32:00Z\n" +
		"odt2 = 1979-05-27T00:32:00-07:00\n" +
		"odt3 = 1979-05-27T00:32:00.999999+05:30\n" +
		"odt4 = 1979-05-27 07:32:00z\n" +
		"odt5 = 1979-05-27t07:32:00.123456789999-00:00\n" +
		"ldt1 = 1979-05-27T07:32:00\n" +
		"ldt2 = 1979-05-27 00:32:00.5\n" +
		"ld1 = 2024-02-29\n" +
		"ld2 = 2000-02-29\n" +
		"lt1 = 07:32:00\n" +
		"lt2 = 23:59:59.000001\n"

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	root := res.doc.root

	dt, ok := table_get_datetime(root, "odt1")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Offset_Date_Time)
	testing.expect_value(t, dt.year, i16(1979))
	testing.expect_value(t, dt.month, u8(5))
	testing.expect_value(t, dt.day, u8(27))
	testing.expect_value(t, dt.hour, u8(7))
	testing.expect_value(t, dt.minute, u8(32))
	testing.expect_value(t, dt.second, u8(0))
	testing.expect_value(t, dt.has_offset, true)
	testing.expect_value(t, dt.tz_offset_minutes, i16(0))

	dt, ok = table_get_datetime(root, "odt2")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.tz_offset_minutes, i16(-420))

	dt, ok = table_get_datetime(root, "odt3")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.tz_offset_minutes, i16(330))
	testing.expect_value(t, dt.nanosecond, u32(999_999_000))

	dt, ok = table_get_datetime(root, "odt4")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Offset_Date_Time)
	testing.expect_value(t, dt.hour, u8(7))
	testing.expect_value(t, dt.has_offset, true)

	dt, ok = table_get_datetime(root, "odt5")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.nanosecond, u32(123_456_789))
	testing.expect_value(t, dt.has_offset, true)
	testing.expect_value(t, dt.tz_offset_minutes, i16(0))

	dt, ok = table_get_datetime(root, "ldt1")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Local_Date_Time)
	testing.expect_value(t, dt.has_offset, false)

	dt, ok = table_get_datetime(root, "ldt2")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Local_Date_Time)
	testing.expect_value(t, dt.nanosecond, u32(500_000_000))

	dt, ok = table_get_datetime(root, "ld1")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Local_Date)
	testing.expect_value(t, dt.year, i16(2024))
	testing.expect_value(t, dt.month, u8(2))
	testing.expect_value(t, dt.day, u8(29))

	dt, ok = table_get_datetime(root, "ld2")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.year, i16(2000))

	dt, ok = table_get_datetime(root, "lt1")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.kind, Date_Time_Kind.Local_Time)
	testing.expect_value(t, dt.hour, u8(7))

	dt, ok = table_get_datetime(root, "lt2")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, dt.hour, u8(23))
	testing.expect_value(t, dt.minute, u8(59))
	testing.expect_value(t, dt.second, u8(59))
	testing.expect_value(t, dt.nanosecond, u32(1_000))
}

@(test)
test_datetimes_invalid :: proc(t: ^testing.T) {
	cases := [?]string{
		"d = 2025-02-29",
		"d = 1900-02-29",
		"d = 2024-13-01",
		"d = 2024-00-10",
		"d = 2024-04-31",
		"d = 2024-01-00",
		"t = 24:00:00",
		"t = 12:60:00",
		"t = 12:00:60",
		"t = 12:30",
		"t = 12:00:00.",
		"t = 12:00:00Z",
		"d = 2024-01-01Z",
		"d = 2024-01-01T12:00:00+24:00",
		"d = 2024-01-01T12:00:00-00:60",
		"d = 2024-01-01  12:00:00",
	}

	for src in cases {
		a := make_test_arena(t)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, src, &bag)
		testing.expectf(t, res.has_errors, "expected datetime error for: %q", src)
		arena.destroy(&a)
	}
}

// =============================================================================
// 4. Tables, Dotted Keys, Arrays of Tables, Inline Tables, Arrays
// =============================================================================

@(test)
test_tables_dotted_and_arrays_of_tables :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"true = false\n" +
		"3.14159 = \"pi\"\n" +
		"\"\" = \"empty-key\"\n" +
		"site.\"google.com\" = true\n" +
		"a.b = 1\n" +
		"\n" +
		"[a.c]\n" +
		"d = 2\n" +
		"\n" +
		"[super.sub]\n" +
		"x = 10\n" +
		"\n" +
		"[super]\n" +
		"y = 20\n" +
		"\n" +
		"[[fruits]]\n" +
		"name = \"apple\"\n" +
		"[fruits.physical]\n" +
		"color = \"red\"\n" +
		"[[fruits.varieties]]\n" +
		"name = \"red delicious\"\n" +
		"[[fruits.varieties]]\n" +
		"name = \"granny smith\"\n" +
		"\n" +
		"[[fruits]]\n" +
		"name = \"banana\"\n" +
		"[[fruits.varieties]]\n" +
		"name = \"plantain\"\n" +
		"\n" +
		"[containers]\n" +
		"mixed = [\n" +
		"  1, # int\n" +
		"  \"two\",\n" +
		"  true,\n" +
		"  [3, 4,],\n" +
		"  { k = \"v\", nested.n = 5, nested.m = 6 },\n" +
		"]\n" +
		"empty_inline = {  }\n" +
		"inline_with_ml_arr = { a = [\n" +
		"  1,\n" +
		"  2,\n" +
		"] }\n"

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	root := res.doc.root

	// Bare keyword as key.
	bv, ok := table_get_bool(root, "true")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, bv, false)

	// Dotted numeric key 3.14159 = "pi".
	pi_val, ok_pi := table_get_path(root, "3", "14159")
	testing.expect_value(t, ok_pi, true)
	testing.expect_value(t, pi_val.kind, Value_Kind.String)
	testing.expect_value(t, pi_val.str_val, "pi")

	// Empty quoted key.
	ek, ok_ek := table_get_string(root, "")
	testing.expect_value(t, ok_ek, true)
	testing.expect_value(t, ek, "empty-key")

	// Quoted segment in dotted key.
	gv, ok_g := table_get_path(root, "site", "google.com")
	testing.expect_value(t, ok_g, true)
	testing.expect_value(t, gv.bool_val, true)

	// Dotted table + explicit sub-table [a.c].
	av, ok_a := table_get_path(root, "a", "b")
	testing.expect_value(t, ok_a, true)
	testing.expect_value(t, av.int_val, i64(1))
	dv, ok_d := table_get_path(root, "a", "c", "d")
	testing.expect_value(t, ok_d, true)
	testing.expect_value(t, dv.int_val, i64(2))

	// Super-table defined after sub-table.
	sx, ok_sx := table_get_path(root, "super", "sub", "x")
	testing.expect_value(t, ok_sx, true)
	testing.expect_value(t, sx.int_val, i64(10))
	sy, ok_sy := table_get_path(root, "super", "y")
	testing.expect_value(t, ok_sy, true)
	testing.expect_value(t, sy.int_val, i64(20))

	// Nested arrays of tables [[fruits]] & [[fruits.varieties]].
	fruits, ok_f := table_get_array(root, "fruits")
	testing.expect_value(t, ok_f, true)
	testing.expect_value(t, len(fruits), 2)

	apple := fruits[0].table
	aname, _ := table_get_string(apple, "name")
	testing.expect_value(t, aname, "apple")
	acolor, ok_ac := table_get_path(apple, "physical", "color")
	testing.expect_value(t, ok_ac, true)
	testing.expect_value(t, acolor.str_val, "red")
	avars, ok_av := table_get_array(apple, "varieties")
	testing.expect_value(t, ok_av, true)
	testing.expect_value(t, len(avars), 2)
	v2_name, _ := table_get_string(avars[1].table, "name")
	testing.expect_value(t, v2_name, "granny smith")

	banana := fruits[1].table
	bname, _ := table_get_string(banana, "name")
	testing.expect_value(t, bname, "banana")
	bvars, ok_bv := table_get_array(banana, "varieties")
	testing.expect_value(t, ok_bv, true)
	testing.expect_value(t, len(bvars), 1)
	bv0_name, _ := table_get_string(bvars[0].table, "name")
	testing.expect_value(t, bv0_name, "plantain")

	// Heterogeneous array & inline table with dotted keys.
	cont, ok_c := table_get_table(root, "containers")
	testing.expect_value(t, ok_c, true)
	mixed, ok_m := table_get_array(cont, "mixed")
	testing.expect_value(t, ok_m, true)
	testing.expect_value(t, len(mixed), 5)
	testing.expect_value(t, mixed[0].int_val, i64(1))
	testing.expect_value(t, mixed[1].str_val, "two")
	testing.expect_value(t, mixed[2].bool_val, true)
	testing.expect_value(t, len(mixed[3].array), 2)
	inl := mixed[4].table
	testing.expect_value(t, inl.kind, Table_Kind.Inline)
	testing.expect_value(t, inl.closed, true)
	nv, ok_nv := table_get_path(inl, "nested", "n")
	testing.expect_value(t, ok_nv, true)
	testing.expect_value(t, nv.int_val, i64(5))
	mv, ok_mv := table_get_path(inl, "nested", "m")
	testing.expect_value(t, ok_mv, true)
	testing.expect_value(t, mv.int_val, i64(6))
}

@(test)
test_aot_growth_and_large_table_hash_index :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	// 40 keys in root table (triggers _index creation at 16 and rehash at 32 -> 64 -> 128).
	for i in 0 ..< 40 {
		strings.write_string(&sb, "key_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = ")
		strings.write_int(&sb, i * 10)
		strings.write_byte(&sb, '\n')
	}
	// 12 array-of-tables entries (triggers aot_append growth: 4 -> 8 -> 16).
	for i in 0 ..< 12 {
		strings.write_string(&sb, "[[items]]\nid = ")
		strings.write_int(&sb, i)
		strings.write_byte(&sb, '\n')
	}

	res := parse_string(&a, strings.to_string(sb), &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	root := res.doc.root
	testing.expect(t, len(root._index) >= 64)
	testing.expect_value(t, len(root.entries), 41) // 40 keys + items

	// Verify source order preservation AND O(1) lookups.
	testing.expect_value(t, root.entries[0].key, "key_0")
	testing.expect_value(t, root.entries[39].key, "key_39")

	v27, ok27 := table_get_int(root, "key_27")
	testing.expect_value(t, ok27, true)
	testing.expect_value(t, v27, i64(270))

	items, ok_items := table_get_array(root, "items")
	testing.expect_value(t, ok_items, true)
	testing.expect_value(t, len(items), 12)
	id11, ok11 := table_get_int(items[11].table, "id")
	testing.expect_value(t, ok11, true)
	testing.expect_value(t, id11, i64(11))
}

// =============================================================================
// 5. Classic TOML v1.0.0 Invalid-Spec Traps & Multi-Error Recovery
// =============================================================================

@(test)
test_spec_invalid_traps :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		src:  string,
		code: diag.Diag_Code,
	}

	cases := [?]Case{
		{"dup_bare", "a = 1\na = 2\n", DIAG_M_DUPLICATE_KEY},
		{"dup_quoted_vs_bare", "\"a\" = 1\na = 2\n", DIAG_M_DUPLICATE_KEY},
		{"dup_empty_keys", "\"\" = 1\n'' = 2\n", DIAG_M_DUPLICATE_KEY},
		{"redef_table", "[a]\nx = 1\n[a]\ny = 2\n", DIAG_M_REDEFINED_TABLE},
		{"redef_dotted_table", "a.b = 1\n[a]\nc = 2\n", DIAG_M_REDEFINED_TABLE},
		{"reopen_table_via_dotted", "[a.b]\nx = 1\n[a]\nb.y = 2\n", DIAG_M_REDEFINED_TABLE},
		{"reopen_super_after_dotted", "[a.b.c]\nz = 1\n[a]\nb.x = 2\n[a.b]\ny = 3\n", DIAG_M_REDEFINED_TABLE},
		{"inline_newline", "t = {\n a = 1 }\n", DIAG_M_INLINE_TABLE_NEWLINE},
		{"inline_trailing_comma", "t = { a = 1, }\n", DIAG_M_INLINE_TABLE_TRAILING_COMMA},
		{"inline_comment", "t = { a = 1 # bad\n}\n", DIAG_M_INLINE_TABLE_NEWLINE},
		{"inline_mutate_dotted", "t = { a = 1 }\nt.b = 2\n", DIAG_M_INLINE_TABLE_IMMUTABLE},
		{"inline_mutate_subtable", "t = { a = 1 }\n[t.b]\nc = 2\n", DIAG_M_INLINE_TABLE_IMMUTABLE},
		{"inline_nested_mutate", "t = { a = { b = 1 }, a.c = 2 }\n", DIAG_M_INLINE_TABLE_IMMUTABLE},
		{"static_array_append_aot", "a = []\n[[a]]\nx = 1\n", DIAG_M_STATIC_ARRAY_MUTATION},
		{"static_array_subtable", "a = [{}]\n[a.b]\nx = 1\n", DIAG_M_STATIC_ARRAY_MUTATION},
		{"aot_redef_as_table", "[[a]]\nx = 1\n[a]\ny = 2\n", DIAG_M_REDEFINED_TABLE},
		{"table_redef_as_aot", "[a]\nx = 1\n[[a]]\ny = 2\n", DIAG_M_REDEFINED_TABLE},
		{"missing_newline_kv", "a = 1 b = 2\n", DIAG_M_EXPECTED_NEWLINE},
		{"missing_newline_header", "[a] b = 1\n", DIAG_M_EXPECTED_NEWLINE},
		{"multiline_basic_key", "\"\"\"a\"\"\" = 1\n", DIAG_M_INVALID_KEY},
		{"multiline_lit_key", "'''a''' = 1\n", DIAG_M_INVALID_KEY},
		{"comment_ctrl_char", "a = 1 # bad \x07 comment\n", DIAG_M_INVALID_CONTROL_CHAR},
		{"bare_cr_between_lines", "a = 1\rb = 2\n", DIAG_M_INVALID_CONTROL_CHAR},
		{"spaced_aot_brackets", "[ [a] ]\n", DIAG_M_INVALID_KEY},
		{"empty_table_header", "[]\n", DIAG_M_INVALID_KEY},
		{"empty_aot_header", "[[]]\n", DIAG_M_INVALID_KEY},
		{"trailing_dot_key", "a. = 1\n", DIAG_M_INVALID_KEY},
		{"leading_dot_key", ".a = 1\n", DIAG_M_INVALID_KEY},
		{"double_dot_key", "a..b = 1\n", DIAG_M_INVALID_KEY},
		{"unclosed_aot_header", "[[a]\n", DIAG_M_UNCLOSED_DELIM},
		{"extra_bracket_header", "[a]]\n", DIAG_M_EXPECTED_NEWLINE},
		{"inline_dotted_dup", "t = { a.b = 1, a.b = 2 }\n", DIAG_M_DUPLICATE_KEY},
		{"inline_dotted_conflict", "t = { a = 1, a.b = 2 }\n", DIAG_M_DUPLICATE_KEY},
		{"singleline_backslash_nl", "bad = \"foo\\\ngood = 1\n", DIAG_M_INVALID_ESCAPE},
	}

	for c in cases {
		a := make_test_arena(t)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, c.src, &bag)
		testing.expectf(t, res.has_errors, "[%s] expected error", c.name)
		expect_has_code(t, &bag, c.code)
		arena.destroy(&a)
	}
}

@(test)
test_error_recovery_multiple_errors :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"good1 = 1\n" +
		"bad_num = 0123\n" +
		"good2 = \"ok\"\n" +
		"dup = 1\n" +
		"dup = 2\n" +
		"good3 = true\n"

	res := parse_string(&a, src, &bag)
	testing.expect_value(t, res.has_errors, true)
	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.items[0].code, DIAG_M_INVALID_NUMBER)
	testing.expect_value(t, bag.items[1].code, DIAG_M_DUPLICATE_KEY)

	// Valid entries around errors were still parsed cleanly.
	v1, ok1 := table_get_int(res.doc.root, "good1")
	testing.expect_value(t, ok1, true)
	testing.expect_value(t, v1, i64(1))
	v2, ok2 := table_get_string(res.doc.root, "good2")
	testing.expect_value(t, ok2, true)
	testing.expect_value(t, v2, "ok")
	v3, ok3 := table_get_bool(res.doc.root, "good3")
	testing.expect_value(t, ok3, true)
	testing.expect_value(t, v3, true)
}

// =============================================================================
// 6. Exact Byte Spans, Comments, UTF-8 BOM, Host base_offset, Diag Code Format
// =============================================================================

@(test)
test_exact_spans_comments_bom_and_base_offset :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	// Includes UTF-8 BOM at offset 0 AND a non-zero host base_offset = 100.
	src := "\xEF\xBB\xBF# header comment\n[section]\nkey = \"val\" # trailing\n"
	sf, sf_err := source.from_string(
		sp.Source_Id(7),
		"host.toml",
		src,
		source.Source_Descriptor{base_offset = 100},
	)
	testing.expect_value(t, sf_err, nil)

	res := parse(&a, &sf, &bag, Parse_Options{retain_comments = true})
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, res.doc.source_id, sp.Source_Id(7))
	testing.expect_value(t, res.doc.span, sp.from_bounds(100, 100 + u32(len(src))))

	// Comments check.
	testing.expect_value(t, len(res.doc.comments), 2)
	c0, c0_ok := source.slice(&sf, res.doc.comments[0].span)
	testing.expect_value(t, c0_ok, true)
	testing.expect_value(t, c0, "# header comment")
	c0_body, c0_body_ok := source.slice(&sf, res.doc.comments[0].content_span)
	testing.expect_value(t, c0_body_ok, true)
	testing.expect_value(t, c0_body, " header comment")

	c1, c1_ok := source.slice(&sf, res.doc.comments[1].span)
	testing.expect_value(t, c1_ok, true)
	testing.expect_value(t, c1, "# trailing")

	// Table header & key/value spans check.
	sec, sec_ok := table_get_table(res.doc.root, "section")
	testing.expect_value(t, sec_ok, true)
	hdr, hdr_ok := source.slice(&sf, sec.header_span)
	testing.expect_value(t, hdr_ok, true)
	testing.expect_value(t, hdr, "[section]")

	entry, e_ok := table_get(sec, "key")
	testing.expect_value(t, e_ok, true)
	k_txt, k_ok := source.slice(&sf, entry.key_span)
	testing.expect_value(t, k_ok, true)
	testing.expect_value(t, k_txt, "key")

	v_txt, v_ok := source.slice(&sf, value_span(&entry.value))
	testing.expect_value(t, v_ok, true)
	testing.expect_value(t, v_txt, "\"val\"")

	e_txt, full_ok := source.slice(&sf, entry.span)
	testing.expect_value(t, full_ok, true)
	testing.expect_value(t, e_txt, "key = \"val\"")

	// Verify diagnostic codes format cleanly with 'M' prefix in mimir:diag.
	testing.expect_value(t, is_toml_diag_code(DIAG_M_DUPLICATE_KEY), true)
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	w_err := diag.code_write(strings.to_writer(&sb), DIAG_M_DUPLICATE_KEY)
	testing.expect_value(t, w_err, nil)
	testing.expect_value(t, strings.to_string(sb), "M7203")
}

// =============================================================================
// 7. Query API Edge Cases & Nil Safety
// =============================================================================

@(test)
test_query_api_edge_cases :: proc(t: ^testing.T) {
	// Nil table safety.
	_, ok := table_get(nil, "x")
	testing.expect_value(t, ok, false)
	testing.expect_value(t, table_has_key(nil, "x"), false)
	_, ok = table_get_path(nil, "a", "b")
	testing.expect_value(t, ok, false)
	testing.expect_value(t, value_span(nil), sp.SPAN_NONE)

	a := make_test_arena(t)
	defer arena.destroy(&a)

	res := parse_string(&a, "n = 42\n[a.b]\ns = \"hi\"\n")
	testing.expect_value(t, res.has_errors, false)
	root := res.doc.root

	// Type mismatch returns false.
	_, ok = table_get_string(root, "n")
	testing.expect_value(t, ok, false)
	_, ok = table_get_float(root, "n")
	testing.expect_value(t, ok, false)
	_, ok = table_get_bool(root, "n")
	testing.expect_value(t, ok, false)
	_, ok = table_get_table(root, "n")
	testing.expect_value(t, ok, false)
	_, ok = table_get_array(root, "n")
	testing.expect_value(t, ok, false)
	_, ok = table_get_datetime(root, "n")
	testing.expect_value(t, ok, false)

	// Empty path returns false.
	_, ok = table_get_path(root)
	testing.expect_value(t, ok, false)

	// Traversing through non-table returns false.
	_, ok = table_get_path(root, "n", "child")
	testing.expect_value(t, ok, false)

	// Valid deep path.
	v, vok := table_get_path(root, "a", "b", "s")
	testing.expect_value(t, vok, true)
	testing.expect_value(t, v.str_val, "hi")
	testing.expect_value(t, table_has_key(root, "a"), true)
	testing.expect_value(t, table_has_key(root, "missing"), false)
}

// =============================================================================
// 8. Panic-Allocator Proof, Tight Static_VM OOM, Depth/Error Limits, 300-Case Fuzzer
// =============================================================================

@(test)
test_zero_implicit_allocator :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	src :=
		"# comment\n" +
		"title = \"escaped \\n \\u0041\"\n" +
		"num = 1_234.567_8e+2\n" +
		"dt = 2026-12-18T15:00:00Z\n" +
		"arr = [1, 2, 3, { a.b = true }]\n" +
		"[[items]]\n" +
		"name = \"one\"\n" +
		"[[items]]\n" +
		"name = \"two\"\n" +
		"dup = 1\n" +
		"dup = 2\n"

	// Scope context.allocator to panic_allocator() to guarantee zero hidden heap allocations.
	{
		context.allocator = runtime.panic_allocator()
		res := parse_string(&a, src, &bag, Parse_Options{retain_comments = true})
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)

		title, ok := table_get_string(res.doc.root, "title")
		testing.expect_value(t, ok, true)
		testing.expect_value(t, title, "escaped \n A")
	}
}

@(test)
test_oom_tight_static_vm :: proc(t: ^testing.T) {
	// Generate a moderately sized TOML document (~120 KB) and parse into a 4 KB Static_VM arena.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 2000 {
		strings.write_string(&sb, "key_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = \"value_\\n_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "\"\n")
	}
	big_src := strings.to_string(sb)

	// Separate heap bag so the OOM diagnostic can always be recorded cleanly.
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, bag_err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	a: arena.Arena
	init_err := arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 4 * mem.Kilobyte,
		commit_size  = 4 * mem.Kilobyte,
	})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&a)

	res := parse_string(&a, big_src, &bag)
	testing.expect_value(t, res.oom_hit, true)
	testing.expect_value(t, res.has_errors, true)
	expect_has_code(t, &bag, diag.DIAG_X_ENGINE_OOM)
}

@(test)
test_heap_spill_buffers :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)

	// Escaped string > 256 bytes (spills String_Builder from stack inline_buf to arena).
	strings.write_string(&sb, "long_esc = \"")
	for _ in 0 ..< 160 {
		strings.write_string(&sb, "a\\n")
	}
	strings.write_string(&sb, "\"\n")

	// Array with > 16 elements (spills array_buf_push from stack inline_vals to arena).
	strings.write_string(&sb, "long_arr = [")
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}
		strings.write_int(&sb, i)
	}
	strings.write_string(&sb, "]\n")

	// Dotted key with > 32 segments (spills Key_Path_Buf from stack inline_segs to arena).
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_byte(&sb, '.')
		}
		strings.write_byte(&sb, 'k')
		strings.write_int(&sb, i)
	}
	strings.write_string(&sb, " = 999\n")

	res := parse_string(&a, strings.to_string(sb), &bag)
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	ls, ls_ok := table_get_string(res.doc.root, "long_esc")
	testing.expect_value(t, ls_ok, true)
	testing.expect_value(t, len(ls), 320) // 160 * ("a" + "\n")

	la, la_ok := table_get_array(res.doc.root, "long_arr")
	testing.expect_value(t, la_ok, true)
	testing.expect_value(t, len(la), 40)
	testing.expect_value(t, la[39].int_val, i64(39))

	// Walk all 40 nested tables created by the deep dotted key.
	cur := res.doc.root
	for i in 0 ..< 39 {
		kbuf: [8]u8
		ksb := strings.builder_from_bytes(kbuf[:])
		strings.write_byte(&ksb, 'k')
		strings.write_int(&ksb, i)
		next, ok := table_get_table(cur, strings.to_string(ksb))
		testing.expect_value(t, ok, true)
		cur = next
	}
	leaf_v, leaf_ok := table_get_int(cur, "k39")
	testing.expect_value(t, leaf_ok, true)
	testing.expect_value(t, leaf_v, i64(999))
}

@(test)
test_depth_and_error_limits :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)
	bag := make_test_bag(t, &a)

	res := parse_string(&a, "a = [[[[[1]]]]]\n", &bag, Parse_Options{max_depth = 3})
	testing.expect_value(t, res.has_errors, true)
	expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)

	diag.bag_reset(&bag)
	res2 := parse_string(
		&a,
		"a = 01\nb = 02\nc = 03\nd = 04\ne = 05\n",
		&bag,
		Parse_Options{max_errors = 2},
	)
	testing.expect_value(t, res2.has_errors, true)
	expect_has_code(t, &bag, DIAG_M_ERROR_LIMIT)
	testing.expect_value(t, len(bag.items), 3) // 2 errors + 1 limit fatal
}

@(test)
test_deterministic_fuzzer_300_cases :: proc(t: ^testing.T) {
	// Deterministic xorshift64 PRNG producing 300 adversarial TOML inputs.
	state: u64 = 0x9E3779B97F4A7C15
	next_u64 :: proc(s: ^u64) -> u64 {
		x := s^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		s^ = x
		return x
	}

	fragments := [?]string{
		"a", "b", "c", "1", "0", "_", "-", ".", "=", ",", "\n", "\r\n", "\r", " ", "\t",
		"[", "]", "[[", "]]", "{", "}", "\"", "\"\"\"", "'", "'''", "\\", "\\n", "\\u0041",
		"\\uD800", "#", "true", "false", "inf", "-inf", "nan", "0x1f", "0o77", "0b101",
		"2024-02-29", "2025-02-29", "T12:00:00Z", " 07:32:00", "+05:30", "1e+10", "1.2_3",
		"\x00", "\x07", "\x7f", "\xEF\xBB\xBF", "\xff",
	}

	a := make_test_arena(t)
	defer arena.destroy(&a)

	buf: [512]u8
	for _ in 0 ..< 300 {
		arena.reset(&a)
		bag := make_test_bag(t, &a)

		target_tokens := int(next_u64(&state) % 40) + 1
		w := 0
		for _ in 0 ..< target_tokens {
			frag := fragments[next_u64(&state) % u64(len(fragments))]
			if w + len(frag) > len(buf) {
				break
			}
			copy(buf[w:], frag)
			w += len(frag)
		}

		res := parse_string(
			&a,
			string(buf[:w]),
			&bag,
			Parse_Options{
				retain_comments = true,
				max_depth       = 16,
				max_errors      = 32,
			},
		)
		testing.expect(t, res.doc != nil)
		testing.expect_value(t, res.oom_hit, false)
	}
}

@(test)
test_toml_hardening_dotted_key_depth_and_clamp :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Disjoint diagnostic code bucket (7001..=7299, never overlapping JSON 7300..=7499 or YAML 7850..=7999).
	testing.expect_value(t, TOML_DIAG_CODE_MIN, diag.Diag_Code(7001))
	testing.expect_value(t, TOML_DIAG_CODE_MAX, diag.Diag_Code(7299))
	testing.expect_value(t, is_toml_diag_code(diag.Diag_Code(7299)), true)
	testing.expect_value(t, is_toml_diag_code(diag.Diag_Code(7300)), false)
	testing.expect_value(t, is_toml_diag_code(diag.Diag_Code(7999)), false)

	// 2. Deep dotted key (`a.b.c.d.e = 1`) exceeding max_depth=3 emits DIAG_M_DEPTH_LIMIT.
	{
		bag := make_test_bag(t, &a)
		res := parse_string(&a, "a.b.c.d.e = 1\n", &bag, Parse_Options{max_depth = 3})
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)
	}

	// 3. Deep table header (`[a.b.c.d]`) exceeding max_depth=3 emits DIAG_M_DEPTH_LIMIT.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, "[a.b.c.d]\nx = 1\n", &bag, Parse_Options{max_depth = 3})
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)
	}

	// 4. Deep dotted key inside inline table (`x = { a.b.c = 1 }`) counts cumulatively against max_depth.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		res := parse_string(&a, "x = { a.b.c = 1 }\n", &bag, Parse_Options{max_depth = 2})
		testing.expect_value(t, res.has_errors, true)
		expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)
	}

	// 5. Huge caller-supplied max_depth is clamped to MAX_ALLOWED_DEPTH (1024) for both arrays & dotted keys.
	{
		arena.reset(&a)
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a = ")
		for _ in 0 ..< 1500 {
			strings.write_byte(&sb, '[')
		}
		strings.write_byte(&sb, '1')
		for _ in 0 ..< 1500 {
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '\n')

		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{max_depth = 1_000_000})
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)
	}

	{
		arena.reset(&a)
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 1500 {
			if i > 0 {
				strings.write_byte(&sb, '.')
			}
			strings.write_string(&sb, "k")
			strings.write_int(&sb, i)
		}
		strings.write_string(&sb, " = 1\n")

		bag := make_test_bag(t, &a)
		res := parse_string(&a, strings.to_string(sb), &bag, Parse_Options{max_depth = max(u32)})
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		expect_has_code(t, &bag, DIAG_M_DEPTH_LIMIT)
	}

	// 6. 32-bit base_offset + len(src) span-overflow guard in toml.parse.
	{
		arena.reset(&a)
		bag := make_test_bag(t, &a)
		sf := source.Source_File{
			id   = sp.SOURCE_ID_FIRST,
			text = "key = \"value\"\n",
			desc = {
				base_offset = max(u32) - 4,
			},
		}
		res := parse(&a, &sf, &bag)
		testing.expect_value(t, res.doc, nil)
		testing.expect_value(t, res.has_errors, true)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect(t, len(bag.items) == 1 && bag.items[0].tag == "toml.span_overflow")
	}
}

@(test)
test_toml_tight_arena_oom_stepped :: proc(t: ^testing.T) {
	// Rich TOML payload exercising key_stage spill (>32 segs), elem_stage spill (>64 vals),
	// large seeded table hash index (>16 keys), inline tables, arrays of tables, and escaped strings.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "# header comment\n")
	for i in 0 ..< 80 {
		strings.write_string(&sb, "k")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = \"val\\n")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "\"\n")
	}
	strings.write_string(&sb, "arr = [")
	for i in 0 ..< 96 {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}
		strings.write_int(&sb, i)
	}
	strings.write_string(&sb, "]\n")
	for i in 0 ..< 16 {
		strings.write_string(&sb, "[[items]]\nname = \"item")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "\"\nmeta = { a.b.c = ")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ", nested = [1, [2, 3]] }\n")
	}
	src := strings.to_string(sb)

	budgets := [?]uint{4 * 1024, 8 * 1024, 16 * 1024, 32 * 1024}
	oom_seen := false
	for budget in budgets {
		a: arena.Arena
		aerr := arena.init(&a, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = budget,
			commit_size  = budget,
		})
		testing.expect_value(t, aerr, nil)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		berr := diag.bag_init(&bag, {}, context.allocator)
		testing.expect_value(t, berr, mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, src, &bag, Parse_Options{retain_comments = true})
		if res.oom_hit {
			oom_seen = true
			testing.expect_value(t, res.has_errors, true)
		}
	}
	testing.expect(t, oom_seen, "expected at least one tight arena budget to hit OOM cleanly")
}

@(test)
test_toml_multi_iteration_arena_reset_reuse :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Build a payload that triggers seeded table index (>= 16 keys), nested arrays & inline tables,
	// dotted keys inside inline tables, and both unescaped zero-copy and escaped strings.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "plain = \"zero-copy-string\"\n")
	strings.write_string(&sb, "escaped = \"line1\\nline2\\t\\u0041\"\n")
	strings.write_string(&sb, "ml_plain = \"\"\"\nhello multiline\"\"\"\n")
	strings.write_string(&sb, "ml_esc = \"\"\"\nhello\\nmultiline\"\"\"\n")
	strings.write_string(&sb, "nested = [[1, 2, [3, 4]], { a.b = { c.d = \"deep\" }, x = [5, 6] }]\n")
	for i in 0 ..< 48 {
		strings.write_string(&sb, "key_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " = ")
		strings.write_int(&sb, i * 10)
		strings.write_byte(&sb, '\n')
	}
	src := strings.to_string(sb)

	for iter in 0 ..< 20 {
		arena.reset(&a)
		bag := make_test_bag(t, &a)

		res := parse_string(&a, src, &bag, Parse_Options{retain_comments = true})
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, res.oom_hit, false)
		testing.expect(t, res.doc != nil && res.doc.root != nil)
		testing.expect(t, res.doc.root._hash_seed != 0)

		plain, pok := table_get_string(res.doc.root, "plain")
		testing.expect(t, pok && plain == "zero-copy-string")
		esc, eok := table_get_string(res.doc.root, "escaped")
		testing.expect(t, eok && esc == "line1\nline2\tA")
		mlp, mlpok := table_get_string(res.doc.root, "ml_plain")
		testing.expect(t, mlpok && mlp == "hello multiline")
		mle, mleok := table_get_string(res.doc.root, "ml_esc")
		testing.expect(t, mleok && mle == "hello\nmultiline")

		k47, k47ok := table_get_int(res.doc.root, "key_47")
		testing.expect(t, k47ok && k47 == 470)

		arr, aok := table_get_array(res.doc.root, "nested")
		testing.expect(t, aok && len(arr) == 2 && arr[1].kind == .Table)
		deep_v, dok := table_get_path(arr[1].table, "a", "b", "c", "d")
		testing.expect(t, dok && deep_v.kind == .String && deep_v.str_val == "deep")
		_ = iter
	}
}
