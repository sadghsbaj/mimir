#+vet explicit-allocators
package program

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import libs "mimir_check:libs"
import resolver "mimir_check:resolver"
import tsconfig "mimir_check:tsconfig"

// Hard cap on discovered user/imported/type-def files in a single Program BFS pass to prevent OOM on runaway graphs.
MAX_PROGRAM_FILES :: 50_000

// Role of a loaded file within a frozen Program graph.
Program_File_Kind :: enum u8 {
	Root     = 0,
	Imported = 1,
	Lib      = 2,
	Type_Def = 3,
}

// Output of an optional per-file preprocessor (e.g. SFC-to-TS lowering for .svelte/.vue).
Preprocess_File_Result :: struct {
	virtual_text: string,                  // lowered JS/TS source allocated in worker_arena
	desc:         source.Source_Descriptor,
	user_data:    rawptr,                  // opaque arena-owned metadata stored on Program_File_Meta
	handled:      bool,                    // true = transformed; false = treat as standard JS/TS file
	failed:       bool,                    // true = fatal preprocess error (skip JS/TS parse)
}

// Thread-safe per-file preprocessor invoked concurrently inside wave workers (and serially for small waves).
// All returned strings and `user_data` MUST be allocated in `worker_arena` so they live as long as `Program`.
Preprocess_File_Proc :: #type proc(
	user_data:    rawptr,
	path:         string,
	raw_text:     string,
	source_id:    sp.Source_Id,
	worker_arena: ^arena.Arena,
	diags:        ^diag.Diag_Bag,
) -> Preprocess_File_Result

// Named preprocessor hook entry for multi-host projects (e.g. `.svelte` + `.astro` + `.ts`).
Preprocess_Hook :: struct {
	proc_:     Preprocess_File_Proc,
	user_data: rawptr,
}

// Per-file JSX pragma overrides extracted from leading comments (`@jsx`, `@jsxFrag`, `@jsxImportSource`, `@jsxRuntime`).
Jsx_Runtime_Pragma :: enum u8 {
	None      = 0,
	Classic   = 1,
	Automatic = 2,
}

Jsx_File_Pragmas :: struct {
	jsx_factory:          string,
	jsx_fragment_factory: string,
	jsx_import_source:    string,
	jsx_runtime:          Jsx_Runtime_Pragma,
}

// Per-file metadata indexed directly by `binder.File_Id` in `Program.files`.
Program_File_Meta :: struct {
	file_id:             binder.File_Id,
	path:                string,
	kind:                Program_File_Kind,
	is_external_lib:     bool,
	is_declaration_file: bool,
	is_esm_format:       bool,
	user_data_host:      source.Host_Format, // host format from Preprocess_File_Result.desc.host when handled == true
	sf:                  ^source.Source_File,
	prog:                ^ast.Program,
	user_data:           rawptr, // optional opaque arena-owned metadata produced by Load_Config preprocessor
	jsx_pragmas:         Jsx_File_Pragmas,
	jsx_runtime_file_id: binder.File_Id, // resolved `<importSource>/jsx-(dev-)runtime` module, or FILE_ID_NONE
	jsx_runtime_spec:    string,         // implicit `<importSource>/jsx-(dev-)runtime` specifier for ambient fallback
}

// Single in-memory file entry for `program_load_memory`.
Memory_File :: struct {
	path:    string,
	content: string,
}

// Configuration for constructing a multi-file Program.
// Use `DEFAULT_LOAD_CONFIG` or `default_load_config()` for canonical defaults.
Load_Config :: struct {
	options:                      tsconfig.Compiler_Options,
	base_dir:                     string,
	fs:                           resolver.FS_Hooks, // defaults to OS hooks if nil
	lib_cache:                    ^libs.Lib_Cache,   // optional borrowed cache; if nil, owns internal cache
	use_builtin_prelude:          bool,              // default true when lib_dir == "" and !use_embedded_libs and !options.no_lib
	use_embedded_libs:            bool,              // when true (and lib_dir == ""), load official embedded Microsoft lib.*.d.ts bundle
	lib_dir:                      string,            // optional disk/VFS directory for real lib.*.d.ts files
	emit_unresolved_module_diags: bool,              // default true
	extra_source_extensions:      []string,          // e.g. {".svelte"} discovered by tsconfig walk & resolved as TS modules
	extra_ambient_sources:        []Memory_File,     // optional extra ambient .d.ts files bound alongside libs before user files
	extra_ambient_paths:          []string,          // optional disk/VFS paths to project ambient .d.ts files (loaded as .Type_Def)
	discover_ambient_dts:         bool,              // when true, auto-discover project .d.ts/.d.mts/.d.cts files under base_dir
	preprocess_file:              Preprocess_File_Proc,
	preprocess_user_data:         rawptr,
	preprocessors:                []Preprocess_Hook, // optional ordered multi-host hooks invoked after legacy `preprocess_file`
}

// Canonical compile-time default Load_Config.
DEFAULT_LOAD_CONFIG :: Load_Config{
	use_builtin_prelude          = true,
	emit_unresolved_module_diags = true,
}

// Return canonical Load_Config populated with strict-mode-first Compiler_Options.
@(require_results)
default_load_config :: proc "contextless" () -> Load_Config {
	return Load_Config{
		options                      = tsconfig.default_compiler_options(),
		use_builtin_prelude          = true,
		emit_unresolved_module_diags = true,
	}
}

@(private = "file")
_Worker_Arena :: arena.Arena

// Location of a program-level diagnostic suppressed by `@ts-ignore` or `@ts-expect-error`,
// retained so the typechecker marks matching `@ts-expect-error` directives as used (no TS2578).
Suppressed_Program_Diag :: struct {
	source_id: sp.Source_Id,
	span:      sp.Span,
}

// Frozen, immutable multi-file TypeScript compilation unit wiring tsconfig, libs, resolver,
// parser, and Program_Binder together as read-only input for single- or multi-threaded checking.
Program :: struct {
	arena:               arena.Arena,
	parse_arenas:        [dynamic]_Worker_Arena, // per-worker arenas from parallel wave parsing
	owned_lib_cache:     libs.Lib_Cache,
	has_owned_lib_cache: bool,
	options:             tsconfig.Compiler_Options,
	pb:                  binder.Program_Binder,
	files:               [dynamic]Program_File_Meta, // indexed by binder.File_Id
	path_to_file:        map[string]binder.File_Id,  // normalized path -> File_Id
	root_file_ids:       []binder.File_Id,
	ambient_modules:     []string,
	suppressed_diags:    []Suppressed_Program_Diag,  // arena-owned locations of suppressed program diags
	diags:               diag.Diag_Bag,
	allocator:           mem.Allocator,
}

// =============================================================================
// Public Bridge: tsconfig.Compiler_Options -> resolver.Resolve_Options
// =============================================================================

// Convert `tsconfig.Compiler_Options` into `resolver.Resolve_Options` allocated on `alloc`.
// Relative `base_url`, `root_dirs`, and `type_roots` are rebased against `base_dir`.
@(require_results)
resolve_options_from_tsconfig :: proc(
	opts: ^tsconfig.Compiler_Options,
	base_dir: string,
	ambient_modules: []string,
	alloc: mem.Allocator,
) -> resolver.Resolve_Options {
	mode := resolver.Resolution_Mode.Bundler
	if opts != nil {
		switch opts.module_resolution {
		case .Bundler:
			mode = .Bundler
		case .Node16:
			mode = .Node16
		case .NodeNext:
			mode = .NodeNext
		case .Node10:
			mode = .Node10
		}
	}

	paths_base := base_dir
	if opts != nil && len(opts.base_url) > 0 {
		paths_base = _rebase_path_alloc(base_dir, opts.base_url, alloc)
	}

	path_rules: []resolver.Path_Rule
	if opts != nil && len(opts.paths) > 0 {
		rules, err := make([]resolver.Path_Rule, len(opts.paths), alloc)
		if err == .None {
			for pe, i in opts.paths {
				rules[i] = resolver.Path_Rule{
					pattern = pe.pattern,
					targets = pe.targets,
				}
			}
			path_rules = rules
		}
	}

	root_dirs: []string
	if opts != nil && len(opts.root_dirs) > 0 {
		dirs, err := make([]string, len(opts.root_dirs), alloc)
		if err == .None {
			for d, i in opts.root_dirs {
				dirs[i] = _rebase_path_alloc(base_dir, d, alloc)
			}
			root_dirs = dirs
		}
	}

	type_roots: []string
	disable_default_type_roots := false
	if opts != nil && len(opts.type_roots) > 0 {
		roots, err := make([]string, len(opts.type_roots), alloc)
		if err == .None {
			for tr, i in opts.type_roots {
				roots[i] = _rebase_path_alloc(base_dir, tr, alloc)
			}
			type_roots = roots
		}
	} else if opts != nil && .Type_Roots in opts.present {
		// Explicitly configured `"typeRoots": []` disables default ancestor `node_modules/@types`.
		disable_default_type_roots = true
	} else if len(base_dir) > 0 {
		// Omitted `typeRoots`: compute default effective `typeRoots` walking ancestor `<dir>/node_modules/@types`
		// directories from `base_dir`, matching TypeScript's `CompilerOptions.GetEffectiveTypeRoots`.
		type_roots = _compute_default_type_roots_alloc(base_dir, alloc)
	}

	custom_conds: []string
	resolve_json := false
	allow_ts_ext := false
	allow_arb_ext := false
	if opts != nil {
		custom_conds = opts.custom_conditions
		resolve_json = opts.resolve_json_module
		allow_ts_ext = opts.allow_importing_ts_extensions
		allow_arb_ext = opts.allow_arbitrary_extensions
	}

	return resolver.Resolve_Options{
		mode                          = mode,
		base_dir                      = base_dir,
		paths_base_dir                = paths_base,
		paths                         = path_rules,
		root_dirs                     = root_dirs,
		type_roots                    = type_roots,
		custom_conditions             = custom_conds,
		ambient_modules               = ambient_modules,
		resolve_json_module           = resolve_json,
		allow_importing_ts_extensions = allow_ts_ext,
		allow_arbitrary_extensions    = allow_arb_ext,
		disable_default_type_roots    = disable_default_type_roots,
	}
}

@(private = "file", require_results)
_compute_default_type_roots_alloc :: proc(base_dir: string, alloc: mem.Allocator) -> []string {
	if len(base_dir) == 0 {
		return nil
	}
	norm_buf: [1024]u8 = ---
	cur, ok := _normalize_path_stack(norm_buf[:], base_dir)
	if !ok || len(cur) == 0 {
		cur = base_dir
	}

	ancestors: [MAX_TYPE_ROOT_ANCESTORS]string
	count := 0
	for count < MAX_TYPE_ROOT_ANCESTORS && len(cur) > 0 {
		ancestors[count] = cur
		count += 1
		if cur == "." || cur == "/" {
			break
		}
		parent := resolver.dirname(cur)
		if parent == cur || len(parent) == 0 {
			break
		}
		cur = parent
	}
	if count == 0 {
		return nil
	}

	roots, err := make([]string, count, alloc)
	if err != .None {
		return nil
	}
	for i in 0 ..< count {
		roots[i] = _rebase_path_alloc(ancestors[i], "node_modules/@types", alloc)
	}
	return roots
}

// =============================================================================
// Public Program Loaders & Lifecycle
// =============================================================================

// Load, parse, resolve, bind, and link a multi-file Program starting from `root_paths`.
//
// Contract:
// - Returns `(prog, ok)` where `prog != nil` whenever allocation succeeded (caller MUST call
//   `program_destroy(prog)`), and `ok == true` iff `prog != nil && !diag.bag_has_errors(&prog.diags)`.
// - Lib files are always bound before user files in topological DAG order; user files follow
//   in deterministic BFS order with module edges wired before `program_binder_link`.
@(require_results)
program_load_files :: proc(
	root_paths: []string,
	cfg: Load_Config = DEFAULT_LOAD_CONFIG,
	allocator: mem.Allocator = context.allocator,
) -> (
	^Program,
	bool,
) {
	return _load_files_internal(root_paths, cfg, nil, nil, allocator)
}

// Zero-disk helper constructing a Program entirely from an in-memory file table.
// All file contents are copied into `Program.arena` so callers may freely release `files` afterward.
@(require_results)
program_load_memory :: proc(
	files: []Memory_File,
	root_paths: []string,
	cfg: Load_Config = DEFAULT_LOAD_CONFIG,
	allocator: mem.Allocator = context.allocator,
) -> (
	^Program,
	bool,
) {
	vfs: _Mem_Vfs
	if err := _mem_vfs_init(&vfs, files, allocator); err != nil {
		return nil, false
	}
	defer _mem_vfs_destroy(&vfs)

	mem_cfg := cfg
	mem_cfg.fs = _mem_vfs_fs_hooks(&vfs)

	// If cfg.lib_dir exists inside the in-memory VFS, read libs from VFS too;
	// otherwise allow cfg.lib_dir to point at real disk stdlib files.
	vfs_lib_reader: libs.Lib_Reader
	vfs_lib_ud: rawptr
	if mem_cfg.lib_cache == nil && len(mem_cfg.lib_dir) > 0 {
		norm_lib_dir := resolver.normalize_path(&vfs.arena, mem_cfg.lib_dir)
		if _, in_vfs := vfs.dirs[norm_lib_dir]; in_vfs {
			vfs_lib_reader = _mem_vfs_lib_reader
			vfs_lib_ud = &vfs
		}
	}

	// When `discover_ambient_dts` is enabled on an in-memory VFS, include all project `.d.ts`/`.d.mts`/`.d.cts`
	// files under `base_dir` (excluding `node_modules`) alongside any caller-supplied `extra_ambient_paths`.
	vfs_ambients: [dynamic]string
	defer delete(vfs_ambients)
	if mem_cfg.discover_ambient_dts {
		norm_base := ""
		if len(mem_cfg.base_dir) > 0 {
			norm_base = resolver.normalize_path(&vfs.arena, mem_cfg.base_dir)
		} else if len(root_paths) > 0 {
			norm_base = resolver.dirname(resolver.normalize_path(&vfs.arena, root_paths[0]))
		}
		if arr, a_err := make([dynamic]string, 0, len(mem_cfg.extra_ambient_paths) + 8, allocator); a_err == .None {
			vfs_ambients = arr
			for existing in mem_cfg.extra_ambient_paths {
				_, _ = append(&vfs_ambients, existing)
			}
			discovered_start := len(vfs_ambients)
			for fpath in vfs.files {
				if !is_declaration_file_path(fpath) || _is_in_node_modules(fpath) {
					continue
				}
				if len(norm_base) > 0 && norm_base != "." && !_path_is_under_dir(fpath, norm_base) {
					continue
				}
				_, _ = append(&vfs_ambients, fpath)
			}
			if len(vfs_ambients) - discovered_start > 1 {
				slice.sort(vfs_ambients[discovered_start:])
			}
			mem_cfg.extra_ambient_paths = vfs_ambients[:]
		}
	}

	return _load_files_internal(root_paths, mem_cfg, vfs_lib_reader, vfs_lib_ud, allocator)
}

// Load a `tsconfig.json` (resolving `extends` chains and `${configDir}`), discover all matching
// project files via `files` / `include` / `exclude`, and construct the linked Program.
@(require_results)
program_load_from_tsconfig :: proc(
	tsconfig_path: string,
	cfg_override: Load_Config = DEFAULT_LOAD_CONFIG,
	allocator: mem.Allocator = context.allocator,
) -> (
	^Program,
	bool,
) {
	if len(tsconfig_path) == 0 {
		return nil, false
	}

	ts_arena: arena.Arena
	if a_err := arena.init(&ts_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		return nil, false
	}
	defer arena.destroy(&ts_arena)

	ts_bag: diag.Diag_Bag
	if b_err := diag.bag_init(&ts_bag, {}, allocator); b_err != .None {
		return nil, false
	}
	defer diag.bag_destroy(&ts_bag)

	ts_load_opts: tsconfig.Load_Options
	fs_adapter := _Fs_Reader_Adapter{
		fs = cfg_override.fs,
		a  = &ts_arena,
	}
	if cfg_override.fs.read_file != nil {
		ts_load_opts.reader = _fs_hooks_as_file_reader
		ts_load_opts.user_data = &fs_adapter
	}

	ts_res := tsconfig.load_tsconfig(&ts_arena, tsconfig_path, &ts_bag, ts_load_opts)

	// Build effective Load_Config from tsconfig + overrides.
	eff_cfg := cfg_override
	eff_cfg.options = ts_res.config.options
	if cfg_override.options.present != {} {
		override_opts := cfg_override.options
		tsconfig.merge_compiler_options(&eff_cfg.options, &override_opts)
		tsconfig.finalize_compiler_options(&eff_cfg.options)
	}
	if len(eff_cfg.base_dir) == 0 {
		if len(ts_res.config.config_dir) > 0 {
			eff_cfg.base_dir = ts_res.config.config_dir
		} else {
			eff_cfg.base_dir = resolver.dirname(resolver.normalize_path(&ts_arena, tsconfig_path))
		}
	}

	// Discover matching root files.
	discovered, d_err := make([dynamic]string, 0, 16, allocator)
	if d_err != .None {
		return nil, false
	}
	defer delete(discovered)

	seen_roots, s_err := make(map[string]struct{}, 32, allocator)
	if s_err != .None {
		return nil, false
	}
	defer delete(seen_roots)

	config_dir := ts_res.config.config_dir

	// 1. Explicit `files` entries always come first in declared order.
	if ts_res.config.has_files {
		for f in ts_res.config.files {
			full := _resolve_root_path(&ts_arena, config_dir, f)
			if _, dup := seen_roots[full]; !dup {
				seen_roots[full] = {}
				_, _ = append(&discovered, full)
			}
		}
	}

	// 2. Wildcard/directory discovery when `include` is specified or `files` is omitted.
	if !ts_res.has_errors && (!ts_res.config.has_files || ts_res.config.has_include) {
		using_os_fs := cfg_override.fs.file_exists == nil && cfg_override.fs.read_file == nil
		if using_os_fs && len(config_dir) > 0 {
			walk_hits, w_err := make([dynamic]string, 0, 32, allocator)
			if w_err == .None {
				defer delete(walk_hits)
				_walk_tsconfig_dir(&ts_arena, &ts_res.config, config_dir, "", cfg_override.extra_source_extensions, &walk_hits, allocator)
				slice.sort(walk_hits[:])
				for full in walk_hits {
					if _, dup := seen_roots[full]; !dup {
						seen_roots[full] = {}
						_, _ = append(&discovered, full)
					}
				}
			}
		}
	}

	prog, _ := _load_files_internal(discovered[:], eff_cfg, nil, nil, allocator)
	if prog == nil {
		return nil, false
	}

	// Copy tsconfig diagnostics into prog.diags (cloning strings into prog.arena so zero dangling ptrs).
	if len(ts_bag.items) > 0 {
		for d in ts_bag.items {
			cloned := _clone_diag_into_arena(&prog.arena, d)
			diag.bag_push(&prog.diags, cloned)
		}
		diag.bag_sort_and_dedup(&prog.diags)
	}

	return prog, !diag.bag_has_errors(&prog.diags)
}

// Recursively discover all runnable project tsconfig paths reachable from `tsconfig_path`
// (expanding solution-style `"files": []` + `"references": [...]` tsconfigs with cycle detection).
// Returned paths slice is allocated in `a`.
@(require_results)
program_discover_tsconfig_projects :: proc(
	a: ^arena.Arena,
	tsconfig_path: string,
	fs: resolver.FS_Hooks = {},
	bag: ^diag.Diag_Bag = nil,
	allocator: mem.Allocator = context.allocator,
) -> (
	configs: []string,
	has_errors: bool,
) {
	if a == nil || len(tsconfig_path) == 0 {
		return nil, true
	}
	ts_load_opts: tsconfig.Load_Options
	fs_adapter := _Fs_Reader_Adapter{
		fs = fs,
		a  = a,
	}
	if fs.read_file != nil {
		ts_load_opts.reader = _fs_hooks_as_file_reader
		ts_load_opts.user_data = &fs_adapter
	}
	return tsconfig.collect_project_tsconfigs(a, tsconfig_path, bag, ts_load_opts, allocator)
}

// Return true if `path` is a TypeScript declaration file (`.d.ts`, `.d.mts`, or `.d.cts`).
@(require_results)
is_declaration_file_path :: proc "contextless" (path: string) -> bool {
	return _ends_with_ascii_ci(path, ".d.ts") ||
		_ends_with_ascii_ci(path, ".d.mts") ||
		_ends_with_ascii_ci(path, ".d.cts")
}

// Discover all project ambient declaration files (`.d.ts`, `.d.mts`, `.d.cts`) included by
// `tsconfig_path` (expanding solution-style `"files": []` + `"references"` projects).
// Returned normalized paths are allocated in `a` and sorted deterministically.
@(require_results)
program_discover_ambient_dts_from_tsconfig :: proc(
	a: ^arena.Arena,
	tsconfig_path: string,
	fs: resolver.FS_Hooks = {},
	allocator: mem.Allocator = context.allocator,
) -> []string {
	if a == nil || len(tsconfig_path) == 0 {
		return nil
	}

	project_configs, _ := program_discover_tsconfig_projects(a, tsconfig_path, fs, nil, allocator)
	ts_list: []string
	single_buf: [1]string
	if len(project_configs) > 0 {
		ts_list = project_configs
	} else {
		single_buf[0] = tsconfig_path
		ts_list = single_buf[:]
	}

	ts_load_opts: tsconfig.Load_Options
	fs_adapter := _Fs_Reader_Adapter{
		fs = fs,
		a  = a,
	}
	if fs.read_file != nil {
		ts_load_opts.reader = _fs_hooks_as_file_reader
		ts_load_opts.user_data = &fs_adapter
	}
	using_os_fs := fs.file_exists == nil && fs.read_file == nil

	hits, h_err := make([dynamic]string, 0, 16, allocator)
	if h_err != .None {
		return nil
	}
	defer delete(hits)

	seen, s_err := make(map[string]struct{}, 32, allocator)
	if s_err != .None {
		return nil
	}
	defer delete(seen)

	walk_hits, w_err := make([dynamic]string, 0, 32, allocator)
	if w_err != .None {
		return nil
	}
	defer delete(walk_hits)

	for proj_ts in ts_list {
		ts_res := tsconfig.load_tsconfig(a, proj_ts, nil, ts_load_opts)
		config_dir := ts_res.config.config_dir

		if ts_res.config.has_files {
			for f in ts_res.config.files {
				full := _resolve_root_path(a, config_dir, f)
				if !is_declaration_file_path(full) {
					continue
				}
				if _, dup := seen[full]; !dup {
					seen[full] = {}
					_, _ = append(&hits, full)
				}
			}
		}

		if !ts_res.has_errors && (!ts_res.config.has_files || ts_res.config.has_include) {
			if using_os_fs && len(config_dir) > 0 {
				clear(&walk_hits)
				_walk_tsconfig_dir(a, &ts_res.config, config_dir, "", nil, &walk_hits, allocator)
				for full in walk_hits {
					if !is_declaration_file_path(full) {
						continue
					}
					if _, dup := seen[full]; !dup {
						seen[full] = {}
						_, _ = append(&hits, full)
					}
				}
			}
		}
	}

	if len(hits) == 0 {
		return nil
	}
	if len(hits) > 1 {
		slice.sort(hits[:])
	}
	out, o_err := arena.alloc_slice(a, string, len(hits))
	if o_err != nil {
		return nil
	}
	copy(out, hits[:])
	return out
}

// Resolve explicit `compilerOptions.types` entries (e.g. `"vite/client"`, `"svelte"`, `"node"`)
// from one or more workspace `tsconfig.json` files into concrete `.d.ts` file paths, so
// workspace-walk mode (`check.tsconfig = ""`) in monorepos honors sub-project ambient types
// without needing a root `tsconfig.json` or framework prelude pollution.
@(require_results)
program_resolve_tsconfig_type_defs :: proc(
	a: ^arena.Arena,
	tsconfig_paths: []string,
	allocator: mem.Allocator = context.allocator,
) -> []string {
	if a == nil || len(tsconfig_paths) == 0 {
		return nil
	}

	hits, h_err := make([dynamic]string, 0, 8, allocator)
	if h_err != nil {
		return nil
	}
	defer delete(hits)

	seen, s_err := make(map[string]struct{}, 16, allocator)
	if s_err != nil {
		return nil
	}
	defer delete(seen)

	fs := resolver.os_fs_hooks()
	for ts_path in tsconfig_paths {
		if len(ts_path) == 0 {
			continue
		}
		ts_res := tsconfig.load_tsconfig(a, ts_path)
		if !tsconfig.has_explicit_types(&ts_res.config.options) || len(ts_res.config.options.types) == 0 {
			continue
		}
		cfg_dir := ts_res.config.config_dir
		if len(cfg_dir) == 0 {
			continue
		}
		resolve_opts := resolve_options_from_tsconfig(&ts_res.config.options, cfg_dir, nil, arena.allocator(a))
		res: resolver.Resolver
		resolver.resolver_init(&res, a, fs, resolve_opts)

		types_anchor := _join_norm_arena(a, cfg_dir, "__tsconfig_types__.ts")
		for tname in ts_res.config.options.types {
			if len(tname) == 0 {
				continue
			}
			rm := resolver.resolve_type_reference_directive(&res, tname, types_anchor)
			if !resolver.resolved_is_found(rm) && strings.index_byte(tname, '/') >= 0 {
				rm = resolver.resolve_module(&res, types_anchor, tname, .Type_Import)
			}
			if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
				target_path := _norm_owned(a, rm.resolved_path)
				if _, dup := seen[target_path]; !dup {
					seen[target_path] = {}
					_, _ = append(&hits, target_path)
				}
			}
		}
		resolver.resolver_destroy(&res)
	}

	if len(hits) == 0 {
		return nil
	}
	if len(hits) > 1 {
		slice.sort(hits[:])
	}
	out, o_err := arena.alloc_slice(a, string, len(hits))
	if o_err != nil {
		return nil
	}
	copy(out, hits[:])
	return out
}

