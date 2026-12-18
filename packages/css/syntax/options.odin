#+vet explicit-allocators
package css_syntax

// Parsing goal / host embedding mode for a CSS source slice.
Css_Embedding_Kind :: enum u8 {
	Stylesheet          = 0,
	Embedded_Style      = 1,
	Inline_Declarations = 2,
	Styled_Snippet      = 3,
}

#assert(size_of(Css_Embedding_Kind) == 1)

// Opt-in CSS dialect and host-format syntax extensions.
Css_Dialect_Flag :: enum u8 {
	Css_Modules         = 0,
	Vue_Scoped          = 1,
	Svelte_Compat       = 2,
	Tailwind_V4         = 3,
	Allow_Line_Comments = 4,
	Custom_Media        = 5,
	Html_Quote_Entities = 6,
}

Css_Dialect_Flags :: bit_set[Css_Dialect_Flag; u16]
#assert(size_of(Css_Dialect_Flags) == 2 && align_of(Css_Dialect_Flags) == 2)

// Compact 4-byte CSS source configuration. Zero value {} is a standard `.css` Stylesheet.
Css_Source_Options :: struct {
	embedding: Css_Embedding_Kind,
	_pad:      u8,
	dialects:  Css_Dialect_Flags,
}

#assert(size_of(Css_Source_Options) == 4 && align_of(Css_Source_Options) == 2)

// Derive default Css_Source_Options from a file path (`.css`, `.module.css`, `.pcss`, `.module.pcss`).
// Unknown or empty paths return the zero-value standard `.css` Stylesheet options.
@(require_results)
css_options_from_path :: proc "contextless" (path: string) -> Css_Source_Options {
	basename := path_basename(path)
	if len(basename) == 0 {
		return {}
	}

	dot_idx := last_byte_index(basename, '.')
	if dot_idx <= 0 || dot_idx + 1 >= len(basename) {
		return {}
	}

	stem := basename[:dot_idx]
	ext := basename[dot_idx + 1:]

	if ascii_ieq(ext, "css") {
		if ends_with_dot_module(stem) {
			return Css_Source_Options{
				embedding = .Stylesheet,
				dialects  = {.Css_Modules},
			}
		}
		return Css_Source_Options{
			embedding = .Stylesheet,
			dialects  = {},
		}
	}

	if ascii_ieq(ext, "pcss") {
		dialects := Css_Dialect_Flags{.Custom_Media, .Allow_Line_Comments}
		if ends_with_dot_module(stem) {
			dialects += {.Css_Modules}
		}
		return Css_Source_Options{
			embedding = .Stylesheet,
			dialects  = dialects,
		}
	}

	return {}
}

// Return true iff flag is enabled in opts.dialects.
@(require_results)
css_options_has_dialect :: #force_inline proc "contextless" (
	opts: Css_Source_Options,
	flag: Css_Dialect_Flag,
) -> bool {
	return flag in opts.dialects
}

// Return true iff opts represents an embedded CSS fragment rather than a standalone stylesheet.
@(require_results)
css_options_is_embedded :: #force_inline proc "contextless" (opts: Css_Source_Options) -> bool {
	return opts.embedding != .Stylesheet
}

// --- Internal helpers ---

@(private = "file")
path_basename :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			return path[i + 1:]
		}
	}
	return path
}

@(private = "file")
last_byte_index :: proc "contextless" (s: string, target: u8) -> int {
	for i := len(s) - 1; i >= 0; i -= 1 {
		if s[i] == target {
			return i
		}
	}
	return -1
}

// Require at least one byte before ".module" so ".module.css" and "module.css" do not match.
@(private = "file")
ends_with_dot_module :: proc "contextless" (stem: string) -> bool {
	SUFFIX :: ".module"
	if len(stem) <= len(SUFFIX) {
		return false
	}
	return ascii_ieq(stem[len(stem) - len(SUFFIX):], SUFFIX)
}
