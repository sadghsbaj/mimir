#+vet explicit-allocators
package libs

import "mimir:arena"
import "mimir:ast"
import "mimir:source"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
Lib_Map_Entry :: struct {
	name:     string,
	filename: string,
}

// Complete canonical lib name -> lib.*.d.ts filename table mirroring
// `references/typescript-go/internal/tsoptions/enummaps.go`.
@(private = "file")
@(rodata)
CANONICAL_LIB_MAP := [?]Lib_Map_Entry{
	// JavaScript only
	{"es5", "lib.es5.d.ts"},
	{"es6", "lib.es2015.d.ts"},
	{"es2015", "lib.es2015.d.ts"},
	{"es7", "lib.es2016.d.ts"},
	{"es2016", "lib.es2016.d.ts"},
	{"es2017", "lib.es2017.d.ts"},
	{"es2018", "lib.es2018.d.ts"},
	{"es2019", "lib.es2019.d.ts"},
	{"es2020", "lib.es2020.d.ts"},
	{"es2021", "lib.es2021.d.ts"},
	{"es2022", "lib.es2022.d.ts"},
	{"es2023", "lib.es2023.d.ts"},
	{"es2024", "lib.es2024.d.ts"},
	{"es2025", "lib.es2025.d.ts"},
	{"esnext", "lib.esnext.d.ts"},

	// Default full bundles
	{"es5.full", "lib.d.ts"},
	{"es6.full", "lib.es6.d.ts"},
	{"es2015.full", "lib.es6.d.ts"},
	{"es2016.full", "lib.es2016.full.d.ts"},
	{"es2017.full", "lib.es2017.full.d.ts"},
	{"es2018.full", "lib.es2018.full.d.ts"},
	{"es2019.full", "lib.es2019.full.d.ts"},
	{"es2020.full", "lib.es2020.full.d.ts"},
	{"es2021.full", "lib.es2021.full.d.ts"},
	{"es2022.full", "lib.es2022.full.d.ts"},
	{"es2023.full", "lib.es2023.full.d.ts"},
	{"es2024.full", "lib.es2024.full.d.ts"},
	{"es2025.full", "lib.es2025.full.d.ts"},
	{"esnext.full", "lib.esnext.full.d.ts"},

	// Host only
	{"dom", "lib.dom.d.ts"},
	{"dom.iterable", "lib.dom.iterable.d.ts"},
	{"dom.asynciterable", "lib.dom.asynciterable.d.ts"},
	{"webworker", "lib.webworker.d.ts"},
	{"webworker.importscripts", "lib.webworker.importscripts.d.ts"},
	{"webworker.iterable", "lib.webworker.iterable.d.ts"},
	{"webworker.asynciterable", "lib.webworker.asynciterable.d.ts"},
	{"scripthost", "lib.scripthost.d.ts"},

	// ES2015+ By-feature options
	{"es2015.core", "lib.es2015.core.d.ts"},
	{"es2015.collection", "lib.es2015.collection.d.ts"},
	{"es2015.generator", "lib.es2015.generator.d.ts"},
	{"es2015.iterable", "lib.es2015.iterable.d.ts"},
	{"es2015.promise", "lib.es2015.promise.d.ts"},
	{"es2015.proxy", "lib.es2015.proxy.d.ts"},
	{"es2015.reflect", "lib.es2015.reflect.d.ts"},
	{"es2015.symbol", "lib.es2015.symbol.d.ts"},
	{"es2015.symbol.wellknown", "lib.es2015.symbol.wellknown.d.ts"},
	{"es2016.array.include", "lib.es2016.array.include.d.ts"},
	{"es2016.intl", "lib.es2016.intl.d.ts"},
	{"es2017.arraybuffer", "lib.es2017.arraybuffer.d.ts"},
	{"es2017.date", "lib.es2017.date.d.ts"},
	{"es2017.object", "lib.es2017.object.d.ts"},
	{"es2017.sharedmemory", "lib.es2017.sharedmemory.d.ts"},
	{"es2017.string", "lib.es2017.string.d.ts"},
	{"es2017.intl", "lib.es2017.intl.d.ts"},
	{"es2017.typedarrays", "lib.es2017.typedarrays.d.ts"},
	{"es2018.asyncgenerator", "lib.es2018.asyncgenerator.d.ts"},
	{"es2018.asynciterable", "lib.es2018.asynciterable.d.ts"},
	{"es2018.intl", "lib.es2018.intl.d.ts"},
	{"es2018.promise", "lib.es2018.promise.d.ts"},
	{"es2018.regexp", "lib.es2018.regexp.d.ts"},
	{"es2019.array", "lib.es2019.array.d.ts"},
	{"es2019.object", "lib.es2019.object.d.ts"},
	{"es2019.string", "lib.es2019.string.d.ts"},
	{"es2019.symbol", "lib.es2019.symbol.d.ts"},
	{"es2019.intl", "lib.es2019.intl.d.ts"},
	{"es2020.bigint", "lib.es2020.bigint.d.ts"},
	{"es2020.date", "lib.es2020.date.d.ts"},
	{"es2020.promise", "lib.es2020.promise.d.ts"},
	{"es2020.sharedmemory", "lib.es2020.sharedmemory.d.ts"},
	{"es2020.string", "lib.es2020.string.d.ts"},
	{"es2020.symbol.wellknown", "lib.es2020.symbol.wellknown.d.ts"},
	{"es2020.intl", "lib.es2020.intl.d.ts"},
	{"es2020.number", "lib.es2020.number.d.ts"},
	{"es2021.promise", "lib.es2021.promise.d.ts"},
	{"es2021.string", "lib.es2021.string.d.ts"},
	{"es2021.weakref", "lib.es2021.weakref.d.ts"},
	{"es2021.intl", "lib.es2021.intl.d.ts"},
	{"es2022.array", "lib.es2022.array.d.ts"},
	{"es2022.error", "lib.es2022.error.d.ts"},
	{"es2022.intl", "lib.es2022.intl.d.ts"},
	{"es2022.object", "lib.es2022.object.d.ts"},
	{"es2022.string", "lib.es2022.string.d.ts"},
	{"es2022.regexp", "lib.es2022.regexp.d.ts"},
	{"es2023.array", "lib.es2023.array.d.ts"},
	{"es2023.collection", "lib.es2023.collection.d.ts"},
	{"es2023.intl", "lib.es2023.intl.d.ts"},
	{"es2024.arraybuffer", "lib.es2024.arraybuffer.d.ts"},
	{"es2024.collection", "lib.es2024.collection.d.ts"},
	{"es2024.object", "lib.es2024.object.d.ts"},
	{"es2024.promise", "lib.es2024.promise.d.ts"},
	{"es2024.regexp", "lib.es2024.regexp.d.ts"},
	{"es2024.sharedmemory", "lib.es2024.sharedmemory.d.ts"},
	{"es2024.string", "lib.es2024.string.d.ts"},
	{"es2025.collection", "lib.es2025.collection.d.ts"},
	{"es2025.float16", "lib.es2025.float16.d.ts"},
	{"es2025.intl", "lib.es2025.intl.d.ts"},
	{"es2025.iterator", "lib.es2025.iterator.d.ts"},
	{"es2025.promise", "lib.es2025.promise.d.ts"},
	{"es2025.regexp", "lib.es2025.regexp.d.ts"},

	// Backward-compatibility aliases
	{"esnext.asynciterable", "lib.es2018.asynciterable.d.ts"},
	{"esnext.symbol", "lib.es2019.symbol.d.ts"},
	{"esnext.bigint", "lib.es2020.bigint.d.ts"},
	{"esnext.weakref", "lib.es2021.weakref.d.ts"},
	{"esnext.object", "lib.es2024.object.d.ts"},
	{"esnext.regexp", "lib.es2024.regexp.d.ts"},
	{"esnext.string", "lib.es2024.string.d.ts"},
	{"esnext.float16", "lib.es2025.float16.d.ts"},
	{"esnext.iterator", "lib.es2025.iterator.d.ts"},
	{"esnext.promise", "lib.es2025.promise.d.ts"},

	// ESNext By-feature options
	{"esnext.array", "lib.esnext.array.d.ts"},
	{"esnext.collection", "lib.esnext.collection.d.ts"},
	{"esnext.date", "lib.esnext.date.d.ts"},
	{"esnext.decorators", "lib.esnext.decorators.d.ts"},
	{"esnext.disposable", "lib.esnext.disposable.d.ts"},
	{"esnext.error", "lib.esnext.error.d.ts"},
	{"esnext.intl", "lib.esnext.intl.d.ts"},
	{"esnext.sharedmemory", "lib.esnext.sharedmemory.d.ts"},
	{"esnext.temporal", "lib.esnext.temporal.d.ts"},
	{"esnext.typedarrays", "lib.esnext.typedarrays.d.ts"},

	// Decorators
	{"decorators", "lib.decorators.d.ts"},
	{"decorators.legacy", "lib.decorators.legacy.d.ts"},
}

