#+vet explicit-allocators
package mimir_workspace

import "core:mem"
import "core:strings"

MAX_GLOB_BRACE_DEPTH :: 4
MAX_GLOB_BRACE_EXPANSIONS :: 64

@(private = "file")
_GLOB_STACK_BUF_SIZE :: 4096

@(private = "package")
_Trailing_Dstar_Mode :: enum u8 {
	Exact = 0,
	Dir_Or_Descendant,
	Strict_Descendant,
}

@(private = "file")
_Compiled_Glob :: struct {
	pattern:              string,
	prefix_before_star:   string,
	dir_only:             bool,
	ends_with_dstar:      bool,
	ends_with_dstar_star: bool,
	has_wildcard:         bool,
}

// Pre-validated, brace-expanded collection of glob patterns with early directory pruning support.
Glob_Set :: struct {
	entries:   []_Compiled_Glob,
	allocator: mem.Allocator,
}

// Validates a glob pattern. Rejects empty patterns, NUL bytes, unclosed `[` or `{`,
// unmatched `}`, invalid `[a-z]` ranges, dangling escapes, and excessive brace nesting/expansion.
@(require_results)
validate_glob :: proc "contextless" (pattern: string) -> (ok: bool, reason: string) {
	if len(pattern) == 0 {
		return false, "empty glob pattern"
	}
	_, _, valid, err := _validate_brace_seq(pattern, 0, 0, false)
	return valid, err
}

// Non-backtracking (zero ReDoS) glob matcher over `/`-normalized relative paths.
// Supports `*`, `**`, `?`, `[abc]`/`[!abc]`/`[^abc]`/`[a-z]`, escapes, and bounded `{a,b}` alternation.
@(require_results)
glob_match :: proc "contextless" (pattern: string, rel_path: string) -> bool {
	if len(pattern) == 0 || len(rel_path) == 0 {
		return false
	}
	ok, _ := validate_glob(pattern)
	if !ok {
		return false
	}

	if !_has_unescaped_brace(pattern) {
		return _match_path_segments(pattern, rel_path, .Exact)
	}

	buf: [_GLOB_STACK_BUF_SIZE]u8 = ---
	tail: [MAX_GLOB_BRACE_DEPTH + 1]string
	expanded := 0
	return _expand_and_match(pattern, rel_path, buf[:], 0, &tail, 0, &expanded)
}

// Compiles and brace-expands `patterns` into a `Glob_Set`.
// Returns `(set, false)` with zero leaks if any pattern is invalid or allocation fails.
@(require_results)
glob_set_init :: proc(patterns: []string, alloc: mem.Allocator) -> (Glob_Set, bool) {
	if len(patterns) == 0 {
		return Glob_Set{allocator = alloc}, true
	}

	// Validate all patterns upfront before allocating.
	for pat in patterns {
		if ok, _ := validate_glob(pat); !ok {
			return {}, false
		}
	}

	entries, make_err := make([dynamic]_Compiled_Glob, 0, len(patterns), alloc)
	if make_err != .None {
		return {}, false
	}

	success := false
	defer if !success {
		for e in entries {
			delete(e.pattern, alloc)
		}
		delete(entries)
	}

	buf: [_GLOB_STACK_BUF_SIZE]u8 = ---
	tail: [MAX_GLOB_BRACE_DEPTH + 1]string

	for pat in patterns {
		if !_has_unescaped_brace(pat) {
			if !_append_compiled_glob(&entries, pat, alloc) {
				return {}, false
			}
			continue
		}

		expanded := 0
		if !_expand_and_collect(pat, buf[:], 0, &tail, 0, &expanded, &entries, alloc) {
			return {}, false
		}
	}

	success = true
	return Glob_Set{
		entries   = entries[:],
		allocator = alloc,
	}, true
}

