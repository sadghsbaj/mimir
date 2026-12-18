#+vet explicit-allocators
package mimir_html

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// WHATWG §13.2.5.72-80 character reference parse error flags.
Entity_Error :: enum u8 {
	Missing_Semicolon              = 0,
	Unknown_Named                  = 1,
	Absence_Of_Digits              = 2,
	Null_Char_Ref                  = 3,
	Char_Ref_Outside_Unicode_Range = 4,
	Surrogate_Char_Ref             = 5,
	Noncharacter_Char_Ref          = 6,
	Control_Char_Ref               = 7,
}

Entity_Errors :: bit_set[Entity_Error; u16]

// Result of decoding a single HTML5 character reference starting immediately after `'&'`.
Entity_Decode_Result :: struct {
	matched:   bool,          // True iff a character reference decoded into replacement UTF-8
	consumed:  int,           // Number of bytes consumed after `'&'`
	named_val: string,        // Non-empty when matched a named entity (points into @(rodata) table)
	num_buf:   [4]u8,         // UTF-8 bytes when matched a numeric entity
	num_len:   u8,            // Length in num_buf (1..4) when matched a numeric entity
	errors:    Entity_Errors, // WHATWG parse error flags encountered
}

// Return the decoded UTF-8 slice for a matched Entity_Decode_Result.
@(require_results)
entity_result_string :: #force_inline proc "contextless" (res: ^Entity_Decode_Result) -> string {
	if len(res.named_val) > 0 {
		return res.named_val
	}
	return string(res.num_buf[:res.num_len])
}

// Return true iff code point `cp` is a Unicode noncharacter per WHATWG Infra.
@(require_results)
is_unicode_noncharacter :: #force_inline proc "contextless" (cp: u32) -> bool {
	if cp >= 0xFDD0 && cp <= 0xFDEF {
		return true
	}
	return (cp & 0xFFFE) == 0xFFFE && cp <= 0x10FFFF
}

// Return true iff code point `cp` triggers a WHATWG `control-character-reference` parse error.
@(require_results)
is_control_char_ref :: #force_inline proc "contextless" (cp: u32) -> bool {
	if cp == 0x0D {
		return true
	}
	if cp >= 0x01 && cp <= 0x1F {
		return cp != 0x09 && cp != 0x0A && cp != 0x0C
	}
	return cp >= 0x7F && cp <= 0x9F
}

// Binary search for exact entity `name` inside `HTML5_ENTITIES[lo:hi]`.
@(private = "file", require_results)
lookup_entity_in_bucket :: proc "contextless" (name: string, lo, hi: int) -> (Html_Entity_Entry, bool) #no_bounds_check {
	l := lo
	r := hi
	for l < r {
		mid := l + (r - l) / 2
		cand := HTML5_ENTITIES[mid].name
		if cand == name {
			return HTML5_ENTITIES[mid], true
		}
		if cand < name {
			l = mid + 1
		} else {
			r = mid
		}
	}
	return {}, false
}

