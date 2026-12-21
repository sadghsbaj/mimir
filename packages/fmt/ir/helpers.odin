#+vet explicit-allocators
package fmt_ir

import "core:io"
import "core:mem"

@(private = "file")
IGNORE_DIRECTIVE_TOKEN :: "mimir-fmt-ignore"
@(private = "file")
LINT_DISABLE_NEXT_LINE_TOKEN :: "mimir-lint-disable-next-line"
@(private = "file")
LINT_DISABLE_LINE_TOKEN :: "mimir-lint-disable-line"
@(private = "file")
LINT_DISABLE_FILE_TOKEN :: "mimir-lint-disable-file"
@(private = "file")
LINT_DISABLE_TOKEN :: "mimir-lint-disable"
@(private = "file")
LINT_ENABLE_TOKEN :: "mimir-lint-enable"
@(private = "file")
DIFF_CONTEXT_LINES :: 3
@(private = "file")
DIFF_MYERS_MAX_D :: 512

// Classification of `mimir-lint-*` suppression directives inside comments.
Lint_Directive_Kind :: enum u8 {
	None              = 0,
	Disable_Next_Line = 1,
	Disable_Line      = 2,
	Range_Or_File     = 3, // `mimir-lint-disable`, `mimir-lint-enable`, `mimir-lint-disable-file`
}

// Detects `mimir-fmt-ignore` as a standalone token bounded by non-alnum/'-'/'_'.
// Supports raw text as well as `//`, `/* ... */`, `<!-- ... -->`, and `#` comments.
@(require_results)
has_ignore_directive :: proc "contextless" (comment_text: string) -> bool #no_bounds_check {
	s := _strip_comment_delimiters(comment_text)
	return _has_directive_token(s, IGNORE_DIRECTIVE_TOKEN)
}

// Classifies whether `comment_text` contains a `mimir-lint-*` suppression directive.
// Supports raw text as well as `//`, `/* ... */`, `{/* ... */}`, `<!-- ... -->`, and `#` comments.
@(require_results)
classify_lint_directive :: proc "contextless" (comment_text: string) -> Lint_Directive_Kind #no_bounds_check {
	if len(comment_text) < len(LINT_ENABLE_TOKEN) {
		return .None
	}
	s := _strip_comment_delimiters(comment_text)
	if len(s) < len(LINT_ENABLE_TOKEN) {
		return .None
	}
	if _has_directive_token(s, LINT_DISABLE_NEXT_LINE_TOKEN) {
		return .Disable_Next_Line
	}
	if _has_directive_token(s, LINT_DISABLE_LINE_TOKEN) {
		return .Disable_Line
	}
	if _has_directive_token(s, LINT_DISABLE_FILE_TOKEN) ||
	   _has_directive_token(s, LINT_DISABLE_TOKEN) ||
	   _has_directive_token(s, LINT_ENABLE_TOKEN) {
		return .Range_Or_File
	}
	return .None
}

@(private = "file", require_results)
_has_directive_token :: proc "contextless" (s: string, needle: string) -> bool #no_bounds_check {
	n := len(s)
	m := len(needle)
	if n < m {
		return false
	}

	s_bytes := transmute([]u8)s
	n_bytes := transmute([]u8)needle
	first := n_bytes[0]

	limit := n - m
	for i := 0; i <= limit; i += 1 {
		if s_bytes[i] != first {
			continue
		}
		matched := true
		for j in 1 ..< m {
			if s_bytes[i + j] != n_bytes[j] {
				matched = false
				break
			}
		}
		if !matched {
			continue
		}
		left_ok := (i == 0) || !_is_directive_word_char(s_bytes[i - 1])
		right_ok := (i + m == n) || !_is_directive_word_char(s_bytes[i + m])
		if left_ok && right_ok {
			return true
		}
	}
	return false
}

// Counts line breaks in `src[start_off:end_off]` (handles LF, CRLF, and bare CR).
@(require_results)
count_newlines_between :: proc "contextless" (src: string, start_off: u32, end_off: u32) -> u32 #no_bounds_check {
	n := len(src)
	s := min(int(start_off), n)
	e := min(int(end_off), n)
	if s >= e {
		return 0
	}
	bytes := transmute([]u8)src
	count: u32 = 0
	for i := s; i < e; i += 1 {
		c := bytes[i]
		if c == '\n' {
			count += 1
		} else if c == '\r' {
			if i + 1 >= e || bytes[i + 1] != '\n' {
				count += 1
			}
		}
	}
	return count
}

