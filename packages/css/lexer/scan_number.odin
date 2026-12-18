#+vet explicit-allocators
package css_lexer

import "core:strconv"
import css_syntax "mimir_css:syntax"

// Return true iff bytes[pos:] starts a CSS number (CSS Syntax L3 §4.3.10).
@(require_results)
is_number_start_at :: proc "contextless" (bytes: []u8, pos: u32) -> bool {
	n := u32(len(bytes))
	if pos >= n {
		return false
	}
	b0 := bytes[pos]
	if b0 >= '0' && b0 <= '9' {
		return true
	}
	if b0 == '.' {
		return pos + 1 < n && _is_ascii_digit(bytes[pos + 1])
	}
	if b0 == '+' || b0 == '-' {
		if pos + 1 >= n {
			return false
		}
		b1 := bytes[pos + 1]
		if _is_ascii_digit(b1) {
			return true
		}
		return b1 == '.' && pos + 2 < n && _is_ascii_digit(bytes[pos + 2])
	}
	return false
}

// Scan a CSS numeric token (.Number, .Percentage, or .Dimension) starting at start (CSS Syntax L3 §4.3.3).
// Sets .Number_Is_Float and .Number_Has_Sign; stores unit byte offset from token start in aux for .Dimension.
@(private, require_results)
_scan_numeric_token :: proc(
	l: ^Lexer,
	start: u32,
	allow_unit := true,
) -> (
	kind: css_syntax.Token_Kind,
	end: u32,
	extra_flags: css_syntax.Token_Flags,
	aux: u16,
) {
	bytes := l.bytes
	n := u32(len(bytes))
	pos := start
	flags: css_syntax.Token_Flags

	// Optional leading sign.
	if pos < n && (bytes[pos] == '+' || bytes[pos] == '-') {
		flags += {.Number_Has_Sign}
		pos += 1
	}

	// Integer part.
	for pos < n && _is_ascii_digit(bytes[pos]) {
		pos += 1
	}

	// Optional fractional part: '.' followed by one or more digits.
	if pos + 1 < n && bytes[pos] == '.' && _is_ascii_digit(bytes[pos + 1]) {
		flags += {.Number_Is_Float}
		pos += 2
		for pos < n && _is_ascii_digit(bytes[pos]) {
			pos += 1
		}
	}

	// Optional exponent part: ('e' | 'E') ('+' | '-')? digit+.
	if pos < n && (bytes[pos] == 'e' || bytes[pos] == 'E') {
		if pos + 1 < n && _is_ascii_digit(bytes[pos + 1]) {
			flags += {.Number_Is_Float}
			pos += 2
			for pos < n && _is_ascii_digit(bytes[pos]) {
				pos += 1
			}
		} else if pos + 2 < n &&
			(bytes[pos + 1] == '+' || bytes[pos + 1] == '-') &&
			_is_ascii_digit(bytes[pos + 2]) {
			flags += {.Number_Is_Float}
			pos += 3
			for pos < n && _is_ascii_digit(bytes[pos]) {
				pos += 1
			}
		}
	}

	num_end := pos
	if !allow_unit {
		return .Number, num_end, flags, 0
	}

	if num_end < n && bytes[num_end] == '%' {
		return .Percentage, num_end + 1, flags, 0
	}

	if is_ident_start_at(bytes, num_end) {
		unit_end, unit_flags, has_eof_escape := _scan_ident_sequence(bytes, num_end)
		if has_eof_escape {
			_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", unit_end - 1, unit_end)
		}
		unit_offset := num_end - start
		unit_aux := u16(min(unit_offset, u32(max(u16))))
		return .Dimension, unit_end, flags | unit_flags, unit_aux
	}

	return .Number, num_end, flags, 0
}

// Extract the unit slice of a .Dimension token (zero-copy). Returns "" for non-.Dimension tokens or invalid bounds.
@(require_results)
dimension_unit_slice :: #force_inline proc "contextless" (
	text: string,
	tok: css_syntax.Token,
	base_offset: u32 = 0,
) -> string {
	if tok.kind != .Dimension || tok.start < base_offset || tok.end < tok.start {
		return ""
	}
	local_start := tok.start - base_offset
	local_end := tok.end - base_offset
	unit_start := local_start + u32(tok.aux)
	if unit_start > local_end || uint(local_end) > uint(len(text)) {
		return ""
	}
	return text[unit_start:local_end]
}

// Extract the numeric prefix slice of a .Number, .Percentage, or .Dimension token (zero-copy).
@(require_results)
numeric_value_slice :: #force_inline proc "contextless" (
	text: string,
	tok: css_syntax.Token,
	base_offset: u32 = 0,
) -> string {
	if tok.start < base_offset || tok.end < tok.start {
		return ""
	}
	local_start := tok.start - base_offset
	local_end := tok.end - base_offset
	if uint(local_end) > uint(len(text)) {
		return ""
	}
	#partial switch tok.kind {
	case .Number:
		return text[local_start:local_end]
	case .Percentage:
		if local_end <= local_start {
			return ""
		}
		return text[local_start:local_end - 1]
	case .Dimension:
		num_end := local_start + u32(tok.aux)
		if num_end > local_end {
			return ""
		}
		return text[local_start:num_end]
	}
	return ""
}

// Parse a CSS Syntax L3 number string `[+-]?(\d+(\.\d+)?|\.\d+)([eE][+-]?\d+)?` into f64.
@(require_results)
parse_css_number :: proc(raw: string) -> (f64, bool) {
	if !_is_valid_css_number_syntax(raw) {
		return 0, false
	}
	s := raw
	if len(s) > 0 && s[0] == '+' {
		s = s[1:]
	}
	return strconv.parse_f64(s)
}

@(private = "file", require_results)
_is_valid_css_number_syntax :: proc "contextless" (raw: string) -> bool {
	n := len(raw)
	if n == 0 {
		return false
	}
	i := 0
	if raw[i] == '+' || raw[i] == '-' {
		i += 1
		if i >= n {
			return false
		}
	}

	has_digits := false
	for i < n && _is_ascii_digit(raw[i]) {
		has_digits = true
		i += 1
	}

	if i < n && raw[i] == '.' {
		i += 1
		has_frac := false
		for i < n && _is_ascii_digit(raw[i]) {
			has_frac = true
			i += 1
		}
		if !has_frac {
			return false
		}
		has_digits = true
	}

	if !has_digits {
		return false
	}

	if i < n && (raw[i] == 'e' || raw[i] == 'E') {
		i += 1
		if i < n && (raw[i] == '+' || raw[i] == '-') {
			i += 1
		}
		has_exp := false
		for i < n && _is_ascii_digit(raw[i]) {
			has_exp = true
			i += 1
		}
		if !has_exp {
			return false
		}
	}

	return i == n
}

@(private, require_results)
_is_ascii_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9'
}
