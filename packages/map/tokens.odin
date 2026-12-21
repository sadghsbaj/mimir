#+vet explicit-allocators
package mimir_map

import "core:mem"
import "core:strings"

// Maximum token count accepted from a user FTS5 query to guard against pathological inputs.
@(private = "file")
_MAX_FTS5_QUERY_TOKENS :: 32

@(private = "file", require_results)
_is_ascii_upper :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= 'A' && b <= 'Z'
}

@(private = "file", require_results)
_is_ascii_lower :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= 'a' && b <= 'z'
}

@(private = "file", require_results)
_is_ascii_digit :: #force_inline proc "contextless" (b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private = "file", require_results)
_is_token_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return _is_ascii_lower(b) || _is_ascii_upper(b) || _is_ascii_digit(b) || b >= 0x80
}

@(private = "file", require_results)
_ascii_to_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

// Appends lowercase identifier/word tokens split on punctuation, underscores, hyphens,
// slashes, and camelCase/PascalCase boundaries into `out`.
// Examples:
//   "parseUserConfig" -> ["parse", "user", "config"]
//   "HTTPServer"      -> ["http", "server"]
//   "foo-bar_baz"     -> ["foo", "bar", "baz"]
//   "std::vec"        -> ["std", "vec"]
@(private = "package")
_append_split_tokens :: proc(
	b: ^strings.Builder,
	input: string,
	also_emit_whole: bool,
	max_tokens: int = 0,
	count: ^int = nil,
) {
	if len(input) == 0 {
		return
	}

	n := len(input)
	i := 0
	for i < n {
		// Skip separators (anything not alphanumeric / UTF-8 non-ASCII).
		for i < n && !_is_token_char(input[i]) {
			i += 1
		}
		if i >= n {
			break
		}

		// Find contiguous alphanumeric/UTF-8 run (a single word before camelCase splitting).
		word_start := i
		for i < n && _is_token_char(input[i]) {
			i += 1
		}
		word := input[word_start:i]

		// Split camelCase / PascalCase within `word`.
		parts := 0
		seg_start := 0
		for j := 0; j < len(word); j += 1 {
			split_here := false
			if j > seg_start {
				prev := word[j - 1]
				cur := word[j]
				if _is_ascii_upper(cur) {
					if _is_ascii_lower(prev) || _is_ascii_digit(prev) {
						// fooBar, v2Api -> split before 'B'/'A'
						split_here = true
					} else if _is_ascii_upper(prev) && j + 1 < len(word) && _is_ascii_lower(word[j + 1]) {
						// HTTPServer -> split before 'S'
						split_here = true
					}
				} else if _is_ascii_digit(cur) && (_is_ascii_lower(prev) || _is_ascii_upper(prev)) {
					// Keep digit attached to short prefix like `v2`, split if alpha run >= 2.
					if j - seg_start >= 2 {
						split_here = true
					}
				}
			}

			if split_here {
				if max_tokens > 0 && count != nil && count^ >= max_tokens {
					return
				}
				_emit_lower_token(b, word[seg_start:j])
				if count != nil {
					count^ += 1
				}
				parts += 1
				seg_start = j
			}
		}

		if seg_start < len(word) {
			if max_tokens > 0 && count != nil && count^ >= max_tokens {
				return
			}
			_emit_lower_token(b, word[seg_start:])
			if count != nil {
				count^ += 1
			}
			parts += 1
		}

		// Also emit the unsplit lowercase word when camelCase split it so exact-word queries rank tightly.
		if also_emit_whole && parts > 1 {
			if max_tokens == 0 || count == nil || count^ < max_tokens {
				_emit_lower_token(b, word)
				if count != nil {
					count^ += 1
				}
			}
		}
	}
}

@(private = "file")
_emit_lower_token :: proc(b: ^strings.Builder, tok: string) {
	if len(tok) == 0 {
		return
	}
	if strings.builder_len(b^) > 0 {
		_ = strings.write_byte(b, ' ')
	}
	for i in 0 ..< len(tok) {
		_ = strings.write_byte(b, _ascii_to_lower(tok[i]))
	}
}

// Builds normalized space-separated lowercase FTS5 `search_tokens` from a symbol's
// `name`, `qualname`, `doc`, and `rel_path`.
@(require_results)
build_search_tokens :: proc(
	name: string,
	qualname: string,
	doc: string,
	rel_path: string,
	alloc: mem.Allocator,
) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(name) * 2 + len(qualname) + len(doc) + len(rel_path) + 16, alloc)

	_append_split_tokens(&b, name, true)
	if qualname != name && len(qualname) > 0 {
		_append_split_tokens(&b, qualname, true)
	}
	if len(doc) > 0 {
		_append_split_tokens(&b, doc, false)
	}
	if len(rel_path) > 0 {
		_append_split_tokens(&b, rel_path, false)
	}

	if strings.builder_len(b) == 0 {
		strings.builder_destroy(&b)
		return ""
	}
	return strings.to_string(b)
}

// Red-Team B8: Safely compiles an arbitrary user query string into a valid FTS5 MATCH expression.
// - Uses the exact same identifier/word splitter as `build_search_tokens`.
// - Quotes every token (`"tok"` or `"tok"*`), escaping internal `"` as `""`.
// - Returns `("", false)` when 0 tokens remain so callers fall back to parameterized `LIKE`.
// - NEVER crashes or produces FTS5 syntax errors on `foo-bar`, `std::vec`, `NOT`, `a*b`, `"unclosed`, etc.
@(require_results)
compile_fts5_query :: proc(raw_query: string, alloc: mem.Allocator) -> (fts_query: string, ok: bool) {
	if len(raw_query) == 0 {
		return "", false
	}

	// Stage 1: split raw query using identical tokenizer.
	split_b: strings.Builder
	strings.builder_init_len_cap(&split_b, 0, len(raw_query) + 16, alloc)
	defer strings.builder_destroy(&split_b)

	tok_count := 0
	_append_split_tokens(&split_b, raw_query, false, _MAX_FTS5_QUERY_TOKENS, &tok_count)
	split_str := strings.to_string(split_b)
	if len(split_str) == 0 || tok_count == 0 {
		return "", false
	}

	// Stage 2: quote every token safely for FTS5 (`"tok1" "tok2"*`).
	out: strings.Builder
	strings.builder_init_len_cap(&out, 0, len(split_str) + tok_count * 4 + 4, alloc)

	pos := 0
	emitted := 0
	for pos < len(split_str) {
		for pos < len(split_str) && split_str[pos] == ' ' {
			pos += 1
		}
		if pos >= len(split_str) {
			break
		}
		start := pos
		for pos < len(split_str) && split_str[pos] != ' ' {
			pos += 1
		}
		tok := split_str[start:pos]
		if len(tok) == 0 {
			continue
		}

		if emitted > 0 {
			_ = strings.write_byte(&out, ' ')
		}
		_ = strings.write_byte(&out, '"')
		for i in 0 ..< len(tok) {
			ch := tok[i]
			if ch == '"' {
				_ = strings.write_string(&out, `""`)
			} else {
				_ = strings.write_byte(&out, ch)
			}
		}
		_ = strings.write_byte(&out, '"')
		// Enable prefix match on multi-char tokens (or single trailing token).
		if len(tok) >= 2 || pos >= len(split_str) {
			_ = strings.write_byte(&out, '*')
		}
		emitted += 1
	}

	if emitted == 0 {
		strings.builder_destroy(&out)
		return "", false
	}
	return strings.to_string(out), true
}
