#+vet explicit-allocators
package syntax

import "base:intrinsics"
import "core:unicode"
import "core:unicode/utf8"

// ECMAScript edition target for dialect-sensitive rules and downstream tooling.
ES_Target :: enum u8 {
	ES2015 = 0,
	ES2016 = 1,
	ES2017 = 2,
	ES2018 = 3,
	ES2019 = 4,
	ES2020 = 5,
	ES2021 = 6,
	ES2022 = 7,
	ES2023 = 8,
	ES2024 = 9,
	ES2025 = 10,
	ES2026 = 11,
	ESNext = 12,
}

#assert(size_of(ES_Target) == 1)

// Special ECMAScript Unicode format-control & line-terminator code points.
CHAR_ZWNJ   :: rune(0x200C) // U+200C ZERO WIDTH NON-JOINER
CHAR_ZWJ    :: rune(0x200D) // U+200D ZERO WIDTH JOINER
CHAR_ZWNBSP :: rune(0xFEFF) // U+FEFF ZERO WIDTH NO-BREAK SPACE (BOM)
CHAR_LS     :: rune(0x2028) // U+2028 LINE SEPARATOR
CHAR_PS     :: rune(0x2029) // U+2029 PARAGRAPH SEPARATOR

// Bit flags stored in ASCII_ID_FLAGS.
ASCII_ID_START_BIT    :: u8(1 << 0)
ASCII_ID_CONTINUE_BIT :: u8(1 << 1)

// Packed ASCII identifier classification table (cache-line aligned).
// Bit 0 (1): ID_START (`a`-`z`, `A`-`Z`, `$`, `_`).
// Bit 1 (2): ID_CONTINUE (`a`-`z`, `A`-`Z`, `$`, `_`, `0`-`9`).
@(rodata, align = 64)
ASCII_ID_FLAGS := [128]u8{
	// 0  1  2  3  4  5  6  7  8  9  A  B  C  D  E  F
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x00
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x10
	0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x20  $ = 3
	2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 0, 0, 0, 0, 0, 0, // 0x30  0-9 = 2
	0, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, // 0x40  A-O = 3
	3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 0, 0, 0, 0, 3, // 0x50  P-Z, _ = 3
	0, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, // 0x60  a-o = 3
	3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 0, 0, 0, 0, 0, // 0x70  p-z = 3
}

// Return true iff b is an ASCII IdentifierStartChar (`A`-`Z`, `a`-`z`, `$`, `_`).
@(require_results)
is_ascii_id_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return b < 128 && (ASCII_ID_FLAGS[b] & ASCII_ID_START_BIT) != 0
}

// Return true iff b is an ASCII IdentifierPartChar (`A`-`Z`, `a`-`z`, `0`-`9`, `$`, `_`).
@(require_results)
is_ascii_id_continue :: #force_inline proc "contextless" (b: u8) -> bool {
	return b < 128 && (ASCII_ID_FLAGS[b] & ASCII_ID_CONTINUE_BIT) != 0
}

// Return true iff r is a valid ECMAScript §12.7 IdentifierStartChar.
@(require_results)
is_id_start :: #force_inline proc "contextless" (r: rune) -> bool {
	if r < 0 {
		return false
	}
	if r < 128 {
		return (ASCII_ID_FLAGS[u8(r)] & ASCII_ID_START_BIT) != 0
	}
	return _is_unicode_id_start(r)
}

// Return true iff r is a valid ECMAScript §12.7 IdentifierPartChar (includes ZWNJ/ZWJ).
@(require_results)
is_id_continue :: #force_inline proc "contextless" (r: rune) -> bool {
	if r < 0 {
		return false
	}
	if r < 128 {
		return (ASCII_ID_FLAGS[u8(r)] & ASCII_ID_CONTINUE_BIT) != 0
	}
	return _is_unicode_id_continue(r)
}

