#+vet explicit-allocators
package lint_core

import "base:intrinsics"
import "core:simd"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Dialect-aware scanning mode for inline suppression comments.
Suppression_Scan_Mode :: enum u8 {
	Auto,   // Infer from sf.desc / sf.path (defaults to .JS_TS)
	JS_TS,  // Pure JS/TS: // and /* */, strings, templates, regex literals
	JSX,    // JSX/TSX: JS/TS + JSX {/* ... */} expression container safe-delete
	Markup, // HTML/Markdown/XML/etc.: prose-safe <!-- ... --> (plus embedded <script>/<style> in HTML)
	CSS,    // CSS: /* ... */ and CSS strings (no //, no templates, no regex)
	Svelte, // Svelte: template markup + embedded <script> (JS/TS) and <style> (CSS)
	Astro,  // Astro: frontmatter & <script> (JS/TS), <style> (CSS), template <!-- --> & {/* ... */}
}

// Summary of inline suppression filtering for a single file.
Suppression_Result :: struct {
	suppressed_count:  int,
	unused_count:      int,
	unknown_count:     int,
	directives_parsed: int,
}

@(private = "file")
Directive_Kind :: enum u8 {
	Disable_Next_Line,
	Disable_Line,
	Disable,
	Enable,
	Disable_File,
}

@(private = "file")
_Container_Mode :: enum u8 {
	None,             // Never expand enclosing { ... } (plain JS/TS/CSS/HTML comments)
	JSX_Heuristic,    // Expand enclosing {/* ... */} unless preceded by a JS block/object starter
	Markup_Container, // Always expand enclosing {/* ... */} (Astro template expression container)
}

@(private = "file")
Rule_Target :: struct {
	pattern: string,
	span:    sp.Span,
	used:    bool,
}

@(private = "file")
Unknown_Rule :: struct {
	text: string,
	span: sp.Span,
}

@(private = "file")
Parsed_Directive :: struct {
	span:               sp.Span,
	delete_span:        sp.Span,
	delete_replacement: string,
	directive_text:     string,
	target_start:       int,
	target_count:       int,
	unknown_start:      int,
	unknown_count:      int,
	start_line:         u32,
	end_line:           u32,
	kind:               Directive_Kind,
	wildcard:           bool,
	used:               bool,
}

// Parse inline mimir-lint-* directives in src, filter suppressed lint diagnostics out of bag
// in-place, and emit X12998 (unknown-suppression) / X12999 (unused-suppression) as configured.
// Zero-allocation fast path when src contains no "mimir-lint-disable" or "mimir-lint-enable".
apply_suppressions :: proc(
	src: string,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	active_parts: Lint_Domain_Mask,
	rule_cfg: ^Rule_Config,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
	scan_mode: Suppression_Scan_Mode = .Auto,
) -> Suppression_Result {
	if !_has_suppression_prefix(src) {
		return {}
	}

	// P11 aliasing guard: never rewind an arena shared with bag or caller allocator.
	use_scratch :=
		scratch_arena != nil &&
		(bag == nil || bag.allocator.data != rawptr(scratch_arena)) &&
		alloc.data != rawptr(scratch_arena)

	work_alloc := alloc
	tmp: arena.Temp
	if use_scratch {
		tmp = arena.temp_begin(scratch_arena)
		work_alloc = arena.allocator(scratch_arena)
	}
	defer if use_scratch {
		arena.temp_end(tmp)
	}

	directives, _ := make([dynamic]Parsed_Directive, 0, 8, work_alloc)
	targets, _ := make([dynamic]Rule_Target, 0, 16, work_alloc)
	unknowns, _ := make([dynamic]Unknown_Rule, 0, 4, work_alloc)
	line_starts, _ := make([dynamic]u32, 0, 32, work_alloc)
	defer if !use_scratch {
		delete(directives)
		delete(targets)
		delete(unknowns)
		delete(line_starts)
	}

	base_offset := sf.desc.base_offset if sf != nil else u32(0)
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	eff_mode := _resolve_scan_mode(scan_mode, sf)

	scan_directives(src, base_offset, eff_mode, &directives, &targets, &unknowns, &line_starts)
	if len(directives) == 0 {
		return {}
	}

	res := Suppression_Result{
		directives_parsed = len(directives),
	}

	// Filter diagnostics in-place, preserving order and respecting bag.owns_cloned_strings.
	if bag != nil && len(bag.items) > 0 {
		write_idx := 0
		for read_idx in 0 ..< len(bag.items) {
			d := &bag.items[read_idx]
			if is_suppressed(d, base_offset, line_starts[:], directives[:], targets[:]) {
				res.suppressed_count += 1
				if bag.owns_cloned_strings {
					diag.diag_destroy_cloned(d, bag.allocator)
				}
				continue
			}
			if write_idx != read_idx {
				bag.items[write_idx] = d^
			}
			write_idx += 1
		}
		if write_idx < len(bag.items) {
			resize(&bag.items, write_idx)
			recount_bag(bag)
		}
	}

	// Emit X12998 (lint/unknown-suppression) for unrecognized rule names/globs.
	unknown_sev, emit_unknown := to_diag_severity(rule_severity(rule_cfg, .Lint_Unknown_Suppression))
	for unk in unknowns {
		res.unknown_count += 1
		if bag != nil && emit_unknown {
			suggestion, has_sugg := closest_rule_name(unk.text, 2)
			d := diag.Diagnostic{
				span      = unk.span,
				source_id = source_id,
				code      = DIAG_X_LINT_UNKNOWN_SUPPRESSION,
				severity  = unknown_sev,
				tag       = "lint/unknown-suppression",
				found     = unk.text,
				expected  = suggestion if has_sugg else "valid rule name or domain/*",
				hint      = "replace with closest rule name" if has_sugg else "run 'mimir lint --list-rules' to view valid rules",
			}
			if has_sugg && sp.is_valid(unk.span) {
				diag.diag_set_fix(&d, diag.Fix_Edit{span = unk.span, replacement = suggestion}, .Suggestion)
			}
			diag.bag_push(bag, d)
		}
	}

	// Emit X12999 (lint/unused-suppression) with .Safe fix when all targeted domains are active.
	unused_sev, emit_unused := to_diag_severity(rule_severity(rule_cfg, .Lint_Unused_Suppression))
	for dir in directives {
		if dir.kind == .Enable {
			continue
		}
		// Avoid noisy double-reporting if a directive contained ONLY unknown rule names.
		if !dir.wildcard && dir.target_count == 0 && dir.unknown_count > 0 {
			continue
		}

		if dir.wildcard {
			if dir.used {
				continue
			}
			if (LINT_PARTS_ALL & active_parts) != LINT_PARTS_ALL {
				continue
			}
			res.unused_count += 1
			if bag != nil && emit_unused {
				d := diag.Diagnostic{
					span      = dir.span,
					source_id = source_id,
					code      = DIAG_X_LINT_UNUSED_SUPPRESSION,
					severity  = unused_sev,
					tag       = "lint/unused-suppression",
					found     = dir.directive_text,
					hint      = "remove unused suppression directive",
				}
				if sp.is_valid(dir.delete_span) {
					diag.diag_set_fix(&d, diag.Fix_Edit{span = dir.delete_span, replacement = dir.delete_replacement}, .Safe)
				}
				diag.bag_push(bag, d)
			}
			continue
		}

		dir_targets := targets[dir.target_start : dir.target_start + dir.target_count]
		if !dir.used {
			// Entire directive suppressed nothing: report unused ONLY if every targeted domain is active.
			all_active := true
			for t in dir_targets {
				req := pattern_required_parts(t.pattern)
				if (req & active_parts) != req {
					all_active = false
					break
				}
			}
			if !all_active {
				continue
			}
			res.unused_count += 1
			if bag != nil && emit_unused {
				d := diag.Diagnostic{
					span      = dir.span,
					source_id = source_id,
					code      = DIAG_X_LINT_UNUSED_SUPPRESSION,
					severity  = unused_sev,
					tag       = "lint/unused-suppression",
					found     = dir.directive_text,
					hint      = "remove unused suppression directive",
				}
				if sp.is_valid(dir.delete_span) && dir.unknown_count == 0 {
					diag.diag_set_fix(&d, diag.Fix_Edit{span = dir.delete_span, replacement = dir.delete_replacement}, .Safe)
				}
				diag.bag_push(bag, d)
			}
			continue
		}

		// Multi-rule directive was partially used: report individual unused rule tokens (no whole-line delete).
		for t in dir_targets {
			if t.used {
				continue
			}
			req := pattern_required_parts(t.pattern)
			if (req & active_parts) != req {
				continue
			}
			res.unused_count += 1
			if bag != nil && emit_unused {
				d := diag.Diagnostic{
					span      = t.span,
					source_id = source_id,
					code      = DIAG_X_LINT_UNUSED_SUPPRESSION,
					severity  = unused_sev,
					tag       = "lint/unused-suppression",
					found     = t.pattern,
					hint      = "remove unused rule from suppression directive",
				}
				diag.bag_push(bag, d)
			}
		}
	}

	return res
}