// Discover all declaration files (`.d.ts`, `.d.mts`, `.d.cts`) under `base_dir` on disk,
// skipping common non-project directories (`node_modules`, `.git`, `dist`, `build`, etc.).
// Returned normalized paths are allocated in `a` and sorted deterministically.
@(require_results)
program_discover_ambient_dts_in_dir :: proc(
	a: ^arena.Arena,
	base_dir: string,
	allocator: mem.Allocator = context.allocator,
) -> []string {
	if a == nil || len(base_dir) == 0 || !os.is_directory(base_dir) {
		return nil
	}
	norm_base := _norm_owned(a, base_dir)
	hits, h_err := make([dynamic]string, 0, 16, allocator)
	if h_err != .None {
		return nil
	}
	defer delete(hits)

	_walk_ambient_dts_dir(a, norm_base, &hits, allocator, 0)
	if len(hits) == 0 {
		return nil
	}
	if len(hits) > 1 {
		slice.sort(hits[:])
	}
	out, o_err := arena.alloc_slice(a, string, len(hits))
	if o_err != nil {
		return nil
	}
	copy(out, hits[:])
	return out
}

@(private = "file")
_walk_ambient_dts_dir :: proc(
	a: ^arena.Arena,
	abs_dir: string,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
	depth: int,
) {
	if depth >= MAX_WALK_DEPTH {
		return
	}
	entries, err := os.read_all_directory_by_path(abs_dir, scratch_alloc)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, scratch_alloc)

	for fi in entries {
		name := fi.name
		if len(name) == 0 || name == "." || name == ".." {
			continue
		}
		if fi.type == .Directory {
			if name == ".git" || name == "node_modules" || name == "dist" || name == "build" ||
				name == ".mimir" || name == ".next" || name == ".nuxt" || name == ".svelte-kit" ||
				name == ".astro" || name == "coverage" {
				continue
			}
			child_abs := _join_norm_arena(a, abs_dir, name)
			_walk_ambient_dts_dir(a, child_abs, out, scratch_alloc, depth + 1)
		} else if fi.type == .Regular || (fi.type == .Symlink && os.is_file(_join_norm_arena(a, abs_dir, name))) {
			if is_declaration_file_path(name) {
				child_abs := _join_norm_arena(a, abs_dir, name)
				_, _ = append(out, child_abs)
			}
		}
	}
}

@(private = "file", require_results)
_path_is_under_dir :: proc "contextless" (path: string, norm_dir: string) -> bool {
	if len(norm_dir) == 0 || norm_dir == "/" {
		return true
	}
	if len(path) <= len(norm_dir) {
		return false
	}
	return path[:len(norm_dir)] == norm_dir && path[len(norm_dir)] == '/'
}

// Release all arenas, binder tables, diagnostics, owned lib cache, and heap structures of `p`.
// Safe no-op on `nil`.
program_destroy :: proc(p: ^Program) {
	if p == nil {
		return
	}
	alloc := p.allocator
	binder.program_binder_destroy(&p.pb)
	delete(p.path_to_file)
	delete(p.files)
	diag.bag_destroy(&p.diags)
	if p.has_owned_lib_cache {
		libs.cache_destroy(&p.owned_lib_cache)
	}
	for &pa in p.parse_arenas {
		arena.destroy(&pa)
	}
	delete(p.parse_arenas)
	arena.destroy(&p.arena)
	p^ = {}
	if alloc.procedure != nil {
		free(p, alloc)
	}
}

// =============================================================================
// Public Query Helpers
// =============================================================================

// Look up a loaded file's metadata by path (accepts normalized or unnormalized POSIX paths).
// Performs zero heap allocations.
@(require_results)
program_file_by_path :: proc "contextless" (p: ^Program, path: string) -> (^Program_File_Meta, bool) {
	if p == nil || len(path) == 0 {
		return nil, false
	}
	if fid, ok := p.path_to_file[path]; ok {
		return program_file_by_id(p, fid)
	}
	buf: [1024]u8 = ---
	norm, norm_ok := _normalize_path_stack(buf[:], path)
	if norm_ok && norm != path {
		if fid, ok := p.path_to_file[norm]; ok {
			return program_file_by_id(p, fid)
		}
	}
	return nil, false
}

// Look up a loaded file's metadata by `binder.File_Id` in O(1).
@(require_results)
program_file_by_id :: #force_inline proc "contextless" (
	p: ^Program,
	file_id: binder.File_Id,
) -> (
	^Program_File_Meta,
	bool,
) {
	if p == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(p.files) {
		return nil, false
	}
	return &p.files[file_id], true
}

// Return true iff `file_id` uses ESM module format (based on `.mts`/`.mjs`/`.cts`/`.cjs` extension,
// nearest `package.json` `"type"`, and `Program.options.module`).
@(require_results)
program_file_is_esm_format :: #force_inline proc "contextless" (
	p: ^Program,
	file_id: binder.File_Id,
) -> bool {
	if p == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(p.files) {
		return false
	}
	return p.files[file_id].is_esm_format
}

// Return the slice of root `binder.File_Id`s in deterministic load order.
@(require_results)
program_root_files :: #force_inline proc "contextless" (p: ^Program) -> []binder.File_Id {
	if p == nil {
		return nil
	}
	return p.root_file_ids
}

// Return the total number of files loaded in `p` (lib + root + imported + type defs).
@(require_results)
program_file_count :: #force_inline proc "contextless" (p: ^Program) -> int {
	if p == nil {
		return 0
	}
	return len(p.files)
}

// Match `specifier` against all ambient module declarations discovered in `p` (exact match first,
// then most-specific single-`*` wildcard), returning the matched pattern and its binder Symbol_Id.
@(require_results)
program_match_ambient_module :: proc(
	p: ^Program,
	specifier: string,
) -> (
	pattern: string,
	sym_id: binder.Symbol_Id,
	ok: bool,
) {
	if p == nil || len(specifier) == 0 {
		return "", binder.SYMBOL_ID_NONE, false
	}
	if exact := binder.get_ambient_module(&p.pb, specifier); exact != binder.SYMBOL_ID_NONE {
		return specifier, exact, true
	}
	if pat, matched := resolver.match_ambient_module_patterns(p.ambient_modules, specifier); matched {
		return pat, binder.get_ambient_module(&p.pb, pat), true
	}
	return "", binder.SYMBOL_ID_NONE, false
}

// =============================================================================
// Internal Core Pipeline
// =============================================================================

@(private = "file")
_Pending_Edge :: struct {
	specifier:       string,
	target_user_idx: int,
}

@(private = "file")
_Pending_Unresolved :: struct {
	specifier:        string,
	span:             sp.Span,
	source_id:        sp.Source_Id,
	kind:             resolver.Import_Kind,
	is_arbitrary_ext: bool,
}

@(private = "file")
_EXTRA_AMBIENT_SOURCE_ID_BASE :: u32(0x4000_0000)

@(private = "file")
_Parsed_Ambient_File :: struct {
	path: string,
	sf:   ^source.Source_File,
	prog: ^ast.Program,
}

@(private = "file")
_Pending_User_File :: struct {
	path:                string,
	kind:                Program_File_Kind,
	is_external_lib:     bool,
	is_declaration_file: bool,
	read_ok:             bool,
	parsed_in_wave:      bool,
	file_too_large:      bool,
	preprocess_failed:   bool,
	assigned_sid:        sp.Source_Id,
	sf:                  ^source.Source_File,
	prog:                ^ast.Program,
	user_data:           rawptr,
	user_data_host:      source.Host_Format,
	module_record:       syntax.Module_Record,
	has_module_record:   bool,
	edges:               [dynamic]_Pending_Edge,
	unresolved:          [dynamic]_Pending_Unresolved,
	jsx_pragmas:         Jsx_File_Pragmas,
	jsx_runtime_idx:     int,    // 1-based index into pending_files (0 = none)
	jsx_runtime_spec:    string, // implicit `<importSource>/jsx-(dev-)runtime` specifier when automatic JSX is active
}

@(private = "file")
_Wave_Cursor :: struct #align(64) {
	next: int,
}
#assert(align_of(_Wave_Cursor) == 64)

@(private = "file")
_Wave_Shared :: struct {
	files:                []_Pending_User_File,
	wave_start:           int,
	wave_len:             int,
	fs:                   resolver.FS_Hooks,
	preprocess_file:      Preprocess_File_Proc,
	preprocess_user_data: rawptr,
	preprocessors:        []Preprocess_Hook,
	cursor:               _Wave_Cursor,
}

@(private = "file", require_results)
_run_preprocessors :: proc(
	legacy_proc: Preprocess_File_Proc,
	legacy_ud: rawptr,
	hooks: []Preprocess_Hook,
	path: string,
	raw_text: string,
	source_id: sp.Source_Id,
	worker_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
) -> Preprocess_File_Result {
	if legacy_proc != nil {
		pp := legacy_proc(legacy_ud, path, raw_text, source_id, worker_arena, diags)
		if pp.handled {
			return pp
		}
	}
	for h in hooks {
		if h.proc_ == nil {
			continue
		}
		pp := h.proc_(h.user_data, path, raw_text, source_id, worker_arena, diags)
		if pp.handled {
			return pp
		}
	}
	return {}
}

@(private = "file")
_Wave_Worker_Slot :: struct #align(64) {
	shared: ^_Wave_Shared,
	arena:  ^arena.Arena,
	diags:  diag.Diag_Bag,
	alloc:  mem.Allocator,
}
#assert(align_of(_Wave_Worker_Slot) == 64)

@(private = "file")
_wave_parse_worker :: proc(data: rawptr) {
	slot := (^_Wave_Worker_Slot)(data)
	sh := slot.shared
	for {
		k := sync.atomic_add(&sh.cursor.next, 1)
		if k >= sh.wave_len {
			break
		}
		pf := &sh.files[sh.wave_start + k]
		pf.parsed_in_wave = true

		text, read_ok := _fs_read_file(sh.fs, pf.path, slot.arena)
		if !read_ok {
			pf.read_ok = false
			continue
		}

		is_json := false
		desc: source.Source_Descriptor
		pp_handled := false
		if sh.preprocess_file != nil || len(sh.preprocessors) > 0 {
			pp := _run_preprocessors(
				sh.preprocess_file,
				sh.preprocess_user_data,
				sh.preprocessors,
				pf.path,
				text,
				pf.assigned_sid,
				slot.arena,
				&slot.diags,
			)
			if pp.handled {
				pp_handled = true
				pf.user_data = pp.user_data
				pf.user_data_host = pp.desc.host
				if pp.failed {
					pf.read_ok = false
					pf.preprocess_failed = true
					continue
				}
				text = pp.virtual_text
				desc = pp.desc
			}
		}
		if !pp_handled {
			is_json = _ends_with_ascii_ci(pf.path, ".json")
			desc_ok: bool
			desc, desc_ok = source.descriptor_from_path(pf.path)
			if !desc_ok {
				desc = source.descriptor_ts(.Unambiguous)
			}
		}

		sf_val, sf_err := source.from_string(pf.assigned_sid, pf.path, text, desc)
		if sf_err != nil {
			pf.read_ok = false
			pf.file_too_large = true
			continue
		}

		sf_ptr, sf_alloc_err := arena.alloc_clone(slot.arena, sf_val)
		if sf_alloc_err != nil || sf_ptr == nil {
			pf.read_ok = false
			continue
		}

		pf.read_ok = true
		pf.sf = sf_ptr
		pf.is_declaration_file = source.descriptor_is_dts(desc)
		if is_json {
			if synth_text, synth_ok := _synthesize_json_module_dts(text, slot.arena, slot.alloc); synth_ok {
				synth_desc := source.descriptor_dts(.Module)
				if synth_sf_val, synth_sf_err := source.from_string(pf.assigned_sid, pf.path, synth_text, synth_desc); synth_sf_err == nil {
					if synth_sf_ptr, alloc_err := arena.alloc_clone(slot.arena, synth_sf_val); alloc_err == nil && synth_sf_ptr != nil {
						parse_res := parser.parse(slot.arena, synth_sf_ptr, nil, parser.Parse_Options{
							recovery_mode = .Sync_Statements,
						})
						pf.sf = synth_sf_ptr
						pf.prog = parse_res.program
						pf.module_record = parse_res.module_record
						pf.has_module_record = parse_res.has_module_record
						pf.is_declaration_file = true
					}
				}
			}
			continue
		}

		parse_res := parser.parse(slot.arena, sf_ptr, &slot.diags, parser.Parse_Options{
			recovery_mode = .Sync_Statements,
		})
		pf.prog = parse_res.program
		pf.module_record = parse_res.module_record
		pf.has_module_record = parse_res.has_module_record
	}
}

@(private = "file")
_JSON_TYPE_MAX_DEPTH :: 64

@(private = "file", require_results)
_is_valid_ts_export_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || s == "default" || s == "__mimir_json_default" {
		return false
	}
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_' || c0 == '$') {
		return false
	}
	for i in 1 ..< len(s) {
		ch := s[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '$') {
			return false
		}
	}
	switch s {
	case "break", "case", "catch", "class", "const", "continue", "debugger", "delete",
	     "do", "else", "enum", "export", "extends", "false", "finally", "for", "function",
	     "if", "import", "in", "instanceof", "new", "null", "return", "super", "switch",
	     "this", "throw", "true", "try", "typeof", "var", "void", "while", "with",
	     "yield", "let", "static", "implements", "interface", "package", "private",
	     "protected", "public", "await":
		return false
	}
	return true
}

@(private = "file")
_write_ts_quoted_key :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			strings.write_byte(b, ch)
		}
	}
	strings.write_byte(b, '"')
}

// Emit widened TypeScript type syntax for a JSON value (matching `tsgo` `getTypeOfJsonValue`).
@(private = "file")
_write_json_value_type :: proc(b: ^strings.Builder, v: json.Value, tmp_alloc: mem.Allocator, depth: int) {
	if depth >= _JSON_TYPE_MAX_DEPTH {
		strings.write_string(b, "any")
		return
	}
	switch val in v {
	case nil, json.Null:
		strings.write_string(b, "null")
	case json.Integer, json.Float:
		strings.write_string(b, "number")
	case json.Boolean:
		strings.write_string(b, "boolean")
	case json.String:
		strings.write_string(b, "string")
	case json.Array:
		if len(val) == 0 {
			strings.write_string(b, "never[]")
			return
		}
		seen_null := false
		seen_num := false
		seen_bool := false
		seen_str := false
		complex_types, ct_err := make([dynamic]string, 0, 4, tmp_alloc)
		defer if ct_err == nil {
			for ct_s in complex_types {
				delete(ct_s, tmp_alloc)
			}
			delete(complex_types)
		}
		for elem in val {
			switch _ in elem {
			case nil, json.Null:
				seen_null = true
			case json.Integer, json.Float:
				seen_num = true
			case json.Boolean:
				seen_bool = true
			case json.String:
				seen_str = true
			case json.Array, json.Object:
				if ct_err == nil && len(complex_types) < 32 {
					eb, eb_err := strings.builder_make(0, 64, tmp_alloc)
					if eb_err == nil {
						_write_json_value_type(&eb, elem, tmp_alloc, depth + 1)
						es := strings.to_string(eb)
						dup := false
						for prev in complex_types {
							if prev == es {
								dup = true
								break
							}
						}
						if dup {
							strings.builder_destroy(&eb)
						} else {
							_, _ = append(&complex_types, es)
						}
					}
				}
			}
		}
		total_parts := (1 if seen_str else 0) + (1 if seen_num else 0) + (1 if seen_bool else 0) + (1 if seen_null else 0) + len(complex_types)
		if total_parts == 0 {
			strings.write_string(b, "never[]")
			return
		}
		need_parens := total_parts > 1
		if need_parens {
			strings.write_byte(b, '(')
		}
		wrote := false
		if seen_str {
			strings.write_string(b, "string")
			wrote = true
		}
		if seen_num {
			if wrote {
				strings.write_string(b, " | ")
			}
			strings.write_string(b, "number")
			wrote = true
		}
		if seen_bool {
			if wrote {
				strings.write_string(b, " | ")
			}
			strings.write_string(b, "boolean")
			wrote = true
		}
		if seen_null {
			if wrote {
				strings.write_string(b, " | ")
			}
			strings.write_string(b, "null")
			wrote = true
		}
		for cs in complex_types {
			if wrote {
				strings.write_string(b, " | ")
			}
			strings.write_string(b, cs)
			wrote = true
		}
		if need_parens {
			strings.write_byte(b, ')')
		}
		strings.write_string(b, "[]")
	case json.Object:
		if len(val) == 0 {
			strings.write_string(b, "{}")
			return
		}
		keys, k_err := make([]string, len(val), tmp_alloc)
		if k_err != nil {
			strings.write_string(b, "{}")
			return
		}
		defer delete(keys, tmp_alloc)
		ki := 0
		for k in val {
			keys[ki] = k
			ki += 1
		}
		slice.sort(keys)
		strings.write_string(b, "{ ")
		for k, idx in keys {
			if idx > 0 {
				strings.write_string(b, "; ")
			}
			_write_ts_quoted_key(b, k)
			strings.write_string(b, ": ")
			_write_json_value_type(b, val[k], tmp_alloc, depth + 1)
		}
		strings.write_string(b, " }")
	}
}

// Synthesize a structural `.d.ts` module declaration for a `.json` file (`resolveJsonModule`).
@(private = "file", require_results)
_synthesize_json_module_dts :: proc(
	raw_json: string,
	out_arena: ^arena.Arena,
	tmp_alloc: mem.Allocator,
) -> (string, bool) {
	val, jerr := json.parse_string(raw_json, .JSON, false, tmp_alloc)
	if jerr != nil {
		return "", false
	}
	defer json.destroy_value(val, tmp_alloc)

	b, b_err := strings.builder_make(0, 256, tmp_alloc)
	if b_err != nil {
		return "", false
	}
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "declare const __mimir_json_default: ")
	_write_json_value_type(&b, val, tmp_alloc, 0)
	strings.write_string(&b, ";\nexport default __mimir_json_default;\n")

	if obj, is_obj := val.(json.Object); is_obj && len(obj) > 0 {
		keys, k_err := make([]string, len(obj), tmp_alloc)
		if k_err == nil {
			defer delete(keys, tmp_alloc)
			ki := 0
			for k in obj {
				keys[ki] = k
				ki += 1
			}
			slice.sort(keys)
			for k in keys {
				if !_is_valid_ts_export_ident(k) {
					continue
				}
				strings.write_string(&b, "export declare const ")
				strings.write_string(&b, k)
				strings.write_string(&b, ": ")
				_write_json_value_type(&b, obj[k], tmp_alloc, 1)
				strings.write_string(&b, ";\n")
			}
		}
	}

	s := strings.to_string(b)
	cloned, a_err := arena.alloc_string(out_arena, s)
	if a_err != nil {
		return "", false
	}
	return cloned, true
}

@(private = "file")
_Bg_Lib_Task :: struct {
	cache: ^libs.Lib_Cache,
	opts:  ^tsconfig.Compiler_Options,
	diags: diag.Diag_Bag,
	alloc: mem.Allocator,
}

@(private = "file")
_bg_lib_preload_worker :: proc(data: rawptr) {
	task := (^_Bg_Lib_Task)(data)
	ls := libs.cache_load_for_options(task.cache, task.opts, task.alloc, &task.diags)
	libs.lib_set_destroy(&ls, task.alloc)
}

@(private = "file")
_File_Mod_Req :: struct {
	specifier:   string,
	span:        sp.Span,
	import_kind: resolver.Import_Kind,
	allow_json:  bool,
}

@(private = "file")
_Extra_Lib_Ref :: struct {
	name:      string,
	canonical: string,
	is_known:  bool,
	span:      sp.Span,
	source_id: sp.Source_Id,
}

