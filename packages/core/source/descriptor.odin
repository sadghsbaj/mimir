#+vet explicit-allocators
package source

// Primary source language of a file or embedded script section.
Language :: enum u8 {
	JavaScript            = 0,
	TypeScript            = 1,
	TypeScript_Definition = 2,
}

// ECMAScript parsing goal / module system classification.
Module_Kind :: enum u8 {
	Script      = 0,
	Module      = 1,
	Unambiguous = 2,
	CommonJS    = 3,
}

// Surrounding host container format for JSX or embedded SFC formats.
Host_Format :: enum u8 {
	None   = 0,
	JSX    = 1,
	Svelte = 2,
	Vue    = 3,
	Astro  = 4,
}

// Recognized file extensions mapped by descriptor_from_path.
File_Extension :: enum u8 {
	Unknown = 0,
	JS,
	MJS,
	CJS,
	JSX,
	TS,
	MTS,
	CTS,
	TSX,
	Svelte,
	Vue,
	Astro,
}

// Fine-grained syntax dialect and host feature toggles.
Syntax_Feature :: enum u8 {
	TypeScript             = 0,
	TypeScript_Definition  = 1,
	JSX                    = 2,
	Decorators             = 3,
	Explicit_Resource_Mgmt = 4,
	Embedded_Script        = 5,
	Embedded_Expression    = 6,
	Svelte_Runes           = 7,
	Vue_Macros             = 8,
}

Syntax_Features :: bit_set[Syntax_Feature; u32]

// Compact 12-byte descriptor of language, module goal, host format, and base byte offset.
Source_Descriptor :: struct {
	language:    Language,
	module_kind: Module_Kind,
	host:        Host_Format,
	extension:   File_Extension,
	features:    Syntax_Features,
	base_offset: u32,
}

#assert(size_of(Source_Descriptor) == 12 && align_of(Source_Descriptor) == 4)

// Construct a JavaScript Source_Descriptor.
@(require_results)
descriptor_js :: proc "contextless" (kind: Module_Kind = .Unambiguous) -> Source_Descriptor {
	return Source_Descriptor{
		language    = .JavaScript,
		module_kind = kind,
		host        = .None,
		extension   = .Unknown,
		features    = {},
		base_offset = 0,
	}
}

// Construct a TypeScript Source_Descriptor.
@(require_results)
descriptor_ts :: proc "contextless" (kind: Module_Kind = .Unambiguous) -> Source_Descriptor {
	return Source_Descriptor{
		language    = .TypeScript,
		module_kind = kind,
		host        = .None,
		extension   = .Unknown,
		features    = {.TypeScript},
		base_offset = 0,
	}
}

// Construct a TypeScript declaration (.d.ts) Source_Descriptor.
@(require_results)
descriptor_dts :: proc "contextless" (kind: Module_Kind = .Module) -> Source_Descriptor {
	return Source_Descriptor{
		language    = .TypeScript_Definition,
		module_kind = kind,
		host        = .None,
		extension   = .Unknown,
		features    = {.TypeScript, .TypeScript_Definition},
		base_offset = 0,
	}
}

// Construct a JavaScript JSX (.jsx) Source_Descriptor.
@(require_results)
descriptor_jsx :: proc "contextless" (kind: Module_Kind = .Unambiguous) -> Source_Descriptor {
	return Source_Descriptor{
		language    = .JavaScript,
		module_kind = kind,
		host        = .JSX,
		extension   = .JSX,
		features    = {.JSX},
		base_offset = 0,
	}
}

// Construct a TypeScript JSX (.tsx) Source_Descriptor.
@(require_results)
descriptor_tsx :: proc "contextless" (kind: Module_Kind = .Unambiguous) -> Source_Descriptor {
	return Source_Descriptor{
		language    = .TypeScript,
		module_kind = kind,
		host        = .JSX,
		extension   = .TSX,
		features    = {.TypeScript, .JSX},
		base_offset = 0,
	}
}

