#+vet explicit-allocators
package resolver

import "core:strings"
import json "../../json"
import "mimir:arena"

// Guard against circular `package.json` `#imports` or symlink redirections.
MAX_RESOLVE_DEPTH :: 16

// Internal extension category filter for TypeScript two-pass resolution.
@(private)
_Ext_Flag :: enum u8 {
	TypeScript  = 0,
	Declaration = 1,
	JavaScript  = 2,
	Json        = 3,
}

@(private)
_Ext_Mask :: bit_set[_Ext_Flag; u8]

@(private)
_EXT_PRIORITY :: _Ext_Mask{.TypeScript, .Declaration}

@(private)
_EXT_SECONDARY :: _Ext_Mask{.JavaScript, .Json}

// Stateful, arena-backed module & type-reference resolver with per-directory `package.json`
// cache and `(containing_dir, specifier, import_kind)` result cache.
Resolver :: struct {
	arena:            ^arena.Arena,
	fs:               FS_Hooks,
	opts:             Resolve_Options,
	pkg_cache:        map[string]^Package_Json_Info,
	res_cache:        map[string]Resolved_Module,
	cache_hits:       u64,
	cache_misses:     u64,
	pkg_cache_hits:   u64,
	pkg_cache_misses: u64,
}

// Initialize `r` backed by `a`. All cache storage and returned strings live in `a`.
resolver_init :: proc(r: ^Resolver, a: ^arena.Arena, fs: FS_Hooks, opts: Resolve_Options) {
	r^ = {}
	r.arena = a
	r.fs = fs
	r.opts = opts
	if a != nil {
		alloc := arena.allocator(a)
		r.pkg_cache = make(map[string]^Package_Json_Info, 32, alloc)
		r.res_cache = make(map[string]Resolved_Module, 64, alloc)
	}
}

// Clear all cached resolutions and `package.json` entries (retaining map capacity).
resolver_clear_cache :: proc(r: ^Resolver) {
	if r == nil {
		return
	}
	clear(&r.pkg_cache)
	clear(&r.res_cache)
	r.cache_hits = 0
	r.cache_misses = 0
	r.pkg_cache_hits = 0
	r.pkg_cache_misses = 0
}

// Reset `r`. Backing memory is released when the caller destroys `r.arena`.
resolver_destroy :: proc(r: ^Resolver) {
	if r == nil {
		return
	}
	r^ = {}
}

// Resolve a module `specifier` imported from `containing_file` under `kind`.
// Results are cached deterministically by `(containing_dir, specifier, kind)`.
@(require_results)
resolve_module :: proc(
	r: ^Resolver,
	containing_file: string,
	specifier: string,
	kind: Import_Kind,
) -> Resolved_Module {
	return resolve_module_with_json(r, containing_file, specifier, kind, false)
}

// Resolve a module `specifier` imported from `containing_file` under `kind`,
// optionally allowing `.json` resolution even when `opts.resolve_json_module` is false
// (e.g. for imports carrying `with { type: "json" }` or `assert { type: "json" }`).
@(require_results)
resolve_module_with_json :: proc(
	r: ^Resolver,
	containing_file: string,
	specifier: string,
	kind: Import_Kind,
	allow_json: bool,
) -> Resolved_Module {
	if r == nil || r.arena == nil || len(specifier) == 0 {
		return {}
	}

	if kind == .Triple_Slash_Types {
		return resolve_type_reference_directive(r, specifier, containing_file)
	}

	dir_buf: [1024]u8 = ---
	containing_dir := _containing_dir_buf(r, dir_buf[:], containing_file)

	// In Node16/NodeNext, `import type` depends on containing file extension (.mts vs .cts).
	// Encode the effective ESM flag (bit 7) and explicit JSON attribute allowance (bit 6)
	// into the cache discriminator so distinct resolution modes never collide in the cache.
	cache_disc := u8(kind)
	if kind == .Type_Import && (r.opts.mode == .Node16 || r.opts.mode == .NodeNext) {
		if _file_is_esm_module(r, containing_file, containing_dir) {
			cache_disc |= 0x80
		}
	}
	if allow_json && !r.opts.resolve_json_module {
		cache_disc |= 0x40
	}

	key_buf: [1024]u8 = ---
	cache_key := _make_cache_key_buf(r.arena, key_buf[:], containing_dir, specifier, cache_disc)
	if cached, ok := r.res_cache[cache_key]; ok {
		r.cache_hits += 1
		return cached
	}
	r.cache_misses += 1

	ext_mask := _Ext_Mask{.TypeScript, .Declaration, .JavaScript}
	if r.opts.resolve_json_module || allow_json {
		ext_mask += {.Json}
	}

	is_esm := _resolve_is_esm(r, containing_file, containing_dir, kind)
	res := _resolve_uncached_with_esm(r, containing_dir, specifier, kind, ext_mask, is_esm, 0)
	res = _finalize_resolved_module(r, res, specifier)

	owned_key, key_err := arena.alloc_string(r.arena, cache_key)
	if key_err == nil {
		r.res_cache[owned_key] = res
	}
	return res
}

// Determine whether `file_path` is an ES module (vs CommonJS) under Node/TypeScript rules:
// `.mts`/`.mjs`/`.d.mts` (and configured extra source extensions) -> true;
// `.cts`/`.cjs`/`.d.cts` -> false; otherwise nearest `package.json` `"type": "module"`.
@(require_results)
file_is_esm_module :: proc(r: ^Resolver, file_path: string) -> bool {
	if r == nil || len(file_path) == 0 {
		return false
	}
	dir_buf: [1024]u8 = ---
	dir := _containing_dir_buf(r, dir_buf[:], file_path)
	return _file_is_esm_module(r, file_path, dir)
}

// Resolve a `/// <reference types="..." />` or `tsconfig` `types` entry from `containing_file`.
@(require_results)
resolve_type_reference_directive :: proc(
	r: ^Resolver,
	name: string,
	containing_file: string,
) -> Resolved_Module {
	if r == nil || r.arena == nil || len(name) == 0 {
		return {}
	}

	dir_buf: [1024]u8 = ---
	containing_dir := _containing_dir_buf(r, dir_buf[:], containing_file)

	key_buf: [1024]u8 = ---
	cache_key := _make_cache_key_buf(r.arena, key_buf[:], containing_dir, name, u8(Import_Kind.Triple_Slash_Types))
	if cached, ok := r.res_cache[cache_key]; ok {
		r.cache_hits += 1
		return cached
	}
	r.cache_misses += 1

	decl_mask := _Ext_Mask{.Declaration}
	is_esm := r.opts.mode == .Bundler || _file_is_esm_module(r, containing_file, containing_dir)
	res := Resolved_Module{}

	// 1. Primary lookup: configured `type_roots`, or default ancestor `<dir>/node_modules/@types`
	//    walking up from `r.opts.base_dir` when `typeRoots` was omitted (matching TypeScript's
	//    `GetEffectiveTypeRoots` + `resolveTypeReferenceDirective`).
	if len(r.opts.type_roots) > 0 {
		res = _resolve_from_type_roots(r, name, decl_mask, is_esm)
	} else if !r.opts.disable_default_type_roots && len(r.opts.base_dir) > 0 {
		res = _resolve_from_default_type_roots(r, name, decl_mask, is_esm)
	}

	// 2. Secondary lookup: relative path or ancestor `node_modules` (impl + `@types`).
	if !resolved_is_found(res) {
		if is_relative_specifier(name) {
			cand_buf: [1024]u8 = ---
			cand := _join_path_buf(r.arena, cand_buf[:], containing_dir, name)
			res = _load_relative_module(r, cand, decl_mask, false, false, true)
		} else {
			res = _load_from_nearest_node_modules(r, containing_dir, name, decl_mask, is_esm, false, 0)
		}
	}

	res = _finalize_resolved_module(r, res, name)

	owned_key, key_err := arena.alloc_string(r.arena, cache_key)
	if key_err == nil {
		r.res_cache[owned_key] = res
	}
	return res
}

// Match `specifier` against `r.opts.ambient_modules` (exact match first, then most-specific single-`*` wildcard).
@(require_results)
match_ambient_module :: proc "contextless" (r: ^Resolver, specifier: string) -> (pattern: string, ok: bool) {
	if r == nil {
		return "", false
	}
	return match_ambient_module_patterns(r.opts.ambient_modules, specifier)
}

