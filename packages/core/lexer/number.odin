#+vet explicit-allocators
package lexer

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:syntax"

// True for ASCII bytes that cleanly terminate a decimal integer without starting
// a fraction, exponent, identifier, digit, `_`, or `$`.
@(rodata, align = 64)
ENDS_DECIMAL_INTEGER := [256]bool{
	0x00 ..= 0x23 = true, // control chars, SP, !, ", #  (excludes '$' = 0x24)
	0x25 ..= 0x2D = true, // % & ' ( ) * + , -            (excludes '.' = 0x2E)
	0x2F          = true, // /                            (excludes '0'..'9' = 0x30..0x39)
	0x3A ..= 0x40 = true, // : ; < = > ? @                (excludes 'A'..'Z' = 0x41..0x5A)
	0x5B ..= 0x5E = true, // [ \ ] ^                      (excludes '_' = 0x5F)
	0x60          = true, // `                            (excludes 'a'..'z' = 0x61..0x7A)
	0x7B ..= 0x7F = true, // { | } ~ DEL
}

// --- Lexing procedures ---

// Read a numeric literal starting with '0' (the leading '0' has already been consumed).
@(private, require_results)
_read_zero :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	b, ok := _peek_byte(l)
	if !ok {
		return .Decimal
	}

	switch b {
	case 'b', 'B':
		return _read_non_decimal(l, .Binary)
	case 'o', 'O':
		return _read_non_decimal(l, .Octal)
	case 'x', 'X':
		return _read_non_decimal(l, .Hex)
	case 'e', 'E':
		l.pos += 1
		kind := _read_decimal_exponent(l)
		return _check_after_numeric_literal(l, kind)
	case '.':
		l.pos += 1
		return _decimal_literal_after_decimal_point_after_digits(l)
	case 'n':
		l.pos += 1
		return _check_after_numeric_literal(l, .Decimal_BigInt)
	case '0' ..= '9':
		return _read_legacy_octal(l)
	case '_':
		// Leading `0_` is illegal in ECMAScript numeric literals.
		sep_start := l.pos
		l.pos += 1
		l.pending += {.Has_Separator}
		_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, l.pos)
		_skip_invalid_digits(l)
		return .Decimal
	}

	return _check_after_numeric_literal(l, .Decimal)
}

// Read a decimal numeric literal after its first non-zero digit ('1'..'9') has been consumed.
@(private, require_results)
_read_decimal :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	if !_read_decimal_digits_after_first_digit(l) {
		return .Decimal
	}
	if _next_byte_eq(l, '.') {
		return _decimal_literal_after_decimal_point_after_digits(l)
	}
	if _next_byte_eq(l, 'n') {
		return _check_after_numeric_literal(l, .Decimal_BigInt)
	}
	kind := Token_Kind.Decimal
	if exp_kind, has_exp := _optional_exponent(l); has_exp {
		kind = exp_kind
	}
	return _check_after_numeric_literal(l, kind)
}

// Continue a decimal literal from already-scanned digits bytes[start:end] where
// raw[end] is guaranteed in-bounds, not an ASCII digit, and not in ENDS_DECIMAL_INTEGER.
@(private, require_results)
_read_decimal_from :: #force_no_inline proc "contextless" (l: ^Lexer, start, end: u32) -> Token_Kind #no_bounds_check {
	l.token_start = start
	l.pos = end
	b := raw_data(l.bytes)[end]
	if b == '.' {
		l.pos = end + 1
		return _decimal_literal_after_decimal_point_after_digits(l)
	}
	if b == 'e' || b == 'E' {
		l.pos = end + 1
		exp_kind := _read_decimal_exponent(l)
		return _check_after_numeric_literal(l, exp_kind)
	}
	if b == 'n' {
		l.pos = end + 1
		return _check_after_numeric_literal(l, .Decimal_BigInt)
	}
	if b == '_' {
		if !_read_decimal_digits_after_first_digit(l) {
			return .Decimal
		}
		if _next_byte_eq(l, '.') {
			return _decimal_literal_after_decimal_point_after_digits(l)
		}
		if _next_byte_eq(l, 'n') {
			return _check_after_numeric_literal(l, .Decimal_BigInt)
		}
		kind := Token_Kind.Decimal
		if exp_kind, has_exp := _optional_exponent(l); has_exp {
			kind = exp_kind
		}
		return _check_after_numeric_literal(l, kind)
	}
	return _check_after_numeric_literal(l, .Decimal)
}

