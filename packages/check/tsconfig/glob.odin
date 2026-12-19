#+vet explicit-allocators
package tsconfig

// Default excluded directory segments applied when tsconfig has no explicit `exclude`.
@(rodata)
DEFAULT_EXCLUDE_DIRS := [3]string{
	"node_modules",
	"bower_components",
	"jspm_packages",
}

// Return true iff `path` has a recognized TypeScript file extension:
// `.ts`, `.tsx`, `.mts`, `.cts`, `.d.ts`, `.d.mts`, `.d.cts` (ASCII case-insensitive).
@(require_results)
is_ts_file :: proc "contextless" (path: string) -> bool {
	base := glob_basename(path)
	if len(base) < 4 {
		return false
	}
	// Check .ts, .tsx, .mts, .cts (this also covers .d.ts, .d.mts, .d.cts).
	if ends_with_fold(base, ".ts") && len(base) > 3 {
		return true
	}
	if ends_with_fold(base, ".tsx") && len(base) > 4 {
		return true
	}
	if ends_with_fold(base, ".mts") && len(base) > 4 {
		return true
	}
	if ends_with_fold(base, ".cts") && len(base) > 4 {
		return true
	}
	return false
}

// Return true iff `path` has a recognized JavaScript file extension:
// `.js`, `.jsx`, `.mjs`, `.cjs` (ASCII case-insensitive).
@(require_results)
is_js_file :: proc "contextless" (path: string) -> bool {
	base := glob_basename(path)
	if len(base) < 4 {
		return false
	}
	if ends_with_fold(base, ".js") && len(base) > 3 {
		return true
	}
	if ends_with_fold(base, ".jsx") && len(base) > 4 {
		return true
	}
	if ends_with_fold(base, ".mjs") && len(base) > 4 {
		return true
	}
	if ends_with_fold(base, ".cjs") && len(base) > 4 {
		return true
	}
	return false
}

// Return true iff `path` has a TypeScript declaration file extension (`.d.ts`, `.d.mts`, `.d.cts`).
@(require_results)
is_dts_file :: proc "contextless" (path: string) -> bool {
	base := glob_basename(path)
	if ends_with_fold(base, ".d.ts") && len(base) > 5 {
		return true
	}
	if ends_with_fold(base, ".d.mts") && len(base) > 6 {
		return true
	}
	if ends_with_fold(base, ".d.cts") && len(base) > 6 {
		return true
	}
	return false
}

// Return true iff any path segment of `path` is `node_modules`, `bower_components`, or `jspm_packages`.
@(require_results)
is_default_excluded :: proc "contextless" (path: string) -> bool {
	i := 0
	n := len(path)
	for i < n {
		for i < n && is_path_sep(path[i]) {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && !is_path_sep(path[i]) {
			i += 1
		}
		seg := path[start:i]
		for ex in DEFAULT_EXCLUDE_DIRS {
			if seg == ex {
				return true
			}
		}
	}
	return false
}

// Fast, zero-allocation, zero-regex glob matcher implementing TypeScript tsconfig `include`/`exclude` rules:
// - `*` matches 0+ non-separator chars within a segment
// - `?` matches 1 non-separator char within a segment
// - `**` matches 0+ path segments
// - Directory patterns (no wildcards and no recognized file extension, or trailing `/`) implicitly match `/**/*`
@(require_results)
glob_match :: proc "contextless" (pattern: string, path: string) -> bool {
	if len(pattern) == 0 || len(path) == 0 {
		return false
	}

	// Extract normalized segments into fixed stack buffers (zero heap allocations).
	MAX_SEGS :: 64
	pat_segs: [MAX_SEGS]string = ---
	path_segs: [MAX_SEGS]string = ---

	pn, pat_had_trailing_slash := split_norm_segments(pattern, pat_segs[:])
	sn, _ := split_norm_segments(path, path_segs[:])

	if pn == 0 || sn == 0 {
		return false
	}

	// Implicit `/**/*` expansion for directory patterns:
	// - Pattern ended with `/` or `\`, OR
	// - Pattern has no wildcard (`*`, `?`) and last segment does not look like a file with an extension.
	implicit_dir := pat_had_trailing_slash || (!pattern_has_wildcard(pat_segs[:pn]) && !segment_has_file_ext(pat_segs[pn - 1]))
	if implicit_dir {
		if pn + 2 <= MAX_SEGS {
			pat_segs[pn] = "**"
			pat_segs[pn + 1] = "*"
			pn += 2
		} else if pn < MAX_SEGS {
			pat_segs[pn] = "**"
			pn += 1
		}
	}

	return match_segments(pat_segs[:pn], path_segs[:sn])
}

// Evaluate whether a project-relative `rel_path` is included by `cfg` under TypeScript's
// `files` / `include` / `exclude` / default-exclude rules.
@(require_results)
tsconfig_matches_file :: proc "contextless" (cfg: ^Tsconfig, rel_path: string) -> bool {
	return tsconfig_matches_file_with_extensions(cfg, rel_path, nil)
}

// Evaluate whether a project-relative `rel_path` is included by `cfg` under TypeScript's
// `files` / `include` / `exclude` / default-exclude rules, additionally accepting any
// caller-supplied `extra_extensions` (e.g. `{".svelte"}`) as source extensions.
@(require_results)
tsconfig_matches_file_with_extensions :: proc "contextless" (
	cfg: ^Tsconfig,
	rel_path: string,
	extra_extensions: []string,
) -> bool {
	if cfg == nil || len(rel_path) == 0 {
		return false
	}

	// 1. Explicit `files` entries always match regardless of `exclude`.
	if cfg.has_files {
		for f in cfg.files {
			if paths_equal_normalized(f, rel_path) {
				return true
			}
		}
		// If `files` is specified and `include` is omitted, ONLY `files` are included.
		if !cfg.has_include {
			return false
		}
	}

	// 2. Wildcard inclusion matches TypeScript files, JS/JSX files when `allowJs` is set,
	//    and any configured extra extensions.
	is_match_ext := is_ts_file(rel_path) ||
		(cfg.options.allow_js && is_js_file(rel_path)) ||
		_has_extra_extension(rel_path, extra_extensions)
	if !is_match_ext {
		return false
	}

	// 3. Check exclusions (`exclude` overrides default excludes when present).
	if cfg.has_exclude {
		for ex in cfg.exclude {
			if glob_match(ex, rel_path) {
				return false
			}
		}
	} else {
		if is_default_excluded(rel_path) {
			return false
		}
	}

	// 4. Check inclusions (default `**/*` when neither `files` nor `include` is set).
	if !cfg.has_include {
		return true
	}
	for inc in cfg.include {
		if glob_match(inc, rel_path) {
			return true
		}
	}
	return false
}

// --- Internal zero-allocation glob helpers ---

@(private = "file", require_results)
_has_extra_extension :: proc "contextless" (path: string, extra_extensions: []string) -> bool {
	if len(extra_extensions) == 0 {
		return false
	}
	base := glob_basename(path)
	for ext in extra_extensions {
		if len(ext) > 1 && ext[0] == '.' && len(base) > len(ext) && ends_with_fold(base, ext) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
is_path_sep :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '/' || b == '\\'
}

@(private = "file", require_results)
glob_basename :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if is_path_sep(path[i]) {
			return path[i + 1:]
		}
	}
	return path
}

