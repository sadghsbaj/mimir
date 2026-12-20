package css_lexer

import "base:runtime"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_syntax "mimir_css:syntax"

@(test)
test_css_syntax_l3_tokens_and_flags :: proc(t: ^testing.T) {
	src := "a, .cls#id #123 @media ::before || ~= |= ^= $= *= <= >= <!-- --> / % ! & ~ | ^ $ ? @ = + - . * : ; () [] {}"
	l: Lexer
	init_string(&l, src)
	defer destroy(&l)

	Expected :: struct {
		kind:  css_syntax.Token_Kind,
		raw:   string,
		flags: css_syntax.Token_Flags,
	}

	expected := []Expected{
		{.Ident, "a", {}},
		{.Comma, ",", {}},
		{.Dot, ".", {.Preceding_Whitespace}},
		{.Ident, "cls", {}},
		{.Hash, "#id", {.Hash_Id_Type}},
		{.Hash, "#123", {.Preceding_Whitespace}},
		{.At_Keyword, "@media", {.Preceding_Whitespace}},
		{.Colon2, "::", {.Preceding_Whitespace}},
		{.Ident, "before", {}},
		{.Pipe2, "||", {.Preceding_Whitespace}},
		{.Tilde_Eq, "~=", {.Preceding_Whitespace}},
		{.Pipe_Eq, "|=", {.Preceding_Whitespace}},
		{.Caret_Eq, "^=", {.Preceding_Whitespace}},
		{.Dollar_Eq, "$=", {.Preceding_Whitespace}},
		{.Star_Eq, "*=", {.Preceding_Whitespace}},
		{.Lt_Eq, "<=", {.Preceding_Whitespace}},
		{.Gt_Eq, ">=", {.Preceding_Whitespace}},
		{.Cdo, "<!--", {.Preceding_Whitespace}},
		{.Cdc, "-->", {.Preceding_Whitespace}},
		{.Slash, "/", {.Preceding_Whitespace}},
		{.Percent, "%", {.Preceding_Whitespace}},
		{.Bang, "!", {.Preceding_Whitespace}},
		{.Amp, "&", {.Preceding_Whitespace}},
		{.Tilde, "~", {.Preceding_Whitespace}},
		{.Pipe, "|", {.Preceding_Whitespace}},
		{.Caret, "^", {.Preceding_Whitespace}},
		{.Dollar, "$", {.Preceding_Whitespace}},
		{.Question, "?", {.Preceding_Whitespace}},
		{.At, "@", {.Preceding_Whitespace}},
		{.Eq, "=", {.Preceding_Whitespace}},
		{.Plus, "+", {.Preceding_Whitespace}},
		{.Minus, "-", {.Preceding_Whitespace}},
		{.Dot, ".", {.Preceding_Whitespace}},
		{.Star, "*", {.Preceding_Whitespace}},
		{.Colon, ":", {.Preceding_Whitespace}},
		{.Semicolon, ";", {.Preceding_Whitespace}},
		{.L_Paren, "(", {.Preceding_Whitespace}},
		{.R_Paren, ")", {}},
		{.L_Brack, "[", {.Preceding_Whitespace}},
		{.R_Brack, "]", {}},
		{.L_Curly, "{", {.Preceding_Whitespace}},
		{.R_Curly, "}", {}},
		{.Eof, "", {}},
	}

	for exp in expected {
		tok := next_token(&l)
		testing.expect_value(t, tok.kind, exp.kind)
		testing.expect_value(t, token_raw(&l, tok), exp.raw)
		testing.expect_value(t, tok.flags, exp.flags)
	}
}

@(test)
test_delim_hash_non_ascii_and_bom :: proc(t: ^testing.T) {
	// UTF-8 BOM at byte 0 must be skipped without setting .Preceding_Whitespace.
	src := "\xEF\xBB\xBF# ` café ×"
	l: Lexer
	init_string(&l, src)
	defer destroy(&l)

	t0 := next_token(&l)
	testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Delim)
	testing.expect_value(t, t0.start, u32(3))
	testing.expect_value(t, t0.end, u32(4))
	testing.expect(t, css_syntax.token_is_delim(t0, '#'), "expected '#' delim")
	testing.expect(t, !css_syntax.token_has_preceding_whitespace(t0), "BOM must not set preceding whitespace")

	t1 := next_token(&l)
	testing.expect_value(t, t1.kind, css_syntax.Token_Kind.Delim)
	testing.expect(t, css_syntax.token_is_delim(t1, '`'), "expected '`' delim")

	t2 := next_token(&l)
	testing.expect_value(t, t2.kind, css_syntax.Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t2), "café")
	testing.expect(t, css_syntax.token_has_non_ascii(t2), "expected .Has_Non_Ascii on café")

	// U+00D7 (×) and BMP emoji (☂, ✨) are valid CSS Syntax L3 CR non-ASCII ident code points (r >= 0x80).
	t3 := next_token(&l)
	testing.expect_value(t, t3.kind, css_syntax.Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t3), "×")
	testing.expect(t, css_syntax.token_has_non_ascii(t3), "expected .Has_Non_Ascii on ×")

	// BMP emoji in custom properties (`--☂-color`, `--✨-color`).
	l_emoji: Lexer
	init_string(&l_emoji, "--☂-color --✨-color --🥔-color")
	defer destroy(&l_emoji)
	e0 := next_token(&l_emoji)
	testing.expect_value(t, e0.kind, css_syntax.Token_Kind.Dashed_Ident)
	testing.expect_value(t, token_raw(&l_emoji, e0), "--☂-color")
	testing.expect(t, css_syntax.token_has_non_ascii(e0))
	e1 := next_token(&l_emoji)
	testing.expect_value(t, e1.kind, css_syntax.Token_Kind.Dashed_Ident)
	testing.expect_value(t, token_raw(&l_emoji, e1), "--✨-color")
	e2 := next_token(&l_emoji)
	testing.expect_value(t, e2.kind, css_syntax.Token_Kind.Dashed_Ident)
	testing.expect_value(t, token_raw(&l_emoji, e2), "--🥔-color")
}

