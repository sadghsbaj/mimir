#+vet explicit-allocators
package lint_arch

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"
import lint_unused "mimir_lint:unused"
import config "../../config"

@(private = "file")
_write_temp_file :: proc(t: ^testing.T, root: string, parts: []string, content: string) -> string {
	alloc := context.allocator
	full, _ := make([]string, len(parts) + 1, alloc)
	defer delete(full, alloc)
	full[0] = root
	for p, i in parts {
		full[i + 1] = p
	}
	path, jerr := os.join_path(full, alloc)
	testing.expect_value(t, jerr, nil)

	// Ensure parent directories exist.
	slash := strings.last_index_byte(path, '/')
	if slash > 0 {
		_ = os.make_directory_all(path[:slash])
	}
	werr := os.write_entire_file(path, content)
	testing.expect_value(t, werr, nil)
	return path
}

@(test)
test_cycles_two_three_self_type_only_and_canonical_order :: proc(t: ^testing.T) {
	// 1. Direct 2-file cycle (b -> a -> b), deliberately ordered [b, a] to verify canonical start at src/a.ts.
	{
		e_b := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./a", span = sp.from_bounds(10, 15), is_type_only = false}}
		e_a := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./b", span = sp.from_bounds(20, 25), is_type_only = false}}
		files := [2]lint_unused.Graph_File{
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, res.error_count, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		d := res.diagnostics[0]
		testing.expect_value(t, d.file_path, "/proj/src/a.ts")
		testing.expect_value(t, d.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_CYCLES)
		testing.expect_value(t, d.diag.span, sp.from_bounds(20, 25))
		testing.expect_value(t, d.diag.expected, "acyclic dependency graph")
		testing.expect_value(t, d.diag.found, "src/a.ts -> src/b.ts -> src/a.ts")
		testing.expect(t, strings.contains(d.diag.hint, "import type"))
	}

	// 2. 3-file cycle (c -> a -> b -> c), ordered [c, b, a] -> canonical start at src/a.ts!
	{
		e_c := [1]lint_unused.Graph_Edge{{target_file = 2, specifier = "./a", span = sp.from_bounds(1, 5), is_type_only = false}}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./c", span = sp.from_bounds(6, 10), is_type_only = false}}
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./b", span = sp.from_bounds(11, 15), is_type_only = false}}
		files := [3]lint_unused.Graph_File{
			{abs_path = "/proj/src/c.ts", rel_path = "src/c.ts", edges = e_c[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		testing.expect_value(t, res.diagnostics[0].file_path, "/proj/src/a.ts")
		testing.expect_value(t, res.diagnostics[0].diag.span, sp.from_bounds(11, 15))
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/a.ts -> src/b.ts -> src/c.ts -> src/a.ts")
	}

	// 3. Self-import (src/self.ts -> src/self.ts) -> 1 cycle error.
	{
		e_self := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./self", span = sp.from_bounds(15, 23), is_type_only = false}}
		files := [1]lint_unused.Graph_File{
			{abs_path = "/proj/src/self.ts", rel_path = "src/self.ts", edges = e_self[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/self.ts -> src/self.ts")
		testing.expect_value(t, res.diagnostics[0].diag.span, sp.from_bounds(15, 23))
	}

	// 4. Type-only back-edge (a runtime -> b, b `import type` -> a) -> 0 errors!
	{
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, specifier = "./b", span = sp.from_bounds(10, 15), is_type_only = false}}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 0, specifier = "./a", span = sp.from_bounds(20, 25), is_type_only = true}}
		files := [2]lint_unused.Graph_File{
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(0))
		testing.expect_value(t, len(res.diagnostics), 0)
	}

	// 5. Diamond DAG (a -> b, a -> c, b -> d, c -> d) -> 0 errors (zero false positives).
	{
		e_a := [2]lint_unused.Graph_Edge{
			{target_file = 1, specifier = "./b", span = sp.from_bounds(0, 5)},
			{target_file = 2, specifier = "./c", span = sp.from_bounds(6, 11)},
		}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 3, specifier = "./d", span = sp.from_bounds(0, 5)}}
		e_c := [1]lint_unused.Graph_Edge{{target_file = 3, specifier = "./d", span = sp.from_bounds(0, 5)}}
		files := [4]lint_unused.Graph_File{
			{abs_path = "/proj/src/a.ts", rel_path = "src/a.ts", edges = e_a[:]},
			{abs_path = "/proj/src/b.ts", rel_path = "src/b.ts", edges = e_b[:]},
			{abs_path = "/proj/src/c.ts", rel_path = "src/c.ts", edges = e_c[:]},
			{abs_path = "/proj/src/d.ts", rel_path = "src/d.ts"},
		}
		g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}
		rules := lint_core.default_rule_config()

		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(0))
		testing.expect_value(t, len(res.diagnostics), 0)
	}
}

