#+vet explicit-allocators
package libs

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import tsconfig "mimir_check:tsconfig"

// High-bit Source_Id namespace for standard library files so they never collide with user Source_Ids.
LIB_SOURCE_ID_BASE :: u32(0x8000_0000)

// Virtual filesystem reader callback shared with `mimir_check:tsconfig`.
Lib_Reader :: tsconfig.File_Reader

// Configuration for a Lib_Cache instance.
// When `lib_dir` is empty, `reader` is nil, and `use_embedded_libs` is false,
// `cache_load_for_options` uses the fast built-in prelude.
Lib_Cache_Options :: struct {
	lib_dir:           string,
	reader:            Lib_Reader,
	user_data:         rawptr,
	use_embedded_libs: bool, // Load official embedded Microsoft `lib.*.d.ts` bundle when lib_dir == "" and reader == nil, or as per-file fallback when a lib file is missing in `lib_dir`.
	lazy_dts_bodies:   bool, // Skip interface/type-literal bodies during initial lib parse; materialized on-demand by Checker.
	reserve_size:      uint, // Initial growing arena reserve size (defaults to 16 MiB).
}

// Single parsed standard library `.d.ts` unit owned by a Lib_Cache.
Lib_Unit :: struct {
	canonical_name:        string,
	sf:                    source.Source_File,
	program:               ^ast.Program,
	referenced_libs:       []string,
	has_errors:            bool,
	_pending_embedded_idx: i32, // >= 0 when awaiting parallel worker decompression from embedded bundle
	_pending_raw_len:      u32, // uncompressed byte size for largest-first worker scheduling
}

// Deterministic, deduplicated, topologically ordered set of parsed standard library units
// (base dependencies appear before dependents, e.g. es5 before es2015 before es2022).
// Unit pointers are borrowed from the owning Lib_Cache.
Lib_Set :: struct {
	units:      []^Lib_Unit,
	has_errors: bool,
}

@(private = "file")
_Lib_Worker_Arena :: arena.Arena

@(private = "file")
MAX_LIB_PARSE_WORKERS :: 4

// Reusable parsed-AST cache for TypeScript standard library files (`lib.*.d.ts` and built-in prelude).
// Owns a growing VM arena holding all lib source buffers, AST nodes, and metadata so multiple
// typecheck runs share parsed stdlib ASTs with zero re-parsing.
Lib_Cache :: struct {
	arena:             arena.Arena,
	worker_arenas:     [dynamic]_Lib_Worker_Arena,
	allocator:         mem.Allocator,
	units:             map[string]^Lib_Unit,
	lib_dir:           string,
	reader:            Lib_Reader,
	user_data:         rawptr,
	use_embedded:      bool, // true when embedded bundle is the primary lib source (no disk lib_dir / reader)
	embedded_fallback: bool, // true when missing files in disk lib_dir fall back per-file to embedded bundle
	lazy_dts_bodies:   bool, // true when interface/type-literal bodies are lazily skipped during initial parse
	next_source_id:    u32,
	initialized:       bool,
}

// Return true iff `dir` is an existing directory containing `lib.es5.d.ts` (or TS source-tree `es5.d.ts`).
@(require_results)
dir_has_ts_libs :: proc(dir: string, allocator: mem.Allocator = context.allocator) -> bool {
	if len(dir) == 0 || !os.is_directory(dir) {
		return false
	}
	clean_dir := strip_trailing_seps(dir)
	if p, err := os.join_path({clean_dir, "lib.es5.d.ts"}, allocator); err == .None {
		found := os.is_file(p)
		delete(p, allocator)
		if found {
			return true
		}
	}
	if p, err := os.join_path({clean_dir, "es5.d.ts"}, allocator); err == .None {
		found := os.is_file(p)
		delete(p, allocator)
		if found {
			return true
		}
	}
	return false
}

