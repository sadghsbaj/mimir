package lexer

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "mimir:diag"
import "mimir:source"
import "mimir:span"
import "mimir:str"
import "mimir:syntax"

// --- Conformance test helpers ---

@(private = "file")
_oxc_sf :: proc(
	t: ^testing.T,
	text: string,
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Script,
		features    = {.TypeScript},
	},
) -> source.Source_File {
	sf, err := source.from_string(span.SOURCE_ID_FIRST, "conformance.ts", text, desc)
	testing.expect(t, err == nil, "source.from_string must succeed")
	return sf
}

// Lex entire stream with optional template-tail re-lexing and regex re-lexing after `=` or at start.
@(private = "file")
_lex_all :: proc(
	t: ^testing.T,
	text: string,
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Script,
		features    = {.TypeScript},
	},
	relex_templates := false,
	relex_regex_after_eq := false,
) -> (
	tokens: [dynamic]Token,
	diags_out: [dynamic]diag.Diagnostic,
	comments_out: [dynamic]Trivia_Comment,
	irreg_out: [dynamic]span.Span,
	deferred_out: [dynamic]diag.Diagnostic,
) {
	sf := _oxc_sf(t, text, desc)
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	l: Lexer
	testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
	defer destroy(&l)

	tokens.allocator = context.allocator
	diags_out.allocator = context.allocator
	comments_out.allocator = context.allocator
	irreg_out.allocator = context.allocator
	deferred_out.allocator = context.allocator

	tpl_depth := 0
	prev_kind := Token_Kind.Eof
	tok := first_token(&l)
	for {
		if relex_regex_after_eq &&
			(tok.kind == .Slash || tok.kind == .Slash_Eq) &&
			(prev_kind == .Eof || prev_kind == .Eq) {
			tok = next_regex(&l, tok.kind)
		}
		if relex_templates && tok.kind == .Template_Head {
			tpl_depth += 1
		}
		_, _ = append(&tokens, tok)
		if tok.kind == .Eof || tok.kind == .Host_Stop {
			break
		}
		prev_kind = tok.kind
		if relex_templates && tok.kind == .R_Curly && tpl_depth > 0 {
			tok = next_template_substitution_tail(&l)
			if tok.kind == .Template_Tail || tok.kind == .Undetermined {
				tpl_depth -= 1
			}
			continue
		}
		tok = next_token(&l)
	}

	for d in bag.items {
		_, _ = append(&diags_out, d)
	}
	for c in lexer_comments(&l) {
		_, _ = append(&comments_out, c)
	}
	for s in lexer_irregular_whitespaces(&l) {
		_, _ = append(&irreg_out, s)
	}
	for d in lexer_deferred_module_errors(&l) {
		_, _ = append(&deferred_out, d)
	}
	return
}

@(private = "file")
_free_lex_result :: proc(
	tokens: ^[dynamic]Token,
	diags_out: ^[dynamic]diag.Diagnostic,
	comments_out: ^[dynamic]Trivia_Comment,
	irreg_out: ^[dynamic]span.Span,
	deferred_out: ^[dynamic]diag.Diagnostic,
) {
	delete(tokens^)
	delete(diags_out^)
	delete(comments_out^)
	delete(irreg_out^)
	delete(deferred_out^)
}

@(private = "file")
_expect_single_diag :: proc(
	t: ^testing.T,
	text: string,
	want_code: diag.Diag_Code,
	check_span := false,
	want_start: u32 = 0,
	want_end: u32 = 0,
	relex_templates := false,
	relex_regex := false,
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Script,
		features    = {.TypeScript},
	},
) {
	toks, ds, cs, ir, def := _lex_all(t, text, desc, relex_templates, relex_regex)
	defer _free_lex_result(&toks, &ds, &cs, &ir, &def)

	testing.expectf(t, len(ds) == 1, "expected 1 diagnostic for %q, got %d", text, len(ds))
	if len(ds) >= 1 {
		testing.expectf(
			t,
			ds[0].code == want_code,
			"expected code %v for %q, got %v (tag=%q)",
			want_code,
			text,
			ds[0].code,
			ds[0].tag,
		)
		if check_span {
			testing.expectf(
				t,
				ds[0].span.start == want_start && ds[0].span.end == want_end,
				"expected span [%d, %d) for %q, got [%d, %d)",
				want_start,
				want_end,
				text,
				ds[0].span.start,
				ds[0].span.end,
			)
		}
	}
}

@(private = "file")
_expect_zero_diags :: proc(
	t: ^testing.T,
	text: string,
	relex_templates := false,
	relex_regex := false,
	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Script,
		features    = {.TypeScript},
	},
) {
	toks, ds, cs, ir, def := _lex_all(t, text, desc, relex_templates, relex_regex)
	defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
	testing.expectf(t, len(ds) == 0, "expected 0 diagnostics for %q, got %d", text, len(ds))
}

@(private = "file")
_has_kind :: proc(toks: []Token, k: Token_Kind) -> bool {
	for tok in toks {
		if tok.kind == k {
			return true
		}
	}
	return false
}

// ============================================================================
// 1. Unterminated literals & `*+/` block comment traps
// ============================================================================

