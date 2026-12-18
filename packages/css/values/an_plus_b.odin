#+vet explicit-allocators
package css_values

import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Compact 16-byte representation of a CSS Syntax L3 §6 `<an+b>` microsyntax formula (`a * n + b`).
An_Plus_B :: struct {
	a:    i32,
	b:    i32,
	span: sp.Span,
}

#assert(size_of(An_Plus_B) == 16)

// Parse a raw CSS Syntax L3 `<an+b>` string (`odd`, `even`, `2n+1`, `-n+3`, `3n-2`, `2n + 1`, `5`, `-4`, `0n+5`, etc.).
@(require_results)
parse_an_plus_b :: proc "contextless" (raw: string, span: sp.Span = {}) -> (An_Plus_B, bool) {
	s := _trim_css_ws(raw)
	if len(s) == 0 {
		return {}, false
	}

	if css_syntax.ascii_ieq(s, "odd") {
		return An_Plus_B{a = 2, b = 1, span = span}, true
	}
	if css_syntax.ascii_ieq(s, "even") {
		return An_Plus_B{a = 2, b = 0, span = span}, true
	}

	i := 0
	n := len(s)

	// Optional leading sign attached directly to `n` or integer digits (no whitespace after sign).
	lead_sign: i64 = 1
	has_lead_sign := false
	if s[i] == '+' || s[i] == '-' {
		has_lead_sign = true
		if s[i] == '-' {
			lead_sign = -1
		}
		i += 1
		if i >= n {
			return {}, false
		}
	}

	// Case 1: `[+-]?n ...` (implicit |a| = 1).
	if s[i] == 'n' || s[i] == 'N' {
		i += 1
		b, ok := _parse_an_plus_b_tail(s, i)
		if !ok {
			return {}, false
		}
		return An_Plus_B{a = i32(lead_sign), b = b, span = span}, true
	}

	// Case 2: `[+-]?<digits>` optionally followed by `n ...`.
	if !_is_ascii_digit(s[i]) {
		return {}, false
	}
	num, next_i, num_ok := _parse_unsigned_i64(s, i)
	if !num_ok {
		return {}, false
	}
	signed_val := lead_sign * num
	if signed_val < i64(min(i32)) || signed_val > i64(max(i32)) {
		return {}, false
	}
	i = next_i

	// Pure `<integer>` (`0n + b`): must end here.
	if i == n {
		return An_Plus_B{a = 0, b = i32(signed_val), span = span}, true
	}

	// Must be immediately followed by 'n' or 'N' (no whitespace between `a` and `n`).
	if s[i] != 'n' && s[i] != 'N' {
		return {}, false
	}
	_ = has_lead_sign
	i += 1

	b, ok := _parse_an_plus_b_tail(s, i)
	if !ok {
		return {}, false
	}
	return An_Plus_B{a = i32(signed_val), b = b, span = span}, true
}