@(private = "file", require_results)
ends_with_fold :: proc "contextless" (s, suffix: string) -> bool {
	if len(s) < len(suffix) {
		return false
	}
	return ascii_eq_fold(s[len(s) - len(suffix):], suffix)
}

// Split path into clean segments (stripping `.` and empty segments; keeping `..` when needed).
@(private = "file", require_results)
split_norm_segments :: proc "contextless" (s: string, out: []string) -> (count: int, trailing_slash: bool) {
	if len(s) == 0 {
		return 0, false
	}
	trailing_slash = is_path_sep(s[len(s) - 1])
	n := len(s)
	i := 0
	for i < n {
		for i < n && is_path_sep(s[i]) {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && !is_path_sep(s[i]) {
			i += 1
		}
		seg := s[start:i]
		if seg == "." {
			continue
		}
		if count < len(out) {
			out[count] = seg
			count += 1
		}
	}
	return count, trailing_slash
}

@(private = "file", require_results)
pattern_has_wildcard :: proc "contextless" (segs: []string) -> bool {
	for seg in segs {
		for i in 0 ..< len(seg) {
			if seg[i] == '*' || seg[i] == '?' {
				return true
			}
		}
	}
	return false
}

// Return true iff segment looks like a filename with an extension (e.g. "index.ts", "foo.d.ts", "pkg.json"),
// excluding hidden dotfiles like ".gitignore" or "."/"..".
@(private = "file", require_results)
segment_has_file_ext :: proc "contextless" (seg: string) -> bool {
	if len(seg) < 3 {
		return false
	}
	for i := len(seg) - 1; i > 0; i -= 1 {
		if seg[i] == '.' {
			return i < len(seg) - 1 && seg[i - 1] != '.'
		}
	}
	return false
}

// Iterative O(P*S) worst-case segment sequence matcher supporting `**` segments.
@(private = "file", require_results)
match_segments :: proc "contextless" (pat: []string, path: []string) -> bool {
	pi := 0
	si := 0
	dstar_pi := -1
	dstar_si := -1

	for si < len(path) {
		if pi < len(pat) && pat[pi] == "**" {
			dstar_pi = pi
			dstar_si = si
			pi += 1
		} else if pi < len(pat) && match_single_segment(pat[pi], path[si]) {
			pi += 1
			si += 1
		} else if dstar_pi != -1 {
			dstar_si += 1
			si = dstar_si
			pi = dstar_pi + 1
		} else {
			return false
		}
	}

	for pi < len(pat) && pat[pi] == "**" {
		pi += 1
	}
	return pi == len(pat)
}

// Iterative O(len) single-segment wildcard matcher (`*` and `?`).
@(private = "file", require_results)
match_single_segment :: proc "contextless" (pat: string, seg: string) -> bool {
	pi := 0
	si := 0
	star_pi := -1
	star_si := -1

	for si < len(seg) {
		if pi < len(pat) && pat[pi] == '*' {
			star_pi = pi
			star_si = si
			pi += 1
		} else if pi < len(pat) && (pat[pi] == '?' || pat[pi] == seg[si]) {
			pi += 1
			si += 1
		} else if star_pi != -1 {
			star_si += 1
			si = star_si
			pi = star_pi + 1
		} else {
			return false
		}
	}

	for pi < len(pat) && pat[pi] == '*' {
		pi += 1
	}
	return pi == len(pat)
}

// Compare two paths ignoring leading `./` and slash direction.
@(private = "file", require_results)
paths_equal_normalized :: proc "contextless" (a, b: string) -> bool {
	MAX_SEGS :: 64
	sa: [MAX_SEGS]string = ---
	sb: [MAX_SEGS]string = ---
	na, _ := split_norm_segments(a, sa[:])
	nb, _ := split_norm_segments(b, sb[:])
	if na != nb {
		return false
	}
	for i in 0 ..< na {
		if sa[i] != sb[i] {
			return false
		}
	}
	return true
}