@(test)
test_boundaries_deny_allow_same_layer_and_type_only :: proc(t: ^testing.T) {
	// Files:
	// 0: src/ui/Card.svelte      -> runtime imports 1 (src/db/client.ts), type-only imports 2 (src/db/types.ts)
	// 1: src/db/client.ts
	// 2: src/db/types.ts
	// 3: src/domain/order.ts     -> runtime imports 4 (src/domain/item.ts), 5 (src/shared/util.ts), 0 (src/ui/Card.svelte)
	// 4: src/domain/item.ts
	// 5: src/shared/util.ts
	e_ui := [2]lint_unused.Graph_Edge{
		{target_file = 1, specifier = "../db/client", span = sp.from_bounds(30, 44), is_type_only = false},
		{target_file = 2, specifier = "../db/types", span = sp.from_bounds(60, 73), is_type_only = true},
	}
	e_dom := [3]lint_unused.Graph_Edge{
		{target_file = 4, specifier = "./item", span = sp.from_bounds(10, 18), is_type_only = false},
		{target_file = 5, specifier = "../shared/util", span = sp.from_bounds(30, 46), is_type_only = false},
		{target_file = 0, specifier = "../ui/Card.svelte", span = sp.from_bounds(60, 79), is_type_only = false},
	}
	files := [6]lint_unused.Graph_File{
		{abs_path = "/proj/src/ui/Card.svelte", rel_path = "src/ui/Card.svelte", edges = e_ui[:]},
		{abs_path = "/proj/src/db/client.ts", rel_path = "src/db/client.ts"},
		{abs_path = "/proj/src/db/types.ts", rel_path = "src/db/types.ts"},
		{abs_path = "/proj/src/domain/order.ts", rel_path = "src/domain/order.ts", edges = e_dom[:]},
		{abs_path = "/proj/src/domain/item.ts", rel_path = "src/domain/item.ts"},
		{abs_path = "/proj/src/shared/util.ts", rel_path = "src/shared/util.ts"},
	}
	g := lint_unused.Project_Graph{root_dir = "/proj", files = files[:]}

	ui_from := [1]string{"src/ui/**"}
	ui_deny := [1]string{"src/db/**"}
	dom_from := [1]string{"src/domain/**"}
	dom_allow := [1]string{"src/shared/**"}

	// 1. ignore_type_only = true:
	//    - src/ui/Card.svelte -> src/db/client.ts DENIED (X17502, named "ui-no-db")
	//    - src/ui/Card.svelte -> src/db/types.ts SKIPPED (type-only)
	//    - src/domain/order.ts -> src/domain/item.ts ALLOWED (same layer)
	//    - src/domain/order.ts -> src/shared/util.ts ALLOWED (allow list)
	//    - src/domain/order.ts -> src/ui/Card.svelte BLOCKED (outside allow list, unnamed -> "boundaries[1]")
	{
		boundaries := [2]config.Boundary_Rule{
			{name = "ui-no-db", from = ui_from[:], deny = ui_deny[:], ignore_type_only = true},
			{name = "", from = dom_from[:], allow = dom_allow[:], ignore_type_only = true},
		}
		rules := lint_core.default_rule_config()
		rules.severities[.Arch_No_Cycles] = .Off

		res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.boundary_hits, u32(2))
		testing.expect_value(t, res.error_count, u32(2))
		testing.expect_value(t, len(res.diagnostics), 2)

		// Sorted by file_path: /proj/src/domain/order.ts comes before /proj/src/ui/Card.svelte.
		d0 := res.diagnostics[0]
		testing.expect_value(t, d0.file_path, "/proj/src/domain/order.ts")
		testing.expect_value(t, d0.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
		testing.expect_value(t, d0.diag.found, "src/domain/order.ts -> src/ui/Card.svelte")
		testing.expect(t, strings.contains(d0.diag.expected, "boundaries[1]"))

		d1 := res.diagnostics[1]
		testing.expect_value(t, d1.file_path, "/proj/src/ui/Card.svelte")
		testing.expect_value(t, d1.diag.code, lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION)
		testing.expect_value(t, d1.diag.found, "src/ui/Card.svelte -> src/db/client.ts")
		testing.expect(t, strings.contains(d1.diag.expected, "ui-no-db"))
	}

	// 2. ignore_type_only = false: type-only import src/ui/Card.svelte -> src/db/types.ts ALSO flagged!
	{
		boundaries := [1]config.Boundary_Rule{
			{name = "ui-no-db-strict", from = ui_from[:], deny = ui_deny[:], ignore_type_only = false},
		}
		rules := lint_core.default_rule_config()
		rules.severities[.Arch_No_Cycles] = .Off
		rules.severities[.Arch_No_Boundary_Violation] = .Warning

		res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.boundary_hits, u32(2))
		testing.expect_value(t, res.warning_count, u32(2))
		testing.expect_value(t, res.error_count, u32(0))
		testing.expect_value(t, res.diagnostics[0].diag.severity, diag.Severity.Warning)
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/ui/Card.svelte -> src/db/client.ts")
		testing.expect_value(t, res.diagnostics[1].diag.found, "src/ui/Card.svelte -> src/db/types.ts")
	}
}