// Frees all resources owned by `gs` and zeroes `gs^`.
glob_set_destroy :: proc(gs: ^Glob_Set) {
	if gs == nil {
		return
	}
	if len(gs.entries) > 0 {
		for e in gs.entries {
			delete(e.pattern, gs.allocator)
		}
		delete(gs.entries, gs.allocator)
	}
	gs^ = {}
}

// Returns true iff `rel_path` matches at least one pattern in `gs`.
@(require_results)
glob_set_matches :: proc "contextless" (gs: ^Glob_Set, rel_path: string, is_dir: bool = false) -> bool {
	if gs == nil || len(gs.entries) == 0 || len(rel_path) == 0 {
		return false
	}
	for e in gs.entries {
		if e.dir_only {
			mode: _Trailing_Dstar_Mode = .Dir_Or_Descendant if is_dir else .Strict_Descendant
			if _match_path_segments(e.pattern, rel_path, mode) {
				return true
			}
		} else {
			if _match_path_segments(e.pattern, rel_path, .Exact) {
				return true
			}
		}
	}
	return false
}

// Returns true iff `gs` guarantees that every descendant inside `rel_dir` is matched,
// allowing the directory walker to prune `rel_dir` without opening or recursing into it.
// Handles patterns such as `node_modules/**`, `**/dist/**`, `dist/**/*`, `dist/`, `.git/**`, and `node_modules`.
@(require_results)
glob_set_can_prune_dir :: proc "contextless" (gs: ^Glob_Set, rel_dir: string) -> bool {
	if gs == nil || len(gs.entries) == 0 || len(rel_dir) == 0 {
		return false
	}
	for e in gs.entries {
		if e.ends_with_dstar {
			if _match_path_segments(e.pattern, rel_dir, .Exact) {
				return true
			}
		} else if e.ends_with_dstar_star {
			if _match_path_segments(e.prefix_before_star, rel_dir, .Exact) {
				return true
			}
		} else if e.dir_only {
			if _match_path_segments(e.pattern, rel_dir, .Dir_Or_Descendant) {
				return true
			}
		} else if !e.has_wildcard {
			if _match_path_segments(e.pattern, rel_dir, .Exact) {
				return true
			}
		}
	}
	return false
}