// Match `specifier` against an explicit slice of ambient module declarations (exact or single-`*` wildcard).
@(require_results)
match_ambient_module_patterns :: proc "contextless" (
	patterns: []string,
	specifier: string,
) -> (
	matched_pattern: string,
	ok: bool,
) {
	if len(patterns) == 0 || len(specifier) == 0 {
		return "", false
	}

	best_wildcard := ""
	best_fixed_len := -1
	best_prefix_len := -1

	for pat in patterns {
		if len(pat) == 0 {
			continue
		}
		star_idx := strings.index_byte(pat, '*')
		if star_idx < 0 {
			if pat == specifier {
				return pat, true
			}
			continue
		}
		// Only single-`*` wildcard patterns are valid ambient module patterns in TypeScript.
		if strings.index_byte(pat[star_idx + 1:], '*') >= 0 {
			continue
		}
		prefix := pat[:star_idx]
		suffix := pat[star_idx + 1:]
		if len(specifier) >= len(prefix) + len(suffix) &&
		   _str_has_prefix(specifier, prefix) &&
		   _str_has_suffix(specifier, suffix) {
			fixed_len := len(prefix) + len(suffix)
			if fixed_len > best_fixed_len || (fixed_len == best_fixed_len && len(prefix) > best_prefix_len) {
				best_fixed_len = fixed_len
				best_prefix_len = len(prefix)
				best_wildcard = pat
			}
		}
	}

	if best_fixed_len >= 0 {
		return best_wildcard, true
	}
	return "", false
}

// =============================================================================
// Public Normalized POSIX Path Utilities
// =============================================================================

// Return true iff `spec` is a relative or rooted filesystem specifier (`./`, `../`, `.`, `..`, `/`).
@(require_results)
is_relative_specifier :: #force_inline proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if spec[0] == '/' {
		return true
	}
	if spec[0] == '.' {
		if len(spec) == 1 || spec[1] == '/' {
			return true
		}
		if spec[1] == '.' && (len(spec) == 2 || spec[2] == '/') {
			return true
		}
	}
	return false
}

// Split a bare package specifier into `(package_name, subpath)`:
// - `"foo"` -> `("foo", "")`
// - `"foo/bar/baz"` -> `("foo", "bar/baz")`
// - `"@scope/pkg/sub"` -> `("@scope/pkg", "sub")`
@(require_results)
parse_package_name :: proc "contextless" (spec: string) -> (pkg_name: string, subpath: string) {
	if len(spec) == 0 {
		return "", ""
	}
	idx := strings.index_byte(spec, '/')
	if spec[0] == '@' {
		if idx < 0 {
			return spec, ""
		}
		second := strings.index_byte(spec[idx + 1:], '/')
		if second < 0 {
			return spec, ""
		}
		idx = idx + 1 + second
	}
	if idx < 0 {
		return spec, ""
	}
	return spec[:idx], spec[idx + 1:]
}

// Mangle a scoped package specifier for `@types` lookup:
// - `"@babel/core"` -> `"babel__core"`
// - `"@babel/core/sub"` -> `"babel__core/sub"`
// - `"node"` -> `"node"` (zero allocation)
@(require_results)
mangle_scoped_package_name :: proc(a: ^arena.Arena, spec: string) -> string {
	if len(spec) == 0 || spec[0] != '@' {
		return spec
	}
	slash := strings.index_byte(spec, '/')
	if slash <= 1 || slash >= len(spec) - 1 {
		return spec
	}
	scope := spec[1:slash]
	rest := spec[slash + 1:]
	if a == nil {
		return spec
	}
	mangled, err := arena.alloc_concat(a, scope, "__", rest)
	if err != nil {
		return spec
	}
	return mangled
}

// Return the parent directory of a POSIX path (zero-copy slice).
// `dirname("/a/b/c.ts") == "/a/b"`, `dirname("/a.ts") == "/"`, `dirname("/") == "/"`.
@(require_results)
dirname :: proc "contextless" (path: string) -> string {
	if len(path) == 0 {
		return ""
	}
	end := len(path)
	for end > 1 && path[end - 1] == '/' {
		end -= 1
	}
	if end == 1 && path[0] == '/' {
		return "/"
	}
	i := end - 1
	for i >= 0 && path[i] != '/' {
		i -= 1
	}
	if i < 0 {
		return ""
	}
	if i == 0 {
		return "/"
	}
	return path[:i]
}

// Return the final path segment of a POSIX path (zero-copy slice).
@(require_results)
basename :: proc "contextless" (path: string) -> string {
	if len(path) == 0 {
		return ""
	}
	end := len(path)
	for end > 1 && path[end - 1] == '/' {
		end -= 1
	}
	if end == 1 && path[0] == '/' {
		return ""
	}
	i := end - 1
	for i >= 0 && path[i] != '/' {
		i -= 1
	}
	return path[i + 1:end]
}

// Normalize a path into clean POSIX form (resolving `\`, `//`, `.`, `..`, trailing `/`).
// Performs ZERO allocations if `path` is already clean.
@(require_results)
normalize_path :: proc(a: ^arena.Arena, path: string) -> string {
	if _is_clean_posix_path(path) {
		return path
	}
	if a == nil {
		return path
	}
	alloc_buf, err := arena.alloc_slice(a, u8, len(path) + 2)
	if err != nil {
		return path
	}
	return _normalize_into_buf(a, alloc_buf, path)
}

// Join `base` and `rel` and return a normalized POSIX path allocated in `a` (zero-alloc when already clean).
@(require_results)
join_path :: proc(a: ^arena.Arena, base: string, rel: string) -> string {
	if len(rel) == 0 {
		return normalize_path(a, base)
	}
	if len(base) == 0 || rel[0] == '/' || rel[0] == '\\' {
		return normalize_path(a, rel)
	}
	if a == nil {
		return rel
	}
	need := len(base) + 1 + len(rel) + 2
	alloc_buf, err := arena.alloc_slice(a, u8, need)
	if err != nil {
		return rel
	}
	return _join_path_buf(a, alloc_buf, base, rel)
}

// =============================================================================
// Internal Core Resolution Pipeline
// =============================================================================

@(private, require_results)
_resolve_uncached :: proc(
	r: ^Resolver,
	containing_dir: string,
	specifier: string,
	kind: Import_Kind,
	ext_mask: _Ext_Mask,
	depth: int,
) -> Resolved_Module {
	is_esm := kind != .CJS_Require && kind != .Triple_Slash_Path
	return _resolve_uncached_with_esm(r, containing_dir, specifier, kind, ext_mask, is_esm, depth)
}

