#+vet explicit-allocators
package resolver

import "mimir:arena"
import "mimir:ast"
import sp "mimir:span"

// Kind of recognized TypeScript triple-slash reference directive.
Triple_Slash_Kind :: enum u8 {
	Path           = 0, // /// <reference path="..." />
	Types          = 1, // /// <reference types="..." />
	Lib            = 2, // /// <reference lib="..." />
	No_Default_Lib = 3, // /// <reference no-default-lib="true" />
}

// Optional `resolution-mode` attribute value on `/// <reference types="..." />`.
Triple_Slash_Resolution_Mode :: enum u8 {
	None    = 0,
	Import  = 1,
	Require = 2,
}

// Parsed leading triple-slash directive with zero-copy value slice and exact host-coordinate spans.
Triple_Slash_Directive :: struct {
	value:           string,
	span:            sp.Span,
	value_span:      sp.Span,
	kind:            Triple_Slash_Kind,
	resolution_mode: Triple_Slash_Resolution_Mode,
	preserve:        bool,
}

// Result of scanning a program's leading comments for triple-slash directives.
Triple_Slash_Scan_Result :: struct {
	directives:     []Triple_Slash_Directive,
	no_default_lib: bool,
}

// Scan leading comments of `prog` for TypeScript triple-slash reference directives.
// Stops as soon as comments reach the first directive (`"use strict"`) or statement in `prog`.
// Performs zero allocations per comment and allocates the returned slice once in `a` (zero allocs if none found).
@(require_results)
scan_triple_slash_directives :: proc(
	a: ^arena.Arena,
	prog: ^ast.Program,
	source_text: string,
) -> Triple_Slash_Scan_Result {
	if prog == nil || len(prog.comments) == 0 {
		return {}
	}

	stop_offset := u32(max(u32))
	if len(prog.directives) > 0 && prog.directives[0] != nil {
		d_span := prog.directives[0].span
		if sp.is_valid(d_span) && d_span.start < stop_offset {
			stop_offset = d_span.start
		}
	}
	if len(prog.body) > 0 {
		s_span := ast.stmt_span(prog.body[0])
		if sp.is_valid(s_span) && s_span.start < stop_offset {
			stop_offset = s_span.start
		}
	}

	return scan_triple_slash_comments(
		a,
		prog.comments,
		stop_offset,
		prog.source_desc.base_offset,
		source_text,
	)
}

// Lower-level scanner operating directly on `comments` with an explicit `first_code_offset`
// and `base_offset` (host coordinate origin of `source_text`).
@(require_results)
scan_triple_slash_comments :: proc(
	a: ^arena.Arena,
	comments: []ast.Comment,
	first_code_offset: u32,
	base_offset: u32,
	source_text: string,
) -> Triple_Slash_Scan_Result {
	if len(comments) == 0 {
		return {}
	}

	INLINE_CAP :: 32
	inline_buf: [dynamic; INLINE_CAP]Triple_Slash_Directive
	overflow: [dynamic]Triple_Slash_Directive
	using_overflow := false
	no_default_lib := false

	for &c in comments {
		if !sp.is_valid(c.span) {
			continue
		}
		if c.span.start >= first_code_offset {
			break
		}
		if c.kind != .Line || .Is_Triple_Slash not_in c.flags {
			continue
		}
		if c.span.start < base_offset || c.span.end < c.span.start {
			continue
		}
		local_start := c.span.start - base_offset
		local_end := c.span.end - base_offset
		if uint(local_end) > uint(len(source_text)) {
			continue
		}

		raw := source_text[local_start:local_end]
		dir, ok := parse_triple_slash_comment(raw, c.span)
		if !ok {
			continue
		}

		if dir.kind == .No_Default_Lib {
			no_default_lib = true
		}

		if !using_overflow {
			if len(inline_buf) < INLINE_CAP {
				append(&inline_buf, dir)
			} else if a != nil {
				using_overflow = true
				overflow = make([dynamic]Triple_Slash_Directive, 0, INLINE_CAP * 2, arena.allocator(a))
				append(&overflow, ..inline_buf[:])
				append(&overflow, dir)
			}
		} else {
			append(&overflow, dir)
		}
	}

	if using_overflow {
		return Triple_Slash_Scan_Result{
			directives     = overflow[:],
			no_default_lib = no_default_lib,
		}
	}

	if len(inline_buf) == 0 {
		return Triple_Slash_Scan_Result{
			directives     = nil,
			no_default_lib = no_default_lib,
		}
	}

	if a == nil {
		return Triple_Slash_Scan_Result{
			directives     = nil,
			no_default_lib = no_default_lib,
		}
	}

	out, err := arena.alloc_slice_clone(a, inline_buf[:])
	if err != nil {
		return Triple_Slash_Scan_Result{
			directives     = nil,
			no_default_lib = no_default_lib,
		}
	}

	return Triple_Slash_Scan_Result{
		directives     = out,
		no_default_lib = no_default_lib,
	}
}