@(test)
test_oxc_unterminated_and_block_comment_traps :: proc(t: ^testing.T) {
	// Unterminated string: opener at 4 to EOF -> [4, 8).
	_expect_single_diag(t, "x = 'abc", diag.DIAG_L_UNTERMINATED_STRING, true, 4, 8)
	_expect_single_diag(t, `x = "abc\`, diag.DIAG_L_UNTERMINATED_STRING, true, 4, 9)

	// Unterminated template literals.
	_expect_single_diag(t, "x = `abc", diag.DIAG_L_UNTERMINATED_TEMPLATE)
	_expect_single_diag(
		t,
		"x = `a${b}c",
		diag.DIAG_L_UNTERMINATED_TEMPLATE,
		relex_templates = true,
	)
	// Open substitution at EOF is a parser-level error; lexer is silent.
	_expect_zero_diags(t, "x = `a${b", relex_templates = true)

	// Unterminated block comments (including `/*/` trap where `/` is immediately after `/*`).
	_expect_single_diag(t, "x /* abc", diag.DIAG_L_UNTERMINATED_COMMENT)
	_expect_single_diag(t, "/*/", diag.DIAG_L_UNTERMINATED_COMMENT)

	// Unterminated regular expressions (including trailing backslash at EOF).
	_expect_single_diag(t, "x = /abc", diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)
	_expect_single_diag(t, `x = /a\`, diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)

	// `*+/` inside block comments must NOT prematurely close the comment.
	trap_cases := [?]struct {
		code:      string,
		non_eof:   int,
		multiline: bool,
	}{
		{"x = /* a *+/ b */ 1;", 4, false},
		{"/* *+/ */ x", 1, false},
		{"x = /**+/**/ 1;", 4, false},
		{"/*\n *+/ still comment\n*/ y", 1, true},
	}
	for tc in trap_cases {
		toks, ds, cs, ir, def := _lex_all(t, tc.code)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expectf(t, len(ds) == 0, "unexpected diag for %q", tc.code)
		testing.expectf(
			t,
			len(toks) - 1 == tc.non_eof,
			"token count mismatch for %q: got %d, want %d",
			tc.code,
			len(toks) - 1,
			tc.non_eof,
		)
		testing.expect_value(t, len(cs), 1)
		if tc.multiline && len(cs) == 1 {
			testing.expect_value(t, cs[0].kind, Comment_Kind.Multi_Line_Block)
			testing.expect(t, token_is_on_new_line(toks[0]))
		}
	}
}

// ============================================================================
// 2. Numeric syntax, separators, legacy octals & adjacency
// ============================================================================

@(test)
test_oxc_numeric_syntax_separators_octals_adjacency :: proc(t: ^testing.T) {
	// Numeric separators & empty radix errors.
	_expect_single_diag(t, "x = 1_000_", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 1__2", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 0x_1", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 0xAB_", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 0x;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 1__2n;", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 0x_1n;", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 0xn;", diag.DIAG_L_INVALID_NUMBER)

	// Legacy octal-like decimals: no separators in integer part, no BigInt suffix, exponent only after 8/9.
	_expect_single_diag(t, "x = 0_0;", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 00_0;", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 08_0;", diag.DIAG_L_INVALID_NUMERIC_SEP)
	_expect_single_diag(t, "x = 00n;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 08n;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 0008n;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 010n;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 00e1;", diag.DIAG_L_INVALID_NUMBER)
	_expect_single_diag(t, "x = 010e5;", diag.DIAG_L_INVALID_NUMBER)
	_expect_zero_diags(t, "x = 08E1;")

	// Valid numbers must never be flagged.
	valid_numbers := [?]string{
		"123", "1_000", "1_000_000", "3.14", "1e10", "1E3", "1e1_0", "1.0e-1_0",
		"0xFF", "0xDEAD_BEEF", "0o17", "0b1010", "123n", "1_000n", "0xFFn",
		".5", "5.", "0.0", "0",
		"00", "0123", "08", "09", "0008", "08.5", "09e1", "08e-1",
		"09.1_1", "09e1_1", "08.1_2e3_4",
	}
	for n in valid_numbers {
		src := fmt.tprintf("x = %s;", n)
		_expect_zero_diags(t, src)
	}

	// Legacy octal values & `010.5` -> `[8.0, 0.5]`, `010.toString()` -> `[8.0]`.
	octal_value_cases := [?]struct {
		code: string,
		want: []f64,
	}{
		{"x = 070;", {56.0}},
		{"x = 0777;", {511.0}},
		{"x = 00;", {0.0}},
		{"x = 010.5;", {8.0, 0.5}},
		{"x = 010.toString();", {8.0}},
		{"x = 08;", {8.0}},
		{"x = 0779;", {779.0}},
		{"x = 08.5;", {8.5}},
		{"x = 09e1;", {90.0}},
		{"x = 08E1;", {80.0}},
	}
	for tc in octal_value_cases {
		sf := _oxc_sf(t, tc.code)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)

		vals: [dynamic]f64
		vals.allocator = context.allocator
		tok := first_token(&l)
		for tok.kind != .Eof {
			if kind_is_number(tok.kind) && !kind_is_bigint(tok.kind) {
				raw := token_raw(&l, tok)
				v: f64
				ok: bool
				if tok.kind == .Float || tok.kind == .Pos_Exp || tok.kind == .Neg_Exp {
					v, ok = parse_float(raw, token_has_separator(tok), context.allocator)
				} else {
					v, ok = parse_int(raw, tok.kind, token_has_separator(tok))
				}
				testing.expectf(t, ok, "failed parsing %q in %q", raw, tc.code)
				_, _ = append(&vals, v)
			}
			tok = next_token(&l)
		}
		testing.expectf(t, len(bag.items) == 0, "unexpected diag for %q", tc.code)
		testing.expect_value(t, len(vals), len(tc.want))
		for w, i in tc.want {
			if i < len(vals) {
				testing.expect_value(t, vals[i], w)
			}
		}
		delete(vals)
		destroy(&l)
		diag.bag_destroy(&bag)
	}

	// Empty exponents.
	for bad_exp in ([?]string{"x = 1e;", "x = 1e+;", "x = .5e;", "x = 0e;", "x = 08e;", "x = 1en;"}) {
		_expect_single_diag(t, bad_exp, diag.DIAG_L_INVALID_NUMBER)
	}
	for good_exp in ([?]string{"1e3", "1E+5", "1e-1", "1.e3", "1e1_0", ".5e2", "0e0", "0xe", "0xEn"}) {
		src := fmt.tprintf("x = %s;", good_exp)
		_expect_zero_diags(t, src)
	}

	// Numeric adjacency diagnostics & exact spans.
	_expect_single_diag(t, "x = 1.5n;", diag.DIAG_L_INVALID_NUMBER, true, 7, 8)
	_expect_single_diag(t, "x = 1e3n;", diag.DIAG_L_INVALID_NUMBER, true, 7, 8)
	_expect_single_diag(t, "x = 0b12;", diag.DIAG_L_INVALID_NUMBER, true, 7, 8)
	_expect_single_diag(t, "x = 0b123;", diag.DIAG_L_INVALID_NUMBER, true, 7, 8)
	_expect_single_diag(t, "x = 0o18;", diag.DIAG_L_INVALID_NUMBER, true, 7, 8)
	_expect_single_diag(t, "x = 3in y;", diag.DIAG_L_INVALID_NUMBER, true, 5, 7)
	_expect_single_diag(t, "x = 123abc;", diag.DIAG_L_INVALID_NUMBER, true, 7, 10)
	_expect_single_diag(t, "x = 0xFFg;", diag.DIAG_L_INVALID_NUMBER, true, 8, 9)
	_expect_single_diag(t, "x = 1π;", diag.DIAG_L_INVALID_NUMBER, true, 5, 7)
	_expect_single_diag(t, "x = 123abcπ;", diag.DIAG_L_INVALID_NUMBER, true, 7, 12)
	_expect_single_diag(t, "x = 1.5π;", diag.DIAG_L_INVALID_NUMBER)

	// Valid adjacency controls must emit zero diagnostics.
	valid_adj := [?]string{
		"x = 0x1Fn;",
		"x = 123n;",
		"x = 1_000n;",
		"x = 0b101;",
		"x = 1..toString();",
		"x = 1.e3;",
		"x = 1.5.toString();",
		"let abc123def = 1;",
		"x = x1;",
		"x = .5;",
		"x = 5.;",
		"for (var i in x) {}",
		"x = 1 in y;",
		"x = a instanceof b;",
		"t = `${1}n`;",
		"s = '1.5n';",
		"c = /* 1.5n */ 1;",
		"r = /1.5n/;",
		"x = 1\u00A0+ 2;",
		"x = 1\u2028y = 2;",
		"x = 1\u3000+ 2;",
	}
	for src in valid_adj {
		_expect_zero_diags(t, src, relex_templates = true, relex_regex = true)
	}
}

// ============================================================================
// 3. Exact IEEE-754 single-rounding & midpoint tie-to-even + BigInt canonical
// ============================================================================

@(private = "file")
_repeat_str :: proc(s: string, count: int, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s) * count, allocator)
	for _ in 0 ..< count {
		strings.write_string(&b, s)
	}
	return strings.to_string(b)
}

@(private = "file")
_join_chars_underscore :: proc(s: string, allocator := context.allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s) * 2 - 1, allocator)
	for i in 0 ..< len(s) {
		if i > 0 {
			strings.write_byte(&b, '_')
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

@(private = "file")
_format_u128_radix :: proc(val: u128, shift: u32, mask: u128, allocator := context.allocator) -> string {
	hex := "0123456789abcdef"
	buf: [130]u8 = ---
	pos := len(buf)
	v := val
	if v == 0 {
		pos -= 1
		buf[pos] = '0'
	} else {
		for v > 0 {
			pos -= 1
			buf[pos] = hex[u8(v & mask)]
			v >>= shift
		}
	}
	return strings.clone(string(buf[pos:]), allocator)
}

@(test)
test_oxc_ieee754_rounding_and_bigint_canonical :: proc(t: ^testing.T) {
	// Single-rounding sticky-bit case: 0x10000000000000801 across all radices & separators.
	sticky_expected := f64(u128(0x10000000000000801))
	sticky_cases := [?]struct {
		raw:     string,
		kind:    Token_Kind,
		has_sep: bool,
	}{
		{"0x10000000000000801", .Hex, false},
		{"0x1_0000_0000_0000_0801", .Hex, true},
		{"0b10000000000000000000000000000000000000000000000000000100000000001", .Binary, false},
		{"0b1_00000000_00000000_00000000_00000000_00000000_00000000_00001000_00000001", .Binary, true},
		{"0o2000000000000000004001", .Octal, false},
		{"0o2_000_000_000_000_000_004_001", .Octal, true},
		{"02000000000000000004001", .Octal, false},
	}
	for tc in sticky_cases {
		v, ok := parse_int(tc.raw, tc.kind, tc.has_sep)
		testing.expect(t, ok)
		testing.expect_value(t, transmute(u64)v, transmute(u64)sticky_expected)
	}

	// Radix values above u64::MAX, tie-to-even vs sticky break, f64::MAX, +Inf.
	two_64 := 18_446_744_073_709_551_616.0
	zeros_64 := _repeat_str("0", 64)
	defer delete(zeros_64, context.allocator)
	bin_two_64 := strings.concatenate({"0b1", zeros_64}, context.allocator)
	defer delete(bin_two_64, context.allocator)

	fs_13 := _repeat_str("f", 13)
	defer delete(fs_13, context.allocator)
	zeros_242 := _repeat_str("0", 242)
	defer delete(zeros_242, context.allocator)
	hex_f64_max := strings.concatenate({"0x", fs_13, "8", zeros_242}, context.allocator)
	defer delete(hex_f64_max, context.allocator)

	zeros_300 := _repeat_str("0", 300)
	defer delete(zeros_300, context.allocator)
	hex_inf := strings.concatenate({"0x1", zeros_300}, context.allocator)
	defer delete(hex_inf, context.allocator)

	above_u64 := [?]struct {
		raw:     string,
		kind:    Token_Kind,
		has_sep: bool,
		want:    f64,
	}{
		{"0x10000000000000000", .Hex, false, two_64},
		{"0x1_0000_0000_0000_0000", .Hex, true, two_64},
		{"0o2000000000000000000000", .Octal, false, two_64},
		{"02000000000000000000000", .Octal, false, two_64},
		{bin_two_64, .Binary, false, two_64},
		// Exact midpoint rounds to even; +1 rounds up.
		{"0x20000000000001000", .Hex, false, 36_893_488_147_419_103_232.0},
		{"0x20000000000001001", .Hex, false, 36_893_488_147_419_111_424.0},
		{"0x0000000000000000000001", .Hex, false, 1.0},
		{hex_f64_max, .Hex, false, math.F64_MAX},
		{hex_inf, .Hex, false, math.inf_f64(1)},
	}
	for tc in above_u64 {
		v, ok := parse_int(tc.raw, tc.kind, tc.has_sep)
		testing.expect(t, ok)
		testing.expectf(
			t,
			transmute(u64)v == transmute(u64)tc.want,
			"parse_int(%q) bits=0x%016x, want 0x%016x",
			tc.raw,
			transmute(u64)v,
			transmute(u64)tc.want,
		)
	}

	// 1024-bit binary extreme f64::MAX vs +Inf boundary & deep sticky bit.
	z52 := _repeat_str("0", 52)
	defer delete(z52, context.allocator)
	z969 := _repeat_str("0", 969)
	defer delete(z969, context.allocator)
	ones53 := _repeat_str("1", 53)
	defer delete(ones53, context.allocator)
	ones54 := _repeat_str("1", 54)
	defer delete(ones54, context.allocator)
	z970 := _repeat_str("0", 970)
	defer delete(z970, context.allocator)
	z971 := _repeat_str("0", 971)
	defer delete(z971, context.allocator)
	ones970 := _repeat_str("1", 970)
	defer delete(ones970, context.allocator)
	z1100 := _repeat_str("0", 1100)
	defer delete(z1100, context.allocator)
	z65 := _repeat_str("0", 65)
	defer delete(z65, context.allocator)

	bin_extremes := [?]struct {
		digits: string,
		want:   f64,
	}{
		{strings.concatenate({"1", z52, "1", z969, "1"}, context.allocator), transmute(f64)u64(0x7fe0000000000001)},
		{strings.concatenate({ones53, z971}, context.allocator), math.F64_MAX},
		{strings.concatenate({ones53, "0", ones970}, context.allocator), math.F64_MAX},
		{strings.concatenate({ones54, z970}, context.allocator), math.inf_f64(1)},
		{strings.concatenate({"1", z1100}, context.allocator), math.inf_f64(1)},
		{strings.clone(z1100, context.allocator), 0.0},
		{strings.concatenate({z1100, "1"}, context.allocator), 1.0},
	}
	defer {
		for ex in bin_extremes {
			delete(ex.digits, context.allocator)
		}
	}
	for ex in bin_extremes {
		lit_plain := strings.concatenate({"0b", z65, ex.digits}, context.allocator)
		v, ok := parse_int(lit_plain, .Binary, false)
		testing.expect(t, ok)
		testing.expect_value(t, transmute(u64)v, transmute(u64)ex.want)
		delete(lit_plain, context.allocator)

		sep_digits := _join_chars_underscore(ex.digits)
		lit_sep := strings.concatenate({"0b", sep_digits}, context.allocator)
		vs, oks := parse_int(lit_sep, .Binary, true)
		testing.expect(t, oks)
		testing.expect_value(t, transmute(u64)vs, transmute(u64)ex.want)
		delete(lit_sep, context.allocator)
		delete(sep_digits, context.allocator)
	}

	// Non-decimal midpoint boundary sweep across fast/slow path boundaries (widths 54, 62, 63, 64, 65, 96, 127).
	widths := [?]u32{54, 62, 63, 64, 65, 96, 127}
	for bits in widths {
		base := u128(1) << bits
		half_ulp := u128(1) << (bits - 53)
		offsets := [?]u128{
			half_ulp - 1,
			half_ulp,
			half_ulp + 1,
			3 * half_ulp - 1,
			3 * half_ulp,
			3 * half_ulp + 1,
		}
		for off in offsets {
			val := base + off
			want := f64(val)
			radices := [?]struct {
				shift:  u32,
				mask:   u128,
				prefix: string,
				kind:   Token_Kind,
			}{
				{1, 1, "0b", .Binary},
				{3, 7, "0o", .Octal},
				{4, 15, "0x", .Hex},
				{3, 7, "0", .Octal},
			}
			for r in radices {
				digs := _format_u128_radix(val, r.shift, r.mask)
				for lead in ([?]string{"", "00000000000000000000"}) {
					lit := strings.concatenate({r.prefix, lead, digs}, context.allocator)
					got, ok := parse_int(lit, r.kind, false)
					testing.expectf(t, ok && transmute(u64)got == transmute(u64)want, "mismatch on %q", lit)
					delete(lit, context.allocator)
					if r.prefix != "0" {
						sep := _join_chars_underscore(digs)
						slit := strings.concatenate({r.prefix, lead, sep}, context.allocator)
						sgot, sok := parse_int(slit, r.kind, true)
						testing.expectf(t, sok && transmute(u64)sgot == transmute(u64)want, "mismatch on %q", slit)
						delete(slit, context.allocator)
						delete(sep, context.allocator)
					}
				}
				delete(digs, context.allocator)
			}
		}
	}

	// Decimal float exact IEEE-754 midpoints, subnormals, buffer boundaries, and >512B exponent.
	float_bit_cases := [?]struct {
		lit:  string,
		bits: u64,
	}{
		{"1.0000000000000001110223024625156540423631668090820312_5", 0x3ff0_0000_0000_0000},
		{"1.0000000000000001110223024625156540423631668090820312_6", 0x3ff0_0000_0000_0001},
		{"1.797_693_134_862_315_7e308", 0x7fef_ffff_ffff_ffff},
		{"1.797_693_134_862_315_9e308", 0x7ff0_0000_0000_0000},
		{"4.940_656_458_412_465_4e-324", 1},
		{"2.470_328_229_206_232_7e-324", 0},
		{"2.470_328_229_206_232_8e-324", 1},
	}
	for tc in float_bit_cases {
		v, ok := parse_float(tc.lit, true, context.allocator)
		testing.expectf(t, ok, "parse_float failed on %q", tc.lit)
		testing.expectf(
			t,
			transmute(u64)v == tc.bits,
			"parse_float(%q) bits=0x%016x, want 0x%016x",
			tc.lit,
			transmute(u64)v,
			tc.bits,
		)
	}

	// Stack buffer boundary lengths: 63, 64, 65, 128.
	for l_len in ([?]int{63, 64, 65, 128}) {
		zs := _repeat_str("0", l_len - 4)
		lit := strings.concatenate({"1.5_", zs}, context.allocator)
		v, ok := parse_float(lit, true, context.allocator)
		testing.expect(t, ok && v == 1.5)
		delete(lit, context.allocator)
		delete(zs, context.allocator)
	}
	_, bad_fok := parse_float("1_µ.5", true, context.allocator)
	testing.expect(t, !bad_fok)

	// Long decimal >512B exponent and 800-zero tie-to-even vs tie-broken.
	z519 := _repeat_str("0", 519)
	defer delete(z519, context.allocator)
	long_dec := strings.concatenate({"1", z519, "e-500"}, context.allocator)
	defer delete(long_dec, context.allocator)
	v_long, ok_long := parse_float(long_dec, false, context.allocator)
	testing.expect(t, ok_long)
	testing.expect_value(t, v_long, 1e19)

	sep173 := _repeat_str("_000", 173)
	defer delete(sep173, context.allocator)
	long_sep := strings.concatenate({"1", sep173, "e-500"}, context.allocator)
	defer delete(long_sep, context.allocator)
	v_long_sep, ok_long_sep := parse_float(long_sep, true, context.allocator)
	testing.expect(t, ok_long_sep)
	testing.expect_value(t, v_long_sep, 1e19)

	z800 := _repeat_str("0", 800)
	defer delete(z800, context.allocator)
	tie_kept := strings.concatenate({"1.00000000000000011102230246251565404236316680908203125", z800, "0"}, context.allocator)
	defer delete(tie_kept, context.allocator)
	tie_broken := strings.concatenate({"1.00000000000000011102230246251565404236316680908203125", z800, "1"}, context.allocator)
	defer delete(tie_broken, context.allocator)

	vk, okk := parse_float(tie_kept, false, context.allocator)
	testing.expect(t, okk)
	testing.expect_value(t, transmute(u64)vk, u64(0x3ff0_0000_0000_0000))
	vb, okb := parse_float(tie_broken, false, context.allocator)
	testing.expect(t, okb)
	testing.expect_value(t, transmute(u64)vb, u64(0x3ff0_0000_0000_0001))

	// 309-digit decimal integer boundary (below & above f64::MAX -> finite vs +Inf with ok == true).
	z292 := _repeat_str("0", 292)
	defer delete(z292, context.allocator)
	dec_max_int := strings.concatenate({"17976931348623157", z292}, context.allocator)
	defer delete(dec_max_int, context.allocator)
	dec_inf_int := strings.concatenate({"17976931348623159", z292}, context.allocator)
	defer delete(dec_inf_int, context.allocator)
	v_dmax, ok_dmax := parse_int(dec_max_int, .Decimal, false)
	testing.expect(t, ok_dmax && transmute(u64)v_dmax == transmute(u64)f64(1.7976931348623157e+308))
	v_dinf, ok_dinf := parse_int(dec_inf_int, .Decimal, false)
	testing.expect(t, ok_dinf && math.is_inf(v_dinf, 1))

	// BigInt canonical decimal conversions matching Oxc.
	bigint_cases := [?]struct {
		code: string,
		want: []string,
	}{
		{"x = 9007199254740993n;", {"9007199254740993"}},
		{"x = 1_000n;", {"1000"}},
		{"x = 0n;", {"0"}},
		{"x = 0x00ffn;", {"255"}},
		{"x = 0x10000000000000000n;", {"18446744073709551616"}},
		{"x = 0o777n;", {"511"}},
		{"x = 0O2000000000000000000000n;", {"18446744073709551616"}},
		{"x = 0b1_0000_0000n;", {"256"}},
		{"x = 0x3b9a_ca01n;", {"1000000001"}},
		{"x = 0x0_0n;", {"0"}},
		{"x = 0XFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFFn;", {"340282366920938463463374607431768211455"}},
		{"x = [1n, 'a', 0B10n];", {"1", "2"}},
	}
	for tc in bigint_cases {
		sf := _oxc_sf(t, tc.code)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)

		got: [dynamic]string
		got.allocator = context.allocator
		tok := first_token(&l)
		for tok.kind != .Eof {
			if kind_is_bigint(tok.kind) {
				canon, err := parse_bigint_canonical(token_raw(&l, tok), tok.kind, context.allocator)
				testing.expect_value(t, err, .None)
				_, _ = append(&got, canon)
			}
			tok = next_token(&l)
		}
		testing.expect_value(t, len(bag.items), 0)
		testing.expect_value(t, len(got), len(tc.want))
		for w, i in tc.want {
			if i < len(got) {
				testing.expect_value(t, got[i], w)
			}
		}
		for s in got {
			if s == "0" {
				continue
			}
			src_lo := uintptr(raw_data(tc.code))
			src_hi := src_lo + uintptr(len(tc.code))
			ptr := uintptr(raw_data(s))
			if ptr >= src_lo && ptr < src_hi {
				continue
			}
			delete(s, context.allocator)
		}
		delete(got)
		destroy(&l)
		diag.bag_destroy(&bag)
	}
}

// ============================================================================
// 4. String line terminators & invalid escapes
// ============================================================================

@(test)
test_oxc_string_line_terminators_and_escapes :: proc(t: ^testing.T) {
	// Unescaped line terminators in strings (exact Oxc span parity: opener through first LF/CR).
	_expect_single_diag(t, "x = 'a\nb", diag.DIAG_L_UNTERMINATED_STRING, true, 4, 7)
	_expect_single_diag(t, "x = 'a\r\nb", diag.DIAG_L_UNTERMINATED_STRING, true, 4, 7)
	// When a closing quote follows on the next line, the first token's diagnostic matches Oxc's exact span.
	for tc in ([?]struct {
		src:        string,
		start, end: u32,
	}{
		{"x = 'a\nb';", 4, 7},
		{"x = 'a\r\nb';", 4, 7},
		{"x = 'a\\\\\r\nb';", 4, 9},
	}) {
		toks, ds, cs, ir, def := _lex_all(t, tc.src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, len(ds) >= 1)
		if len(ds) >= 1 {
			testing.expect_value(t, ds[0].code, diag.DIAG_L_UNTERMINATED_STRING)
			testing.expect_value(t, ds[0].span, span.from_bounds(tc.start, tc.end))
		}
	}

	// Legal line continuations (LF, CR, CRLF) & ES2019 raw LS/PS in strings.
	for ok_src in ([?]string{
		"x = 'a\\\nb';",
		"x = 'a\\\rb';",
		"x = 'a\\\r\nb';",
		"x = '\u2028';",
		"x = '\u2029';",
	}) {
		_expect_zero_diags(t, ok_src)
	}

	// Invalid escapes & exact spans matching Oxc `invalid_unicode_escape_in_string`.
	bad_escapes := [?]struct {
		src:   string,
		start: u32,
		end:   u32,
	}{
		{`x = "\u{110000}";`, 5, 14},
		{`x = "\uZZZZ";`, 5, 7},
		{`x = "\u1ZZZ";`, 5, 8},
		{`x = "\xGG";`, 5, 7},
		{`x = "\x4G";`, 5, 8},
		{`x = "\u{}";`, 5, 8},
		{`x = "\u{12";`, 5, 10},
		{`x = "\u{1100000}";`, 5, 14},
		{`x = "\u{0041ZZZ}";`, 5, 12},
		{`x = "\u004";`, 5, 10},
		{`x = "\uD800\uZZZZ";`, 11, 13},
	}
	for tc in bad_escapes {
		_expect_single_diag(t, tc.src, diag.DIAG_L_INVALID_ESCAPE, true, tc.start, tc.end)
	}

	// u32 wrap-around guard: `\u{100000041}` must be rejected.
	_expect_single_diag(t, `x = "\u{100000041}";`, diag.DIAG_L_INVALID_ESCAPE)

	// Two bad escapes emit two diagnostics anchored at each backslash.
	{
		toks, ds, cs, ir, def := _lex_all(t, `x = "\xG \xG";`)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 2)
	}

	// Valid escapes (never flagged) + lone surrogate / surrogate pair decoding.
	valid_strs := [?]string{
		`"\u0041"`,
		`"\u{1F600}"`,
		`"\u{0}"`,
		`"\u{10FFFF}"`,
		`"\u{0000000041}"`,
		`"\z"`,
		`"\\n"`,
		`"\0"`,
		`"\01"`,
		`"\7"`,
		`"\8"`,
		`"\uD800"`,
		`"\uD83D\uDE00"`,
		`"😀"`,
		`"\x41"`,
	}
	for s in valid_strs {
		src := fmt.tprintf("x = %s;", s)
		_expect_zero_diags(t, src)
	}

	// Verify exact decoded values for lone surrogate and surrogate pair.
	{
		sf := _oxc_sf(t, `"\uD800" "\uD83D\uDE00" "\u{0000000041}"`)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)

		t0 := first_token(&l)
		v0 := token_string_value(&l, t0)
		testing.expect(t, str.js_str_has_lone_surrogate(v0))

		t1 := next_token(&l)
		v1 := token_string_value(&l, t1)
		testing.expect(t, !str.js_str_has_lone_surrogate(v1))
		testing.expect_value(t, string(v1), "\U0001F600")

		t2 := next_token(&l)
		testing.expect_value(t, string(token_string_value(&l, t2)), "A")
		testing.expect_value(t, len(bag.items), 0)
	}
}

// ============================================================================
// 5. Template literal 27×10 CRLF/CR -> LF normalization matrix + invalid escapes
// ============================================================================

@(test)
test_oxc_template_linebreak_matrix_and_invalid_escapes :: proc(t: ^testing.T) {
	// 27 line-break combinations (2 one-return + 7 two-return + 18 three/four-return) × 10 wrappers = 270 cases.
	escapes := [27]struct {
		src: string,
		exp: string,
	}{
		// 1 return (2)
		{"\r", "\n"},
		{"\r\n", "\n"},
		// 2 returns (7)
		{"\r\r", "\n\n"},
		{"\r\r\n", "\n\n"},
		{"\r\n\r", "\n\n"},
		{"\r\n\n", "\n\n"},
		{"\n\r", "\n\n"},
		{"\n\r\n", "\n\n"},
		{"\r\n\r\n", "\n\n"},
		// 3 returns (18)
		{"\r\r\r", "\n\n\n"},
		{"\n\r\r", "\n\n\n"},
		{"\n\n\r", "\n\n\n"},
		{"\r\n\r\r", "\n\n\n"},
		{"\r\r\n\r", "\n\n\n"},
		{"\r\r\r\n", "\n\n\n"},
		{"\r\n\r\n\r", "\n\n\n"},
		{"\r\r\n\r\n", "\n\n\n"},
		{"\r\n\r\n\r\n", "\n\n\n"},
		{"\n\r\n\r", "\n\n\n"},
		{"\n\r\n\n", "\n\n\n"},
		{"\n\n\r\n", "\n\n\n"},
		{"\r\n\n\r", "\n\n\n"},
		{"\r\n\n\n", "\n\n\n"},
		{"\r\r\n\n", "\n\n\n"},
		{"\n\r\r\n", "\n\n\n"},
		{"\r\n\r\n\n", "\n\n\n"},
		{"\n\r\n\r\n", "\n\n\n"},
	}

	run_case :: proc(t: ^testing.T, source_text, want_cooked: string, is_only_part: bool) {
		sf := _oxc_sf(t, source_text)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)

		tok := first_token(&l)
		want_kind := Token_Kind.No_Sub_Template if is_only_part else Token_Kind.Template_Head
		testing.expect_value(t, tok.kind, want_kind)
		testing.expect(t, token_is_escaped(tok))

		cooked := token_template_cooked(&l, tok)
		testing.expect(t, cooked.valid)
		testing.expect_value(t, string(cooked.value), want_cooked)

		raw, owned, err := token_template_raw(&l, tok, context.allocator)
		testing.expect_value(t, err, .None)
		testing.expect(t, owned)
		testing.expect_value(t, raw, want_cooked)
		delete(raw, context.allocator)
		testing.expect_value(t, len(bag.items), 0)
	}

	for e in escapes {
		s := e.src
		x := e.exp
		wrappers := [10]struct {
			src:  string,
			exp:  string,
			only: bool,
		}{
			{strings.concatenate({"`", s, "`"}, context.allocator), strings.clone(x, context.allocator), true},
			{strings.concatenate({"`", s, "${x}`"}, context.allocator), strings.clone(x, context.allocator), false},
			{strings.concatenate({"`", s, "abc`"}, context.allocator), strings.concatenate({x, "abc"}, context.allocator), true},
			{strings.concatenate({"`", s, "abc${x}`"}, context.allocator), strings.concatenate({x, "abc"}, context.allocator), false},
			{strings.concatenate({"`abc", s, "`"}, context.allocator), strings.concatenate({"abc", x}, context.allocator), true},
			{strings.concatenate({"`abc", s, "${x}`"}, context.allocator), strings.concatenate({"abc", x}, context.allocator), false},
			{strings.concatenate({"`abc", s, "def", s, "ghi`"}, context.allocator), strings.concatenate({"abc", x, "def", x, "ghi"}, context.allocator), true},
			{strings.concatenate({"`abc", s, "def", s, "ghi${x}`"}, context.allocator), strings.concatenate({"abc", x, "def", x, "ghi"}, context.allocator), false},
			{strings.concatenate({"`", s, "abc", s, "def", s, "`"}, context.allocator), strings.concatenate({x, "abc", x, "def", x}, context.allocator), true},
			{strings.concatenate({"`", s, "abc", s, "def", s, "${x}`"}, context.allocator), strings.concatenate({x, "abc", x, "def", x}, context.allocator), false},
		}
		for w in wrappers {
			run_case(t, w.src, w.exp, w.only)
			delete(w.src, context.allocator)
			delete(w.exp, context.allocator)
		}
	}

	// Invalid escapes in templates: 0 lexer diagnostics & cooked.valid == false (`\0` stays valid!).
	tpl_valid_cases := [?]struct {
		code:   string,
		valids: []bool,
	}{
		{"t = `\\uZZ`;", {false}},
		{"t = `\\xG`;", {false}},
		{"t = `\\u{110000}`;", {false}},
		{"t = `\\101`;", {false}},
		{"t = `\\8`;", {false}},
		{"t = `\\9`;", {false}},
		{"t = `\\01`;", {false}},
		{"t = `\\08`;", {false}},
		{"t = `\\n`;", {true}},
		{"t = `\\0`;", {true}},
		{"t = `abc`;", {true}},
		{"t = `a${b}c`;", {true, true}},
		{"t = `a${b}\\uZZ`;", {true, false}},
		{"t = tag`\\uZZ`;", {false}},
	}
	for tc in tpl_valid_cases {
		sf := _oxc_sf(t, tc.code)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)

		got_valids: [dynamic]bool
		got_valids.allocator = context.allocator
		tpl_depth := 0
		tok := first_token(&l)
		for tok.kind != .Eof {
			#partial switch tok.kind {
			case .No_Sub_Template, .Template_Head, .Template_Middle, .Template_Tail:
				c := token_template_cooked(&l, tok)
				_, _ = append(&got_valids, c.valid)
				if tok.kind == .Template_Head {
					tpl_depth += 1
				} else if tok.kind == .Template_Tail && tpl_depth > 0 {
					tpl_depth -= 1
				}
			}
			if tok.kind == .R_Curly && tpl_depth > 0 {
				tok = next_template_substitution_tail(&l)
			} else {
				tok = next_token(&l)
			}
		}
		testing.expectf(t, len(bag.items) == 0, "template %q must emit 0 lexer diags, got %d", tc.code, len(bag.items))
		testing.expect_value(t, len(got_valids), len(tc.valids))
		for wv, i in tc.valids {
			if i < len(got_valids) {
				testing.expectf(t, got_valids[i] == wv, "%q segment %d valid=%v, want %v", tc.code, i, got_valids[i], wv)
			}
		}
		delete(got_valids)
		destroy(&l)
		diag.bag_destroy(&bag)
	}
}

// ============================================================================
// 6. RegExp flags & line terminators
// ============================================================================

@(test)
test_oxc_regexp_flags_and_line_terminators :: proc(t: ^testing.T) {
	// All 8 valid flags: gimsuydv.
	{
		sf := _oxc_sf(t, "r = /x/gimsuydv;")
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)
		_ = first_token(&l) // r
		_ = next_token(&l) // =
		sl := next_token(&l)
		re := next_regex(&l, sl.kind)
		testing.expect_value(t, re.kind, Token_Kind.RegExp)
		testing.expect_value(t, l.last_regex_flags, RegExp_Flags{.G, .I, .M, .S, .U, .Y, .D, .V})
		testing.expect_value(t, len(bag.items), 0)
	}
	_expect_zero_diags(t, "r = /x/;", relex_regex = true)

	// Unknown flag `q` and duplicate flag `gg`.
	{
		toks, ds, cs, ir, def := _lex_all(t, "r = /x/q;", relex_regex_after_eq = true)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 1)
		if len(ds) == 1 {
			testing.expect_value(t, ds[0].code, diag.DIAG_R_INVALID_FLAGS)
			testing.expect_value(t, ds[0].tag, "unknown_regex_flag")
			testing.expect_value(t, ds[0].found, "q")
		}
	}
	{
		toks, ds, cs, ir, def := _lex_all(t, "r = /x/gg;", relex_regex_after_eq = true)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 1)
		if len(ds) == 1 {
			testing.expect_value(t, ds[0].code, diag.DIAG_R_INVALID_FLAGS)
			testing.expect_value(t, ds[0].tag, "duplicate_regex_flag")
			testing.expect_value(t, ds[0].found, "g")
		}
	}

	// Line terminators in RegExp (raw, escaped, inside `[...]`, LS/PS).
	_expect_single_diag(t, "x = /a\nb/;", diag.DIAG_L_UNTERMINATED_REGEX, true, 4, 7, relex_regex = true)
	_expect_single_diag(t, "x = /a\r\nb/;", diag.DIAG_L_UNTERMINATED_REGEX, true, 4, 7, relex_regex = true)
	_expect_single_diag(t, "x = /a\\\nb/;", diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)
	_expect_single_diag(t, "x = /a\\\r\nb/;", diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)
	_expect_single_diag(t, "x = /a[\n]b/;", diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)
	_expect_single_diag(t, "x = /abc\n", diag.DIAG_L_UNTERMINATED_REGEX, relex_regex = true)
	_expect_single_diag(t, "x = /a\u2028b/;", diag.DIAG_L_UNTERMINATED_REGEX, true, 4, 9, relex_regex = true)
	_expect_single_diag(t, "x = /a\u2029b/;", diag.DIAG_L_UNTERMINATED_REGEX, true, 4, 9, relex_regex = true)
	_expect_single_diag(t, "x = /a\\\u2028b/;", diag.DIAG_L_UNTERMINATED_REGEX, true, 4, 10, relex_regex = true)

	// Valid regex controls (including non-LS/PS 0xE2-led UTF-8 chars).
	for ok_re in ([?]string{
		`x = /a\nb/g;`,
		`x = /a[b-z]+/;`,
		"x = /a\u2014b/;",
		"x = /a\u2713b/u;",
		`x = /a\u2028b/;`,
		"x = a / b\nc / d;",
	}) {
		_expect_zero_diags(t, ok_re, relex_regex = true)
	}

	// Lexer itself does not cap diagnostics when Diag_Bag is configured unlimited (2000 bad regex flags).
	{
		many := _repeat_str("r = /x/q;\n", 2000)
		defer delete(many, context.allocator)
		sf := _oxc_sf(t, many)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)
		prev_kind := Token_Kind.Eof
		tok := first_token(&l)
		for tok.kind != .Eof {
			if tok.kind == .Slash && prev_kind == .Eq {
				tok = next_regex(&l, tok.kind)
			}
			prev_kind = tok.kind
			tok = next_token(&l)
		}
		testing.expect_value(t, len(bag.items), 2000)
	}
}

// ============================================================================
// 7. Identifiers, Unicode, Escapes & `#`
// ============================================================================

@(test)
test_oxc_identifiers_unicode_escapes_and_hash :: proc(t: ^testing.T) {
	// Invalid Unicode characters at code level.
	_expect_single_diag(t, "var x\u2E2F = 1;", diag.DIAG_L_UNEXPECTED_CHAR, true, 5, 8)
	_expect_single_diag(t, "var \u180Ex = 1;", diag.DIAG_L_UNEXPECTED_CHAR)
	_expect_single_diag(t, "let a = \U0001F600;", diag.DIAG_L_UNEXPECTED_CHAR)
	_expect_single_diag(t, "var \uFFFD = 1;", diag.DIAG_L_UNEXPECTED_CHAR)

	// ID_Continue-only chars cannot start identifiers or private names.
	_expect_single_diag(t, "\u203F = 10;", diag.DIAG_L_UNEXPECTED_CHAR, true, 0, 3)
	_expect_single_diag(t, "var \u200C = [];", diag.DIAG_L_UNEXPECTED_CHAR, true, 4, 7)
	_expect_single_diag(t, "var \u200D = [];", diag.DIAG_L_UNEXPECTED_CHAR, true, 4, 7)
	_expect_single_diag(t, "class C { #\u203F = 1 }", diag.DIAG_L_UNEXPECTED_CHAR)

	// Valid Unicode identifier start/continue controls.
	for ok_uni in ([?]string{
		"a\u203F = 10;",
		"a\u200Cb = 1;",
		"a\u200Db = 1;",
		"var caf\u00E9 = 1;",
		"var \u4F60\u597D = 1;",
		"let \u03C0 = 3.14;",
		"x\u00A0= 1;",
		"x = a.\u00E9;",
		"let s = '\U0001F600\u2E2F\u180E';",
		"// \u2E2F\U0001F600\nlet u = 1;",
		"/* \u180E */ let v = 1;",
	}) {
		_expect_zero_diags(t, ok_uni)
	}

	// Bare / malformed identifier escapes.
	for bad_id_esc in ([?]string{
		`x = \A`,
		`x = \`,
		`var \uZZ = 1`,
		`var \u004 = 1`,
		`var \u{} = 1`,
		`var \u{110000} = 1`,
		`var \u{FFFFFFFFFF} = 1`,
		`var \u{12 = 1`,
		`var \uD800 = 1`,
		`var \u{D800} = 1`,
		`var \u0020 = 1`,
		`var \u{30}x = 1`,
		`let a\u0020b = 1;`,
	}) {
		_expect_single_diag(t, bad_id_esc, diag.DIAG_L_INVALID_UNICODE_ESCAPE)
	}

	// Surrogate pair in identifier: 1 diagnostic spanning both escapes; high+high: 2 diagnostics.
	_expect_single_diag(t, `var \uD800\uDC00 = 1`, diag.DIAG_L_INVALID_UNICODE_ESCAPE, true, 4, 16)
	{
		toks, ds, cs, ir, def := _lex_all(t, `var \uD800\uD800 = 1`)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 2)
		if len(ds) == 2 {
			testing.expect_value(t, ds[0].code, diag.DIAG_L_INVALID_UNICODE_ESCAPE)
			testing.expect_value(t, ds[1].code, diag.DIAG_L_INVALID_UNICODE_ESCAPE)
		}
	}

	// Valid identifier escapes (mid-ident digits, astral, private names) & escaped keywords.
	for ok_id_esc in ([?]string{
		`let a\u{30}b = 1;`,
		`let \u0041 = 1;`,
		`let \u{24} = 1;`,
		`let a\u{5F}b = 1;`,
		`a\u0041\u{20BB7};`,
		`class A{ #\u0061 = 1 }`,
	}) {
		_expect_zero_diags(t, ok_id_esc)
	}

	// Escaped keywords `i\u0066`, `\u0061sync`, and `type\u0073` (demoted to escaped Ident).
	{
		sf := _oxc_sf(t, `i\u0066 \u0061sync type\u0073`)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)

		t0 := first_token(&l)
		testing.expect_value(t, t0.kind, Token_Kind.If)
		testing.expect(t, token_is_escaped(t0))
		testing.expect_value(t, token_ident_str(&l, t0), "if")

		t1 := next_token(&l)
		testing.expect_value(t, t1.kind, Token_Kind.Async)
		testing.expect(t, token_is_escaped(t1))
		testing.expect_value(t, token_ident_str(&l, t1), "async")

		t2 := next_token(&l)
		testing.expect_value(t, t2.kind, Token_Kind.Ident)
		testing.expect(t, token_is_escaped(t2))
		testing.expect_value(t, token_ident_str(&l, t2), "types")
		testing.expect_value(t, len(bag.items), 0)
	}

	// Hashbang at byte 0 vs after `\n`, plus `#;` and `#` at EOF.
	_expect_zero_diags(t, "#!/usr/bin/env node\nlet x = 1;")
	_expect_zero_diags(t, "class A { #x = 1; m() { return this.#x; } }")
	_expect_single_diag(t, "x = #;", diag.DIAG_L_UNEXPECTED_CHAR, true, 5, 6)
	_expect_single_diag(t, "x = #", diag.DIAG_L_UNEXPECTED_CHAR)
	{
		toks, ds, cs, ir, def := _lex_all(t, "\n#!/bin/sh")
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, len(ds) >= 1)
		if len(ds) >= 1 {
			testing.expect_value(t, ds[0].code, diag.DIAG_L_UNEXPECTED_CHAR)
			testing.expect_value(t, ds[0].span, span.from_bounds(2, 3))
		}
	}
}

// ============================================================================
// 8. All 87 keywords & near-misses
// ============================================================================

@(test)
test_oxc_keywords_and_near_misses :: proc(t: ^testing.T) {
	// Verify every single one of the 87 keywords lexes to its exact Token_Kind.
	all_87 := [87]struct {
		word: string,
		kind: Token_Kind,
	}{
		// 38 Reserved
		{"await", .Await}, {"break", .Break}, {"case", .Case}, {"catch", .Catch},
		{"class", .Class}, {"const", .Const}, {"continue", .Continue}, {"debugger", .Debugger},
		{"default", .Default}, {"delete", .Delete}, {"do", .Do}, {"else", .Else},
		{"enum", .Enum}, {"export", .Export}, {"extends", .Extends}, {"finally", .Finally},
		{"for", .For}, {"function", .Function}, {"if", .If}, {"import", .Import},
		{"in", .In}, {"instanceof", .Instanceof}, {"new", .New}, {"return", .Return},
		{"super", .Super}, {"switch", .Switch}, {"this", .This}, {"throw", .Throw},
		{"try", .Try}, {"typeof", .Typeof}, {"var", .Var}, {"void", .Void},
		{"while", .While}, {"with", .With}, {"yield", .Yield}, {"true", .True},
		{"false", .False}, {"null", .Null},
		// 8 Strict-mode reserved
		{"let", .Let}, {"implements", .Implements}, {"interface", .Interface},
		{"package", .Package}, {"private", .Private}, {"protected", .Protected},
		{"public", .Public}, {"static", .Static},
		// 10 JS contextual
		{"accessor", .Accessor}, {"async", .Async}, {"defer", .Defer}, {"from", .From},
		{"get", .Get}, {"meta", .Meta}, {"of", .Of}, {"set", .Set},
		{"source", .Source}, {"target", .Target},
		// 31 TS contextual
		{"abstract", .Abstract}, {"any", .Any}, {"as", .As}, {"assert", .Assert},
		{"asserts", .Asserts}, {"bigint", .Bigint}, {"boolean", .Boolean},
		{"constructor", .Constructor}, {"declare", .Declare}, {"global", .Global},
		{"infer", .Infer}, {"intrinsic", .Intrinsic}, {"is", .Is}, {"keyof", .Keyof},
		{"module", .Module}, {"namespace", .Namespace}, {"never", .Never},
		{"number", .Number}, {"object", .Object}, {"out", .Out}, {"override", .Override},
		{"readonly", .Readonly}, {"require", .Require}, {"satisfies", .Satisfies},
		{"string", .String}, {"symbol", .Symbol}, {"type", .Type}, {"undefined", .Undefined},
		{"unique", .Unique}, {"unknown", .Unknown}, {"using", .Using},
	}

	for entry in all_87 {
		sf := _oxc_sf(t, entry.word, source.descriptor_ts(.Module))
		l: Lexer
		testing.expect_value(t, init(&l, &sf, nil, {}, context.allocator), .None)
		tok := first_token(&l)
		testing.expectf(
			t,
			tok.kind == entry.kind,
			"keyword %q: got %v, want %v",
			entry.word,
			tok.kind,
			entry.kind,
		)
		testing.expect(t, kind_is_any_keyword(tok.kind))
		destroy(&l)
	}

	// Narrow-key collision pairs from Oxc `ts_keywords.rs`.
	collision_pairs := [?]struct {
		word: string,
		kind: Token_Kind,
	}{
		{"static", .Static}, {"string", .String},
		{"declare", .Declare}, {"default", .Default},
		{"interface", .Interface}, {"intrinsic", .Intrinsic},
		{"true", .True}, {"type", .Type},
		{"if", .If}, {"of", .Of},
	}
	for cp in collision_pairs {
		testing.expect_value(t, match_keyword(transmute([]u8)cp.word), cp.kind)
	}

	// Oxc near-misses must remain `.Ident`.
	near_misses := [?]string{
		"types", "strin", "stringg", "interfac", "interfacee", "intrinsics",
		"implementss", "undefine", "undefinedd", "usin", "usingg", "keyo",
		"arguments", "prototype", "Number", "String",
	}
	for w in near_misses {
		sf := _oxc_sf(t, w, source.descriptor_ts(.Module))
		l: Lexer
		testing.expect_value(t, init(&l, &sf, nil, {}, context.allocator), .None)
		testing.expect_value(t, first_token(&l).kind, Token_Kind.Ident)
		destroy(&l)
	}

	// TS statement shapes.
	{
		toks, ds, cs, ir, def := _lex_all(t, "type X = string;", source.descriptor_ts(.Module))
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, toks[0].kind, Token_Kind.Type)
		testing.expect_value(t, toks[1].kind, Token_Kind.Ident)
		testing.expect_value(t, toks[2].kind, Token_Kind.Eq)
		testing.expect_value(t, toks[3].kind, Token_Kind.String)
		testing.expect_value(t, toks[4].kind, Token_Kind.Semicolon)
	}
	{
		toks, ds, cs, ir, def := _lex_all(t, "interface I { readonly x: number }", source.descriptor_ts(.Module))
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, toks[0].kind, Token_Kind.Interface)
		testing.expect_value(t, toks[3].kind, Token_Kind.Readonly)
		testing.expect_value(t, toks[6].kind, Token_Kind.Number)
	}
	{
		toks, ds, cs, ir, def := _lex_all(t, "declare module 'x';", source.descriptor_ts(.Module))
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, toks[0].kind, Token_Kind.Declare)
		testing.expect_value(t, toks[1].kind, Token_Kind.Module)
		testing.expect_value(t, toks[2].kind, Token_Kind.Str)
	}

	// Number-adjacent keywords must emit invalid-number-end with exact keyword span.
	_expect_single_diag(t, "3in x", diag.DIAG_L_INVALID_NUMBER, true, 1, 3)
	_expect_single_diag(t, "3is x", diag.DIAG_L_INVALID_NUMBER, true, 1, 3)
	_expect_single_diag(t, "3instanceof x", diag.DIAG_L_INVALID_NUMBER, true, 1, 11)
	_expect_single_diag(t, "3instanceofabcdefghijklmnopqrstuvwxyz x", diag.DIAG_L_INVALID_NUMBER, true, 1, 37)

	// Spaced controls lex cleanly to Decimal + Keyword + Ident.
	for sp_case in ([?]struct {
		code: string,
		kw:   Token_Kind,
	}{
		{"3 in x", .In},
		{"3 is x", .Is},
		{"3 instanceof x", .Instanceof},
	}) {
		toks, ds, cs, ir, def := _lex_all(t, sp_case.code)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, toks[0].kind, Token_Kind.Decimal)
		testing.expect_value(t, toks[1].kind, sp_case.kw)
		testing.expect_value(t, toks[2].kind, Token_Kind.Ident)
	}
}