@(private, require_results)
_resolve_uncached_with_esm :: proc(
	r: ^Resolver,
	containing_dir: string,
	specifier: string,
	kind: Import_Kind,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> Resolved_Module {
	if depth > MAX_RESOLVE_DEPTH || len(specifier) == 0 {
		return {}
	}

	strict_esm := (r.opts.mode == .Node16 || r.opts.mode == .NodeNext) &&
		is_esm &&
		kind != .Triple_Slash_Path
	supports_exports := r.opts.mode != .Node10

	// 1. `tsconfig` `paths` (non-relative specifiers only).
	if !is_relative_specifier(specifier) && len(r.opts.paths) > 0 && kind != .Triple_Slash_Path {
		if res := _try_load_using_paths(r, specifier, ext_mask, strict_esm); resolved_is_found(res) {
			return res
		}
	}

	// 2. Relative or rooted specifiers (`./`, `../`, `.`, `..`, `/`).
	if is_relative_specifier(specifier) {
		res: Resolved_Module
		if len(r.opts.root_dirs) > 0 && kind != .Triple_Slash_Path {
			res = _try_load_using_root_dirs(r, containing_dir, specifier, ext_mask, strict_esm)
		}
		if !resolved_is_found(res) {
			cand_buf: [1024]u8 = ---
			candidate := _join_path_buf(r.arena, cand_buf[:], containing_dir, specifier)
			res = _load_relative_module(r, candidate, ext_mask, strict_esm, false, true)
		}
		if resolved_is_found(res) {
			return res
		}
		return _try_ambient_fallback(r, specifier)
	}

	// 3. Subpath `#imports` via nearest `package.json` (`#/*` root wildcard requires NodeNext/Bundler, not Node16).
	if supports_exports && specifier[0] == '#' {
		allow_root_wildcard := r.opts.mode != .Node16
		if specifier != "#" && specifier != "#/" && (allow_root_wildcard || !strings.has_prefix(specifier, "#/")) {
			if pkg := find_nearest_package_json(r, containing_dir); pkg != nil && pkg.has_imports {
				priority := ext_mask & _EXT_PRIORITY
				if priority != {} {
					res, status := _resolve_package_imports(r, pkg, specifier, priority, is_esm, depth)
					if status == .Resolved {
						return res
					}
					if status == .Blocked_Null {
						return {}
					}
				}
				secondary := ext_mask & _EXT_SECONDARY
				if secondary != {} {
					res, status := _resolve_package_imports(r, pkg, specifier, secondary, is_esm, depth)
					if status == .Resolved {
						return res
					}
					if status == .Blocked_Null {
						return {}
					}
				}
			}
		}
		return _try_ambient_fallback(r, specifier)
	}

	// 4. Self-referencing package name via nearest `package.json` `exports`.
	if supports_exports {
		self_res, self_status := _try_load_self_name_reference(r, containing_dir, specifier, ext_mask, is_esm, depth)
		if self_status == .Resolved {
			return self_res
		}
		if self_status == .Blocked_Null {
			return {}
		}
	}

	// 5. URI-like specifiers (e.g. `virtual:env`, `node:fs`) skip `node_modules` physical lookup
	// and fall directly through to ambient module matching.
	if strings.index_byte(specifier, ':') >= 0 {
		return _try_ambient_fallback(r, specifier)
	}

	// 6. Ancestor `node_modules` walk (two-pass: TS/DTS + `@types` first, JS/JSON second).
	if res := _load_from_nearest_node_modules(r, containing_dir, specifier, ext_mask, is_esm, strict_esm, depth); resolved_is_found(res) {
		return res
	}

	// 7. Configured `type_roots` fallback for declaration files.
	if .Declaration in ext_mask && len(r.opts.type_roots) > 0 {
		if res := _resolve_from_type_roots(r, specifier, {.Declaration}, is_esm); resolved_is_found(res) {
			return res
		}
	}

	// 8. Ambient module fallback (`declare module "foo"`, `declare module "*.css"`, `declare module "$app/*"`).
	return _try_ambient_fallback(r, specifier)
}

@(private = "file", require_results)
_try_ambient_fallback :: proc "contextless" (r: ^Resolver, specifier: string) -> Resolved_Module {
	if pat, ok := match_ambient_module(r, specifier); ok {
		return Resolved_Module{
			kind            = .Ambient_Module,
			matched_ambient = pat,
		}
	}
	return {}
}

// =============================================================================
// `tsconfig` `paths` & `rootDirs`
// =============================================================================

@(private = "file", require_results)
_try_load_using_paths :: proc(
	r: ^Resolver,
	specifier: string,
	ext_mask: _Ext_Mask,
	strict_esm: bool,
) -> Resolved_Module {
	matched_rule: ^Path_Rule
	matched_star := ""
	best_prefix_len := -1
	best_suffix_len := -1

	// Exact match takes precedence; otherwise single-`*` with longest prefix (tie-break longest suffix).
	for i in 0 ..< len(r.opts.paths) {
		rule := &r.opts.paths[i]
		pat := rule.pattern
		star := strings.index_byte(pat, '*')
		if star < 0 {
			if pat == specifier {
				matched_rule = rule
				matched_star = ""
				break
			}
			continue
		}
		if strings.index_byte(pat[star + 1:], '*') >= 0 {
			continue
		}
		prefix := pat[:star]
		suffix := pat[star + 1:]
		if len(specifier) >= len(prefix) + len(suffix) &&
		   _str_has_prefix(specifier, prefix) &&
		   _str_has_suffix(specifier, suffix) {
			if len(prefix) > best_prefix_len || (len(prefix) == best_prefix_len && len(suffix) > best_suffix_len) {
				best_prefix_len = len(prefix)
				best_suffix_len = len(suffix)
				matched_rule = rule
				matched_star = specifier[len(prefix):len(specifier) - len(suffix)]
			}
		}
	}

	if matched_rule == nil {
		return {}
	}

	base := r.opts.paths_base_dir if len(r.opts.paths_base_dir) > 0 else r.opts.base_dir
	for target in matched_rule.targets {
		subst_buf: [1024]u8 = ---
		subst := _replace_first_star_buf(r.arena, subst_buf[:], target, matched_star)

		cand_buf: [1024]u8 = ---
		candidate := _join_path_buf(r.arena, cand_buf[:], base, subst)

		// If the target itself specifies a known extension, try direct file match first.
		target_ext := _known_extension(target)
		if len(target_ext) > 0 {
			if _fs_file_exists(r, candidate) {
				kind := _classify_extension(candidate)
				if kind != .Unresolved && _kind_allowed_by_mask(kind, ext_mask) {
					if owned, err := arena.alloc_string(r.arena, candidate); err == nil {
						return Resolved_Module{
							resolved_path       = owned,
							kind                = kind,
							is_external_library = _is_in_node_modules(owned),
						}
					}
				}
			}
		}

		from_config := len(target_ext) > 0
		if res := _load_relative_module(r, candidate, ext_mask, strict_esm, from_config, true); resolved_is_found(res) {
			return res
		}
	}

	return {}
}

@(private = "file", require_results)
_try_load_using_root_dirs :: proc(
	r: ^Resolver,
	containing_dir: string,
	specifier: string,
	ext_mask: _Ext_Mask,
	strict_esm: bool,
) -> Resolved_Module {
	cand_buf: [1024]u8 = ---
	candidate := _join_path_buf(r.arena, cand_buf[:], containing_dir, specifier)

	best_idx := -1
	best_len := -1

	for i in 0 ..< len(r.opts.root_dirs) {
		root_buf: [1024]u8 = ---
		norm_root := _normalize_path_buf(r.arena, root_buf[:], r.opts.root_dirs[i])
		if _path_has_dir_prefix(candidate, norm_root) && len(norm_root) > best_len {
			best_len = len(norm_root)
			best_idx = i
		}
	}

	if best_idx < 0 {
		return {}
	}

	// Compute suffix relative to the matched rootDir.
	matched_root_buf: [1024]u8 = ---
	matched_root := _normalize_path_buf(r.arena, matched_root_buf[:], r.opts.root_dirs[best_idx])
	suffix := _strip_dir_prefix(candidate, matched_root)

	// 1. Try primary location first.
	if res := _load_relative_module(r, candidate, ext_mask, strict_esm, false, true); resolved_is_found(res) {
		return res
	}

	// 2. Fallback to remaining rootDirs in declaration order.
	for i in 0 ..< len(r.opts.root_dirs) {
		if i == best_idx {
			continue
		}
		alt_buf: [1024]u8 = ---
		alt_cand := _join_path_buf(r.arena, alt_buf[:], r.opts.root_dirs[i], suffix)
		if res := _load_relative_module(r, alt_cand, ext_mask, strict_esm, false, true); resolved_is_found(res) {
			return res
		}
	}

	return {}
}

// =============================================================================
// Self-Reference, `node_modules`, and `type_roots`
// =============================================================================

@(private = "file", require_results)
_try_load_self_name_reference :: proc(
	r: ^Resolver,
	containing_dir: string,
	specifier: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> (
	res: Resolved_Module,
	status: Export_Match_Status,
) {
	pkg := find_nearest_package_json(r, containing_dir)
	if pkg == nil || !pkg.has_exports || len(pkg.name) == 0 {
		return {}, .Not_Found
	}

	subpath_buf: [1024]u8 = ---
	subpath: string
	if specifier == pkg.name {
		subpath = "."
	} else if strings.has_prefix(specifier, pkg.name) &&
	          len(specifier) > len(pkg.name) &&
	          specifier[len(pkg.name)] == '/' {
		subpath = _concat2_buf(r.arena, subpath_buf[:], "./", specifier[len(pkg.name) + 1:])
	} else {
		return {}, .Not_Found
	}

	priority := ext_mask & _EXT_PRIORITY
	if priority != {} {
		r1, s1 := _resolve_package_exports(r, pkg, subpath, priority, is_esm, depth)
		if s1 != .Not_Found {
			return r1, s1
		}
	}

	secondary := ext_mask & _EXT_SECONDARY
	if secondary != {} {
		r2, s2 := _resolve_package_exports(r, pkg, subpath, secondary, is_esm, depth)
		if s2 != .Not_Found {
			return r2, s2
		}
	}

	return {}, .Not_Found
}

@(private = "file", require_results)
_load_from_nearest_node_modules :: proc(
	r: ^Resolver,
	containing_dir: string,
	specifier: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	strict_esm: bool,
	depth: int,
) -> Resolved_Module {
	// Pass 1: TS / DTS in implementation packages and `@types` packages across all ancestors.
	priority := ext_mask & _EXT_PRIORITY
	if priority != {} {
		if res := _walk_ancestor_node_modules(r, containing_dir, specifier, priority, is_esm, strict_esm, true, depth); resolved_is_found(res) {
			return res
		}
	}

	// Pass 2: JS / JSON fallback in implementation packages across all ancestors.
	secondary := ext_mask & _EXT_SECONDARY
	if secondary != {} {
		if res := _walk_ancestor_node_modules(r, containing_dir, specifier, secondary, is_esm, strict_esm, false, depth); resolved_is_found(res) {
			return res
		}
	}

	return {}
}

@(private = "file", require_results)
_walk_ancestor_node_modules :: proc(
	r: ^Resolver,
	start_dir: string,
	specifier: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	strict_esm: bool,
	check_at_types: bool,
	depth: int,
) -> Resolved_Module {
	dir := start_dir
	for len(dir) > 0 {
		if basename(dir) != "node_modules" {
			nm_buf: [1024]u8 = ---
			nm_dir := _join_path_buf(r.arena, nm_buf[:], dir, "node_modules")
			if _fs_dir_exists(r, nm_dir) {
				if res := _load_from_specific_node_modules(r, nm_dir, specifier, ext_mask, is_esm, strict_esm, depth); resolved_is_found(res) {
					return res
				}
				if check_at_types && (.Declaration in ext_mask) {
					at_types_buf: [1024]u8 = ---
					at_types_dir := _join_path_buf(r.arena, at_types_buf[:], nm_dir, "@types")
					if _fs_dir_exists(r, at_types_dir) {
						mangled_buf: [512]u8 = ---
						mangled := _mangle_scoped_buf(r.arena, mangled_buf[:], specifier)
						if res := _load_from_specific_node_modules(r, at_types_dir, mangled, {.Declaration}, is_esm, strict_esm, depth); resolved_is_found(res) {
							return res
						}
					}
				}
			}
		}

		parent := dirname(dir)
		if parent == dir || len(parent) == 0 {
			break
		}
		dir = parent
	}
	return {}
}

@(private = "file", require_results)
_load_from_specific_node_modules :: proc(
	r: ^Resolver,
	node_modules_dir: string,
	specifier: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	strict_esm: bool,
	depth: int,
) -> Resolved_Module {
	pkg_name, rest := parse_package_name(specifier)
	if len(pkg_name) == 0 {
		return {}
	}

	pkg_dir_buf: [1024]u8 = ---
	pkg_dir := _join_path_buf(r.arena, pkg_dir_buf[:], node_modules_dir, pkg_name)
	cand_buf: [1024]u8 = ---
	candidate := pkg_dir
	if len(rest) > 0 {
		candidate = _join_path_buf(r.arena, cand_buf[:], pkg_dir, rest)
	}

	pkg := get_package_json(r, pkg_dir)
	supports_exports := r.opts.mode != .Node10

	// 1. Strict `exports` encapsulation: when `exports` is present and supported,
	//    NEVER fall through to `main`/`types`/filesystem for this package!
	if supports_exports && pkg != nil && pkg.has_exports {
		subpath_buf: [1024]u8 = ---
		subpath := "."
		if len(rest) > 0 {
			subpath = _concat2_buf(r.arena, subpath_buf[:], "./", rest)
		}
		res, status := _resolve_package_exports(r, pkg, subpath, ext_mask, is_esm, depth)
		if status == .Resolved {
			return res
		}
		return {}
	}

	// 2. `typesVersions` redirect (when no `exports`).
	if pkg != nil && pkg.types_versions != nil && (.Declaration in ext_mask || .TypeScript in ext_mask) {
		if tv_map := _select_types_versions_map(pkg); tv_map != nil {
			lookup_name := rest
			if len(lookup_name) == 0 {
				if len(pkg.typings) > 0 {
					lookup_name = _trim_dot_slash(pkg.typings)
				} else if len(pkg.types) > 0 {
					lookup_name = _trim_dot_slash(pkg.types)
				} else if len(pkg.main) > 0 {
					lookup_name = _trim_dot_slash(pkg.main)
				} else {
					lookup_name = "index"
				}
			}
			if res := _try_load_using_types_versions(r, pkg, tv_map, lookup_name, ext_mask); resolved_is_found(res) {
				return res
			}
		}
	}

	// 3. Direct subpath or root package probing.
	if len(rest) > 0 {
		// Nested package.json (e.g. `node_modules/pkg/sub/package.json`) when no root `exports`.
		if res := _load_relative_module(r, candidate, ext_mask, strict_esm, false, true); resolved_is_found(res) {
			if len(res.package_name) == 0 && pkg != nil {
				res.package_name = pkg.name
			}
			return res
		}
		return {}
	}

	// Root package import (`pkg`): try `package.json` fields (`typings`/`types`/`main`), then `index`.
	if res := _load_from_directory_worker(r, pkg_dir, pkg, ext_mask, strict_esm); resolved_is_found(res) {
		if len(res.package_name) == 0 && pkg != nil {
			res.package_name = pkg.name
		}
		return res
	}

	// In ESM mode, a bare package without `main`/`exports` still defaults to `index.js` -> `index.d.ts`/`index.ts`/`index.js`.
	if strict_esm {
		idx_buf: [1024]u8 = ---
		idx_js := _join_path_buf(r.arena, idx_buf[:], pkg_dir, "index.js")
		if path, kind, ok := _load_file_no_implicit_extensions(r, idx_js, ext_mask, true, nil); ok {
			return Resolved_Module{
				resolved_path       = path,
				package_name        = pkg.name if pkg != nil else "",
				kind                = kind,
				is_external_library = _is_in_node_modules(path),
			}
		}
	}

	return {}
}

@(private = "file", require_results)
_try_load_using_types_versions :: proc(
	r: ^Resolver,
	pkg: ^Package_Json_Info,
	tv_map: ^json.Object,
	module_subpath: string,
	ext_mask: _Ext_Mask,
) -> Resolved_Module {
	if tv_map == nil || len(tv_map.members) == 0 {
		return {}
	}

	matched_val: ^json.Value
	matched_star := ""
	best_prefix := -1
	best_suffix := -1

	for i in 0 ..< len(tv_map.members) {
		pat := tv_map.members[i].key
		star := strings.index_byte(pat, '*')
		if star < 0 {
			if pat == module_subpath {
				matched_val = &tv_map.members[i].value
				matched_star = ""
				break
			}
			continue
		}
		if strings.index_byte(pat[star + 1:], '*') >= 0 {
			continue
		}
		prefix := pat[:star]
		suffix := pat[star + 1:]
		if len(module_subpath) >= len(prefix) + len(suffix) &&
		   strings.has_prefix(module_subpath, prefix) &&
		   strings.has_suffix(module_subpath, suffix) {
			if len(prefix) > best_prefix || (len(prefix) == best_prefix && len(suffix) > best_suffix) {
				best_prefix = len(prefix)
				best_suffix = len(suffix)
				matched_val = &tv_map.members[i].value
				matched_star = module_subpath[len(prefix):len(module_subpath) - len(suffix)]
			}
		}
	}

	if matched_val == nil {
		return {}
	}
	arr, ok := json.value_array(matched_val)
	if !ok {
		return {}
	}

	expanded := ext_mask
	if ext_mask == {.Declaration} {
		expanded = {.TypeScript, .Declaration}
	}

	for i in 0 ..< len(arr) {
		target, s_ok := json.value_string(&arr[i])
		if !s_ok || len(target) == 0 {
			continue
		}
		subst_buf: [1024]u8 = ---
		subst := _replace_first_star_buf(r.arena, subst_buf[:], target, matched_star)
		cand_buf: [1024]u8 = ---
		cand := _join_path_buf(r.arena, cand_buf[:], pkg.dir, subst)

		if path, kind, found := _load_file_from_package_json_field(r, cand, expanded, false, nil); found {
			return Resolved_Module{
				resolved_path       = path,
				package_name        = pkg.name,
				kind                = kind,
				is_external_library = _is_in_node_modules(path),
			}
		}
		if res := _load_relative_module(r, cand, expanded, false, true, false); resolved_is_found(res) {
			res.package_name = pkg.name
			return res
		}
	}
	return {}
}

@(private = "file", require_results)
_resolve_from_type_roots :: proc(
	r: ^Resolver,
	name: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
) -> Resolved_Module {
	for root in r.opts.type_roots {
		if res := _resolve_from_single_type_root(r, root, name, ext_mask, is_esm, true); resolved_is_found(res) {
			return res
		}
	}
	return {}
}

@(private = "file", require_results)
_resolve_from_default_type_roots :: proc(
	r: ^Resolver,
	name: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
) -> Resolved_Module {
	base_buf: [1024]u8 = ---
	dir := _normalize_path_buf(r.arena, base_buf[:], r.opts.base_dir)
	for _ in 0 ..< 64 {
		if len(dir) == 0 {
			break
		}
		tr_buf: [1024]u8 = ---
		tr_dir := _join_path_buf(r.arena, tr_buf[:], dir, "node_modules/@types")
		if res := _resolve_from_single_type_root(r, tr_dir, name, ext_mask, is_esm, false); resolved_is_found(res) {
			return res
		}
		if dir == "." || dir == "/" {
			break
		}
		parent := dirname(dir)
		if parent == dir || len(parent) == 0 {
			break
		}
		dir = parent
	}
	return {}
}

@(private = "file", require_results)
_resolve_from_single_type_root :: proc(
	r: ^Resolver,
	root: string,
	name: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	allow_direct_file: bool,
) -> Resolved_Module {
	root_buf: [1024]u8 = ---
	norm_root := _normalize_path_buf(r.arena, root_buf[:], root)
	if !_fs_dir_exists(r, norm_root) {
		return {}
	}

	is_at_types_root := strings.has_suffix(norm_root, "/node_modules/@types") || norm_root == "node_modules/@types"
	lookup := name
	mangled_buf: [512]u8 = ---
	if is_at_types_root {
		lookup = _mangle_scoped_buf(r.arena, mangled_buf[:], name)
	}

	cand_buf: [1024]u8 = ---
	candidate := _join_path_buf(r.arena, cand_buf[:], norm_root, lookup)

	// Custom `typeRoots` may point to direct declaration files (e.g. `<typeRoot>/foo.d.ts`).
	if allow_direct_file && !is_at_types_root {
		if path, kind, found := _load_module_from_file(r, candidate, ext_mask, false, false, nil); found {
			return Resolved_Module{
				resolved_path       = path,
				kind                = kind,
				is_external_library = _is_in_node_modules(path),
			}
		}
	}

	// Try directory (`package.json` `exports`/`types`/`typings` or `index.d.ts`).
	pkg := get_package_json(r, candidate)
	if pkg != nil && pkg.has_exports && r.opts.mode != .Node10 {
		if res, status := _resolve_package_exports(r, pkg, ".", ext_mask, is_esm, 0); status == .Resolved {
			return res
		}
	}
	if res := _load_from_directory_worker(r, candidate, pkg, ext_mask, false); resolved_is_found(res) {
		return res
	}
	return {}
}

// =============================================================================
// File, Directory & Extension Probing
// =============================================================================

@(private = "file", require_results)
_load_relative_module :: proc(
	r: ^Resolver,
	candidate: string,
	ext_mask: _Ext_Mask,
	strict_esm: bool,
	from_config: bool,
	consider_pkg_json: bool,
) -> Resolved_Module {
	if len(candidate) == 0 {
		return {}
	}

	// File lookup (skip if trailing slash).
	if candidate[len(candidate) - 1] != '/' {
		parent := dirname(candidate)
		if len(parent) == 0 || _fs_dir_exists(r, parent) {
			resolved_using_ts := false
			is_arbitrary_ext := false
			if path, kind, found := _load_module_from_file(r, candidate, ext_mask, strict_esm, from_config, &resolved_using_ts, &is_arbitrary_ext); found {
				return Resolved_Module{
					resolved_path                       = path,
					kind                                = kind,
					is_external_library                 = _is_in_node_modules(path),
					resolved_using_ts_extension         = resolved_using_ts,
					is_arbitrary_extension_substitution = is_arbitrary_ext,
				}
			}
		}
	}

	// Directory lookup (forbidden in strict ESM relative imports!).
	if !strict_esm && _fs_dir_exists(r, candidate) {
		pkg: ^Package_Json_Info
		if consider_pkg_json {
			pkg = get_package_json(r, candidate)
		}
		return _load_from_directory_worker(r, candidate, pkg, ext_mask, strict_esm)
	}

	return {}
}

@(private = "file", require_results)
_load_from_directory_worker :: proc(
	r: ^Resolver,
	dir: string,
	pkg: ^Package_Json_Info,
	ext_mask: _Ext_Mask,
	strict_esm: bool,
) -> Resolved_Module {
	if pkg != nil && pkg.valid {
		entry := ""
		if .Declaration in ext_mask {
			if len(pkg.typings) > 0 {
				entry = pkg.typings
			} else if len(pkg.types) > 0 {
				entry = pkg.types
			}
		}
		if len(entry) == 0 {
			if r.opts.mode == .Bundler && len(pkg.module) > 0 {
				entry = pkg.module
			} else if len(pkg.main) > 0 {
				entry = pkg.main
			}
		}

		if len(entry) > 0 {
			cand_buf: [1024]u8 = ---
			cand := _join_path_buf(r.arena, cand_buf[:], dir, entry)

			// A `package.json` `types` field may legally point to a `.ts` file even in declaration-only mode.
			expanded := ext_mask
			if ext_mask == {.Declaration} {
				expanded = {.TypeScript, .Declaration}
			}

			if path, kind, found := _load_file_from_package_json_field(r, cand, expanded, false, nil); found {
				return Resolved_Module{
					resolved_path       = path,
					package_name        = pkg.name,
					kind                = kind,
					is_external_library = _is_in_node_modules(path),
				}
			}

			// Allow extensionless `main` / `types` fields in CJS/Bundler packages.
			field_strict_esm := strict_esm && pkg.type_is_module
			if res := _load_relative_module(r, cand, expanded, field_strict_esm, true, false); resolved_is_found(res) {
				res.package_name = pkg.name
				return res
			}
		}
	}

	// Implicit `index.*` directory lookup (disabled in strict ESM).
	if !strict_esm && _fs_dir_exists(r, dir) {
		idx_buf: [1024]u8 = ---
		idx_cand := _join_path_buf(r.arena, idx_buf[:], dir, "index")
		if path, kind, found := _load_module_from_file(r, idx_cand, ext_mask, false, true, nil); found {
			return Resolved_Module{
				resolved_path       = path,
				package_name        = pkg.name if pkg != nil else "",
				kind                = kind,
				is_external_library = _is_in_node_modules(path),
			}
		}
	}

	return {}
}

// Resolve a path coming from `package.json` (`exports`, `imports`, `types`, `main`).
@(private, require_results)
_load_file_from_package_json_field :: proc(
	r: ^Resolver,
	candidate: string,
	ext_mask: _Ext_Mask,
	pattern_ends_with_star: bool,
	resolved_using_ts_out: ^bool,
	is_arbitrary_ext_out: ^bool = nil,
) -> (
	path: string,
	kind: Resolved_Module_Kind,
	found: bool,
) {
	// Direct exact match for TS or DTS paths explicitly written in package.json.
	cand_kind := _classify_extension(candidate)
	if (cand_kind == .Source_TS && (.TypeScript in ext_mask)) ||
	   (cand_kind == .Source_DTS && (.Declaration in ext_mask)) {
		if _fs_file_exists(r, candidate) {
			if owned, err := arena.alloc_string(r.arena, candidate); err == nil {
				if resolved_using_ts_out != nil {
					resolved_using_ts_out^ = pattern_ends_with_star
				}
				return owned, cand_kind, true
			}
		}
		return "", .Unresolved, false
	}

	// Direct exact match for configured extra source extensions (e.g. `.svelte`, `.vue`).
	if (.TypeScript in ext_mask) &&
	   _has_extra_source_ext(r.opts.extra_source_extensions, candidate) &&
	   _fs_file_exists(r, candidate) {
		if owned, err := arena.alloc_string(r.arena, candidate); err == nil {
			return owned, .Source_TS, true
		}
	}

	return _load_file_no_implicit_extensions(r, candidate, ext_mask, !pattern_ends_with_star, resolved_using_ts_out, is_arbitrary_ext_out)
}

@(private = "file", require_results)
_load_module_from_file :: proc(
	r: ^Resolver,
	candidate: string,
	ext_mask: _Ext_Mask,
	strict_esm: bool,
	from_config: bool,
	resolved_using_ts_out: ^bool,
	is_arbitrary_ext_out: ^bool = nil,
) -> (
	path: string,
	kind: Resolved_Module_Kind,
	found: bool,
) {
	// 1. Extension substitution / explicit extension lookup (e.g. `./foo.js` -> `./foo.ts`).
	if p, k, ok := _load_file_no_implicit_extensions(r, candidate, ext_mask, from_config, resolved_using_ts_out, is_arbitrary_ext_out); ok {
		return p, k, true
	}

	// 2. Extensionless probing (e.g. `./foo` -> `./foo.ts`, or `./app.config` -> `./app.config.ts`).
	if !strict_esm {
		return _try_adding_extensions(r, candidate, "", ext_mask, from_config, resolved_using_ts_out, is_arbitrary_ext_out)
	}

	return "", .Unresolved, false
}

@(private = "file", require_results)
_load_file_no_implicit_extensions :: proc(
	r: ^Resolver,
	candidate: string,
	ext_mask: _Ext_Mask,
	from_config: bool,
	resolved_using_ts_out: ^bool,
	is_arbitrary_ext_out: ^bool = nil,
) -> (
	path: string,
	kind: Resolved_Module_Kind,
	found: bool,
) {
	base := basename(candidate)
	dot_idx := strings.last_index_byte(base, '.')
	if dot_idx <= 0 {
		return "", .Unresolved, false
	}

	ext := _known_extension(candidate)
	if len(ext) == 0 {
		// Arbitrary extension (e.g. `.css`, `.svelte`) for TS 5.0 `.d.<ext>.ts` declaration files.
		ext = base[dot_idx:]
	}
	stem := candidate[:len(candidate) - len(ext)]
	return _try_adding_extensions(r, stem, ext, ext_mask, from_config, resolved_using_ts_out, is_arbitrary_ext_out)
}

@(private = "file", require_results)
_try_adding_extensions :: proc(
	r: ^Resolver,
	stem: string,
	orig_ext: string,
	ext_mask: _Ext_Mask,
	from_config: bool,
	resolved_using_ts_out: ^bool,
	is_arbitrary_ext_out: ^bool = nil,
) -> (
	path: string,
	kind: Resolved_Module_Kind,
	found: bool,
) {
	switch orig_ext {
	case ".mjs", ".mts", ".d.mts":
		is_ts_orig := orig_ext == ".mts" || orig_ext == ".d.mts"
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".mts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.mts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_DTS, true
			}
		}
		if .JavaScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".mjs"); ok {
				return p, .Source_JS, true
			}
		}
		return "", .Unresolved, false

	case ".cjs", ".cts", ".d.cts":
		is_ts_orig := orig_ext == ".cts" || orig_ext == ".d.cts"
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".cts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.cts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_DTS, true
			}
		}
		if .JavaScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".cjs"); ok {
				return p, .Source_JS, true
			}
		}
		return "", .Unresolved, false

	case ".json":
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.json.ts"); ok {
				_set_ts_ext_flag(is_arbitrary_ext_out, true)
				return p, .Source_DTS, true
			}
		}
		if .Json in ext_mask {
			if p, ok := _try_ext(r, stem, ".json"); ok {
				return p, .Json, true
			}
		}
		return "", .Unresolved, false

	case ".jsx", ".tsx":
		is_ts_orig := orig_ext == ".tsx"
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".tsx"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
			if p, ok := _try_ext(r, stem, ".ts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.ts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_DTS, true
			}
		}
		if .JavaScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".jsx"); ok {
				return p, .Source_JS, true
			}
			if p, ok := _try_ext(r, stem, ".js"); ok {
				return p, .Source_JS, true
			}
		}
		return "", .Unresolved, false

	case ".js", ".ts", ".d.ts":
		is_ts_orig := orig_ext == ".ts" || orig_ext == ".d.ts"
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".ts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
			if p, ok := _try_ext(r, stem, ".tsx"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.ts"); ok {
				_set_ts_ext_flag(resolved_using_ts_out, !from_config && is_ts_orig)
				return p, .Source_DTS, true
			}
		}
		if .JavaScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".js"); ok {
				return p, .Source_JS, true
			}
			if p, ok := _try_ext(r, stem, ".jsx"); ok {
				return p, .Source_JS, true
			}
		}
		return "", .Unresolved, false

	case "":
		// Extensionless probing (Bundler / Node10 / CJS):
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".ts"); ok {
				return p, .Source_TS, true
			}
			if p, ok := _try_ext(r, stem, ".tsx"); ok {
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.ts"); ok {
				return p, .Source_DTS, true
			}
		}
		if .TypeScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".mts"); ok {
				return p, .Source_TS, true
			}
			if p, ok := _try_ext(r, stem, ".cts"); ok {
				return p, .Source_TS, true
			}
		}
		if .Declaration in ext_mask {
			if p, ok := _try_ext(r, stem, ".d.mts"); ok {
				return p, .Source_DTS, true
			}
			if p, ok := _try_ext(r, stem, ".d.cts"); ok {
				return p, .Source_DTS, true
			}
		}
		if .JavaScript in ext_mask {
			if p, ok := _try_ext(r, stem, ".js"); ok {
				return p, .Source_JS, true
			}
			if p, ok := _try_ext(r, stem, ".jsx"); ok {
				return p, .Source_JS, true
			}
			if p, ok := _try_ext(r, stem, ".mjs"); ok {
				return p, .Source_JS, true
			}
			if p, ok := _try_ext(r, stem, ".cjs"); ok {
				return p, .Source_JS, true
			}
		}
		if .Json in ext_mask {
			if p, ok := _try_ext(r, stem, ".json"); ok {
				return p, .Json, true
			}
		}
		return "", .Unresolved, false

	case:
		// Configured extra source extension (e.g. `./Foo.svelte` -> `./Foo.svelte`).
		if (.TypeScript in ext_mask) && _has_extra_source_ext(r.opts.extra_source_extensions, orig_ext) {
			if p, ok := _try_ext(r, stem, orig_ext); ok {
				return p, .Source_TS, true
			}
		}
		// Arbitrary extension declaration file: `foo.css` -> `foo.d.css.ts`.
		if .Declaration in ext_mask && len(orig_ext) > 1 && orig_ext[0] == '.' {
			arb_buf: [64]u8 = ---
			arb_ext := _concat3_buf(r.arena, arb_buf[:], ".d", orig_ext, ".ts")
			if p, ok := _try_ext(r, stem, arb_ext); ok {
				_set_ts_ext_flag(is_arbitrary_ext_out, true)
				return p, .Source_DTS, true
			}
		}
		return "", .Unresolved, false
	}
}

