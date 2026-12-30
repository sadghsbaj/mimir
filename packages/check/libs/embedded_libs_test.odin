package libs

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "mimir:ast"
import "mimir:diag"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_embedded_index_of_unit :: proc(set: ^Lib_Set, canonical: string) -> int {
	for u, i in set.units {
		if u.canonical_name == canonical {
			return i
		}
	}
	return -1
}

@(private = "file")
_unit_declares_interface_member :: proc(unit: ^Lib_Unit, iface_name: string, member_name: string) -> bool {
	if unit == nil || unit.program == nil {
		return false
	}
	for stmt in unit.program.body {
		iface, ok := stmt.(^ast.Ts_Interface_Declaration)
		if !ok || iface == nil || iface.name == nil || string(iface.name.name) != iface_name {
			continue
		}
		if len(member_name) == 0 {
			return true
		}
		if iface.body == nil {
			continue
		}
		for elem in iface.body.body {
			#partial switch m in elem {
			case ^ast.Ts_Property_Signature:
				if m != nil {
					if m.key == nil {
						if string(m.ident_key.name) == member_name {
							return true
						}
					} else if id, is_id := m.key.(^ast.Ident_Name); is_id && id != nil && string(id.name) == member_name {
						return true
					}
				}
			case ^ast.Ts_Method_Signature:
				if m != nil {
					if id, is_id := m.key.(^ast.Ident_Name); is_id && id != nil && string(id.name) == member_name {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file")
_set_declares_interface_member :: proc(set: ^Lib_Set, iface_name: string, member_name: string) -> bool {
	for u in set.units {
		if _unit_declares_interface_member(u, iface_name, member_name) {
			return true
		}
	}
	return false
}

@(private = "file")
_set_declares_var :: proc(set: ^Lib_Set, var_name: string) -> bool {
	for u in set.units {
		if u == nil || u.program == nil {
			continue
		}
		for stmt in u.program.body {
			vd, ok := stmt.(^ast.Variable_Declaration)
			if !ok || vd == nil {
				continue
			}
			for decl in vd.declarations {
				if id, is_id := decl.binding.(^ast.Binding_Ident); is_id && id != nil && string(id.name) == var_name {
					return true
				}
			}
		}
	}
	return false
}

@(test)
test_embedded_bundle_lookup_and_explicit_allocator :: proc(t: ^testing.T) {
	testing.expect(t, embedded_lib_count() >= 100, "embedded bundle must contain official TS lib.*.d.ts suite")

	e_es5, ok_es5 := embedded_lib_lookup("lib.es5.d.ts")
	testing.expect(t, ok_es5)
	testing.expect_value(t, e_es5.name, "lib.es5.d.ts")
	testing.expect(t, e_es5.raw_len > 100_000)

	e_dom, ok_dom := embedded_lib_lookup("<mimir:lib>/lib.dom.d.ts")
	testing.expect(t, ok_dom)
	testing.expect_value(t, e_dom.name, "lib.dom.d.ts")
	testing.expect(t, e_dom.raw_len > 1_000_000)

	e_f16, ok_f16 := embedded_lib_lookup("esnext.float16")
	testing.expect(t, ok_f16)
	testing.expect_value(t, e_f16.name, "lib.es2025.float16.d.ts")

	_, ok_missing := embedded_lib_lookup("lib.does_not_exist.d.ts")
	testing.expect(t, !ok_missing)

	// Prove zero implicit `context.allocator` usage during decompression.
	explicit_alloc := context.allocator
	text: string
	read_ok: bool
	{
		context.allocator = runtime.panic_allocator()
		text, read_ok = embedded_lib_reader("es2023.array", explicit_alloc, nil)
	}
	defer delete(text, explicit_alloc)
	testing.expect(t, read_ok)
	testing.expect(t, strings.contains(text, "toReversed(): T[];"))
}

@(test)
test_embedded_libs_es2022_dom_and_es2023_array_parse_and_resolve :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		use_embedded_libs = true,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	roots := [3]string{"ES2022", "DOM", "ES2023.Array"}
	set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)

	testing.expect(t, !set.has_errors, "embedded ES2022 + DOM + ES2023.Array must parse cleanly")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, len(set.units) > 15)

	// Topological ordering: es5 -> es2015 -> es2022; unused webworker must NOT be decompressed.
	idx_es5 := _embedded_index_of_unit(&set, "lib.es5.d.ts")
	idx_es2015 := _embedded_index_of_unit(&set, "lib.es2015.d.ts")
	idx_es2022 := _embedded_index_of_unit(&set, "lib.es2022.d.ts")
	idx_dom := _embedded_index_of_unit(&set, "lib.dom.d.ts")
	idx_ww := _embedded_index_of_unit(&set, "lib.webworker.d.ts")
	testing.expect(t, idx_es5 >= 0 && idx_es5 < idx_es2015 && idx_es2015 < idx_es2022)
	testing.expect(t, idx_dom >= 0)
	testing.expect_value(t, idx_ww, -1)

	// Verify real official DOM + ES symbols exist in parsed ASTs.
	testing.expect(t, _set_declares_interface_member(&set, "WebGL2RenderingContext", ""), "WebGL2RenderingContext must be declared")
	testing.expect(t, _set_declares_interface_member(&set, "WindowSessionStorage", "sessionStorage"), "WindowSessionStorage.sessionStorage must be declared")
	testing.expect(t, _set_declares_interface_member(&set, "HTMLOrSVGElement", "dataset"), "HTMLOrSVGElement.dataset must be declared")
	testing.expect(t, _set_declares_interface_member(&set, "AudioContext", ""), "AudioContext must be declared")
	testing.expect(t, _set_declares_interface_member(&set, "Array", "toReversed"), "Array.prototype.toReversed must be declared")

	// Second call reuses cached units with zero additional parses.
	before_count := cache_count(&cache)
	set2 := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set2, context.allocator)
	testing.expect_value(t, cache_count(&cache), before_count)
	testing.expect_value(t, len(set2.units), len(set.units))
}

@(test)
test_embedded_libs_es2022_without_dom_excludes_window_and_document :: proc(t: ^testing.T) {
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		use_embedded_libs = true,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	opts := tsconfig.default_compiler_options()
	explicit_lib := [1]string{"ES2022"}
	opts.lib = explicit_lib[:]
	opts.present += {.Lib}

	set := cache_load_for_options(&cache, &opts, context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)

	testing.expect(t, !set.has_errors)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, _embedded_index_of_unit(&set, "lib.es2022.d.ts") >= 0)
	testing.expect_value(t, _embedded_index_of_unit(&set, "lib.dom.d.ts"), -1)
	testing.expect(t, !_set_declares_var(&set, "window"), "ES2022 without DOM must not expose global window")
	testing.expect(t, !_set_declares_var(&set, "document"), "ES2022 without DOM must not expose global document")
}

