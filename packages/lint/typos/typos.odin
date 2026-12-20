#+vet explicit-allocators
package lint_typos

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import "mimir:span"

// Diagnostic code for typos/no-misspelling (X16001).
DIAG_X_LINT_TYPOS :: diag.Diag_Code(16001)

// Canonical AI-agent-first rule tag emitted on every typo diagnostic.
TYPOS_RULE_TAG :: "typos/no-misspelling"

// Source dialect controlling comment/identifier/string/markup lexical scanning and fix safety.
Source_Dialect :: enum u8 {
	JS,
	TS,
	JSX,
	TSX,
	HTML,
	Svelte,
	Astro,
	CSS,
	Markdown,
	JSON,
	TOML,
	YAML,
	XML,
	Plain,
}

// Configuration for lint_typos. Use DEFAULT_TYPOS_OPTIONS for the default .Warning severity.
Typos_Options :: struct {
	severity:     diag.Severity,
	ignore_words: []string,
}

// Default options: Warning severity and empty ignore list.
DEFAULT_TYPOS_OPTIONS :: Typos_Options{
	severity = .Warning,
}

// Apply the ASCII casing pattern of `original` onto `lower_replacement`, writing into `buf`
// when transformation is needed.
//   - "lenght"  + "length" -> "length"
//   - "Lenght"  + "length" -> "Length"
//   - "LENGHT"  + "length" -> "LENGTH"
//   - "lEnGhT"  + "length" -> "length" (ambiguous mixed case falls back safely to lowercase)
@(require_results)
apply_case_like :: proc "contextless" (
	original: string,
	lower_replacement: string,
	buf: []u8,
) -> string {
	n := len(lower_replacement)
	if n == 0 || len(original) == 0 {
		return lower_replacement
	}

	has_upper := false
	has_lower := false
	first_upper := original[0] >= 'A' && original[0] <= 'Z'
	rest_upper := false

	for i in 0 ..< len(original) {
		#no_bounds_check b := original[i]
		if b >= 'A' && b <= 'Z' {
			has_upper = true
			if i > 0 {
				rest_upper = true
			}
		} else if b >= 'a' && b <= 'z' {
			has_lower = true
		}
	}

	if !has_upper {
		return lower_replacement
	}
	if len(buf) < n {
		return lower_replacement
	}

	if !has_lower {
		// ALL_UPPER -> UPPERCASE replacement
		for i in 0 ..< n {
			#no_bounds_check c := lower_replacement[i]
			if c >= 'a' && c <= 'z' {
				c -= 32
			}
			#no_bounds_check buf[i] = c
		}
		return string(buf[:n])
	}

	if first_upper && !rest_upper {
		// TitleCase -> Capitalize first byte only
		for i in 0 ..< n {
			#no_bounds_check buf[i] = lower_replacement[i]
		}
		#no_bounds_check c0 := buf[0]
		if c0 >= 'a' && c0 <= 'z' {
			#no_bounds_check buf[0] = c0 - 32
		}
		return string(buf[:n])
	}

	// Ambiguous mixed case -> return lowercase replacement unchanged
	return lower_replacement
}

// Scan `src` using dialect-aware, zero-false-positive typo detection and append diagnostics to `bag`.
// Supports reusable per-worker `scratch_arena` (P11) with full aliasing guards; clean files perform
// zero heap or arena allocations.
lint_typos :: proc(
	src: string,
	dialect: Source_Dialect,
	sf: ^source.Source_File,
	opts: Typos_Options = DEFAULT_TYPOS_OPTIONS,
	bag: ^diag.Diag_Bag = nil,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) {
	if bag == nil || len(src) == 0 {
		return
	}
	if uint(len(src)) > uint(span.MAX_SOURCE_LEN) {
		return
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return
	}

	// P11 aliasing guard: only bracket scratch_arena with temp_begin/temp_end when it does not
	// alias the caller's diagnostic bag allocator or fallback allocator.
	use_scratch_temp :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	tmp: arena.Temp
	tmp_alloc := alloc
	if use_scratch_temp {
		tmp = arena.temp_begin(scratch_arena)
		tmp_alloc = arena.allocator(scratch_arena)
	}
	defer if use_scratch_temp {
		arena.temp_end(tmp)
	}

	source_id := sf.id if sf != nil else span.SOURCE_ID_NONE
	base_offset := sf.desc.base_offset if sf != nil else u32(0)

	scanner := _Scanner{
		src          = src,
		bag          = bag,
		tmp_alloc    = tmp_alloc,
		ignore_words = opts.ignore_words,
		source_id    = source_id,
		base_offset  = base_offset,
		severity     = opts.severity,
		direct_push  = bag.owns_cloned_strings,
	}

	defer if scanner.local_inited {
		if len(scanner.local_bag.items) > 0 {
			_ = diag.bag_merge_cloned(bag, &scanner.local_bag)
		}
		if scanner.local_bag.truncated {
			bag.truncated = true
		}
		diag.bag_destroy(&scanner.local_bag)
	}

	_scan_dialect(&scanner, dialect)
}

// --- Internal diagnostic emission (isolated cold path) ---

@(private = "package")
_Fix_Mode :: enum u8 {
	None       = 0,
	Safe       = 1,
	Suggestion = 2,
}

