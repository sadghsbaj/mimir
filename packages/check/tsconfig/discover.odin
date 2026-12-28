#+vet explicit-allocators
package tsconfig

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"

// Cached per-file owning `tsconfig.json` discovery context bounded to a canonicalized
// `project_root`. Reuses an arena for all probed directories, expanded solution-style
// project references, and parsed `Tsconfig` structs so callers (`check`, `lint`, `mutate`,
// `fuzz`) avoid redundant disk probes and JSON parses across workspace files.
Tsconfig_Discovery_Cache :: struct {
	ts_arena:     arena.Arena,
	dir_probed:   map[string][]string,
	loaded_cfgs:  map[string]^Tsconfig,
	mimir_probed: map[string]bool,
	project_root: string,
	extra_exts:   []string,
	allocator:    mem.Allocator,
	initialized:  bool,
}

// Group of workspace files sharing the same owning `tsconfig.json` (or `tsconfig_path == ""`
// when no owning tsconfig exists within `project_root`).
// Ownership:
// - `tsconfig_path` is owned by the group (allocated with the caller's allocator when non-empty).
// - `files` dynamic array is owned by the group; individual string elements are borrowed from
//   the caller's input `files` slice.
// Release via `tsconfig_file_groups_destroy`.
Tsconfig_File_Group :: struct {
	tsconfig_path: string,
	files:         [dynamic]string,
}

// Initialize `cache` bounded to `project_root` (canonicalized to a clean absolute forward-slash
// path). Optional `extra_exts` (e.g. `{".svelte", ".astro"}`) are cloned into `cache.ts_arena`
// and accepted during `tsconfig_matches_file_with_extensions`.
// Returns `false` if `cache == nil`, `project_root` is empty, or initialization fails.
@(require_results)
tsconfig_discovery_cache_init :: proc(
	cache: ^Tsconfig_Discovery_Cache,
	project_root: string,
	alloc: mem.Allocator,
	extra_exts: []string = nil,
) -> bool {
	if cache == nil || len(project_root) == 0 {
		return false
	}
	if cache.initialized {
		tsconfig_discovery_cache_destroy(cache)
	}

	if arena.init(&cache.ts_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}) != nil {
		return false
	}

	norm_root, norm_owned, norm_ok := _canonicalize_path(project_root, alloc)
	if !norm_ok || len(norm_root) == 0 {
		if norm_owned {
			delete(norm_root, alloc)
		}
		arena.destroy(&cache.ts_arena)
		return false
	}
	defer if norm_owned {
		delete(norm_root, alloc)
	}

	root_in_arena, r_err := arena.alloc_string(&cache.ts_arena, norm_root)
	if r_err != nil {
		arena.destroy(&cache.ts_arena)
		return false
	}

	cloned_exts: []string
	if len(extra_exts) > 0 {
		ext_slice, e_err := arena.alloc_slice(&cache.ts_arena, string, len(extra_exts))
		if e_err != nil {
			arena.destroy(&cache.ts_arena)
			return false
		}
		for ext, i in extra_exts {
			ec, ec_err := arena.alloc_string(&cache.ts_arena, ext)
			if ec_err != nil {
				arena.destroy(&cache.ts_arena)
				return false
			}
			ext_slice[i] = ec
		}
		cloned_exts = ext_slice
	}

	dp, dp_err := make(map[string][]string, 16, alloc)
	if dp_err != .None {
		arena.destroy(&cache.ts_arena)
		return false
	}
	lc, lc_err := make(map[string]^Tsconfig, 8, alloc)
	if lc_err != .None {
		delete(dp)
		arena.destroy(&cache.ts_arena)
		return false
	}
	mp, mp_err := make(map[string]bool, 16, alloc)
	if mp_err != .None {
		delete(lc)
		delete(dp)
		arena.destroy(&cache.ts_arena)
		return false
	}

	cache.dir_probed = dp
	cache.loaded_cfgs = lc
	cache.mimir_probed = mp
	cache.project_root = root_in_arena
	cache.extra_exts = cloned_exts
	cache.allocator = alloc
	cache.initialized = true
	return true
}

// Release all memory owned by `cache` and zero `cache^`. Safe on nil or uninitialized cache.
tsconfig_discovery_cache_destroy :: proc(cache: ^Tsconfig_Discovery_Cache) {
	if cache == nil || !cache.initialized {
		return
	}
	delete(cache.mimir_probed)
	delete(cache.loaded_cfgs)
	delete(cache.dir_probed)
	arena.destroy(&cache.ts_arena)
	cache^ = {}
}