// Auto-detect a valid TypeScript `lib` directory under `<project_root>/node_modules`.
// Validates that `lib.es5.d.ts` actually exists (TypeScript 7.x keeps only `tsc.js`/`getExePath.js`
// in `node_modules/typescript/lib/` and moves `lib.*.d.ts` into `@typescript/typescript-<os>-<arch>/lib/`).
// Returns `(owned_path, true)` on hit (caller must `delete` with `allocator`), or `("", false)` to fall back to embedded libs.
@(require_results)
detect_node_modules_lib_dir :: proc(
	project_root: string,
	allocator: mem.Allocator = context.allocator,
) -> (
	dir: string,
	ok: bool,
) {
	if len(project_root) == 0 {
		return "", false
	}
	// 1. Classic TypeScript 4.x / 5.x / 6.x layout: `node_modules/typescript/lib/lib.es5.d.ts`.
	if nm_lib, err := os.join_path({project_root, "node_modules", "typescript", "lib"}, allocator); err == .None {
		if dir_has_ts_libs(nm_lib, allocator) {
			return nm_lib, true
		}
		delete(nm_lib, allocator)
	}
	// 2. TypeScript 7.x hoisted platform package layout: `node_modules/@typescript/typescript-<os>-<arch>/lib/lib.es5.d.ts`.
	PLATFORM_PKGS := [?]string{
		"typescript-linux-x64",
		"typescript-linux-arm64",
		"typescript-darwin-arm64",
		"typescript-darwin-x64",
		"typescript-win32-x64",
	}
	for pkg in PLATFORM_PKGS {
		if plat_lib, err := os.join_path({project_root, "node_modules", "@typescript", pkg, "lib"}, allocator); err == .None {
			if dir_has_ts_libs(plat_lib, allocator) {
				return plat_lib, true
			}
			delete(plat_lib, allocator)
		}
	}
	return "", false
}

// Detect TypeScript 7.x `node_modules/typescript/lib/` shim directories that contain `getExePath.js`
// or `tsc.js` without any `lib.*.d.ts` files.
@(private = "file", require_results)
_is_ts7_shim_lib_dir :: proc(dir: string, allocator: mem.Allocator) -> bool {
	if len(dir) == 0 || !os.is_directory(dir) || dir_has_ts_libs(dir, allocator) {
		return false
	}
	clean_dir := strip_trailing_seps(dir)
	if p, err := os.join_path({clean_dir, "getExePath.js"}, allocator); err == .None {
		found := os.is_file(p)
		delete(p, allocator)
		if found {
			return true
		}
	}
	if p, err := os.join_path({clean_dir, "tsc.js"}, allocator); err == .None {
		found := os.is_file(p)
		delete(p, allocator)
		if found {
			return true
		}
	}
	return false
}

// Initialize `c` with an owned growing VM arena and map allocator.
@(require_results)
cache_init :: proc(
	c: ^Lib_Cache,
	opts: Lib_Cache_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> virtual.Allocator_Error {
	if c == nil {
		return .Invalid_Argument
	}
	if c.initialized {
		cache_destroy(c)
	}

	effective_lib_dir := opts.lib_dir
	is_ts7_shim := opts.reader == nil && len(effective_lib_dir) > 0 && _is_ts7_shim_lib_dir(effective_lib_dir, allocator)
	if is_ts7_shim {
		effective_lib_dir = ""
	}
	use_embedded := (opts.use_embedded_libs || is_ts7_shim) && len(effective_lib_dir) == 0 && opts.reader == nil
	embedded_fallback := (opts.use_embedded_libs || is_ts7_shim) && opts.reader == nil
	reserve := opts.reserve_size if opts.reserve_size > 0 else 16 * mem.Megabyte
	arena_opts := arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = reserve,
	}
	if len(effective_lib_dir) > 0 || use_embedded {
		if opts.lazy_dts_bodies {
			arena_opts.commit_size = 64 * mem.Kilobyte
		} else {
			arena_opts.commit_size = 256 * mem.Kilobyte
			arena_opts.advise_huge_pages = true
		}
	}
	arena_err := arena.init(&c.arena, arena_opts)
	if arena_err != nil {
		return arena_err
	}

	units_map, map_err := make(map[string]^Lib_Unit, 32, allocator)
	if map_err != .None {
		arena.destroy(&c.arena)
		return .Out_Of_Memory
	}

	cloned_dir := ""
	if len(effective_lib_dir) > 0 {
		dir_copy, dir_err := arena.alloc_string(&c.arena, strip_trailing_seps(effective_lib_dir))
		if dir_err != nil {
			delete(units_map)
			arena.destroy(&c.arena)
			return dir_err
		}
		cloned_dir = dir_copy
	}

	c.allocator = allocator
	c.units = units_map
	c.lib_dir = cloned_dir
	c.use_embedded = use_embedded
	c.embedded_fallback = embedded_fallback
	c.lazy_dts_bodies = opts.lazy_dts_bodies
	c.reader = embedded_lib_reader if use_embedded else opts.reader
	c.user_data = nil if use_embedded else opts.user_data
	c.next_source_id = LIB_SOURCE_ID_BASE
	c.initialized = true
	return nil
}