@(test)
test_numbers_percentages_dimensions_and_parse :: proc(t: ^testing.T) {
	src := "42 +12 -7 3.14 .5 -.25 +.75 1e3 2.5E-2 100% 100dvh 30cqi 10em -2.5rem 1\\70 x"
	l: Lexer
	init_string(&l, src)
	defer destroy(&l)

	// 42
	tok := next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, !css_syntax.token_is_float(tok), "42 is int")
	testing.expect(t, !css_syntax.token_has_sign(tok), "42 has no sign")
	v, ok := parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == 42.0, "parse 42")

	// +12
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, !css_syntax.token_is_float(tok), "+12 is int")
	testing.expect(t, css_syntax.token_has_sign(tok), "+12 has sign")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == 12.0, "parse +12")

	// -7
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, !css_syntax.token_is_float(tok), "-7 is int")
	testing.expect(t, css_syntax.token_has_sign(tok), "-7 has sign")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == -7.0, "parse -7")

	// 3.14
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok), "3.14 is float")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && math.abs(v - 3.14) < 1e-12, "parse 3.14")

	// .5
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok), ".5 is float")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == 0.5, "parse .5")

	// -.25
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok) && css_syntax.token_has_sign(tok), "-.25 flags")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == -0.25, "parse -.25")

	// +.75
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok) && css_syntax.token_has_sign(tok), "+.75 flags")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == 0.75, "parse +.75")

	// 1e3
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok), "1e3 is float")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && v == 1000.0, "parse 1e3")

	// 2.5E-2
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Number)
	testing.expect(t, css_syntax.token_is_float(tok), "2.5E-2 is float")
	v, ok = parse_css_number(token_raw(&l, tok))
	testing.expect(t, ok && math.abs(v - 0.025) < 1e-12, "parse 2.5E-2")

	// 100%
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Percentage)
	testing.expect_value(t, numeric_value_slice(src, tok), "100")

	// 100dvh
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, tok), "dvh")
	testing.expect_value(t, numeric_value_slice(src, tok), "100")
	testing.expect_value(t, css_syntax.lookup_unit(dimension_unit_slice(src, tok)), css_syntax.Unit_Kind.Dvh)

	// 30cqi
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, tok), "cqi")
	testing.expect_value(t, css_syntax.lookup_unit(dimension_unit_slice(src, tok)), css_syntax.Unit_Kind.Cqi)

	// 10em (must NOT treat 'e' as exponent!)
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, tok), "em")
	testing.expect(t, !css_syntax.token_is_float(tok), "10em is integer dimension")

	// -2.5rem
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, tok), "rem")
	testing.expect_value(t, numeric_value_slice(src, tok), "-2.5")
	testing.expect(t, css_syntax.token_is_float(tok) && css_syntax.token_has_sign(tok), "-2.5rem flags")

	// 1\70 x (escaped unit)
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect(t, css_syntax.token_is_escaped(tok), "1\\70 x has .Escaped")
	testing.expect_value(t, dimension_unit_slice(src, tok), "\\70 x")

	// Invalid numbers rejected by parse_css_number.
	_, bad0 := parse_css_number("")
	_, bad1 := parse_css_number("NaN")
	_, bad2 := parse_css_number("Inf")
	_, bad3 := parse_css_number("1.")
	_, bad4 := parse_css_number("1e")
	_, bad5 := parse_css_number("10px")
	testing.expect(t, !bad0 && !bad1 && !bad2 && !bad3 && !bad4 && !bad5, "invalid CSS numbers must fail")
}

@(test)
test_escape_decoding_and_zero_alloc_fast_path :: proc(t: ^testing.T) {
	// Zero-alloc fast path verified with runtime.panic_allocator().
	{
		plain_ident := "background-color-primary-123"
		dec_i, err_i := decode_css_ident(plain_ident, runtime.panic_allocator())
		testing.expect_value(t, err_i, mem.Allocator_Error.None)
		testing.expect_value(t, dec_i, plain_ident)
		testing.expect_value(t, raw_data(dec_i), raw_data(plain_ident))

		plain_str := "Hello, modern CSS world! 🚀"
		dec_s, err_s := decode_css_string(plain_str, runtime.panic_allocator())
		testing.expect_value(t, err_s, mem.Allocator_Error.None)
		testing.expect_value(t, dec_s, plain_str)
		testing.expect_value(t, raw_data(dec_s), raw_data(plain_str))
	}

	alloc := context.allocator

	// Hex escapes 1..6 digits + optional trailing whitespace (including CRLF as 1 ws).
	{
		s, err := decode_css_ident("\\41 \\000042\r\n\\63\\000064e", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "ABcde")
	}

	// Trailing whitespace after 6 hex digits IS consumed; 2nd space is preserved.
	{
		s, err := decode_css_ident("\\000041  b", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "A b")
	}

	// 0, surrogates 0xD800..=0xDFFF, and > 0x10FFFF map to U+FFFD.
	{
		s, err := decode_css_ident("\\0 \\d800 \\dfff \\110000 \\ffffff ", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "\uFFFD\uFFFD\uFFFD\uFFFD\uFFFD")
	}

	// Lone EOF backslash in ident -> U+FFFD; in string -> ignored.
	{
		si, err_i := decode_css_ident("foo\\", alloc)
		defer delete(si, alloc)
		testing.expect_value(t, err_i, mem.Allocator_Error.None)
		testing.expect_value(t, si, "foo\uFFFD")

		ss, err_s := decode_css_string("foo\\", alloc)
		defer delete(ss, alloc)
		testing.expect_value(t, err_s, mem.Allocator_Error.None)
		testing.expect_value(t, ss, "foo")
	}

	// Escaped newlines in strings (\n, \r\n, \r, \f) are stripped.
	{
		s, err := decode_css_string("a\\\nb\\\r\nc\\\rd\\\fe", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "abcde")
	}

	// NUL byte and unescaped CR/FF preprocessing.
	{
		s, err := decode_css_string("a\x00b\rc\fd", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "a\uFFFDb\nc\nd")
	}

	// Escaped punctuation in ident.
	{
		s, err := decode_css_ident("hover\\:bg-\\[\\#fff\\]", alloc)
		defer delete(s, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		testing.expect_value(t, s, "hover:bg-[#fff]")
	}
}

@(test)
test_url_and_bad_url_tokens :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag)
	defer diag.bag_destroy(&bag)

	src := `url(foo.png) url(  foo\ bar.png  ) url("foo.png") url( 'bar.svg' ) url(a b) URL(https://example.com) url()`
	l: Lexer
	init_string(&l, src, &bag)
	defer destroy(&l)

	// url(foo.png)
	tok := next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Url)
	testing.expect_value(t, token_raw(&l, tok), "url(foo.png)")

	// url(  foo\ bar.png  )
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Url)
	testing.expect_value(t, token_raw(&l, tok), "url(  foo\\ bar.png  )")
	testing.expect(t, css_syntax.token_is_escaped(tok), "escaped url must set .Escaped")

	// url("foo.png") -> .Function + .Str + .R_Paren
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Function)
	testing.expect_value(t, token_raw(&l, tok), "url(")
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Str)
	testing.expect_value(t, token_raw(&l, tok), `"foo.png"`)
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.R_Paren)

	// url( 'bar.svg' ) -> .Function + .Str + .R_Paren
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Function)
	testing.expect_value(t, token_raw(&l, tok), "url(")
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Str)
	testing.expect(t, css_syntax.token_has_preceding_whitespace(tok), "space before quote preserved")
	testing.expect_value(t, token_raw(&l, tok), `'bar.svg'`)
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.R_Paren)

	// url(a b) -> .Bad_Url + DIAG_C_BAD_URL (C8003)
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Bad_Url)
	testing.expect_value(t, token_raw(&l, tok), "url(a b)")
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_BAD_URL)

	// URL(https://example.com) -> case-insensitive .Url
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Url)
	testing.expect_value(t, token_raw(&l, tok), "URL(https://example.com)")

	// url() -> empty .Url
	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Url)
	testing.expect_value(t, token_raw(&l, tok), "url()")
}

