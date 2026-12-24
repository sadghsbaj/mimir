#+vet explicit-allocators
package tsconfig

// Default excluded directory segments applied when tsconfig has no explicit `exclude`,
// and always excluded from wildcard (`*`, `?`, `**`) `include` expansion (matching TypeScript's
// `vfsmatch` `IS_PACKAGE_FOLDER` rules).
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

// Return true iff single path segment `seg` is a default-excluded package folder
// (`node_modules`, `bower_components`, `jspm_packages`, ASCII case-insensitive).
@(private = "file", require_results)
is_default_excluded_segment :: proc "contextless" (seg: string) -> bool {
	for ex in DEFAULT_EXCLUDE_DIRS {
		if len(seg) == len(ex) && ascii_eq_fold(seg, ex) {
			return true
		}
	}
	return false
}

// Return true iff single path segment `seg` is excluded from wildcard `include` expansion
// (`node_modules`, `bower_components`, `jspm_packages` case-insensitive, or `.git`).
@(private = "file", require_results)
is_wildcard_excluded_dir_segment :: proc "contextless" (seg: string) -> bool {
	return is_default_excluded_segment(seg) || seg == ".git"
}

// Return true iff any path segment of `path` is `node_modules`, `bower_components`, or `jspm_packages`
// (ASCII case-insensitive).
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
		if is_default_excluded_segment(path[start:i]) {
			return true
		}
	}
	return false
}

