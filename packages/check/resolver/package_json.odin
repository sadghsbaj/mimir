#+vet explicit-allocators
package resolver

import "core:slice"
import "core:strings"
import json "../../json"
import "mimir:arena"

// Parsed and cached metadata from a single `package.json` file.
// All strings and JSON AST pointers live in the Resolver's arena.
Package_Json_Info :: struct {
	dir:            string,
	name:           string,
	version:        string,
	main:           string,
	module:         string,
	types:          string,
	typings:        string,
	exports:        ^json.Value,
	imports:        ^json.Value,
	types_versions: ^json.Value,
	type_is_module: bool,
	has_exports:    bool,
	has_imports:    bool,
	valid:          bool,
}

// Outcome of matching and resolving an `exports` or `imports` entry.
@(private)
Export_Match_Status :: enum u8 {
	Not_Found    = 0,
	Resolved     = 1,
	Blocked_Null = 2,
}

// Lookup (and cache) the parsed `package.json` directly inside `dir`.
// Returns nil if `dir/package.json` does not exist or fails to parse as a JSON object.
// Both positive and negative results are cached per normalized directory path.
@(require_results)
get_package_json :: proc(r: ^Resolver, dir: string) -> ^Package_Json_Info {
	if r == nil || len(dir) == 0 {
		return nil
	}

	norm_buf: [1024]u8 = ---
	norm_dir := _normalize_path_buf(r.arena, norm_buf[:], dir)

	if cached, found := r.pkg_cache[norm_dir]; found {
		r.pkg_cache_hits += 1
		return cached
	}
	r.pkg_cache_misses += 1

	key, key_err := arena.alloc_string(r.arena, norm_dir)
	if key_err != nil {
		return nil
	}

	pkg_path_buf: [1024]u8 = ---
	pkg_path := _join_path_buf(r.arena, pkg_path_buf[:], norm_dir, "package.json")
	if !_fs_file_exists(r, pkg_path) {
		r.pkg_cache[key] = nil
		return nil
	}

	raw, read_ok := _fs_read_file(r, pkg_path)
	if !read_ok || len(raw) == 0 {
		r.pkg_cache[key] = nil
		return nil
	}

	parsed := json.parse_string(r.arena, raw, nil, json.JSON_OPTIONS_STRICT)
	if parsed.doc == nil || !parsed.doc.has_root {
		r.pkg_cache[key] = nil
		return nil
	}
	root_obj, is_obj := json.value_object(&parsed.doc.root)
	if !is_obj || root_obj == nil {
		r.pkg_cache[key] = nil
		return nil
	}

	info, alloc_err := arena.alloc(r.arena, Package_Json_Info)
	if alloc_err != nil {
		return nil
	}

	info.dir = key
	info.valid = true

	if s, ok := json.object_get_string(root_obj, "name"); ok {
		info.name = s
	}
	if s, ok := json.object_get_string(root_obj, "version"); ok {
		info.version = s
	}
	if s, ok := json.object_get_string(root_obj, "type"); ok {
		info.type_is_module = s == "module"
	}
	if s, ok := json.object_get_string(root_obj, "main"); ok {
		info.main = s
	}
	if s, ok := json.object_get_string(root_obj, "module"); ok {
		info.module = s
	}
	if s, ok := json.object_get_string(root_obj, "types"); ok {
		info.types = s
	}
	if s, ok := json.object_get_string(root_obj, "typings"); ok {
		info.typings = s
	}
	if m, ok := json.object_get(root_obj, "exports"); ok {
		info.exports = &m.value
		// Top-level `"exports": null` does not block fallback resolution in TypeScript.
		info.has_exports = m.value.kind != .Null
	}
	if m, ok := json.object_get(root_obj, "imports"); ok {
		info.imports = &m.value
		info.has_imports = m.value.kind == .Object
	}
	if m, ok := json.object_get(root_obj, "typesVersions"); ok {
		if m.value.kind == .Object {
			info.types_versions = &m.value
		}
	}

	r.pkg_cache[key] = info
	return info
}

// Walk ancestor directories starting at `start_dir` and return the nearest `package.json`,
// skipping bare `node_modules` container directories.
@(require_results)
find_nearest_package_json :: proc(r: ^Resolver, start_dir: string) -> ^Package_Json_Info {
	if r == nil || len(start_dir) == 0 {
		return nil
	}

	norm_buf: [1024]u8 = ---
	dir := _normalize_path_buf(r.arena, norm_buf[:], start_dir)

	for len(dir) > 0 {
		if basename(dir) != "node_modules" {
			if pkg := get_package_json(r, dir); pkg != nil && pkg.valid {
				return pkg
			}
		}
		parent := dirname(dir)
		if parent == dir || len(parent) == 0 {
			break
		}
		dir = parent
	}
	return nil
}