@(private = "file", require_results)
_load_files_internal :: proc(
	root_paths: []string,
	cfg: Load_Config,
	vfs_lib_reader: libs.Lib_Reader,
	vfs_lib_ud: rawptr,
	allocator: mem.Allocator,
) -> (
	^Program,
	bool,
) {
	p, p_err := new(Program, allocator)
	if p_err != .None || p == nil {
		return nil, false
	}
	p.allocator = allocator

	use_huge_pages := len(root_paths) >= 32
	prog_arena_opts := arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
	}
	if use_huge_pages {
		prog_arena_opts.reserve_size = 16 * mem.Megabyte
		prog_arena_opts.commit_size = 256 * mem.Kilobyte
		prog_arena_opts.advise_huge_pages = true
	}
	if a_err := arena.init(&p.arena, prog_arena_opts); a_err != nil {
		free(p, allocator)
		return nil, false
	}

	if d_err := diag.bag_init(&p.diags, {}, allocator); d_err != .None {
		arena.destroy(&p.arena)
		free(p, allocator)
		return nil, false
	}

	// Copy/default compiler options into p.arena so Program is self-contained.
	cfg_opts := cfg.options
	if _options_is_zero(&cfg_opts) {
		p.options = tsconfig.default_compiler_options()
	} else {
		p.options = _clone_compiler_options(&p.arena, &cfg_opts)
	}

	binder_opts := binder.Program_Binder_Options{
		always_strict           = p.options.always_strict,
		allow_synthetic_default = p.options.es_module_interop || p.options.allow_synthetic_default_imports ||
			(p.options.module == .CommonJS && .Es_Module_Interop not_in p.options.present && .Allow_Synthetic_Default_Imports not_in p.options.present),
		es_module_interop       = p.options.es_module_interop || p.options.allow_synthetic_default_imports,
	}
	if use_huge_pages {
		binder_opts.reserve_size = 32 * mem.Megabyte
		binder_opts.commit_size = 2 * mem.Megabyte
		binder_opts.advise_huge_pages = true
	}
	if b_err := binder.program_binder_init(&p.pb, &p.diags, allocator, binder_opts); b_err != nil {
		diag.bag_destroy(&p.diags)
		arena.destroy(&p.arena)
		free(p, allocator)
		return nil, false
	}

	files_arr, f_err := make([dynamic]Program_File_Meta, 0, max(16, len(root_paths) * 2), allocator)
	if f_err != .None {
		program_destroy(p)
		return nil, false
	}
	p.files = files_arr

	path_map, m_err := make(map[string]binder.File_Id, max(32, len(root_paths) * 2), allocator)
	if m_err != .None {
		program_destroy(p)
		return nil, false
	}
	p.path_to_file = path_map

	// Resolve filesystem hooks (default to OS disk hooks).
	using_os_fs := cfg.fs.file_exists == nil && cfg.fs.read_file == nil
	fs := cfg.fs
	if using_os_fs {
		fs = resolver.os_fs_hooks()
	}

	// Determine canonical base directory.
	base_dir := ""
	if len(cfg.base_dir) > 0 {
		base_dir = _norm_owned(&p.arena, cfg.base_dir)
	} else if len(root_paths) > 0 {
		first_norm := _norm_owned(&p.arena, root_paths[0])
		base_dir = resolver.dirname(first_norm)
	}
	if len(base_dir) == 0 {
		base_dir = "."
	}

	// Snapshot-scoped positive path/dir cache for OS FS resolution (single-threaded resolver only).
	// Populated strictly from confirmed existing files/dirs during this load pass.
	snap_cache: _Snapshot_FS_Cache
	has_snap_cache := false
	if using_os_fs {
		if _snapshot_cache_init(&snap_cache, fs, &p.arena, max(32, len(root_paths) * 2), allocator) == .None {
			has_snap_cache = true
		}
	}
	defer if has_snap_cache {
		_snapshot_cache_destroy(&snap_cache)
	}

	resolve_fs := _snapshot_fs_hooks(&snap_cache) if has_snap_cache else fs
	resolve_opts := resolve_options_from_tsconfig(&p.options, base_dir, nil, arena.allocator(&p.arena))
	resolve_opts.extra_source_extensions = _clone_string_slice(&p.arena, cfg.extra_source_extensions)
	res: resolver.Resolver
	resolver.resolver_init(&res, &p.arena, resolve_fs, resolve_opts)
	defer resolver.resolver_destroy(&res)

	// --- Phase A: Discover & Parse User / Imported / Type_Def Files (Deterministic BFS) ---

	pending_files, pf_err := make([dynamic]_Pending_User_File, 0, max(16, len(root_paths) * 2), allocator)
	if pf_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer {
		for &pf in pending_files {
			delete(pf.edges)
			delete(pf.unresolved)
		}
		delete(pending_files)
	}

	user_path_to_idx, up_err := make(map[string]int, max(32, len(root_paths) * 2), allocator)
	if up_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer delete(user_path_to_idx)

	root_user_indices, ri_err := make([dynamic]int, 0, len(root_paths), allocator)
	if ri_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer delete(root_user_indices)

	extra_ref_libs, el_err := make([dynamic]_Extra_Lib_Ref, 0, 8, allocator)
	if el_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer delete(extra_ref_libs)

	// Enqueue root paths in caller order.
	for rp in root_paths {
		if len(rp) == 0 {
			continue
		}
		norm_rp := _resolve_root_path(&p.arena, base_dir, rp)
		idx, is_new := _enqueue_user_file(&pending_files, &user_path_to_idx, norm_rp, .Root, _is_in_node_modules(norm_rp), allocator)
		if idx >= 0 {
			if is_new {
				_, _ = append(&root_user_indices, idx)
			} else {
				// Promote to Root if seen earlier, avoiding duplicate root_file_ids.
				pending_files[idx].kind = .Root
			}
		}
	}

	// Enqueue project ambient `.d.ts` files (`extra_ambient_paths` + optional `discover_ambient_dts`)
	// as `.Type_Def` so scoped checks still resolve `declare global` / `declare module` / triple-slash types
	// without duplicating explicit roots or polluting `root_file_ids`.
	for ap in cfg.extra_ambient_paths {
		if len(ap) == 0 {
			continue
		}
		norm_ap := _resolve_root_path(&p.arena, base_dir, ap)
		_, _ = _enqueue_user_file(&pending_files, &user_path_to_idx, norm_ap, .Type_Def, _is_in_node_modules(norm_ap), allocator)
	}
	if cfg.discover_ambient_dts && using_os_fs && len(base_dir) > 0 {
		disc_amb := program_discover_ambient_dts_in_dir(&p.arena, base_dir, allocator)
		for ap in disc_amb {
			_, _ = _enqueue_user_file(&pending_files, &user_path_to_idx, ap, .Type_Def, _is_in_node_modules(ap), allocator)
		}
	}

	// Enqueue explicit `compilerOptions.types` entries, or auto-discover visible `@types/*`
	// packages from `typeRoots` / ancestor `node_modules/@types` when `types` is omitted.
	if tsconfig.has_explicit_types(&p.options) {
		if len(p.options.types) > 0 {
			types_anchor := _join_norm_arena(&p.arena, base_dir, "__tsconfig_types__.ts")
			for tname in p.options.types {
				if len(tname) == 0 {
					continue
				}
				rm := resolver.resolve_type_reference_directive(&res, tname, types_anchor)
				if !resolver.resolved_is_found(rm) && strings.index_byte(tname, '/') >= 0 {
					rm = resolver.resolve_module(&res, types_anchor, tname, .Type_Import)
				}
				if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
					target_path := _norm_owned(&p.arena, rm.resolved_path)
					_, _ = _enqueue_user_file(
						&pending_files,
						&user_path_to_idx,
						target_path,
						.Type_Def,
						rm.is_external_library || _is_in_node_modules(target_path),
						allocator,
					)
				} else if cfg.emit_unresolved_module_diags {
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = sp.SPAN_EMPTY,
						source_id = sp.SOURCE_ID_NONE,
						code      = diag.DIAG_T_CANNOT_FIND_TYPE_DEF,
						severity  = .Error,
						tag       = "program.cannot_find_type_def",
						expected  = "type definition",
						found     = tname,
						hint      = "cannot find type definition file for compilerOptions.types entry",
					})
				}
			}
		}
	} else {
		_enqueue_auto_discovered_types(
			p,
			&res,
			fs,
			using_os_fs,
			base_dir,
			resolve_opts.type_roots,
			.Type_Roots in p.options.present,
			&pending_files,
			&user_path_to_idx,
			allocator,
		)
	}

	next_source_id := u32(sp.SOURCE_ID_FIRST)
	saw_no_default_lib := false

	// Scratch slice for sorting per-file module requests deterministically.
	file_reqs, fr_err := make([dynamic]_File_Mod_Req, 0, 16, allocator)
	if fr_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer delete(file_reqs)

	// Safe parallel FS detection: OS default hooks (`user_data == nil`) or our read-only Memory VFS.
	can_parallel_fs := (fs.user_data == nil) || (fs.read_file == _mem_vfs_read_file)

	// Overlap cold `lib.*.d.ts` disk/embedded read+parse on a background thread while parsing user files!
	use_embedded := cfg.use_embedded_libs && vfs_lib_reader == nil
	bg_lib_task: _Bg_Lib_Task
	bg_lib_thread: ^thread.Thread
	bg_lib_started := false
	if cfg.lib_cache == nil && !p.options.no_lib && (len(cfg.lib_dir) > 0 || use_embedded) && can_parallel_fs && len(pending_files) >= 4 {
		cache_opts := libs.Lib_Cache_Options{
			lib_dir           = cfg.lib_dir,
			reader            = vfs_lib_reader,
			user_data         = vfs_lib_ud,
			use_embedded_libs = use_embedded,
			lazy_dts_bodies   = true,
		}
		if c_err := libs.cache_init(&p.owned_lib_cache, cache_opts, allocator); c_err == nil {
			p.has_owned_lib_cache = true
			if diag.bag_init(&bg_lib_task.diags, diag.Bag_Options{unlimited = true}, allocator) == .None {
				bg_lib_task.cache = &p.owned_lib_cache
				bg_lib_task.opts = &p.options
				bg_lib_task.alloc = allocator
				bg_lib_thread = thread.create_and_start_with_data(&bg_lib_task, _bg_lib_preload_worker)
				if bg_lib_thread != nil {
					bg_lib_started = true
				} else {
					diag.bag_destroy(&bg_lib_task.diags)
				}
			}
		}
	}
	defer if bg_lib_started {
		if bg_lib_thread != nil {
			thread.join(bg_lib_thread)
			thread.destroy(bg_lib_thread)
			bg_lib_thread = nil
		}
		diag.bag_destroy(&bg_lib_task.diags)
	}

	// Wave-parallel BFS: pre-parse large waves concurrently across per-worker arenas, then
	// run deterministic module resolution to discover the next wave.
	tsconfig_jsx_anchor := ""
	for wave_start := 0; wave_start < len(pending_files); {
		wave_end := len(pending_files)
		wave_len := wave_end - wave_start

		if can_parallel_fs && wave_len >= 16 {
			MAX_PARSE_WORKERS :: 8
			cores := os.get_processor_core_count()
			if cores <= 0 {
				cores = 4
			}
			// Reserve 1 core on <=4-core machines for concurrent lib pre-loading; cap at 8 workers to keep RSS lean.
			max_w := 3 if (bg_lib_started && cores <= 4) else min(cores, MAX_PARSE_WORKERS)
			w_count := clamp(min(max_w, wave_len / 8), 1, MAX_PARSE_WORKERS)
			if w_count >= 2 {
				// Assign deterministic Source_Ids upfront before workers start.
				for k in 0 ..< wave_len {
					pending_files[wave_start + k].assigned_sid = sp.Source_Id(next_source_id)
					next_source_id += 1
				}

				// Ensure `p.parse_arenas` has `w_count` persistent worker arenas (using `allocator`).
				// Pre-allocate full capacity (`max_w`) up front so later waves never reallocate the backing array.
				if p.parse_arenas.allocator.procedure == nil {
					p.parse_arenas, _ = make([dynamic]_Worker_Arena, 0, max_w, allocator)
				}
				for len(p.parse_arenas) < w_count {
					pa: arena.Arena
					pa_opts := arena.Arena_Options{
						mode         = .Growing_VM,
						reserve_size = 2 * mem.Megabyte,
					}
					if use_huge_pages || wave_len >= 32 {
						pa_opts.reserve_size = 16 * mem.Megabyte
						pa_opts.commit_size = 256 * mem.Kilobyte
						pa_opts.advise_huge_pages = true
					}
					if arena.init(&pa, pa_opts) != nil {
						break
					}
					_, _ = append(&p.parse_arenas, pa)
				}
				actual_w := min(w_count, len(p.parse_arenas))
				if actual_w >= 2 {
					w_shared := _Wave_Shared{
						files                = pending_files[:],
						wave_start           = wave_start,
						wave_len             = wave_len,
						fs                   = fs,
						preprocess_file      = cfg.preprocess_file,
						preprocess_user_data = cfg.preprocess_user_data,
						preprocessors        = cfg.preprocessors,
					}
					slots: [MAX_PARSE_WORKERS]_Wave_Worker_Slot
					threads: [MAX_PARSE_WORKERS - 1]^thread.Thread
					for wi in 0 ..< actual_w {
						slots[wi].shared = &w_shared
						slots[wi].arena = &p.parse_arenas[wi]
						slots[wi].alloc = allocator
						_ = diag.bag_init(&slots[wi].diags, diag.Bag_Options{unlimited = true}, allocator)
					}
					for wi in 1 ..< actual_w {
						threads[wi - 1] = thread.create_and_start_with_data(&slots[wi], _wave_parse_worker)
					}
					_wave_parse_worker(&slots[0])
					for wi in 1 ..< actual_w {
						if threads[wi - 1] != nil {
							thread.join(threads[wi - 1])
							thread.destroy(threads[wi - 1])
						}
					}
					for wi in 0 ..< actual_w {
						if len(slots[wi].diags.items) > 0 {
							_ = diag.bag_merge_cloned(&p.diags, &slots[wi].diags)
						}
						diag.bag_destroy(&slots[wi].diags)
					}
					if has_snap_cache {
						for k in wave_start ..< wave_end {
							if pending_files[k].read_ok || pending_files[k].preprocess_failed {
								_snapshot_cache_record_file(&snap_cache, pending_files[k].path)
							}
						}
					}
				}
			}
		}

		for idx := wave_start; idx < wave_end; idx += 1 {
			cur_path := pending_files[idx].path
			cur_kind := pending_files[idx].kind

			sid: sp.Source_Id
			sf_ptr: ^source.Source_File
			parsed_prog: ^ast.Program

			if pending_files[idx].parsed_in_wave {
				sid = pending_files[idx].assigned_sid
				if !pending_files[idx].read_ok {
					if pending_files[idx].preprocess_failed {
						// Preprocessor already recorded diagnostics into worker slot diags.
					} else if pending_files[idx].file_too_large {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = sp.SPAN_EMPTY,
							source_id = sid,
							code      = diag.DIAG_T_CANNOT_FIND_MODULE,
							severity  = .Error,
							tag       = "program.file_too_large",
							expected  = "source file within size limit",
							found     = cur_path,
						})
					} else if cur_kind == .Root {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = sp.SPAN_EMPTY,
							source_id = sp.SOURCE_ID_NONE,
							code      = diag.DIAG_T_CANNOT_FIND_MODULE,
							severity  = .Error,
							tag       = "program.file_not_found",
							expected  = "readable source file",
							found     = cur_path,
							hint      = "cannot read root source file",
						})
					}
					continue
				}
				sf_ptr = pending_files[idx].sf
				parsed_prog = pending_files[idx].prog
				if parsed_prog == nil {
					continue
				}
			} else {
				text, read_ok := _fs_read_file(fs, cur_path, &p.arena)
				if !read_ok {
					pending_files[idx].read_ok = false
					if cur_kind == .Root {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = sp.SPAN_EMPTY,
							source_id = sp.SOURCE_ID_NONE,
							code      = diag.DIAG_T_CANNOT_FIND_MODULE,
							severity  = .Error,
							tag       = "program.file_not_found",
							expected  = "readable source file",
							found     = cur_path,
							hint      = "cannot read root source file",
						})
					}
					continue
				}

				sid = sp.Source_Id(next_source_id)
				next_source_id += 1

				is_json := false
				desc: source.Source_Descriptor
				pp_handled := false
				if cfg.preprocess_file != nil || len(cfg.preprocessors) > 0 {
					pp := _run_preprocessors(
						cfg.preprocess_file,
						cfg.preprocess_user_data,
						cfg.preprocessors,
						cur_path,
						text,
						sid,
						&p.arena,
						&p.diags,
					)
					if pp.handled {
						pp_handled = true
						pending_files[idx].user_data = pp.user_data
						pending_files[idx].user_data_host = pp.desc.host
						if pp.failed {
							pending_files[idx].read_ok = false
							pending_files[idx].preprocess_failed = true
							if has_snap_cache {
								_snapshot_cache_record_file(&snap_cache, cur_path)
							}
							continue
						}
						text = pp.virtual_text
						desc = pp.desc
					}
				}
				if !pp_handled {
					is_json = _ends_with_ascii_ci(cur_path, ".json")
					desc_ok: bool
					desc, desc_ok = source.descriptor_from_path(cur_path)
					if !desc_ok {
						desc = source.descriptor_ts(.Unambiguous)
					}
				}

				sf_val, sf_err := source.from_string(sid, cur_path, text, desc)
				if sf_err != nil {
					pending_files[idx].read_ok = false
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = sp.SPAN_EMPTY,
						source_id = sid,
						code      = diag.DIAG_T_CANNOT_FIND_MODULE,
						severity  = .Error,
						tag       = "program.file_too_large",
						expected  = "source file within size limit",
						found     = cur_path,
					})
					continue
				}

				sf_cloned, sf_alloc_err := arena.alloc_clone(&p.arena, sf_val)
				if sf_alloc_err != nil || sf_cloned == nil {
					if bg_lib_thread != nil {
						thread.join(bg_lib_thread)
						thread.destroy(bg_lib_thread)
						bg_lib_thread = nil
					}
					program_destroy(p)
					return nil, false
				}
				sf_ptr = sf_cloned

				pending_files[idx].read_ok = true
				pending_files[idx].sf = sf_ptr
				pending_files[idx].is_declaration_file = source.descriptor_is_dts(desc)
				if has_snap_cache {
					_snapshot_cache_record_file(&snap_cache, cur_path)
				}

				// JSON modules are synthesized into structural `.d.ts` declarations matching TS `getTypeOfJsonValue`.
				if is_json {
					if synth_text, synth_ok := _synthesize_json_module_dts(text, &p.arena, allocator); synth_ok {
						synth_desc := source.descriptor_dts(.Module)
						if synth_sf_val, synth_sf_err := source.from_string(sid, cur_path, synth_text, synth_desc); synth_sf_err == nil {
							if synth_sf_ptr, alloc_err := arena.alloc_clone(&p.arena, synth_sf_val); alloc_err == nil && synth_sf_ptr != nil {
								parse_res := parser.parse(&p.arena, synth_sf_ptr, nil, parser.Parse_Options{
									recovery_mode = .Sync_Statements,
								})
								pending_files[idx].sf = synth_sf_ptr
								pending_files[idx].prog = parse_res.program
								pending_files[idx].module_record = parse_res.module_record
								pending_files[idx].has_module_record = parse_res.has_module_record
								pending_files[idx].is_declaration_file = true
							}
						}
					}
					continue
				}

				parse_res := parser.parse(&p.arena, sf_ptr, &p.diags, parser.Parse_Options{
					recovery_mode = .Sync_Statements,
				})
				parsed_prog = parse_res.program
				pending_files[idx].prog = parsed_prog
				pending_files[idx].module_record = parse_res.module_record
				pending_files[idx].has_module_record = parse_res.has_module_record
				if parsed_prog == nil {
					continue
				}
			}

			// 1. Scan leading triple-slash directives (`path`, `types`, `lib`, `no-default-lib`).
			ts_scan := resolver.scan_triple_slash_directives(&p.arena, parsed_prog, sf_ptr.text)
			if !pending_files[idx].is_declaration_file && !pending_files[idx].is_external_lib {
				_check_invalid_triple_slash_directives(p, sid, sf_ptr.text, ts_scan.directives)
			}
		if ts_scan.no_default_lib {
			saw_no_default_lib = true
		}

		for dir in ts_scan.directives {
			switch dir.kind {
			case .No_Default_Lib:
				saw_no_default_lib = true

			case .Lib:
				if len(dir.value) > 0 {
					canon, is_known := libs.canonical_lib_filename(dir.value)
					key := canon if is_known else dir.value
					dup := false
					for existing in extra_ref_libs {
						if existing.canonical == key {
							dup = true
							break
						}
					}
					if !dup {
						_, _ = append(&extra_ref_libs, _Extra_Lib_Ref{
							name      = dir.value,
							canonical = key,
							is_known  = is_known,
							span      = dir.value_span,
							source_id = sid,
						})
					}
				}

			case .Path:
				if len(dir.value) == 0 {
					continue
				}
				path_spec := dir.value
				// Normalize Windows backslashes (`/// <reference path="C:\a\b\c.ts" />`).
				if strings.contains_rune(path_spec, '\\') {
					norm_spec, _ := strings.replace_all(path_spec, "\\", "/", arena.allocator(&p.arena))
					if len(norm_spec) > 0 {
						path_spec = norm_spec
					}
				}
				is_abs_or_win_drive := len(path_spec) > 0 && path_spec[0] == '/' ||
					(len(path_spec) >= 3 && ((path_spec[0] >= 'A' && path_spec[0] <= 'Z') || (path_spec[0] >= 'a' && path_spec[0] <= 'z')) && path_spec[1] == ':' && path_spec[2] == '/')
				// Handle Windows drive-prefixed paths hosted under a POSIX base_dir (e.g. `<base_dir>/C:/a/b/c.ts`).
				// Check `user_path_to_idx[cand]` and `<base_dir>/<path_spec>` BEFORE CWD-relative `file_exists(cand)`
				// so a Windows drive path like `C:/a/b/c.ts` never enqueues a duplicate copy alongside `<base_dir>/C:/a/b/c.ts`.
				resolved_direct := ""
				if is_abs_or_win_drive {
					cand := _norm_owned(&p.arena, path_spec)
					if _, exists := user_path_to_idx[cand]; exists {
						resolved_direct = cand
					} else if len(base_dir) > 0 && path_spec[0] != '/' {
						if joined, j_err := arena.alloc_concat(&p.arena, base_dir, "/", path_spec); j_err == nil {
							jc := _norm_owned(&p.arena, joined)
							if _, j_exists := user_path_to_idx[jc]; j_exists || (resolve_fs.file_exists != nil && resolve_fs.file_exists(resolve_fs.user_data, jc)) {
								resolved_direct = jc
							}
						}
					}
					if len(resolved_direct) == 0 && resolve_fs.file_exists != nil && resolve_fs.file_exists(resolve_fs.user_data, cand) {
						resolved_direct = cand
					}
				}
				if len(resolved_direct) > 0 {
					if resolved_direct == cur_path {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = dir.value_span,
							source_id = sid,
							code      = diag.DIAG_T_CIRCULAR_BASE,
							severity  = .Error,
							tag       = "self_referencing_file",
							found     = dir.value,
						})
						continue
					}
					_, _ = _enqueue_user_file(
						&pending_files,
						&user_path_to_idx,
						resolved_direct,
						.Imported,
						_is_in_node_modules(resolved_direct),
						allocator,
					)
					continue
				}
				if !is_abs_or_win_drive {
					// Triple-slash `<reference path="..." />` targets an exact file path relative
					// to the referencing file (e.g. `f.d.ts` next to `f.ts`) BEFORE module resolution.
					cur_dir := _path_parent_dir(cur_path)
					if len(cur_dir) > 0 {
						if exact_raw, c_err := arena.alloc_concat(&p.arena, cur_dir, "/", path_spec); c_err == nil {
							exact_norm := _norm_owned(&p.arena, exact_raw)
							if _, in_idx := user_path_to_idx[exact_norm]; in_idx || (resolve_fs.file_exists != nil && resolve_fs.file_exists(resolve_fs.user_data, exact_norm)) {
								if exact_norm == cur_path {
									diag.bag_push(&p.diags, diag.Diagnostic{
										span      = dir.value_span,
										source_id = sid,
										code      = diag.DIAG_T_CIRCULAR_BASE,
										severity  = .Error,
										tag       = "self_referencing_file",
										found     = dir.value,
									})
									continue
								}
								_, _ = _enqueue_user_file(
									&pending_files,
									&user_path_to_idx,
									exact_norm,
									.Imported,
									_is_in_node_modules(exact_norm),
									allocator,
								)
								continue
							}
						}
					}
					if !resolver.is_relative_specifier(path_spec) {
						prefixed, p_cat_err := arena.alloc_concat(&p.arena, "./", path_spec)
						if p_cat_err == nil {
							path_spec = prefixed
						}
					}
				}
				rm := resolver.resolve_module(&res, cur_path, path_spec, .Triple_Slash_Path)
				if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
					target_path := _norm_owned(&p.arena, rm.resolved_path)
					if target_path == cur_path {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = dir.value_span,
							source_id = sid,
							code      = diag.DIAG_T_CIRCULAR_BASE,
							severity  = .Error,
							tag       = "self_referencing_file",
							found     = dir.value,
						})
						continue
					}
					_, _ = _enqueue_user_file(
						&pending_files,
						&user_path_to_idx,
						target_path,
						.Imported,
						rm.is_external_library || _is_in_node_modules(target_path),
						allocator,
					)
				} else {
					_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
						specifier = dir.value,
						span      = dir.value_span,
						source_id = sid,
						kind      = .Triple_Slash_Path,
					})
				}

			case .Types:
				if len(dir.value) == 0 {
					continue
				}
				rm := resolver.resolve_type_reference_directive(&res, dir.value, cur_path)
				if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
					target_path := _norm_owned(&p.arena, rm.resolved_path)
					_, _ = _enqueue_user_file(
						&pending_files,
						&user_path_to_idx,
						target_path,
						.Type_Def,
						rm.is_external_library || _is_in_node_modules(target_path),
						allocator,
					)
				} else {
					_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
						specifier = dir.value,
						span      = dir.value_span,
						source_id = sid,
						kind      = .Triple_Slash_Types,
					})
				}
			}
		}

		// 2. Collect static imports/re-exports, `import x = require(...)`, and static dynamic `import("...")`.
		clear(&file_reqs)
		if pending_files[idx].has_module_record {
			mr := &pending_files[idx].module_record

			for ie in mr.ts_import_equals {
				if ie.is_external_module {
					ik := resolver.Import_Kind.Type_Import if ie.is_type else .CJS_Require
					if len(ie.module_request) == 0 {
						_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
							specifier = "",
							span      = ie.module_request_span,
							source_id = sid,
							kind      = ik,
						})
					} else {
						_, _ = append(&file_reqs, _File_Mod_Req{
							specifier   = string(ie.module_request),
							span        = ie.module_request_span,
							import_kind = ik,
						})
					}
				}
			}

			for spec, list in mr.requested_modules {
				if len(spec) == 0 {
					for req in list {
						ik := resolver.Import_Kind.Type_Import if req.is_type else .ESM_Import
						_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
							specifier = "",
							span      = req.span,
							source_id = sid,
							kind      = ik,
						})
					}
					continue
				}
				for req in list {
					// Skip duplicates already added from `ts_import_equals`.
					already := false
					for ie in mr.ts_import_equals {
						if ie.is_external_module && string(ie.module_request) == spec && ie.module_request_span == req.span {
							already = true
							break
						}
					}
					if already {
						continue
					}
					ik := resolver.Import_Kind.Type_Import if req.is_type else .ESM_Import
					// Under Node16/NodeNext, static imports in a CJS-format file compile to `require(...)`
					// and follow CommonJS module resolution (allowing extensionless relative specifiers).
					if !req.is_type && (p.options.module == .Node16 || p.options.module == .NodeNext) && !_compute_file_is_esm_format(&res, cur_path, p.options.module) {
						ik = .CJS_Require
					}
					_, _ = append(&file_reqs, _File_Mod_Req{
						specifier   = spec,
						span        = req.span,
						import_kind = ik,
						allow_json  = _has_json_import_attr(req.attributes),
					})
				}
			}

			for di in mr.dynamic_imports {
				if di.is_static_specifier && len(di.specifier) > 0 {
					dspan := di.expr_span if sp.is_valid(di.expr_span) else di.span
					_, _ = append(&file_reqs, _File_Mod_Req{
						specifier   = string(di.specifier),
						span        = dspan,
						import_kind = .Dynamic_Import,
					})
				}
			}
		}

		// 2b. Collect `import("./mod").Type` / `typeof import("./mod").val` specifiers
		//     (fast-path gated by `present_kinds`: zero overhead when absent).
		if .Ts_Import_Type in parsed_prog.present_kinds {
			_collect_import_type_reqs(parsed_prog, &file_reqs, allocator)
		}

		// Sort module requests deterministically by source span before resolving & enqueuing.
		if len(file_reqs) > 1 {
			slice.sort_by(file_reqs[:], _mod_req_less)
		}

		for req in file_reqs {
			rm := resolver.resolve_module_with_json(&res, cur_path, req.specifier, req.import_kind, req.allow_json)
			if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
				if cfg.emit_unresolved_module_diags &&
					!p.options.allow_arbitrary_extensions &&
					!pending_files[idx].is_declaration_file &&
					!(p.options.skip_lib_check && pending_files[idx].is_external_lib) &&
					rm.kind == .Source_DTS &&
					rm.is_arbitrary_extension_substitution {
					// Defer until all ambient module declarations (e.g. `declare module '*.css' {}`)
					// are loaded so matching ambient modules take precedence over `--allowArbitraryExtensions`.
					_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
						specifier        = req.specifier,
						span             = req.span,
						source_id        = sid,
						kind             = req.import_kind,
						is_arbitrary_ext = true,
					})
				}
				target_path := _norm_owned(&p.arena, rm.resolved_path)
				target_idx, _ := _enqueue_user_file(
					&pending_files,
					&user_path_to_idx,
					target_path,
					.Imported,
					rm.is_external_library || _is_in_node_modules(target_path),
					allocator,
				)
				if target_idx >= 0 {
					_, _ = append(&pending_files[idx].edges, _Pending_Edge{
						specifier       = req.specifier,
						target_user_idx = target_idx,
					})
				}
			} else if rm.kind != .Ambient_Module {
				// Fallback: package self-reference whose `exports` target lies inside `outDir`/`declarationDir`
				// maps back to the corresponding project source file (`nodeNextPackageSelfNameWithOutDirDeclDir*`).
				if self_src, ok := _try_resolve_pkg_self_outdir_source(
					&p.arena,
					&p.options,
					&resolve_fs,
					&user_path_to_idx,
					cur_path,
					base_dir,
					req.specifier,
					allocator,
				); ok {
					target_idx, _ := _enqueue_user_file(
						&pending_files,
						&user_path_to_idx,
						self_src,
						.Imported,
						_is_in_node_modules(self_src),
						allocator,
					)
					if target_idx >= 0 {
						_, _ = append(&pending_files[idx].edges, _Pending_Edge{
							specifier       = req.specifier,
							target_user_idx = target_idx,
						})
						continue
					}
				}
				// Defer unresolved diagnostic until all files (and their ambient modules) are loaded.
				_, _ = append(&pending_files[idx].unresolved, _Pending_Unresolved{
					specifier = req.specifier,
					span      = req.span,
					source_id = sid,
					kind      = req.import_kind,
				})
			}
		}

		// 3. Wire physical module augmentations (`declare module "./target" { ... }`) and enqueue
		//    physical module targets referenced inside ambient `declare module "..." { export * from "..."; }` blocks.
		if .Ts_Module_Declaration in parsed_prog.present_kinds {
			is_ext_mod := _program_is_external_module(
				parsed_prog,
				sf_ptr.desc,
				pending_files[idx].has_module_record,
				&pending_files[idx].module_record,
			)
			for stmt in parsed_prog.body {
				md, is_md := stmt.(^ast.Ts_Module_Declaration)
				if !is_md || md == nil {
					continue
				}
				str_lit, is_str := md.name.(^ast.String_Literal)
				if !is_str || str_lit == nil || len(str_lit.value) == 0 {
					continue
				}
				if is_ext_mod {
					aug_spec := string(str_lit.value)
					rm := resolver.resolve_module(&res, cur_path, aug_spec, .Type_Import)
					if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
						target_path := _norm_owned(&p.arena, rm.resolved_path)
						target_idx, _ := _enqueue_user_file(
							&pending_files,
							&user_path_to_idx,
							target_path,
							.Imported,
							rm.is_external_library || _is_in_node_modules(target_path),
							allocator,
						)
						if target_idx >= 0 {
							_, _ = append(&pending_files[idx].edges, _Pending_Edge{
								specifier       = aug_spec,
								target_user_idx = target_idx,
							})
						}
					}
				}
				// Enqueue physical modules imported/re-exported inside `declare module "..." { ... }`.
				if mb, is_mb := md.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
					for inner_stmt in mb.body {
						inner_spec := ""
						inner_kind := resolver.Import_Kind.ESM_Import
						inner_allow_json := false
						#partial switch is in inner_stmt {
						case ^ast.Export_All_Declaration:
							if is != nil && is.source != nil && len(is.source.value) > 0 {
								inner_spec = string(is.source.value)
								inner_kind = .Type_Import if is.export_kind == .Type else .ESM_Import
								inner_allow_json = _with_clause_has_json_attr(is.with_clause)
							}
						case ^ast.Export_From_Declaration:
							if is != nil && is.source != nil && len(is.source.value) > 0 {
								inner_spec = string(is.source.value)
								inner_kind = .Type_Import if is.export_kind == .Type else .ESM_Import
								inner_allow_json = _with_clause_has_json_attr(is.with_clause)
							}
						case ^ast.Import_Declaration:
							if is != nil && is.source != nil && len(is.source.value) > 0 {
								inner_spec = string(is.source.value)
								inner_kind = .Type_Import if is.import_kind == .Type else .ESM_Import
								inner_allow_json = _with_clause_has_json_attr(is.with_clause)
							}
						case ^ast.Ts_Import_Equals_Declaration:
							if is != nil {
								if ext, is_ext := is.module_reference.(^ast.Ts_External_Module_Reference); is_ext && ext != nil && ext.expression != nil && len(ext.expression.value) > 0 {
									inner_spec = string(ext.expression.value)
									inner_kind = .Type_Import if is.import_kind == .Type else .CJS_Require
								}
							}
						}
						if len(inner_spec) == 0 {
							continue
						}
						rm := resolver.resolve_module_with_json(&res, cur_path, inner_spec, inner_kind, inner_allow_json)
						if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
							target_path := _norm_owned(&p.arena, rm.resolved_path)
							target_idx, _ := _enqueue_user_file(
								&pending_files,
								&user_path_to_idx,
								target_path,
								.Imported,
								rm.is_external_library || _is_in_node_modules(target_path),
								allocator,
							)
							if target_idx >= 0 {
								dup_edge := false
								for existing_edge in pending_files[idx].edges {
									if existing_edge.specifier == inner_spec && existing_edge.target_user_idx == target_idx {
										dup_edge = true
										break
									}
								}
								if !dup_edge {
									_, _ = append(&pending_files[idx].edges, _Pending_Edge{
										specifier       = inner_spec,
										target_user_idx = target_idx,
									})
								}
							}
						}
					}
				}
			}
		}
		// 3b. Extract JSX pragmas (`@jsx`, `@jsxFrag`, `@jsxImportSource`, `@jsxRuntime`) and
		//     resolve implicit `<base>/jsx-runtime` / `<base>/jsx-dev-runtime` for files with JSX nodes.
		if (parsed_prog.present_kinds & _JSX_AST_KINDS) != {} {
			pragmas := _extract_jsx_pragmas(&p.arena, parsed_prog, sf_ptr.text)
			pending_files[idx].jsx_pragmas = pragmas

			use_auto := false
			is_dev := false
			switch pragmas.jsx_runtime {
			case .Automatic:
				use_auto = true
				is_dev = (p.options.jsx == .React_JSX_Dev)
			case .Classic:
				use_auto = false
			case .None:
				if p.options.jsx == .React_JSX || p.options.jsx == .React_JSX_Dev {
					use_auto = true
					is_dev = (p.options.jsx == .React_JSX_Dev)
				} else if len(pragmas.jsx_import_source) > 0 || len(p.options.jsx_import_source) > 0 {
					use_auto = true
				}
			}

			if use_auto {
				from_pragma := len(pragmas.jsx_import_source) > 0
				from_tsconfig := !from_pragma && len(p.options.jsx_import_source) > 0
				base_src := pragmas.jsx_import_source
				if !from_pragma {
					base_src = p.options.jsx_import_source
				}
				if len(base_src) == 0 {
					base_src = "react"
				}
				trimmed_src := strings.trim_right(base_src, "/")
				suffix := "/jsx-dev-runtime" if is_dev else "/jsx-runtime"
				rt_spec, _ := arena.alloc_concat(&p.arena, trimmed_src, suffix)
				if len(rt_spec) > 0 {
					pending_files[idx].jsx_runtime_spec = rt_spec
					if len(tsconfig_jsx_anchor) == 0 && len(base_dir) > 0 {
						tsconfig_jsx_anchor = _join_norm_arena(&p.arena, base_dir, "__tsconfig_jsx__.ts")
					}
					rm: resolver.Resolved_Module
					if from_tsconfig && len(tsconfig_jsx_anchor) > 0 {
						rm = resolver.resolve_module(&res, tsconfig_jsx_anchor, rt_spec, .ESM_Import)
						if !resolver.resolved_is_found(rm) && !resolver.is_relative_specifier(rt_spec) {
							rm = resolver.resolve_module(&res, cur_path, rt_spec, .ESM_Import)
						}
					} else {
						rm = resolver.resolve_module(&res, cur_path, rt_spec, .ESM_Import)
						if !from_pragma && !resolver.resolved_is_found(rm) && len(tsconfig_jsx_anchor) > 0 && !resolver.is_relative_specifier(rt_spec) {
							rm = resolver.resolve_module(&res, tsconfig_jsx_anchor, rt_spec, .ESM_Import)
						}
					}
					if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
						target_path := _norm_owned(&p.arena, rm.resolved_path)
						target_idx, _ := _enqueue_user_file(
							&pending_files,
							&user_path_to_idx,
							target_path,
							.Imported,
							rm.is_external_library || _is_in_node_modules(target_path),
							allocator,
						)
						if target_idx >= 0 {
							pending_files[idx].jsx_runtime_idx = target_idx + 1
						}
					}
				}
			}
		}
		}
		wave_start = wave_end
	}

	// Trim unused tail pages from worker parse arenas now that parallel parsing has completed.
	for &pa in p.parse_arenas {
		_ = arena.trim(&pa)
	}

	// Join concurrent background lib pre-loader if started.
	if bg_lib_thread != nil {
		thread.join(bg_lib_thread)
		thread.destroy(bg_lib_thread)
		bg_lib_thread = nil
		if !saw_no_default_lib && len(bg_lib_task.diags.items) > 0 {
			_ = diag.bag_merge_cloned(&p.diags, &bg_lib_task.diags)
		}
	}

	// --- Phase B: Load Standard Libraries (Topological Order, ALWAYS Bound Before User Files) ---

	active_cache: ^libs.Lib_Cache
	if cfg.lib_cache != nil {
		active_cache = cfg.lib_cache
	} else if p.has_owned_lib_cache {
		active_cache = &p.owned_lib_cache
	} else {
		cache_opts := libs.Lib_Cache_Options{
			lib_dir           = cfg.lib_dir,
			reader            = vfs_lib_reader,
			user_data         = vfs_lib_ud,
			use_embedded_libs = use_embedded,
			lazy_dts_bodies   = true,
		}
		if c_err := libs.cache_init(&p.owned_lib_cache, cache_opts, allocator); c_err != nil {
			program_destroy(p)
			return nil, false
		}
		p.has_owned_lib_cache = true
		active_cache = &p.owned_lib_cache
	}

	lib_set := _load_program_libs(
		active_cache,
		&p.options,
		cfg.use_builtin_prelude,
		saw_no_default_lib,
		extra_ref_libs[:],
		&p.diags,
		allocator,
	)
	defer libs.lib_set_destroy(&lib_set, allocator)

	// --- Phase C: Bind Libs First, Then Extra Ambients, Then User Files, Wire Edges, and Link ---

	// Parse any caller-provided extra ambient `.d.ts` files into `p.arena` so their file/node
	// counts are included in `program_binder_reserve` and they are bound alongside libs before user files.
	extra_ambients: [dynamic]_Parsed_Ambient_File
	defer delete(extra_ambients)
	if len(cfg.extra_ambient_sources) > 0 {
		amb_arr, amb_err := make([dynamic]_Parsed_Ambient_File, 0, len(cfg.extra_ambient_sources), allocator)
		if amb_err != .None {
			program_destroy(p)
			return nil, false
		}
		extra_ambients = amb_arr

		for amb_src, amb_idx in cfg.extra_ambient_sources {
			amb_path := _norm_owned(&p.arena, amb_src.path)
			amb_text, t_err := arena.alloc_string(&p.arena, amb_src.content)
			if t_err != nil {
				program_destroy(p)
				return nil, false
			}
			amb_sid := sp.Source_Id(_EXTRA_AMBIENT_SOURCE_ID_BASE + u32(amb_idx))
			sf_val, sf_err := source.from_string(amb_sid, amb_path, amb_text, source.descriptor_dts(.Script))
			if sf_err != nil {
				continue
			}
			sf_ptr, sf_alloc_err := arena.alloc_clone(&p.arena, sf_val)
			if sf_alloc_err != nil || sf_ptr == nil {
				program_destroy(p)
				return nil, false
			}
			parse_res := parser.parse(&p.arena, sf_ptr, &p.diags, parser.Parse_Options{
				recovery_mode = .Sync_Statements,
			})
			_, _ = append(&extra_ambients, _Parsed_Ambient_File{
				path = amb_path,
				sf   = sf_ptr,
				prog = parse_res.program,
			})
		}
	}

	// Pre-reserve Program_Binder tables from exact parsed file/node/edge totals to avoid realloc churn.
	total_bind_files := 0
	total_bind_nodes := 0
	total_bind_edges := 0
	for unit in lib_set.units {
		if unit != nil {
			total_bind_files += 1
			if unit.program != nil {
				total_bind_nodes += int(unit.program.node_count)
			}
		}
	}
	for &amb in extra_ambients {
		total_bind_files += 1
		if amb.prog != nil {
			total_bind_nodes += int(amb.prog.node_count)
		}
	}
	for &pf in pending_files {
		if pf.read_ok {
			total_bind_files += 1
			if pf.prog != nil {
				total_bind_nodes += int(pf.prog.node_count)
			}
			total_bind_edges += len(pf.edges)
		}
	}
	_ = binder.program_binder_reserve(&p.pb, total_bind_files, total_bind_nodes, total_bind_edges)

	// 1. Bind lib files in deterministic topological order.
	for unit in lib_set.units {
		if unit == nil {
			continue
		}
		fid, add_err := binder.program_binder_add_file(&p.pb, &unit.sf, unit.program)
		if add_err != nil {
			program_destroy(p)
			return nil, false
		}
		norm_lib_path := _norm_owned(&p.arena, unit.sf.path)
		_, _ = append(&p.files, Program_File_Meta{
			file_id             = fid,
			path                = norm_lib_path,
			kind                = .Lib,
			is_external_lib     = true,
			is_declaration_file = true,
			sf                  = &unit.sf,
			prog                = unit.program,
		})
		p.path_to_file[norm_lib_path] = fid
	}

	// 1b. Bind caller-provided extra ambient `.d.ts` files before user files.
	for &amb in extra_ambients {
		fid, add_err := binder.program_binder_add_file(&p.pb, amb.sf, amb.prog)
		if add_err != nil {
			program_destroy(p)
			return nil, false
		}
		_, _ = append(&p.files, Program_File_Meta{
			file_id             = fid,
			path                = amb.path,
			kind                = .Lib,
			is_external_lib     = true,
			is_declaration_file = true,
			sf                  = amb.sf,
			prog                = amb.prog,
		})
		if len(amb.path) > 0 {
			p.path_to_file[amb.path] = fid
		}
	}

	// 2. Bind discovered user / imported / type-def files in deterministic BFS order.
	user_idx_to_file_id, uid_err := make([]binder.File_Id, len(pending_files), allocator)
	if uid_err != .None {
		program_destroy(p)
		return nil, false
	}
	defer delete(user_idx_to_file_id, allocator)

	for i in 0 ..< len(user_idx_to_file_id) {
		user_idx_to_file_id[i] = binder.FILE_ID_NONE
	}

	for &pf, i in pending_files {
		if !pf.read_ok {
			continue
		}
		fid, add_err := binder.program_binder_add_file(&p.pb, pf.sf, pf.prog)
		if add_err != nil {
			program_destroy(p)
			return nil, false
		}
		user_idx_to_file_id[i] = fid
		_, _ = append(&p.files, Program_File_Meta{
			file_id             = fid,
			path                = pf.path,
			kind                = pf.kind,
			is_external_lib     = pf.is_external_lib,
			is_declaration_file = pf.is_declaration_file,
			is_esm_format       = _compute_file_is_esm_format(&res, pf.path, p.options.module),
			user_data_host      = pf.user_data_host,
			sf                  = pf.sf,
			prog                = pf.prog,
			user_data           = pf.user_data,
			jsx_pragmas         = pf.jsx_pragmas,
			jsx_runtime_file_id = binder.FILE_ID_NONE,
			jsx_runtime_spec    = pf.jsx_runtime_spec,
		})
		p.path_to_file[pf.path] = fid
	}

	// Wire resolved implicit `jsx_runtime_file_id` onto each file's Program_File_Meta.
	for &pf, i in pending_files {
		from_fid := user_idx_to_file_id[i]
		if from_fid == binder.FILE_ID_NONE || pf.jsx_runtime_idx == 0 {
			continue
		}
		rt_fid := user_idx_to_file_id[pf.jsx_runtime_idx - 1]
		if rt_fid != binder.FILE_ID_NONE && int(from_fid) < len(p.files) {
			p.files[from_fid].jsx_runtime_file_id = rt_fid
		}
	}

	// Build frozen `root_file_ids` slice in `p.arena`.
	if len(root_user_indices) > 0 {
		valid_roots := 0
		for ridx in root_user_indices {
			if user_idx_to_file_id[ridx] != binder.FILE_ID_NONE {
				valid_roots += 1
			}
		}
		if valid_roots > 0 {
			roots_slice, rs_err := arena.alloc_slice(&p.arena, binder.File_Id, valid_roots)
			if rs_err == nil {
				w := 0
				for ridx in root_user_indices {
					fid := user_idx_to_file_id[ridx]
					if fid != binder.FILE_ID_NONE {
						roots_slice[w] = fid
						w += 1
					}
				}
				p.root_file_ids = roots_slice[:w]
			}
		}
	}

	// 3. Wire every directed module edge into Program_Binder.
	for &pf, i in pending_files {
		from_fid := user_idx_to_file_id[i]
		if from_fid == binder.FILE_ID_NONE {
			continue
		}
		for edge in pf.edges {
			to_fid := user_idx_to_file_id[edge.target_user_idx]
			if to_fid != binder.FILE_ID_NONE {
				if edge_err := binder.program_binder_set_module_edge(&p.pb, from_fid, edge.specifier, to_fid); edge_err != nil {
					program_destroy(p)
					return nil, false
				}
			}
		}
	}

	// 4. Link globals, `declare global`, ambient modules, and module augmentations.
	if link_err := binder.program_binder_link(&p.pb); link_err != nil {
		program_destroy(p)
		return nil, false
	}

	// 4b. Post-link cross-file binder validations (TS2440, TS2498, TS2318) and merged type-only
	//     import+local-value symbol fixup before freezing the Program_Binder.
	_post_link_validate_and_fixup(p, len(cfg.lib_dir) > 0 || vfs_lib_reader != nil)
	p.pb.frozen = true

	// --- Phase D: Collect Ambient Modules & Emit Final Unresolved Diagnostics ---

	amb_entries := binder.symbol_table_pool_entries(&p.pb.tables, p.pb.ambient_modules)
	if len(amb_entries) > 0 {
		amb_slice, as_err := arena.alloc_slice(&p.arena, string, len(amb_entries))
		if as_err == nil {
			w := 0
			for entry in amb_entries {
				spec_str := str.interner_str(&p.pb.interner, entry.key)
				if len(spec_str) == 0 {
					continue
				}
				cloned_spec, c_err := arena.alloc_string(&p.arena, spec_str)
				if c_err == nil {
					amb_slice[w] = cloned_spec
					w += 1
				}
			}
			p.ambient_modules = amb_slice[:w]
		}
	}

	if cfg.emit_unresolved_module_diags {
		for &pf in pending_files {
			if p.options.skip_lib_check && (pf.is_declaration_file || pf.is_external_lib) {
				continue
			}
			for u in pf.unresolved {
				if u.is_arbitrary_ext {
					if _, _, matched := program_match_ambient_module(p, u.specifier); matched {
						continue
					}
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = u.span,
						source_id = u.source_id,
						code      = diag.DIAG_T_CANNOT_FIND_MODULE,
						severity  = .Error,
						tag       = "program.allow_arbitrary_extensions_required",
						expected  = "--allowArbitraryExtensions",
						found     = u.specifier,
						hint      = "module was resolved to an arbitrary-extension declaration file, but '--allowArbitraryExtensions' is not set",
					})
					continue
				}

				if u.kind == .Triple_Slash_Types {
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = u.span,
						source_id = u.source_id,
						code      = diag.DIAG_T_CANNOT_FIND_TYPE_DEF,
						severity  = .Error,
						tag       = "program.cannot_find_type_def",
						expected  = "type definition",
						found     = u.specifier,
						hint      = "cannot find type definition file",
					})
					continue
				}

				if _, matched := resolver.match_ambient_module_patterns(p.ambient_modules, u.specifier); matched {
					continue
				}

				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = u.span,
					source_id = u.source_id,
					code      = diag.DIAG_T_CANNOT_FIND_MODULE,
					severity  = .Error,
					tag       = "program.cannot_find_module",
					expected  = "resolvable module",
					found     = u.specifier,
					hint      = "cannot find module or its corresponding type declarations",
				})
			}
		}
	}

	if p.options.skip_lib_check && len(p.diags.items) > 0 {
		_filter_skip_lib_check_diags(p, allocator)
	}
	if p.options.target < .ES2016 && len(p.diags.items) > 0 {
		_filter_pre_es2016_use_strict_param_diags(p)
	}
	if len(p.diags.items) > 0 {
		_filter_ts_ignore_program_diags(p)
	}

	diag.bag_sort_and_dedup(&p.diags)
	return p, !diag.bag_has_errors(&p.diags)
}