// Return true iff any path segment of `path` is excluded from wildcard `include` expansion
// (`node_modules`, `bower_components`, `jspm_packages`, or `.git`).
@(private = "file", require_results)
has_wildcard_excluded_dir_segment :: proc "contextless" (path: string) -> bool {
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
		if is_wildcard_excluded_dir_segment(path[start:i]) {
			return true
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
	return glob_match_with_base("", pattern, path)
}

// Config-directory-aware variant of `glob_match` that cleanly reconciles absolute patterns
// (from `${configDir}` or inherited `extends` configs in another directory), parent-relative
// `..` patterns, and project-relative paths against `base_dir`.
@(require_results)
glob_match_with_base :: proc "contextless" (base_dir: string, pattern: string, path: string) -> bool {
	if len(pattern) == 0 || len(path) == 0 {
		return false
	}

	// Extract normalized segments into fixed stack buffers (zero heap allocations).
	MAX_SEGS :: 64
	pat_segs: [MAX_SEGS]string = ---
	path_segs: [MAX_SEGS]string = ---

	pn, pat_is_abs, implicit_dir := resolve_pattern_segments(base_dir, pattern, pat_segs[:])
	sn, path_is_abs := resolve_path_segments(base_dir, path, path_segs[:])

	if pn == 0 || sn == 0 || pat_is_abs != path_is_abs {
		return false
	}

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

// Return true iff every possible file inside project-relative directory `rel_dir` is excluded
// by `cfg` (safe to prune during directory traversal without skipping any non-excluded files).
// Matches TypeScript `vfsmatch` rules: package/VCS folders (`node_modules`, `bower_components`,
// `jspm_packages`, `.git`) are ALWAYS pruned unless explicitly named by a literal segment in
// `cfg.include`, even when `cfg.exclude` is explicitly set (e.g. `"exclude": ["dist"]`).
@(require_results)
tsconfig_is_dir_excluded :: proc "contextless" (cfg: ^Tsconfig, rel_dir: string) -> bool {
	if cfg == nil || len(rel_dir) == 0 {
		return false
	}
	if cfg.has_exclude {
		for ex in cfg.exclude {
			if exclude_pattern_prunes_dir(cfg.config_dir, ex, rel_dir) {
				return true
			}
		}
	} else {
		if is_default_excluded(rel_dir) {
			return true
		}
	}

	// Wildcard `include` patterns (including implicit `**/*`) never descend into package/VCS dirs
	// unless an `include` pattern explicitly names the directory as a literal segment.
	if has_wildcard_excluded_dir_segment(rel_dir) {
		if !cfg.has_include {
			return true
		}
		for inc in cfg.include {
			if glob_match_include_dir_prefix(cfg.config_dir, inc, rel_dir) {
				return false
			}
		}
		return true
	}

	return false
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
			if paths_equal_with_base(cfg.config_dir, f, rel_path) {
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
			if glob_match_with_base(cfg.config_dir, ex, rel_path) {
				return false
			}
		}
	} else {
		if is_default_excluded(rel_path) {
			return false
		}
	}

	// 4. Check inclusions (default `**/*` when neither `files` nor `include` is set).
	//    Per TypeScript `vfsmatch`, wildcard `include` segments (`*`, `?`, `**`) NEVER match
	//    package/VCS folders (`node_modules`, `bower_components`, `jspm_packages`, `.git`)
	//    even when `exclude` is explicitly specified without `"node_modules"`.
	if !cfg.has_include {
		return !has_wildcard_excluded_dir_segment(rel_path)
	}
	for inc in cfg.include {
		if glob_match_include_with_base(cfg.config_dir, inc, rel_path) {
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

// Return true iff `s` is an absolute path (leading `/` or `\`, or Windows drive `C:/`).
@(private = "file", require_results)
is_abs_glob_path :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if is_path_sep(s[0]) {
		return true
	}
	if len(s) >= 3 && ((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) && s[1] == ':' && is_path_sep(s[2]) {
		return true
	}
	return false
}

// Push normalized segments of `s` onto `out[0:cur_count]`, collapsing `.` and resolving `..`
// against preceding non-`..`, non-wildcard segments (ignoring `..` past root when `is_abs`).
@(private = "file", require_results)
push_norm_segments :: proc "contextless" (
	s: string,
	out: []string,
	cur_count: int,
	is_abs: bool,
) -> (
	count: int,
	trailing_slash: bool,
	last_raw_seg: string,
) {
	count = cur_count
	if len(s) == 0 {
		return count, false, ""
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
		last_raw_seg = seg
		if seg == "." {
			continue
		}
		if seg == ".." {
			if count > 0 && out[count - 1] != ".." && !seg_has_wildcard(out[count - 1]) {
				count -= 1
			} else if !is_abs {
				if count < len(out) {
					out[count] = ".."
					count += 1
				}
			}
			continue
		}
		if count < len(out) {
			out[count] = seg
			count += 1
		}
	}
	return count, trailing_slash, last_raw_seg
}

@(private = "file", require_results)
seg_has_wildcard :: proc "contextless" (seg: string) -> bool {
	for i in 0 ..< len(seg) {
		if seg[i] == '*' || seg[i] == '?' {
			return true
		}
	}
	return false
}

// Resolve `raw_path` against `base_dir` into normalized segments in `out`.
@(private = "file", require_results)
resolve_path_segments :: proc "contextless" (
	base_dir: string,
	raw_path: string,
	out: []string,
) -> (
	count: int,
	is_abs: bool,
) {
	if is_abs_glob_path(raw_path) {
		c, _, _ := push_norm_segments(raw_path, out, 0, true)
		return c, true
	}
	if len(base_dir) > 0 && base_dir != "." {
		is_abs = is_abs_glob_path(base_dir)
		bc, _, _ := push_norm_segments(base_dir, out, 0, is_abs)
		c, _, _ := push_norm_segments(raw_path, out, bc, is_abs)
		return c, is_abs
	}
	c, _, _ := push_norm_segments(raw_path, out, 0, false)
	return c, false
}

// Resolve glob `pattern` against `base_dir` into normalized segments in `out`, and determine
// whether the pattern implicitly targets a directory subtree (`/**/*`).
@(private = "file", require_results)
resolve_pattern_segments :: proc "contextless" (
	base_dir: string,
	pattern: string,
	out: []string,
) -> (
	count: int,
	is_abs: bool,
	implicit_dir: bool,
) {
	raw_has_wild := false
	for i in 0 ..< len(pattern) {
		if pattern[i] == '*' || pattern[i] == '?' {
			raw_has_wild = true
			break
		}
	}

	trailing_slash := false
	last_raw_seg := ""
	if is_abs_glob_path(pattern) {
		is_abs = true
		count, trailing_slash, last_raw_seg = push_norm_segments(pattern, out, 0, true)
	} else if len(base_dir) > 0 && base_dir != "." {
		is_abs = is_abs_glob_path(base_dir)
		bc, _, _ := push_norm_segments(base_dir, out, 0, is_abs)
		count, trailing_slash, last_raw_seg = push_norm_segments(pattern, out, bc, is_abs)
	} else {
		is_abs = false
		count, trailing_slash, last_raw_seg = push_norm_segments(pattern, out, 0, false)
	}

	if count == 0 {
		return 0, is_abs, false
	}

	// Implicit `/**/*` expansion for directory patterns:
	// - Pattern ended with `/` or `\`, OR
	// - Pattern ended with `.` or `..` (always directory), OR
	// - Pattern equals `base_dir` (e.g. expanded from `${configDir}`), OR
	// - Pattern has no wildcard (`*`, `?`) and its last segment does not look like a file with an extension.
	if trailing_slash || last_raw_seg == "." || last_raw_seg == ".." {
		implicit_dir = true
	} else if !raw_has_wild {
		if len(base_dir) > 0 && paths_equal_with_base("", pattern, base_dir) {
			implicit_dir = true
		} else {
			implicit_dir = !segment_has_file_ext(out[count - 1])
		}
	}

	return count, is_abs, implicit_dir
}

// Return true iff `pattern` unconditionally excludes every descendant inside directory `rel_dir`.
@(private = "file", require_results)
exclude_pattern_prunes_dir :: proc "contextless" (base_dir: string, pattern: string, rel_dir: string) -> bool {
	if len(pattern) == 0 || len(rel_dir) == 0 {
		return false
	}
	MAX_SEGS :: 64
	pat_segs: [MAX_SEGS]string = ---
	dir_segs: [MAX_SEGS]string = ---

	pn, pat_is_abs, implicit_dir := resolve_pattern_segments(base_dir, pattern, pat_segs[:])
	dn, dir_is_abs := resolve_path_segments(base_dir, rel_dir, dir_segs[:])
	if pn == 0 || dn == 0 || pat_is_abs != dir_is_abs {
		return false
	}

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

	// Only patterns ending in `/**` or `/**/*` guarantee excluding the entire directory subtree.
	prefix_n := -1
	if pn >= 2 && pat_segs[pn - 2] == "**" && pat_segs[pn - 1] == "*" {
		prefix_n = pn - 2
	} else if pn >= 1 && pat_segs[pn - 1] == "**" {
		prefix_n = pn - 1
	} else {
		return false
	}

	if prefix_n == 0 {
		return true
	}
	return match_segments(pat_segs[:prefix_n], dir_segs[:dn])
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

// Include-mode glob matcher implementing TypeScript `vfsmatch` package/VCS folder rules:
// wildcard segments (`*`, `?`, `**`) reject `node_modules`, `bower_components`, `jspm_packages`,
// and `.git`, while literal segments match them explicitly (e.g. `"node_modules/foo/**"`).
@(private = "file", require_results)
glob_match_include_with_base :: proc "contextless" (base_dir: string, pattern: string, path: string) -> bool {
	if len(pattern) == 0 || len(path) == 0 {
		return false
	}

	MAX_SEGS :: 64
	pat_segs: [MAX_SEGS]string = ---
	path_segs: [MAX_SEGS]string = ---

	pn, pat_is_abs, implicit_dir := resolve_pattern_segments(base_dir, pattern, pat_segs[:])
	sn, path_is_abs := resolve_path_segments(base_dir, path, path_segs[:])

	if pn == 0 || sn == 0 || pat_is_abs != path_is_abs {
		return false
	}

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

	return match_include_segments(pat_segs[:pn], path_segs[:sn], prefix_only = false)
}

// Prefix-only variant of `glob_match_include_with_base` used by `tsconfig_is_dir_excluded`
// to test whether an include pattern can match any descendant inside `rel_dir`.
@(private = "file", require_results)
glob_match_include_dir_prefix :: proc "contextless" (base_dir: string, pattern: string, rel_dir: string) -> bool {
	if len(pattern) == 0 || len(rel_dir) == 0 {
		return false
	}

	MAX_SEGS :: 64
	pat_segs: [MAX_SEGS]string = ---
	dir_segs: [MAX_SEGS]string = ---

	pn, pat_is_abs, implicit_dir := resolve_pattern_segments(base_dir, pattern, pat_segs[:])
	dn, dir_is_abs := resolve_path_segments(base_dir, rel_dir, dir_segs[:])

	if pn == 0 || dn == 0 || pat_is_abs != dir_is_abs {
		return false
	}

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

	return match_include_segments(pat_segs[:pn], dir_segs[:dn], prefix_only = true)
}

// Iterative O(P*S) segment matcher for `include` patterns that enforces TypeScript's rule
// that `**` and wildcard (`*`/`?`) segments never match package/VCS folders while literal
// segments do.
@(private = "file", require_results)
match_include_segments :: proc "contextless" (pat: []string, path: []string, prefix_only: bool) -> bool {
	pi := 0
	si := 0
	dstar_pi := -1
	dstar_si := -1

	for si < len(path) {
		if pi < len(pat) && pat[pi] == "**" {
			dstar_pi = pi
			dstar_si = si
			pi += 1
		} else if pi < len(pat) {
			pseg := pat[pi]
			sseg := path[si]
			matched := false
			if seg_has_wildcard(pseg) {
				if !is_wildcard_excluded_dir_segment(sseg) {
					matched = match_single_segment(pseg, sseg)
				}
			} else {
				matched = (pseg == sseg)
			}
			if matched {
				pi += 1
				si += 1
				continue
			}
			if dstar_pi != -1 && !is_wildcard_excluded_dir_segment(path[dstar_si]) {
				dstar_si += 1
				si = dstar_si
				pi = dstar_pi + 1
			} else {
				return false
			}
		} else if dstar_pi != -1 && !is_wildcard_excluded_dir_segment(path[dstar_si]) {
			dstar_si += 1
			si = dstar_si
			pi = dstar_pi + 1
		} else {
			return false
		}
	}

	if prefix_only {
		return true
	}
	for pi < len(pat) && pat[pi] == "**" {
		pi += 1
	}
	return pi == len(pat)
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

// Compare two paths normalized against `base_dir`, ignoring `./`, `..`, and slash direction.
@(private = "file", require_results)
paths_equal_with_base :: proc "contextless" (base_dir, a, b: string) -> bool {
	MAX_SEGS :: 64
	sa: [MAX_SEGS]string = ---
	sb: [MAX_SEGS]string = ---
	na, abs_a := resolve_path_segments(base_dir, a, sa[:])
	nb, abs_b := resolve_path_segments(base_dir, b, sb[:])
	if na != nb || abs_a != abs_b {
		return false
	}
	for i in 0 ..< na {
		if sa[i] != sb[i] {
			return false
		}
	}
	return true
}