// Return the default canonical `lib.*.d.ts` bundle filename for a tsconfig `Target`,
// mirroring `references/typescript-go/internal/tsoptions/enummaps.go`.
@(require_results)
target_default_lib :: proc "contextless" (target: tsconfig.Target) -> string {
	switch target {
	case .ES2015:
		return "lib.es6.d.ts"
	case .ES2016:
		return "lib.es2016.full.d.ts"
	case .ES2017:
		return "lib.es2017.full.d.ts"
	case .ES2018:
		return "lib.es2018.full.d.ts"
	case .ES2019:
		return "lib.es2019.full.d.ts"
	case .ES2020:
		return "lib.es2020.full.d.ts"
	case .ES2021:
		return "lib.es2021.full.d.ts"
	case .ES2022:
		return "lib.es2022.full.d.ts"
	case .ES2023:
		return "lib.es2023.full.d.ts"
	case .ES2024:
		return "lib.es2024.full.d.ts"
	case .ESNext:
		return "lib.esnext.full.d.ts"
	}
	return "lib.es2022.full.d.ts"
}

// Map a case-insensitive lib name (e.g. "ES2022", "dom", "es2015.promise") OR canonical filename
// (e.g. "lib.es2022.d.ts", "lib.es6.d.ts", "lib.d.ts") to its canonical `lib.*.d.ts` filename.
@(require_results)
canonical_lib_filename :: proc "contextless" (name: string) -> (string, bool) {
	if len(name) == 0 {
		return "", false
	}
	for entry in CANONICAL_LIB_MAP {
		if ascii_eq_fold(name, entry.name) || ascii_eq_fold(name, entry.filename) {
			return entry.filename, true
		}
	}
	// Accept explicit `lib.es2015.full.d.ts` alias as well.
	if ascii_eq_fold(name, "lib.es2015.full.d.ts") {
		return "lib.es6.d.ts", true
	}
	return "", false
}

