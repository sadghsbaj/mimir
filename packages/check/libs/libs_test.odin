package libs

import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:ast"
import "mimir:diag"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
Vfs_Entry :: struct {
	path: string,
	body: string,
}

@(private = "file")
Vfs :: struct {
	entries:    []Vfs_Entry,
	read_count: int,
}

@(private = "file")
vfs_reader :: proc(path: string, alloc: mem.Allocator, user_data: rawptr) -> (string, bool) {
	_ = alloc
	vfs := (^Vfs)(user_data)
	if vfs == nil {
		return "", false
	}
	for e in vfs.entries {
		if e.path == path {
			vfs.read_count += 1
			return e.body, true
		}
	}
	return "", false
}

@(private = "file")
index_of_unit :: proc(set: ^Lib_Set, canonical: string) -> int {
	for u, i in set.units {
		if u.canonical_name == canonical {
			return i
		}
	}
	return -1
}

@(private = "file")
find_ts_lib_dir :: proc() -> (dir: string, owned: bool, ok: bool) {
	candidates := [?]string{
		"references/typescript/src/lib",
		"../../../references/typescript/src/lib",
	}
	for c in candidates {
		if os.is_dir(c) {
			return c, false, true
		}
	}
	env_dir, env_found := os.lookup_env("MIMIR_TS_LIB_DIR", context.allocator)
	if env_found {
		if len(env_dir) > 0 && os.is_dir(env_dir) {
			return env_dir, true, true
		}
		delete(env_dir, context.allocator)
	}
	return "", false, false
}

@(test)
test_builtin_prelude_parses_zero_errors_and_caches :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u1, ok1 := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok1)
	testing.expect(t, u1 != nil)
	testing.expect(t, !u1.has_errors)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, u1.program != nil)
	testing.expect(t, len(u1.program.body) > 50)
	testing.expect_value(t, u1.canonical_name, BUILTIN_CORE_PRELUDE_NAME)
	testing.expect_value(t, cache_count(&cache), 1)

	// Second load reuses exact cached unit without re-parsing.
	u2, ok2 := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok2)
	testing.expect_value(t, u2, u1)
	testing.expect_value(t, cache_count(&cache), 1)

	// Default options with no lib_dir/reader loads the built-in prelude.
	opts := tsconfig.default_compiler_options()
	set := cache_load_for_options(&cache, &opts, context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)
	testing.expect(t, !set.has_errors)
	testing.expect_value(t, len(set.units), 1)
	testing.expect_value(t, set.units[0], u1)
}

@(test)
test_canonical_lib_mapping_and_target_defaults :: proc(t: ^testing.T) {
	// Target defaults for ES2015..ESNext.
	testing.expect_value(t, target_default_lib(.ES2015), "lib.es6.d.ts")
	testing.expect_value(t, target_default_lib(.ES2016), "lib.es2016.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2017), "lib.es2017.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2018), "lib.es2018.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2019), "lib.es2019.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2020), "lib.es2020.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2021), "lib.es2021.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2022), "lib.es2022.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2023), "lib.es2023.full.d.ts")
	testing.expect_value(t, target_default_lib(.ES2024), "lib.es2024.full.d.ts")
	testing.expect_value(t, target_default_lib(.ESNext), "lib.esnext.full.d.ts")

	// Case-insensitive lib name mapping.
	f, ok := canonical_lib_filename("ES2022")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es2022.d.ts")

	f, ok = canonical_lib_filename("DOM")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.dom.d.ts")

	f, ok = canonical_lib_filename("es5")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es5.d.ts")

	f, ok = canonical_lib_filename("ES6")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es2015.d.ts")

	f, ok = canonical_lib_filename("es7")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es2016.d.ts")

	f, ok = canonical_lib_filename("ESNext.BigInt")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es2020.bigint.d.ts")

	f, ok = canonical_lib_filename("lib.es2024.promise.d.ts")
	testing.expect(t, ok)
	testing.expect_value(t, f, "lib.es2024.promise.d.ts")

	_, ok = canonical_lib_filename("nonexistent.lib")
	testing.expect(t, !ok)

	// TS source-tree filename fallbacks.
	testing.expect_value(t, source_tree_lib_filename("lib.es5.d.ts"), "es5.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.dom.d.ts"), "dom.generated.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.dom.iterable.d.ts"), "dom.iterable.generated.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.dom.asynciterable.d.ts"), "dom.asynciterable.generated.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.webworker.d.ts"), "webworker.generated.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.es6.d.ts"), "es2015.full.d.ts")
	testing.expect_value(t, source_tree_lib_filename("lib.d.ts"), "es5.full.d.ts")

	// Triple-slash parser edge cases.
	lib_name, parsed := parse_triple_slash_lib(` <reference lib="es2015" />`)
	testing.expect(t, parsed)
	testing.expect_value(t, lib_name, "es2015")

	lib_name, parsed = parse_triple_slash_lib(` <reference  lib = 'dom.iterable' />`)
	testing.expect(t, parsed)
	testing.expect_value(t, lib_name, "dom.iterable")

	_, parsed = parse_triple_slash_lib(` <reference no-default-lib="true"/>`)
	testing.expect(t, !parsed)

	_, parsed = parse_triple_slash_lib(` ECMAScript APIs`)
	testing.expect(t, !parsed)
}