// ============================================================================
// 9. Module vs Script goal & Annex B HTML comments
// ============================================================================

@(test)
test_oxc_module_goal_and_html_comments :: proc(t: ^testing.T) {
	script_desc := source.descriptor_js(.Script)
	module_desc := source.descriptor_js(.Module)
	unamb_desc := source.descriptor_js(.Unambiguous)

	// Script: `<!--` anywhere is a comment, 0 diags, 0 deferred.
	{
		toks, ds, cs, ir, def := _lex_all(t, "x <!-- y\nz;", script_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, !_has_kind(toks[:], .L_Angle) && !_has_kind(toks[:], .Bang))
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(def), 0)
		testing.expect_value(t, len(cs), 1)
		testing.expect_value(t, cs[0].kind, Comment_Kind.Html_Open)
	}

	// Unambiguous: `<!--` mid-line is a comment + 1 deferred module error.
	{
		toks, ds, cs, ir, def := _lex_all(t, "x <!-- y\nz;", unamb_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, !_has_kind(toks[:], .L_Angle))
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(def), 1)
	}

	// Module: `<!--` mid-expression is `<`, `!`, `--`, `y`, `;` with 0 diags.
	{
		toks, ds, cs, ir, def := _lex_all(t, "x <!-- y;", module_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, _has_kind(toks[:], .L_Angle))
		testing.expect(t, _has_kind(toks[:], .Bang))
		testing.expect(t, _has_kind(toks[:], .Minus2))
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 0)
	}

	// Module: `<!--` at start of file or start of line is diagnosed (`html_comment_in_module`).
	for src in ([?]string{"<!-- c\nx;", "x;\n<!-- c\ny;"}) {
		toks, ds, cs, ir, def := _lex_all(t, src, module_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, !_has_kind(toks[:], .L_Angle))
		testing.expect_value(t, len(ds), 1)
		if len(ds) == 1 {
			testing.expect_value(t, ds[0].tag, "html_comment_in_module")
		}
		_expect_zero_diags(t, src, desc = script_desc)
	}

	// HTML comment content spans (`<!--a\n-->\n<!--`).
	{
		src := "<!--a\n-->\n<!--"
		toks, ds, cs, ir, def := _lex_all(t, src, script_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 3)
		expected := [3]struct {
			sp:      span.Span,
			content: string,
		}{
			{span.from_bounds(0, 5), "a"},
			{span.from_bounds(6, 9), ""},
			{span.from_bounds(10, 14), ""},
		}
		for w, i in expected {
			testing.expect(t, comment_is_line(cs[i]))
			testing.expect_value(t, cs[i].span, w.sp)
			cspan := comment_content_span(cs[i])
			testing.expect_value(t, src[cspan.start:cspan.end], w.content)
		}
	}

	// `-->` at SOL: Script = comment, Unambiguous = comment + deferred, Module = `--` + `>`.
	{
		src := "a;\n--> b;"
		ts, ds, cs, ir, def := _lex_all(t, src, script_desc)
		defer _free_lex_result(&ts, &ds, &cs, &ir, &def)
		testing.expect(t, !_has_kind(ts[:], .Minus2))
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(def), 0)
		testing.expect_value(t, len(cs), 1)
		testing.expect_value(t, cs[0].kind, Comment_Kind.Html_Close)

		tu, du, cu, iru, defu := _lex_all(t, src, unamb_desc)
		defer _free_lex_result(&tu, &du, &cu, &iru, &defu)
		testing.expect(t, !_has_kind(tu[:], .Minus2))
		testing.expect_value(t, len(du), 0)
		testing.expect_value(t, len(defu), 1)

		tm, dm, cm, irm, defm := _lex_all(t, src, module_desc)
		defer _free_lex_result(&tm, &dm, &cm, &irm, &defm)
		testing.expect(t, _has_kind(tm[:], .Minus2) && _has_kind(tm[:], .R_Angle))
		testing.expect_value(t, len(dm), 0)
		testing.expect_value(t, len(cm), 0)
	}

	// Mid-line `a --> b;` is ALWAYS `--` + `>` in Script, Module, and Unambiguous.
	for desc in ([?]source.Source_Descriptor{script_desc, module_desc, unamb_desc}) {
		toks, ds, cs, ir, def := _lex_all(t, "a --> b;", desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect(t, _has_kind(toks[:], .Minus2) && _has_kind(toks[:], .R_Angle))
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(def), 0)
		testing.expect_value(t, len(cs), 0)
	}

	// `\u2028-->` and `\u2029-->` in Script: leading comment preceded by newline, attached to `bar`.
	for lt in ([?]string{"\u2028", "\u2029"}) {
		src := strings.concatenate({"foo();", lt, "--> comment\nbar();"}, context.allocator)
		defer delete(src, context.allocator)
		toks, ds, cs, ir, def := _lex_all(t, src, script_desc)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expect_value(t, cs[0].kind, Comment_Kind.Html_Close)
			testing.expect_value(t, cs[0].position, Comment_Position.Leading)
			testing.expect(t, .Preceded_By_Newline in cs[0].flags)
			bar_start := u32(strings.index(src, "bar"))
			testing.expect_value(t, cs[0].attached_to, bar_start)
		}
	}
}