// Load (or retrieve cached) parsed `^Tsconfig` for `tsconfig_path` inside `cache.ts_arena`.
// Returned pointer is borrowed from `cache` and valid until `tsconfig_discovery_cache_destroy`.
@(require_results)
tsconfig_discovery_cache_get :: proc(
	cache: ^Tsconfig_Discovery_Cache,
	tsconfig_path: string,
) -> ^Tsconfig {
	if cache == nil || !cache.initialized || len(tsconfig_path) == 0 {
		return nil
	}
	if existing, ok := cache.loaded_cfgs[tsconfig_path]; ok {
		return existing
	}
	key, k_err := arena.alloc_string(&cache.ts_arena, tsconfig_path)
	if k_err != nil {
		return nil
	}
	ts_res := load_tsconfig(&cache.ts_arena, key)
	if len(ts_res.config.config_dir) == 0 {
		cache.loaded_cfgs[key] = nil
		return nil
	}
	cfg_ptr, c_err := arena.alloc_clone(&cache.ts_arena, ts_res.config)
	if c_err != nil || cfg_ptr == nil {
		cache.loaded_cfgs[key] = nil
		return nil
	}
	cache.loaded_cfgs[key] = cfg_ptr
	return cfg_ptr
}

// Discover the owning `tsconfig.json` (or referenced sub-tsconfig from a solution-style
// `tsconfig.json`) for `file_abs`.
//
// Invariants:
// - Strictly bounded by canonicalized `cache.project_root` with exact `/` boundary checks;
//   NEVER escapes above `project_root` or matches sibling prefixes.
// - Expands solution-style `tsconfig.json` (`"files": []` + `"references"`) via
//   `collect_project_tsconfigs`.
// - Pass 1: returns the nearest ancestor tsconfig whose `files`/`include`/`exclude` rules
//   match `file_abs` via `tsconfig_matches_file_with_extensions`.
// - Pass 2: if no exact match is found, falls back to the nearest non-excluding concrete
//   `tsconfig.json` in an ancestor directory.
// - Respects nested `mimir.toml` boundaries: stops ascending past any nested directory
//   (`dir != cache.project_root`) that contains its own standalone `mimir.toml`.
//
// Returned `tsconfig_path` is borrowed from `cache.ts_arena` (valid until cache destroy).
@(require_results)
find_owning_tsconfig :: proc(
	cache: ^Tsconfig_Discovery_Cache,
	file_abs: string,
) -> (
	tsconfig_path: string,
	found: bool,
) {
	if cache == nil || !cache.initialized || len(file_abs) == 0 {
		return "", false
	}

	norm_file, norm_owned, norm_ok := _canonicalize_path(file_abs, cache.allocator)
	if !norm_ok || len(norm_file) == 0 {
		if norm_owned {
			delete(norm_file, cache.allocator)
		}
		return "", false
	}
	defer if norm_owned {
		delete(norm_file, cache.allocator)
	}

	dir := _dir_of_path(norm_file)
	fallback_ts := ""
	for _path_within_root(dir, cache.project_root) {
		proj_cfgs := _probe_dir_tsconfigs(cache, dir)
		for proj_ts in proj_cfgs {
			ts_cfg := tsconfig_discovery_cache_get(cache, proj_ts)
			if ts_cfg == nil {
				continue
			}
			rel_to_cfg, under_cfg := _rel_to_base(ts_cfg.config_dir, norm_file)
			if !under_cfg && !ts_cfg.has_files && !ts_cfg.has_include {
				continue
			}
			match_target := rel_to_cfg if under_cfg else norm_file
			if tsconfig_matches_file_with_extensions(ts_cfg, match_target, cache.extra_exts) {
				return proj_ts, true
			}
		}

		if len(fallback_ts) == 0 && len(proj_cfgs) == 1 {
			cand := proj_cfgs[0]
			if _dir_of_path(cand) == dir && strings.has_suffix(cand, "/tsconfig.json") {
				if ts_cfg := tsconfig_discovery_cache_get(cache, cand); ts_cfg != nil {
					rel_to_cfg, under_cfg := _rel_to_base(ts_cfg.config_dir, norm_file)
					check_target := rel_to_cfg if under_cfg else norm_file
					if !_is_file_excluded_by_tsconfig(ts_cfg, check_target) {
						fallback_ts = cand
					}
				}
			}
		}

		// Do not cross out of a nested standalone `mimir.toml` subproject when ascending.
		if dir != cache.project_root && _dir_has_mimir_toml(cache, dir) {
			break
		}

		parent := _dir_of_path(dir)
		if len(parent) == 0 || parent == dir {
			break
		}
		dir = parent
	}

	if len(fallback_ts) > 0 {
		return fallback_ts, true
	}
	return "", false
}