// Read a decimal float after `.` where caller already verified the next byte is an ASCII digit.
@(private, require_results)
_read_decimal_after_dot :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if !_read_decimal_digits_after_first_digit(l) {
		return .Float
	}
	_, _ = _optional_exponent(l)
	return _check_after_numeric_literal(l, .Float)
}

@(private = "file", rodata, align = 64)
HEX_DIGIT_LUT := [256]bool{
	'0' ..= '9' = true,
	'A' ..= 'F' = true,
	'a' ..= 'f' = true,
}

@(private = "file", require_results)
_matches_radix_digit :: #force_inline proc "contextless" (b: u8, $KIND: Token_Kind) -> bool {
	when KIND == .Binary {
		return b == '0' || b == '1'
	} else when KIND == .Octal {
		return b >= '0' && b <= '7'
	} else when KIND == .Hex {
		return HEX_DIGIT_LUT[b]
	} else {
		return b >= '0' && b <= '9'
	}
}

@(private = "file", require_results)
_read_non_decimal :: #force_inline proc "contextless" (l: ^Lexer, $KIND: Token_Kind) -> Token_Kind #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	// Consume 'b'/'B', 'o'/'O', or 'x'/'X'.
	pos := l.pos + 1

	if pos >= n || !_matches_radix_digit(raw[pos], KIND) {
		if pos < n && raw[pos] == '_' {
			sep_start := pos
			l.pos = pos + 1
			l.pending += {.Has_Separator}
			_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, l.pos)
			_skip_invalid_radix_digits(l, KIND)
			return KIND
		}
		err_start := pos
		err_end := pos + 1 if pos < n else pos
		_emit_error(l, diag.DIAG_L_INVALID_NUMBER, "expected_radix_digit", err_start, err_end)
		l.pos = n
		return .Eof
	}
	pos += 1

	for pos < n {
		b := raw[pos]
		if _matches_radix_digit(b, KIND) {
			pos += 1
			continue
		}
		if b == '_' {
			sep_start := pos
			pos += 1
			l.pending += {.Has_Separator}
			if pos < n && _matches_radix_digit(raw[pos], KIND) {
				pos += 1
				continue
			}
			l.pos = pos
			_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, pos)
			_skip_invalid_radix_digits(l, KIND)
			return KIND
		}
		break
	}

	final_kind := KIND
	if pos < n && raw[pos] == 'n' {
		pos += 1
		when KIND == .Binary {
			final_kind = .Binary_BigInt
		} else when KIND == .Octal {
			final_kind = .Octal_BigInt
		} else when KIND == .Hex {
			final_kind = .Hex_BigInt
		}
	}
	l.pos = pos
	return _check_after_numeric_literal(l, final_kind)
}

@(private = "file", require_results)
_read_legacy_octal :: proc "contextless" (l: ^Lexer) -> Token_Kind #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	pos := l.pos
	kind := Token_Kind.Octal
	for pos < n {
		b := raw[pos]
		if b >= '0' && b <= '7' {
			pos += 1
		} else if b == '8' || b == '9' {
			pos += 1
			kind = .Decimal
		} else {
			break
		}
	}
	l.pos = pos

	if pos < n {
		b := raw[pos]
		if b == '_' {
			sep_start := pos
			l.pos = pos + 1
			l.pending += {.Has_Separator}
			_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, l.pos)
			_skip_invalid_digits(l)
			return kind
		}
		if kind == .Decimal {
			if b == '.' {
				// Allow 08.5 and 09.5 (non-octal decimal float).
				l.pos = pos + 1
				return _decimal_literal_after_decimal_point_after_digits(l)
			}
			if b == 'e' || b == 'E' {
				// Allow 08E1 and 09e1 (non-octal decimal exponent).
				l.pos = pos + 1
				exp_kind := _read_decimal_exponent(l)
				return _check_after_numeric_literal(l, exp_kind)
			}
		}
	}
	// Note: 010.5 leaves `.` unconsumed (returns .Octal for 010, then .Float for .5).
	// 010e5 or 00n enters _check_after_numeric_literal and emits DIAG_L_INVALID_NUMBER.
	return _check_after_numeric_literal(l, kind)
}

