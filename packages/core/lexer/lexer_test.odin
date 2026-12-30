package lexer

import "base:runtime"
import "core:math"
import "core:strings"
import "core:testing"
import "mimir:diag"
import "mimir:source"
import "mimir:span"
import "mimir:str"

@(private = "file")
_make_sf :: proc(
	t: ^testing.T,
	text: string,
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		features    = {.TypeScript},
	},
) -> source.Source_File {
	sf, err := source.from_string(span.SOURCE_ID_FIRST, "test.ts", text, desc)
	testing.expect(t, err == nil, "from_string should succeed")
	return sf
}

@(test)
test_layout_and_kind_ranges :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Token), 12)
	testing.expect_value(t, align_of(Token), 4)
	testing.expect_value(t, size_of(Token_Flags), 2)
	testing.expect_value(t, align_of(Token_Flags), 2)
	testing.expect_value(t, size_of(Token_Kind), 1)
	testing.expect_value(t, size_of(RegExp_Flags), 1)
	testing.expect_value(t, size_of(Host_Stop_Set), 1)
	testing.expect_value(t, size_of(Pending_Flags), 2)
	testing.expect_value(t, size_of(Keyword_Entry), 16)
	testing.expect_value(t, size_of(Trivia_Comment), 24)
	testing.expect_value(t, align_of(Trivia_Comment), 8)

	// Verify exact keyword category counts.
	reserved_count := 0
	strict_count := 0
	future_count := 0
	contextual_count := 0
	any_kw_count := 0
	ident_name_count := 0
	num_count := 0
	bigint_count := 0

	for k in Token_Kind {
		if kind_is_reserved_keyword(k) {
			reserved_count += 1
		}
		if kind_is_strict_reserved_keyword(k) {
			strict_count += 1
		}
		if kind_is_future_reserved_keyword(k) {
			future_count += 1
		}
		if kind_is_contextual_keyword(k) {
			contextual_count += 1
		}
		if kind_is_any_keyword(k) {
			any_kw_count += 1
		}
		if kind_is_identifier_name(k) {
			ident_name_count += 1
		}
		if kind_is_number(k) {
			num_count += 1
		}
		if kind_is_bigint(k) {
			bigint_count += 1
		}
	}

	testing.expect_value(t, reserved_count, 38)
	testing.expect_value(t, strict_count, 8)
	testing.expect_value(t, future_count, 7)
	testing.expect_value(t, contextual_count, 41)
	testing.expect_value(t, any_kw_count, 87)
	testing.expect_value(t, ident_name_count, 88)
	testing.expect_value(t, num_count, 11)
	testing.expect_value(t, bigint_count, 4)

	// Spot-check predicates.
	testing.expect(t, kind_is_identifier(.Ident))
	testing.expect(t, kind_is_identifier(.Let))
	testing.expect(t, kind_is_identifier(.Async))
	testing.expect(t, kind_is_identifier(.Type))
	testing.expect(t, !kind_is_identifier(.Const))
	testing.expect(t, !kind_is_identifier(.True))
	testing.expect(t, !kind_is_identifier(.Null))

	testing.expect(t, kind_is_literal(.True))
	testing.expect(t, kind_is_literal(.False))
	testing.expect(t, kind_is_literal(.Null))
	testing.expect(t, kind_is_literal(.Decimal))
	testing.expect(t, kind_is_literal(.Hex_BigInt))
	testing.expect(t, kind_is_literal(.Str))
	testing.expect(t, kind_is_literal(.RegExp))
	testing.expect(t, !kind_is_literal(.Ident))

	testing.expect(t, kind_is_binary_op(.Plus))
	testing.expect(t, kind_is_binary_op(.In))
	testing.expect(t, kind_is_binary_op(.Instanceof))
	testing.expect(t, kind_is_binary_op(.Star2))
	testing.expect(t, !kind_is_binary_op(.Amp2))

	testing.expect(t, kind_is_logical_op(.Amp2))
	testing.expect(t, kind_is_logical_op(.Pipe2))
	testing.expect(t, kind_is_logical_op(.Question2))
	testing.expect(t, !kind_is_logical_op(.Plus))

	testing.expect(t, kind_is_assignment_op(.Eq))
	testing.expect(t, kind_is_assignment_op(.Plus_Eq))
	testing.expect(t, kind_is_assignment_op(.Question2_Eq))
	testing.expect(t, !kind_is_assignment_op(.Eq2))
}

@(test)
test_keywords_perfect_hash_and_near_misses :: proc(t: ^testing.T) {
	seen_slots: [512]bool
	matched_count := 0

	for k in Token_Kind {
		if !kind_is_any_keyword(k) {
			testing.expect_value(t, keyword_to_str(k), "")
			continue
		}
		spelling := keyword_to_str(k)
		testing.expect(t, len(spelling) >= 2 && len(spelling) <= 11)
		got := match_keyword(transmute([]u8)spelling)
		testing.expect_value(t, got, k)

		// Verify slot uniqueness directly in KEYWORD_TABLE.
		found_slot := -1
		for entry, idx in KEYWORD_TABLE {
			if entry.kind == k {
				found_slot = idx
				break
			}
		}
		testing.expect(t, found_slot >= 0)
		testing.expect(t, !seen_slots[found_slot])
		seen_slots[found_slot] = true
		matched_count += 1
	}
	testing.expect_value(t, matched_count, 87)

	// Near-misses and length extremes must classify as .Ident.
	near_misses := [?]string{
		"",
		"a",
		"i",
		"if_",
		"iff",
		"If",
		"IF",
		"Await",
		"await1",
		"awai",
		"CLASS",
		"const_",
		"constructors",
		"constructorx",
		"instanceo",
		"instanceoff",
		"implement",
		"implements_",
		"undefineds",
		"satisfie",
		"namespaces",
		"readonlys",
		"async_",
		"using_",
		"foo",
		"barBaz",
		"hello_world_long_ident",
	}
	for s in near_misses {
		testing.expect_value(t, match_keyword(transmute([]u8)s), Token_Kind.Ident)
	}
}