// --- Internal scanner & matcher ---

@(private = "file")
_Scan_State :: struct {
	src:         string,
	base_offset: u32,
	cur_line:    u32,
	line_start:  u32,
	directives:  ^[dynamic]Parsed_Directive,
	targets:     ^[dynamic]Rule_Target,
	unknowns:    ^[dynamic]Unknown_Rule,
	line_starts: ^[dynamic]u32,
}

@(private = "file", require_results)
_resolve_scan_mode :: proc "contextless" (
	mode: Suppression_Scan_Mode,
	sf: ^source.Source_File,
) -> Suppression_Scan_Mode {
	if mode != .Auto {
		return mode
	}
	if sf != nil {
		#partial switch sf.desc.host {
		case .Astro:
			return .Astro
		case .Svelte:
			return .Svelte
		case .JSX:
			return .JSX
		}
		if .JSX in sf.desc.features {
			return .JSX
		}
		p := sf.path
		if _path_has_suffix_ci(p, ".astro") {
			return .Astro
		}
		if _path_has_suffix_ci(p, ".svelte") {
			return .Svelte
		}
		if _path_has_suffix_ci(p, ".jsx") || _path_has_suffix_ci(p, ".tsx") {
			return .JSX
		}
		if _path_has_suffix_ci(p, ".css") {
			return .CSS
		}
		if _path_has_suffix_ci(p, ".html") ||
			_path_has_suffix_ci(p, ".htm") ||
			_path_has_suffix_ci(p, ".md") ||
			_path_has_suffix_ci(p, ".markdown") ||
			_path_has_suffix_ci(p, ".xml") ||
			_path_has_suffix_ci(p, ".svg") ||
			_path_has_suffix_ci(p, ".toml") ||
			_path_has_suffix_ci(p, ".yaml") ||
			_path_has_suffix_ci(p, ".yml") {
			return .Markup
		}
	}
	return .JS_TS
}

@(private = "file")
scan_directives :: proc(
	src: string,
	base_offset: u32,
	mode: Suppression_Scan_Mode,
	directives: ^[dynamic]Parsed_Directive,
	targets: ^[dynamic]Rule_Target,
	unknowns: ^[dynamic]Unknown_Rule,
	line_starts: ^[dynamic]u32,
) {
	_, _ = append(line_starts, u32(0))
	st := _Scan_State{
		src         = src,
		base_offset = base_offset,
		directives  = directives,
		targets     = targets,
		unknowns    = unknowns,
		line_starts = line_starts,
	}
	n := len(src)
	switch mode {
	case .Auto, .JS_TS:
		_scan_js_range(&st, 0, n, false)
	case .JSX:
		_scan_js_range(&st, 0, n, true)
	case .CSS:
		_scan_css_range(&st, 0, n)
	case .Markup:
		_scan_markup_range(&st, 0, n, false, true)
	case .Svelte:
		_scan_markup_range(&st, 0, n, false, true)
	case .Astro:
		_scan_astro(&st, 0, n)
	}
}

