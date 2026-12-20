#+vet explicit-allocators
package mimir_workspace

// Recognized workspace file dialects.
File_Kind :: enum u8 {
	Unknown = 0,
	JS,
	MJS,
	CJS,
	JSX,
	TS,
	MTS,
	CTS,
	TSX,
	D_TS,
	Svelte,
	Astro,
	CSS,
	HTML,
	JSON,
	JSONC,
	YAML,
	XML,
	MD,
	TOML,
}

@(private = "file")
_CHECK_SOURCE_KINDS :: bit_set[File_Kind; u32]{
	.JS,
	.MJS,
	.CJS,
	.JSX,
	.TS,
	.MTS,
	.CTS,
	.TSX,
	.D_TS,
	.Svelte,
	.Astro,
}

@(private = "file", rodata)
_FILE_KIND_NAMES := [File_Kind]string{
	.Unknown = "unknown",
	.JS      = "js",
	.MJS     = "mjs",
	.CJS     = "cjs",
	.JSX     = "jsx",
	.TS      = "ts",
	.MTS     = "mts",
	.CTS     = "cts",
	.TSX     = "tsx",
	.D_TS    = "d.ts",
	.Svelte  = "svelte",
	.Astro   = "astro",
	.CSS     = "css",
	.HTML    = "html",
	.JSON    = "json",
	.JSONC   = "jsonc",
	.YAML    = "yaml",
	.XML     = "xml",
	.MD      = "md",
	.TOML    = "toml",
}

// Classifies a file path into its dialect using ASCII case-insensitive extension matching.
// Recognizes `.d.ts`, `.d.mts`, and `.d.cts` as `.D_TS`. Dotfiles without a stem (e.g. `.ts`)
// and paths without a recognized extension return `.Unknown`.
@(require_results)
classify_path :: proc "contextless" (path: string) -> File_Kind {
	base := _path_basename_any_sep(path)
	n := len(base)
	if n < 3 {
		return .Unknown
	}

	// Find last '.' in basename; must have at least one stem character before '.' and one ext char after.
	last_dot := -1
	for i := n - 1; i > 0; i -= 1 {
		if base[i] == '.' {
			last_dot = i
			break
		}
	}
	if last_dot <= 0 || last_dot == n - 1 {
		return .Unknown
	}

	ext := base[last_dot + 1:]
	switch len(ext) {
	case 2:
		if _ascii_eq_fold2(ext, 'j', 's') {
			return .JS
		}
		if _ascii_eq_fold2(ext, 't', 's') {
			if _has_d_prefix(base, last_dot) {
				return .D_TS
			}
			if _is_stemless_d_prefix(base, last_dot) {
				return .Unknown
			}
			return .TS
		}
		if _ascii_eq_fold2(ext, 'm', 'd') {
			return .MD
		}
	case 3:
		if _ascii_eq_fold3(ext, 'm', 'j', 's') {
			return .MJS
		}
		if _ascii_eq_fold3(ext, 'c', 'j', 's') {
			return .CJS
		}
		if _ascii_eq_fold3(ext, 'j', 's', 'x') {
			return .JSX
		}
		if _ascii_eq_fold3(ext, 'm', 't', 's') {
			if _has_d_prefix(base, last_dot) {
				return .D_TS
			}
			if _is_stemless_d_prefix(base, last_dot) {
				return .Unknown
			}
			return .MTS
		}
		if _ascii_eq_fold3(ext, 'c', 't', 's') {
			if _has_d_prefix(base, last_dot) {
				return .D_TS
			}
			if _is_stemless_d_prefix(base, last_dot) {
				return .Unknown
			}
			return .CTS
		}
		if _ascii_eq_fold3(ext, 't', 's', 'x') {
			return .TSX
		}
		if _ascii_eq_fold3(ext, 'c', 's', 's') {
			return .CSS
		}
		if _ascii_eq_fold3(ext, 'h', 't', 'm') {
			return .HTML
		}
		if _ascii_eq_fold3(ext, 'y', 'm', 'l') {
			return .YAML
		}
		if _ascii_eq_fold3(ext, 'x', 'm', 'l') {
			return .XML
		}
	case 4:
		if _ascii_eq_fold_str(ext, "html") {
			return .HTML
		}
		if _ascii_eq_fold_str(ext, "json") {
			return .JSON
		}
		if _ascii_eq_fold_str(ext, "yaml") {
			return .YAML
		}
		if _ascii_eq_fold_str(ext, "toml") {
			return .TOML
		}
	case 5:
		if _ascii_eq_fold_str(ext, "astro") {
			return .Astro
		}
		if _ascii_eq_fold_str(ext, "jsonc") {
			return .JSONC
		}
	case 6:
		if _ascii_eq_fold_str(ext, "svelte") {
			return .Svelte
		}
	case 8:
		if _ascii_eq_fold_str(ext, "markdown") {
			return .MD
		}
	}

	return .Unknown
}

// Returns the canonical lowercase name for `kind`.
@(require_results)
file_kind_name :: proc "contextless" (kind: File_Kind) -> string {
	return _FILE_KIND_NAMES[kind]
}

// Returns true iff `kind` is a JS/TS/Svelte/Astro source dialect checked by the typechecker.
@(require_results)
file_kind_is_check_source :: proc "contextless" (kind: File_Kind) -> bool {
	return kind in _CHECK_SOURCE_KINDS
}

// --- Internal ASCII & path helpers ---

@(private = "file", require_results)
_ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_ascii_eq_fold2 :: #force_inline proc "contextless" (s: string, a, b: u8) -> bool {
	return _ascii_lower(s[0]) == a && _ascii_lower(s[1]) == b
}

@(private = "file", require_results)
_ascii_eq_fold3 :: #force_inline proc "contextless" (s: string, a, b, c: u8) -> bool {
	return _ascii_lower(s[0]) == a && _ascii_lower(s[1]) == b && _ascii_lower(s[2]) == c
}

@(private = "file", require_results)
_ascii_eq_fold_str :: proc "contextless" (s: string, lower_target: string) -> bool {
	if len(s) != len(lower_target) {
		return false
	}
	for i in 0 ..< len(s) {
		if _ascii_lower(s[i]) != lower_target[i] {
			return false
		}
	}
	return true
}

// Returns true iff `base[:last_dot]` ends with `.d` (case-insensitive) and has a non-empty stem before `.d`.
@(private = "file", require_results)
_has_d_prefix :: #force_inline proc "contextless" (base: string, last_dot: int) -> bool {
	return last_dot > 2 && base[last_dot - 2] == '.' && _ascii_lower(base[last_dot - 1]) == 'd'
}

// Returns true iff `base[:last_dot]` is literally `.d` (case-insensitive) with no preceding stem (e.g. `.d.ts`).
@(private = "file", require_results)
_is_stemless_d_prefix :: #force_inline proc "contextless" (base: string, last_dot: int) -> bool {
	return last_dot == 2 && base[0] == '.' && _ascii_lower(base[1]) == 'd'
}

@(private = "file", require_results)
_path_basename_any_sep :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			return path[i + 1:]
		}
	}
	return path
}