@(private = "file", require_results)
_try_ext :: proc(r: ^Resolver, stem: string, ext: string) -> (string, bool) {
	buf: [1024]u8 = ---
	full := _concat2_buf(r.arena, buf[:], stem, ext)
	if !_fs_file_exists(r, full) {
		return "", false
	}
	owned, err := arena.alloc_string(r.arena, full)
	if err != nil {
		return "", false
	}
	return owned, true
}

@(private = "file")
_set_ts_ext_flag :: #force_inline proc "contextless" (dst: ^bool, val: bool) {
	if dst != nil {
		dst^ = val
	}
}

// =============================================================================
// Helpers: FS Dispatch, ESM Detection, Symlinks, Extensions & Buffer Utilities
// =============================================================================

@(private = "file", require_results)
_finalize_resolved_module :: proc(
	r: ^Resolver,
	res: Resolved_Module,
	specifier: string,
) -> Resolved_Module {
	out := res
	if !resolved_is_found(out) || out.kind == .Ambient_Module {
		return out
	}
	if !r.opts.preserve_symlinks &&
	   out.is_external_library &&
	   !is_relative_specifier(specifier) &&
	   r.fs.realpath != nil {
		if rp, ok := r.fs.realpath(r.fs.user_data, out.resolved_path, r.arena); ok && len(rp) > 0 {
			out.resolved_path = normalize_path(r.arena, rp)
		}
	}
	return out
}