@(test)
test_modern_css_2023_2026_tokens :: proc(t: ^testing.T) {
	src := `@function --my-fn(--x <length>: 100dvh) returns <length> {
  result: if(style(--x > 30cqi): calc(var(--x) + 1rem); else: 0);
}
.car::scroll-button(*) {}
@media (400px <= width >= 100px) {}
<!-- -->`

	l: Lexer
	init_string(&l, src)
	defer destroy(&l)

	tok := next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.At_Keyword)
	testing.expect_value(t, token_raw(&l, tok), "@function")

	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Function)
	testing.expect_value(t, token_raw(&l, tok), "--my-fn(")
	testing.expect(t, token_is_dashed_function(tok), "--my-fn( must be marked as dashed function")

	tok = next_token(&l)
	testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dashed_Ident)
	testing.expect_value(t, token_raw(&l, tok), "--x")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.L_Angle)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Ident) // length
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Angle)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Colon)

	dim_dvh := next_token(&l)
	testing.expect_value(t, dim_dvh.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, dim_dvh), "dvh")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Paren)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Ident) // returns
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.L_Angle)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Ident) // length
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Angle)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.L_Curly)

	// result: if(style(--x > 30cqi): calc(var(--x) + 1rem); else: 0);
	res_tok := next_token(&l)
	testing.expect_value(t, res_tok.kind, css_syntax.Token_Kind.Ident)
	testing.expect(t, css_syntax.token_has_preceding_newline(res_tok), "result is on new line")
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Colon)

	if_tok := next_token(&l)
	testing.expect_value(t, if_tok.kind, css_syntax.Token_Kind.Function)
	testing.expect_value(t, token_raw(&l, if_tok), "if(")
	testing.expect(t, !token_is_dashed_function(if_tok), "if( is not dashed function")

	style_tok := next_token(&l)
	testing.expect_value(t, style_tok.kind, css_syntax.Token_Kind.Function)
	testing.expect_value(t, token_raw(&l, style_tok), "style(")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Dashed_Ident) // --x
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Angle)      // >
	cqi_tok := next_token(&l)
	testing.expect_value(t, cqi_tok.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, dimension_unit_slice(src, cqi_tok), "cqi")
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Paren) // )
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Colon)   // :

	// Scan forward to `::scroll-button(*)`.
	found_scroll_btn := false
	found_le := false
	found_ge := false
	found_cdo := false
	found_cdc := false
	for {
		tk := next_token(&l)
		if tk.kind == .Eof {
			break
		}
		if tk.kind == .Function && token_raw(&l, tk) == "scroll-button(" {
			star := next_token(&l)
			rp := next_token(&l)
			if star.kind == .Star && rp.kind == .R_Paren {
				found_scroll_btn = true
			}
		} else if tk.kind == .Lt_Eq {
			found_le = true
		} else if tk.kind == .Gt_Eq {
			found_ge = true
		} else if tk.kind == .Cdo {
			found_cdo = true
		} else if tk.kind == .Cdc {
			found_cdc = true
		}
	}
	testing.expect(t, found_scroll_btn, "expected ::scroll-button(*)")
	testing.expect(t, found_le && found_ge, "expected <= and >=")
	testing.expect(t, found_cdo && found_cdc, "expected <!-- and -->")
}

@(test)
test_unicode_range_context_and_relex :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag)
	defer diag.bag_destroy(&bag)

	src := "U+0025-00FF, U+4??, u+10FFFF, U+1e1ee1-FFFFFF, U+1234567, U+00FF-0025, U+11???-2222, U+11-"
	l: Lexer
	init_string(&l, src, &bag)
	defer destroy(&l)

	// Lex first token in .Regular mode (produces .Ident "U"), then relex as unicode-range!
	u_ident := next_token(&l)
	testing.expect_value(t, u_ident.kind, css_syntax.Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, u_ident), "U")

	r0 := relex_unicode_range(&l, u_ident)
	testing.expect_value(t, r0.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, token_raw(&l, r0), "U+0025-00FF")
	testing.expect_value(t, len(bag.items), 0)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	r1 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r1.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, token_raw(&l, r1), "U+4??")
	testing.expect_value(t, len(bag.items), 0)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	r2 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r2.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, token_raw(&l, r2), "u+10FFFF")
	testing.expect_value(t, len(bag.items), 0)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	// Syntactically valid 6-hex-digit range containing 'e' (`U+1e1ee1-FFFFFF`).
	r2b := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r2b.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, token_raw(&l, r2b), "U+1e1ee1-FFFFFF")
	testing.expect_value(t, len(bag.items), 0)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	// Invalid: >6 hex digits.
	r3 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r3.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_INVALID_UNICODE_RANGE)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	// Invalid: start > end.
	r4 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r4.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.items[1].code, css_syntax.DIAG_C_INVALID_UNICODE_RANGE)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	// Invalid: wildcard followed by range interval.
	r5 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r5.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, len(bag.items), 3)
	testing.expect_value(t, bag.items[2].code, css_syntax.DIAG_C_INVALID_UNICODE_RANGE)

	testing.expect_value(t, next_token_in(&l, .Unicode_Range).kind, css_syntax.Token_Kind.Comma)

	// Invalid: dangling '-' without end codepoint.
	r6 := next_token_in(&l, .Unicode_Range)
	testing.expect_value(t, r6.kind, css_syntax.Token_Kind.Unicode_Range)
	testing.expect_value(t, len(bag.items), 4)
	testing.expect_value(t, bag.items[3].code, css_syntax.DIAG_C_INVALID_UNICODE_RANGE)
}