// Release all virtual memory and map bookkeeping owned by `c` and zero `c^`.
cache_destroy :: proc(c: ^Lib_Cache) {
	if c == nil || !c.initialized {
		return
	}
	for &wa in c.worker_arenas {
		arena.destroy(&wa)
	}
	delete(c.worker_arenas)
	delete(c.units)
	arena.destroy(&c.arena)
	c^ = {}
}

// Return the number of distinct parsed library units currently cached in `c`.
@(require_results)
cache_count :: #force_inline proc "contextless" (c: ^Lib_Cache) -> int {
	if c == nil || !c.initialized {
		return 0
	}
	return len(c.units)
}

// Release the unit-pointer slice owned by `set` (cached Lib_Units stay owned by Lib_Cache).
lib_set_destroy :: proc(set: ^Lib_Set, alloc: mem.Allocator) {
	if set == nil {
		return
	}
	if set.units != nil && alloc.procedure != nil {
		delete(set.units, alloc)
	}
	set^ = {}
}

// Load and parse Mimir's built-in Core ES + DOM prelude into `c` (cached after first call).
@(require_results)
cache_load_prelude :: proc(
	c: ^Lib_Cache,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Lib_Unit,
	bool,
) {
	if c == nil || !c.initialized {
		return nil, false
	}
	if existing, ok := c.units[BUILTIN_CORE_PRELUDE_NAME]; ok {
		return existing, !existing.has_errors
	}

	unit, ok := parse_and_cache_unit(c, BUILTIN_CORE_PRELUDE_NAME, BUILTIN_CORE_PRELUDE_PATH, BUILTIN_CORE_PRELUDE_DTS, bag)
	return unit, ok
}

// Load and parse a single library by name (e.g. "es2022", "dom", "lib.es5.d.ts") into `c`,
// returning the cached `^Lib_Unit` on repeat calls without re-parsing.
@(require_results)
cache_load_lib :: proc(
	c: ^Lib_Cache,
	name: string,
	bag: ^diag.Diag_Bag = nil,
) -> (
	^Lib_Unit,
	bool,
) {
	if c == nil || !c.initialized || len(name) == 0 {
		return nil, false
	}

	// Normalize canonical lib filename when recognized; allow safe custom names for VFS tests.
	canon, is_known := canonical_lib_filename(name)
	key := canon if is_known else name
	if !is_known && !_is_safe_lib_name(key) {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_NONE,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "libs.not_found",
				expected  = "lib.*.d.ts",
				found     = key,
				hint      = "invalid standard library name",
			})
		}
		return nil, false
	}

	if existing, hit := c.units[key]; hit {
		return existing, !existing.has_errors
	}

	// Attempt to read from configured lib_dir / reader (canonical filename first, then TS src/lib fallback),
	// falling back per-file to the embedded bundle when enabled.
	path, text, read_ok := read_lib_file(c, key)
	if !read_ok && c.embedded_fallback {
		if entry, emb_ok := embedded_lib_lookup(key); emb_ok {
			if dec_text, dec_ok := embedded_lib_decompress_entry(entry, arena.allocator(&c.arena)); dec_ok {
				path = join_dir_file(&c.arena, EMBEDDED_LIB_DIR_PREFIX, entry.name)
				text = dec_text
				read_ok = true
			}
		}
	}
	if !read_ok {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_NONE,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "libs.not_found",
				expected  = "lib.*.d.ts",
				found     = key,
				hint      = "cannot find standard library declaration file",
			})
		}
		return nil, false
	}

	key_owned := key
	if !is_known {
		cloned, _ := arena.alloc_string(&c.arena, key)
		key_owned = cloned
	}

	return parse_and_cache_unit(c, key_owned, path, text, bag)
}