// Returns true when there is at least one blank line (>= 2 newlines) in `src[start_off:end_off]`.
@(require_results)
has_blank_line_between :: #force_inline proc "contextless" (src: string, start_off: u32, end_off: u32) -> bool #no_bounds_check {
	n := u32(len(src))
	s := min(start_off, n)
	e := min(end_off, n)
	if e < s + 2 {
		return false
	}
	ptr := raw_data(src)
	count: u32 = 0
	for i := s; i < e; i += 1 {
		c := ptr[i]
		if c == '\n' {
			count += 1
			if count >= 2 {
				return true
			}
		} else if c == '\r' {
			if i + 1 >= e || ptr[i + 1] != '\n' {
				count += 1
				if count >= 2 {
					return true
				}
			}
		}
	}
	return false
}

// Trims trailing ASCII horizontal whitespace (' ', '\t') and '\r' from a single line zero-copy.
@(require_results)
trim_trailing_ws_line :: proc "contextless" (s: string) -> string #no_bounds_check {
	bytes := transmute([]u8)s
	end := len(bytes)
	for end > 0 {
		c := bytes[end - 1]
		if c != ' ' && c != '\t' && c != '\r' {
			break
		}
		end -= 1
	}
	return s[:end]
}

// Writes a deterministic line-level unified diff (`--- a/<path>`, `+++ b/<path>`, `@@ ... @@` hunks)
// with 3 lines of context and bounded Myers memory. Writes nothing when `old_text == new_text`.
@(require_results)
write_unified_diff :: proc(
	w: io.Writer,
	path: string,
	old_text: string,
	new_text: string,
	alloc: mem.Allocator,
) -> io.Error {
	if old_text == new_text {
		return .None
	}

	old_lines, old_ends_nl, old_ok := _split_lines(old_text, alloc)
	if !old_ok {
		return .Unknown
	}
	defer delete(old_lines, alloc)

	new_lines, new_ends_nl, new_ok := _split_lines(new_text, alloc)
	if !new_ok {
		return .Unknown
	}
	defer delete(new_lines, alloc)

	// Trim common prefix & suffix lines to keep Myers work minimal.
	// Compare both line content AND trailing newline presence so EOF newline diffs are never dropped.
	n_old := len(old_lines)
	n_new := len(new_lines)

	prefix := 0
	min_len := min(n_old, n_new)
	for prefix < min_len && _diff_line_eq(old_lines, prefix, old_ends_nl, new_lines, prefix, new_ends_nl) {
		prefix += 1
	}

	suffix := 0
	rem_min := min(n_old - prefix, n_new - prefix)
	for suffix < rem_min &&
		_diff_line_eq(old_lines, n_old - 1 - suffix, old_ends_nl, new_lines, n_new - 1 - suffix, new_ends_nl) {
		suffix += 1
	}

	ops: [dynamic]_Diff_Op
	ops.allocator = alloc
	defer delete(ops)

	// Prefix equal ops.
	for i in 0 ..< prefix {
		if _, err := append(&ops, _Diff_Op{kind = .Equal, old_idx = i, new_idx = i}); err != .None {
			return .Unknown
		}
	}

	// Middle changed region via bounded Myers diff.
	old_mid := old_lines[prefix:n_old - suffix]
	new_mid := new_lines[prefix:n_new - suffix]
	old_mid_ends_nl := true if suffix > 0 else old_ends_nl
	new_mid_ends_nl := true if suffix > 0 else new_ends_nl
	if len(old_mid) > 0 || len(new_mid) > 0 {
		if !_diff_middle(&ops, old_mid, old_mid_ends_nl, new_mid, new_mid_ends_nl, prefix, prefix, alloc) {
			return .Unknown
		}
	}

	// Suffix equal ops.
	old_suf_start := n_old - suffix
	new_suf_start := n_new - suffix
	for i in 0 ..< suffix {
		if _, err := append(&ops, _Diff_Op{
			kind    = .Equal,
			old_idx = old_suf_start + i,
			new_idx = new_suf_start + i,
		}); err != .None {
			return .Unknown
		}
	}

	// Write diff file headers.
	_write_str(w, "--- a/") or_return
	_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return
	_write_str(w, "+++ b/") or_return
	_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return

	// Group changed ops into hunks with DIFF_CONTEXT_LINES context.
	n_ops := len(ops)
	i := 0
	for i < n_ops {
		for i < n_ops && ops[i].kind == .Equal {
			i += 1
		}
		if i >= n_ops {
			break
		}

		hunk_start := max(i - DIFF_CONTEXT_LINES, 0)
		hunk_end := i
		for hunk_end < n_ops {
			// Advance over changes.
			for hunk_end < n_ops && ops[hunk_end].kind != .Equal {
				hunk_end += 1
			}
			// Measure run of equal ops following changes.
			eq_start := hunk_end
			for hunk_end < n_ops && ops[hunk_end].kind == .Equal {
				hunk_end += 1
			}
			eq_len := hunk_end - eq_start
			if hunk_end >= n_ops {
				hunk_end = min(eq_start + DIFF_CONTEXT_LINES, n_ops)
				break
			}
			if eq_len > 2 * DIFF_CONTEXT_LINES {
				hunk_end = eq_start + DIFF_CONTEXT_LINES
				break
			}
		}

		_write_hunk(
			w,
			ops[hunk_start:hunk_end],
			old_lines,
			new_lines,
			old_ends_nl,
			new_ends_nl,
		) or_return
		i = hunk_end
	}

	return .None
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file")
_Diff_Op_Kind :: enum u8 {
	Equal  = 0,
	Delete = 1,
	Insert = 2,
}

@(private = "file")
_Diff_Op :: struct {
	old_idx: int,
	new_idx: int,
	kind:    _Diff_Op_Kind,
}

@(private = "file", require_results)
_is_directive_word_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return ('a' <= c && c <= 'z') ||
		('A' <= c && c <= 'Z') ||
		('0' <= c && c <= '9') ||
		c == '-' ||
		c == '_'
}