@(private = "file")
_Concurrent_Reader_Slot :: struct {
	lib_name: string,
	needle:   string,
	alloc:    mem.Allocator,
	ok:       bool,
}

@(private = "file")
_concurrent_reader_worker :: proc(raw: rawptr) {
	slot := (^_Concurrent_Reader_Slot)(raw)
	text, ok := embedded_lib_reader(slot.lib_name, slot.alloc, nil)
	if !ok {
		return
	}
	defer delete(text, slot.alloc)
	slot.ok = strings.contains(text, slot.needle)
}

@(test)
test_embedded_lib_reader_thread_safe_concurrent_decompression :: proc(t: ^testing.T) {
	slots := [4]_Concurrent_Reader_Slot{
		{lib_name = "lib.dom.d.ts", needle = "interface WebGL2RenderingContext", alloc = context.allocator},
		{lib_name = "lib.es5.d.ts", needle = "interface Array<T>", alloc = context.allocator},
		{lib_name = "lib.es2025.float16.d.ts", needle = "interface Float16Array", alloc = context.allocator},
		{lib_name = "lib.es2023.array.d.ts", needle = "toReversed(): T[];", alloc = context.allocator},
	}

	threads: [4]^thread.Thread
	for i in 0 ..< len(slots) {
		threads[i] = thread.create_and_start_with_data(&slots[i], _concurrent_reader_worker)
	}
	for i in 0 ..< len(threads) {
		if threads[i] != nil {
			thread.join(threads[i])
			thread.destroy(threads[i])
		}
	}
	for slot in slots {
		testing.expectf(t, slot.ok, "concurrent embedded decompression failed for %s", slot.lib_name)
	}
}

@(test)
test_embedded_libs_all_entries_decompress_and_parse_zero_errors :: proc(t: ^testing.T) {
	n := embedded_lib_count()
	testing.expect(t, n >= 100)

	names, err := make([]string, n, context.allocator)
	testing.expect_value(t, err, .None)
	defer delete(names, context.allocator)

	for i in 0 ..< n {
		entry, ok := embedded_lib_entry(i)
		testing.expect(t, ok)
		names[i] = entry.name
	}

	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		use_embedded_libs = true,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	set := cache_load_libs(&cache, names, context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)

	testing.expect(t, !set.has_errors, "all embedded lib.*.d.ts files must decompress and parse with zero errors")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(set.units), n)
	testing.expect_value(t, cache_count(&cache), n)
}

