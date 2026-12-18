#+vet explicit-allocators
package ecmascript

import "core:math"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:str"
import "mimir:syntax"

// Exact ECMAScript §7.1.6 ToInt32 conversion.
// NaN, +0, -0, +Infinity, and -Infinity produce 0; finite values are truncated
// toward zero modulo 2^32 and mapped to signed i32 (-2^31 ..= 2^31-1).
@(require_results)
to_int32 :: proc "contextless" (v: f64) -> i32 {
	SIGN_MASK        :: u64(0x8000_0000_0000_0000)
	EXPONENT_MASK    :: u64(0x7FF0_0000_0000_0000)
	SIGNIFICAND_MASK :: u64(0x000F_FFFF_FFFF_FFFF)
	HIDDEN_BIT       :: u64(0x0010_0000_0000_0000)
	SIGNIFICAND_BITS :: 52
	EXPONENT_BIAS    :: 0x3FF + SIGNIFICAND_BITS

	bits := transmute(u64)v
	exp_bits := (bits & EXPONENT_MASK) >> SIGNIFICAND_BITS

	// NaN, +-Inf (exp_bits == 0x7FF), +-0, denormals, and any |v| < 1.0 (exp_bits < 0x3FF)
	// all truncate to 0.
	if exp_bits < 0x3FF || exp_bits == 0x7FF {
		return 0
	}

	exponent := int(exp_bits) - EXPONENT_BIAS
	sig := (bits & SIGNIFICAND_MASK) | HIDDEN_BIT

	mag: u64
	if exponent < 0 {
		mag = (sig >> uint(-exponent)) & 0xFFFF_FFFF
	} else {
		if exponent >= 32 {
			return 0
		}
		mag = (sig << uint(exponent)) & 0xFFFF_FFFF
	}

	res := u32(mag)
	if (bits & SIGN_MASK) != 0 {
		res = 0 - res
	}
	return i32(res)
}

// Exact ECMAScript §7.1.7 ToUint32 conversion.
// Equivalent to ToInt32(v) reinterpreted as unsigned 32-bit two's complement.
@(require_results)
to_uint32 :: #force_inline proc "contextless" (v: f64) -> u32 {
	return u32(to_int32(v))
}

// Exact ECMAScript §7.1.4.1.1 StringToNumber conversion for WTF-8 JS_String.
// Any string containing a lone surrogate cannot match StringNumericLiteral and returns NaN.
@(require_results)
js_string_to_number :: proc(s: str.JS_String) -> f64 {
	utf8_s, ok := str.js_str_as_utf8(s)
	if !ok {
		return math.QNAN_F64
	}
	return string_to_number(utf8_s)
}

// Exact ECMAScript §7.1.4.1.1 StringToNumber conversion.
// Trims ECMAScript WhiteSpace and LineTerminator code points (including BOM, NBSP,
// U+2028, U+2029, and Unicode Zs), supports Infinity / +Infinity / -Infinity,
// unsigned 0b/0o/0x non-decimal integer literals, and StrDecimalLiteral without `_`.
@(require_results)
string_to_number :: proc(s: string) -> f64 {
	trimmed := _trim_ecmascript_whitespace(s)
	if len(trimmed) == 0 {
		return 0.0
	}

	switch trimmed {
	case "Infinity", "+Infinity":
		return math.INF_F64
	case "-Infinity":
		return math.NEG_INF_F64
	}

	// NonDecimalIntegerLiteral: unsigned 0b/0B, 0o/0O, 0x/0X (signs and `_` are rejected).
	if len(trimmed) >= 2 && trimmed[0] == '0' {
		radix: u8 = 0
		bits_per_digit: u32 = 0
		switch trimmed[1] | 32 {
		case 'b':
			radix = 2
			bits_per_digit = 1
		case 'o':
			radix = 8
			bits_per_digit = 3
		case 'x':
			radix = 16
			bits_per_digit = 4
		}

		if radix != 0 {
			return _parse_non_decimal_integer(trimmed[2:], radix, bits_per_digit)
		}
	}

	// Strictly validate StrDecimalLiteral before invoking strconv.parse_f64_prefix
	// so Odin-only extensions (`_`, `0h...`, `0x1p4`, case-insensitive `inf`/`nan`) are rejected.
	if !_is_valid_str_decimal_literal(trimmed) {
		return math.QNAN_F64
	}

	val, nr, _ := strconv.parse_f64_prefix(trimmed)
	if nr != len(trimmed) {
		return math.QNAN_F64
	}
	return val
}