@(test)
test_vfs_transitive_dag_ordering_and_caching :: proc(t: ^testing.T) {
	vfs := Vfs{
		entries = []Vfs_Entry{
			{
				path = "/libs/lib.es5.d.ts",
				body = `
					/// <reference no-default-lib="true"/>
					interface Object { toString(): string; }
				`,
			},
			{
				path = "/libs/lib.es2015.core.d.ts",
				body = `
					/// <reference lib="es5" />
					interface String { includes(s: string): boolean; }
				`,
			},
			{
				path = "/libs/lib.es2015.d.ts",
				body = `
					/// <reference lib="es5" />
					/// <reference lib="es2015.core" />
				`,
			},
			{
				path = "/libs/lib.es2022.array.d.ts",
				body = `
					/// <reference lib="es2015" />
					interface Array<T> { at(index: number): T | undefined; }
				`,
			},
			{
				path = "/libs/lib.es2022.d.ts",
				body = `
					/// <reference lib="es2015" />
					/// <reference lib="es2022.array" />
				`,
			},
		},
	}

	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		lib_dir   = "/libs",
		reader    = vfs_reader,
		user_data = &vfs,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	roots := [1]string{"ES2022"}
	set1 := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set1, context.allocator)

	testing.expect(t, !set1.has_errors)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(set1.units), 5)
	testing.expect_value(t, vfs.read_count, 5)

	// Deterministic topological order: base libs before dependents, zero duplicates.
	idx_es5 := index_of_unit(&set1, "lib.es5.d.ts")
	idx_core := index_of_unit(&set1, "lib.es2015.core.d.ts")
	idx_es2015 := index_of_unit(&set1, "lib.es2015.d.ts")
	idx_arr := index_of_unit(&set1, "lib.es2022.array.d.ts")
	idx_es2022 := index_of_unit(&set1, "lib.es2022.d.ts")

	testing.expect(t, idx_es5 >= 0 && idx_es5 < idx_core)
	testing.expect(t, idx_core < idx_es2015)
	testing.expect(t, idx_es2015 < idx_arr)
	testing.expect(t, idx_arr < idx_es2022)

	// Second load hits cache with zero VFS reads and identical AST pointers.
	set2 := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set2, context.allocator)
	testing.expect_value(t, vfs.read_count, 5)
	testing.expect_value(t, len(set2.units), len(set1.units))
	for i in 0 ..< len(set1.units) {
		testing.expect_value(t, set2.units[i], set1.units[i])
	}
}