// Decode a single HTML5 character reference starting at `pos` (the byte immediately AFTER `'&'`).
// Follows WHATWG §13.2.5.72-80 longest-prefix matching, attribute-value semicolon rules,
// numeric decimal/hex parsing with overflow clamping, NUL/surrogate/noncharacter/control checks,
// and Windows-1252 C1 remapping (0x80..=0x9F).
@(require_results)
decode_char_ref :: proc "contextless" (src: string, pos, end: int, in_attr: bool) -> Entity_Decode_Result #no_bounds_check {
	res: Entity_Decode_Result
	if pos >= end {
		return res
	}

	b0 := src[pos]

	// Numeric character reference: `&#...` or `&#x...` / `&#X...`
	if b0 == '#' {
		i := pos + 1
		is_hex := false
		if i < end && (src[i] == 'x' || src[i] == 'X') {
			is_hex = true
			i += 1
		}

		has_digits := false
		code: u32 = 0
		if is_hex {
			for i < end {
				c := src[i]
				val: u32
				if c >= '0' && c <= '9' {
					val = u32(c - '0')
				} else if c >= 'a' && c <= 'f' {
					val = u32(c - 'a' + 10)
				} else if c >= 'A' && c <= 'F' {
					val = u32(c - 'A' + 10)
				} else {
					break
				}
				has_digits = true
				if code <= 0x10FFFF {
					code = code * 16 + val
				}
				i += 1
			}
		} else {
			for i < end {
				c := src[i]
				if c < '0' || c > '9' {
					break
				}
				has_digits = true
				if code <= 0x10FFFF {
					code = code * 10 + u32(c - '0')
				}
				i += 1
			}
		}

		if !has_digits {
			res.errors += {.Absence_Of_Digits}
			// Reconsume current byte; the '&', '#', and optional 'x'/'X' are flushed literally.
			res.consumed = i - pos
			return res
		}

		if i < end && src[i] == ';' {
			i += 1
		} else {
			res.errors += {.Missing_Semicolon}
		}

		// WHATWG §13.2.5.80 Numeric character reference end state.
		if code == 0 {
			res.errors += {.Null_Char_Ref}
			code = 0xFFFD
		} else if code > 0x10FFFF {
			res.errors += {.Char_Ref_Outside_Unicode_Range}
			code = 0xFFFD
		} else if code >= 0xD800 && code <= 0xDFFF {
			res.errors += {.Surrogate_Char_Ref}
			code = 0xFFFD
		} else if is_unicode_noncharacter(code) {
			res.errors += {.Noncharacter_Char_Ref}
		} else if is_control_char_ref(code) {
			res.errors += {.Control_Char_Ref}
			if code >= 0x80 && code <= 0x9F {
				code = u32(WINDOWS_1252_C1_REMAP[code - 0x80])
			}
		}

		enc, enc_len := utf8.encode_rune(rune(code))
		res.num_buf = enc
		res.num_len = u8(enc_len)
		res.matched = true
		res.consumed = i - pos
		return res
	}

	// Named character reference or ambiguous ampersand: starts with ASCII alphanumeric.
	if !is_ascii_alnum(b0) {
		return res
	}

	// Scan the full ASCII alphanumeric run starting at `pos`.
	alnum_end := pos
	for alnum_end < end && is_ascii_alnum(src[alnum_end]) {
		alnum_end += 1
	}
	alnum_len := alnum_end - pos

	// Attempt longest-prefix lookup only when starting with ASCII alpha.
	if is_ascii_alpha(b0) {
		bucket := int(b0 - 'A') if b0 <= 'Z' else 26 + int(b0 - 'a')
		lo := int(ENTITY_BUCKET_INDEX[bucket])
		hi := int(ENTITY_BUCKET_INDEX[bucket + 1])

		// Step 1: Exact match terminated by `;` (guaranteed longest possible match).
		if alnum_len <= MAX_ENTITY_NAME_LEN && alnum_end < end && src[alnum_end] == ';' {
			if entry, ok := lookup_entity_in_bucket(src[pos:alnum_end], lo, hi); ok {
				res.matched = true
				res.consumed = alnum_len + 1
				res.named_val = entry.value
				return res
			}
		}

		// Step 2: Longest legacy HTML4 prefix match without semicolon (max length 6).
		max_k := min(alnum_len, MAX_LEGACY_ENTITY_LEN)
		for k := max_k; k >= 2; k -= 1 {
			if entry, ok := lookup_entity_in_bucket(src[pos:pos + k], lo, hi); ok {
				if (entry.flags & ENTITY_ALLOW_NO_SEMI) != 0 {
					next_idx := pos + k
					if in_attr && next_idx < end {
						nb := src[next_idx]
						if nb == '=' || is_ascii_alnum(nb) {
							// WHATWG §13.2.5.73 historical attribute-value rule: flush literally, no error.
							res.matched = false
							res.consumed = k
							return res
						}
					}
					res.matched = true
					res.consumed = k
					res.named_val = entry.value
					res.errors += {.Missing_Semicolon}
					return res
				}
			}
		}
	}

	// Ambiguous ampersand state (§13.2.5.74): consume alnums literally; emit error if followed by `;`.
	if alnum_end < end && src[alnum_end] == ';' {
		res.errors += {.Unknown_Named}
	}
	res.matched = false
	res.consumed = alnum_len
	return res
}

// Decode all HTML5 character references (and normalize CRLF/CR to LF) in `raw` into `allocator`.
// Zero-copy fast path: returns `(raw, false, .None)` without allocating when `raw` has no `'&'` and no `'\r'`.
@(require_results)
decode_html_entities :: proc(
	raw: string,
	in_attr: bool,
	allocator: mem.Allocator,
) -> (decoded: string, had_entities: bool, err: mem.Allocator_Error) #no_bounds_check {
	n := len(raw)
	if n == 0 {
		return raw, false, .None
	}

	// Fast check for '&' or '\r' using SIMD text/attr scan.
	first := -1
	i := 0
	for i < n {
		b := raw[i]
		if b == '&' || b == '\r' {
			first = i
			break
		}
		i += 1
	}
	if first < 0 {
		return raw, false, .None
	}

	sb, sb_err := strings.builder_make_len_cap(0, n, allocator)
	if sb_err != .None {
		return raw, false, sb_err
	}
	ok := false
	defer if !ok {
		strings.builder_destroy(&sb)
	}

	if first > 0 {
		_, werr := strings.write_string(&sb, raw[:first])
		if werr != .None {
			return raw, false, .Out_Of_Memory
		}
	}

	pos := first
	for pos < n {
		b := raw[pos]
		if b == '\r' {
			if pos + 1 < n && raw[pos + 1] == '\n' {
				pos += 2
			} else {
				pos += 1
			}
			_, werr := strings.write_byte(&sb, '\n')
			if werr != .None {
				return raw, false, .Out_Of_Memory
			}
			continue
		}
		if b == '&' {
			res := decode_char_ref(raw, pos + 1, n, in_attr)
			if res.matched {
				had_entities = true
				_, werr := strings.write_string(&sb, entity_result_string(&res))
				if werr != .None {
					return raw, false, .Out_Of_Memory
				}
				pos += 1 + res.consumed
				continue
			}
			// Unmatched ampersand: flush '&' + consumed literal bytes.
			end_lit := pos + 1 + res.consumed
			_, werr := strings.write_string(&sb, raw[pos:end_lit])
			if werr != .None {
				return raw, false, .Out_Of_Memory
			}
			pos = end_lit
			continue
		}
		run_start := pos
		pos += 1
		for pos < n && raw[pos] != '&' && raw[pos] != '\r' {
			pos += 1
		}
		_, werr := strings.write_string(&sb, raw[run_start:pos])
		if werr != .None {
			return raw, false, .Out_Of_Memory
		}
	}

	ok = true
	return strings.to_string(sb), had_entities, .None
}