@(test)
test_punctuators_and_operators :: proc(t: ^testing.T) {
	src := "( ) [ ] { } . ... ; , : @ ~ ! ? ?? ?. ?.1 => = == === != !== < <= > >= << >> >>> + ++ - -- * ** / % & && | || ^ += -= *= **= /= %= <<= >>= >>>= &= &&= |= ||= ^= ??="
	sf := _make_sf(t, src, source.descriptor_ts(.Module))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	toks, err := tokenize_all(&l, context.allocator)
	testing.expect_value(t, err, .None)
	defer delete(toks, context.allocator)

	// Note: `>` is always lexed as single `.R_Angle` until parser calls `re_lex_right_angle`.
	expected := [?]Token_Kind{
		.L_Paren, .R_Paren, .L_Brack, .R_Brack, .L_Curly, .R_Curly,
		.Dot, .Dot3, .Semicolon, .Comma, .Colon, .At, .Tilde, .Bang,
		.Question, .Question2, .Question_Dot,
		.Question, .Float, // `?.1` -> `?` `.1`
		.Arrow, .Eq, .Eq2, .Eq3, .Neq, .Neq2,
		.L_Angle, .Lt_Eq,
		.R_Angle,
		.R_Angle, .Eq, // `>=` lazy until re_lex_right_angle
		.Shift_Left,
		.R_Angle, .R_Angle, // `>>`
		.R_Angle, .R_Angle, .R_Angle, // `>>>`
		.Plus, .Plus2, .Minus, .Minus2, .Star, .Star2, .Slash, .Percent,
		.Amp, .Amp2, .Pipe, .Pipe2, .Caret,
		.Plus_Eq, .Minus_Eq, .Star_Eq, .Star2_Eq, .Slash_Eq, .Percent_Eq,
		.Shift_Left_Eq,
		.R_Angle, .R_Angle, .Eq, // `>>=`
		.R_Angle, .R_Angle, .R_Angle, .Eq, // `>>>=`
		.Amp_Eq, .Amp2_Eq, .Pipe_Eq, .Pipe2_Eq, .Caret_Eq, .Question2_Eq,
		.Eof,
	}

	testing.expect_value(t, len(toks), len(expected))
	for want, i in expected {
		if i < len(toks) {
			testing.expect_value(t, toks[i].kind, want)
		}
	}
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_numbers_lexing_and_edge_cases :: proc(t: ^testing.T) {
	// Valid numbers including 010.5 split, 08.5, 08E1, BigInts, separators.
	src := "0 42 1_000 3.14 .5 1e10 1e-5 0b10_10 0o7_7 0xDEAD_BEEF 010.5 08.5 08E1 0n 1_000n 0b11n 0o77n 0xffn"
	sf := _make_sf(t, src, source.descriptor_js(.Script))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	toks, err := tokenize_all(&l, context.allocator)
	testing.expect_value(t, err, .None)
	defer delete(toks, context.allocator)

	expected := [?]struct {
		kind:    Token_Kind,
		raw:     string,
		has_sep: bool,
	}{
		{.Decimal, "0", false},
		{.Decimal, "42", false},
		{.Decimal, "1_000", true},
		{.Float, "3.14", false},
		{.Float, ".5", false},
		{.Pos_Exp, "1e10", false},
		{.Neg_Exp, "1e-5", false},
		{.Binary, "0b10_10", true},
		{.Octal, "0o7_7", true},
		{.Hex, "0xDEAD_BEEF", true},
		{.Octal, "010", false},
		{.Float, ".5", false},
		{.Float, "08.5", false},
		{.Pos_Exp, "08E1", false},
		{.Decimal_BigInt, "0n", false},
		{.Decimal_BigInt, "1_000n", true},
		{.Binary_BigInt, "0b11n", false},
		{.Octal_BigInt, "0o77n", false},
		{.Hex_BigInt, "0xffn", false},
		{.Eof, "", false},
	}

	testing.expect_value(t, len(toks), len(expected))
	for want, i in expected {
		if i < len(toks) {
			testing.expect_value(t, toks[i].kind, want.kind)
			testing.expect_value(t, token_raw(&l, toks[i]), want.raw)
			testing.expect_value(t, token_has_separator(toks[i]), want.has_sep)
		}
	}
	testing.expect_value(t, len(bag.items), 0)

	// Invalid number cases.
	bad_cases := [?]struct {
		src:  string,
		code: diag.Diag_Code,
	}{
		{"010e5", diag.DIAG_L_INVALID_NUMBER},
		{"00n", diag.DIAG_L_INVALID_NUMBER},
		{"1.5n", diag.DIAG_L_INVALID_NUMBER},
		{"1e3n", diag.DIAG_L_INVALID_NUMBER},
		{"123abc", diag.DIAG_L_INVALID_NUMBER},
		{"1π", diag.DIAG_L_INVALID_NUMBER},
		{"0x", diag.DIAG_L_INVALID_NUMBER},
		{"1e+", diag.DIAG_L_INVALID_NUMBER},
		{"0_1", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"1__2", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"1_", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"0x_1", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"0x1_", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"1._2", diag.DIAG_L_INVALID_NUMERIC_SEP},
		{"1e_2", diag.DIAG_L_INVALID_NUMERIC_SEP},
	}
	for tc in bad_cases {
		sf2 := _make_sf(t, tc.src, source.descriptor_js(.Script))
		b2: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&b2, {}, context.allocator), .None)
		l2: Lexer
		testing.expect_value(t, init(&l2, &sf2, &b2, {}, context.allocator), .None)
		_ = first_token(&l2)
		testing.expect(t, len(b2.items) >= 1)
		if len(b2.items) >= 1 {
			testing.expect_value(t, b2.items[0].code, tc.code)
		}
		destroy(&l2)
		diag.bag_destroy(&b2)
	}
}

@(test)
test_number_value_parsers :: proc(t: ^testing.T) {
	// parse_int fast & slow paths.
	v, ok := parse_int("9007199254740991", .Decimal, false)
	testing.expect(t, ok && v == 9007199254740991.0)

	v, ok = parse_int("18446744073709551616", .Decimal, false)
	testing.expect(t, ok && v == 18446744073709551616.0)

	v, ok = parse_int("0000000000000000000000000000001", .Decimal, false)
	testing.expect(t, ok && v == 1.0)

	// Single-rounding IEEE-754 sticky-bit test matching Oxc: 0x10000000000000801.
	expected_sticky := f64(u128(0x10000000000000801))
	v, ok = parse_int("0x10000000000000801", .Hex, false)
	testing.expect(t, ok && v == expected_sticky)
	v, ok = parse_int("0x1_0000_0000_0000_0801", .Hex, true)
	testing.expect(t, ok && v == expected_sticky)
	v, ok = parse_int("0o2000000000000000004001", .Octal, false)
	testing.expect(t, ok && v == expected_sticky)
	v, ok = parse_int("02000000000000000004001", .Octal, false)
	testing.expect(t, ok && v == expected_sticky)
	v, ok = parse_int(
		"0b10000000000000000000000000000000000000000000000000000100000000001",
		.Binary,
		false,
	)
	testing.expect(t, ok && v == expected_sticky)

	// Overflow to +Inf for huge hex integer.
	huge_hex := "0x10000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
	v, ok = parse_int(huge_hex, .Hex, false)
	testing.expect(t, ok && math.is_inf(v, 1))

	// parse_float stack buffer + heap fallback.
	fv, fok := parse_float("1_000.25", true, context.allocator)
	testing.expect(t, fok && fv == 1000.25)

	long_float := "1.5_000000000000000000000000000000000000000000000000000000000000000000000000"
	fv, fok = parse_float(long_float, true, context.allocator)
	testing.expect(t, fok && fv == 1.5)

	_, fok = parse_float("1_µ.5", true, context.allocator)
	testing.expect(t, !fok)

	fv, fok = parse_float("_1.5", true, context.allocator)
	testing.expect(t, !fok && fv == 0)

	// parse_float with `_` separators directly via strconv.parse_f64 (zero allocations verified via panic_allocator).
	for fc in ([?]struct {
		raw:  string,
		want: f64,
	}{
		{"1_000.5_2e1_0", 1000.52e10},
		{"1_0.5_0", 10.5},
		{"1e+1_0", 1e10},
		{"1e-1_0", 1e-10},
		{"0.5_5", 0.55},
		{".5_5", 0.55},
		{"1_0.", 10.0},
		{"1_000e1_000", math.inf_f64(1)},
	}) {
		pf_val, pf_ok := parse_float(fc.raw, true, runtime.panic_allocator())
		testing.expect(t, pf_ok)
		testing.expect_value(t, pf_val, fc.want)
	}

	// parse_int fast path with `_` separators (<= 19 bytes and radix ints).
	for ic in ([?]struct {
		raw:  string,
		kind: Token_Kind,
		sep:  bool,
		want: f64,
	}{
		{"1_000", .Decimal, true, 1000},
		{"1_000_000", .Decimal, true, 1_000_000},
		{"9_999_999_999_999", .Decimal, true, 9_999_999_999_999},
		{"0xFF_FF", .Hex, true, 65535},
		{"0xdeadbeef", .Hex, false, 0xdeadbeef},
		{"0b1010_0101", .Binary, true, 165},
		{"0o7_77", .Octal, true, 511},
	}) {
		pi_val, pi_ok := parse_int(ic.raw, ic.kind, ic.sep)
		testing.expect(t, pi_ok)
		testing.expect_value(t, pi_val, ic.want)
	}
	iv_bad, iok_bad := parse_int("___", .Decimal, true)
	testing.expect(t, !iok_bad && iv_bad == 0)

	// parse_bigint_canonical zero-copy paths (zero allocations verified via panic_allocator).
	for zc in ([?]struct {
		raw:  string,
		kind: Token_Kind,
		want: string,
	}{
		{"0n", .Decimal_BigInt, "0"},
		{"000n", .Decimal_BigInt, "0"},
		{"000_000n", .Decimal_BigInt, "0"},
		{"123456n", .Decimal_BigInt, "123456"},
		{"00123n", .Decimal_BigInt, "123"},
		{"0x0n", .Hex_BigInt, "0"},
		{"0b0_0n", .Binary_BigInt, "0"},
		{"0o0n", .Octal_BigInt, "0"},
	}) {
		got, err := parse_bigint_canonical(zc.raw, zc.kind, runtime.panic_allocator())
		testing.expect_value(t, err, .None)
		testing.expect_value(t, got, zc.want)
	}

	// parse_bigint_canonical (decimal, binary, octal, hex, > u64::MAX).
	bi_cases := [?]struct {
		raw:  string,
		kind: Token_Kind,
		want: string,
	}{
		{"0n", .Decimal_BigInt, "0"},
		{"000_000n", .Decimal_BigInt, "0"},
		{"1_000_000n", .Decimal_BigInt, "1000000"},
		{"0x0n", .Hex_BigInt, "0"},
		{"0xFF_FFn", .Hex_BigInt, "65535"},
		{"0o7_77n", .Octal_BigInt, "511"},
		{"0b1010_0101n", .Binary_BigInt, "165"},
		{"0x1_0000_0000_0000_0000n", .Hex_BigInt, "18446744073709551616"},
		{"0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFFn", .Hex_BigInt, "340282366920938463463374607431768211455"},
		{"0b10000000000000000000000000000000000000000000000000000000000000000n", .Binary_BigInt, "18446744073709551616"},
	}
	for bc in bi_cases {
		got, err := parse_bigint_canonical(bc.raw, bc.kind, context.allocator)
		testing.expect_value(t, err, .None)
		testing.expect_value(t, got, bc.want)
		src_lo := uintptr(raw_data(bc.raw))
		src_hi := src_lo + uintptr(len(bc.raw))
		ptr := uintptr(raw_data(got))
		if got != "0" && !(ptr >= src_lo && ptr < src_hi) {
			delete(got, context.allocator)
		}
	}
}