// Trim leading and trailing ECMAScript StrWhiteSpaceChar (WhiteSpace | LineTerminator).
@(private = "file", require_results)
_trim_ecmascript_whitespace :: proc "contextless" (s: string) -> string {
	start := 0
	end := len(s)

	for start < end {
		b := s[start]
		if b < 0x80 {
			if _is_ascii_str_ws(b) {
				start += 1
				continue
			}
			break
		}
		r, w := utf8.decode_rune_in_string(s[start:end])
		if r == utf8.RUNE_ERROR && w == 1 {
			break
		}
		if syntax.is_white_space(r) || syntax.is_line_terminator(r) {
			start += w
			continue
		}
		break
	}

	for end > start {
		b := s[end - 1]
		if b < 0x80 {
			if _is_ascii_str_ws(b) {
				end -= 1
				continue
			}
			break
		}
		r, w := utf8.decode_last_rune_in_string(s[start:end])
		if r == utf8.RUNE_ERROR && w == 1 {
			break
		}
		if syntax.is_white_space(r) || syntax.is_line_terminator(r) {
			end -= w
			continue
		}
		break
	}

	return s[start:end]
}

@(private = "file", require_results)
_is_ascii_str_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\v' || b == '\f'
}

// Parse an unsigned binary/octal/hex integer digit sequence to IEEE-754 f64 with
// exact single rounding (matching ECMAScript MV -> Number conversion).
@(private = "file", require_results)
_parse_non_decimal_integer :: proc "contextless" (digits: string, radix: u8, bits_per_digit: u32) -> f64 {
	if len(digits) == 0 {
		return math.QNAN_F64
	}

	significand: u64 = 0
	exponent: u32 = 0
	sticky: u32 = 0

	for i in 0 ..< len(digits) {
		d, ok := _non_decimal_digit(digits[i], radix)
		if !ok {
			return math.QNAN_F64
		}
		if significand < (u64(1) << 54) {
			significand = (significand << bits_per_digit) | u64(d)
		} else {
			exponent = min(exponent + bits_per_digit, 1024)
			sticky |= u32(d)
		}
	}

	if exponent > 1023 {
		return math.INF_F64
	}

	// Preserve discarded non-zero bits below the halfway bit so u64 -> f64 rounds once cleanly.
	if sticky != 0 {
		significand |= 1
	}
	val := f64(significand)
	scale := transmute(f64)(u64(exponent + 1023) << 52)
	return val * scale
}

@(private = "file", require_results)
_non_decimal_digit :: #force_inline proc "contextless" (b: u8, radix: u8) -> (digit: u8, ok: bool) {
	v: u8
	switch b {
	case '0' ..= '9':
		v = b - '0'
	case 'a' ..= 'f':
		v = b - 'a' + 10
	case 'A' ..= 'F':
		v = b - 'A' + 10
	case:
		return 0, false
	}
	if v >= radix {
		return 0, false
	}
	return v, true
}

// Validate ECMAScript §7.1.4.1.1 StrDecimalLiteral (excluding Infinity).
@(private = "file", require_results)
_is_valid_str_decimal_literal :: proc "contextless" (s: string) -> bool {
	n := len(s)
	if n == 0 {
		return false
	}

	i := 0
	if s[i] == '+' || s[i] == '-' {
		i += 1
	}

	int_digits := 0
	for i < n && s[i] >= '0' && s[i] <= '9' {
		i += 1
		int_digits += 1
	}

	frac_digits := 0
	if i < n && s[i] == '.' {
		i += 1
		for i < n && s[i] >= '0' && s[i] <= '9' {
			i += 1
			frac_digits += 1
		}
	}

	if int_digits == 0 && frac_digits == 0 {
		return false
	}

	if i < n && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < n && (s[i] == '+' || s[i] == '-') {
			i += 1
		}
		exp_digits := 0
		for i < n && s[i] >= '0' && s[i] <= '9' {
			i += 1
			exp_digits += 1
		}
		if exp_digits == 0 {
			return false
		}
	}

	return i == n
}
