#+vet explicit-allocators
package mimir_xml

// Return true iff `b` is an XML 1.0 §2.3 whitespace byte (`S ::= #x20 | #x9 | #xD | #xA`).
@(require_results)
is_xml_whitespace :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

// Return true iff `b` is an ASCII XML 1.0 NameStartChar (`[A-Za-z_:]`).
@(require_results)
is_ascii_name_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == ':'
}

// Return true iff `b` is an ASCII XML 1.0 NameChar (`[A-Za-z0-9._:-]`).
@(require_results)
is_ascii_name_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') ||
		b == '_' ||
		b == '-' ||
		b == '.' ||
		b == ':'
}

// Return true iff Unicode codepoint `cp` is a valid XML 1.0 Fifth Edition §2.2 Char:
// `#x9 | #xA | #xD | [#x20-#xD7FF] | [#xE000-#xFFFD] | [#x10000-#x10FFFF]`.
@(require_results)
is_xml_char :: #force_inline proc "contextless" (cp: rune) -> bool {
	if cp >= 0x20 && cp <= 0xD7FF {
		return true
	}
	if cp == 0x09 || cp == 0x0A || cp == 0x0D {
		return true
	}
	if cp >= 0xE000 && cp <= 0xFFFD {
		return true
	}
	if cp >= 0x10000 && cp <= 0x10FFFF {
		return true
	}
	return false
}

// Return true iff `cp` is a valid XML 1.0 Fifth Edition §2.3 `NameStartChar` (excluding `:` if `allow_colon == false`).
@(require_results)
is_xml_name_start_char :: proc "contextless" (cp: rune, allow_colon: bool = true) -> bool {
	if cp < 0x80 {
		if cp == ':' {
			return allow_colon
		}
		return (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z') || cp == '_'
	}
	if cp <= 0x2FF {
		return (cp >= 0xC0 && cp <= 0xD6) || (cp >= 0xD8 && cp <= 0xF6) || (cp >= 0xF8)
	}
	if cp <= 0x1FFF {
		return (cp >= 0x370 && cp <= 0x37D) || (cp >= 0x37F)
	}
	if cp <= 0x218F {
		return cp == 0x200C || cp == 0x200D || (cp >= 0x2070)
	}
	if cp <= 0xD7FF {
		return (cp >= 0x2C00 && cp <= 0x2FEF) || (cp >= 0x3001)
	}
	if cp <= 0xFFFD {
		return (cp >= 0xF900 && cp <= 0xFDCF) || (cp >= 0xFDF0)
	}
	return cp >= 0x10000 && cp <= 0xEFFFF
}

// Return true iff `cp` is a valid XML 1.0 Fifth Edition §2.3 `NameChar`.
@(require_results)
is_xml_name_char :: proc "contextless" (cp: rune, allow_colon: bool = true) -> bool {
	if cp < 0x80 {
		if cp == ':' {
			return allow_colon
		}
		return (cp >= 'a' && cp <= 'z') ||
			(cp >= 'A' && cp <= 'Z') ||
			(cp >= '0' && cp <= '9') ||
			cp == '_' ||
			cp == '-' ||
			cp == '.'
	}
	if is_xml_name_start_char(cp, allow_colon) {
		return true
	}
	return cp == 0xB7 || (cp >= 0x0300 && cp <= 0x036F) || (cp >= 0x203F && cp <= 0x2040)
}

// Strict RFC 3629 UTF-8 decoder for a single codepoint starting at `src[pos:end]`.
// Rejects overlong encodings, UTF-16 surrogates (U+D800..U+DFFF), codepoints > U+10FFFF,
// lone continuation bytes, and truncated sequences.
// Returns `(codepoint, byte_width, ok)`. On failure `byte_width` is at least 1 when `pos < end`.
@(require_results)
decode_utf8_strict :: proc "contextless" (src: string, pos, end: int) -> (cp: rune, width: int, ok: bool) #no_bounds_check {
	if pos >= end {
		return 0, 0, false
	}
	raw := raw_data(src)
	b0 := raw[pos]
	if b0 < 0x80 {
		return rune(b0), 1, true
	}
	if b0 < 0xC2 {
		// Continuation byte (0x80..0xBF) or overlong 2-byte lead (0xC0, 0xC1).
		return 0, 1, false
	}
	if b0 < 0xE0 {
		if pos + 1 >= end {
			return 0, end - pos, false
		}
		b1 := raw[pos + 1]
		if (b1 & 0xC0) != 0x80 {
			return 0, 1, false
		}
		val := (rune(b0 & 0x1F) << 6) | rune(b1 & 0x3F)
		return val, 2, true
	}
	if b0 < 0xF0 {
		if pos + 2 >= end {
			return 0, end - pos, false
		}
		b1 := raw[pos + 1]
		b2 := raw[pos + 2]
		if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 {
			return 0, 1, false
		}
		// Reject overlong 3-byte (E0 80..9F) and UTF-16 surrogates (ED A0..BF).
		if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) {
			return 0, 1, false
		}
		val := (rune(b0 & 0x0F) << 12) | (rune(b1 & 0x3F) << 6) | rune(b2 & 0x3F)
		return val, 3, true
	}
	if b0 <= 0xF4 {
		if pos + 3 >= end {
			return 0, end - pos, false
		}
		b1 := raw[pos + 1]
		b2 := raw[pos + 2]
		b3 := raw[pos + 3]
		if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 {
			return 0, 1, false
		}
		// Reject overlong 4-byte (F0 80..8F) and > U+10FFFF (F4 90..BF).
		if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) {
			return 0, 1, false
		}
		val := (rune(b0 & 0x07) << 18) | (rune(b1 & 0x3F) << 12) | (rune(b2 & 0x3F) << 6) | rune(b3 & 0x3F)
		return val, 4, true
	}
	return 0, 1, false
}

// Encode a valid Unicode scalar value `cp` into UTF-8 bytes in `buf` and return the byte count (1..4).
@(require_results)
encode_utf8 :: #force_inline proc "contextless" (cp: rune, buf: ^[4]u8) -> int #no_bounds_check {
	u := u32(cp)
	if u < 0x80 {
		buf[0] = u8(u)
		return 1
	}
	if u < 0x800 {
		buf[0] = u8(0xC0 | (u >> 6))
		buf[1] = u8(0x80 | (u & 0x3F))
		return 2
	}
	if u < 0x10000 {
		buf[0] = u8(0xE0 | (u >> 12))
		buf[1] = u8(0x80 | ((u >> 6) & 0x3F))
		buf[2] = u8(0x80 | (u & 0x3F))
		return 3
	}
	buf[0] = u8(0xF0 | (u >> 18))
	buf[1] = u8(0x80 | ((u >> 12) & 0x3F))
	buf[2] = u8(0x80 | ((u >> 6) & 0x3F))
	buf[3] = u8(0x80 | (u & 0x3F))
	return 4
}
