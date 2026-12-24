package libs

import "base:runtime"
import "core:mem"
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