// ============================================================================
// 10. Irregular whitespace tracking
// ============================================================================

@(test)
test_oxc_irregular_whitespace :: proc(t: ^testing.T) {
	// Positive cases between tokens (exact byte spans).
	positive_cases := [?]struct {
		src:  string,
		want: []span.Span,
	}{
		{"a\v=\fb;", {span.from_bounds(1, 2), span.from_bounds(3, 4)}},
		{"a \v\t= b;", {span.from_bounds(2, 3)}},
		{"a\u00A0= b;", {span.from_bounds(1, 3)}},
		{"\uFEFFa;", {span.from_bounds(0, 3)}},
		{"a;\u2028b;\u2029", {span.from_bounds(2, 5), span.from_bounds(7, 10)}},
		{"a\u3000\u205F= b;", {span.from_bounds(1, 4), span.from_bounds(4, 7)}},
		{"`${\u00A0a}`;", {span.from_bounds(3, 5)}},
		{"// c\u2028a;", {span.from_bounds(4, 7)}},
		{"a /* c */\u00A0= b;", {span.from_bounds(9, 11)}},
	}
	for tc in positive_cases {
		toks, ds, cs, ir, def := _lex_all(t, tc.src, relex_templates = true)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expectf(t, len(ds) == 0, "unexpected diag for %q", tc.src)
		testing.expectf(
			t,
			len(ir) == len(tc.want),
			"irregular ws count for %q: got %d, want %d",
			tc.src,
			len(ir),
			len(tc.want),
		)
		for w, i in tc.want {
			if i < len(ir) {
				testing.expectf(t, ir[i] == w, "irregular ws[%d] for %q: got %v, want %v", i, tc.src, ir[i], w)
			}
		}
	}

	// Negative cases: irregular whitespace inside strings, templates, regex, comments, hashbang must NOT be recorded.
	negative_cases := [?]string{
		"'\v\u00A0';",
		"`\f\u3000`;",
		"`${a}\u00A0`;",
		"/\u00A0\v/;",
		"// \u00A0\f\n",
		"/* \u2028\v */",
		"#!/usr/bin/env\u00A0node\na;",
	}
	for src in negative_cases {
		toks, ds, cs, ir, def := _lex_all(t, src, relex_templates = true, relex_regex_after_eq = true)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expectf(t, len(ds) == 0, "unexpected diag for %q", src)
		testing.expectf(t, len(ir) == 0, "expected 0 irregular ws inside %q, got %d", src, len(ir))
	}
}