// Partition `files` into deterministic groups by their owning `tsconfig.json` using an
// already-initialized `cache`. Each non-empty `group.tsconfig_path` is cloned with `alloc`
// so returned groups have self-contained ownership independent of `cache`.
// Release returned groups via `tsconfig_file_groups_destroy(groups, alloc)`.
@(require_results)
partition_files_by_tsconfig_cached :: proc(
	cache: ^Tsconfig_Discovery_Cache,
	files: []string,
	alloc: mem.Allocator,
) -> (
	groups: []Tsconfig_File_Group,
	ok: bool,
) {
	if cache == nil || !cache.initialized {
		return nil, false
	}
	if len(files) == 0 {
		return nil, true
	}

	out, o_err := make([dynamic]Tsconfig_File_Group, 0, 4, alloc)
	if o_err != .None {
		return nil, false
	}
	ts_to_idx, m_err := make(map[string]int, 8, alloc)
	if m_err != .None {
		delete(out)
		return nil, false
	}
	defer delete(ts_to_idx)

	for f in files {
		owner, _ := find_owning_tsconfig(cache, f)
		gidx, found := ts_to_idx[owner]
		if !found {
			g_files, gf_err := make([dynamic]string, 0, 8, alloc)
			if gf_err != .None {
				_destroy_groups_dynamic(&out, alloc)
				return nil, false
			}
			owned_ts := ""
			if len(owner) > 0 {
				cloned_ts, c_err := strings.clone(owner, alloc)
				if c_err != .None {
					delete(g_files)
					_destroy_groups_dynamic(&out, alloc)
					return nil, false
				}
				owned_ts = cloned_ts
			}
			gidx = len(out)
			if _, a_err := append(&out, Tsconfig_File_Group{
				tsconfig_path = owned_ts,
				files         = g_files,
			}); a_err != .None {
				if len(owned_ts) > 0 {
					delete(owned_ts, alloc)
				}
				delete(g_files)
				_destroy_groups_dynamic(&out, alloc)
				return nil, false
			}
			ts_to_idx[owned_ts] = gidx
		}
		if _, f_err := append(&out[gidx].files, f); f_err != .None {
			_destroy_groups_dynamic(&out, alloc)
			return nil, false
		}
	}

	return out[:], true
}

// Partition `files` into deterministic groups by their owning `tsconfig.json` bounded by
// `project_root`. Release returned groups via `tsconfig_file_groups_destroy(groups, alloc)`.
@(require_results)
partition_files_by_tsconfig :: proc(
	project_root: string,
	files: []string,
	alloc: mem.Allocator,
	extra_exts: []string = nil,
) -> (
	groups: []Tsconfig_File_Group,
	ok: bool,
) {
	if len(files) == 0 {
		return nil, true
	}
	cache: Tsconfig_Discovery_Cache
	if !tsconfig_discovery_cache_init(&cache, project_root, alloc, extra_exts) {
		return nil, false
	}
	defer tsconfig_discovery_cache_destroy(&cache)

	return partition_files_by_tsconfig_cached(&cache, files, alloc)
}

// Free all memory owned by `groups` (each owned `tsconfig_path`, each `files` dynamic array,
// and the `groups` slice itself). Safe on nil/empty slices.
tsconfig_file_groups_destroy :: proc(groups: []Tsconfig_File_Group, alloc: mem.Allocator) {
	if len(groups) == 0 {
		if groups != nil {
			delete(groups, alloc)
		}
		return
	}
	for &g in groups {
		if len(g.tsconfig_path) > 0 {
			delete(g.tsconfig_path, alloc)
		}
		delete(g.files)
	}
	delete(groups, alloc)
}