@(test)
test_vfs_dag_cycle_safety_and_options :: proc(t: ^testing.T) {
	vfs := Vfs{
		entries = []Vfs_Entry{
			{
				path = "/cyc/es5.d.ts",
				body = `
					/// <reference lib="es2015" />
					interface A {}
				`,
			},
			{
				path = "/cyc/es2015.d.ts",
				body = `
					/// <reference lib="es5" />
					interface B {}
				`,
			},
		},
	}

	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		lib_dir   = "/cyc",
		reader    = vfs_reader,
		user_data = &vfs,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// Cycle terminates cleanly and loads both files via TS source-tree fallback names.
	roots := [1]string{"es2015"}
	set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)
	testing.expect(t, !set.has_errors)
	testing.expect_value(t, len(set.units), 2)

	// noLib = true returns empty set.
	opts_nolib := tsconfig.default_compiler_options()
	opts_nolib.no_lib = true
	set_nolib := cache_load_for_options(&cache, &opts_nolib, context.allocator, &bag)
	defer lib_set_destroy(&set_nolib, context.allocator)
	testing.expect(t, !set_nolib.has_errors)
	testing.expect_value(t, len(set_nolib.units), 0)

	// Explicit lib: [] returns empty set.
	opts_empty_lib := tsconfig.default_compiler_options()
	opts_empty_lib.present += {.Lib}
	set_empty := cache_load_for_options(&cache, &opts_empty_lib, context.allocator, &bag)
	defer lib_set_destroy(&set_empty, context.allocator)
	testing.expect(t, !set_empty.has_errors)
	testing.expect_value(t, len(set_empty.units), 0)

	// Missing lib emits DIAG_T_CANNOT_FIND_LIB.
	missing_roots := [1]string{"dom"}
	set_miss := cache_load_libs(&cache, missing_roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set_miss, context.allocator)
	testing.expect(t, set_miss.has_errors)
	found_diag := false
	for d in bag.items {
		if d.code == diag.DIAG_T_CANNOT_FIND_LIB {
			found_diag = true
			break
		}
	}
	testing.expect(t, found_diag)
}

@(test)
test_official_typescript_libs_real_world :: proc(t: ^testing.T) {
	lib_dir, owned, found := find_ts_lib_dir()
	if !found {
		log.info("Skipping test_official_typescript_libs_real_world: references/typescript/src/lib not present")
		return
	}
	defer if owned {
		delete(lib_dir, context.allocator)
	}

	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		lib_dir = lib_dir,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// 1. es5.d.ts (transitive: decorators + decorators.legacy + es5).
	{
		roots := [1]string{"es5"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)
		testing.expect(t, !set.has_errors)
		testing.expect_value(t, len(bag.items), 0)
		testing.expect(t, len(set.units) >= 1)
		idx_es5 := index_of_unit(&set, "lib.es5.d.ts")
		testing.expect(t, idx_es5 >= 0)
		idx_dec := index_of_unit(&set, "lib.decorators.d.ts")
		if idx_dec >= 0 {
			testing.expect(t, idx_dec < idx_es5)
		}
	}

	// 2. es2015.d.ts (transitive!).
	{
		roots := [1]string{"es2015"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)
		testing.expect(t, !set.has_errors)
		testing.expect_value(t, len(bag.items), 0)
		idx_es5 := index_of_unit(&set, "lib.es5.d.ts")
		idx_es2015 := index_of_unit(&set, "lib.es2015.d.ts")
		testing.expect(t, idx_es5 >= 0 && idx_es2015 > idx_es5)
		testing.expect(t, len(set.units) >= 10)
	}

	// 3. es2022.d.ts (transitive!) + dom.generated.d.ts.
	{
		roots := [2]string{"es2022", "dom"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)
		testing.expect(t, !set.has_errors)
		testing.expect_value(t, len(bag.items), 0)

		idx_es5 := index_of_unit(&set, "lib.es5.d.ts")
		idx_es2015 := index_of_unit(&set, "lib.es2015.d.ts")
		idx_es2022 := index_of_unit(&set, "lib.es2022.d.ts")
		idx_dom := index_of_unit(&set, "lib.dom.d.ts")

		testing.expect(t, idx_es5 >= 0)
		testing.expect(t, idx_es2015 > idx_es5)
		testing.expect(t, idx_es2022 > idx_es2015)
		testing.expect(t, idx_dom >= 0)

		for u in set.units {
			testing.expect(t, !u.has_errors)
			testing.expect(t, u.program != nil)
		}

		// Verify cache reuse on repeat load.
		cached_before := cache_count(&cache)
		set_repeat := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set_repeat, context.allocator)
		testing.expect_value(t, cache_count(&cache), cached_before)
		testing.expect_value(t, len(set_repeat.units), len(set.units))
		for i in 0 ..< len(set.units) {
			testing.expect_value(t, set_repeat.units[i], set.units[i])
		}
	}
}