@(private = "file", require_results)
_read_decimal_exponent :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pending += {.Has_Exponent}
	kind := Token_Kind.Pos_Exp
	if b, ok := _peek_byte(l); ok {
		if b == '-' {
			l.pos += 1
			kind = .Neg_Exp
		} else if b == '+' {
			l.pos += 1
		}
	}
	_read_decimal_digits(l)
	return kind
}

@(private = "file")
_read_decimal_digits :: proc "contextless" (l: ^Lexer) {
	b, ok := _peek_byte(l)
	if !ok || b < '0' || b > '9' {
		if ok && b == '_' {
			sep_start := l.pos
			l.pos += 1
			l.pending += {.Has_Separator}
			_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, l.pos)
			_skip_invalid_digits(l)
			return
		}
		err_start := l.pos
		if ok {
			l.pos += 1
		}
		_emit_error(l, diag.DIAG_L_INVALID_NUMBER, "expected_exponent_digit", err_start, l.pos)
		return
	}
	l.pos += 1
	_ = _read_decimal_digits_after_first_digit(l)
}

// Returns true if scanning finished cleanly without a separator error.
@(private = "file", require_results)
_read_decimal_digits_after_first_digit :: proc "contextless" (l: ^Lexer) -> bool #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	pos := l.pos
	for pos < n {
		b := raw[pos]
		if b >= '0' && b <= '9' {
			pos += 1
			continue
		}
		if b == '_' {
			sep_start := pos
			pos += 1
			l.pending += {.Has_Separator}
			if pos < n {
				next := raw[pos]
				if next >= '0' && next <= '9' {
					pos += 1
					continue
				}
			}
			l.pos = pos
			_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, pos)
			_skip_invalid_digits(l)
			return false
		}
		break
	}
	l.pos = pos
	return true
}

@(private = "file", require_results)
_decimal_literal_after_decimal_point_after_digits :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	if b, ok := _peek_byte(l); ok && b >= '0' && b <= '9' {
		l.pos += 1
		if !_read_decimal_digits_after_first_digit(l) {
			return .Float
		}
	} else if ok && b == '_' {
		sep_start := l.pos
		l.pos += 1
		l.pending += {.Has_Separator}
		_emit_error(l, diag.DIAG_L_INVALID_NUMERIC_SEP, "invalid_numeric_separator", sep_start, l.pos)
		_skip_invalid_digits(l)
		return .Float
	}
	_, _ = _optional_exponent(l)
	return _check_after_numeric_literal(l, .Float)
}

@(private = "file", require_results)
_optional_exponent :: proc "contextless" (l: ^Lexer) -> (Token_Kind, bool) {
	if b, ok := _peek_byte(l); ok && (b == 'e' || b == 'E') {
		l.pos += 1
		return _read_decimal_exponent(l), true
	}
	return .Decimal, false
}

@(private = "file")
_skip_invalid_digits :: proc "contextless" (l: ^Lexer) {
	for l.pos < u32(len(l.bytes)) {
		b := l.bytes[l.pos]
		if (b >= '0' && b <= '9') || b == '_' {
			l.pos += 1
		} else {
			break
		}
	}
}

@(private = "file")
_skip_invalid_radix_digits :: proc "contextless" (l: ^Lexer, $KIND: Token_Kind) {
	for l.pos < u32(len(l.bytes)) {
		b := l.bytes[l.pos]
		if _matches_radix_digit(b, KIND) || b == '_' {
			l.pos += 1
		} else {
			break
		}
	}
}