@(private = "file", require_results)
_resolve_is_esm :: proc(
	r: ^Resolver,
	containing_file: string,
	containing_dir: string,
	kind: Import_Kind,
) -> bool {
	switch kind {
	case .CJS_Require, .Triple_Slash_Path:
		return false
	case .ESM_Import, .Dynamic_Import:
		return true
	case .Triple_Slash_Types:
		return r.opts.mode == .Bundler || _file_is_esm_module(r, containing_file, containing_dir)
	case .Type_Import:
		if r.opts.mode == .Bundler || r.opts.mode == .Node10 {
			return true
		}
		return _file_is_esm_module(r, containing_file, containing_dir)
	}
	return true
}

@(private = "file", require_results)
_file_is_esm_module :: proc(r: ^Resolver, containing_file: string, containing_dir: string) -> bool {
	if strings.has_suffix(containing_file, ".mts") ||
	   strings.has_suffix(containing_file, ".mjs") ||
	   strings.has_suffix(containing_file, ".d.mts") {
		return true
	}
	if strings.has_suffix(containing_file, ".cts") ||
	   strings.has_suffix(containing_file, ".cjs") ||
	   strings.has_suffix(containing_file, ".d.cts") {
		return false
	}
	if _has_extra_source_ext(r.opts.extra_source_extensions, containing_file) {
		return true
	}
	pkg := find_nearest_package_json(r, containing_dir)
	return pkg != nil && pkg.type_is_module
}

