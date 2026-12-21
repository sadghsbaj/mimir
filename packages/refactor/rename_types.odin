#+vet explicit-allocators
package mimir_refactor

import "core:unicode"
import "core:unicode/utf8"
import "mimir:arena"
import config "../config"
import workspace "../workspace"

// =============================================================================
// Error & Configuration Types for `mimir refactor rename`
// =============================================================================

Rename_Error :: enum u8 {
	None = 0,
	Invalid_Options,
	Invalid_New_Name,
	Not_Found,
	Ambiguous_Target,
	Unsupported_Kind,
	Scope_Collision,
	Verification_Failed,
	Edit_Conflict,
	Index_Error,
	IO_Error,
	Write_Error,
	OOM,
}

Rename_Options :: struct {
	project_root: string,
	cfg:          ^config.Config,
	target:       string,
	new_name:     string,
	cache_dir:    string,
	dry_run:      bool,
	no_verify:    bool,
	threads:      int,
}

// =============================================================================
// Structured Output & Diagnostic Records (Arena-Owned by `Rename_Result`)
// =============================================================================

Rename_Candidate :: struct {
	rel_path: string,
	qualname: string,
	kind:     string,
	line:     i64,
}

Rename_Collision :: struct {
	rel_path: string,
	line:     u32,
	col:      u32,
	reason:   string,
}

Rename_Edit :: struct {
	byte_start: u32,
	byte_end:   u32,
	line:       u32,
	col:        u32,
	old_text:   string,
	new_text:   string,
}

Rename_File_Plan :: struct {
	rel_path:   string,
	abs_path:   string,
	file_kind:  workspace.File_Kind,
	old_source: string,
	new_source: string,
	edits:      []Rename_Edit,
}

Rename_Skipped_Heuristic :: struct {
	rel_path: string,
	line:     i64,
	col:      i64,
	kind:     string,
	from:     string,
}

Rename_Result :: struct {
	target_path:       string,
	target_qualname:   string,
	target_kind:       string,
	target_line:       i64,
	old_name:          string,
	new_name:          string,
	dry_run:           bool,
	no_op:             bool,
	verified:          bool,
	files:             []Rename_File_Plan,
	skipped_heuristic: []Rename_Skipped_Heuristic,
	candidates:        []Rename_Candidate,
	collisions:        []Rename_Collision,
	error_detail:      string,
	arena_mem:         arena.Arena,
	has_arena:         bool,
}

// Release all arena-owned memory held by `res`. Safe to call on zero-initialized results.
rename_result_destroy :: proc(res: ^Rename_Result) {
	if res == nil {
		return
	}
	if res.has_arena {
		arena.destroy(&res.arena_mem)
	}
	res^ = {}
}

// =============================================================================
// Supported Symbol Kind & Strict Identifier Validation
// =============================================================================

RENAME_SUPPORTED_KINDS_HELP :: "JS/TS functions, classes, methods, getters/setters, properties/fields, variables, consts, types, interfaces, enums, enum members, namespaces, Svelte components/snippets/props, CSS --custom-props"

// Return true iff a `mimir_map` symbol kind string can be safely renamed.
@(require_results)
is_supported_rename_kind :: proc "contextless" (kind: string) -> bool {
	switch kind {
	case "fn",
	     "class",
	     "method",
	     "get",
	     "set",
	     "prop",
	     "var",
	     "const",
	     "type",
	     "iface",
	     "enum",
	     "enummem",
	     "ns",
	     "component",
	     "snippet",
	     "cssvar":
		return true
	}
	return false
}