@(private = "file", require_results)
_check_after_numeric_literal :: proc "contextless" (l: ^Lexer, kind: Token_Kind) -> Token_Kind #no_bounds_check {
	pos := l.pos
	n := u32(len(l.bytes))
	if pos >= n {
		return kind
	}
	b := raw_data(l.bytes)[pos]
	if b < 0x80 {
		if !ASCII_ID_CONTINUE_LUT[b] {
			return kind
		}
	} else {
		r, _ := utf8.decode_rune(l.bytes[pos:])
		if !syntax.is_id_start(r) {
			return kind
		}
	}

	// Invalid identifier start or digit immediately following a numeric literal.
	err_start := l.pos
	if b < 0x80 {
		l.pos += 1
	} else {
		_, w := utf8.decode_rune(l.bytes[l.pos:])
		l.pos += u32(w)
	}
	for l.pos < u32(len(l.bytes)) {
		nb := l.bytes[l.pos]
		if nb < 0x80 {
			if syntax.is_ascii_id_start(nb) {
				l.pos += 1
				continue
			}
			break
		}
		nr, nw := utf8.decode_rune(l.bytes[l.pos:])
		if syntax.is_id_start(nr) {
			l.pos += u32(nw)
			continue
		}
		break
	}
	_emit_error(l, diag.DIAG_L_INVALID_NUMBER, "invalid_number_end", err_start, l.pos)
	l.pos = u32(len(l.bytes))
	return .Eof
}

// --- Exported exact numeric value parsers ---

// Parse an integer token raw text (Decimal, Binary, Octal including legacy octal, or Hex) into f64.
// Uses fast u64 loops with single-rounding IEEE-754 55-bit + sticky-bit slow path for > u64::MAX.
@(require_results)
parse_int :: proc "contextless" (raw: string, kind: Token_Kind, has_separator: bool) -> (f64, bool) {
	if len(raw) == 0 {
		return 0, false
	}

	#partial switch kind {
	case .Decimal:
		return _parse_decimal_int(raw, has_separator)
	case .Binary:
		if len(raw) < 3 || raw[0] != '0' || (raw[1] != 'b' && raw[1] != 'B') {
			return 0, false
		}
		return _parse_binary_int(raw[2:], has_separator)
	case .Octal:
		if len(raw) < 2 || raw[0] != '0' {
			return 0, false
		}
		digits := raw[2:] if (raw[1] == 'o' || raw[1] == 'O') else raw[1:]
		if len(digits) == 0 {
			return 0, false
		}
		return _parse_octal_int(digits, has_separator)
	case .Hex:
		if len(raw) < 3 || raw[0] != '0' || (raw[1] != 'x' && raw[1] != 'X') {
			return 0, false
		}
		return _parse_hex_int(raw[2:], has_separator)
	}
	return 0, false
}

// Parse a floating-point / exponential token raw text into f64.
// Odin's core:strconv.parse_f64 handles `_` numeric separators natively with zero allocations.
@(require_results)
parse_float :: proc "contextless" (raw: string, has_separator: bool, allocator: mem.Allocator) -> (f64, bool) {
	_ = has_separator
	_ = allocator
	if len(raw) == 0 {
		return 0, false
	}
	first := raw[0]
	if !(first >= '0' && first <= '9') && first != '.' {
		return 0, false
	}
	return _parse_f64_ecma(raw)
}

