#+vet explicit-allocators
package mimir_workspace

import "core:mem"

// Single compiled rule parsed from a `.gitignore` file.
Gitignore_Rule :: struct {
	pat_off:          u32,
	pat_len:          u32,
	dstar_prefix_len: u32, // non-zero when pattern ends with `/**` (length of prefix before `/**`)
	negated:          bool,
	dir_only:         bool,
	anchored:         bool,
	ends_with_dstar:  bool,
}

// One directory-scoped `.gitignore` frame on `Gitignore_Matcher`'s stack.
Gitignore_Level :: struct {
	base_off:       u32,
	base_len:       u32,
	rules_start:    int,
	rules_count:    int,
	text_start:     int,
	negation_rules: int,
}

// Stack-friendly hierarchical `.gitignore` matcher.
// Pushing and popping nested `.gitignore` levels reuses flat backing buffers with minimal allocations.
Gitignore_Matcher :: struct {
	text_buf:       [dynamic]u8,
	rules:          [dynamic]Gitignore_Rule,
	levels:         [dynamic]Gitignore_Level,
	negation_count: int,
	allocator:      mem.Allocator,
}

// Initializes an empty `Gitignore_Matcher`.
@(require_results)
gitignore_matcher_init :: proc(alloc: mem.Allocator) -> (Gitignore_Matcher, bool) {
	text_buf, t_err := make([dynamic]u8, 0, 256, alloc)
	if t_err != .None {
		return {}, false
	}
	rules, r_err := make([dynamic]Gitignore_Rule, 0, 32, alloc)
	if r_err != .None {
		delete(text_buf)
		return {}, false
	}
	levels, l_err := make([dynamic]Gitignore_Level, 0, 8, alloc)
	if l_err != .None {
		delete(rules)
		delete(text_buf)
		return {}, false
	}

	return Gitignore_Matcher{
		text_buf  = text_buf,
		rules     = rules,
		levels    = levels,
		allocator = alloc,
	}, true
}

// Frees all resources owned by `m` and zeroes `m^`.
gitignore_matcher_destroy :: proc(m: ^Gitignore_Matcher) {
	if m == nil {
		return
	}
	delete(m.levels)
	delete(m.rules)
	delete(m.text_buf)
	m^ = {}
}

// Parses `.gitignore` `content` scoped to `base_dir` (`""` for workspace root) and pushes it onto `m`.
// Copies all parsed bytes into `m`'s internal buffer so `base_dir` and `content` need not outlive the call.
@(require_results)
gitignore_push_level :: proc(m: ^Gitignore_Matcher, base_dir: string, content: string) -> bool {
	if m == nil {
		return false
	}

	text_start := len(m.text_buf)
	rules_start := len(m.rules)

	// Normalize base_dir by trimming leading/trailing '/'.
	norm_base := base_dir
	for len(norm_base) > 0 && norm_base[0] == '/' {
		norm_base = norm_base[1:]
	}
	for len(norm_base) > 0 && norm_base[len(norm_base) - 1] == '/' {
		norm_base = norm_base[:len(norm_base) - 1]
	}

	base_off := u32(len(m.text_buf))
	if len(norm_base) > 0 {
		if _, err := append(&m.text_buf, ..transmute([]u8)norm_base); err != .None {
			_truncate_gitignore(m, text_start, rules_start)
			return false
		}
	}
	base_len := u32(len(norm_base))

	// Strip optional UTF-8 BOM.
	src := content
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		src = src[3:]
	}

	negation_rules := 0
	pos := 0
	n := len(src)
	for pos < n {
		line_start := pos
		for pos < n && src[pos] != '\n' {
			pos += 1
		}
		line_end := pos
		if pos < n && src[pos] == '\n' {
			pos += 1
		}
		if line_end > line_start && src[line_end - 1] == '\r' {
			line_end -= 1
		}

		raw_line := src[line_start:line_end]
		parsed, ok := _parse_gitignore_line(raw_line)
		if !ok {
			continue
		}

		pat_off := u32(len(m.text_buf))
		if _, err := append(&m.text_buf, ..transmute([]u8)parsed.pattern); err != .None {
			_truncate_gitignore(m, text_start, rules_start)
			return false
		}
		rule := Gitignore_Rule{
			pat_off          = pat_off,
			pat_len          = u32(len(parsed.pattern)),
			dstar_prefix_len = u32(parsed.dstar_prefix_len),
			negated          = parsed.negated,
			dir_only         = parsed.dir_only,
			anchored         = parsed.anchored,
			ends_with_dstar  = parsed.ends_with_dstar,
		}
		if _, err := append(&m.rules, rule); err != .None {
			_truncate_gitignore(m, text_start, rules_start)
			return false
		}
		if rule.negated {
			negation_rules += 1
		}
	}

	level := Gitignore_Level{
		base_off       = base_off,
		base_len       = base_len,
		rules_start    = rules_start,
		rules_count    = len(m.rules) - rules_start,
		text_start     = text_start,
		negation_rules = negation_rules,
	}
	if _, err := append(&m.levels, level); err != .None {
		_truncate_gitignore(m, text_start, rules_start)
		return false
	}

	m.negation_count += negation_rules
	return true
}