@(private = "file")
_post_link_validate_and_fixup :: proc(p: ^Program, has_lib_dir: bool) {
	if p == nil {
		return
	}
	pb := &p.pb
	allow_synth := p.options.es_module_interop || p.options.allow_synthetic_default_imports

	// 1. TS2318: Missing core global types when `--noLib` is explicitly active with a stdlib directory.
	if p.options.no_lib && has_lib_dir && len(p.root_file_ids) > 0 {
		CORE_GLOBAL_TYPES := [8]string{"Array", "Boolean", "Function", "IArguments", "Number", "Object", "RegExp", "String"}
		first_sid := sp.SOURCE_ID_NONE
		if m0, ok := program_file_by_id(p, p.root_file_ids[0]); ok && m0.sf != nil {
			first_sid = m0.sf.id
		}
		for gname in CORE_GLOBAL_TYPES {
			if !_pb_has_global_symbol(pb, gname) {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = sp.SPAN_EMPTY,
					source_id = first_sid,
					code      = diag.DIAG_T_CANNOT_FIND_NAME,
					severity  = .Error,
					tag       = "cannot_find_global_type",
					expected  = "global type",
					found     = gname,
				})
				break
			}
		}
	}

	check_feature_globals := has_lib_dir || !p.options.no_lib
	fixed_type_only_merge := false
	emitted_iterable_iter := false
	emitted_disposable := false
	emitted_async_disposable := false

	for &meta in p.files {
		if meta.kind == .Lib || meta.is_declaration_file || meta.is_external_lib || meta.prog == nil {
			continue
		}
		f := binder.get_file(pb, meta.file_id)
		if f == nil || f.program == nil {
			continue
		}
		src_id := meta.sf.id if meta.sf != nil else sp.SOURCE_ID_NONE

		// 2. TS2318 for feature-specific globals (generators -> IterableIterator/Generator; using -> Disposable).
		// Emit each missing global type at most once per program, matching `tsgo` TS2318.
		if check_feature_globals {
			if !emitted_iterable_iter && f.has_untyped_sync_generator && !_pb_has_global_symbol(pb, "Generator") && !_pb_has_global_symbol(pb, "IterableIterator") {
				emitted_iterable_iter = true
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = sp.SPAN_EMPTY,
					source_id = src_id,
					code      = diag.DIAG_T_CANNOT_FIND_NAME,
					severity  = .Error,
					tag       = "cannot_find_global_type",
					expected  = "global type",
					found     = "IterableIterator",
				})
			}
			if !emitted_disposable && f.has_using_decl && !_pb_has_global_symbol(pb, "Disposable") {
				emitted_disposable = true
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = sp.SPAN_EMPTY,
					source_id = src_id,
					code      = diag.DIAG_T_CANNOT_FIND_NAME,
					severity  = .Error,
					tag       = "cannot_find_global_type",
					expected  = "global type",
					found     = "Disposable",
				})
			}
			if f.has_await_using_decl {
				if !_pb_has_global_symbol(pb, "AsyncDisposable") {
					if !emitted_async_disposable {
						emitted_async_disposable = true
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = sp.SPAN_EMPTY,
							source_id = src_id,
							code      = diag.DIAG_T_CANNOT_FIND_NAME,
							severity  = .Error,
							tag       = "cannot_find_global_type",
							expected  = "global type",
							found     = "AsyncDisposable",
						})
					}
				} else if !emitted_disposable && !_pb_has_global_symbol(pb, "Disposable") {
					emitted_disposable = true
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = sp.SPAN_EMPTY,
						source_id = src_id,
						code      = diag.DIAG_T_CANNOT_FIND_NAME,
						severity  = .Error,
						tag       = "cannot_find_global_type",
						expected  = "global type",
						found     = "Disposable",
					})
				}
			}
		}

		// 3. TS2498: `export *` / `export * as ns` cannot target a module using `export =`.
		if .Export_All_Declaration in meta.prog.present_kinds {
			for stmt in meta.prog.body {
				ea, is_ea := stmt.(^ast.Export_All_Declaration)
				if !is_ea || ea == nil || ea.source == nil || len(ea.source.value) == 0 {
					continue
				}
				spec := string(ea.source.value)
				if _target_module_has_export_assignment(pb, meta.file_id, spec) {
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = ea.source.span,
						source_id = src_id,
						code      = diag.DIAG_T_INVALID_IMPORT_EXPORT,
						severity  = .Error,
						tag       = "export_star_on_export_assignment",
						expected  = "ES module",
						found     = spec,
					})
				}
			}
		}

		// 4. TS2440: Import declaration conflicts with merged local (or own exported) declaration, plus
		//    type-only import + local value merge fixup (`typeOnlyMerge1.ts`).
		if f.is_external_module && int(f.program.id) < len(f.node_locals) {
			locals_tbl := f.node_locals[f.program.id]
			mod_canon_id := binder.get_canonical_symbol(pb, f.module_symbol)
			mod_sym_ptr := binder.get_symbol(pb, mod_canon_id)
			mod_exp_tbl := mod_sym_ptr.exports if mod_sym_ptr != nil else binder.SYMBOL_TABLE_ID_NONE
			if locals_tbl != binder.SYMBOL_TABLE_ID_NONE {
				entries := binder.symbol_table_pool_entries(&pb.tables, locals_tbl)
				for entry in entries {
					sym_id := binder.get_canonical_symbol(pb, entry.sym)
					sym := binder.get_symbol(pb, sym_id)
					if sym == nil || (.Alias not_in sym.flags) {
						continue
					}
					info := binder.symbol_alias_info(pb, sym)
					if info == nil {
						continue
					}
					is_import_alias := info.kind == .Named_Import || info.kind == .Default_Import ||
						info.kind == .Namespace_Import || info.kind == .Require_Import || info.kind == .Entity_Import_Equals
					if !is_import_alias {
						continue
					}
					local_meanings := sym.flags & (binder.SYMBOL_VALUE_MASK | binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK)
					exp_local_meanings := binder.Check_Symbol_Flags{}
					if mod_exp_tbl != binder.SYMBOL_TABLE_ID_NONE && entry.key != str.ATOM_DEFAULT {
						if exp_id, has_exp := binder.symbol_table_pool_get(&pb.tables, mod_exp_tbl, entry.key); has_exp {
							exp_canon := binder.get_canonical_symbol(pb, exp_id)
							if exp_canon != sym_id {
								if esym := binder.get_symbol(pb, exp_canon); esym != nil &&
									binder.get_canonical_symbol(pb, esym.parent) == mod_canon_id &&
									(.Alias not_in esym.flags) {
									exp_local_meanings = esym.flags & (binder.SYMBOL_VALUE_MASK | binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK)
								}
							}
						}
					}
					combined_local := local_meanings | exp_local_meanings
					if combined_local == {} {
						continue
					}
					target_id, ok := binder.resolve_alias(pb, sym_id, allow_synth)
					if !ok || target_id == binder.SYMBOL_ID_NONE || target_id == sym_id {
						continue
					}
					target := binder.get_symbol(pb, target_id)
					if target == nil {
						continue
					}

					excluded := binder.Check_Symbol_Flags{}
					if (combined_local & binder.SYMBOL_VALUE_MASK) != {} {
						excluded |= binder.SYMBOL_VALUE_MASK
					}
					if (combined_local & binder.SYMBOL_TYPE_MASK) != {} {
						excluded |= binder.SYMBOL_TYPE_MASK
					}
					if (combined_local & binder.SYMBOL_NAMESPACE_MASK) != {} {
						excluded |= binder.SYMBOL_NAMESPACE_MASK
					}
					target_flags := target.flags
					if binder.symbol_is_type_only_alias(sym) {
						target_flags -= binder.SYMBOL_VALUE_MASK
					}
					if (target_flags & excluded) != {} {
						err_span := sp.SPAN_EMPTY
						if binder.symbol_has_decls(sym) && sym.first_decl.file == meta.file_id && int(sym.first_decl.node) < len(f.nodes) {
							err_span = ast.node_span(f.nodes[sym.first_decl.node])
						}
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = err_span,
							source_id = src_id,
							code      = diag.DIAG_T_DUPLICATE_IDENTIFIER,
							severity  = .Error,
							tag       = "import_conflicts_with_local",
							found     = str.interner_str(&pb.interner, sym.name),
						})
						continue
					}

					// Merged import + local value where the imported target provides no runtime value
					// (e.g. `import { A } from "./a"` where `a.ts` has `export type { A }` for `interface A {}`,
					// merged with local `const A = 0; export { A };`). Materialize the imported pure-type
					// meaning onto the local symbol and clear `.Alias`/`.Type_Only_Alias` so downstream
					// `export { A }` / `import { A }` resolves to the local runtime value without T3119 FP!
					if (local_meanings & binder.SYMBOL_VALUE_MASK) != {} &&
						(local_meanings & binder.SYMBOL_TYPE_MASK) == {} &&
						(binder.symbol_is_type_only_alias(sym) || (target.flags & binder.SYMBOL_VALUE_MASK) == {}) {
						sym.flags -= {.Alias, .Type_Only_Alias}
						sym.alias_idx = 0
						// Point `value_declaration` at the non-import local value declaration.
						it_val := binder.symbol_decl_iter(pb, sym)
						for ref in binder.symbol_decl_next(&it_val) {
							if ref.file == meta.file_id && int(ref.node) < len(f.nodes) {
								#partial switch _ in f.nodes[ref.node] {
								case ^ast.Import_Specifier, ^ast.Import_Default_Specifier, ^ast.Import_Namespace_Specifier, ^ast.Ts_Import_Equals_Declaration:
									continue
								case:
									sym.value_declaration = ref
								}
							}
						}
						// Carry over pure-type declarations (`interface` / `type`) so type references still resolve.
						pure_type := target.flags & {.Interface, .Type_Alias}
						if pure_type != {} {
							sym.flags |= pure_type
							if sym.members == binder.SYMBOL_TABLE_ID_NONE && target.members != binder.SYMBOL_TABLE_ID_NONE {
								sym.members = target.members
							}
							it_t := binder.symbol_decl_iter(pb, target)
							for tref in binder.symbol_decl_next(&it_t) {
								idx := u32(len(pb.extra_decls))
								_, _ = append(&pb.extra_decls, binder.Extra_Decl_Node{ref = tref, next = 0})
								if sym.extra_decl_head == 0 {
									sym.extra_decl_head = idx
									sym.extra_decl_tail = idx
								} else {
									pb.extra_decls[sym.extra_decl_tail].next = idx
									sym.extra_decl_tail = idx
								}
							}
						}
						fixed_type_only_merge = true
					}
				}
			}
		}

		// 5. TS2661: `export { X }` can only export declarations local to the enclosing module
		//    (not globals or outer-scope declarations from outside an ambient module).
		if .Export_Named_Declaration in meta.prog.present_kinds {
			_validate_local_export_specifiers(p, f, meta.prog.body, meta.prog.id, f.module_symbol, src_id, false)
			for stmt in meta.prog.body {
				md, is_md := stmt.(^ast.Ts_Module_Declaration)
				if !is_md || md == nil || md.body == nil {
					continue
				}
				if _, is_str := md.name.(^ast.String_Literal); !is_str {
					continue
				}
				if mb, is_mb := md.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
					mod_sym := f.node_symbol[md.id] if int(md.id) < len(f.node_symbol) else binder.SYMBOL_ID_NONE
					_validate_local_export_specifiers(p, f, mb.body, md.id, mod_sym, src_id, true)
				}
			}
		}

		// 6. TS2666 / TS2667: Disallowed imports and export declarations inside applied module augmentations.
		if len(f.ambient_modules) > 0 {
			for entry in f.ambient_modules {
				if !entry.is_augmentation || entry.node_id == syntax.NODE_ID_NONE || int(entry.node_id) >= len(f.nodes) {
					continue
				}
				aug_sym := binder.get_symbol(pb, entry.symbol_id)
				if aug_sym == nil || aug_sym.merged_into == binder.SYMBOL_ID_NONE {
					continue
				}
				md, is_md := f.nodes[entry.node_id].(^ast.Ts_Module_Declaration)
				if !is_md || md == nil {
					continue
				}
				if mb, is_mb := md.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
					_validate_module_augmentation_stmts(p, mb.body, src_id)
				}
			}
		}

		// 7. TS2384: Function overload signatures within the same file must all be ambient or non-ambient.
		if .Function_Node in meta.prog.present_kinds {
			_validate_function_overload_ambient_agreement(p, f, src_id)
		}

		// 8. TS2397: Top-level declarations in a global script file cannot conflict with
		//    built-in global identifiers `globalThis` or `undefined`.
		// 9. TS1280: Non-ambient instantiated namespaces are not allowed in global script files
		//    when `isolatedModules` is enabled.
		if !f.is_external_module && int(f.program.id) < len(f.node_locals) {
			if p.options.isolated_modules && (.Ts_Module_Declaration in meta.prog.present_kinds) {
				for stmt in meta.prog.body {
					md, is_md := stmt.(^ast.Ts_Module_Declaration)
					if !is_md || md == nil || md.declare || md.kind == .Global {
						continue
					}
					if _, is_str := md.name.(^ast.String_Literal); is_str {
						continue
					}
					if binder.namespace_decl_is_instantiated(md, f.nodes, f.parents) {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = md.span,
							source_id = src_id,
							code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
							severity  = .Error,
							tag       = "namespace_in_script_isolated_modules",
						})
					}
				}
			}
			if locals_tbl := f.node_locals[f.program.id]; locals_tbl != binder.SYMBOL_TABLE_ID_NONE {
				if gt_atom, ok := str.interner_lookup(&pb.interner, "globalThis"); ok {
					if sym_id, has_gt := binder.symbol_table_pool_get(&pb.tables, locals_tbl, gt_atom); has_gt {
						if gsym := binder.get_symbol(pb, binder.get_canonical_symbol(pb, sym_id)); gsym != nil {
							err_span := sp.SPAN_EMPTY
							if binder.symbol_has_decls(gsym) && gsym.first_decl.file == meta.file_id && int(gsym.first_decl.node) < len(f.nodes) {
								err_span = ast.node_span(f.nodes[gsym.first_decl.node])
							}
							diag.bag_push(&p.diags, diag.Diagnostic{
								span      = err_span,
								source_id = src_id,
								code      = diag.DIAG_T_DUPLICATE_IDENTIFIER,
								severity  = .Error,
								tag       = "global_identifier_conflict",
								found     = "globalThis",
							})
						}
					}
				}
				if u_atom, ok := str.interner_lookup(&pb.interner, "undefined"); ok {
					if sym_id, has_u := binder.symbol_table_pool_get(&pb.tables, locals_tbl, u_atom); has_u {
						if usym := binder.get_symbol(pb, binder.get_canonical_symbol(pb, sym_id)); usym != nil && (usym.flags & binder.SYMBOL_VALUE_MASK) != {} {
							err_span := sp.SPAN_EMPTY
							if binder.symbol_has_decls(usym) && usym.first_decl.file == meta.file_id && int(usym.first_decl.node) < len(f.nodes) {
								err_span = ast.node_span(f.nodes[usym.first_decl.node])
							}
							diag.bag_push(&p.diags, diag.Diagnostic{
								span      = err_span,
								source_id = src_id,
								code      = diag.DIAG_T_DUPLICATE_IDENTIFIER,
								severity  = .Error,
								tag       = "global_identifier_conflict",
								found     = "undefined",
							})
						}
					}
				}
			}
		}

		// 10. TS2303: Circular definition of import alias (`import self = require("./self"); export = self;`).
		if f.export_assignment != binder.SYMBOL_ID_NONE {
			if binder.resolve_alias_is_circular(pb, f.export_assignment, allow_synth) {
				err_span := sp.SPAN_EMPTY
				if eq_sym := binder.get_symbol(pb, binder.get_canonical_symbol(pb, f.export_assignment)); eq_sym != nil && binder.symbol_has_decls(eq_sym) && eq_sym.first_decl.file == meta.file_id && int(eq_sym.first_decl.node) < len(f.nodes) {
					err_span = ast.node_span(f.nodes[eq_sym.first_decl.node])
				}
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = err_span,
					source_id = src_id,
					code      = diag.DIAG_T_CIRCULAR_TYPE,
					severity  = .Error,
					tag       = "circular_import_alias",
					found     = "export=",
				})
			}
		}

		// 11. TS2308: Eagerly detect conflicting `export *` re-exports in non-declaration modules
		//     (even when no downstream file explicitly imports the colliding member).
		if len(f.star_exports) >= 2 && f.module_symbol != binder.SYMBOL_ID_NONE {
			_check_eager_star_export_conflicts(p, f, src_id)
		}

		// 12. TS1269: Under `isolatedModules`, `export import X = Y` cannot reference a type-only
		//     or uninstantiated namespace target.
		if p.options.isolated_modules && (.Ts_Import_Equals_Declaration in meta.prog.present_kinds) {
			_check_isolated_modules_export_import(p, f, meta.prog.body, src_id, allow_synth)
		}

		// 13. TS1287: Under `verbatimModuleSyntax`, top-level non-type-only ESM `export` value
		//     declarations are disallowed in CommonJS-format files.
		if p.options.verbatim_module_syntax && !meta.is_esm_format && f.is_external_module {
			_check_verbatim_cjs_exports(p, meta.prog.body, src_id)
		}

		// 14. TS1192: Explicit ESM files (`.mts`, `.d.mts`, `.mjs`) using `export =` never synthesize
		//     a `default` export even when `allowSyntheticDefaultImports` / `esModuleInterop` is enabled.
		if .Import_Declaration in meta.prog.present_kinds {
			_check_esm_export_assignment_default_imports(p, f, meta.prog.body, src_id)
		}
	}

	// Recompute propagated `.Type_Only_Alias` flags when a merged local value unblocked an export chain.
	if fixed_type_only_merge && pb.has_type_only_aliases {
		_recompute_propagated_type_only_aliases(pb, allow_synth)
	}
}