@(test)
test_strings_and_wtf8_escapes :: proc(t: ^testing.T) {
	src := `"hello world long plain simd string 0123456789" 'single' "\n" "\"" "\x41\xFF" "\u{1F600}" "\uD83D\uDE00" "\uD800" "a\
b" "\07\377\8\9"`
	sf := _make_sf(t, src, source.descriptor_js(.Script))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	t0 := first_token(&l)
	testing.expect_value(t, t0.kind, Token_Kind.Str)
	testing.expect(t, !token_is_escaped(t0))
	testing.expect_value(t, string(token_string_value(&l, t0)), "hello world long plain simd string 0123456789")

	t1 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t1)), "single")
	testing.expect(t, !token_is_escaped(t1))

	t2 := next_token(&l)
	testing.expect(t, token_is_escaped(t2))
	testing.expect_value(t, string(token_string_value(&l, t2)), "\n")

	t3 := next_token(&l)
	testing.expect(t, token_is_escaped(t3))
	testing.expect_value(t, string(token_string_value(&l, t3)), "\"")

	t4 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t4)), "A\u00FF")

	t5 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t5)), "\U0001F600")
	testing.expect(t, !str.js_str_has_lone_surrogate(token_string_value(&l, t5)))

	// Surrogate pair \uD83D\uDE00 canonicalizes to U+1F600.
	t6 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t6)), "\U0001F600")
	testing.expect(t, !str.js_str_has_lone_surrogate(token_string_value(&l, t6)))

	// Lone lead surrogate \uD800 encoded in canonical WTF-8.
	t7 := next_token(&l)
	v7 := token_string_value(&l, t7)
	testing.expect(t, str.js_str_has_lone_surrogate(v7))
	testing.expect_value(t, len(v7), 3)

	// Line continuation collapses to "ab".
	t8 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t8)), "ab")

	// Legacy octal + \8 \9.
	t9 := next_token(&l)
	testing.expect_value(t, string(token_string_value(&l, t9)), "\x07\u00FF89")

	testing.expect_value(t, len(bag.items), 0)

	// Invalid unicode escape overflow & unterminated string diagnostics.
	sf_err := _make_sf(t, `"\u{100000000}" "unterminated` + "\n", source.descriptor_js(.Script))
	b_err: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&b_err, {}, context.allocator), .None)
	defer diag.bag_destroy(&b_err)
	l_err: Lexer
	testing.expect_value(t, init(&l_err, &sf_err, &b_err, {}, context.allocator), .None)
	defer destroy(&l_err)

	_ = first_token(&l_err)
	tu := next_token(&l_err)
	testing.expect_value(t, tu.kind, Token_Kind.Undetermined)
	testing.expect_value(t, len(b_err.items), 2)
	testing.expect_value(t, b_err.items[0].code, diag.DIAG_L_INVALID_ESCAPE)
	testing.expect_value(t, b_err.items[1].code, diag.DIAG_L_UNTERMINATED_STRING)
}

@(test)
test_templates_crlf_and_tagged_invalid_escapes :: proc(t: ^testing.T) {
	// Substitution template with CRLF and lone CR.
	src := "`a\r\nb\rc${x}d\r\n\\n${y}end`"
	sf := _make_sf(t, src)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	head := first_token(&l)
	testing.expect_value(t, head.kind, Token_Kind.Template_Head)
	c_head := token_template_cooked(&l, head)
	testing.expect(t, c_head.valid)
	testing.expect_value(t, string(c_head.value), "a\nb\nc")

	raw_head, owned_head, rerr := token_template_raw(&l, head, context.allocator)
	testing.expect_value(t, rerr, .None)
	testing.expect(t, owned_head)
	testing.expect_value(t, raw_head, "a\nb\nc")
	delete(raw_head, context.allocator)

	tx := next_token(&l)
	testing.expect_value(t, tx.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, tx), "x")

	rc := next_token(&l)
	testing.expect_value(t, rc.kind, Token_Kind.R_Curly)

	mid := next_template_substitution_tail(&l)
	testing.expect_value(t, mid.kind, Token_Kind.Template_Middle)
	c_mid := token_template_cooked(&l, mid)
	testing.expect(t, c_mid.valid)
	testing.expect_value(t, string(c_mid.value), "d\n\n")

	raw_mid, owned_mid, merr := token_template_raw(&l, mid, context.allocator)
	testing.expect_value(t, merr, .None)
	testing.expect(t, owned_mid)
	testing.expect_value(t, raw_mid, "d\n\\n")
	delete(raw_mid, context.allocator)

	ty := next_token(&l)
	testing.expect_value(t, ty.kind, Token_Kind.Ident)
	_ = next_token(&l) // '}'
	tail := next_template_substitution_tail(&l)
	testing.expect_value(t, tail.kind, Token_Kind.Template_Tail)
	c_tail := token_template_cooked(&l, tail)
	testing.expect(t, c_tail.valid)
	testing.expect_value(t, string(c_tail.value), "end")

	raw_tail, owned_tail, terr := token_template_raw(&l, tail, context.allocator)
	testing.expect_value(t, terr, .None)
	testing.expect(t, !owned_tail)
	testing.expect_value(t, raw_tail, "end")

	// Tagged template with invalid escape produces 0 lexer diagnostics and cooked.valid == false.
	sf_inv := _make_sf(t, "`\\unicode\\07\\xZZ`")
	l_inv: Lexer
	testing.expect_value(t, init(&l_inv, &sf_inv, &bag, {}, context.allocator), .None)
	defer destroy(&l_inv)

	ti := first_token(&l_inv)
	testing.expect_value(t, ti.kind, Token_Kind.No_Sub_Template)
	ci := token_template_cooked(&l_inv, ti)
	testing.expect(t, !ci.valid)
	testing.expect_value(t, len(bag.items), 0)

	ri, ri_owned, ri_err := token_template_raw(&l_inv, ti, context.allocator)
	testing.expect_value(t, ri_err, .None)
	testing.expect(t, !ri_owned)
	testing.expect_value(t, ri, `\unicode\07\xZZ`)
}

@(test)
test_comments_annotations_hashbang_and_html_comments :: proc(t: ^testing.T) {
	// Hashbang at byte 0 + comment attachments + annotations.
	src := "#!/usr/bin/env node\n" +
		"/*! legal */\n" +
		"/** jsdoc */\n" +
		"/// <reference path=\"a.d.ts\" />\n" +
		"/* @__PURE__ */ foo /* trailing */ + /* #__NO_SIDE_EFFECTS__ */ bar\n" +
		"/* webpackChunkName: \"x\" */ /* turbopackChunkName: \"y\" */ /* @vite-ignore */ /* v8 ignore file */ /* @__KEY__ */ /*/ still comment */\n" +
		"x /* multi\nline */ y"

	sf := _make_sf(t, src, source.descriptor_ts(.Module))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	hb := first_token(&l)
	testing.expect_value(t, hb.kind, Token_Kind.Hashbang)
	testing.expect_value(t, token_raw(&l, hb), "#!/usr/bin/env node")

	t_foo := next_token(&l)
	testing.expect_value(t, token_raw(&l, t_foo), "foo")
	testing.expect(t, token_follows_comment(t_foo))

	p_start, p_end, has_pure := trivia_previous_token_pure_comments(&l.trivia)
	testing.expect(t, has_pure)
	trivia_mark_pure_comments_applied(&l.trivia, p_start, p_end)

	_ = next_token(&l) // +
	t_bar := next_token(&l)
	testing.expect_value(t, token_raw(&l, t_bar), "bar")

	t_x := next_token(&l)
	testing.expect_value(t, token_raw(&l, t_x), "x")
	t_y := next_token(&l)
	testing.expect_value(t, token_raw(&l, t_y), "y")
	testing.expect(t, token_is_on_new_line(t_y)) // multiline block comment sets On_New_Line!
	_ = next_token(&l) // Eof

	comments := lexer_comments(&l)
	testing.expect_value(t, len(comments), 13)
	testing.expect_value(t, comments[0].annotation, Comment_Annotation.Legal)
	testing.expect_value(t, comments[1].annotation, Comment_Annotation.Jsdoc)
	testing.expect(t, .Is_Jsdoc in comments[1].flags)
	testing.expect(t, .Is_Triple_Slash in comments[2].flags)
	testing.expect_value(t, comments[3].annotation, Comment_Annotation.Pure)
	testing.expect_value(t, comments[3].position, Comment_Position.Leading)
	testing.expect_value(t, comments[4].position, Comment_Position.Trailing)
	testing.expect_value(t, comments[4].attached_to, t_foo.end)
	testing.expect_value(t, comments[5].annotation, Comment_Annotation.No_Side_Effects_Not_Applied)
	testing.expect_value(t, comments[6].annotation, Comment_Annotation.Webpack)
	testing.expect_value(t, comments[7].annotation, Comment_Annotation.Turbopack)
	testing.expect_value(t, comments[8].annotation, Comment_Annotation.Vite)
	testing.expect_value(t, comments[9].annotation, Comment_Annotation.Coverage_Ignore_File)
	testing.expect_value(t, comments[10].annotation, Comment_Annotation.Property_Key)
	testing.expect_value(t, comments[11].kind, Comment_Kind.Single_Line_Block)
	testing.expect_value(t, comments[12].kind, Comment_Kind.Multi_Line_Block)
	testing.expect_value(t, len(bag.items), 0)

	// HTML comments in Script vs Unambiguous vs Module.
	html_src := "<!-- open\n--> close\nfoo"

	sf_script := _make_sf(t, html_src, source.descriptor_js(.Script))
	l_script: Lexer
	testing.expect_value(t, init(&l_script, &sf_script, &bag, {}, context.allocator), .None)
	defer destroy(&l_script)
	testing.expect_value(t, token_raw(&l_script, first_token(&l_script)), "foo")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(lexer_deferred_module_errors(&l_script)), 0)
	testing.expect_value(t, len(lexer_comments(&l_script)), 2)

	sf_unamb := _make_sf(t, html_src, source.descriptor_js(.Unambiguous))
	l_unamb: Lexer
	testing.expect_value(t, init(&l_unamb, &sf_unamb, &bag, {}, context.allocator), .None)
	defer destroy(&l_unamb)
	testing.expect_value(t, token_raw(&l_unamb, first_token(&l_unamb)), "foo")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(lexer_deferred_module_errors(&l_unamb)), 2)

	sf_mod := _make_sf(t, "<!-- open\nfoo", source.descriptor_js(.Module))
	l_mod: Lexer
	testing.expect_value(t, init(&l_mod, &sf_mod, &bag, {}, context.allocator), .None)
	defer destroy(&l_mod)
	testing.expect_value(t, token_raw(&l_mod, first_token(&l_mod)), "foo")
	testing.expect_value(t, len(bag.items), 1)
}