@(private = "file")
_Fail_After_Alloc :: struct {
	backing:    mem.Allocator,
	allow_left: int,
}

@(private = "file")
_fail_after_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	fa := (^_Fail_After_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if fa.allow_left <= 0 {
			return nil, .Out_Of_Memory
		}
		fa.allow_left -= 1
	}
	return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
test_cache_load_libs_oom_no_double_free :: proc(t: ^testing.T) {
	// Sweep exact OOM points in `cache_load_libs` (including `visited` succeeding and `pending` failing)
	// to ensure zero double-frees and zero leaks under both tracking allocator and ASan.
	for allow in 0 ..= 3 {
		fa := _Fail_After_Alloc{
			backing    = context.allocator,
			allow_left = 100, // allow cache_init to succeed first
		}
		f_alloc := mem.Allocator{
			procedure = _fail_after_alloc_proc,
			data      = &fa,
		}

		cache: Lib_Cache
		testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
			lib_dir = "/libs",
		}, f_alloc), nil)
		defer cache_destroy(&cache)

		fa.allow_left = allow
		roots := [1]string{"es5"}
		set := cache_load_libs(&cache, roots[:], context.allocator)
		defer lib_set_destroy(&set, context.allocator)
		testing.expect(t, set.has_errors, "OOM during cache_load_libs sets has_errors")
	}
}

@(test)
test_lib_path_traversal_rejected :: proc(t: ^testing.T) {
	vfs := Vfs{
		entries = []Vfs_Entry{
			{
				path = "/secret.d.ts",
				body = `declare const SECRET: string;`,
			},
			{
				path = "/libs/../secret.d.ts",
				body = `declare const SECRET_REL: string;`,
			},
			{
				path = "/libs/..\\secret.d.ts",
				body = `declare const SECRET_BS: string;`,
			},
			{
				path = "/libs/sub/nested.d.ts",
				body = `declare const NESTED: string;`,
			},
			{
				path = "/libs/lib.es5.d.ts",
				body = `
					/// <reference lib="../secret.d.ts" />
					/// <reference lib="..\\secret.d.ts" />
					/// <reference lib="sub/nested.d.ts" />
					/// <reference lib="sub\\nested.d.ts" />
					/// <reference lib=".." />
					interface Object { toString(): string; }
				`,
			},
		},
	}

	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		lib_dir   = "/libs",
		reader    = vfs_reader,
		user_data = &vfs,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	// 1. Direct traversal attempts via `cache_load_lib` must be rejected before invoking reader.
	bad_names := [?]string{
		"../secret.d.ts",
		"..\\secret.d.ts",
		"sub/nested.d.ts",
		"sub\\nested.d.ts",
		"..",
		".",
		"foo..bar.d.ts",
	}
	for bad in bad_names {
		u, ok := cache_load_lib(&cache, bad, &bag)
		testing.expect(t, !ok && u == nil, "unsafe lib name must be rejected")
	}
	testing.expect_value(t, vfs.read_count, 0)
	testing.expect_value(t, len(bag.items), len(bad_names))

	// 2. Direct traversal via `cache_load_libs` must also fail before touching reader.
	bad_set := cache_load_libs(&cache, bad_names[:], context.allocator, &bag)
	defer lib_set_destroy(&bad_set, context.allocator)
	testing.expect(t, bad_set.has_errors)
	testing.expect_value(t, len(bad_set.units), 0)
	testing.expect_value(t, vfs.read_count, 0)

	// 3. Triple-slash `/// <reference lib="..." />` traversal directives inside a valid `.d.ts`
	//    must be stripped and NEVER passed to the reader.
	good_roots := [1]string{"es5"}
	set := cache_load_libs(&cache, good_roots[:], context.allocator)
	defer lib_set_destroy(&set, context.allocator)
	testing.expect(t, !set.has_errors)
	testing.expect_value(t, len(set.units), 1)
	testing.expect_value(t, vfs.read_count, 1)
	testing.expect_value(t, len(set.units[0].referenced_libs), 0)
}