// Resolve `subpath` (`.` or `./sub`) against `pkg.exports` under active conditions.
@(private, require_results)
_resolve_package_exports :: proc(
	r: ^Resolver,
	pkg: ^Package_Json_Info,
	subpath: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> (
	res: Resolved_Module,
	status: Export_Match_Status,
) {
	if pkg == nil || !pkg.has_exports || pkg.exports == nil {
		return {}, .Not_Found
	}

	exp := pkg.exports
	if subpath == "." {
		main_target: ^json.Value
		#partial switch exp.kind {
		case .String, .Array:
			main_target = exp
		case .Object:
			if obj, ok := json.value_object(exp); ok {
				if _exports_object_is_subpaths(obj) {
					if dot_member, has_dot := json.object_get(obj, "."); has_dot {
						main_target = &dot_member.value
					}
				} else {
					main_target = exp
				}
			}
		}
		if main_target == nil {
			return {}, .Not_Found
		}
		return _resolve_export_or_import_target(
			r,
			pkg,
			main_target,
			subpath,
			"",
			false,
			false,
			ext_mask,
			is_esm,
			depth,
		)
	}

	if exp.kind == .Object {
		if obj, ok := json.value_object(exp); ok && _exports_object_is_subpaths(obj) {
			return _resolve_exports_or_imports_map(
				r,
				pkg,
				obj,
				subpath,
				false,
				ext_mask,
				is_esm,
				depth,
			)
		}
	}

	return {}, .Not_Found
}