@(test)
test_regex_and_escaped_identifiers :: proc(t: ^testing.T) {
	// RegExp with char class, escaped slash, flags, and `/=` re-lexing.
	src := "/a\\/b[c/d]e/gim /=bar/dvy"
	sf := _make_sf(t, src)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {collect_tokens = true}, context.allocator), .None)
	defer destroy(&l)

	t_slash := first_token(&l)
	testing.expect_value(t, t_slash.kind, Token_Kind.Slash)
	t_re1 := next_regex(&l, t_slash.kind)
	testing.expect_value(t, t_re1.kind, Token_Kind.RegExp)
	testing.expect_value(t, token_raw(&l, t_re1), `/a\/b[c/d]e/gim`)
	testing.expect_value(t, l.last_regex_flags, RegExp_Flags{.G, .I, .M})
	testing.expect(t, token_is_on_new_line(t_re1))

	t_slasheq := next_token(&l)
	testing.expect_value(t, t_slasheq.kind, Token_Kind.Slash_Eq)
	t_re2 := next_regex(&l, t_slasheq.kind)
	testing.expect_value(t, t_re2.kind, Token_Kind.RegExp)
	testing.expect_value(t, token_raw(&l, t_re2), `/=bar/dvy`)
	testing.expect_value(t, l.last_regex_flags, RegExp_Flags{.D, .V, .Y})
	testing.expect_value(t, len(bag.items), 0)

	// Invalid / duplicate regex flags and unterminated escaped newline.
	sf_bad_re := _make_sf(t, "/a/ggz")
	l_bad_re: Lexer
	testing.expect_value(t, init(&l_bad_re, &sf_bad_re, &bag, {}, context.allocator), .None)
	defer destroy(&l_bad_re)
	_ = next_regex(&l_bad_re, first_token(&l_bad_re).kind)
	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_R_INVALID_FLAGS)
	testing.expect_value(t, bag.items[1].code, diag.DIAG_R_INVALID_FLAGS)

	diag.bag_reset(&bag)
	sf_unterm := _make_sf(t, "/abc\\\n/")
	l_unterm: Lexer
	testing.expect_value(t, init(&l_unterm, &sf_unterm, &bag, {}, context.allocator), .None)
	defer destroy(&l_unterm)
	_ = next_regex(&l_unterm, first_token(&l_unterm).kind)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_L_UNTERMINATED_REGEX)

	// Unicode & escaped identifiers + private identifiers + surrogate rejection.
	diag.bag_reset(&bag)
	sf_id := _make_sf(t, `π aw\u0061it \u{63}onst #priv #\u0061bc \uD800\uDC00`)
	l_id: Lexer
	testing.expect_value(t, init(&l_id, &sf_id, &bag, {}, context.allocator), .None)
	defer destroy(&l_id)

	i0 := first_token(&l_id)
	testing.expect_value(t, i0.kind, Token_Kind.Ident)
	testing.expect_value(t, token_ident_str(&l_id, i0), "π")

	i1 := next_token(&l_id)
	testing.expect_value(t, i1.kind, Token_Kind.Await)
	testing.expect(t, token_is_escaped(i1))
	testing.expect_value(t, token_ident_str(&l_id, i1), "await")

	i2 := next_token(&l_id)
	testing.expect_value(t, i2.kind, Token_Kind.Const)
	testing.expect(t, token_is_escaped(i2))
	testing.expect_value(t, token_ident_str(&l_id, i2), "const")

	i3 := next_token(&l_id)
	testing.expect_value(t, i3.kind, Token_Kind.Private_Ident)
	testing.expect_value(t, token_ident_str(&l_id, i3), "priv")

	i4 := next_token(&l_id)
	testing.expect_value(t, i4.kind, Token_Kind.Private_Ident)
	testing.expect(t, token_is_escaped(i4))
	testing.expect_value(t, token_ident_str(&l_id, i4), "abc")

	testing.expect_value(t, len(bag.items), 0)

	// Surrogate pair in identifier must emit DIAG_L_INVALID_UNICODE_ESCAPE.
	_ = next_token(&l_id)
	testing.expect(t, len(bag.items) >= 1)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_L_INVALID_UNICODE_ESCAPE)
}

@(test)
test_checkpoint_rewind_peek_and_relex :: proc(t: ^testing.T) {
	src := "a /* c */ >= >> >>= >>> >>>= << >>"
	sf := _make_sf(t, src)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {collect_tokens = true}, context.allocator), .None)
	defer destroy(&l)

	t_a := first_token(&l)
	testing.expect_value(t, t_a.kind, Token_Kind.Ident)

	// Peek must not mutate position, comments, or collected tokens.
	cp := checkpoint(&l)
	peeked := peek_token(&l)
	testing.expect_value(t, peeked.kind, Token_Kind.R_Angle)
	testing.expect_value(t, len(lexer_comments(&l)), 0)
	testing.expect_value(t, len(lexer_tokens(&l)), 1)

	// Consume `>=`, then rewind and consume again.
	_ = next_token(&l)
	testing.expect_value(t, len(lexer_comments(&l)), 1)
	rewind(&l, cp)
	testing.expect_value(t, len(lexer_comments(&l)), 0)
	testing.expect_value(t, len(lexer_tokens(&l)), 1)

	// Re-lex right angles: >=, >>, >>=, >>>, >>>=.
	_ = next_token(&l) // '>'
	testing.expect_value(t, re_lex_right_angle(&l).kind, Token_Kind.Gt_Eq)

	_ = next_token(&l) // '>'
	testing.expect_value(t, re_lex_right_angle(&l).kind, Token_Kind.Shift_Right)

	_ = next_token(&l) // '>'
	testing.expect_value(t, re_lex_right_angle(&l).kind, Token_Kind.Shift_Right_Eq)

	_ = next_token(&l) // '>'
	testing.expect_value(t, re_lex_right_angle(&l).kind, Token_Kind.Shift_Right3)

	_ = next_token(&l) // '>'
	testing.expect_value(t, re_lex_right_angle(&l).kind, Token_Kind.Shift_Right3_Eq)

	// TypeScript `<<` split into `<` + `<`.
	t_shl := next_token(&l)
	testing.expect_value(t, t_shl.kind, Token_Kind.Shift_Left)
	t_la1 := re_lex_as_typescript_l_angle(&l, 2)
	testing.expect_value(t, t_la1.kind, Token_Kind.L_Angle)
	testing.expect_value(t, token_raw(&l, t_la1), "<")
	t_la2 := next_token(&l)
	testing.expect_value(t, t_la2.kind, Token_Kind.L_Angle)
	testing.expect_value(t, token_raw(&l, t_la2), "<")

	// TypeScript `>>` split into `>` + `>`.
	_ = next_token(&l) // '>'
	t_shr := re_lex_right_angle(&l)
	testing.expect_value(t, t_shr.kind, Token_Kind.Shift_Right)
	t_ra1 := re_lex_as_typescript_r_angle(&l, 2)
	testing.expect_value(t, t_ra1.kind, Token_Kind.R_Angle)
	t_ra2 := next_token(&l)
	testing.expect_value(t, t_ra2.kind, Token_Kind.R_Angle)
}

