#+vet explicit-allocators
package regex

import "core:io"
import "core:unicode/utf8"

// Write the lossless canonical source representation of `p` to `w` (zero allocations).
@(require_results)
format_pattern :: proc(w: io.Writer, p: ^Pattern) -> io.Error {
	if p == nil {
		return .None
	}
	return write_disjunction(w, &p.body)
}

// Write `flags` in canonical ECMAScript alphabetical order (`dgimsuvy`).
@(require_results)
format_flags :: proc(w: io.Writer, flags: Flags) -> io.Error {
	buf: [8]u8
	n := 0
	if .Has_Indices in flags {
		buf[n] = 'd'
		n += 1
	}
	if .Global in flags {
		buf[n] = 'g'
		n += 1
	}
	if .Ignore_Case in flags {
		buf[n] = 'i'
		n += 1
	}
	if .Multiline in flags {
		buf[n] = 'm'
		n += 1
	}
	if .Dot_All in flags {
		buf[n] = 's'
		n += 1
	}
	if .Unicode in flags {
		buf[n] = 'u'
		n += 1
	}
	if .Unicode_Sets in flags {
		buf[n] = 'v'
		n += 1
	}
	if .Sticky in flags {
		buf[n] = 'y'
		n += 1
	}
	if n == 0 {
		return .None
	}
	_, err := io.write(w, buf[:n])
	return err
}

// --- Internal zero-allocation formatting helpers ---

@(private = "file", require_results)
write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write_string(w, s)
	return err
}

@(private = "file", require_results)
write_rune :: #force_inline proc(w: io.Writer, cp: u32) -> io.Error {
	enc, width := utf8.encode_rune(rune(cp))
	_, err := io.write(w, enc[:width])
	return err
}

@(private = "file", require_results)
write_u64_dec :: proc(w: io.Writer, val: u64) -> io.Error {
	buf: [20]u8
	pos := len(buf)
	v := val
	if v == 0 {
		pos -= 1
		buf[pos] = '0'
	} else {
		for v > 0 {
			pos -= 1
			buf[pos] = u8('0' + v % 10)
			v /= 10
		}
	}
	_, err := io.write(w, buf[pos:])
	return err
}

@(private = "file", require_results)
write_u32_hex_upper :: proc(w: io.Writer, val: u32, min_digits: int) -> io.Error {
	hex := "0123456789ABCDEF"
	buf: [8]u8
	pos := len(buf)
	v := val
	digits := 0
	for v > 0 || digits < min_digits {
		pos -= 1
		buf[pos] = hex[v & 0xF]
		v >>= 4
		digits += 1
	}
	_, err := io.write(w, buf[pos:])
	return err
}

@(private = "file", require_results)
write_u32_octal :: proc(w: io.Writer, val: u32, min_digits: int) -> io.Error {
	buf: [11]u8
	pos := len(buf)
	v := val
	digits := 0
	for v > 0 || digits < min_digits {
		pos -= 1
		buf[pos] = u8('0' + (v & 7))
		v >>= 3
		digits += 1
	}
	_, err := io.write(w, buf[pos:])
	return err
}

@(private = "file", require_results)
write_disjunction :: proc(w: io.Writer, d: ^Disjunction) -> io.Error {
	for &alt, i in d.body {
		if i > 0 {
			write_str(w, "|") or_return
		}
		write_alternative(w, &alt) or_return
	}
	return .None
}

@(private = "file", require_results)
write_alternative :: proc(w: io.Writer, alt: ^Alternative) -> io.Error {
	i := 0
	n := len(alt.body)
	for i < n {
		if ch, is_ch := alt.body[i].(^Character); is_ch && ch != nil {
			peek: ^Character = nil
			if i + 1 < n {
				if next_ch, next_is_ch := alt.body[i + 1].(^Character); next_is_ch {
					peek = next_ch
				}
			}
			consumed_peek := write_character(w, ch, peek) or_return
			i += 2 if consumed_peek else 1
			continue
		}
		write_term(w, alt.body[i]) or_return
		i += 1
	}
	return .None
}