// Resolve a `#...` subpath import specifier against `pkg.imports`.
@(private, require_results)
_resolve_package_imports :: proc(
	r: ^Resolver,
	pkg: ^Package_Json_Info,
	specifier: string,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> (
	res: Resolved_Module,
	status: Export_Match_Status,
) {
	if pkg == nil || !pkg.has_imports || pkg.imports == nil {
		return {}, .Not_Found
	}
	obj, ok := json.value_object(pkg.imports)
	if !ok || obj == nil {
		return {}, .Not_Found
	}
	return _resolve_exports_or_imports_map(
		r,
		pkg,
		obj,
		specifier,
		true,
		ext_mask,
		is_esm,
		depth,
	)
}

// Return true iff an `exports` JSON object is a subpath map (keys starting with `.`)
// rather than a condition map.
@(private = "file", require_results)
_exports_object_is_subpaths :: proc "contextless" (obj: ^json.Object) -> bool {
	if obj == nil || len(obj.members) == 0 {
		return false
	}
	return len(obj.members[0].key) > 0 && obj.members[0].key[0] == '.'
}

// Match `spec` against an `exports` or `imports` map (exact match first, then pattern keys
// sorted by Node/TypeScript specificity: longest prefix before `*`, then longest total key).
@(private = "file", require_results)
_resolve_exports_or_imports_map :: proc(
	r: ^Resolver,
	pkg: ^Package_Json_Info,
	table: ^json.Object,
	spec: string,
	is_imports: bool,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> (
	res: Resolved_Module,
	status: Export_Match_Status,
) {
	if table == nil || len(table.members) == 0 {
		return {}, .Not_Found
	}

	// 1. Exact key match (disallowed for specifiers containing `*` or ending in `/`).
	if !strings.has_suffix(spec, "/") && strings.index_byte(spec, '*') < 0 {
		if m, ok := json.object_get(table, spec); ok {
			return _resolve_export_or_import_target(
				r,
				pkg,
				&m.value,
				spec,
				"",
				false,
				is_imports,
				ext_mask,
				is_esm,
				depth,
			)
		}
	}

	// 2. Collect pattern keys (single `*` or legacy trailing `/`) and sort by specificity.
	Pattern_Entry :: struct {
		key:   string,
		value: ^json.Value,
	}

	INLINE_PATTERNS :: 64
	inline_entries: [dynamic; INLINE_PATTERNS]Pattern_Entry
	overflow_entries: [dynamic]Pattern_Entry
	use_overflow := false

	for i in 0 ..< len(table.members) {
		k := table.members[i].key
		is_star := _count_byte(k, '*') == 1
		is_slash_prefix := !is_star && strings.has_suffix(k, "/")
		if !is_star && !is_slash_prefix {
			continue
		}
		entry := Pattern_Entry{
			key   = k,
			value = &table.members[i].value,
		}
		if !use_overflow {
			if len(inline_entries) < INLINE_PATTERNS {
				append(&inline_entries, entry)
			} else {
				use_overflow = true
				overflow_entries = make([dynamic]Pattern_Entry, 0, INLINE_PATTERNS * 2, arena.allocator(r.arena))
				append(&overflow_entries, ..inline_entries[:])
				append(&overflow_entries, entry)
			}
		} else {
			append(&overflow_entries, entry)
		}
	}

	entries := overflow_entries[:] if use_overflow else inline_entries[:]
	if len(entries) == 0 {
		return {}, .Not_Found
	}

	slice.sort_by(entries, proc(a, b: Pattern_Entry) -> bool {
		return _compare_pattern_keys(a.key, b.key) < 0
	})

	for entry in entries {
		k := entry.key
		star_idx := strings.index_byte(k, '*')
		if star_idx >= 0 {
			prefix := k[:star_idx]
			suffix := k[star_idx + 1:]
			if len(spec) >= len(prefix) + len(suffix) &&
			   strings.has_prefix(spec, prefix) &&
			   strings.has_suffix(spec, suffix) {
				matched := spec[len(prefix):len(spec) - len(suffix)]
				return _resolve_export_or_import_target(
					r,
					pkg,
					entry.value,
					spec,
					matched,
					true,
					is_imports,
					ext_mask,
					is_esm,
					depth,
				)
			}
		} else if strings.has_suffix(k, "/") && strings.has_prefix(spec, k) {
			matched := spec[len(k):]
			return _resolve_export_or_import_target(
				r,
				pkg,
				entry.value,
				spec,
				matched,
				false,
				is_imports,
				ext_mask,
				is_esm,
				depth,
			)
		}
	}

	return {}, .Not_Found
}

// Recursively resolve a JSON target (string, condition object, fallback array, or null).
@(private = "file", require_results)
_resolve_export_or_import_target :: proc(
	r: ^Resolver,
	pkg: ^Package_Json_Info,
	target: ^json.Value,
	spec: string,
	matched_subpath: string,
	is_pattern: bool,
	is_imports: bool,
	ext_mask: _Ext_Mask,
	is_esm: bool,
	depth: int,
) -> (
	res: Resolved_Module,
	status: Export_Match_Status,
) {
	if target == nil || depth > MAX_RESOLVE_DEPTH {
		return {}, .Not_Found
	}

	#partial switch target.kind {
	case .Null:
		return {}, .Blocked_Null

	case .String:
		target_str, ok := json.value_string(target)
		if !ok || len(target_str) == 0 {
			return {}, .Not_Found
		}
		if !is_pattern && len(matched_subpath) > 0 && !strings.has_suffix(target_str, "/") {
			return {}, .Not_Found
		}

		// Substitute `*` or append trailing-slash subpath into a stack buffer (arena fallback).
		subst_buf: [1024]u8 = ---
		substituted: string
		if is_pattern {
			substituted = _replace_all_star_buf(r.arena, subst_buf[:], target_str, matched_subpath)
		} else if len(matched_subpath) > 0 {
			substituted = _concat2_buf(r.arena, subst_buf[:], target_str, matched_subpath)
		} else {
			substituted = target_str
		}

		if !strings.has_prefix(substituted, "./") {
			// In `imports`, non-relative targets redirect to bare package resolution from `pkg.dir`.
			if is_imports &&
			   !strings.has_prefix(substituted, "../") &&
			   !strings.has_prefix(substituted, "/") &&
			   !strings.has_prefix(substituted, "..\\") &&
			   !strings.has_prefix(substituted, "\\") {
				import_kind := Import_Kind.ESM_Import if is_esm else Import_Kind.CJS_Require
				sub_res := _resolve_uncached(r, pkg.dir, substituted, import_kind, ext_mask, depth + 1)
				if resolved_is_found(sub_res) {
					return sub_res, .Resolved
				}
			}
			return {}, .Not_Found
		}

		if _has_forbidden_export_segment(substituted[2:]) || _has_forbidden_export_segment(matched_subpath) {
			return {}, .Not_Found
		}

		cand_buf: [1024]u8 = ---
		candidate := _join_path_buf(r.arena, cand_buf[:], pkg.dir, substituted)
		if !_is_path_within_dir(candidate, pkg.dir) {
			return {}, .Not_Found
		}

		resolved_using_ts := false
		if path, kind, found := _load_file_from_package_json_field(
			r,
			candidate,
			ext_mask,
			strings.has_suffix(target_str, "*"),
			&resolved_using_ts,
		); found {
			out := Resolved_Module{
				resolved_path               = path,
				package_name                = pkg.name,
				kind                        = kind,
				is_external_library         = _is_in_node_modules(path),
				resolved_using_ts_extension = resolved_using_ts,
			}
			return out, .Resolved
		}
		return {}, .Not_Found

	case .Object:
		obj, ok := json.value_object(target)
		if !ok || obj == nil {
			return {}, .Not_Found
		}
		for i in 0 ..< len(obj.members) {
			cond := obj.members[i].key
			if !_condition_matches(r, cond, is_esm, .Declaration in ext_mask) {
				continue
			}
			sub_res, sub_status := _resolve_export_or_import_target(
				r,
				pkg,
				&obj.members[i].value,
				spec,
				matched_subpath,
				is_pattern,
				is_imports,
				ext_mask,
				is_esm,
				depth + 1,
			)
			if sub_status != .Not_Found {
				return sub_res, sub_status
			}
		}
		return {}, .Not_Found

	case .Array:
		elems, ok := json.value_array(target)
		if !ok || len(elems) == 0 {
			return {}, .Not_Found
		}
		for i in 0 ..< len(elems) {
			sub_res, sub_status := _resolve_export_or_import_target(
				r,
				pkg,
				&elems[i],
				spec,
				matched_subpath,
				is_pattern,
				is_imports,
				ext_mask,
				is_esm,
				depth + 1,
			)
			if sub_status != .Not_Found {
				return sub_res, sub_status
			}
		}
		return {}, .Not_Found
	}

	return {}, .Not_Found
}

// Check whether a package.json condition key matches the active resolution mode, import kind,
// and customConditions.
@(private = "file", require_results)
_condition_matches :: proc "contextless" (
	r: ^Resolver,
	cond: string,
	is_esm: bool,
	include_types: bool,
) -> bool {
	if cond == "default" {
		return true
	}
	if include_types && cond == "types" {
		return true
	}
	if is_esm {
		if cond == "import" {
			return true
		}
	} else {
		if cond == "require" {
			return true
		}
	}
	if r.opts.mode == .Node16 || r.opts.mode == .NodeNext {
		if cond == "node" {
			return true
		}
	}
	for custom in r.opts.custom_conditions {
		if cond == custom {
			return true
		}
	}
	if include_types && _str_has_prefix(cond, "types@") {
		return _types_version_range_matches(cond[len("types@"):])
	}
	return false
}

// Select the first matching `typesVersions` mapping object from `pkg.types_versions`, if any.
@(private, require_results)
_select_types_versions_map :: proc "contextless" (pkg: ^Package_Json_Info) -> ^json.Object {
	if pkg == nil || pkg.types_versions == nil {
		return nil
	}
	tv_obj, ok := json.value_object(pkg.types_versions)
	if !ok || tv_obj == nil {
		return nil
	}
	for i in 0 ..< len(tv_obj.members) {
		key := tv_obj.members[i].key
		if _types_version_range_matches(key) {
			if mapping, m_ok := json.value_object(&tv_obj.members[i].value); m_ok {
				return mapping
			}
		}
	}
	return nil
}

// Lightweight semver range check for `typesVersions` and `types@<range>` against modern TS 5.9.0.
// Supports `*`, `>=X.Y`, `>X.Y`, `<=X.Y`, `<X.Y`, and bare `X.Y` (space-separated AND comparators).
@(private = "file", require_results)
_types_version_range_matches :: proc "contextless" (range_str: string) -> bool {
	TS_MAJOR :: 5
	TS_MINOR :: 9
	TS_PATCH :: 0

	s := _str_trim_ascii_space(range_str)
	if len(s) == 0 {
		return false
	}
	if s == "*" {
		return true
	}

	// Split space-separated comparators (all must match).
	pos := 0
	matched_any := false
	for pos < len(s) {
		for pos < len(s) && (s[pos] == ' ' || s[pos] == '\t') {
			pos += 1
		}
		if pos >= len(s) {
			break
		}
		start := pos
		for pos < len(s) && s[pos] != ' ' && s[pos] != '\t' {
			pos += 1
		}
		tok := s[start:pos]
		if tok == "*" {
			matched_any = true
			continue
		}

		op_len := 0
		if _str_has_prefix(tok, ">=") || _str_has_prefix(tok, "<=") {
			op_len = 2
		} else if tok[0] == '>' || tok[0] == '<' || tok[0] == '=' {
			op_len = 1
		}
		op := tok[:op_len]
		ver_str := tok[op_len:]
		maj, min_v, pat, ok := _parse_simple_semver(ver_str)
		if !ok {
			return false
		}
		cmp := _cmp_semver(TS_MAJOR, TS_MINOR, TS_PATCH, maj, min_v, pat)
		matched_any = true

		switch op {
		case ">=":
			if cmp < 0 {
				return false
			}
		case ">":
			if cmp <= 0 {
				return false
			}
		case "<=":
			if cmp > 0 {
				return false
			}
		case "<":
			if cmp >= 0 {
				return false
			}
		case "=", "":
			if cmp != 0 {
				return false
			}
		}
	}
	return matched_any
}

@(private = "file", require_results)
_parse_simple_semver :: proc "contextless" (s: string) -> (maj, min_v, pat: int, ok: bool) {
	if len(s) == 0 {
		return 0, 0, 0, false
	}
	parts: [3]int
	part_idx := 0
	pos := 0
	for pos < len(s) && part_idx < 3 {
		start := pos
		val := 0
		for pos < len(s) && s[pos] >= '0' && s[pos] <= '9' {
			val = val * 10 + int(s[pos] - '0')
			pos += 1
		}
		if pos == start {
			return 0, 0, 0, false
		}
		parts[part_idx] = val
		part_idx += 1
		if pos < len(s) {
			if s[pos] == '.' {
				pos += 1
			} else if s[pos] == '-' || s[pos] == '+' {
				break
			} else {
				return 0, 0, 0, false
			}
		}
	}
	return parts[0], parts[1], parts[2], part_idx > 0
}

@(private = "file", require_results)
_cmp_semver :: proc "contextless" (a1, a2, a3, b1, b2, b3: int) -> int {
	if a1 != b1 {
		return -1 if a1 < b1 else 1
	}
	if a2 != b2 {
		return -1 if a2 < b2 else 1
	}
	if a3 != b3 {
		return -1 if a3 < b3 else 1
	}
	return 0
}

// Node.js / TypeScript ComparePatternKeys: longest prefix before `*` first; ties broken by longest total key.
@(private = "file", require_results)
_compare_pattern_keys :: proc "contextless" (a, b: string) -> int {
	a_star := strings.index_byte(a, '*')
	b_star := strings.index_byte(b, '*')
	base_a := a_star + 1 if a_star >= 0 else len(a)
	base_b := b_star + 1 if b_star >= 0 else len(b)

	if base_a > base_b {
		return -1
	}
	if base_b > base_a {
		return 1
	}
	if a_star < 0 {
		return 1
	}
	if b_star < 0 {
		return -1
	}
	if len(a) > len(b) {
		return -1
	}
	if len(b) > len(a) {
		return 1
	}
	return 0
}

@(private = "file", require_results)
_count_byte :: proc "contextless" (s: string, ch: u8) -> int {
	n := 0
	for i in 0 ..< len(s) {
		if s[i] == ch {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_has_forbidden_export_segment :: proc "contextless" (rel: string) -> bool {
	if len(rel) == 0 {
		return false
	}
	pos := 0
	for pos <= len(rel) {
		end := pos
		for end < len(rel) && rel[end] != '/' && rel[end] != '\\' {
			end += 1
		}
		seg := rel[pos:end]
		if seg == ".." || seg == "." || seg == "node_modules" {
			return true
		}
		pos = end + 1
	}
	return false
}

// Verify that a normalized candidate path stays strictly within normalized package directory `dir`.
@(private = "file", require_results)
_is_path_within_dir :: proc "contextless" (candidate, dir: string) -> bool {
	if len(dir) == 0 || len(candidate) == 0 {
		return false
	}
	if dir == "/" {
		return len(candidate) > 1 && candidate[0] == '/'
	}
	d_end := len(dir)
	for d_end > 1 && dir[d_end - 1] == '/' {
		d_end -= 1
	}
	clean_dir := dir[:d_end]
	if len(candidate) <= len(clean_dir) {
		return false
	}
	if candidate[:len(clean_dir)] != clean_dir {
		return false
	}
	return candidate[len(clean_dir)] == '/'
}