@(private = "package")
_Scanner :: struct {
	src:           string,
	bag:           ^diag.Diag_Bag,
	local_bag:     diag.Diag_Bag,
	tmp_alloc:     mem.Allocator,
	ignore_words:  []string,
	source_id:     span.Source_Id,
	base_offset:   u32,
	severity:      diag.Severity,
	direct_push:   bool,
	local_inited:  bool,
	stopped:       bool,
	// Cached line bounds for O(1) minified-line (>500 B) skip checks.
	line_start:    int,
	line_end:      int,
	line_too_long: bool,
}

@(private = "package")
@(cold)
_emit_typo :: #force_no_inline proc(
	s: ^_Scanner,
	w_start: int,
	w_end: int,
	id_start: int,
	id_end: int,
	correction: string,
	fix_mode: _Fix_Mode,
) {
	if s.stopped {
		return
	}

	original := s.src[w_start:w_end]
	if len(s.ignore_words) > 0 {
		if _is_ignored(s.ignore_words, original) {
			return
		}
		if id_start != w_start || id_end != w_end {
			if _is_ignored(s.ignore_words, s.src[id_start:id_end]) {
				return
			}
		}
	}

	word_span, ok := span.shift(span.from_bounds(u32(w_start), u32(w_end)), s.base_offset)
	if !ok {
		return
	}

	// Stack scratch buffers are safe here because both push targets (s.bag when direct_push,
	// or s.local_bag) have owns_cloned_strings == true, so diag.bag_push synchronously deep-clones
	// all strings before returning.
	repl_storage: [64]u8 = ---
	hint_storage: [160]u8 = ---
	repl_slice := ([^]u8)(rawptr(&repl_storage[0]))[:len(repl_storage)]
	hint_slice := ([^]u8)(rawptr(&hint_storage[0]))[:len(hint_storage)]

	replacement := apply_case_like(original, correction, repl_slice)

	// Format crisp AI-agent-first hint: typo `<original>` should be `<replacement>`
	hint := _format_typo_hint(original, replacement, hint_slice)

	d := diag.Diagnostic{
		span      = word_span,
		source_id = s.source_id,
		code      = DIAG_X_LINT_TYPOS,
		severity  = s.severity,
		tag       = TYPOS_RULE_TAG,
		expected  = replacement,
		found     = original,
		hint      = hint,
	}

	switch fix_mode {
	case .None:
		// Intentionally no autofix (e.g., string literals that external APIs may depend on).
	case .Safe:
		diag.diag_set_fix(&d, diag.Fix_Edit{span = word_span, replacement = replacement}, .Safe)
	case .Suggestion:
		diag.diag_set_fix(&d, diag.Fix_Edit{span = word_span, replacement = replacement}, .Suggestion)
	}

	if s.direct_push {
		diag.bag_push(s.bag, d)
		if s.bag.truncated {
			s.stopped = true
		}
		return
	}

	if !s.local_inited {
		opts := diag.Bag_Options{
			unlimited = s.bag.unlimited,
		}
		if !s.bag.unlimited {
			limit := s.bag.max_diagnostics if s.bag.max_diagnostics > 0 else diag.DEFAULT_MAX_DIAGNOSTICS
			cur := u32(len(s.bag.items))
			if cur >= limit {
				s.bag.truncated = true
				s.stopped = true
				return
			}
			opts.max_diagnostics = limit - cur
		}
		if err := diag.bag_init(&s.local_bag, opts, s.tmp_alloc); err != .None {
			s.bag.truncated = true
			s.stopped = true
			return
		}
		s.local_bag.owns_cloned_strings = true
		s.local_inited = true
	}

	diag.bag_push(&s.local_bag, d)
	if s.local_bag.truncated {
		s.stopped = true
	}
}

@(private = "file")
_format_typo_hint :: proc "contextless" (
	original: string,
	replacement: string,
	buf: []u8,
) -> string {
	PREFIX :: "typo `"
	MIDDLE :: "` should be `"
	SUFFIX :: "`"
	total := len(PREFIX) + len(original) + len(MIDDLE) + len(replacement) + len(SUFFIX)
	if total > len(buf) {
		return ""
	}
	pos := 0
	pos += _copy_bytes(buf[pos:], PREFIX)
	pos += _copy_bytes(buf[pos:], original)
	pos += _copy_bytes(buf[pos:], MIDDLE)
	pos += _copy_bytes(buf[pos:], replacement)
	pos += _copy_bytes(buf[pos:], SUFFIX)
	return string(buf[:pos])
}

@(private = "file")
_copy_bytes :: #force_inline proc "contextless" (dst: []u8, src: string) -> int {
	n := len(src)
	for i in 0 ..< n {
		#no_bounds_check dst[i] = src[i]
	}
	return n
}

@(private = "file")
_is_ignored :: proc "contextless" (ignore_words: []string, word: string) -> bool {
	n := len(word)
	for ig in ignore_words {
		if len(ig) != n {
			continue
		}
		match := true
		for i in 0 ..< n {
			#no_bounds_check a := ig[i]
			#no_bounds_check b := word[i]
			if a >= 'A' && a <= 'Z' {
				a += 32
			}
			if b >= 'A' && b <= 'Z' {
				b += 32
			}
			if a != b {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}