// Load a list of root library names with full transitive `/// <reference lib="..." />` DAG expansion,
// returning a deduplicated, topologically ordered `Lib_Set` (base libs before dependents).
@(require_results)
cache_load_libs :: proc(
	c: ^Lib_Cache,
	names: []string,
	result_alloc: mem.Allocator,
	bag: ^diag.Diag_Bag = nil,
) -> Lib_Set {
	if c == nil || !c.initialized || len(names) == 0 {
		return Lib_Set{}
	}

	out, out_err := make([dynamic]^Lib_Unit, 0, len(names) * 2, result_alloc)
	if out_err != .None {
		return Lib_Set{has_errors = true}
	}

	visited, vis_err := make(map[string]u8, 64, c.allocator)
	if vis_err != .None {
		delete(out)
		return Lib_Set{has_errors = true}
	}
	defer delete(visited)

	pending, pend_err := make([dynamic]^Lib_Unit, 0, 64, c.allocator)
	if pend_err != .None {
		delete(out)
		return Lib_Set{has_errors = true}
	}
	defer delete(pending)

	has_errors := false
	for name in names {
		if !discover_lib_dag(c, name, &visited, &out, &pending, bag) {
			has_errors = true
		}
	}

	// Parse all newly discovered uncached `.d.ts` units (in parallel when >= 4 files).
	if len(pending) > 0 {
		if parse_pending_lib_units(c, pending[:], bag) {
			has_errors = true
		}
	}

	if len(out) == 0 {
		delete(out)
		return Lib_Set{has_errors = has_errors}
	}

	// Shrink/hand off exact slice allocated on result_alloc.
	slice_out, slice_err := make([]^Lib_Unit, len(out), result_alloc)
	if slice_err != .None {
		delete(out)
		return Lib_Set{has_errors = true}
	}
	copy(slice_out, out[:])
	delete(out)

	return Lib_Set{
		units      = slice_out,
		has_errors = has_errors,
	}
}

// Load the appropriate standard library set for `opts`:
// - If `opts.no_lib` is true: returns an empty `Lib_Set{}`.
// - If `c` has neither `lib_dir` nor a custom `reader`: loads the fast built-in Core ES + DOM prelude.
// - Otherwise: resolves `opts.lib` (when explicitly specified) or `target_default_lib(opts.target)`,
//   expanding all transitive `/// <reference lib="..." />` directives in topological order.
@(require_results)
cache_load_for_options :: proc(
	c: ^Lib_Cache,
	opts: ^tsconfig.Compiler_Options,
	result_alloc: mem.Allocator,
	bag: ^diag.Diag_Bag = nil,
) -> Lib_Set {
	if c == nil || !c.initialized {
		return Lib_Set{has_errors = true}
	}
	if opts != nil && opts.no_lib {
		return Lib_Set{}
	}

	// Fast built-in prelude mode when no external lib directory, embedded bundle, or custom VFS reader is configured.
	if len(c.lib_dir) == 0 && c.reader == nil && !c.use_embedded {
		unit, ok := cache_load_prelude(c, bag)
		if unit == nil {
			return Lib_Set{has_errors = true}
		}
		slice_out, err := make([]^Lib_Unit, 1, result_alloc)
		if err != .None {
			return Lib_Set{has_errors = true}
		}
		slice_out[0] = unit
		return Lib_Set{
			units      = slice_out,
			has_errors = !ok,
		}
	}

	// Explicit `compilerOptions.lib` overrides target default (including explicit `[]`).
	if opts != nil && tsconfig.has_explicit_lib(opts) {
		return cache_load_libs(c, opts.lib, result_alloc, bag)
	}

	target := opts.target if opts != nil else tsconfig.Target.ES2022
	default_root := [1]string{target_default_lib(target)}
	return cache_load_libs(c, default_root[:], result_alloc, bag)
}

// --- Internal DAG Traversal & Parsing Helpers ---

@(private = "file")
VISIT_IN_PROGRESS :: u8(1)
@(private = "file")
VISIT_DONE :: u8(2)

@(private = "file")
_Lib_Parse_Shared :: struct {
	units:           []^Lib_Unit,
	next_idx:        i32,
	lazy_dts_bodies: bool,
}

@(private = "file")
_Lib_Parse_Slot :: struct {
	shared: ^_Lib_Parse_Shared,
	arena:  ^arena.Arena,
	diags:  diag.Diag_Bag,
	has_err: bool,
}