@(private = "file")
_check_esm_export_assignment_default_imports :: proc(
	p: ^Program,
	f: ^binder.File_Bind_Result,
	stmts: []ast.Stmt,
	src_id: sp.Source_Id,
) {
	pb := &p.pb
	for stmt in stmts {
		imp, is_imp := stmt.(^ast.Import_Declaration)
		if !is_imp || imp == nil || imp.source == nil || len(imp.source.value) == 0 || len(imp.specifiers) == 0 {
			continue
		}
		spec := string(imp.source.value)
		target_fid, has_edge := binder.program_binder_get_module_edge(pb, f.file_id, spec)
		if !has_edge {
			continue
		}
		tf := binder.get_file(pb, target_fid)
		if tf == nil || tf.export_assignment == binder.SYMBOL_ID_NONE || tf.sf == nil {
			continue
		}
		tpath := tf.sf.path
		n := len(tpath)
		is_explicit_esm := n >= 4 && (tpath[n - 4:] == ".mts" || tpath[n - 4:] == ".mjs" || tpath[n - 4:] == ".MTS" || tpath[n - 4:] == ".MJS")
		if !is_explicit_esm {
			continue
		}
		// Skip if target module also explicitly defines a `default` export.
		if tf.module_symbol != binder.SYMBOL_ID_NONE {
			if tmod := binder.get_symbol(pb, binder.get_canonical_symbol(pb, tf.module_symbol)); tmod != nil && tmod.exports != binder.SYMBOL_TABLE_ID_NONE {
				if _, has_def := binder.symbol_table_pool_get(&pb.tables, tmod.exports, str.ATOM_DEFAULT); has_def {
					continue
				}
			}
		}
		for sp_item in imp.specifiers {
			if def, is_def := sp_item.(^ast.Import_Default_Specifier); is_def && def != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = def.span,
					source_id = src_id,
					code      = diag.DIAG_T_MODULE_NO_EXPORT,
					severity  = .Error,
					tag       = "module_no_export",
					expected  = spec,
					found     = "default",
				})
			}
		}
	}
}

@(private = "file")
_check_eager_star_export_conflicts :: proc(
	p: ^Program,
	f: ^binder.File_Bind_Result,
	src_id: sp.Source_Id,
) {
	pb := &p.pb
	mod_sym := binder.get_symbol(pb, binder.get_canonical_symbol(pb, f.module_symbol))
	mod_exp := mod_sym.exports if mod_sym != nil else binder.SYMBOL_TABLE_ID_NONE
	eq_atom, has_eq := str.interner_lookup(&pb.interner, "export=")

	for se in f.star_exports {
		if se.owner_sym != binder.SYMBOL_ID_NONE || len(se.specifier) == 0 {
			continue
		}
		target_fid, has_edge := binder.program_binder_get_module_edge(pb, f.file_id, se.specifier)
		if !has_edge {
			continue
		}
		tf := binder.get_file(pb, target_fid)
		if tf == nil || tf.module_symbol == binder.SYMBOL_ID_NONE {
			continue
		}
		tmod := binder.get_symbol(pb, binder.get_canonical_symbol(pb, tf.module_symbol))
		if tmod == nil || tmod.exports == binder.SYMBOL_TABLE_ID_NONE {
			continue
		}
		for entry in binder.symbol_table_pool_entries(&pb.tables, tmod.exports) {
			if entry.key == str.ATOM_DEFAULT || (has_eq && entry.key == eq_atom) {
				continue
			}
			// Already materialized on owner module means unambiguous or directly shadowed.
			if mod_exp != binder.SYMBOL_TABLE_ID_NONE {
				if _, exists := binder.symbol_table_pool_get(&pb.tables, mod_exp, entry.key); exists {
					continue
				}
			}
			_, amb := binder.resolve_module_export(pb, f.file_id, entry.key, emit_diag = false)
			if amb {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = se.span,
					source_id = src_id,
					code      = diag.DIAG_T_AMBIGUOUS_EXPORT_STAR,
					severity  = .Error,
					tag       = "ambiguous_export_star",
					found     = str.interner_str(&pb.interner, entry.key),
				})
				return
			}
		}
	}
}

@(private = "file")
_check_isolated_modules_export_import :: proc(
	p: ^Program,
	f: ^binder.File_Bind_Result,
	stmts: []ast.Stmt,
	src_id: sp.Source_Id,
	allow_synth: bool,
) {
	pb := &p.pb
	for stmt in stmts {
		ed, is_ed := stmt.(^ast.Export_Declaration)
		if !is_ed || ed == nil {
			continue
		}
		ie, is_ie := ed.declaration.(^ast.Ts_Import_Equals_Declaration)
		if !is_ie || ie == nil || ie.import_kind == .Type {
			continue
		}
		if _, is_ext := ie.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
			continue
		}
		if int(ie.id) >= len(f.node_symbol) {
			continue
		}
		sym_id := binder.get_canonical_symbol(pb, f.node_symbol[ie.id])
		if sym_id == binder.SYMBOL_ID_NONE {
			continue
		}
		target_id, ok := binder.resolve_alias(pb, sym_id, allow_synth)
		if !ok || target_id == binder.SYMBOL_ID_NONE {
			continue
		}
		target := binder.get_symbol(pb, binder.get_canonical_symbol(pb, target_id))
		if target != nil && (target.flags & binder.SYMBOL_VALUE_MASK) == {} {
			diag.bag_push(&p.diags, diag.Diagnostic{
				span      = ie.span,
				source_id = src_id,
				code      = diag.DIAG_T_VERBATIM_TYPE_IMPORT,
				severity  = .Error,
				tag       = "isolated_modules_export_import_type_only",
				expected  = "value namespace",
				found     = ie.name.name if ie.name != nil else "",
			})
		}
	}
}

@(private = "file")
_check_verbatim_cjs_exports :: proc(
	p: ^Program,
	stmts: []ast.Stmt,
	src_id: sp.Source_Id,
) {
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Export_Declaration:
			if s == nil {
				continue
			}
			#partial switch d in s.declaration {
			case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
				continue
			case ^ast.Ts_Import_Equals_Declaration:
				if d != nil && d.import_kind == .Type {
					continue
				}
			case ^ast.Class_Node:
				if d != nil && (.Declare in d.flags) {
					continue
				}
			case ^ast.Function_Node:
				if d != nil && (.Declare in d.flags) {
					continue
				}
			case ^ast.Variable_Declaration:
				if d != nil && d.declare {
					continue
				}
			case ^ast.Ts_Enum_Declaration:
				if d != nil && d.declare {
					continue
				}
			case ^ast.Ts_Module_Declaration:
				if d != nil && d.declare {
					continue
				}
			}
			diag.bag_push(&p.diags, diag.Diagnostic{
				span      = s.span,
				source_id = src_id,
				code      = diag.DIAG_T_VERBATIM_TYPE_IMPORT,
				severity  = .Error,
				tag       = "verbatim_module_syntax_cjs_export",
				expected  = "export = or ESM module",
				found     = "export",
			})
		case ^ast.Export_Default_Declaration:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_VERBATIM_TYPE_IMPORT,
					severity  = .Error,
					tag       = "verbatim_module_syntax_cjs_export",
					expected  = "export = or ESM module",
					found     = "export default",
				})
			}
		}
	}
}

@(private = "file")
_check_invalid_triple_slash_directives :: proc(
	p: ^Program,
	src_id: sp.Source_Id,
	text: string,
	valid_dirs: []resolver.Triple_Slash_Directive,
) {
	// Only inspect leading lines before the first non-comment, non-blank line.
	n := len(text)
	pos := 0
	// Skip UTF-8 BOM.
	if n >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
		pos = 3
	}
	for pos < n {
		line_start := pos
		for pos < n && text[pos] != '\n' && text[pos] != '\r' {
			pos += 1
		}
		line_end := pos
		if pos < n && text[pos] == '\r' {
			pos += 1
		}
		if pos < n && text[pos] == '\n' {
			pos += 1
		}

		// Trim leading horizontal whitespace.
		i := line_start
		for i < line_end && (text[i] == ' ' || text[i] == '\t') {
			i += 1
		}
		if i >= line_end {
			continue
		}
		if i + 2 <= line_end && text[i] == '/' && text[i + 1] == '/' {
			if i + 3 <= line_end && text[i + 2] == '/' {
				j := i + 3
				for j < line_end && (text[j] == ' ' || text[j] == '\t') {
					j += 1
				}
				if j + 10 <= line_end && text[j] == '<' && strings.equal_fold(text[j + 1:j + 10], "reference") &&
					(j + 10 == line_end || text[j + 10] == ' ' || text[j + 10] == '\t' || text[j + 10] == '/' || text[j + 10] == '>') {
					matched := false
					for d in valid_dirs {
						if int(d.span.start) >= line_start && int(d.span.start) <= line_end {
							matched = true
							break
						}
					}
					if !matched {
						diag.bag_push(&p.diags, diag.Diagnostic{
							span      = sp.from_bounds(u32(i), u32(line_end)),
							source_id = src_id,
							code      = diag.DIAG_T_INVALID_IMPORT_EXPORT,
							severity  = .Error,
							tag       = "invalid_reference_directive",
							expected  = "/// <reference ... />",
						})
					}
				}
			}
			continue
		}
		// Stop at first non-line-comment token (block comments may precede directives, skip single-line /* ... */).
		if i + 2 <= line_end && text[i] == '/' && text[i + 1] == '*' {
			for pos < n {
				if pos + 1 < n && text[pos] == '*' && text[pos + 1] == '/' {
					pos += 2
					break
				}
				pos += 1
			}
			continue
		}
		break
	}
}