// Returns true iff at least one pattern in `gs` could match a descendant file inside `rel_dir`,
// enabling sound early directory pruning for `[workspace].include` globs.
// Soundness invariant: NEVER returns false if any descendant path under `rel_dir` could match `gs`.
@(require_results)
glob_set_can_enter_dir :: proc "contextless" (gs: ^Glob_Set, rel_dir: string) -> bool {
	if gs == nil || len(gs.entries) == 0 || len(rel_dir) == 0 {
		return true
	}
	if _, _, has_first_dir := _next_segment(rel_dir, 0); !has_first_dir {
		return true
	}
	for e in gs.entries {
		if _compiled_glob_can_enter_dir(e, rel_dir) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_seg_contains_dstar :: proc "contextless" (seg: string) -> bool {
	for i := 0; i + 1 < len(seg); i += 1 {
		if seg[i] == '*' && seg[i + 1] == '*' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_compiled_glob_can_enter_dir :: proc "contextless" (e: _Compiled_Glob, rel_dir: string) -> bool {
	pat_pos := 0
	dir_pos := 0

	for {
		dir_seg, dir_next, has_dir := _next_segment(rel_dir, dir_pos)
		pat_seg, pat_next, has_pat := _next_segment(e.pattern, pat_pos)

		if !has_dir {
			return has_pat || e.dir_only
		}
		if !has_pat {
			return e.dir_only
		}
		if pat_seg == "**" || _seg_contains_dstar(pat_seg) {
			return true
		}
		if !_match_segment(pat_seg, dir_seg) {
			return false
		}

		dir_pos = dir_next
		pat_pos = pat_next
	}
}

// =============================================================================
// Package-Private Non-Backtracking Matching Primitives (shared with gitignore)
// =============================================================================

// Validates a glob pattern that treats `{` and `}` as literal characters (gitignore semantics).
@(private = "package", require_results)
_validate_glob_no_braces :: proc "contextless" (pattern: string) -> (ok: bool, reason: string) {
	if len(pattern) == 0 {
		return false, "empty glob pattern"
	}
	i := 0
	n := len(pattern)
	for i < n {
		b := pattern[i]
		if b == 0 {
			return false, "glob pattern contains NUL byte"
		}
		if b == '\\' {
			if i + 1 >= n {
				return false, "trailing escape backslash"
			}
			if pattern[i + 1] == 0 {
				return false, "glob pattern contains NUL byte"
			}
			i += 2
		} else if b == '[' {
			next_i, cls_ok, cls_reason := _validate_char_class(pattern, i)
			if !cls_ok {
				return false, cls_reason
			}
			i = next_i
		} else {
			i += 1
		}
	}
	return true, ""
}

// Zero-allocation, O(P*S) worst-case (non-exponential) segment matcher supporting `**`.
// Operates directly on byte offsets with O(1) stack space so arbitrarily deep paths never truncate.
@(private = "package", require_results)
_match_path_segments :: proc "contextless" (
	pat: string,
	path: string,
	mode: _Trailing_Dstar_Mode = .Exact,
) -> bool {
	if len(pat) == 0 || len(path) == 0 {
		return false
	}

	// Ensure both pattern and path contain at least one non-empty normalized segment.
	if _, _, has_first_pat := _next_segment(pat, 0); !has_first_pat {
		return false
	}
	if _, _, has_first_path := _next_segment(path, 0); !has_first_path {
		return false
	}

	pat_pos := 0
	path_pos := 0
	dstar_pat_pos := -1
	dstar_path_pos := -1

	for {
		path_seg, path_next, has_path := _next_segment(path, path_pos)
		if !has_path {
			break
		}

		pat_seg, pat_next, has_pat := _next_segment(pat, pat_pos)
		if !has_pat {
			if mode == .Dir_Or_Descendant || mode == .Strict_Descendant {
				return true
			}
			if dstar_pat_pos != -1 {
				_, next_dstar_path, ok := _next_segment(path, dstar_path_pos)
				if !ok {
					return false
				}
				dstar_path_pos = next_dstar_path
				path_pos = dstar_path_pos
				pat_pos = dstar_pat_pos
				continue
			}
			return false
		}

		if pat_seg == "**" {
			dstar_pat_pos = pat_next
			dstar_path_pos = path_pos
			pat_pos = pat_next
		} else if _match_segment(pat_seg, path_seg) {
			pat_pos = pat_next
			path_pos = path_next
		} else if dstar_pat_pos != -1 {
			_, next_dstar_path, ok := _next_segment(path, dstar_path_pos)
			if !ok {
				return false
			}
			dstar_path_pos = next_dstar_path
			path_pos = dstar_path_pos
			pat_pos = dstar_pat_pos
		} else {
			return false
		}
	}

	// Path is exhausted. In Strict_Descendant mode, we only succeed when path had extra segments
	// after matching all of `pat` (handled inside the loop above).
	if mode == .Strict_Descendant {
		return false
	}

	for {
		pat_seg, pat_next, has_pat := _next_segment(pat, pat_pos)
		if !has_pat {
			return true
		}
		if pat_seg != "**" {
			return false
		}
		pat_pos = pat_next
	}
}

// Non-backtracking single-segment matcher supporting `*`, `?`, `[...]` character classes, and `\x` escapes.
// Committing to the earliest match after each `*` is mathematically exact and guarantees polynomial time.
@(private = "package", require_results)
_match_segment :: proc "contextless" (pat: string, seg: string) -> bool {
	pi := 0
	si := 0
	star_pi := -1
	star_si := -1

	for si < len(seg) {
		if pi < len(pat) && pat[pi] == '*' {
			for pi < len(pat) && pat[pi] == '*' {
				pi += 1
			}
			star_pi = pi
			star_si = si
		} else if pi < len(pat) {
			matched, next_pi := _match_atom(pat, pi, seg[si])
			if matched {
				pi = next_pi
				si += 1
			} else if star_pi != -1 {
				star_si += 1
				si = star_si
				pi = star_pi
			} else {
				return false
			}
		} else if star_pi != -1 {
			star_si += 1
			si = star_si
			pi = star_pi
		} else {
			return false
		}
	}

	for pi < len(pat) && pat[pi] == '*' {
		pi += 1
	}
	return pi == len(pat)
}

@(private = "package", require_results)
_path_basename_slash :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			return path[i + 1:]
		}
	}
	return path
}

// =============================================================================
// Internal Helpers: Validation, Character Classes, Brace Expansion & Compilation
// =============================================================================

@(private = "package", require_results)
_next_segment :: proc "contextless" (s: string, pos: int) -> (seg: string, next_pos: int, ok: bool) {
	n := len(s)
	i := pos
	for i < n {
		for i < n && s[i] == '/' {
			i += 1
		}
		if i >= n {
			return "", n, false
		}
		start := i
		for i < n && s[i] != '/' {
			i += 1
		}
		candidate := s[start:i]
		if candidate == "." {
			continue
		}
		return candidate, i, true
	}
	return "", n, false
}

@(private = "file", require_results)
_read_class_char :: proc "contextless" (pat: string, idx: int) -> (ch: u8, next_idx: int, ok: bool) {
	if idx >= len(pat) {
		return 0, idx, false
	}
	if pat[idx] == '\\' {
		if idx + 1 >= len(pat) {
			return 0, idx, false
		}
		return pat[idx + 1], idx + 2, true
	}
	return pat[idx], idx + 1, true
}

@(private = "file", require_results)
_validate_char_class :: proc "contextless" (pat: string, start: int) -> (end_idx: int, ok: bool, reason: string) {
	n := len(pat)
	i := start + 1 // skip '['
	if i < n && (pat[i] == '!' || pat[i] == '^') {
		i += 1
	}
	if i >= n {
		return i, false, "unclosed character class '['"
	}
	if pat[i] == ']' {
		return i, false, "empty character class"
	}

	for i < n && pat[i] != ']' {
		if pat[i] == 0 {
			return i, false, "glob pattern contains NUL byte"
		}
		if pat[i] == '\\' {
			if i + 1 >= n {
				return i, false, "unclosed character class '['"
			}
			if pat[i + 1] == 0 {
				return i + 1, false, "glob pattern contains NUL byte"
			}
		}
		lo, next_i, lo_ok := _read_class_char(pat, i)
		if !lo_ok {
			return i, false, "unclosed character class '['"
		}
		i = next_i
		if i + 1 < n && pat[i] == '-' && pat[i + 1] != ']' {
			if pat[i + 1] == 0 {
				return i + 1, false, "glob pattern contains NUL byte"
			}
			if pat[i + 1] == '\\' {
				if i + 2 >= n {
					return i + 1, false, "unclosed character class '['"
				}
				if pat[i + 2] == 0 {
					return i + 2, false, "glob pattern contains NUL byte"
				}
			}
			hi, next_i2, hi_ok := _read_class_char(pat, i + 1)
			if !hi_ok {
				return i + 1, false, "unclosed character class '['"
			}
			if lo > hi {
				return i, false, "invalid character class range"
			}
			i = next_i2
		}
	}

	if i >= n || pat[i] != ']' {
		return i, false, "unclosed character class '['"
	}
	return i + 1, true, ""
}

@(private = "file", require_results)
_match_atom :: proc "contextless" (pat: string, pi: int, ch: u8) -> (matched: bool, next_pi: int) {
	b := pat[pi]
	if b == '?' {
		return true, pi + 1
	}
	if b == '\\' {
		if pi + 1 < len(pat) {
			return pat[pi + 1] == ch, pi + 2
		}
		return false, pi + 1
	}
	if b == '[' {
		n := len(pat)
		i := pi + 1
		negate := false
		if i < n && (pat[i] == '!' || pat[i] == '^') {
			negate = true
			i += 1
		}
		if i >= n || pat[i] == ']' {
			return false, pi + 1
		}
		in_class := false
		for i < n && pat[i] != ']' {
			lo, next_i, lo_ok := _read_class_char(pat, i)
			if !lo_ok {
				return false, pi + 1
			}
			i = next_i
			if i + 1 < n && pat[i] == '-' && pat[i + 1] != ']' {
				hi, next_i2, hi_ok := _read_class_char(pat, i + 1)
				if !hi_ok || lo > hi {
					return false, pi + 1
				}
				if ch >= lo && ch <= hi {
					in_class = true
				}
				i = next_i2
			} else {
				if ch == lo {
					in_class = true
				}
			}
		}
		if i >= n || pat[i] != ']' {
			return false, pi + 1
		}
		return !in_class if negate else in_class, i + 1
	}
	return b == ch, pi + 1
}

@(private = "file", require_results)
_validate_brace_seq :: proc "contextless" (
	pat: string,
	start: int,
	depth: int,
	stop_at_delim: bool,
) -> (
	end: int,
	count: int,
	ok: bool,
	reason: string,
) {
	n := len(pat)
	i := start
	total_count := 1

	for i < n {
		b := pat[i]
		if b == 0 {
			return i, 0, false, "glob pattern contains NUL byte"
		}
		if b == '\\' {
			if i + 1 >= n {
				return i, 0, false, "trailing escape backslash"
			}
			if pat[i + 1] == 0 {
				return i + 1, 0, false, "glob pattern contains NUL byte"
			}
			i += 2
		} else if b == '[' {
			next_i, cls_ok, cls_reason := _validate_char_class(pat, i)
			if !cls_ok {
				return next_i, 0, false, cls_reason
			}
			i = next_i
		} else if b == '{' {
			if depth >= MAX_GLOB_BRACE_DEPTH {
				return i, 0, false, "brace nesting depth exceeds limit"
			}
			i += 1 // consume '{'
			group_sum := 0
			for {
				sub_end, sub_cnt, sub_ok, sub_reason := _validate_brace_seq(pat, i, depth + 1, true)
				if !sub_ok {
					return sub_end, 0, false, sub_reason
				}
				group_sum += sub_cnt
				if group_sum > MAX_GLOB_BRACE_EXPANSIONS {
					return sub_end, 0, false, "brace expansion count exceeds limit"
				}
				if sub_end >= n {
					return sub_end, 0, false, "unclosed brace group '{'"
				}
				if pat[sub_end] == ',' {
					i = sub_end + 1
					continue
				}
				if pat[sub_end] == '}' {
					i = sub_end + 1
					break
				}
				return sub_end, 0, false, "unclosed brace group '{'"
			}
			if group_sum > 0 && total_count > MAX_GLOB_BRACE_EXPANSIONS / group_sum {
				return i, 0, false, "brace expansion count exceeds limit"
			}
			total_count *= group_sum
			if total_count > MAX_GLOB_BRACE_EXPANSIONS {
				return i, 0, false, "brace expansion count exceeds limit"
			}
		} else if b == ',' {
			if stop_at_delim {
				return i, total_count, true, ""
			}
			i += 1
		} else if b == '}' {
			if stop_at_delim {
				return i, total_count, true, ""
			}
			return i, 0, false, "unmatched closing brace '}'"
		} else {
			i += 1
		}
	}

	if stop_at_delim {
		return i, 0, false, "unclosed brace group '{'"
	}
	return i, total_count, true, ""
}

@(private = "file", require_results)
_has_unescaped_brace :: proc "contextless" (pat: string) -> bool {
	i := 0
	n := len(pat)
	for i < n {
		b := pat[i]
		if b == '\\' {
			i += 2
		} else if b == '[' {
			next_i, ok, _ := _validate_char_class(pat, i)
			if !ok {
				i += 1
			} else {
				i = next_i
			}
		} else if b == '{' {
			return true
		} else {
			i += 1
		}
	}
	return false
}

// Finds the first unescaped `{` outside `[...]` and its matching `}`.
@(private = "file", require_results)
_find_first_brace_group :: proc "contextless" (pat: string) -> (open_idx: int, close_idx: int, found: bool) {
	i := 0
	n := len(pat)
	for i < n {
		b := pat[i]
		if b == '\\' {
			i += 2
		} else if b == '[' {
			next_i, ok, _ := _validate_char_class(pat, i)
			i = next_i if ok else i + 1
		} else if b == '{' {
			open_idx = i
			depth := 1
			j := i + 1
			for j < n && depth > 0 {
				c := pat[j]
				if c == '\\' {
					j += 2
				} else if c == '[' {
					next_j, ok, _ := _validate_char_class(pat, j)
					j = next_j if ok else j + 1
				} else if c == '{' {
					depth += 1
					j += 1
				} else if c == '}' {
					depth -= 1
					if depth == 0 {
						return open_idx, j, true
					}
					j += 1
				} else {
					j += 1
				}
			}
			return 0, 0, false
		} else {
			i += 1
		}
	}
	return 0, 0, false
}

// Iterates the next top-level comma-separated alternative inside `inner` (contents between `{` and `}`).
@(private = "file", require_results)
_next_brace_alt :: proc "contextless" (inner: string, pos: int) -> (alt: string, next_pos: int, has_more: bool) {
	n := len(inner)
	start := pos
	i := pos
	depth := 0
	for i < n {
		c := inner[i]
		if c == '\\' {
			i += 2
		} else if c == '[' {
			next_i, ok, _ := _validate_char_class(inner, i)
			i = next_i if ok else i + 1
		} else if c == '{' {
			depth += 1
			i += 1
		} else if c == '}' {
			if depth > 0 {
				depth -= 1
			}
			i += 1
		} else if c == ',' && depth == 0 {
			return inner[start:i], i + 1, true
		} else {
			i += 1
		}
	}
	return inner[start:n], n, false
}

@(private = "file", require_results)
_expand_and_match :: proc "contextless" (
	current: string,
	rel_path: string,
	buf: []u8,
	buf_len: int,
	tail: ^[MAX_GLOB_BRACE_DEPTH + 1]string,
	tail_len: int,
	expanded: ^int,
) -> bool {
	open_idx, close_idx, found := _find_first_brace_group(current)
	if !found {
		if buf_len + len(current) > len(buf) {
			return false
		}
		copy(buf[buf_len:buf_len + len(current)], current)
		new_len := buf_len + len(current)
		if tail_len > 0 {
			next_piece := tail[tail_len - 1]
			return _expand_and_match(next_piece, rel_path, buf, new_len, tail, tail_len - 1, expanded)
		}
		if expanded^ >= MAX_GLOB_BRACE_EXPANSIONS {
			return false
		}
		expanded^ += 1
		return _match_path_segments(string(buf[:new_len]), rel_path, .Exact)
	}

	if buf_len + open_idx > len(buf) {
		return false
	}
	copy(buf[buf_len:buf_len + open_idx], current[:open_idx])
	prefix_len := buf_len + open_idx

	if tail_len >= len(tail) {
		return false
	}
	saved_tail := tail[tail_len]
	defer tail[tail_len] = saved_tail
	suffix := current[close_idx + 1:]

	inner := current[open_idx + 1:close_idx]
	pos := 0
	for {
		alt, next_pos, has_more := _next_brace_alt(inner, pos)
		tail[tail_len] = suffix
		if _expand_and_match(alt, rel_path, buf, prefix_len, tail, tail_len + 1, expanded) {
			return true
		}
		if !has_more || expanded^ >= MAX_GLOB_BRACE_EXPANSIONS {
			break
		}
		pos = next_pos
	}
	return false
}

@(private = "file", require_results)
_expand_and_collect :: proc(
	current: string,
	buf: []u8,
	buf_len: int,
	tail: ^[MAX_GLOB_BRACE_DEPTH + 1]string,
	tail_len: int,
	expanded: ^int,
	out: ^[dynamic]_Compiled_Glob,
	alloc: mem.Allocator,
) -> bool {
	open_idx, close_idx, found := _find_first_brace_group(current)
	if !found {
		if buf_len + len(current) > len(buf) {
			return false
		}
		copy(buf[buf_len:buf_len + len(current)], current)
		new_len := buf_len + len(current)
		if tail_len > 0 {
			next_piece := tail[tail_len - 1]
			return _expand_and_collect(next_piece, buf, new_len, tail, tail_len - 1, expanded, out, alloc)
		}
		if expanded^ >= MAX_GLOB_BRACE_EXPANSIONS {
			return false
		}
		expanded^ += 1
		return _append_compiled_glob(out, string(buf[:new_len]), alloc)
	}

	if buf_len + open_idx > len(buf) {
		return false
	}
	copy(buf[buf_len:buf_len + open_idx], current[:open_idx])
	prefix_len := buf_len + open_idx

	if tail_len >= len(tail) {
		return false
	}
	saved_tail := tail[tail_len]
	defer tail[tail_len] = saved_tail
	suffix := current[close_idx + 1:]

	inner := current[open_idx + 1:close_idx]
	pos := 0
	for {
		alt, next_pos, has_more := _next_brace_alt(inner, pos)
		tail[tail_len] = suffix
		if !_expand_and_collect(alt, buf, prefix_len, tail, tail_len + 1, expanded, out, alloc) {
			return false
		}
		if !has_more {
			break
		}
		pos = next_pos
	}
	return true
}

@(private = "file", require_results)
_append_compiled_glob :: proc(
	out: ^[dynamic]_Compiled_Glob,
	raw_pat: string,
	alloc: mem.Allocator,
) -> bool {
	if len(raw_pat) == 0 {
		return true
	}

	dir_only := raw_pat[len(raw_pat) - 1] == '/'
	trimmed := raw_pat
	for len(trimmed) > 0 && trimmed[len(trimmed) - 1] == '/' {
		trimmed = trimmed[:len(trimmed) - 1]
	}
	if len(trimmed) == 0 {
		return true
	}

	owned, clone_err := strings.clone(trimmed, alloc)
	if clone_err != .None {
		return false
	}

	// Inspect last two normalized segments for early directory pruning analysis.
	last_seg := ""
	prev_seg := ""
	prev_seg_end := 0
	pos := 0
	for {
		seg, next_pos, ok := _next_segment(owned, pos)
		if !ok {
			break
		}
		if len(last_seg) > 0 {
			prev_seg = last_seg
			prev_seg_end = pos
		}
		last_seg = seg
		pos = next_pos
	}

	ends_with_dstar := !dir_only && last_seg == "**"
	ends_with_dstar_star := !dir_only && prev_seg == "**" && last_seg == "*"
	prefix_before_star := ""
	if ends_with_dstar_star {
		prefix_before_star = owned[:prev_seg_end]
	}

	has_wild := _pattern_has_wildcard(owned)

	if _, app_err := append(out, _Compiled_Glob{
		pattern              = owned,
		prefix_before_star   = prefix_before_star,
		dir_only             = dir_only,
		ends_with_dstar      = ends_with_dstar,
		ends_with_dstar_star = ends_with_dstar_star,
		has_wildcard         = has_wild,
	}); app_err != .None {
		delete(owned, alloc)
		return false
	}
	return true
}

@(private = "file", require_results)
_pattern_has_wildcard :: proc "contextless" (pat: string) -> bool {
	i := 0
	n := len(pat)
	for i < n {
		b := pat[i]
		if b == '\\' {
			i += 2
		} else if b == '*' || b == '?' || b == '[' {
			return true
		} else {
			i += 1
		}
	}
	return false
}