@(private = "file", require_results)
_materialize_and_parse_unit :: proc(
	unit: ^Lib_Unit,
	target_arena: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	lazy_dts_bodies: bool,
) -> bool {
	if unit == nil {
		return false
	}
	if unit._pending_embedded_idx >= 0 {
		entry, entry_ok := embedded_lib_entry(int(unit._pending_embedded_idx))
		if !entry_ok {
			unit.has_errors = true
			unit._pending_embedded_idx = -1
			return true
		}
		text, dec_ok := embedded_lib_decompress_entry(entry, arena.allocator(target_arena))
		if !dec_ok {
			unit.has_errors = true
			unit._pending_embedded_idx = -1
			return true
		}
		sf, sf_err := source.from_string(unit.sf.id, unit.sf.path, text, source.descriptor_dts(.Script))
		if sf_err != nil {
			unit.has_errors = true
			unit._pending_embedded_idx = -1
			return true
		}
		unit.sf = sf
		unit._pending_embedded_idx = -1
	}

	parse_res := parser.parse(target_arena, &unit.sf, bag, parser.Parse_Options{
		skip_module_record = true,
		lazy_dts_bodies    = lazy_dts_bodies,
	})
	unit.program = parse_res.program
	unit.has_errors = parse_res.has_errors
	return parse_res.has_errors
}

@(private = "file")
_lib_parse_worker :: proc(raw: rawptr) {
	slot := (^_Lib_Parse_Slot)(raw)
	sh := slot.shared
	n := i32(len(sh.units))
	for {
		idx := sync.atomic_add(&sh.next_idx, 1)
		if idx >= n {
			break
		}
		unit := sh.units[idx]
		if _materialize_and_parse_unit(unit, slot.arena, &slot.diags, sh.lazy_dts_bodies) {
			slot.has_err = true
		}
	}
}

@(private = "file", require_results)
_enqueue_embedded_lib_unit :: proc(
	c: ^Lib_Cache,
	entry: Embedded_Lib_Entry,
	pending: ^[dynamic]^Lib_Unit,
) -> (
	^Lib_Unit,
	bool,
) {
	key_owned := entry.name
	sid := sp.Source_Id(c.next_source_id)
	c.next_source_id += 1

	vpath := join_dir_file(&c.arena, EMBEDDED_LIB_DIR_PREFIX, entry.name)
	refs := embedded_lib_dep_names(entry, &c.arena)
	u_ptr, alloc_err := arena.alloc_clone(&c.arena, Lib_Unit{
		canonical_name = key_owned,
		sf = source.Source_File{
			id   = sid,
			path = vpath,
			desc = source.descriptor_dts(.Script),
		},
		referenced_libs       = refs,
		_pending_embedded_idx = i32(entry.index),
		_pending_raw_len      = entry.raw_len,
	})
	if alloc_err != nil || u_ptr == nil {
		return nil, false
	}
	c.units[key_owned] = u_ptr
	_, _ = append(pending, u_ptr)
	return u_ptr, true
}

