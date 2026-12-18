#+vet explicit-allocators
package regex

import "core:unicode/utf8"
import "mimir:diag"
import sp "mimir:span"

// Validate and parse a raw regular expression flags string (e.g. `"gimsu"`).
// Rejects unknown/non-ASCII flags, duplicate flags, and simultaneous `u` + `v` with `DIAG_R_INVALID_FLAGS`.
@(require_results)
parse_flags :: proc(
	flags_text: string,
	opts: Parse_Options = {},
	bag: ^diag.Diag_Bag = nil,
) -> (
	flags: Flags,
	ok: bool,
) {
	offset := 0
	for offset < len(flags_text) {
		r, width := utf8.decode_rune_in_string(flags_text[offset:])
		start := u32(offset)
		end := u32(offset + width)
		offset += width

		flag, valid := flag_from_code_point(u32(r))
		if !valid {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"unknown_flag",
				"one of d, g, i, m, s, u, v, y",
				flags_text[start:end],
				"Valid RegExp flags are d, g, i, m, s, u, v, y",
			)
			return {}, false
		}

		if flag in flags {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"duplicate_flag",
				"unique flag",
				flags_text[start:end],
				"Remove the duplicate RegExp flag",
			)
			return {}, false
		}

		if (flag == .Unicode && .Unicode_Sets in flags) ||
		   (flag == .Unicode_Sets && .Unicode in flags) {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"conflicting_unicode_flags",
				"either u or v flag",
				flags_text[start:end],
				"Flags u and v are mutually exclusive; v is a superset of u",
			)
			return {}, false
		}

		flags += {flag}
	}

	return flags, true
}

@(private, require_results)
parse_flags_from_reader :: proc(
	r: ^Reader,
	opts: Parse_Options,
	bag: ^diag.Diag_Bag,
) -> (
	flags: Flags,
	ok: bool,
) {
	for {
		cp, has := reader_peek(r)
		if !has {
			break
		}
		start := r.offset
		reader_advance(r)
		end := r.offset

		flag, valid := flag_from_code_point(cp)
		if !valid {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"unknown_flag",
				"one of d, g, i, m, s, u, v, y",
				reader_slice(r, start, end),
				"Valid RegExp flags are d, g, i, m, s, u, v, y",
			)
			return {}, false
		}

		if flag in flags {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"duplicate_flag",
				"unique flag",
				reader_slice(r, start, end),
				"Remove the duplicate RegExp flag",
			)
			return {}, false
		}

		if (flag == .Unicode && .Unicode_Sets in flags) ||
		   (flag == .Unicode_Sets && .Unicode in flags) {
			emit_flag_error(
				bag,
				opts,
				start,
				end,
				"conflicting_unicode_flags",
				"either u or v flag",
				reader_slice(r, start, end),
				"Flags u and v are mutually exclusive; v is a superset of u",
			)
			return {}, false
		}

		flags += {flag}
	}

	return flags, true
}

@(private = "file", require_results)
flag_from_code_point :: #force_inline proc "contextless" (cp: u32) -> (Flag, bool) {
	switch cp {
	case 'g':
		return .Global, true
	case 'i':
		return .Ignore_Case, true
	case 'm':
		return .Multiline, true
	case 's':
		return .Dot_All, true
	case 'u':
		return .Unicode, true
	case 'y':
		return .Sticky, true
	case 'd':
		return .Has_Indices, true
	case 'v':
		return .Unicode_Sets, true
	}
	return .Global, false
}

@(private = "file")
emit_flag_error :: proc(
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
	start, end: u32,
	tag, expected, found, hint: string,
) {
	if bag == nil {
		return
	}
	diag.bag_push(bag, diag.Diagnostic{
		span      = sp.from_bounds(opts.flags_base_offset + start, opts.flags_base_offset + end),
		source_id = opts.source_id,
		code      = diag.DIAG_R_INVALID_FLAGS,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}