@(test)
test_multihost_cycles_and_boundaries_with_real_project_graph :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-arch-multihost-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. TS -> Svelte -> TS runtime cycle.
	p_ts := _write_temp_file(t, tmp_root, {"src", "a.ts"}, "import Comp from \"./Comp.svelte\";\nexport const label = Comp;\n")
	defer delete(p_ts, alloc)
	p_sv := _write_temp_file(t, tmp_root, {"src", "Comp.svelte"}, "<script lang=\"ts\">\n  import { label } from \"./a\";\n  import { query } from \"./db/client\";\n  console.warn(label, query);\n</script>\n<p>{label}</p>\n")
	defer delete(p_sv, alloc)

	// 2. Astro -> TS -> Astro runtime cycle.
	p_as := _write_temp_file(t, tmp_root, {"src", "pages", "Home.astro"}, "---\nimport { renderHome } from \"./helper\";\nconst out = renderHome();\n---\n<main>{out}</main>\n")
	defer delete(p_as, alloc)
	p_hl := _write_temp_file(t, tmp_root, {"src", "pages", "helper.ts"}, "import Home from \"./Home.astro\";\nexport function renderHome(): unknown { return Home; }\n")
	defer delete(p_hl, alloc)

	// 3. Type-only cycle: src/types_a.ts <-> src/types_b.ts -> 0 cycle errors!
	p_ta := _write_temp_file(t, tmp_root, {"src", "types_a.ts"}, "import { bVal } from \"./types_b\";\nexport type AType = { v: number };\nexport const aVal = bVal + 1;\n")
	defer delete(p_ta, alloc)
	p_tb := _write_temp_file(t, tmp_root, {"src", "types_b.ts"}, "import type { AType } from \"./types_a\";\nexport const bVal = 42;\nexport type BType = AType;\n")
	defer delete(p_tb, alloc)

	// 4. DB module imported by src/Comp.svelte (boundary test).
	p_db := _write_temp_file(t, tmp_root, {"src", "db", "client.ts"}, "export const query = () => 1;\n")
	defer delete(p_db, alloc)

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	g := lint_unused.build_project_graph(lint_unused.Unused_Options{
		root_dir = tmp_root,
	}, &scratch)
	defer lint_unused.project_graph_destroy(&g)

	testing.expect(t, !g.oom_hit)
	testing.expect(t, len(g.files) >= 7)

	from_globs := [1]string{"src/*.svelte"}
	deny_globs := [1]string{"src/db/**"}
	boundaries := [1]config.Boundary_Rule{
		{name = "svelte-no-db", from = from_globs[:], deny = deny_globs[:], ignore_type_only = true},
	}
	rules := lint_core.default_rule_config()

	res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]}, &scratch)
	defer arch_result_destroy(&res)

	testing.expect_value(t, res.cycles_found, u32(2))
	testing.expect_value(t, res.boundary_hits, u32(1))
	testing.expect_value(t, res.error_count, u32(3))

	saw_svelte_cycle := false
	saw_astro_cycle := false
	saw_boundary := false
	for d in res.diagnostics {
		if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_CYCLES {
			if d.diag.found == "src/Comp.svelte -> src/a.ts -> src/Comp.svelte" {
				saw_svelte_cycle = true
			}
			if d.diag.found == "src/pages/Home.astro -> src/pages/helper.ts -> src/pages/Home.astro" {
				saw_astro_cycle = true
			}
		} else if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION {
			if d.diag.found == "src/Comp.svelte -> src/db/client.ts" {
				saw_boundary = true
			}
		}
	}
	testing.expect(t, saw_svelte_cycle, "expected TS <-> Svelte cycle")
	testing.expect(t, saw_astro_cycle, "expected Astro <-> TS cycle")
	testing.expect(t, saw_boundary, "expected Svelte -> DB boundary violation")
}