@(test)
test_nth_context_and_relex :: proc(t: ^testing.T) {
	// Test 2n+1 (via relex_nth from Regular .Dimension "2n"), -n+3, 3n-2, +n, n-1, odd, even.
	src := "2n+1, -n+3, 3n-2, +n, n-1, odd, EVEN"
	l: Lexer
	init_string(&l, src)
	defer destroy(&l)

	// First lex `2n` in Regular -> .Dimension, then relex_nth -> .Number("2"), then .Nth_N("n").
	dim := next_token(&l)
	testing.expect_value(t, dim.kind, css_syntax.Token_Kind.Dimension)
	testing.expect_value(t, token_raw(&l, dim), "2n")

	n2 := relex_nth(&l, dim)
	testing.expect_value(t, n2.kind, css_syntax.Token_Kind.Number)
	testing.expect_value(t, token_raw(&l, n2), "2")

	Expected :: struct {
		kind: css_syntax.Token_Kind,
		raw:  string,
	}
	rest := []Expected{
		{.Nth_N, "n"},
		{.Plus, "+"},
		{.Number, "1"},
		{.Comma, ","},
		{.Minus, "-"},
		{.Nth_N, "n"},
		{.Plus, "+"},
		{.Number, "3"},
		{.Comma, ","},
		{.Number, "3"},
		{.Nth_N, "n"},
		{.Minus, "-"},
		{.Number, "2"},
		{.Comma, ","},
		{.Plus, "+"},
		{.Nth_N, "n"},
		{.Comma, ","},
		{.Nth_N, "n"},
		{.Minus, "-"},
		{.Number, "1"},
		{.Comma, ","},
		{.Nth_Keyword, "odd"},
		{.Comma, ","},
		{.Nth_Keyword, "EVEN"},
		{.Eof, ""},
	}

	for exp in rest {
		tok := next_token_in(&l, .Nth)
		testing.expect_value(t, tok.kind, exp.kind)
		testing.expect_value(t, token_raw(&l, tok), exp.raw)
	}
}

@(test)
test_tailwind_utility_and_name_contexts :: proc(t: ^testing.T) {
	// .Tailwind_Utility: bg-[#fff]/50 hover:text-sm;
	{
		l: Lexer
		init_string(&l, "bg-[#fff]/50 hover:text-sm;")
		defer destroy(&l)

		t0 := next_token_in(&l, .Tailwind_Utility)
		testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Ident)
		testing.expect_value(t, token_raw(&l, t0), "bg-[#fff]/50")

		t1 := next_token_in(&l, .Tailwind_Utility)
		testing.expect_value(t, t1.kind, css_syntax.Token_Kind.Ident)
		testing.expect_value(t, token_raw(&l, t1), "hover:text-sm")
		testing.expect(t, css_syntax.token_has_preceding_whitespace(t1), "space before hover:text-sm")

		t2 := next_token_in(&l, .Tailwind_Utility)
		testing.expect_value(t, t2.kind, css_syntax.Token_Kind.Semicolon)
	}

	// .Tailwind_Utility_Name: 2xl w/2 @xl
	{
		l: Lexer
		init_string(&l, "2xl w/2 @xl {")
		defer destroy(&l)

		t0 := next_token_in(&l, .Tailwind_Utility_Name)
		testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Ident)
		testing.expect_value(t, token_raw(&l, t0), "2xl")

		t1 := next_token_in(&l, .Tailwind_Utility_Name)
		testing.expect_value(t, t1.kind, css_syntax.Token_Kind.Ident)
		testing.expect_value(t, token_raw(&l, t1), "w/2")

		t2 := next_token_in(&l, .Tailwind_Utility_Name)
		testing.expect_value(t, t2.kind, css_syntax.Token_Kind.Ident)
		testing.expect_value(t, token_raw(&l, t2), "@xl")

		t3 := next_token_in(&l, .Tailwind_Utility_Name)
		testing.expect_value(t, t3.kind, css_syntax.Token_Kind.L_Curly)
	}
}

@(test)
test_host_base_offset_stop_tag_html_entities_and_vue_deep :: proc(t: ^testing.T) {
	// Embedded <style> with host base_offset, </STYLE> stop tag, HTML quote entities, and Vue >>>.
	src := `font-family: &quot;Rotis Sans&quot;, &#39;Inter&#39;; .a >>> .b { color: red; } </STYLE><div>`
	base: u32 = 1000
	sf, sf_err := source.from_string(
		sp.Source_Id(7),
		"Component.vue",
		src,
		source.Source_Descriptor{base_offset = base},
	)
	testing.expect_value(t, sf_err, nil)

	opts := Lexer_Options{
		source_opts = css_syntax.Css_Source_Options{
			embedding = .Embedded_Style,
			dialects  = {.Html_Quote_Entities, .Vue_Scoped},
		},
		host_stop_tag = "</style>",
	}

	l: Lexer
	init(&l, &sf, nil, opts)
	defer destroy(&l)

	t0 := next_token(&l)
	testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Ident)
	testing.expect_value(t, t0.start, base + 0)
	testing.expect_value(t, token_raw(&l, t0), "font-family")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Colon)

	s0 := next_token(&l)
	testing.expect_value(t, s0.kind, css_syntax.Token_Kind.Str)
	testing.expect_value(t, token_raw(&l, s0), "&quot;Rotis Sans&quot;")
	testing.expect_value(t, strip_css_string_quotes(token_raw(&l, s0)), "Rotis Sans")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Comma)

	s1 := next_token(&l)
	testing.expect_value(t, s1.kind, css_syntax.Token_Kind.Str)
	testing.expect_value(t, token_raw(&l, s1), "&#39;Inter&#39;")
	testing.expect_value(t, strip_css_string_quotes(token_raw(&l, s1)), "Inter")

	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Semicolon)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Dot)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Ident) // a

	deep := next_token(&l)
	testing.expect_value(t, deep.kind, css_syntax.Token_Kind.R_Angle)
	testing.expect(t, token_is_vue_deep(deep), "expected Vue >>> deep combinator")
	testing.expect_value(t, token_raw(&l, deep), ">>>")

	// Scan until Host_Stop.
	stop_tok: css_syntax.Token
	for {
		tk := next_token(&l)
		if tk.kind == .Host_Stop || tk.kind == .Eof {
			stop_tok = tk
			break
		}
	}
	testing.expect_value(t, stop_tok.kind, css_syntax.Token_Kind.Host_Stop)
	stop_idx := strings.index(src, "</STYLE>")
	testing.expect_value(t, stop_tok.start, base + u32(stop_idx))
	testing.expect_value(t, stop_tok.end, base + u32(stop_idx))
	testing.expect(t, css_syntax.token_has_preceding_whitespace(stop_tok), "space before </STYLE>")

	// Idempotent Host_Stop.
	stop_again := next_token(&l)
	testing.expect_value(t, stop_again.kind, css_syntax.Token_Kind.Host_Stop)
	testing.expect_value(t, stop_again.start, base + u32(stop_idx))
}