// Validate `<newName>` against the target symbol's kind and old name BEFORE touching anything.
// Returns `(true, "")` when valid, or `(false, actionable_reason)` when invalid.
@(require_results)
validate_rename_identifier :: proc(
	kind: string,
	old_name: string,
	new_name: string,
) -> (
	ok: bool,
	reason: string,
) {
	if len(new_name) == 0 {
		return false, "new name cannot be empty"
	}

	if kind == "cssvar" {
		return _validate_css_custom_prop_name(new_name)
	}

	is_private := len(old_name) > 0 && old_name[0] == '#'
	if is_private {
		if new_name[0] != '#' {
			return false, "private class member new name must start with '#'"
		}
		if len(new_name) < 2 {
			return false, "private class member new name must have an identifier after '#'"
		}
		if !_is_valid_js_ident_syntax(new_name[1:]) {
			return false, "private class member new name is not a valid JS/TS identifier after '#'"
		}
		return true, ""
	}

	if new_name[0] == '#' {
		return false, "normal JS/TS symbol name cannot start with '#' (only private class members start with '#')"
	}
	if new_name[0] >= '0' && new_name[0] <= '9' {
		return false, "JS/TS identifier cannot start with a digit"
	}
	if !_is_valid_js_ident_syntax(new_name) {
		return false, "not a valid JS/TS identifier"
	}
	if is_js_ts_reserved_keyword(new_name) {
		return false, "reserved JS/TS keyword cannot be used as an identifier"
	}
	return true, ""
}

// Pre-validate `<newName>` syntactically before DB/index lookup when kind is not yet known,
// rejecting obviously malformed empty strings or control characters early.
@(private = "package", require_results)
_rename_precheck_new_name :: proc(new_name: string) -> (ok: bool, reason: string) {
	if len(new_name) == 0 {
		return false, "new name cannot be empty"
	}
	// If it looks like a CSS custom property (`--...`), validate as CSS custom property;
	// if it starts with `#`, validate as private identifier; otherwise validate as normal JS/TS ident.
	if len(new_name) >= 2 && new_name[0] == '-' && new_name[1] == '-' {
		return _validate_css_custom_prop_name(new_name)
	}
	if new_name[0] == '#' {
		if len(new_name) < 2 || !_is_valid_js_ident_syntax(new_name[1:]) {
			return false, "invalid private identifier name"
		}
		return true, ""
	}
	if new_name[0] >= '0' && new_name[0] <= '9' {
		return false, "JS/TS identifier cannot start with a digit"
	}
	if !_is_valid_js_ident_syntax(new_name) {
		return false, "not a valid JS/TS identifier (or CSS --custom-property)"
	}
	if is_js_ts_reserved_keyword(new_name) {
		return false, "reserved JS/TS keyword cannot be used as an identifier"
	}
	return true, ""
}

@(private = "file", require_results)
_validate_css_custom_prop_name :: proc "contextless" (s: string) -> (ok: bool, reason: string) {
	if len(s) < 3 || s[0] != '-' || s[1] != '-' {
		return false, "CSS custom property must start with '--' and have length >= 3"
	}
	i := 2
	for i < len(s) {
		b := s[i]
		if b < 0x80 {
			if b <= 0x20 || b == 0x7F {
				return false, "CSS custom property cannot contain whitespace or control characters"
			}
			switch b {
			case '"', '\'', '(', ')', '{', '}', '[', ']', ':', ';', ',', '\\', '/', '*', '@', '!':
				return false, "CSS custom property contains disallowed CSS syntax character"
			}
			i += 1
		} else {
			r, sz := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && sz == 1 {
				return false, "CSS custom property contains invalid UTF-8"
			}
			i += sz
		}
	}
	return true, ""
}

@(private = "file", require_results)
_is_valid_js_ident_syntax :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	i := 0
	first := true
	for i < len(s) {
		b := s[i]
		if b < 0x80 {
			is_start := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$'
			is_digit := b >= '0' && b <= '9'
			if first {
				if !is_start {
					return false
				}
				first = false
			} else {
				if !is_start && !is_digit {
					return false
				}
			}
			i += 1
		} else {
			r, sz := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && sz == 1 {
				return false
			}
			if first {
				if !unicode.is_letter(r) {
					return false
				}
				first = false
			} else {
				if !unicode.is_letter(r) && !unicode.is_digit(r) && r != 0x200C && r != 0x200D {
					return false
				}
			}
			i += sz
		}
	}
	return !first
}

@(require_results)
is_js_ts_reserved_keyword :: proc "contextless" (s: string) -> bool {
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
	     "implements",
	     "import",
	     "in",
	     "instanceof",
	     "interface",
	     "let",
	     "new",
	     "null",
	     "package",
	     "private",
	     "protected",
	     "public",
	     "return",
	     "static",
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