@(private = "file", require_results)
_strip_comment_delimiters :: proc "contextless" (s: string) -> string #no_bounds_check {
	bytes := transmute([]u8)s
	lo := 0
	hi := len(bytes)
	for lo < hi && (bytes[lo] == ' ' || bytes[lo] == '\t' || bytes[lo] == '\r' || bytes[lo] == '\n') {
		lo += 1
	}
	for hi > lo && (bytes[hi - 1] == ' ' || bytes[hi - 1] == '\t' || bytes[hi - 1] == '\r' || bytes[hi - 1] == '\n') {
		hi -= 1
	}
	trimmed := s[lo:hi]
	n := len(trimmed)
	if n >= 2 && trimmed[0] == '{' && trimmed[n - 1] == '}' {
		inner := trimmed[1:n - 1]
		ilo := 0
		ihi := len(inner)
		for ilo < ihi && (inner[ilo] == ' ' || inner[ilo] == '\t' || inner[ilo] == '\r' || inner[ilo] == '\n') {
			ilo += 1
		}
		for ihi > ilo && (inner[ihi - 1] == ' ' || inner[ihi - 1] == '\t' || inner[ihi - 1] == '\r' || inner[ihi - 1] == '\n') {
			ihi -= 1
		}
		trimmed = inner[ilo:ihi]
		n = len(trimmed)
	}
	if n >= 2 && trimmed[0] == '/' && trimmed[1] == '/' {
		return trimmed[2:]
	}
	if n >= 2 && trimmed[0] == '/' && trimmed[1] == '*' {
		end := n
		if n >= 4 && trimmed[n - 2] == '*' && trimmed[n - 1] == '/' {
			end = n - 2
		}
		return trimmed[2:end]
	}
	if n >= 4 && trimmed[0] == '<' && trimmed[1] == '!' && trimmed[2] == '-' && trimmed[3] == '-' {
		end := n
		if n >= 7 && trimmed[n - 3] == '-' && trimmed[n - 2] == '-' && trimmed[n - 1] == '>' {
			end = n - 3
		}
		return trimmed[4:end]
	}
	if n >= 1 && trimmed[0] == '#' {
		return trimmed[1:]
	}
	return trimmed
}