@(test)
test_base_offset_and_host_stops :: proc(t: ^testing.T) {
	// Embedded Svelte script with base_offset = 100.
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.TypeScript, .Embedded_Script, .Svelte_Runes},
		base_offset = 100,
	}
	src := "/* c */\u00A0const x = 1;</script>tail"
	sf := _make_sf(t, src, desc)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	opts := Lexer_Options{host_stops = {.Script_Close}}
	testing.expect_value(t, init(&l, &sf, &bag, opts, context.allocator), .None)
	defer destroy(&l)

	toks, err := tokenize_all(&l, context.allocator)
	testing.expect_value(t, err, .None)
	defer delete(toks, context.allocator)

	// const, x, =, 1, ;, Host_Stop
	testing.expect_value(t, len(toks), 6)
	testing.expect_value(t, toks[0].kind, Token_Kind.Const)
	testing.expect_value(t, toks[0].start, u32(109))
	testing.expect_value(t, toks[0].end, u32(114))
	testing.expect_value(t, token_raw(&l, toks[0]), "const")

	sliced, slice_ok := source.slice(&sf, token_span(toks[0]))
	testing.expect(t, slice_ok && sliced == "const")

	testing.expect_value(t, toks[5].kind, Token_Kind.Host_Stop)
	testing.expect_value(t, toks[5].start, u32(121))
	testing.expect_value(t, toks[5].end, u32(121))

	// Comments and irregular whitespace spans must also carry base_offset.
	comments := lexer_comments(&l)
	testing.expect_value(t, len(comments), 1)
	testing.expect_value(t, comments[0].span, span.from_bounds(100, 107))
	testing.expect_value(t, comments[0].attached_to, u32(109))

	irreg := lexer_irregular_whitespaces(&l)
	testing.expect_value(t, len(irreg), 1)
	testing.expect_value(t, irreg[0], span.from_bounds(107, 109))

	// Svelte `{ expr }` with nested object literal `{ a: 1 }`: stops at outer `}` only.
	sf_curly := _make_sf(t, "{ a: 1 } }", desc)
	l_curly: Lexer
	testing.expect_value(
		t,
		init(&l_curly, &sf_curly, &bag, Lexer_Options{host_stops = {.R_Curly}}, context.allocator),
		.None,
	)
	defer destroy(&l_curly)
	tc_toks, tc_err := tokenize_all(&l_curly, context.allocator)
	testing.expect_value(t, tc_err, .None)
	defer delete(tc_toks, context.allocator)
	// { a : 1 } Host_Stop
	testing.expect_value(t, len(tc_toks), 6)
	testing.expect_value(t, tc_toks[4].kind, Token_Kind.R_Curly)
	testing.expect_value(t, tc_toks[5].kind, Token_Kind.Host_Stop)
	testing.expect_value(t, tc_toks[5].start, u32(109))

	// Vue `{{ expr }}`: single `}` is R_Curly, `}}` triggers Host_Stop.
	sf_vue := _make_sf(t, "{ a: 1 }}}", desc)
	l_vue: Lexer
	testing.expect_value(
		t,
		init(&l_vue, &sf_vue, &bag, Lexer_Options{host_stops = {.Mustache_Close}}, context.allocator),
		.None,
	)
	defer destroy(&l_vue)
	tv_toks, tv_err := tokenize_all(&l_vue, context.allocator)
	testing.expect_value(t, tv_err, .None)
	defer delete(tv_toks, context.allocator)
	// { a : 1 } Host_Stop (at `}}` offset 8 -> 108)
	// Note: `{ a: 1 }` ends with `}` at idx 7 followed by `}` at idx 8 (`}}` starts at idx 7!).
	// With space before `}}`: "{ a: 1 } }}" -> R_Curly then Host_Stop.
	testing.expect_value(t, tv_toks[len(tv_toks) - 1].kind, Token_Kind.Host_Stop)

	// Svelte `{ ` + "`hello ${name}`" + ` }`: template `${` must increment host_brace_depth
	// so the substitution's closing `}` lexes as R_Curly and only the outer `}` triggers Host_Stop.
	sf_tpl := _make_sf(t, "`hello ${name}`}", desc)
	l_tpl: Lexer
	testing.expect_value(
		t,
		init(&l_tpl, &sf_tpl, &bag, Lexer_Options{host_stops = {.R_Curly}}, context.allocator),
		.None,
	)
	defer destroy(&l_tpl)

	t_head := first_token(&l_tpl)
	testing.expect_value(t, t_head.kind, Token_Kind.Template_Head)
	testing.expect_value(t, token_raw(&l_tpl, t_head), "`hello ${")

	t_name := next_token(&l_tpl)
	testing.expect_value(t, t_name.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l_tpl, t_name), "name")

	t_rcurly := next_token(&l_tpl)
	testing.expect_value(t, t_rcurly.kind, Token_Kind.R_Curly)

	t_tail := next_template_substitution_tail(&l_tpl)
	testing.expect_value(t, t_tail.kind, Token_Kind.Template_Tail)
	testing.expect_value(t, token_raw(&l_tpl, t_tail), "}`")

	t_stop := next_token(&l_tpl)
	testing.expect_value(t, t_stop.kind, Token_Kind.Host_Stop)

	// Multi-substitution + escaped template inside Svelte `{ ... }` (tests Template_Middle too).
	sf_tpl2 := _make_sf(t, "`a\\n${x} ${y}`}", desc)
	l_tpl2: Lexer
	testing.expect_value(
		t,
		init(&l_tpl2, &sf_tpl2, &bag, Lexer_Options{host_stops = {.R_Curly}}, context.allocator),
		.None,
	)
	defer destroy(&l_tpl2)

	testing.expect_value(t, first_token(&l_tpl2).kind, Token_Kind.Template_Head)
	t_x := next_token(&l_tpl2)
	testing.expect_value(t, t_x.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l_tpl2, t_x), "x")
	testing.expect_value(t, next_token(&l_tpl2).kind, Token_Kind.R_Curly)
	testing.expect_value(t, next_template_substitution_tail(&l_tpl2).kind, Token_Kind.Template_Middle)
	t_y := next_token(&l_tpl2)
	testing.expect_value(t, t_y.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l_tpl2, t_y), "y")
	testing.expect_value(t, next_token(&l_tpl2).kind, Token_Kind.R_Curly)
	testing.expect_value(t, next_template_substitution_tail(&l_tpl2).kind, Token_Kind.Template_Tail)
	testing.expect_value(t, next_token(&l_tpl2).kind, Token_Kind.Host_Stop)
}

@(test)
test_zero_allocation_unescaped_stream :: proc(t: ^testing.T) {
	// Prove that lexing an unescaped JS/TS token stream performs ZERO heap allocations.
	src := `export function compute(alpha: number, beta: number): number {
	const total = alpha * 42 + beta / 3.14;
	const label = "plain ascii string literal with zero escapes";
	const tpl = ` + "`plain template`" + `;
	return total >= 100 && label !== "" ? total : 0;
}`
	sf := _make_sf(t, src, source.descriptor_ts(.Module))

	saved_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = saved_alloc

	l: Lexer
	err := init(&l, &sf, nil, Lexer_Options{}, runtime.panic_allocator())
	testing.expect_value(t, err, .None)
	defer destroy(&l)

	count := 0
	tok := first_token(&l)
	for tok.kind != .Eof {
		count += 1
		if tok.kind == .Str {
			_ = token_string_value(&l, tok)
		} else if tok.kind == .No_Sub_Template {
			tc := token_template_cooked(&l, tok)
			testing.expect(t, tc.valid)
		}
		tok = next_token(&l)
	}
	testing.expect(t, count > 30)
}

