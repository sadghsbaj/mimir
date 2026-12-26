#+vet explicit-allocators
package program

import "core:strings"
import "core:testing"
import "mimir:str"
import binder "mimir_check:binder"
import tsconfig "mimir_check:tsconfig"

@(test)
test_es2022_with_node_types_omits_dom_and_binds_node_timers :: proc(t: ^testing.T) {
	alloc := context.allocator

	files := [?]Memory_File{
		{
			path = "/proj/apps/server/node_modules/@types/node/index.d.ts",
			content = `/// <reference path="timers.d.ts" />
`,
		},
		{
			path = "/proj/apps/server/node_modules/@types/node/timers.d.ts",
			content = `declare module "node:timers" {
	global {
		namespace NodeJS {
			interface Timeout {
				ref(): this;
				unref(): this;
				close(): this;
			}
		}
		function setInterval<TArgs extends any[]>(
			callback: (...args: TArgs) => void,
			delay?: number,
			...args: TArgs
		): NodeJS.Timeout;
		function clearInterval(id: NodeJS.Timeout | undefined): void;
	}
}
`,
		},
		{
			path = "/proj/apps/server/src/example.ts",
			content = `const timer: NodeJS.Timeout = setInterval(() => {}, 1000);
clearInterval(timer);
`,
		},
	}

	opts := tsconfig.default_compiler_options()
	lib_list := [1]string{"ES2022"}
	types_list := [1]string{"node"}
	opts.lib = lib_list[:]
	opts.types = types_list[:]
	opts.present += {.Lib, .Types}

	cfg := Load_Config{
		options                      = opts,
		base_dir                     = "/proj/apps/server",
		use_builtin_prelude          = false,
		use_embedded_libs            = true,
		emit_unresolved_module_diags = true,
	}

	roots := [1]string{"/proj/apps/server/src/example.ts"}
	prog, ok := program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil, "program must load")
	defer program_destroy(prog)
	testing.expect(t, ok, "program with lib=['ES2022'] and types=['node'] must load cleanly")

	// Verify lib.es2022.d.ts IS loaded and lib.dom.d.ts is NOT loaded.
	saw_es2022 := false
	saw_dom := false
	saw_node_timers := false
	for meta in prog.files {
		if strings.contains(meta.path, "lib.es2022.d.ts") {
			saw_es2022 = true
		}
		if strings.contains(meta.path, "lib.dom.d.ts") {
			saw_dom = true
		}
		if strings.has_suffix(meta.path, "/@types/node/timers.d.ts") {
			saw_node_timers = true
		}
	}
	testing.expect(t, saw_es2022, "lib.es2022.d.ts must be loaded")
	testing.expect(t, !saw_dom, "lib.dom.d.ts must NOT be loaded when lib=['ES2022']")
	testing.expect(t, saw_node_timers, "@types/node/timers.d.ts must be loaded via types=['node']")

	// Verify global `setInterval` has declarations ONLY from `@types/node/timers.d.ts` (never DOM).
	atom, atom_ok := str.interner_lookup(&prog.pb.interner, "setInterval")
	testing.expect(t, atom_ok, "setInterval must be interned in global table")
	sym_id, sym_ok := binder.symbol_table_pool_get(&prog.pb.tables, prog.pb.globals, atom)
	testing.expect(t, sym_ok, "setInterval must exist in globals")

	sym := binder.get_symbol(&prog.pb, binder.get_canonical_symbol(&prog.pb, sym_id))
	testing.expect(t, sym != nil, "setInterval symbol must exist")
	decl_count := binder.symbol_decl_count(&prog.pb, sym)
	testing.expect_value(t, decl_count, 1)

	it := binder.symbol_decl_iter(&prog.pb, sym)
	decl, has_decl := binder.symbol_decl_next(&it)
	testing.expect(t, has_decl, "setInterval must have a declaration")
	meta, meta_ok := program_file_by_id(prog, decl.file)
	testing.expect(t, meta_ok && meta != nil, "setInterval declaration file must exist")
	testing.expect(t, strings.has_suffix(meta.path, "/@types/node/timers.d.ts"), "setInterval declaration must come from @types/node/timers.d.ts, not DOM")

	// Verify DOM globals like `Document` / `Window` are absent.
	_, has_window := str.interner_lookup(&prog.pb.interner, "Window")
	if has_window {
		w_atom, _ := str.interner_lookup(&prog.pb.interner, "Window")
		_, w_global := binder.symbol_table_pool_get(&prog.pb.tables, prog.pb.globals, w_atom)
		testing.expect(t, !w_global, "Window must not be in globals when lib=['ES2022']")
	}
}