// Parse `<an+b>` from a slice of CSS AST Component_Value tokens (CSS Syntax L3 §6).
@(require_results)
parse_an_plus_b_values :: proc(
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	An_Plus_B,
	bool,
) {
	span := _values_span(vals)
	if len(vals) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "empty_an_plus_b", expected = "<an+b>")
		return {}, false
	}

	idx := 0
	n := len(vals)
	a_val: i32 = 0
	b_val: i32 = 0
	has_b := false

	v0 := vals[0]
	#partial switch v0.kind {
	case .Ident:
		ident := _cv_ident_text(v0, sf)
		if css_syntax.ascii_ieq(ident, "odd") {
			if n == 1 {
				return An_Plus_B{a = 2, b = 1, span = span}, true
			}
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "unexpected_tokens_after_odd", expected = "<an+b>")
			return {}, false
		}
		if css_syntax.ascii_ieq(ident, "even") {
			if n == 1 {
				return An_Plus_B{a = 2, b = 0, span = span}, true
			}
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "unexpected_tokens_after_even", expected = "<an+b>")
			return {}, false
		}
		// `n`, `-n`, `n-1`, `-n-1`, `n-`, `-n-`
		if parsed_a, parsed_b, got_b, trailing_dash, ok := _parse_n_ident_token(ident); ok {
			a_val = parsed_a
			idx = 1
			if got_b {
				b_val = parsed_b
				has_b = true
			} else if trailing_dash {
				// `n- <unsigned-int>` or `-n- <unsigned-int>`
				if idx >= n || !_is_unsigned_integer_cv(vals[idx]) {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "expected_integer_after_minus", expected = "<integer>")
					return {}, false
				}
				neg_b, ok_b := _f64_to_i32(-vals[idx].payload.num)
				if !ok_b {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
					return {}, false
				}
				b_val = neg_b
				has_b = true
				idx += 1
			}
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_ident", expected = "<an+b>")
			return {}, false
		}

	case .Delim:
		// `+n`, `+n-1`, `+n- 1`, `+n + 1`, `+n - 1` (no whitespace allowed between `+` and `n`).
		if !_cv_is_plus(v0) || n < 2 || vals[1].kind != .Ident || (.Preceding_Whitespace in vals[1].flags) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_sign", expected = "<an+b>")
			return {}, false
		}
		ident := _cv_ident_text(vals[1], sf)
		if len(ident) == 0 || (ident[0] != 'n' && ident[0] != 'N') {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_plus_ident", expected = "<an+b>")
			return {}, false
		}
		if parsed_a, parsed_b, got_b, trailing_dash, ok := _parse_n_ident_token(ident); ok {
			a_val = parsed_a
			idx = 2
			if got_b {
				b_val = parsed_b
				has_b = true
			} else if trailing_dash {
				if idx >= n || !_is_unsigned_integer_cv(vals[idx]) {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "expected_integer_after_minus", expected = "<integer>")
					return {}, false
				}
				neg_b, ok_b := _f64_to_i32(-vals[idx].payload.num)
				if !ok_b {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
					return {}, false
				}
				b_val = neg_b
				has_b = true
				idx += 1
			}
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_plus_ident", expected = "<an+b>")
			return {}, false
		}

	case .Number:
		// Pure integer `<integer>` (`0n + b`).
		if n != 1 || !_cv_is_integer(v0) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_integer", expected = "<an+b>")
			return {}, false
		}
		iv, ok_i := _f64_to_i32(v0.payload.num)
		if !ok_i {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
			return {}, false
		}
		return An_Plus_B{a = 0, b = iv, span = span}, true

	case .Dimension:
		// `<int>n`, `<int>n-<uint>`, or `<int>n-` followed by `<uint>`.
		if .Number_Is_Float in v0.flags {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "non_integer_an_plus_b_step", expected = "<an+b>")
			return {}, false
		}
		raw_dim := _cv_raw_text(v0, sf)
		unit_off := int(v0.aux)
		if unit_off <= 0 || unit_off >= len(raw_dim) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_dimension", expected = "<an+b>")
			return {}, false
		}
		unit_str := raw_dim[unit_off:]
		if len(unit_str) == 0 || (unit_str[0] != 'n' && unit_str[0] != 'N') {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_unit", expected = "n")
			return {}, false
		}
		iv, ok_a := _f64_to_i32(v0.payload.num)
		if !ok_a {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
			return {}, false
		}
		a_val = iv
		idx = 1

		if len(unit_str) > 1 {
			if unit_str[1] != '-' {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_suffix", expected = "<an+b>")
				return {}, false
			}
			if len(unit_str) == 2 {
				// `<int>n- <uint>`
				if idx >= n || !_is_unsigned_integer_cv(vals[idx]) {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "expected_integer_after_minus", expected = "<integer>")
					return {}, false
				}
				neg_b, ok_b := _f64_to_i32(-vals[idx].payload.num)
				if !ok_b {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
					return {}, false
				}
				b_val = neg_b
				has_b = true
				idx += 1
			} else {
				// `<int>n-<uint>`
				num, next_i, num_ok := _parse_unsigned_i64(unit_str, 2)
				if !num_ok || next_i != len(unit_str) || -num < i64(min(i32)) {
					_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_offset", expected = "<integer>")
					return {}, false
				}
				b_val = i32(-num)
				has_b = true
			}
		}

	case:
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "invalid_an_plus_b_token", expected = "<an+b>")
		return {}, false
	}

	// Optional trailing offset (`+1`, `-1`, `+ 1`, `- 1`) when `b` was not already glued into the first token.
	if !has_b && idx < n {
		cur := vals[idx]
		if cur.kind == .Number && _cv_is_integer(cur) && (.Number_Has_Sign in cur.flags) {
			bv, ok_b := _f64_to_i32(cur.payload.num)
			if !ok_b {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
				return {}, false
			}
			b_val = bv
			idx += 1
		} else if (_cv_is_plus(cur) || _cv_is_minus(cur)) && idx + 1 < n && _is_unsigned_integer_cv(vals[idx + 1]) {
			sign: f64 = -1 if _cv_is_minus(cur) else 1
			bv, ok_b := _f64_to_i32(sign * vals[idx + 1].payload.num)
			if !ok_b {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, span, "an_plus_b_overflow", expected = "<an+b>")
				return {}, false
			}
			b_val = bv
			idx += 2
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, cur.span, "invalid_an_plus_b_offset", expected = "+/- <integer>")
			return {}, false
		}
	}

	if idx != n {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_AN_PLUS_B, vals[idx].span, "trailing_an_plus_b_tokens", expected = "end of <an+b>")
		return {}, false
	}

	return An_Plus_B{a = a_val, b = b_val, span = span}, true
}