// Pops the most recently pushed `.gitignore` level and reclaims its buffer space without freeing capacity.
gitignore_pop_level :: proc "contextless" (m: ^Gitignore_Matcher) {
	if m == nil || len(m.levels) == 0 {
		return
	}
	level := m.levels[len(m.levels) - 1]
	_pop_slice_len(&m.levels, len(m.levels) - 1)
	_pop_slice_len(&m.rules, level.rules_start)
	_pop_slice_len(&m.text_buf, level.text_start)
	m.negation_count -= level.negation_rules
}

// Evaluates whether `rel_path` is ignored by the active `.gitignore` stack,
// including checking ancestor directories (per gitignore(5): files inside an excluded directory
// remain excluded).
@(require_results)
gitignore_is_ignored :: proc "contextless" (m: ^Gitignore_Matcher, rel_path: string, is_dir: bool = false) -> bool {
	if m == nil || len(m.rules) == 0 || len(rel_path) == 0 {
		return false
	}

	// Check ancestor directory prefixes top-down.
	for i in 0 ..< len(rel_path) {
		if rel_path[i] == '/' && i > 0 {
			if gitignore_is_ignored_direct(m, rel_path[:i], true) {
				return true
			}
		}
	}

	return gitignore_is_ignored_direct(m, rel_path, is_dir)
}

// Evaluates whether `rel_path` itself is ignored by the active `.gitignore` stack without
// re-checking ancestor directories (fast path for top-down directory walkers).
@(require_results)
gitignore_is_ignored_direct :: proc "contextless" (m: ^Gitignore_Matcher, rel_path: string, is_dir: bool = false) -> bool {
	if m == nil || len(m.rules) == 0 || len(rel_path) == 0 {
		return false
	}

	ignored := false
	text := string(m.text_buf[:])

	for lvl in m.levels {
		if lvl.rules_count == 0 {
			continue
		}
		base := text[lvl.base_off:lvl.base_off + lvl.base_len]
		sub_path, in_scope := _rel_to_base(rel_path, base)
		if !in_scope {
			continue
		}

		end_idx := lvl.rules_start + lvl.rules_count
		for ri in lvl.rules_start ..< end_idx {
			rule := m.rules[ri]
			pat := text[rule.pat_off:rule.pat_off + rule.pat_len]
			if _gitignore_rule_matches(rule, pat, sub_path, is_dir) {
				ignored = !rule.negated
			}
		}
	}

	return ignored
}

// Returns true iff `rel_dir` can be pruned before recursing without missing any un-ignored files.
@(require_results)
gitignore_can_prune_dir :: proc "contextless" (m: ^Gitignore_Matcher, rel_dir: string) -> bool {
	if m == nil || len(m.rules) == 0 || len(rel_dir) == 0 {
		return false
	}

	// 1. If the directory itself is excluded by gitignore rules (e.g. `node_modules/`, `build/`, `dist`),
	//    and no negation rule un-ignored the directory itself, gitignore(5) prohibits re-including children.
	if gitignore_is_ignored_direct(m, rel_dir, true) {
		return true
	}

	// 2. Check if a `dir/**` or `**` rule excludes all descendants of `rel_dir`.
	//    When negation rules are active, only prune if no negation rule could match inside `rel_dir`.
	text := string(m.text_buf[:])
	covered_by_dstar := false

	for lvl in m.levels {
		if lvl.rules_count == 0 {
			continue
		}
		base := text[lvl.base_off:lvl.base_off + lvl.base_len]
		sub_dir, in_scope := _rel_to_base(rel_dir, base)
		if !in_scope {
			continue
		}
		end_idx := lvl.rules_start + lvl.rules_count
		for ri in lvl.rules_start ..< end_idx {
			rule := m.rules[ri]
			if !rule.ends_with_dstar {
				continue
			}
			pat := text[rule.pat_off:rule.pat_off + rule.pat_len]
			if _dstar_rule_covers_dir(rule, pat, sub_dir) {
				covered_by_dstar = !rule.negated
			}
		}
	}

	if !covered_by_dstar {
		return false
	}
	if m.negation_count == 0 {
		return true
	}
	return !_has_negation_for_dir(m, rel_dir)
}