// Probe `files` for any owning sub-package `tsconfig.json` strictly below `project_root`
// (excluding `<project_root>/tsconfig.json` itself). Returns the first discovered tsconfig
// formatted relative to `project_root` with forward slashes (allocated with `alloc`; caller
// must `delete`), or `("", false)` if none exists.
@(require_results)
find_any_subpackage_tsconfig :: proc(
	project_root: string,
	files: []string,
	alloc: mem.Allocator,
	extra_exts: []string = nil,
) -> (
	sample_tsconfig: string,
	found: bool,
) {
	if len(project_root) == 0 || len(files) == 0 {
		return "", false
	}
	cache: Tsconfig_Discovery_Cache
	if !tsconfig_discovery_cache_init(&cache, project_root, alloc, extra_exts) {
		return "", false
	}
	defer tsconfig_discovery_cache_destroy(&cache)

	for f in files {
		ts_path, ok := find_owning_tsconfig(&cache, f)
		if !ok || len(ts_path) == 0 {
			continue
		}
		if _dir_of_path(ts_path) == cache.project_root {
			continue
		}
		rel, under := _rel_to_base(cache.project_root, ts_path)
		disp := rel if under else ts_path
		cloned, c_err := strings.clone(disp, alloc)
		if c_err != .None {
			return "", false
		}
		return cloned, true
	}
	return "", false
}

// --- Internal Helpers ---

@(private = "file")
_destroy_groups_dynamic :: proc(groups: ^[dynamic]Tsconfig_File_Group, alloc: mem.Allocator) {
	if groups == nil {
		return
	}
	for &g in groups {
		if len(g.tsconfig_path) > 0 {
			delete(g.tsconfig_path, alloc)
		}
		delete(g.files)
	}
	delete(groups^)
}

@(private = "file", require_results)
_probe_dir_tsconfigs :: proc(cache: ^Tsconfig_Discovery_Cache, dir: string) -> []string {
	if existing, ok := cache.dir_probed[dir]; ok {
		return existing
	}
	dir_key, dk_err := arena.alloc_string(&cache.ts_arena, dir)
	if dk_err != nil {
		return nil
	}
	cand_ts: string
	if dir == "/" {
		cand_ts = "/tsconfig.json"
	} else {
		c, c_err := arena.alloc_concat(&cache.ts_arena, dir_key, "/tsconfig.json")
		if c_err != nil {
			cache.dir_probed[dir_key] = nil
			return nil
		}
		cand_ts = c
	}
	if !os.is_file(cand_ts) {
		cache.dir_probed[dir_key] = nil
		return nil
	}
	proj_cfgs, _ := collect_project_tsconfigs(&cache.ts_arena, cand_ts, nil, {}, cache.allocator)
	cache.dir_probed[dir_key] = proj_cfgs
	return proj_cfgs
}

@(private = "file", require_results)
_dir_has_mimir_toml :: proc(cache: ^Tsconfig_Discovery_Cache, dir: string) -> bool {
	if existing, ok := cache.mimir_probed[dir]; ok {
		return existing
	}
	dir_key, dk_err := arena.alloc_string(&cache.ts_arena, dir)
	if dk_err != nil {
		return false
	}
	cand: string
	cand_owned := false
	if dir == "/" {
		cand = "/mimir.toml"
	} else {
		c, c_err := strings.concatenate({dir_key, "/mimir.toml"}, cache.allocator)
		if c_err != .None {
			return false
		}
		cand = c
		cand_owned = true
	}
	defer if cand_owned {
		delete(cand, cache.allocator)
	}

	has_cfg := os.is_file(cand)
	cache.mimir_probed[dir_key] = has_cfg
	return has_cfg
}

@(private = "file", require_results)
_is_file_excluded_by_tsconfig :: proc "contextless" (ts_cfg: ^Tsconfig, rel_to_cfg: string) -> bool {
	if ts_cfg == nil || len(rel_to_cfg) == 0 {
		return false
	}
	if ts_cfg.has_exclude {
		for ex in ts_cfg.exclude {
			if glob_match_with_base(ts_cfg.config_dir, ex, rel_to_cfg) {
				return true
			}
		}
		return false
	}
	return is_default_excluded(rel_to_cfg)
}

@(private = "file", require_results)
_path_within_root :: proc "contextless" (dir: string, root: string) -> bool {
	if len(dir) == 0 || len(root) == 0 {
		return false
	}
	if root == "/" {
		return dir[0] == '/'
	}
	if dir == root {
		return true
	}
	return len(dir) > len(root) && dir[:len(root)] == root && dir[len(root)] == '/'
}