@(private = "file", require_results)
_split_lines :: proc(s: string, alloc: mem.Allocator) -> (lines: []string, ends_with_nl: bool, ok: bool) {
	if len(s) == 0 {
		return nil, true, true
	}
	bytes := transmute([]u8)s
	ends_with_nl = bytes[len(bytes) - 1] == '\n'

	line_count := 0
	for b in bytes {
		if b == '\n' {
			line_count += 1
		}
	}
	if !ends_with_nl {
		line_count += 1
	}

	res, err := make([]string, line_count, alloc)
	if err != .None {
		return nil, false, false
	}
	out_idx := 0
	start := 0
	for i in 0 ..< len(bytes) {
		if bytes[i] == '\n' {
			res[out_idx] = s[start:i]
			out_idx += 1
			start = i + 1
		}
	}
	if start < len(bytes) {
		res[out_idx] = s[start:]
	}
	return res, ends_with_nl, true
}

@(private = "file", require_results)
_diff_line_eq :: #force_inline proc "contextless" (
	a: []string,
	ai: int,
	a_ends_nl: bool,
	b: []string,
	bi: int,
	b_ends_nl: bool,
) -> bool {
	if a[ai] != b[bi] {
		return false
	}
	a_nl := a_ends_nl || (ai + 1 < len(a))
	b_nl := b_ends_nl || (bi + 1 < len(b))
	return a_nl == b_nl
}

@(private = "file", require_results)
_diff_middle :: proc(
	ops: ^[dynamic]_Diff_Op,
	a: []string,
	a_ends_nl: bool,
	b: []string,
	b_ends_nl: bool,
	old_base: int,
	new_base: int,
	alloc: mem.Allocator,
) -> bool {
	n := len(a)
	m := len(b)

	// Pure insert or pure delete fast paths.
	if n == 0 {
		for j in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Insert, old_idx = old_base, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}
	if m == 0 {
		for i in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i, new_idx = new_base}); err != .None {
				return false
			}
		}
		return true
	}

	max_d := min(n + m, DIFF_MYERS_MAX_D)
	offset := max_d
	v, v_err := make([]i32, 2 * max_d + 1, alloc)
	if v_err != .None {
		return false
	}
	defer delete(v, alloc)

	trace: [dynamic]i32
	trace.allocator = alloc
	defer delete(trace)

	final_d := -1
	for d := 0; d <= max_d; d += 1 {
		for k := -d; k <= d; k += 2 {
			x: i32
			if d == 0 {
				x = 0
			} else if k == -d || (k != d && v[k - 1 + offset] < v[k + 1 + offset]) {
				x = v[k + 1 + offset]
			} else {
				x = v[k - 1 + offset] + 1
			}
			y := x - i32(k)
			for int(x) < n && int(y) < m && _diff_line_eq(a, int(x), a_ends_nl, b, int(y), b_ends_nl) {
				x += 1
				y += 1
			}
			v[k + offset] = x
			if int(x) >= n && int(y) >= m {
				final_d = d
				break
			}
		}

		// Record v[-d..=d] for step d into trace (2*d + 1 entries).
		old_tlen := len(trace)
		if r_err := non_zero_resize(&trace, old_tlen + 2 * d + 1); r_err != .None {
			return false
		}
		copy(trace[old_tlen:], v[offset - d:offset + d + 1])

		if final_d >= 0 {
			break
		}
	}

	if final_d < 0 {
		// Bounded fallback when edit distance exceeds DIFF_MYERS_MAX_D.
		for i in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i, new_idx = new_base}); err != .None {
				return false
			}
		}
		for j in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Insert, old_idx = old_base + n, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}

	// Backtrack shortest edit script in reverse, then reverse into `ops`.
	rev_start := len(ops)
	x := i32(n)
	y := i32(m)

	for d := final_d; d > 0; d -= 1 {
		prev_d := d - 1
		prev_base := prev_d * prev_d
		k := int(x - y)

		prev_k: int
		if k == -d || (k != d && trace[prev_base + (k - 1 + prev_d)] < trace[prev_base + (k + 1 + prev_d)]) {
			prev_k = k + 1
		} else {
			prev_k = k - 1
		}
		prev_x := trace[prev_base + (prev_k + prev_d)]
		prev_y := prev_x - i32(prev_k)

		for x > prev_x && y > prev_y {
			x -= 1
			y -= 1
			if _, err := append(ops, _Diff_Op{
				kind    = .Equal,
				old_idx = old_base + int(x),
				new_idx = new_base + int(y),
			}); err != .None {
				return false
			}
		}

		if x == prev_x {
			y -= 1
			if _, err := append(ops, _Diff_Op{
				kind    = .Insert,
				old_idx = old_base + int(x),
				new_idx = new_base + int(y),
			}); err != .None {
				return false
			}
		} else {
			x -= 1
			if _, err := append(ops, _Diff_Op{
				kind    = .Delete,
				old_idx = old_base + int(x),
				new_idx = new_base + int(y),
			}); err != .None {
				return false
			}
		}
	}

	for x > 0 && y > 0 {
		x -= 1
		y -= 1
		if _, err := append(ops, _Diff_Op{
			kind    = .Equal,
			old_idx = old_base + int(x),
			new_idx = new_base + int(y),
		}); err != .None {
			return false
		}
	}

	// Reverse appended segment in-place.
	lo := rev_start
	hi := len(ops) - 1
	for lo < hi {
		ops[lo], ops[hi] = ops[hi], ops[lo]
		lo += 1
		hi -= 1
	}
	return true
}