@(private = "file", require_results)
discover_lib_dag :: proc(
	c: ^Lib_Cache,
	name: string,
	visited: ^map[string]u8,
	out: ^[dynamic]^Lib_Unit,
	pending: ^[dynamic]^Lib_Unit,
	bag: ^diag.Diag_Bag,
) -> bool {
	canon, is_known := canonical_lib_filename(name)
	key := canon if is_known else name
	if !is_known && !_is_safe_lib_name(key) {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_NONE,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "libs.not_found",
				expected  = "lib.*.d.ts",
				found     = key,
				hint      = "invalid standard library name",
			})
		}
		return false
	}

	if state, seen := visited[key]; seen {
		// Cycle (VISIT_IN_PROGRESS) or already emitted (VISIT_DONE): skip cleanly without infinite recursion.
		_ = state
		return true
	}

	visited[key] = VISIT_IN_PROGRESS

	unit: ^Lib_Unit
	ok := true
	if existing, hit := c.units[key]; hit {
		unit = existing
		ok = !existing.has_errors
	} else if c.use_embedded {
		// Fast zero-decompression DAG discovery from embedded bundle header;
		// workers decompress & parse each needed file concurrently in `parse_pending_lib_units`.
		entry, entry_ok := embedded_lib_lookup(key)
		if !entry_ok {
			if bag != nil {
				diag.bag_push(bag, diag.Diagnostic{
					span      = sp.SPAN_EMPTY,
					source_id = sp.SOURCE_ID_NONE,
					code      = diag.DIAG_T_CANNOT_FIND_LIB,
					severity  = .Error,
					tag       = "libs.not_found",
					expected  = "lib.*.d.ts",
					found     = key,
					hint      = "cannot find standard library declaration file",
				})
			}
			visited[key] = VISIT_DONE
			return false
		}

		u_ptr, enq_ok := _enqueue_embedded_lib_unit(c, entry, pending)
		if !enq_ok {
			visited[key] = VISIT_DONE
			return false
		}
		unit = u_ptr
	} else {
		path, text, read_ok := read_lib_file(c, key)
		if !read_ok {
			if c.embedded_fallback {
				if entry, entry_ok := embedded_lib_lookup(key); entry_ok {
					if u_ptr, enq_ok := _enqueue_embedded_lib_unit(c, entry, pending); enq_ok {
						unit = u_ptr
					}
				}
			}
			if unit == nil {
				if bag != nil {
					diag.bag_push(bag, diag.Diagnostic{
						span      = sp.SPAN_EMPTY,
						source_id = sp.SOURCE_ID_NONE,
						code      = diag.DIAG_T_CANNOT_FIND_LIB,
						severity  = .Error,
						tag       = "libs.not_found",
						expected  = "lib.*.d.ts",
						found     = key,
						hint      = "cannot find standard library declaration file",
					})
				}
				visited[key] = VISIT_DONE
				return false
			}
		} else {
			key_owned := key
			if !is_known {
				cloned, _ := arena.alloc_string(&c.arena, key)
				key_owned = cloned
			}

			sid := sp.Source_Id(c.next_source_id)
			c.next_source_id += 1

			sf, sf_err := source.from_string(sid, path, text, source.descriptor_dts(.Script))
			if sf_err != nil {
				visited[key] = VISIT_DONE
				return false
			}

			refs := extract_reference_libs_from_text(text, &c.arena)
			u_ptr, alloc_err := arena.alloc_clone(&c.arena, Lib_Unit{
				canonical_name        = key_owned,
				sf                    = sf,
				referenced_libs       = refs,
				_pending_embedded_idx = -1,
			})
			if alloc_err != nil || u_ptr == nil {
				visited[key] = VISIT_DONE
				return false
			}
			c.units[key_owned] = u_ptr
			unit = u_ptr
			_, _ = append(pending, u_ptr)
		}
	}

	all_ok := ok
	for dep in unit.referenced_libs {
		if !discover_lib_dag(c, dep, visited, out, pending, bag) {
			all_ok = false
		}
	}

	visited[key] = VISIT_DONE
	_, app_err := append(out, unit)
	if app_err != .None {
		return false
	}
	return all_ok
}