@(test)
test_comments_checkpoint_rewind_and_zero_alloc_skip :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag)
	defer diag.bag_destroy(&bag)

	src := "/* c1 */\n// line comment\n.a { color: /* c2 */ \"unterminated\n }"
	opts := Lexer_Options{
		source_opts = css_syntax.Css_Source_Options{
			dialects = {.Allow_Line_Comments},
		},
	}

	l: Lexer
	init_string(&l, src, &bag, opts, base_offset = 50)
	defer destroy(&l)

	// Peek .a without mutating comments or pos.
	peeked := peek_token(&l)
	testing.expect_value(t, peeked.kind, css_syntax.Token_Kind.Dot)
	testing.expect(t, css_syntax.token_follows_comment(peeked), ".a follows comments")
	testing.expect(t, css_syntax.token_has_preceding_newline(peeked), ".a after newline")
	testing.expect_value(t, len(lexer_comments(&l)), 0)

	// Now actually consume .a -> 2 comments recorded.
	dot := next_token(&l)
	testing.expect_value(t, dot, peeked)
	testing.expect_value(t, len(lexer_comments(&l)), 2)
	testing.expect_value(t, lexer_comments(&l)[0].kind, Css_Comment_Kind.Block)
	testing.expect_value(t, comment_content_text(src, lexer_comments(&l)[0], 50), " c1 ")
	testing.expect_value(t, lexer_comments(&l)[1].kind, Css_Comment_Kind.Line)
	testing.expect_value(t, comment_content_text(src, lexer_comments(&l)[1], 50), " line comment")
	testing.expect(t, lexer_comments(&l)[1].preceded_by_newline, "line comment preceded by newline")

	// Checkpoint before `{`, consume through unterminated string error, then rewind cleanly!
	cp := checkpoint(&l)
	_ = next_token(&l) // a
	_ = next_token(&l) // {
	_ = next_token(&l) // color
	_ = next_token(&l) // :
	bad := next_token(&l)
	testing.expect_value(t, bad.kind, css_syntax.Token_Kind.Bad_Str)
	testing.expect(t, css_syntax.token_follows_comment(bad), "bad string follows c2")
	testing.expect_value(t, len(lexer_comments(&l)), 3)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_UNTERMINATED_STRING)
	testing.expect(t, .Host_Span_Adjusted in bag.items[0].flags, "host span adjusted flag")

	rewind(&l, cp)
	testing.expect_value(t, len(lexer_comments(&l)), 2)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, token_raw(&l, next_token(&l)), "a")

	// Verify zero-allocation lexing with skip_comments = true under panic_allocator!
	l_noalloc: Lexer
	init_string(
		&l_noalloc,
		"/* block */\n// line\n.card { width: 100px; }",
		nil,
		Lexer_Options{
			source_opts   = css_syntax.Css_Source_Options{dialects = {.Allow_Line_Comments}},
			skip_comments = true,
		},
		0,
		sp.SOURCE_ID_NONE,
		runtime.panic_allocator(),
	)
	defer destroy(&l_noalloc)
	for next_token(&l_noalloc).kind != .Eof {}
}

@(test)
test_unterminated_comment_and_emit_whitespace :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag)
	defer diag.bag_destroy(&bag)

	src := "a  \n  /* unclosed"
	l: Lexer
	init_string(&l, src, &bag, Lexer_Options{emit_whitespace = true})
	defer destroy(&l)

	t0 := next_token(&l)
	testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Ident)
	testing.expect_value(t, token_raw(&l, t0), "a")

	t1 := next_token(&l)
	testing.expect_value(t, t1.kind, css_syntax.Token_Kind.Whitespace)
	testing.expect_value(t, token_raw(&l, t1), "  \n  ")

	t2 := next_token(&l)
	testing.expect_value(t, t2.kind, css_syntax.Token_Kind.Eof)
	testing.expect(t, css_syntax.token_has_preceding_whitespace(t2), "eof after whitespace")
	testing.expect(t, css_syntax.token_has_preceding_newline(t2), "eof after newline")
	testing.expect(t, css_syntax.token_follows_comment(t2), "eof after comment")
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_UNTERMINATED_COMMENT)
}