@(test)
test_builtin_prelude_dom_event_maps_and_generator_next :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u, ok := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok && u != nil && !u.has_errors)
	testing.expect_value(t, len(bag.items), 0)

	// Verify DOM event maps & specialized event interfaces are present in the prelude source.
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface HTMLElementEventMap"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface DocumentEventMap"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface WindowEventMap"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface KeyboardEvent"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface MouseEvent"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "next(value: TNext)"))
	// Confirm key interfaces parsed cleanly into the program AST.
	testing.expect(t, u.program != nil && len(u.program.body) > 100)
}

@(private = "file")
find_interface_decl :: proc(prog: ^ast.Program, name: string) -> ^ast.Ts_Interface_Declaration {
	for stmt in prog.body {
		if iface, ok := stmt.(^ast.Ts_Interface_Declaration); ok && iface != nil && iface.name != nil {
			if iface.name.name == name {
				return iface
			}
		}
	}
	return nil
}

@(private = "file")
has_type_alias_decl :: proc(prog: ^ast.Program, name: string) -> bool {
	for stmt in prog.body {
		if ta, ok := stmt.(^ast.Ts_Type_Alias_Declaration); ok && ta != nil && ta.name != nil {
			if ta.name.name == name {
				return true
			}
		}
	}
	return false
}