// Parse all uncached `pending` lib units (largest files dispatched first in parallel across up to 8
// worker arenas when >= 4 units and >= 2 CPU cores are available). Returns true iff any unit had errors.
@(private = "file", require_results)
parse_pending_lib_units :: proc(
	c: ^Lib_Cache,
	pending: []^Lib_Unit,
	bag: ^diag.Diag_Bag,
) -> bool {
	if len(pending) == 0 {
		return false
	}

	cores := os.get_processor_core_count()
	if cores <= 0 {
		cores = 4
	}
	w_count := clamp(min(cores, len(pending) / 2), 1, MAX_LIB_PARSE_WORKERS)

	if len(pending) < 4 || w_count < 2 {
		any_err := false
		for unit in pending {
			if _materialize_and_parse_unit(unit, &c.arena, bag, c.lazy_dts_bodies) {
				any_err = true
			}
		}
		return any_err
	}

	// Dispatch largest `.d.ts` files first (e.g. `lib.dom.d.ts`, `lib.es5.d.ts`) to eliminate straggler tail.
	ordered, o_err := make([]^Lib_Unit, len(pending), c.allocator)
	if o_err != .None {
		any_err := false
		for unit in pending {
			if _materialize_and_parse_unit(unit, &c.arena, bag, c.lazy_dts_bodies) {
				any_err = true
			}
		}
		return any_err
	}
	defer delete(ordered, c.allocator)
	copy(ordered, pending)
	slice.sort_by(ordered, proc(a, b: ^Lib_Unit) -> bool {
		sa := max(len(a.sf.text), int(a._pending_raw_len))
		sb := max(len(b.sf.text), int(b._pending_raw_len))
		return sa > sb
	})

	if c.worker_arenas.allocator.procedure == nil {
		c.worker_arenas, _ = make([dynamic]_Lib_Worker_Arena, 0, MAX_LIB_PARSE_WORKERS, c.allocator)
	}
	for len(c.worker_arenas) < w_count {
		wa: arena.Arena
		wa_opts := arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 4 * mem.Megabyte,
		}
		if len(c.lib_dir) > 0 || c.use_embedded {
			if c.lazy_dts_bodies {
				wa_opts.reserve_size = 4 * mem.Megabyte
				wa_opts.commit_size = 64 * mem.Kilobyte
			} else {
				wa_opts.reserve_size = 8 * mem.Megabyte
				wa_opts.commit_size = 256 * mem.Kilobyte
				wa_opts.advise_huge_pages = true
			}
		}
		if arena.init(&wa, wa_opts) != nil {
			break
		}
		_, _ = append(&c.worker_arenas, wa)
	}

	actual_w := min(w_count, len(c.worker_arenas))
	if actual_w < 2 {
		any_err := false
		for unit in ordered {
			if _materialize_and_parse_unit(unit, &c.arena, bag, c.lazy_dts_bodies) {
				any_err = true
			}
		}
		return any_err
	}

	shared := _Lib_Parse_Shared{
		units           = ordered,
		lazy_dts_bodies = c.lazy_dts_bodies,
	}
	slots: [MAX_LIB_PARSE_WORKERS]_Lib_Parse_Slot
	threads: [MAX_LIB_PARSE_WORKERS - 1]^thread.Thread
	for wi in 0 ..< actual_w {
		slots[wi].shared = &shared
		slots[wi].arena = &c.worker_arenas[wi]
		_ = diag.bag_init(&slots[wi].diags, diag.Bag_Options{unlimited = true}, c.allocator)
	}
	for wi in 1 ..< actual_w {
		threads[wi - 1] = thread.create_and_start_with_data(&slots[wi], _lib_parse_worker)
	}
	_lib_parse_worker(&slots[0])
	for wi in 1 ..< actual_w {
		if threads[wi - 1] != nil {
			thread.join(threads[wi - 1])
			thread.destroy(threads[wi - 1])
		}
	}
	for wi in 0 ..< actual_w {
		_ = arena.trim(&c.worker_arenas[wi])
	}

	any_err := false
	for wi in 0 ..< actual_w {
		if slots[wi].has_err {
			any_err = true
		}
		if bag != nil && len(slots[wi].diags.items) > 0 {
			_ = diag.bag_merge_cloned(bag, &slots[wi].diags)
		}
		diag.bag_destroy(&slots[wi].diags)
	}
	if bag != nil {
		diag.bag_sort_and_dedup(bag)
	}
	return any_err
}

@(private = "file", require_results)
parse_and_cache_unit :: proc(
	c: ^Lib_Cache,
	canonical_key: string,
	path: string,
	text: string,
	bag: ^diag.Diag_Bag,
) -> (
	^Lib_Unit,
	bool,
) {
	sid := sp.Source_Id(c.next_source_id)
	c.next_source_id += 1

	sf, sf_err := source.from_string(sid, path, text, source.descriptor_dts(.Script))
	if sf_err != nil {
		return nil, false
	}

	parse_res := parser.parse(&c.arena, &sf, bag, parser.Parse_Options{
		skip_module_record = true,
		lazy_dts_bodies    = c.lazy_dts_bodies,
	})

	refs := extract_reference_libs(&sf, parse_res.program, &c.arena)

	unit, alloc_err := arena.alloc_clone(&c.arena, Lib_Unit{
		canonical_name        = canonical_key,
		sf                    = sf,
		program               = parse_res.program,
		referenced_libs       = refs,
		has_errors            = parse_res.has_errors,
		_pending_embedded_idx = -1,
	})
	if alloc_err != nil || unit == nil {
		return nil, false
	}

	c.units[canonical_key] = unit
	return unit, !parse_res.has_errors
}