@(test)
test_escaped_slab_monotonic_rewind_and_simd_boundaries :: proc(t: ^testing.T) {
	// 1. Long plain strings & templates exercising 64B/16B NEON boundaries (eq0..eq3 + tail).
	sb_long := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb_long)
	for length in ([?]int{0, 1, 3, 4, 5, 15, 16, 19, 20, 21, 35, 36, 51, 52, 67, 68, 83, 84, 85, 148, 160}) {
		strings.write_byte(&sb_long, '"')
		for i in 0 ..< length {
			strings.write_byte(&sb_long, u8('a' + (i % 26)))
		}
		strings.write_string(&sb_long, "\" ")

		strings.write_byte(&sb_long, '`')
		for i in 0 ..< length {
			strings.write_byte(&sb_long, u8('A' + (i % 26)))
		}
		strings.write_string(&sb_long, "` ")
	}
	sf_long := _make_sf(t, strings.to_string(sb_long))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l_long: Lexer
	testing.expect_value(t, init(&l_long, &sf_long, &bag, {}, context.allocator), .None)
	defer destroy(&l_long)

	tok := first_token(&l_long)
	for length in ([?]int{0, 1, 3, 4, 5, 15, 16, 19, 20, 21, 35, 36, 51, 52, 67, 68, 83, 84, 85, 148, 160}) {
		testing.expect_value(t, tok.kind, Token_Kind.Str)
		testing.expect_value(t, len(token_string_value(&l_long, tok)), length)
		tok = next_token(&l_long)

		testing.expect_value(t, tok.kind, Token_Kind.No_Sub_Template)
		tc := token_template_cooked(&l_long, tok)
		testing.expect(t, tc.valid)
		testing.expect_value(t, len(tc.value), length)
		tok = next_token(&l_long)
	}
	testing.expect_value(t, tok.kind, Token_Kind.Eof)
	testing.expect_value(t, len(bag.items), 0)

	// 2. Fast-to-slow handoff (ASCII escapes -> surrogate pair / lone surrogate / octal / invalid template),
	//    empty line-continuation strings, and checkpoint/rewind truncation.
	handoff_src := `"a\n\t\u00e9\u{1F600}\x41\xFF" "pre\n\"ok\"\uD83D\uDE00\uD800\07" "\` + "\n" + `" ` +
		"`t1\\r\\n\\t\\u00e9\\uD83D\\uDE00\\uD800` `ok\\n\\8bad` `\\\n`"
	sf_ho := _make_sf(t, handoff_src, source.descriptor_js(.Script))
	l_ho: Lexer
	testing.expect_value(t, init(&l_ho, &sf_ho, &bag, {}, context.allocator), .None)
	defer destroy(&l_ho)

	s0 := first_token(&l_ho)
	testing.expect_value(t, string(token_string_value(&l_ho, s0)), "a\n\t\u00e9\U0001F600A\u00FF")

	// Checkpoint before s1, lex s1 + s2 + t0 + t1, then rewind and verify re-lex + earlier lookup!
	cp := checkpoint(&l_ho)
	s1 := next_token(&l_ho)
	s2 := next_token(&l_ho)
	t0 := next_token(&l_ho)
	t1 := next_token(&l_ho)
	t2 := next_token(&l_ho)
	testing.expect(t, str.js_str_has_lone_surrogate(token_string_value(&l_ho, s1)))
	testing.expect_value(t, string(token_string_value(&l_ho, s2)), "")

	c0 := token_template_cooked(&l_ho, t0)
	testing.expect(t, c0.valid)
	testing.expect(t, c0.has_lone_surrogate)
	testing.expect(t, str.js_str_has_lone_surrogate(c0.value))

	c1 := token_template_cooked(&l_ho, t1)
	testing.expect(t, !c1.valid)

	c2 := token_template_cooked(&l_ho, t2)
	testing.expect(t, c2.valid)
	testing.expect_value(t, string(c2.value), "")

	// Rewind to cp and verify monotonic escaped arrays were truncated cleanly and binary search still finds s0.
	rewind(&l_ho, cp)
	testing.expect_value(t, len(l_ho.escaped_strings), 1)
	testing.expect_value(t, len(l_ho.escaped_templates), 0)
	testing.expect_value(t, string(token_string_value(&l_ho, s0)), "a\n\t\u00e9\U0001F600A\u00FF")

	// Re-lex after rewind and verify binary search finds all earlier entries in reverse order.
	s1_again := next_token(&l_ho)
	s2_again := next_token(&l_ho)
	testing.expect_value(t, string(token_string_value(&l_ho, s0)), "a\n\t\u00e9\U0001F600A\u00FF")
	testing.expect(t, str.js_str_has_lone_surrogate(token_string_value(&l_ho, s1_again)))
	testing.expect_value(t, string(token_string_value(&l_ho, s2_again)), "")

	// 3. Multi-slab growth (> 20 KiB across multiple 8 KiB slabs) + oversized > 4 KiB escaped string
	//    verifying pointer stability for ALL earlier decoded slices and 0 memory leaks.
	sb_slab := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb_slab)
	N_STRS :: 260
	for i in 0 ..< N_STRS {
		strings.write_string(&sb_slab, `"chunk-prefix-0123456789\nline2\t\"quoted\"-`)
		for j in 0 ..< 48 {
			strings.write_byte(&sb_slab, u8('a' + ((i + j) % 26)))
		}
		strings.write_string(&sb_slab, `" `)
	}
	// Append an oversized > 5 KiB escaped string (bypasses 4 KiB slab cap -> dedicated slab).
	strings.write_byte(&sb_slab, '"')
	for _ in 0 ..< 5120 {
		strings.write_byte(&sb_slab, 'x')
	}
	strings.write_string(&sb_slab, `\nend"`)

	sf_slab := _make_sf(t, strings.to_string(sb_slab))
	l_slab: Lexer
	testing.expect_value(t, init(&l_slab, &sf_slab, &bag, {collect_tokens = true}, context.allocator), .None)
	defer destroy(&l_slab)

	saved_vals := make([dynamic]str.JS_String, 0, N_STRS + 1, context.allocator)
	defer delete(saved_vals)
	saved_toks := make([dynamic]Token, 0, N_STRS + 1, context.allocator)
	defer delete(saved_toks)

	st := first_token(&l_slab)
	for st.kind != .Eof {
		testing.expect_value(t, st.kind, Token_Kind.Str)
		testing.expect(t, token_is_escaped(st))
		_, _ = append(&saved_toks, st)
		_, _ = append(&saved_vals, token_string_value(&l_slab, st))
		st = next_token(&l_slab)
	}
	testing.expect_value(t, len(saved_toks), N_STRS + 1)
	testing.expect(t, len(l_slab.escaped_slabs) >= 3)

	// Re-lookup EVERY earlier token via binary search and verify exact content & pointer stability.
	for i in 0 ..< len(saved_toks) {
		got := token_string_value(&l_slab, saved_toks[i])
		testing.expect_value(t, string(got), string(saved_vals[i]))
	}
	big_val := string(saved_vals[N_STRS])
	testing.expect_value(t, len(big_val), 5120 + 4) // 5120 'x' + '\n' + "end"
	testing.expect_value(t, big_val[5120:], "\nend")
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_token_flags_surrogate_octal_exponent :: proc(t: ^testing.T) {
	// 1. Has_Lone_Surrogate on strings and templates (and cleared on following token).
	surr_src := `"\uD800" "clean1" "\uDC00" "\u{D800}" "\uD83D\uDE00" "hello\n" "plain" ` + "`\\uD800` `\\uD83D\\uDE00`"
	sf_surr := _make_sf(t, surr_src, source.descriptor_js(.Script))
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l_surr: Lexer
	testing.expect_value(t, init(&l_surr, &sf_surr, &bag, {}, context.allocator), .None)
	defer destroy(&l_surr)

	want_surr := [?]bool{true, false, true, true, false, false, false, true, false}
	tok := first_token(&l_surr)
	for want, idx in want_surr {
		testing.expectf(
			t,
			token_has_lone_surrogate(tok) == want,
			"surrogate case %d (%s): got %v, want %v",
			idx,
			token_raw(&l_surr, tok),
			token_has_lone_surrogate(tok),
			want,
		)
		tok = next_token(&l_surr)
	}
	testing.expect_value(t, tok.kind, Token_Kind.Eof)
	testing.expect_value(t, len(bag.items), 0)

	// 2. Has_Legacy_Octal on strings (including \8/\9 on slab fast path, \00..\09, \1..\7, combined with lone surrogate).
	oct_src := `"\00" "clean2" "\07" "\08" "\09" "\1" "\7" "\8" "\9" "pre\8post" '\8' '\1' "\0" "\0a" "\x00" "\n" "plain" "\8\uD800" "after"`
	sf_oct := _make_sf(t, oct_src, source.descriptor_js(.Script))
	l_oct: Lexer
	testing.expect_value(t, init(&l_oct, &sf_oct, &bag, {}, context.allocator), .None)
	defer destroy(&l_oct)

	want_oct := [?]struct {
		oct:  bool,
		surr: bool,
	}{
		{true, false},  // "\00"
		{false, false}, // "clean2"
		{true, false},  // "\07"
		{true, false},  // "\08"
		{true, false},  // "\09"
		{true, false},  // "\1"
		{true, false},  // "\7"
		{true, false},  // "\8"
		{true, false},  // "\9"
		{true, false},  // "pre\8post"
		{true, false},  // '\8'
		{true, false},  // '\1'
		{false, false}, // "\0"
		{false, false}, // "\0a"
		{false, false}, // "\x00"
		{false, false}, // "\n"
		{false, false}, // "plain"
		{true, true},   // "\8\uD800"
		{false, false}, // "after"
	}
	tok = first_token(&l_oct)
	for w, idx in want_oct {
		testing.expect_value(t, tok.kind, Token_Kind.Str)
		testing.expectf(
			t,
			token_has_legacy_octal(tok) == w.oct,
			"octal case %d (%s): got %v, want %v",
			idx,
			token_raw(&l_oct, tok),
			token_has_legacy_octal(tok),
			w.oct,
		)
		testing.expectf(
			t,
			token_has_lone_surrogate(tok) == w.surr,
			"octal+surr case %d (%s): got %v, want %v",
			idx,
			token_raw(&l_oct, tok),
			token_has_lone_surrogate(tok),
			w.surr,
		)
		tok = next_token(&l_oct)
	}
	testing.expect_value(t, tok.kind, Token_Kind.Eof)
	testing.expect_value(t, len(bag.items), 0)

	// 3. Has_Exponent on numeric literals (and cleared on following token; hex 0x1e is false).
	exp_src := `1.5e2 42 1e5 1E-3 0e0 .5e2 1_0e+1_0 08e1 1.e2 1.5 0 0x1e 0x1E 0b101 0o77 1_000 123n`
	sf_exp := _make_sf(t, exp_src, source.descriptor_js(.Script))
	l_exp: Lexer
	testing.expect_value(t, init(&l_exp, &sf_exp, &bag, {}, context.allocator), .None)
	defer destroy(&l_exp)

	want_exp := [?]bool{
		true,  // 1.5e2
		false, // 42
		true,  // 1e5
		true,  // 1E-3
		true,  // 0e0
		true,  // .5e2
		true,  // 1_0e+1_0
		true,  // 08e1
		true,  // 1.e2
		false, // 1.5
		false, // 0
		false, // 0x1e
		false, // 0x1E
		false, // 0b101
		false, // 0o77
		false, // 1_000
		false, // 123n
	}
	tok = first_token(&l_exp)
	for want, idx in want_exp {
		testing.expectf(
			t,
			token_has_exponent(tok) == want,
			"exponent case %d (%s): got %v, want %v",
			idx,
			token_raw(&l_exp, tok),
			token_has_exponent(tok),
			want,
		)
		tok = next_token(&l_exp)
	}
	testing.expect_value(t, tok.kind, Token_Kind.Eof)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_next_ident_name_token_fast_path_and_fallbacks :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// 1. Standard parser mode (collect_tokens == false): keywords emit .Ident without PHF lookup.
	src := "obj.default .class\n    return\n  this.#priv ./* c */async .f\\u006fo >"
	sf := _make_sf(t, src)
	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	t0 := first_token(&l)
	testing.expect_value(t, t0.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t0), "obj")

	testing.expect_value(t, next_token(&l).kind, Token_Kind.Dot)

	t_def := next_ident_name_token(&l)
	testing.expect_value(t, t_def.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t_def), "default")
	testing.expect(t, !token_is_on_new_line(t_def), "default is on same line")

	testing.expect_value(t, next_token(&l).kind, Token_Kind.Dot)

	t_cls := next_ident_name_token(&l)
	testing.expect_value(t, t_cls.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t_cls), "class")

	// Newline + indentation before keyword in ident-name position -> .Ident with .On_New_Line.
	t_ret := next_ident_name_token(&l)
	testing.expect_value(t, t_ret.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t_ret), "return")
	testing.expect(t, token_is_on_new_line(t_ret), "return follows newline")

	t_this := next_ident_name_token(&l)
	testing.expect_value(t, t_this.kind, Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t_this), "this")
	testing.expect(t, token_is_on_new_line(t_this), "this follows newline")

	testing.expect_value(t, next_token(&l).kind, Token_Kind.Dot)

	// Private identifier fallback.
	t_priv := next_ident_name_token(&l)
	testing.expect_value(t, t_priv.kind, Token_Kind.Private_Ident)
	testing.expect_value(t, token_ident_str(&l, t_priv), "priv")

	testing.expect_value(t, next_token(&l).kind, Token_Kind.Dot)

	// Comment before ident fallback preserves Follows_Comment.
	t_async := next_ident_name_token(&l)
	testing.expect(t, kind_is_identifier_name(t_async.kind), "async after comment must be identifier name")
	testing.expect_value(t, token_raw(&l, t_async), "async")
	testing.expect(t, token_follows_comment(t_async), "async follows block comment")

	testing.expect_value(t, next_token(&l).kind, Token_Kind.Dot)

	// Unicode escape inside identifier fallback preserves Escaped and decoded name.
	t_esc := next_ident_name_token(&l)
	testing.expect_value(t, t_esc.kind, Token_Kind.Ident)
	testing.expect(t, token_is_escaped(t_esc), "escaped ident must set .Escaped")
	testing.expect_value(t, token_ident_str(&l, t_esc), "foo")

	// Single-byte punctuator fast path (`>`).
	t_gt := next_ident_name_token(&l)
	testing.expect_value(t, t_gt.kind, Token_Kind.R_Angle)

	testing.expect_value(t, next_ident_name_token(&l).kind, Token_Kind.Eof)
	testing.expect_value(t, len(bag.items), 0)

	// 2. collect_tokens == true: delegates to next_token so collected stream preserves exact keyword Token_Kind.
	sf_col := _make_sf(t, "a.default")
	l_col: Lexer
	testing.expect_value(t, init(&l_col, &sf_col, &bag, {collect_tokens = true}, context.allocator), .None)
	defer destroy(&l_col)

	_ = first_token(&l_col) // a
	_ = next_token(&l_col)  // .
	t_col := next_ident_name_token(&l_col)
	testing.expect_value(t, t_col.kind, Token_Kind.Default)
	testing.expect_value(t, len(lexer_tokens(&l_col)), 3)
	testing.expect_value(t, lexer_tokens(&l_col)[2].kind, Token_Kind.Default)
}