// Convert a decimal/binary/octal/hex BigInt raw literal (with optional trailing 'n' and `_`)
// into its canonical base-10 string representation.
// Zero-copy fast path: returns `"0"` or a slice into `raw` without allocating when possible
// (decimal BigInts without `_`, and all zero-valued BigInts); otherwise allocates on allocator.
@(require_results)
parse_bigint_canonical :: proc(
	raw: string,
	kind: Token_Kind,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	s := raw
	if len(s) > 0 && s[len(s) - 1] == 'n' {
		s = s[:len(s) - 1]
	}

	if kind == .Decimal_BigInt {
		// Strip leading zeros and separators, preserving a single "0" for zero.
		start := 0
		for start < len(s) && (s[start] == '0' || s[start] == '_') {
			start += 1
		}
		if start == len(s) {
			return "0", .None
		}
		digit_count := 0
		#no_bounds_check for i in start ..< len(s) {
			if s[i] != '_' {
				digit_count += 1
			}
		}
		if digit_count == len(s) - start {
			return s[start:], .None
		}
		out, err := non_zero_make([]u8, digit_count, allocator)
		if err != .None {
			return "", err
		}
		w := 0
		#no_bounds_check for i in start ..< len(s) {
			if s[i] != '_' {
				out[w] = s[i]
				w += 1
			}
		}
		return string(out), .None
	}

	bits_per_digit: u32 = 0
	#partial switch kind {
	case .Binary_BigInt:
		bits_per_digit = 1
	case .Octal_BigInt:
		bits_per_digit = 3
	case .Hex_BigInt:
		bits_per_digit = 4
	case:
		return "", .None
	}

	if len(s) >= 2 && s[0] == '0' {
		s = s[2:]
	}

	// Skip leading zeros and separators.
	start := 0
	for start < len(s) && (s[start] == '0' || s[start] == '_') {
		start += 1
	}
	if start == len(s) {
		return "0", .None
	}
	s = s[start:]

	// Count actual digits to check for fast u64 path.
	digit_count := 0
	for i in 0 ..< len(s) {
		if s[i] != '_' {
			digit_count += 1
		}
	}
	if u64(digit_count) * u64(bits_per_digit) <= 64 {
		val: u64 = 0
		for i in 0 ..< len(s) {
			b := s[i]
			if b == '_' {
				continue
			}
			d := _radix_digit_value(b)
			val = (val << bits_per_digit) | u64(d)
		}
		tmp: [24]u8 = ---
		formatted := _format_u64_decimal(tmp[:], val)
		out, err := non_zero_make([]u8, len(formatted), allocator)
		if err != .None {
			return "", err
		}
		copy(out, formatted)
		return string(out), .None
	}

	// Arbitrary-precision base-2^k -> base-10^9 conversion.
	BASE :: u64(1_000_000_000)
	limbs, limbs_err := make([dynamic]u32, 1, 8, allocator)
	if limbs_err != .None {
		return "", limbs_err
	}
	defer delete(limbs)
	limbs[0] = 0

	// Group up to 28 bits per chunk so mul = 2^chunk_bits <= 2^28 and u64 multiply never overflows.
	chunk_val: u64 = 0
	chunk_bits: u32 = 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b == '_' {
			continue
		}
		d := u64(_radix_digit_value(b))
		chunk_val = (chunk_val << bits_per_digit) | d
		chunk_bits += bits_per_digit

		if chunk_bits + bits_per_digit > 28 {
			if err := _limbs_mul_add(&limbs, u64(1) << chunk_bits, chunk_val, BASE); err != .None {
				return "", err
			}
			chunk_val = 0
			chunk_bits = 0
		}
	}
	if chunk_bits > 0 {
		if err := _limbs_mul_add(&limbs, u64(1) << chunk_bits, chunk_val, BASE); err != .None {
			return "", err
		}
	}

	// Format top limb without leading zeros, lower limbs as 9 zero-padded digits.
	top_buf: [24]u8 = ---
	top_str := _format_u64_decimal(top_buf[:], u64(limbs[len(limbs) - 1]))
	total_len := len(top_str) + (len(limbs) - 1) * 9
	out, out_err := non_zero_make([]u8, total_len, allocator)
	if out_err != .None {
		return "", out_err
	}
	copy(out[:len(top_str)], top_str)
	pos := len(top_str)
	for i := len(limbs) - 2; i >= 0; i -= 1 {
		v := limbs[i]
		for k := 8; k >= 0; k -= 1 {
			out[pos + k] = u8('0' + (v % 10))
			v /= 10
		}
		pos += 9
	}
	return string(out), .None
}

// --- Internal value parsing helpers ---