// Map a canonical `lib.*.d.ts` filename to its TypeScript source-tree (`src/lib/`) filename
// fallback (e.g. "lib.es5.d.ts" -> "es5.d.ts", "lib.dom.d.ts" -> "dom.generated.d.ts").
@(require_results)
source_tree_lib_filename :: proc "contextless" (canonical: string) -> string {
	if ascii_eq_fold(canonical, "lib.d.ts") {
		return "es5.full.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.es6.d.ts") {
		return "es2015.full.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.dom.d.ts") {
		return "dom.generated.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.dom.iterable.d.ts") {
		return "dom.iterable.generated.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.dom.asynciterable.d.ts") {
		return "dom.asynciterable.generated.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.webworker.d.ts") {
		return "webworker.generated.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.webworker.iterable.d.ts") {
		return "webworker.iterable.generated.d.ts"
	}
	if ascii_eq_fold(canonical, "lib.webworker.asynciterable.d.ts") {
		return "webworker.asynciterable.generated.d.ts"
	}
	if len(canonical) > 4 && ascii_eq_fold(canonical[:4], "lib.") {
		return canonical[4:]
	}
	return canonical
}

// Reject empty names, path separators (`/`, `\`), NUL bytes, and parent-directory traversal (`..`).
@(private = "package", require_results)
_is_safe_lib_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || name == "." || name == ".." {
		return false
	}
	for i in 0 ..< len(name) {
		ch := name[i]
		if ch == '/' || ch == '\\' || ch == 0 {
			return false
		}
		if ch == '.' && i + 1 < len(name) && name[i + 1] == '.' {
			return false
		}
	}
	return true
}

// Scan `prog.comments` for `.Is_Triple_Slash` `/// <reference lib="..." />` directives,
// returning a deduplicated slice of referenced lib names (canonicalized when recognized) in source order.
@(require_results)
extract_reference_libs :: proc(
	sf: ^source.Source_File,
	prog: ^ast.Program,
	a: ^arena.Arena,
) -> []string {
	if sf == nil || prog == nil || a == nil || len(prog.comments) == 0 {
		return nil
	}

	refs: [dynamic; 64]string
	for c in prog.comments {
		if .Is_Triple_Slash not_in c.flags {
			continue
		}
		raw_content, ok := source.slice(sf, c.content_span)
		if !ok || len(raw_content) < 2 || raw_content[0] != '/' {
			continue
		}
		lib_ref, found := parse_triple_slash_lib(raw_content[1:])
		if !found || len(lib_ref) == 0 {
			continue
		}

		// Canonicalize known lib names; preserve safe custom names for VFS tests and reject path traversal.
		resolved: string
		if canon, is_known := canonical_lib_filename(lib_ref); is_known {
			resolved = canon
		} else {
			if !_is_safe_lib_name(lib_ref) {
				continue
			}
			cloned, _ := arena.alloc_string(a, lib_ref)
			resolved = cloned
		}

		dup := false
		for existing in refs {
			if existing == resolved {
				dup = true
				break
			}
		}
		if !dup {
			append(&refs, resolved)
		}
	}

	if len(refs) == 0 {
		return nil
	}
	out, err := arena.alloc_slice_clone(a, refs[:])
	if err != nil {
		return nil
	}
	return out
}