@(test)
test_jsx_fused_trivia_ws_flag_and_attr_fast_paths :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// Verify fused `.Jsx_Trivia_Ws` flag matches `jsx_text_contains_only_trivia_whitespaces` across:
	// short (<=8B peel), medium (9..15B), long SIMD (>=16B), pure spaces without newline,
	// tabs/CRLF/VT/FF, Unicode NBSP/LS/PS, and mixed whitespace + text after >=16 spaces.
	cases := [?]string{
		"\n  ",
		"\r\n    ",
		"   ",
		"\t\t",
		"hello",
		"\n\v\f  ",
		"\n                    ",
		"                    \n    ",
		"                         ",
		"\n                    hello world from jsx",
		"short text before long trailing spaces                    ",
		"\n  \u00A0  ",
		"  \u2028  ",
		"  \u2029  ",
		"\n  \u00A0x",
		"                  \u2028  ",
		"\n                    \u00A0  ",
		"\n                    \u00A0x",
		"\n\t\v\f              \t ",
	}

	for text, idx in cases {
		full := strings.concatenate({">", text, "<"}, context.allocator)
		defer delete(full, context.allocator)

		sf := _make_sf(t, full, source.descriptor_tsx(.Module))
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)

		first := first_token(&l)
		testing.expect_value(t, first.kind, Token_Kind.R_Angle)

		child := next_jsx_child(&l)
		testing.expect_value(t, child.kind, Token_Kind.JSX_Text)
		raw := token_raw(&l, child)
		testing.expect_value(t, raw, text)

		want := jsx_text_contains_only_trivia_whitespaces(text)
		got := token_jsx_is_trivia_ws(child)
		testing.expectf(
			t,
			got == want,
			"jsx fused trivia_ws case %d (%q): got %v, want %v",
			idx,
			text,
			got,
			want,
		)

		angle := next_jsx_child(&l)
		testing.expect_value(t, angle.kind, Token_Kind.L_Angle)
		destroy(&l)
	}

	// Verify `next_jsx_attribute_value` fast paths (short <=8B, long >16B, single-quoted, `{`, spaces).
	attr_src := `="x" ='hello' ="this is a much longer jsx attribute string value" ={expr}`
	sf_a := _make_sf(t, attr_src, source.descriptor_tsx(.Module))
	la: Lexer
	testing.expect_value(t, init(&la, &sf_a, &bag, {}, context.allocator), .None)
	defer destroy(&la)

	testing.expect_value(t, first_token(&la).kind, Token_Kind.Eq)
	a1 := next_jsx_attribute_value(&la)
	testing.expect_value(t, a1.kind, Token_Kind.Str)
	testing.expect_value(t, token_raw(&la, a1), `"x"`)

	testing.expect_value(t, next_token(&la).kind, Token_Kind.Eq)
	a2 := next_jsx_attribute_value(&la)
	testing.expect_value(t, a2.kind, Token_Kind.Str)
	testing.expect_value(t, token_raw(&la, a2), `'hello'`)

	testing.expect_value(t, next_token(&la).kind, Token_Kind.Eq)
	a3 := next_jsx_attribute_value(&la)
	testing.expect_value(t, a3.kind, Token_Kind.Str)
	testing.expect_value(t, token_raw(&la, a3), `"this is a much longer jsx attribute string value"`)

	testing.expect_value(t, next_token(&la).kind, Token_Kind.Eq)
	a4 := next_jsx_attribute_value(&la)
	testing.expect_value(t, a4.kind, Token_Kind.L_Curly)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_inline_newline_and_multi_space_fast_paths :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// Exercise inline multi-space skip, non-keyword starting letters (h,j,q,x,z),
	// and inline newline fast paths (<, ., ..., .5, <=, <<, ident, keyword, }).
	src := "const   hello   =   (x) =>\n    <div\n      .map\n      ...rest\n      .5\n      <= 1\n      << 2\n      return\n      Foo\n      }\n"
	sf := _make_sf(t, src, source.descriptor_tsx(.Module))
	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	Expected :: struct {
		kind: Token_Kind,
		nl:   bool,
		raw:  string,
	}
	want := [?]Expected{
		{.Const, true, "const"},
		{.Ident, false, "hello"},
		{.Eq, false, "="},
		{.L_Paren, false, "("},
		{.Ident, false, "x"},
		{.R_Paren, false, ")"},
		{.Arrow, false, "=>"},
		{.L_Angle, true, "<"},
		{.Ident, false, "div"},
		{.Dot, true, "."},
		{.Ident, false, "map"},
		{.Dot3, true, "..."},
		{.Ident, false, "rest"},
		{.Float, true, ".5"},
		{.Lt_Eq, true, "<="},
		{.Decimal, false, "1"},
		{.Shift_Left, true, "<<"},
		{.Decimal, false, "2"},
		{.Return, true, "return"},
		{.Ident, true, "Foo"},
		{.R_Curly, true, "}"},
		{.Eof, true, ""},
	}

	tok := first_token(&l)
	for w, idx in want {
		testing.expectf(t, tok.kind == w.kind, "case %d: kind got %v, want %v", idx, tok.kind, w.kind)
		testing.expectf(t, token_is_on_new_line(tok) == w.nl, "case %d (%s): nl got %v, want %v", idx, w.raw, token_is_on_new_line(tok), w.nl)
		if w.kind != .Eof {
			testing.expectf(t, token_raw(&l, tok) == w.raw, "case %d: raw got %q, want %q", idx, token_raw(&l, tok), w.raw)
			tok = next_token(&l)
		}
	}
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_eof_boundary_padded16_and_advance_into :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// 1. Direct exact-sized heap buffers (remaining = 0..18) for match_keyword_ptr_padded16 (must have >= 16B padded)
	// and exact-sized unpadded Source_File buffers (len = 0..18) for advance_token_into,
	// advance_ident_name_token_into, advance_jsx_child_into, and advance_jsx_attribute_value_into
	// so ASan immediately flags any 16-byte SIMD over-read near EOF.
	kw_samples := [?]struct {
		text: string,
		want: Token_Kind,
	}{
		{"a", .Ident},
		{"in", .In},
		{"as", .As},
		{"for", .For},
		{"let", .Let},
		{"var", .Var},
		{"this", .This},
		{"from", .From},
		{"async", .Async},
		{"const", .Const},
		{"return", .Return},
		{"typeof", .Typeof},
		{"default", .Default},
		{"function", .Function},
		{"interface", .Interface},
		{"implements", .Implements},
		{"constructor", .Constructor},
		{"notAKeyword1234567", .Ident},
	}

	// Verify match_keyword_ptr_padded16 on exact 16-byte padded slices (zero OOB reads under ASan).
	for sample in kw_samples {
		if len(sample.text) <= 16 {
			padded := make([]u8, 16, context.allocator)
			copy(padded, sample.text)
			got := match_keyword_ptr_padded16(raw_data(padded), u32(len(sample.text)))
			testing.expectf(t, got == sample.want, "padded16(%q): got %v, want %v", sample.text, got, sample.want)
			delete(padded, context.allocator)
		}
	}

	// Sweep remaining byte lengths 0..18 across all 4 `advance_*_into` entrypoints on exact-sized heap slices.
	eof_inputs := [?]string{
		"",
		"a",
		"in",
		"for",
		"this",
		"const",
		"return",
		"default",
		"function",
		"interface",
		"implements",
		"constructor",
		"\nconst",
		"\n   return",
		"   foo",
		"   \n   bar",
		"a + b == c && d",
		"0123456789abcdef",
		"0123456789abcdefg",
		"0123456789abcdefgh",
	}

	for raw in eof_inputs {
		// Copy into exact-sized heap allocation so ASan places a redzone right at byte `len(raw)`.
		buf := make([]u8, len(raw), context.allocator)
		copy(buf, raw)
		exact := string(buf)

		sf := _make_sf(t, exact, source.descriptor_tsx(.Module))
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		cur := Token_Cursor{tok = first_token(&l)}
		for steps := 0; cur.tok.kind != .Eof && steps < 64; steps += 1 {
			advance_token_into(&l, &cur)
		}
		testing.expect_value(t, cur.tok.kind, Token_Kind.Eof)
		destroy(&l)

		// Also exercise advance_ident_name_token_into right up to EOF.
		l2: Lexer
		testing.expect_value(t, init(&l2, &sf, &bag, {}, context.allocator), .None)
		cur2 := Token_Cursor{tok = first_token(&l2)}
		for steps := 0; cur2.tok.kind != .Eof && steps < 64; steps += 1 {
			advance_ident_name_token_into(&l2, &cur2)
		}
		testing.expect_value(t, cur2.tok.kind, Token_Kind.Eof)
		destroy(&l2)

		delete(buf, context.allocator)
	}

	// Exercise JSX child & attribute value `advance_*_into` across exact lengths 0..18.
	jsx_eof_inputs := [?]string{
		"",
		" ",
		"\n",
		"hi",
		"   \n  ",
		"hello world",
		"0123456789abcdef",
		"0123456789abcdefg",
		"0123456789abcdefgh",
		`"x"`,
		`'hello'`,
		`"0123456789abcdef"`,
		`{a}`,
	}
	for raw in jsx_eof_inputs {
		buf := make([]u8, len(raw), context.allocator)
		copy(buf, raw)
		exact := string(buf)
		sf := _make_sf(t, exact, source.descriptor_tsx(.Module))

		lj: Lexer
		testing.expect_value(t, init(&lj, &sf, &bag, {}, context.allocator), .None)
		cur_j: Token_Cursor
		advance_jsx_child_into(&lj, &cur_j)
		destroy(&lj)

		la: Lexer
		testing.expect_value(t, init(&la, &sf, &bag, {}, context.allocator), .None)
		cur_a: Token_Cursor
		advance_jsx_attribute_value_into(&la, &cur_a)
		destroy(&la)

		delete(buf, context.allocator)
	}
}