@(test)
test_build_project_graph_with_pkg_json_and_tsconfig_paths_asan :: proc(t: ^testing.T) {
	// Regression test for B1 (arena aliasing in `build_project_graph` when `package.json` +
	// `tsconfig.json` are present) + verification of `@/*` path alias resolution in `arch/*`.
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-arch-b1-tsconfig-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	p_pkg := _write_temp_file(t, tmp_root, {"package.json"}, `{"name":"arch-test","dependencies":{"lodash":"^4.17.21"}}` + "\n")
	defer delete(p_pkg, alloc)
	p_ts := _write_temp_file(t, tmp_root, {"tsconfig.json"}, `{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}` + "\n")
	defer delete(p_ts, alloc)

	// Cycle resolved through `@/*` tsconfig alias + boundary violation resolved through `@/*`!
	p_a := _write_temp_file(t, tmp_root, {"src", "a.ts"}, "import { b } from \"@/b\";\nexport const a = b + 1;\n")
	defer delete(p_a, alloc)
	p_b := _write_temp_file(t, tmp_root, {"src", "b.ts"}, "import { a } from \"@/a\";\nexport const b = a + 1;\n")
	defer delete(p_b, alloc)
	p_ui := _write_temp_file(t, tmp_root, {"src", "ui", "View.ts"}, "import { q } from \"@/db/client\";\nexport const v = q();\n")
	defer delete(p_ui, alloc)
	p_db := _write_temp_file(t, tmp_root, {"src", "db", "client.ts"}, "export function q(): number { return 7; }\n")
	defer delete(p_db, alloc)

	scratch: arena.Arena
	testing.expect_value(t, arena.init(&scratch, {mode = .Growing_VM}), nil)
	defer arena.destroy(&scratch)

	g := lint_unused.build_project_graph(lint_unused.Unused_Options{
		root_dir = tmp_root,
	}, &scratch)
	defer lint_unused.project_graph_destroy(&g)

	testing.expect(t, !g.oom_hit)
	testing.expect_value(t, len(g.files), 4)

	ui_from := [1]string{"src/ui/**"}
	db_deny := [1]string{"src/db/**"}
	boundaries := [1]config.Boundary_Rule{
		{name = "ui-no-db", from = ui_from[:], deny = db_deny[:], ignore_type_only = true},
	}
	rules := lint_core.default_rule_config()

	res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]}, &scratch)
	defer arch_result_destroy(&res)

	testing.expect(t, !res.oom_hit)
	testing.expect_value(t, res.cycles_found, u32(1))
	testing.expect_value(t, res.boundary_hits, u32(1))
	testing.expect_value(t, res.error_count, u32(2))
	testing.expect_value(t, res.diagnostics[0].diag.found, "src/a.ts -> src/b.ts -> src/a.ts")
	testing.expect_value(t, res.diagnostics[1].diag.found, "src/ui/View.ts -> src/db/client.ts")
}