@(private = "file", require_results)
write_term :: proc(w: io.Writer, t: Term) -> io.Error {
	switch node in t {
	case ^Boundary_Assertion:
		if node == nil {
			return .None
		}
		switch node.kind {
		case .Start:
			return write_str(w, "^")
		case .End:
			return write_str(w, "$")
		case .Boundary:
			return write_str(w, `\b`)
		case .Negative_Boundary:
			return write_str(w, `\B`)
		case .Start_Buffer:
			return write_str(w, `\A`)
		case .End_Buffer:
			return write_str(w, `\z`)
		case .End_Buffer_Optional_Newline:
			return write_str(w, `\Z`)
		}

	case ^Look_Around_Assertion:
		if node == nil {
			return .None
		}
		switch node.kind {
		case .Lookahead:
			write_str(w, "(?=") or_return
		case .Negative_Lookahead:
			write_str(w, "(?!") or_return
		case .Lookbehind:
			write_str(w, "(?<=") or_return
		case .Negative_Lookbehind:
			write_str(w, "(?<!") or_return
		}
		write_disjunction(w, &node.body) or_return
		return write_str(w, ")")

	case ^Quantifier:
		if node == nil {
			return .None
		}
		write_term(w, node.body) or_return
		if node.min == 0 && node.max == QUANTIFIER_UNBOUNDED {
			write_str(w, "*") or_return
		} else if node.min == 1 && node.max == QUANTIFIER_UNBOUNDED {
			write_str(w, "+") or_return
		} else if node.min == 0 && node.max == 1 {
			write_str(w, "?") or_return
		} else if node.min == node.max {
			write_str(w, "{") or_return
			write_u64_dec(w, node.min) or_return
			write_str(w, "}") or_return
		} else if node.max == QUANTIFIER_UNBOUNDED {
			write_str(w, "{") or_return
			write_u64_dec(w, node.min) or_return
			write_str(w, ",}") or_return
		} else {
			write_str(w, "{") or_return
			write_u64_dec(w, node.min) or_return
			write_str(w, ",") or_return
			write_u64_dec(w, node.max) or_return
			write_str(w, "}") or_return
		}
		if !node.greedy {
			write_str(w, "?") or_return
		}
		return .None

	case ^Character:
		if node == nil {
			return .None
		}
		_, err := write_character(w, node, nil)
		return err

	case ^Dot:
		if node == nil {
			return .None
		}
		return write_str(w, ".")

	case ^Character_Class_Escape:
		return write_class_escape(w, node)

	case ^Unicode_Property_Escape:
		return write_unicode_property_escape(w, node)

	case ^Character_Class:
		return write_character_class(w, node)

	case ^Capturing_Group:
		if node == nil {
			return .None
		}
		write_str(w, "(") or_return
		if node.has_name {
			write_str(w, "?<") or_return
			write_str(w, node.name) or_return
			write_str(w, ">") or_return
		}
		write_disjunction(w, &node.body) or_return
		return write_str(w, ")")

	case ^Ignore_Group:
		if node == nil {
			return .None
		}
		write_str(w, "(?") or_return
		if node.has_modifiers {
			if node.modifiers.enabling != {} {
				write_modifier_flags(w, node.modifiers.enabling) or_return
			}
			if node.modifiers.disabling != {} {
				write_str(w, "-") or_return
				write_modifier_flags(w, node.modifiers.disabling) or_return
			}
		}
		write_str(w, ":") or_return
		write_disjunction(w, &node.body) or_return
		return write_str(w, ")")

	case ^Indexed_Reference:
		if node == nil {
			return .None
		}
		write_str(w, `\`) or_return
		return write_u64_dec(w, u64(node.index))

	case ^Named_Reference:
		if node == nil {
			return .None
		}
		write_str(w, `\k<`) or_return
		write_str(w, node.name) or_return
		return write_str(w, ">")
	}
	return .None
}

@(private = "file", require_results)
write_modifier_flags :: proc(w: io.Writer, flags: Modifier_Flags) -> io.Error {
	if .Ignore_Case in flags {
		write_str(w, "i") or_return
	}
	if .Multiline in flags {
		write_str(w, "m") or_return
	}
	if .Dot_All in flags {
		write_str(w, "s") or_return
	}
	return .None
}

@(private = "file", require_results)
write_class_escape :: proc(w: io.Writer, node: ^Character_Class_Escape) -> io.Error {
	if node == nil {
		return .None
	}
	switch node.kind {
	case .D:
		return write_str(w, `\d`)
	case .Negative_D:
		return write_str(w, `\D`)
	case .S:
		return write_str(w, `\s`)
	case .Negative_S:
		return write_str(w, `\S`)
	case .W:
		return write_str(w, `\w`)
	case .Negative_W:
		return write_str(w, `\W`)
	}
	return .None
}

@(private = "file", require_results)
write_unicode_property_escape :: proc(w: io.Writer, node: ^Unicode_Property_Escape) -> io.Error {
	if node == nil {
		return .None
	}
	write_str(w, `\P{` if node.negative else `\p{`) or_return
	if node.has_value {
		if node.name == "General_Category" {
			write_str(w, node.value) or_return
		} else {
			write_str(w, node.name) or_return
			write_str(w, "=") or_return
			write_str(w, node.value) or_return
		}
	} else {
		write_str(w, node.name) or_return
	}
	return write_str(w, "}")
}

@(private = "file", require_results)
write_character_class :: proc(w: io.Writer, cc: ^Character_Class) -> io.Error {
	if cc == nil {
		return .None
	}
	write_str(w, "[") or_return
	if cc.negative {
		write_str(w, "^") or_return
	}

	sep := ""
	switch cc.kind {
	case .Union:
		sep = ""
	case .Subtraction:
		sep = "--"
	case .Intersection:
		sep = "&&"
	}

	i := 0
	n := len(cc.body)
	first := true
	for i < n {
		if !first && len(sep) > 0 {
			write_str(w, sep) or_return
		}
		first = false

		if ch, is_ch := cc.body[i].(^Character); is_ch && ch != nil {
			peek: ^Character = nil
			if i + 1 < n {
				if next_ch, next_is_ch := cc.body[i + 1].(^Character); next_is_ch {
					peek = next_ch
				}
			}
			consumed_peek := write_character(w, ch, peek) or_return
			i += 2 if consumed_peek else 1
			continue
		}

		write_class_content(w, cc.body[i]) or_return
		i += 1
	}

	return write_str(w, "]")
}

@(private = "file", require_results)
write_class_content :: proc(w: io.Writer, c: Class_Content) -> io.Error {
	switch node in c {
	case ^Character_Class_Range:
		if node == nil {
			return .None
		}
		_ = write_character(w, &node.min, nil) or_return
		write_str(w, "-") or_return
		_, err := write_character(w, &node.max, nil)
		return err

	case ^Character_Class_Escape:
		return write_class_escape(w, node)

	case ^Unicode_Property_Escape:
		return write_unicode_property_escape(w, node)

	case ^Character:
		if node == nil {
			return .None
		}
		_, err := write_character(w, node, nil)
		return err

	case ^Character_Class:
		return write_character_class(w, node)

	case ^Class_String_Disjunction:
		if node == nil {
			return .None
		}
		write_str(w, `\q{`) or_return
		for &cs, idx in node.body {
			if idx > 0 {
				write_str(w, "|") or_return
			}
			for &ch in cs.body {
				_ = write_character(w, &ch, nil) or_return
			}
		}
		return write_str(w, "}")
	}
	return .None
}

@(private = "file", require_results)
write_character :: proc(w: io.Writer, ch: ^Character, peek: ^Character) -> (consumed_peek: bool, err: io.Error) {
	cp := ch.value

	if ch.kind == .Symbol || ch.kind == .Unicode_Escape {
		if is_trail_surrogate(cp) {
			write_str(w, `\u`) or_return
			return false, write_u32_hex_upper(w, cp, 4)
		}
		if is_lead_surrogate(cp) {
			if peek != nil && is_trail_surrogate(peek.value) {
				combined := combine_surrogate_pair(cp, peek.value)
				return true, write_rune(w, combined)
			}
			write_str(w, `\u`) or_return
			return false, write_u32_hex_upper(w, cp, 4)
		}
	}

	switch ch.kind {
	case .Symbol:
		return false, write_rune(w, cp)

	case .Control_Letter:
		buf := [3]u8{'\\', 'c', u8(cp + 0x40)}
		_, werr := io.write(w, buf[:])
		return false, werr

	case .Identifier:
		write_str(w, `\`) or_return
		return false, write_rune(w, cp)

	case .Single_Escape:
		switch cp {
		case '\n':
			return false, write_str(w, `\n`)
		case '\r':
			return false, write_str(w, `\r`)
		case '\t':
			return false, write_str(w, `\t`)
		case 0x0B:
			return false, write_str(w, `\v`)
		case 0x0C:
			return false, write_str(w, `\f`)
		case 0x08:
			return false, write_str(w, `\b`)
		case '-':
			return false, write_str(w, `\-`)
		}
		write_str(w, `\`) or_return
		return false, write_rune(w, cp)

	case .Null:
		return false, write_str(w, `\0`)

	case .Unicode_Escape:
		if cp <= 0xFFFF {
			write_str(w, `\u`) or_return
			return false, write_u32_hex_upper(w, cp, 4)
		}
		write_str(w, `\u{`) or_return
		write_u32_hex_upper(w, cp, 1) or_return
		return false, write_str(w, "}")

	case .Hexadecimal_Escape:
		write_str(w, `\x`) or_return
		return false, write_u32_hex_upper(w, cp, 2)

	case .Octal1:
		write_str(w, `\`) or_return
		return false, write_u32_octal(w, cp, 1)

	case .Octal2:
		write_str(w, `\`) or_return
		return false, write_u32_octal(w, cp, 2)

	case .Octal3:
		write_str(w, `\`) or_return
		return false, write_u32_octal(w, cp, 3)
	}

	return false, .None
}