@(private = "file", require_results)
_write_hunk :: proc(
	w: io.Writer,
	hunk: []_Diff_Op,
	old_lines: []string,
	new_lines: []string,
	old_ends_nl: bool,
	new_ends_nl: bool,
) -> io.Error {
	old_count := 0
	new_count := 0
	old_first := -1
	new_first := -1

	for op in hunk {
		switch op.kind {
		case .Equal:
			if old_first < 0 {
				old_first = op.old_idx
			}
			if new_first < 0 {
				new_first = op.new_idx
			}
			old_count += 1
			new_count += 1
		case .Delete:
			if old_first < 0 {
				old_first = op.old_idx
			}
			old_count += 1
		case .Insert:
			if new_first < 0 {
				new_first = op.new_idx
			}
			new_count += 1
		}
	}

	old_start: int
	if old_count == 0 {
		old_start = hunk[0].old_idx if len(hunk) > 0 else 0
	} else {
		old_start = old_first + 1
	}

	new_start: int
	if new_count == 0 {
		new_start = hunk[0].new_idx if len(hunk) > 0 else 0
	} else {
		new_start = new_first + 1
	}

	_write_str(w, "@@ -") or_return
	_write_hunk_range(w, old_start, old_count) or_return
	_write_str(w, " +") or_return
	_write_hunk_range(w, new_start, new_count) or_return
	_write_str(w, " @@\n") or_return

	last_old := len(old_lines) - 1
	last_new := len(new_lines) - 1

	for op in hunk {
		switch op.kind {
		case .Equal:
			io.write_byte(w, ' ') or_return
			_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == last_old {
				_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Delete:
			io.write_byte(w, '-') or_return
			_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == last_old {
				_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Insert:
			io.write_byte(w, '+') or_return
			_write_str(w, new_lines[op.new_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !new_ends_nl && op.new_idx == last_new {
				_write_str(w, "\\ No newline at end of file\n") or_return
			}
		}
	}
	return .None
}

@(private = "file", require_results)
_write_hunk_range :: proc(w: io.Writer, start: int, count: int) -> io.Error {
	_write_int(w, start) or_return
	if count != 1 {
		io.write_byte(w, ',') or_return
		_write_int(w, count) or_return
	}
	return .None
}

@(private = "file", require_results)
_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write(w, transmute([]u8)s)
	return err
}

@(private = "file", require_results)
_write_int :: proc(w: io.Writer, v: int) -> io.Error {
	if v == 0 {
		return io.write_byte(w, '0')
	}
	buf: [24]u8 = ---
	pos := len(buf)
	neg := v < 0
	u := u64(-v) if neg else u64(v)
	for u > 0 {
		pos -= 1
		buf[pos] = u8('0' + u % 10)
		u /= 10
	}
	if neg {
		pos -= 1
		buf[pos] = '-'
	}
	_, err := io.write(w, buf[pos:])
	return err
}