@(private = "file")
_record_line :: #force_inline proc(st: ^_Scan_State, next_pos: int) {
	st.cur_line += 1
	st.line_start = u32(next_pos)
	_, _ = append(st.line_starts, st.line_start)
}

@(private = "file")
_advance_newlines :: proc(st: ^_Scan_State, start, end: int) {
	src := st.src
	i := start
	for i < end {
		if src[i] == '\n' {
			i += 1
			_record_line(st, i)
		} else if src[i] == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
		} else {
			i += 1
		}
	}
}

@(private = "file")
_scan_astro :: proc(st: ^_Scan_State, start, end: int) {
	src := st.src
	i := start
	if i + 3 <= end && src[i] == 0xEF && src[i + 1] == 0xBB && src[i + 2] == 0xBF {
		i += 3
	}
	fm_start := i
	for fm_start < end && (src[fm_start] == ' ' || src[fm_start] == '\t' || src[fm_start] == '\r' || src[fm_start] == '\n') {
		fm_start += 1
	}
	if _is_astro_fence_line(src, fm_start, end) {
		body_start := _after_line_pos(src, fm_start, end)
		_advance_newlines(st, start, body_start)
		if close_pos, close_end, found := _find_astro_frontmatter_end(src, body_start, end); found {
			_scan_js_range(st, body_start, close_pos, false)
			_advance_newlines(st, close_pos, close_end)
			_scan_markup_range(st, close_end, end, true, true)
			return
		}
		_scan_js_range(st, body_start, end, false)
		return
	}
	_scan_markup_range(st, start, end, true, true)
}