@(test)
test_ts7_empty_lib_dir_detection_and_shim_fallback :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-ts7-lib-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	// 1. TypeScript 7.x layout: `node_modules/typescript/lib/` exists with `tsc.js` + `getExePath.js`,
	//    but ZERO `lib.*.d.ts` files.
	ts7_lib := fmt.tprintf("%s/node_modules/typescript/lib", tmp_dir)
	testing.expect_value(t, os.make_directory_all(ts7_lib), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/tsc.js", ts7_lib), "// ts7 shim\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/getExePath.js", ts7_lib), "export default function(){}\n"), nil)

	testing.expect(t, !dir_has_ts_libs(ts7_lib, context.allocator), "TS 7.x shim dir without lib.es5.d.ts must not be treated as valid lib_dir")

	det0, ok0 := detect_node_modules_lib_dir(tmp_dir, context.allocator)
	defer if ok0 { delete(det0, context.allocator) }
	testing.expect(t, !ok0, "TS 7.x without hoisted platform package must fall back cleanly to embedded libs")

	// Even when a caller passes the TS 7.x shim dir directly (e.g. `packages/lint`), `cache_init`
	// detects the TS 7.x shim and transparently loads the embedded official lib bundle.
	cache: Lib_Cache
	testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
		lib_dir           = ts7_lib,
		use_embedded_libs = false,
	}, context.allocator), nil)
	defer cache_destroy(&cache)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	roots := [1]string{"ES2022"}
	set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
	defer lib_set_destroy(&set, context.allocator)
	testing.expect(t, !set.has_errors, "TS 7.x shim fallback must load embedded ES2022 with zero errors")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, _embedded_index_of_unit(&set, "lib.es5.d.ts") >= 0)

	// 2. Hoisted TS 7.x platform package (`node_modules/@typescript/typescript-linux-x64/lib/lib.es5.d.ts`).
	plat_lib := fmt.tprintf("%s/node_modules/@typescript/typescript-linux-x64/lib", tmp_dir)
	testing.expect_value(t, os.make_directory_all(plat_lib), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/lib.es5.d.ts", plat_lib), "interface Object {}\n"), nil)

	det1, ok1 := detect_node_modules_lib_dir(tmp_dir, context.allocator)
	defer if ok1 { delete(det1, context.allocator) }
	testing.expect(t, ok1, "hoisted @typescript/typescript-linux-x64/lib must be detected")
	testing.expect(t, strings.has_suffix(det1, "typescript-linux-x64/lib"))

	// 3. Classic TS 5.x/6.x layout (`node_modules/typescript/lib/lib.es5.d.ts`) takes precedence.
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/lib.es5.d.ts", ts7_lib), "interface Object {}\n"), nil)
	det2, ok2 := detect_node_modules_lib_dir(tmp_dir, context.allocator)
	defer if ok2 { delete(det2, context.allocator) }
	testing.expect(t, ok2, "classic node_modules/typescript/lib with lib.es5.d.ts must be detected")
	testing.expect(t, strings.has_suffix(det2, "typescript/lib"))
}