@(test)
test_neon_simd_boundary_alignments :: proc(t: ^testing.T) {
	// Exhaustively test lengths 0..48 for whitespace, identifiers, strings, block comments, and line comments.
	buf: [128]u8

	for length in 0 ..= 48 {
		// 1. Whitespace without newline + with newline at every position.
		for k in 0 ..< length {
			buf[k] = ' ' if (k & 1) == 0 else '\t'
		}
		buf[length] = 'x'
		ws_end, has_nl := scan_whitespace_simd(buf[:length + 1], 0)
		testing.expect_value(t, ws_end, u32(length))
		testing.expect_value(t, has_nl, false)

		if length > 0 {
			for nl_pos in 0 ..< length {
				buf[nl_pos] = '\n'
				e2, nl2 := scan_whitespace_simd(buf[:length + 1], 0)
				testing.expect_value(t, e2, u32(length))
				testing.expect_value(t, nl2, true)
				buf[nl_pos] = ' '
			}
		}

		// 2. ASCII identifier length 0..48 followed by delimiter.
		for k in 0 ..< length {
			switch k % 4 {
			case 0:
				buf[k] = 'a' + u8(k % 26)
			case 1:
				buf[k] = 'A' + u8(k % 26)
			case 2:
				buf[k] = '0' + u8(k % 10)
			case 3:
				buf[k] = '-' if (k & 4) == 0 else '_'
			}
		}
		buf[length] = ';'
		id_end := scan_ident_ascii_simd(buf[:length + 1], 0)
		testing.expect_value(t, id_end, u32(length))

		// Must stop at backslash and non-ASCII >= 0x80.
		buf[length] = '\\'
		testing.expect_value(t, scan_ident_ascii_simd(buf[:length + 1], 0), u32(length))
		buf[length] = 0xC3
		testing.expect_value(t, scan_ident_ascii_simd(buf[:length + 1], 0), u32(length))

		// 3. String body length 0..48 terminated by '"' (with and without non-ASCII).
		for k in 0 ..< length {
			buf[k] = 'a'
		}
		buf[length] = '"'
		sp_pos, sp_kind, non_ascii := scan_string_simd(buf[:length + 1], 0, '"', false)
		testing.expect_value(t, sp_pos, u32(length))
		testing.expect_value(t, sp_kind, String_Scan_Stop.Quote)
		testing.expect_value(t, non_ascii, false)

		if length > 0 {
			buf[length - 1] = 0xC3
			sp2, sk2, na2 := scan_string_simd(buf[:length + 1], 0, '"', true)
			testing.expect_value(t, sp2, u32(length))
			testing.expect_value(t, sk2, String_Scan_Stop.Quote)
			testing.expect_value(t, na2, true)
			buf[length - 1] = 'a'
		}

		// 4. Block comment body length 0..48 terminated by "*/".
		for k in 0 ..< length {
			buf[k] = 'c'
		}
		// Embed a decoy '*' not followed by '/'.
		if length >= 2 {
			buf[length / 2] = '*'
			buf[length / 2 + 1] = 'z'
		}
		buf[length] = '*'
		buf[length + 1] = '/'
		bc_end, bc_term, bc_nl := scan_block_comment_simd(buf[:length + 2], 0)
		testing.expect_value(t, bc_end, u32(length + 2))
		testing.expect_value(t, bc_term, true)
		testing.expect_value(t, bc_nl, false)

		// 5. Line comment body length 0..48 terminated by '\n'.
		for k in 0 ..< length {
			buf[k] = 'L'
		}
		buf[length] = '\n'
		lc_end := scan_line_comment_simd(buf[:length + 1], 0)
		testing.expect_value(t, lc_end, u32(length))
	}
}

@(private = "file")
_collect_css_files :: proc(dir: string, out: ^[dynamic]string, allocator: mem.Allocator) {
	f, open_err := os.open(dir)
	if open_err != nil {
		return
	}
	entries, read_err := os.read_all_directory(f, allocator)
	_ = os.close(f)
	if read_err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	for entry in entries {
		if entry.type == .Directory {
			if entry.name == "scss" || entry.name == "grit_metavariable" {
				continue
			}
			_collect_css_files(entry.fullpath, out, allocator)
		} else if strings.has_suffix(entry.name, ".css") {
			cloned, err := strings.clone(entry.fullpath, allocator)
			if err == .None {
				append(out, cloned)
			}
		}
	}
}

@(test)
test_biome_css_corpus_smoke :: proc(t: ^testing.T) {
	candidates := []string{
		"references/biome-css/crates/biome_css_parser/tests/css_test_suite/ok",
		"../../references/biome-css/crates/biome_css_parser/tests/css_test_suite/ok",
	}

	corpus_dir := ""
	for cand in candidates {
		if os.exists(cand) {
			corpus_dir = cand
			break
		}
	}
	if corpus_dir == "" {
		return
	}

	alloc := context.allocator
	files := make([dynamic]string, 0, 128, alloc)
	defer {
		for p in files {
			delete(p, alloc)
		}
		delete(files)
	}

	_collect_css_files(corpus_dir, &files, alloc)
	testing.expect(t, len(files) > 0, "expected real CSS files in biome corpus")

	total_tokens := 0
	for path in files {
		raw_bytes, read_err := os.read_entire_file(path, alloc)
		if read_err != nil {
			continue
		}
		defer delete(raw_bytes, alloc)

		src := string(raw_bytes)
		l: Lexer
		init_string(&l, src, nil, Lexer_Options{}, 0, sp.SOURCE_ID_NONE, alloc)
		defer destroy(&l)

		prev_end: u32 = 0
		max_steps := len(raw_bytes) + 2
		steps := 0
		saw_eof := false
		for steps < max_steps {
			tok := next_token(&l)
			steps += 1
			total_tokens += 1
			testing.expectf(
				t,
				tok.start <= tok.end && tok.end <= u32(len(raw_bytes)),
				"invalid span [%d, %d) in %s",
				tok.start,
				tok.end,
				filepath.base(path),
			)
			testing.expectf(
				t,
				tok.start >= prev_end,
				"non-monotonic span %d < %d in %s",
				tok.start,
				prev_end,
				filepath.base(path),
			)
			prev_end = tok.end
			if tok.kind == .Eof {
				saw_eof = true
				break
			}
			testing.expectf(t, tok.end > tok.start, "zero-width non-EOF token in %s", filepath.base(path))
		}
		testing.expectf(t, saw_eof, "lexer did not reach EOF in %s", filepath.base(path))
	}

	testing.expect(t, total_tokens > 1000, "expected thousands of tokens across biome CSS corpus")
}