@(private = "file")
_scan_markup_range :: proc(
	st: ^_Scan_State,
	start, end: int,
	allow_astro_expr: bool,
	scan_embedded: bool,
) {
	src := st.src
	i := start
	for i < end {
		c := src[i]
		if c == '\n' {
			i += 1
			_record_line(st, i)
			continue
		}
		if c == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
			continue
		}

		// HTML / Svelte / Astro comment: <!-- ... -->
		if c == '<' && i + 3 < end && src[i + 1] == '!' && src[i + 2] == '-' && src[i + 3] == '-' {
			comment_start := i
			start_line := st.cur_line
			start_line_start := st.line_start
			body_start := i + 4
			i += 4
			body_end := end
			for i < end {
				if src[i] == '-' && i + 2 < end && src[i + 1] == '-' && src[i + 2] == '>' {
					body_end = i
					i += 3
					break
				}
				if src[i] == '\n' {
					i += 1
					_record_line(st, i)
				} else if src[i] == '\r' {
					if i + 1 < end && src[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					_record_line(st, i)
				} else {
					i += 1
				}
			}
			comment_end := i
			maybe_parse_comment(
				st,
				comment_start,
				comment_end,
				body_start,
				body_end,
				start_line,
				st.cur_line,
				start_line_start,
				.None,
			)
			continue
		}

		// Astro template expression container block comment: {/* ... */}
		if allow_astro_expr && c == '/' && i + 1 < end && src[i + 1] == '*' {
			comment_start := i
			start_line := st.cur_line
			start_line_start := st.line_start
			body_start := i + 2
			i += 2
			body_end := end
			for i < end {
				if src[i] == '*' && i + 1 < end && src[i + 1] == '/' {
					body_end = i
					i += 2
					break
				}
				if src[i] == '\n' {
					i += 1
					_record_line(st, i)
				} else if src[i] == '\r' {
					if i + 1 < end && src[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					_record_line(st, i)
				} else {
					i += 1
				}
			}
			comment_end := i
			maybe_parse_comment(
				st,
				comment_start,
				comment_end,
				body_start,
				body_end,
				start_line,
				st.cur_line,
				start_line_start,
				.Markup_Container,
			)
			continue
		}

		// Embedded <script> (JS/TS) and <style> (CSS) blocks in HTML/Svelte/Astro.
		if scan_embedded && c == '<' {
			if tag_after, is_sc := _match_open_raw_tag(src, i, end, "script"); is_sc {
				tag_end, self_closing := _skip_open_tag_end(st, tag_after, end)
				i = tag_end
				if !self_closing && i < end {
					close_start, close_end := _find_close_raw_tag(src, i, end, "script")
					_scan_js_range(st, i, close_start, false)
					_advance_newlines(st, close_start, close_end)
					i = close_end
				}
				continue
			}
			if tag_after, is_st := _match_open_raw_tag(src, i, end, "style"); is_st {
				tag_end, self_closing := _skip_open_tag_end(st, tag_after, end)
				i = tag_end
				if !self_closing && i < end {
					close_start, close_end := _find_close_raw_tag(src, i, end, "style")
					_scan_css_range(st, i, close_start)
					_advance_newlines(st, close_start, close_end)
					i = close_end
				}
				continue
			}
		}

		i += 1
	}
}

@(private = "file")
_scan_css_range :: proc(st: ^_Scan_State, start, end: int) {
	src := st.src
	i := start
	for i < end {
		c := src[i]
		if c == '\n' {
			i += 1
			_record_line(st, i)
			continue
		}
		if c == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
			continue
		}
		if c == '"' || c == '\'' {
			quote := c
			i += 1
			for i < end {
				sc := src[i]
				if sc == '\\' {
					if i + 1 < end {
						if src[i + 1] == '\r' && i + 2 < end && src[i + 2] == '\n' {
							i += 3
							_record_line(st, i)
						} else if src[i + 1] == '\n' || src[i + 1] == '\r' {
							i += 2
							_record_line(st, i)
						} else {
							i += 2
						}
					} else {
						i += 1
					}
					continue
				}
				if sc == quote {
					i += 1
					break
				}
				if sc == '\n' || sc == '\r' {
					break
				}
				i += 1
			}
			continue
		}
		if c == '/' && i + 1 < end && src[i + 1] == '*' {
			comment_start := i
			start_line := st.cur_line
			start_line_start := st.line_start
			body_start := i + 2
			i += 2
			body_end := end
			for i < end {
				if src[i] == '*' && i + 1 < end && src[i + 1] == '/' {
					body_end = i
					i += 2
					break
				}
				if src[i] == '\n' {
					i += 1
					_record_line(st, i)
				} else if src[i] == '\r' {
					if i + 1 < end && src[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					_record_line(st, i)
				} else {
					i += 1
				}
			}
			comment_end := i
			maybe_parse_comment(
				st,
				comment_start,
				comment_end,
				body_start,
				body_end,
				start_line,
				st.cur_line,
				start_line_start,
				.None,
			)
			continue
		}
		i += 1
	}
}

@(private = "file")
_scan_js_range :: proc(st: ^_Scan_State, start, end: int, is_jsx: bool) {
	src := st.src

	// Template-literal expression nesting stack (supports nested `a ${`b ${c}`}`).
	tmpl_depth := 0
	tmpl_braces: [32]u32 = ---
	regex_allowed := true
	block_container_mode: _Container_Mode = .JSX_Heuristic if is_jsx else .None

	i := start
	for i < end {
		c := src[i]

		// Line terminators preserve regex_allowed.
		if c == '\n' {
			i += 1
			_record_line(st, i)
			continue
		}
		if c == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
			continue
		}

		// Horizontal whitespace preserves regex_allowed.
		if c == ' ' || c == '\t' || c == '\v' || c == '\f' {
			i += 1
			continue
		}

		// Track braces inside template interpolation ${...}.
		if tmpl_depth > 0 {
			if c == '{' {
				tmpl_braces[tmpl_depth - 1] += 1
				i += 1
				regex_allowed = true
				continue
			}
			if c == '}' {
				if tmpl_braces[tmpl_depth - 1] > 0 {
					tmpl_braces[tmpl_depth - 1] -= 1
					i += 1
					regex_allowed = true
					continue
				}
				// Re-enter enclosing template literal body.
				entered_expr: bool
				i, entered_expr = scan_template_body(st, i + 1, end, &tmpl_depth)
				regex_allowed = entered_expr
				continue
			}
		}

		// JSX closing tag `</tag>` — skip so `/` is never misparsed as a regex literal start.
		if is_jsx && c == '<' && i + 1 < end && src[i + 1] == '/' {
			i += 2
			for i < end && src[i] != '>' && src[i] != '\n' && src[i] != '\r' {
				i += 1
			}
			if i < end && src[i] == '>' {
				i += 1
			}
			regex_allowed = false
			continue
		}

		// Double-quoted or single-quoted string literal (terminates on unescaped newline).
		if c == '"' || c == '\'' {
			quote := c
			i += 1
			for i < end {
				sc := src[i]
				if sc == '\\' {
					if i + 1 < end {
						if src[i + 1] == '\r' && i + 2 < end && src[i + 2] == '\n' {
							i += 3
							_record_line(st, i)
						} else if src[i + 1] == '\n' || src[i + 1] == '\r' {
							i += 2
							_record_line(st, i)
						} else {
							i += 2
						}
					} else {
						i += 1
					}
					continue
				}
				if sc == quote {
					i += 1
					break
				}
				if sc == '\n' || sc == '\r' {
					break
				}
				i += 1
			}
			regex_allowed = false
			continue
		}

		// Template literal opening backtick.
		if c == '`' {
			i += 1
			if tmpl_depth < len(tmpl_braces) {
				tmpl_braces[tmpl_depth] = 0
				tmpl_depth += 1
			}
			entered_expr: bool
			i, entered_expr = scan_template_body(st, i, end, &tmpl_depth)
			regex_allowed = entered_expr
			continue
		}

		// Slash: line comment, block comment, regex literal, or division.
		if c == '/' {
			if i + 1 < end && src[i + 1] == '/' {
				comment_start := i
				comment_line := st.cur_line
				comment_line_start := st.line_start
				body_start := i + 2
				i += 2
				for i < end && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
				comment_end := i
				maybe_parse_comment(
					st,
					comment_start,
					comment_end,
					body_start,
					comment_end,
					comment_line,
					comment_line,
					comment_line_start,
					.None,
				)
				continue
			}

			if i + 1 < end && src[i + 1] == '*' {
				comment_start := i
				start_line := st.cur_line
				start_line_start := st.line_start
				body_start := i + 2
				i += 2
				body_end := end
				for i < end {
					if src[i] == '*' && i + 1 < end && src[i + 1] == '/' {
						body_end = i
						i += 2
						break
					}
					if src[i] == '\n' {
						i += 1
						_record_line(st, i)
					} else if src[i] == '\r' {
						if i + 1 < end && src[i + 1] == '\n' {
							i += 2
						} else {
							i += 1
						}
						_record_line(st, i)
					} else {
						i += 1
					}
				}
				comment_end := i
				maybe_parse_comment(
					st,
					comment_start,
					comment_end,
					body_start,
					body_end,
					start_line,
					st.cur_line,
					start_line_start,
					block_container_mode,
				)
				continue
			}

			if regex_allowed {
				if next_i, ok := _try_skip_js_regex(src, i, end); ok {
					i = next_i
					regex_allowed = false
					continue
				}
			}

			i += 1
			regex_allowed = true
			continue
		}

		// HTML comment: <!-- ... -->
		if c == '<' && i + 3 < end && src[i + 1] == '!' && src[i + 2] == '-' && src[i + 3] == '-' {
			comment_start := i
			start_line := st.cur_line
			start_line_start := st.line_start
			body_start := i + 4
			i += 4
			body_end := end
			for i < end {
				if src[i] == '-' && i + 2 < end && src[i + 1] == '-' && src[i + 2] == '>' {
					body_end = i
					i += 3
					break
				}
				if src[i] == '\n' {
					i += 1
					_record_line(st, i)
				} else if src[i] == '\r' {
					if i + 1 < end && src[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					_record_line(st, i)
				} else {
					i += 1
				}
			}
			comment_end := i
			maybe_parse_comment(
				st,
				comment_start,
				comment_end,
				body_start,
				body_end,
				start_line,
				st.cur_line,
				start_line_start,
				.None,
			)
			continue
		}

		// Numeric literal.
		if c >= '0' && c <= '9' {
			i += 1
			for i < end && (_is_word_byte(src[i]) || src[i] == '.') {
				i += 1
			}
			regex_allowed = false
			continue
		}

		// Identifier / keyword.
		if _is_ident_start_byte(c) || c >= 0x80 {
			id_start := i
			i += 1
			for i < end && (_is_word_byte(src[i]) || src[i] >= 0x80) {
				i += 1
			}
			regex_allowed = _is_regex_preceding_keyword(src[id_start:i])
			continue
		}

		// Punctuation regex_allowed transitions.
		switch c {
		case ')', ']', '.':
			regex_allowed = false
		case '(', '[', '{', '}', ',', ';', ':', '!', '?', '&', '|', '^', '~', '+', '-', '*', '%', '=', '<', '>':
			regex_allowed = true
		}
		i += 1
	}
}

@(private = "file")
scan_template_body :: proc(
	st: ^_Scan_State,
	pos, end: int,
	tmpl_depth: ^int,
) -> (next_pos: int, entered_expr: bool) {
	src := st.src
	i := pos
	for i < end {
		c := src[i]
		if c == '\\' {
			if i + 1 < end {
				if src[i + 1] == '\r' && i + 2 < end && src[i + 2] == '\n' {
					i += 3
					_record_line(st, i)
				} else if src[i + 1] == '\n' || src[i + 1] == '\r' {
					i += 2
					_record_line(st, i)
				} else {
					i += 2
				}
			} else {
				i += 1
			}
			continue
		}
		if c == '`' {
			i += 1
			if tmpl_depth^ > 0 {
				tmpl_depth^ -= 1
			}
			return i, false
		}
		if c == '$' && i + 1 < end && src[i + 1] == '{' {
			// Suspend template body; main loop scans JS expression until matching '}'.
			return i + 2, true
		}
		if c == '\n' {
			i += 1
			_record_line(st, i)
			continue
		}
		if c == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
			continue
		}
		i += 1
	}
	return i, false
}