@(private = "file")
has_namespace_decl :: proc(prog: ^ast.Program, name: string) -> bool {
	for stmt in prog.body {
		if ns, ok := stmt.(^ast.Ts_Module_Declaration); ok && ns != nil {
			#partial switch n in ns.name {
			case ^ast.Binding_Ident:
				if n != nil && n.name == name {
					return true
				}
			case ^ast.Ident_Name:
				if n != nil && n.name == name {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
has_var_decl :: proc(prog: ^ast.Program, name: string) -> bool {
	for stmt in prog.body {
		if vd, ok := stmt.(^ast.Variable_Declaration); ok && vd != nil {
			for decl in vd.declarations {
				if bi, bi_ok := decl.binding.(^ast.Binding_Ident); bi_ok && bi != nil && bi.name == name {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
interface_has_member :: proc(iface: ^ast.Ts_Interface_Declaration, member_name: string) -> bool {
	if iface == nil || iface.body == nil {
		return false
	}
	for sig in iface.body.body {
		#partial switch s in sig {
		case ^ast.Ts_Method_Signature:
			if s != nil {
				if id, ok := s.key.(^ast.Ident_Name); ok && id != nil && id.name == member_name {
					return true
				}
			}
		case ^ast.Ts_Property_Signature:
			if s != nil {
				if s.key == nil {
					if s.ident_key.name == member_name {
						return true
					}
				} else if id, ok := s.key.(^ast.Ident_Name); ok && id != nil && id.name == member_name {
					return true
				}
			}
		}
	}
	return false
}

@(test)
test_builtin_prelude_es2022_and_web_api_declarations :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u, ok := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok && u != nil && !u.has_errors && u.program != nil)
	testing.expect_value(t, len(bag.items), 0)
	prog := u.program

	// 1. Function keeps lib.es5.d.ts shape without synthetic call signature.
	fn_iface := find_interface_decl(prog, "Function")
	testing.expect(t, fn_iface != nil && fn_iface.body != nil)
	if fn_iface != nil && fn_iface.body != nil {
		for sig in fn_iface.body.body {
			_, is_call := sig.(^ast.Ts_Call_Signature_Declaration)
			testing.expect(t, !is_call, "Function must not declare a synthetic call signature")
		}
	}

	// 2. Error hierarchy + Error.toString().
	err_iface := find_interface_decl(prog, "Error")
	testing.expect(t, interface_has_member(err_iface, "name"))
	testing.expect(t, interface_has_member(err_iface, "message"))
	testing.expect(t, interface_has_member(err_iface, "stack"))
	testing.expect(t, interface_has_member(err_iface, "cause"))
	testing.expect(t, interface_has_member(err_iface, "toString"))
	for err_name in ([?]string{
		"ErrorOptions", "ErrorConstructor", "AggregateError", "TypeError",
		"RangeError", "SyntaxError", "ReferenceError", "URIError", "EvalError",
	}) {
		testing.expect(t, find_interface_decl(prog, err_name) != nil, err_name)
	}

	// 3. ObjectConstructor completeness & Map/Set Iterable inheritance.
	obj_ctor := find_interface_decl(prog, "ObjectConstructor")
	for m in ([?]string{
		"isExtensible", "preventExtensions", "seal", "isSealed", "isFrozen",
		"getPrototypeOf", "setPrototypeOf", "defineProperty", "getOwnPropertyDescriptor",
		"getOwnPropertyNames", "getOwnPropertySymbols", "hasOwn", "fromEntries", "freeze",
	}) {
		testing.expect(t, interface_has_member(obj_ctor, m), m)
	}
	map_iface := find_interface_decl(prog, "Map")
	set_iface := find_interface_decl(prog, "Set")
	testing.expect(t, map_iface != nil && len(map_iface.extends) >= 1)
	testing.expect(t, set_iface != nil && len(set_iface.extends) >= 1)

	// 4. String ES2022 methods.
	str_iface := find_interface_decl(prog, "String")
	for m in ([?]string{"normalize", "codePointAt", "localeCompare", "matchAll", "replaceAll", "at"}) {
		testing.expect(t, interface_has_member(str_iface, m), m)
	}

	// 5. Proxy & Reflect.
	proxy_handler := find_interface_decl(prog, "ProxyHandler")
	testing.expect(t, interface_has_member(proxy_handler, "get"))
	testing.expect(t, interface_has_member(proxy_handler, "apply"))
	testing.expect(t, find_interface_decl(prog, "ProxyConstructor") != nil)
	testing.expect(t, has_var_decl(prog, "Proxy"))
	testing.expect(t, has_namespace_decl(prog, "Reflect"))

	// 6. Binary & TypedArray (TS 5.7 generic with default = ArrayBufferLike) + TextEncoder/Decoder.
	testing.expect(t, find_interface_decl(prog, "ArrayBuffer") != nil)
	testing.expect(t, find_interface_decl(prog, "SharedArrayBuffer") != nil)
	testing.expect(t, has_type_alias_decl(prog, "ArrayBufferLike"))
	testing.expect(t, find_interface_decl(prog, "ArrayBufferView") != nil)
	testing.expect(t, find_interface_decl(prog, "DataView") != nil)
	for ta_name in ([?]string{
		"Uint8Array", "Int8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
		"Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array",
	}) {
		ta := find_interface_decl(prog, ta_name)
		testing.expect(t, ta != nil && ta.type_parameters != nil && len(ta.type_parameters.params) == 1, ta_name)
		if ta != nil && ta.type_parameters != nil && len(ta.type_parameters.params) == 1 {
			testing.expect(t, ta.type_parameters.params[0].default_type != nil, ta_name)
		}
	}
	testing.expect(t, find_interface_decl(prog, "TextEncoder") != nil)
	testing.expect(t, find_interface_decl(prog, "TextDecoder") != nil)

	// 7. Web / Fetch / Streams / Crypto / Performance globals.
	for ta in ([?]string{
		"BodyInit", "HeadersInit", "ReferrerPolicy", "RequestCache",
		"RequestCredentials", "RequestMode", "RequestRedirect", "ResponseType", "FormDataEntryValue",
	}) {
		testing.expect(t, has_type_alias_decl(prog, ta), ta)
	}
	for iface_name in ([?]string{
		"RequestInit", "ResponseInit", "ReadableStream", "ReadableStreamDefaultReader",
		"WritableStream", "TransformStream", "Blob", "File", "FormData", "URLSearchParams",
		"URL", "Headers", "Body", "Response", "Request", "AbortController", "AbortSignal",
		"Crypto", "SubtleCrypto", "Performance",
	}) {
		testing.expect(t, find_interface_decl(prog, iface_name) != nil, iface_name)
	}
	headers_iface := find_interface_decl(prog, "Headers")
	for m in ([?]string{"getSetCookie", "entries", "keys", "values", "forEach", "append", "delete", "get", "has", "set"}) {
		testing.expect(t, interface_has_member(headers_iface, m), m)
	}
	body_iface := find_interface_decl(prog, "Body")
	for m in ([?]string{"body", "bodyUsed", "arrayBuffer", "blob", "bytes", "formData", "json", "text"}) {
		testing.expect(t, interface_has_member(body_iface, m), m)
	}
	res_iface := find_interface_decl(prog, "Response")
	testing.expect(t, res_iface != nil && len(res_iface.extends) >= 1)
	testing.expect(t, has_var_decl(prog, "crypto"))
	testing.expect(t, has_var_decl(prog, "performance"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "canParse(url: string | URL, base?: string | URL): boolean;"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "readonly body: ReadableStream<Uint8Array<ArrayBuffer>> | null;"))
}

@(test)
test_builtin_prelude_dom_cssom_observers_messaging_crypto_intl :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u, ok := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok && u != nil && !u.has_errors && u.program != nil)
	testing.expect_value(t, len(bag.items), 0)
	prog := u.program

	// 1. Standard DOM / CSSOM / Nodes / Collections / Mixins / MathML & SVG.
	for iface_name in ([?]string{
		"StyleSheet", "CSSStyleSheet", "CSSRule", "CSSRuleList",
		"DOMRectReadOnly", "DOMRect", "DOMTokenList", "DocumentFragment", "ShadowRoot",
		"HTMLTemplateElement", "HTMLSlotElement", "FileList",
		"ChildNode", "ParentNode", "HTMLCollection", "HTMLCollectionOf",
		"CharacterData", "Text", "Comment", "Attr", "NamedNodeMap",
		"SVGElement", "MathMLElement",
	}) {
		testing.expect(t, find_interface_decl(prog, iface_name) != nil, iface_name)
	}
	for var_name in ([?]string{
		"StyleSheet", "CSSStyleSheet", "CSSRule", "CSSRuleList",
		"DOMRectReadOnly", "DOMRect", "CharacterData", "Text", "Comment",
		"Attr", "NamedNodeMap", "HTMLCollection", "SVGElement", "MathMLElement", "FileList",
	}) {
		testing.expect(t, has_var_decl(prog, var_name), var_name)
	}

	// Verify key DOM members used by real-world frameworks (e.g. Hono JSX DOM).
	css_sheet := find_interface_decl(prog, "CSSStyleSheet")
	for m in ([?]string{"cssRules", "ownerRule", "rules", "insertRule", "deleteRule", "replace", "replaceSync"}) {
		testing.expect(t, interface_has_member(css_sheet, m), m)
	}
	style_el := find_interface_decl(prog, "HTMLStyleElement")
	testing.expect(t, interface_has_member(style_el, "sheet"))
	node_iface := find_interface_decl(prog, "Node")
	for m in ([?]string{"insertBefore", "replaceChild", "contains", "hasChildNodes", "ownerDocument", "previousSibling"}) {
		testing.expect(t, interface_has_member(node_iface, m), m)
	}
	parent_node := find_interface_decl(prog, "ParentNode")
	for m in ([?]string{"children", "append", "prepend", "replaceChildren", "querySelector", "querySelectorAll"}) {
		testing.expect(t, interface_has_member(parent_node, m), m)
	}
	child_node := find_interface_decl(prog, "ChildNode")
	for m in ([?]string{"after", "before", "remove", "replaceWith"}) {
		testing.expect(t, interface_has_member(child_node, m), m)
	}
	doc_iface := find_interface_decl(prog, "Document")
	for m in ([?]string{"createDocumentFragment", "createElementNS", "createComment", "createTextNode", "adoptedStyleSheets"}) {
		testing.expect(t, interface_has_member(doc_iface, m), m)
	}

	// 2. Observers, Events, WebSocket, EventSource, Channels, WindowOrWorkerGlobalScope.
	for iface_name in ([?]string{
		"CompositionEvent", "FormDataEvent", "CloseEvent", "MessageEvent",
		"MutationObserver", "MutationRecord", "MutationObserverInit",
		"ResizeObserver", "ResizeObserverEntry", "ResizeObserverSize", "ResizeObserverOptions",
		"IntersectionObserver", "IntersectionObserverEntry", "IntersectionObserverInit",
		"WebSocket", "WebSocketEventMap", "EventSource", "EventSourceInit", "EventSourceEventMap",
		"BroadcastChannel", "MessageChannel", "MessagePort", "WindowOrWorkerGlobalScope",
	}) {
		testing.expect(t, find_interface_decl(prog, iface_name) != nil, iface_name)
	}
	for var_name in ([?]string{
		"CompositionEvent", "FormDataEvent", "CloseEvent", "MessageEvent",
		"MutationObserver", "ResizeObserver", "IntersectionObserver",
		"WebSocket", "EventSource", "BroadcastChannel", "MessageChannel", "MessagePort",
	}) {
		testing.expect(t, has_var_decl(prog, var_name), var_name)
	}
	for ta_name in ([?]string{
		"RequestInfo", "BinaryType",
		"MutationCallback", "ResizeObserverCallback", "IntersectionObserverCallback",
	}) {
		testing.expect(t, has_type_alias_decl(prog, ta_name), ta_name)
	}
	evt_iface := find_interface_decl(prog, "Event")
	testing.expect(t, interface_has_member(evt_iface, "isTrusted"))
	win_iface := find_interface_decl(prog, "Window")
	testing.expect(t, win_iface != nil && len(win_iface.extends) >= 2)

	// 3. WebCrypto, Cache API, ES2021 WeakRef/FinalizationRegistry, and ES2022 Intl.
	for iface_name in ([?]string{
		"Cache", "CacheStorage", "CacheQueryOptions", "MultiCacheQueryOptions",
		"Algorithm", "RsaHashedImportParams", "RsaPssParams", "EcdsaParams",
		"EcKeyImportParams", "HmacImportParams", "RsaOtherPrimesInfo", "JsonWebKey", "CryptoKeyPair",
		"WeakRef", "WeakRefConstructor", "FinalizationRegistry", "FinalizationRegistryConstructor",
	}) {
		testing.expect(t, find_interface_decl(prog, iface_name) != nil, iface_name)
	}
	for ta_name in ([?]string{
		"AlgorithmIdentifier", "HashAlgorithmIdentifier", "KeyAlgorithm",
		"NamedCurve", "KeyFormat", "KeyType", "KeyUsage",
	}) {
		testing.expect(t, has_type_alias_decl(prog, ta_name), ta_name)
	}
	for var_name in ([?]string{"Cache", "CacheStorage", "caches", "WeakRef", "FinalizationRegistry", "eval"}) {
		testing.expect(t, has_var_decl(prog, var_name), var_name)
	}
	testing.expect(t, has_namespace_decl(prog, "Intl"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "type LocalesArgument"))
	testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, "interface Segmenter"))
}

@(test)
test_builtin_prelude_import_meta :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u, ok := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok && u != nil && !u.has_errors && u.program != nil)
	testing.expect_value(t, len(bag.items), 0)

	im_iface := find_interface_decl(u.program, "ImportMeta")
	testing.expect(t, im_iface != nil, "ImportMeta interface must be declared in BUILTIN_CORE_PRELUDE_DTS")
	testing.expect(t, interface_has_member(im_iface, "url"), "ImportMeta must declare url: string")
	testing.expect(t, interface_has_member(im_iface, "resolve"), "ImportMeta must declare resolve(specifier: string): string")
}