@(private = "file", require_results)
_format_u64_decimal :: proc "contextless" (buf: []u8, val: u64) -> string {
	if val == 0 {
		buf[0] = '0'
		return string(buf[:1])
	}
	pos := len(buf)
	v := val
	for v > 0 {
		pos -= 1
		buf[pos] = u8('0' + (v % 10))
		v /= 10
	}
	return string(buf[pos:])
}

@(private = "file")
_limbs_mul_add :: proc(
	limbs: ^[dynamic]u32,
	mul: u64,
	add: u64,
	base: u64,
) -> mem.Allocator_Error {
	carry := add
	for i in 0 ..< len(limbs^) {
		cur := u64(limbs[i]) * mul + carry
		limbs[i] = u32(cur % base)
		carry = cur / base
	}
	for carry > 0 {
		_, err := append(limbs, u32(carry % base))
		if err != .None {
			return err
		}
		carry /= base
	}
	return .None
}

@(private = "file", require_results)
_radix_digit_value :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b < 'A' {
		return b & 15
	}
	return (b & 15) + 9
}

@(private = "file", require_results)
_parse_decimal_int :: #force_inline proc "contextless" (raw: string, has_separator: bool) -> (f64, bool) #no_bounds_check {
	MAX_FAST_DEC_LEN :: 19

	if len(raw) <= MAX_FAST_DEC_LEN {
		result: u64 = 0
		if !has_separator {
			for i in 0 ..< len(raw) {
				d := raw[i] - '0'
				if d > 9 {
					return 0, false
				}
				result = result * 10 + u64(d)
			}
			return f64(result), true
		}
		saw_digit := false
		for i in 0 ..< len(raw) {
			b := raw[i]
			if b == '_' {
				continue
			}
			d := b - '0'
			if d > 9 {
				return 0, false
			}
			saw_digit = true
			result = result * 10 + u64(d)
		}
		if !saw_digit {
			return 0, false
		}
		return f64(result), true
	}

	return _parse_decimal_int_slow(raw, has_separator)
}

@(private = "file", cold, require_results)
_parse_decimal_int_slow :: #force_no_inline proc "contextless" (raw: string, has_separator: bool) -> (f64, bool) #no_bounds_check {
	MAX_FAST_DEC_LEN :: 19

	// Strip leading zeros and separators into a 320-byte stack buffer (any > 309-digit decimal overflows f64).
	buf: [320]u8 = ---
	n := 0
	saw_any_digit := false
	overflowed := false

	for i in 0 ..< len(raw) {
		b := raw[i]
		if has_separator && b == '_' {
			continue
		}
		if b < '0' || b > '9' {
			return 0, false
		}
		saw_any_digit = true
		if n == 0 && b == '0' {
			continue
		}
		if n < 312 {
			buf[n] = b
			n += 1
		} else {
			overflowed = true
		}
	}

	if !saw_any_digit {
		return 0, false
	}
	if n == 0 {
		return 0.0, true
	}
	if overflowed {
		return math.inf_f64(1), true
	}
	if n <= MAX_FAST_DEC_LEN {
		result: u64 = 0
		for i in 0 ..< n {
			result = result * 10 + u64(buf[i] - '0')
		}
		return f64(result), true
	}

	return _parse_f64_ecma(string(buf[:n]))
}

// Parse an already-validated decimal float string using ECMAScript overflow semantics (+Inf is valid).
@(private = "file", require_results)
_parse_f64_ecma :: #force_no_inline proc "contextless" (s: string) -> (f64, bool) {
	context = runtime.default_context()
	nr: int
	val, ok := strconv.parse_f64(s, &nr)
	if ok {
		return val, true
	}
	if nr == len(s) && math.is_inf(val, 1) {
		return val, true
	}
	return 0, false
}