@(private = "file", require_results)
_try_skip_js_regex :: proc "contextless" (src: string, pos, end: int) -> (int, bool) {
	i := pos + 1
	if i >= end {
		return pos, false
	}
	in_class := false
	for i < end {
		c := src[i]
		if c == '\n' || c == '\r' {
			return pos, false
		}
		if c == '\\' {
			if i + 1 >= end || src[i + 1] == '\n' || src[i + 1] == '\r' {
				return pos, false
			}
			i += 2
			continue
		}
		if c == '[' {
			in_class = true
			i += 1
			continue
		}
		if c == ']' {
			in_class = false
			i += 1
			continue
		}
		if c == '/' && !in_class {
			i += 1
			for i < end && ((src[i] >= 'a' && src[i] <= 'z') || (src[i] >= 'A' && src[i] <= 'Z')) {
				i += 1
			}
			return i, true
		}
		i += 1
	}
	return pos, false
}

@(private = "file")
maybe_parse_comment :: proc(
	st: ^_Scan_State,
	comment_start, comment_end: int,
	body_start, body_end: int,
	start_line, end_line: u32,
	start_line_start: u32,
	container_mode: _Container_Mode,
) {
	if body_end <= body_start {
		return
	}
	src := st.src
	base_offset := st.base_offset

	// Skip leading ASCII whitespace inside the comment body.
	p := body_start
	for p < body_end && is_ascii_ws(src[p]) {
		p += 1
	}
	if p >= body_end {
		return
	}

	rest := src[p:body_end]
	kind: Directive_Kind
	kw_len := 0
	if match_directive_kw(rest, "mimir-lint-disable-next-line") {
		kind = .Disable_Next_Line
		kw_len = len("mimir-lint-disable-next-line")
	} else if match_directive_kw(rest, "mimir-lint-disable-line") {
		kind = .Disable_Line
		kw_len = len("mimir-lint-disable-line")
	} else if match_directive_kw(rest, "mimir-lint-disable-file") {
		kind = .Disable_File
		kw_len = len("mimir-lint-disable-file")
	} else if match_directive_kw(rest, "mimir-lint-disable") {
		kind = .Disable
		kw_len = len("mimir-lint-disable")
	} else if match_directive_kw(rest, "mimir-lint-enable") {
		kind = .Enable
		kw_len = len("mimir-lint-enable")
	} else {
		return
	}

	arg_pos := p + kw_len
	target_start := len(st.targets)
	unknown_start := len(st.unknowns)
	saw_any_token := false

	// Parse comma- or whitespace-separated rule names/globs before optional "-- reason".
	for arg_pos < body_end {
		for arg_pos < body_end && (is_ascii_ws(src[arg_pos]) || src[arg_pos] == ',') {
			arg_pos += 1
		}
		if arg_pos >= body_end {
			break
		}
		// "--" starts an optional human/agent reason.
		if src[arg_pos] == '-' && arg_pos + 1 < body_end && src[arg_pos + 1] == '-' {
			break
		}
		tok_start := arg_pos
		for arg_pos < body_end && !is_ascii_ws(src[arg_pos]) && src[arg_pos] != ',' {
			arg_pos += 1
		}
		tok := src[tok_start:arg_pos]
		if len(tok) == 0 {
			continue
		}
		saw_any_token = true
		tok_span := sp.from_bounds(base_offset + u32(tok_start), base_offset + u32(arg_pos))
		if is_valid_rule_pattern(tok) {
			_, _ = append(st.targets, Rule_Target{pattern = tok, span = tok_span})
		} else {
			_, _ = append(st.unknowns, Unknown_Rule{text = tok, span = tok_span})
		}
	}

	comment_span := sp.from_bounds(base_offset + u32(comment_start), base_offset + u32(comment_end))
	delete_span, delete_repl := compute_delete_span(
		src,
		base_offset,
		comment_start,
		comment_end,
		int(start_line_start),
		container_mode,
	)

	_, _ = append(
		st.directives,
		Parsed_Directive{
			span               = comment_span,
			delete_span        = delete_span,
			delete_replacement = delete_repl,
			directive_text     = src[p : p + kw_len],
			target_start       = target_start,
			target_count       = len(st.targets) - target_start,
			unknown_start      = unknown_start,
			unknown_count      = len(st.unknowns) - unknown_start,
			start_line         = start_line,
			end_line           = end_line,
			kind               = kind,
			wildcard           = !saw_any_token,
		},
	)
}