// =============================================================================
// Internal `.gitignore` Parsing & Matching Helpers
// =============================================================================

@(private = "file")
_Parsed_Gitignore_Line :: struct {
	pattern:          string,
	dstar_prefix_len: int,
	negated:          bool,
	dir_only:         bool,
	anchored:         bool,
	ends_with_dstar:  bool,
}

@(private = "file", require_results)
_parse_gitignore_line :: proc "contextless" (raw: string) -> (_Parsed_Gitignore_Line, bool) {
	if len(raw) == 0 {
		return {}, false
	}
	if raw[0] == '#' {
		return {}, false
	}

	// Trim trailing unescaped spaces.
	end := len(raw)
	for end > 0 && raw[end - 1] == ' ' {
		bs := 0
		k := end - 2
		for k >= 0 && raw[k] == '\\' {
			bs += 1
			k -= 1
		}
		if bs % 2 == 1 {
			// Escaped space `\ ` must be preserved.
			break
		}
		end -= 1
	}

	line := raw[:end]
	if len(line) == 0 {
		return {}, false
	}

	negated := false
	if line[0] == '!' {
		negated = true
		line = line[1:]
		if len(line) == 0 {
			return {}, false
		}
	}

	// Trailing unescaped `/` marks a directory-only rule.
	dir_only := false
	if len(line) > 0 && line[len(line) - 1] == '/' {
		bs := 0
		k := len(line) - 2
		for k >= 0 && line[k] == '\\' {
			bs += 1
			k -= 1
		}
		if bs % 2 == 0 {
			dir_only = true
			for len(line) > 0 && line[len(line) - 1] == '/' {
				line = line[:len(line) - 1]
			}
		}
	}

	if len(line) == 0 {
		return {}, false
	}

	// Determine anchored vs unanchored: any remaining `/` (leading or middle) anchors to base_dir.
	anchored := false
	for i in 0 ..< len(line) {
		if line[i] == '/' {
			anchored = true
			break
		}
	}

	// Strip leading `/` from anchored patterns so matching works against relative paths.
	if anchored {
		for len(line) > 0 && line[0] == '/' {
			line = line[1:]
		}
		if len(line) == 0 {
			return {}, false
		}
	}

	// Skip malformed patterns gracefully (NUL bytes, unclosed `[`, invalid ranges, dangling `\`).
	if ok, _ := _validate_glob_no_braces(line); !ok {
		return {}, false
	}

	ends_with_dstar := false
	dstar_prefix_len := 0
	if !dir_only {
		if line == "**" {
			ends_with_dstar = true
			dstar_prefix_len = 0
		} else if len(line) >= 3 && line[len(line) - 3:] == "/**" {
			ends_with_dstar = true
			dstar_prefix_len = len(line) - 3
		}
	}

	return _Parsed_Gitignore_Line{
		pattern          = line,
		dstar_prefix_len = dstar_prefix_len,
		negated          = negated,
		dir_only         = dir_only,
		anchored         = anchored,
		ends_with_dstar  = ends_with_dstar,
	}, true
}

@(private = "file", require_results)
_rel_to_base :: proc "contextless" (rel_path: string, base: string) -> (sub_path: string, ok: bool) {
	if len(base) == 0 {
		return rel_path, true
	}
	if len(rel_path) <= len(base) {
		return "", false
	}
	if rel_path[:len(base)] != base || rel_path[len(base)] != '/' {
		return "", false
	}
	return rel_path[len(base) + 1:], true
}