// ============================================================================
// 11. Comments: newline flags, block kinds, all 53 annotations & attachment
// ============================================================================

@(test)
test_oxc_comments_newlines_annotations_and_attachment :: proc(t: ^testing.T) {
	// 11a. Comment newline flags (Oxc `comment_newlines.rs`, 9 cases).
	nl_cases := [?]struct {
		src:      string,
		preceded: bool,
		followed: bool,
	}{
		{"x;\u2029/* a */ y;", true, false},
		{"x;\n\u00A0/* a */ y;", true, false},
		{"x;\n\uFEFF/* a */ y;", true, false},
		{"x; /* a */\u2028y;", false, true},
		{"x; /* a */\u00A0\ny;", false, true},
		{"\uFEFF/* a */ y;", true, false},
		{"x;\n/* a */ y;", true, false},
		{"x; /* a */\ny;", false, true},
		{"x; /* a */ y;", false, false},
	}
	for tc in nl_cases {
		toks, ds, cs, ir, def := _lex_all(t, tc.src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expectf(
				t,
				(.Preceded_By_Newline in cs[0].flags) == tc.preceded,
				"%q preceded_by_newline got %v, want %v",
				tc.src,
				.Preceded_By_Newline in cs[0].flags,
				tc.preceded,
			)
			testing.expectf(
				t,
				(.Followed_By_Newline in cs[0].flags) == tc.followed,
				"%q followed_by_newline got %v, want %v",
				tc.src,
				.Followed_By_Newline in cs[0].flags,
				tc.followed,
			)
		}
	}

	// 11b. Block comment line terminators: Single_Line_Block vs Multi_Line_Block (9 × 3 = 27 cases).
	block_lt_cases := [?]struct {
		sep:  string,
		kind: Comment_Kind,
	}{
		{"\u2028", .Multi_Line_Block},
		{"\u2029", .Multi_Line_Block},
		{"\n", .Multi_Line_Block},
		{"\r", .Multi_Line_Block},
		{"\r\n", .Multi_Line_Block},
		{"", .Single_Line_Block},
		{"\u2027", .Single_Line_Block},
		{"\u202A", .Single_Line_Block},
		{"\u00A0", .Single_Line_Block},
	}
	for tc in block_lt_cases {
		for prefix in ([?]string{"", "let a;", "let a;\n"}) {
			src := strings.concatenate({prefix, "/* first", tc.sep, "second */ let b;"}, context.allocator)
			toks, ds, cs, ir, def := _lex_all(t, src)
			testing.expect_value(t, len(ds), 0)
			testing.expect_value(t, len(cs), 1)
			if len(cs) == 1 {
				testing.expectf(t, cs[0].kind == tc.kind, "%q got %v, want %v", src, cs[0].kind, tc.kind)
			}
			_free_lex_result(&toks, &ds, &cs, &ir, &def)
			delete(src, context.allocator)
		}
	}

	// 11c. All 53 `Comment_Annotation` classification cases from Oxc `trivia_builder.rs`.
	ann_cases := [53]struct {
		src: string,
		ann: Comment_Annotation,
	}{
		{"/*! legal */", .Legal},
		{"/* @preserve */", .Legal},
		{"/* @license */", .Legal},
		{"/* foo @preserve */", .Legal},
		{"/* foo @license */", .Legal},
		{"/* foo @preserve*/", .Legal},
		{"/* foo @license*/", .Legal},
		{"/* foo @licensed*/", .Legal},
		{"/* foo @License*/", .None},
		{"/* foo @licens*/", .None},
		{"/* foo @preserv*/", .None},
		{"/* @foo @preserve */", .Legal},
		{"/* @foo @license */", .Legal},
		{"/** foo @preserve */", .Jsdoc_Legal},
		{"/** foo @license */", .Jsdoc_Legal},
		{"/** foo @license*/", .Jsdoc_Legal},
		{"// foo @license", .Legal},
		{"/** jsdoc */", .Jsdoc},
		{"/**/", .None},
		{"/***/", .None},
		{"/*@*/", .None},
		{"/*@xreserve*/", .None},
		{"/*@preserve*/", .Legal},
		{"/*@voidzeroignoreme*/", .None},
		{"/****/", .None},
		{"/* @vite-ignore */", .Vite},
		{"/* @vite-xxx */", .Vite},
		{"/* webpackChunkName: 'my-chunk-name' */", .Webpack},
		{"/* webpack */", .None},
		{"/* @__PURE__ */", .Pure_Not_Applied},
		{"/* @__NO_SIDE_EFFECTS__ */", .No_Side_Effects_Not_Applied},
		{"/* #__PURE__ */", .Pure_Not_Applied},
		{"/* #__NO_SIDE_EFFECTS__ */", .No_Side_Effects_Not_Applied},
		{"/* @__KEY__ */", .Property_Key},
		{"/* #__KEY__ */", .Property_Key},
		{"/*\u00A0@__KEY__\u00A0*/", .Property_Key},
		{"//@__KEY__", .Property_Key},
		{"// #__KEY__", .Property_Key},
		{"/**\n * @__KEY__\n */", .Jsdoc},
		{"/* __KEY__ */", .None},
		{"/* @ __KEY__ */", .None},
		{"/* @__key__ */", .None},
		{"/* @__KEY___ */", .None},
		{"/* @__KEY__ extra */", .None},
		{"/* turbopackOptional: true */", .Turbopack},
		{"/* v8 ignore next */", .Coverage_Ignore},
		{"/* v8 ignore filename */", .Coverage_Ignore},
		{"/* c8 ignore file */", .Coverage_Ignore},
		{"/* v8 ignore file */", .Coverage_Ignore_File},
		{"// v8 ignore file", .Coverage_Ignore_File},
		{"/* v8 ignore file -- @preserve */", .Coverage_Ignore_File},
		{"/* istanbul ignore file */", .Coverage_Ignore_File},
		{"// istanbul ignore file -- generated", .Coverage_Ignore_File},
	}
	for tc in ann_cases {
		toks, ds, cs, ir, def := _lex_all(t, tc.src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expectf(
				t,
				cs[0].annotation == tc.ann,
				"annotation for %q: got %v, want %v",
				tc.src,
				cs[0].annotation,
				tc.ann,
			)
		}
	}

	// 11d. Leading/Trailing attachment rules: full `comment_attachments` + EOF.
	{
		src := "\n        /* Leading 1 */\n        // Leading 2\n        /* Leading 3 */ token /* Trailing 1 */ // Trailing 2\n        // Leading of EOF token\n        "
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 6)
		expected := [6]struct {
			sp:    span.Span,
			kind:  Comment_Kind,
			pos:   Comment_Position,
			att:   u32,
			flags: syntax.Comment_Flags,
		}{
			{span.from_bounds(9, 24), .Single_Line_Block, .Leading, 70, {.Preceded_By_Newline, .Followed_By_Newline}},
			{span.from_bounds(33, 45), .Line, .Leading, 70, {.Preceded_By_Newline, .Followed_By_Newline}},
			{span.from_bounds(54, 69), .Single_Line_Block, .Leading, 70, {.Preceded_By_Newline}},
			{span.from_bounds(76, 92), .Single_Line_Block, .Trailing, 75, {}},
			{span.from_bounds(93, 106), .Line, .Trailing, 75, {.Followed_By_Newline}},
			{span.from_bounds(115, 138), .Line, .Leading, 147, {.Preceded_By_Newline, .Followed_By_Newline}},
		}
		for w, i in expected {
			testing.expect_value(t, cs[i].span, w.sp)
			testing.expect_value(t, cs[i].kind, w.kind)
			testing.expect_value(t, cs[i].position, w.pos)
			testing.expect_value(t, cs[i].attached_to, w.att)
			testing.expect_value(t, cs[i].flags, w.flags)
		}
	}

	// 11e. Hashbang + Leading/Trailing (`comment_attachments2`).
	{
		src := "#!/usr/bin/env node\n/* Leading 1 */\ntoken /* Trailing 1 */\n        "
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 2)
		testing.expect_value(t, cs[0].span, span.from_bounds(20, 35))
		testing.expect_value(t, cs[0].position, Comment_Position.Leading)
		testing.expect_value(t, cs[0].attached_to, u32(36))
		testing.expect_value(t, cs[0].flags, syntax.Comment_Flags{.Preceded_By_Newline, .Followed_By_Newline})
		testing.expect_value(t, cs[1].span, span.from_bounds(42, 58))
		testing.expect_value(t, cs[1].position, Comment_Position.Trailing)
		testing.expect_value(t, cs[1].attached_to, u32(41))
		testing.expect_value(t, cs[1].flags, syntax.Comment_Flags{.Followed_By_Newline})
	}

	// 11f. Comments after `=`, `(`, `:` stay `Leading`.
	{
		src := "const v1 = // Leading comment 1\nfoo();"
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(cs), 1)
		testing.expect_value(t, cs[0].position, Comment_Position.Leading)
		testing.expect_value(t, cs[0].attached_to, u32(strings.index(src, "foo")))
	}
	{
		src := "call(// Leading comment 1\narguments)"
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(cs), 1)
		testing.expect_value(t, cs[0].position, Comment_Position.Leading)
		testing.expect_value(t, cs[0].attached_to, u32(strings.index(src, "arguments")))
	}
	{
		src := "v = cond ? a : // Leading comment\nb;"
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(cs), 1)
		testing.expect_value(t, cs[0].span, span.from_bounds(15, 33))
		testing.expect_value(t, cs[0].position, Comment_Position.Leading)
		testing.expect_value(t, cs[0].attached_to, u32(34))
	}

	// 11g. Legal / Pure / NoSideEffects / PropertyKey comments stay `Leading` even right after code.
	stay_leading := [?]struct {
		src:    string,
		anchor: string,
		ann:    Comment_Annotation,
	}{
		{"foo();/**\n * @license MIT\n **/\nfunction bar() {}", "function", .Jsdoc_Legal},
		{"foo();//! @license MIT\nfunction bar() {}", "function", .Legal},
		{"function foo() {}/* #__NO_SIDE_EFFECTS__ */\nfunction bar() {}", "function bar", .No_Side_Effects_Not_Applied},
		{"foo();// @__NO_SIDE_EFFECTS__\nfunction bar() {}", "function", .No_Side_Effects_Not_Applied},
		{"foo();/* @__PURE__ */new Bar()", "new", .Pure_Not_Applied},
		{`work();/* #__KEY__ */` + "\n" + `"_field";`, `"_field"`, .Property_Key},
		{"work();// @__KEY__\n`_field`;", "`_field`", .Property_Key},
	}
	for tc in stay_leading {
		toks, ds, cs, ir, def := _lex_all(t, tc.src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(ds), 0)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expect_value(t, cs[0].position, Comment_Position.Leading)
			testing.expect_value(t, cs[0].attached_to, u32(strings.index(tc.src, tc.anchor)))
			testing.expect_value(t, cs[0].annotation, tc.ann)
		}
	}

	// 11h. Binary operand & unary boundary comment attachment.
	{
		src := "/* a leading */ a /* a trailing */ + /* b leading */ b /* b trailing */"
		toks, ds, cs, ir, def := _lex_all(t, src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(cs), 4)
		want := [4]struct {
			pos: Comment_Position,
			att: u32,
		}{
			{.Leading, 16},
			{.Trailing, 17},
			{.Leading, 53},
			{.Trailing, 54},
		}
		for w, i in want {
			testing.expect_value(t, cs[i].position, w.pos)
			testing.expect_value(t, cs[i].attached_to, w.att)
		}
	}

	infix_cases := [?]struct {
		src: string,
		pos: Comment_Position,
		att: u32,
	}{
		{"a /* trailing */\n+ b", .Trailing, 1},
		{"a\n/* leading */ +b", .Leading, 16},
		{"void /* leading */ +value", .Leading, 19},
		{"a /* webpackFoo: 1 */ + b", .Trailing, 1},
		{"foo(); /* trailing */", .Trailing, 6},
	}
	for tc in infix_cases {
		toks, ds, cs, ir, def := _lex_all(t, tc.src)
		defer _free_lex_result(&toks, &ds, &cs, &ir, &def)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expect_value(t, cs[0].position, tc.pos)
			testing.expect_value(t, cs[0].attached_to, tc.att)
		}
	}

	// `x = a < b < c >> /*x*/ + d;` with `re_lex_right_angle` on `>>`: `/*x*/` attaches Leading to `+` (offset 23).
	{
		src := "x = a < b < c >> /*x*/ + d;"
		sf := _oxc_sf(t, src)
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		l: Lexer
		testing.expect_value(t, init(&l, &sf, &bag, {}, context.allocator), .None)
		defer destroy(&l)

		tok := first_token(&l)
		for tok.kind != .Eof {
			if tok.kind == .R_Angle {
				tok = re_lex_right_angle(&l)
				testing.expect_value(t, tok.kind, Token_Kind.Shift_Right)
			}
			tok = next_token(&l)
		}
		cs := lexer_comments(&l)
		testing.expect_value(t, len(cs), 1)
		if len(cs) == 1 {
			testing.expect_value(t, cs[0].position, Comment_Position.Leading)
			testing.expect_value(t, cs[0].attached_to, u32(23))
		}
	}
}