@(private = "file")
compute_delete_span :: proc "contextless" (
	src: string,
	base_offset: u32,
	comment_start, comment_end, start_line_start: int,
	container_mode: _Container_Mode,
) -> (del_span: sp.Span, replacement: string) {
	n := len(src)

	target_start := comment_start
	target_end := comment_end

	// JSX/TSX/Astro `{/* mimir-lint-disable-... */}` container expansion:
	// when only horizontal whitespace separates `{` from `/*` and `*/` from `}`,
	// remove the entire enclosing `{/* ... */}` so `--fix` never leaves illegal `{}`!
	if container_mode != .None &&
		comment_end - comment_start >= 4 &&
		src[comment_start] == '/' &&
		src[comment_start + 1] == '*' &&
		src[comment_end - 2] == '*' &&
		src[comment_end - 1] == '/' {
		left := comment_start
		for left > start_line_start && (src[left - 1] == ' ' || src[left - 1] == '\t') {
			left -= 1
		}
		right := comment_end
		for right < n && (src[right] == ' ' || src[right] == '\t') {
			right += 1
		}
		if left > start_line_start && src[left - 1] == '{' && right < n && src[right] == '}' {
			brace_open := left - 1
			if container_mode == .Markup_Container || _is_jsx_comment_container(src, brace_open) {
				target_start = brace_open
				target_end = right + 1
			}
		}
	}

	// Check if only horizontal whitespace precedes target_start on start_line.
	leading_only_ws := true
	for j := start_line_start; j < target_start; j += 1 {
		if src[j] != ' ' && src[j] != '\t' {
			leading_only_ws = false
			break
		}
	}

	// Check if only horizontal whitespace follows target_end before line terminator or EOF.
	trailing_only_ws := true
	after := target_end
	for after < n && src[after] != '\n' && src[after] != '\r' {
		if src[after] != ' ' && src[after] != '\t' {
			trailing_only_ws = false
			break
		}
		after += 1
	}

	if leading_only_ws && trailing_only_ws {
		del_end := after
		if del_end < n {
			if src[del_end] == '\r' && del_end + 1 < n && src[del_end + 1] == '\n' {
				del_end += 2
			} else if src[del_end] == '\n' || src[del_end] == '\r' {
				del_end += 1
			}
		}
		return sp.from_bounds(base_offset + u32(start_line_start), base_offset + u32(del_end)), ""
	}

	// Leading-on-line block comment followed by code (`    /* mimir-lint-disable-line ... */ code;`):
	// preserve the line's leading indentation and strip horizontal whitespace right after the comment.
	if leading_only_ws {
		del_end := target_end
		for del_end < n && (src[del_end] == ' ' || src[del_end] == '\t') {
			del_end += 1
		}
		return sp.from_bounds(base_offset + u32(target_start), base_offset + u32(del_end)), ""
	}

	// Inline trailing/embedded comment: trim immediately preceding spaces/tabs before the comment.
	del_start := target_start
	for del_start > start_line_start && (src[del_start - 1] == ' ' || src[del_start - 1] == '\t') {
		del_start -= 1
	}

	// Token-fusion guard for embedded comments (`return /* ... */value;` or `a-/* ... */-b`).
	repl := ""
	if del_start > 0 && target_end < n {
		if _would_fuse_tokens(src[del_start - 1], src[target_end]) {
			repl = " "
		}
	}
	return sp.from_bounds(base_offset + u32(del_start), base_offset + u32(target_end)), repl
}