@(private = "file", require_results)
_text_has_ts_suppression_directive :: proc "contextless" (text: string) -> bool {
	n := len(text)
	if n < 10 {
		return false
	}
	limit := n - 10
	for i := 0; i <= limit; i += 1 {
		if text[i] == '@' && text[i + 3] == '-' && text[i + 1] == 't' && text[i + 2] == 's' {
			if text[i + 4:i + 10] == "ignore" {
				return true
			}
			if i + 16 <= n && text[i + 4:i + 16] == "expect-error" {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_comment_body_is_ts_suppression :: proc "contextless" (body: string) -> bool {
	p := 0
	for p < len(body) && (body[p] == ' ' || body[p] == '\t') {
		p += 1
	}
	rem := body[p:]
	if len(rem) >= 16 && rem[:16] == "@ts-expect-error" {
		return true
	}
	if len(rem) >= 10 && rem[:10] == "@ts-ignore" {
		return true
	}
	return false
}

@(private = "file")
_filter_ts_ignore_program_diags :: proc(p: ^Program) {
	if p == nil || len(p.diags.items) == 0 || len(p.files) == 0 {
		return
	}
	max_sid: u32 = 0
	for &meta in p.files {
		if meta.sf != nil && u32(meta.sf.id) > max_sid {
			max_sid = u32(meta.sf.id)
		}
	}
	if max_sid == 0 {
		return
	}

	// Build O(1) `source_id -> file_idx + 1` lookup (0 = absent, -1 = known no suppression directive)
	// so filtering is O(F + D) instead of O(D * F) on large programs.
	sid_slice: []i32
	sid_map: map[sp.Source_Id]i32
	use_slice := max_sid <= 1_048_576
	if use_slice {
		if s, s_err := make([]i32, int(max_sid) + 1, p.allocator); s_err == .None {
			sid_slice = s
			for &meta, i in p.files {
				if meta.sf != nil {
					sid_u := u32(meta.sf.id)
					if sid_slice[sid_u] == 0 {
						sid_slice[sid_u] = i32(i) + 1
					}
				}
			}
		} else {
			use_slice = false
		}
	}
	defer if sid_slice != nil {
		delete(sid_slice, p.allocator)
	}
	if !use_slice {
		if m, m_err := make(map[sp.Source_Id]i32, len(p.files), p.allocator); m_err == .None {
			sid_map = m
			for &meta, i in p.files {
				if meta.sf != nil {
					if _, exists := sid_map[meta.sf.id]; !exists {
						sid_map[meta.sf.id] = i32(i) + 1
					}
				}
			}
		}
	}
	defer if sid_map != nil {
		delete(sid_map)
	}

	suppressed_list: [dynamic]Suppressed_Program_Diag
	suppressed_init := false
	defer if suppressed_init {
		delete(suppressed_list)
	}

	w := 0
	for d in p.diags.items {
		suppressed := false
		if d.source_id != sp.SOURCE_ID_NONE {
			file_idx := -1
			if sid_slice != nil {
				sid_u := u32(d.source_id)
				if sid_u <= max_sid {
					entry := sid_slice[sid_u]
					if entry > 0 {
						file_idx = int(entry - 1)
					}
				}
			} else if sid_map != nil {
				if entry, ok := sid_map[d.source_id]; ok && entry > 0 {
					file_idx = int(entry - 1)
				}
			}
			if file_idx >= 0 {
				meta := &p.files[file_idx]
				text := meta.sf.text
				if !_text_has_ts_suppression_directive(text) {
					if sid_slice != nil {
						sid_slice[u32(d.source_id)] = -1
					} else if sid_map != nil {
						sid_map[d.source_id] = -1
					}
				} else {
					base_off := meta.sf.desc.base_offset
					local_off := int(d.span.start - base_off) if d.span.start >= base_off else 0
					if local_off > len(text) {
						local_off = len(text)
					}
					// Find start of diagnostic line.
					cur_start := local_off
					for cur_start > 0 && text[cur_start - 1] != '\n' {
						cur_start -= 1
					}
					// Walk backwards over preceding blank/comment lines for `// @ts-ignore`,
					// `// @ts-expect-error`, or `/* @ts-ignore / @ts-expect-error */`.
					scan := cur_start
					for scan > 0 {
						prev_end := scan - 1 // '\n'
						if prev_end > 0 && text[prev_end - 1] == '\r' {
							prev_end -= 1
						}
						prev_start := prev_end
						for prev_start > 0 && text[prev_start - 1] != '\n' {
							prev_start -= 1
						}
						line := strings.trim_space(text[prev_start:prev_end])
						if len(line) == 0 {
							scan = prev_start
							continue
						}
						if strings.has_prefix(line, "//") {
							body_start := 2
							for body_start < len(line) && line[body_start] == '/' {
								body_start += 1
							}
							if _comment_body_is_ts_suppression(line[body_start:]) {
								suppressed = true
								break
							}
							scan = prev_start
							continue
						}
						if strings.has_suffix(line, "*/") {
							inner := line[:len(line) - 2]
							is_single_line_block := strings.has_prefix(inner, "/*")
							if is_single_line_block {
								inner = inner[2:]
							}
							k := 0
							for k < len(inner) && (inner[k] == ' ' || inner[k] == '\t' || inner[k] == '*') {
								k += 1
							}
							if _comment_body_is_ts_suppression(inner[k:]) {
								suppressed = true
								break
							}
							if is_single_line_block {
								scan = prev_start
								continue
							}
							// Multi-line block comment without directive on its closing line:
							// skip up to its opening `/*` line if standalone.
							scan = prev_start
							found_open := false
							for scan > 0 {
								be := scan - 1
								if be > 0 && text[be - 1] == '\r' {
									be -= 1
								}
								bs := be
								for bs > 0 && text[bs - 1] != '\n' {
									bs -= 1
								}
								bline := strings.trim_space(text[bs:be])
								scan = bs
								if strings.has_prefix(bline, "/*") {
									found_open = true
									break
								}
							}
							if found_open {
								continue
							}
							break
						}
						break
					}
				}
			}
		}
		if suppressed {
			#partial switch d.severity {
			case .Error:
				if p.diags.error_count > 0 {
					p.diags.error_count -= 1
				}
			case .Warning:
				if p.diags.warning_count > 0 {
					p.diags.warning_count -= 1
				}
			}
			if !suppressed_init {
				if s_list, s_err := make([dynamic]Suppressed_Program_Diag, 0, 4, p.allocator); s_err == .None {
					suppressed_list = s_list
					suppressed_init = true
				}
			}
			if suppressed_init {
				_, _ = append(&suppressed_list, Suppressed_Program_Diag{
					source_id = d.source_id,
					span      = d.span,
				})
			}
			continue
		}
		p.diags.items[w] = d
		w += 1
	}
	resize(&p.diags.items, w)

	if suppressed_init && len(suppressed_list) > 0 {
		if dst, a_err := arena.alloc_slice(&p.arena, Suppressed_Program_Diag, len(suppressed_list)); a_err == nil {
			copy(dst, suppressed_list[:])
			p.suppressed_diags = dst
		}
	}
}

@(private = "file", require_results)
_try_resolve_pkg_self_outdir_source :: proc(
	a: ^arena.Arena,
	opts: ^tsconfig.Compiler_Options,
	rfs: ^resolver.FS_Hooks,
	user_path_to_idx: ^map[string]int,
	cur_path: string,
	base_dir: string,
	specifier: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if opts == nil || (len(opts.out_dir) == 0 && len(opts.declaration_dir) == 0) {
		return "", false
	}
	if len(specifier) == 0 || specifier[0] == '/' || resolver.is_relative_specifier(specifier) {
		return "", false
	}
	if rfs == nil || rfs.read_file == nil {
		return "", false
	}

	// Walk up from `cur_path` to find the nearest enclosing `package.json`.
	dir := _path_parent_dir(cur_path)
	for depth := 0; depth < 32 && len(dir) > 0; depth += 1 {
		pkg_json := strings.concatenate({dir, "/package.json"}, allocator)
		if len(pkg_json) == 0 {
			break
		}
		data, ok := rfs.read_file(rfs.user_data, pkg_json, a)
		delete(pkg_json, allocator)
		if ok && len(data) > 0 {
			val, j_err := json.parse(transmute([]u8)data, .JSON, false, allocator)
			if j_err != .None {
				return "", false
			}
			defer json.destroy_value(val, allocator)
			obj, is_obj := val.(json.Object)
			if !is_obj {
				return "", false
			}
			name_val, has_name := obj["name"]
			if !has_name {
				return "", false
			}
			pkg_name, is_name_str := name_val.(json.String)
			if !is_name_str || len(pkg_name) == 0 {
				return "", false
			}
			subpath := ""
			if specifier == pkg_name {
				subpath = "."
			} else if strings.has_prefix(specifier, pkg_name) && len(specifier) > len(pkg_name) && specifier[len(pkg_name)] == '/' {
				subpath = strings.concatenate({"./", specifier[len(pkg_name) + 1:]}, allocator)
			} else {
				return "", false
			}
			defer if subpath != "." && len(subpath) > 0 {
				delete(subpath, allocator)
			}
			exp_val, has_exp := obj["exports"]
			if !has_exp {
				return "", false
			}
			target_rel, found_rel := _extract_pkg_export_target(exp_val, subpath)
			if !found_rel || len(target_rel) == 0 {
				return "", false
			}
			rel_clean := target_rel[2:] if strings.has_prefix(target_rel, "./") else target_rel
			full_out_raw := strings.concatenate({dir, "/", rel_clean}, allocator)
			full_out := _norm_owned(a, full_out_raw)
			delete(full_out_raw, allocator)

			// Strip `declaration_dir` or `out_dir` prefix (rebased against `base_dir` if relative)
			// to recover the relative output path.
			eff_decl_dir := opts.declaration_dir
			if len(eff_decl_dir) > 0 && eff_decl_dir[0] != '/' && len(base_dir) > 0 {
				raw_dd := strings.concatenate({base_dir, "/", eff_decl_dir}, allocator)
				eff_decl_dir = _norm_owned(a, raw_dd)
				delete(raw_dd, allocator)
			}
			eff_out_dir := opts.out_dir
			if len(eff_out_dir) > 0 && eff_out_dir[0] != '/' && len(base_dir) > 0 {
				raw_od := strings.concatenate({base_dir, "/", eff_out_dir}, allocator)
				eff_out_dir = _norm_owned(a, raw_od)
				delete(raw_od, allocator)
			}
			eff_root_dir := opts.root_dir
			if len(eff_root_dir) > 0 && eff_root_dir[0] != '/' && len(base_dir) > 0 {
				raw_rd := strings.concatenate({base_dir, "/", eff_root_dir}, allocator)
				eff_root_dir = _norm_owned(a, raw_rd)
				delete(raw_rd, allocator)
			}
			rel_inside := ""
			if len(eff_decl_dir) > 0 && strings.has_prefix(full_out, eff_decl_dir) &&
				len(full_out) > len(eff_decl_dir) && full_out[len(eff_decl_dir)] == '/' {
				rel_inside = full_out[len(eff_decl_dir) + 1:]
			} else if len(eff_out_dir) > 0 && strings.has_prefix(full_out, eff_out_dir) &&
				len(full_out) > len(eff_out_dir) && full_out[len(eff_out_dir)] == '/' {
				rel_inside = full_out[len(eff_out_dir) + 1:]
			}
			if len(rel_inside) == 0 {
				return "", false
			}
			stem, exts := _emitted_path_to_source_candidates(rel_inside)
			if len(stem) == 0 {
				return "", false
			}
			roots := [3]string{eff_root_dir, dir, base_dir}
			for rdir in roots {
				if len(rdir) == 0 {
					continue
				}
				for ext in exts {
					if len(ext) == 0 {
						continue
					}
					cand_raw := strings.concatenate({rdir, "/", stem, ext}, allocator)
					cand := _norm_owned(a, cand_raw)
					delete(cand_raw, allocator)
					if _, in_idx := user_path_to_idx[cand]; in_idx || (rfs.file_exists != nil && rfs.file_exists(rfs.user_data, cand)) {
						return cand, true
					}
				}
			}
			return "", false
		}
		parent := _path_parent_dir(dir)
		if parent == dir || strings.has_suffix(parent, "/node_modules") {
			break
		}
		dir = parent
	}
	return "", false
}

@(private = "file", require_results)
_extract_pkg_export_target :: proc "contextless" (exp: json.Value, subpath: string) -> (string, bool) {
	if s, is_s := exp.(json.String); is_s {
		if subpath == "." {
			return s, true
		}
		return "", false
	}
	obj, is_obj := exp.(json.Object)
	if !is_obj {
		return "", false
	}
	if entry, ok := obj[subpath]; ok {
		return _extract_pkg_condition_target(entry, 0)
	}
	if subpath == "." {
		return _extract_pkg_condition_target(exp, 0)
	}
	return "", false
}

@(private = "file", require_results)
_extract_pkg_condition_target :: proc "contextless" (val: json.Value, depth: int) -> (string, bool) {
	if depth > 8 {
		return "", false
	}
	if s, is_s := val.(json.String); is_s {
		return s, true
	}
	if obj, is_obj := val.(json.Object); is_obj {
		conds := [5]string{"types", "import", "node", "default", "require"}
		for cond in conds {
			if sub, ok := obj[cond]; ok {
				if res, found := _extract_pkg_condition_target(sub, depth + 1); found {
					return res, true
				}
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
_emitted_path_to_source_candidates :: proc(rel: string) -> (stem: string, exts: [3]string) {
	if strings.has_suffix(rel, ".d.mts") {
		return rel[:len(rel) - 6], [3]string{".mts", ".d.mts", ""}
	}
	if strings.has_suffix(rel, ".d.cts") {
		return rel[:len(rel) - 6], [3]string{".cts", ".d.cts", ""}
	}
	if strings.has_suffix(rel, ".d.ts") {
		return rel[:len(rel) - 5], [3]string{".ts", ".tsx", ".d.ts"}
	}
	if strings.has_suffix(rel, ".mjs") {
		return rel[:len(rel) - 4], [3]string{".mts", ".d.mts", ""}
	}
	if strings.has_suffix(rel, ".cjs") {
		return rel[:len(rel) - 4], [3]string{".cts", ".d.cts", ""}
	}
	if strings.has_suffix(rel, ".jsx") {
		return rel[:len(rel) - 4], [3]string{".tsx", ".ts", ""}
	}
	if strings.has_suffix(rel, ".js") {
		return rel[:len(rel) - 3], [3]string{".ts", ".tsx", ".d.ts"}
	}
	return "", {}
}

@(private = "file", require_results)
_path_parent_dir :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			if i == 0 {
				return "/"
			}
			return path[:i]
		}
	}
	return ""
}

@(private = "file")
_validate_local_export_specifiers :: proc(
	p: ^Program,
	f: ^binder.File_Bind_Result,
	stmts: []ast.Stmt,
	container_node_id: syntax.Node_Id,
	container_sym_id: binder.Symbol_Id,
	src_id: sp.Source_Id,
	in_ambient_module: bool,
) {
	pb := &p.pb
	locals_tbl := f.node_locals[container_node_id] if (container_node_id != syntax.NODE_ID_NONE && int(container_node_id) < len(f.node_locals)) else binder.SYMBOL_TABLE_ID_NONE
	cont_canon := binder.get_canonical_symbol(pb, container_sym_id)
	cont_sym := binder.get_symbol(pb, cont_canon)
	exp_tbl := cont_sym.exports if cont_sym != nil else binder.SYMBOL_TABLE_ID_NONE

	for stmt in stmts {
		en, is_en := stmt.(^ast.Export_Named_Declaration)
		if !is_en || en == nil {
			continue
		}
		for sp_item in en.specifiers {
			if sp_item == nil {
				continue
			}
			local_name := ""
			err_span := sp_item.span
			switch ln in sp_item.local {
			case ^ast.Ident_Name:
				if ln != nil {
					local_name = ln.name
					err_span = ln.span
				}
			case ^ast.Ident_Ref:
				if ln != nil {
					local_name = ln.name
					err_span = ln.span
				}
			case ^ast.String_Literal:
				continue
			}
			if len(local_name) == 0 {
				continue
			}
			sp_sym_id := binder.get_canonical_symbol(pb, f.node_symbol[sp_item.id]) if int(sp_item.id) < len(f.node_symbol) else binder.SYMBOL_ID_NONE
			atom, has_atom := str.interner_lookup(&pb.interner, local_name)
			if !has_atom {
				continue
			}
			found_local := false
			if locals_tbl != binder.SYMBOL_TABLE_ID_NONE {
				if sym_id, ok := binder.symbol_table_pool_get(&pb.tables, locals_tbl, atom); ok {
					if binder.get_canonical_symbol(pb, sym_id) != sp_sym_id {
						found_local = true
					}
				}
			}
			if !found_local && exp_tbl != binder.SYMBOL_TABLE_ID_NONE {
				if sym_id, ok := binder.symbol_table_pool_get(&pb.tables, exp_tbl, atom); ok {
					canon := binder.get_canonical_symbol(pb, sym_id)
					if canon != sp_sym_id {
						if fs := binder.get_symbol(pb, canon); fs != nil {
							if !in_ambient_module || binder.get_canonical_symbol(pb, fs.parent) == cont_canon {
								// Exclude self-referencing Local_Export aliases that point to nothing local.
								if (.Alias not_in fs.flags) || binder.symbol_alias_kind(pb, fs) != .Local_Export {
									if binder.get_canonical_symbol(pb, fs.parent) == cont_canon {
										found_local = true
									}
								}
							}
						}
					}
				}
			}
			if found_local {
				continue
			}

			// Not found in the enclosing module's local scope: check if it resolves to a global or outer declaration.
			is_non_local := local_name == "undefined" || local_name == "globalThis" || _pb_has_global_symbol(pb, local_name)
			if !is_non_local && in_ambient_module && f.program != nil && int(f.program.id) < len(f.node_locals) {
				if prog_locals := f.node_locals[f.program.id]; prog_locals != binder.SYMBOL_TABLE_ID_NONE {
					if _, ok := binder.symbol_table_pool_get(&pb.tables, prog_locals, atom); ok {
						is_non_local = true
					}
				}
			}
			if is_non_local {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = err_span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_IMPORT_EXPORT,
					severity  = .Error,
					tag       = "export_non_local_declaration",
					expected  = "local declaration",
					found     = local_name,
				})
			}
		}
	}
}

@(private = "file")
_validate_module_augmentation_stmts :: proc(p: ^Program, stmts: []ast.Stmt, src_id: sp.Source_Id) {
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Import_Declaration:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
					severity  = .Error,
					tag       = "import_not_permitted_in_augmentation",
				})
			}
		case ^ast.Ts_Import_Equals_Declaration:
			if s != nil {
				if _, is_ext := s.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
					diag.bag_push(&p.diags, diag.Diagnostic{
						span      = s.span,
						source_id = src_id,
						code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
						severity  = .Error,
						tag       = "import_not_permitted_in_augmentation",
					})
				}
			}
		case ^ast.Ts_Export_Assignment:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
					severity  = .Error,
					tag       = "export_not_permitted_in_augmentation",
				})
			}
		case ^ast.Export_Named_Declaration:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
					severity  = .Error,
					tag       = "export_not_permitted_in_augmentation",
				})
			}
		case ^ast.Export_From_Declaration:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
					severity  = .Error,
					tag       = "export_not_permitted_in_augmentation",
				})
			}
		case ^ast.Export_All_Declaration:
			if s != nil {
				diag.bag_push(&p.diags, diag.Diagnostic{
					span      = s.span,
					source_id = src_id,
					code      = diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
					severity  = .Error,
					tag       = "export_not_permitted_in_augmentation",
				})
			}
		}
	}
}

@(private = "file", require_results)
_fn_node_is_ambient_in_file :: proc "contextless" (f: ^binder.File_Bind_Result, fn: ^ast.Function_Node) -> bool {
	if f == nil || fn == nil {
		return false
	}
	if f.is_declaration_file || (.Declare in fn.flags) {
		return true
	}
	cur := fn.id
	for steps := 0; steps < 64 && cur != syntax.NODE_ID_NONE && int(cur) < len(f.parents); steps += 1 {
		par := f.parents[cur]
		if par == syntax.NODE_ID_NONE || int(par) >= len(f.nodes) {
			break
		}
		if md, is_md := f.nodes[par].(^ast.Ts_Module_Declaration); is_md && md != nil {
			if md.declare || md.kind == .Global {
				return true
			}
			if _, is_str := md.name.(^ast.String_Literal); is_str {
				return true
			}
		}
		cur = par
	}
	return false
}

@(private = "file")
_validate_function_overload_ambient_agreement :: proc(
	p: ^Program,
	f: ^binder.File_Bind_Result,
	src_id: sp.Source_Id,
) {
	pb := &p.pb
	checked_syms: [dynamic; 16]binder.Symbol_Id
	for nid_idx in 0 ..< len(f.nodes) {
		fn, is_fn := f.nodes[nid_idx].(^ast.Function_Node)
		if !is_fn || fn == nil || fn.kind != .Declaration {
			continue
		}
		raw_sym := f.node_symbol[nid_idx] if nid_idx < len(f.node_symbol) else binder.SYMBOL_ID_NONE
		if raw_sym == binder.SYMBOL_ID_NONE {
			continue
		}
		sym_id := binder.get_canonical_symbol(pb, raw_sym)
		sym := binder.get_symbol(pb, sym_id)
		if sym == nil || (.Function not_in sym.flags) || !binder.symbol_has_multiple_decls(sym) {
			continue
		}
		already := false
		for cs in checked_syms {
			if cs == sym_id {
				already = true
				break
			}
		}
		if already {
			continue
		}
		if len(checked_syms) < cap(checked_syms) {
			append(&checked_syms, sym_id)
		}

		has_ambient := false
		has_non_ambient := false
		mismatch_span := sp.SPAN_EMPTY
		it := binder.symbol_decl_iter(pb, sym)
		for ref in binder.symbol_decl_next(&it) {
			if ref.file != f.file_id || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
				continue
			}
			dfn, ok := f.nodes[ref.node].(^ast.Function_Node)
			if !ok || dfn == nil {
				continue
			}
			if _fn_node_is_ambient_in_file(f, dfn) {
				has_ambient = true
			} else {
				has_non_ambient = true
				if mismatch_span == sp.SPAN_EMPTY {
					mismatch_span = dfn.name.span if dfn.name != nil else dfn.span
				}
			}
		}
		if has_ambient && has_non_ambient {
			diag.bag_push(&p.diags, diag.Diagnostic{
				span      = mismatch_span,
				source_id = src_id,
				code      = diag.DIAG_T_OVERLOAD_INCOMPATIBLE,
				severity  = .Error,
				tag       = "overload_ambient_mismatch",
				found     = str.interner_str(&pb.interner, sym.name),
			})
		}
	}
}