@(test)
test_escaped_url_dashed_and_hash_id_edges :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag)
	defer diag.bag_destroy(&bag)

	// Escaped url, escaped dashed-ident & dashed-function, hash ID-type boundary cases, bad-url remnants.
	src := `\75 rl(img.png) \75 rl("q.png") -\-var -\-fn( #foo #--x #-a #-1 #123 #\31  url(a"b\)c) url(unclosed`
	l: Lexer
	init_string(&l, src, &bag)
	defer destroy(&l)

	t0 := next_token(&l)
	testing.expect_value(t, t0.kind, css_syntax.Token_Kind.Url)
	testing.expect(t, css_syntax.token_is_escaped(t0), "escaped url must set .Escaped")

	t1 := next_token(&l)
	testing.expect_value(t, t1.kind, css_syntax.Token_Kind.Function)
	testing.expect(t, css_syntax.token_is_escaped(t1), "escaped url( function must set .Escaped")
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Str)
	testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.R_Paren)

	d0 := next_token(&l)
	testing.expect_value(t, d0.kind, css_syntax.Token_Kind.Dashed_Ident)
	testing.expect(t, css_syntax.token_is_escaped(d0), "escaped dashed ident")

	df := next_token(&l)
	testing.expect_value(t, df.kind, css_syntax.Token_Kind.Function)
	testing.expect(t, token_is_dashed_function(df), "escaped dashed function")
	testing.expect(t, css_syntax.token_is_escaped(df), "escaped dashed function flag")

	// #foo -> ID type
	h0 := next_token(&l)
	testing.expect_value(t, h0.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, css_syntax.token_is_hash_id(h0), "#foo is id")

	// #--x -> ID type
	h1 := next_token(&l)
	testing.expect_value(t, h1.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, css_syntax.token_is_hash_id(h1), "#--x is id")

	// #-a -> ID type
	h2 := next_token(&l)
	testing.expect_value(t, h2.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, css_syntax.token_is_hash_id(h2), "#-a is id")

	// #-1 -> unrestricted (NOT ID type)
	h3 := next_token(&l)
	testing.expect_value(t, h3.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, !css_syntax.token_is_hash_id(h3), "#-1 is unrestricted")

	// #123 -> unrestricted
	h4 := next_token(&l)
	testing.expect_value(t, h4.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, !css_syntax.token_is_hash_id(h4), "#123 is unrestricted")

	// #\31 -> escaped digit IS valid ident-start -> ID type!
	h5 := next_token(&l)
	testing.expect_value(t, h5.kind, css_syntax.Token_Kind.Hash)
	testing.expect(t, css_syntax.token_is_hash_id(h5), "#\\31 is id")
	testing.expect(t, css_syntax.token_is_escaped(h5), "#\\31 is escaped")

	// url(a"b\)c) -> bad-url must skip escaped `\)` and stop at real `)`.
	bu0 := next_token(&l)
	testing.expect_value(t, bu0.kind, css_syntax.Token_Kind.Bad_Url)
	testing.expect_value(t, token_raw(&l, bu0), `url(a"b\)c)`)

	// url(unclosed -> bad-url at EOF.
	bu1 := next_token(&l)
	testing.expect_value(t, bu1.kind, css_syntax.Token_Kind.Bad_Url)
	testing.expect_value(t, token_raw(&l, bu1), "url(unclosed")
	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_BAD_URL)
	testing.expect_value(t, bag.items[1].code, css_syntax.DIAG_C_BAD_URL)
}

@(test)
test_strings_comments_and_dialect_gates :: proc(t: ^testing.T) {
	// 1. Escaped line continuation, escaped quotes, NUL byte, and HTML entities with embedded '&'.
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag)
		defer diag.bag_destroy(&bag)

		src := "\"a\\\nb\" \"x\\\"y\" &QUOT;Tom & Jerry&quot; &#x0027;ok&#0039; &#0034;hi&#X0022; \"eof\\"
		opts := Lexer_Options{
			source_opts = css_syntax.Css_Source_Options{dialects = {.Html_Quote_Entities}},
		}
		l: Lexer
		init_string(&l, src, &bag, opts)
		defer destroy(&l)

		s0 := next_token(&l)
		testing.expect_value(t, s0.kind, css_syntax.Token_Kind.Str)
		testing.expect(t, css_syntax.token_is_escaped(s0), "escaped newline string")
		dec0, err0 := decode_css_string(strip_css_string_quotes(token_raw(&l, s0)), context.allocator)
		defer delete(dec0, context.allocator)
		testing.expect_value(t, err0, mem.Allocator_Error.None)
		testing.expect_value(t, dec0, "ab")

		s1 := next_token(&l)
		testing.expect_value(t, s1.kind, css_syntax.Token_Kind.Str)
		dec1, err1 := decode_css_string(strip_css_string_quotes(token_raw(&l, s1)), context.allocator)
		defer delete(dec1, context.allocator)
		testing.expect_value(t, err1, mem.Allocator_Error.None)
		testing.expect_value(t, dec1, `x"y`)

		s2 := next_token(&l)
		testing.expect_value(t, s2.kind, css_syntax.Token_Kind.Str)
		testing.expect_value(t, strip_css_string_quotes(token_raw(&l, s2)), "Tom & Jerry")

		s3 := next_token(&l)
		testing.expect_value(t, s3.kind, css_syntax.Token_Kind.Str)
		testing.expect_value(t, strip_css_string_quotes(token_raw(&l, s3)), "ok")

		s4 := next_token(&l)
		testing.expect_value(t, s4.kind, css_syntax.Token_Kind.Str)
		testing.expect_value(t, strip_css_string_quotes(token_raw(&l, s4)), "hi")

		s5 := next_token(&l)
		testing.expect_value(t, s5.kind, css_syntax.Token_Kind.Bad_Str)
		testing.expect_value(t, len(bag.items), 1)
		testing.expect_value(t, bag.items[0].code, css_syntax.DIAG_C_UNTERMINATED_STRING)
	}

	// 2. Dialect gates OFF: `//` is two .Slash tokens; `>>>` is three .R_Angle tokens; `a/**/b` has NO whitespace!
	{
		l: Lexer
		init_string(&l, "// >>> a/**/b /* line1\nline2 */c \\\n")
		defer destroy(&l)

		testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Slash)
		testing.expect_value(t, next_token(&l).kind, css_syntax.Token_Kind.Slash)

		g0 := next_token(&l)
		g1 := next_token(&l)
		g2 := next_token(&l)
		testing.expect_value(t, g0.kind, css_syntax.Token_Kind.R_Angle)
		testing.expect_value(t, g1.kind, css_syntax.Token_Kind.R_Angle)
		testing.expect_value(t, g2.kind, css_syntax.Token_Kind.R_Angle)
		testing.expect(t, !token_is_vue_deep(g0), ">>> must not glue without .Vue_Scoped")

		_ = next_token(&l) // a
		b_tok := next_token(&l)
		testing.expect_value(t, b_tok.kind, css_syntax.Token_Kind.Ident)
		testing.expect(t, css_syntax.token_follows_comment(b_tok), "b follows comment")
		testing.expect(t, !css_syntax.token_has_preceding_whitespace(b_tok), "a/**/b has NO preceding whitespace")
		testing.expect(t, !css_syntax.token_has_preceding_newline(b_tok), "a/**/b has NO preceding newline")

		c_tok := next_token(&l)
		testing.expect_value(t, c_tok.kind, css_syntax.Token_Kind.Ident)
		testing.expect(t, css_syntax.token_follows_comment(c_tok), "c follows multiline comment")
		testing.expect(t, css_syntax.token_has_preceding_newline(c_tok), "multiline comment sets .Preceding_Newline")

		// Invalid escape `\` followed by `\n` -> .Delim '\\'.
		bsl := next_token(&l)
		testing.expect_value(t, bsl.kind, css_syntax.Token_Kind.Delim)
		testing.expect(t, css_syntax.token_is_delim(bsl, '\\'), "invalid escape yields '\\' delim")
	}
}