// Fast zero-AST scanner for leading `/// <reference lib="..." />` directives directly from raw
// `.d.ts` source text (skipping UTF-8 BOM, whitespace, `/* ... */` headers, and `//` comments).
// Enables expanding the full lib DAG before parsing `.d.ts` files in parallel.
@(require_results)
extract_reference_libs_from_text :: proc(
	text: string,
	a: ^arena.Arena,
) -> []string {
	if len(text) == 0 || a == nil {
		return nil
	}

	refs: [dynamic; 64]string
	n := len(text)
	i := 0
	// Skip optional UTF-8 BOM.
	if n >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
		i = 3
	}

	for i < n {
		// Skip whitespace.
		for i < n && (text[i] == ' ' || text[i] == '\t' || text[i] == '\r' || text[i] == '\n') {
			i += 1
		}
		if i + 1 >= n || text[i] != '/' {
			break
		}
		if text[i + 1] == '*' {
			// Skip block comment `/* ... */`.
			i += 2
			closed := false
			for i + 1 < n {
				if text[i] == '*' && text[i + 1] == '/' {
					i += 2
					closed = true
					break
				}
				i += 1
			}
			if !closed {
				break
			}
			continue
		}
		if text[i + 1] == '/' {
			line_start := i + 2
			line_end := line_start
			for line_end < n && text[line_end] != '\n' && text[line_end] != '\r' {
				line_end += 1
			}
			// Check triple-slash `/// ...`
			if line_start < line_end && text[line_start] == '/' {
				if lib_ref, found := parse_triple_slash_lib(text[line_start + 1:line_end]); found && len(lib_ref) > 0 {
					resolved: string
					if canon, is_known := canonical_lib_filename(lib_ref); is_known {
						resolved = canon
					} else {
						if !_is_safe_lib_name(lib_ref) {
							i = line_end
							continue
						}
						cloned, _ := arena.alloc_string(a, lib_ref)
						resolved = cloned
					}
					dup := false
					for existing in refs {
						if existing == resolved {
							dup = true
							break
						}
					}
					if !dup && len(refs) < cap(refs) {
						append(&refs, resolved)
					}
				}
			}
			i = line_end
			continue
		}
		break
	}

	if len(refs) == 0 {
		return nil
	}
	out, err := arena.alloc_slice_clone(a, refs[:])
	if err != nil {
		return nil
	}
	return out
}

// Parse `/// <reference lib="name" />` from the slice immediately following `///`.
// Matches TypeScript's triple-slash syntax: optional whitespace, `<reference`, `lib="..."` or `lib='...'`, `/>`.
@(require_results)
parse_triple_slash_lib :: proc "contextless" (s: string) -> (string, bool) {
	i := 0
	n := len(s)

	// Skip leading horizontal whitespace.
	for i < n && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i >= n || s[i] != '<' {
		return "", false
	}
	i += 1

	// Skip optional whitespace before `reference`.
	for i < n && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i + 9 > n || !ascii_eq_fold(s[i:i + 9], "reference") {
		return "", false
	}
	i += 9

	// Require at least one whitespace character after `reference`.
	if i >= n || (s[i] != ' ' && s[i] != '\t') {
		return "", false
	}

	// Scan attributes until `/>` or end of line.
	for i < n {
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= n || s[i] == '/' || s[i] == '>' {
			break
		}

		// Read attribute name.
		name_start := i
		for i < n && is_attr_name_char(s[i]) {
			i += 1
		}
		attr_name := s[name_start:i]
		if len(attr_name) == 0 {
			return "", false
		}

		// Optional whitespace before `=`.
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= n || s[i] != '=' {
			return "", false
		}
		i += 1

		// Optional whitespace after `=`.
		for i < n && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= n || (s[i] != '"' && s[i] != '\'') {
			return "", false
		}
		quote := s[i]
		i += 1

		val_start := i
		for i < n && s[i] != quote {
			i += 1
		}
		if i >= n {
			return "", false
		}
		val := s[val_start:i]
		i += 1 // skip closing quote

		if ascii_eq_fold(attr_name, "lib") {
			// Verify valid closing `/>` follows (after optional whitespace).
			j := i
			for j < n && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if j + 1 < n && s[j] == '/' && s[j + 1] == '>' {
				return val, true
			}
			// Allow additional attributes before `/>`.
			for j < n - 1 {
				if s[j] == '/' && s[j + 1] == '>' {
					return val, true
				}
				j += 1
			}
			return "", false
		}
	}

	return "", false
}

// --- Internal helpers ---

@(private = "file", require_results)
is_attr_name_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
}

@(private, require_results)
ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private, require_results)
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