@(test)
test_tarjan_complex_topologies_deep_chain_multi_scc_figure8 :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. 5,000-node deep runtime cycle chain (proves iterative Tarjan never overflows stack,
	//    and exercises large graphs cleanly under ASan).
	{
		N :: 5000
		files, _ := make([]lint_unused.Graph_File, N, alloc)
		defer delete(files, alloc)
		edges, _ := make([]lint_unused.Graph_Edge, N, alloc)
		defer delete(edges, alloc)
		paths, _ := make([]string, N, alloc)
		defer {
			for p in paths { delete(p, alloc) }
			delete(paths, alloc)
		}

		for i in 0 ..< N {
			paths[i] = fmt.aprintf("src/n%04d.ts", i, allocator = alloc)
			edges[i] = lint_unused.Graph_Edge{
				target_file  = (i + 1) % N,
				specifier    = "./next",
				span         = sp.from_bounds(u32(i), u32(i + 5)),
				is_type_only = false,
			}
			files[i] = lint_unused.Graph_File{
				abs_path = paths[i],
				rel_path = paths[i],
				edges    = edges[i : i + 1],
			}
		}

		g := lint_unused.Project_Graph{root_dir = "/proj", files = files}
		rules := lint_core.default_rule_config()
		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect(t, !res.oom_hit)
		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, len(res.diagnostics), 1)
		testing.expect_value(t, res.diagnostics[0].file_path, "src/n0000.ts")
		testing.expect(t, strings.has_prefix(res.diagnostics[0].diag.found, "src/n0000.ts -> src/n0001.ts -> "))
		testing.expect(t, strings.has_suffix(res.diagnostics[0].diag.found, " -> src/n4999.ts -> src/n0000.ts"))
	}

	// 2. Disconnected multi-SCC graph: 2-cycle (a<->b) + 3-cycle (c->d->e->c) + self-loop (s->s) + DAG (x->y).
	{
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, span = sp.from_bounds(1, 2)}}
		e_b := [1]lint_unused.Graph_Edge{{target_file = 0, span = sp.from_bounds(1, 2)}}
		e_c := [1]lint_unused.Graph_Edge{{target_file = 3, span = sp.from_bounds(1, 2)}}
		e_d := [1]lint_unused.Graph_Edge{{target_file = 4, span = sp.from_bounds(1, 2)}}
		e_e := [1]lint_unused.Graph_Edge{{target_file = 2, span = sp.from_bounds(1, 2)}}
		e_s := [1]lint_unused.Graph_Edge{{target_file = 5, span = sp.from_bounds(1, 2)}}
		e_x := [1]lint_unused.Graph_Edge{{target_file = 7, span = sp.from_bounds(1, 2)}}
		files := [8]lint_unused.Graph_File{
			{abs_path = "/p/a.ts", rel_path = "a.ts", edges = e_a[:]},
			{abs_path = "/p/b.ts", rel_path = "b.ts", edges = e_b[:]},
			{abs_path = "/p/c.ts", rel_path = "c.ts", edges = e_c[:]},
			{abs_path = "/p/d.ts", rel_path = "d.ts", edges = e_d[:]},
			{abs_path = "/p/e.ts", rel_path = "e.ts", edges = e_e[:]},
			{abs_path = "/p/s.ts", rel_path = "s.ts", edges = e_s[:]},
			{abs_path = "/p/x.ts", rel_path = "x.ts", edges = e_x[:]},
			{abs_path = "/p/y.ts", rel_path = "y.ts"},
		}
		g := lint_unused.Project_Graph{root_dir = "/p", files = files[:]}
		rules := lint_core.default_rule_config()
		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(3))
		testing.expect_value(t, len(res.diagnostics), 3)
		testing.expect_value(t, res.diagnostics[0].diag.found, "a.ts -> b.ts -> a.ts")
		testing.expect_value(t, res.diagnostics[1].diag.found, "c.ts -> d.ts -> e.ts -> c.ts")
		testing.expect_value(t, res.diagnostics[2].diag.found, "s.ts -> s.ts")
	}

	// 3. Figure-8 overlapping cycles (a <-> b and b <-> c form 1 SCC -> canonical shortest cycle a -> b -> a).
	{
		e_a := [1]lint_unused.Graph_Edge{{target_file = 1, span = sp.from_bounds(10, 15)}}
		e_b := [2]lint_unused.Graph_Edge{
			{target_file = 2, span = sp.from_bounds(20, 25)},
			{target_file = 0, span = sp.from_bounds(30, 35)},
		}
		e_c := [1]lint_unused.Graph_Edge{{target_file = 1, span = sp.from_bounds(40, 45)}}
		files := [3]lint_unused.Graph_File{
			{abs_path = "/p/a.ts", rel_path = "a.ts", edges = e_a[:]},
			{abs_path = "/p/b.ts", rel_path = "b.ts", edges = e_b[:]},
			{abs_path = "/p/c.ts", rel_path = "c.ts", edges = e_c[:]},
		}
		g := lint_unused.Project_Graph{root_dir = "/p", files = files[:]}
		rules := lint_core.default_rule_config()
		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, res.diagnostics[0].diag.found, "a.ts -> b.ts -> a.ts")
		testing.expect_value(t, res.diagnostics[0].diag.span, sp.from_bounds(10, 15))
	}

	// 4. High-degree hub (> 32 neighbors) exercises O(d log d) `slice.sort_by` path (M5).
	{
		DEG :: 40
		files, _ := make([]lint_unused.Graph_File, DEG + 1, alloc)
		defer delete(files, alloc)
		hub_edges, _ := make([]lint_unused.Graph_Edge, DEG, alloc)
		defer delete(hub_edges, alloc)
		back_edges, _ := make([]lint_unused.Graph_Edge, 1, alloc)
		defer delete(back_edges, alloc)
		paths, _ := make([]string, DEG + 1, alloc)
		defer {
			for p in paths { delete(p, alloc) }
			delete(paths, alloc)
		}

		paths[0] = fmt.aprintf("src/a_hub.ts", allocator = alloc)
		for i in 0 ..< DEG {
			// Reverse lexicographic order to verify sort picks `src/m00.ts`.
			idx := DEG - 1 - i
			paths[i + 1] = fmt.aprintf("src/m%02d.ts", idx, allocator = alloc)
			hub_edges[i] = lint_unused.Graph_Edge{
				target_file = i + 1,
				span        = sp.from_bounds(u32(idx * 10), u32(idx * 10 + 4)),
			}
		}
		back_edges[0] = lint_unused.Graph_Edge{target_file = 0, span = sp.from_bounds(1, 5)}
		files[0] = lint_unused.Graph_File{abs_path = paths[0], rel_path = paths[0], edges = hub_edges}
		for i in 0 ..< DEG {
			files[i + 1] = lint_unused.Graph_File{
				abs_path = paths[i + 1],
				rel_path = paths[i + 1],
				edges    = back_edges if i == DEG - 1 else nil, // `src/m00.ts` points back to `src/a_hub.ts`
			}
		}

		g := lint_unused.Project_Graph{root_dir = "/p", files = files}
		rules := lint_core.default_rule_config()
		res := analyze_arch(&g, Arch_Options{rules = &rules})
		defer arch_result_destroy(&res)

		testing.expect_value(t, res.cycles_found, u32(1))
		testing.expect_value(t, res.diagnostics[0].diag.found, "src/a_hub.ts -> src/m00.ts -> src/a_hub.ts")
	}
}