@(private = "file", require_results)
_gitignore_rule_matches :: proc "contextless" (
	rule: Gitignore_Rule,
	pat: string,
	sub_path: string,
	is_dir: bool,
) -> bool {
	if rule.dir_only && !is_dir {
		return false
	}

	if rule.ends_with_dstar {
		if rule.dstar_prefix_len == 0 {
			// Bare `**` matches everything.
			return true
		}
		// `prefix/**` matches everything strictly inside `prefix`.
		return _match_path_segments(pat[:rule.dstar_prefix_len], sub_path, .Strict_Descendant)
	}

	if rule.anchored {
		return _match_path_segments(pat, sub_path, .Exact)
	}

	return _match_segment(pat, _path_basename_slash(sub_path))
}

@(private = "file", require_results)
_dstar_rule_covers_dir :: proc "contextless" (rule: Gitignore_Rule, pat: string, sub_dir: string) -> bool {
	if rule.dstar_prefix_len == 0 {
		return true
	}
	return _match_path_segments(pat[:rule.dstar_prefix_len], sub_dir, .Dir_Or_Descendant)
}

// Conservative check: returns true if any active negation rule could match a descendant inside `rel_dir`.
@(private = "file", require_results)
_has_negation_for_dir :: proc "contextless" (m: ^Gitignore_Matcher, rel_dir: string) -> bool {
	text := string(m.text_buf[:])
	for lvl in m.levels {
		if lvl.negation_rules == 0 {
			continue
		}
		base := text[lvl.base_off:lvl.base_off + lvl.base_len]
		sub_dir, in_scope := _rel_to_base(rel_dir, base)
		if !in_scope {
			continue
		}
		end_idx := lvl.rules_start + lvl.rules_count
		for ri in lvl.rules_start ..< end_idx {
			rule := m.rules[ri]
			if !rule.negated {
				continue
			}
			// Unanchored negation (e.g. `!important.ts`) can match inside any subdir.
			if !rule.anchored {
				return true
			}
			pat := text[rule.pat_off:rule.pat_off + rule.pat_len]
			// Anchored negation starting with `**` or matching/descending into `sub_dir`.
			if len(pat) >= 2 && pat[0] == '*' && pat[1] == '*' {
				return true
			}
			if _negation_pat_could_enter_dir(pat, sub_dir) {
				return true
			}
		}
	}
	return false
}

// Returns true if `pat` (anchored) could match a path strictly inside `sub_dir`.
@(private = "file", require_results)
_negation_pat_could_enter_dir :: proc "contextless" (pat: string, sub_dir: string) -> bool {
	// Match `sub_dir` segments against prefix segments of `pat`.
	// If every segment of `sub_dir` matches a corresponding segment (or `**`) of `pat`,
	// then `pat` could match a descendant inside `sub_dir`.
	pat_pos := 0
	dir_pos := 0
	for {
		dir_seg, dir_next, has_dir := _next_slash_seg(sub_dir, dir_pos)
		if !has_dir {
			// All segments of `sub_dir` matched; `pat` can match inside `sub_dir` if it has more segments or ends in `**`.
			_, _, has_more_pat := _next_slash_seg(pat, pat_pos)
			return has_more_pat
		}
		pat_seg, pat_next, has_pat := _next_slash_seg(pat, pat_pos)
		if !has_pat {
			return false
		}
		if pat_seg == "**" {
			return true
		}
		if !_match_segment(pat_seg, dir_seg) {
			return false
		}
		pat_pos = pat_next
		dir_pos = dir_next
	}
}

@(private = "file", require_results)
_next_slash_seg :: proc "contextless" (s: string, pos: int) -> (seg: string, next_pos: int, ok: bool) {
	n := len(s)
	i := pos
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
	return s[start:i], i, true
}

@(private = "file")
_truncate_gitignore :: proc "contextless" (m: ^Gitignore_Matcher, text_start: int, rules_start: int) {
	_pop_slice_len(&m.text_buf, text_start)
	_pop_slice_len(&m.rules, rules_start)
}

@(private = "file")
_pop_slice_len :: #force_inline proc "contextless" (arr: ^[dynamic]$T, new_len: int) {
	raw := (^mem.Raw_Dynamic_Array)(arr)
	if new_len >= 0 && new_len <= raw.len {
		raw.len = new_len
	}
}