@(private, require_results)
_fs_file_exists :: #force_inline proc(r: ^Resolver, path: string) -> bool {
	if r == nil || r.fs.file_exists == nil || len(path) == 0 {
		return false
	}
	return r.fs.file_exists(r.fs.user_data, path)
}

@(private, require_results)
_fs_dir_exists :: #force_inline proc(r: ^Resolver, path: string) -> bool {
	if r == nil || r.fs.dir_exists == nil || len(path) == 0 {
		return false
	}
	return r.fs.dir_exists(r.fs.user_data, path)
}

@(private, require_results)
_fs_read_file :: #force_inline proc(r: ^Resolver, path: string) -> (string, bool) {
	if r == nil || r.fs.read_file == nil || len(path) == 0 {
		return "", false
	}
	return r.fs.read_file(r.fs.user_data, path, r.arena)
}

@(private, require_results)
_is_in_node_modules :: proc "contextless" (path: string) -> bool {
	return _str_contains(path, "/node_modules/")
}

@(private = "file", require_results)
_has_extra_source_ext :: proc "contextless" (exts: []string, path_or_ext: string) -> bool {
	for ext in exts {
		if len(ext) <= 1 || ext[0] != '.' || len(path_or_ext) < len(ext) {
			continue
		}
		tail := path_or_ext[len(path_or_ext) - len(ext):]
		matched := true
		for i in 0 ..< len(ext) {
			ca := tail[i]
			cb := ext[i]
			if ca >= 'A' && ca <= 'Z' {
				ca += 32
			}
			if cb >= 'A' && cb <= 'Z' {
				cb += 32
			}
			if ca != cb {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_known_extension :: proc "contextless" (path: string) -> string {
	if _str_has_suffix(path, ".d.mts") {
		return ".d.mts"
	}
	if _str_has_suffix(path, ".d.cts") {
		return ".d.cts"
	}
	if _str_has_suffix(path, ".d.ts") {
		return ".d.ts"
	}
	if _str_has_suffix(path, ".json") {
		return ".json"
	}
	if _str_has_suffix(path, ".tsx") {
		return ".tsx"
	}
	if _str_has_suffix(path, ".jsx") {
		return ".jsx"
	}
	if _str_has_suffix(path, ".mts") {
		return ".mts"
	}
	if _str_has_suffix(path, ".cts") {
		return ".cts"
	}
	if _str_has_suffix(path, ".mjs") {
		return ".mjs"
	}
	if _str_has_suffix(path, ".cjs") {
		return ".cjs"
	}
	if _str_has_suffix(path, ".ts") {
		return ".ts"
	}
	if _str_has_suffix(path, ".js") {
		return ".js"
	}
	return ""
}

// Return true iff `path` is a TypeScript 5.0 arbitrary-extension declaration file
// (`*.d.<ext>.ts`, e.g. `component.d.html.ts`, `data.d.json.ts`, `styles.d.css.ts`),
// excluding standard `.d.ts`, `.d.mts`, and `.d.cts` declaration files.
@(require_results)
is_arbitrary_extension_dts :: proc "contextless" (path: string) -> bool {
	if !_str_has_suffix(path, ".ts") {
		return false
	}
	if _str_has_suffix(path, ".d.ts") ||
	   _str_has_suffix(path, ".d.mts") ||
	   _str_has_suffix(path, ".d.cts") {
		return false
	}
	base := basename(path)
	// Need `<stem>.d.<ext>.ts` where stem >= 1 byte and ext >= 1 byte.
	if len(base) < 8 {
		return false
	}
	without_ts := base[:len(base) - 3]
	for i := len(without_ts) - 3; i >= 1; i -= 1 {
		if without_ts[i] == '.' && without_ts[i + 1] == 'd' && without_ts[i + 2] == '.' {
			return i + 3 < len(without_ts)
		}
	}
	return false
}

@(private = "file", require_results)
_classify_extension :: proc "contextless" (path: string) -> Resolved_Module_Kind {
	if _str_has_suffix(path, ".d.ts") ||
	   _str_has_suffix(path, ".d.mts") ||
	   _str_has_suffix(path, ".d.cts") {
		return .Source_DTS
	}
	// Arbitrary declaration file: `*.d.<ext>.ts`
	if _str_has_suffix(path, ".ts") {
		base := basename(path)
		if _str_contains(base, ".d.") {
			return .Source_DTS
		}
		return .Source_TS
	}
	if _str_has_suffix(path, ".tsx") ||
	   _str_has_suffix(path, ".mts") ||
	   _str_has_suffix(path, ".cts") {
		return .Source_TS
	}
	if _str_has_suffix(path, ".js") ||
	   _str_has_suffix(path, ".jsx") ||
	   _str_has_suffix(path, ".mjs") ||
	   _str_has_suffix(path, ".cjs") {
		return .Source_JS
	}
	if _str_has_suffix(path, ".json") {
		return .Json
	}
	return .Unresolved
}

@(private = "file", require_results)
_kind_allowed_by_mask :: proc "contextless" (kind: Resolved_Module_Kind, mask: _Ext_Mask) -> bool {
	#partial switch kind {
	case .Source_TS:
		return .TypeScript in mask
	case .Source_DTS:
		return .Declaration in mask
	case .Source_JS:
		return .JavaScript in mask
	case .Json:
		return .Json in mask
	}
	return false
}

@(private = "file", require_results)
_containing_dir_buf :: proc(r: ^Resolver, buf: []u8, containing_file: string) -> string {
	if len(containing_file) == 0 {
		return _normalize_path_buf(r.arena, buf, r.opts.base_dir)
	}
	norm := _normalize_path_buf(r.arena, buf, containing_file)
	dir := dirname(norm)
	if len(dir) == 0 {
		return _normalize_path_buf(r.arena, buf, r.opts.base_dir)
	}
	return dir
}

@(private = "file", require_results)
_make_cache_key_buf :: proc(
	a: ^arena.Arena,
	buf: []u8,
	dir: string,
	spec: string,
	disc: u8,
) -> string {
	total := len(dir) + 1 + len(spec) + 2
	dst := buf
	if total > len(buf) {
		alloc_buf, err := arena.alloc_slice(a, u8, total)
		if err != nil {
			return ""
		}
		dst = alloc_buf
	}
	off := 0
	copy(dst[off:], dir)
	off += len(dir)
	dst[off] = 0
	off += 1
	copy(dst[off:], spec)
	off += len(spec)
	dst[off] = 0
	off += 1
	dst[off] = disc
	off += 1
	return string(dst[:off])
}

@(private = "file", require_results)
_is_clean_posix_path :: proc "contextless" (p: string) -> bool {
	n := len(p)
	if n == 0 || p == "/" {
		return true
	}
	if p[n - 1] == '/' {
		return false
	}
	prev_slash := false
	seg_start := 0
	for i in 0 ..< n {
		c := p[i]
		if c == '\\' {
			return false
		}
		if c == '/' {
			if prev_slash {
				return false
			}
			if i > seg_start {
				seg := p[seg_start:i]
				if seg == "." || seg == ".." {
					return false
				}
			}
			prev_slash = true
			seg_start = i + 1
		} else {
			prev_slash = false
		}
	}
	if seg_start < n {
		last := p[seg_start:]
		if last == "." || last == ".." {
			return false
		}
	}
	return true
}

// Normalize `path` into `buf` (or `a` if `path` exceeds `len(buf)`).
// Returns `path` verbatim with zero copies if already clean.
@(private, require_results)
_normalize_path_buf :: proc(a: ^arena.Arena, buf: []u8, path: string) -> string {
	if _is_clean_posix_path(path) {
		return path
	}
	return _normalize_into_buf(a, buf, path)
}

// Always write normalized `path` into `buf` (or an arena buffer if `len(path) + 2 > len(buf)`).
// Never aliases `path`, so callers may pass stack-allocated scratch strings as `path`.
@(private = "file", require_results)
_normalize_into_buf :: proc(a: ^arena.Arena, buf: []u8, path: string) -> string {
	if len(path) == 0 {
		return ""
	}

	is_abs := path[0] == '/' || path[0] == '\\'
	dst := buf
	if len(path) + 2 > len(buf) {
		if a == nil {
			return ""
		}
		alloc_buf, err := arena.alloc_slice(a, u8, len(path) + 2)
		if err != nil {
			return ""
		}
		dst = alloc_buf
	}

	MAX_SEGS :: 128
	seg_starts: [dynamic; MAX_SEGS]int
	seg_lens: [dynamic; MAX_SEGS]int
	overflow_starts: [dynamic]int
	overflow_lens: [dynamic]int
	use_overflow := false

	i := 0
	for i < len(path) {
		for i < len(path) && (path[i] == '/' || path[i] == '\\') {
			i += 1
		}
		if i >= len(path) {
			break
		}
		start := i
		for i < len(path) && path[i] != '/' && path[i] != '\\' {
			i += 1
		}
		seg := path[start:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			cur_len := len(overflow_starts) if use_overflow else len(seg_starts)
			if cur_len > 0 {
				last_start := overflow_starts[cur_len - 1] if use_overflow else seg_starts[cur_len - 1]
				last_len := overflow_lens[cur_len - 1] if use_overflow else seg_lens[cur_len - 1]
				if path[last_start:last_start + last_len] != ".." {
					if use_overflow {
						pop(&overflow_starts)
						pop(&overflow_lens)
					} else {
						_, _ = pop_safe(&seg_starts)
						_, _ = pop_safe(&seg_lens)
					}
					continue
				}
			}
			if is_abs {
				continue
			}
		}

		if !use_overflow {
			if len(seg_starts) < MAX_SEGS {
				append(&seg_starts, start)
				append(&seg_lens, i - start)
			} else if a != nil {
				use_overflow = true
				alloc := arena.allocator(a)
				overflow_starts = make([dynamic]int, 0, MAX_SEGS * 2, alloc)
				overflow_lens = make([dynamic]int, 0, MAX_SEGS * 2, alloc)
				append(&overflow_starts, ..seg_starts[:])
				append(&overflow_lens, ..seg_lens[:])
				append(&overflow_starts, start)
				append(&overflow_lens, i - start)
			}
		} else {
			append(&overflow_starts, start)
			append(&overflow_lens, i - start)
		}
	}

	starts := overflow_starts[:] if use_overflow else seg_starts[:]
	lens := overflow_lens[:] if use_overflow else seg_lens[:]

	off := 0
	if is_abs {
		dst[0] = '/'
		off = 1
	}
	for k in 0 ..< len(starts) {
		if k > 0 {
			dst[off] = '/'
			off += 1
		}
		s := path[starts[k]:starts[k] + lens[k]]
		copy(dst[off:], s)
		off += len(s)
	}

	if off == 0 {
		return ""
	}
	return string(dst[:off])
}

@(private, require_results)
_join_path_buf :: proc(a: ^arena.Arena, buf: []u8, base: string, rel: string) -> string {
	if len(rel) == 0 {
		return _normalize_into_buf(a, buf, base)
	}
	if len(base) == 0 || rel[0] == '/' || rel[0] == '\\' {
		return _normalize_into_buf(a, buf, rel)
	}

	raw_buf: [1024]u8 = ---
	need := len(base) + 1 + len(rel)
	raw_dst := raw_buf[:]
	if need > len(raw_buf) {
		if a == nil {
			return ""
		}
		alloc_buf, err := arena.alloc_slice(a, u8, need)
		if err != nil {
			return ""
		}
		raw_dst = alloc_buf
	}
	copy(raw_dst[0:], base)
	raw_dst[len(base)] = '/'
	copy(raw_dst[len(base) + 1:], rel)
	return _normalize_into_buf(a, buf, string(raw_dst[:need]))
}

@(private, require_results)
_concat2_buf :: proc(a: ^arena.Arena, buf: []u8, s1, s2: string) -> string {
	total := len(s1) + len(s2)
	dst := buf
	if total > len(buf) {
		if a == nil {
			return s1
		}
		alloc_buf, err := arena.alloc_slice(a, u8, total)
		if err != nil {
			return s1
		}
		dst = alloc_buf
	}
	copy(dst[0:], s1)
	copy(dst[len(s1):], s2)
	return string(dst[:total])
}

@(private = "file", require_results)
_concat3_buf :: proc(a: ^arena.Arena, buf: []u8, s1, s2, s3: string) -> string {
	total := len(s1) + len(s2) + len(s3)
	dst := buf
	if total > len(buf) {
		if a == nil {
			return s1
		}
		alloc_buf, err := arena.alloc_slice(a, u8, total)
		if err != nil {
			return s1
		}
		dst = alloc_buf
	}
	off := 0
	copy(dst[off:], s1)
	off += len(s1)
	copy(dst[off:], s2)
	off += len(s2)
	copy(dst[off:], s3)
	off += len(s3)
	return string(dst[:off])
}

@(private = "file", require_results)
_replace_first_star_buf :: proc(a: ^arena.Arena, buf: []u8, tmpl: string, repl: string) -> string {
	star := strings.index_byte(tmpl, '*')
	if star < 0 {
		return tmpl
	}
	return _concat3_buf(a, buf, tmpl[:star], repl, tmpl[star + 1:])
}

@(private, require_results)
_replace_all_star_buf :: proc(a: ^arena.Arena, buf: []u8, tmpl: string, repl: string) -> string {
	stars := 0
	for i in 0 ..< len(tmpl) {
		if tmpl[i] == '*' {
			stars += 1
		}
	}
	if stars == 0 {
		return tmpl
	}
	total := len(tmpl) - stars + stars * len(repl)
	dst := buf
	if total > len(buf) {
		if a == nil {
			return tmpl
		}
		alloc_buf, err := arena.alloc_slice(a, u8, total)
		if err != nil {
			return tmpl
		}
		dst = alloc_buf
	}
	off := 0
	for i in 0 ..< len(tmpl) {
		if tmpl[i] == '*' {
			copy(dst[off:], repl)
			off += len(repl)
		} else {
			dst[off] = tmpl[i]
			off += 1
		}
	}
	return string(dst[:off])
}

@(private = "file", require_results)
_mangle_scoped_buf :: proc(a: ^arena.Arena, buf: []u8, spec: string) -> string {
	if len(spec) == 0 || spec[0] != '@' {
		return spec
	}
	slash := strings.index_byte(spec, '/')
	if slash <= 1 || slash >= len(spec) - 1 {
		return spec
	}
	return _concat3_buf(a, buf, spec[1:slash], "__", spec[slash + 1:])
}

@(private = "file", require_results)
_path_has_dir_prefix :: proc "contextless" (path: string, dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if dir == "/" {
		return len(path) > 0 && path[0] == '/'
	}
	if !_str_has_prefix(path, dir) {
		return false
	}
	return len(path) == len(dir) || path[len(dir)] == '/'
}

@(private = "file", require_results)
_strip_dir_prefix :: proc "contextless" (path: string, dir: string) -> string {
	if dir == "/" {
		return path[1:] if len(path) > 0 && path[0] == '/' else path
	}
	if len(path) <= len(dir) {
		return ""
	}
	if path[len(dir)] == '/' {
		return path[len(dir) + 1:]
	}
	return path[len(dir):]
}

@(private = "file", require_results)
_trim_dot_slash :: proc "contextless" (s: string) -> string {
	if _str_has_prefix(s, "./") {
		return s[2:]
	}
	return s
}

@(private, require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private, require_results)
_str_has_suffix :: #force_inline proc "contextless" (s, suffix: string) -> bool {
	return len(s) >= len(suffix) && s[len(s) - len(suffix):] == suffix
}

@(private, require_results)
_str_contains :: proc "contextless" (s, substr: string) -> bool {
	if len(substr) == 0 {
		return true
	}
	if len(substr) > len(s) {
		return false
	}
	first := substr[0]
	limit := len(s) - len(substr)
	for i := 0; i <= limit; i += 1 {
		if s[i] == first && s[i:i + len(substr)] == substr {
			return true
		}
	}
	return false
}

@(private, require_results)
_str_trim_ascii_space :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') {
		hi -= 1
	}
	return s[lo:hi]
}