// Parse a single triple-slash line comment slice (starting with `///`).
// Returns (directive, true) for recognized `<reference ... />` directives;
// returns ({}, false) for `<amd-module ... />`, `<amd-dependency ... />`, or non-directive comments.
@(require_results)
parse_triple_slash_comment :: proc "contextless" (
	raw: string,
	comment_span: sp.Span,
) -> (
	dir: Triple_Slash_Directive,
	ok: bool,
) {
	if len(raw) < 3 || raw[0] != '/' || raw[1] != '/' || raw[2] != '/' {
		return {}, false
	}

	pos := _ts_skip_blanks(raw, 3)
	if pos >= len(raw) || raw[pos] != '<' {
		return {}, false
	}
	pos += 1

	tag_start := pos
	for pos < len(raw) && _ts_is_name_char(raw[pos]) {
		pos += 1
	}
	tag := raw[tag_start:pos]
	if len(tag) == 0 {
		return {}, false
	}

	// Gracefully ignore AMD directives and any non-<reference> XML tags.
	if !_ts_eq_ascii_ci(tag, "reference") {
		return {}, false
	}

	has_path := false
	has_types := false
	has_lib := false
	has_no_default_lib := false

	path_val := ""
	path_span := sp.SPAN_NONE
	types_val := ""
	types_span := sp.SPAN_NONE
	lib_val := ""
	lib_span := sp.SPAN_NONE
	ndl_val := ""
	ndl_span := sp.SPAN_NONE

	res_mode := Triple_Slash_Resolution_Mode.None
	preserve := false
	closed := false

	for pos < len(raw) {
		pos = _ts_skip_blanks(raw, pos)
		if pos + 1 < len(raw) && raw[pos] == '/' && raw[pos + 1] == '>' {
			closed = true
			pos += 2
			break
		}

		name_start := pos
		for pos < len(raw) && _ts_is_name_char(raw[pos]) {
			pos += 1
		}
		if pos == name_start {
			return {}, false
		}
		attr_name := raw[name_start:pos]

		pos = _ts_skip_blanks(raw, pos)
		if pos >= len(raw) || raw[pos] != '=' {
			return {}, false
		}
		pos = _ts_skip_blanks(raw, pos + 1)
		if pos >= len(raw) {
			return {}, false
		}

		quote := raw[pos]
		if quote != '"' && quote != '\'' {
			return {}, false
		}
		pos += 1
		val_start := pos
		for pos < len(raw) && raw[pos] != quote {
			pos += 1
		}
		if pos >= len(raw) {
			return {}, false
		}
		val_end := pos
		pos += 1 // consume closing quote

		val := raw[val_start:val_end]
		val_span := sp.from_bounds(comment_span.start + u32(val_start), comment_span.start + u32(val_end))

		if _ts_eq_ascii_ci(attr_name, "path") {
			has_path = true
			path_val = val
			path_span = val_span
		} else if _ts_eq_ascii_ci(attr_name, "types") {
			has_types = true
			types_val = val
			types_span = val_span
		} else if _ts_eq_ascii_ci(attr_name, "lib") {
			has_lib = true
			lib_val = val
			lib_span = val_span
		} else if _ts_eq_ascii_ci(attr_name, "no-default-lib") {
			has_no_default_lib = true
			ndl_val = val
			ndl_span = val_span
		} else if _ts_eq_ascii_ci(attr_name, "resolution-mode") {
			if _ts_eq_ascii_ci(val, "import") {
				res_mode = .Import
			} else if _ts_eq_ascii_ci(val, "require") {
				res_mode = .Require
			}
		} else if _ts_eq_ascii_ci(attr_name, "preserve") {
			preserve = _ts_eq_ascii_ci(val, "true")
		}
	}

	if !closed {
		return {}, false
	}

	// Trailing characters after `/>` must be horizontal whitespace / CR only.
	pos = _ts_skip_blanks(raw, pos)
	if pos < len(raw) && raw[pos] == '\r' {
		pos += 1
	}
	if pos != len(raw) {
		return {}, false
	}

	if has_no_default_lib && _ts_eq_ascii_ci(ndl_val, "true") {
		return Triple_Slash_Directive{
			value      = ndl_val,
			span       = comment_span,
			value_span = ndl_span,
			kind       = .No_Default_Lib,
			preserve   = preserve,
		}, true
	}

	if has_types {
		return Triple_Slash_Directive{
			value           = types_val,
			span            = comment_span,
			value_span      = types_span,
			kind            = .Types,
			resolution_mode = res_mode,
			preserve        = preserve,
		}, true
	}

	if has_lib {
		return Triple_Slash_Directive{
			value      = lib_val,
			span       = comment_span,
			value_span = lib_span,
			kind       = .Lib,
			preserve   = preserve,
		}, true
	}

	if has_path {
		return Triple_Slash_Directive{
			value      = path_val,
			span       = comment_span,
			value_span = path_span,
			kind       = .Path,
			preserve   = preserve,
		}, true
	}

	return {}, false
}

@(private = "file", require_results)
_ts_skip_blanks :: #force_inline proc "contextless" (s: string, pos: int) -> int {
	i := pos
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\v' || s[i] == '\f') {
		i += 1
	}
	return i
}

@(private = "file", require_results)
_ts_is_name_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-'
}

@(private = "file", require_results)
_ts_eq_ascii_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}