@(private = "file", require_results)
_is_jsx_comment_container :: proc "contextless" (src: string, brace_open: int) -> bool {
	p := brace_open - 1
	for p >= 0 && is_ascii_ws(src[p]) {
		p -= 1
	}
	if p < 0 {
		return true
	}
	pb := src[p]
	if pb == '>' {
		// `=> { ... }` is an arrow function body; `<div> { ... }` is JSX!
		return !(p > 0 && src[p - 1] == '=')
	}
	switch pb {
	case ')', '=', ':', '(', '[', ',', '?', ';', '{':
		return false
	}
	if _is_word_byte(pb) {
		w_end := p + 1
		w_start := p
		for w_start > 0 && _is_word_byte(src[w_start - 1]) {
			w_start -= 1
		}
		switch src[w_start:w_end] {
		case "try", "else", "finally", "do", "return", "throw", "yield", "await", "export", "default":
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_would_fuse_tokens :: proc "contextless" (before, after: u8) -> bool {
	if (_is_word_byte(before) || before >= 0x80) && (_is_word_byte(after) || after >= 0x80) {
		return true
	}
	if before >= '0' && before <= '9' && after == '.' {
		return true
	}
	switch before {
	case '+':
		return after == '+' || after == '='
	case '-':
		return after == '-' || after == '=' || after == '>'
	case '/':
		return after == '/' || after == '*' || after == '='
	case '*':
		return after == '*' || after == '/' || after == '='
	case '=':
		return after == '=' || after == '>'
	case '!':
		return after == '='
	case '<':
		return after == '<' || after == '=' || after == '!'
	case '>':
		return after == '>' || after == '='
	case '&':
		return after == '&' || after == '='
	case '|':
		return after == '|' || after == '='
	case '?':
		return after == '?' || after == '.'
	case '.':
		return after == '.' || (after >= '0' && after <= '9')
	case '%', '^':
		return after == '='
	case '#':
		return _is_word_byte(after) || after >= 0x80
	}
	return false
}

@(private = "file", require_results)
_is_ident_start_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$'
}

@(private = "file", require_results)
_is_word_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return _is_ident_start_byte(b) || (b >= '0' && b <= '9')
}

@(private = "file", require_results)
_is_regex_preceding_keyword :: proc "contextless" (ident: string) -> bool {
	switch ident {
	case "return", "throw", "case", "in", "of", "typeof", "void", "delete",
		"new", "yield", "await", "else", "do", "instanceof", "export", "default":
		return true
	}
	return false
}

@(private = "file", require_results)
_ascii_lower_sup :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_path_has_suffix_ci :: proc "contextless" (s, lower_suffix: string) -> bool {
	if len(s) < len(lower_suffix) {
		return false
	}
	off := len(s) - len(lower_suffix)
	for i in 0 ..< len(lower_suffix) {
		if _ascii_lower_sup(s[off + i]) != lower_suffix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_astro_fence_line :: proc "contextless" (src: string, pos, end: int) -> bool {
	if pos + 3 > end || src[pos] != '-' || src[pos + 1] != '-' || src[pos + 2] != '-' {
		return false
	}
	j := pos + 3
	for j < end && (src[j] == ' ' || src[j] == '\t') {
		j += 1
	}
	return j == end || src[j] == '\n' || src[j] == '\r'
}

@(private = "file", require_results)
_after_line_pos :: proc "contextless" (src: string, pos, end: int) -> int {
	j := pos
	for j < end && src[j] != '\n' && src[j] != '\r' {
		j += 1
	}
	if j < end {
		if src[j] == '\r' && j + 1 < end && src[j + 1] == '\n' {
			return j + 2
		}
		return j + 1
	}
	return end
}

@(private = "file", require_results)
_find_astro_frontmatter_end :: proc "contextless" (src: string, body_start, end: int) -> (close_pos, close_end: int, found: bool) {
	i := body_start
	for i < end {
		ls := i
		for ls < end && (src[ls] == ' ' || src[ls] == '\t') {
			ls += 1
		}
		if _is_astro_fence_line(src, ls, end) {
			return i, _after_line_pos(src, ls, end), true
		}
		i = _after_line_pos(src, i, end)
	}
	return end, end, false
}

@(private = "file", require_results)
_match_open_raw_tag :: proc "contextless" (src: string, pos, end: int, lower_tag: string) -> (after_name: int, matched: bool) {
	tlen := len(lower_tag)
	if pos + 1 + tlen >= end || src[pos] != '<' {
		return pos, false
	}
	for k in 0 ..< tlen {
		if _ascii_lower_sup(src[pos + 1 + k]) != lower_tag[k] {
			return pos, false
		}
	}
	next_i := pos + 1 + tlen
	next_c := src[next_i]
	if is_ascii_ws(next_c) || next_c == '>' || next_c == '/' {
		return next_i, true
	}
	return pos, false
}

@(private = "file")
_skip_open_tag_end :: proc(st: ^_Scan_State, start, end: int) -> (tag_end: int, self_closing: bool) {
	src := st.src
	i := start
	for i < end {
		c := src[i]
		if c == '\n' {
			i += 1
			_record_line(st, i)
			continue
		}
		if c == '\r' {
			if i + 1 < end && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			_record_line(st, i)
			continue
		}
		if c == '"' || c == '\'' {
			q := c
			i += 1
			for i < end && src[i] != q {
				if src[i] == '\n' {
					i += 1
					_record_line(st, i)
				} else if src[i] == '\r' {
					if i + 1 < end && src[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
					_record_line(st, i)
				} else {
					i += 1
				}
			}
			if i < end {
				i += 1
			}
			continue
		}
		if c == '>' {
			sc := i > start && src[i - 1] == '/'
			return i + 1, sc
		}
		i += 1
	}
	return end, false
}

@(private = "file", require_results)
_find_close_raw_tag :: proc "contextless" (src: string, start, end: int, lower_tag: string) -> (close_start, close_end: int) {
	tlen := len(lower_tag)
	i := start
	for i + 2 + tlen <= end {
		if src[i] == '<' && src[i + 1] == '/' {
			ok := true
			for k in 0 ..< tlen {
				if _ascii_lower_sup(src[i + 2 + k]) != lower_tag[k] {
					ok = false
					break
				}
			}
			if ok {
				j := i + 2 + tlen
				if j == end || is_ascii_ws(src[j]) || src[j] == '>' {
					for j < end && src[j] != '>' {
						j += 1
					}
					if j < end {
						j += 1
					}
					return i, j
				}
			}
		}
		i += 1
	}
	return end, end
}

@(private = "file")
is_suppressed :: proc "contextless" (
	d: ^diag.Diagnostic,
	base_offset: u32,
	line_starts: []u32,
	directives: []Parsed_Directive,
	targets: []Rule_Target,
) -> bool {
	if !is_lint_code(u16(d.code)) {
		return false
	}

	local_off := d.span.start - base_offset if d.span.start >= base_offset else u32(0)
	d_line := lookup_line(line_starts, local_off)

	// 1. disable-line on the diagnostic's line.
	for &dir in directives {
		if dir.kind != .Disable_Line {
			continue
		}
		if d_line >= dir.start_line && d_line <= dir.end_line {
			if match_and_mark(&dir, d, targets) {
				return true
			}
		}
	}

	// 2. disable-next-line directly preceding the diagnostic's line.
	for &dir in directives {
		if dir.kind != .Disable_Next_Line {
			continue
		}
		if dir.end_line + 1 == d_line {
			if match_and_mark(&dir, d, targets) {
				return true
			}
		}
	}

	// 3. disable / enable region active at d.span.start.
	active_dir_idx := -1
	active_target_idx := -1
	for &dir, idx in directives {
		if dir.kind != .Disable && dir.kind != .Enable {
			continue
		}
		if dir.span.end > d.span.start {
			break
		}
		matched, tidx := directive_matches(&dir, d, targets)
		if !matched {
			continue
		}
		if dir.kind == .Disable {
			active_dir_idx = idx
			active_target_idx = tidx
		} else {
			active_dir_idx = -1
			active_target_idx = -1
		}
	}
	if active_dir_idx >= 0 {
		directives[active_dir_idx].used = true
		if active_target_idx >= 0 {
			targets[active_target_idx].used = true
		}
		return true
	}

	// 4. disable-file covering the entire file.
	for &dir in directives {
		if dir.kind != .Disable_File {
			continue
		}
		if match_and_mark(&dir, d, targets) {
			return true
		}
	}

	return false
}

@(private = "file")
directive_matches :: proc "contextless" (
	dir: ^Parsed_Directive,
	d: ^diag.Diagnostic,
	targets: []Rule_Target,
) -> (matched: bool, target_idx: int) {
	if dir.wildcard {
		return true, -1
	}
	for i in dir.target_start ..< dir.target_start + dir.target_count {
		if diag_matches_pattern(d, targets[i].pattern) {
			return true, i
		}
	}
	return false, -1
}

@(private = "file")
match_and_mark :: proc "contextless" (
	dir: ^Parsed_Directive,
	d: ^diag.Diagnostic,
	targets: []Rule_Target,
) -> bool {
	matched, tidx := directive_matches(dir, d, targets)
	if !matched {
		return false
	}
	dir.used = true
	if tidx >= 0 {
		targets[tidx].used = true
	}
	return true
}

@(private = "file")
lookup_line :: proc "contextless" (line_starts: []u32, local_offset: u32) -> u32 {
	n := len(line_starts)
	if n <= 1 {
		return 0
	}
	lo := 0
	hi := n - 1
	for lo < hi {
		mid := lo + (hi - lo + 1) / 2
		if line_starts[mid] <= local_offset {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return u32(lo)
}

@(private = "file")
match_directive_kw :: proc "contextless" (rest, kw: string) -> bool {
	if !str_has_prefix(rest, kw) {
		return false
	}
	if len(rest) == len(kw) {
		return true
	}
	next := rest[len(kw)]
	return is_ascii_ws(next)
}

@(private = "file")
is_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private = "file")
recount_bag :: proc "contextless" (b: ^diag.Diag_Bag) {
	errs: u32 = 0
	warns: u32 = 0
	for d in b.items {
		#partial switch d.severity {
		case .Error:
			errs += 1
		case .Warning:
			warns += 1
		}
	}
	b.error_count = errs
	b.warning_count = warns
}

@(private = "file", require_results)
_simd_any_u8x16 :: #force_inline proc "contextless" (v: simd.u8x16) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_max(v) != 0
	} else {
		return transmute(u16)simd.extract_msbs(v) != 0
	}
}

// Single-pass SIMD pre-filter: returns true iff `src` contains "mimir-lint-disable" or "mimir-lint-enable".
// Checks the rare 2-byte pair (`src[i] == 'm' && src[i + 5] == '-'`) 16 bytes at a time, skipping
// clean files with zero heap allocations and near memory-bandwidth speed.
@(private = "file", require_results)
_has_suppression_prefix :: proc "contextless" (src: string) -> bool {
	MIN_LEN :: len("mimir-lint-enable") // 17 bytes
	n := len(src)
	if n < MIN_LEN {
		return false
	}

	raw := raw_data(src)
	limit := n - MIN_LEN + 1 // last valid start index
	i := 0

	v_m := simd.u8x16('m')
	v_dash := simd.u8x16('-')

	// SIMD loop: each iteration checks 16 start positions [i ..< i+16].
	// Reads up to i + 15 + 5 = i + 20, which is strictly < n whenever i + 21 <= n.
	for i + 21 <= n {
		c0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		c5 := intrinsics.unaligned_load((^simd.u8x16)(raw[i + 5:]))
		both := simd.lanes_eq(c0, v_m) & simd.lanes_eq(c5, v_dash)
		if _simd_any_u8x16(both) {
			end_k := min(i + 16, limit)
			for k := i; k < end_k; k += 1 {
				#no_bounds_check if src[k] == 'm' && src[k + 5] == '-' {
					if _match_mimir_lint_directive_at(src, k) {
						return true
					}
				}
			}
		}
		i += 16
	}

	// Scalar tail for remaining valid start positions.
	for i < limit {
		#no_bounds_check if src[i] == 'm' && src[i + 5] == '-' {
			if _match_mimir_lint_directive_at(src, i) {
				return true
			}
		}
		i += 1
	}
	return false
}

@(private = "file", require_results)
_match_mimir_lint_directive_at :: #force_inline proc "contextless" (src: string, i: int) -> bool {
	if i + 11 > len(src) {
		return false
	}
	if src[i:i + 11] != "mimir-lint-" {
		return false
	}
	rest := src[i + 11:]
	return (len(rest) >= 7 && rest[:7] == "disable") || (len(rest) >= 6 && rest[:6] == "enable")
}