@(private = "file", require_results)
_dir_of_path :: proc "contextless" (path: string) -> string {
	if len(path) == 0 || path == "/" {
		return path
	}
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			if i == 0 {
				return "/"
			}
			return path[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_rel_to_base :: proc "contextless" (base: string, path: string) -> (rel: string, under: bool) {
	if len(base) == 0 || len(path) == 0 {
		return path, false
	}
	if base == "/" {
		if path[0] == '/' && len(path) > 1 {
			return path[1:], true
		}
		return path, false
	}
	if len(path) > len(base) + 1 && path[:len(base)] == base && path[len(base)] == '/' {
		return path[len(base) + 1:], true
	}
	return path, false
}

@(private = "file", require_results)
_is_abs_raw_path :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] == '/' || s[0] == '\\' {
		return true
	}
	if len(s) >= 3 && ((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) && s[1] == ':' && (s[2] == '/' || s[2] == '\\') {
		return true
	}
	return false
}

@(private = "file", require_results)
_is_clean_abs_posix_path :: proc "contextless" (p: string) -> bool {
	if len(p) == 0 || p[0] != '/' {
		return false
	}
	if len(p) > 1 && p[len(p) - 1] == '/' {
		return false
	}
	for i := 0; i < len(p); i += 1 {
		c := p[i]
		if c == '\\' {
			return false
		}
		if c == '/' {
			if i + 1 < len(p) && p[i + 1] == '/' {
				return false
			}
			if i + 1 < len(p) && p[i + 1] == '.' {
				if i + 2 == len(p) || p[i + 2] == '/' {
					return false
				}
				if p[i + 2] == '.' && (i + 3 == len(p) || p[i + 3] == '/') {
					return false
				}
			}
		}
	}
	return true
}

// Canonicalize `raw` into a clean absolute forward-slash path with `.` and `..` collapsed
// and no trailing slash (except `"/"`). Zero-alloc fast path for already-clean POSIX paths.
@(private = "file", require_results)
_canonicalize_path :: proc(
	raw: string,
	alloc: mem.Allocator,
) -> (
	norm: string,
	owned: bool,
	ok: bool,
) {
	if len(raw) == 0 {
		return "", false, false
	}
	if _is_clean_abs_posix_path(raw) {
		return raw, false, true
	}

	src := raw
	abs_owned := false
	if !_is_abs_raw_path(raw) {
		abs_p, abs_err := os.get_absolute_path(raw, alloc)
		if abs_err != nil {
			return "", false, false
		}
		src = abs_p
		abs_owned = true
	}
	defer if abs_owned {
		delete(src, alloc)
	}

	cleaned, c_ok := _normalize_lexical_alloc(src, alloc)
	if !c_ok {
		return "", false, false
	}
	return cleaned, true, true
}

@(private = "file", require_results)
_normalize_lexical_alloc :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", false
	}

	abs := raw[0] == '/' || raw[0] == '\\'
	drive_prefix := ""
	start_idx := 0
	if !abs && len(raw) >= 3 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' && (raw[2] == '/' || raw[2] == '\\') {
		drive_prefix = raw[:2]
		abs = true
		start_idx = 3
	}

	segs, segs_err := make([dynamic]string, 0, 16, alloc)
	if segs_err != .None {
		return "", false
	}
	defer delete(segs)

	n := len(raw)
	i := start_idx
	for i < n {
		for i < n && (raw[i] == '/' || raw[i] == '\\') {
			i += 1
		}
		if i >= n {
			break
		}
		s := i
		for i < n && raw[i] != '/' && raw[i] != '\\' {
			i += 1
		}
		seg := raw[s:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			if len(segs) > 0 && segs[len(segs) - 1] != ".." {
				_, _ = pop_safe(&segs)
			} else if !abs {
				if _, a_err := append(&segs, ".."); a_err != .None {
					return "", false
				}
			}
			continue
		}
		if _, a_err := append(&segs, seg); a_err != .None {
			return "", false
		}
	}

	if len(segs) == 0 {
		if len(drive_prefix) > 0 {
			res, r_err := strings.concatenate({drive_prefix, "/"}, alloc)
			return res, r_err == .None
		}
		if abs {
			res, r_err := strings.clone("/", alloc)
			return res, r_err == .None
		}
		res, r_err := strings.clone(".", alloc)
		return res, r_err == .None
	}

	total := len(drive_prefix) + (1 if abs else 0)
	for seg, idx in segs {
		if idx > 0 {
			total += 1
		}
		total += len(seg)
	}

	buf, m_err := make([]u8, total, alloc)
	if m_err != .None {
		return "", false
	}
	pos := 0
	if len(drive_prefix) > 0 {
		copy(buf[pos:], drive_prefix)
		pos += len(drive_prefix)
	}
	if abs {
		buf[pos] = '/'
		pos += 1
	}
	for seg, idx in segs {
		if idx > 0 {
			buf[pos] = '/'
			pos += 1
		}
		copy(buf[pos:], seg)
		pos += len(seg)
	}
	return string(buf), true
}