// Return true iff 1-based element index `index_1based` matches `a*n + b` for some integer `n >= 0`.
@(require_results)
an_plus_b_matches :: proc "contextless" (ab: An_Plus_B, index_1based: i32) -> bool {
	if index_1based < 1 {
		return false
	}
	if ab.a == 0 {
		return index_1based == ab.b
	}
	diff := i64(index_1based) - i64(ab.b)
	a64 := i64(ab.a)
	if diff % a64 != 0 {
		return false
	}
	return (diff / a64) >= 0
}

// --- Internal helpers ---

@(private = "file", require_results)
_is_ascii_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private = "file", require_results)
_is_unsigned_integer_cv :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_integer(cv) && !(.Number_Has_Sign in cv.flags)
}

@(private = "file", require_results)
_f64_to_i32 :: proc "contextless" (v: f64) -> (i32, bool) {
	if v < f64(min(i32)) || v > f64(max(i32)) {
		return 0, false
	}
	iv := i32(v)
	if f64(iv) != v {
		return 0, false
	}
	return iv, true
}

@(private = "file", require_results)
_parse_unsigned_i64 :: proc "contextless" (s: string, start: int) -> (val: i64, next_i: int, ok: bool) {
	i := start
	n := len(s)
	if i >= n || !_is_ascii_digit(s[i]) {
		return 0, start, false
	}
	acc: i64 = 0
	for i < n && _is_ascii_digit(s[i]) {
		d := i64(s[i] - '0')
		if acc > (i64(max(i32)) + 1 - d) / 10 {
			return 0, i, false
		}
		acc = acc * 10 + d
		i += 1
	}
	return acc, i, true
}

// Parse optional `[ws]* ('+' | '-') [ws]* <unsigned-int>` after `n`.
@(private = "file", require_results)
_parse_an_plus_b_tail :: proc "contextless" (s: string, start: int) -> (b: i32, ok: bool) {
	i := start
	n := len(s)
	for i < n && _is_css_ws(s[i]) {
		i += 1
	}
	if i == n {
		return 0, true
	}
	sign: i64 = 1
	if s[i] == '+' {
		i += 1
	} else if s[i] == '-' {
		sign = -1
		i += 1
	} else {
		return 0, false
	}
	for i < n && _is_css_ws(s[i]) {
		i += 1
	}
	num, next_i, num_ok := _parse_unsigned_i64(s, i)
	if !num_ok || next_i != n {
		return 0, false
	}
	signed_b := sign * num
	if signed_b < i64(min(i32)) || signed_b > i64(max(i32)) {
		return 0, false
	}
	return i32(signed_b), true
}

// Parse an ident of shape `[-]?[nN](-[0-9]+|-)?`.
@(private = "file", require_results)
_parse_n_ident_token :: proc "contextless" (
	ident: string,
) -> (
	a: i32,
	b: i32,
	has_b: bool,
	trailing_dash: bool,
	ok: bool,
) {
	i := 0
	n := len(ident)
	if n == 0 {
		return 0, 0, false, false, false
	}
	a = 1
	if ident[i] == '-' {
		a = -1
		i += 1
		if i >= n {
			return 0, 0, false, false, false
		}
	}
	if ident[i] != 'n' && ident[i] != 'N' {
		return 0, 0, false, false, false
	}
	i += 1
	if i == n {
		return a, 0, false, false, true
	}
	if ident[i] != '-' {
		return 0, 0, false, false, false
	}
	i += 1
	if i == n {
		return a, 0, false, true, true
	}
	num, next_i, num_ok := _parse_unsigned_i64(ident, i)
	if !num_ok || next_i != n || -num < i64(min(i32)) {
		return 0, 0, false, false, false
	}
	return a, i32(-num), true, false, true
}