@(test)
test_skip_balanced_curly_block_comment_eof_boundary :: proc(t: ^testing.T) {
	// Final Red-Team B2: exact-length heap buffers for unclosed `/* ... *` comments at
	// 16/17/18/32/33-byte SIMD boundaries must never read past buffer end under ASan.
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	cases := [?]string{
		"{/*",
		"{/***",
		"{/*0123456789abcdef*",
		"{/*0123456789abcde*",
		"{/*0123456789abcdef0*",
		"{/*0123456789abcdef0123456789abcdef*",
	}
	for raw in cases {
		buf := make([]u8, len(raw), context.allocator)
		copy(buf, raw)
		sf := _make_sf(t, string(buf))
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		_, _, ok := skip_balanced_curly_body_from(&l, 1)
		testing.expect(t, !ok, "unclosed block comment inside curly body must return ok=false")
		destroy(&l)
		delete(buf, context.allocator)
	}

	// Valid closed block comment right at 16-byte SIMD boundary must succeed.
	valid := "{/*0123456789abcdef*/x: number;}"
	vbuf := make([]u8, len(valid), context.allocator)
	copy(vbuf, valid)
	vsf := _make_sf(t, string(vbuf))
	vl: Lexer
	testing.expect_value(t, init(&vl, &vsf, &bag, {}, context.allocator), .None)
	end_off, is_empty, ok := skip_balanced_curly_body_from(&vl, 1)
	testing.expect(t, ok)
	testing.expect(t, !is_empty)
	testing.expect_value(t, end_off, u32(len(valid)))
	destroy(&vl)
	delete(vbuf, context.allocator)
}