// Return true iff s is a valid non-empty ECMAScript IdentifierName.
// Uses an 8-byte SWAR / 4-byte ASCII fast path with seamless Unicode fallback.
@(require_results)
is_identifier_name :: proc "contextless" (s: string) -> bool {
	raw := transmute([]u8)s
	n := len(raw)
	if n == 0 {
		return false
	}

	b0 := raw[0]
	i := 0

	if intrinsics.likely(b0 < 0x80) {
		if (ASCII_ID_FLAGS[b0] & ASCII_ID_START_BIT) == 0 {
			return false
		}
		i = 1

		for i + 8 <= n {
			w := intrinsics.unaligned_load((^u64)(raw_data(raw[i:])))
			if (w & 0x8080_8080_8080_8080) != 0 {
				break
			}
			bytes := transmute([8]u8)w
			#unroll for k in 0 ..< 8 {
				if (ASCII_ID_FLAGS[bytes[k]] & ASCII_ID_CONTINUE_BIT) == 0 {
					return false
				}
			}
			i += 8
		}

		if i + 4 <= n {
			w := intrinsics.unaligned_load((^u32)(raw_data(raw[i:])))
			if (w & 0x8080_8080) == 0 {
				bytes := transmute([4]u8)w
				#unroll for k in 0 ..< 4 {
					if (ASCII_ID_FLAGS[bytes[k]] & ASCII_ID_CONTINUE_BIT) == 0 {
						return false
					}
				}
				i += 4
			}
		}

		for i < n {
			b := raw[i]
			if b >= 0x80 {
				break
			}
			if (ASCII_ID_FLAGS[b] & ASCII_ID_CONTINUE_BIT) == 0 {
				return false
			}
			i += 1
		}

		if i == n {
			return true
		}
	} else {
		r, width := utf8.decode_rune_in_string(s)
		if !_is_unicode_id_start(r) {
			return false
		}
		i = width
	}

	for i < n {
		r, width := utf8.decode_rune_in_string(s[i:])
		if !is_id_continue(r) {
			return false
		}
		i += width
	}
	return true
}

// Return true iff r is a regular ECMAScript line terminator (LF or CR).
@(require_results)
is_regular_line_terminator :: #force_inline proc "contextless" (r: rune) -> bool {
	return r == '\n' || r == '\r'
}

// Return true iff r is an irregular ECMAScript line terminator (U+2028 LS or U+2029 PS).
@(require_results)
is_irregular_line_terminator :: #force_inline proc "contextless" (r: rune) -> bool {
	return r == CHAR_LS || r == CHAR_PS
}

// Return true iff r is any ECMAScript §12.3 LineTerminator (LF, CR, U+2028, U+2029).
@(require_results)
is_line_terminator :: #force_inline proc "contextless" (r: rune) -> bool {
	return r == '\n' || r == '\r' || r == CHAR_LS || r == CHAR_PS
}

// Return true iff r is an ECMAScript §12.2 WhiteSpace character
// (TAB, VT, FF, SP, NBSP, ZWNBSP/BOM, and Unicode Space_Separator Zs).
@(require_results)
is_white_space :: #force_inline proc "contextless" (r: rune) -> bool {
	if r < 0 {
		return false
	}
	if intrinsics.likely(r < 0x80) {
		return r == ' ' || r == '\t' || r == '\v' || r == '\f'
	}
	return r == 0x00A0 || r == CHAR_ZWNBSP || _in_unicode_range(r, unicode.zs_ranges)
}

// Return true iff s is an ECMAScript §12.7.2 ReservedWord.
@(require_results)
is_reserved_keyword :: proc "contextless" (s: string) -> bool {
	switch s {
	case "await",
	     "break",
	     "case",
	     "catch",
	     "class",
	     "const",
	     "continue",
	     "debugger",
	     "default",
	     "delete",
	     "do",
	     "else",
	     "enum",
	     "export",
	     "extends",
	     "false",
	     "finally",
	     "for",
	     "function",
	     "if",
	     "import",
	     "in",
	     "instanceof",
	     "new",
	     "null",
	     "return",
	     "super",
	     "switch",
	     "this",
	     "throw",
	     "true",
	     "try",
	     "typeof",
	     "var",
	     "void",
	     "while",
	     "with",
	     "yield":
		return true
	}
	return false
}

// Return true iff s is a strict-mode reserved keyword (strict contextual / future reserved word).
@(require_results)
is_strict_reserved_keyword :: proc "contextless" (s: string) -> bool {
	switch s {
	case "implements",
	     "interface",
	     "let",
	     "package",
	     "private",
	     "protected",
	     "public",
	     "static":
		return true
	}
	return false
}

// Return true iff s is an ECMAScript or TypeScript contextual keyword.
@(require_results)
is_contextual_keyword :: proc "contextless" (s: string) -> bool {
	switch s {
	case "abstract",
	     "accessor",
	     "any",
	     "as",
	     "assert",
	     "asserts",
	     "async",
	     "bigint",
	     "boolean",
	     "constructor",
	     "declare",
	     "defer",
	     "from",
	     "get",
	     "global",
	     "infer",
	     "intrinsic",
	     "is",
	     "keyof",
	     "meta",
	     "module",
	     "namespace",
	     "never",
	     "number",
	     "object",
	     "of",
	     "out",
	     "override",
	     "readonly",
	     "require",
	     "satisfies",
	     "set",
	     "source",
	     "string",
	     "symbol",
	     "target",
	     "type",
	     "undefined",
	     "unique",
	     "unknown",
	     "using":
		return true
	}
	return false
}