@(private = "file", require_results)
read_lib_file :: proc(
	c: ^Lib_Cache,
	canonical_filename: string,
) -> (
	path: string,
	text: string,
	ok: bool,
) {
	if !_is_safe_lib_name(canonical_filename) {
		return "", "", false
	}

	reader := c.reader
	if reader == nil {
		reader = tsconfig.default_os_file_reader
	}
	alloc := arena.allocator(&c.arena)

	// 1. Try `<lib_dir>/<canonical_filename>` (or `<mimir:lib>/<canonical_filename>` when embedded).
	dir_prefix := EMBEDDED_LIB_DIR_PREFIX if (c.use_embedded && len(c.lib_dir) == 0) else c.lib_dir
	cand1 := join_dir_file(&c.arena, dir_prefix, canonical_filename)
	if data, hit := reader(cand1, alloc, c.user_data); hit {
		return cand1, data, true
	}

	// 2. Try TypeScript source-tree fallback filename (e.g. `es5.d.ts`, `dom.generated.d.ts`).
	fallback := source_tree_lib_filename(canonical_filename)
	if fallback != canonical_filename {
		cand2 := join_dir_file(&c.arena, c.lib_dir, fallback)
		if data, hit := reader(cand2, alloc, c.user_data); hit {
			return cand2, data, true
		}
	}

	// 3. Try legacy TypeScript 5.x `lib.esnext.*.d.ts` alias filename (and its src/lib fallback)
	//    when a newer standardized ES20XX lib file is absent from an older TS `lib_dir`
	//    (e.g. TS 5.9 ships `lib.esnext.float16.d.ts` rather than `lib.es2025.float16.d.ts`).
	if legacy, has_legacy := _legacy_esnext_lib_filename(canonical_filename); has_legacy {
		cand3 := join_dir_file(&c.arena, c.lib_dir, legacy)
		if data, hit := reader(cand3, alloc, c.user_data); hit {
			return cand3, data, true
		}
		legacy_src := source_tree_lib_filename(legacy)
		if legacy_src != legacy {
			cand4 := join_dir_file(&c.arena, c.lib_dir, legacy_src)
			if data, hit := reader(cand4, alloc, c.user_data); hit {
				return cand4, data, true
			}
		}
	}

	return "", "", false
}

@(private = "file", require_results)
_legacy_esnext_lib_filename :: proc "contextless" (canonical: string) -> (string, bool) {
	Legacy_Alias :: struct {
		canonical: string,
		legacy:    string,
	}
	@(rodata, static)
	LEGACY_ALIASES := [?]Legacy_Alias{
		{"lib.es2018.asynciterable.d.ts", "lib.esnext.asynciterable.d.ts"},
		{"lib.es2019.symbol.d.ts", "lib.esnext.symbol.d.ts"},
		{"lib.es2020.bigint.d.ts", "lib.esnext.bigint.d.ts"},
		{"lib.es2021.weakref.d.ts", "lib.esnext.weakref.d.ts"},
		{"lib.es2024.object.d.ts", "lib.esnext.object.d.ts"},
		{"lib.es2024.regexp.d.ts", "lib.esnext.regexp.d.ts"},
		{"lib.es2024.string.d.ts", "lib.esnext.string.d.ts"},
		{"lib.es2025.collection.d.ts", "lib.esnext.collection.d.ts"},
		{"lib.es2025.float16.d.ts", "lib.esnext.float16.d.ts"},
		{"lib.es2025.intl.d.ts", "lib.esnext.intl.d.ts"},
		{"lib.es2025.iterator.d.ts", "lib.esnext.iterator.d.ts"},
		{"lib.es2025.promise.d.ts", "lib.esnext.promise.d.ts"},
		{"lib.es2025.regexp.d.ts", "lib.esnext.regexp.d.ts"},
	}
	for entry in LEGACY_ALIASES {
		if ascii_eq_fold(canonical, entry.canonical) {
			return entry.legacy, true
		}
	}
	return "", false
}

@(private = "file", require_results)
join_dir_file :: proc(a: ^arena.Arena, dir, file: string) -> string {
	if len(dir) == 0 {
		out, _ := arena.alloc_string(a, file)
		return out
	}
	out, _ := arena.alloc_concat(a, dir, "/", file)
	return out
}

@(private = "file", require_results)
strip_trailing_seps :: proc "contextless" (p: string) -> string {
	end := len(p)
	for end > 1 && (p[end - 1] == '/' || p[end - 1] == '\\') {
		end -= 1
	}
	return p[:end]
}