@(test)
test_per_file_embedded_fallback_for_missing_disk_libs :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-partial-lib-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	// Partial disk lib_dir mimicking TS 5.9 (has lib.es5.d.ts + lib.esnext.d.ts referencing es2025.iterator,
	// but lacks lib.es2025.iterator.d.ts on disk).
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/lib.es5.d.ts", tmp_dir),
		"interface CustomDiskMarker { diskFlag: boolean; }\ninterface Object {}\n",
	), nil)
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/lib.esnext.d.ts", tmp_dir),
		"/// <reference lib=\"es5\" />\n/// <reference lib=\"es2025.iterator\" />\n",
	), nil)

	// 1. Strict disk-only mode (`use_embedded_libs = false`) still reports missing lib.es2025.iterator.d.ts.
	{
		cache: Lib_Cache
		testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
			lib_dir           = tmp_dir,
			use_embedded_libs = false,
		}, context.allocator), nil)
		defer cache_destroy(&cache)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		roots := [1]string{"esnext"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)
		testing.expect(t, set.has_errors, "disk-only mode must report missing lib.es2025.iterator.d.ts")
		testing.expect(t, len(bag.items) > 0)
	}

	// 2. Per-file fallback mode (`use_embedded_libs = true` with `lib_dir != ""`) reads lib.es5.d.ts
	//    from disk AND falls back to the embedded bundle for missing lib.es2025.iterator.d.ts!
	{
		cache: Lib_Cache
		testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
			lib_dir           = tmp_dir,
			use_embedded_libs = true,
		}, context.allocator), nil)
		defer cache_destroy(&cache)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		roots := [1]string{"esnext"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)

		testing.expect(t, !set.has_errors, "per-file embedded fallback must resolve missing lib.es2025.iterator.d.ts cleanly")
		testing.expect_value(t, len(bag.items), 0)
		testing.expect(t, _set_declares_interface_member(&set, "CustomDiskMarker", "diskFlag"), "disk lib.es5.d.ts must still take priority")
		testing.expect(t, _embedded_index_of_unit(&set, "lib.es2025.iterator.d.ts") >= 0, "missing lib.es2025.iterator.d.ts must load from embedded bundle")
		testing.expect(t, _set_declares_interface_member(&set, "IteratorObject", ""), "IteratorObject from embedded lib.es2025.iterator.d.ts must be parsed")

		// Direct single-file `cache_load_lib` also falls back per-file to embedded bundle.
		f16_unit, f16_ok := cache_load_lib(&cache, "es2025.float16", &bag)
		testing.expect(t, f16_ok && f16_unit != nil)
		testing.expect(t, _unit_declares_interface_member(f16_unit, "Float16Array", ""))
	}
}

@(test)
test_ts59_legacy_esnext_float16_disk_fallback :: proc(t: ^testing.T) {
	// 1. Classic TS 5.9.x `lib/` layout: `lib.esnext.d.ts` references `esnext.float16`
	//    (canonicalized to `lib.es2025.float16.d.ts`), while disk only has `lib.esnext.float16.d.ts`.
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-ts59-lib-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/lib.es5.d.ts", tmp_dir),
		"interface Object {}\n",
	), nil)
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/lib.esnext.d.ts", tmp_dir),
		"/// <reference lib=\"es5\" />\n/// <reference lib=\"esnext.float16\" />\n",
	), nil)
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/lib.esnext.float16.d.ts", tmp_dir),
		"interface Ts59DiskFloat16Marker { fromLegacyFile: boolean; }\n",
	), nil)

	{
		cache: Lib_Cache
		testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
			lib_dir           = tmp_dir,
			use_embedded_libs = false,
		}, context.allocator), nil)
		defer cache_destroy(&cache)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		roots := [1]string{"esnext"}
		set := cache_load_libs(&cache, roots[:], context.allocator, &bag)
		defer lib_set_destroy(&set, context.allocator)

		testing.expect(t, !set.has_errors, "TS 5.9 lib.esnext.float16.d.ts disk fallback must load with zero errors")
		testing.expect_value(t, len(bag.items), 0)
		testing.expect(t, _embedded_index_of_unit(&set, "lib.es2025.float16.d.ts") >= 0)
		testing.expect(t, _set_declares_interface_member(&set, "Ts59DiskFloat16Marker", "fromLegacyFile"), "must read legacy lib.esnext.float16.d.ts from disk")
	}

	// 2. TypeScript 5.x `src/lib/` source-tree layout: `esnext.float16.d.ts` (without `lib.` prefix).
	src_dir, src_err := os.make_directory_temp("", "mimir-ts59-srclib-*", context.allocator)
	testing.expect_value(t, src_err, nil)
	defer delete(src_dir, context.allocator)
	defer _ = os.remove_all(src_dir)

	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/esnext.float16.d.ts", src_dir),
		"interface Ts59SrcTreeFloat16 { srcTreeFlag: boolean; }\n",
	), nil)

	{
		cache: Lib_Cache
		testing.expect_value(t, cache_init(&cache, Lib_Cache_Options{
			lib_dir           = src_dir,
			use_embedded_libs = false,
		}, context.allocator), nil)
		defer cache_destroy(&cache)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
		defer diag.bag_destroy(&bag)

		unit, ok := cache_load_lib(&cache, "esnext.float16", &bag)
		testing.expect(t, ok && unit != nil, "src/lib esnext.float16.d.ts fallback must succeed")
		testing.expect_value(t, len(bag.items), 0)
		testing.expect(t, _unit_declares_interface_member(unit, "Ts59SrcTreeFloat16", "srcTreeFlag"))
	}
}