@(private = "file", require_results)
_pb_has_global_symbol :: proc(pb: ^binder.Program_Binder, name: string) -> bool {
	atom, ok := str.interner_lookup(&pb.interner, name)
	if !ok {
		return false
	}
	sym_id, found := binder.symbol_table_pool_get(&pb.tables, pb.globals, atom)
	return found && sym_id != binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_target_module_has_export_assignment :: proc(pb: ^binder.Program_Binder, from_file: binder.File_Id, specifier: string) -> bool {
	if target_fid, has_edge := binder.program_binder_get_module_edge(pb, from_file, specifier); has_edge {
		if tf := binder.get_file(pb, target_fid); tf != nil && tf.export_assignment != binder.SYMBOL_ID_NONE {
			return true
		}
		return false
	}
	if amb_mod := binder.get_ambient_module(pb, specifier); amb_mod != binder.SYMBOL_ID_NONE {
		if eq_atom, ok := str.interner_lookup(&pb.interner, "export="); ok {
			if mod := binder.get_symbol(pb, amb_mod); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
				if _, found := binder.symbol_table_pool_get(&pb.tables, mod.exports, eq_atom); found {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_alias_is_syntactically_type_only :: proc "contextless" (pb: ^binder.Program_Binder, sym: ^binder.Check_Symbol) -> bool {
	if sym == nil || !binder.symbol_has_decls(sym) {
		// Synthetic `export type *` re-export aliases have `first_decl == NODE_REF_NONE`.
		return true
	}
	ref := sym.first_decl
	f := binder.get_file(pb, ref.file)
	if f == nil || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
		return false
	}
	par_id := f.parents[ref.node] if int(ref.node) < len(f.parents) else syntax.NODE_ID_NONE
	#partial switch n in f.nodes[ref.node] {
	case ^ast.Import_Specifier:
		if n != nil && n.import_kind == .Type {
			return true
		}
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			if imp, ok := f.nodes[par_id].(^ast.Import_Declaration); ok && imp != nil && imp.import_kind == .Type {
				return true
			}
		}
	case ^ast.Import_Default_Specifier, ^ast.Import_Namespace_Specifier:
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			if imp, ok := f.nodes[par_id].(^ast.Import_Declaration); ok && imp != nil && imp.import_kind == .Type {
				return true
			}
		}
	case ^ast.Export_Specifier:
		if n != nil && n.export_kind == .Type {
			return true
		}
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			#partial switch pnode in f.nodes[par_id] {
			case ^ast.Export_Named_Declaration:
				if pnode != nil && pnode.export_kind == .Type {
					return true
				}
			case ^ast.Export_From_Declaration:
				if pnode != nil && pnode.export_kind == .Type {
					return true
				}
			}
		}
	case ^ast.Export_All_Declaration:
		if n != nil && n.export_kind == .Type {
			return true
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if n != nil && n.import_kind == .Type {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_alias_single_step_target :: proc(pb: ^binder.Program_Binder, sym: ^binder.Check_Symbol, allow_synth: bool) -> binder.Symbol_Id {
	info := binder.symbol_alias_info(pb, sym)
	if info == nil {
		return binder.SYMBOL_ID_NONE
	}
	#partial switch info.kind {
	case .Local_Export, .Default_Export_Ident, .Export_Assignment:
		f := binder.get_file(pb, info.file)
		if f != nil && f.program != nil && int(f.program.id) < len(f.node_locals) {
			if locals := f.node_locals[f.program.id]; locals != binder.SYMBOL_TABLE_ID_NONE {
				if found, ok := binder.symbol_table_pool_get(&pb.tables, locals, info.export_name); ok {
					canon := binder.get_canonical_symbol(pb, found)
					if canon != sym.id {
						return canon
					}
				}
			}
		}
	case .Named_Import, .Re_Export, .Default_Import:
		if target_fid, has_edge := binder.program_binder_get_module_edge(pb, info.file, info.specifier); has_edge {
			exp_sym, amb := binder.resolve_module_export(pb, target_fid, info.export_name, false)
			if !amb && exp_sym != binder.SYMBOL_ID_NONE {
				return exp_sym
			}
			if info.kind == .Default_Import && allow_synth {
				if tf := binder.get_file(pb, target_fid); tf != nil && tf.export_assignment != binder.SYMBOL_ID_NONE {
					return binder.get_canonical_symbol(pb, tf.export_assignment)
				}
			}
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file")
_recompute_propagated_type_only_aliases :: proc(pb: ^binder.Program_Binder, allow_synth: bool) {
	for _ in 0 ..< 8 {
		changed := false
		for i in 1 ..< len(pb.symbols) {
			sym := &pb.symbols[i]
			if (.Alias not_in sym.flags) || (.Type_Only_Alias not_in sym.flags) || sym.alias_idx == 0 {
				continue
			}
			if _alias_is_syntactically_type_only(pb, sym) {
				continue
			}
			next_id := _alias_single_step_target(pb, sym, allow_synth)
			if next_id == binder.SYMBOL_ID_NONE {
				continue
			}
			next_sym := binder.get_symbol(pb, next_id)
			if next_sym != nil && (.Type_Only_Alias not_in next_sym.flags) {
				sym.flags -= {.Type_Only_Alias}
				if int(sym.alias_idx) < len(pb.alias_infos) {
					pb.alias_infos[sym.alias_idx].is_type_only = false
				}
				changed = true
			}
		}
		if !changed {
			break
		}
	}
}

@(private = "file")
_filter_pre_es2016_use_strict_param_diags :: proc(p: ^Program) {
	w := 0
	errs: u32 = 0
	warns: u32 = 0
	for &item in p.diags.items {
		if item.code == diag.DIAG_S_STRICT_MODE_ASSIGN && item.tag == "use_strict_non_simple_params" {
			if p.diags.owns_cloned_strings {
				diag.diag_destroy_cloned(&item, p.diags.allocator)
			}
			continue
		}
		if w != 0 || &p.diags.items[w] != &item {
			p.diags.items[w] = item
		}
		w += 1
		#partial switch item.severity {
		case .Error:
			errs += 1
		case .Warning:
			warns += 1
		}
	}
	resize(&p.diags.items, w)
	p.diags.error_count = errs
	p.diags.warning_count = warns
}

@(private = "file")
_filter_skip_lib_check_diags :: proc(p: ^Program, allocator: mem.Allocator) {
	skip_sids, err := make(map[sp.Source_Id]struct{}, 16, allocator)
	if err != .None {
		return
	}
	defer delete(skip_sids)

	for meta in p.files {
		if meta.sf != nil && (meta.kind == .Lib || meta.is_declaration_file || meta.is_external_lib) {
			skip_sids[meta.sf.id] = {}
		}
	}
	if len(skip_sids) == 0 {
		return
	}

	w := 0
	errs: u32 = 0
	warns: u32 = 0
	for &item in p.diags.items {
		if _, skip := skip_sids[item.source_id]; skip {
			if p.diags.owns_cloned_strings {
				diag.diag_destroy_cloned(&item, p.diags.allocator)
			}
			continue
		}
		if w != 0 || &p.diags.items[w] != &item {
			p.diags.items[w] = item
		}
		w += 1
		#partial switch item.severity {
		case .Error:
			errs += 1
		case .Warning:
			warns += 1
		}
	}
	resize(&p.diags.items, w)
	p.diags.error_count = errs
	p.diags.warning_count = warns
}

// =============================================================================
// Internal Standard Library Loading
// =============================================================================

@(private = "file", require_results)
_load_program_libs :: proc(
	cache: ^libs.Lib_Cache,
	opts: ^tsconfig.Compiler_Options,
	use_builtin_prelude: bool,
	saw_no_default_lib: bool,
	extra_ref_libs: []_Extra_Lib_Ref,
	bag: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) -> libs.Lib_Set {
	if cache == nil || opts.no_lib {
		return libs.Lib_Set{}
	}

	has_external_source := len(cache.lib_dir) > 0 || cache.reader != nil || cache.use_embedded

	if has_external_source {
		roots, r_err := make([dynamic]string, 0, 8 + len(extra_ref_libs), allocator)
		if r_err != .None {
			return libs.Lib_Set{has_errors = true}
		}
		defer delete(roots)

		if !saw_no_default_lib {
			if tsconfig.has_explicit_lib(opts) {
				for l in opts.lib {
					_, _ = append(&roots, l)
				}
			} else {
				_, _ = append(&roots, libs.target_default_lib(opts.target))
			}
		}

		for ref in extra_ref_libs {
			_, _ = append(&roots, ref.name)
		}

		if len(roots) == 0 {
			return libs.Lib_Set{}
		}
		return libs.cache_load_libs(cache, roots[:], allocator, bag)
	}

	// Built-in prelude mode (no external lib_dir / reader configured).
	if saw_no_default_lib {
		// With `/// <reference no-default-lib="true" />` and no disk lib_dir, skip prelude;
		// emit diagnostics for any explicit `/// <reference lib="..." />` that cannot be resolved.
		for ref in extra_ref_libs {
			diag.bag_push(bag, diag.Diagnostic{
				span      = ref.span,
				source_id = ref.source_id,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "program.cannot_find_lib",
				expected  = "lib.*.d.ts",
				found     = ref.name,
				hint      = "cannot find standard library declaration file",
			})
		}
		return libs.Lib_Set{}
	}

	if tsconfig.has_explicit_lib(opts) && len(opts.lib) == 0 {
		return libs.Lib_Set{}
	}

	if !use_builtin_prelude {
		for ref in extra_ref_libs {
			diag.bag_push(bag, diag.Diagnostic{
				span      = ref.span,
				source_id = ref.source_id,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "program.cannot_find_lib",
				expected  = "lib.*.d.ts",
				found     = ref.name,
				hint      = "cannot find standard library declaration file",
			})
		}
		return libs.Lib_Set{}
	}

	// Validate any `/// <reference lib="..." />` names in prelude mode (unknown libs still report error).
	for ref in extra_ref_libs {
		if !ref.is_known {
			diag.bag_push(bag, diag.Diagnostic{
				span      = ref.span,
				source_id = ref.source_id,
				code      = diag.DIAG_T_CANNOT_FIND_LIB,
				severity  = .Error,
				tag       = "program.cannot_find_lib",
				expected  = "lib.*.d.ts",
				found     = ref.name,
				hint      = "unknown standard library name in triple-slash reference",
			})
		}
	}

	unit, ok := libs.cache_load_prelude(cache, bag)
	if unit == nil {
		return libs.Lib_Set{has_errors = true}
	}
	slice_out, s_err := make([]^libs.Lib_Unit, 1, allocator)
	if s_err != .None {
		return libs.Lib_Set{has_errors = true}
	}
	slice_out[0] = unit
	return libs.Lib_Set{
		units      = slice_out,
		has_errors = !ok,
	}
}

// =============================================================================
// Internal In-Memory VFS for `program_load_memory`
// =============================================================================

@(private = "file")
_Mem_Vfs :: struct {
	arena: arena.Arena,
	files: map[string]string,
	dirs:  map[string]struct{},
}

@(private = "file", require_results)
_mem_vfs_init :: proc(vfs: ^_Mem_Vfs, entries: []Memory_File, allocator: mem.Allocator) -> mem.Allocator_Error {
	vfs^ = {}
	if a_err := arena.init(&vfs.arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		return .Out_Of_Memory
	}

	fmap, f_err := make(map[string]string, max(16, len(entries) * 2), allocator)
	if f_err != .None {
		arena.destroy(&vfs.arena)
		return f_err
	}
	dmap, d_err := make(map[string]struct{}, max(16, len(entries) * 2), allocator)
	if d_err != .None {
		delete(fmap)
		arena.destroy(&vfs.arena)
		return d_err
	}

	vfs.files = fmap
	vfs.dirs = dmap
	vfs.dirs["/"] = {}

	for e in entries {
		norm := _norm_owned(&vfs.arena, e.path)
		vfs.files[norm] = e.content
		dir := resolver.dirname(norm)
		for len(dir) > 0 {
			vfs.dirs[dir] = {}
			parent := resolver.dirname(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
	}
	return nil
}

@(private = "file")
_mem_vfs_destroy :: proc(vfs: ^_Mem_Vfs) {
	delete(vfs.files)
	delete(vfs.dirs)
	arena.destroy(&vfs.arena)
	vfs^ = {}
}

@(private = "file", require_results)
_mem_vfs_fs_hooks :: proc "contextless" (vfs: ^_Mem_Vfs) -> resolver.FS_Hooks {
	return resolver.FS_Hooks{
		user_data   = vfs,
		file_exists = _mem_vfs_file_exists,
		dir_exists  = _mem_vfs_dir_exists,
		read_file   = _mem_vfs_read_file,
		realpath    = nil,
	}
}

@(private = "file")
_mem_vfs_file_exists :: proc(ud: rawptr, path: string) -> bool {
	vfs := (^_Mem_Vfs)(ud)
	if vfs == nil {
		return false
	}
	if _, ok := vfs.files[path]; ok {
		return true
	}
	buf: [1024]u8 = ---
	if norm, ok := _normalize_path_stack(buf[:], path); ok && norm != path {
		_, found := vfs.files[norm]
		return found
	}
	return false
}

@(private = "file")
_mem_vfs_dir_exists :: proc(ud: rawptr, path: string) -> bool {
	vfs := (^_Mem_Vfs)(ud)
	if vfs == nil {
		return false
	}
	if _, ok := vfs.dirs[path]; ok {
		return true
	}
	buf: [1024]u8 = ---
	if norm, ok := _normalize_path_stack(buf[:], path); ok && norm != path {
		_, found := vfs.dirs[norm]
		return found
	}
	return false
}

@(private = "file")
_mem_vfs_read_file :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	vfs := (^_Mem_Vfs)(ud)
	if vfs == nil || a == nil {
		return "", false
	}
	content, ok := vfs.files[path]
	if !ok {
		buf: [1024]u8 = ---
		if norm, norm_ok := _normalize_path_stack(buf[:], path); norm_ok && norm != path {
			content, ok = vfs.files[norm]
		}
	}
	if !ok {
		return "", false
	}
	cloned, err := arena.alloc_string(a, content)
	if err != nil {
		return "", false
	}
	return cloned, true
}

@(private = "file")
_mem_vfs_lib_reader :: proc(path: string, alloc: mem.Allocator, ud: rawptr) -> (string, bool) {
	vfs := (^_Mem_Vfs)(ud)
	if vfs == nil {
		return "", false
	}
	content, ok := vfs.files[path]
	if !ok {
		buf: [1024]u8 = ---
		if norm, norm_ok := _normalize_path_stack(buf[:], path); norm_ok && norm != path {
			content, ok = vfs.files[norm]
		}
	}
	if !ok {
		return "", false
	}
	cloned, err := strings.clone(content, alloc)
	if err != .None {
		return "", false
	}
	return cloned, true
}

// =============================================================================
// Internal Snapshot-Scoped Positive Path Cache (OS FS Only)
// =============================================================================

@(private = "file")
_Snapshot_FS_Cache :: struct {
	base_fs:     resolver.FS_Hooks,
	arena:       ^arena.Arena,
	known_files: map[string]struct{},
	known_dirs:  map[string]struct{},
}

@(private = "file", require_results)
_snapshot_cache_init :: proc(
	sc: ^_Snapshot_FS_Cache,
	base_fs: resolver.FS_Hooks,
	a: ^arena.Arena,
	expected_files: int,
	allocator: mem.Allocator,
) -> mem.Allocator_Error {
	sc^ = {}
	fmap, f_err := make(map[string]struct{}, max(32, expected_files), allocator)
	if f_err != .None {
		return f_err
	}
	dmap, d_err := make(map[string]struct{}, max(32, expected_files / 2), allocator)
	if d_err != .None {
		delete(fmap)
		return d_err
	}
	sc.base_fs = base_fs
	sc.arena = a
	sc.known_files = fmap
	sc.known_dirs = dmap
	return .None
}

@(private = "file")
_snapshot_cache_destroy :: proc(sc: ^_Snapshot_FS_Cache) {
	if sc == nil {
		return
	}
	delete(sc.known_files)
	delete(sc.known_dirs)
	sc^ = {}
}

@(private = "file")
_snapshot_cache_record_dir :: proc(sc: ^_Snapshot_FS_Cache, owned_dir: string) {
	dir := owned_dir
	for len(dir) > 0 {
		if _, seen := sc.known_dirs[dir]; seen {
			break
		}
		sc.known_dirs[dir] = {}
		parent := resolver.dirname(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
}

@(private = "file")
_snapshot_cache_record_file :: proc(sc: ^_Snapshot_FS_Cache, owned_path: string) {
	if len(owned_path) == 0 {
		return
	}
	sc.known_files[owned_path] = {}
	_snapshot_cache_record_dir(sc, resolver.dirname(owned_path))
}

@(private = "file", require_results)
_snapshot_fs_hooks :: proc "contextless" (sc: ^_Snapshot_FS_Cache) -> resolver.FS_Hooks {
	return resolver.FS_Hooks{
		user_data   = sc,
		file_exists = _snapshot_file_exists,
		dir_exists  = _snapshot_dir_exists,
		read_file   = _snapshot_read_file,
		realpath    = _snapshot_realpath,
	}
}

@(private = "file")
_snapshot_file_exists :: proc(ud: rawptr, path: string) -> bool {
	sc := (^_Snapshot_FS_Cache)(ud)
	if sc == nil || len(path) == 0 {
		return false
	}
	if _, ok := sc.known_files[path]; ok {
		return true
	}
	if _, is_dir := sc.known_dirs[path]; is_dir {
		return false
	}
	if sc.base_fs.file_exists == nil {
		return false
	}
	if sc.base_fs.file_exists(sc.base_fs.user_data, path) {
		if owned, err := arena.alloc_string(sc.arena, path); err == nil {
			_snapshot_cache_record_file(sc, owned)
		}
		return true
	}
	return false
}

@(private = "file")
_snapshot_dir_exists :: proc(ud: rawptr, path: string) -> bool {
	sc := (^_Snapshot_FS_Cache)(ud)
	if sc == nil || len(path) == 0 {
		return false
	}
	if _, ok := sc.known_dirs[path]; ok {
		return true
	}
	if _, is_file := sc.known_files[path]; is_file {
		return false
	}
	if sc.base_fs.dir_exists == nil {
		return false
	}
	if sc.base_fs.dir_exists(sc.base_fs.user_data, path) {
		if owned, err := arena.alloc_string(sc.arena, path); err == nil {
			_snapshot_cache_record_dir(sc, owned)
		}
		return true
	}
	return false
}

@(private = "file")
_snapshot_read_file :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	sc := (^_Snapshot_FS_Cache)(ud)
	if sc == nil || sc.base_fs.read_file == nil {
		return "", false
	}
	return sc.base_fs.read_file(sc.base_fs.user_data, path, a)
}

@(private = "file")
_snapshot_realpath :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	sc := (^_Snapshot_FS_Cache)(ud)
	if sc == nil || sc.base_fs.realpath == nil {
		return "", false
	}
	return sc.base_fs.realpath(sc.base_fs.user_data, path, a)
}

// =============================================================================
// Internal tsconfig Bridge & Disk Directory Discovery
// =============================================================================

@(private = "file")
_Fs_Reader_Adapter :: struct {
	fs: resolver.FS_Hooks,
	a:  ^arena.Arena,
}

@(private = "file")
_fs_hooks_as_file_reader :: proc(path: string, alloc: mem.Allocator, ud: rawptr) -> (string, bool) {
	_ = alloc
	ad := (^_Fs_Reader_Adapter)(ud)
	if ad == nil || ad.fs.read_file == nil || ad.a == nil {
		return "", false
	}
	return ad.fs.read_file(ad.fs.user_data, path, ad.a)
}

@(private = "package")
MAX_WALK_DEPTH :: 256

@(private = "file")
_Portable_Dir_Id :: struct {
	dev: u64,
	ino: u128,
}

@(private = "package")
_walk_tsconfig_dir_portable :: proc(
	a: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	abs_dir: string,
	rel_dir: string,
	extra_exts: []string,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
	depth: int = 0,
) {
	visited, v_err := make(map[_Portable_Dir_Id]struct{}, 32, scratch_alloc)
	if v_err != .None {
		return
	}
	defer delete(visited)
	_walk_tsconfig_dir_portable_inner(a, cfg, abs_dir, rel_dir, extra_exts, out, &visited, scratch_alloc, depth)
}

@(private = "file")
_walk_tsconfig_dir_portable_inner :: proc(
	a: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	abs_dir: string,
	rel_dir: string,
	extra_exts: []string,
	out: ^[dynamic]string,
	visited: ^map[_Portable_Dir_Id]struct{},
	scratch_alloc: mem.Allocator,
	depth: int,
) {
	if depth >= MAX_WALK_DEPTH {
		return
	}
	if dir_fi, stat_err := os.stat(abs_dir, scratch_alloc); stat_err == nil {
		dir_id := _Portable_Dir_Id{dev = dir_fi.device, ino = dir_fi.inode}
		os.file_info_delete(dir_fi, scratch_alloc)
		if dir_id.ino != 0 {
			if dir_id in visited^ {
				return
			}
			visited^[dir_id] = {}
		}
	}
	entries, err := os.read_all_directory_by_path(abs_dir, scratch_alloc)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, scratch_alloc)

	if len(entries) > 1 {
		slice.sort_by(entries, proc(x, y: os.File_Info) -> bool {
			return x.name < y.name
		})
	}

	for fi in entries {
		name := fi.name
		if len(name) == 0 || name == "." || name == ".." {
			continue
		}

		child_rel: string
		if len(rel_dir) == 0 {
			child_rel, _ = arena.alloc_string(a, name)
		} else {
			child_rel, _ = arena.alloc_concat(a, rel_dir, "/", name)
		}
		child_abs := _join_norm_arena(a, abs_dir, name)

		if fi.type == .Directory {
			if name == ".git" {
				continue
			}
			if tsconfig.tsconfig_is_dir_excluded(cfg, child_rel) {
				continue
			}
			_walk_tsconfig_dir_portable_inner(a, cfg, child_abs, child_rel, extra_exts, out, visited, scratch_alloc, depth + 1)
		} else if fi.type == .Regular || (fi.type == .Symlink && os.is_file(child_abs)) {
			if tsconfig.tsconfig_matches_file_with_extensions(cfg, child_rel, extra_exts) {
				_, _ = append(out, child_abs)
			}
		}
	}
}

// =============================================================================
// Internal Utility Helpers
// =============================================================================

@(private = "file")
MAX_AUTO_TYPE_PACKAGES :: 256

@(private = "file")
MAX_TYPE_ROOT_ANCESTORS :: 32

@(private = "file", require_results)
_program_is_external_module :: proc "contextless" (
	prog: ^ast.Program,
	desc: source.Source_Descriptor,
	has_mr: bool,
	mr: ^syntax.Module_Record,
) -> bool {
	if desc.module_kind == .Module {
		return true
	}
	if desc.module_kind == .Script {
		return false
	}
	if prog != nil && ((.Has_Top_Level_Await in prog.flags) || (.Import_Meta in prog.present_kinds)) {
		return true
	}
	if has_mr && mr != nil && mr.has_module_syntax {
		return true
	}
	if prog == nil {
		return false
	}
	for stmt in prog.body {
		#partial switch s in stmt {
		case ^ast.Import_Declaration,
		     ^ast.Export_Declaration,
		     ^ast.Export_Named_Declaration,
		     ^ast.Export_From_Declaration,
		     ^ast.Export_Default_Declaration,
		     ^ast.Export_All_Declaration,
		     ^ast.Ts_Export_Assignment:
			if s != nil {
				return true
			}
		case ^ast.Ts_Import_Equals_Declaration:
			if s != nil {
				if _, is_ext := s.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_join_path_stack :: proc "contextless" (buf: []u8, base, rel: string) -> (string, bool) {
	if len(base) == 0 || base == "." {
		if len(rel) > len(buf) {
			return "", false
		}
		copy(buf[:len(rel)], rel)
		return string(buf[:len(rel)]), true
	}
	has_sep := base[len(base) - 1] == '/'
	needed := len(base) + len(rel) + (0 if has_sep else 1)
	if needed > len(buf) {
		return "", false
	}
	copy(buf[:len(base)], base)
	w := len(base)
	if !has_sep {
		buf[w] = '/'
		w += 1
	}
	copy(buf[w:w + len(rel)], rel)
	return string(buf[:w + len(rel)]), true
}

@(private = "file", require_results)
_auto_types_dir_exists :: proc(fs: resolver.FS_Hooks, using_os_fs: bool, dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if using_os_fs {
		return os.is_directory(dir)
	}
	if fs.dir_exists != nil {
		return fs.dir_exists(fs.user_data, dir)
	}
	return false
}

@(private = "file", require_results)
_auto_types_has_git_marker :: proc(fs: resolver.FS_Hooks, using_os_fs: bool, dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	buf: [1024]u8 = ---
	git_path, ok := _join_path_stack(buf[:], dir, ".git")
	if !ok {
		return false
	}
	if using_os_fs {
		return os.exists(git_path)
	}
	if fs.dir_exists != nil && fs.dir_exists(fs.user_data, git_path) {
		return true
	}
	if fs.file_exists != nil && fs.file_exists(fs.user_data, git_path) {
		return true
	}
	return false
}

// Auto-discover visible `@types/*` (or explicit `typeRoots/*`) packages when `compilerOptions.types`
// is omitted, matching TypeScript's automatic type acquisition while bounding ancestor walks at
// repository `.git` boundaries and capping total auto-discovered packages for OOM safety.
@(private = "file")
_enqueue_auto_discovered_types :: proc(
	p: ^Program,
	res: ^resolver.Resolver,
	fs: resolver.FS_Hooks,
	using_os_fs: bool,
	base_dir: string,
	explicit_type_roots: []string,
	has_explicit_type_roots: bool,
	pending_files: ^[dynamic]_Pending_User_File,
	user_path_to_idx: ^map[string]int,
	allocator: mem.Allocator,
) {
	is_mem_vfs := !using_os_fs && fs.read_file == _mem_vfs_read_file
	if !using_os_fs && !is_mem_vfs {
		return
	}

	roots, r_err := make([dynamic]string, 0, 4, allocator)
	if r_err != .None {
		return
	}
	defer delete(roots)

	if has_explicit_type_roots {
		for tr in explicit_type_roots {
			if len(tr) == 0 {
				continue
			}
			if _auto_types_dir_exists(fs, using_os_fs, tr) {
				_, _ = append(&roots, tr)
			}
		}
	} else {
		cur_dir := base_dir
		for _ in 0 ..< MAX_TYPE_ROOT_ANCESTORS {
			if len(cur_dir) == 0 {
				break
			}
			cand_buf: [1024]u8 = ---
			if cand, ok := _join_path_stack(cand_buf[:], cur_dir, "node_modules/@types"); ok {
				if _auto_types_dir_exists(fs, using_os_fs, cand) {
					if owned, a_err := arena.alloc_string(&p.arena, cand); a_err == nil {
						_, _ = append(&roots, owned)
					}
				}
			}
			if _auto_types_has_git_marker(fs, using_os_fs, cur_dir) {
				break
			}
			if cur_dir == "." || cur_dir == "/" {
				break
			}
			parent := resolver.dirname(cur_dir)
			if parent == cur_dir || len(parent) == 0 {
				break
			}
			cur_dir = parent
		}
	}

	if len(roots) == 0 {
		return
	}

	types_anchor := _join_norm_arena(&p.arena, base_dir, "__tsconfig_types__.ts")
	seen_pkgs, sp_err := make(map[string]struct{}, 32, allocator)
	if sp_err != .None {
		return
	}
	defer delete(seen_pkgs)

	total_enqueued := 0
	for tr_dir in roots {
		if total_enqueued >= MAX_AUTO_TYPE_PACKAGES {
			break
		}
		_discover_and_enqueue_type_root(
			p,
			res,
			fs,
			using_os_fs,
			tr_dir,
			types_anchor,
			has_explicit_type_roots,
			&seen_pkgs,
			&total_enqueued,
			pending_files,
			user_path_to_idx,
			allocator,
		)
	}
}

@(private = "file")
_discover_and_enqueue_type_root :: proc(
	p: ^Program,
	res: ^resolver.Resolver,
	fs: resolver.FS_Hooks,
	using_os_fs: bool,
	tr_dir: string,
	types_anchor: string,
	has_explicit_type_roots: bool,
	seen_pkgs: ^map[string]struct{},
	total_enqueued: ^int,
	pending_files: ^[dynamic]_Pending_User_File,
	user_path_to_idx: ^map[string]int,
	allocator: mem.Allocator,
) {
	pkg_names, pn_err := make([dynamic]string, 0, 16, allocator)
	if pn_err != .None {
		return
	}
	defer delete(pkg_names)

	os_entries: []os.File_Info
	defer if len(os_entries) > 0 {
		os.file_info_slice_delete(os_entries, allocator)
	}

	if using_os_fs {
		entries, err := os.read_all_directory_by_path(tr_dir, allocator)
		if err != nil || len(entries) == 0 {
			if len(entries) > 0 {
				os.file_info_slice_delete(entries, allocator)
			}
			return
		}
		os_entries = entries
		child_buf: [1024]u8 = ---
		for fi in os_entries {
			name := fi.name
			if len(name) == 0 || name[0] == '.' {
				continue
			}
			is_pkg_dir := fi.type == .Directory
			if !is_pkg_dir && fi.type == .Symlink {
				if child_path, ok := _join_path_stack(child_buf[:], tr_dir, name); ok {
					is_pkg_dir = os.is_directory(child_path)
				}
			}
			if is_pkg_dir {
				_, _ = append(&pkg_names, name)
			}
		}
	} else {
		vfs := (^_Mem_Vfs)(fs.user_data)
		if vfs == nil {
			return
		}
		prefix_len := len(tr_dir)
		has_trailing := prefix_len > 0 && tr_dir[prefix_len - 1] == '/'
		for dpath in vfs.dirs {
			if len(dpath) <= prefix_len {
				continue
			}
			if dpath[:prefix_len] != tr_dir {
				continue
			}
			rest := dpath[prefix_len:]
			if !has_trailing {
				if len(rest) == 0 || rest[0] != '/' {
					continue
				}
				rest = rest[1:]
			}
			if len(rest) == 0 || rest[0] == '.' || strings.index_byte(rest, '/') >= 0 {
				continue
			}
			_, _ = append(&pkg_names, rest)
		}
	}

	if len(pkg_names) == 0 {
		return
	}
	if len(pkg_names) > 1 {
		slice.sort(pkg_names[:])
	}

	at_buf: [512]u8 = ---
	for pkg_name in pkg_names {
		if total_enqueued^ >= MAX_AUTO_TYPE_PACKAGES {
			break
		}
		if _, seen := seen_pkgs^[pkg_name]; seen {
			continue
		}
		owned_name, own_err := arena.alloc_string(&p.arena, pkg_name)
		if own_err != nil {
			continue
		}
		seen_pkgs^[owned_name] = {}

		rm: resolver.Resolved_Module
		if has_explicit_type_roots {
			rm = resolver.resolve_type_reference_directive(res, owned_name, types_anchor)
		} else {
			if at_spec, ok := _join_path_stack(at_buf[:], "@types", owned_name); ok {
				rm = resolver.resolve_module(res, types_anchor, at_spec, .Type_Import)
			}
			if !resolver.resolved_is_found(rm) {
				rm = resolver.resolve_type_reference_directive(res, owned_name, types_anchor)
			}
		}

		if resolver.resolved_is_found(rm) && rm.kind != .Ambient_Module {
			target_path := _norm_owned(&p.arena, rm.resolved_path)
			_, _ = _enqueue_user_file(
				pending_files,
				user_path_to_idx,
				target_path,
				.Type_Def,
				rm.is_external_library || _is_in_node_modules(target_path),
				allocator,
			)
			total_enqueued^ += 1
		}
	}
}

@(private = "file", require_results)
_enqueue_user_file :: proc(
	pending: ^[dynamic]_Pending_User_File,
	path_to_idx: ^map[string]int,
	norm_path: string,
	kind: Program_File_Kind,
	is_external_lib: bool,
	allocator: mem.Allocator,
) -> (
	idx: int,
	is_new: bool,
) {
	if existing, ok := path_to_idx[norm_path]; ok {
		return existing, false
	}
	if len(pending) >= MAX_PROGRAM_FILES {
		return -1, false
	}

	edges, e_err := make([dynamic]_Pending_Edge, 0, 4, allocator)
	if e_err != .None {
		return -1, false
	}
	unres, u_err := make([dynamic]_Pending_Unresolved, 0, 2, allocator)
	if u_err != .None {
		delete(edges)
		return -1, false
	}

	new_idx := len(pending)
	_, app_err := append(pending, _Pending_User_File{
		path            = norm_path,
		kind            = kind,
		is_external_lib = is_external_lib,
		edges           = edges,
		unresolved      = unres,
	})
	if app_err != .None {
		delete(edges)
		delete(unres)
		return -1, false
	}
	path_to_idx[norm_path] = new_idx
	return new_idx, true
}

@(private = "file", require_results)
_fs_read_file :: proc(fs: resolver.FS_Hooks, path: string, a: ^arena.Arena) -> (string, bool) {
	if fs.read_file == nil {
		return "", false
	}
	return fs.read_file(fs.user_data, path, a)
}

@(private = "file")
_collect_import_type_reqs :: proc(
	prog: ^ast.Program,
	file_reqs: ^[dynamic]_File_Mod_Req,
	allocator: mem.Allocator,
) {
	if prog == nil || file_reqs == nil {
		return
	}
	walk_ctx: ast.Walk_Ctx
	ast.walk_ctx_init(&walk_ctx, allocator, file_reqs)
	defer ast.walk_ctx_destroy(&walk_ctx)

	visitor := ast.Visitor{
		kind_filter = {.Ts_Import_Type},
		enter_node  = proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			it, ok := node.(^ast.Ts_Import_Type)
			if !ok || it == nil || it.source == nil || len(it.source.value) == 0 {
				return .Continue
			}
			reqs := (^[dynamic]_File_Mod_Req)(ctx.user_data)
			spec := string(it.source.value)
			req_span := it.source.span if sp.is_valid(it.source.span) else it.span
			_, _ = append(reqs, _File_Mod_Req{
				specifier   = spec,
				span        = req_span,
				import_kind = .Type_Import,
				allow_json  = _import_type_has_json_attr(it.options),
			})
			return .Continue
		},
	}
	ast.walk_program(prog, &visitor, &walk_ctx)
}

@(private = "file", require_results)
_has_json_import_attr :: proc "contextless" (attrs: []syntax.Import_Attribute) -> bool {
	for attr in attrs {
		if string(attr.key.name) == "type" && string(attr.value.name) == "json" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_with_clause_has_json_attr :: proc "contextless" (wc: ^ast.With_Clause) -> bool {
	if wc == nil {
		return false
	}
	for entry in wc.with_entries {
		if entry == nil || entry.value == nil || string(entry.value.value) != "json" {
			continue
		}
		key_str := ""
		switch k in entry.key {
		case ^ast.Ident_Name:
			if k != nil {
				key_str = k.name
			}
		case ^ast.String_Literal:
			if k != nil {
				key_str = string(k.value)
			}
		}
		if key_str == "type" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_obj_prop_static_key :: proc "contextless" (prop: ^ast.Object_Property) -> string {
	if prop == nil || (.Computed in prop.flags) {
		return ""
	}
	if prop.key == nil {
		return prop.ident_key.name
	}
	#partial switch k in prop.key {
	case ^ast.Ident_Name:
		return k.name if k != nil else ""
	case ^ast.String_Literal:
		return string(k.value) if k != nil else ""
	}
	return ""
}

@(private = "file", require_results)
_import_type_has_json_attr :: proc "contextless" (opts: ^ast.Object_Expr) -> bool {
	if opts == nil {
		return false
	}
	for item in opts.properties {
		prop, is_prop := item.(^ast.Object_Property)
		if !is_prop || prop == nil {
			continue
		}
		k := _obj_prop_static_key(prop)
		if k != "with" && k != "assert" {
			continue
		}
		inner_obj, is_obj := prop.value.(^ast.Object_Expr)
		if !is_obj || inner_obj == nil {
			continue
		}
		for inner_item in inner_obj.properties {
			ip, is_ip := inner_item.(^ast.Object_Property)
			if !is_ip || ip == nil {
				continue
			}
			if _obj_prop_static_key(ip) != "type" {
				continue
			}
			if sval, is_str := ip.value.(^ast.String_Literal); is_str && sval != nil && string(sval.value) == "json" {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_compute_file_is_esm_format :: proc(
	res: ^resolver.Resolver,
	file_path: string,
	mod_kind: tsconfig.Module_Kind,
) -> bool {
	if _ends_with_ascii_ci(file_path, ".mts") ||
	   _ends_with_ascii_ci(file_path, ".mjs") ||
	   _ends_with_ascii_ci(file_path, ".d.mts") {
		return true
	}
	if _ends_with_ascii_ci(file_path, ".cts") ||
	   _ends_with_ascii_ci(file_path, ".cjs") ||
	   _ends_with_ascii_ci(file_path, ".d.cts") {
		return false
	}
	switch mod_kind {
	case .Node16, .NodeNext:
		return resolver.file_is_esm_module(res, file_path)
	case .CommonJS, .None:
		return false
	case .ES2015, .ES2020, .ES2022, .ESNext, .Preserve:
		return true
	}
	return true
}

@(private = "file", require_results)
_mod_req_less :: proc(a, b: _File_Mod_Req) -> bool {
	if a.span.start != b.span.start {
		return a.span.start < b.span.start
	}
	if a.span.end != b.span.end {
		return a.span.end < b.span.end
	}
	if a.specifier != b.specifier {
		return a.specifier < b.specifier
	}
	return a.import_kind < b.import_kind
}

@(private = "file", require_results)
_norm_owned :: proc(a: ^arena.Arena, path: string) -> string {
	norm := resolver.normalize_path(a, path)
	// Always clone into `a` because `normalize_path` returns the input slice zero-copy when clean.
	cloned, err := arena.alloc_string(a, norm)
	if err != nil {
		return norm
	}
	return cloned
}

@(private = "package", require_results)
_join_norm_arena :: proc(a: ^arena.Arena, base, rel: string) -> string {
	joined := resolver.join_path(a, base, rel)
	cloned, err := arena.alloc_string(a, joined)
	if err != nil {
		return joined
	}
	return cloned
}

@(private = "file", require_results)
_resolve_root_path :: proc(a: ^arena.Arena, base_dir, raw: string) -> string {
	if len(raw) > 0 && (raw[0] == '/' || raw[0] == '\\') {
		return _norm_owned(a, raw)
	}
	if len(base_dir) == 0 || base_dir == "." {
		return _norm_owned(a, raw)
	}
	return _join_norm_arena(a, base_dir, raw)
}

@(private = "file", require_results)
_rebase_path_alloc :: proc(base_dir, raw: string, alloc: mem.Allocator) -> string {
	if len(raw) == 0 {
		return base_dir
	}
	if raw[0] == '/' || raw[0] == '\\' || len(base_dir) == 0 || base_dir == "." {
		buf: [1024]u8 = ---
		if norm, ok := _normalize_path_stack(buf[:], raw); ok {
			if cloned, err := strings.clone(norm, alloc); err == .None {
				return cloned
			}
		}
		if cloned, err := strings.clone(raw, alloc); err == .None {
			return cloned
		}
		return raw
	}

	joined, j_err := strings.concatenate([]string{base_dir, "/", raw}, alloc)
	if j_err != .None {
		return raw
	}
	buf: [1024]u8 = ---
	if norm, ok := _normalize_path_stack(buf[:], joined); ok {
		if norm == joined {
			return joined
		}
		if cloned, err := strings.clone(norm, alloc); err == .None {
			delete(joined, alloc)
			return cloned
		}
	}
	return joined
}

// Zero-allocation POSIX path normalizer into a caller-supplied buffer.
@(private = "file", require_results)
_normalize_path_stack :: proc "contextless" (buf: []u8, path: string) -> (string, bool) {
	if len(path) == 0 {
		return "", true
	}

	is_abs := path[0] == '/' || path[0] == '\\'
	MAX_SEGS :: 128
	segs: [MAX_SEGS]string = ---
	seg_count := 0

	i := 0
	n := len(path)
	for i < n {
		for i < n && (path[i] == '/' || path[i] == '\\') {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && path[i] != '/' && path[i] != '\\' {
			i += 1
		}
		seg := path[start:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			if seg_count > 0 && segs[seg_count - 1] != ".." {
				seg_count -= 1
			} else if !is_abs {
				if seg_count >= MAX_SEGS {
					return "", false
				}
				segs[seg_count] = ".."
				seg_count += 1
			}
			continue
		}
		if seg_count >= MAX_SEGS {
			return "", false
		}
		segs[seg_count] = seg
		seg_count += 1
	}

	if seg_count == 0 {
		if is_abs {
			return "/", true
		}
		return ".", true
	}

	needed := 0
	if is_abs {
		needed += 1
	}
	for s, idx in segs[:seg_count] {
		if idx > 0 {
			needed += 1
		}
		needed += len(s)
	}
	if needed > len(buf) {
		return "", false
	}

	w := 0
	if is_abs {
		buf[w] = '/'
		w += 1
	}
	for s, idx in segs[:seg_count] {
		if idx > 0 {
			buf[w] = '/'
			w += 1
		}
		copy(buf[w:w + len(s)], s)
		w += len(s)
	}
	return string(buf[:w]), true
}

@(private = "file", require_results)
_is_in_node_modules :: proc "contextless" (path: string) -> bool {
	i := 0
	n := len(path)
	for i < n {
		for i < n && (path[i] == '/' || path[i] == '\\') {
			i += 1
		}
		start := i
		for i < n && path[i] != '/' && path[i] != '\\' {
			i += 1
		}
		if path[start:i] == "node_modules" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ends_with_ascii_ci :: proc "contextless" (s, suffix: string) -> bool {
	if len(s) < len(suffix) {
		return false
	}
	tail := s[len(s) - len(suffix):]
	for i in 0 ..< len(suffix) {
		ca := tail[i]
		cb := suffix[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_options_is_zero :: proc "contextless" (opts: ^tsconfig.Compiler_Options) -> bool {
	if opts == nil {
		return true
	}
	return opts.present == {} &&
		!opts.strict &&
		!opts.strict_null_checks &&
		!opts.no_implicit_any &&
		!opts.strict_function_types &&
		!opts.strict_bind_call_apply &&
		!opts.strict_property_initialization &&
		!opts.no_implicit_this &&
		!opts.use_unknown_in_catch_variables &&
		!opts.always_strict &&
		!opts.exact_optional_property_types &&
		!opts.no_unchecked_indexed_access &&
		!opts.no_implicit_override &&
		!opts.no_implicit_returns &&
		!opts.no_fallthrough_cases_in_switch &&
		!opts.no_property_access_from_index_signature &&
		!opts.verbatim_module_syntax &&
		!opts.isolated_modules &&
		!opts.erasable_syntax_only &&
		!opts.es_module_interop &&
		!opts.allow_synthetic_default_imports &&
		!opts.force_consistent_casing_in_file_names &&
		!opts.skip_lib_check &&
		!opts.no_lib &&
		!opts.no_emit &&
		!opts.resolve_json_module &&
		!opts.allow_importing_ts_extensions &&
		!opts.allow_arbitrary_extensions &&
		!opts.allow_js &&
		!opts.check_js &&
		opts.module_detection == .Auto &&
		opts.target == .ES2015 &&
		opts.module == .ESNext &&
		opts.module_resolution == .Bundler &&
		opts.jsx == .None &&
		len(opts.jsx_import_source) == 0 &&
		len(opts.jsx_factory) == 0 &&
		len(opts.jsx_fragment_factory) == 0 &&
		len(opts.lib) == 0 &&
		len(opts.types) == 0 &&
		len(opts.type_roots) == 0 &&
		len(opts.base_url) == 0 &&
		len(opts.out_dir) == 0 &&
		len(opts.declaration_dir) == 0 &&
		len(opts.root_dir) == 0 &&
		len(opts.paths) == 0 &&
		len(opts.root_dirs) == 0 &&
		len(opts.custom_conditions) == 0
}

@(private = "file", require_results)
_clone_string_slice :: proc(a: ^arena.Arena, src: []string) -> []string {
	if len(src) == 0 {
		return nil
	}
	dst, err := arena.alloc_slice(a, string, len(src))
	if err != nil {
		return nil
	}
	for s, i in src {
		c, _ := arena.alloc_string(a, s)
		dst[i] = c
	}
	return dst
}

@(private = "file", require_results)
_clone_compiler_options :: proc(a: ^arena.Arena, src: ^tsconfig.Compiler_Options) -> tsconfig.Compiler_Options {
	dst := src^
	if len(src.jsx_import_source) > 0 {
		dst.jsx_import_source, _ = arena.alloc_string(a, src.jsx_import_source)
	}
	if len(src.jsx_factory) > 0 {
		dst.jsx_factory, _ = arena.alloc_string(a, src.jsx_factory)
	}
	if len(src.jsx_fragment_factory) > 0 {
		dst.jsx_fragment_factory, _ = arena.alloc_string(a, src.jsx_fragment_factory)
	}
	if len(src.base_url) > 0 {
		dst.base_url, _ = arena.alloc_string(a, src.base_url)
	}
	if len(src.out_dir) > 0 {
		dst.out_dir, _ = arena.alloc_string(a, src.out_dir)
	}
	if len(src.declaration_dir) > 0 {
		dst.declaration_dir, _ = arena.alloc_string(a, src.declaration_dir)
	}
	if len(src.root_dir) > 0 {
		dst.root_dir, _ = arena.alloc_string(a, src.root_dir)
	}
	dst.lib = _clone_string_slice(a, src.lib)
	dst.types = _clone_string_slice(a, src.types)
	dst.type_roots = _clone_string_slice(a, src.type_roots)
	dst.root_dirs = _clone_string_slice(a, src.root_dirs)
	dst.custom_conditions = _clone_string_slice(a, src.custom_conditions)

	if len(src.paths) > 0 {
		paths_dst, p_err := arena.alloc_slice(a, tsconfig.Path_Entry, len(src.paths))
		if p_err == nil {
			for pe, i in src.paths {
				pat, _ := arena.alloc_string(a, pe.pattern)
				paths_dst[i] = tsconfig.Path_Entry{
					pattern = pat,
					targets = _clone_string_slice(a, pe.targets),
				}
			}
			dst.paths = paths_dst
		}
	} else {
		dst.paths = nil
	}

	return dst
}

@(private = "file", require_results)
_clone_diag_into_arena :: proc(a: ^arena.Arena, d: diag.Diagnostic) -> diag.Diagnostic {
	out := d
	if len(d.tag) > 0 {
		out.tag, _ = arena.alloc_string(a, d.tag)
	}
	if len(d.expected) > 0 {
		out.expected, _ = arena.alloc_string(a, d.expected)
	}
	if len(d.found) > 0 {
		out.found, _ = arena.alloc_string(a, d.found)
	}
	if len(d.hint) > 0 {
		out.hint, _ = arena.alloc_string(a, d.hint)
	}
	if len(d.labels) > 0 {
		lbls, err := arena.alloc_slice(a, diag.Diag_Label, len(d.labels))
		if err == nil {
			for l, i in d.labels {
				cloned_l := l
				if len(l.text) > 0 {
					cloned_l.text, _ = arena.alloc_string(a, l.text)
				}
				lbls[i] = cloned_l
			}
			out.labels = lbls
		} else {
			out.labels = nil
		}
	}
	return out
}

// =============================================================================
// JSX Leading-Comment Pragma Extraction (`@jsx`, `@jsxFrag`, `@jsxImportSource`, `@jsxRuntime`)
// =============================================================================

@(private = "file")
_JSX_AST_KINDS :: ast.Ast_Kind_Set{.Jsx_Element, .Jsx_Fragment}

// Scan leading comments before the first statement/directive of `prog` for JSX pragmas.
// Zero allocations unless a pragma value is cloned into `a`.
@(private = "file", require_results)
_extract_jsx_pragmas :: proc(a: ^arena.Arena, prog: ^ast.Program, text: string) -> Jsx_File_Pragmas {
	res: Jsx_File_Pragmas
	if prog == nil || len(prog.comments) == 0 || len(text) == 0 {
		return res
	}

	first_code_start := u32(len(text))
	if len(prog.directives) > 0 && prog.directives[0] != nil {
		first_code_start = min(first_code_start, prog.directives[0].span.start)
	}
	if len(prog.body) > 0 {
		s := ast.stmt_span(prog.body[0])
		if sp.is_valid(s) {
			first_code_start = min(first_code_start, s.start)
		}
	}

	for c in prog.comments {
		if c.span.start >= first_code_start {
			break
		}
		lo := int(c.span.start)
		hi := int(c.span.end)
		if lo < 0 || hi > len(text) || hi <= lo + 2 {
			continue
		}
		body := text[lo + 2:hi]
		if c.kind == .Block {
			if len(body) >= 2 {
				body = body[:len(body) - 2]
			}
		}
		_parse_jsx_pragmas_in_comment(a, body, &res)
	}
	return res
}

@(private = "file")
_parse_jsx_pragmas_in_comment :: proc(a: ^arena.Arena, body: string, out: ^Jsx_File_Pragmas) {
	i := 0
	n := len(body)
	for i < n {
		// Scan line by line inside block or line comments.
		line_start := i
		for i < n && body[i] != '\n' && body[i] != '\r' {
			i += 1
		}
		line := body[line_start:i]
		for i < n && (body[i] == '\n' || body[i] == '\r') {
			i += 1
		}

		// Strip leading whitespace and JSDoc `*` markers.
		j := 0
		for j < len(line) && (line[j] == ' ' || line[j] == '\t' || line[j] == '*') {
			j += 1
		}
		if j >= len(line) || line[j] != '@' {
			continue
		}
		j += 1
		tag_start := j
		for j < len(line) && ((line[j] >= 'a' && line[j] <= 'z') || (line[j] >= 'A' && line[j] <= 'Z')) {
			j += 1
		}
		tag := line[tag_start:j]
		if j >= len(line) || (line[j] != ' ' && line[j] != '\t') {
			continue
		}
		for j < len(line) && (line[j] == ' ' || line[j] == '\t') {
			j += 1
		}
		val_start := j
		for j < len(line) && line[j] != ' ' && line[j] != '\t' && line[j] != '*' {
			j += 1
		}
		val := line[val_start:j]
		if len(val) == 0 {
			continue
		}

		if strings.equal_fold(tag, "jsx") {
			out.jsx_factory, _ = arena.alloc_string(a, val)
		} else if strings.equal_fold(tag, "jsxFrag") {
			out.jsx_fragment_factory, _ = arena.alloc_string(a, val)
		} else if strings.equal_fold(tag, "jsxImportSource") {
			out.jsx_import_source, _ = arena.alloc_string(a, val)
		} else if strings.equal_fold(tag, "jsxRuntime") {
			if strings.equal_fold(val, "classic") {
				out.jsx_runtime = .Classic
			} else if strings.equal_fold(val, "automatic") {
				out.jsx_runtime = .Automatic
			}
		}
	}
}