// Return true iff s is one of the ECMAScript built-in global value properties
// (`Infinity`, `NaN`, `globalThis`, `undefined`).
@(require_results)
is_global_object :: proc "contextless" (s: string) -> bool {
	switch s {
	case "Infinity", "NaN", "globalThis", "undefined":
		return true
	}
	return false
}

// Contextless Unicode UAX #31 ID_Start check for non-ASCII runes (r >= 128).
// Covers Lu, Ll, Lt, Lm, Lo, Nl + Other_ID_Start, excluding Pattern_Syntax (U+2E2F).
@(private = "file", require_results)
_is_unicode_id_start :: proc "contextless" (r: rune) -> bool {
	if r == 0x2E2F {
		return false
	}
	if _in_unicode_range(r, unicode.ll_ranges) ||
	   _in_unicode_range(r, unicode.lu_ranges) ||
	   _in_unicode_range(r, unicode.lo_ranges) ||
	   _in_unicode_range(r, unicode.lm_ranges) ||
	   _in_unicode_range(r, unicode.lt_ranges) ||
	   _in_unicode_range(r, unicode.nl_ranges) {
		return true
	}
	// Unicode PropList.txt Other_ID_Start
	switch r {
	case 0x1885, 0x1886, 0x2118, 0x212E, 0x309B, 0x309C:
		return true
	}
	return false
}

// Contextless Unicode UAX #31 ID_Continue + ECMAScript ZWNJ/ZWJ check for non-ASCII runes (r >= 128).
// Covers ID_Start + Mn, Mc, Nd, Pc + Other_ID_Continue + U+200C/U+200D, excluding Pattern_Syntax (U+2E2F).
@(private = "file", require_results)
_is_unicode_id_continue :: proc "contextless" (r: rune) -> bool {
	if r == CHAR_ZWNJ || r == CHAR_ZWJ {
		return true
	}
	if r == 0x2E2F {
		return false
	}
	if _is_unicode_id_start(r) {
		return true
	}
	if _in_unicode_range(r, unicode.mn_ranges) ||
	   _in_unicode_range(r, unicode.mc_ranges) ||
	   _in_unicode_range(r, unicode.nd_ranges) ||
	   _in_unicode_range(r, unicode.pc_ranges) {
		return true
	}
	// Unicode PropList.txt Other_ID_Continue
	switch r {
	case 0x00B7, 0x0387, 0x1369 ..= 0x1371, 0x19DA, 0x30FB, 0xFF65:
		return true
	}
	return false
}

// Contextless binary search helper mirroring core:unicode.in_range without runtime bounds context.
@(private = "file", require_results)
_bsearch :: proc "contextless" (key: $T, table: []T, count, stride: int) -> int #no_bounds_check {
	n := count
	t := 0
	for n > 1 {
		m := n / 2
		p := t + m * stride
		if key >= table[p] {
			t = p
			n -= m
		} else {
			n = m
		}
	}
	if n != 0 && key >= table[t] {
		return t
	}
	return -1
}

@(private = "file", require_results)
_in_unicode_range :: proc "contextless" (r: rune, rng: unicode.Range) -> bool #no_bounds_check {
	if r < 0 {
		return false
	}
	if r <= 0xFFFF {
		r16 := u16(r)
		if n := len(rng.ranges_16); n > 0 {
			idx := _bsearch(r16, rng.ranges_16, n / 2, 2)
			if idx >= 0 && rng.ranges_16[idx] <= r16 && r16 <= rng.ranges_16[idx + 1] {
				return true
			}
		}
		if n := len(rng.single_16); n > 0 {
			idx := _bsearch(r16, rng.single_16, n, 1)
			if idx >= 0 && rng.single_16[idx] == r16 {
				return true
			}
		}
		return false
	}

	r32 := i32(r)
	if n := len(rng.ranges_32); n > 0 {
		idx := _bsearch(r32, rng.ranges_32, n / 2, 2)
		if idx >= 0 && rng.ranges_32[idx] <= r32 && r32 <= rng.ranges_32[idx + 1] {
			return true
		}
	}
	if n := len(rng.single_32); n > 0 {
		idx := _bsearch(r32, rng.single_32, n, 1)
		if idx >= 0 && rng.single_32[idx] == r32 {
			return true
		}
	}
	return false
}