@(test)
test_builtin_prelude_object_descriptors_and_typed_array_to_string_tag :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, {}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	u, ok := cache_load_prelude(&cache, &bag)
	testing.expect(t, ok && u != nil && !u.has_errors && u.program != nil)
	testing.expect_value(t, len(bag.items), 0)

	obj_ctor := find_interface_decl(u.program, "ObjectConstructor")
	testing.expect(t, obj_ctor != nil, "ObjectConstructor must exist")
	testing.expect(t, interface_has_member(obj_ctor, "getOwnPropertyDescriptors"), "ObjectConstructor must declare getOwnPropertyDescriptors")

	typed_arrays := [?]string{
		"Uint8Array",
		"Int8Array",
		"Uint8ClampedArray",
		"Int16Array",
		"Uint16Array",
		"Int32Array",
		"Uint32Array",
		"Float32Array",
		"Float64Array",
		"BigInt64Array",
		"BigUint64Array",
	}
	for name in typed_arrays {
		iface := find_interface_decl(u.program, name)
		testing.expect(t, iface != nil && iface.body != nil && len(iface.body.body) >= 1, name)
		expected_decl := strings.concatenate([]string{`readonly [Symbol.toStringTag]: "`, name, `";`}, context.allocator)
		defer delete(expected_decl, context.allocator)
		testing.expect(t, strings.contains(BUILTIN_CORE_PRELUDE_DTS, expected_decl), name)
	}
}