@(private = "file", require_results)
_parse_binary_int :: #force_inline proc "contextless" (digits: string, has_separator: bool) -> (f64, bool) #no_bounds_check {
	if len(digits) > 64 {
		return _parse_nondecimal_slow(1, digits, has_separator)
	}
	result: u64 = 0
	if !has_separator {
		for i in 0 ..< len(digits) {
			d := digits[i] - '0'
			if d > 1 {
				return 0, false
			}
			result = (result << 1) | u64(d)
		}
		return f64(result), true
	}
	saw_digit := false
	for i in 0 ..< len(digits) {
		b := digits[i]
		if b == '_' {
			continue
		}
		d := b - '0'
		if d > 1 {
			return 0, false
		}
		saw_digit = true
		result = (result << 1) | u64(d)
	}
	if !saw_digit {
		return 0, false
	}
	return f64(result), true
}

@(private = "file", require_results)
_parse_octal_int :: #force_inline proc "contextless" (digits: string, has_separator: bool) -> (f64, bool) #no_bounds_check {
	if len(digits) > 21 {
		return _parse_nondecimal_slow(3, digits, has_separator)
	}
	result: u64 = 0
	if !has_separator {
		for i in 0 ..< len(digits) {
			d := digits[i] - '0'
			if d > 7 {
				return 0, false
			}
			result = (result << 3) | u64(d)
		}
		return f64(result), true
	}
	saw_digit := false
	for i in 0 ..< len(digits) {
		b := digits[i]
		if b == '_' {
			continue
		}
		d := b - '0'
		if d > 7 {
			return 0, false
		}
		saw_digit = true
		result = (result << 3) | u64(d)
	}
	if !saw_digit {
		return 0, false
	}
	return f64(result), true
}

@(private = "file", require_results)
_parse_hex_int :: #force_inline proc "contextless" (digits: string, has_separator: bool) -> (f64, bool) #no_bounds_check {
	if len(digits) > 16 {
		return _parse_nondecimal_slow(4, digits, has_separator)
	}
	result: u64 = 0
	if !has_separator {
		for i in 0 ..< len(digits) {
			d, ok := _hex_value(digits[i])
			if !ok {
				return 0, false
			}
			result = (result << 4) | u64(d)
		}
		return f64(result), true
	}
	saw_digit := false
	for i in 0 ..< len(digits) {
		b := digits[i]
		if b == '_' {
			continue
		}
		d, ok := _hex_value(b)
		if !ok {
			return 0, false
		}
		saw_digit = true
		result = (result << 4) | u64(d)
	}
	if !saw_digit {
		return 0, false
	}
	return f64(result), true
}

@(private = "file", require_results)
_hex_value :: #force_inline proc "contextless" (b: u8) -> (u8, bool) {
	if d := b - '0'; d <= 9 {
		return d, true
	}
	if d := (b | 32) - 'a'; d <= 5 {
		return d + 10, true
	}
	return 0, false
}

// Single-rounding IEEE-754 converter for arbitrarily long binary/octal/hex integers.
// Retains at least 55 significant bits (53 significand + rounding + sticky) before scaling.
@(private = "file", cold, require_results)
_parse_nondecimal_slow :: #force_no_inline proc "contextless" (
	$BITS: u32,
	digits: string,
	has_separator: bool,
) -> (
	f64,
	bool,
) {
	significand: u64 = 0
	exponent: u32 = 0
	sticky: u8 = 0
	saw_digit := false

	for i in 0 ..< len(digits) {
		b := digits[i]
		if has_separator && b == '_' {
			continue
		}
		d: u8
		when BITS == 1 {
			if b != '0' && b != '1' {
				return 0, false
			}
			d = b & 1
		} else when BITS == 3 {
			if b < '0' || b > '7' {
				return 0, false
			}
			d = b & 7
		} else when BITS == 4 {
			ok: bool
			d, ok = _hex_value(b)
			if !ok {
				return 0, false
			}
		}
		saw_digit = true

		if significand < (u64(1) << 54) {
			significand = (significand << BITS) | u64(d)
		} else {
			exponent += BITS
			if exponent > 1023 {
				return math.inf_f64(1), true
			}
			sticky |= d
		}
	}

	if !saw_digit {
		return 0, false
	}
	if sticky != 0 {
		significand |= 1
	}
	scale := transmute(f64)(u64(exponent + 1023) << 52)
	return f64(significand) * scale, true
}