@(test)
test_mixed_import_type_reexports_dynamic_and_boundary_precedence :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-arch-mixed-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Mixed `import type` FIRST then runtime `import` SECOND -> cycle MUST point to runtime import span!
	src_a1 := "import type { T1 } from \"./b1\";\nimport { v1 } from \"./b1\";\nexport type A1 = T1;\nexport const a1 = v1;\n"
	p_a1 := _write_temp_file(t, tmp_root, {"src", "a1.ts"}, src_a1)
	defer delete(p_a1, alloc)
	p_b1 := _write_temp_file(t, tmp_root, {"src", "b1.ts"}, "import { a1 } from \"./a1\";\nexport type T1 = number;\nexport const v1 = a1;\n")
	defer delete(p_b1, alloc)

	// 2. Runtime `import` FIRST then `import type` SECOND -> cycle points to line 1 runtime span!
	src_a2 := "import { v2 } from \"./b2\";\nimport type { T2 } from \"./b2\";\nexport type A2 = T2;\nexport const a2 = v2;\n"
	p_a2 := _write_temp_file(t, tmp_root, {"src", "a2.ts"}, src_a2)
	defer delete(p_a2, alloc)
	p_b2 := _write_temp_file(t, tmp_root, {"src", "b2.ts"}, "import { a2 } from \"./a2\";\nexport type T2 = string;\nexport const v2 = a2;\n")
	defer delete(p_b2, alloc)

	// 3. Single-statement mixed `import { type T3, v3 }` -> runtime cycle detected!
	p_a3 := _write_temp_file(t, tmp_root, {"src", "a3.ts"}, "import { type T3, v3 } from \"./b3\";\nexport type A3 = T3;\nexport const a3 = v3;\n")
	defer delete(p_a3, alloc)
	p_b3 := _write_temp_file(t, tmp_root, {"src", "b3.ts"}, "import { a3 } from \"./a3\";\nexport type T3 = boolean;\nexport const v3 = a3;\n")
	defer delete(p_b3, alloc)

	// 4. `export { x } from "./b4"` (runtime re-export) -> cycle detected; `export type { T }` -> NOT a cycle!
	p_a4 := _write_temp_file(t, tmp_root, {"src", "a4.ts"}, "export { b4 } from \"./b4\";\nexport const a4 = 1;\n")
	defer delete(p_a4, alloc)
	p_b4 := _write_temp_file(t, tmp_root, {"src", "b4.ts"}, "import { a4 } from \"./a4\";\nexport const b4 = a4;\n")
	defer delete(p_b4, alloc)

	p_a5 := _write_temp_file(t, tmp_root, {"src", "a5.ts"}, "export type { T5 } from \"./b5\";\nexport const a5 = 1;\n")
	defer delete(p_a5, alloc)
	p_b5 := _write_temp_file(t, tmp_root, {"src", "b5.ts"}, "import { a5 } from \"./a5\";\nexport type T5 = typeof a5;\n")
	defer delete(p_b5, alloc)

	// 5. Dynamic `import("./b6")` -> runtime cycle detected!
	p_a6 := _write_temp_file(t, tmp_root, {"src", "a6.ts"}, "export async function load() { return import(\"./b6\"); }\nexport const a6 = 1;\n")
	defer delete(p_a6, alloc)
	p_b6 := _write_temp_file(t, tmp_root, {"src", "b6.ts"}, "import { a6 } from \"./a6\";\nexport const b6 = a6;\n")
	defer delete(p_b6, alloc)

	// 6. Boundary precedence: `deny` wins over `allow` AND over same-layer `from`,
	//    and overlapping rules emit only the FIRST violating rule (M4).
	p_dom_pub := _write_temp_file(t, tmp_root, {"src", "domain", "pub.ts"},
		"import { secret } from \"./internal/secret\";\n" +
		"import { bad } from \"../shared/forbidden\";\n" +
		"export const pub = secret + bad;\n",
	)
	defer delete(p_dom_pub, alloc)
	p_dom_int := _write_temp_file(t, tmp_root, {"src", "domain", "internal", "secret.ts"}, "export const secret = 1;\n")
	defer delete(p_dom_int, alloc)
	p_sh_bad := _write_temp_file(t, tmp_root, {"src", "shared", "forbidden.ts"}, "export const bad = 2;\n")
	defer delete(p_sh_bad, alloc)

	g := lint_unused.build_project_graph(lint_unused.Unused_Options{root_dir = tmp_root})
	defer lint_unused.project_graph_destroy(&g)

	dom_from := [1]string{"src/domain/**"}
	dom_allow := [1]string{"src/shared/**"}
	dom_deny1 := [2]string{"src/domain/internal/**", "src/shared/forbidden.ts"}
	dom_deny2 := [1]string{"src/domain/internal/**"}
	boundaries := [2]config.Boundary_Rule{
		{name = "domain-rule-1", from = dom_from[:], allow = dom_allow[:], deny = dom_deny1[:], ignore_type_only = true},
		{name = "domain-rule-2", from = dom_from[:], deny = dom_deny2[:], ignore_type_only = true},
	}

	rules := lint_core.default_rule_config()
	res := analyze_arch(&g, Arch_Options{rules = &rules, boundaries = boundaries[:]})
	defer arch_result_destroy(&res)

	// Expected cycles: a1<->b1, a2<->b2, a3<->b3, a4<->b4, a6<->b6 (5 total; a5<->b5 is type-only -> 0).
	testing.expect_value(t, res.cycles_found, u32(5))
	// Expected boundary hits: 2 (internal denied despite same-layer `from`; shared/forbidden denied despite `allow`;
	// domain-rule-2 does NOT double-emit for internal because domain-rule-1 already violated!).
	testing.expect_value(t, res.boundary_hits, u32(2))

	// Verify exact runtime span on a1.ts (line 2, NOT line 1 `import type`!).
	line2_start := u32(strings.index(src_a1, "\n") + 1)
	line2_start_a2 := u32(strings.index(src_a2, "\n") + 1)
	saw_a1_runtime_span := false
	saw_a2_runtime_span := false
	for d in res.diagnostics {
		if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_CYCLES {
			if d.diag.found == "src/a1.ts -> src/b1.ts -> src/a1.ts" {
				testing.expect(t, d.diag.span.start >= line2_start, "a1 cycle span must point to line 2 runtime import, not line 1 import type")
				saw_a1_runtime_span = true
			}
			if d.diag.found == "src/a2.ts -> src/b2.ts -> src/a2.ts" {
				testing.expect(t, d.diag.span.start < line2_start_a2, "a2 cycle span must point to line 1 runtime import")
				saw_a2_runtime_span = true
			}
		} else if d.diag.code == lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION {
			testing.expect(t, strings.contains(d.diag.expected, "domain-rule-1"), "first matching boundary rule must win (M4)")
		}
	}
	testing.expect(t, saw_a1_runtime_span)
	testing.expect(t, saw_a2_runtime_span)
}