@(test)
test_redteam_dimension_overflow_bounds_and_relex :: proc(t: ^testing.T) {
	// 1. 70 KiB numeric prefix dimension ("0"*70000 + "px") triggers aux == max(u16) rescan path.
	{
		sb := strings.builder_make(0, 70016, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 70000 {
			strings.write_byte(&sb, '0')
		}
		strings.write_string(&sb, "px")
		src := strings.to_string(sb)

		l: Lexer
		init_string(&l, src)
		defer destroy(&l)

		tok := next_token(&l)
		testing.expect_value(t, tok.kind, css_syntax.Token_Kind.Dimension)
		testing.expect_value(t, tok.aux, max(u16))
		testing.expect_value(t, dimension_unit_slice(src, tok), "px")
		testing.expect_value(t, len(numeric_value_slice(src, tok)), 70000)
	}

	// 2. Checked u32 span bounds near max(u32) never wrap around or collide with SPAN_NONE.
	{
		l: Lexer
		base := u32(max(u32) - 5)
		init_string(&l, "color: red; margin: 0;", nil, {}, base)
		defer destroy(&l)

		testing.expect(t, len(l.bytes) == 4, "bytes must clamp to prevent u32 wraparound")
		for {
			tok := next_token(&l)
			testing.expect(t, tok.start >= base && tok.end >= tok.start && tok.end < max(u32))
			if tok.kind == .Eof {
				break
			}
		}
	}

	// 3. Re-lexing a token whose initial lex emitted a diagnostic does not duplicate diagnostics.
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		l: Lexer
		init_string(&l, "U\\", &bag)
		defer destroy(&l)

		t0 := next_token(&l)
		testing.expect_value(t, len(bag.items), 1)
		_ = relex_unicode_range(&l, t0)
		testing.expect_value(t, len(bag.items), 1)
	}

	// 4. parse_css_number ASCII integer fast path & fallback edge cases.
	{
		v0, ok0 := parse_css_number("0")
		testing.expect(t, ok0 && v0 == 0)
		v1, ok1 := parse_css_number("-42")
		testing.expect(t, ok1 && v1 == -42)
		v2, ok2 := parse_css_number("+999999999999999")
		testing.expect(t, ok2 && v2 == 999999999999999)
		v3, ok3 := parse_css_number("1234567890123456") // 16 digits -> strconv fallback
		testing.expect(t, ok3 && v3 == 1234567890123456)
		v4, ok4 := parse_css_number("-3.5e2")
		testing.expect(t, ok4 && v4 == -350)
		_, ok_bad := parse_css_number("12.")
		testing.expect(t, !ok_bad)
	}
}

@(test)
test_css_lexer_tight_arena_oom_and_entity_bounds :: proc(t: ^testing.T) {
	// 1. Direct bounds & correctness checks for match_html_quote_entity (int indexing, no u32 wrap).
	{
		check_ent :: proc(t: ^testing.T, s: string, pos: u32, exp_q: u8, exp_len: u32, exp_ok: bool) {
			q, blen, ok := match_html_quote_entity(transmute([]u8)s, pos)
			testing.expect_value(t, ok, exp_ok)
			if exp_ok {
				testing.expect_value(t, q, exp_q)
				testing.expect_value(t, blen, exp_len)
			}
		}
		check_ent(t, "&quot;abc", 0, '"', 6, true)
		check_ent(t, "&APOS;abc", 0, '\'', 6, true)
		check_ent(t, "&#34;", 0, '"', 5, true)
		check_ent(t, "&#000039;", 0, '\'', 9, true)
		check_ent(t, "&#x22;", 0, '"', 6, true)
		check_ent(t, "&#X000027;", 0, '\'', 10, true)
		check_ent(t, "&#x000", 0, 0, 0, false)
		check_ent(t, "&#0000", 0, 0, 0, false)
		check_ent(t, "&quot", 0, 0, 0, false)
		check_ent(t, "", 0, 0, 0, false)
		check_ent(t, "&quot;", 6, 0, 0, false)
		check_ent(t, "&quot;", 999, 0, 0, false)
	}

	// 2. Tight Static_VM arena sweep for CSS lexer with arena-backed Diag_Bag and escape/entity-heavy CSS.
	sb := strings.builder_make(0, 36 * 1024, context.allocator)
	defer strings.builder_destroy(&sb)
	chunk := ".a\\31 { content: \"unterminated\n background: url(bad url); attr: &quot;hello&quot; &#000034;x&#x0022;; /* unclosed "
	for strings.builder_len(sb) < 32 * 1024 {
		strings.write_string(&sb, chunk)
		strings.write_string(&sb, "*/ }\n")
	}
	src := strings.to_string(sb)

	arena_sizes := [4]uint{
		4 * mem.Kilobyte,
		8 * mem.Kilobyte,
		16 * mem.Kilobyte,
		32 * mem.Kilobyte,
	}

	for sz in arena_sizes {
		fixed: arena.Arena
		testing.expect(t, arena.init(&fixed, arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = sz,
			commit_size  = sz,
		}) == nil)
		defer arena.destroy(&fixed)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&fixed))

		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()

		l: Lexer
		init_string(
			&l,
			src,
			&bag,
			Lexer_Options{source_opts = css_syntax.Css_Source_Options{embedding = .Inline_Declarations}},
			allocator = arena.allocator(&fixed),
		)
		tok_count := 0
		for {
			tok := next_token(&l)
			tok_count += 1
			if tok.kind == .Eof {
				break
			}
			testing.expect(t, tok_count < 100000, "lexer must terminate cleanly")
		}
		destroy(&l)

		context.allocator = prev_alloc
		testing.expect(t, tok_count > 10, "lexer must produce tokens")
		testing.expectf(t, fixed.temp_count == 0, "Static_VM(%d) leaked arena temp scope", sz)
	}
}