// Derive a Source_Descriptor from a file path extension, including .d.ts/.d.mts/.d.cts/.d.<ext>.ts.
@(require_results)
descriptor_from_path :: proc "contextless" (path: string) -> (Source_Descriptor, bool) {
	basename := path_basename(path)
	if len(basename) == 0 {
		return {}, false
	}

	dot_idx := last_byte_index(basename, '.')
	if dot_idx <= 0 || dot_idx + 1 >= len(basename) {
		return {}, false
	}

	stem := basename[:dot_idx]
	ext := basename[dot_idx + 1:]

	if ascii_eq_fold(ext, "js") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Unambiguous,
			host        = .None,
			extension   = .JS,
			features    = {},
		}, true
	}
	if ascii_eq_fold(ext, "mjs") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .None,
			extension   = .MJS,
			features    = {},
		}, true
	}
	if ascii_eq_fold(ext, "cjs") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .CommonJS,
			host        = .None,
			extension   = .CJS,
			features    = {},
		}, true
	}
	if ascii_eq_fold(ext, "jsx") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Unambiguous,
			host        = .JSX,
			extension   = .JSX,
			features    = {.JSX},
		}, true
	}
	if ascii_eq_fold(ext, "ts") {
		if stem_is_dts(stem) {
			return Source_Descriptor{
				language    = .TypeScript_Definition,
				module_kind = .Unambiguous,
				host        = .None,
				extension   = .TS,
				features    = {.TypeScript, .TypeScript_Definition},
			}, true
		}
		return Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Unambiguous,
			host        = .None,
			extension   = .TS,
			features    = {.TypeScript},
		}, true
	}
	if ascii_eq_fold(ext, "mts") {
		if stem_is_dts(stem) {
			return Source_Descriptor{
				language    = .TypeScript_Definition,
				module_kind = .Module,
				host        = .None,
				extension   = .MTS,
				features    = {.TypeScript, .TypeScript_Definition},
			}, true
		}
		return Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .None,
			extension   = .MTS,
			features    = {.TypeScript},
		}, true
	}
	if ascii_eq_fold(ext, "cts") {
		if stem_is_dts(stem) {
			return Source_Descriptor{
				language    = .TypeScript_Definition,
				module_kind = .CommonJS,
				host        = .None,
				extension   = .CTS,
				features    = {.TypeScript, .TypeScript_Definition},
			}, true
		}
		return Source_Descriptor{
			language    = .TypeScript,
			module_kind = .CommonJS,
			host        = .None,
			extension   = .CTS,
			features    = {.TypeScript},
		}, true
	}
	if ascii_eq_fold(ext, "tsx") {
		return Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Unambiguous,
			host        = .JSX,
			extension   = .TSX,
			features    = {.TypeScript, .JSX},
		}, true
	}
	if ascii_eq_fold(ext, "svelte") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Svelte,
			extension   = .Svelte,
			features    = {.Embedded_Script, .Svelte_Runes},
		}, true
	}
	if ascii_eq_fold(ext, "vue") {
		return Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Vue,
			extension   = .Vue,
			features    = {.Embedded_Script, .Vue_Macros},
		}, true
	}
	if ascii_eq_fold(ext, "astro") {
		return Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
		}, true
	}

	return {}, false
}

// Return true iff descriptor targets TypeScript (including .d.ts).
@(require_results)
descriptor_is_ts :: #force_inline proc "contextless" (d: Source_Descriptor) -> bool {
	return(
		d.language == .TypeScript ||
		d.language == .TypeScript_Definition ||
		.TypeScript in d.features \
	)
}

// Return true iff descriptor targets a TypeScript declaration file (.d.ts/.d.mts/.d.cts).
@(require_results)
descriptor_is_dts :: #force_inline proc "contextless" (d: Source_Descriptor) -> bool {
	return d.language == .TypeScript_Definition || .TypeScript_Definition in d.features
}

// Return true iff JSX syntax is enabled.
@(require_results)
descriptor_is_jsx :: #force_inline proc "contextless" (d: Source_Descriptor) -> bool {
	return d.host == .JSX || .JSX in d.features
}

// Return true iff module_kind is explicitly ES Module.
@(require_results)
descriptor_is_module :: #force_inline proc "contextless" (d: Source_Descriptor) -> bool {
	return d.module_kind == .Module
}

// Return true iff module_kind is explicitly CommonJS.
@(require_results)
descriptor_is_commonjs :: #force_inline proc "contextless" (d: Source_Descriptor) -> bool {
	return d.module_kind == .CommonJS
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

@(private = "file")
ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file")
ascii_eq_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if ascii_lower(a[i]) != ascii_lower(b[i]) {
			return false
		}
	}
	return true
}

@(private = "file")
ends_with_dot_d :: proc "contextless" (s: string) -> bool {
	// Require at least one byte before ".d" (so ".d.ts" and "d.ts" return false).
	if len(s) <= 2 {
		return false
	}
	return s[len(s) - 2] == '.' && ascii_lower(s[len(s) - 1]) == 'd'
}

// Match Oxc/TypeScript declaration file stems:
//   "<name>.d"         (from "<name>.d.ts", "<name>.d.mts", "<name>.d.cts")
//   "<name>.d.<ext>"   (from "<name>.d.<ext>.ts", e.g. "foo.d.css.ts")
// Rejects "d.ts", ".d.ts", ".d.css.ts", "foo.d..ts".
@(private = "file")
stem_is_dts :: proc "contextless" (stem: string) -> bool {
	if ends_with_dot_d(stem) {
		return true
	}
	prev_dot := last_byte_index(stem, '.')
	if prev_dot <= 0 || prev_dot + 1 >= len(stem) {
		return false
	}
	return ends_with_dot_d(stem[:prev_dot])
}
